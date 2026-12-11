import asyncio
import json
import subprocess
import tempfile
import unittest
import urllib.error
import urllib.request
from collections.abc import AsyncIterable, AsyncIterator
from pathlib import Path
from typing import Any

import skir
from skir import (
    BidiStreamingMethod,
    Headers,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
    ServiceError,
    SimpleRpcClient,
)

from skir_rpc import (
    ClientInterceptCall,
    DnsRecord,
    InterceptedClientStream,
    RetryPolicy,
    RpcServer,
    ServerCallContext,
    ServerInterceptCall,
    ServerStreamWriter,
    StreamingRpcClient,
    TlsClientOptions,
    TlsServerOptions,
    using_stream_writer,
)

STR_SER = skir.primitive_serializer("string")
INT_SER = skir.primitive_serializer("int32")

EchoUnary = Method("EchoUnary", 101, STR_SER, STR_SER, doc="Echoes a single string.")
CountStream = ResponseStreamingMethod(
    "CountStream", 102, INT_SER, INT_SER, doc="Streams integers 0..n-1."
)
SumStream = RequestStreamingMethod(
    "SumStream", 103, INT_SER, INT_SER, doc="Sums streamed integers."
)
ChatBidi = BidiStreamingMethod(
    "ChatBidi", 104, STR_SER, STR_SER, doc="Uppercases streamed strings."
)
WriterStream = ResponseStreamingMethod("WriterStream", 105, INT_SER, STR_SER)
FailMethod = Method("FailMethod", 106, STR_SER, STR_SER)
SlowMethod = ResponseStreamingMethod("SlowMethod", 107, INT_SER, INT_SER)


class _XorCodec:
    name = "x-xor"

    def compress(self, payload: bytes) -> bytes:
        return bytes(b ^ 0x5A for b in payload)

    def decompress(self, payload: bytes, max_output_bytes: int) -> bytes:
        if len(payload) > max_output_bytes:
            raise RpcError("resource_exhausted", "exceeds max")
        return bytes(b ^ 0x5A for b in payload)


