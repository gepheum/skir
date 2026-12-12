# SkirRPC for Dart & Flutter (`skir_rpc`)

HTTP/2 streaming RPC server and client for Dart and Flutter — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Dart, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, and 11 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between Dart/Flutter apps, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), and backend services in any supported language.

> New to Skir? See the [Dart guide](https://skir.build/docs/dart), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invokeRemote` + immutable `Headers` everywhere):**
  - `SimpleRpcClient` (`skir_client`, replacing deprecated `ServiceClient`) — lightweight HTTP/1.1 `POST` client compatible with both HTTP/1.1 services (`Service`) and HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`skir_rpc`) — full-duplex HTTP/2 client for `RpcServer`, supporting all 4 RPC modes, connection pooling, `dns:///` & `dns+https:///` load balancing, `waitForReady`, `PING` keepalives, opt-in unary `RetryPolicy`, `gzip`/`deflate` compression, and TLS/mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer`):** Demultiplexes TLS/mTLS ALPN (`h2` + `http/1.1`) or cleartext `h2c` prior knowledge (`"PRI "` peek) + `http/1.1` on a single port, with graceful `GOAWAY` draining and 100% backward compatibility with HTTP/1.1 clients (`SimpleRpcClient`, browser `WebStreamingRpcClient`, `?list`, and `?studio`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and uses JSON for HTTP/1.1 unary calls) while decoding via `fromBytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical `RpcErrorCode` values (`cancelled`, `notFound`, `invalidArgument`, `unauthenticated`, …), immutable `Headers` & mutable `HeadersBuilder`, and optional string `err.detail` (for passing serialized Skir JSON or plain text).
