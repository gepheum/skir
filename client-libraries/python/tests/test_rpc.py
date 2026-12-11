import asyncio
import http.server
import threading
import unittest
from urllib.parse import unquote

import skir
from skir import _module_initializer, _spec


class SkirClientRpcTestCase(unittest.TestCase):
    def test_headers_case_insensitive_immutable_and_builder(self) -> None:
        h = skir.Headers({"Authorization": "Bearer tok", "X-Tag": ["alpha", "beta"]})
        self.assertEqual(h["authorization"], "Bearer tok")
        self.assertEqual(h.get("AUTHORIZATION"), "Bearer tok")
        self.assertEqual(h["x-tag"], "alpha, beta")
        self.assertEqual(h.get_list("X-Tag"), ["alpha", "beta"])

        # Direct mutation raises TypeError (immutable Mapping)
        with self.assertRaises(TypeError):
            h["x-tag"] = "mutated"  # type: ignore[index]

        h2 = h.with_appended("x-tag", "gamma")
        self.assertEqual(h2.get_list("x-tag"), ["alpha", "beta", "gamma"])
        self.assertEqual(h.get_list("x-tag"), ["alpha", "beta"])

        h3 = h2.to_builder().set("X-Tag", "replaced").delete("AUTHORIZATION").build()
        self.assertEqual(h3["x-tag"], "replaced")
        self.assertNotIn("authorization", h3)
        self.assertIn("authorization", h2)

    def test_rpc_error_detail_and_runtime_error_inheritance(self) -> None:
        err = skir.RpcError(
            "resource_exhausted",
            "quota exceeded",
            detail='{"limit":100,"subject":"user:42"}',
            headers={"x-retry-after": "5"},
        )

        self.assertIsInstance(err, RuntimeError)
        self.assertEqual(err.code, "resource_exhausted")
        self.assertEqual(err.message, "quota exceeded")
        self.assertEqual(err.detail, '{"limit":100,"subject":"user:42"}')
        self.assertEqual(err.headers["X-Retry-After"], "5")

        # Default detail is empty string; unrecognized runtime code (e.g. "ok") is normalized to "unknown"
        ok_err = skir.RpcError("ok")  # type: ignore[arg-type]
        self.assertEqual(ok_err.code, "unknown")
        self.assertEqual(ok_err.detail, "")

    def test_method_descriptors_and_service_guards(self) -> None:
        str_ser = skir.primitive_serializer("string")
        unary = skir.Method("Echo", 101, str_ser, str_ser, "echo doc")
        resp_stream = skir.ResponseStreamingMethod("Watch", 102, str_ser, str_ser)
        req_stream = skir.RequestStreamingMethod("Upload", 103, str_ser, str_ser)
        bidi_stream = skir.BidiStreamingMethod("Chat", 104, str_ser, str_ser)

        self.assertFalse(unary.request_stream)
        self.assertFalse(unary.response_stream)
        self.assertFalse(resp_stream.request_stream)
        self.assertTrue(resp_stream.response_stream)
        self.assertTrue(req_stream.request_stream)
        self.assertFalse(req_stream.response_stream)
        self.assertTrue(bidi_stream.request_stream)
        self.assertTrue(bidi_stream.response_stream)

        svc = skir.Service[None]()
        with self.assertRaises(TypeError):
            svc.add_method(resp_stream, lambda r: r)  # type: ignore[arg-type]

        # Verify _module_initializer.init_module constructs all 4 method descriptor classes
        ns: dict[str, object] = {}
        _module_initializer.init_module(
            records=(),
            methods=(
                _spec.Method(
                    name="UnaryM",
                    number=1,
                    request_type=_spec.PrimitiveType.STRING,
                    response_type=_spec.PrimitiveType.INT32,
                    doc="unary doc",
                ),
                _spec.Method(
                    name="RespStreamM",
                    number=2,
                    request_type=_spec.PrimitiveType.STRING,
                    response_type=_spec.PrimitiveType.INT32,
                    response_stream=True,
                ),
                _spec.Method(
                    name="ReqStreamM",
                    number=3,
                    request_type=_spec.PrimitiveType.STRING,
                    response_type=_spec.PrimitiveType.INT32,
                    request_stream=True,
                ),
                _spec.Method(
                    name="BidiStreamM",
                    number=4,
                    request_type=_spec.PrimitiveType.STRING,
                    response_type=_spec.PrimitiveType.INT32,
                    request_stream=True,
                    response_stream=True,
                    _var_name="BidiStreamM_",
                ),
            ),
            constants=(),
            globals=ns,
        )
        self.assertIsInstance(ns["UnaryM"], skir.Method)
        self.assertIsInstance(ns["RespStreamM"], skir.ResponseStreamingMethod)
        self.assertIsInstance(ns["ReqStreamM"], skir.RequestStreamingMethod)
        self.assertIsInstance(ns["BidiStreamM_"], skir.BidiStreamingMethod)

    def test_simple_rpc_client_sync_and_async_with_embedded_service(self) -> None:
        str_ser = skir.primitive_serializer("string")
        echo_method = skir.Method("Echo", 1001, str_ser, str_ser, "Echoes string")

        service = skir.Service[skir.Headers]()

        def handle_echo(req: str, req_headers: skir.Headers) -> str:
            if req == "DENY":
                raise skir.RpcError("permission_denied", "not allowed")
            return f"{req_headers.get('x-caller', '?')}:{req}"

        service.add_method(echo_method, handle_echo)

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length).decode("utf-8")
                if body.endswith('"DETAIL_HDR"'):
                    msg = b"rate limited"
                    self.send_response(429)
                    self.send_header("Content-Type", "text/plain; charset=utf-8")
                    self.send_header("Content-Length", str(len(msg)))
                    self.send_header("skir-detail", "quota%20100%25%20%F0%9F%9A%80")
                    self.end_headers()
                    self.wfile.write(msg)
                    return
                raw = service.handle_request(body, skir.Headers(self.headers.items()))
                data = raw.data.encode("utf-8")
                self.send_response(raw.status_code)
                self.send_header("Content-Type", raw.content_type)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("X-Server", "py-http1")
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self) -> None:
                _, _, query = self.path.partition("?")
                body = unquote(query)
                raw = service.handle_request(body, skir.Headers(self.headers.items()))
                data = raw.data.encode("utf-8")
                self.send_response(raw.status_code)
                self.send_header("Content-Type", raw.content_type)
                self.send_header("Content-Length", str(len(data)))
                self.send_header("X-Server", "py-http1")
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, format: str, *args: object) -> None:
                pass

        httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = httpd.server_address[1]
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()

        try:
            url = f"http://127.0.0.1:{port}/api"
            client = skir.SimpleRpcClient(
                url,
                headers={"x-caller": "default-caller"},
            )
            self.assertIs(skir.ServiceClient, skir.SimpleRpcClient)

            # 1. Sync POST + on_headers + per-call header override
            captured_hdrs = skir.Headers.empty()

            def on_hdr(h: skir.Headers) -> None:
                nonlocal captured_hdrs
                captured_hdrs = h

            res = client.invoke_remote(
                echo_method,
                "hello",
                headers={"X-Caller": "override-sync"},
                on_headers=on_hdr,
            )
            self.assertEqual(res, "override-sync:hello")
            self.assertEqual(captured_hdrs.get("x-server"), "py-http1")

            # 2. Sync POST using client default headers
            res_default = client.invoke_remote(echo_method, "via-default")
            self.assertEqual(res_default, "default-caller:via-default")

            # 3. Error mapped to RpcError (also catchable as RuntimeError)
            with self.assertRaises(skir.RpcError) as ctx:
                client.invoke_remote(echo_method, "DENY")
            self.assertEqual(ctx.exception.code, "permission_denied")
            self.assertIn("not allowed", ctx.exception.message)
            self.assertEqual(ctx.exception.detail, "")

            # 3b. skir-detail header percent-decoded into RpcError.detail
            with self.assertRaises(skir.RpcError) as detail_ctx:
                client.invoke_remote(echo_method, "DETAIL_HDR")
            self.assertEqual(detail_ctx.exception.code, "resource_exhausted")
            self.assertEqual(detail_ctx.exception.detail, "quota 100% 🚀")

            # 4. Zero-dependency async POST + legacy aiohttp session form
            async def run_async_checks() -> None:
                async_client = skir.SimpleRpcClient(
                    url,
                    headers=lambda _m: self._async_headers(),
                )
                r1 = await async_client.invoke_remote_async(echo_method, "async-post")
                self.assertEqual(r1, "async-provider:async-post")

                r2 = await async_client.invoke_remote_async(
                    echo_method,
                    "async-override",
                    headers={"x-caller": "async-override"},
                )
                self.assertEqual(r2, "async-override:async-override")

                # Duck-typed legacy aiohttp session (works with zero 3rd-party packages)
                class _FakeAioResp:
                    def __init__(
                        self, status: int, hdrs: dict[str, str], body: str
                    ) -> None:
                        self.status = status
                        self.headers = hdrs
                        self._body = body

                    async def text(
                        self, encoding: str = "utf-8", errors: str = "strict"
                    ) -> str:
                        return self._body

                    async def __aenter__(self) -> "_FakeAioResp":
                        return self

                    async def __aexit__(self, *_: object) -> None:
                        pass

                class _FakeAioSession:
                    def post(
                        self,
                        post_url: str,
                        *,
                        data: str | bytes,
                        headers: dict[str, str],
                    ) -> _FakeAioResp:
                        raw_str = (
                            data.decode("utf-8") if isinstance(data, bytes) else data
                        )
                        resp = service.handle_request(raw_str, skir.Headers(headers))
                        return _FakeAioResp(
                            resp.status_code,
                            {"content-type": resp.content_type},
                            resp.data,
                        )

                r_fake = await client.invoke_remote_async(
                    _FakeAioSession(),
                    echo_method,
                    "legacy-duck",
                    {"x-caller": "duck"},
                )
                self.assertEqual(r_fake, "duck:legacy-duck")

                try:
                    import aiohttp  # type: ignore[import-not-found]
                except ImportError:
                    aiohttp = None

                if aiohttp is not None:
                    async with aiohttp.ClientSession() as session:
                        r3 = await client.invoke_remote_async(
                            session,
                            echo_method,
                            "legacy-aiohttp",
                            {"x-caller": "aio"},
                        )
                        self.assertEqual(r3, "aio:legacy-aiohttp")

            asyncio.run(run_async_checks())
        finally:
            httpd.shutdown()
            httpd.server_close()

    @staticmethod
    async def _async_headers() -> skir.HeadersInit:
        await asyncio.sleep(0)
        return {"x-caller": "async-provider"}

    def test_service_max_nesting_depth(self) -> None:
        nested_ser = skir.array_serializer(
            skir.array_serializer(skir.primitive_serializer("int32"))
        )
        nested_method = skir.Method(
            name="Nested",
            number=70001,
            request_serializer=nested_ser,
            response_serializer=skir.primitive_serializer("int32"),
            doc="",
        )

        service = skir.Service[None]()
        service.options.max_nesting_depth = 2
        service.add_method(nested_method, lambda req: sum(len(x) for x in req))

        # At limit (depth 2: [[1, 2]]): accepted for both colon-separated and JSON object
        r_ok_colon = service.handle_request("Nested:70001:dense:[[1,2]]", None)
        self.assertEqual(r_ok_colon.status_code, 200)
        self.assertEqual(r_ok_colon.data, "2")

        r_ok_json = service.handle_request(
            '{"method":"Nested","request":[[1,2]]}', None
        )
        self.assertEqual(r_ok_json.status_code, 200)
        self.assertEqual(r_ok_json.data, "2")

        # Above limit (depth 3: [[[1]]]): rejected with 400
        deep_ser = skir.array_serializer(nested_ser)
        deep_method = skir.Method(
            name="Deep",
            number=70002,
            request_serializer=deep_ser,
            response_serializer=skir.primitive_serializer("int32"),
            doc="",
        )
        service.add_method(deep_method, lambda req: len(req))

        r_bad_colon = service.handle_request("Deep:70002:dense:[[[1]]]", None)
        self.assertEqual(r_bad_colon.status_code, 400)

        r_bad_json = service.handle_request('{"method":"Deep","request":[[[1]]]}', None)
        self.assertEqual(r_bad_json.status_code, 400)

        # Also verify ServiceAsync
        async_service = skir.ServiceAsync[None]()
        async_service.options.max_nesting_depth = 2
        async_service.add_method(nested_method, lambda req: sum(len(x) for x in req))
        async_service.add_method(deep_method, lambda req: len(req))

        async def run_async() -> None:
            ok1 = await async_service.handle_request("Nested:70001:dense:[[1,2]]", None)
            self.assertEqual(ok1.status_code, 200)
            bad1 = await async_service.handle_request("Deep:70002:dense:[[[1]]]", None)
            self.assertEqual(bad1.status_code, 400)
            bad2 = await async_service.handle_request(
                '{"method":"Deep","request":[[[1]]]}', None
            )
            self.assertEqual(bad2.status_code, 400)

        asyncio.run(run_async())

    def test_expose_schema_option(self) -> None:
        str_ser = skir.primitive_serializer("string")
        echo_method = skir.Method("Echo", 70101, str_ser, str_ser, "Echoes string")

        # Default (expose_schema=True): list, studio, and empty query return 200
        default_service = skir.Service[None]()
        self.assertTrue(default_service.options.expose_schema)
        default_service.add_method(echo_method, lambda req: req)
        self.assertEqual(default_service.handle_request("list", None).status_code, 200)
        self.assertEqual(
            default_service.handle_request("studio", None).status_code, 200
        )
        self.assertEqual(default_service.handle_request("", None).status_code, 200)

        # Disabled (expose_schema=False): list, studio, and empty query return 404
        private_service = skir.Service[None]()
        private_service.options.expose_schema = False
        private_service.add_method(echo_method, lambda req: req)

        for query in ("list", "studio", ""):
            resp = private_service.handle_request(query, None)
            self.assertEqual(resp.status_code, 404)
            self.assertEqual(resp.content_type, "text/plain; charset=utf-8")
            self.assertEqual(resp.data, "not found")

        # Normal RPC call still succeeds
        rpc_resp = private_service.handle_request('Echo:70101:dense:"hi"', None)
        self.assertEqual(rpc_resp.status_code, 200)
        self.assertEqual(rpc_resp.data, '"hi"')

        # Also verify ServiceAsync
        async_service = skir.ServiceAsync[None]()
        async_service.options.expose_schema = False
        async_service.add_method(echo_method, lambda req: req)

        async def run_async() -> None:
            for query in ("list", "studio", ""):
                resp = await async_service.handle_request(query, None)
                self.assertEqual(resp.status_code, 404)
                self.assertEqual(resp.content_type, "text/plain; charset=utf-8")
                self.assertEqual(resp.data, "not found")
            rpc_resp_async = await async_service.handle_request(
                'Echo:70101:dense:"hi"', None
            )
            self.assertEqual(rpc_resp_async.status_code, 200)
            self.assertEqual(rpc_resp_async.data, '"hi"')

        asyncio.run(run_async())


if __name__ == "__main__":
    unittest.main()
