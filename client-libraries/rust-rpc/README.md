[![crates.io](https://img.shields.io/crates/v/skir-rpc)](https://crates.io/crates/skir-rpc)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# SkirRPC for Rust (`skir-rpc`)

Batteries-included HTTP/2 server and multiplexed streaming client for Rust — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Rust, TypeScript, Python, Go, Java, Kotlin, Scala, C#, F#, Swift, Dart, C++, and 8 more).

Powered by Tokio, `h2`, and `rustls`, `skir-rpc` lets you define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between Rust services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` requests, and backend services in any supported language—with built-in interactive **RPC Studio** (`?studio`).

> New to Skir? See the [Rust guide](https://skir.build/docs/rust), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invoke_remote` + `Headers` everywhere):**
  - `SimpleRpcClient` (`skir-client`, aliased by deprecated `ServiceClient`) — HTTP/1.1 `POST` client compatible with both HTTP/1.1 services (`Service`) and HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`skir-rpc`) — full-duplex HTTP/2 client for HTTP/2 services (`RpcServer`), supporting all 4 RPC modes, connection pooling, `SETTINGS_MAX_CONCURRENT_STREAMS` session scaling, `dns:///` load balancing, `wait_for_ready`, `PING` keepalives, unary retries, `gzip`/`br`/`deflate`, and TLS/mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer`):** Serves TLS/mTLS (ALPN `h2` + `http/1.1`) or cleartext (`h2c` prior knowledge + `http/1.1`) on a single TCP port with graceful `GOAWAY` draining, browser `WebStreamingRpcClient` compatibility (`0x02` End-Of-Stream frames over HTTP/1.1 chunked & HTTP/2), and 100% backward compatibility with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding via `Serializer::from_bytes()` (accepting both Skir `"skir"` binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical error codes (`RpcErrorCode`: `Cancelled`, `NotFound`, `InvalidArgument`, `Unauthenticated`, …), initial & trailing `Headers`, and optional string `err.detail` (`err.with_detail(...)`).
- **Compression:** Built-in `gzip`, `deflate`, and `br` (Brotli) with streaming decompression-bomb protection (`max_receive_message_bytes`), plus pluggable custom `CompressionCodec` implementations.
- **Built-in operational services:** Health checking (`check_health`, streaming `watch_health`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```bash
cargo add skir-rpc skir-client
```

Or add to `Cargo.toml`:

```toml
[dependencies]
skir-client = "0.1.16"
skir-rpc = "0.1.3"
```

Requires **Rust edition 2021+**.

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`skir-client`) | `StreamingRpcClient` (`skir-rpc`) |
|---|---|---|
| Underlying transport | `reqwest` (HTTP/1.1 JSON) | Tokio + `h2` (`h2` TLS/mTLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response-Streaming, Request-Streaming, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `RoundRobin`, `PickFirst`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, `br` (Brotli), custom `CompressionCodec` |

*(Browser and Edge frontends using `WebStreamingRpcClient` from TypeScript's `skir-rpc/web` also connect directly to a Rust `RpcServer` with no Envoy or `grpc-web` proxy required.)*

---

## Quick start

### 1. Start an `RpcServer`

```rust
use std::time::Duration;
use futures_util::StreamExt;
use skir_rpc::{
    using_stream_writer, RequestStream, RpcError, RpcErrorCode, RpcServer, RpcServerOptions,
};

#[derive(Clone, Debug)]
struct AuthContext {
    user_id: String,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let options = RpcServerOptions::<AuthContext>::new()
        .with_base_path("/myapi")
        .with_response_compression("gzip")
        .with_auth_extractor(|headers, _ctx| async move {
            let Some(auth) = headers.get_first("authorization") else {
                return Err(RpcError::new(
                    RpcErrorCode::Unauthenticated,
                    "Missing bearer token",
                ));
            };
            let Some(user_id) = auth.strip_prefix("Bearer ") else {
                return Err(RpcError::new(
                    RpcErrorCode::Unauthenticated,
                    "Invalid bearer token",
                ));
            };
            Ok(AuthContext {
                user_id: user_id.to_owned(),
            })
        });

