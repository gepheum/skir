[![Maven Central](https://img.shields.io/maven-central/v/build.skir/skir-rpc)](https://central.sonatype.com/artifact/build.skir/skir-rpc)
[![build](https://github.com/gepheum/skir/actions/workflows/ci-kotlin.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# SkirRPC for Kotlin, Java & Scala (`build.skir:skir-rpc`)

Batteries-included HTTP/2 server and multiplexed streaming client for the JVM (Kotlin, Java, and Scala) — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Kotlin, Java, Scala, TypeScript, Python, Go, Rust, C#, F#, Swift, Dart, C++, and 8 more).

Powered by Netty HTTP/2 and `kotlinx.coroutines` (`Flow` + `suspend`), `build.skir:skir-rpc` lets you define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between JVM services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` requests, and backend services in any supported language—with built-in interactive **RPC Studio** (`?studio`).

> New to Skir? See the [Kotlin](https://skir.build/docs/kotlin), [Java](https://skir.build/docs/java), or [Scala](https://skir.build/docs/scala) guides, [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary (`Method`), response-streaming (`ResponseStreamingMethod`), request-streaming (`RequestStreamingMethod`), and full-duplex bidirectional streaming (`BidiStreamingMethod`).
- **Consistent client ladder (`invokeRemote` + `Headers` everywhere):**
  - `SimpleRpcClient` (`build.skir:skir-client`, subclassed by deprecated `ServiceClient`) — zero-extra-dependency JDK `HttpClient` HTTP/1.1 client compatible with both HTTP/1.1 services (`Service`) and HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`build.skir:skir-rpc`) — full-duplex multiplexed Netty HTTP/2 client for HTTP/2 services (`RpcServer`), supporting all 4 RPC modes, connection pooling, `dns:///` & `dnss:///` load balancing, `waitForReady`, `PING` keepalives, `gzip`/`deflate`, and mTLS.
- **Self-hosted HTTP/2 server (`RpcServer`):** Runs HTTP/2 and HTTP/1.1 on a single port (TLS/mTLS ALPN `h2` + `http/1.1`, or cleartext `h2c` prior knowledge + `http/1.1`) with graceful `GOAWAY` draining, browser `WebStreamingRpcClient` support, and full backward compatibility with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and uses JSON for HTTP/1.1 unary calls) while decoding via `fromBytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical error codes (`RpcErrorCode`: `CANCELLED`, `NOT_FOUND`, `INVALID_ARGUMENT`, `UNAUTHENTICATED`, …), initial & trailing `Headers`, and optional string `err.detail` (for passing serialized Skir JSON or plain text).
- **Compression:** Built-in `gzip` and `deflate` with decompression-bomb protection (`maxReceiveMessageBytes`), plus pluggable custom `CompressionCodec` implementations.
- **Built-in operational services:** Health checking (`checkHealth`, streaming `watchHealth`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

Requires **JVM 17+**.

### Gradle (Kotlin DSL)

```kotlin
dependencies {
    implementation("build.skir:skir-rpc:0.1.3")
    implementation("build.skir:skir-client:1.1.9")
}
```

### Maven

```xml
<dependency>
    <groupId>build.skir</groupId>
    <artifactId>skir-rpc</artifactId>
    <version>0.1.3</version>
</dependency>
```

### sbt (Scala)

```scala
libraryDependencies ++= Seq(
  "build.skir" % "skir-rpc" % "0.1.3",
  "build.skir" % "skir-client" % "1.1.9",
)
```

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`build.skir:skir-client`) | `StreamingRpcClient` (`build.skir:skir-rpc`) |
|---|---|---|
| Underlying transport | JDK `java.net.http.HttpClient` (HTTP/1.1 JSON) | Netty HTTP/2 (`h2` TLS ALPN & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer` across Kotlin, TypeScript, Python, …) |
| Client-side LB & `dns:///` | Standard HTTP | `ROUND_ROBIN`, `PICK_FIRST`, periodic DNS refresh, `waitForReady`, `PING` |
| Built-in compression | Standard HTTP | Per-message `gzip`, `deflate`, custom `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```kotlin
import build.skir.rpc.RpcServer
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.flow
import skirout.service.Chat
import skirout.service.ChatReply
import skirout.service.GetUser
import skirout.service.UploadLogs
import skirout.service.UploadSummary
import skirout.service.WatchUsers

data class AuthContext(val userId: String)

suspend fun main() {
    val server = RpcServer<AuthContext>(
        basePath = "/myapi",
        responseCompression = "gzip",
        authExtractor = { headers, _ ->
            val token = headers.get("authorization")
            if (token == null || !token.startsWith("Bearer ")) {
                throw RpcException(RpcErrorCode.UNAUTHENTICATED, "Missing bearer token")
            }
            AuthContext(userId = token.removePrefix("Bearer "))
        },
    )

    // 1. Unary RPC (Req -> Res)
    server.addMethod(GetUser) { req, ctx ->
        ctx.responseHeaders.set("x-served-by", "node-1")
        ctx.responseTrailers.set("x-caller", ctx.auth.userId)
        findUser(req.userId)
    }

    // 2. Response-Streaming RPC (Req -> Flow<Res>)
    server.addMethod(WatchUsers) { req, ctx ->
        flow {
            // Flush initial headers immediately before waiting for the first event
            ctx.flushResponseHeaders()
            while (!ctx.isCancelled) {
                emit(nextUserEvent(req))
                delay(100)
            }
        }
    }

    // 3. Request-Streaming RPC (Flow<Req> -> Res)
    server.addMethod(UploadLogs) { requests, _ ->
        var count = 0
        requests.collect { entry ->
            saveLog(entry)
            count++
        }
        UploadSummary(acceptedCount = count)
    }

    // 4. Bidirectional-Streaming RPC (Flow<Req> -> Flow<Res>)
    server.addMethod(Chat) { requests, _ ->
        flow {
            requests.collect { msg ->
                emit(ChatReply(text = "Echo: ${msg.text}"))
            }
        }
    }

    val address = server.listen(port = 8787, host = "0.0.0.0")
    println("Listening on ${address.url}")
    // Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

    Runtime.getRuntime().addShutdownHook(
        Thread { server.shutdownBlocking() },
    )
}
```

> **Push-writer alternative:** Prefer imperative `writer.write(msg)` over `flow { emit(...) }` builders (e.g. when pushing from event-listener callbacks)? Wrap your callback in `usingStreamWriter`:
> `server.addMethod(WatchUsers, usingStreamWriter { req, writer, ctx -> writer.write(event) })`.

---

### 2. Call methods (`StreamingRpcClient`)

```kotlin
import build.skir.rpc.CallOptions
import build.skir.rpc.RetryPolicy
import build.skir.rpc.StreamingRpcClient
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import java.time.Duration
import skirout.service.Chat
import skirout.service.ChatMessage
import skirout.service.GetUser
import skirout.service.GetUserRequest
import skirout.service.UploadLogs
import skirout.service.WatchUsers

suspend fun runClient() {
    val client = StreamingRpcClient(
        url = "http://127.0.0.1:8787/myapi",
        defaultHeaders = Headers.of("authorization" to "Bearer ${getAccessToken()}"),
        requestCompression = "gzip",
        defaultTimeout = Duration.ofSeconds(5),
        defaultWaitForReady = true,
        keepaliveInterval = Duration.ofSeconds(30),
        defaultRetryPolicy = RetryPolicy(
            maxAttempts = 3,
            initialBackoff = Duration.ofMillis(50),
            retryableCodes = setOf(RpcErrorCode.UNAVAILABLE),
        ),
    )

    client.useAsync { rpc ->
        // 1. Unary call (optionally inspect response headers & trailers via callbacks)
        val user = rpc.invokeRemote(
            GetUser,
            GetUserRequest(userId = "42"),
            CallOptions(
                onHeaders = { h -> println("Request ID: ${h.get("x-request-id")}") },
                onTrailers = { t -> println("Caller: ${t.get("x-caller")}") },
            ),
        )

        // 2. Response-streaming call
        val userStream = rpc.invokeRemote(
            WatchUsers,
            watchReq,
            CallOptions(timeout = Duration.ofSeconds(60)),
        )
        userStream.collect { event ->
            println("Event: $event")
            if (shouldStop(event)) {
                userStream.cancel("done watching") // Sends HTTP/2 RST_STREAM -> cancels handler on server
            }
        }

        // 3. Request-streaming call (pass a Flow/Iterable to invokeRemote, or push via openStream)
        val summary = rpc.invokeRemote(UploadLogs, listOf(log1, log2, log3))

        val writable = rpc.openStream(UploadLogs)
        writable.write(log1)
        writable.write(log2)
        writable.end()
        val summary2 = writable.response()

        // 4. Full-duplex bidirectional streaming
        val duplex = rpc.openStream(Chat)
        duplex.write(ChatMessage(text = "hello"))
        duplex.collect { reply ->
            println("Reply: ${reply.text}")
            duplex.end()
        }
    }
}
```

---

## Errors & error details

Throw `RpcException` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` enum values, optional trailing `Headers`, and an optional string `detail` payload (e.g., JSON serialized from a Skir type):

```kotlin
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import skirout.errors.QuotaFailure

// Server side:
throw RpcException(
    code = RpcErrorCode.RESOURCE_EXHAUSTED,
    message = "API quota exceeded",
    headers = Headers.of("x-retry-after-ms" to "1000"),
    detail = QuotaFailure.serializer.toJsonCode(
        QuotaFailure(limit = 100, subject = "user:42"),
    ),
)

// Client side:
try {
    client.invokeRemote(GetUser, req)
} catch (err: RpcException) {
    if (err.code == RpcErrorCode.RESOURCE_EXHAUSTED) {
        val quota = if (err.detail.isNotEmpty()) QuotaFailure.serializer.fromJsonCode(err.detail) else null
        val retryAfter = err.headers.get("x-retry-after-ms")
        System.err.println("${err.code}: ${err.message} quota=$quota retryAfter=$retryAfter")
    }
}
```

*(Note: throwing a deprecated `ServiceException` from `build.skir:skir-client` inside an `RpcServer` handler is also supported and automatically mapped to the matching `RpcErrorCode`.)*

---

## Request headers & trailing headers

All clients and `RpcServer` use the immutable case-insensitive multi-value `Headers` data class (`Headers.of(...)`, `Headers.builder()`, `onHeaders`, `onTrailers`, and `ctx.requestHeaders`, plus `Headers.Builder` on `ctx.responseHeaders` and `ctx.responseTrailers`):

```kotlin
val headers = Headers.build {
    set("x-request-id", "req-123")
    append("x-tag", "blue")
    append("x-tag", "green")
}

client.invokeRemote(GetUser, req, CallOptions(headers = headers))
```

---

## Deadlines & cascading cancellation

Set `timeout` (`Duration`) or `deadline` (`Instant`) on `CallOptions`. When calling downstream services from inside a server handler, pass `CallOptions(parentContext = ctx)` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation**:

```kotlin
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope

server.addMethod(GetOrderDashboard) { req, ctx ->
    coroutineScope {
        val userDeferred = async {
            userClient.invokeRemote(
                GetUser,
                GetUserRequest(userId = req.userId),
                CallOptions(parentContext = ctx),
            )
        }
        val ordersDeferred = async {
            orderClient.invokeRemote(
                ListOrders,
                ListOrdersRequest(userId = req.userId),
                CallOptions(parentContext = ctx),
            )
        }
        buildDashboard(userDeferred.await(), ordersDeferred.await())
    }
}
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

- **Static multi-endpoint pool:**
  ```kotlin
  val client = StreamingRpcClient(
      targets = listOf("http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"),
      loadBalancingPolicy = LoadBalancingPolicy.ROUND_ROBIN, // or LoadBalancingPolicy.PICK_FIRST
  )
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dnss:///`):**
  ```kotlin
  val client = StreamingRpcClient(
      url = "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
      loadBalancingPolicy = LoadBalancingPolicy.ROUND_ROBIN,
      dnsRefreshInterval = Duration.ofSeconds(30), // Periodically diffs pod IPs without dropping healthy sessions
      maxConnectionsPerEndpoint = 4,               // Scales HTTP/2 sessions per pod when MAX_CONCURRENT_STREAMS fills
      defaultWaitForReady = true,                  // Waits with backoff during pod rollouts up to call deadline
  )
  ```

---

## TLS & mutual TLS (mTLS)

```kotlin
import build.skir.rpc.RpcServer
import build.skir.rpc.StreamingRpcClient
import build.skir.rpc.TlsClientOptions
import build.skir.rpc.TlsServerOptions
import java.nio.file.Path

val server = RpcServer(
    tls = TlsServerOptions.fromFiles(
        certChainPath = Path.of("server-cert.pem"),
        privateKeyPath = Path.of("server-key.pem"),
        clientCaCertPath = Path.of("client-ca.pem"),
        requireClientCert = true, // Inspect verified certs via `ctx.tlsPeerCertificates`
    ),
)

val client = StreamingRpcClient(
    url = "https://rpc.example.com:8443",
    tls = TlsClientOptions.fromFiles(
        caCertPath = Path.of("server-ca.pem"),
        clientCertPath = Path.of("client-cert.pem"),
        clientKeyPath = Path.of("client-key.pem"),
    ),
)
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` use a single unified `Flow`-based streaming signature that wraps unary and streaming RPCs alike:

```kotlin
import kotlinx.coroutines.flow.onCompletion
import java.util.UUID

// Server logging & timing interceptor
server.use { call, next ->
    val startNanos = System.nanoTime()
    next(call.requests).onCompletion {
        val ms = (System.nanoTime() - startNanos) / 1_000_000.0
        println("${call.context.method.name} took ${"%.1f".format(ms)}ms")
    }
}

// Client header-injection interceptor
client.use { call, requests, next ->
    next(call.withHeader("x-correlation-id", UUID.randomUUID().toString()), requests)
}
```

---

## Built-in health checking & server reflection

Built in on every `RpcServer` (health checking configurable via `enableHealthService`):

```kotlin
import build.skir.rpc.ServingStatus

// Update overall ("") or per-service health on the server:
server.setHealthStatus("orders", ServingStatus.SERVING) // SERVING | NOT_SERVING | UNKNOWN

// 1. Unary RPC health check:
val status = client.checkHealth("orders")

// 2. Real-time streaming health watch:
client.watchHealth("orders").collect { nextStatus ->
    println("Orders health: $nextStatus")
}

// 3. Plain HTTP probe for Kubernetes / ALB load balancers:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery & interactive Skir Studio UI:
// GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip` and `deflate` are built in. To register custom codecs (e.g. Brotli or Zstandard), implement `CompressionCodec` (`name`, `compress`, `decompress`) and pass `compressionCodecs = listOf(zstdCodec)` to `RpcServer` and `StreamingRpcClient`.

---

## See also

- [Skir for Kotlin guide](https://skir.build/docs/kotlin)
- [Skir for Java guide](https://skir.build/docs/java)
- [Skir for Scala guide](https://skir.build/docs/scala)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- Example repositories: [Kotlin](https://github.com/gepheum/skir-kotlin-example) · [Java](https://github.com/gepheum/skir-java-example) · [Scala](https://github.com/gepheum/skir-scala-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`build.skir:skir-client` on Maven Central](https://central.sonatype.com/artifact/build.skir/skir-client)
