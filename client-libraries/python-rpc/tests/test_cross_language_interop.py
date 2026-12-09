import asyncio
import http.server
import shutil
import threading
import unittest
import urllib.parse
from collections.abc import AsyncIterable, AsyncIterator
from pathlib import Path
from typing import Any

import skir
from skir import (
    BidiStreamingMethod,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
    Service,
    SimpleRpcClient,
    _,
    _module_initializer,
    _spec,
)

from skir_rpc import RpcServer, ServerCallContext, StreamingRpcClient

REPO_ROOT = Path(__file__).resolve().parents[3]
NODE_BIN = shutil.which("node")
TS_DIST_EXISTS = (
    REPO_ROOT / "client-libraries" / "typescript-rpc" / "dist" / "esm" / "index.js"
).exists()


# Define a real Skir struct `full_name.skir:FullName` matching TypeScript's schema
class FullName:
    def __init__(_self, *, first_name: str, last_name: str) -> None: ...
    @property
    def first_name(self) -> str: ...
    @property
    def last_name(self) -> str: ...

    serializer: skir.Serializer["FullName"] = _


_module_initializer.init_module(
    records=(
        _spec.Struct(
            id="full_name.skir:FullName",
            doc="Full name of a person.",
            fields=(
                _spec.Field(
                    name="first_name",
                    number=0,
                    type=_spec.PrimitiveType.STRING,
                ),
                _spec.Field(
                    name="last_name",
                    number=1,
                    type=_spec.PrimitiveType.STRING,
                ),
            ),
        ),
    ),
    methods=(),
    constants=(),
    globals=globals(),
)

STR_SER = skir.primitive_serializer("string")
INT_SER = skir.primitive_serializer("int32")
STR_ARR_SER = skir.array_serializer(STR_SER)

EchoUnary = Method("EchoUnary", 501, STR_SER, STR_SER, doc="Cross-lang unary echo")
CountStream = ResponseStreamingMethod(
    "CountStream", 502, INT_SER, INT_SER, doc="Cross-lang response stream"
)
SumStream = RequestStreamingMethod(
    "SumStream", 503, INT_SER, INT_SER, doc="Cross-lang request stream"
)
ChatBidi = BidiStreamingMethod(
    "ChatBidi", 504, STR_SER, STR_SER, doc="Cross-lang bidi stream"
)
FailDetailed = Method("FailDetailed", 505, STR_SER, STR_SER)
InfiniteTicks = ResponseStreamingMethod("InfiniteTicks", 506, INT_SER, INT_SER)
GreetPerson = Method("GreetPerson", 507, FullName.serializer, FullName.serializer)


_TS_PREAMBLE = r"""
import http from "node:http";
import {
  _FrozenBase,
  _initModuleClasses,
  arraySerializer,
  primitiveSerializer,
  RpcError,
  Service,
  SimpleRpcClient,
} from "skir-client";
import { RpcServer, StreamingRpcClient, WebStreamingRpcClient } from "skir-rpc";

class FullName extends _FrozenBase {}
_initModuleClasses("full_name.skir", [
  {
    kind: "struct",
    ctor: FullName,
    initFn: (target, init) => {
      target.firstName = init.firstName ?? "";
      target.lastName = init.lastName ?? "";
    },
    name: "FullName",
    fields: [
      { name: "first_name", property: "firstName", number: 0, type: { kind: "primitive", primitive: "string" } },
      { name: "last_name", property: "lastName", number: 1, type: { kind: "primitive", primitive: "string" } },
    ],
  },
]);

const STR = primitiveSerializer("string");
const INT = primitiveSerializer("int32");
const STR_ARR = arraySerializer(STR);

const EchoUnary = { name: "EchoUnary", number: 501, requestSerializer: STR, responseSerializer: STR };
const CountStream = {
  name: "CountStream", number: 502, requestStream: false, responseStream: true,
  requestSerializer: INT, responseSerializer: INT,
};
const SumStream = {
  name: "SumStream", number: 503, requestStream: true, responseStream: false,
  requestSerializer: INT, responseSerializer: INT,
};
const ChatBidi = {
  name: "ChatBidi", number: 504, requestStream: true, responseStream: true,
  requestSerializer: STR, responseSerializer: STR,
};
const FailDetailed = { name: "FailDetailed", number: 505, requestSerializer: STR, responseSerializer: STR };
const InfiniteTicks = {
  name: "InfiniteTicks", number: 506, requestStream: false, responseStream: true,
  requestSerializer: INT, responseSerializer: INT,
};
const GreetPerson = {
  name: "GreetPerson", number: 507,
  requestSerializer: FullName.serializer, responseSerializer: FullName.serializer,
};
"""