    let mut server = RpcServer::with_auth_options(options);

    // 1. Unary RPC (Request -> Response)
    server.add_method(get_user_method(), |req, ctx| async move {
        ctx.response_headers().set("x-served-by", "node-1");
        ctx.response_trailers().set("x-caller", &ctx.auth().user_id);
        Ok(find_user(&req.user_id).await)
    });

    // 2. Response-Streaming RPC (Request -> Stream<Item = Result<Response, RpcError>>)
    server.add_method(
        watch_users_method(),
        using_stream_writer(|req, writer, ctx| async move {
            // Flush initial HTTP 200 headers immediately before waiting for events
            ctx.flush_response_headers();
            while !ctx.is_cancelled() {
                if let Some(event) = next_user_event(&req, &ctx).await {
                    writer.write(event).await?;
                }
            }
            Ok(())
        }),
    );

    // 3. Request-Streaming RPC (RequestStream<Request> -> Response)
    server.add_method(upload_logs_method(), |mut requests, _ctx| async move {
        let mut count = 0;
        while let Some(entry) = requests.next().await {
            save_log(entry?).await;
            count += 1;
        }
        Ok(UploadSummary {
            accepted_count: count,
            ..Default::default()
        })
    });

    // 4. Bidirectional-Streaming RPC (RequestStream<Request> -> Stream<Response>)
    server.add_method(
        chat_method(),
        using_stream_writer(|mut requests: RequestStream<ChatMessage>, writer, _ctx| async move {
            while let Some(msg) = requests.next().await {
                let msg = msg?;
                writer
                    .write(ChatReply {
                        text: format!("Echo: {}", msg.text),
                        ..Default::default()
                    })
                    .await?;
            }
            Ok(())
        }),
    );

    let addr = server.listen("0.0.0.0", 8787).await?;
    println!("Listening on {}", addr.url);
    // Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

    tokio::signal::ctrl_c().await?;
    server.shutdown(Duration::from_secs(10)).await;
    Ok(())
}
```

> **Stream return vs `using_stream_writer`:** Any response-streaming or bidirectional-streaming handler can either return a `futures_core::Stream<Item = Result<Res, RpcError>>` directly or wrap an imperative `async move` callback with `using_stream_writer` (bounded backpressure `high_water_mark` defaults to `16`, configurable via `using_stream_writer_with_options`).

---

### 2. Call methods (`StreamingRpcClient`)

```rust
use std::time::Duration;
use futures_util::StreamExt;
use skir_rpc::{
    CallOptions, RetryPolicy, RpcErrorCode, StreamingRpcClient, StreamingRpcClientOptions,
};

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let opts = StreamingRpcClientOptions::new()
        .with_default_header("authorization", "Bearer secret-token")
        .with_request_compression("gzip")
        .with_default_timeout(Duration::from_secs(5))
        .with_wait_for_ready(true)
        .with_keepalive_interval(Duration::from_secs(30))
        .with_retry_policy(
            RetryPolicy::new(3)
                .with_initial_backoff(Duration::from_millis(50))
                .with_retryable_status_codes([RpcErrorCode::Unavailable]),
        );

    let client = StreamingRpcClient::with_options("http://127.0.0.1:8787/myapi", opts)?;

    // 1. Unary call (optionally inspect response headers & trailers via callbacks)
    let user = client
        .invoke_remote_with_options(
            get_user_method(),
            &GetUserRequest {
                user_id: "42".to_owned(),
                ..Default::default()
            },
            CallOptions::new()
                .with_on_headers(|h| println!("Served by: {:?}", h.get("x-served-by")))
                .with_on_trailers(|t| println!("Caller: {:?}", t.get("x-caller"))),
        )
        .await?;

    // 2. Response-streaming call
    //    Breaking out of the loop (or dropping `user_stream`) automatically sends
    //    HTTP/2 RST_STREAM(CANCEL), cancelling `ctx` on the server immediately!
    let mut user_stream = client.invoke_remote_with_options(
        watch_users_method(),
        &watch_req,
        CallOptions::new().with_timeout(Duration::from_secs(60)),
    );
    while let Some(event) = user_stream.next().await {
        let event = event?;
        if should_stop(&event) {
            break; // Sends RST_STREAM(CANCEL) automatically on Drop
        }
    }

    // 3. Request-streaming call (pass a Vec/array/Stream to invoke_remote, or push via open_stream)
    let summary = client
        .invoke_remote(upload_logs_method(), vec![log1.clone(), log2.clone()])
        .await?;

    let writable = client.open_stream(upload_logs_method());
    writable.write(log1).await?;
    writable.write(log2).await?;
    writable.end();
    let summary2 = writable.response().await?;

    // 4. Full-duplex bidirectional streaming
    let mut duplex = client.open_stream(chat_method());
    duplex
        .write(ChatMessage {
            text: "hello".to_owned(),
            ..Default::default()
        })
        .await?;
    while let Some(reply) = duplex.next().await {
        println!("Reply: {}", reply?.text);
        duplex.end();
    }

    client.close().await;
    Ok(())
}
```

---

## Errors & error details

Return `RpcError` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` variants, optional trailing `Headers`, and an optional string `detail` payload (e.g., JSON serialized from a Skir type):

