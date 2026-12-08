# End-to-end unit tests covering embedded `Service` / `ServiceAsync`,
# standalone `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient`.

import asyncio
import contextlib
import io
import unittest

from skir import Headers, RpcError, Service, ServiceAsync, SimpleRpcClient
from skir_rpc import StreamingRpcClient

import embedded_service_fastapi
import embedded_service_flask
import embedded_service_litestar
from simple_client import run_simple_client_demo
from skirout import service_skir, user_skir
from standalone_server import create_user_rpc_server
from streaming_client import run_streaming_client_demo


class SkirRpcExampleTests(unittest.IsolatedAsyncioTestCase):
    async def test_embedded_service_and_service_async_dispatch(self) -> None:
        users: dict[int, user_skir.User] = {}

        def add_sync(req: service_skir.AddUserRequest) -> service_skir.AddUserResponse:
            users[req.user.user_id] = req.user
            return service_skir.AddUserResponse.DEFAULT

        def get_sync(req: service_skir.GetUserRequest) -> service_skir.GetUserResponse:
            return service_skir.GetUserResponse(user=users.get(req.user_id))

        sync_service = Service[None]()
        sync_service.add_method(service_skir.AddUser, add_sync)
        sync_service.add_method(service_skir.GetUser, get_sync)

        add_body = ":".join(
            [
                service_skir.AddUser.name,
                str(service_skir.AddUser.number),
                "",
                service_skir.AddUser.request_serializer.to_json_code(
                    service_skir.AddUserRequest(user=user_skir.TARZAN)
                ),
            ]
        )
        add_raw = sync_service.handle_request(add_body, None)
        self.assertEqual(add_raw.status_code, 200)

        async def get_async(
            req: service_skir.GetUserRequest,
        ) -> service_skir.GetUserResponse:
            return service_skir.GetUserResponse(user=users.get(req.user_id))

        async_service = ServiceAsync[None]()
        async_service.add_method(service_skir.GetUser, get_async)

        get_body = ":".join(
            [
                service_skir.GetUser.name,
                str(service_skir.GetUser.number),
                "",
                service_skir.GetUser.request_serializer.to_json_code(
                    service_skir.GetUserRequest(user_id=user_skir.TARZAN.user_id)
                ),
            ]
        )
        get_raw = await async_service.handle_request(get_body, None)
        self.assertEqual(get_raw.status_code, 200)
        decoded = service_skir.GetUser.response_serializer.from_json_code(get_raw.data)
        self.assertIsNotNone(decoded.user)
        assert decoded.user is not None
        self.assertEqual(decoded.user.name, "Tarzan")

    async def test_streaming_and_simple_clients_against_standalone_server(self) -> None:
        server = create_user_rpc_server(quiet=True)
        addr = await server.listen(port=0, host="127.0.0.1")
        streaming_client = StreamingRpcClient(
            addr.url,
            headers={"x-client-name": "unittest-h2"},
            request_compression="gzip",
        )
        simple_client = SimpleRpcClient(
            addr.url,
            headers={"x-client-name": "unittest-simple"},
        )

        try:
            # 1. Health check
            self.assertEqual(await streaming_client.check_health("users"), "SERVING")

            # 2. Unary + on_headers / on_trailers
            handled_by = ""
            total_users = ""

            def capture_headers(h: Headers) -> None:
                nonlocal handled_by
                handled_by = h.get("x-handled-by") or ""

            def capture_trailers(t: Headers) -> None:
                nonlocal total_users
                total_users = t.get("x-total-users") or ""

            await streaming_client.invoke_remote(
                service_skir.AddUser,
                service_skir.AddUserRequest(user=user_skir.TARZAN),
                on_headers=capture_headers,
                on_trailers=capture_trailers,
            )
            self.assertEqual(handled_by, "rpc-server")
            self.assertEqual(total_users, "1")

            # 3. `SimpleRpcClient` calling the same `RpcServer` (async POST & GET)
            await simple_client.invoke_remote_async(
                service_skir.AddUser,
                service_skir.AddUserRequest(
                    user=user_skir.User.partial(user_id=7, name="Jane")
                ),
            )
            from_simple_get = await simple_client.invoke_remote_async(
                service_skir.GetUser,
                service_skir.GetUserRequest(user_id=7),
                http_method="GET",
            )
            self.assertIsNotNone(from_simple_get.user)
            assert from_simple_get.user is not None
            self.assertEqual(from_simple_get.user.name, "Jane")

            # 4. Typed `RpcError` detail
            with self.assertRaises(RpcError) as ctx:
                await streaming_client.invoke_remote(
                    service_skir.AddUser,
                    service_skir.AddUserRequest(
                        user=user_skir.User.partial(user_id=0, name="Invalid")
                    ),
                )
            self.assertEqual(ctx.exception.code, "invalid_argument")
            detail = ctx.exception.get_detail(service_skir.InvalidUserDetail.serializer)
            self.assertIsNotNone(detail)
            assert detail is not None
            self.assertEqual(detail.field, "user_id")

            # 5. Request-streaming (`BatchAddUsers`)
            batch_summary = await streaming_client.invoke_remote(
                service_skir.BatchAddUsers,
                [
                    user_skir.User.partial(user_id=20, name="Kala"),
                    user_skir.User.partial(user_id=21, name="Terk"),
                ],
            )
            self.assertEqual(batch_summary.added_count, 2)
            self.assertEqual(list(batch_summary.user_ids), [20, 21])

            # 6. Response-streaming (`WatchUsers`)
            live_stream = streaming_client.invoke_remote(
                service_skir.WatchUsers,
                service_skir.WatchUsersRequest(include_existing=False),
            )
            await live_stream.headers

            async def add_live_user() -> None:
                await streaming_client.invoke_remote(
                    service_skir.AddUser,
                    service_skir.AddUserRequest(
                        user=user_skir.User.partial(user_id=88, name="Tantor")
                    ),
                )

            add_task = asyncio.create_task(add_live_user())

            streamed_name = ""
            async for ev in live_stream:
                streamed_name = ev.user.name
                break
            await add_task
            self.assertEqual(streamed_name, "Tantor")

            # 7. Full-duplex bidirectional streaming (`SupportChat`)
            chat = streaming_client.open_stream(service_skir.SupportChat)
            replies: list[str] = []
            sent = False
            async for msg in chat:
                replies.append(msg.text)
                if not sent:
                    sent = True
                    await chat.write(
                        service_skir.ChatMessage(sender="tester", text="ping")
                    )
                else:
                    chat.end()
            self.assertEqual(len(replies), 2)
            self.assertIn("Welcome unittest-h2!", replies[0])
            self.assertIn('Echo to tester: "ping"', replies[1])
        finally:
            await streaming_client.close()
            await server.shutdown(grace_period_secs=0.2)

    async def test_demo_scripts_and_embedded_framework_apps(self) -> None:
        # Verify Flask, FastAPI, and Litestar apps instantiate and route cleanly
        flask_client = embedded_service_flask.create_flask_app().test_client()
        add_body = ":".join(
            [
                service_skir.AddUser.name,
                str(service_skir.AddUser.number),
                "",
                service_skir.AddUser.request_serializer.to_json_code(
                    service_skir.AddUserRequest(user=user_skir.TARZAN)
                ),
            ]
        )
        flask_resp = flask_client.post("/myapi", data=add_body)
        self.assertEqual(flask_resp.status_code, 200)
        self.assertIsNotNone(embedded_service_fastapi.app)
        self.assertIsNotNone(embedded_service_litestar.app)

        # Execute both `streaming_client.py` and `simple_client.py` demo entrypoints
        server = create_user_rpc_server(quiet=True)
        addr = await server.listen(port=0, host="127.0.0.1")
        buf = io.StringIO()
        try:
            with contextlib.redirect_stdout(buf):
                await run_streaming_client_demo(addr.url)
                await asyncio.to_thread(run_simple_client_demo, addr.url)
            out = buf.getvalue()
            self.assertIn("1. Health status of 'users': SERVING", out)
            self.assertIn("6. SupportChat [bot]:", out)
            self.assertIn("Found user:", out)
        finally:
            await server.shutdown(grace_period_secs=0.2)


if __name__ == "__main__":
    unittest.main()