_TS_SERVER_SCRIPT = (
    _TS_PREAMBLE
    + r"""
let lastStreamCancelled = false;

const server = new RpcServer({ minCompressionBytes: 16 });
server.setHealthStatus("interop", "SERVING");

server.addMethod(EchoUnary, async (req, ctx) => {
  const tag = ctx.requestHeaders.get("x-from-py") ?? "none";
  ctx.responseHeaders.set("x-from-ts-hdr", `hdr:${tag}`);
  ctx.responseTrailers.set("x-from-ts-trl", `trl:${tag}`);
  return req === "check_cancel" ? String(lastStreamCancelled) : `ts-echo:${req}:${tag}`;
});

server.addMethod(GreetPerson, async (person) => {
  return FullName.create({
    firstName: person.firstName.toUpperCase(),
    lastName: person.lastName.toUpperCase(),
  });
});

server.addMethod(CountStream, async function* (n, ctx) {
  ctx.responseHeaders.set("x-stream-hdr", "count-ts");
  ctx.responseTrailers.set("x-stream-trl", `total:${n}`);
  for (let i = 0; i < n; i++) {
    yield i * 10;
  }
});

server.addMethod(SumStream, async (reqs) => {
  let acc = 0;
  for await (const x of reqs) {
    acc += x;
  }
  return acc;
});

server.addMethod(ChatBidi, async function* (reqs) {
  for await (const msg of reqs) {
    yield `ts:${msg.toUpperCase()}`;
  }
});

server.addMethod(FailDetailed, async (req, ctx) => {
  ctx.responseTrailers.set("x-ts-err-trl", "t1");
  throw new RpcError("resource_exhausted", `ts quota 100% full 🚀 (${req})`)
    .withDetail(STR, "rate_limited")
    .withDetail(STR_ARR, ["bucket_a", "bucket_b"])
    .withDetail(INT, 429)
    .withDetail(FullName.serializer, FullName.create({ firstName: "Ada", lastName: "Lovelace" }));
});

server.addMethod(InfiniteTicks, async function* (_start, ctx) {
  ctx.signal.addEventListener("abort", () => {
    lastStreamCancelled = true;
  }, { once: true });
  let i = 0;
  while (!ctx.signal.aborted) {
    yield i++;
    await new Promise((r) => setTimeout(r, 40));
  }
});

// Also start an HTTP/1.1 embedded `Service` instance
const embedded = new Service();
embedded.addMethod(GreetPerson, async (p) =>
  FullName.create({ firstName: `h1:${p.firstName}`, lastName: `h1:${p.lastName}` })
);
const h1Server = http.createServer(async (req, res) => {
  const rawUrl = req.url ?? "/";
  const qIdx = rawUrl.indexOf("?");
  let body = "";
  if (req.method === "GET") {
    body = qIdx >= 0 ? decodeURIComponent(rawUrl.slice(qIdx + 1)) : "";
  } else {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    body = Buffer.concat(chunks).toString("utf8");
  }
  const raw = await embedded.handleRequest(body, req);
  res.writeHead(raw.statusCode, { "content-type": raw.contentType });
  res.end(raw.data);
});
await new Promise((resolve) => h1Server.listen(0, "127.0.0.1", resolve));
const h1Port = h1Server.address().port;

const addr = await server.listen({ port: 0, host: "127.0.0.1" });
process.stdout.write(`READY ${addr.url} http://127.0.0.1:${h1Port}/\n`);

process.stdin.resume();
process.stdin.on("end", async () => {
  h1Server.close();
  await server.shutdown({ gracePeriodMs: 1000 });
  process.exit(0);
});
"""
)


