# Skir for Roc (`skir-roc-client`)

Runtime library for [**Skir**](https://skir.build) in Roc 0.1.0 — an open-source schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Roc, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, Dart, and 10 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable Roc nominal records, tagged unions, JSON and binary serializers, and type-safe RPC bindings.

## Why Skir for Roc?

- **Deeply immutable models with strict constructors**: Generated structs require every field in `User.new({ ... })` so adding a field catches every call site at compile time, with `User.partial({ ... })` and `User.default` when you want defaults—plus Roc's native `{ ..user, ... }` record update syntax.
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile to native Roc nominal tagged unions so you can mix stateless variants and data-carrying variants in a single `match` expression—with an implicit `Unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary (`List(U8)`)—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Roc and 19 other languages**: Keep your Roc apps and services in lockstep with TypeScript, Python, Go, Rust, Java, Kotlin, Swift, or Dart backends, and import shared schemas directly from GitHub repositories without a paid schema registry.
- **Built-in HTTP RPCs**: Includes platform-agnostic HTTP/1.1 unary RPC support (`Skir.Service`, `Skir.EffectfulService`, and `Skir.SimpleRpcClient`) operating over `roc-lang/http`. Need framed `application/skir` streaming RPCs, interceptors, or health checks? Pair with [`skir-roc-rpc`](https://github.com/gepheum/skir-roc-rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for keyed collections (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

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
  - mod: skir-roc-gen
    outDir: ./skirout
    config: {}
```

Use the generated Roc code:

```roc
import ./skirout/UserSkir
import skir.Skir

user = UserSkir.User.new({
	user_id: 42,
	name: "Alice",
	status: Trial(Skir.Timestamp.from_unix_seconds(1767225600.0)),
})

# Exhaustive pattern matching on tagged unions
label =
	match user.status {
		Unknown(_) => "Unknown"
		Free => "Free"
		Premium => "Premium"
		Trial(ts) => "Trial since ${ts.to_iso8601()}"
	}

# Serialize to rename-safe dense JSON or compact binary
serializer = UserSkir.User.serializer()
json = serializer.to_dense_json(user)
bytes = serializer.to_bytes(user)
expect serializer.from_bytes(bytes) == Ok(user)
```

## Installation

Add `skir` as a package dependency in your Roc `app` header using the latest release bundle URL from [`gepheum/skir-roc-client/releases`](https://github.com/gepheum/skir-roc-client/releases):

```roc
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/<version>/<bundle>.tar.zst",
}
```

Targets **Roc 0.1.0**.

## Streaming RPCs & SkirRPC

`skir-roc-client` includes HTTP/1.1 unary RPC support (`Skir.Service`, `Skir.EffectfulService`, and `Skir.SimpleRpcClient`). For all 4 RPC modes (unary, server, client, and bidirectional streaming), wire-compatible `application/skir` framing, trailers, deadlines, interceptors, health checks, and built-in RPC Studio, see [`skir-roc-rpc`](https://github.com/gepheum/skir-roc-rpc).

## Learn more

- [Skir for Roc guide](https://skir.build/docs/roc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Roc example repository](https://github.com/gepheum/skir-roc-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
