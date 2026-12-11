import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

const __dirname = dirname(fileURLToPath(import.meta.url));
const tsRpcMod = await import(
  resolve(__dirname, "../../typescript-rpc/dist/esm/index.js")
);
const tsClientMod = await import(
  resolve(__dirname, "../../typescript/dist/esm/skir-client.js")
);

const {
  RpcServer,
  RpcError,
  StreamingRpcClient,
  WebStreamingRpcClient,
  SimpleRpcClient,
} = tsRpcMod;
const { primitiveSerializer } = tsClientMod;

const stringSer = primitiveSerializer("string");
const int32Ser = primitiveSerializer("int32");

const EchoMethod = {
  name: "Echo",
  number: 1001,
  requestSerializer: stringSer,
  responseSerializer: stringSer,
  doc: "Echoes a string",
};

const CountUpMethod = {
  name: "CountUp",
  number: 1002,
  requestSerializer: int32Ser,
  responseSerializer: stringSer,
  responseStream: true,
  doc: "Streams N items",
};

const SumMethod = {
  name: "Sum",
  number: 1003,
  requestSerializer: int32Ser,
  responseSerializer: int32Ser,
  requestStream: true,
  doc: "Sums streamed ints",
};

const ChatMethod = {
  name: "Chat",
  number: 1004,
  requestSerializer: stringSer,
  responseSerializer: stringSer,
  requestStream: true,
  responseStream: true,
  doc: "Bidirectional echo",
};

const FailWithDetailMethod = {
  name: "FailWithDetail",
  number: 1005,
  requestSerializer: stringSer,
  responseSerializer: stringSer,
  doc: "Throws RpcError with string detail",
};

const MidStreamFailMethod = {
  name: "MidStreamFail",
  number: 1006,
  requestSerializer: stringSer,
  responseSerializer: stringSer,
  responseStream: true,
  doc: "Yields one item then throws RpcError",
};

const mode = process.argv[2];

