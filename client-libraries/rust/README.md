# Skir for Rust (`skir-client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Rust, TypeScript, Python, Go, Java, Kotlin, Scala, C#, F#, Swift, Dart, C++, and 8 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic Rust structs, enums, serializers, and type-safe RPC bindings with zero runtime reflection overhead.

## Why Skir for Rust?

- **Plain Rust structs with strict construction**: Generated structs derive `Default`, `Clone`, `PartialEq`, and `Debug`, and require every field at struct-literal construction time so adding a field catches every call site at compile time (with `..User::default()` or `..user.clone()` when you want partial construction or modified copies).
- **Tagged unions with exhaustive `match`**: Skir `enum`s compile to native Rust `enum`s so you can mix stateless variants and data-carrying variants in a single `match` expression—with an implicit `Unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Rust and your whole stack**: Keep your Rust services in lockstep with TypeScript, Python, Go, Java, Kotlin, Swift, Dart, or C# clients and servers, and import shared schemas directly from GitHub repositories without a paid schema registry.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` (`reqwest`) and embeddable `Service` (works with Axum, Actix, Hyper, or any HTTP server) with zero extra transport dependencies. Need HTTP/2 and full streaming? Pair with [`skir-rpc`](https://crates.io/crates/skir-rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) lookups via `KeyedVec` (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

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
  - mod: skir-rust-gen
    outDir: ./src/skirout
    config: {}
```

Use the generated Rust code:

```rust
use std::time::SystemTime;
use skir_client::{JsonFlavor, UnrecognizedValues};
use crate::skirout::base::user::{SubscriptionStatus, User};

fn main() {
    let user = User {
        user_id: 42,
        name: "Alice".to_string(),
        status: SubscriptionStatus::Trial(SystemTime::now()),
        _unrecognized: None,
    };

    // Exhaustive pattern matching on tagged unions
    let label = match &user.status {
        SubscriptionStatus::Unknown(_) => "Unknown".to_string(),
        SubscriptionStatus::Free => "Free".to_string(),
        SubscriptionStatus::Premium => "Premium".to_string(),
        SubscriptionStatus::Trial(since) => format!("Trial since {since:?}"),
    };

    // Serialize to rename-safe dense JSON or compact binary
    let serializer = User::serializer();
    let json = serializer.to_json(&user, JsonFlavor::Dense);
    let bytes = serializer.to_bytes(&user);
    let restored = serializer.from_bytes(&bytes, UnrecognizedValues::Drop).unwrap();

    assert_eq!(restored, user);
    println!("{label}: {json}");
}
```

## Installation

```bash
cargo add skir-client
```

Or add to `Cargo.toml`:

```toml
[dependencies]
skir-client = "0.1.16"
```

Requires **Rust edition 2021+**.

## HTTP/2 & streaming RPCs

`skir-client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 server and multiplexed streaming client (unary, response, request, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir-rpc`](https://crates.io/crates/skir-rpc).

## Learn more

- [Skir for Rust guide](https://skir.build/docs/rust)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Rust example repository](https://github.com/gepheum/skir-rust-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