_TS_CLIENT_SCRIPT = (
    _TS_PREAMBLE
    + r"""
import assert from "node:assert/strict";

const url = process.env.PY_SERVER_URL;
const h1Url = process.env.PY_H1_SERVICE_URL;
assert.ok(url, "Missing PY_SERVER_URL");
assert.ok(h1Url, "Missing PY_H1_SERVICE_URL");

// 1. TypeScript StreamingRpcClient -> Python RpcServer (HTTP/2)
for (const codec of ["identity", "gzip", "br"]) {
  const client = new StreamingRpcClient(url, {
    requestCompression: codec === "identity" ? undefined : codec,
    minCompressionBytes: 16,
    headers: { "x-from-ts": `h2-${codec}` },
  });
  try {
    let seenHdr = "";
    let seenTrl = "";
    const bigPayload = `hello-from-ts-${codec}-`.repeat(10);
    const unaryOut = await client.invokeRemote(EchoUnary, bigPayload, {
      onHeaders: (h) => { seenHdr = h.get("x-from-py-hdr") ?? ""; },
      onTrailers: (t) => { seenTrl = t.get("x-from-py-trl") ?? ""; },
    });
    assert.equal(unaryOut, `py-echo:${bigPayload}:h2-${codec}`);
    assert.equal(seenHdr, `hdr:h2-${codec}`);
    assert.equal(seenTrl, `trl:h2-${codec}`);

    // Generated Struct RPC
    const greeted = await client.invokeRemote(
      GreetPerson,
      FullName.create({ firstName: "Grace", lastName: "Hopper" }),
    );
    assert.equal(greeted.firstName, "GRACE");
    assert.equal(greeted.lastName, "HOPPER");

    // Response-streaming
    const streamCall = client.invokeRemote(CountStream, 4);
    const counts = [];
    for await (const n of streamCall) {
      counts.push(n);
    }
    assert.deepEqual(counts, [0, 100, 200, 300]);
    assert.equal((await streamCall.headers).get("x-stream-hdr"), "count-py");
    assert.equal((await streamCall.trailers).get("x-stream-trl"), "total:4");

    // Request-streaming
    const sum = await client.invokeRemote(SumStream, [11, 22, 33, 44]);
    assert.equal(sum, 110);

    // Bidirectional streaming (push-based openStream)
    const bidi = client.openStream(ChatBidi);
    await bidi.write("hello");
    await bidi.write("python");
    bidi.end();
    const bidiOut = [];
    for await (const item of bidi) {
      bidiOut.push(item);
    }
    assert.deepEqual(bidiOut, ["py:HELLO", "py:PYTHON"]);

    // Typed RpcError details (including struct record:full_name.skir:FullName) unpacked in TypeScript
    let caught = null;
    try {
      await client.invokeRemote(FailDetailed, "from-ts");
    } catch (e) {
      caught = e;
    }
    assert.ok(caught instanceof RpcError);
    assert.equal(caught.code, "permission_denied");
    assert.equal(caught.message, "py denied 100% 🔒 (from-ts)");
    assert.equal(caught.getDetail(STR), "acl_block");
    assert.deepEqual(caught.getDetail(STR_ARR), ["read", "write"]);
    assert.equal(caught.getDetail(INT), 777);
    const detailPerson = caught.getDetail(FullName.serializer);
    assert.ok(detailPerson);
    assert.equal(detailPerson.firstName, "Alan");
    assert.equal(detailPerson.lastName, "Turing");
    assert.equal(caught.headers.get("x-py-err-trl"), "p1");

    // Health check
    assert.equal(await client.checkHealth("interop"), "SERVING");
  } finally {
    await client.close();
  }
}

// 2. Early break cancellation in TS StreamingRpcClient -> Python ctx.cancelled
{
  const client = new StreamingRpcClient(url);
  try {
    const got = [];
    for await (const tick of client.invokeRemote(InfiniteTicks, 0)) {
      got.push(tick);
      if (got.length === 2) {
        break;
      }
    }
    assert.deepEqual(got, [0, 1]);
  } finally {
    await client.close();
  }
}

// 3. TypeScript WebStreamingRpcClient (browser fetch() over HTTP/1.1) -> Python RpcServer
{
  const webClient = new WebStreamingRpcClient(url, {
    headers: { "x-from-ts": "web-fetch" },
  });
  const webUnary = await webClient.invokeRemote(EchoUnary, "browser");
  assert.equal(webUnary, "py-echo:browser:web-fetch");

  const webStream = webClient.invokeRemote(CountStream, 3);
  const webItems = [];
  for await (const item of webStream) {
    webItems.push(item);
  }
  assert.deepEqual(webItems, [0, 100, 200]);
  assert.equal((await webStream.trailers).get("x-stream-trl"), "total:3");

  let webErr = null;
  try {
    await webClient.invokeRemote(FailDetailed, "web");
  } catch (e) {
    webErr = e;
  }
  assert.ok(webErr instanceof RpcError);
  assert.equal(webErr.code, "permission_denied");
  assert.equal(webErr.getDetail(FullName.serializer)?.firstName, "Alan");
}

// 4. TypeScript SimpleRpcClient -> Python RpcServer AND Python HTTP/1.1 skir.Service
{
  const simple = new SimpleRpcClient(url, {
    headers: { "x-from-ts": "simple-ts" },
  });
  assert.equal(await simple.invokeRemote(EchoUnary, "spost"), "py-echo:spost:simple-ts");
  assert.equal(
    await simple.invokeRemote(EchoUnary, "sget", { httpMethod: "GET" }),
    "py-echo:sget:simple-ts",
  );

  const listResp = await fetch(`${url}?list`);
  assert.equal(listResp.status, 200);
  const listJson = await listResp.json();
  const countEntry = listJson.methods.find((m) => m.method === "CountStream");
  assert.ok(countEntry);
  assert.equal(countEntry.responseStream, true);
  assert.equal(countEntry.requestStream, false);

  const simpleAgainstPyService = new SimpleRpcClient(h1Url);
  const pyH1Out = await simpleAgainstPyService.invokeRemote(
    GreetPerson,
    FullName.create({ firstName: "Guido", lastName: "van Rossum" }),
  );
  assert.equal(pyH1Out.firstName, "py-h1:Guido");
  assert.equal(pyH1Out.lastName, "py-h1:van Rossum");
}
"""
)


