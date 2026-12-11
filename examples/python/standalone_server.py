# Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir-rpc`),
# backward-compatible with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
#
# All unary and streaming method descriptors (`AddUser`, `GetUser`,
# `WatchUsers`, `BatchAddUsers`, `SupportChat`) are generated directly from
# `skir-src/service.skir` by `npx skir gen`.
#
# Demonstrates:
#   1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
#      structured `RpcError` validation details (`InvalidUserDetail`)
#   2. Response-streaming RPC (`WatchUsers`) via `using_stream_writer` pushing
#      live user-creation events until the client cancels (`ctx.cancelled`)
#   3. Request-streaming RPC (`BatchAddUsers`) consuming `AsyncIterable[User]`
#   4. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `async def` generator
#   5. Auth header extraction (`auth_extractor`), server interceptors, gzip
#      compression, health status (`/healthz`), Skir Studio (`/myapi?studio`),
#      and HTTP/1.1 client compatibility on the same port.
#
# Run with:
#   python standalone_server.py
#
# Then in another terminal try either:
#   python streaming_client.py  # `StreamingRpcClient` (HTTP/2, all 4 modes)
#   python simple_client.py     # `SimpleRpcClient` (HTTP/1.1 client)

import asyncio
import signal
import time
from collections.abc import AsyncIterable, AsyncIterator, Callable
from dataclasses import dataclass
from typing import Any

from skir import Headers, RpcError, Timestamp
from skir_rpc import (
    RpcServer,
    ServerCallContext,
    ServerInterceptCall,
    ServerStreamWriter,
    using_stream_writer,
)

from skirout import service_skir, user_skir


@dataclass(frozen=True)
class AuthContext:
    """Per-call auth context populated from request headers by `auth_extractor`."""

    caller_name: str