```rust
use skir_client::{JsonFlavor, RpcError, RpcErrorCode, UnrecognizedValues};

// Server side:
let quota_json = QuotaFailure::serializer().to_json(
    &QuotaFailure {
        limit: 100,
        subject: "user:42".to_owned(),
        ..Default::default()
    },
    JsonFlavor::Dense,
);
return Err(
    RpcError::new(RpcErrorCode::ResourceExhausted, "API quota exceeded")
        .with_detail(quota_json)
        .with_headers([("x-retry-after-ms", "1000")]),
);

// Client side:
match client.invoke_remote(get_user_method(), &req).await {
    Ok(resp) => { /* ... */ }
    Err(err) if err.code == RpcErrorCode::ResourceExhausted => {
        let quota = (!err.detail.is_empty())
            .then(|| QuotaFailure::serializer().from_json(&err.detail, UnrecognizedValues::Keep).ok())
            .flatten();
        let retry_after = err.headers.get("x-retry-after-ms");
        eprintln!("{} {}: {:?} {:?}", err.code, err.message, quota, retry_after);
    }
    Err(err) => return Err(err.into()),
}
```

*(Returning a legacy `ServiceError` via `RpcServer::add_fallible_method` is also supported and automatically mapped to the matching `RpcErrorCode`.)*

---

## Request headers & trailing headers

All SkirRPC clients and `RpcServer` use the case-insensitive multi-value `Headers` container from `skir-client`:

```rust
use skir_rpc::{CallOptions, Headers};

let mut headers = Headers::from([("x-request-id", "req-123")]);
headers.append("x-tag", "blue");
headers.append("x-tag", "green");

client
    .invoke_remote_with_options(
        get_user_method(),
        &req,
        CallOptions::new().with_headers(headers),
    )
    .await?;
```

---

## Deadlines & cascading cancellation

Set `with_timeout` or `with_deadline` (`SystemTime`) on `CallOptions`. When calling downstream services from inside a server handler, pass `CallOptions::new().with_parent_context(&ctx)` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.cancelled()`):

```rust
server.add_method(get_order_dashboard_method(), move |req, ctx| {
    let user_client = user_client.clone();
    let order_client = order_client.clone();
    async move {
        let (user, orders) = tokio::try_join!(
            user_client.invoke_remote_with_options(
                get_user_method(),
                &GetUserRequest { user_id: req.user_id.clone(), ..Default::default() },
                CallOptions::new().with_parent_context(&ctx),
            ),
            order_client.invoke_remote_with_options(
                list_orders_method(),
                &ListOrdersRequest { user_id: req.user_id, ..Default::default() },
                CallOptions::new().with_parent_context(&ctx),
            ),
        )?;
        Ok(build_dashboard(user, orders))
    }
});
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

