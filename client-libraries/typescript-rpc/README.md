[![npm](https://img.shields.io/npm/v/skir-rpc)](https://www.npmjs.com/package/skir-rpc)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# SkirRPC for TypeScript (`skir-rpc`)

HTTP/2 streaming RPC server, Node.js client, and browser `fetch()` client for TypeScript & JavaScript — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (TypeScript, Python, Go, Rust, Java, Kotlin, Dart, Swift, C++, and 11 more), with **zero third-party runtime dependencies**.

Define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` calls, Node.js services, and backends in any supported language—with built-in interactive RPC Studio (`?studio`).

> New to Skir? See the [TypeScript guide](https://skir.build/docs/typescript), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invokeRemote` + standard Web `Headers` everywhere):**
  - `SimpleRpcClient` (`skir-client`, aliased by deprecated `ServiceClient`) — HTTP/1.1 client (`POST` & cacheable `GET`) compatible with both HTTP/1.1 services (`Service`) and HTTP/2 services (`RpcServer`).
  - `WebStreamingRpcClient` (`skir-rpc/web` & `skir-rpc`) — zero-Node-dependency browser & Edge streaming client (`fetch()` + `ReadableStream` + `CompressionStream`) for HTTP/2 services (`RpcServer`), without an Envoy / `grpc-web` proxy.
  - `StreamingRpcClient` (`skir-rpc` & `skir-rpc/client`) — full-duplex Node.js HTTP/2 client for HTTP/2 services (`RpcServer`), supporting all 4 RPC modes, connection pooling, `dns:///` load balancing, `waitForReady`, `PING` keepalives, `gzip`/`br`/`deflate`, and mTLS.
- **Self-hosted HTTP/2 server (`RpcServer`):** Wraps `node:http2` and `node:http` on a single port (TLS/mTLS ALPN `h2` + `http/1.1`, or cleartext `h2c` prior knowledge + `http/1.1`) with graceful `GOAWAY` draining and full backward compatibility with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in Skir's compact binary format while decoding via `fromBytes()` (accepting both Skir binary and UTF-8 JSON frames transparently). Simple HTTP/1.1 unary calls continue to use JSON.
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical error codes (`RpcErrorCode`: `"cancelled"`, `"not_found"`, `"invalid_argument"`, `"unauthenticated"`, …), initial & trailing Web `Headers`, and optional string `err.detail` (for passing serialized Skir JSON or plain text).
- **Compression:** Built-in `gzip`, `deflate`, and `br` (Brotli) with decompression-bomb protection (`maxReceiveMessageBytes`), plus pluggable custom codecs.
- **Built-in operational services:** Health checking (`checkHealth`, streaming `watchHealth`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```bash
npm install skir-rpc skir-client
```

Requires **Node.js >= 20** on the server / `StreamingRpcClient`, or any modern browser / Edge runtime (`fetch` + `ReadableStream`) for `WebStreamingRpcClient`.

### Package entrypoints

| Import path | Environment | Contents |
|---|---|---|
| `"skir-rpc"` | Node.js *(maps to `./web` in browser bundlers)* | `RpcServer`, `StreamingRpcClient`, `WebStreamingRpcClient`, `SimpleRpcClient`, `RpcError`, `RpcErrorCode`, codecs |
| `"skir-rpc/server"` | Node.js | `RpcServer` and server handler types |
| `"skir-rpc/client"` | Node.js | `StreamingRpcClient` and HTTP/2 client types |
| `"skir-rpc/web"` | Browser, Cloudflare Workers, Deno, Bun, Edge | Zero-Node-dependency `WebStreamingRpcClient`, `SimpleRpcClient`, `RpcError`, `RpcErrorCode`, Web codecs |

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`skir-client`) | `WebStreamingRpcClient` (`skir-rpc/web`) | `StreamingRpcClient` (`skir-rpc`) |
|---|---|---|---|
| Underlying transport | Web `fetch()` (HTTP/1.1 JSON) | Web `fetch()` + `ReadableStream` (`application/skir` frames) | `node:http2` (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST` & `GET`) | Unary & Response-Streaming | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | Browser / L7 load balancer | `round_robin`, `pick_first`, periodic DNS refresh, `waitForReady`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate` (`CompressionStream`) | `gzip`, `deflate`, `br` (Brotli) |

---

## Quick start

### 1. Start an `RpcServer`

```typescript
import { RpcError, RpcServer } from "skir-rpc";
import { Chat, GetUser, UploadLogs, WatchUsers } from "./skirout/service.js";

interface AuthContext {
  userId: string;
}

const server = new RpcServer<AuthContext>({
  basePath: "/myapi",
  responseCompression: "gzip",
  authExtractor: async (headers) => {
    const token = headers.get("authorization");
    if (!token?.startsWith("Bearer ")) {
      throw new RpcError("unauthenticated", "Missing bearer token");
    }
    return { userId: token.slice("Bearer ".length) };
  },
});

// 1. Unary RPC (Request -> Response)
server.addMethod(GetUser, async (req, ctx) => {
  ctx.responseHeaders.set("x-served-by", "node-1");
  ctx.responseTrailers.set("x-caller", ctx.auth.userId);
  return findUser(req.userId);
});

// 2. Response-Streaming RPC (Request -> AsyncIterable<Response>)
server.addMethod(WatchUsers, async function* (req, ctx) {
  // Flush initial headers immediately before waiting for the first event
  ctx.flushResponseHeaders();
  while (!ctx.signal.aborted) {
    yield await nextUserEvent(req, ctx.signal);
  }
});

// 3. Request-Streaming RPC (AsyncIterable<Request> -> Response)
server.addMethod(UploadLogs, async (requests, ctx) => {
  let count = 0;
  for await (const entry of requests) {
    await saveLog(entry);
    count++;
  }
  return UploadSummary.create({ acceptedCount: count });
});

// 4. Bidirectional-Streaming RPC (AsyncIterable<Request> -> AsyncIterable<Response>)
server.addMethod(Chat, async function* (requests, ctx) {
  for await (const msg of requests) {
    yield ChatReply.create({ text: `Echo: ${msg.text}` });
  }
});

const address = await server.listen({ port: 8787 });
console.log(`Listening on ${address.url}`);
// Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

process.on("SIGTERM", () => {
  void server.shutdown({ gracePeriodMs: 10_000 });
});
```

> **Push-writer alternative:** Prefer imperative `writer.write(msg)` over `async function*` generators (e.g. when pushing from event-listener callbacks)? Pass `usingStreamWriter` to `addMethod`: `server.addMethod(method, usingStreamWriter(async (reqOrReqs, writer, ctx) => { ... }))`.

---

### 2. Call methods from Node.js (`StreamingRpcClient`)

```typescript
import { StreamingRpcClient } from "skir-rpc";
import { Chat, GetUser, UploadLogs, WatchUsers } from "./skirout/service.js";

const client = new StreamingRpcClient("http://127.0.0.1:8787/myapi", {
  headers: () => ({ authorization: `Bearer ${getAccessToken()}` }),
  requestCompression: "gzip",
  defaultTimeoutMs: 5_000,
  waitForReady: true,
  keepaliveIntervalMs: 30_000,
  retryPolicy: {
    maxAttempts: 3,
    initialBackoffMs: 100,
    retryableStatusCodes: ["unavailable"],
  },
});

// 1. Unary call (optionally inspect response headers & trailers via callbacks)
const user = await client.invokeRemote(
  GetUser,
  GetUserRequest.create({ userId: "42" }),
  {
    onHeaders: (headers) => console.log("Request ID:", headers.get("x-request-id")),
    onTrailers: (trailers) => console.log("Server timing:", trailers.get("server-timing")),
  },
);

// 2. Response-streaming call
const userStream = client.invokeRemote(WatchUsers, watchReq, {
  timeoutMs: 60_000,
});
for await (const event of userStream) {
  console.log("Event:", event);
  if (shouldStop(event)) {
    userStream.cancel("done watching"); // Sends HTTP/2 RST_STREAM -> aborts ctx.signal on server
  }
}

// 3. Request-streaming call (pass an Array/AsyncIterable to invokeRemote, or push via openStream)
const summary = await client.invokeRemote(UploadLogs, [log1, log2, log3]);

const writable = client.openStream(UploadLogs);
await writable.write(log1);
await writable.write(log2);
writable.end();
const summary2 = await writable.response;

// 4. Full-duplex bidirectional streaming
const duplex = client.openStream(Chat);
await duplex.write(ChatMessage.create({ text: "hello" }));
for await (const reply of duplex) {
  console.log("Reply:", reply.text);
  duplex.end();
}

await client.close();
```

---

### 3. Call methods from the browser or edge (`WebStreamingRpcClient`)

```typescript
import { WebStreamingRpcClient } from "skir-rpc/web";
import { GetUser, WatchUsers } from "./skirout/service.js";

const client = new WebStreamingRpcClient("https://api.example.com/myapi", {
  headers: { authorization: "Bearer browser-jwt" },
  requestCompression: "gzip",
  credentials: "include",
});

// Unary RPC
const response = await client.invokeRemote(GetUser, req, {
  onHeaders: (headers) => console.log("Headers:", headers),
  onTrailers: (trailers) => console.log("Trailers:", trailers),
});

// Real-time response-streaming RPC over fetch() + ReadableStream
const stream = client.invokeRemote(WatchUsers, watchReq);
for await (const event of stream) {
  renderUpdate(event);
}
```

---

## Errors & error details

Throw `RpcError` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` string literals, optional trailing `Headers`, and an optional string `detail` payload (e.g., JSON serialized from a Skir type):

```typescript
import { RpcError } from "skir-client";
import { QuotaFailure } from "./skirout/errors.js";

// Server side:
throw new RpcError("resource_exhausted", "API quota exceeded", {
  detail: QuotaFailure.serializer.toJsonCode(
    QuotaFailure.create({ limit: 100, subject: "user:42" }),
  ),
  headers: { "x-retry-after-ms": "1000" },
});

// Client side (works identically in StreamingRpcClient and WebStreamingRpcClient):
try {
  await client.invokeRemote(GetUser, req);
} catch (err) {
  if (err instanceof RpcError && err.code === "resource_exhausted") {
    const quota = err.detail
      ? QuotaFailure.serializer.fromJsonCode(err.detail)
      : undefined;
    const retryAfter = err.headers.get("x-retry-after-ms");
    console.error(err.code, err.message, quota, retryAfter);
  }
}
```

*(Note: throwing a legacy `ServiceError` from `skir-client` inside a handler is also supported and automatically mapped to the matching `RpcErrorCode`.)*

---

## Request headers & trailing headers

All clients and `RpcServer` use the standard Web `Headers` API (`HeadersInit` on input, `Headers` on `onHeaders`, `onTrailers`, `ctx.requestHeaders`, `ctx.responseHeaders`, and `ctx.responseTrailers`):

```typescript
const headers = new Headers({ "x-request-id": "req-123" });
headers.append("x-tag", "blue");
headers.append("x-tag", "green");

await client.invokeRemote(GetUser, req, { headers });
```

---

## Deadlines & cascading cancellation

Set `timeoutMs` or `deadline` (`Date`, Skir `Timestamp`, or epoch ms) on any call. When calling downstream services from inside a server handler, pass `{ parentContext: ctx }` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.signal`):

```typescript
server.addMethod(GetOrderDashboard, async (req, ctx) => {
  const [user, orders] = await Promise.all([
    userClient.invokeRemote(
      GetUser,
      GetUserRequest.create({ userId: req.userId }),
      { parentContext: ctx },
    ),
    orderClient.invokeRemote(
      ListOrders,
      ListOrdersRequest.create({ userId: req.userId }),
      { parentContext: ctx },
    ),
  ]);
  return buildDashboard(user, orders);
});
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

- **Static multi-endpoint pool:**
  ```typescript
  const client = new StreamingRpcClient(
    ["http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"],
    {
      loadBalancingPolicy: "round_robin", // or "pick_first"
    },
  );
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```typescript
  const client = new StreamingRpcClient(
    "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
    {
      loadBalancingPolicy: "round_robin",
      dnsRefreshIntervalMs: 30_000, // Periodically diffs pod IPs without dropping healthy sessions
      maxSessionsPerEndpoint: 4,    // Scales HTTP/2 sessions per pod when MAX_CONCURRENT_STREAMS fills
      waitForReady: true,           // Waits with backoff during pod rollouts up to call deadline
    },
  );
  ```

---

## TLS & mutual TLS (mTLS)

```typescript
import * as fs from "node:fs";
import { RpcServer, StreamingRpcClient } from "skir-rpc";

const server = new RpcServer({
  tls: {
    key: fs.readFileSync("server-key.pem"),
    cert: fs.readFileSync("server-cert.pem"),
    ca: fs.readFileSync("client-ca.pem"),
    requireClientCert: true, // Inspect verified cert via `ctx.tlsPeerCertificate`
  },
});

const client = new StreamingRpcClient("https://rpc.example.com:8443", {
  tls: {
    ca: fs.readFileSync("server-ca.pem"),
    key: fs.readFileSync("client-key.pem"),
    cert: fs.readFileSync("client-cert.pem"),
  },
});
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` use a single unified streaming signature that wraps unary and streaming RPCs alike:

```typescript
// Server logging & timing interceptor
server.use(async function* (call, next) {
  const start = performance.now();
  try {
    yield* next(call.requests);
  } finally {
    const ms = (performance.now() - start).toFixed(1);
    console.log(`${call.context.method.name} took ${ms}ms`);
  }
});

// Client header-injection interceptor (works on both StreamingRpcClient and WebStreamingRpcClient)
client.use((call, requests, next) => {
  call.headers.set("x-correlation-id", crypto.randomUUID());
  return next(call, requests);
});
```

---

## Built-in health checking & server reflection

Built in on every `RpcServer` (health checking configurable via `enableHealthService`):

```typescript
// Update overall ("") or per-service health on the server:
server.setHealthStatus("orders", "SERVING"); // "SERVING" | "NOT_SERVING" | "UNKNOWN"

// 1. Unary RPC health check:
const status = await client.checkHealth("orders");

// 2. Real-time streaming health watch:
for await (const nextStatus of client.watchHealth("orders")) {
  console.log("Orders health:", nextStatus);
}

// 3. Plain HTTP probe for Kubernetes / ALB load balancers:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery & interactive Skir Studio UI:
// GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip`, `deflate`, and `br` (Node) are built in. To register custom codecs (e.g. Zstandard), implement `CompressionCodec` (`{ name, compress, decompress }`) and pass `compressionCodecs: [zstdCodec]` to `RpcServer`, `StreamingRpcClient`, and `WebStreamingRpcClient`.

---

## See also

- [Skir for TypeScript guide](https://skir.build/docs/typescript)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full TypeScript example repository](https://github.com/gepheum/skir-typescript-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir-client` on npm](https://www.npmjs.com/package/skir-client)
