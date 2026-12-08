<?php

declare(strict_types=1);

namespace SkirRpc\Tests;

use PHPUnit\Framework\TestCase;
use SkirClient\BidiStreamingMethod;
use SkirClient\Headers;
use SkirClient\Method;
use SkirClient\RequestStreamingMethod;
use SkirClient\ResponseStreamingMethod;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirClient\Serializers;
use SkirClient\Service;
use SkirClient\SimpleRpcClient;
use SkirRpc\CallOptions;
use SkirRpc\Internal\EventLoop;
use SkirRpc\RpcServer;
use SkirRpc\ServerCallContext;
use SkirRpc\ServingStatus;
use SkirRpc\StreamingRpcClient;

final class CrossLanguageInteropTest extends TestCase
{
    private static function repoRoot(): string
    {
        return \dirname(__DIR__, 3);
    }

    private static function findNodeBin(): ?string
    {
        $out = @\shell_exec('command -v node 2>/dev/null');
        if (\is_string($out) && \trim($out) !== '') {
            return \trim($out);
        }
        return null;
    }

    private static function findPythonBin(): ?string
    {
        $venvPy = self::repoRoot() . '/client-libraries/python-rpc/.venv/bin/python';
        if (\is_executable($venvPy)) {
            return $venvPy;
        }
        return null;
    }

    private const string TS_PREAMBLE = <<<'JS'
import assert from "node:assert/strict";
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
const MidStreamFail = {
  name: "MidStreamFail", number: 508, requestStream: false, responseStream: true,
  requestSerializer: INT, responseSerializer: INT,
};
JS;

    private const string PY_PREAMBLE = <<<'PY'
import asyncio
import os
import sys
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
                _spec.Field(name="first_name", number=0, type=_spec.PrimitiveType.STRING),
                _spec.Field(name="last_name", number=1, type=_spec.PrimitiveType.STRING),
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

EchoUnary = Method("EchoUnary", 501, STR_SER, STR_SER)
CountStream = ResponseStreamingMethod("CountStream", 502, INT_SER, INT_SER)
SumStream = RequestStreamingMethod("SumStream", 503, INT_SER, INT_SER)
ChatBidi = BidiStreamingMethod("ChatBidi", 504, STR_SER, STR_SER)
FailDetailed = Method("FailDetailed", 505, STR_SER, STR_SER)
InfiniteTicks = ResponseStreamingMethod("InfiniteTicks", 506, INT_SER, INT_SER)
GreetPerson = Method("GreetPerson", 507, FullName.serializer, FullName.serializer)
MidStreamFail = ResponseStreamingMethod("MidStreamFail", 508, INT_SER, INT_SER)
PY;

    public function testPhpClientAgainstTypeScriptServer(): void
    {
        $nodeBin = self::findNodeBin();
        $tsDir = self::repoRoot() . '/client-libraries/typescript-rpc';
        if ($nodeBin === null || !\is_file($tsDir . '/dist/esm/index.js')) {
            self::markTestSkipped('Node.js or typescript-rpc dist not available');
        }

        $tsServerCode = self::TS_PREAMBLE . "\n" . <<<'JS'
let lastStreamCancelled = false;

const server = new RpcServer({ responseCompression: "gzip", minCompressionBytes: 16 });
server.setHealthStatus("interop", "SERVING");

server.addMethod(EchoUnary, async (req, ctx) => {
  const tag = ctx.requestHeaders.get("x-from-php") ?? "none";
  ctx.responseHeaders.set("x-from-ts-hdr", `hdr:${tag}`);
  ctx.responseTrailers.set("x-from-ts-trl", `trl:${tag}`);
  return req === "check_cancel" ? String(lastStreamCancelled) : `ts-echo:${req}:${tag}`;
});

server.addMethod(GreetPerson, async (person) =>
  FullName.create({
    firstName: person.firstName.toUpperCase(),
    lastName: person.lastName.toUpperCase(),
  }),
);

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
    await new Promise((r) => setTimeout(r, 25));
  }
});