- **Compression:** Built-in `gzip` and `deflate` with streaming decompression-bomb protection (`maxReceiveMessageBytes`), plus pluggable custom `CompressionCodec`s.
- **Built-in operational services:** Health checking (`checkHealth`, streaming `watchHealth`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```bash
dart pub add skir_rpc skir_client
```

Or add to your `pubspec.yaml`:

```yaml
dependencies:
  skir_client: ^1.0.20
  skir_rpc: ^0.1.3
```

Requires **Dart >= 3.7.0**.

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`skir_client`) | `StreamingRpcClient` (`skir_rpc`) |
|---|---|---|
| Underlying transport | `dart:io` `HttpClient` (HTTP/1.1 `POST`) | `package:http2` (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `roundRobin`, `pickFirst`, periodic DNS refresh, `waitForReady`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, custom `CompressionCodec`s |

---

## Quick start

### 1. Start an `RpcServer`

```dart
import 'dart:io';
import 'package:skir_rpc/skir_rpc.dart';
import 'skirout/service.dart';

class AuthContext {
  final String userId;
  const AuthContext(this.userId);
}

Future<void> main() async {
  final server = RpcServer<AuthContext>(
    basePath: '/myapi',
    responseCompression: 'gzip',
    authExtractor: (headers, peerCert) {
      final token = headers.getFirst('authorization');
      if (token == null || !token.startsWith('Bearer ')) {
        throw RpcError(RpcErrorCode.unauthenticated, 'Missing bearer token');
      }
      return AuthContext(token.substring('Bearer '.length));
    },
  );

  // 1. Unary RPC (Request -> Future<Response>)
  server.addMethod(getUserMethod, (req, ctx) async {
    ctx.responseHeaders.set('x-served-by', 'dart-1');
    ctx.responseTrailers.set('x-caller', ctx.auth.userId);
    return findUser(req.userId);
  });

  // 2. Response-Streaming RPC (Request -> Stream<Response>)
  server.addResponseStreamingMethod(watchUsersMethod, (req, ctx) async* {
    // Flush initial headers immediately before waiting for the first event
    ctx.flushResponseHeaders();
    while (!ctx.isCancelled) {
      yield await nextUserEvent(req, ctx.cancellationToken);
    }
  });

  // 3. Request-Streaming RPC (Stream<Request> -> Future<Response>)
  server.addRequestStreamingMethod(uploadLogsMethod, (requests, ctx) async {
    var count = 0;
    await for (final entry in requests) {
      await saveLog(entry);
      count++;
    }
    return UploadSummary(acceptedCount: count);
  });

  // 4. Bidirectional-Streaming RPC (Stream<Request> -> Stream<Response>)
  server.addBidiStreamingMethod(chatMethod, (requests, ctx) async* {
    await for (final msg in requests) {
      yield ChatReply(text: 'Echo: ${msg.text}');
    }
  });

  final address = await server.listen(port: 8787);
  print('Listening on ${address.url}');
  // Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

  ProcessSignal.sigterm.watch().listen((_) {
    server.shutdown(gracePeriod: const Duration(seconds: 10));
  });
}
```

> **No custom auth metadata?** Use `RpcServer.create(...)` for an `RpcServer<void>`.
>
> **Push-writer alternative:** Prefer imperative `await writer.write(msg)` over `async*` generators (e.g. when pushing from event-listener callbacks)? Wrap your handler with `usingStreamWriter` (or `usingBidiStreamWriter`):
> ```dart
> server.addResponseStreamingMethod(
>   watchUsersMethod,
>   usingStreamWriter((req, writer, ctx) async {
>     await writer.write(event1);
>     await writer.write(event2);
>   }),
> );
> ```

---

### 2. Call methods with `StreamingRpcClient`

```dart
import 'package:skir_rpc/skir_rpc.dart';
import 'skirout/service.dart';

Future<void> main() async {
  final client = StreamingRpcClient(
    'http://127.0.0.1:8787/myapi',
    defaultHeaders: Headers.of({'authorization': 'Bearer my-token'}),
    requestCompression: 'gzip',
    defaultTimeout: const Duration(seconds: 5),
    waitForReady: true,
    keepaliveInterval: const Duration(seconds: 30),
    retryPolicy: const RetryPolicy(
      maxAttempts: 3,
      initialBackoff: Duration(milliseconds: 100),
      retryableCodes: {RpcErrorCode.unavailable},
    ),
  );

  // 1. Unary call (optionally inspect response headers & trailers via callbacks)
  final user = await client.invokeRemote(
    getUserMethod,
    GetUserRequest(userId: '42'),
    options: CallOptions(
      onHeaders: (headers) => print('Request ID: ${headers.get('x-request-id')}'),
      onTrailers: (trailers) => print('Caller: ${trailers.get('x-caller')}'),
    ),
  );

  // 2. Response-streaming call
  final userStream = client.invokeResponseStreaming(
    watchUsersMethod,
    watchReq,
    options: const CallOptions(timeout: Duration(seconds: 60)),
  );
  await for (final event in userStream) {
    print('Event: $event');
    if (shouldStop(event)) {
      userStream.cancel('done watching'); // Sends HTTP/2 RST_STREAM -> cancels ctx on server
      break;
    }
  }

  // 3. Request-streaming call (pass a Stream, or push imperatively via openRequestStream)
  final summary = await client.invokeRequestStreaming(
    uploadLogsMethod,
    Stream.fromIterable([log1, log2, log3]),
  );

  final writable = client.openRequestStream(uploadLogsMethod);
  await writable.write(log1);
  await writable.write(log2);
  await writable.end();
  final summary2 = await writable.response;

  // 4. Full-duplex bidirectional streaming
  final duplex = client.openStream(chatMethod);
  await duplex.write(ChatMessage(text: 'hello'));
  await for (final reply in duplex) {
    print('Reply: ${reply.text}');
    await duplex.end();
  }

  await client.close();
}
```

---

## Errors & error details

Throw `RpcError` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` enum values, optional trailing `Headers`, and an optional string `detail` payload (e.g., JSON serialized from a Skir type):

```dart
import 'package:skir_rpc/skir_rpc.dart';
import 'skirout/errors.dart';

// Server side:
throw RpcError(
  RpcErrorCode.resourceExhausted,
  'API quota exceeded',
  detail: QuotaFailure.serializer.toJsonCode(
    QuotaFailure(limit: 100, subject: 'user:42'),
  ),
  headers: Headers.of({'x-retry-after-ms': '1000'}),
);

// Client side (works identically in StreamingRpcClient and SimpleRpcClient):
try {
  await client.invokeRemote(getUserMethod, req);
} on RpcError catch (err) {
  if (err.code == RpcErrorCode.resourceExhausted) {
    final quota = err.detail.isNotEmpty
        ? QuotaFailure.serializer.fromJsonCode(err.detail)
        : null;
    final retryAfter = err.headers.getFirst('x-retry-after-ms');
    print('${err.code.code}: ${err.message} quota=$quota retryAfter=$retryAfter');
  }
}
```

*(Note: throwing a legacy `ServiceError` from `skir_client` inside a handler is also supported and automatically mapped to the matching `RpcErrorCode`.)*

---

## Request headers & trailing headers

All clients and `RpcServer` use immutable case-insensitive multi-value `Headers` (`Headers.of`, `Headers.fromMap`, `Headers.fromMultiMap`, `Headers.builder()`) for incoming/outgoing headers and mutable `HeadersBuilder` for `ctx.responseHeaders` and `ctx.responseTrailers`:

```dart
final headers = (Headers.builder()
      ..set('x-request-id', 'req-123')
      ..append('x-tag', 'blue')
      ..append('x-tag', 'green'))
    .build();

await client.invokeRemote(
  getUserMethod,
  req,
  options: CallOptions(headers: headers),
);
```

---

## Deadlines & cascading cancellation

Set `timeout` or `deadline` on any `CallOptions`. When calling downstream services from inside a server handler, pass `CallOptions(parentContext: ctx)` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.cancellationToken`):

