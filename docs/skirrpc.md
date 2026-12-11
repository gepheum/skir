# SkirRPC

SkirRPC is a schema-first RPC protocol for HTTP/2 and HTTP/1.1, supporting unary calls, response streaming, request streaming, and full-duplex bidirectional streaming across 20 languages.

If you have used gRPC, the mental model will feel immediately familiar: compact binary framing over multiplexed HTTP/2, deadlines, cascading cancellation, compression, TLS/mTLS, load balancing, health checks, and structured error details. The difference is how much friction disappears—you can run a standalone HTTP/2 server just like gRPC, or embed your service directly inside an existing HTTP framework without changing how clients call it. Browsers connect directly with `fetch()` (no Envoy or gRPC-Web proxy), `curl` works out of the box with plain JSON, and every server ships with a built-in web UI.

## Why SkirRPC?

| Feature | REST / OpenAPI | gRPC | SkirRPC |
| --- | --- | --- | --- |
| Streaming | SSE / WebSockets bolted on | Unary, server, client, bidi | Unary, server, client, bidi |
| Browser support | Native `fetch()` | Needs Envoy / gRPC-Web proxy | Native `fetch()` via lightweight library |
| Wire debugging | `curl` + Swagger UI | Requires `grpcurl` + reflection | Plain JSON `curl` + built-in `?studio` UI |
| Wire format | JSON | Protobuf binary | Skir binary on HTTP/2, JSON on HTTP/1.1 |
| Typed error details | Ad-hoc JSON | `google.protobuf.Any` packing | Tagged union responses or optional `err.detail` string (e.g., Skir JSON) |
| Server hosting | Any HTTP framework | Dedicated gRPC server | Standalone HTTP/2 server (like gRPC) or embedded into any existing HTTP framework |

## Defining an API

Start in your `.skir` schema with the `method` keyword and add `stream` before the request type, response type, or both:

```skir
import { User } from "user.skir";

struct GetUserRequest { user_id: int32; }
struct GetUserResponse { user: User?; }
struct InvalidUserDetail { field: string; reason: string; }

method GetUser(GetUserRequest): GetUserResponse = 12345;
method WatchUsers(WatchUsersRequest): stream UserAddedEvent = 34567;
method BatchAddUsers(stream User): BatchAddUsersSummary = 45678;
method SupportChat(stream ChatMessage): stream ChatMessage = 56789;
```

Unlike Protobuf/gRPC, Skir schemas have no `service` blocks—methods are standalone definitions that you compose freely onto whichever server or gateway owns them.

## Running a server

Unlike gRPC, which requires running a dedicated server process, SkirRPC lets you choose the hosting model that fits your architecture—and clients call both identically:

### Option A: Standalone `RpcServer`

