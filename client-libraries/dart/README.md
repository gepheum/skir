# Skir for Dart & Flutter (`skir_client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Dart, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable Dart classes, serializers, and type-safe RPC bindings for your Dart backend or Flutter app.

## Why Skir for Dart & Flutter?

- **Deeply immutable models with strict constructors**: Generated structs require every field at construction time so adding a field catches every call site at compile time (with `.mutable()` builders when you want mutability).
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile to Dart 3 `sealed` classes so you can mix stateless variants and data-carrying variants in a single `switch` expression—with an implicit `unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Dart/Flutter and your backend**: Keep your Flutter app in lockstep with a Go, Rust, TypeScript, Python, Java, Kotlin, or Dart server, and import shared schemas directly from GitHub repositories.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` and embeddable `Service` (works with Shelf or any HTTP server) with zero extra transport dependencies. Need HTTP/2 and full streaming? Pair with [`skir_rpc`](https://pub.dev/packages/skir_rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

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
  - mod: skir-dart-gen
    outDir: ./lib/skirout
    config: {}
```

Use the generated Dart code:

```dart
import 'package:my_app/skirout/user.dart';

void main() {
  final user = User(
    userId: 42,
    name: 'Alice',
    status: SubscriptionStatus.wrapTrial(DateTime.utc(2026, 1, 1)),
  );

  // Exhaustive pattern matching on tagged unions
  final label = switch (user.status) {
    SubscriptionStatus_unknown() => 'Unknown',
    SubscriptionStatus.free => 'Free',
    SubscriptionStatus.premium => 'Premium',
    SubscriptionStatus_trialWrapper(:final value) => 'Trial since $value',
  };

  // Serialize to rename-safe dense JSON or compact binary
  final json = User.serializer.toJsonCode(user);
  final bytes = User.serializer.toBytes(user);
  final restored = User.serializer.fromBytes(bytes);

  assert(restored == user);
}
```

## Installation

```bash
dart pub add skir_client
```

Or add to `pubspec.yaml`:

```yaml
dependencies:
  skir_client: ^1.0.20
```

Requires **Dart >= 3.5.0**.

## HTTP/2 & streaming RPCs

`skir_client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 server and streaming client (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir_rpc`](https://pub.dev/packages/skir_rpc).

## Learn more

- [Skir for Dart guide](https://skir.build/docs/dart)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Dart example repository](https://github.com/gepheum/skir-dart-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