server.addMethod(MidStreamFail, async function* (n) {
  for (let i = 0; i < n; i++) {
    yield i;
  }
  throw new RpcError("aborted", "ts mid-stream failure").withDetail(STR, "mid_detail");
});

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
JS;

        $pipes = [];
        $proc = \proc_open(
            [$nodeBin, '--input-type=module', '-e', $tsServerCode],
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            $tsDir,
        );
        self::assertIsResource($proc);

        try {
            $ready = \fgets($pipes[1]);
            if (!\is_string($ready) || !\str_starts_with($ready, 'READY ')) {
                $errOut = \stream_get_contents($pipes[2]);
                self::fail("TypeScript server failed to start: {$errOut}");
            }
            $parts = \explode(' ', \trim($ready));
            $h2Url = $parts[1];
            $h1Url = $parts[2];

            $this->exercisePhpClientsAgainstRemoteServer($h2Url, $h1Url, 'ts', ['identity', 'gzip', 'deflate']);
        } finally {
            foreach ($pipes as $p) {
                if (\is_resource($p)) {
                    @\fclose($p);
                }
            }
            @\proc_close($proc);
        }
    }

    public function testTypeScriptClientsAgainstPhpServer(): void
    {
        $nodeBin = self::findNodeBin();
        $tsDir = self::repoRoot() . '/client-libraries/typescript-rpc';
        if ($nodeBin === null || !\is_file($tsDir . '/dist/esm/index.js')) {
            self::markTestSkipped('Node.js or typescript-rpc dist not available');
        }

        [$phpServer, $h2Url, $h1Sock, $h1WatcherId, $h1Url] = $this->startInProcessPhpServers('ts');

        $tsClientCode = self::TS_PREAMBLE . "\n" . <<<'JS'
const url = process.env.PHP_SERVER_URL;
const h1Url = process.env.PHP_H1_SERVICE_URL;
assert.ok(url);
assert.ok(h1Url);

// 1. TypeScript StreamingRpcClient -> PHP RpcServer (HTTP/2) across identity, gzip, deflate
for (const codec of ["identity", "gzip", "deflate"]) {
  const client = new StreamingRpcClient(url, {
    requestCompression: codec,
    minCompressionBytes: 16,
    headers: { "x-from-ts": `h2-${codec}` },
  });
  try {
    let seenHdr = "";
    let seenTrl = "";
    const bigPayload = `hello-from-ts-${codec}-`.repeat(20);
    const unaryOut = await client.invokeRemote(EchoUnary, bigPayload, {
      onHeaders: (h) => { seenHdr = h.get("x-from-php-hdr") ?? ""; },
      onTrailers: (t) => { seenTrl = t.get("x-from-php-trl") ?? ""; },
    });
    assert.equal(unaryOut, `php-echo:${bigPayload}:h2-${codec}`);
    assert.equal(seenHdr, `hdr:h2-${codec}`);
    assert.equal(seenTrl, `trl:h2-${codec}`);

    // Struct RPC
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
    assert.equal((await streamCall.headers).get("x-stream-hdr"), "count-php");
    assert.equal((await streamCall.trailers).get("x-stream-trl"), "total:4");

    // Request-streaming
    const sum = await client.invokeRemote(SumStream, [11, 22, 33, 44]);
    assert.equal(sum, 110);

    // Full-duplex Bidi-streaming
    const bidi = client.openStream(ChatBidi);
    await bidi.write("hello");
    await bidi.write("php");
    bidi.end();
    const replies = [];
    for await (const r of bidi) {
      replies.push(r);
    }
    assert.deepEqual(replies, ["php:HELLO", "php:PHP"]);

    // Typed RpcError details from PHP RpcServer -> TypeScript StreamingRpcClient
    try {
      await client.invokeRemote(FailDetailed, "ts-caller");
      assert.fail("Expected RpcError");
    } catch (err) {
      assert.ok(err instanceof RpcError);
      assert.equal(err.code, "resource_exhausted");
      assert.equal(err.message, "php quota 100% full 🚀 (ts-caller)");
      assert.equal(err.headers.get("x-php-err-trl"), "t1");
      assert.equal(err.getDetail(STR), "rate_limited");
      assert.deepEqual(err.getDetail(STR_ARR), ["bucket_a", "bucket_b"]);
      assert.equal(err.getDetail(INT), 429);
      const fnDetail = err.getDetail(FullName.serializer);
      assert.equal(fnDetail?.firstName, "Ada");
      assert.equal(fnDetail?.lastName, "Lovelace");
    }

    // Mid-stream 0x02 error
    const midItems = [];
    try {
      for await (const item of client.invokeRemote(MidStreamFail, 2)) {
        midItems.push(item);
      }
      assert.fail("Expected mid-stream error");
    } catch (err) {
      assert.deepEqual(midItems, [0, 1]);
      assert.equal(err.code, "aborted");
      assert.equal(err.getDetail(STR), "mid_detail");
    }

    // Early break RST_STREAM cancellation
    const ticks = [];
    for await (const t of client.invokeRemote(InfiniteTicks, 0)) {
      ticks.push(t);
      if (ticks.length === 2) break;
    }
    assert.deepEqual(ticks, [0, 1]);
    await new Promise((r) => setTimeout(r, 40));
    const cancelledState = await client.invokeRemote(EchoUnary, "check_cancel");
    assert.equal(cancelledState, "true");

    // Health check
    assert.equal(await client.checkHealth("interop"), "SERVING");
  } finally {
    await client.close();
  }
}

// 2. TypeScript WebStreamingRpcClient (fetch() HTTP/1.1 framed streaming) -> PHP RpcServer
const webClient = new WebStreamingRpcClient(url, {
  requestCompression: "gzip",
  minCompressionBytes: 16,
  headers: { "x-from-ts": "web-gzip" },
});
const webOut = await webClient.invokeRemote(EchoUnary, "web-payload-".repeat(8));
assert.equal(webOut, `php-echo:${"web-payload-".repeat(8)}:web-gzip`);
const webCounts = [];
for await (const c of webClient.invokeRemote(CountStream, 3)) {
  webCounts.push(c);
}
assert.deepEqual(webCounts, [0, 100, 200]);

// 3. TypeScript SimpleRpcClient (HTTP/1.1 POST & GET) -> PHP RpcServer & PHP Service
const simpleAgainstRpc = new SimpleRpcClient(url);
const p1 = await simpleAgainstRpc.invokeRemote(GreetPerson, FullName.create({ firstName: "Alan", lastName: "Turing" }));
assert.equal(p1.firstName, "ALAN");
const p2 = await simpleAgainstRpc.invokeRemote(GreetPerson, FullName.create({ firstName: "Alan", lastName: "Turing" }), { httpMethod: "GET" });
assert.equal(p2.lastName, "TURING");

const simpleAgainstEmbedded = new SimpleRpcClient(h1Url);
const p3 = await simpleAgainstEmbedded.invokeRemote(GreetPerson, FullName.create({ firstName: "Linus", lastName: "Torvalds" }));
assert.equal(p3.firstName, "h1:Linus");
JS;

        try {
            $this->runExternalClientWhilePumpingLoop(
                [$nodeBin, '--input-type=module', '-e', $tsClientCode],
                $tsDir,
                ['PHP_SERVER_URL' => $h2Url, 'PHP_H1_SERVICE_URL' => $h1Url],
            );
            self::addToAssertionCount(10);
        } finally {
            EventLoop::current()->removeWatcher($h1WatcherId);
            if (\is_resource($h1Sock)) {
                @\fclose($h1Sock);
            }
            $phpServer->shutdown(0.5);
        }
    }

    public function testPhpClientAgainstPythonServer(): void
    {
        $pyBin = self::findPythonBin();
        $pyDir = self::repoRoot() . '/client-libraries/python-rpc';
        if ($pyBin === null) {
            self::markTestSkipped('Python python-rpc virtualenv not available');
        }

        $pyServerCode = self::PY_PREAMBLE . "\n" . <<<'PY'
import http.server
import threading
import urllib.parse

last_stream_cancelled = False

server = RpcServer(response_compression="gzip", min_compression_bytes=16)
server.set_health_status("interop", "SERVING")

async def handle_echo(req: str, ctx: ServerCallContext) -> str:
    tag = ctx.request_headers.get("x-from-php") or "none"
    ctx.response_headers.set("x-from-py-hdr", f"hdr:{tag}")
    ctx.response_trailers.set("x-from-py-trl", f"trl:{tag}")
    if req == "check_cancel":
        return "true" if last_stream_cancelled else "false"
    return f"py-echo:{req}:{tag}"

async def handle_greet(p: FullName) -> FullName:
    return FullName(first_name=p.first_name.upper(), last_name=p.last_name.upper())

async def handle_count(n: int, ctx: ServerCallContext):
    ctx.response_headers.set("x-stream-hdr", "count-py")
    ctx.response_trailers.set("x-stream-trl", f"total:{n}")
    for i in range(n):
        yield i * 10

async def handle_sum(reqs) -> int:
    acc = 0
    async for x in reqs:
        acc += x
    return acc

async def handle_chat(reqs):
    async for msg in reqs:
        yield f"py:{msg.upper()}"

async def handle_fail(req: str, ctx: ServerCallContext) -> str:
    ctx.response_trailers.set("x-py-err-trl", "t1")
    raise (
        RpcError("resource_exhausted", f"py quota 100% full 🚀 ({req})")
        .with_detail(STR_SER, "rate_limited")
        .with_detail(STR_ARR_SER, ["bucket_a", "bucket_b"])
        .with_detail(INT_SER, 429)
        .with_detail(FullName.serializer, FullName(first_name="Ada", last_name="Lovelace"))
    )

async def handle_ticks(_start: int, ctx: ServerCallContext):
    global last_stream_cancelled
    def on_cancel():
        global last_stream_cancelled
        last_stream_cancelled = True
    ctx.add_cancel_callback(on_cancel)
    i = 0
    while not ctx.is_cancelled:
        yield i
        i += 1
        await asyncio.sleep(0.025)

async def handle_mid_fail(n: int):
    for i in range(n):
        yield i
    raise RpcError("aborted", "py mid-stream failure").with_detail(STR_SER, "mid_detail")

server.add_method(EchoUnary, handle_echo)
server.add_method(GreetPerson, handle_greet)
server.add_method(CountStream, handle_count)
server.add_method(SumStream, handle_sum)
server.add_method(ChatBidi, handle_chat)
server.add_method(FailDetailed, handle_fail)
server.add_method(InfiniteTicks, handle_ticks)
server.add_method(MidStreamFail, handle_mid_fail)

embedded = Service()
embedded.add_method(
    GreetPerson,
    lambda p, _m: FullName(first_name=f"h1:{p.first_name}", last_name=f"h1:{p.last_name}"),
)

class H1Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args): pass
    def do_GET(self):
        q = urllib.parse.urlsplit(self.path).query
        raw = embedded.handle_request(urllib.parse.unquote(q), None)
        self._send(raw)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8")
        raw = embedded.handle_request(body, None)
        self._send(raw)
    def _send(self, raw):
        data = raw.data.encode("utf-8")
        self.send_response(raw.status_code)
        self.send_header("Content-Type", raw.content_type)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

