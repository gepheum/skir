[![Gem Version](https://img.shields.io/gem/v/skir-rpc)](https://rubygems.org/gems/skir-rpc)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# SkirRPC for Ruby (`skir-rpc`)

Batteries-included HTTP/2 server and multiplexed streaming client for Ruby — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Ruby, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, and 11 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic Ruby code with `# typed: strict` Sorbet annotations via `npx skir gen`, and talk between Ruby/Rails services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` requests, interactive RPC Studio (`?studio`), and backend services in any supported language.

> New to Skir? See the [Ruby guide](https://skir.build/docs/ruby), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invoke_remote` + `Skir::Headers` everywhere):**
  - `Skir::SimpleRpcClient` (`skir-client`, aliased by deprecated `Skir::ServiceClient`) — zero-extra-dependency HTTP/1.1 client (`POST`) compatible with both embedded HTTP/1.1 services (`Skir::Service`) and standalone HTTP/2 services (`SkirRpc::RpcServer`).
  - `SkirRpc::StreamingRpcClient` (`skir-rpc`) — full-duplex multiplexed HTTP/2 client for HTTP/2 services (`SkirRpc::RpcServer`), supporting all 4 RPC modes, connection pooling (`SETTINGS_MAX_CONCURRENT_STREAMS` scaling), `dns:///` load balancing, `wait_for_ready`, `PING` keepalives, unary `RetryPolicy`, `gzip`/`deflate`/custom compression, and TLS/mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`SkirRpc::RpcServer`):** Serves TLS/mTLS ALPN (`h2` + `http/1.1`) or cleartext (`h2c` prior-knowledge `"PRI "` peek + `http/1.1`) on a single TCP port with graceful `GOAWAY` connection draining, browser `WebStreamingRpcClient` compatibility over HTTP/1.1 chunked `application/skir`, and unconditional backward compatibility with `Skir::SimpleRpcClient` / `Skir::ServiceClient`.
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding via `from_bytes` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error details:** All 16 canonical error codes (`Skir::RpcErrorCode`: `"cancelled"`, `"not_found"`, `"invalid_argument"`, `"unauthenticated"`, …; also accepts Ruby symbols like `:not_found`), initial & trailing `Skir::Headers`, and an optional UTF-8 `detail` string (`err.detail` / `detail:` / `err.with_detail(...)`).
- **Compression:** Built-in `gzip` and `deflate` with streaming `Zlib::Inflate` decompression-bomb protection (`max_receive_message_bytes`), plus pluggable custom codecs (`SkirRpc::CompressionCodec` / `SkirRpc::CustomCompressionCodec`).
- **Built-in operational services:** Health checking (`check_health`, streaming `watch_health`, HTTP `GET /healthz`), `?list` schema reflection, and interactive Skir Studio (`?studio`).

---

## Installation

Add `skir-rpc` and `skir-client` to your `Gemfile`:

```ruby
gem "skir-client", "~> 0.1.18"
gem "skir-rpc", "~> 0.1.2"
```

Or install directly via RubyGems:

```bash
gem install skir-client skir-rpc
```

Requires **Ruby >= 3.1**.

### Choosing an RPC client

| Capability | `Skir::SimpleRpcClient` (`skir-client`) | `SkirRpc::StreamingRpcClient` (`skir-rpc`) |
|---|---|---|
| Underlying transport | `Net::HTTP` (HTTP/1.1 JSON) | Multiplexed HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Skir::Service`) & HTTP/2 (`SkirRpc::RpcServer`) | HTTP/2 (`SkirRpc::RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `round_robin`, `pick_first`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, pluggable `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```ruby
require "skir_rpc"
require_relative "skirout/service_skir"

AuthContext = Data.define(:user_id)

server = SkirRpc::RpcServer[AuthContext].new(
  base_path: "/myapi",
  response_compression: "gzip",
  auth_extractor: lambda do |headers|
    token = headers.get("authorization")
    unless token&.start_with?("Bearer ")
      raise Skir::RpcError.new(:unauthenticated, "Missing bearer token")
    end
    AuthContext.new(user_id: token.delete_prefix("Bearer "))
  end
)

# 1. Unary RPC (Request -> Response)
server.add_method(Skirout::ServiceSkir::GetUser) do |req, ctx|
  ctx.response_headers.set("x-served-by", "node-1")
  ctx.response_trailers.set("x-caller", ctx.auth.user_id)
  find_user(req.user_id)
end

# 2. Response-Streaming RPC (Request -> Enumerable<Response>)
server.add_method(Skirout::ServiceSkir::WatchUsers) do |req, ctx|
  Enumerator.new do |yielder|
    # Flush initial headers immediately before waiting for the first event
    ctx.flush_response_headers
    until ctx.cancelled?
      yielder << next_user_event(req, ctx.cancel_token)
    end
  end
end

# 3. Request-Streaming RPC (Enumerable<Request> -> Response)
server.add_method(Skirout::ServiceSkir::UploadLogs) do |requests, _ctx|
  count = 0
  requests.each do |entry|
    save_log(entry)
    count += 1
  end
  Skirout::ServiceSkir::UploadSummary.new(accepted_count: count)
