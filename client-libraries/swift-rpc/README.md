# SkirRPC for Swift (`SkirRpc`)

Batteries-included HTTP/2 server and streaming client for Swift on macOS and Linux — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Swift, TypeScript, Python, Go, Rust, Java, Kotlin, C++, Dart, and 11 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic Swift code with `npx skir gen`, and talk between Swift apps/servers, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` requests, interactive RPC Studio (`?studio`), and backend services in any supported language. Powered by SwiftNIO (`NIOHTTP2`, `NIOSSL`) and native Swift `async`/`await` + `AsyncThrowingStream`.

> New to Skir? See the [Swift guide](https://skir.build/docs/swift), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invokeRemote` + value-type `Headers` everywhere):**
  - `SimpleRpcClient` (`SkirClient`) — zero-third-party-dependency HTTP/1.1 `POST` client built on `Foundation.URLSession`, compatible with **both** embedded HTTP/1.1 services (`Service`) and standalone HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`SkirRpc`) — full-duplex multiplexed HTTP/2 client for `RpcServer`, supporting all 4 RPC modes, connection pooling, `dns:///` & `dns+https:///` load balancing, `waitForReady`, `PING` keepalives, unary retries, `gzip`/`deflate`, TLS/mTLS, and interceptors.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer`):** Serves TLS/mTLS ALPN (`h2` + `http/1.1`) or cleartext (`h2c` prior knowledge + `http/1.1`) on a single port with graceful `GOAWAY` draining and unconditional wire compatibility with `SimpleRpcClient`, browser `WebStreamingRpcClient` (HTTP/1.1 chunked `application/skir`), `?list`, `?studio`, and `GET /healthz`.
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding via `fromBytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error details:** All 16 canonical error codes (`RpcErrorCode`: `.cancelled`, `.notFound`, `.invalidArgument`, `.unauthenticated`, …), initial & trailing `Headers`, and an optional UTF-8 `detail` string (`err.withDetail(...)` / `err.detail`).
- **Compression:** Built-in `gzip` and `deflate` with streaming decompression-bomb protection (`maxReceiveMessageBytes`), plus pluggable custom `CompressionCodec`s.
- **Built-in operational services:** Health checking (`checkHealth`, streaming `watchHealth`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

Add `SkirRpc` (which re-exports `SkirClient`) to your `Package.swift`:

```swift
dependencies: [
  .package(url: "https://github.com/gepheum/skir-swift-rpc", from: "0.1.0"),
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [
      .product(name: "SkirRpc", package: "skir-swift-rpc"),
    ]
  ),
]
```

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`SkirClient`) | `StreamingRpcClient` (`SkirRpc`) |
|---|---|---|
| Underlying transport | `Foundation.URLSession` (HTTP/1.1 `POST` JSON) | SwiftNIO HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `.roundRobin`, `.pickFirst`, periodic DNS refresh, `waitForReady`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, custom `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```swift
import SkirRpc

struct AuthContext: Sendable {
  let userId: String
}

let server = RpcServer<AuthContext>(
  basePath: "/myapi",
  authExtractor: { headers in
    guard let auth = headers.getFirst("authorization"), auth.hasPrefix("Bearer ") else {
      throw RpcError(.unauthenticated, "Missing bearer token")
    }
    return AuthContext(userId: String(auth.dropFirst("Bearer ".count)))
  },
  responseCompression: "gzip"
)

// 1. Unary RPC (Request -> Response)
server.addMethod(GetUser) { req, ctx in
  ctx.responseHeaders.set("x-served-by", "swift-1")
  ctx.responseTrailers.set("x-caller", ctx.auth.userId)
  return try await findUser(req.userId)
}

// 2. Response-Streaming RPC (Request -> AsyncThrowingStream<Response, Error>)
server.addMethod(
  WatchUsers,
  handler: usingStreamWriter { req, writer, ctx in
    ctx.flushResponseHeaders()
    while !ctx.isCancelled {
      let event = try await nextUserEvent(req)
      writer.write(event)
    }
  }
)

// 3. Request-Streaming RPC (AsyncThrowingStream<Request, Error> -> Response)
server.addMethod(UploadLogs) { requests, ctx in
  var count: Int32 = 0
  for try await entry in requests {
    try await saveLog(entry)
    count += 1
  }
  return UploadSummary(acceptedCount: count)
}

// 4. Bidirectional-Streaming RPC
server.addMethod(
  Chat,
  handler: usingStreamWriter { requests, writer, ctx in
    for try await msg in requests {
      writer.write(ChatReply(text: "Echo: \(msg.text)"))
    }
  }
)

let address = try await server.listen(port: 8787)
print("Listening on \(address.url)")
// Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

// Graceful GOAWAY shutdown
await server.shutdown(gracePeriod: 10.0)
```

> **Push-writer helper:** Use `usingStreamWriter { reqOrReqs, writer, ctx in ... }` whenever you want imperative `writer.write(msg)` ergonomics instead of constructing an `AsyncThrowingStream` manually.

---

### 2. Call methods with `StreamingRpcClient`

```swift
import SkirRpc

let client = try StreamingRpcClient(
  target: "http://127.0.0.1:8787/myapi",
  defaultHeaders: ["authorization": "Bearer my-token"],
  requestCompression: "gzip",
  defaultTimeout: 5.0,
  waitForReady: true,
  keepaliveInterval: 30.0,
  retryPolicy: RetryPolicy(
    maxAttempts: 3,
    initialBackoff: 0.1,
    retryableCodes: [.unavailable]
  )
)

// 1. Unary call
let user = try await client.invokeRemote(
  GetUser,
  request: GetUserRequest(userId: "42"),
  options: CallOptions(
    onHeaders: { headers in print("Served by:", headers.getFirst("x-served-by") ?? "") },
    onTrailers: { trailers in print("Caller:", trailers.getFirst("x-caller") ?? "") }
  )
)

