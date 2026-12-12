# SkirRPC for Zig (`skir_rpc`)

Full-featured HTTP/2 server and multiplexed streaming client for **Zig 0.15+** — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Zig, TypeScript, Python, Go, Rust, C++, Swift, Java, Kotlin, and 11 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic Zig code with `npx skir gen`, and talk between Zig services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` requests, interactive RPC Studio (`?studio`), and services in any supported language — with **100% single-port HTTP/1.1 backward compatibility**.

> New to Skir? See the [Zig guide](https://skir.build/docs/zig), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary (`Method`), response-streaming (`ResponseStreamingMethod`), request-streaming (`RequestStreamingMethod`), and full-duplex bidirectional streaming (`BidiStreamingMethod`).
- **Two-tier client ladder:**
  - `SimpleRpcClient` (in `skir_client`, pure Zig `std` with zero C dependencies; replaces deprecated `ServiceClient`) — HTTP/1.1 unary client (`POST`) compatible with **both** embedded HTTP/1.1 `Service` and standalone HTTP/2 `RpcServer`.
  - `StreamingRpcClient` (in `skir_rpc`) — multiplexed HTTP/2 client (`h2` TLS/mTLS & cleartext `h2c`) supporting all 4 RPC modes, connection pooling (`max_sessions_per_endpoint`), `dns:///` & `dns+https:///` round-robin load balancing with periodic DNS refresh, `wait_for_ready`, `PING` keepalives, unary retries, `gzip`/`deflate`/custom compression, and interceptors.
