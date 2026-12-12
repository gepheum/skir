[![Packagist](https://img.shields.io/packagist/v/gepheum/skir-rpc)](https://packagist.org/packages/gepheum/skir-rpc)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# SkirRPC for PHP (`gepheum/skir-rpc`)

Batteries-included pure-PHP HTTP/2 server and multiplexed streaming client for [**Skir**](https://skir.build) — an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (PHP, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Dart, C++, and 10 more), with **zero C-extension or third-party networking dependencies** (runs on stock PHP 8.4+ with built-in `\Fiber`, `stream_select()`, `ext-json`, `ext-zlib`, and `ext-openssl`).

Define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between PHP services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl`, and backend services in any supported language — complete with an interactive RPC Studio UI built right into every server.

> New to Skir? See the [PHP guide](https://skir.build/docs/php), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming powered by native PHP 8.4+ `\Fiber` concurrency.
- **Consistent client ladder (`invokeRemote` + case-insensitive `Headers` everywhere):**
  - `SimpleRpcClient` (`gepheum/skir-client`, aliased by deprecated `ServiceClient`) — zero-dependency HTTP/1.1 `POST` client compatible with both embedded HTTP/1.1 services (`Service`) and standalone HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`gepheum/skir-rpc`) — multiplexed pure-PHP HTTP/2 client for HTTP/2 services (`RpcServer`), supporting all 4 RPC modes, session pooling, `dns:///` & `dns+https:///` load balancing, `waitForReady`, `PING` keepalives, unary retries, `gzip`/`deflate` compression, and TLS/mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer`):** Demultiplexes TLS/mTLS ALPN `h2` + `http/1.1` (or cleartext `h2c` prior knowledge + `http/1.1`) on a single port with graceful `GOAWAY` connection draining, browser `WebStreamingRpcClient` chunked streaming support, and 100% backward compatibility with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding via `Serializer::fromBytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error details:** All 16 canonical error codes (`RpcErrorCode`: `Cancelled`, `NotFound`, `InvalidArgument`, `Unauthenticated`, …), initial & trailing `Headers`, and an optional UTF-8 `$err->detail` string.
- **Compression:** Built-in `gzip` and `deflate` with incremental `inflate_add` decompression-bomb protection (`$maxReceiveMessageBytes`), plus pluggable custom `CompressionCodec` implementations.
- **Built-in operational services:** Health checking (`checkHealth`, streaming `watchHealth`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```bash
composer require gepheum/skir-rpc gepheum/skir-client
```

Or add to `composer.json`:

```json
{
  "require": {
    "php": ">=8.4",
    "gepheum/skir-client": "^0.1.7",
    "gepheum/skir-rpc": "^0.1.2"
  }
}
```

Requires **PHP >= 8.4** with standard `ext-json`, `ext-zlib`, and `ext-openssl`.

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`gepheum/skir-client`) | `StreamingRpcClient` (`gepheum/skir-rpc`) |
|---|---|---|
| Underlying transport | Standard PHP HTTP/1.1 stream wrapper | Pure-PHP RFC 9113 HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `round_robin`, `pick_first`, periodic DNS refresh, `waitForReady`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, custom `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```php
<?php

declare(strict_types=1);

use SkirClient\Headers;
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;
use SkirRpc\RpcServer;
use SkirRpc\ServerCallContext;
use function SkirRpc\usingStreamWriter;

final readonly class AuthContext
{
    public function __construct(public string $userId) {}
}

/** @var RpcServer<AuthContext> $server */
$server = new RpcServer(
    basePath: '/myapi',
    responseCompression: 'gzip',
    authExtractor: function (Headers $headers): AuthContext {
        $token = $headers->get('authorization') ?? '';
        if (!str_starts_with($token, 'Bearer ')) {
            throw new RpcError(RpcErrorCode::Unauthenticated, 'Missing bearer token');
        }
        return new AuthContext(substr($token, strlen('Bearer ')));
    },
);

// 1. Unary RPC (Request -> Response)
$server->addMethod($getUserMethod, function (GetUserRequest $req, ServerCallContext $ctx): GetUserResponse {
    $ctx->responseHeaders->set('x-served-by', 'php-node-1');
    $ctx->responseTrailers->set('x-caller', $ctx->auth->userId);
    return findUser($req->userId);
});

// 2. Response-Streaming RPC (Request -> iterable<Response>)
$server->addMethod($watchUsersMethod, function (WatchRequest $req, ServerCallContext $ctx): \Generator {
    // Flush initial headers immediately before waiting for the first event
    $ctx->flushResponseHeaders();
    while (!$ctx->isCancelled()) {
        yield nextUserEvent($req);
    }
});

// 3. Request-Streaming RPC (iterable<Request> -> Response)
$server->addMethod($uploadLogsMethod, function (iterable $requests, ServerCallContext $ctx): UploadSummary {
    $count = 0;
    foreach ($requests as $entry) {
        saveLog($entry);
        $count++;
    }
    return new UploadSummary(acceptedCount: $count);
});

// 4. Bidirectional-Streaming RPC (iterable<Request> -> iterable<Response>)
$server->addMethod($chatMethod, function (iterable $requests, ServerCallContext $ctx): \Generator {
    foreach ($requests as $msg) {
        yield new ChatReply(text: "Echo: {$msg->text}");
    }
});

$address = $server->listen(port: 8787);
echo "Listening on {$address->url}\n";
// Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

$server->serve();
```

> **Push-writer alternative:** Prefer imperative `$writer->write($msg)` over `yield` generators (e.g. when pushing from event callbacks)? Pass `usingStreamWriter` to `addMethod`:
> `$server->addMethod($watchUsersMethod, usingStreamWriter(function ($req, ServerStreamWriter $writer, ServerCallContext $ctx): void { $writer->write($event); }));`

---

### 2. Call methods (`StreamingRpcClient`)

```php
<?php

declare(strict_types=1);

use SkirClient\Headers;
use SkirClient\RpcErrorCode;
use SkirRpc\CallOptions;
use SkirRpc\RetryPolicy;
use SkirRpc\StreamingRpcClient;

$client = new StreamingRpcClient(
    target: 'http://127.0.0.1:8787/myapi',
    headers: fn () => ['authorization' => 'Bearer ' . getAccessToken()],
    requestCompression: 'gzip',
    defaultTimeoutSecs: 5.0,
    waitForReady: true,
    keepaliveIntervalSecs: 30.0,
    retryPolicy: new RetryPolicy(
        maxAttempts: 3,
        initialBackoffSecs: 0.1,
        retryableStatusCodes: [RpcErrorCode::Unavailable],
    ),
);

// 1. Unary call (optionally inspect response headers & trailers via callbacks)
$user = $client->invokeRemote(
    $getUserMethod,
    new GetUserRequest(userId: '42'),
    new CallOptions(
        onHeaders: fn (Headers $h) => printf("Request ID: %s\n", $h->get('x-request-id')),
        onTrailers: fn (Headers $t) => printf("Caller: %s\n", $t->get('x-caller')),
    ),
);

// 2. Response-streaming call (breaking out of foreach immediately sends HTTP/2 RST_STREAM(CANCEL)!)
$userStream = $client->invokeRemote(
    $watchUsersMethod,
    $watchReq,
    new CallOptions(timeoutSecs: 60.0),
);
foreach ($userStream as $event) {
    processEvent($event);
    if (shouldStop($event)) {
        break; // Automatically sends RST_STREAM(CANCEL) -> sets $ctx->isCancelled() on server
    }
}

// 3. Request-streaming call (pass an array/Generator to invokeRemote, or push via openStream)
$summary = $client->invokeRemote($uploadLogsMethod, [$log1, $log2, $log3]);

$writable = $client->openStream($uploadLogsMethod);
$writable->write($log1);
$writable->write($log2);
$writable->end();
$summary2 = $writable->response();

// 4. Full-duplex bidirectional streaming
$duplex = $client->openStream($chatMethod);
$duplex->write(new ChatMessage(text: 'hello'));
foreach ($duplex as $reply) {
    echo "Reply: {$reply->text}\n";
    $duplex->end();
}

$client->close();
```

---

## Errors & structured error details

Throw `RpcError` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` enum cases (or string literals), optional trailing `Headers`, and an optional UTF-8 `detail` string (e.g., a JSON-serialized Skir payload):

```php
use SkirClient\RpcError;
use SkirClient\RpcErrorCode;

// Server side:
throw new RpcError(
    RpcErrorCode::ResourceExhausted,
    'API quota exceeded',
    headers: ['x-retry-after-ms' => '1000'],
    detail: QuotaFailure::serializer()->toJsonCode(
        new QuotaFailure(limit: 100, subject: 'user:42'),
    ),
);

// Client side:
try {
    $client->invokeRemote($getUserMethod, $req);
} catch (RpcError $err) {
    if ($err->errorCode === RpcErrorCode::ResourceExhausted) {
        $quota = $err->detail !== ''
            ? QuotaFailure::serializer()->fromJsonCode($err->detail)
            : null;
        $retryAfter = $err->headers->get('x-retry-after-ms');
        error_log("{$err->errorCode->value}: {$err->getMessage()} (retry after {$retryAfter}ms)");
    }
}
```

*(Note: throwing a legacy `ServiceError` from `gepheum/skir-client` inside an `RpcServer` handler is also supported and automatically translated to the matching `RpcErrorCode`.)*

---

## Request headers & trailing headers

`SimpleRpcClient`, `StreamingRpcClient`, and `RpcServer` all share immutable `SkirClient\Headers` and mutable `SkirClient\HeadersBuilder`:

```php
use SkirClient\Headers;
use SkirRpc\CallOptions;

// Build incrementally with Headers::builder():
$headers = Headers::builder()
    ->set('x-request-id', 'req-123')
    ->append('x-tag', 'blue')
    ->append('x-tag', 'green')
    ->build();

// Or derive modified copies functionally:
$extraHeaders = Headers::of(['x-request-id' => 'req-456'])
    ->withAppended('x-tag', 'amber');

$client->invokeRemote($getUserMethod, $req, new CallOptions(headers: $headers));
```

---

## Deadlines & cascading cancellation

Set `timeoutSecs` or `deadline` (`DateTimeInterface`, Skir `Timestamp`, or Unix epoch seconds) on any call. When calling downstream services from inside a server handler, pass `new CallOptions(parentContext: $ctx)` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`$ctx->isCancelled()`):

```php
$server->addMethod($getOrderDashboardMethod, function (DashboardRequest $req, ServerCallContext $ctx) use ($userClient, $orderClient): Dashboard {
    $callOpts = new CallOptions(parentContext: $ctx);
    $user = $userClient->invokeRemote($getUserMethod, new GetUserRequest(userId: $req->userId), $callOpts);
    $orders = $orderClient->invokeRemote($listOrdersMethod, new ListOrdersRequest(userId: $req->userId), $callOpts);
    return buildDashboard($user, $orders);
});
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

- **Static multi-endpoint pool:**
  ```php
  $client = new StreamingRpcClient(
      target: ['http://10.0.0.1:8787/myapi', 'http://10.0.0.2:8787/myapi'],
      loadBalancingPolicy: 'round_robin', // or 'pick_first'
  );
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```php
  $client = new StreamingRpcClient(
      target: 'dns:///user-svc.prod.svc.cluster.local:8787/myapi',
      loadBalancingPolicy: 'round_robin',
      dnsRefreshIntervalSecs: 30.0, // Periodically diffs pod IPs without dropping healthy sessions
      maxSessionsPerEndpoint: 4,    // Scales HTTP/2 sessions per pod when MAX_CONCURRENT_STREAMS fills
      waitForReady: true,           // Waits with backoff during pod rollouts up to call deadline
  );
  ```

---

## TLS & mutual TLS (mTLS)

Both file paths and inline PEM strings are accepted by `TlsServerOptions` and `TlsClientOptions`:

```php
use SkirRpc\RpcServer;
use SkirRpc\StreamingRpcClient;
use SkirRpc\TlsClientOptions;
use SkirRpc\TlsServerOptions;

$server = new RpcServer(
    tls: new TlsServerOptions(
        cert: 'server-cert.pem',
        key: 'server-key.pem',
        ca: 'client-ca.pem',
        requireClientCert: true, // Inspect verified cert via `$ctx->tlsPeerCertificate`
    ),
);

$client = new StreamingRpcClient(
    target: 'https://rpc.example.com:8443',
    tls: new TlsClientOptions(
        ca: 'server-ca.pem',
        cert: 'client-cert.pem',
        key: 'client-key.pem',
    ),
);
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` use a single unified streaming signature that wraps unary and streaming RPCs alike:

```php
use SkirRpc\ClientInterceptCall;
use SkirRpc\InterceptedClientStream;
use SkirRpc\ServerInterceptCall;

// Server logging & timing interceptor
$server->use(function (ServerInterceptCall $call, \Closure $next): \Generator {
    $start = hrtime(true);
    try {
        yield from $next($call->requests);
    } finally {
        $ms = (hrtime(true) - $start) / 1_000_000;
        error_log(sprintf('%s took %.1fms', $call->context->method->name, $ms));
    }
});

// Client header-injection interceptor
$client->use(function (ClientInterceptCall $call, iterable $requests, \Closure $next): InterceptedClientStream {
    return $next($call->withHeader('x-correlation-id', bin2hex(random_bytes(8))), $requests);
});
```

---

## Built-in health checking & server reflection

Built in on every `RpcServer` (configurable via `$enableHealthService`):

```php
use SkirRpc\ServingStatus;

// Update overall ('') or per-service health on the server:
$server->setHealthStatus('orders', ServingStatus::Serving);

// 1. Unary RPC health check:
$status = $client->checkHealth('orders'); // ServingStatus::Serving

// 2. Real-time streaming health watch:
foreach ($client->watchHealth('orders') as $nextStatus) {
    echo "Orders health: {$nextStatus->value}\n";
}

// 3. Plain HTTP probe for Kubernetes / ALB load balancers:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery & interactive Skir Studio UI:
// GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip` and `deflate` are built in. To register custom codecs (e.g. Zstandard or Brotli), implement `SkirRpc\CompressionCodec` (`name()`, `compress()`, `decompress()`) and pass `compressionCodecs: [$zstdCodec]` to `RpcServer` and `StreamingRpcClient`.

---

## See also

- [Skir for PHP guide](https://skir.build/docs/php)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full PHP example repository](https://github.com/gepheum/skir-php-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`gepheum/skir-client` on Packagist](https://packagist.org/packages/gepheum/skir-client)