h1_srv = http.server.HTTPServer(("127.0.0.1", 0), H1Handler)
h1_port = h1_srv.server_address[1]
threading.Thread(target=h1_srv.serve_forever, daemon=True).start()

async def main():
    addr = await server.listen(port=0, host="127.0.0.1")
    sys.stdout.write(f"READY {addr.url} http://127.0.0.1:{h1_port}/\n")
    sys.stdout.flush()
    loop = asyncio.get_running_loop()
    await loop.run_in_executor(None, sys.stdin.read)
    h1_srv.shutdown()
    await server.shutdown(grace_period=1.0)

asyncio.run(main())
PY;

        $pipes = [];
        $proc = \proc_open(
            [$pyBin, '-c', $pyServerCode],
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            $pyDir,
        );
        self::assertIsResource($proc);

        try {
            $ready = \fgets($pipes[1]);
            if (!\is_string($ready) || !\str_starts_with($ready, 'READY ')) {
                $errOut = \stream_get_contents($pipes[2]);
                self::fail("Python server failed to start: {$errOut}");
            }
            $parts = \explode(' ', \trim($ready));
            $h2Url = $parts[1];
            $h1Url = $parts[2];

            $this->exercisePhpClientsAgainstRemoteServer($h2Url, $h1Url, 'py', ['identity', 'gzip', 'deflate']);
        } finally {
            foreach ($pipes as $p) {
                if (\is_resource($p)) {
                    @\fclose($p);
                }
            }
            @\proc_close($proc);
        }
    }

    public function testPythonClientsAgainstPhpServer(): void
    {
        $pyBin = self::findPythonBin();
        $pyDir = self::repoRoot() . '/client-libraries/python-rpc';
        if ($pyBin === null) {
            self::markTestSkipped('Python python-rpc virtualenv not available');
        }

        [$phpServer, $h2Url, $h1Sock, $h1WatcherId, $h1Url] = $this->startInProcessPhpServers('py');

        $pyClientCode = self::PY_PREAMBLE . "\n" . <<<'PY'
async def main():
    url = os.environ["PHP_SERVER_URL"]
    h1_url = os.environ["PHP_H1_SERVICE_URL"]

    for codec in ("identity", "gzip", "deflate"):
        client = StreamingRpcClient(
            url,
            request_compression=None if codec == "identity" else codec,
            min_compression_bytes=16,
            headers={"x-from-py": f"h2-{codec}"},
        )
        try:
            seen_hdr = ""
            seen_trl = ""
            def on_h(h):
                nonlocal seen_hdr
                seen_hdr = h.get("x-from-php-hdr") or ""
            def on_t(t):
                nonlocal seen_trl
                seen_trl = t.get("x-from-php-trl") or ""

            big_payload = f"hello-from-py-{codec}-" * 20
            out = await client.invoke_remote(
                EchoUnary, big_payload, on_headers=on_h, on_trailers=on_t
            )
            assert out == f"php-echo:{big_payload}:h2-{codec}", out
            assert seen_hdr == f"hdr:h2-{codec}", seen_hdr
            assert seen_trl == f"trl:h2-{codec}", seen_trl

            greeted = await client.invoke_remote(
                GreetPerson, FullName(first_name="Guido", last_name="van Rossum")
            )
            assert greeted.first_name == "GUIDO"
            assert greeted.last_name == "VAN ROSSUM"

            stream_call = client.invoke_remote(CountStream, 4)
            counts = [n async for n in stream_call]
            assert counts == [0, 100, 200, 300], counts
            assert (await stream_call.headers).get("x-stream-hdr") == "count-php"
            assert (await stream_call.trailers).get("x-stream-trl") == "total:4"

            total = await client.invoke_remote(SumStream, [5, 15, 25, 35])
            assert total == 80, total

            bidi = client.open_stream(ChatBidi)
            await bidi.write("hello")
            await bidi.write("python")
            bidi.end()
            replies = [r async for r in bidi]
            assert replies == ["php:HELLO", "php:PYTHON"], replies

            try:
                await client.invoke_remote(FailDetailed, "py-caller")
                raise AssertionError("Expected RpcError")
            except RpcError as err:
                assert err.code == "resource_exhausted", err.code
                assert err.message == "php quota 100% full 🚀 (py-caller)", err.message
                assert err.headers.get("x-php-err-trl") == "t1"
                assert err.get_detail(STR_SER) == "rate_limited"
                assert list(err.get_detail(STR_ARR_SER)) == ["bucket_a", "bucket_b"]
                assert err.get_detail(INT_SER) == 429
                fn_det = err.get_detail(FullName.serializer)
                assert fn_det is not None
                assert fn_det.first_name == "Ada" and fn_det.last_name == "Lovelace"

            ticks = []
            async for t in client.invoke_remote(InfiniteTicks, 0):
                ticks.append(t)
                if len(ticks) == 2:
                    break
            assert ticks == [0, 1], ticks
            await asyncio.sleep(0.05)
            assert await client.invoke_remote(EchoUnary, "check_cancel") == "true"

            assert await client.check_health("interop") == "SERVING"
        finally:
            await client.close()

    simple1 = SimpleRpcClient(url)
    p1 = await simple1.invoke_remote_async(GreetPerson, FullName(first_name="Barbara", last_name="Liskov"))
    assert p1.first_name == "BARBARA"

    simple2 = SimpleRpcClient(h1_url)
    p2 = await simple2.invoke_remote_async(GreetPerson, FullName(first_name="Donald", last_name="Knuth"))
    assert p2.first_name == "h1:Donald"

asyncio.run(main())
PY;

        try {
            $this->runExternalClientWhilePumpingLoop(
                [$pyBin, '-c', $pyClientCode],
                $pyDir,
                ['PHP_SERVER_URL' => $h2Url, 'PHP_H1_SERVICE_URL' => $h1Url],
            );
            self::addToAssertionCount(10);
        } finally {
            EventLoop::current()->removeWatcher($h1WatcherId);
            if (\is_resource($h1Sock)) {
                @\fclose($h1Sock);
            }
            $phpServer->shutdown(0.5);
        }
    }

    /**
     * Exercises PHP `StreamingRpcClient` & `SimpleRpcClient` against a remote TypeScript or Python server.
     *
     * @param list<string> $codecs
     */
    private function exercisePhpClientsAgainstRemoteServer(
        string $h2Url,
        string $h1Url,
        string $langPrefix,
        array $codecs,
    ): void {
        $strSer = Serializers::string();
        $intSer = Serializers::int32();
        $strArrSer = Serializers::array($strSer);
        $fullNameSer = TestFullName::serializer();

        $echoUnary = new Method('EchoUnary', 501, $strSer, $strSer);
        $countStream = new ResponseStreamingMethod('CountStream', 502, $intSer, $intSer);
        $sumStream = new RequestStreamingMethod('SumStream', 503, $intSer, $intSer);
        $chatBidi = new BidiStreamingMethod('ChatBidi', 504, $strSer, $strSer);
        $failDetailed = new Method('FailDetailed', 505, $strSer, $strSer);
        $infiniteTicks = new ResponseStreamingMethod('InfiniteTicks', 506, $intSer, $intSer);
        $greetPerson = new Method('GreetPerson', 507, $fullNameSer, $fullNameSer);
        $midStreamFail = new ResponseStreamingMethod('MidStreamFail', 508, $intSer, $intSer);

        foreach ($codecs as $codec) {
            $client = new StreamingRpcClient(
                target: $h2Url,
                headers: ['x-from-php' => "h2-{$codec}"],
                requestCompression: $codec,
                minCompressionBytes: 16,
            );
            try {
                $seenHdr = '';
                $seenTrl = '';
                $bigPayload = \str_repeat("hello-from-php-{$codec}-", 20);
                $out = $client->invokeRemote(
                    $echoUnary,
                    $bigPayload,
                    new CallOptions(
                        onHeaders: static function (Headers $h) use (&$seenHdr, $langPrefix): void {
                            $seenHdr = $h->get("x-from-{$langPrefix}-hdr") ?? '';
                        },
                        onTrailers: static function (Headers $t) use (&$seenTrl, $langPrefix): void {
                            $seenTrl = $t->get("x-from-{$langPrefix}-trl") ?? '';
                        },
                    ),
                );
                self::assertSame("{$langPrefix}-echo:{$bigPayload}:h2-{$codec}", $out);
                self::assertSame("hdr:h2-{$codec}", $seenHdr);
                self::assertSame("trl:h2-{$codec}", $seenTrl);

                // Struct RPC
                $greeted = $client->invokeRemote($greetPerson, new TestFullName('Ada', 'Lovelace'));
                self::assertEquals(new TestFullName('ADA', 'LOVELACE'), $greeted);

                // Response-streaming
                $countCall = $client->invokeRemote($countStream, 4);
                self::assertSame([0, 10, 20, 30], \iterator_to_array($countCall));
                self::assertSame("count-{$langPrefix}", $countCall->headers()->get('x-stream-hdr'));
                self::assertSame('total:4', $countCall->trailers()->get('x-stream-trl'));

                // Request-streaming
                self::assertSame(100, $client->invokeRemote($sumStream, [10, 20, 30, 40]));

                // Full-duplex Bidi-streaming
                $duplex = $client->openStream($chatBidi);
                $duplex->write('alpha');
                $duplex->write('beta');
                $duplex->end();
                self::assertSame(["{$langPrefix}:ALPHA", "{$langPrefix}:BETA"], \iterator_to_array($duplex));

                // Typed RpcError details from remote server -> PHP StreamingRpcClient
                try {
                    $client->invokeRemote($failDetailed, 'php-req');
                    self::fail('Expected RpcError');
                } catch (RpcError $e) {
                    self::assertSame(RpcErrorCode::ResourceExhausted, $e->errorCode);
                    self::assertSame("{$langPrefix} quota 100% full 🚀 (php-req)", $e->getMessage());
                    self::assertSame('t1', $e->headers->get("x-{$langPrefix}-err-trl"));
                    self::assertSame('rate_limited', $e->getDetail($strSer));
                    self::assertSame(['bucket_a', 'bucket_b'], $e->getDetail($strArrSer));
                    self::assertSame(429, $e->getDetail($intSer));
                    self::assertEquals(new TestFullName('Ada', 'Lovelace'), $e->getDetail($fullNameSer));
                }

                // Mid-stream 0x02 error
                $midSeen = [];
                try {
                    foreach ($client->invokeRemote($midStreamFail, 2) as $item) {
                        $midSeen[] = $item;
                    }
                    self::fail('Expected mid-stream Aborted RpcError');
                } catch (RpcError $e) {
                    self::assertSame([0, 1], $midSeen);
                    self::assertSame(RpcErrorCode::Aborted, $e->errorCode);
                    self::assertSame('mid_detail', $e->getDetail($strSer));
                }

                // Health check
                self::assertSame(ServingStatus::Serving, $client->checkHealth('interop'));
            } finally {
                $client->close();
            }
        }

        // Verify early break RST_STREAM(CANCEL) from PHP client notifies remote TypeScript/Python server!
        $cancelClient = new StreamingRpcClient($h2Url);
        try {
            $ticks = [];
            foreach ($cancelClient->invokeRemote($infiniteTicks, 0) as $t) {
                $ticks[] = $t;
                if (\count($ticks) === 2) {
                    break;
                }
            }
            self::assertSame([0, 1], $ticks);
            \usleep(60_000);
            self::assertSame('true', $cancelClient->invokeRemote($echoUnary, 'check_cancel'));
        } finally {
            $cancelClient->close();
        }

        // PHP SimpleRpcClient (HTTP/1.1 POST) -> Remote RpcServer & Remote embedded Service
        $simpleToRpc = new SimpleRpcClient($h2Url);
        self::assertEquals(
            new TestFullName('MARGARET', 'HAMILTON'),
            $simpleToRpc->invokeRemote($greetPerson, new TestFullName('Margaret', 'Hamilton')),
        );

        $simpleToEmbedded = new SimpleRpcClient($h1Url);
        self::assertEquals(
            new TestFullName('h1:Edsger', 'h1:Dijkstra'),
            $simpleToEmbedded->invokeRemote($greetPerson, new TestFullName('Edsger', 'Dijkstra')),
        );
    }

    /**
     * Starts an in-process PHP `RpcServer` AND an in-process HTTP/1.1 `Service` socket on `EventLoop`.
     *
     * @return array{0: RpcServer<null>, 1: string, 2: resource, 3: int, 4: string}
     */
    private function startInProcessPhpServers(string $callerLang): array
    {
        $strSer = Serializers::string();
        $intSer = Serializers::int32();
        $strArrSer = Serializers::array($strSer);
        $fullNameSer = TestFullName::serializer();

        $echoUnary = new Method('EchoUnary', 501, $strSer, $strSer);
        $countStream = new ResponseStreamingMethod('CountStream', 502, $intSer, $intSer);
        $sumStream = new RequestStreamingMethod('SumStream', 503, $intSer, $intSer);
        $chatBidi = new BidiStreamingMethod('ChatBidi', 504, $strSer, $strSer);
        $failDetailed = new Method('FailDetailed', 505, $strSer, $strSer);
        $infiniteTicks = new ResponseStreamingMethod('InfiniteTicks', 506, $intSer, $intSer);
        $greetPerson = new Method('GreetPerson', 507, $fullNameSer, $fullNameSer);
        $midStreamFail = new ResponseStreamingMethod('MidStreamFail', 508, $intSer, $intSer);

        /** @var bool $lastStreamCancelled */
        $lastStreamCancelled = false;

        $server = new RpcServer(responseCompression: 'gzip', minCompressionBytes: 16);
        $server->setHealthStatus('interop', ServingStatus::Serving);

        $server->addMethod($echoUnary, static function (string $req, ServerCallContext $ctx) use (&$lastStreamCancelled, $callerLang): string {
            $tag = $ctx->requestHeaders->get("x-from-{$callerLang}") ?? 'none';
            $ctx->responseHeaders->set('x-from-php-hdr', "hdr:{$tag}");
            $ctx->responseTrailers->set('x-from-php-trl', "trl:{$tag}");
            if ($req === 'check_cancel') {
                $val = $lastStreamCancelled ? 'true' : 'false';
                /** @var bool $lastStreamCancelled */
        $lastStreamCancelled = false;
                return $val;
            }
            return "php-echo:{$req}:{$tag}";
        });

        $server->addMethod($greetPerson, static fn(TestFullName $p): TestFullName => new TestFullName(
            \strtoupper($p->firstName),
            \strtoupper($p->lastName),
        ));

        $server->addMethod($countStream, static function (int $n, ServerCallContext $ctx): \Generator {
            $ctx->responseHeaders->set('x-stream-hdr', 'count-php');
            $ctx->responseTrailers->set('x-stream-trl', "total:{$n}");
            for ($i = 0; $i < $n; $i++) {
                yield $i * 100;
            }
        });

        $server->addMethod($sumStream, static function (iterable $reqs): int {
            $acc = 0;
            foreach ($reqs as $x) {
                $acc += $x;
            }
            return $acc;
        });

        $server->addMethod($chatBidi, static function (iterable $reqs): \Generator {
            foreach ($reqs as $msg) {
                yield 'php:' . \strtoupper($msg);
            }
        });

        $server->addMethod($failDetailed, static function (string $req, ServerCallContext $ctx) use ($strSer, $strArrSer, $intSer, $fullNameSer): string {
            $ctx->responseTrailers->set('x-php-err-trl', 't1');
            throw (new RpcError(RpcErrorCode::ResourceExhausted, "php quota 100% full 🚀 ({$req})"))
                ->withDetail($strSer, 'rate_limited')
                ->withDetail($strArrSer, ['bucket_a', 'bucket_b'])
                ->withDetail($intSer, 429)
                ->withDetail($fullNameSer, new TestFullName('Ada', 'Lovelace'));
        });

        $server->addMethod($infiniteTicks, static function (int $_start, ServerCallContext $ctx) use (&$lastStreamCancelled): \Generator {
            $ctx->addCancelCallback(static function () use (&$lastStreamCancelled): void {
                $lastStreamCancelled = true;
            });
            $i = 0;
            while (!$ctx->isCancelled()) {
                yield $i++;
                EventLoop::current()->sleep(0.02);
            }
        });

        $server->addMethod($midStreamFail, static function (int $n) use ($strSer): \Generator {
            for ($i = 0; $i < $n; $i++) {
                yield $i;
            }
            throw (new RpcError(RpcErrorCode::Aborted, 'php mid-stream failure'))
                ->withDetail($strSer, 'mid_detail');
        });

        $addr = $server->listen(0, '127.0.0.1');

        // Also expose an embedded `SkirClient\Service` on a separate non-blocking TCP socket
        /** @var Service<null> $embedded */
        $embedded = new Service();
        $embedded->addMethod($greetPerson, static fn(TestFullName $p): TestFullName => new TestFullName(
            "h1:{$p->firstName}",
            "h1:{$p->lastName}",
        ));

        $h1Sock = \stream_socket_server('tcp://127.0.0.1:0');
        self::assertIsResource($h1Sock);
        @\stream_set_blocking($h1Sock, false);
        $h1Name = \stream_socket_get_name($h1Sock, false);
        \assert(\is_string($h1Name));
        $h1Url = "http://{$h1Name}/";

        $h1WatcherId = EventLoop::current()->onReadable($h1Sock, static function () use ($h1Sock, $embedded): void {
            $conn = @\stream_socket_accept($h1Sock, 0);
            if ($conn === false) {
                return;
            }
            @\stream_set_blocking($conn, false);
            EventLoop::current()->spawn(static function () use ($conn, $embedded): void {
                $loop = EventLoop::current();
                $raw = '';
                while (!\str_contains($raw, "\r\n\r\n")) {
                    $c = @\fread($conn, 8192);
                    if ($c !== false && $c !== '') {
                        $raw .= $c;
                        continue;
                    }
                    if (@\feof($conn) || !$loop->waitForReadable($conn, 5.0)) {
                        @\fclose($conn);
                        return;
                    }
                }
                [$head, $rest] = \explode("\r\n\r\n", $raw, 2);
                $lines = \explode("\r\n", $head);
                $reqParts = \explode(' ', $lines[0]);
                $method = $reqParts[0];
                $target = $reqParts[1] ?? '/';
                $cLen = 0;
                foreach (\array_slice($lines, 1) as $l) {
                    if (\stripos($l, 'content-length:') === 0) {
                        $cLen = (int) \trim(\substr($l, 15));
                    }
                }
                while (\strlen($rest) < $cLen) {
                    $c = @\fread($conn, \max(1, $cLen - \strlen($rest)));
                    if ($c !== false && $c !== '') {
                        $rest .= $c;
                        continue;
                    }
                    if (@\feof($conn) || !$loop->waitForReadable($conn, 5.0)) {
                        break;
                    }
                }
                if ($method === 'GET') {
                    $qPos = \strpos($target, '?');
                    $body = $qPos !== false ? \rawurldecode(\substr($target, $qPos + 1)) : '';
                } else {
                    $body = \substr($rest, 0, $cLen);
                }
                $resp = $embedded->handleRequest($body);
                $out = "HTTP/1.1 {$resp->statusCode} OK\r\n"
                    . "Content-Type: {$resp->contentType}\r\n"
                    . 'Content-Length: ' . \strlen($resp->data) . "\r\n"
                    . "Connection: close\r\n\r\n"
                    . $resp->data;
                @\fwrite($conn, $out);
                @\fclose($conn);
            });
        });

        return [$server, $addr->url, $h1Sock, $h1WatcherId, $h1Url];
    }

    /**
     * Spawns an external client subprocess (Node or Python) and pumps `EventLoop::current()`
     * concurrently until the subprocess exits with status `0`.
     *
     * @param list<string> $cmd
     * @param array<string, string> $extraEnv
     */
    private function runExternalClientWhilePumpingLoop(array $cmd, string $cwd, array $extraEnv): void
    {
        $env = \array_merge(\getenv(), $extraEnv);
        $pipes = [];
        $proc = \proc_open(
            $cmd,
            [0 => ['pipe', 'r'], 1 => ['pipe', 'w'], 2 => ['pipe', 'w']],
            $pipes,
            $cwd,
            $env,
        );
        self::assertIsResource($proc);
        @\fclose($pipes[0]);
        @\stream_set_blocking($pipes[1], false);
        @\stream_set_blocking($pipes[2], false);

        $stdout = '';
        $stderr = '';
        $deadline = \microtime(true) + 30.0;
        $exitCode = -1;

        try {
            while (\microtime(true) < $deadline) {
                EventLoop::current()->tick(0.01);

                $outChunk = @\fread($pipes[1], 16_384);
                if (\is_string($outChunk) && $outChunk !== '') {
                    $stdout .= $outChunk;
                }
                $errChunk = @\fread($pipes[2], 16_384);
                if (\is_string($errChunk) && $errChunk !== '') {
                    $stderr .= $errChunk;
                }

                $status = \proc_get_status($proc);
                if (!$status['running']) {
                    $exitCode = $status['exitcode'];
                    break;
                }
            }

            $remOut = @\stream_get_contents($pipes[1]);
            if (\is_string($remOut)) {
                $stdout .= $remOut;
            }
            $remErr = @\stream_get_contents($pipes[2]);
            if (\is_string($remErr)) {
                $stderr .= $remErr;
            }
        } finally {
            @\fclose($pipes[1]);
            @\fclose($pipes[2]);
            $closedCode = @\proc_close($proc);
            if ($exitCode < 0) {
                $exitCode = $closedCode;
            }
        }

        if ($exitCode !== 0) {
            self::fail("External interop client failed with exit code {$exitCode}:\nSTDOUT:\n{$stdout}\nSTDERR:\n{$stderr}");
        }
    }
}