class TestRpcEndToEnd(unittest.IsolatedAsyncioTestCase):
    async def test_all_four_rpc_modes_and_push_streams(self) -> None:
        server = RpcServer()
        server.add_method(EchoUnary, lambda s: f"echo:{s}")

        async def count_impl(n: int) -> AsyncIterator[int]:
            for i in range(n):
                yield i

        async def sum_impl(nums: AsyncIterable[int]) -> int:
            total = 0
            async for x in nums:
                total += x
            return total

        async def chat_impl(msgs: AsyncIterable[str]) -> AsyncIterator[str]:
            async for m in msgs:
                yield m.upper()

        async def writer_impl(n: int, writer: ServerStreamWriter[str]) -> None:
            for i in range(n):
                await writer.write(f"item-{i}")
            writer.close()

        server.add_method(CountStream, count_impl)
        server.add_method(SumStream, sum_impl)
        server.add_method(ChatBidi, chat_impl)
        server.add_method(WriterStream, using_stream_writer(writer_impl))

        addr = await server.listen(port=0)
        try:
            async with StreamingRpcClient(addr.url) as client:
                # 1. Unary
                self.assertEqual(await client.invoke_remote(EchoUnary, "hi"), "echo:hi")

                # 2. Response-streaming
                items = [x async for x in client.invoke_remote(CountStream, 5)]
                self.assertEqual(items, [0, 1, 2, 3, 4])

                # 3. Request-streaming (iterable + open_stream)
                self.assertEqual(
                    await client.invoke_remote(SumStream, [10, 20, 30]), 60
                )

                async with client.open_stream(SumStream) as req_call:
                    await req_call.write(7)
                    await req_call.write(8)
                    req_call.end()
                    self.assertEqual(await req_call.response, 15)

                # 4. Bidi-streaming (async iterable + open_stream)
                async def gen_words() -> AsyncIterator[str]:
                    for w in ("alpha", "beta", "gamma"):
                        yield w

                echoed = [w async for w in client.invoke_remote(ChatBidi, gen_words())]
                self.assertEqual(echoed, ["ALPHA", "BETA", "GAMMA"])

                bidi = client.open_stream(ChatBidi)
                await bidi.write("one")
                await bidi.write("two")
                bidi.end()
                bidi_out = [x async for x in bidi]
                self.assertEqual(bidi_out, ["ONE", "TWO"])

                # 5. Server add_method(..., using_stream_writer(...))
                writer_out = [x async for x in client.invoke_remote(WriterStream, 3)]
                self.assertEqual(writer_out, ["item-0", "item-1", "item-2"])
        finally:
            await server.shutdown()

    async def test_simple_rpc_client_compatibility_list_studio_and_health(self) -> None:
        server = RpcServer(base_path="/api/v1")
        server.add_method(
            EchoUnary, lambda req, ctx: f"{req}:{ctx.request_headers.get('x-client')}"
        )
        server.add_method(CountStream, lambda n: range(n))
        server.set_health_status("payments", "SERVING")

        addr = await server.listen(port=0)
        try:
            # 1. SimpleRpcClient sync POST + zero-dep async
            simple = SimpleRpcClient(addr.url, headers={"x-client": "simple-py"})
            loop = asyncio.get_running_loop()
            res_post = await loop.run_in_executor(
                None, lambda: simple.invoke_remote(EchoUnary, "post")
            )
            self.assertEqual(res_post, "post:simple-py")

            res_async = await simple.invoke_remote_async(
                EchoUnary, "async", headers={"x-client": "override"}
            )
            self.assertEqual(res_async, "async:override")

            # 2. ?list reflection & ?studio HTML
            def fetch_url(url: str) -> tuple[int, str]:
                try:
                    with urllib.request.urlopen(url) as resp:
                        return (resp.status, resp.read().decode("utf-8"))
                except urllib.error.HTTPError as e:
                    return (e.code, e.read().decode("utf-8"))

            st_list, body_list = await loop.run_in_executor(
                None, lambda: fetch_url(f"{addr.url}?list")
            )
            self.assertEqual(st_list, 200)
            parsed_list = json.loads(body_list)
            names = {m["method"]: m for m in parsed_list["methods"]}
            self.assertIn("EchoUnary", names)
            self.assertIn("CountStream", names)
            self.assertFalse(names["EchoUnary"]["responseStream"])
            self.assertTrue(names["CountStream"]["responseStream"])
            # Built-in health methods must not pollute ?list
            self.assertNotIn("skir.health.Check", names)

            st_studio, body_studio = await loop.run_in_executor(
                None, lambda: fetch_url(f"{addr.url}?studio")
            )
            self.assertEqual(st_studio, 200)
            self.assertIn("<skir-studio-app>", body_studio)

            # 3. HTTP /healthz and RPC check_health / watch_health
            st_hz, body_hz = await loop.run_in_executor(
                None, lambda: fetch_url(f"{addr.url}/healthz?service=payments")
            )
            self.assertEqual(st_hz, 200)
            self.assertEqual(body_hz, "SERVING")

            async with StreamingRpcClient(addr.url) as client:
                self.assertEqual(await client.check_health("payments"), "SERVING")
                watch = client.watch_health("payments")
                seen: list[str] = []

                async def consume_watch() -> None:
                    async for s in watch:
                        seen.append(s)
                        if len(seen) == 2:
                            break

                watch_task = asyncio.create_task(consume_watch())
                await asyncio.sleep(0.05)
                server.set_health_status("payments", "NOT_SERVING")
                await asyncio.wait_for(watch_task, timeout=2.0)
                self.assertEqual(seen, ["SERVING", "NOT_SERVING"])

                st_hz2, body_hz2 = await loop.run_in_executor(
                    None, lambda: fetch_url(f"{addr.url}/healthz?service=payments")
                )
                self.assertEqual(st_hz2, 503)
                self.assertEqual(body_hz2, "NOT_SERVING")
        finally:
            await server.shutdown()

    async def test_compression_headers_trailers_auth_and_typed_errors(self) -> None:
        xor_codec = _XorCodec()
        logged_errors: list[BaseException] = []

        async def extract_auth(hdrs: Headers, ctx: ServerCallContext[Any]) -> str:
            tok = hdrs.get("authorization")
            if tok == "reject":
                raise RpcError("unauthenticated", "bad token")
            return tok or "anon"

        server = RpcServer[str](
            auth_extractor=extract_auth,
            compression_codecs=[xor_codec],
            min_compression_bytes=16,
            error_logger=lambda info: logged_errors.append(info.error),
        )

        async def echo_handler(msg: str, ctx: ServerCallContext[str]) -> str:
            ctx.response_headers.set("x-server-user", ctx.auth)
            ctx.response_headers.append("x-multi", "h1")
            ctx.response_headers.append("x-multi", "h2")
            ctx.flush_response_headers()
            ctx.response_trailers.set("x-cost", "42")
            return f"[{ctx.auth}] {msg}"

        async def fail_handler(kind: str, ctx: ServerCallContext[str]) -> str:
            ctx.response_trailers.set("x-fail-stage", "handler")
            if kind == "typed":
                raise RpcError(
                    "failed_precondition",
                    "insufficient balance 💰",
                    detail='{"reason":"wallet_locked","code":99}',
                    headers={"x-err-hdr": "e1"},
                )
            if kind == "utf8":
                raise RpcError(
                    "invalid_argument",
                    "bad input",
                    detail='{"reason":"100% invalid 🚀"}',
                )
            if kind == "service":
                raise ServiceError("429: Too Many Requests", "slow down")
            raise RuntimeError("secret db crash")

        server.add_method(EchoUnary, echo_handler)
        server.add_method(FailMethod, fail_handler)

        addr = await server.listen(port=0)
        try:
            for codec_name in ("gzip", "deflate", "br", "x-xor"):
                async with StreamingRpcClient(
                    addr.url,
                    headers=lambda: {"authorization": "Bearer alice"},
                    request_compression=codec_name,
                    min_compression_bytes=16,
                    compression_codecs=[xor_codec],
                ) as client:
                    captured_hdrs: list[Headers] = []
                    captured_trls: list[Headers] = []
                    big_msg = ("payload-" + codec_name + "-") * 40
                    reply = await client.invoke_remote(
                        EchoUnary,
                        big_msg,
                        on_headers=captured_hdrs.append,
                        on_trailers=captured_trls.append,
                    )
                    self.assertEqual(reply, f"[Bearer alice] {big_msg}")
                    self.assertEqual(
                        captured_hdrs[0].get("x-server-user"), "Bearer alice"
                    )
                    self.assertEqual(captured_hdrs[0].get_list("x-multi"), ["h1", "h2"])
                    self.assertEqual(captured_trls[0].get("x-cost"), "42")

            # Structured RpcError detail + merged trailers + HTTP/1.1 skir-detail header
            async with StreamingRpcClient(addr.url) as client:
                with self.assertRaises(RpcError) as err_ctx:
                    await client.invoke_remote(FailMethod, "typed")
                err = err_ctx.exception
                self.assertEqual(err.code, "failed_precondition")
                self.assertEqual(err.message, "insufficient balance 💰")
                self.assertEqual(err.detail, '{"reason":"wallet_locked","code":99}')
                self.assertEqual(err.headers.get("x-fail-stage"), "handler")
                self.assertEqual(err.headers.get("x-err-hdr"), "e1")

                # ServiceError -> RESOURCE_EXHAUSTED (429)
                with self.assertRaises(RpcError) as svc_ctx:
                    await client.invoke_remote(FailMethod, "service")
                self.assertEqual(svc_ctx.exception.code, "resource_exhausted")
                self.assertEqual(svc_ctx.exception.message, "slow down")

                # Unknown error masked by default & logged
                with self.assertRaises(RpcError) as unk_ctx:
                    await client.invoke_remote(FailMethod, "boom")
                self.assertEqual(unk_ctx.exception.code, "internal")
                self.assertEqual(unk_ctx.exception.message, "internal server error")
                self.assertEqual(len(logged_errors), 1)

                # Auth extractor rejection
                with self.assertRaises(RpcError) as auth_ctx:
                    await client.invoke_remote(
                        EchoUnary, "hi", headers={"authorization": "reject"}
                    )
                self.assertEqual(auth_ctx.exception.code, "unauthenticated")

            # HTTP/1.1 SimpleRpcClient receives percent-decoded skir-detail
            simple_client = SimpleRpcClient(addr.url)
            with self.assertRaises(RpcError) as simple_err_ctx:
                await simple_client.invoke_remote_async(FailMethod, "utf8")
            self.assertEqual(simple_err_ctx.exception.code, "invalid_argument")
            self.assertEqual(
                simple_err_ctx.exception.detail, '{"reason":"100% invalid 🚀"}'
            )
        finally:
            await server.shutdown()

    async def test_deadlines_cancellation_cascading_context_retries_and_interceptors(
        self,
    ) -> None:
        server_cancelled = asyncio.Event()
        flaky_attempts = 0
        server_intercept_log: list[str] = []
        client_intercept_log: list[str] = []

        server = RpcServer()

        async def slow_stream(
            count: int, ctx: ServerCallContext[None]
        ) -> AsyncIterator[int]:
            ctx.add_cancel_callback(server_cancelled.set)
            for i in range(count):
                yield i
                await asyncio.sleep(0.2)

        async def flaky_echo(msg: str, ctx: ServerCallContext[None]) -> str:
            nonlocal flaky_attempts
            flaky_attempts += 1
            if flaky_attempts < 3:
                raise RpcError("unavailable", f"transient #{flaky_attempts}")
            return f"ok:{msg}:{ctx.request_headers.get('x-intercept')}"

        def srv_interceptor(
            call: ServerInterceptCall[Any],
            next_fn: Any,
        ) -> AsyncIterable[Any]:
            server_intercept_log.append(call.context.method.name)
            return next_fn(call.requests)

        server.use(srv_interceptor)
        server.add_method(SlowMethod, slow_stream)
        server.add_method(EchoUnary, flaky_echo)

        addr = await server.listen(port=0)
        try:

            def cli_interceptor(
                call: ClientInterceptCall,
                reqs: AsyncIterable[Any],
                next_fn: Any,
            ) -> InterceptedClientStream[Any]:
                client_intercept_log.append(call.method.name)
                return next_fn(call.with_header("x-intercept", "injected"), reqs)

            async with StreamingRpcClient(
                addr.url,
                interceptors=[cli_interceptor],
                retry_policy=RetryPolicy(
                    max_attempts=3,
                    initial_backoff_secs=0.01,
                    max_backoff_secs=0.05,
                ),
            ) as client:
                # 1. Unary retry recovers on attempt 3
                res = await client.invoke_remote(EchoUnary, "retry-me")
                self.assertEqual(res, "ok:retry-me:injected")
                self.assertEqual(flaky_attempts, 3)
                self.assertGreaterEqual(len(client_intercept_log), 3)
                self.assertGreaterEqual(len(server_intercept_log), 3)

                # 2. Early break from async for sends RST_STREAM -> triggers server ctx.cancelled
                got: list[int] = []
                async for item in client.invoke_remote(SlowMethod, 20):
                    got.append(item)
                    if len(got) == 2:
                        break
                self.assertEqual(got, [0, 1])
                await asyncio.wait_for(server_cancelled.wait(), timeout=2.0)

                # 3. Deadline exceeded
                with self.assertRaises(RpcError) as dl_ctx:
                    async for _ in client.invoke_remote(
                        SlowMethod, 20, timeout_secs=0.08
                    ):
                        pass
                self.assertEqual(dl_ctx.exception.code, "deadline_exceeded")

                # 4. Cascading parent_context deadline from frontend server -> backend server
                frontend = RpcServer()

                async def proxy_handler(n: int, ctx: ServerCallContext[None]) -> int:
                    count = 0
                    async for _ in client.invoke_remote(
                        SlowMethod, n, parent_context=ctx
                    ):
                        count += 1
                    return count

                ProxyMethod = Method("ProxyMethod", 201, INT_SER, INT_SER)
                frontend.add_method(ProxyMethod, proxy_handler)
                fe_addr = await frontend.listen(port=0)
                try:
                    async with StreamingRpcClient(fe_addr.url) as fe_client:
                        with self.assertRaises(RpcError) as casc_ctx:
                            await fe_client.invoke_remote(
                                ProxyMethod, 20, timeout_secs=0.08
                            )
                        self.assertEqual(casc_ctx.exception.code, "deadline_exceeded")
                finally:
                    await frontend.shutdown()
        finally:
            await server.shutdown()

    async def test_dns_load_balancing_wait_for_ready_keepalive_and_goaway_drain(
        self,
    ) -> None:
        srv1 = RpcServer()
        srv2 = RpcServer()
        srv1.add_method(EchoUnary, lambda s: f"s1:{s}")
        srv2.add_method(EchoUnary, lambda s: f"s2:{s}")

        in_flight_started = asyncio.Event()
        allow_finish = asyncio.Event()

        async def drainable_stream(n: int) -> AsyncIterator[int]:
            in_flight_started.set()
            yield 1
            await allow_finish.wait()
            yield 2

        srv1.add_method(SlowMethod, drainable_stream)

        a1 = await srv1.listen(port=0)
        a2 = await srv2.listen(port=0)
        try:
            active_records = [
                DnsRecord(address="127.0.0.1", port=a1.port),
                DnsRecord(address="127.0.0.1", port=a2.port),
            ]

            async with StreamingRpcClient(
                "dns:///my-cluster.internal:80",
                dns_resolver=lambda _host: list(active_records),
                load_balancing_policy="round_robin",
                keepalive_interval_secs=0.05,
                keepalive_timeout_secs=1.0,
            ) as client:
                await client.connect()
                self.assertEqual(client.active_session_count, 2)

                # Wait slightly so at least one HTTP/2 PING keepalive round-trip completes
                await asyncio.sleep(0.12)

                seen_backends = set()
                for i in range(6):
                    seen_backends.add(
                        (await client.invoke_remote(EchoUnary, str(i))).split(":")[0]
                    )
                self.assertEqual(seen_backends, {"s1", "s2"})

                # Evict srv2 from DNS -> all calls go to srv1
                active_records[:] = [DnsRecord(address="127.0.0.1", port=a1.port)]
                await client.refresh_dns()
                after_evict = {
                    (await client.invoke_remote(EchoUnary, str(i))).split(":")[0]
                    for i in range(4)
                }
                self.assertEqual(after_evict, {"s1"})

                # Graceful GOAWAY shutdown draining on srv1 while SlowMethod is mid-flight
                collected: list[int] = []

                async def consume_in_flight() -> None:
                    async for x in client.invoke_remote(SlowMethod, 2):
                        collected.append(x)

                stream_task = asyncio.create_task(consume_in_flight())
                await asyncio.wait_for(in_flight_started.wait(), timeout=2.0)

                shutdown_task = asyncio.create_task(
                    srv1.shutdown(grace_period_secs=3.0)
                )
                await asyncio.sleep(0.05)
                allow_finish.set()
                await asyncio.wait_for(stream_task, timeout=2.0)
                await asyncio.wait_for(shutdown_task, timeout=2.0)
                self.assertEqual(collected, [1, 2])

            # wait_for_ready: start client call BEFORE delayed server binds to reserved port
            import socket as _sock

            with _sock.socket(_sock.AF_INET, _sock.SOCK_STREAM) as s:
                s.setsockopt(_sock.SOL_SOCKET, _sock.SO_REUSEADDR, 1)
                s.bind(("127.0.0.1", 0))
                delayed_port = s.getsockname()[1]

            delayed_srv = RpcServer()
            delayed_srv.add_method(EchoUnary, lambda s: f"ready:{s}")

            async def start_delayed() -> None:
                await asyncio.sleep(0.12)
                await delayed_srv.listen(port=delayed_port)

            bg_start = asyncio.create_task(start_delayed())
            try:
                async with StreamingRpcClient(
                    f"http://127.0.0.1:{delayed_port}",
                    wait_for_ready=True,
                ) as wfr_client:
                    out = await wfr_client.invoke_remote(
                        EchoUnary, "hello", timeout_secs=3.0
                    )
                    self.assertEqual(out, "ready:hello")
                await bg_start
            finally:
                await delayed_srv.shutdown()
        finally:
            await srv1.shutdown()
            await srv2.shutdown()

    async def test_mutual_tls_handshake_and_peer_certificate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            # Generate ephemeral self-signed CA, server cert (SAN 127.0.0.1), and client cert
            (p / "ca.ext").write_text(
                "basicConstraints=critical,CA:TRUE\n"
                "keyUsage=critical,keyCertSign,cRLSign\n"
                "subjectKeyIdentifier=hash\n"
            )
            subprocess.run(
                [
                    "openssl",
                    "req",
                    "-x509",
                    "-newkey",
                    "rsa:2048",
                    "-nodes",
                    "-keyout",
                    str(p / "ca.key"),
                    "-out",
                    str(p / "ca.crt"),
                    "-days",
                    "1",
                    "-subj",
                    "/CN=TestCA",
                    "-addext",
                    "basicConstraints=critical,CA:TRUE",
                    "-addext",
                    "keyUsage=critical,keyCertSign,cRLSign",
                    "-addext",
                    "subjectKeyIdentifier=hash",
                ],
                check=True,
                capture_output=True,
            )
            for role, cn, ext in (
                (
                    "server",
                    "localhost",
                    "basicConstraints=CA:FALSE\n"
                    "subjectKeyIdentifier=hash\n"
                    "authorityKeyIdentifier=keyid,issuer\n"
                    "keyUsage=digitalSignature,keyEncipherment\n"
                    "extendedKeyUsage=serverAuth\n"
                    "subjectAltName=DNS:localhost,IP:127.0.0.1\n",
                ),
                (
                    "client",
                    "mtls-alice",
                    "basicConstraints=CA:FALSE\n"
                    "subjectKeyIdentifier=hash\n"
                    "authorityKeyIdentifier=keyid,issuer\n"
                    "keyUsage=digitalSignature\n"
                    "extendedKeyUsage=clientAuth\n",
                ),
            ):
                subprocess.run(
                    [
                        "openssl",
                        "req",
                        "-newkey",
                        "rsa:2048",
                        "-nodes",
                        "-keyout",
                        str(p / f"{role}.key"),
                        "-out",
                        str(p / f"{role}.csr"),
                        "-subj",
                        f"/CN={cn}",
                    ],
                    check=True,
                    capture_output=True,
                )
                (p / f"{role}.ext").write_text(ext)
                subprocess.run(
                    [
                        "openssl",
                        "x509",
                        "-req",
                        "-in",
                        str(p / f"{role}.csr"),
                        "-CA",
                        str(p / "ca.crt"),
                        "-CAkey",
                        str(p / "ca.key"),
                        "-CAcreateserial",
                        "-out",
                        str(p / f"{role}.crt"),
                        "-days",
                        "1",
                        "-extfile",
                        str(p / f"{role}.ext"),
                    ],
                    check=True,
                    capture_output=True,
                )

            server = RpcServer(
                tls=TlsServerOptions(
                    cert=(p / "server.crt").read_bytes(),
                    key=(p / "server.key").read_bytes(),
                    ca=(p / "ca.crt").read_bytes(),
                    require_client_cert=True,
                )
            )

            def whoami(msg: str, ctx: ServerCallContext[None]) -> str:
                cert = ctx.tls_peer_certificate
                assert isinstance(cert, dict)
                subject = dict(x[0] for x in cert.get("subject", ()))
                return f"{subject.get('commonName')}:{msg}"

            server.add_method(EchoUnary, whoami)
            addr = await server.listen(port=0)
            try:
                async with StreamingRpcClient(
                    addr.url,
                    tls=TlsClientOptions(
                        ca=(p / "ca.crt").read_bytes(),
                        cert=(p / "client.crt").read_bytes(),
                        key=(p / "client.key").read_bytes(),
                    ),
                ) as client:
                    res = await client.invoke_remote(EchoUnary, "secure")
                    self.assertEqual(res, "mtls-alice:secure")
            finally:
                await server.shutdown()

    async def test_framed_binary_wire_and_max_nesting_depth(self) -> None:
        import urllib.error
        import urllib.request

        from skir_rpc._framing import FrameDecoder, MessageFrame, encode_envelope_frame

        nested_ser = skir.array_serializer(
            skir.array_serializer(skir.primitive_serializer("int32"))
        )
        deep_ser = skir.array_serializer(nested_ser)
        nested_method = skir.Method(
            name="Nested",
            number=71001,
            request_serializer=nested_ser,
            response_serializer=skir.primitive_serializer("string"),
            doc="",
        )
        deep_method = skir.Method(
            name="Deep",
            number=71002,
            request_serializer=deep_ser,
            response_serializer=skir.primitive_serializer("string"),
            doc="",
        )

        server = RpcServer(max_nesting_depth=2)
        server.add_method(nested_method, lambda req, _ctx: f"n={len(req)}")
        server.add_method(deep_method, lambda req, _ctx: f"d={len(req)}")
        addr = await server.listen(port=0)
        try:
            # 1. Framed call with StreamingRpcClient: at limit succeeds, above limit fails with invalid_argument
            async with StreamingRpcClient(addr.url) as client:
                ok = await client.invoke_remote(nested_method, ((1, 2),))
                self.assertEqual(ok, "n=1")

                with self.assertRaises(RpcError) as err_ctx:
                    await client.invoke_remote(deep_method, (((1,),),))
                self.assertEqual(err_ctx.exception.code, "invalid_argument")

            # 2. Raw HTTP/1.1 framed POST with JSON payload: accepted transparently, response is Skir binary
            json_frame = await encode_envelope_frame(b"[[1,2]]")
            raw_req = urllib.request.Request(
                f"{addr.url}/Nested:71001",
                data=json_frame,
                headers={"content-type": "application/skir"},
                method="POST",
            )

            def do_raw_post(req: urllib.request.Request) -> bytes:
                with urllib.request.urlopen(req) as resp:
                    return resp.read()

            raw_body = await asyncio.to_thread(do_raw_post, raw_req)
            dec = FrameDecoder()
            frames = await dec.push(raw_body)
            dec.finish()
            msg_frames = [f for f in frames if isinstance(f, MessageFrame)]
            self.assertEqual(len(msg_frames), 1)
            self.assertTrue(msg_frames[0].payload.startswith(b"skir"))
            self.assertEqual(
                skir.primitive_serializer("string").from_bytes(msg_frames[0].payload),
                "n=1",
            )

            # 3. HTTP/1.1 unary fallback enforces max_nesting_depth
            def do_simple_post(body: str) -> int:
                r = urllib.request.Request(
                    addr.url,
                    data=body.encode("utf-8"),
                    headers={"content-type": "text/plain; charset=utf-8"},
                    method="POST",
                )
                try:
                    with urllib.request.urlopen(r) as resp:
                        return resp.status
                except urllib.error.HTTPError as e:
                    return e.code

            self.assertEqual(
                await asyncio.to_thread(do_simple_post, "Nested:71001:dense:[[1,2]]"),
                200,
            )
            self.assertEqual(
                await asyncio.to_thread(
                    do_simple_post, '{"method":"Nested","request":[[1,2]]}'
                ),
                200,
            )
            self.assertEqual(
                await asyncio.to_thread(do_simple_post, "Deep:71002:dense:[[[1]]]"),
                400,
            )
            self.assertEqual(
                await asyncio.to_thread(
                    do_simple_post, '{"method":"Deep","request":[[[1]]]}'
                ),
                400,
            )
        finally:
            await server.shutdown()

    async def test_http1_unary_max_receive_message_bytes(self) -> None:
        server: RpcServer[None] = RpcServer(max_receive_message_bytes=64)
        server.add_method(EchoUnary, lambda req: f"echo:{req}")
        addr = await server.listen(0)

        def do_simple_post(body: str) -> tuple[int, str]:
            r = urllib.request.Request(
                addr.url,
                data=body.encode("utf-8"),
                headers={"content-type": "text/plain; charset=utf-8"},
                method="POST",
            )
            try:
                with urllib.request.urlopen(r) as resp:
                    return resp.status, resp.read().decode("utf-8")
            except urllib.error.HTTPError as e:
                return e.code, e.read().decode("utf-8")

        try:
            # Payload within limit succeeds with 200
            status_ok, body_ok = await asyncio.to_thread(
                do_simple_post, 'EchoUnary:101::"hi"'
            )
            self.assertEqual(status_ok, 200)
            self.assertEqual(body_ok, '"echo:hi"')

            # Payload exceeding limit with Content-Length returns 413
            big_body = f'EchoUnary:101::"{"a" * 200}"'
            status_big, _ = await asyncio.to_thread(do_simple_post, big_body)
            self.assertEqual(status_big, 413)

            # Chunked POST exceeding limit returns 413 immediately
            reader, writer = await asyncio.open_connection("127.0.0.1", addr.port)
            try:
                chunk1 = b'EchoUnary:101::"' + (b"b" * 40)
                chunk2 = (b"b" * 40) + b'"'
                raw = (
                    f"POST / HTTP/1.1\r\n"
                    f"Host: 127.0.0.1:{addr.port}\r\n"
                    f"Transfer-Encoding: chunked\r\n"
                    f"Content-Type: text/plain; charset=utf-8\r\n\r\n"
                ).encode("ascii")
                raw += f"{len(chunk1):x}\r\n".encode("ascii") + chunk1 + b"\r\n"
                raw += f"{len(chunk2):x}\r\n".encode("ascii") + chunk2 + b"\r\n"
                raw += b"0\r\n\r\n"
                writer.write(raw)
                await writer.drain()
                status_line = await asyncio.wait_for(reader.readline(), timeout=5.0)
                self.assertIn(b"413", status_line)
            finally:
                writer.close()
                await writer.wait_closed()
        finally:
            await server.shutdown()

    async def test_expose_schema_option(self) -> None:
        loop = asyncio.get_running_loop()

        def fetch_url(url: str) -> tuple[int, str, str]:
            try:
                with urllib.request.urlopen(url) as resp:
                    return (
                        resp.status,
                        resp.headers.get("Content-Type", ""),
                        resp.read().decode("utf-8"),
                    )
            except urllib.error.HTTPError as e:
                return (
                    e.code,
                    e.headers.get("Content-Type", ""),
                    e.read().decode("utf-8"),
                )

        # Default (expose_schema=True): ?list, ?studio, and empty query return 200
        default_server = RpcServer(base_path="/api")
        default_server.add_method(EchoUnary, lambda req: req)
        default_addr = await default_server.listen(port=0)
        try:
            for suffix in ("?list", "?studio", ""):
                st, _, _ = await loop.run_in_executor(
                    None, lambda s=suffix: fetch_url(f"{default_addr.url}{s}")
                )
                self.assertEqual(st, 200)
        finally:
            await default_server.shutdown()

        # Disabled (expose_schema=False): ?list, ?studio, and empty query return 404
        private_server = RpcServer(base_path="/api", expose_schema=False)
        private_server.add_method(EchoUnary, lambda req: req)
        private_addr = await private_server.listen(port=0)
        try:
            for suffix in ("?list", "?studio", ""):
                st, ct, body = await loop.run_in_executor(
                    None, lambda s=suffix: fetch_url(f"{private_addr.url}{s}")
                )
                self.assertEqual(st, 404)
                self.assertEqual(ct, "text/plain; charset=utf-8")
                self.assertEqual(body, "not found")

            # Normal RPC calls still succeed (both HTTP/1.1 simple and HTTP/2 framed)
            simple = SimpleRpcClient(private_addr.url)
            res_simple = await simple.invoke_remote_async(EchoUnary, "hello")
            self.assertEqual(res_simple, "hello")

            async with StreamingRpcClient(private_addr.url) as client:
                res_framed = await client.invoke_remote(EchoUnary, "world")
                self.assertEqual(res_framed, "world")
        finally:
            await private_server.shutdown()


if __name__ == "__main__":
    unittest.main()