```dart
server.addMethod(getOrderDashboardMethod, (req, ctx) async {
  final results = await Future.wait([
    userClient.invokeRemote(
      getUserMethod,
      GetUserRequest(userId: req.userId),
      options: CallOptions(parentContext: ctx),
    ),
    orderClient.invokeRemote(
      listOrdersMethod,
      ListOrdersRequest(userId: req.userId),
      options: CallOptions(parentContext: ctx),
    ),
  ]);
  return buildDashboard(results[0], results[1]);
});
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

- **Static multi-endpoint pool:**
  ```dart
  final client = StreamingRpcClient.multi(
    ['http://10.0.0.1:8787/myapi', 'http://10.0.0.2:8787/myapi'],
    loadBalancingPolicy: LoadBalancingPolicy.roundRobin, // or pickFirst
  );
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```dart
  final client = StreamingRpcClient(
    'dns:///user-svc.prod.svc.cluster.local:8787/myapi',
    loadBalancingPolicy: LoadBalancingPolicy.roundRobin,
    dnsRefreshInterval: const Duration(seconds: 30), // Diffs pod IPs without dropping healthy sessions
    maxSessionsPerEndpoint: 4,                       // Scales HTTP/2 sessions per pod under load
    waitForReady: true,                              // Waits with backoff during pod rollouts
  );
  ```

---

## TLS & mutual TLS (mTLS)

```dart
import 'dart:io';
import 'package:skir_rpc/skir_rpc.dart';

final serverCtx = SecurityContext(withTrustedRoots: false)
  ..useCertificateChain('server-cert.pem')
  ..usePrivateKey('server-key.pem')
  ..setTrustedCertificates('client-ca.pem')
  ..setClientAuthorities('client-ca.pem');

final server = RpcServer.create(
  tls: TlsServerOptions(
    securityContext: serverCtx,
    requireClientCert: true, // Inspect verified cert via `ctx.tlsPeerCertificate`
  ),
);

final clientCtx = SecurityContext(withTrustedRoots: false)
  ..setTrustedCertificates('server-ca.pem')
  ..useCertificateChain('client-cert.pem')
  ..usePrivateKey('client-key.pem');

final client = StreamingRpcClient(
  'https://rpc.example.com:8443',
  tls: TlsClientOptions(securityContext: clientCtx),
);
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` use a single unified streaming signature that wraps unary and streaming RPCs alike:

```dart
// Server logging & timing interceptor
server.use((call, next) async* {
  final sw = Stopwatch()..start();
  try {
    yield* next(call.requests);
  } finally {
    print('${call.context.method.name} took ${sw.elapsedMilliseconds}ms');
  }
});

// Client header-injection interceptor (immutable Headers via withHeader/withHeaders)
client.use((call, requests, next) {
  return next(call.withHeader('x-correlation-id', generateId()), requests);
});
```

---

## Built-in health checking & server reflection

Built in on every `RpcServer` (configurable via `enableHealthService`):

```dart
// Update overall ('') or per-service health on the server (fluent):
server.setHealthStatus('orders', ServingStatus.serving);

// 1. Unary RPC health check:
final status = await client.checkHealth('orders');

// 2. Real-time streaming health watch:
await for (final nextStatus in client.watchHealth('orders')) {
  print('Orders health: $nextStatus');
}

// 3. Plain HTTP probe for Kubernetes / ALB load balancers:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery & interactive Skir Studio UI:
// GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip` and `deflate` are built in. To register custom codecs (e.g. Zstandard), implement `CompressionCodec` (`name`, `compress`, `decompress`) and pass `compressionCodecs: [zstdCodec]` to `RpcServer` and `StreamingRpcClient`.

---

## See also

- [Skir for Dart guide](https://skir.build/docs/dart)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Dart example repository](https://github.com/gepheum/skir-dart-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir_client` on pub.dev](https://pub.dev/packages/skir_client)
