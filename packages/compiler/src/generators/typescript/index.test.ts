import { expect } from "buckwheat";
import * as fs from "fs/promises";
import { describe, it } from "mocha";
import * as os from "os";
import * as paths from "path";
import * as ts from "typescript";
import { pathToFileURL } from "url";
import { ModuleSet } from "../../module_set.js";
import { GENERATOR } from "./index.js";

describe("skir-typescript-gen", () => {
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

          method Array(stream int32): stream bool = 105;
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

    const dtsFile = output.files.find((f) => f.path === "service.d.ts")!;
    const jsFile = output.files.find((f) => f.path === "service.js")!;
    expect(Boolean(dtsFile)).toBe(true);
    expect(Boolean(jsFile)).toBe(true);

    const methodsDtsSection = dtsFile.code.slice(
      dtsFile.code.indexOf("// Methods"),
    );
    expect(methodsDtsSection).toBe(
      [
        "// Methods",
        "// -----------------------------------------------------------------------------",
        "",
        "/** Unary ping */",
        "export const Ping: $.Method<string, string>;",
        "",
        "/** Streams matching `Event` items */",
        "export const WatchEvents: $.ResponseStreamingMethod<Filter, Event>;",
        "",
        "/** Uploads `Chunk` items and returns a `Summary` */",
        "export const UploadChunks: $.RequestStreamingMethod<Chunk, Summary>;",
        "",
        "/** Full-duplex chat */",
        "export const Chat: $.BidiStreamingMethod<ReadonlyArray<string>, string | null>;",
        "",
        "export const SyncInline: $.BidiStreamingMethod<SyncInlineRequest, SyncInlineResponse>;",
        "",
        "export const Array_: $.BidiStreamingMethod<number, boolean>;",
        "",
      ].join("\n"),
    );

    const methodsJsSection = jsFile.code.slice(
      jsFile.code.indexOf("// Methods"),
    );
    expect(methodsJsSection).toBe(
      [
        "// Methods",
        "// -----------------------------------------------------------------------------",
        "",
        "export const Ping = /*@__PURE__*/ (() => ({",
        '  name: "Ping",',
        "  number: 100,",
        '  requestSerializer: $.primitiveSerializer("string"),',
        '  responseSerializer: $.primitiveSerializer("string"),',
        '  doc: "Unary ping",',
        "}))();",
        "",
        "export const WatchEvents = /*@__PURE__*/ (() => ({",
        '  name: "WatchEvents",',
        "  number: 101,",
        "  requestSerializer: Filter.serializer,",
        "  responseSerializer: Event.serializer,",
        "  responseStream: true,",
        '  doc: "Streams matching [Event] items",',
        "}))();",
        "",
        "export const UploadChunks = /*@__PURE__*/ (() => ({",
        '  name: "UploadChunks",',
        "  number: 102,",
        "  requestSerializer: Chunk.serializer,",
        "  responseSerializer: Summary.serializer,",
        "  requestStream: true,",
        '  doc: "Uploads [Chunk] items and returns a [Summary]",',
        "}))();",
        "",
        "export const Chat = /*@__PURE__*/ (() => ({",
        '  name: "Chat",',
        "  number: 103,",
        '  requestSerializer: $.arraySerializer($.primitiveSerializer("string")),',
        '  responseSerializer: $.optionalSerializer($.primitiveSerializer("string")),',
        "  requestStream: true,",
        "  responseStream: true,",
        '  doc: "Full-duplex chat",',
        "}))();",
        "",
        "export const SyncInline = /*@__PURE__*/ (() => ({",
        '  name: "SyncInline",',
        "  number: 104,",
        "  requestSerializer: SyncInlineRequest.serializer,",
        "  responseSerializer: SyncInlineResponse.serializer,",
        "  requestStream: true,",
        "  responseStream: true,",
        '  doc: "",',
        "}))();",
        "",
        "export const Array_ = /*@__PURE__*/ (() => ({",
        '  name: "Array",',
        "  number: 105,",
        '  requestSerializer: $.primitiveSerializer("int32"),',
        '  responseSerializer: $.primitiveSerializer("bool"),',
        "  requestStream: true,",
        "  responseStream: true,",
        '  doc: "",',
        "}))();",
        "",
      ].join("\n"),
    );
  });

  it("typechecks generated .d.ts and executes generated .js streaming methods over SkirRPC", async () => {
    const repoRoot = paths.resolve(import.meta.dirname, "../../../../..");
    const skirClientJsPath = paths.join(
      repoRoot,
      "client-libraries/typescript/dist/esm/skir-client.js",
    );
    const skirClientEsm = pathToFileURL(skirClientJsPath).href;
    const skirRpcJsPath = paths.join(
      repoRoot,
      "client-libraries/typescript-rpc/dist/esm/index.js",
    );
    const skirRpcEsm = pathToFileURL(skirRpcJsPath).href;

    const tmpDir = await fs.mkdtemp(
      paths.join(os.tmpdir(), "skir-ts-stream-codegen-"),
    );
    try {
      await fs.writeFile(
        paths.join(tmpDir, "package.json"),
        JSON.stringify({ type: "module" }),
        "utf8",
      );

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

      // 1. Typecheck generated .d.ts against skir-client and skir-rpc
      const dtsOutput = GENERATOR.generateCode({
        modules,
        recordMap: moduleSet.recordMap,
        config: { clientModulePath: skirClientJsPath },
      });
      for (const file of dtsOutput.files) {
        await fs.writeFile(paths.join(tmpDir, file.path), file.code, "utf8");
      }

      const typecheckEntry = paths.join(tmpDir, "check.ts");
      await fs.writeFile(
        typecheckEntry,
        `
          import type { Service, ServiceClient } from ${JSON.stringify(skirClientJsPath)};
          import type { RpcClient, RpcServer, WebRpcClient } from ${JSON.stringify(skirRpcJsPath)};
          import { CountReq, Countdown, Echo, SumInts, Tick, UpperChat } from "./stream_api.js";

          export function verifyTypes(
            liteService: Service<unknown>,
            liteClient: ServiceClient,
            server: RpcServer,
            client: RpcClient,
            webClient: WebRpcClient,
          ): void {
            // SkirRPC Lite accepts unary Method, rejects streaming methods:
            liteService.addMethod(Echo, async (req: string) => req);
            void liteClient.invokeRemote(Echo, "hi");
            // @ts-expect-error ResponseStreamingMethod is not assignable to unary Method
            liteService.addMethod(Countdown, async () => Tick.DEFAULT);
            // @ts-expect-error RequestStreamingMethod is not assignable to unary Method
            void liteClient.invokeRemote(SumInts, 1);

            // SkirRPC infers exact handler and client call types for all 4 cardinalities:
            server.addMethod(Echo, async (req) => {
              const s: string = req;
              return s;
            });
            server.addMethod(Countdown, async function* (req) {
              const n: number = req.count;
              yield Tick.create({ seq: n });
            });
            server.addMethod(SumInts, async (reqs) => {
              let sum = 0;
              for await (const x of reqs) {
                const n: number = x;
                sum += n;
              }
              return sum;
            });
            server.addMethod(UpperChat, async function* (reqs) {
              for await (const msg of reqs) {
                const s: string = msg;
                yield s.toUpperCase();
              }
            });

            const unaryRes: Promise<string> = client.invoke(Echo, "hi");
            const serverStreamRes: AsyncIterable<Tick> = client.invoke(
              Countdown,
              CountReq.create({ count: 2 }),
            );
            void unaryRes;
            void serverStreamRes;

            // WebRpcClient supports unary + server streaming, rejects client/bidi streaming:
            const webUnary: Promise<string> = webClient.invoke(Echo, "hi");
            const webStream: AsyncIterable<Tick> = webClient.invoke(
              Countdown,
              CountReq.create({ count: 2 }),
            );
            void webUnary;
            void webStream;
            // @ts-expect-error WebRpcClient does not accept RequestStreamingMethod
            webClient.invoke(SumInts, [1, 2]);
            // @ts-expect-error WebRpcClient does not accept BidiStreamingMethod
            webClient.invoke(UpperChat, ["a"]);
          }
        `,
        "utf8",
      );

      const program = ts.createProgram([typecheckEntry], {
        target: ts.ScriptTarget.ES2022,
        module: ts.ModuleKind.NodeNext,
        moduleResolution: ts.ModuleResolutionKind.NodeNext,
        strict: true,
        skipLibCheck: true,
        noEmit: true,
      });
      const diagnostics = ts.getPreEmitDiagnostics(program);
      if (diagnostics.length > 0) {
        const formatted = ts.formatDiagnosticsWithColorAndContext(diagnostics, {
          getCurrentDirectory: () => tmpDir,
          getCanonicalFileName: (f) => f,
          getNewLine: () => "\n",
        });
        throw new Error(`TypeScript diagnostics failed:\n${formatted}`);
      }

      // 2. Execute generated .js descriptors over live RpcServer + RpcClient + WebRpcClient
      const runtimeOutput = GENERATOR.generateCode({
        modules,
        recordMap: moduleSet.recordMap,
        config: { clientModulePath: skirClientEsm },
      });
      const runtimeJsPath = paths.join(tmpDir, "stream_api.runtime.mjs");
      const jsCode = runtimeOutput.files.find(
        (f) => f.path === "stream_api.js",
      )!.code;
      await fs.writeFile(runtimeJsPath, jsCode, "utf8");

      const genMod = (await import(pathToFileURL(runtimeJsPath).href)) as any;
      const rpcMod = (await import(skirRpcEsm)) as any;

      const server = new rpcMod.RpcServer();
      try {
        server.addMethod(genMod.Echo, async (req: string) => `echo:${req}`);
        server.addMethod(genMod.Countdown, async function* (req: any) {
          for (let i = req.count; i >= 1; i--) {
            yield genMod.Tick.create({ seq: i });
          }
        });
        server.addMethod(
          genMod.SumInts,
          async (reqs: AsyncIterable<number>) => {
            let total = 0;
            for await (const n of reqs) {
              total += n;
            }
            return total;
          },
        );
        server.addMethod(
          genMod.UpperChat,
          async function* (reqs: AsyncIterable<string>) {
            for await (const s of reqs) {
              yield s.toUpperCase();
            }
          },
        );

        const addr = await server.listen({ port: 0 });
        const client = new rpcMod.RpcClient(addr.url);
        const webClient = new rpcMod.WebRpcClient(addr.url);
        try {
          expect(await client.invoke(genMod.Echo, "ping")).toBe("echo:ping");

          const ticks: number[] = [];
          for await (const t of client.invoke(
            genMod.Countdown,
            genMod.CountReq.create({ count: 3 }),
          )) {
            ticks.push(t.seq);
          }
          expect(ticks).toMatch([3, 2, 1]);

          const webTicks: number[] = [];
          for await (const t of webClient.invoke(
            genMod.Countdown,
            genMod.CountReq.create({ count: 2 }),
          )) {
            webTicks.push(t.seq);
          }
          expect(webTicks).toMatch([2, 1]);

          async function* numGen(): AsyncGenerator<number> {
            yield 10;
            yield 20;
            yield 12;
          }
          expect(await client.invoke(genMod.SumInts, numGen())).toBe(42);

          async function* chatGen(): AsyncGenerator<string> {
            yield "hello";
            yield "skir";
          }
          const replies: string[] = [];
          for await (const r of client.invoke(genMod.UpperChat, chatGen())) {
            replies.push(r);
          }
          expect(replies).toMatch(["HELLO", "SKIR"]);
        } finally {
          await client.close();
        }
      } finally {
        await server.shutdown({ gracePeriodMs: 100 });
      }
    } finally {
      await fs.rm(tmpDir, { recursive: true, force: true });
    }
  });
});