// 2. Response-streaming call
let userStream = client.invokeRemote(WatchUsers, request: watchReq, options: CallOptions(timeout: 60.0))
for try await event in userStream {
  print("Event:", event)
  if shouldStop(event) {
    break  // Automatically sends HTTP/2 RST_STREAM(CANCEL) -> sets ctx.isCancelled on server
  }
}

// 3. Request-streaming call (array or imperative openStream)
let summary = try await client.invokeRemote(UploadLogs, requests: [log1, log2, log3])

let writable = client.openStream(UploadLogs)
try await writable.write(log1)
try await writable.write(log2)
await writable.end()
let summary2 = try await writable.response

// 4. Full-duplex bidirectional streaming
let duplex = client.openStream(Chat)
try await duplex.write(ChatMessage(text: "hello"))
await duplex.end()
for try await reply in duplex {
  print("Reply:", reply.text)
}

await client.close()
```

---

## Errors & structured error details

Throw `RpcError` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` cases, optional trailing `Headers`, and an optional UTF-8 `detail` string (e.g., a JSON-serialized Skir payload):

```swift
// Server side:
let detailJson = QuotaFailure.serializer.toJson(QuotaFailure(limit: 100, subject: "user:42"))
throw RpcError(.resourceExhausted, "API quota exceeded", headers: ["x-retry-after-ms": "1000"])
  .withDetail(detailJson)

// Client side:
do {
  _ = try await client.invokeRemote(GetUser, request: req)
} catch let err as RpcError where err.code == .resourceExhausted {
  let quota = err.detail.isEmpty ? nil : try? QuotaFailure.serializer.fromJson(err.detail)
  let retryAfter = err.headers.getFirst("x-retry-after-ms")
  print(err.code, err.message, quota as Any, retryAfter as Any)
}
```

---

## Request headers & trailing headers

All clients and `RpcServer` use the value-type case-insensitive multi-value `Headers` struct (`set`, `append`, `delete`, `get`, `getFirst`, `getAll`, `overridden(with:)`, `merged(with:)`):

```swift
var headers: Headers = ["x-request-id": "req-123"]
headers.append("x-tag", "blue")
headers.append("x-tag", "green")

_ = try await client.invokeRemote(GetUser, request: req, options: CallOptions(headers: headers))
```

---

## Deadlines & cascading cancellation

Set `timeout` or `deadline` on `CallOptions`. When calling downstream services from inside a server handler, pass `CallOptions(parentContext: ctx)` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.cancellationToken` + Swift `Task` cancellation):

```swift
server.addMethod(GetOrderDashboard) { req, ctx in
  async let user = userClient.invokeRemote(
    GetUser,
    request: GetUserRequest(userId: req.userId),
    options: CallOptions(parentContext: ctx)
  )
  async let orders = orderClient.invokeRemote(
    ListOrders,
    request: ListOrdersRequest(userId: req.userId),
    options: CallOptions(parentContext: ctx)
  )
  return try await buildDashboard(user, orders)
}
```

---

## Load balancing, dynamic DNS & session scaling

- **Static multi-endpoint pool:**
  ```swift
  let client = try StreamingRpcClient(
    targets: ["http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"],
    loadBalancingPolicy: .roundRobin // or .pickFirst
  )
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```swift
  let client = try StreamingRpcClient(
    target: "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
    loadBalancingPolicy: .roundRobin,
    maxSessionsPerEndpoint: 4,
    dnsRefreshInterval: 30.0
  )
  ```

---

## TLS & mutual TLS (mTLS)

```swift
// Server
let server = RpcServer<Void>(
  tls: TlsServerOptions(
    certificateChainPem: serverCertPem,
    privateKeyPem: serverKeyPem,
    clientCaPem: caPem,
    requireClientCert: true
  )
)

// Client
let client = try StreamingRpcClient(
  target: "https://api.example.com:8443/myapi",
  tls: TlsClientOptions(
    caPem: caPem,
    clientCertificatePem: clientCertPem,
    clientPrivateKeyPem: clientKeyPem
  )
)
```

---

## Interceptors

```swift
// Server interceptor
server.addInterceptor { call, next in
  let start = Date()
  try await next()
  let ms = Int(Date().timeIntervalSince(start) * 1000)
  call.context.responseTrailers.set("x-duration-ms", String(ms))
}

// Client interceptor
let client = try StreamingRpcClient(
  target: url,
  interceptors: [
    { call, next in
      try await next(call.withHeader("x-trace-id", UUID().uuidString))
    }
  ]
)
```

---

## Built-in health checking & server reflection

- **Unary check:** `try await client.checkHealth()` / `try await client.checkHealth(service: "orders")`
- **Streaming watch:** `for try await status in client.watchHealth(service: "orders") { ... }`
- **HTTP probe:** `GET /myapi/healthz` (`200 SERVING`, `503 NOT_SERVING`, `404` if unregistered)
- **Server reflection & Studio:** `GET /myapi?list` and `GET /myapi?studio`

---

## Custom compression codecs

Implement `CompressionCodec` and register it via `compressionCodecs:` on both `RpcServer` and `StreamingRpcClient`:

```swift
struct MyCodec: CompressionCodec {
  let name = "x-custom"
  func compress(_ data: [UInt8]) throws -> [UInt8] { ... }
  func decompress(_ data: [UInt8], maxBytes: Int) throws -> [UInt8] { ... }
}
```

---

## See also

- [Skir for Swift guide](https://skir.build/docs/swift)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Swift example repository](https://github.com/gepheum/skir-swift-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
- [`SkirClient` on GitHub](https://github.com/gepheum/skir-swift-client)