end

# 4. Bidirectional-Streaming RPC (Enumerable<Request> -> Enumerable<Response>)
server.add_method(Skirout::ServiceSkir::Chat) do |requests, _ctx|
  Enumerator.new do |yielder|
    requests.each do |msg|
      yielder << Skirout::ServiceSkir::ChatReply.new(text: "Echo: #{msg.text}")
    end
  end
end

address = server.listen(port: 8787, host: "0.0.0.0")
puts "Listening on #{address.url}"
# Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio

trap("TERM") do
  Thread.new { server.shutdown(grace_period_secs: 10.0) }
end
```

> **Push-writer alternative:** Prefer imperative `writer.write(msg)` over `Enumerator.new` (for example when pushing messages from event-listener callbacks)? Pass `SkirRpc.using_stream_writer` to `add_method`:
> ```ruby
> server.add_method(
>   Skirout::ServiceSkir::WatchUsers,
>   SkirRpc.using_stream_writer(high_water_mark: 16) do |req, writer, ctx|
>     writer.write(event)
>   end
> )
> ```

---

### 2. Call methods with `StreamingRpcClient`

```ruby
require "skir_rpc"
require_relative "skirout/service_skir"

client = SkirRpc::StreamingRpcClient.new(
  "http://127.0.0.1:8787/myapi",
  headers: ->(_method) { { "authorization" => "Bearer #{fetch_access_token}" } },
  request_compression: "gzip",
  default_timeout_secs: 5.0,
  wait_for_ready: true,
  keepalive_interval_secs: 30.0,
  retry_policy: SkirRpc::RetryPolicy.new(
    max_attempts: 3,
    initial_backoff_secs: 0.05,
    retryable_status_codes: ["unavailable"]
  )
)

# 1. Unary call (optionally inspect response headers & trailers via callbacks)
user = client.invoke_remote(
  Skirout::ServiceSkir::GetUser,
  Skirout::ServiceSkir::GetUserRequest.new(user_id: "42"),
  on_headers: ->(headers) { puts "Request ID: #{headers['x-request-id']}" },
  on_trailers: ->(trailers) { puts "Server timing: #{trailers['server-timing']}" }
)

# 2. Response-streaming call (Enumerable — breaking early automatically sends HTTP/2 RST_STREAM!)
user_stream = client.invoke_remote(
  Skirout::ServiceSkir::WatchUsers,
  watch_req,
  timeout_secs: 60.0
)
user_stream.each do |event|
  puts "Event: #{event}"
  break if should_stop?(event) # Immediately sends RST_STREAM(CANCEL) -> sets ctx.cancelled? on server!
end

# 3. Request-streaming call (pass any Enumerable to invoke_remote, or push via open_stream)
summary = client.invoke_remote(Skirout::ServiceSkir::UploadLogs, [log1, log2, log3])

writable = client.open_stream(Skirout::ServiceSkir::UploadLogs)
writable.write(log1)
writable.write(log2)
writable.end_stream # Half-closes client requests (`end` is a reserved Ruby keyword; aliased as `close_send`, and called automatically by `writable.response`)
summary2 = writable.response

# 4. Full-duplex bidirectional streaming
duplex = client.open_stream(Skirout::ServiceSkir::Chat)
duplex.write(Skirout::ServiceSkir::ChatMessage.new(text: "hello"))
duplex.each do |reply|
  puts "Reply: #{reply.text}"
  duplex.end_stream
end

client.close
```

---

## Errors & structured error details

Raise `Skir::RpcError` inside handlers or interceptors with any of the 16 canonical `Skir::RpcErrorCode` strings (or Ruby symbols such as `:resource_exhausted`), optional trailing `Skir::Headers`, and an optional UTF-8 `detail` string (e.g., a JSON-serialized Skir payload):

```ruby
require "skir"
require_relative "skirout/errors_skir"

# Server side:
raise Skir::RpcError.new(
  :resource_exhausted,
  "API quota exceeded",
  headers: { "x-retry-after-ms" => "1000" },
  detail: Skirout::ErrorsSkir::QuotaFailure.serializer.to_json_code(
    Skirout::ErrorsSkir::QuotaFailure.new(limit: 100, subject: "user:42")
  )
)

# Client side:
begin
  client.invoke_remote(Skirout::ServiceSkir::GetUser, req)
rescue Skir::RpcError => err
  if err.code == "resource_exhausted"
    quota = err.detail.empty? ? nil : Skirout::ErrorsSkir::QuotaFailure.serializer.from_json_code(err.detail)
    retry_after = err.headers.get("x-retry-after-ms")
    warn "#{err.code}: #{err.message} (#{quota.inspect}, retry=#{retry_after})"
  end