def create_user_rpc_server(*, quiet: bool = False) -> RpcServer[AuthContext]:
    """Builds a configured SkirRPC `RpcServer` with unary and streaming handlers."""
    users: dict[int, user_skir.User] = {}
    watchers: set[Callable[[service_skir.UserAddedEvent], None]] = set()

    def store_user(user: user_skir.User) -> None:
        if user.user_id <= 0:
            raise RpcError(
                "invalid_argument",
                f"Invalid user_id: {user.user_id}",
                detail=service_skir.InvalidUserDetail.serializer.to_json_code(
                    service_skir.InvalidUserDetail(
                        field="user_id",
                        reason="user_id must be a positive integer",
                    )
                ),
            )
        users[user.user_id] = user
        event = service_skir.UserAddedEvent(
            user=user,
            added_at=Timestamp.now(),
        )
        for notify in list(watchers):
            notify(event)

    def extract_auth(headers: Headers, _ctx: ServerCallContext[Any]) -> AuthContext:
        return AuthContext(caller_name=headers.get("x-client-name") or "anonymous")

    server = RpcServer[AuthContext](
        base_path="/myapi",
        response_compression="gzip",
        auth_extractor=extract_auth,
    )

    # Unified interceptor wrapping both unary and streaming RPCs.
    if not quiet:

        async def log_calls(
            call: ServerInterceptCall[Any],
            next_fn: Callable[[AsyncIterable[Any]], AsyncIterable[Any]],
        ) -> AsyncIterator[Any]:
            start = time.perf_counter()
            try:
                async for item in next_fn(call.requests):
                    yield item
            finally:
                elapsed_ms = (time.perf_counter() - start) * 1000.0
                print(
                    f"[{call.context.protocol}] {call.context.method.name} "
                    f"from '{call.context.auth.caller_name}' finished in {elapsed_ms:.1f}ms"
                )

        server.use(log_calls)

    # Report service-specific health (`check_health("users")`, `watch_health("users")`, `/myapi/healthz?service=users`).
    server.set_health_status("users", "SERVING")

    # 1. Unary: AddUser
    async def add_user(
        req: service_skir.AddUserRequest,
        ctx: ServerCallContext[AuthContext],
    ) -> service_skir.AddUserResponse:
        store_user(req.user)
        ctx.response_headers.set("x-handled-by", "rpc-server")
        ctx.response_trailers.set("x-total-users", str(len(users)))
        return service_skir.AddUserResponse.DEFAULT

    server.add_method(service_skir.AddUser, add_user)

    # 2. Unary: GetUser
    async def get_user(
        req: service_skir.GetUserRequest,
        ctx: ServerCallContext[AuthContext],
    ) -> service_skir.GetUserResponse:
        ctx.response_headers.set("x-handled-by", "rpc-server")
        found = users.get(req.user_id)
        return service_skir.GetUserResponse(user=found)

    server.add_method(service_skir.GetUser, get_user)

    # 3. Response-streaming (push-writer style): WatchUsers
    # Uses `using_stream_writer` because live events are pushed from a callback.
    async def watch_users(
        req: service_skir.WatchUsersRequest,
        writer: ServerStreamWriter[service_skir.UserAddedEvent],
        ctx: ServerCallContext[AuthContext],
    ) -> None:
        ctx.response_headers.set("x-stream-mode", "live")
        ctx.flush_response_headers()

        if req.include_existing:
            for existing in list(users.values()):
                await writer.write(
                    service_skir.UserAddedEvent(
                        user=existing,
                        added_at=Timestamp.now(),
                    )
                )

        def on_user_added(event: service_skir.UserAddedEvent) -> None:
            task = asyncio.create_task(writer.write(event))
            task.add_done_callback(
                lambda t: t.exception() if not t.cancelled() else None
            )

        watchers.add(on_user_added)
        try:
            # Keep the stream open until the client cancels or disconnects.
            await ctx.cancelled.wait()
        finally:
            watchers.discard(on_user_added)

    server.add_method(service_skir.WatchUsers, using_stream_writer(watch_users))

    # 4. Request-streaming: BatchAddUsers
    async def batch_add_users(
        requests: AsyncIterable[user_skir.User],
        ctx: ServerCallContext[AuthContext],
    ) -> service_skir.BatchAddUsersSummary:
        added_ids: list[int] = []
        async for user in requests:
            store_user(user)
            added_ids.append(user.user_id)
        ctx.response_trailers.set("x-total-users", str(len(users)))
        return service_skir.BatchAddUsersSummary(
            added_count=len(added_ids),
            user_ids=added_ids,
        )

    server.add_method(service_skir.BatchAddUsers, batch_add_users)

    # 5. Full-duplex bidirectional streaming (`async def` generator style): SupportChat
    async def support_chat(
        messages: AsyncIterable[service_skir.ChatMessage],
        ctx: ServerCallContext[AuthContext],
    ) -> AsyncIterator[service_skir.ChatMessage]:
        yield service_skir.ChatMessage(
            sender="bot",
            text=f"Welcome {ctx.auth.caller_name}! How can I help?",
        )
        async for incoming in messages:
            known_users = len(users)
            yield service_skir.ChatMessage(
                sender="bot",
                text=(
                    f'Echo to {incoming.sender}: "{incoming.text}" '
                    f"(currently {known_users} users stored)"
                ),
            )

    server.add_method(service_skir.SupportChat, support_chat)

    return server


async def main() -> None:
    server = create_user_rpc_server()
    addr = await server.listen(port=8787, host="127.0.0.1")
    print(f"SkirRPC standalone server listening at {addr.url}")
    print(f"  - Skir Studio:  {addr.url}?studio")
    print(f"  - Method list:  {addr.url}?list")
    print(f"  - Health probe: {addr.url}/healthz?service=users")

    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass

    await stop_event.wait()
    print("\nDraining active RPCs and shutting down...")
    await server.shutdown()


if __name__ == "__main__":
    asyncio.run(main())