if (mode === "server") {
  const server = new RpcServer({
    basePath: "/interop",
    responseCompression: "gzip",
    minCompressionBytes: 32,
    enableCors: true,
    errorLogger: () => {},
  });

  server.addMethod(EchoMethod, async (req, ctx) => {
    const caller = ctx.requestHeaders.get("x-caller") ?? "anon";
    ctx.responseHeaders.set("x-served-by", "ts-rpc-server");
    ctx.responseTrailers.set("x-trailer-caller", caller);
    return `ts:${caller}:${req}`;
  });

  server.addMethod(CountUpMethod, async function* (count, ctx) {
    ctx.responseHeaders.set("x-stream-from", "ts");
    ctx.flushResponseHeaders();
    for (let i = 0; i < count; i++) {
      yield `ts-item-${i}`;
    }
    ctx.responseTrailers.set("x-stream-total", String(count));
  });

  server.addMethod(SumMethod, async (requests) => {
    let total = 0;
    for await (const n of requests) {
      total += n;
    }
    return total;
  });

  server.addMethod(ChatMethod, async function* (requests) {
    for await (const msg of requests) {
      yield `ts-reply:${msg}`;
    }
  });

  server.addMethod(FailWithDetailMethod, async (req) => {
    throw new RpcError("resource_exhausted", `ts quota: ${req}`, {
      detail: `ts-detail:${req}\n100% 🚀`,
      headers: { "x-retry-after": "777" },
    });
  });

  server.addMethod(MidStreamFailMethod, async function* (req) {
    yield `ts-first:${req}`;
    throw new RpcError("aborted", "ts mid-stream abort", {
      detail: "ts-mid:99",
    });
  });

  const addr = await server.listen({ host: "127.0.0.1", port: 0 });
  process.stdout.write(`READY ${addr.url}\n`);

  const shutdown = async () => {
    await server.shutdown({ gracePeriodMs: 500 });
    process.exit(0);
  };
  process.stdin.resume();
  process.stdin.on("end", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());
} else if (mode === "client") {
  const url = process.argv[3];
  assert.ok(url, "missing server URL");

  // 1. StreamingRpcClient (HTTP/2 h2c) -> MoonBit RpcServer
  const client = new StreamingRpcClient(url, {
    headers: { "x-caller": "ts-client" },
    requestCompression: "gzip",
    minCompressionBytes: 32,
  });

  // 1a. Unary + gzip + headers + trailers
  const longPayload = "hello-from-typescript-streaming-client-compressed-1234567890";
  let gotHeader = "";
  let gotTrailer = "";
  const unaryResp = await client.invokeRemote(EchoMethod, longPayload, {
    onHeaders: (h) => {
      gotHeader = h.get("x-served-by") ?? "";
    },
    onTrailers: (t) => {
      gotTrailer = t.get("x-trailer-caller") ?? "";
    },
  });
  assert.equal(unaryResp, `mbt:ts-client:${longPayload}`);
  assert.equal(gotHeader, "moonbit-rpc-server");
  assert.equal(gotTrailer, "ts-client");

  // 1b. Response streaming
  const rsItems = [];
  const rsCall = client.invokeRemote(CountUpMethod, 3);
  for await (const item of rsCall) {
    rsItems.push(item);
  }
  assert.deepEqual(rsItems, ["mbt-item-0", "mbt-item-1", "mbt-item-2"]);

  // 1c. Request streaming
  const sum = await client.invokeRemote(SumMethod, [10, 20, 30, 40]);
  assert.equal(sum, 100);

  // 1d. Bidirectional streaming
  const duplex = client.openStream(ChatMethod);
  await duplex.write("alpha");
  await duplex.write("beta");
  duplex.end();
  const bidiReplies = [];
  for await (const r of duplex) {
    bidiReplies.push(r);
  }
  assert.deepEqual(bidiReplies, ["mbt-reply:alpha", "mbt-reply:beta"]);

  // 1e. String RpcError detail
  let caughtErr;
  try {
    await client.invokeRemote(FailWithDetailMethod, "u7");
  } catch (e) {
    caughtErr = e;
  }
  assert.ok(caughtErr instanceof RpcError);
  assert.equal(caughtErr.code, "resource_exhausted");
  assert.equal(caughtErr.message, "mbt quota: u7");
  assert.equal(caughtErr.headers.get("x-retry-after"), "888");
  assert.equal(caughtErr.detail, "mbt-detail:u7\n100% 🚀");

  // 1f. Mid-stream 0x02 error
  const msCall = client.invokeRemote(MidStreamFailMethod, "k");
  const msGot = [];
  let msErr;
  try {
    for await (const item of msCall) {
      msGot.push(item);
    }
  } catch (e) {
    msErr = e;
  }
  assert.deepEqual(msGot, ["mbt-first:k"]);
  assert.ok(msErr instanceof RpcError);
  assert.equal(msErr.code, "aborted");
  assert.equal(msErr.detail, "mbt-mid:55");

  await client.close();

  // 2. WebStreamingRpcClient (HTTP/1.1 chunked application/skir) -> MoonBit RpcServer
  const webClient = new WebStreamingRpcClient(url, {
    headers: { "x-caller": "ts-web" },
  });
  const webUnary = await webClient.invokeRemote(EchoMethod, "web-hi");
  assert.equal(webUnary, "mbt:ts-web:web-hi");
  const webItems = [];
  for await (const item of webClient.invokeRemote(CountUpMethod, 2)) {
    webItems.push(item);
  }
  assert.deepEqual(webItems, ["mbt-item-0", "mbt-item-1"]);

  // 3. SimpleRpcClient (HTTP/1.1 POST & GET) -> MoonBit RpcServer
  const simpleClient = new SimpleRpcClient(url, {
    headers: { "x-caller": "ts-simple" },
  });
  const simplePost = await simpleClient.invokeRemote(EchoMethod, "simple-post");
  assert.equal(simplePost, "mbt:ts-simple:simple-post");
  const simpleGet = await simpleClient.invokeRemote(EchoMethod, "simple-get", {
    httpMethod: "GET",
  });
  assert.equal(simpleGet, "mbt:ts-simple:simple-get");
  let simpleErr;
  try {
    await simpleClient.invokeRemote(FailWithDetailMethod, "u7");
  } catch (e) {
    simpleErr = e;
  }
  assert.ok(simpleErr instanceof RpcError);
  assert.equal(simpleErr.code, "resource_exhausted");
  assert.equal(simpleErr.detail, "mbt-detail:u7\n100% 🚀");

  process.stdout.write("INTEROP_OK\n");
} else {
  console.error("Usage: ts_interop_helper.mjs <server|client> [url]");
  process.exit(1);
}