Use `RpcServer` (from each language's `-rpc` package) when you want a dedicated HTTP/2 (`h2` TLS/mTLS or cleartext `h2c`) and HTTP/1.1 server—just like gRPC, with all four streaming modes, compact Skir binary framing, automatic JSON compatibility for HTTP/1.1 clients and `curl`, compression, interceptors, health checks, graceful `GOAWAY` draining, and RPC Studio.

```typescript
import { RpcError } from "skir-client";
import { RpcServer, usingStreamWriter } from "skir-rpc";
import {
  ChatMessage,
  GetUser,
  GetUserResponse,
  InvalidUserDetail,
  SupportChat,
  WatchUsers,
} from "../skirout/service";

const server = new RpcServer({ basePath: "/myapi", responseCompression: "gzip" });

// 1. Unary RPC with structured error detail
server.addMethod(GetUser, async (req) => {
  if (req.userId <= 0) {
    throw new RpcError("invalid_argument", "Invalid user_id", {
      detail: InvalidUserDetail.serializer.toJsonCode(
        InvalidUserDetail.create({ field: "user_id", reason: "must be positive" }),
      ),
    });
  }
  return GetUserResponse.create({ user: users.get(req.userId) ?? null });
});

// 2. Response streaming (push-writer style)
server.addMethod(
  WatchUsers,
  usingStreamWriter(async (req, writer, ctx) => {
    ctx.flushResponseHeaders();
    await watchEvents(req, (ev) => writer.write(ev), ctx.signal);
  }),
);

// 3. Full-duplex bidirectional streaming
server.addMethod(SupportChat, async function* (requests) {
  for await (const msg of requests) {
    yield ChatMessage.create({ sender: "bot", text: `Echo: ${msg.text}` });
  }
});

await server.listen({ port: 8787 });
```

### Option B: Embedded `Service`

Use `Service` (from the core client package, with zero extra transport dependencies) when you already run an HTTP framework—Express, FastAPI, Spring Boot, Ktor, Axum, `net/http`, Shelf, Vapor, or serverless handlers—and want to mount unary RPC endpoints right alongside your existing routes and middleware:

```typescript
import express from "express";
import { Service, installServiceOnExpressApp } from "skir-client";
import { GetUser, GetUserResponse } from "../skirout/service";

const app = express();
const service = new Service().addMethod(GetUser, async (req) =>
  GetUserResponse.create({ user: users.get(req.userId) ?? null }),
);

installServiceOnExpressApp(app, "/myapi", service);
```

In frameworks without a dedicated mount helper, pass incoming request bodies straight through `service.handleRequest(body, reqMeta)`. If you later migrate from embedded `Service` to standalone `RpcServer` for streaming or HTTP/2 multiplexing, client code does not have to change.

> [!NOTE]
> The examples above use TypeScript, but the same abstractions—`RpcServer`, `Service`, `StreamingRpcClient`, `SimpleRpcClient`, and `RpcError`—exist with idiomatic APIs across all 20 languages. See the code examples table below for standalone and framework-embedded integrations in every language.

## Calling a service

Every language offers a consistent client ladder sharing `invokeRemote` and immutable `Headers`:

| Client | Package | Capabilities | Compatible servers |
| --- | --- | --- | --- |
| `SimpleRpcClient` | Core client | Zero-dependency HTTP/1.1 unary client | Embedded `Service` and standalone `RpcServer` |
| `StreamingRpcClient` | `-rpc` | Multiplexed HTTP/2, all 4 modes, `dns:///` LB, retries, keepalives, mTLS | Standalone `RpcServer` |
| `WebStreamingRpcClient` | `skir-rpc/web` | Direct browser/edge `fetch()` unary + response streaming | Standalone `RpcServer` |

```typescript
import { RpcError, StreamingRpcClient } from "skir-rpc";
import { GetUser, GetUserRequest, InvalidUserDetail, WatchUsers, WatchUsersRequest } from "../skirout/service";

const client = new StreamingRpcClient("http://127.0.0.1:8787/myapi", {
  requestCompression: "gzip",
  defaultTimeoutMs: 5_000,
});

// Unary call + structured error handling
try {
  const res = await client.invokeRemote(GetUser, GetUserRequest.create({ userId: 42 }));
  console.log(res.user?.name);
} catch (err) {
  if (err instanceof RpcError) {
    const detail = err.detail
      ? InvalidUserDetail.serializer.fromJsonCode(err.detail)
      : undefined;
    console.error(err.code, detail?.field, detail?.reason);
  }
}

// Response streaming — breaking out of the loop automatically cancels the stream
for await (const event of client.invokeRemote(WatchUsers, WatchUsersRequest.create({ includeExisting: true }))) {
  console.log(event.user.name);
  break;
}
```

## Built for production

- **Canonical errors & structured details**: 16 standard status codes (`invalid_argument`, `not_found`, `permission_denied`, `unavailable`, …) with an optional UTF-8 `detail` string (e.g., serialized Skir JSON) for cross-cutting or mid-stream errors—while tagged union return types remain ideal for method-specific domain errors. Unexpected server exceptions are masked by default (`canSendUnknownErrorMessage`).
- **Deadlines & cascading cancellation**: Set per-call timeouts or deadlines, and pass `parentContext` on downstream calls so tighter deadlines propagate automatically and client cancellations abort downstream HTTP/2 streams.
- **Right format for each transport**: Framed HTTP/2 calls serialize in compact Skir binary while HTTP/1.1 unary endpoints accept and emit JSON on the same port—fast service-to-service, human-readable from `curl`.
- **Safe defaults out of the box**: Inbound payloads enforce `maxNestingDepth` (default `128`) and `maxReceiveMessageBytes` (default `4 MiB`) with decompression-bomb protection, custom HTTP/2 servers cap concurrent streams and Rapid Reset floods, and `exposeSchema: false` hides `?list` and `?studio` behind HTTP `404` when desired.
- **Health checks & graceful draining**: `RpcServer` serves `skir.health.Check`, streaming `skir.health.Watch`, and HTTP `GET /healthz`, and drains in-flight calls with HTTP/2 `GOAWAY` on shutdown.

## Built-in tooling

### RPC Studio

Every SkirRPC service includes a built-in interactive documentation and testing UI called RPC Studio.

Visit your endpoint with `?studio` (for example, `http://localhost:8787/myapi?studio`) to inspect every method, browse request/response schemas, and execute unary or streaming calls straight from the browser—enabled by default, or disabled in production with `exposeSchema: false`.

<HoverVideo src="/rpc-studio.mp4" />

You can try out a live demo locally:

```bash
npx skir-studio-demo
```

> [!TIP]
> If you are familiar with Swagger UI, RPC Studio fills the same role without external OpenAPI generators.
> RPC Studio also lets you download an agent-ready instruction file describing your API methods and schemas so AI assistants can call your service accurately.

![RPC Studio agent-ready instruction file](https://skir.build/studio-llms.png)

### Calling with cURL

Because `RpcServer` and `Service` both speak HTTP/1.1 JSON on the same endpoint, inspecting a unary method never requires special CLI plugins:

```bash
curl -X POST \
  -H "Content-Type: application/json" \
  -d '{"method": "GetUser", "request": {"user_id": 42}}' \
  http://localhost:8787/myapi
```

## Code examples

| Language | Server side | Client side |
| --- | --- | --- |
| TypeScript | [Express (`Service`)](https://github.com/gepheum/skir-typescript-example/blob/main/src/embedded-service.ts), [Standalone (`RpcServer`)](https://github.com/gepheum/skir-typescript-example/blob/main/src/standalone-server.ts) | [Simple](https://github.com/gepheum/skir-typescript-example/blob/main/src/simple-client.ts), [Streaming](https://github.com/gepheum/skir-typescript-example/blob/main/src/streaming-client.ts), [WebStreaming](https://github.com/gepheum/skir-typescript-example/blob/main/src/web-streaming-client.ts) |
| Python | [Flask](https://github.com/gepheum/skir-python-example/blob/main/embedded_service_flask.py), [FastAPI](https://github.com/gepheum/skir-python-example/blob/main/embedded_service_fastapi.py), [Litestar](https://github.com/gepheum/skir-python-example/blob/main/embedded_service_litestar.py), [Standalone](https://github.com/gepheum/skir-python-example/blob/main/standalone_server.py) | [Simple](https://github.com/gepheum/skir-python-example/blob/main/simple_client.py), [Streaming](https://github.com/gepheum/skir-python-example/blob/main/streaming_client.py) |
| Kotlin | [Ktor](https://github.com/gepheum/skir-kotlin-example/blob/main/src/main/kotlin/startservice/StartService.kt), [Standalone](https://github.com/gepheum/skir-kotlin-example/blob/main/src/main/kotlin/rpc/StandaloneServer.kt) | [Simple](https://github.com/gepheum/skir-kotlin-example/blob/main/src/main/kotlin/rpc/SimpleClient.kt), [Streaming](https://github.com/gepheum/skir-kotlin-example/blob/main/src/main/kotlin/rpc/StreamingClient.kt) |
| Java | [Spring Boot](https://github.com/gepheum/skir-java-example/blob/main/src/main/java/examples/StartService.java), [Standalone](https://github.com/gepheum/skir-java-example/blob/main/src/main/java/examples/StandaloneServer.java) | [Simple](https://github.com/gepheum/skir-java-example/blob/main/src/main/java/examples/SimpleClient.java), [Streaming](https://github.com/gepheum/skir-java-example/blob/main/src/main/java/examples/StreamingClient.java) |
| Scala | [Embedded](https://github.com/gepheum/skir-scala-example/blob/main/src/main/scala/examples/StartService.scala), [Standalone](https://github.com/gepheum/skir-scala-example/blob/main/src/main/scala/examples/StandaloneServer.scala) | [Simple](https://github.com/gepheum/skir-scala-example/blob/main/src/main/scala/examples/SimpleClient.scala), [Streaming](https://github.com/gepheum/skir-scala-example/blob/main/src/main/scala/examples/StreamingClient.scala) |
| Go | [net/http](https://github.com/gepheum/skir-go-example/blob/main/cmd/start-service/main.go), [Standalone](https://github.com/gepheum/skir-go-example/blob/main/cmd/standalone-server/main.go) | [Simple](https://github.com/gepheum/skir-go-example/blob/main/cmd/call-service/main.go), [Streaming](https://github.com/gepheum/skir-go-example/blob/main/cmd/streaming-client/main.go) |
| Rust | [Axum](https://github.com/gepheum/skir-rust-example/blob/main/src/bin/start_service.rs), [Standalone](https://github.com/gepheum/skir-rust-example/blob/main/src/bin/standalone_server.rs) | [Simple](https://github.com/gepheum/skir-rust-example/blob/main/src/bin/call_service.rs), [Streaming](https://github.com/gepheum/skir-rust-example/blob/main/src/bin/streaming_client.rs) |
| C++ | [cpp-httplib](https://github.com/gepheum/skir-cc-example/blob/main/service_start.cc), [Standalone](https://github.com/gepheum/skir-cc-example/blob/main/standalone_server.cc) | [Simple](https://github.com/gepheum/skir-cc-example/blob/main/service_client.cc), [Streaming](https://github.com/gepheum/skir-cc-example/blob/main/streaming_client.cc) |
| C# | [ASP.NET Core](https://github.com/gepheum/skir-csharp-example/blob/main/StartService.cs), [Standalone](https://github.com/gepheum/skir-csharp-example/blob/main/StandaloneServer.cs) | [Simple](https://github.com/gepheum/skir-csharp-example/blob/main/SimpleClient.cs), [Streaming](https://github.com/gepheum/skir-csharp-example/blob/main/StreamingClient.cs) |
| F# | [ASP.NET Core](https://github.com/gepheum/skir-fsharp-example/blob/main/StartService.fs), [Standalone](https://github.com/gepheum/skir-fsharp-example/blob/main/StandaloneServer.fs) | [Simple](https://github.com/gepheum/skir-fsharp-example/blob/main/SimpleClient.fs), [Streaming](https://github.com/gepheum/skir-fsharp-example/blob/main/StreamingClient.fs) |
| Dart | [Shelf](https://github.com/gepheum/skir-dart-example/blob/main/bin/start_service.dart), [Standalone](https://github.com/gepheum/skir-dart-example/blob/main/bin/standalone_server.dart) | [Simple](https://github.com/gepheum/skir-dart-example/blob/main/bin/simple_client.dart), [Streaming](https://github.com/gepheum/skir-dart-example/blob/main/bin/streaming_client.dart) |
| Swift | [Vapor](https://github.com/gepheum/skir-swift-example/blob/main/Sources/StartService/main.swift), [Standalone](https://github.com/gepheum/skir-swift-example/blob/main/Sources/StandaloneServer/main.swift) | [Simple](https://github.com/gepheum/skir-swift-example/blob/main/Sources/SimpleClient/main.swift), [Streaming](https://github.com/gepheum/skir-swift-example/blob/main/Sources/StreamingClient/main.swift) |
| Zig | [std.http.Server](https://github.com/gepheum/skir-zig-example/blob/main/src/start_service.zig), [Standalone](https://github.com/gepheum/skir-zig-example/blob/main/src/standalone_server.zig) | [Simple](https://github.com/gepheum/skir-zig-example/blob/main/src/simple_client.zig), [Streaming](https://github.com/gepheum/skir-zig-example/blob/main/src/streaming_client.zig) |
| Ruby | [WEBrick](https://github.com/gepheum/skir-ruby-example/blob/main/start_service.rb), [Standalone](https://github.com/gepheum/skir-ruby-example/blob/main/standalone_server.rb) | [Simple](https://github.com/gepheum/skir-ruby-example/blob/main/simple_client.rb), [Streaming](https://github.com/gepheum/skir-ruby-example/blob/main/streaming_client.rb) |
| PHP | [Built-in server](https://github.com/gepheum/skir-php-example/blob/main/start_service.php), [Standalone](https://github.com/gepheum/skir-php-example/blob/main/standalone_server.php) | [Simple](https://github.com/gepheum/skir-php-example/blob/main/simple_client.php), [Streaming](https://github.com/gepheum/skir-php-example/blob/main/streaming_client.php) |
| Elixir | [Plug + Bandit](https://github.com/gepheum/skir-elixir-example/blob/main/lib/skir_example/router.ex), [Standalone](https://github.com/gepheum/skir-elixir-example/blob/main/scripts/standalone_server.exs) | [Simple](https://github.com/gepheum/skir-elixir-example/blob/main/scripts/simple_client.exs), [Streaming](https://github.com/gepheum/skir-elixir-example/blob/main/scripts/streaming_client.exs) |
| Gleam | [Mist](https://github.com/gepheum/skir-gleam-example/blob/main/src/start_service.gleam), [Standalone](https://github.com/gepheum/skir-gleam-example/blob/main/src/standalone_server.gleam) | [Simple](https://github.com/gepheum/skir-gleam-example/blob/main/src/simple_client.gleam), [Streaming](https://github.com/gepheum/skir-gleam-example/blob/main/src/streaming_client.gleam) |
| OCaml | [Embedded](https://github.com/gepheum/skir-ocaml-example/blob/main/src/start_service.ml), [Standalone](https://github.com/gepheum/skir-ocaml-example/blob/main/src/standalone_server.ml) | [Simple](https://github.com/gepheum/skir-ocaml-example/blob/main/src/simple_client.ml), [Streaming](https://github.com/gepheum/skir-ocaml-example/blob/main/src/streaming_client.ml) |
| MoonBit | [moonbit/async](https://github.com/gepheum/skir-moonbit-example/blob/main/src/start_service.mbt), [Standalone](https://github.com/gepheum/skir-moonbit-example/blob/main/src/standalone_server/main.mbt) | [Simple](https://github.com/gepheum/skir-moonbit-example/blob/main/src/simple_client/main.mbt), [Streaming](https://github.com/gepheum/skir-moonbit-example/blob/main/src/streaming_client/main.mbt) |
| Roc | [basic-webserver](https://github.com/gepheum/skir-roc-example/blob/main/start_service.roc), [Standalone](https://github.com/gepheum/skir-roc-example/blob/main/standalone_server.roc) | [Simple](https://github.com/gepheum/skir-roc-example/blob/main/call_service.roc), [Streaming](https://github.com/gepheum/skir-roc-example/blob/main/streaming_client.roc) |
