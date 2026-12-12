# SkirRPC for Gleam (`skir_gleam_rpc`)

Batteries-included HTTP/2 server and streaming client for [**Skir**](https://skir.build) on the Erlang/BEAM runtime — an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Gleam, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Dart, Elixir, and 10 more), with **zero third-party networking dependencies**.

Define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between Gleam services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl`, and backend services in any supported language — complete with an interactive RPC Studio UI built right into every server.

> New to Skir? See the [Gleam guide](https://skir.build/docs/gleam), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invoke_remote` + immutable `Headers` everywhere):**
  - `SimpleRpcClient` (`skir_client/simple_rpc_client`) — zero-dependency HTTP/1.1 unary client (`POST`) built on Erlang's `:httpc`, compatible with **both** HTTP/1.1 services (`Service`) and HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`skir_rpc/client`) — multiplexed HTTP/2 (`h2` TLS & cleartext `h2c`) client for `RpcServer`, supporting all 4 RPC modes, connection pooling, `dns:///` load balancing, `wait_for_ready`, `PING` keepalives, opt-in unary retries, `gzip`/`deflate` compression, and TLS/mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer`):** Pure Erlang/BEAM HTTP/2 (RFC 9113) + HPACK (RFC 7541) + HTTP/1.1 on a single port (TLS/mTLS ALPN `h2` + `http/1.1`, or cleartext `h2c` prior-knowledge `"PRI "` peek + `http/1.1`) with graceful `GOAWAY` draining and unconditional wire compatibility with `SimpleRpcClient`, browser `WebStreamingRpcClient`, `?list`, `?studio`, `GET /healthz`, and CORS `OPTIONS`.
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding framed messages via `from_bytes_with_options()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & error details:** All 16 canonical `RpcErrorCode` variants (`Cancelled`..`Unauthenticated`), initial & trailing `Headers`, and a plain UTF-8 string `detail` field (`rpc_error.with_detail` / `err.detail`).
- **Compression:** Built-in `gzip` and `deflate` backed by Erlang `:zlib` with streaming decompression-bomb protection (`max_receive_message_bytes`), plus pluggable custom codecs.
- **Built-in operational services:** Health checking (`check_health`, streaming `watch_health`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```sh
gleam add skir_gleam_rpc skir_client
```

Or add `skir_gleam_rpc` and `skir_client` to your `gleam.toml`:

```toml
[dependencies]
skir_client = ">= 1.0.14 and < 2.0.0"
skir_gleam_rpc = ">= 1.0.3 and < 2.0.0"
```

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`skir_client`) | `StreamingRpcClient` (`skir_gleam_rpc`) |
|---|---|---|
| Underlying transport | Erlang `:httpc` (HTTP/1.1 `POST`) | Multiplexed HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response-Streaming, Request-Streaming, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `RoundRobin`, `PickFirst`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, custom `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```gleam
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import skir_client/headers
import skir_client/rpc_error
import skir_rpc
import skir_rpc/server
import skir_rpc/stream

pub type AuthContext {
  AuthContext(user_id: String)
}

pub fn start_server() {
  let opts =
    server.RpcServerOptions(
      ..server.default_options_with_auth(fn(req_headers) {
        case headers.get_first(req_headers, "authorization") {
          Ok("Bearer " <> token) -> Ok(AuthContext(user_id: token))
          _ ->
            Error(rpc_error.new(
              rpc_error.Unauthenticated,
              "Missing bearer token",
            ))
        }
      }),
      base_path: "/myapi",
      response_compression: "gzip",
    )

  let srv =
    server.new_with_options(opts)
    // 1. Unary RPC (req -> Result(res, RpcError))
    |> server.add_method(get_user_method(), fn(req, ctx) {
      server.set_response_header(ctx, "x-served-by", "beam-1")
      server.set_response_trailer(ctx, "x-caller", server.auth(ctx).user_id)
      find_user(req)
    })
    // 2. Response-Streaming RPC (req, StreamWriter(res), ctx -> Result(Nil, RpcError))
    |> server.add_response_streaming_method(
      watch_users_method(),
      skir_rpc.using_stream_writer(fn(req, writer, ctx) {
        server.flush_response_headers(ctx)
        stream_user_events(req, writer, ctx)
      }),
    )
    // 3. Request-Streaming RPC (StreamReader(req), ctx -> Result(res, RpcError))
    |> server.add_request_streaming_method(upload_logs_method(), fn(reader, _ctx) {
      use entries <- result.try(stream.to_list(reader))
      Ok(list.length(entries))
    })
    // 4. Bidirectional-Streaming RPC
    |> server.add_bidi_streaming_method(chat_method(), fn(reader, writer, _ctx) {
      echo_loop(reader, writer)
    })

  // Defaults to host: "127.0.0.1", port: 0 (or use server.listen_on(srv, "0.0.0.0", 8787))
  let assert Ok(running) = server.listen_on(srv, "127.0.0.1", 8787)
  // Interactive Skir Studio UI is served at http://127.0.0.1:8787/myapi?studio
  // Graceful shutdown: server.shutdown(running, 10_000)
  running
}
```

