import { afterEach, describe, it } from "mocha";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import * as fs from "node:fs";
import * as https from "node:https";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";
import {
  arraySerializer,
  primitiveSerializer,
  ServiceClient,
  ServiceError,
  SimpleRpcClient,
  type BidiStreamingMethod,
  type Method,
  type RequestStreamingMethod,
  type ResponseStreamingMethod,
} from "skir-client";
import {
  CONTENT_TYPE_SKIR,
  encodeEnvelopeFrame,
  FrameDecoder,
} from "../src/framing.js";
import {
  RpcError,
  RpcServer,
  StreamingRpcClient,
  usingStreamWriter,
  WebStreamingRpcClient,
  type ClientInterceptor,
  type HeadersInit,
  type ServerInterceptor,
} from "../src/index.js";

const strSer = primitiveSerializer("string");
const intSer = primitiveSerializer("int32");

const EchoMethod: Method<string, string> = {
  name: "Echo",
  number: 1001,
  requestSerializer: strSer,
  responseSerializer: strSer,
  doc: "Echoes the input string",
};

const CountdownMethod: ResponseStreamingMethod<number, number> = {
  name: "Countdown",
  number: 1002,
  requestSerializer: intSer,
  responseSerializer: intSer,
  responseStream: true,
  doc: "Streams integers from N down to 1",
};

const SumStreamMethod: RequestStreamingMethod<number, number> = {
  name: "SumStream",
  number: 1003,
  requestSerializer: intSer,
  responseSerializer: intSer,
  requestStream: true,
  doc: "Sums all streamed integers",
};

const ChatMethod: BidiStreamingMethod<string, string> = {
  name: "Chat",
  number: 1004,
  requestSerializer: strSer,
  responseSerializer: strSer,
  requestStream: true,
  responseStream: true,
  doc: "Full-duplex echo chat",
};

async function reserveEphemeralPort(): Promise<number> {
  const srv = net.createServer();
  await new Promise<void>((resolve, reject) => {
    srv.once("error", reject);
    srv.listen(0, "127.0.0.1", () => resolve());
  });
  const port = (srv.address() as net.AddressInfo).port;
  await new Promise<void>((resolve) => srv.close(() => resolve()));
  return port;
}