- **Static multi-endpoint pool:**
  ```rust
  let client = StreamingRpcClient::with_options(
      ["http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"],
      StreamingRpcClientOptions::new()
          .with_load_balancing_policy(LoadBalancingPolicy::RoundRobin), // or PickFirst
  )?;
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///` / `dnss:///`):**
  ```rust
  let client = StreamingRpcClient::with_options(
      "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
      StreamingRpcClientOptions::new()
          .with_load_balancing_policy(LoadBalancingPolicy::RoundRobin)
          .with_dns_refresh_interval(Duration::from_secs(30)) // Diffs pod IPs without dropping healthy sessions
          .with_max_sessions_per_endpoint(4)                  // Scales HTTP/2 sessions per pod when MAX_CONCURRENT_STREAMS fills
          .with_wait_for_ready(true),                         // Waits with backoff during pod rollouts up to call deadline
  )?;
  ```

---

## TLS & mutual TLS (mTLS)

```rust
use skir_rpc::{
    RpcServer, RpcServerOptions, StreamingRpcClient, StreamingRpcClientOptions,
    TlsClientOptions, TlsServerOptions,
};

let server_tls = TlsServerOptions::from_files("server-cert.pem", "server-key.pem")?
    .with_client_ca_pem(std::fs::read("client-ca.pem")?)
    .with_require_client_cert(true); // Inspect verified DER certs via `ctx.tls_peer_certificates()`

let server = RpcServer::with_options(
    RpcServerOptions::new().with_tls(server_tls),
);

let client_tls = TlsClientOptions::new()
    .with_ca_pem(std::fs::read("server-ca.pem")?)
    .with_client_identity(
        std::fs::read("client-cert.pem")?,
        std::fs::read("client-key.pem")?,
    );

let client = StreamingRpcClient::with_options(
    "https://rpc.example.com:8443",
    StreamingRpcClientOptions::new().with_tls(client_tls),
)?;
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` use a single unified streaming signature that wraps unary and streaming RPCs alike:

```rust
use skir_rpc::{
    BoxClientRequestStream, BoxServerStream, ClientInterceptCall, ClientInterceptorNext,
    ServerCallContext, ServerInterceptorNext,
};

// Server header & logging interceptor (accepts closures or `impl ServerInterceptor`)
server.add_interceptor(
    |requests: BoxServerStream, ctx: ServerCallContext<()>, next: ServerInterceptorNext<()>| {
        println!("Handling {}", ctx.method().name());
        ctx.response_headers().set("x-intercepted", "true");
        next(requests, ctx)
    },
);

// Client header-injection interceptor (accepts closures or `impl ClientInterceptor`)
client.add_interceptor(
    |mut call: ClientInterceptCall,
     requests: BoxClientRequestStream,
     next: ClientInterceptorNext| {
        call.headers.set("x-correlation-id", "corr-123");
        next(call, requests)
    },
);
```

---

## Built-in health checking & server reflection

Built in on every `RpcServer` (health checking configurable via `with_enable_health_service`):

```rust
use skir_rpc::ServingStatus;

// Update overall ("") or per-service health on the server:
server.set_health_status("orders", ServingStatus::Serving);

// 1. Unary RPC health check:
let status = client.check_health("orders").await?;

// 2. Real-time streaming health watch:
let mut watch = client.watch_health("orders");
while let Some(next_status) = watch.next().await {
    println!("Orders health: {}", next_status?);
}

// 3. Plain HTTP probe for Kubernetes / ALB load balancers:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery & interactive Skir Studio UI:
// GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip`, `deflate`, and `br` (Brotli) are built in. To register custom codecs (e.g. Zstandard), implement `CompressionCodec` (`name`, `compress`, `decompress` enforcing `max_output_bytes`) and pass `Arc::new(MyZstdCodec)` via `.with_compression_codec(...)` on `RpcServerOptions` and `StreamingRpcClientOptions`.

---

## See also

- [Skir for Rust guide](https://skir.build/docs/rust)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Rust example repository](https://github.com/gepheum/skir-rust-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir-client` on crates.io](https://crates.io/crates/skir-client)
