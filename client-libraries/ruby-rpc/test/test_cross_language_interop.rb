# typed: false
# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "skir_rpc"
require "socket"
require "timeout"
require "uri"

class CrossLanguageInteropTest < Minitest::Test
  REPO_ROOT = File.expand_path("../../..", __dir__)
  TS_DIST_PATH = File.join(REPO_ROOT, "client-libraries/typescript-rpc/dist/esm/index.js")
  PY_VENV_BIN = File.join(REPO_ROOT, "client-libraries/python-rpc/.venv/bin/python")

  INTEROP_MOD = {}
  Skir::Internal.init_module(
    records: [
      Skir::Spec::Struct.new(
        id: "full_name.skir:FullName",
        doc: "Full name of a person.",
        fields: [
          Skir::Spec::Field.new(name: "first_name", number: 0, type: Skir::Spec::PrimitiveType::STRING),
          Skir::Spec::Field.new(name: "last_name", number: 1, type: Skir::Spec::PrimitiveType::STRING)
        ]
      )
    ],
    methods: [],
    constants: [],
    target: INTEROP_MOD,
    record_id_to_adapter: {}
  )
  FullName = INTEROP_MOD.fetch("FullName")

  STR_SER = Skir.primitive_serializer("string")
  INT_SER = Skir.primitive_serializer("int32")
  STR_ARR_SER = Skir.array_serializer(STR_SER)

  EchoUnary = Skir::Method.new(
    name: "EchoUnary",
    number: 501,
    request_serializer: STR_SER,
    response_serializer: STR_SER,
    doc: "Cross-lang unary echo"
  )
  CountStream = Skir::ResponseStreamingMethod.new(
    name: "CountStream",
    number: 502,
    request_serializer: INT_SER,
    response_serializer: INT_SER,
    doc: "Cross-lang response stream"
  )
  SumStream = Skir::RequestStreamingMethod.new(
    name: "SumStream",
    number: 503,
    request_serializer: INT_SER,
    response_serializer: INT_SER,
    doc: "Cross-lang request stream"
  )
  ChatBidi = Skir::BidiStreamingMethod.new(
    name: "ChatBidi",
    number: 504,
    request_serializer: STR_SER,
    response_serializer: STR_SER,
    doc: "Cross-lang bidi stream"
  )
  FailDetailed = Skir::Method.new(
    name: "FailDetailed",
    number: 505,
    request_serializer: STR_SER,
    response_serializer: STR_SER
  )
  InfiniteTicks = Skir::ResponseStreamingMethod.new(
    name: "InfiniteTicks",
    number: 506,
    request_serializer: INT_SER,
    response_serializer: INT_SER
  )
  GreetPerson = Skir::Method.new(
    name: "GreetPerson",
    number: 507,
    request_serializer: FullName.serializer,
    response_serializer: FullName.serializer
  )

  TS_PREAMBLE = <<~'JS'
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
  JS

  TS_SERVER_SCRIPT = TS_PREAMBLE + <<~'JS'
    let lastStreamCancelled = false;

    const server = new RpcServer({ minCompressionBytes: 16 });
    server.setHealthStatus("interop", "SERVING");

    server.addMethod(EchoUnary, async (req, ctx) => {
      const tag = ctx.requestHeaders.get("x-from-rb") ?? "none";
      ctx.responseHeaders.set("x-from-ts-hdr", `hdr:${tag}`);
      ctx.responseTrailers.set("x-from-ts-trl", `trl:${tag}`);
      return req === "check_cancel" ? String(lastStreamCancelled) : `ts-echo:${req}:${tag}`;
    });

    server.addMethod(GreetPerson, async (person) =>
      FullName.create({
        firstName: person.firstName.toUpperCase(),
        lastName: person.lastName.toUpperCase(),
      })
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
        await new Promise((r) => setTimeout(r, 40));
      }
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
  JS

  TS_CLIENT_SCRIPT = TS_PREAMBLE + <<~'JS'
    import assert from "node:assert/strict";

    const url = process.env.RB_SERVER_URL;
    const h1Url = process.env.RB_H1_SERVICE_URL;
    assert.ok(url, "Missing RB_SERVER_URL");
    assert.ok(h1Url, "Missing RB_H1_SERVICE_URL");

    // 1. TypeScript StreamingRpcClient -> Ruby RpcServer (HTTP/2)
    for (const codec of ["identity", "gzip", "deflate"]) {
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
          onHeaders: (h) => { seenHdr = h.get("x-from-rb-hdr") ?? ""; },
          onTrailers: (t) => { seenTrl = t.get("x-from-rb-trl") ?? ""; },
        });
        assert.equal(unaryOut, `rb-echo:${bigPayload}:h2-${codec}`);
        assert.equal(seenHdr, `hdr:h2-${codec}`);
        assert.equal(seenTrl, `trl:h2-${codec}`);

        const greeted = await client.invokeRemote(
          GreetPerson,
          FullName.create({ firstName: "Yukihiro", lastName: "Matsumoto" }),
        );
        assert.equal(greeted.firstName, "YUKIHIRO");
        assert.equal(greeted.lastName, "MATSUMOTO");

        const streamCall = client.invokeRemote(CountStream, 4);
        const counts = [];
        for await (const n of streamCall) {
          counts.push(n);
        }
        assert.deepEqual(counts, [0, 100, 200, 300]);
        assert.equal((await streamCall.headers).get("x-stream-hdr"), "count-rb");
        assert.equal((await streamCall.trailers).get("x-stream-trl"), "total:4");

        const sum = await client.invokeRemote(SumStream, [11, 22, 33, 44]);
        assert.equal(sum, 110);

        const bidi = client.openStream(ChatBidi);
        await bidi.write("hello");
        await bidi.write("ruby");
        bidi.end();
        const bidiOut = [];
        for await (const item of bidi) {
          bidiOut.push(item);
        }
        assert.deepEqual(bidiOut, ["rb:HELLO", "rb:RUBY"]);

        let caught = null;
        try {
          await client.invokeRemote(FailDetailed, "from-ts");
        } catch (e) {
          caught = e;
        }
        assert.ok(caught instanceof RpcError);
        assert.equal(caught.code, "permission_denied");
        assert.equal(caught.message, "rb denied 100% 🔒 (from-ts)");
        assert.equal(caught.getDetail(STR), "acl_block");
        assert.deepEqual(caught.getDetail(STR_ARR), ["read", "write"]);
        assert.equal(caught.getDetail(INT), 777);
        const detailPerson = caught.getDetail(FullName.serializer);
        assert.ok(detailPerson);
        assert.equal(detailPerson.firstName, "Alan");
        assert.equal(detailPerson.lastName, "Turing");
        assert.equal(caught.headers.get("x-rb-err-trl"), "r1");

        assert.equal(await client.checkHealth("interop"), "SERVING");
      } finally {
        await client.close();
      }
    }

    // 2. Early break cancellation in TS StreamingRpcClient -> Ruby ctx.cancelled?
    {
      const client = new StreamingRpcClient(url);
      try {
        const got = [];
        for await (const tick of client.invokeRemote(InfiniteTicks, 0)) {
          got.push(tick);
          if (got.length === 2) break;
        }
        assert.deepEqual(got, [0, 1]);
      } finally {
        await client.close();
      }
    }

    // 3. TypeScript WebStreamingRpcClient (browser fetch() over HTTP/1.1 chunked) -> Ruby RpcServer
    {
      const webClient = new WebStreamingRpcClient(url, {
        headers: { "x-from-ts": "web-fetch" },
      });
      const webUnary = await webClient.invokeRemote(EchoUnary, "browser");
      assert.equal(webUnary, "rb-echo:browser:web-fetch");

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

    // 4. TypeScript SimpleRpcClient -> Ruby RpcServer AND Ruby HTTP/1.1 Skir::Service
    {
      const simple = new SimpleRpcClient(url, {
        headers: { "x-from-ts": "simple-ts" },
      });
      assert.equal(await simple.invokeRemote(EchoUnary, "spost"), "rb-echo:spost:simple-ts");
      assert.equal(
        await simple.invokeRemote(EchoUnary, "sget", { httpMethod: "GET" }),
        "rb-echo:sget:simple-ts",
      );

      const listResp = await fetch(`${url}?list`);
      assert.equal(listResp.status, 200);
      const listJson = await listResp.json();
      const countEntry = listJson.methods.find((m) => m.method === "CountStream");
      assert.ok(countEntry);
      assert.equal(countEntry.responseStream, true);
      assert.equal(countEntry.requestStream, false);

      const simpleAgainstRbService = new SimpleRpcClient(h1Url);
      const rbH1Out = await simpleAgainstRbService.invokeRemote(
        GreetPerson,
        FullName.create({ firstName: "Matz", lastName: "Ruby" }),
      );
      assert.equal(rbH1Out.firstName, "rb-h1:Matz");
      assert.equal(rbH1Out.lastName, "rb-h1:Ruby");
    }
  JS

  PY_SERVER_SCRIPT = <<~'PY'
    import asyncio
    import sys
    from collections.abc import AsyncIterable, AsyncIterator
    import skir
    from skir import (
        BidiStreamingMethod,
        Method,
        RequestStreamingMethod,
        ResponseStreamingMethod,
        RpcError,
        _,
        _module_initializer,
        _spec,
    )
    from skir_rpc import RpcServer, ServerCallContext

    class FullName:
        def __init__(_self, *, first_name: str, last_name: str) -> None: ...
        @property
        def first_name(self) -> str: ...
        @property
        def last_name(self) -> str: ...
        serializer = _

    _module_initializer.init_module(
        records=(
            _spec.Struct(
                id="full_name.skir:FullName",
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

    async def main() -> None:
        last_cancelled = False
        server = RpcServer(min_compression_bytes=16)
        server.set_health_status("interop", "SERVING")

        def echo_impl(req: str, ctx: ServerCallContext[None]) -> str:
            tag = ctx.request_headers.get("x-from-rb") or "none"
            ctx.response_headers.set("x-from-py-hdr", f"hdr:{tag}")
            ctx.response_trailers.set("x-from-py-trl", f"trl:{tag}")
            return str(last_cancelled).lower() if req == "check_cancel" else f"py-echo:{req}:{tag}"

        def greet_impl(p: FullName) -> FullName:
            return FullName(first_name=p.first_name.upper(), last_name=p.last_name.upper())

        async def count_impl(n: int, ctx: ServerCallContext[None]) -> AsyncIterator[int]:
            ctx.response_headers.set("x-stream-hdr", "count-py")
            ctx.response_trailers.set("x-stream-trl", f"total:{n}")
            for i in range(n):
                yield i * 10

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
                RpcError("resource_exhausted", f"py quota 100% full 🚀 ({req})")
                .with_detail(STR_SER, "rate_limited")
                .with_detail(STR_ARR_SER, ("bucket_a", "bucket_b"))
                .with_detail(INT_SER, 429)
                .with_detail(FullName.serializer, FullName(first_name="Ada", last_name="Lovelace"))
            )

        async def infinite_impl(start: int, ctx: ServerCallContext[None]) -> AsyncIterator[int]:
            nonlocal last_cancelled
            def mark() -> None:
                nonlocal last_cancelled
                last_cancelled = True
            ctx.add_cancel_callback(mark)
            i = start
            while not ctx.is_cancelled:
                yield i
                i += 1
                await asyncio.sleep(0.03)

        server.add_method(EchoUnary, echo_impl)
        server.add_method(GreetPerson, greet_impl)
        server.add_method(CountStream, count_impl)
        server.add_method(SumStream, sum_impl)
        server.add_method(ChatBidi, bidi_impl)
        server.add_method(FailDetailed, fail_impl)
        server.add_method(InfiniteTicks, infinite_impl)

        addr = await server.listen(port=0, host="127.0.0.1")
        sys.stdout.write(f"READY {addr.url}\n")
        sys.stdout.flush()
        loop = asyncio.get_running_loop()
        await loop.run_in_executor(None, sys.stdin.read)
        await server.shutdown()

    asyncio.run(main())
  PY

  PY_CLIENT_SCRIPT = <<~'PY'
    import asyncio
    import os
    import skir
    from skir import (
        BidiStreamingMethod,
        Method,
        RequestStreamingMethod,
        ResponseStreamingMethod,
        RpcError,
        SimpleRpcClient,
        _,
        _module_initializer,
        _spec,
    )
    from skir_rpc import StreamingRpcClient

    class FullName:
        def __init__(_self, *, first_name: str, last_name: str) -> None: ...
        @property
        def first_name(self) -> str: ...
        @property
        def last_name(self) -> str: ...
        serializer = _

    _module_initializer.init_module(
        records=(
            _spec.Struct(
                id="full_name.skir:FullName",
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

    async def main() -> None:
        url = os.environ["RB_SERVER_URL"]
        for codec in ("identity", "gzip", "deflate"):
            async with StreamingRpcClient(
                url,
                request_compression=None if codec == "identity" else codec,
                min_compression_bytes=16,
                headers={"x-from-ts": f"py-{codec}"},
            ) as client:
                hdrs = []
                trls = []
                big = f"py-msg-{codec}-" * 12
                out = await client.invoke_remote(
                    EchoUnary, big, on_headers=hdrs.append, on_trailers=trls.append
                )
                assert out == f"rb-echo:{big}:py-{codec}", out
                assert hdrs[0].get("x-from-rb-hdr") == f"hdr:py-{codec}"
                assert trls[0].get("x-from-rb-trl") == f"trl:py-{codec}"

                person = await client.invoke_remote(
                    GreetPerson, FullName(first_name="Grace", last_name="Hopper")
                )
                assert person.first_name == "GRACE" and person.last_name == "HOPPER"

                call = client.invoke_remote(CountStream, 4)
                items = [x async for x in call]
                assert items == [0, 100, 200, 300]

                assert await client.invoke_remote(SumStream, [10, 20, 30]) == 60

                async with client.open_stream(ChatBidi) as bidi:
                    await bidi.write("hello")
                    await bidi.write("from_py")
                    bidi.end()
                    echoed = [m async for m in bidi]
                assert echoed == ["rb:HELLO", "rb:FROM_PY"]

                try:
                    await client.invoke_remote(FailDetailed, "py-req")
                    raise AssertionError("Expected RpcError")
                except RpcError as err:
                    assert err.code == "permission_denied"
                    assert err.get_detail(STR_SER) == "acl_block"
                    assert list(err.get_detail(STR_ARR_SER) or ()) == ["read", "write"]
                    assert err.get_detail(INT_SER) == 777
                    dp = err.get_detail(FullName.serializer)
                    assert dp is not None and dp.first_name == "Alan" and dp.last_name == "Turing"

                assert await client.check_health("interop") == "SERVING"

                got = []
                async for tick in client.invoke_remote(InfiniteTicks, 0):
                    got.append(tick)
                    if len(got) == 2:
                        break
                assert got == [0, 1]

        simple = SimpleRpcClient(url, headers={"x-from-ts": "py-simple"})
        assert await simple.invoke_remote_async(EchoUnary, "sp") == "rb-echo:sp:py-simple"
        assert await simple.invoke_remote_async(EchoUnary, "so", headers={"x-from-ts": "py-override"}) == "rb-echo:so:py-override"

    asyncio.run(main())
  PY

  def test_ruby_clients_against_typescript_servers
    node_bin = find_executable("node")
    skip "Node.js or TypeScript dist not available" unless node_bin && File.exist?(TS_DIST_PATH)

    stdin, stdout, stderr, wait_thr = Open3.popen3(node_bin, "--input-type=module", "-e", TS_SERVER_SCRIPT, chdir: REPO_ROOT)
    begin
      ready_line = Timeout.timeout(10.0) { stdout.gets&.strip }
      unless ready_line&.start_with?("READY ")
        err_out = stderr.read
        flunk "TypeScript server failed to start: #{ready_line.inspect}\n#{err_out}"
      end
      _, ts_url, ts_h1_url = ready_line.split(" ")

      %w[identity gzip deflate].each do |codec|
        SkirRpc::StreamingRpcClient.open(
          ts_url,
          request_compression: codec == "identity" ? nil : codec,
          min_compression_bytes: 16,
          headers: { "x-from-rb" => "rb-#{codec}" }
        ) do |client|
          seen_hdr = nil
          seen_trl = nil
          big = "msg-#{codec}-" * 15
          out = client.invoke_remote(
            EchoUnary,
            big,
            on_headers: ->(h) { seen_hdr = h },
            on_trailers: ->(t) { seen_trl = t }
          )
          assert_equal "ts-echo:#{big}:rb-#{codec}", out
          assert_equal "hdr:rb-#{codec}", seen_hdr["x-from-ts-hdr"]
          assert_equal "trl:rb-#{codec}", seen_trl["x-from-ts-trl"]

          person = client.invoke_remote(GreetPerson, FullName.new(first_name: "Katherine", last_name: "Johnson"))
          assert_equal "KATHERINE", person.first_name
          assert_equal "JOHNSON", person.last_name

          stream_call = client.invoke_remote(CountStream, 4)
          assert_equal [0, 10, 20, 30], stream_call.to_a
          assert_equal "count-ts", stream_call.headers["x-stream-hdr"]
          assert_equal "total:4", stream_call.trailers["x-stream-trl"]

          assert_equal 45, client.invoke_remote(SumStream, [5, 15, 25])

          bidi = client.open_stream(ChatBidi)
          bidi.write("hello")
          bidi.write("typescript")
          bidi.end_stream
          assert_equal %w[ts:HELLO ts:TYPESCRIPT], bidi.to_a

          err = assert_raises(Skir::RpcError) { client.invoke_remote(FailDetailed, "rb-req") }
          assert_equal "resource_exhausted", err.code
          assert_equal "ts quota 100% full 🚀 (rb-req)", err.message
          assert_equal "rate_limited", err.get_detail(STR_SER)
          assert_equal %w[bucket_a bucket_b], err.get_detail(STR_ARR_SER)
          assert_equal 429, err.get_detail(INT_SER)
          detail_person = err.get_detail(FullName.serializer)
          refute_nil detail_person
          assert_equal "Ada", detail_person.first_name
          assert_equal "Lovelace", detail_person.last_name
          assert_equal "t1", err.headers["x-ts-err-trl"]

          assert_equal "SERVING", client.check_health("interop")
        end
      end

      # Stream cancellation from Ruby -> aborts TypeScript ctx.signal
      SkirRpc::StreamingRpcClient.open(ts_url) do |client|
        got = []
        client.invoke_remote(InfiniteTicks, 0).each do |tick|
          got << tick
          break if got.length == 2
        end
        assert_equal [0, 1], got

        status = "false"
        25.times do
          status = client.invoke_remote(EchoUnary, "check_cancel")
          break if status == "true"

          sleep(0.03)
        end
        assert_equal "true", status
      end

      # Ruby SimpleRpcClient -> TS RpcServer AND TS HTTP/1.1 embedded Service
      simple = Skir::SimpleRpcClient.new(ts_url, headers: { "x-from-rb" => "simple" })
      assert_equal "ts-echo:p:simple", simple.invoke_remote(EchoUnary, "p")
      assert_equal "ts-echo:o:override", simple.invoke_remote(EchoUnary, "o", { "x-from-rb" => "override" })

      simple_h1 = Skir::SimpleRpcClient.new(ts_h1_url)
      h1_person = simple_h1.invoke_remote(GreetPerson, FullName.new(first_name: "Anders", last_name: "Hejlsberg"))
      assert_equal "h1:Anders", h1_person.first_name
      assert_equal "h1:Hejlsberg", h1_person.last_name
    ensure
      stdin.close unless stdin.closed?
      unless wait_thr.join(5.0)
        Process.kill("KILL", wait_thr.pid) rescue nil
      end
      stdout.close unless stdout.closed?
      stderr.close unless stderr.closed?
    end
  end

  def test_typescript_clients_against_ruby_servers
    node_bin = find_executable("node")
    skip "Node.js or TypeScript dist not available" unless node_bin && File.exist?(TS_DIST_PATH)

    rb_cancelled = Queue.new
    server = build_ruby_interop_server(rb_cancelled)
    addr = server.listen

    # Also start an embedded Ruby HTTP/1.1 Skir::Service
    h1_service = Skir::Service.new
    h1_service.add_method(GreetPerson) do |p|
      FullName.new(first_name: "rb-h1:#{p.first_name}", last_name: "rb-h1:#{p.last_name}")
    end
    h1_tcp = TCPServer.new("127.0.0.1", 0)
    h1_port = h1_tcp.addr[1]
    h1_running = true
    h1_thr = Thread.new do
      while h1_running
        sock = begin
          h1_tcp.accept
        rescue IOError, Errno::EBADF
          break
        end
        req_line = sock.gets
        if req_line.nil?
          sock.close
          next
        end
        verb, target = req_line.strip.split(" ", 3)
        cl = 0
        while (line = sock.gets)
          line = line.chomp
          break if line.empty?

          if line.downcase.start_with?("content-length:")
            cl = line.split(":", 2)[1].strip.to_i
          end
        end
        body =
          if verb == "GET"
            q = target.include?("?") ? target.split("?", 2)[1] : ""
            URI.decode_www_form_component(q.gsub("+", "%2B"))
          else
            cl.positive? ? sock.read(cl) : ""
          end
        raw_res = h1_service.handle_request(body, nil)
        sock.write("HTTP/1.1 #{raw_res.status_code} OK\r\nContent-Type: #{raw_res.content_type}\r\nContent-Length: #{raw_res.data.bytesize}\r\nConnection: close\r\n\r\n#{raw_res.data}")
        sock.close
      end
    end

    begin
      env = {
        "RB_SERVER_URL" => addr.url,
        "RB_H1_SERVICE_URL" => "http://127.0.0.1:#{h1_port}/"
      }
      out_str, err_str, status = Timeout.timeout(25.0) do
        Open3.capture3(env, node_bin, "--input-type=module", "-e", TS_CLIENT_SCRIPT, chdir: REPO_ROOT)
      end
      assert status.success?, "TypeScript clients failed against Ruby servers:\nSTDOUT:\n#{out_str}\nSTDERR:\n#{err_str}"
      assert_equal true, Timeout.timeout(3.0) { rb_cancelled.pop }
    ensure
      h1_running = false
      h1_tcp.close rescue nil
      h1_thr.join(1.0)
      server.shutdown(grace_period_secs: 1.0)
    end
  end

  def test_bidirectional_ruby_and_python_interop
    skip "Python skir_rpc virtualenv not available" unless File.executable?(PY_VENV_BIN)

    # Part A: Ruby clients -> Python RpcServer
    stdin, stdout, stderr, wait_thr = Open3.popen3(PY_VENV_BIN, "-c", PY_SERVER_SCRIPT, chdir: REPO_ROOT)
    begin
      ready_line = Timeout.timeout(10.0) { stdout.gets&.strip }
      unless ready_line&.start_with?("READY ")
        err_out = stderr.read
        flunk "Python server failed to start: #{ready_line.inspect}\n#{err_out}"
      end
      _, py_url = ready_line.split(" ")

      %w[identity gzip deflate].each do |codec|
        SkirRpc::StreamingRpcClient.open(
          py_url,
          request_compression: codec == "identity" ? nil : codec,
          min_compression_bytes: 16,
          headers: { "x-from-rb" => "rb2py-#{codec}" }
        ) do |client|
          seen_hdr = nil
          seen_trl = nil
          big = "rb-to-py-#{codec}-" * 12
          out = client.invoke_remote(
            EchoUnary,
            big,
            on_headers: ->(h) { seen_hdr = h },
            on_trailers: ->(t) { seen_trl = t }
          )
          assert_equal "py-echo:#{big}:rb2py-#{codec}", out
          assert_equal "hdr:rb2py-#{codec}", seen_hdr["x-from-py-hdr"]
          assert_equal "trl:rb2py-#{codec}", seen_trl["x-from-py-trl"]

          person = client.invoke_remote(GreetPerson, FullName.new(first_name: "Guido", last_name: "Rossum"))
          assert_equal "GUIDO", person.first_name
          assert_equal "ROSSUM", person.last_name

          assert_equal [0, 10, 20], client.invoke_remote(CountStream, 3).to_a
          assert_equal 30, client.invoke_remote(SumStream, [10, 20])
          assert_equal %w[py:A py:B], client.invoke_remote(ChatBidi, %w[a b]).to_a

          err = assert_raises(Skir::RpcError) { client.invoke_remote(FailDetailed, "rb") }
          assert_equal "resource_exhausted", err.code
          assert_equal "Ada", err.get_detail(FullName.serializer).first_name

          got = []
          client.invoke_remote(InfiniteTicks, 0).each do |t|
            got << t
            break if got.length == 2
          end
          assert_equal [0, 1], got
        end
      end

      simple = Skir::SimpleRpcClient.new(py_url, headers: { "x-from-rb" => "rb-simple" })
      assert_equal "py-echo:hi:rb-simple", simple.invoke_remote(EchoUnary, "hi")
    ensure
      stdin.close unless stdin.closed?
      unless wait_thr.join(5.0)
        Process.kill("KILL", wait_thr.pid) rescue nil
      end
      stdout.close unless stdout.closed?
      stderr.close unless stderr.closed?
    end

    # Part B: Python clients -> Ruby RpcServer
    rb_cancelled = Queue.new
    rb_server = build_ruby_interop_server(rb_cancelled)
    rb_addr = rb_server.listen
    begin
      env = { "RB_SERVER_URL" => rb_addr.url }
      out_str, err_str, status = Timeout.timeout(25.0) do
        Open3.capture3(env, PY_VENV_BIN, "-c", PY_CLIENT_SCRIPT, chdir: REPO_ROOT)
      end
      assert status.success?, "Python clients failed against Ruby RpcServer:\nSTDOUT:\n#{out_str}\nSTDERR:\n#{err_str}"
      assert_equal true, Timeout.timeout(3.0) { rb_cancelled.pop }
    ensure
      rb_server.shutdown(grace_period_secs: 1.0)
    end
  end

  private

  def build_ruby_interop_server(cancel_queue)
    server = SkirRpc::RpcServer.new(min_compression_bytes: 16, error_logger: ->(_) {})
    server.set_health_status("interop", "SERVING")

    server.add_method(EchoUnary) do |req, ctx|
      tag = ctx.request_headers["x-from-ts"] || "none"
      ctx.response_headers.set("x-from-rb-hdr", "hdr:#{tag}")
      ctx.response_trailers.set("x-from-rb-trl", "trl:#{tag}")
      "rb-echo:#{req}:#{tag}"
    end

    server.add_method(GreetPerson) do |p|
      FullName.new(first_name: p.first_name.upcase, last_name: p.last_name.upcase)
    end

    server.add_method(CountStream) do |n, ctx|
      Enumerator.new do |y|
        ctx.response_headers.set("x-stream-hdr", "count-rb")
        ctx.response_trailers.set("x-stream-trl", "total:#{n}")
        n.times { |i| y << (i * 100) }
      end
    end

    server.add_method(SumStream) do |reqs|
      total = 0
      reqs.each { |x| total += x }
      total
    end

    server.add_method(ChatBidi) do |reqs|
      Enumerator.new do |y|
        reqs.each { |msg| y << "rb:#{msg.upcase}" }
      end
    end

    server.add_method(FailDetailed) do |req, ctx|
      ctx.response_trailers.set("x-rb-err-trl", "r1")
      raise Skir::RpcError.new(:permission_denied, "rb denied 100% 🔒 (#{req})")
        .with_detail(STR_SER, "acl_block")
        .with_detail(STR_ARR_SER, %w[read write])
        .with_detail(INT_SER, 777)
        .with_detail(FullName.serializer, FullName.new(first_name: "Alan", last_name: "Turing"))
    end

    server.add_method(InfiniteTicks) do |start, ctx|
      ctx.add_cancel_callback { cancel_queue << true }
      Enumerator.new do |y|
        i = start
        until ctx.cancelled?
          y << i
          i += 1
          sleep(0.03)
        end
      end
    end

    server
  end

  def find_executable(cmd)
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |dir|
      full = File.join(dir, cmd)
      return full if File.executable?(full) && !File.directory?(full)
    end
    nil
  end
end
