import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

function findRepoRoot(startDir) {
  let dir = path.resolve(startDir);
  for (let i = 0; i < 10; i++) {
    const candidate = path.join(
      dir,
      "client-libraries",
      "typescript-rpc",
      "dist",
      "esm",
      "index.js",
    );
    if (fs.existsSync(candidate)) return dir;
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  throw new Error("Could not locate Skir repo root from " + startDir);
}

const repoRoot = findRepoRoot(process.cwd());
const skirClient = await import(
  pathToFileURL(
    path.join(
      repoRoot,
      "client-libraries",
      "typescript",
      "dist",
      "esm",
      "skir-client.js",
    ),
  ).href
);
const skirRpc = await import(
  pathToFileURL(
    path.join(
      repoRoot,
      "client-libraries",
      "typescript-rpc",
      "dist",
      "esm",
      "index.js",
    ),
  ).href
);
const skirRpcWeb = await import(
  pathToFileURL(
    path.join(
      repoRoot,
      "client-libraries",
      "typescript-rpc",
      "dist",
      "esm",
      "web-client.js",
    ),
  ).href
);

const { primitiveSerializer } = skirClient;
const { RpcServer, StreamingRpcClient, SimpleRpcClient, RpcError } = skirRpc;
const { WebStreamingRpcClient } = skirRpcWeb;

const strSer = primitiveSerializer("string");
const i32Ser = primitiveSerializer("int32");

const EchoMethod = {
  name: "Echo",
  number: 2001,
  requestSerializer: strSer,
  responseSerializer: strSer,
  doc: "Echo method",
  requestStream: false,
  responseStream: false,
};

const CountMethod = {
  name: "CountStream",
  number: 2002,
  requestSerializer: i32Ser,
  responseSerializer: i32Ser,
  doc: "Response streaming",
  requestStream: false,
  responseStream: true,
};

const SumMethod = {
  name: "SumStream",
  number: 2003,
  requestSerializer: i32Ser,
  responseSerializer: i32Ser,
  doc: "Request streaming",
  requestStream: true,
  responseStream: false,
};

const ChatMethod = {
  name: "Chat",
  number: 2004,
  requestSerializer: strSer,
  responseSerializer: strSer,
  doc: "Bidi streaming",
  requestStream: true,
  responseStream: true,
};

const mode = process.argv[2];

if (mode === "server") {
  const server = new RpcServer({
    basePath: "/interop",
    responseCompression: "gzip",
    minCompressionBytes: 32,
  });

  server.addMethod(EchoMethod, async (req, ctx) => {
    if (req === "error_detail") {
      throw new RpcError("invalid_argument", "ts bad arg", {
        detail: "ts-detail-str\n100% 🚀",
      });
    }
    const hdr = ctx.requestHeaders.get("x-client-hdr") ?? "none";
    ctx.responseHeaders.set("x-ts-server", "hello");
    ctx.responseTrailers.append("x-ts-trailer", "a");
    ctx.responseTrailers.append("x-ts-trailer", "b");
    return `ts:${req}:${hdr}`;
  });

  server.addMethod(CountMethod, async function* (n, ctx) {
    ctx.flushResponseHeaders();
    for (let i = 1; i <= n; i++) {
      if (ctx.signal.aborted) break;
      if (n === 77 && i === 3) {
        throw new RpcError("aborted", "ts mid-stream error");
      }
      yield i;
      if (n === 50) {
        await new Promise((r) => setTimeout(r, 15));
      }
    }
    ctx.responseTrailers.set("x-ts-count-done", "1");
  });

  server.addMethod(SumMethod, async (reqs, _ctx) => {
    let sum = 0;
    for await (const x of reqs) {
      sum += x;
    }
    return sum;
  });

  server.addMethod(ChatMethod, async function* (reqs, _ctx) {
    for await (const msg of reqs) {
      yield `ts-chat:${msg}`;
    }
  });

  const addr = await server.listen({ port: 0, host: "127.0.0.1" });
  console.log(`READY ${addr.url}`);

  process.stdin.resume();
  process.stdin.on("end", async () => {
    await server.shutdown({ gracePeriodMs: 1000 });
    process.exit(0);
  });
} else if (mode === "client") {
  const targetUrl = process.argv[3];
  if (!targetUrl) {
    console.error("Missing target URL");
    process.exit(1);
  }

  // 1. StreamingRpcClient (HTTP/2 h2c) against OCaml Rpc_server
  const client = new StreamingRpcClient(targetUrl, {
    headers: { "x-client-hdr": "from-ts" },
    requestCompression: "gzip",
    minCompressionBytes: 32,
  });

  try {
    // Unary + compression + headers + trailers
    let gotHdr = null;
    let gotTrailers = null;
    const bigPayload = "A".repeat(200);
    const unaryRes = await client.invokeRemote(EchoMethod, bigPayload, {
      onHeaders: (h) => {
        gotHdr = h;
      },
      onTrailers: (t) => {
        gotTrailers = t;
      },
    });
    if (unaryRes !== `ocaml:${bigPayload}:from-ts`) {
      throw new Error(`Unexpected unary response: ${unaryRes}`);
    }
    if (gotHdr?.get("x-ocaml-server") !== "yes") {
      throw new Error(`Missing x-ocaml-server header`);
    }
    if (gotTrailers?.get("x-ocaml-trailer") !== "t1, t2") {
      throw new Error(
        `Unexpected x-ocaml-trailer: ${gotTrailers?.get("x-ocaml-trailer")}`,
      );
    }

    // String error detail (OCaml -> TS)
    let caughtDetailErr = null;
    try {
      await client.invokeRemote(EchoMethod, "error_detail");
    } catch (e) {
      caughtDetailErr = e;
    }
    if (!(caughtDetailErr instanceof RpcError)) {
      throw new Error("Expected RpcError");
    }
    if (caughtDetailErr.code !== "invalid_argument") {
      throw new Error(`Unexpected error code: ${caughtDetailErr.code}`);
    }
    if (caughtDetailErr.detail !== "ocaml-detail-str\n100% 🚀") {
      throw new Error(
        `Unexpected detail: ${JSON.stringify(caughtDetailErr.detail)}`,
      );
    }

    // Response streaming
    const streamItems = [];
    for await (const x of client.invokeRemote(CountMethod, 4)) {
      streamItems.push(x);
    }
    if (JSON.stringify(streamItems) !== "[1,2,3,4]") {
      throw new Error(`Unexpected stream items: ${JSON.stringify(streamItems)}`);
    }

    // Mid-stream error
    const midItems = [];
    let midErr = null;
    try {
      for await (const x of client.invokeRemote(CountMethod, 77)) {
        midItems.push(x);
      }
    } catch (e) {
      midErr = e;
    }
    if (JSON.stringify(midItems) !== "[1,2]" || midErr?.code !== "aborted") {
      throw new Error(`Mid-stream error check failed: ${midItems}, ${midErr}`);
    }

    // Client cancellation
    let cancelledEarly = 0;
    for await (const _x of client.invokeRemote(CountMethod, 50)) {
      cancelledEarly++;
      if (cancelledEarly === 2) break;
    }

    // Request streaming
    async function* genNums() {
      yield 10;
      yield 25;
      yield 7;
    }
    const sumRes = await client.invokeRemote(SumMethod, genNums());
    if (sumRes !== 42) {
      throw new Error(`Unexpected sum: ${sumRes}`);
    }

    // Bidi streaming
    const bidi = client.openStream(ChatMethod);
    await bidi.write("one");
    await bidi.write("two");
    bidi.end();
    const chatReplies = [];
    for await (const r of bidi) {
      chatReplies.push(r);
    }
    if (
      JSON.stringify(chatReplies) !==
      JSON.stringify(["ocaml-chat:one", "ocaml-chat:two"])
    ) {
      throw new Error(`Unexpected chat replies: ${JSON.stringify(chatReplies)}`);
    }

    // Health check
    const h = await client.checkHealth();
    if (h !== "SERVING") {
      throw new Error(`Unexpected health status: ${h}`);
    }

    // 2. WebStreamingRpcClient (HTTP/1.1 chunked application/skir) against OCaml Rpc_server
    const webClient = new WebStreamingRpcClient(targetUrl, {
      headers: { "x-client-hdr": "from-web" },
    });
    const webUnary = await webClient.invokeRemote(EchoMethod, "web-hi");
    if (webUnary !== "ocaml:web-hi:from-web") {
      throw new Error(`Unexpected web unary: ${webUnary}`);
    }
    const webStream = [];
    for await (const x of webClient.invokeRemote(CountMethod, 3)) {
      webStream.push(x);
    }
    if (JSON.stringify(webStream) !== "[1,2,3]") {
      throw new Error(`Unexpected web stream: ${JSON.stringify(webStream)}`);
    }

    // 3. SimpleRpcClient (HTTP/1.1 POST & GET) against OCaml Rpc_server
    const simpleClient = new SimpleRpcClient(targetUrl, {
      headers: { "x-client-hdr": "from-simple" },
    });
    const simplePost = await simpleClient.invokeRemote(EchoMethod, "simple-p");
    if (simplePost !== "ocaml:simple-p:from-simple") {
      throw new Error(`Unexpected simple POST: ${simplePost}`);
    }
    const simpleGet = await simpleClient.invokeRemote(EchoMethod, "simple-g", {
      httpMethod: "GET",
    });
    if (simpleGet !== "ocaml:simple-g:from-simple") {
      throw new Error(`Unexpected simple GET: ${simpleGet}`);
    }
    let simpleErr = null;
    try {
      await simpleClient.invokeRemote(EchoMethod, "error_detail");
    } catch (e) {
      simpleErr = e;
    }
    if (!(simpleErr instanceof RpcError)) {
      throw new Error("Expected SimpleRpcClient RpcError");
    }
    if (simpleErr.detail !== "ocaml-detail-str\n100% 🚀") {
      throw new Error(
        `Unexpected simple detail: ${JSON.stringify(simpleErr.detail)}`,
      );
    }

    console.log("TS_CLIENT_INTEROP_OK");
  } finally {
    await client.close();
  }
} else {
  console.error("Usage: node ts_interop_peer.mjs <server|client> [url]");
  process.exit(1);
}