> **Push-writer note:** `skir_rpc.using_stream_writer` (re-exported from `server.using_stream_writer`) provides ergonomic push-writer streaming handlers (`stream.write(writer, msg)`) with parity across SkirRPC languages.

---

### 2. Call methods with `StreamingRpcClient`

```gleam
import gleam/option.{Some}
import skir_client/headers
import skir_rpc/client
import skir_rpc/stream

pub fn call_examples() {
  let opts =
    client.StreamingRpcClientOptions(
      ..client.default_options(),
      default_headers: headers.of([#("authorization", "Bearer token-123")]),
      request_compression: "gzip",
      default_timeout_ms: Some(5000),
      wait_for_ready: True,
      keepalive_interval_ms: Some(30_000),
      retry_policy: Some(client.default_retry_policy()),
    )

  let assert Ok(c) = client.new_with_options("http://127.0.0.1:8787/myapi", opts)

  // 1. Unary RPC (with optional on_headers / on_trailers callbacks)
  let call_opts =
    client.CallOptions(
      ..client.default_call_options(),
      on_headers: Some(fn(h) { let _ = headers.get_first(h, "x-served-by") Nil }),
      on_trailers: Some(fn(t) { let _ = headers.get_first(t, "x-caller") Nil }),
    )
  let assert Ok(user) =
    client.invoke_remote_with_options(c, get_user_method(), req, call_opts)

  // 2. Response-Streaming RPC
  let assert Ok(s_call) = client.invoke_response_stream(c, watch_users_method(), req)
  let assert Ok(events) = stream.collect_responses(s_call)
  // Or read incrementally with stream.next_response(s_call) and cancel early via
  // stream.cancel_server_stream(s_call) (sends HTTP/2 RST_STREAM(CANCEL)).

  // 3. Request-Streaming RPC (list helper or imperative ClientWritableCall)
  let assert Ok(count) = client.invoke_request_stream(c, upload_logs_method(), logs)

  let assert Ok(w_call) = client.open_client_stream(c, upload_logs_method())
  let assert Ok(Nil) = stream.write_request(w_call, log1)
  let assert Ok(Nil) = stream.end_requests(w_call)
  let assert Ok(count2) = stream.await_response(w_call)

  // 4. Bidirectional-Streaming RPC (full-duplex BidiDuplexCall)
  let assert Ok(b_call) = client.open_bidi_stream(c, chat_method())
  let assert Ok(Nil) = stream.bidi_write(b_call, msg1)
  let assert Ok(Some(reply1)) = stream.bidi_next(b_call)
  let assert Ok(Nil) = stream.bidi_end(b_call)

  client.close(c)
}
```

---

## Errors & error details

Both `Service` (`skir_client`) and `RpcServer` (`skir_gleam_rpc`) use the canonical `RpcError` and 16-variant `RpcErrorCode` (`Cancelled`, `Unknown`, `InvalidArgument`, `DeadlineExceeded`, `NotFound`, `AlreadyExists`, `PermissionDenied`, `ResourceExhausted`, `FailedPrecondition`, `Aborted`, `OutOfRange`, `Unimplemented`, `Internal`, `Unavailable`, `DataLoss`, `Unauthenticated`).

Attach an optional UTF-8 string `detail` (for example a JSON-serialized Skir struct) on the server and read `err.detail` on the client:

```gleam
// Server handler:
Error(
  rpc_error.new(rpc_error.ResourceExhausted, "Rate limit exceeded")
  |> rpc_error.with_detail(
    serializer.to_dense_json_code(quota_failure_serializer(), failure),
  ),
)

// Client caller:
case client.invoke_remote(c, my_method(), req) {
  Error(err) ->
    case err.detail {
      "" -> handle_generic_error(err)
      raw -> handle_error_detail(err, raw)
    }
  Ok(res) -> handle_success(res)
}
```