end
```

*(Note: raising a legacy `Skir::ServiceError` from `skir-client` inside an `RpcServer` handler is also supported and automatically mapped to the matching `RpcErrorCode`.)*

---

## Request headers & trailing headers

All clients and `RpcServer` use immutable, case-insensitive, multi-value `Skir::Headers` (`HeadersInit` on input; `Skir::Headers` on `on_headers`, `on_trailers`, `call.headers`, `call.trailers`, and `ctx.request_headers`, plus `Skir::Headers::Builder` on `ctx.response_headers` and `ctx.response_trailers`):

```ruby
headers = Skir::Headers.builder("x-request-id" => "req-123")
  .append("x-tag", "blue")
  .append("x-tag", "green")
  .build

client.invoke_remote(Skirout::ServiceSkir::GetUser, req, headers: headers)
```

---

## Deadlines & cascading cancellation

Set `timeout_secs` or `deadline` (`Time` or Unix epoch seconds `Numeric`) on any call. When calling downstream services from inside a server handler, pass `parent_context: ctx` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.cancel_token`):

```ruby
server.add_method(Skirout::ServiceSkir::GetOrderDashboard) do |req, ctx|
  user_thread = Thread.new do
    user_client.invoke_remote(
      Skirout::ServiceSkir::GetUser,
      Skirout::ServiceSkir::GetUserRequest.new(user_id: req.user_id),
      parent_context: ctx
    )
  end
  orders_thread = Thread.new do
    order_client.invoke_remote(
      Skirout::ServiceSkir::ListOrders,
      Skirout::ServiceSkir::ListOrdersRequest.new(user_id: req.user_id),
      parent_context: ctx
    )
  end
  build_dashboard(user_thread.value, orders_thread.value)
end
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

- **Static multi-endpoint pool:**
  ```ruby
  client = SkirRpc::StreamingRpcClient.new(
    ["http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"],
    load_balancing_policy: "round_robin" # or "pick_first"
  )
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```ruby
  client = SkirRpc::StreamingRpcClient.new(
    "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
    load_balancing_policy: "round_robin",
    dns_refresh_interval_secs: 30.0, # Periodically diffs pod IPs without dropping healthy sessions
    max_sessions_per_endpoint: 4,    # Scales HTTP/2 sessions per pod when MAX_CONCURRENT_STREAMS fills
    wait_for_ready: true             # Waits with backoff during pod rollouts up to call deadline
  )
  ```

---

## TLS & mutual TLS (mTLS)

```ruby
require "skir_rpc"

server = SkirRpc::RpcServer[NilClass].new(
  tls: SkirRpc::TlsServerOptions.new(
    key: File.read("server-key.pem"),
    cert: File.read("server-cert.pem"),
    ca: File.read("client-ca.pem"),
    require_client_cert: true # Inspect verified cert via `ctx.tls_peer_certificate`
  )
)

client = SkirRpc::StreamingRpcClient.new(
  "https://rpc.example.com:8443",
  tls: SkirRpc::TlsClientOptions.new(
    ca: File.read("server-ca.pem"),
    key: File.read("client-key.pem"),
    cert: File.read("client-cert.pem")
  )
)
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` use a unified streaming signature wrapping unary and streaming RPCs alike:

```ruby
require "securerandom"

# Server logging & timing interceptor
server.use do |call, next_fn|
  Enumerator.new do |yielder|
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    begin
      next_fn.call(call.requests).each { |msg| yielder << msg }
    ensure
      ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0).round(1)
      puts "#{call.context.method.name} took #{ms}ms"
    end
  end
end

# Client header-injection interceptor
client.use do |call, requests, next_fn|
  next_fn.call(call.with_header("x-correlation-id", SecureRandom.uuid), requests)
end
```

---

## Built-in health checking & server reflection

Built in on every `RpcServer` (health checking configurable via `enable_health_service:`):

```ruby
# Update overall ("") or per-service health on the server:
server.set_health_status("orders", "SERVING") # "SERVING" | "NOT_SERVING" | "UNKNOWN"

# 1. Unary RPC health check:
status = client.check_health("orders")

# 2. Real-time streaming health watch:
client.watch_health("orders").each do |next_status|
  puts "Orders health: #{next_status}"
end

# 3. Plain HTTP probe for Kubernetes / ALB load balancers:
# GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

# 4. Schema discovery & interactive Skir Studio UI:
# GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
# GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip` and `deflate` are built in. To register custom codecs (e.g. Zstandard), either include `SkirRpc::CompressionCodec` or wrap procs with `SkirRpc::CustomCompressionCodec` and pass `compression_codecs: [zstd_codec]` to `RpcServer` and `StreamingRpcClient`:

```ruby
zstd_codec = SkirRpc::CustomCompressionCodec.new(
  name: "zstd",
  compress: ->(bytes) { Zstd.compress(bytes) },
  decompress: ->(bytes, _max_bytes) { Zstd.decompress(bytes) }
)
```

---

## See also

- [Skir for Ruby guide](https://skir.build/docs/ruby)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Ruby example repository](https://github.com/gepheum/skir-ruby-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
- [`skir-client` on RubyGems](https://rubygems.org/gems/skir-client)
