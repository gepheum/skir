[![Hex](https://img.shields.io/hexpm/v/skir_client)](https://hex.pm/packages/skir_client)
[![build](https://github.com/gepheum/skir/workflows/Build/badge.svg)](https://github.com/gepheum/skir/actions)

# Skir for Gleam (`skir_client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Gleam, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Dart, Elixir, and 10 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable Gleam records, custom types, serializers, and type-safe RPC bindings.

## Why Skir for Gleam?

- **Immutable records with strict constructors**: Generated `*_new(...)` constructors require every labelled field at construction time so adding a field catches every call site at compile time — plus `*_default` with Gleam's record update syntax (`User(..user_default, ...)`) when you want zero-value defaults.
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile directly to Gleam custom types so you can mix stateless variants and data-carrying variants in a single compiler-checked `case` expression — with an implicit `*Unknown(_)` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary — with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Gleam and your stack**: Keep your Gleam services in lockstep with TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Dart, or Elixir services, and import shared `.skir` schemas directly from GitHub repositories without a paid registry.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` and embeddable `Service` (works with Wisp, Mist, or any `gleam_http` server) with zero extra transport dependencies. Need HTTP/2 and full streaming? Pair with [`skir_gleam_rpc`](https://hex.pm/packages/skir_gleam_rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) map lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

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
  - mod: skir-gleam-gen
    outDir: ./src/skirout
    config: {}
```

Use the generated Gleam code:

```gleam
import gleam/int
import skir_client
import skir_client/timestamp
import skirout/user

pub fn main() {
  let alice =
    user.user_new(
      user_id: 42,
      name: "Alice",
      status: user.SubscriptionStatusTrial(timestamp.Timestamp(
        unix_millis: 1_767_225_600_000,
      )),
    )

  // Exhaustive pattern matching on tagged unions
  let _label = case alice.status {
    user.SubscriptionStatusUnknown(_) -> "Unknown"
    user.SubscriptionStatusFree -> "Free"
    user.SubscriptionStatusPremium -> "Premium"
    user.SubscriptionStatusTrial(ts) ->
      "Trial since " <> int.to_string(ts.unix_millis)
  }

  // Serialize to rename-safe dense JSON or compact binary
  let serializer = user.user_serializer()
  let _json = skir_client.to_dense_json_code(serializer, alice)
  let bytes = skir_client.to_bytes(serializer, alice)
  let assert Ok(restored) = skir_client.from_bytes(serializer, bytes)

  let assert True = restored == alice
}
```

## Installation

```sh
gleam add skir_client
```

Or add to `gleam.toml`:

```toml
[dependencies]
skir_client = ">= 1.0.14 and < 2.0.0"
```

Requires **Gleam >= 1.5.0**.

## HTTP/2 & streaming RPCs

`skir_client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone pure-BEAM HTTP/2 server and streaming client (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio — with zero third-party networking dependencies), see [`skir_gleam_rpc`](https://hex.pm/packages/skir_gleam_rpc).

## Learn more

- [Skir for Gleam guide](https://skir.build/docs/gleam)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Gleam example repository](https://github.com/gepheum/skir-gleam-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
