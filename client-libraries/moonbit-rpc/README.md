# SkirRPC for MoonBit (`gepheum/skir-rpc`)

HTTP/2 streaming RPC server and client for MoonBit — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (MoonBit, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, Dart, and 10 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic MoonBit code with `npx skir gen`, and talk between MoonBit services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl`, built-in RPC Studio, and backends in any supported language—powered by `moonbitlang/async` with pure-MoonBit HTTP/2 (`h2` / `h2c`) and HPACK framing.

> New to Skir? See the [MoonBit guide](https://skir.build/docs/moonbit), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invoke_remote` + case-insensitive `Headers` everywhere):**
  - `SimpleRpcClient` (`gepheum/skir-client-async`, superseding deprecated `ServiceClient`) — lightweight HTTP/1.1 `POST` unary client compatible with both HTTP/1.1 services (`Service`) and HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`gepheum/skir-rpc`) — full-duplex multiplexed HTTP/2 client for `RpcServer`, supporting all 4 RPC modes, connection pooling, `dns:///` load balancing, `wait_for_ready`, `PING` keepalives, opt-in unary `RetryPolicy`, `gzip` compression, and TLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer`):** Demultiplexes cleartext HTTP/2 (`h2c` prior knowledge via `"PRI "` peek) and HTTP/1.1 (or TLS `h2` / `http/1.1`) on a single port, with graceful `GOAWAY` draining and full backward compatibility with `SimpleRpcClient`, browser `WebStreamingRpcClient` (chunked `application/skir`), and Skir Studio.
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding framed messages via `from_bytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & error details:** All 16 canonical error codes (`RpcErrorCode`: `Cancelled`, `NotFound`, `InvalidArgument`, `Unauthenticated`, ...), initial & trailing `Headers`, and a plain UTF-8 string `detail` field (`err.with_detail(...)` / `err.detail()`).
- **Compression:** Built-in `gzip` with streaming decompression-bomb protection (`max_receive_message_bytes`), plus pluggable custom `CompressionCodec`s.
- **Built-in operational services:** Health checking (`check_health`, streaming `watch_health`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

Add `gepheum/skir-rpc` and `gepheum/skir-client` to your MoonBit project:

```bash
moon add gepheum/skir-rpc
moon add gepheum/skir-client
```

Or add to your `moon.mod`:

```moonbit
import {
  "moonbitlang/async@0.22.10",
  "gepheum/skir-client@0.1.11",
  "gepheum/skir-rpc@0.1.3",
}
```

Targets MoonBit's **native** backend (`moon check --target native`, `moon test --target native`).

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`gepheum/skir-client-async`) | `StreamingRpcClient` (`gepheum/skir-rpc`) |
|---|---|---|
| Underlying transport | HTTP/1.1 `POST` (`moonbitlang/async/http`) | Multiplexed HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `RoundRobin`, `PickFirst`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Built-in compression | Standard HTTP | `gzip` + pluggable `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```moonbit
struct AuthContext {
  user_id : String
}

let server = @skir_rpc.RpcServer::new(
  base_path="/myapi",
  response_compression="gzip",
  auth_extractor=headers => {
    match headers.get_first("authorization") {
      Some(tok) if tok.has_prefix("Bearer ") => { user_id: tok[7:].to_owned() }
      _ =>
        raise @client.RpcError::new(
          @client.RpcErrorCode::Unauthenticated,
          "Missing bearer token",
        )
    }
  },
)

// 1. Unary RPC (Request -> Response)
server.add_method(get_user_method, (req, ctx) => {
  ctx.response_headers.set("x-served-by", "mbt-1")
  ctx.response_trailers.set("x-caller", ctx.auth.user_id)
  find_user(req.user_id)
})

// 2. Response-Streaming RPC (Request -> Stream<Response>)
server.add_response_streaming_method(
  watch_users_method,
  @skir_rpc.using_stream_writer((req, writer, ctx) => {
    ctx.flush_response_headers()
    while !ctx.is_cancelled() {
      writer.write(next_user_event(req))
    }
  }),
)

