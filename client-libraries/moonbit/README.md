# Skir for MoonBit (`gepheum/skir-client`)

Runtime library for [**Skir**](https://skir.build) — an open-source schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (MoonBit, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, Dart, and 10 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, immutable MoonBit structs, enums, JSON and binary serializers, and type-safe RPC bindings.

## Why Skir for MoonBit?

- **Deeply immutable models with strict constructors**: Generated structs require every field in `::new(...)` so adding a field catches every call site at compile time, with `.copy(field=Set(...))` for concise updates and `::default()` when you want defaults.
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile to native MoonBit `enum`s so you can mix stateless variants and data-carrying variants in a single `match` expression—with an implicit `Unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across MoonBit and 19 other languages**: Keep your MoonBit code in lockstep with TypeScript, Python, Go, Rust, Java, Kotlin, Swift, or Dart services, and import shared schemas directly from GitHub repositories without a paid schema registry.
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) lookups via `find_by_user_id` (serialized identically to `[User]` on the wire), and share typed `const` values across languages.
- **Built-in HTTP & HTTP/2 RPCs**: Pair with [`gepheum/skir-client-async`](https://mooncakes.io/docs/gepheum/skir-client-async) for lightweight async HTTP/1.1 unary RPCs (`SimpleRpcClient` & `Service`), or [`gepheum/skir-rpc`](https://mooncakes.io/docs/gepheum/skir-rpc) for a full HTTP/2 streaming server and client.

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
  trial: timestamp;
  premium;
}
```

Configure `skir.yml` and run `npx skir gen` (or `npx skir gen -w` for watch mode):

```yaml
generators:
  - mod: skir-moonbit-gen
    outDir: ./skirout
    config:
      moonModuleName: "my-org/my-project"
```

Use the generated MoonBit code:

```moonbit
let user = @skirout_user.User::new(
  user_id=42,
  name="Alice",
  status=@skirout_user.SubscriptionStatus::trial(
    @client.Timestamp::from_unix_millis(1767225600000L),
  ),
)

// Exhaustive pattern matching on tagged unions
let _label = match user.status {
  Unknown(_) => "Unknown"
  Free => "Free"
  Premium => "Premium"
  Trial(ts) => "Trial since " + ts.to_iso8601()
}

// Serialize to rename-safe dense JSON or compact binary
let serializer = @skirout_user.User::serializer()
let _json = serializer.to_dense_json_code(user)
let bytes = serializer.to_bytes(user)
match serializer.from_bytes(bytes) {
  Ok(restored) => if restored != user { panic() }
  Err(_) => panic()
}
```

## Installation

Add `gepheum/skir-client` to your MoonBit project:

```bash
moon add gepheum/skir-client
```

Or add to `moon.mod`:

```moonbit
import {
  "gepheum/skir-client@0.1.11",
}
```

## HTTP & HTTP/2 streaming RPCs

- **Lightweight HTTP/1.1 unary RPCs**: See [`gepheum/skir-client-async`](https://mooncakes.io/docs/gepheum/skir-client-async) for `SimpleRpcClient` and embeddable `Service` built on `moonbitlang/async`.
- **Full HTTP/2 & streaming RPCs**: See [`gepheum/skir-rpc`](https://mooncakes.io/docs/gepheum/skir-rpc) for a standalone HTTP/2 server (`RpcServer`) and streaming client (`StreamingRpcClient`) with unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS, health checks, and built-in RPC Studio.

## Learn more

- [Skir for MoonBit guide](https://skir.build/docs/moonbit)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full MoonBit example repository](https://github.com/gepheum/skir-moonbit-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
