# Skir for Zig (`skir_client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Zig, TypeScript, Python, Go, Rust, C++, Swift, Java, Kotlin, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, zero-overhead Zig structs, tagged unions, serializers, and type-safe RPC bindings with pure Zig `std` and zero C dependencies.

## Why Skir for Zig?

- **Zero-overhead native Zig structs with explicit allocators**: Generated types are plain value-type Zig structs with no hidden heap allocations—pass an `ArenaAllocator` to `deserialize()` and release everything in a single `arena.deinit()`.
- **Tagged unions with exhaustive `switch`**: Skir `enum`s compile to native Zig `union(enum)` tagged unions mixing stateless variants and data-carrying variants—with an implicit `.Unknown` variant for forward compatibility.
- **Dense JSON, readable JSON & compact binary**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary, and auto-detect all three on `deserialize()`—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across 20 languages via GitHub**: Keep Zig services and tools in lockstep with TypeScript, Python, Go, Rust, C++, or Swift codebases and import shared `.skir` schemas directly from GitHub repositories—no paid schema registry required.
- **Built-in HTTP RPCs**: Includes a pure-Zig HTTP/1.1 `SimpleRpcClient` and framework-agnostic `Service` (embeds into `std.http.Server`, `httpz`, `zap`, etc.) with zero C dependencies. Need HTTP/2 and full streaming? Pair with [`skir_rpc`](https://github.com/gepheum/skir-zig-rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) `findByKey` lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

## Quick example

Define a schema in `skir-src/user.skir`:

```skir
struct User {
  user_id: int32;
  name: string;
  status: SubscriptionStatus;
}

enum SubscriptionStatus {
  free;
  struct Trial {
    start_time: timestamp;
  }
  trial: Trial;
  premium;
}
```

Configure `skir.yml` and run `npx skir gen` (or `npx skir gen -w` for watch mode):

```yaml
generators:
  - mod: skir-zig-gen
    outDir: ./src/skirout
    config: {}
```

Use the generated Zig code:

```zig
const std = @import("std");
const user_mod = @import("skirout/user.zig");

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const trial_payload: user_mod.SubscriptionStatus.Trial_ = .{
        .start_time = .{ .unix_millis = 1_767_225_600_000 },
        ._unrecognized = null,
    };
    const user: user_mod.User = .{
        .user_id = 42,
        .name = "Alice",
        .status = .{ .Trial = &trial_payload },
        ._unrecognized = null,
    };

    // Exhaustive switch on tagged unions
    const label = switch (user.status) {
        .Unknown => "Unknown",
        .Free => "Free",
        .Premium => "Premium",
        .Trial => "Trial",
    };
    _ = label;

    // Serialize to rename-safe dense JSON, readable JSON, or compact binary
    const ser = user_mod.User.serializer();
    const json = try ser.serialize(allocator, user, .{ .format = .denseJson });
    const bytes = try ser.serialize(allocator, user, .{ .format = .binary });
    const restored = try ser.deserialize(allocator, bytes, .{});

    _ = json;
    std.debug.assert(restored.user_id == user.user_id);
}
```

## Installation

Requires **Zig >= 0.15.0**. Fetch `skir_client` into `build.zig.zon`:

```sh
zig fetch --save=skir_client https://github.com/gepheum/skir-zig-client/archive/refs/heads/main.tar.gz
```

Then wire the module in `build.zig`:

```zig
const skir_client_dep = b.dependency("skir_client", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("skir_client", skir_client_dep.module("skir_client"));
```

## HTTP/2 & streaming RPCs

`skir_client` includes pure-Zig HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 + HTTP/1.1 server and multiplexed streaming client (unary, response, request, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir_rpc`](https://github.com/gepheum/skir-zig-rpc).

## Development

```sh
./pre_commit.sh
```

This runs formatting, compilation, and tests.

## Learn more

- [Skir for Zig guide](https://skir.build/docs/zig)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Zig example repository](https://github.com/gepheum/skir-zig-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
