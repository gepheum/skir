# SkirRPC for C++ (`skir-cc-rpc`)

Batteries-included C++17 HTTP/2 server and multiplexed streaming client — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (C++, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Zig, and 11 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic C++17 code with `npx skir gen`, and talk between C++ services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` requests, interactive RPC Studio (`?studio`), and services in any supported language. Powered by `libnghttp2`, OpenSSL, and `zlib` with value-based error handling (`RpcResult<T>` / `RpcError`, no C++ exceptions required).

> New to Skir? See the [C++ guide](https://skir.build/docs/cpp), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming (server streaming), request-streaming (client streaming), and full-duplex bidirectional streaming.
- **Idiomatic C++17 (no exceptions):** Every fallible operation returns `RpcResult<T>` (`RpcResult<void>`) with rich `RpcError` values, RAII stream cancellation (`~ServerStreamingCall()` / `~BidiDuplexCall()` automatically send HTTP/2 `RST_STREAM(NGHTTP2_CANCEL)` on early exit), and thread-safe `CancellationToken` / `CancellationSource`.
- **Two-tier client & server ladder:**
  - `skir-client` (`client-libraries/cc`, `skir.h`) — Abseil-only core runtime providing serialization, reflection, method descriptors, `Headers`, `RpcError`, framework-agnostic HTTP/1.1 `Service<RequestMeta>`, and zero-dependency HTTP/1.1 `SimpleRpcClient`.
  - `skir-rpc` (`client-libraries/cc-rpc`, `skir_rpc.h`) — Full HTTP/2 + HTTP/1.1 `RpcServer<AuthMeta>` and multiplexed HTTP/2 `StreamingRpcClient`.
- **Single-port HTTP/2 + HTTP/1.1 `RpcServer`:** Serves TLS/mTLS (ALPN `"h2"` and `"http/1.1"`) or cleartext (`h2c` prior knowledge via 4-byte `"PRI "` auto-detection + HTTP/1.1) on one port with graceful `GOAWAY` connection draining and 100% backward compatibility with HTTP/1.1 `SimpleRpcClient` (`POST`), browser `GET` queries, and browser `WebStreamingRpcClient`.
- **Compact framing (`application/skir`):** 5-byte length-prefixed frames (`[flags: u8][length: u32 BE][payload]`) serializing compact Skir binary (`skir::ToBytes`) for framed `application/skir` payloads (and JSON for HTTP/1.1 unary calls), while transparently decoding both Skir binary and UTF-8 JSON payloads via `skir::Parse<T>()`.
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical `RpcErrorCode` status codes (`kCancelled`..`kUnauthenticated`), initial & trailing `Headers`, and optional string `err.detail()` (`err.WithDetail(...)`).
- **Streaming compression with zip-bomb protection:** Built-in `gzip` and `deflate` via `zlib` enforcing `max_receive_message_bytes` incrementally during streaming `inflate()`, plus pluggable custom `CompressionCodec`s.
- **Built-in operational endpoints:** Health checking (`CheckHealth`, streaming `WatchHealth`, HTTP `GET /healthz`), `?list` schema reflection, CORS preflight, and interactive Skir Studio (`?studio`).

---

## Choosing between `skir-client` and `skir-rpc`

| Capability | `Service` + `SimpleRpcClient` (`skir-client`) | `RpcServer` + `StreamingRpcClient` (`skir-rpc`) |
|---|---|---|
| Dependencies | Abseil only (zero external networking libs) | `skir-client` + `libnghttp2` + `OpenSSL` + `zlib` |
| Transport | HTTP/1.1 (`POST`; `Service` also accepts `GET`) | Multiplexed HTTP/2 (`h2` TLS/mTLS & `h2c`) + HTTP/1.1 superset on `RpcServer` |
| Supported RPC modes | Unary only | Unary, Response-Streaming, Request-Streaming, Full-Duplex Bidi |
| Server hosting model | Embeds into any HTTP framework (`HandleRequest(body, meta) -> RawResponse`) | Standalone single-port HTTP/2 + HTTP/1.1 server (`server.Start()`) |
| Client-side LB & `dns:///` | Standard HTTP | `kRoundRobin`, `kPickFirst`, periodic `dns:///` refresh, `wait_for_ready`, `PING` keepalives, session scaling |
| Per-message compression | Standard HTTP | `gzip`, `deflate`, custom `CompressionCodec`s |

---

## CMake setup

### Prerequisites

Install `nghttp2`, `OpenSSL`, and `zlib`:

- **macOS (Homebrew):**
  ```bash
  brew install libnghttp2 openssl@3
  ```
- **Ubuntu / Debian:**
  ```bash
  sudo apt-get install -y libnghttp2-dev libssl-dev zlib1g-dev pkg-config
  ```

### `CMakeLists.txt`

```cmake
cmake_minimum_required(VERSION 3.20)
project(my_service CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

include(FetchContent)
FetchContent_Declare(
  skir_rpc
  GIT_REPOSITORY https://github.com/gepheum/skir-cc-rpc.git
  GIT_TAG        main  # Or pin a release tag such as v0.1.0
)
FetchContent_MakeAvailable(skir_rpc)

add_executable(my_server main.cc skirout/service.cc)
target_link_libraries(my_server PRIVATE skir_rpc)
```

---

## Quick start

### 1. Start an `RpcServer`

```cpp
#include "skir_rpc.h"
#include "skirout/service.h"

#include <iostream>
#include <string>

using namespace skir::rpc;

struct AuthContext {
  std::string user_id;
};

int main() {
  RpcServerOptions<AuthContext> opts;
  opts.base_path = "/myapi";
  opts.response_compression = "gzip";
  // Or use `opts.auth_extractor_with_context` to inspect `ctx.peer`,
  // `ctx.tls_peer_subject`, `ctx.method`, `ctx.protocol`, etc.
  opts.auth_extractor = [](const Headers& headers) -> RpcResult<AuthContext> {
    absl::string_view auth = headers.GetFirst("authorization");
    if (!absl::StartsWith(auth, "Bearer ")) {
      return RpcError(RpcErrorCode::kUnauthenticated, "Missing bearer token");
    }
    return AuthContext{std::string(auth.substr(7))};
  };

  RpcServer<AuthContext> server(std::move(opts));

  // 1. Unary RPC (Request -> RpcResult<Response>)
  server.AddMethod(
      skirout_service::GetUser{},
      [](const skirout_service::GetUserRequest& req,
         ServerCallContext<AuthContext>& ctx) -> RpcResult<skirout_service::User> {
        ctx.response_headers.Set("x-served-by", "node-1");
        ctx.response_trailers.Set("x-caller", ctx.auth.user_id);
        return FindUser(req.user_id);
      });

  // 2. Response-Streaming RPC (Request -> stream Response)
  server.AddResponseStreamingMethod(
      skirout_service::WatchUsers{},
      UsingStreamWriter<const skirout_service::WatchRequest&,
                        skirout_service::UserEvent, AuthContext>(
          [](const skirout_service::WatchRequest& req,
             ResponseStreamWriter<skirout_service::UserEvent>& writer,
             ServerCallContext<AuthContext>& ctx) -> RpcResult<void> {
            ctx.FlushResponseHeaders();
            while (!ctx.cancel_token.IsCancelled()) {
              auto event = NextUserEvent(req, ctx.cancel_token);
              if (!event.has_value()) break;
              RpcResult<void> w = writer.Write(*event);
              if (!w.ok()) return w;
            }
            return RpcResult<void>::Ok();
          }));

  // 3. Request-Streaming RPC (stream Request -> RpcResult<Response>)
  server.AddRequestStreamingMethod(
      skirout_service::UploadLogs{},
      [](RequestStreamReader<skirout_service::LogEntry>& reader,
         ServerCallContext<AuthContext>&) -> RpcResult<skirout_service::UploadSummary> {
        int32_t count = 0;
        for (;;) {
          auto next = reader.Next();
          if (!next.ok()) return next.error();
          if (!next->has_value()) break;  // Clean client END_STREAM
          SaveLog(**next);
          count++;
        }
        return skirout_service::UploadSummary{.accepted_count = count};
      });

  // 4. Bidirectional-Streaming RPC (stream Request -> stream Response)
  server.AddBidiStreamingMethod(
      skirout_service::Chat{},
      [](RequestStreamReader<skirout_service::ChatMessage>& reader,
         ResponseStreamWriter<skirout_service::ChatReply>& writer,
         ServerCallContext<AuthContext>&) -> RpcResult<void> {
        for (;;) {
          auto msg = reader.Next();
          if (!msg.ok()) return msg.error();
          if (!msg->has_value()) break;
          RpcResult<void> w = writer.Write(
              skirout_service::ChatReply{.text = "Echo: " + (*msg)->text});
          if (!w.ok()) return w;
        }
        return RpcResult<void>::Ok();
      });

  ABSL_CHECK_OK(server.Start("0.0.0.0", 8787));
  std::cout << "Listening on " << server.url() << "\n";
  // Interactive Skir Studio UI is served at http://127.0.0.1:8787/myapi?studio

  // Graceful HTTP/2 GOAWAY drain on shutdown:
  // server.Shutdown(absl::Seconds(10));
}
```

---

### 2. Call methods with `StreamingRpcClient`

```cpp
#include "skir_rpc.h"
#include "skirout/service.h"

#include <iostream>

using namespace skir::rpc;

void RunClient() {
  StreamingRpcClientOptions opts;
  opts.default_headers = Headers{{"authorization", "Bearer " + GetAccessToken()}};
  opts.request_compression = "gzip";
  opts.default_timeout = absl::Seconds(5);
  opts.wait_for_ready = true;
  opts.keepalive_interval = absl::Seconds(30);
  opts.retry_policy = RetryPolicy{
      .max_attempts = 3,
      .initial_backoff = absl::Milliseconds(100),
  };

  StreamingRpcClient client("http://127.0.0.1:8787/myapi", std::move(opts));

  // 1. Unary call
  CallOptions unary_opts;
  unary_opts.on_headers = [](const Headers& h) {
    std::cout << "Served by: " << h.GetFirst("x-served-by") << "\n";
  };
  unary_opts.on_trailers = [](const Headers& t) {
    std::cout << "Caller trailer: " << t.GetFirst("x-caller") << "\n";
  };
  RpcResult<skirout_service::User> user = client.InvokeRemote(
      skirout_service::GetUser{}, {.user_id = "42"}, unary_opts);
  if (user.ok()) {
    std::cout << "User: " << user->name << "\n";
  }

  // 2. Response-streaming call (breaking early automatically sends RST_STREAM!)
  {
    auto stream = client.InvokeRemote(skirout_service::WatchUsers{}, watch_req);
    for (;;) {
      auto item = stream.Next();
      if (!item.ok() || !item->has_value()) break;
      std::cout << "Event: " << **item << "\n";
      if (ShouldStop(**item)) {
        break;  // ~ServerStreamingCall() sends RST_STREAM(NGHTTP2_CANCEL)
      }
    }
  }

  // 3. Request-streaming call (either batch InvokeRemote or push OpenStream)
  {
    auto writable = client.OpenStream(skirout_service::UploadLogs{});
    (void)writable.Write(log1);
    (void)writable.Write(log2);
    RpcResult<skirout_service::UploadSummary> summary = writable.Finish();
  }

  // 4. Full-duplex bidirectional streaming
  {
    auto bidi = client.OpenStream(skirout_service::Chat{});
    (void)bidi.Write({.text = "hello"});
    auto reply = bidi.Next();
    (void)bidi.CloseSend();
  }

  client.Close();
}
```

---

## Errors & error details

Return `RpcError` from any handler or interceptor with any of the 16 canonical `RpcErrorCode` enum values, optional trailing `Headers`, and an optional string `detail` payload (e.g., JSON serialized from a Skir type):

```cpp
// Server side:
return RpcError(RpcErrorCode::kResourceExhausted, "API quota exceeded")
    .WithDetail(skir::ToDenseJson(
        skirout_errors::QuotaFailure{.limit = 100, .subject = "user:42"}))
    .WithHeaders({{"x-retry-after-ms", "1000"}});

// Client side:
RpcResult<User> res = client.InvokeRemote(GetUser{}, req);
if (!res.ok() && res.error().code() == RpcErrorCode::kResourceExhausted) {
  absl::optional<skirout_errors::QuotaFailure> quota;
  if (!res.error().detail().empty()) {
    auto parsed = skir::Parse<skirout_errors::QuotaFailure>(
        res.error().detail(), skir::UnrecognizedValuesPolicy::kKeep);
    if (parsed.ok()) {
      quota = *parsed;
    }
  }
  absl::string_view retry_after =
      res.error().headers().GetFirst("x-retry-after-ms");
}
```

---

## Deadlines, cooperative cancellation & cascading `parent_context`

Set `timeout` (`absl::Duration`), `deadline` (`absl::Time`), or `cancel_token` (`CancellationToken`) on any call. When calling downstream services from inside an `RpcServer` handler, set `call_opts.parent_context = ctx;` to automatically propagate **both** the remaining deadline budget and cooperative cancellation:

```cpp
server.AddMethod(
    GetOrderDashboard{},
    [&](const DashboardReq& req,
        ServerCallContext<AuthContext>& ctx) -> RpcResult<Dashboard> {
      CallOptions downstream_opts;
      downstream_opts.parent_context = ctx;  // Cascades deadline + cancel_token!

      auto user = user_client.InvokeRemote(
          GetUser{}, {.user_id = req.user_id}, downstream_opts);
      if (!user.ok()) return user.error();
      return BuildDashboard(*user);
    });
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` wrap unary and streaming RPCs uniformly:

```cpp
// Server timing & header interceptor
server.Use([](ServerCallContext<AuthContext>& ctx,
              InterceptedServerReader& reader,
              InterceptedServerWriter& writer,
              const auto& next) -> RpcResult<void> {
  const absl::Time start = absl::Now();
  ctx.response_headers.Set("x-server-intercepted", "1");
  RpcResult<void> res = next(ctx, reader, writer);
  const auto elapsed_ms = absl::ToDoubleMilliseconds(absl::Now() - start);
  std::cout << ctx.method_name() << " took " << elapsed_ms << "ms\n";
  return res;
});

// Client header-injection interceptor
client.Use([](ClientInterceptCall& call, const auto& next) {
  call.headers.Set("x-correlation-id", GenerateCorrelationId());
  return next(call);
});
```

---

## Compression & custom codecs

`gzip` and `deflate` (`zlib`) are built in with incremental streaming decompression bounded by `max_receive_message_bytes` to prevent zip-bomb OOMs (`RpcErrorCode::kResourceExhausted`). Register custom codecs (such as Zstandard or LZ4) via `MakeCompressionCodec`:

```cpp
auto zstd_codec = MakeCompressionCodec(
    "zstd",
    [](absl::string_view raw) -> RpcResult<std::string> { /* compress */ },
    [](absl::string_view compressed, size_t max_bytes) -> RpcResult<std::string> {
      /* decompress bounded to max_bytes */
    });

server_opts.compression_codecs = {zstd_codec};
client_opts.compression_codecs = {zstd_codec};
client_opts.request_compression = "zstd";
```

---

## TLS & mutual TLS (mTLS)

```cpp
RpcServerOptions<> server_opts;
server_opts.tls = TlsServerOptions{
    .cert_pem_file = "server-cert.pem",
    .key_pem_file = "server-key.pem",
    .ca_pem_file = "client-ca.pem",
    .require_client_cert = true,  // Verified subject exposed on ctx.tls_peer_subject
};
RpcServer<> server(std::move(server_opts));

StreamingRpcClientOptions client_opts;
client_opts.tls = TlsClientOptions{
    .ca_pem_file = "server-ca.pem",
    .cert_pem_file = "client-cert.pem",
    .key_pem_file = "client-key.pem",
};
StreamingRpcClient client("https://rpc.example.com:8443", std::move(client_opts));
```

---

## Load balancing, dynamic DNS (`dns:///`) & session scaling

- **Static multi-endpoint pool:**
  ```cpp
  StreamingRpcClient client(
      std::vector<std::string>{
          "http://10.0.0.1:8787/myapi",
          "http://10.0.0.2:8787/myapi",
      },
      {.load_balancing_policy = LoadBalancingPolicy::kRoundRobin});
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```cpp
  StreamingRpcClientOptions opts;
  opts.load_balancing_policy = LoadBalancingPolicy::kRoundRobin;
  opts.dns_refresh_interval = absl::Seconds(30);
  opts.max_sessions_per_endpoint = 4;  // Scales HTTP/2 sessions when MAX_CONCURRENT_STREAMS fills
  opts.wait_for_ready = true;
  StreamingRpcClient client("dns:///user-svc.prod.svc.cluster.local:8787/myapi",
                            std::move(opts));
  ```

---

## Built-in health checking, Skir Studio & HTTP/1.1 compatibility

```cpp
// Update overall ("") or per-service health on the server:
server.SetHealthStatus("orders", ServingStatus::kServing);

// 1. Unary RPC health check:
RpcResult<ServingStatus> status = client.CheckHealth("orders");

// 2. Real-time streaming health watch:
ServerStreamingCall<ServingStatus> watch = client.WatchHealth("orders");
auto first = watch.Next();  // ServingStatus::kServing

// 3. Plain HTTP probe for Kubernetes / ALB load balancers:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery, Skir Studio UI, & SimpleRpcClient HTTP/1.1 compatibility:
// GET http://127.0.0.1:8787/myapi?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/myapi?studio -> Interactive Skir Studio web UI
SimpleRpcClient h1_client("http://127.0.0.1:8787/myapi");
auto h1_res = h1_client.InvokeRemote(skirout_service::GetUser{}, {.user_id = "42"});
```

---

## See also

- [Skir for C++ guide](https://skir.build/docs/cpp)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full C++ example repository](https://github.com/gepheum/skir-cc-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
- [`skir-cc-client` on GitHub](https://github.com/gepheum/skir-cc-client)
