import { expect } from "buckwheat";
import { execFile } from "child_process";
import * as fs from "fs/promises";
import { describe, it } from "mocha";
import * as os from "os";
import * as paths from "path";
import { promisify } from "util";
import { ModuleSet } from "../../module_set.js";
import { GENERATOR } from "./index.js";

const execFileAsync = promisify(execFile);

describe("skir-python-gen", () => {
  it("generates unary, server-streaming, client-streaming, and bidi-streaming method descriptors", () => {
    const pathToCode = new Map<string, string>([
      [
        "types.skir",
        `
          struct Chunk {
            data: bytes;
          }

          struct Summary {
            total_bytes: int32;
          }
        `,
      ],
      [
        "service.skir",
        `
          import { Chunk, Summary } from "types.skir";

          struct Filter {
            prefix: string;
          }

          struct Event {
            id: int32;
            name: string;
          }

          /// Unary ping
          method Ping(string): string = 100;

          /// Streams matching [Event] items
          method WatchEvents(Filter): stream Event = 101;

          /// Uploads [Chunk] items and returns a [Summary]
          method UploadChunks(stream Chunk): Summary = 102;

          /// Full-duplex chat
          method Chat(stream [string]): stream string? = 103;

          method SyncInline(
            stream struct {
              seq: int32;
            }
          ): stream enum {
            ack;
            err: string;
          } = 104;

          method True(stream int32): stream bool = 105;
        `,
      ],
    ]);

    const moduleSet = ModuleSet.compile(pathToCode, "no-cache", "strict");
    expect(moduleSet.errors).toMatch([]);

    const modules = [...moduleSet.modules.values()].map((m) => m.result);
    const output = GENERATOR.generateCode({
      modules,
      recordMap: moduleSet.recordMap,
      config: {},
    });

    const servicePy = output.files.find((f) => f.path === "service_skir.py")!;
    expect(Boolean(servicePy)).toBe(true);

    const declStart = servicePy.code.indexOf("\nPing: typing.Final[");
    const initStart = servicePy.code.indexOf(
      "\n\n_module_initializer.init_module(",
    );
    expect(declStart > 0).toBe(true);
    expect(initStart > declStart).toBe(true);

    const methodDeclarations = servicePy.code.slice(declStart + 1, initStart);
    expect(methodDeclarations).toBe(
      [
        "Ping: typing.Final[skir.Method[str, str]] = _",
        '"""Unary ping"""',
        "",
        'WatchEvents: typing.Final[skir.ResponseStreamingMethod["Filter", "Event"]] = _',
        '"""Streams matching \'Event\' items"""',
        "",
        'UploadChunks: typing.Final[skir.RequestStreamingMethod["skirout.types_skir.Chunk", "skirout.types_skir.Summary"]] = _',
        '"""Uploads \'Chunk\' items and returns a \'Summary\'"""',
        "",
        "Chat: typing.Final[skir.BidiStreamingMethod[tuple[str, ...], str | None]] = _",
        '"""Full-duplex chat"""',
        "",
        'SyncInline: typing.Final[skir.BidiStreamingMethod["SyncInlineRequest", "SyncInlineResponse"]] = _',
        "",
        "True_: typing.Final[skir.BidiStreamingMethod[int, bool]] = _",
        "",
      ].join("\n"),
    );

    const methodsSpecStart = servicePy.code.indexOf("    methods=(\n");
    const constantsSpecStart = servicePy.code.indexOf("    constants=(\n");
    expect(methodsSpecStart > initStart).toBe(true);
    expect(constantsSpecStart > methodsSpecStart).toBe(true);

    const methodsSpecSection = servicePy.code.slice(
      methodsSpecStart,
      constantsSpecStart,
    );
    expect(methodsSpecSection).toBe(
      [
        "    methods=(",
        "        _spec.Method(",
        '            name="Ping",',
        "            number=100,",
        "            request_type=_spec.PrimitiveType.STRING,",
        "            response_type=_spec.PrimitiveType.STRING,",
        '            doc="Unary ping",',
        "        ),",
        "        _spec.Method(",
        '            name="WatchEvents",',
        "            number=101,",
        '            request_type="service.skir:Filter",',
        '            response_type="service.skir:Event",',
        '            doc="Streams matching [Event] items",',
        "            response_stream=True,",
        "        ),",
        "        _spec.Method(",
        '            name="UploadChunks",',
        "            number=102,",
        '            request_type="types.skir:Chunk",',
        '            response_type="types.skir:Summary",',
        '            doc="Uploads [Chunk] items and returns a [Summary]",',
        "            request_stream=True,",
        "        ),",
        "        _spec.Method(",
        '            name="Chat",',
        "            number=103,",
        "            request_type=_spec.ArrayType(_spec.PrimitiveType.STRING),",
        "            response_type=_spec.OptionalType(_spec.PrimitiveType.STRING),",
        '            doc="Full-duplex chat",',
        "            request_stream=True,",
        "            response_stream=True,",
        "        ),",
        "        _spec.Method(",
        '            name="SyncInline",',
        "            number=104,",
        '            request_type="service.skir:SyncInlineRequest",',
        '            response_type="service.skir:SyncInlineResponse",',
        "            request_stream=True,",
        "            response_stream=True,",
        "        ),",
        "        _spec.Method(",
        '            name="True",',
        "            number=105,",
        "            request_type=_spec.PrimitiveType.INT32,",
        "            response_type=_spec.PrimitiveType.BOOL,",
        '            _var_name="True_",',
        "            request_stream=True,",
        "            response_stream=True,",
        "        ),",
        "    ),\n",
      ].join("\n"),
    );
  });

  it("initializes generated Python streaming descriptors and executes over SkirRPC", async () => {
    const repoRoot = paths.resolve(import.meta.dirname, "../../../../..");
    const venvPython = paths.join(
      repoRoot,
      "client-libraries/python-rpc/.venv/bin/python",
    );
    let pythonBin = "python3";
    try {
      await fs.access(venvPython);
      pythonBin = venvPython;
    } catch {
      // Fall back to system python3 (e.g. in Node-only CI containers).
    }

    const tmpDir = await fs.mkdtemp(
      paths.join(os.tmpdir(), "skir-py-stream-codegen-"),
    );
    try {
      const skiroutDir = paths.join(tmpDir, "skirout");
      await fs.mkdir(skiroutDir, { recursive: true });
      await fs.writeFile(paths.join(skiroutDir, "__init__.py"), "", "utf8");

      const pathToCode = new Map<string, string>([
        [
          "stream_api.skir",
          `
            struct CountReq {
              count: int32;
            }

            struct Tick {
              seq: int32;
            }

            /// Unary echo
            method Echo(string): string = 200;
            method Countdown(CountReq): stream Tick = 201;
            method SumInts(stream int32): int32 = 202;
            method UpperChat(stream string): stream string = 203;
          `,
        ],
      ]);

      const moduleSet = ModuleSet.compile(pathToCode, "no-cache", "strict");
      expect(moduleSet.errors).toMatch([]);
      const modules = [...moduleSet.modules.values()].map((m) => m.result);

      const output = GENERATOR.generateCode({
        modules,
        recordMap: moduleSet.recordMap,
        config: {},
      });
      for (const file of output.files) {
        await fs.writeFile(
          paths.join(skiroutDir, file.path),
          file.code,
          "utf8",
        );
      }

      const runnerPy = paths.join(tmpDir, "verify_codegen.py");
      await fs.writeFile(
        runnerPy,
        [
          "import asyncio",
          "import importlib.util",
          "import skir",
          "from skirout import stream_api_skir as api",
          "",
          "assert isinstance(api.Echo, skir.Method)",
          "assert api.Echo.name == 'Echo'",
          "assert api.Echo.number == 200",
          "assert api.Echo.doc == 'Unary echo'",
          "assert api.Echo.request_stream is False",
          "assert api.Echo.response_stream is False",
          "",
          "assert isinstance(api.Countdown, skir.ResponseStreamingMethod)",
          "assert api.Countdown.name == 'Countdown'",
          "assert api.Countdown.number == 201",
          "assert api.Countdown.request_stream is False",
          "assert api.Countdown.response_stream is True",
          "",
          "assert isinstance(api.SumInts, skir.RequestStreamingMethod)",
          "assert api.SumInts.name == 'SumInts'",
          "assert api.SumInts.number == 202",
          "assert api.SumInts.request_stream is True",
          "assert api.SumInts.response_stream is False",
          "",
          "assert isinstance(api.UpperChat, skir.BidiStreamingMethod)",
          "assert api.UpperChat.name == 'UpperChat'",
          "assert api.UpperChat.number == 203",
          "assert api.UpperChat.request_stream is True",
          "assert api.UpperChat.response_stream is True",
          "",
          "req = api.CountReq(count=3)",
          "assert api.Countdown.request_serializer.from_bytes(",
          "    api.Countdown.request_serializer.to_bytes(req)",
          ") == req",
          "",
          "if importlib.util.find_spec('h2') is not None:",
          "    import skir_rpc",
          "",
          "    async def run_rpc():",
          "        server = skir_rpc.RpcServer()",
          "",
          "        async def echo(s: str, ctx) -> str:",
          "            return f'echo:{s}'",
          "",
          "        async def countdown(r: api.CountReq, ctx):",
          "            for i in range(r.count, 0, -1):",
          "                yield api.Tick(seq=i)",
          "",
          "        async def sum_ints(reqs, ctx) -> int:",
          "            total = 0",
          "            async for n in reqs:",
          "                total += n",
          "            return total",
          "",
          "        async def upper_chat(reqs, writer, ctx) -> None:",
          "            async for msg in reqs:",
          "                await writer.write(msg.upper())",
          "",
          "        server.add_method(api.Echo, echo)",
          "        server.add_method(api.Countdown, countdown)",
          "        server.add_method(api.SumInts, sum_ints)",
          "        server.add_method(",
          "            api.UpperChat,",
          "            skir_rpc.using_stream_writer(upper_chat, high_water_mark=4),",
          "        )",
          "",
          "        addr = await server.listen(port=0)",
          "        simple_client = skir.SimpleRpcClient(addr.url)",
          "        client = skir_rpc.StreamingRpcClient(addr.url)",
          "        try:",
          "            assert await simple_client.invoke_remote_async(api.Echo, 'simple') == 'echo:simple'",
          "            assert await client.invoke_remote(api.Echo, 'ping') == 'echo:ping'",
          "",
          "            ticks = [",
          "                t.seq",
          "                async for t in client.invoke_remote(api.Countdown, api.CountReq(count=3))",
          "            ]",
          "            assert ticks == [3, 2, 1], ticks",
          "",
          "            async def nums():",
          "                for v in (10, 20, 12):",
          "                    yield v",
          "",
          "            assert await client.invoke_remote(api.SumInts, nums()) == 42",
          "",
          "            async def words():",
          "                for w in ('hello', 'skir'):",
          "                    yield w",
          "",
          "            replies = [r async for r in client.invoke_remote(api.UpperChat, words())]",
          "            assert replies == ['HELLO', 'SKIR'], replies",
          "        finally:",
          "            await client.close()",
          "            await server.shutdown(grace_period_secs=0.1)",
          "",
          "    asyncio.run(run_rpc())",
          "",
        ].join("\n"),
        "utf8",
      );

      const pythonPath = [
        tmpDir,
        paths.join(repoRoot, "client-libraries/python"),
        paths.join(repoRoot, "client-libraries/python-rpc/src"),
      ].join(paths.delimiter);

      await execFileAsync(pythonBin, [runnerPy], {
        env: {
          ...process.env,
          PYTHONPATH: pythonPath,
        },
      });
    } finally {
      await fs.rm(tmpDir, { recursive: true, force: true });
    }
  });
});