@unittest.skipUnless(
    NODE_BIN and TS_DIST_EXISTS,
    "Requires Node.js and built TypeScript packages in client-libraries/typescript-rpc/dist",
)
class TestCrossLanguageInterop(unittest.IsolatedAsyncioTestCase):
    async def test_python_clients_against_typescript_servers(self) -> None:
        assert NODE_BIN is not None
        proc = await asyncio.create_subprocess_exec(
            NODE_BIN,
            "--input-type=module",
            "-e",
            _TS_SERVER_SCRIPT,
            cwd=str(REPO_ROOT),
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        assert proc.stdout is not None
        assert proc.stdin is not None
        assert proc.stderr is not None

        try:
            ready_line = (
                (await asyncio.wait_for(proc.stdout.readline(), timeout=10.0))
                .decode("utf-8")
                .strip()
            )
            if not ready_line.startswith("READY "):
                err_out = (await proc.stderr.read()).decode("utf-8", errors="replace")
                self.fail(
                    f"TypeScript servers failed to start: {ready_line!r}\n{err_out}"
                )
            _, ts_url, ts_h1_url = ready_line.split(" ")

            # 1. Python StreamingRpcClient (identity, gzip, deflate, br) -> TS RpcServer
            for codec in ("identity", "gzip", "deflate", "br"):
                async with StreamingRpcClient(
                    ts_url,
                    request_compression=None if codec == "identity" else codec,
                    min_compression_bytes=16,
                    headers={"x-from-py": f"py-{codec}"},
                ) as client:
                    seen_hdrs = []
                    seen_trls = []
                    big = f"msg-{codec}-" * 15
                    out = await client.invoke_remote(
                        EchoUnary,
                        big,
                        on_headers=seen_hdrs.append,
                        on_trailers=seen_trls.append,
                    )
                    self.assertEqual(out, f"ts-echo:{big}:py-{codec}")
                    self.assertEqual(
                        seen_hdrs[0].get("x-from-ts-hdr"), f"hdr:py-{codec}"
                    )
                    self.assertEqual(
                        seen_trls[0].get("x-from-ts-trl"), f"trl:py-{codec}"
                    )

                    # Struct RPC
                    person = await client.invoke_remote(
                        GreetPerson,
                        FullName(first_name="Katherine", last_name="Johnson"),
                    )
                    self.assertEqual(person.first_name, "KATHERINE")
                    self.assertEqual(person.last_name, "JOHNSON")

                    # Response-streaming
                    stream_call = client.invoke_remote(CountStream, 4)
                    items = [x async for x in stream_call]
                    self.assertEqual(items, [0, 10, 20, 30])
                    self.assertEqual(
                        (await stream_call.headers).get("x-stream-hdr"), "count-ts"
                    )
                    self.assertEqual(
                        (await stream_call.trailers).get("x-stream-trl"), "total:4"
                    )

                    # Request-streaming
                    self.assertEqual(
                        await client.invoke_remote(SumStream, [5, 15, 25]), 45
                    )

                    # Bidirectional streaming
                    async with client.open_stream(ChatBidi) as bidi:
                        await bidi.write("hello")
                        await bidi.write("typescript")
                        bidi.end()
                        echoed = [m async for m in bidi]
                    self.assertEqual(echoed, ["ts:HELLO", "ts:TYPESCRIPT"])

                    # Typed RpcError details (including struct FullName) created in TS, unpacked in Python
                    with self.assertRaises(RpcError) as err_ctx:
                        await client.invoke_remote(FailDetailed, "py-req")
                    err = err_ctx.exception
                    self.assertEqual(err.code, "resource_exhausted")
                    self.assertEqual(err.message, "ts quota 100% full 🚀 (py-req)")
                    self.assertEqual(err.get_detail(STR_SER), "rate_limited")
                    self.assertEqual(
                        list(err.get_detail(STR_ARR_SER) or ()),
                        ["bucket_a", "bucket_b"],
                    )
                    self.assertEqual(err.get_detail(INT_SER), 429)
                    detail_person = err.get_detail(FullName.serializer)
                    assert detail_person is not None
                    self.assertEqual(detail_person.first_name, "Ada")
                    self.assertEqual(detail_person.last_name, "Lovelace")
                    self.assertEqual(err.headers.get("x-ts-err-trl"), "t1")

                    # Built-in health check
                    self.assertEqual(await client.check_health("interop"), "SERVING")

            # 2. Stream cancellation from Python -> aborts TS ctx.signal
            async with StreamingRpcClient(ts_url) as client:
                got = []
                async for tick in client.invoke_remote(InfiniteTicks, 0):
                    got.append(tick)
                    if len(got) == 2:
                        break
                self.assertEqual(got, [0, 1])

                for _ in range(20):
                    status = await client.invoke_remote(EchoUnary, "check_cancel")
                    if status == "true":
                        break
                    await asyncio.sleep(0.03)
                self.assertEqual(status, "true")

            # 3. Python SimpleRpcClient -> TS RpcServer AND TS HTTP/1.1 embedded Service
            simple = SimpleRpcClient(ts_url, headers={"x-from-py": "simple"})
            loop = asyncio.get_running_loop()
            self.assertEqual(
                await loop.run_in_executor(
                    None, lambda: simple.invoke_remote(EchoUnary, "p")
                ),
                "ts-echo:p:simple",
            )
            self.assertEqual(
                await loop.run_in_executor(
                    None,
                    lambda: simple.invoke_remote(
                        EchoUnary, "g", headers={"x-from-py": "simple-override"}
                    ),
                ),
                "ts-echo:g:simple-override",
            )
            self.assertEqual(
                await simple.invoke_remote_async(EchoUnary, "a"),
                "ts-echo:a:simple",
            )

            simple_h1 = SimpleRpcClient(ts_h1_url)
            h1_person = await simple_h1.invoke_remote_async(
                GreetPerson, FullName(first_name="Anders", last_name="Hejlsberg")
            )
            self.assertEqual(h1_person.first_name, "h1:Anders")
            self.assertEqual(h1_person.last_name, "h1:Hejlsberg")
        finally:
            try:
                proc.stdin.close()
                await asyncio.wait_for(proc.wait(), timeout=5.0)
            except Exception:
                proc.kill()

    async def test_typescript_clients_against_python_servers(self) -> None:
        assert NODE_BIN is not None
        py_cancelled = asyncio.Event()
        server = RpcServer(min_compression_bytes=16)
        server.set_health_status("interop", "SERVING")

        def echo_impl(req: str, ctx: ServerCallContext[None]) -> str:
            tag = ctx.request_headers.get("x-from-ts") or "none"
            ctx.response_headers.set("x-from-py-hdr", f"hdr:{tag}")
            ctx.response_trailers.set("x-from-py-trl", f"trl:{tag}")
            return f"py-echo:{req}:{tag}"

        def greet_impl(p: FullName) -> FullName:
            return FullName(
                first_name=p.first_name.upper(),
                last_name=p.last_name.upper(),
            )

        async def count_impl(
            n: int, ctx: ServerCallContext[None]
        ) -> AsyncIterator[int]:
            ctx.response_headers.set("x-stream-hdr", "count-py")
            ctx.response_trailers.set("x-stream-trl", f"total:{n}")
            for i in range(n):
                yield i * 100

        async def sum_impl(reqs: AsyncIterable[int]) -> int:
            total = 0
            async for x in reqs:
                total += x
            return total

        async def bidi_impl(reqs: AsyncIterable[str]) -> AsyncIterator[str]:
            async for msg in reqs:
                yield f"py:{msg.upper()}"

        def fail_impl(req: str, ctx: ServerCallContext[None]) -> str:
            ctx.response_trailers.set("x-py-err-trl", "p1")
            raise (
                RpcError("permission_denied", f"py denied 100% 🔒 ({req})")
                .with_detail(STR_SER, "acl_block")
                .with_detail(STR_ARR_SER, ("read", "write"))
                .with_detail(INT_SER, 777)
                .with_detail(
                    FullName.serializer,
                    FullName(first_name="Alan", last_name="Turing"),
                )
            )

        async def infinite_impl(
            start: int, ctx: ServerCallContext[None]
        ) -> AsyncIterator[int]:
            ctx.add_cancel_callback(py_cancelled.set)
            i = start
            while not ctx.is_cancelled:
                yield i
                i += 1
                await asyncio.sleep(0.04)

        server.add_method(EchoUnary, echo_impl)
        server.add_method(GreetPerson, greet_impl)
        server.add_method(CountStream, count_impl)
        server.add_method(SumStream, sum_impl)
        server.add_method(ChatBidi, bidi_impl)
        server.add_method(FailDetailed, fail_impl)
        server.add_method(InfiniteTicks, infinite_impl)

        # Also start an HTTP/1.1 embedded Python `skir.Service`
        py_h1_service = Service[Any]()
        py_h1_service.add_method(
            GreetPerson,
            lambda p: FullName(
                first_name=f"py-h1:{p.first_name}",
                last_name=f"py-h1:{p.last_name}",
            ),
        )

        class _PyH1Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length).decode("utf-8")
                raw = py_h1_service.handle_request(body, self.headers)
                encoded = raw.data.encode("utf-8")
                self.send_response(raw.status_code)
                self.send_header("Content-Type", raw.content_type)
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

            def do_GET(self) -> None:
                q = urllib.parse.urlsplit(self.path).query
                raw = py_h1_service.handle_request(
                    urllib.parse.unquote(q), self.headers
                )
                encoded = raw.data.encode("utf-8")
                self.send_response(raw.status_code)
                self.send_header("Content-Type", raw.content_type)
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

        httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _PyH1Handler)
        h1_thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        h1_thread.start()
        h1_port = httpd.server_address[1]

        addr = await server.listen(port=0, host="127.0.0.1")
        try:
            import os

            env = dict(os.environ)
            env["PY_SERVER_URL"] = addr.url
            env["PY_H1_SERVICE_URL"] = f"http://127.0.0.1:{h1_port}/"
            proc = await asyncio.create_subprocess_exec(
                NODE_BIN,
                "--input-type=module",
                "-e",
                _TS_CLIENT_SCRIPT,
                cwd=str(REPO_ROOT),
                env=env,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            stdout_b, stderr_b = await asyncio.wait_for(
                proc.communicate(), timeout=20.0
            )
            if proc.returncode != 0:
                self.fail(
                    f"TypeScript clients failed against Python servers (code={proc.returncode}):\n"
                    f"STDOUT:\n{stdout_b.decode('utf-8', errors='replace')}\n"
                    f"STDERR:\n{stderr_b.decode('utf-8', errors='replace')}"
                )
            await asyncio.wait_for(py_cancelled.wait(), timeout=2.0)
        finally:
            httpd.shutdown()
            httpd.server_close()
            await server.shutdown()


if __name__ == "__main__":
    unittest.main()