---

## Request headers & trailing headers

- `Headers` (`skir_client/headers`) is an immutable, case-insensitive, multi-value container (`empty`, `of`, `from_list`, `set`, `append`, `delete`, `get`, `get_first`, `get_all`, `has`, `is_empty`, `entries`, `to_multi_map`, `overridden_with`, `merged_with`).
- Clients configure static defaults via `default_headers` and override per call via `CallOptions.headers` (or dynamically via a `ClientInterceptor`).
- Server handlers read incoming headers via `server.request_headers(ctx)`, set initial response headers via `server.set_response_header(ctx, k, v)`, and attach trailing headers (delivered in the terminal `0x02` End-Of-Stream envelope) via `server.set_response_trailer(ctx, k, v)`.

---

## Deadlines & cascading cancellation

- Configure a default timeout via `StreamingRpcClientOptions.default_timeout_ms` or per call via `CallOptions.timeout_ms` / `CallOptions.deadline_ms`.
- On the server, `server.deadline_epoch_ms(ctx)` exposes the deadline parsed from `skir-timeout`, and `server.is_cancelled(ctx)` / `server.on_cancel(ctx, cb)` observe both deadline expiry and client `RST_STREAM(CANCEL)` immediately.
- When a server handler calls a downstream service, pass `parent_context: Some(server.as_parent_context(ctx))` in `CallOptions` to automatically cascade `min(call_deadline, parent_deadline)` and propagate cancellation downstream.

---

## Load balancing & dynamic DNS

- Pass a static list of URLs to `client.new_multi(urls, opts)`, or pass a dynamic DNS target (`"dns:///my-service.internal:8787/myapi"` for cleartext `h2c`, `"dns+https:///..."` or `"dnss:///..."` for TLS `h2`).
- Choose `client.RoundRobin` (default) or `client.PickFirst` via `load_balancing_policy`.
- DNS targets re-resolve periodically in the background (`dns_refresh_interval_ms`, default `30_000`), and support custom `dns_resolver` callbacks for testing or service meshes.

---

## TLS & mutual TLS (mTLS)

- Configure `TlsServerOptions(cert_pem, key_pem, ca_pem, require_client_cert)` on `RpcServerOptions.tls` to serve ALPN `["h2", "http/1.1"]` over TLS/mTLS on a single port. Verified peer certificate DER bytes are exposed via `server.peer_cert_der(ctx)`.
- Configure `TlsClientOptions(ca_pem, cert_pem, key_pem, server_name, reject_unauthorized)` on `StreamingRpcClientOptions.tls`.

---

## Interceptors

- **Server (`ServerInterceptor`):** Wraps every RPC invocation with `ServerInterceptCall(method, context)` and `next()`.
- **Client (`ClientInterceptor`):** Wraps every outgoing RPC with `ClientInterceptCall(method, headers, deadline_epoch_ms)` and `next(modified_call)` (use `client.intercept_with_header` / `client.intercept_with_headers` to attach auth tokens or tracing headers).

---

## Built-in health checking & server reflection

When `enable_health_service: True` (the default):
- `skir.health.Check` (`number = -1`) & `skir.health.Watch` (`number = -2`) are automatically registered; call them with `client.check_health(c, service)` and `client.watch_health(c, service)` returning `ServingStatus` (`Serving`, `NotServing`, `Unknown`, `ServiceUnknown`).
- Update health dynamically with `server.set_health_status` (before `listen`) or `server.set_running_health_status` (live).
- `GET {base_path}/healthz?service=<name>` returns HTTP `200 "SERVING"`, `503 "NOT_SERVING"`, or `404`.
- `GET {base_path}?list` returns JSON method/type metadata, and `GET {base_path}?studio` serves interactive Skir Studio.

---

## Custom compression codecs

Pass custom `CompressionCodec(name, compress, decompress)` implementations via `codecs` on both `RpcServerOptions` and `StreamingRpcClientOptions`. `decompress` receives `max_receive_message_bytes` so custom codecs can enforce decompression-bomb limits.

---

## See also

- [Skir for Gleam guide](https://skir.build/docs/gleam)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Gleam example repository](https://github.com/gepheum/skir-gleam-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir_client` on Hex.pm](https://hex.pm/packages/skir_client)
