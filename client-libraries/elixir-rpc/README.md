# SkirRPC for Elixir (`skir_elixir_rpc`)

Batteries-included HTTP/2 server and streaming client for [**Skir**](https://skir.build) — an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Elixir, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Dart, Gleam, and 10 more), with **zero third-party runtime dependencies** (pure-Elixir RFC 7541 HPACK and RFC 9113 HTTP/2 directly over Erlang/OTP `:gen_tcp`, `:ssl`, and `:zlib`).

Define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between Elixir/OTP services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl`, and backend services in any supported language — complete with an interactive RPC Studio UI built right into every server.

> New to Skir? See the [Elixir guide](https://skir.build/docs/elixir), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invoke_remote` + immutable `Skir.Headers` everywhere):**
  - `Skir.SimpleRpcClient` (`skir_elixir`) — zero-dependency HTTP/1.1 `POST` unary client built on Erlang/OTP `:httpc`, compatible with both embedded HTTP/1.1 services (`Skir.Service`) and standalone HTTP/2 services (`SkirRpc.RpcServer`).
  - `SkirRpc.StreamingRpcClient` (`skir_elixir_rpc`) — multiplexed HTTP/2 (`h2` TLS/mTLS & cleartext `h2c`) client for `SkirRpc.RpcServer`, supporting all 4 RPC modes, connection pooling, `dns:///` load balancing, `wait_for_ready`, `PING` keepalives, unary retries, `gzip`/`deflate` compression, and mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`SkirRpc.RpcServer`):** Demultiplexes TLS/mTLS ALPN `["h2", "http/1.1"]` or cleartext `h2c` prior knowledge (`"PRI "` peek) + HTTP/1.1 on a single port, with graceful `GOAWAY` draining, HTTP/1.1 chunked `application/skir` for browser `WebStreamingRpcClient`, and full compatibility with HTTP/1.1 clients (`SimpleRpcClient`, `ServiceClient`, `?list`, `?studio`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding via `Skir.decode/3` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error details:** All 16 canonical error codes (`Skir.RpcErrorCode`: `:cancelled`, `:not_found`, `:invalid_argument`, `:unauthenticated`, …), initial & trailing `Skir.Headers`, and an optional UTF-8 `detail` string (`err.detail` / `:detail` / `Skir.RpcError.with_detail/2`).
- **Compression:** Built-in `gzip` and `deflate` with streaming decompression-bomb protection (`max_receive_message_bytes`), plus pluggable custom codecs (`SkirRpc.CompressionCodec`).
- **Built-in operational services:** Health checking (`check_health`, streaming `watch_health`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

Add `skir_elixir_rpc` (and `skir_elixir`) to your `mix.exs`:

```elixir
def deps do
  [
    {:skir_elixir, "~> 1.0.7"},
    {:skir_elixir_rpc, "~> 1.0.2"}
  ]
end
```

Requires **Elixir >= 1.18** and **Erlang/OTP >= 27**.

### Choosing an RPC client

| Capability | `Skir.SimpleRpcClient` (`skir_elixir`) | `SkirRpc.StreamingRpcClient` (`skir_elixir_rpc`) |
|---|---|---|
| Underlying transport | Erlang/OTP `:httpc` (HTTP/1.1 `POST`) | Pure-Elixir HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`Skir.Method`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Skir.Service`) & HTTP/2 (`RpcServer`) | HTTP/2 (`SkirRpc.RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `:round_robin`, `:pick_first`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, plus custom `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```elixir
alias Skir.RpcError
alias SkirRpc.{RpcServer, ServerCallContext, StreamWriter}

server =
  RpcServer.new(
    base_path: "/myapi",
    response_compression: "gzip",
    auth_extractor: fn headers ->
      case Skir.Headers.get_first(headers, "authorization") do
        "Bearer " <> token -> {:ok, %{user_id: token}}
        _ -> {:error, RpcError.new(:unauthenticated, "Missing bearer token")}
      end
    end
  )
  # 1. Unary RPC (Request -> Response)
  |> RpcServer.add_method(get_user_method, fn req, ctx ->
    ServerCallContext.set_response_header(ctx, "x-served-by", "node-1")
    ServerCallContext.set_response_trailer(ctx, "x-caller", ctx.auth.user_id)
    {:ok, find_user(req.user_id)}
  end)
  # 2. Response-Streaming RPC (Request -> Enumerable)
  |> RpcServer.add_method(watch_users_method, fn req, ctx ->
    ServerCallContext.flush_response_headers(ctx)
    Stream.take_while(event_stream(req), fn _ -> not ServerCallContext.cancelled?(ctx) end)
  end)
  # 3. Request-Streaming RPC (Enumerable -> Response)
  |> RpcServer.add_method(upload_logs_method, fn req_stream, _ctx ->
    count = Enum.count(req_stream)
    {:ok, count}
  end)
  # 4. Bidirectional-Streaming RPC (Enumerable -> Enumerable)
  |> RpcServer.add_method(chat_method, fn req_stream, _ctx ->
    Stream.map(req_stream, fn msg -> "Echo: #{msg}" end)
  end)

{:ok, server, address} = RpcServer.listen(server, port: 8787)
IO.puts("Listening on #{address.url}")
# Interactive Skir Studio UI is served at http://127.0.0.1:8787/myapi?studio

# Graceful shutdown with HTTP/2 GOAWAY draining
:ok = RpcServer.shutdown(server, grace_period_ms: 10_000)
```

> **Push-writer alternative:** Prefer imperative `StreamWriter.write(writer, msg)` over returning an `Enumerable` (e.g. when pushing from OTP messages or callbacks)? Wrap your handler with `RpcServer.using_stream_writer/1`:
>
> ```elixir
> RpcServer.add_method(
>   server,
>   watch_users_method,
>   RpcServer.using_stream_writer(fn req, writer, ctx ->
>     ServerCallContext.flush_response_headers(ctx)
>     StreamWriter.write(writer, first_event(req))
>     StreamWriter.write(writer, second_event(req))
>   end)
> )
> ```

### 2. Call with `StreamingRpcClient`

```elixir
alias SkirRpc.{BidiDuplexCall, ClientWritableCall, StreamingRpcClient}

client =
  StreamingRpcClient.new!("http://127.0.0.1:8787/myapi",
    default_headers: %{"authorization" => "Bearer secret-token"},
    request_compression: "gzip"
  )

# 1. Unary
{:ok, user} = StreamingRpcClient.invoke_remote(client, get_user_method, req)

# 2. Response-streaming (Enum.take automatically sends RST_STREAM(CANCEL) on early exit)
{:ok, stream} = StreamingRpcClient.invoke_remote(client, watch_users_method, req)
first_three = Enum.take(stream, 3)

# 3. Request-streaming (enumerable or imperative open_stream)
{:ok, count} = StreamingRpcClient.invoke_remote(client, upload_logs_method, ["a", "b", "c"])

{:ok, writable} = StreamingRpcClient.open_stream(client, upload_logs_method)
:ok = ClientWritableCall.write(writable, "log-1")
:ok = ClientWritableCall.write(writable, "log-2")
:ok = ClientWritableCall.end_stream(writable)
{:ok, count} = ClientWritableCall.response(writable)

# 4. Bidirectional-streaming (full-duplex)
{:ok, duplex} = StreamingRpcClient.open_stream(client, chat_method)
:ok = BidiDuplexCall.write(duplex, "hello")
{:ok, "Echo: hello"} = BidiDuplexCall.recv(duplex)
:ok = BidiDuplexCall.end_stream(duplex)
:eof = BidiDuplexCall.recv(duplex)

:ok = StreamingRpcClient.close(client)
```

---

## Errors & structured error details

Both `Skir.Service` and `SkirRpc.RpcServer` share `Skir.RpcError` and the 16 canonical `Skir.RpcErrorCode` atoms (`:cancelled`, `:unknown`, `:invalid_argument`, `:deadline_exceeded`, `:not_found`, `:already_exists`, `:permission_denied`, `:resource_exhausted`, `:failed_precondition`, `:aborted`, `:out_of_range`, `:unimplemented`, `:internal`, `:unavailable`, `:data_loss`, `:unauthenticated`).

Attach an optional UTF-8 `detail` string (for example, a JSON-encoded Skir struct) on the server:

```elixir
err =
  Skir.RpcError.new(:resource_exhausted, "Rate limit exceeded")
  |> Skir.RpcError.with_detail(Skir.encode_json!(QuotaFailure.type(), %QuotaFailure{limit: 100}))

{:error, err}
```

And read or decode it on the client (including across languages such as TypeScript, Swift, Ruby, PHP, Python, Go, or Rust):

```elixir
case StreamingRpcClient.invoke_remote(client, method, req) do
  {:ok, res} ->
    res

  {:error, %Skir.RpcError{code: :resource_exhausted, detail: detail}} ->
    {:ok, quota} = if detail != "", do: Skir.decode_json(QuotaFailure.type(), detail), else: {:ok, nil}
    {:rate_limited, quota}
end
```

---

## Request headers & trailing headers

`Skir.Headers` is an immutable, case-insensitive, multi-value headers struct:

```elixir
{:ok, res} =
  StreamingRpcClient.invoke_remote(client, method, req,
    headers: %{"x-trace-id" => "abc-123"},
    on_headers: fn hdrs -> IO.inspect(Skir.Headers.get_first(hdrs, "x-served-by")) end,
    on_trailers: fn trailers -> IO.inspect(Skir.Headers.get_all(trailers, "x-tag")) end
  )
```

---

## Deadlines & cascading cancellation

Pass `:timeout_ms` or `:deadline_ms` on any call. Inside an upstream `RpcServer` handler, pass `parent_context: ctx` to downstream `StreamingRpcClient` calls to automatically propagate the tighter remaining deadline **and** cancel downstream RPCs via HTTP/2 `RST_STREAM(CANCEL)` if the upstream client disconnects or times out:

```elixir
StreamingRpcClient.invoke_remote(downstream_client, downstream_method, req,
  parent_context: ctx,
  timeout_ms: 2_000
)
```

---

## Load balancing, dynamic DNS, retries & keepalives

```elixir
client =
  StreamingRpcClient.new!("dns:///my-service.internal:8787/api",
    load_balancing_policy: :round_robin,
    dns_refresh_interval_ms: 30_000,
    max_sessions_per_endpoint: 4,
    wait_for_ready: true,
    keepalive_interval_ms: 30_000,
    keepalive_timeout_ms: 5_000,
    retry_policy: %SkirRpc.RetryPolicy{
      max_attempts: 3,
      initial_backoff_ms: 100,
      max_backoff_ms: 5_000,
      jitter: 0.2,
      retryable_codes: [:unavailable]
    }
  )

# Optional connection pre-warming
:ok = StreamingRpcClient.connect(client)
```

---

## TLS & mutual TLS (mTLS)

```elixir
# Server with ALPN ["h2", "http/1.1"] and mTLS client cert verification
server =
  RpcServer.new(
    tls: [
      certfile: "/path/to/server.crt",
      keyfile: "/path/to/server.key",
      cacertfile: "/path/to/ca.crt",
      require_client_cert: true
    ]
  )

# Client with CA verification and client certificate
client =
  StreamingRpcClient.new!("https://127.0.0.1:8443",
    tls: [
      cacertfile: "/path/to/ca.crt",
      certfile: "/path/to/client.crt",
      keyfile: "/path/to/client.key"
    ]
  )
```

---

## Interceptors

Both server and client interceptors follow a clean middleware chain `fn call, next -> ... end`:

```elixir
# Server interceptor
server_interceptor = fn %SkirRpc.ServerInterceptCall{} = call, next ->
  SkirRpc.ServerCallContext.set_response_header(call.context, "x-intercepted", "true")
  next.(call)
end

# Client interceptor
client_interceptor = fn %SkirRpc.ClientInterceptCall{} = call, next ->
  call = SkirRpc.ClientInterceptCall.with_header(call, "x-client-version", "1.0")
  next.(call)
end
```

---

## Built-in health checking & server reflection

When `enable_health_service: true` (the default), `RpcServer` exposes:
- `GET {base_path}/healthz?service=<name>` (HTTP `200 "SERVING"`, `503 "NOT_SERVING"`, or `404`)
- Built-in `skir.health.Check` (method `-1`) via `StreamingRpcClient.check_health/3`
- Built-in `skir.health.Watch` (method `-2`) via `StreamingRpcClient.watch_health/3`
- `RpcServer.set_health_status(server, "my.Service", "NOT_SERVING")`
- `GET {base_path}?list` (JSON reflection including `requestStream` and `responseStream`)
- `GET {base_path}?studio` (interactive Skir Studio UI)

---

## Custom compression codecs

```elixir
custom_codec = %SkirRpc.CompressionCodec{
  name: "x-reverse",
  compress: fn bin -> {:ok, bin |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()} end,
  decompress: fn bin, _max -> {:ok, bin |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()} end
}

server = RpcServer.new(codecs: [custom_codec], response_compression: "x-reverse")
client = StreamingRpcClient.new!(url, codecs: [custom_codec], request_compression: "x-reverse")
```

---

## See also

- [Skir for Elixir guide](https://skir.build/docs/elixir)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Elixir example repository](https://github.com/gepheum/skir-elixir-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir_elixir` on Hex.pm](https://hex.pm/packages/skir_elixir)
