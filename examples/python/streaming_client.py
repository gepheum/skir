# Python HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir-rpc`).
#
# Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection using
# generated descriptors from `skirout.service_skir`:
#   1. Built-in health check (`check_health`)
#   2. Unary RPCs (`AddUser`, `GetUser`) with headers, timeouts, and
#      `on_headers` / `on_trailers` callbacks
#   3. Structured `RpcError` handling + JSON `InvalidUserDetail` decoding
#   4. Request-streaming RPC (`BatchAddUsers`) via both `invoke_remote` and `open_stream`
#   5. Real-time response-streaming RPC (`WatchUsers`) with automatic
#      cancellation when breaking out of `async for`
#   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `open_stream`
#
# Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
#   python standalone_server.py
#
# Then run:
#   python streaming_client.py

import asyncio

from skir import Headers
from skir_rpc import RpcError, StreamingRpcClient

from skirout import service_skir, user_skir


async def run_streaming_client_demo(
    service_url: str = "http://127.0.0.1:8787/myapi",
) -> None:
    async with StreamingRpcClient(
        service_url,
        headers={"x-client-name": "python-h2-client"},
        request_compression="gzip",
        default_timeout_secs=5.0,
    ) as client:
        # 1. Built-in health check
        health = await client.check_health("users")
        print(f"1. Health status of 'users': {health}")

        # 2. Unary RPCs with response headers & trailers
        total_users_trailer = "?"

        def on_headers(headers: Headers) -> None:
            handled_by = headers.get("x-handled-by") or "?"
            print(f"2. AddUser handled by: {handled_by}")

        def on_trailers(trailers: Headers) -> None:
            nonlocal total_users_trailer
            total_users_trailer = trailers.get("x-total-users") or "?"

        await client.invoke_remote(
            service_skir.AddUser,
            service_skir.AddUserRequest(user=user_skir.TARZAN),
            on_headers=on_headers,
            on_trailers=on_trailers,
        )
        fetched = await client.invoke_remote(
            service_skir.GetUser,
            service_skir.GetUserRequest(user_id=user_skir.TARZAN.user_id),
        )
        fetched_name = fetched.user.name if fetched.user else None
        print(
            f"   Retrieved user: {fetched_name} "
            f"(total users trailer: {total_users_trailer})"
        )

        # 3. Structured `RpcError` with JSON detail payload
        try:
            await client.invoke_remote(
                service_skir.AddUser,
                service_skir.AddUserRequest(
                    user=user_skir.User.partial(user_id=0, name="Invalid")
                ),
            )
        except RpcError as err:
            if err.code == "invalid_argument":
                detail = (
                    service_skir.InvalidUserDetail.serializer.from_json_code(err.detail)
                    if err.detail
                    else None
                )
                field = detail.field if detail else None
                reason = detail.reason if detail else None
                print(
                    f'3. Caught expected {err.code}: "{err.message}" -> '
                    f"detail: field='{field}', reason='{reason}'"
                )
            else:
                raise

        # 4. Request-streaming RPC (`BatchAddUsers`)
        # Option A: pass an Iterable or AsyncIterable directly to `client.invoke_remote`
        summary1 = await client.invoke_remote(
            service_skir.BatchAddUsers,
            [
                user_skir.User.partial(user_id=10, name="Jane Porter"),
                user_skir.User.partial(user_id=11, name="Professor Porter"),
            ],
        )
        ids1 = ", ".join(str(uid) for uid in summary1.user_ids)
        print(
            f"4a. BatchAddUsers (iterable): added {summary1.added_count} users ({ids1})"
        )

        # Option B: push messages imperatively with `client.open_stream`
        upload = client.open_stream(service_skir.BatchAddUsers)
        await upload.write(user_skir.User.partial(user_id=12, name="Kala"))
        await upload.write(user_skir.User.partial(user_id=13, name="Terk"))
        upload.end()
        summary2 = await upload.response
        ids2 = ", ".join(str(uid) for uid in summary2.user_ids)
        print(
            f"4b. BatchAddUsers (open_stream): added {summary2.added_count} users ({ids2})"
        )

        # 5. Response-streaming RPC (`WatchUsers`)
        # Subscribe to live updates (excluding existing users), then add a new user
        # once the stream is ready (`await watch_call.headers`).
        watch_call = client.invoke_remote(
            service_skir.WatchUsers,
            service_skir.WatchUsersRequest(include_existing=False),
        )
        await watch_call.headers

        # Trigger a live user insertion concurrently
        async def add_live_user() -> None:
            await client.invoke_remote(
                service_skir.AddUser,
                service_skir.AddUserRequest(
                    user=user_skir.User.partial(user_id=99, name="Tantor")
                ),
            )

        insert_task = asyncio.create_task(add_live_user())

        async for event in watch_call:
            added_iso = event.added_at.to_datetime_or_limit().isoformat()
            print(
                f"5. WatchUsers live event: user #{event.user.user_id} "
                f"({event.user.name}) added at {added_iso}"
            )
            # Breaking out of `async for` automatically cancels the HTTP/2 stream!
            break

        await insert_task

        # 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
        chat = client.open_stream(service_skir.SupportChat)
        outgoing_messages = ["Hi there!", "Are my users saved?"]
        out_idx = 0

        async for reply in chat:
            print(f"6. SupportChat [{reply.sender}]: {reply.text}")
            if out_idx < len(outgoing_messages):
                text = outgoing_messages[out_idx]
                out_idx += 1
                await chat.write(service_skir.ChatMessage(sender="alice", text=text))
            else:
                chat.end()


if __name__ == "__main__":
    asyncio.run(run_streaming_client_demo())