- **Standalone single-port server (`RpcServer(AuthMeta)`):** Serves HTTP/2 (`h2` via ALPN or cleartext `h2c` prior knowledge) **and** HTTP/1.1 on a single TCP port with graceful `GOAWAY` connection draining, while remaining an unconditional wire superset of `skir_client.Service`.
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding via `Serializer.deserialize` (accepting both Skir `"skir"` binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & error details:** All 16 canonical error codes (`RpcErrorCode`: `.cancelled`, `.not_found`, `.invalid_argument`, `.unauthenticated`, …), initial & trailing `Headers`, and an optional UTF-8 `detail` string (`err.withDetail` / `err.detail`).
- **Compression with zip-bomb protection:** Built-in `gzip` and `deflate` codecs with incremental bounded decompression enforcing `max_receive_message_bytes`, plus pluggable `CompressionCodec` registration.
- **Built-in operational services:** Health checking (`checkHealth`, streaming `watchHealth`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## When to use `skir_client` vs `skir_rpc`

| Capability | `Service` & `SimpleRpcClient` (`skir_client`) | `RpcServer` & `StreamingRpcClient` (`skir_rpc`) |
|---|---|---|
| Native dependencies | Pure Zig `std` (zero C dependencies) | Pure Zig HTTP/2 + HPACK + OpenSSL (`libssl`/`libcrypto`) + `zlib` |
| Server model | Framework-agnostic dispatcher (`handleRequest`) embedded into `httpz`, `zap`, etc. | Standalone single-port HTTP/2 + HTTP/1.1 server (`server.start()` / `server.serve()`) |
| Supported RPC modes | Unary (`POST`; `Service` also accepts `GET`) | Unary, Response-Streaming, Request-Streaming, Full-Duplex Bidi |
| Wire compatibility | HTTP/1.1 JSON & colon protocol | HTTP/2 + HTTP/1.1 `application/skir` frames **and** HTTP/1.1 unary protocol |
| Client-side LB & `dns:///` | Standard HTTP | `.round_robin`, `.pick_first`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Per-message compression | Standard HTTP | `gzip`, `deflate`, custom `CompressionCodec`s |

---

## Installation (`build.zig.zon` & `build.zig`)

Requires **Zig 0.15.0+** and system OpenSSL (`openssl@3` / `libssl-dev`) + `zlib`.

Fetch `skir_client` and `skir_rpc` into your `build.zig.zon`:

```sh
zig fetch --save=skir_client https://github.com/gepheum/skir-zig-client/archive/refs/heads/main.tar.gz
zig fetch --save=skir_rpc https://github.com/gepheum/skir-zig-rpc/archive/refs/heads/main.tar.gz
```

In `build.zig`:

```zig
const skir_client_dep = b.dependency("skir_client", .{ .target = target, .optimize = optimize });
const skir_rpc_dep = b.dependency("skir_rpc", .{ .target = target, .optimize = optimize });

exe.root_module.addImport("skir_client", skir_client_dep.module("skir_client"));
exe.root_module.addImport("skir_rpc", skir_rpc_dep.module("skir_rpc"));
```

---

## Quick start

### 1. Start an `RpcServer`

Every incoming RPC receives a request-scoped arena allocator (`ctx.allocator`), so handlers can allocate freely without manual per-field cleanup:

```zig
const std = @import("std");
const skir_rpc = @import("skir_rpc");
const service_mod = @import("skirout/service.zig");

const AuthContext = struct {
    user_id: []const u8,
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var server = try skir_rpc.RpcServer(AuthContext).init(allocator, .{
        .host = "0.0.0.0",
        .port = 8787,
        .base_path = "/myapi",
        .response_compression = "gzip",
        .auth_extractor = .{
            .extract_fn = extractAuth,
        },
    });
    defer server.deinit();

    // 1. Unary RPC (Request -> Response): fn (req, ctx)
    _ = try server.addMethod(service_mod.get_user_method(), getUser);

    // 2. Response-Streaming RPC (Request -> stream Response): fn (req, writer, ctx)
    _ = try server.addMethod(
        service_mod.watch_users_method(),
        skir_rpc.usingStreamWriter(AuthContext, service_mod.WatchRequest, service_mod.UserEvent, watchUsers),
    );

    // 3. Request-Streaming RPC (stream Request -> Response): fn (reader, ctx)
    _ = try server.addMethod(service_mod.upload_logs_method(), uploadLogs);

    // 4. Bidirectional-Streaming RPC (stream Request -> stream Response): fn (reader, writer, ctx)
    _ = try server.addMethod(service_mod.chat_method(), chat);

    _ = try server.start();
    // Interactive Skir Studio UI is served at http://127.0.0.1:8787/myapi?studio
    // Reflection JSON is served at http://127.0.0.1:8787/myapi?list

    // Gracefully drain in-flight HTTP/2 streams with GOAWAY (up to 10s):
    server.shutdown(10_000);
}

fn extractAuth(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    headers: *const skir_rpc.Headers,
    _: *const skir_rpc.ServerCallContext(AuthContext),
) !skir_rpc.AuthResult(AuthContext) {
    const token = headers.getFirst("authorization") orelse "";
    if (!std.mem.startsWith(u8, token, "Bearer ")) {
        return .{ .rpc_error = skir_rpc.RpcError.init(.unauthenticated, "Missing bearer token") };
    }
    return .{ .ok = .{ .user_id = try allocator.dupe(u8, token["Bearer ".len..]) } };
}
```

> **`usingStreamWriter` helper:** Wrap push-style response-streaming or bidi-streaming callbacks in `skir_rpc.usingStreamWriter(AuthMeta, Input, Resp, fn)` to ensure `writer.close()` is automatically called when your callback returns.

---

### 2. Call methods with `StreamingRpcClient`

Pass an `ArenaAllocator` (`rpc_arena.allocator()`) per RPC call (or per batch) to release all response messages and error payloads in a single `rpc_arena.deinit()`:

```zig
const std = @import("std");
const skir_rpc = @import("skir_rpc");
const service_mod = @import("skirout/service.zig");

pub fn runClient(allocator: std.mem.Allocator) !void {
    var default_headers = try skir_rpc.Headers.fromSlice(allocator, &.{
        .{ .name = "authorization", .value = "Bearer my-jwt" },
    });
    defer default_headers.deinit(allocator);

    var client = try skir_rpc.StreamingRpcClient.init(allocator, "http://127.0.0.1:8787/myapi", .{
        .default_headers = default_headers,
        .request_compression = "gzip",
        .default_timeout_ms = 5_000,
        .wait_for_ready = true,
        .keepalive_interval_ms = 30_000,
        .retry_policy = .{
            .max_attempts = 3,
            .initial_backoff_ms = 100,
        },
    });
    defer client.deinit();

    var rpc_arena = std.heap.ArenaAllocator.init(allocator);
    defer rpc_arena.deinit();
    const rpc_alloc = rpc_arena.allocator();

    // 1. Unary call
    const unary_res = try client.invokeRemote(
        rpc_alloc,
        service_mod.get_user_method(),
        .{ .user_id = 42 },
        .{},
    );
    switch (unary_res) {
        .ok => |resp| _ = resp,
        .err => |err| std.debug.print("RPC failed ({s}): {s}\n", .{ err.code.asStr(), err.message }),
    }

    // 2. Response-streaming call (early `deinit()` automatically sends HTTP/2 RST_STREAM(CANCEL)!)
    {
        var stream = try client.openStream(rpc_alloc, service_mod.watch_users_method(), watch_req, .{
            .timeout_ms = 60_000,
        });
        defer stream.deinit();

        while (try stream.next()) |item| {
            switch (item) {
                .ok => |event| {
                    if (shouldStop(event)) break; // `defer stream.deinit()` cancels server stream immediately
                },
                .err => |err| return error.StreamFailed,
            }
        }
    }

    // 3. Request-streaming call
    {
        var call = try client.openClientStream(rpc_alloc, service_mod.upload_logs_method(), .{});
        defer call.deinit();

        if ((try call.write(log1)) == .err) return error.WriteFailed;
        if ((try call.write(log2)) == .err) return error.WriteFailed;
        const summary = try call.finish();
        _ = summary;
    }

    // 4. Full-duplex bidirectional streaming
    {
        var duplex = try client.openBidiStream(rpc_alloc, service_mod.chat_method(), .{});
        defer duplex.deinit();

        if ((try duplex.write(.{ .text = "hello" })) == .err) return error.WriteFailed;
        try duplex.closeSend();
        while (try duplex.next()) |reply| {
            switch (reply) {
                .ok => |msg| std.debug.print("Reply: {s}\n", .{msg.text}),
                .err => return error.BidiFailed,
            }
        }
    }
}
```

---

## Errors & error detail string

Return `.{ .rpc_error = err }` from any handler using any of the 16 canonical `RpcErrorCode` variants, optional trailing `Headers`, and an optional UTF-8 `detail` string (for example, a JSON-serialized Skir struct):

```zig
// Server side:
const detail_json = try errors_mod.QuotaFailure.serializer().serialize(
    ctx.allocator,
    .{ .limit = 100, .subject = "user:42" },
    .{ .format = .denseJson },
);
var err = skir_rpc.RpcError.init(.resource_exhausted, "API quota exceeded");
err = try err.withDetail(ctx.allocator, detail_json);
return .{ .rpc_error = err };

// Client side:
switch (result) {
    .ok => |val| _ = val,
    .err => |err| {
        if (err.code == .resource_exhausted and err.detail.len > 0) {
            const quota = try errors_mod.QuotaFailure.serializer().deserialize(
                rpc_alloc,
                err.detail,
                .{ .keepUnrecognizedValues = true },
            );
            std.debug.print("Quota limit={d} subject={s}\n", .{ quota.limit, quota.subject });
        }
    },
}
```

---

## Deadlines & cascading cancellation (`ParentContext`)

Set `timeout_ms` or `deadline_ms` on any call. When calling downstream services from inside an `RpcServer` handler, pass `.parent_context = skir_rpc.ParentContext.fromServerContext(ctx)` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.cancel_token`):

```zig
const downstream_res = try user_client.invokeRemote(
    ctx.allocator,
    service_mod.get_user_method(),
    .{ .user_id = req.user_id },
    .{ .parent_context = skir_rpc.ParentContext.fromServerContext(ctx) },
);
```

---

## Load balancing, dynamic DNS & session scaling

- **Static multi-endpoint pool:**
  ```zig
  const endpoints = [_][]const u8{
      "http://10.0.0.1:8787/myapi",
      "http://10.0.0.2:8787/myapi",
  };
  var client = try skir_rpc.StreamingRpcClient.initMulti(allocator, &endpoints, .{
      .load_balancing_policy = .round_robin, // or .pick_first
  });
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```zig
  var client = try skir_rpc.StreamingRpcClient.init(
      allocator,
      "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
      .{
          .load_balancing_policy = .round_robin,
          .dns_refresh_interval_ms = 30_000,
          .max_sessions_per_endpoint = 4,
          .wait_for_ready = true,
      },
  );
  ```

---

## TLS & mutual TLS (mTLS)

```zig
var server = try skir_rpc.RpcServer(void).init(allocator, .{
    .port = 8443,
    .tls = .{
        .cert_pem = server_cert_pem,
        .key_pem = server_key_pem,
        .ca_pem = client_ca_pem,
        .require_client_cert = true, // Verified subject exposed on `ctx.tls_peer_subject`
    },
});

var client = try skir_rpc.StreamingRpcClient.init(allocator, "https://rpc.example.com:8443", .{
    .tls = .{
        .ca_pem = server_ca_pem,
        .cert_pem = client_cert_pem,
        .key_pem = client_key_pem,
    },
});
```

---

## Interceptors, health checking & custom compression

- **Interceptors:** Register `ServerInterceptor`s via `try server.use(...)` and `ClientInterceptor`s via `try client.use(...)` to inject headers, enforce policies, or record latency across all 4 RPC modes.
- **Built-in Health Service:** Update per-service status via `_ = try server.setHealthStatus("orders", .SERVING);` and query via `client.checkHealth(alloc, "orders", .{})`, streaming `client.watchHealth(alloc, "orders", .{})` (returning `*ServerStreamingCall(ServingStatus)`), or HTTP `GET /healthz?service=orders`.
- **Custom Compression Codecs:** Implement `skir_rpc.CompressionCodec` (`name`, `compress_fn`, `decompress_fn`) and pass `.compression_codecs = &.{my_codec}` to both `RpcServer` and `StreamingRpcClient`.

---

## See also

- [Skir for Zig guide](https://skir.build/docs/zig)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Zig example repository](https://github.com/gepheum/skir-zig-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
- [`skir_client` on GitHub](https://github.com/gepheum/skir-zig-client)