// 3. Request-Streaming RPC (Stream<Request> -> Response)
server.add_request_streaming_method(upload_logs_method, (reader, _ctx) => {
  let mut count = 0
  while reader.next() is Some(entry) {
    save_log(entry)
    count = count + 1
  }
  UploadSummary::new(accepted_count=count)
})

// 4. Bidirectional-Streaming RPC (Stream<Request> -> Stream<Response>)
server.add_bidi_streaming_method(chat_method, (reader, writer, _ctx) => {
  while reader.next() is Some(msg) {
    writer.write(ChatReply::new(text="Echo: " + msg.text))
  }
})

@async.with_task_group(group => {
  let addr = server.listen(group, host="127.0.0.1", port=8787)
  println("Listening on " + addr.url)
  // Interactive Skir Studio UI is served at http://127.0.0.1:8787/myapi?studio
})
```

> **Push-writer helper:** `using_stream_writer` wraps `(req, writer, ctx) => ...` handlers for idiomatic push-based streaming parity with TypeScript, Kotlin, and Python.

---

### 2. Call methods (`StreamingRpcClient`)

```moonbit
let client = @skir_rpc.StreamingRpcClient::new(
  "http://127.0.0.1:8787/myapi",
  default_headers=@client.Headers::of([("authorization", "Bearer my-token")]),
  request_compression="gzip",
  default_timeout_ms=5000,
  wait_for_ready=true,
  keepalive_interval_ms=30000,
  retry_policy=@skir_rpc.RetryPolicy::new(
    max_attempts=3,
    initial_backoff_ms=100,
    retryable_status_codes=[@client.RpcErrorCode::Unavailable],
  ),
)

@async.with_task_group(group => {
  // 1. Unary call
  let user = client.invoke_remote(
    group,
    get_user_method,
    GetUserRequest::new(user_id=42L),
    options=@skir_rpc.CallOptions::new(
      on_headers=h => println("Served by: " + h.get("x-served-by").to_string()),
      on_trailers=t => println("Caller: " + t.get("x-caller").to_string()),
    ),
  )

  // 2. Response-streaming call
  let stream = client.invoke_response_stream(
    group,
    watch_users_method,
    watch_req,
    options=@skir_rpc.CallOptions::new(timeout_ms=60000),
  )
  while stream.next() is Some(event) {
    if should_stop(event) {
      stream.cancel() // Sends HTTP/2 RST_STREAM -> cancels ctx on server
      break
    }
  }

  // 3. Request-streaming call (array or imperative push via open_client_stream)
  let summary = client.invoke_request_stream(group, upload_logs_method, [log1, log2])

  let writable = client.open_client_stream(group, upload_logs_method)
  writable.write(log1)
  writable.write(log2)
  writable.end()
  let summary2 = writable.response()

  // 4. Full-duplex bidirectional streaming
  let duplex = client.open_bidi_stream(group, chat_method)
  duplex.write(ChatMessage::new(text="hello"))
  while duplex.next() is Some(reply) {
    println(reply.text)
    duplex.end()
  }

  client.close()
})
```

---

## Errors & error details

Raise `@client.RpcError` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` variants, optional trailing `Headers`, and an optional plain UTF-8 string `detail` (for example a JSON-serialized Skir struct):

```moonbit
// Server side:
raise @client.RpcError::new(
  @client.RpcErrorCode::ResourceExhausted,
  "API quota exceeded",
  headers=@client.Headers::of([("x-retry-after-ms", "1000")]),
).with_detail(
  QuotaFailure::serializer().to_dense_json_code(
    QuotaFailure::new(limit=100, subject="user:42"),
  ),
)

// Client side:
let _ = client.invoke_remote(group, get_user_method, req) catch {
  @client.RpcError(..) as err => {
    if err.code() == @client.RpcErrorCode::ResourceExhausted {
      if err.detail() != "" {
        match QuotaFailure::serializer().from_json_code(err.detail()) {
          Ok(quota) => println(quota.subject)
          Err(_) => ()
        }
      }
      let retry_after = err.headers().get("x-retry-after-ms")
      println(err.message() + " " + retry_after.to_string())
    }
  }
}
```

---

## Request headers & trailing headers