describe("SkirRPC HTTP/2 & Web end-to-end suite", () => {
  const cleanups: Array<() => Promise<void>> = [];

  afterEach(async () => {
    while (cleanups.length > 0) {
      const fn = cleanups.pop()!;
      await fn().catch(() => {});
    }
  });

  it("supports unary RPCs with dense JSON serialization, universal fromBytes deserialization (including Skir binary frames), headers/trailers & method rename resilience", async () => {
    const server = new RpcServer();
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));
    server.addMethod(EchoMethod, async (req, ctx) => {
      const prefix = ctx.requestHeaders.get("x-prefix") ?? "";
      ctx.responseHeaders.set("x-server-header", "initial-ok");
      ctx.responseTrailers.set("x-server-trailer", "trailing-ok");
      return `${prefix}:${req}`;
    });

    const addr = await server.listen({ port: 0, basePath: "/myapi" });
    const client = new StreamingRpcClient(addr.url, {
      headers: { "x-prefix": ">>" },
    });
    cleanups.push(() => client.close());

    let receivedHeaders = new Headers();
    let receivedTrailers = new Headers();
    const response = await client.invokeRemote(EchoMethod, "hello 🐒", {
      onHeaders: (h) => {
        receivedHeaders = h;
      },
      onTrailers: (t) => {
        receivedTrailers = t;
      },
    });
    assert.equal(response, ">>:hello 🐒");
    assert.equal(receivedHeaders.get("x-server-header"), "initial-ok");
    assert.equal(receivedTrailers.get("x-server-trailer"), "trailing-ok");

    // Forward/backward wire compatibility: send a Skir binary (`toBytes`) frame
    // with Content-Type `application/skir` and verify `RpcServer` decodes it via `fromBytes()`.
    const binaryPayload = new Uint8Array(
      strSer.toBytes("binary-frame-input").toBuffer(),
    );
    const binaryFrame = await encodeEnvelopeFrame(binaryPayload, {});
    const rawRes = await fetch(`${addr.url}/Echo:1001`, {
      method: "POST",
      headers: {
        "content-type": CONTENT_TYPE_SKIR,
        "x-prefix": "bin",
      },
      body: binaryFrame as Uint8Array<ArrayBuffer>,
    });
    assert.equal(rawRes.status, 200);
    const respBytes = new Uint8Array(await rawRes.arrayBuffer());
    const decoder = new FrameDecoder({});
    const frames = await decoder.push(respBytes);
    decoder.finish();
    assert.equal(frames.length, 2);
    assert.equal(frames[0]?.kind, "message");
    if (frames[0]?.kind === "message") {
      const decodedReply = strSer.fromBytes(
        frames[0].payload.slice().buffer as ArrayBuffer,
      );
      assert.equal(decodedReply, "bin:binary-frame-input");
    }

    // Method rename resilience: routing uses stable method number 1001!
    const RenamedEcho: Method<string, string> = {
      ...EchoMethod,
      name: "RenamedEcho",
    };
    const renamedResp = await client.invokeRemote(RenamedEcho, "still works");
    assert.equal(renamedResp, ">>:still works");
  });

  it("supports server-streaming RPCs, mid-stream errors via 0x02 trailers, and client cancellation", async () => {
    let serverObservedAbort = false;
    let notifyServerAbort!: () => void;
    const serverAbortedPromise = new Promise<void>((res) => {
      notifyServerAbort = res;
    });

    const InfiniteTickMethod: ResponseStreamingMethod<number, number> = {
      name: "InfiniteTick",
      number: 1005,
      requestSerializer: intSer,
      responseSerializer: intSer,
      responseStream: true,
      doc: "",
    };

    const server = new RpcServer();
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));
    server.addMethod(CountdownMethod, async function* (start, ctx) {
      ctx.responseHeaders.set("x-stream-mode", "countdown");
      ctx.flushResponseHeaders();
      for (let i = start; i >= 1; i--) {
        if (i === 1 && start === 99) {
          ctx.responseTrailers.set("x-partial-items", "98");
          throw new RpcError("aborted", "aborted at final item");
        }
        yield i;
      }
      ctx.responseTrailers.set("x-completed", "true");
    });

    server.addMethod(InfiniteTickMethod, async function* (_req, ctx) {
      ctx.signal.addEventListener(
        "abort",
        () => {
          serverObservedAbort = true;
          notifyServerAbort();
        },
        { once: true },
      );
      let tick = 1;
      while (!ctx.signal.aborted) {
        yield tick++;
        await new Promise((r) => setTimeout(r, 15));
      }
    });

    const addr = await server.listen({ port: 0, basePath: "/rpc" });
    const client = new StreamingRpcClient(addr.url);
    cleanups.push(() => client.close());

    // 1. Complete server stream (5..1)
    const streamCall = client.invokeRemote(CountdownMethod, 5);
    const hdrs = await streamCall.headers;
    assert.equal(hdrs.get("x-stream-mode"), "countdown");

    const items: number[] = [];
    for await (const item of streamCall) {
      items.push(item);
    }
    assert.deepEqual(items, [5, 4, 3, 2, 1]);
    const trls = await streamCall.trailers;
    assert.equal(trls.get("x-completed"), "true");

    // 2. Empty server stream (0 items)
    const emptyItems: number[] = [];
    for await (const item of client.invokeRemote(CountdownMethod, 0)) {
      emptyItems.push(item);
    }
    assert.deepEqual(emptyItems, []);

    // 3. Mid-stream error surfaced cleanly after receiving 98 items
    const partial: number[] = [];
    await assert.rejects(
      async () => {
        for await (const item of client.invokeRemote(CountdownMethod, 99)) {
          partial.push(item);
        }
      },
      (err: unknown) =>
        err instanceof RpcError &&
        err.code === "aborted" &&
        err.message === "aborted at final item" &&
        err.headers.get("x-partial-items") === "98",
    );
    assert.equal(partial.length, 98);

    // 4. Client cancellation propagates RST_STREAM -> ctx.signal on server
    const tickCall = client.invokeRemote(InfiniteTickMethod, 0);
    const seenTicks: number[] = [];
    await assert.rejects(
      async () => {
        for await (const t of tickCall) {
          seenTicks.push(t);
          if (seenTicks.length === 3) {
            tickCall.cancel("enough ticks");
          }
        }
      },
      (err: unknown) => err instanceof RpcError && err.code === "cancelled",
    );
    await serverAbortedPromise;
    assert.equal(serverObservedAbort, true);
  });

  it("supports client-streaming and full-duplex bidirectional-streaming RPCs", async () => {
    const server = new RpcServer();
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));
    server.addMethod(SumStreamMethod, async (requests) => {
      let sum = 0;
      for await (const n of requests) {
        sum += n;
      }
      return sum;
    });

    server.addMethod(ChatMethod, async function* (requests) {
      for await (const msg of requests) {
        yield `ack:${msg}`;
      }
    });

    const addr = await server.listen({ port: 0 });
    const client = new StreamingRpcClient(addr.url);
    cleanups.push(() => client.close());

    // 1. Client-streaming via AsyncGenerator
    async function* genNumbers(): AsyncIterable<number> {
      for (let i = 1; i <= 10; i++) {
        yield i;
      }
    }
    const sum1 = await client.invokeRemote(SumStreamMethod, genNumbers());
    assert.equal(sum1, 55);

    // 2. Client-streaming via imperative writable call
    const writable = client.openStream(SumStreamMethod);
    await writable.write(100);
    await writable.write(200);
    await writable.write(50);
    writable.end();
    assert.equal(await writable.response, 350);

    // 3. True full-duplex ping-pong bidi-streaming (client reads reply #1 BEFORE sending msg #2!)
    const duplex = client.openStream(ChatMethod);
    const iter = duplex[Symbol.asyncIterator]();

    await duplex.write("ping-1");
    const r1 = await iter.next();
    assert.deepEqual(r1, { value: "ack:ping-1", done: false });

    await duplex.write("ping-2");
    const r2 = await iter.next();
    assert.deepEqual(r2, { value: "ack:ping-2", done: false });

    duplex.end();
    const end = await iter.next();
    assert.equal(end.done, true);
  });

  it("supports end-to-end compression (gzip, br, deflate), deadlines, cascading parentContext, auth, typed error details, and interceptors", async () => {
    const traceLog: string[] = [];

    const serverInterceptor: ServerInterceptor<{ user: string }> =
      async function* (call, next) {
        traceLog.push(
          `srv-before:${call.context.method.name}:${call.context.auth.user}`,
        );
        yield* next(call.requests);
        traceLog.push(`srv-after:${call.context.method.name}`);
      };

    const clientInterceptor: ClientInterceptor = (call, requests, next) => {
      traceLog.push(`cli-start:${call.method.name}`);
      call.headers.set("x-from-interceptor", "yes");
      return next(call, requests);
    };

    const SlowMethod: Method<number, number> = {
      name: "Slow",
      number: 2001,
      requestSerializer: intSer,
      responseSerializer: intSer,
      doc: "",
    };

    const backendHolder: { client?: StreamingRpcClient } = {};

    const ProxyMethod: Method<number, number> = {
      name: "ProxySlow",
      number: 2002,
      requestSerializer: intSer,
      responseSerializer: intSer,
      doc: "",
    };

    const server = new RpcServer<{ user: string }>({
      responseCompression: "br",
      minCompressionBytes: 32,
      interceptors: [serverInterceptor],
      authExtractor: (meta): { user: string } => {
        const token = meta.get("authorization");
        if (token !== "Bearer secret-token") {
          throw new RpcError("unauthenticated", "missing or invalid token");
        }
        return { user: "alice" };
      },
    });
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));

    server.addMethod(EchoMethod, async (req, ctx) => {
      if (req === "FAIL_DETAIL") {
        throw new RpcError("invalid_argument", "bad input", {
          detail: '["field_a","field_b"]',
          headers: { "x-err-hint": "fix-field" },
        });
      }
      if (req === "FAIL_SERVICE_ERR") {
        throw new ServiceError({
          statusCode: 409,
          desc: "Conflict",
          message: "duplicate key",
        });
      }
      assert.equal(ctx.requestHeaders.get("x-from-interceptor"), "yes");
      return `${ctx.auth.user}:${req}`;
    });

    server.addMethod(SlowMethod, async (sleepMs, ctx) => {
      await new Promise<void>((resolve, reject) => {
        const t = setTimeout(resolve, sleepMs);
        ctx.signal.addEventListener(
          "abort",
          () => {
            clearTimeout(t);
            reject(ctx.signal.reason);
          },
          { once: true },
        );
      });
      return sleepMs;
    });

    server.addMethod(ProxyMethod, async (sleepMs, ctx) => {
      return backendHolder.client!.invokeRemote(SlowMethod, sleepMs, {
        parentContext: ctx,
      });
    });

    const addr = await server.listen({ port: 0, basePath: "/rpc" });
    backendHolder.client = new StreamingRpcClient(addr.url, {
      headers: { authorization: "Bearer secret-token" },
    });
    cleanups.push(() => backendHolder.client!.close());

    const authedClient = new StreamingRpcClient(addr.url, {
      headers: (): Promise<HeadersInit> =>
        Promise.resolve({ authorization: "Bearer secret-token" }),
      requestCompression: "gzip",
      minCompressionBytes: 32,
    }).use(clientInterceptor);
    cleanups.push(() => authedClient.close());

    const unauthedClient = new StreamingRpcClient(addr.url);
    cleanups.push(() => unauthedClient.close());

    // 1. Compressed large payload (gzip request -> br response) + interceptors
    const bigText = "Compressible payload ".repeat(60);
    const echoed = await authedClient.invokeRemote(EchoMethod, bigText);
    assert.equal(echoed, `alice:${bigText}`);
    assert.deepEqual(traceLog, [
      "cli-start:Echo",
      "srv-before:Echo:alice",
      "srv-after:Echo",
    ]);

    // 2. Unauthenticated call rejected with UNAUTHENTICATED
    await assert.rejects(
      () => unauthedClient.invokeRemote(EchoMethod, "hi"),
      (err: unknown) =>
        err instanceof RpcError && err.code === "unauthenticated",
    );

    // 3. Structured error detail + custom error trailing metadata
    await assert.rejects(
      () => authedClient.invokeRemote(EchoMethod, "FAIL_DETAIL"),
      (err: unknown) => {
        if (!(err instanceof RpcError)) return false;
        assert.equal(err.code, "invalid_argument");
        assert.equal(err.headers.get("x-err-hint"), "fix-field");
        assert.equal(err.detail, '["field_a","field_b"]');
        return true;
      },
    );

    // 4. ServiceError thrown inside handler maps to ALREADY_EXISTS (409)
    await assert.rejects(
      () => authedClient.invokeRemote(EchoMethod, "FAIL_SERVICE_ERR"),
      (err: unknown) =>
        err instanceof RpcError &&
        err.code === "already_exists" &&
        err.message === "duplicate key",
    );

    // 5. Cascading deadline propagation through ProxyMethod -> SlowMethod
    await assert.rejects(
      () => authedClient.invokeRemote(ProxyMethod, 500, { timeoutMs: 60 }),
      (err: unknown) =>
        err instanceof RpcError && err.code === "deadline_exceeded",
    );
  });

  it("supports browser-compatible WebStreamingRpcClient (skir-rpc/web) over fetch() for unary, response-streaming, gzip compression, metadata, and errors", async () => {
    let serverObservedWebCancel = false;
    let notifyWebCancel!: () => void;
    const webCancelPromise = new Promise<void>((res) => {
      notifyWebCancel = res;
    });

    const InfiniteWebStream: ResponseStreamingMethod<number, number> = {
      name: "InfiniteWebStream",
      number: 4001,
      requestSerializer: intSer,
      responseSerializer: intSer,
      responseStream: true,
      doc: "",
    };

    const server = new RpcServer({
      responseCompression: "gzip",
      minCompressionBytes: 32,
    });
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));

    server.addMethod(EchoMethod, (req, ctx) => {
      if (req === "WEB_ERR") {
        throw new RpcError("permission_denied", "web denied", {
          detail: '["missing_scope"]',
          headers: { "x-web-err-trailer": "denied-meta" },
        });
      }
      ctx.responseHeaders.set("x-web-header", "h-val");
      ctx.responseTrailers.set("x-web-trailer", "t-val");
      return `${ctx.requestHeaders.get("x-client") ?? "?"}:${req}`;
    });

    server.addMethod(CountdownMethod, async function* (n, ctx) {
      ctx.responseHeaders.set("x-stream-hdr", "yes");
      ctx.flushResponseHeaders();
      for (let i = n; i >= 1; i--) {
        if (i === 2 && n === 50) {
          throw new RpcError("resource_exhausted", "quota hit mid-stream");
        }
        yield i;
      }
      ctx.responseTrailers.set("x-stream-trl", "complete");
    });

    server.addMethod(InfiniteWebStream, async function* (_n, ctx) {
      ctx.signal.addEventListener(
        "abort",
        () => {
          serverObservedWebCancel = true;
          notifyWebCancel();
        },
        { once: true },
      );
      let k = 1;
      while (!ctx.signal.aborted) {
        yield k++;
        await new Promise((r) => setTimeout(r, 15));
      }
    });

    const addr = await server.listen({ port: 0, basePath: "/webapi" });
    const webClient: WebStreamingRpcClient = new WebStreamingRpcClient(
      addr.url,
      {
        headers: { "x-client": "browser" },
        requestCompression: "gzip",
        minCompressionBytes: 32,
      },
    );

    // 1. Unary + gzip request/response + headers & 0x02 trailers via onHeaders/onTrailers
    const largeInput = "Browser fetch SkirRPC ".repeat(30);
    let webHeaders = new Headers();
    let webTrailers = new Headers();
    const unaryResp = await webClient.invokeRemote(EchoMethod, largeInput, {
      onHeaders: (h) => {
        webHeaders = h;
      },
      onTrailers: (t) => {
        webTrailers = t;
      },
    });
    assert.equal(unaryResp, `browser:${largeInput}`);
    assert.equal(webHeaders.get("x-web-header"), "h-val");
    assert.equal(webTrailers.get("x-web-trailer"), "t-val");

    // 2. Typed error details & error trailers over fetch() (including onHeaders/onTrailers on error!)
    let errHeadersSeen = false;
    let errTrailers = new Headers();
    await assert.rejects(
      () =>
        webClient.invokeRemote(EchoMethod, "WEB_ERR", {
          onHeaders: () => {
            errHeadersSeen = true;
          },
          onTrailers: (t) => {
            errTrailers = t;
          },
        }),
      (err: unknown) => {
        if (!(err instanceof RpcError)) return false;
        assert.equal(err.code, "permission_denied");
        assert.equal(err.message, "web denied");
        assert.equal(err.headers.get("x-web-err-trailer"), "denied-meta");
        assert.equal(err.detail, '["missing_scope"]');
        return true;
      },
    );
    assert.equal(errHeadersSeen, true);
    assert.equal(errTrailers.get("x-web-err-trailer"), "denied-meta");

    // 3. Server-streaming over fetch() + ReadableStream
    const call = webClient.invokeRemote(CountdownMethod, 4);
    assert.equal((await call.headers).get("x-stream-hdr"), "yes");
    const collected: number[] = [];
    for await (const val of call) {
      collected.push(val);
    }
    assert.deepEqual(collected, [4, 3, 2, 1]);
    assert.equal((await call.trailers).get("x-stream-trl"), "complete");

    // 4. Mid-stream error over fetch()
    const partialWeb: number[] = [];
    await assert.rejects(
      async () => {
        for await (const val of webClient.invokeRemote(CountdownMethod, 50)) {
          partialWeb.push(val);
        }
      },
      (err: unknown) =>
        err instanceof RpcError &&
        err.code === "resource_exhausted" &&
        err.message === "quota hit mid-stream",
    );
    assert.equal(partialWeb.length, 48);

    // 5. Client cancellation over fetch() aborts server handler
    const infCall = webClient.invokeRemote(InfiniteWebStream, 0);
    const seenWeb: number[] = [];
    await assert.rejects(
      async () => {
        for await (const t of infCall) {
          seenWeb.push(t);
          if (seenWeb.length === 2) {
            infCall.cancel("close tab");
          }
        }
      },
      (err: unknown) => err instanceof RpcError && err.code === "cancelled",
    );
    await webCancelPromise;
    assert.equal(serverObservedWebCancel, true);

    // 6. Health Check via WebTransport
    assert.equal(await webClient.checkHealth(""), "SERVING");
  });

  it("supports dynamic DNS re-resolution (adding and evicting endpoints without dropping calls), round-robin failover, Health Watch, and Reflection", async () => {
    const server1 = new RpcServer();
    const server2 = new RpcServer();
    cleanups.push(() => server1.shutdown({ gracePeriodMs: 100 }));
    cleanups.push(() => server2.shutdown({ gracePeriodMs: 100 }));

    server1.addMethod(EchoMethod, () => "from-1");
    server2.addMethod(EchoMethod, () => "from-2");

    let flakyAttempts = 0;
    const FlakyMethod: Method<string, string> = {
      name: "Flaky",
      number: 3001,
      requestSerializer: strSer,
      responseSerializer: strSer,
      doc: "Fails twice with UNAVAILABLE then succeeds",
    };
    const flakyHandler = (req: string): string => {
      flakyAttempts++;
      if (flakyAttempts < 3) {
        throw new RpcError("unavailable", "transient overload");
      }
      return `recovered:${req}`;
    };
    server1.addMethod(FlakyMethod, flakyHandler);
    server2.addMethod(FlakyMethod, flakyHandler);

    const a1 = await server1.listen({ port: 0, basePath: "/api" });
    const a2 = await server2.listen({ port: 0, basePath: "/api" });

    // Dynamic DNS records controlled by test: start with [server1] only.
    let currentDnsRecords: Array<{
      readonly address: string;
      readonly family: number;
      readonly port?: number;
    }> = [{ address: "127.0.0.1", family: 4, port: a1.port }];

    const dnsClient = new StreamingRpcClient(
      `dns:///my-headless-svc:${a1.port}/api`,
      {
        loadBalancingPolicy: "round_robin",
        dnsRefreshIntervalMs: 40,
        dnsResolver: async (): Promise<typeof currentDnsRecords> =>
          currentDnsRecords,
        keepaliveIntervalMs: 100,
      },
    );
    cleanups.push(() => dnsClient.close());

    // Phase 1: Only server1 is in DNS
    assert.equal(await dnsClient.invokeRemote(EchoMethod, "x"), "from-1");
    assert.equal(await dnsClient.invokeRemote(EchoMethod, "x"), "from-1");

    // Phase 2: Scale out DNS to [server1, server2] and wait for automatic periodic DNS refresh!
    currentDnsRecords = [
      { address: "127.0.0.1", family: 4, port: a1.port },
      { address: "127.0.0.1", family: 4, port: a2.port },
    ];
    await new Promise((r) => setTimeout(r, 70));

    const phase2Responses = [
      await dnsClient.invokeRemote(EchoMethod, "x"),
      await dnsClient.invokeRemote(EchoMethod, "x"),
      await dnsClient.invokeRemote(EchoMethod, "x"),
      await dnsClient.invokeRemote(EchoMethod, "x"),
    ];
    assert.equal(phase2Responses.filter((s) => s === "from-1").length, 2);
    assert.equal(phase2Responses.filter((s) => s === "from-2").length, 2);

    // Unary retry policy check while server1 is still active
    const recovered = await dnsClient.invokeRemote(FlakyMethod, "ok", {
      retryPolicy: {
        maxAttempts: 4,
        initialBackoffMs: 10,
        jitter: false,
      },
    });
    assert.equal(recovered, "recovered:ok");
    assert.ok(flakyAttempts >= 3);

    // Built-in Health Check, HTTP /healthz, Health Watch stream, and Reflection
    assert.equal(await dnsClient.checkHealth(""), "SERVING");
    const httpHealth = await fetch(`${a1.url}/healthz`);
    assert.equal(httpHealth.status, 200);
    assert.equal(await httpHealth.text(), "SERVING");

    server1.setHealthStatus("orders", "SERVING");
    const watchCall = dnsClient.watchHealth("orders");
    const watchIter = watchCall[Symbol.asyncIterator]();
    assert.equal((await watchIter.next()).value, "SERVING");
    server1.setHealthStatus("orders", "NOT_SERVING");
    assert.equal((await watchIter.next()).value, "NOT_SERVING");
    watchCall.cancel();

    const listRes = await fetch(`${a1.url}?list`);
    assert.equal(listRes.status, 200);
    const listPayload = (await listRes.json()) as { methods: unknown[] };
    assert.equal(listPayload.methods.length, 2);

    // Phase 3: Rotate DNS to [server2] only and shut down server1 — calls seamlessly route to server2!
    currentDnsRecords = [{ address: "127.0.0.1", family: 4, port: a2.port }];
    await dnsClient.refreshDns();
    await server1.shutdown({ gracePeriodMs: 50 });

    assert.equal(await dnsClient.invokeRemote(EchoMethod, "x"), "from-2");
    assert.equal(await dnsClient.invokeRemote(EchoMethod, "x"), "from-2");
  });

  it("supports waitForReady (waiting for a delayed server startup and respecting deadlines) and MAX_CONCURRENT_STREAMS multi-session scaling", async () => {
    // 1. `waitForReady: true` queues the call until the server starts listening 100ms later!
    const delayedPort = await reserveEphemeralPort();
    const delayedUrl = `http://127.0.0.1:${delayedPort}/ready-test`;

    const fastFailClient = new StreamingRpcClient(delayedUrl);
    cleanups.push(() => fastFailClient.close());

    // Without waitForReady, fails fast with UNAVAILABLE
    await assert.rejects(
      () => fastFailClient.invokeRemote(EchoMethod, "fail-fast"),
      (err: unknown) => err instanceof RpcError && err.code === "unavailable",
    );

    // With waitForReady + impossible deadline when server never starts -> DEADLINE_EXCEEDED
    const deadPort = await reserveEphemeralPort();
    const deadClient = new StreamingRpcClient(`http://127.0.0.1:${deadPort}`, {
      waitForReady: true,
    });
    cleanups.push(() => deadClient.close());
    await assert.rejects(
      () => deadClient.invokeRemote(EchoMethod, "never-up", { timeoutMs: 80 }),
      (err: unknown) =>
        err instanceof RpcError && err.code === "deadline_exceeded",
    );

    // Start RPC with waitForReady BEFORE server binds, then start server 90ms later!
    const delayedServer = new RpcServer({ maxConcurrentStreams: 2 });
    cleanups.push(() => delayedServer.shutdown({ gracePeriodMs: 100 }));
    delayedServer.addMethod(EchoMethod, async (req) => {
      await new Promise((r) => setTimeout(r, 40));
      return `ready:${req}`;
    });

    const readyClient = new StreamingRpcClient(delayedUrl, {
      waitForReady: true,
      maxSessionsPerEndpoint: 4,
    });
    cleanups.push(() => readyClient.close());

    const pendingCall = readyClient.invokeRemote(EchoMethod, "booted", {
      timeoutMs: 2_000,
    });
    await new Promise((r) => setTimeout(r, 90));
    await delayedServer.listen({
      port: delayedPort,
      host: "127.0.0.1",
      basePath: "/ready-test",
    });

    assert.equal(await pendingCall, "ready:booted");
    assert.equal(readyClient.activeSessionCount, 1);

    // 2. Multi-session scaling & overflow queuing when concurrent streams exceed server's `maxConcurrentStreams: 2`!
    // Fire 12 concurrent slow RPCs: with maxConcurrentStreams=2 and maxSessionsPerEndpoint=4 (8 parallel slots),
    // Http2Transport scales out to 4 parallel HTTP/2 sessions and queues the remaining 4 calls without NGHTTP2_REFUSED_STREAM!
    const burstResults = await Promise.all(
      Array.from({ length: 12 }, (_, idx) =>
        readyClient.invokeRemote(EchoMethod, `msg-${idx}`),
      ),
    );
    assert.equal(burstResults.length, 12);
    assert.equal(burstResults[0], "ready:msg-0");
    assert.equal(burstResults[11], "ready:msg-11");
    assert.equal(readyClient.activeSessionCount, 4);
  });

  it("supports the simple HTTP/JSON protocol (GET, POST, readable JSON, ?list, ?studio) AND TLS HTTP/2 + HTTP/1.1 on the same port", async () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "skir-rpc-tls-"));
    const keyPath = path.join(tmpDir, "key.pem");
    const certPath = path.join(tmpDir, "cert.pem");
    execFileSync(
      "openssl",
      [
        "req",
        "-x509",
        "-newkey",
        "ec",
        "-pkeyopt",
        "ec_paramgen_curve:prime256v1",
        "-nodes",
        "-keyout",
        keyPath,
        "-out",
        certPath,
        "-days",
        "1",
        "-subj",
        "/CN=localhost",
        "-addext",
        "subjectAltName=DNS:localhost,IP:127.0.0.1",
      ],
      { stdio: "ignore" },
    );
    const key = fs.readFileSync(keyPath);
    const cert = fs.readFileSync(certPath);
    cleanups.push(async () => {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    });

    // A. Cleartext server tested with default simple-protocol ServiceClient (GET, POST, and invoke)
    const cleartextServer = new RpcServer();
    cleanups.push(() => cleartextServer.shutdown({ gracePeriodMs: 100 }));
    cleartextServer.addMethod(EchoMethod, (req, ctx) => {
      if (req === "FAIL_SIMPLE_DETAIL") {
        throw new RpcError("invalid_argument", "simple bad", {
          detail: "café % detail\nline2",
        });
      }
      return `${ctx.protocol}-served:${req}`;
    });
    cleartextServer.addMethod(CountdownMethod, async function* (n) {
      yield n;
    });
    const clearAddr = await cleartextServer.listen({
      port: 0,
      basePath: "/myapi",
    });

    // B. TLS server tested with both HTTP/2 ServiceClient (h2 ALPN) and HTTPS/1.1
    const tlsServer = new RpcServer({
      tls: { key, cert },
    });
    cleanups.push(() => tlsServer.shutdown({ gracePeriodMs: 100 }));
    tlsServer.addMethod(EchoMethod, (req) => `tls:${req}`);
    const tlsAddr = await tlsServer.listen({ port: 0, basePath: "/myapi" });
    const tlsClient = new StreamingRpcClient(tlsAddr.url, {
      tls: { ca: cert, servername: "localhost" },
    });
    cleanups.push(() => tlsClient.close());

    // 1. `SimpleRpcClient` (and legacy `ServiceClient` alias) calling `RpcServer`!
    const simpleClient = new SimpleRpcClient(clearAddr.url);
    const legacyClient: ServiceClient = new ServiceClient(clearAddr.url);
    assert.equal(
      await simpleClient.invokeRemote(EchoMethod, "via-invoke"),
      "simple-served:via-invoke",
    );
    assert.equal(
      await legacyClient.invokeRemote(
        EchoMethod,
        "Alice+Bob 100% [C++] {C#}? a=b",
        "GET",
      ),
      "simple-served:Alice+Bob 100% [C++] {C#}? a=b",
    );
    assert.equal(
      await simpleClient.invokeRemote(EchoMethod, "via-post", {
        httpMethod: "POST",
      }),
      "simple-served:via-post",
    );
    await assert.rejects(
      () => simpleClient.invokeRemote(EchoMethod, "FAIL_SIMPLE_DETAIL"),
      (err: unknown) =>
        err instanceof RpcError &&
        err.code === "invalid_argument" &&
        err.message === "simple bad" &&
        err.detail === "café % detail\nline2",
    );

    // 2. Simple readable JSON POST format (`{"method":"Echo","request":"hi"}`)
    const readablePost = await fetch(clearAddr.url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ method: "Echo", request: "json-body" }),
    });
    assert.equal(readablePost.status, 200);
    assert.equal(await readablePost.json(), "simple-served:json-body");

    // 3. `?list` and `?studio` endpoints
    const listRes = await fetch(`${clearAddr.url}?list`);
    assert.equal(listRes.status, 200);
    const listJson = (await listRes.json()) as {
      methods: Array<{
        method: string;
        responseStream: boolean;
      }>;
    };
    assert.equal(listJson.methods.length, 2);
    assert.equal(
      listJson.methods.find((m) => m.method === "Countdown")?.responseStream,
      true,
    );

    const studioRes = await fetch(`${clearAddr.url}?studio`);
    assert.equal(studioRes.status, 200);
    assert.match(await studioRes.text(), /skir-studio-app/);

    // 4. Calling a streaming method over simple HTTP/JSON returns clean 400 error
    const badSimpleStream = await fetch(`${clearAddr.url}?Countdown:1002::5`);
    assert.equal(badSimpleStream.status, 400);
    assert.match(
      await badSimpleStream.text(),
      /requires the SkirRPC framed protocol/,
    );

    // 5. TLS HTTP/2 ALPN RPC + HTTPS/1.1 `?list` on the exact same TLS port!
    assert.equal(
      await tlsClient.invokeRemote(EchoMethod, "secure"),
      "tls:secure",
    );
    const httpsListBody = await new Promise<string>((resolve, reject) => {
      https
        .get(
          `${tlsAddr.url}?list`,
          { ca: cert, servername: "localhost" },
          (res) => {
            let acc = "";
            res.on("data", (c) => (acc += c));
            res.on("end", () => resolve(acc));
          },
        )
        .on("error", reject);
    });
    assert.match(httpsListBody, /"Echo"/);

    // 6. Malformed simple JSON bodies (including leading-whitespace null/array) return 400 cleanly
    for (const badBody of ["   null", "   [1, 2]", "{bad json"]) {
      const badRes = await fetch(clearAddr.url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: badBody,
      });
      assert.equal(badRes.status, 400);
    }
  });

  it("supports early 'break' stream auto-cancellation (Http2Transport & WebTransport), push-writer streaming, responseCompression='identity', and graceful shutdown drain", async () => {
    let h2StreamCancelledOnBreak = false;
    let notifyH2Break!: () => void;
    const h2BreakPromise = new Promise<void>((res) => {
      notifyH2Break = res;
    });

    let webStreamCancelledOnBreak = false;
    let notifyWebBreak!: () => void;
    const webBreakPromise = new Promise<void>((res) => {
      notifyWebBreak = res;
    });

    const H2BreakStream: ResponseStreamingMethod<number, number> = {
      name: "H2BreakStream",
      number: 5001,
      requestSerializer: intSer,
      responseSerializer: intSer,
      responseStream: true,
      doc: "",
    };
    const WebBreakStream: ResponseStreamingMethod<number, number> = {
      name: "WebBreakStream",
      number: 5002,
      requestSerializer: intSer,
      responseSerializer: intSer,
      responseStream: true,
      doc: "",
    };
    const WriterCountdown: ResponseStreamingMethod<number, number> = {
      name: "WriterCountdown",
      number: 5003,
      requestSerializer: intSer,
      responseSerializer: intSer,
      responseStream: true,
      doc: "",
    };

    const server = new RpcServer({
      responseCompression: "identity",
      minCompressionBytes: 1,
    });
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));

    server.addMethod(EchoMethod, async (req) => {
      if (req.startsWith("DRAIN:")) {
        await new Promise((r) => setTimeout(r, 60));
      }
      return req;
    });

    server.addMethod(H2BreakStream, async function* (_n, ctx) {
      ctx.signal.addEventListener(
        "abort",
        () => {
          h2StreamCancelledOnBreak = true;
          notifyH2Break();
        },
        { once: true },
      );
      let i = 1;
      while (!ctx.signal.aborted) {
        yield i++;
        await new Promise((r) => setTimeout(r, 10));
      }
    });

    server.addMethod(WebBreakStream, async function* (_n, ctx) {
      ctx.signal.addEventListener(
        "abort",
        () => {
          webStreamCancelledOnBreak = true;
          notifyWebBreak();
        },
        { once: true },
      );
      let i = 1;
      while (!ctx.signal.aborted) {
        yield i++;
        await new Promise((r) => setTimeout(r, 10));
      }
    });

    server.addMethod(
      WriterCountdown,
      usingStreamWriter(async (start, writer) => {
        for (let i = start; i >= 1; i--) {
          await writer.write(i);
        }
        writer.close();
      }),
    );

    server.addMethod(
      ChatMethod,
      usingStreamWriter(async (reqs, writer) => {
        for await (const msg of reqs) {
          await writer.write(`writer:${msg}`);
        }
        writer.close();
      }),
    );

    const addr = await server.listen({ port: 0, basePath: "/edge" });
    const client = new StreamingRpcClient(addr.url);
    cleanups.push(() => client.close());
    const webClient = new WebStreamingRpcClient(addr.url);

    // 1. responseCompression: "identity" leaves skir-encoding unset on the wire even when client advertises gzip/br
    const largeText = "uncompressed ".repeat(50);
    const largeRes = await client.invokeRemote(EchoMethod, largeText);
    assert.equal(largeRes, largeText);
    const rawFrame = await encodeEnvelopeFrame(
      new Uint8Array(Buffer.from(JSON.stringify(largeText), "utf8")),
      {},
    );
    const rawFetch = await fetch(`${addr.url}/Echo:1001`, {
      method: "POST",
      headers: {
        "content-type": CONTENT_TYPE_SKIR,
        "skir-accept-encoding": "gzip, br",
      },
      body: rawFrame as Uint8Array<ArrayBuffer>,
    });
    assert.equal(rawFetch.headers.get("skir-encoding"), null);
    await rawFetch.arrayBuffer();

    // 2. Push-writer server-streaming & bidi-streaming methods
    const writerItems: number[] = [];
    for await (const x of client.invokeRemote(WriterCountdown, 3)) {
      writerItems.push(x);
    }
    assert.deepEqual(writerItems, [3, 2, 1]);

    const bidiItems: string[] = [];
    for await (const x of client.invokeRemote(ChatMethod, ["a", "b"])) {
      bidiItems.push(x);
    }
    assert.deepEqual(bidiItems, ["writer:a", "writer:b"]);

    // 3. Breaking out of `for await` WITHOUT calling `.cancel()` cancels the stream on both Http2Transport & WebTransport!
    const h2Seen: number[] = [];
    for await (const item of client.invokeRemote(H2BreakStream, 0)) {
      h2Seen.push(item);
      if (h2Seen.length === 2) {
        break;
      }
    }
    await h2BreakPromise;
    assert.equal(h2StreamCancelledOnBreak, true);

    const webSeen: number[] = [];
    for await (const item of webClient.invokeRemote(WebBreakStream, 0)) {
      webSeen.push(item);
      if (webSeen.length === 2) {
        break;
      }
    }
    await webBreakPromise;
    assert.equal(webStreamCancelledOnBreak, true);

    // 4. Graceful GOAWAY drain: in-flight call completes while server shuts down!
    const inFlight = client.invokeRemote(EchoMethod, "DRAIN:ok");
    await new Promise((r) => setTimeout(r, 15));
    const shutdownDone = server.shutdown({ gracePeriodMs: 500 });
    assert.equal(await inFlight, "DRAIN:ok");
    await shutdownDone;
  });

  it("enforces RpcServer maxNestingDepth and uses binary serialization for framed SkirRPC", async () => {
    const nestedSer = arraySerializer(
      arraySerializer(primitiveSerializer("int32")),
    );
    const EchoNested: Method<
      readonly (readonly number[])[],
      readonly (readonly number[])[]
    > = {
      name: "EchoNested",
      number: 9901,
      requestSerializer: nestedSer,
      responseSerializer: nestedSer,
      doc: "",
    };
    const ServerFirstBidi: BidiStreamingMethod<string, string> = {
      name: "ServerFirstBidi",
      number: 9902,
      requestSerializer: strSer,
      responseSerializer: strSer,
      requestStream: true,
      responseStream: true,
      doc: "",
    };

    const server = new RpcServer({ maxNestingDepth: 2 });
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));
    server.addMethod(EchoNested, async (req) => req);
    server.addMethod(ServerFirstBidi, async function* (reqs) {
      yield "welcome";
      for await (const msg of reqs) {
        yield `echo:${msg}`;
      }
    });

    const addr = await server.listen({ port: 0, basePath: "/fmt" });

    // 1. StreamingRpcClient and WebStreamingRpcClient serialize framed payloads in binary
    const defaultClient = new StreamingRpcClient(addr.url);
    cleanups.push(() => defaultClient.close());
    assert.deepEqual(await defaultClient.invokeRemote(EchoNested, [[42]]), [
      [42],
    ]);

    const webClient = new WebStreamingRpcClient(addr.url);
    assert.deepEqual(await webClient.invokeRemote(EchoNested, [[7]]), [[7]]);

    // 2. Wire-level verification: framed server always responds in Skir binary (even for JSON requests)
    for (const payload of [
      new Uint8Array(nestedSer.toBytes([[42]]).toBuffer()),
      new Uint8Array(Buffer.from("[[42]]", "utf8")),
    ]) {
      const reqFrame = await encodeEnvelopeFrame(payload, {});
      const resp = await fetch(`${addr.url}/EchoNested:9901`, {
        method: "POST",
        headers: { "content-type": CONTENT_TYPE_SKIR },
        body: reqFrame as Uint8Array<ArrayBuffer>,
      });
      assert.equal(resp.status, 200);
      const decoder = new FrameDecoder({});
      const frames = await decoder.push(
        new Uint8Array(await resp.arrayBuffer()),
      );
      assert.equal(frames[0]?.kind, "message");
      if (frames[0]?.kind === "message") {
        assert.equal(
          Buffer.from(frames[0].payload.subarray(0, 4)).toString("utf8"),
          "skir",
        );
        assert.deepEqual(
          nestedSer.fromBytes(frames[0].payload.slice().buffer as ArrayBuffer),
          [[42]],
        );
      }
    }

    // 3. Bidi-streaming where server sends before receiving any request frame
    const bidi = defaultClient.openStream(ServerFirstBidi);
    const bidiIter = bidi[Symbol.asyncIterator]();
    const first = await bidiIter.next();
    assert.equal(first.done, false);
    assert.equal(first.value, "welcome");
    await bidi.write("hi");
    bidi.end();
    const second = await bidiIter.next();
    assert.equal(second.done, false);
    assert.equal(second.value, "echo:hi");
    const done = await bidiIter.next();
    assert.equal(done.done, true);

    // 4. RpcServer maxNestingDepth rejects deeply nested framed binary, framed JSON, and HTTP/1.1 unary
    const deepBinary = new Uint8Array(4 + 3 + 1);
    deepBinary.set(Buffer.from("skir", "utf8"), 0);
    deepBinary[4] = 247;
    deepBinary[5] = 247;
    deepBinary[6] = 247;
    deepBinary[7] = 0;
    const deepBinFrame = await encodeEnvelopeFrame(deepBinary, {});
    const deepBinResp = await fetch(`${addr.url}/EchoNested:9901`, {
      method: "POST",
      headers: { "content-type": CONTENT_TYPE_SKIR },
      body: deepBinFrame as Uint8Array<ArrayBuffer>,
    });
    const deepBinDecoder = new FrameDecoder({});
    const deepBinFrames = await deepBinDecoder.push(
      new Uint8Array(await deepBinResp.arrayBuffer()),
    );
    const deepBinEos = deepBinFrames.find((f) => f.kind === "end-stream");
    assert.equal(deepBinEos?.kind, "end-stream");
    if (deepBinEos?.kind === "end-stream") {
      assert.equal(deepBinEos.envelope.code, "invalid_argument");
    }

    const deepJsonFrame = await encodeEnvelopeFrame(
      new Uint8Array(Buffer.from("[[[42]]]", "utf8")),
      {},
    );
    const deepJsonResp = await fetch(`${addr.url}/EchoNested:9901`, {
      method: "POST",
      headers: { "content-type": CONTENT_TYPE_SKIR },
      body: deepJsonFrame as Uint8Array<ArrayBuffer>,
    });
    const deepJsonDecoder = new FrameDecoder({});
    const deepJsonFrames = await deepJsonDecoder.push(
      new Uint8Array(await deepJsonResp.arrayBuffer()),
    );
    const deepJsonEos = deepJsonFrames.find((f) => f.kind === "end-stream");
    assert.equal(deepJsonEos?.kind, "end-stream");
    if (deepJsonEos?.kind === "end-stream") {
      assert.equal(deepJsonEos.envelope.code, "invalid_argument");
    }

    // HTTP/1.1 unary fallback also enforces maxNestingDepth
    const http1Ok = await fetch(addr.url, {
      method: "POST",
      headers: { "content-type": "text/plain; charset=utf-8" },
      body: "EchoNested:9901::[[42]]",
    });
    assert.equal(http1Ok.status, 200);
    const http1BadColon = await fetch(addr.url, {
      method: "POST",
      headers: { "content-type": "text/plain; charset=utf-8" },
      body: "EchoNested:9901::[[[42]]]",
    });
    assert.equal(http1BadColon.status, 400);
    const http1BadJson = await fetch(addr.url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ method: "EchoNested", request: [[[42]]] }),
    });
    assert.equal(http1BadJson.status, 400);
  });

  it("enforces maxReceiveMessageBytes on HTTP/1.1 unary POST requests with 413", async () => {
    const server = new RpcServer({ maxReceiveMessageBytes: 64 });
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));
    server.addMethod(EchoMethod, async (req) => `echo:${req}`);
    const addr = await server.listen();

    // Payload within limit succeeds with 200
    const okResp = await fetch(addr.url, {
      method: "POST",
      headers: { "content-type": "text/plain; charset=utf-8" },
      body: 'Echo:1001::"hi"',
    });
    assert.equal(okResp.status, 200);
    assert.equal(await okResp.text(), '"echo:hi"');

    // Payload exceeding limit with Content-Length returns 413 immediately
    const bigBody = `Echo:1001::"${"a".repeat(200)}"`;
    const bigResp = await fetch(addr.url, {
      method: "POST",
      headers: { "content-type": "text/plain; charset=utf-8" },
      body: bigBody,
    });
    assert.equal(bigResp.status, 413);

    // Chunked POST exceeding limit (no Content-Length) also returns 413
    const chunkedStatus = await new Promise<number>((resolve, reject) => {
      const sock = net.connect(addr.port, "127.0.0.1", () => {
        const chunk1 = Buffer.from('Echo:1001::"' + "b".repeat(40), "utf8");
        const chunk2 = Buffer.from("b".repeat(40) + '"', "utf8");
        sock.write(
          `POST / HTTP/1.1\r\nHost: 127.0.0.1:${addr.port}\r\nTransfer-Encoding: chunked\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n` +
            `${chunk1.length.toString(16)}\r\n${chunk1.toString("utf8")}\r\n` +
            `${chunk2.length.toString(16)}\r\n${chunk2.toString("utf8")}\r\n0\r\n\r\n`,
        );
      });
      let data = "";
      sock.on("data", (d) => {
        data += d.toString("utf8");
        const match = data.match(/^HTTP\/1\.1 (\d{3})/);
        if (match) {
          sock.destroy();
          resolve(Number(match[1]));
        }
      });
      sock.on("error", reject);
    });
    assert.equal(chunkedStatus, 413);
  });

  it("hides ?list, ?studio, and empty query behind HTTP 404 when exposeSchema is false", async () => {
    const server = new RpcServer({ exposeSchema: false });
    cleanups.push(() => server.shutdown({ gracePeriodMs: 100 }));
    server.addMethod(EchoMethod, async (req) => `echo:${req}`);
    const addr = await server.listen();

    for (const url of [addr.url, `${addr.url}?list`, `${addr.url}?studio`]) {
      const resp = await fetch(url);
      assert.equal(resp.status, 404);
      assert.equal(await resp.text(), "not found");
    }

    // Normal HTTP/1.1 unary and HTTP/2 framed RPC calls still succeed.
    const simpleResp = await fetch(addr.url, {
      method: "POST",
      headers: { "content-type": "text/plain; charset=utf-8" },
      body: 'Echo:1001::"hi"',
    });
    assert.equal(simpleResp.status, 200);
    assert.equal(await simpleResp.text(), '"echo:hi"');

    const client = new StreamingRpcClient(addr.url);
    cleanups.push(() => client.close());
    assert.equal(
      await client.invokeRemote(EchoMethod, "framed"),
      "echo:framed",
    );
  });
});