All clients and `RpcServer` use the case-insensitive multi-value `@client.Headers` container (`set`, `append`, `delete`, `get`, `get_first`, `get_all`, `has`, `entries`, `overridden_with`, `merged_with`):

```moonbit
let headers = @client.Headers::of([("x-request-id", "req-123")])
headers.append("x-tag", "blue")
headers.append("x-tag", "green")
```

---

## Deadlines & cascading cancellation

Pass `timeout_ms` or `deadline_ms` in `CallOptions`, or cascade deadlines and cancellation from an inbound `ServerCallContext` to downstream `StreamingRpcClient` calls via `parent_context`:

```moonbit
server.add_method(frontend_method, (req, ctx) => {
  downstream_client.invoke_remote(
    group,
    backend_method,
    req,
    options=@skir_rpc.CallOptions::new(
      parent_context=@skir_rpc.ParentContext::from_server_context(ctx),
    ),
  )
})
```

---

## Load balancing & dynamic DNS

`StreamingRpcClient` supports static multi-endpoint arrays (`StreamingRpcClient::from_targets`) and dynamic DNS targets (`dns:///host:port/path` for cleartext `h2c`, `dns+https:///host:port/path` for TLS `h2`) with `RoundRobin` (default) or `PickFirst` policies and an optional custom `dns_resolver`:

```moonbit
let client = @skir_rpc.StreamingRpcClient::new(
  "dns:///users.internal:8787/myapi",
  load_balancing_policy=@skir_rpc.LoadBalancingPolicy::RoundRobin,
  dns_refresh_interval_ms=30000,
)
```

---

## TLS

Configure `TlsServerOptions` on `RpcServer` and `TlsClientOptions` on `StreamingRpcClient`:

```moonbit
let server = @skir_rpc.RpcServer::new_unauthenticated(
  tls=@skir_rpc.TlsServerOptions::new(
    certificate_file="server.crt",
    private_key_file="server.key",
  ),
)

let client = @skir_rpc.StreamingRpcClient::new(
  "https://127.0.0.1:8443/myapi",
  tls=@skir_rpc.TlsClientOptions::new(
    trust=@tls.TrustedRoot::CustomPemFile("ca.crt"),
  ),
)
```

---

## Interceptors

Attach `ServerInterceptor[Auth]` on `RpcServer` and `ClientInterceptor` on `StreamingRpcClient` for cross-cutting logging, auth, metrics, or header injection:

```moonbit
let server_logger : @skir_rpc.ServerInterceptor[Unit] = {
  intercept: (call, next) => {
    println("Handling " + call.method_meta.name)
    next()
  },
}

let client_tagger : @skir_rpc.ClientInterceptor = {
  intercept: (call, next) => {
    next(call.with_header("x-client-version", "1.0"))
  },
}
```

---

## Built-in health checking & server reflection

When `enable_health_service = true` (default):

- `client.check_health(group, service_name="")` invokes `skir.health.Check` (`number = -1`).
- `client.watch_health(group, service_name="")` streams deduplicated `ServingStatus` updates via `skir.health.Watch` (`number = -2`).
- `GET {base_path}/healthz?service=<name>` returns HTTP `200 SERVING`, `503 NOT_SERVING`, or `404 SERVICE_UNKNOWN`.
- `GET {base_path}?list` returns full JSON reflection metadata (excluding `-1` / `-2`).
- `GET {base_path}?studio` serves the interactive Skir Studio UI.
- Update health dynamically with `server.set_health_status("payments", ServingStatus::NotServing)`.

---

## Custom compression codecs

Register custom codecs on both `RpcServer` and `StreamingRpcClient` via `codecs=[...]`:

```moonbit
let my_codec : @skir_rpc.CompressionCodec = {
  name: "my-codec",
  compress: data => my_compress(data),
  decompress: (data, max_bytes) => my_decompress(data, max_bytes),
}
```

---

## See also

- [Skir for MoonBit guide](https://skir.build/docs/moonbit)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full MoonBit example repository](https://github.com/gepheum/skir-moonbit-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`gepheum/skir-client` on mooncakes.io](https://mooncakes.io/docs/gepheum/skir-client)
- [`gepheum/skir-client-async` on mooncakes.io](https://mooncakes.io/docs/gepheum/skir-client-async)
