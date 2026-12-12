# Skir for Swift (`SkirClient`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Swift, TypeScript, Python, Go, Rust, Java, Kotlin, C++, Dart, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable Swift value types, serializers, and type-safe RPC bindings for iOS, macOS, watchOS, tvOS, and server-side Swift on Linux.

## Why Skir for Swift?

- **Deeply immutable models with strict initializers**: Generated structs have `let` fields and require every field at construction time so adding a field catches every call site at compile time—with `.partial(...)` for tests and `.copy(field: .set(...))` for non-mutating updates.
- **Tagged unions with exhaustive `switch`**: Skir `enum`s compile to native Swift `enum`s mixing stateless variants and associated-value variants in a single exhaustive `switch`—with an implicit `.unknown` case for forward compatibility.
- **Dense JSON, readable JSON & compact binary**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Apple platforms & backends**: Keep your iOS/macOS app in lockstep with a Go, Rust, TypeScript, Python, Java, Kotlin, or Swift server, and import shared `.skir` schemas directly from GitHub repositories—no paid schema registry required.
- **Built-in HTTP RPCs**: Includes a zero-third-party-dependency HTTP/1.1 `SimpleRpcClient` (`URLSession`) and embeddable `Service` (works with Vapor, Hummingbird, or any HTTP framework). Need HTTP/2 and full streaming? Pair with [`SkirRpc`](https://github.com/gepheum/skir-swift-rpc).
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
  trial: timestamp;
  premium;
}
```

Configure `skir.yml` and run `npx skir gen` (or `npx skir gen -w` for watch mode):

```yaml
generators:
  - mod: skir-swift-gen
    outDir: ./Sources/skirout
    config:
      public: false
```

Use the generated Swift code:

```swift
import Foundation
import SkirClient

let user = User_skir.User(
  userId: 42,
  name: "Alice",
  status: .trial(Date(timeIntervalSince1970: 1_767_225_600))
)

// Exhaustive pattern matching on tagged unions
let label: String
switch user.status {
case .unknown:
  label = "Unknown"
case .free:
  label = "Free"
case .premium:
  label = "Premium"
case .trial(let startedAt):
  label = "Trial since \(startedAt)"
}

// Serialize to rename-safe dense JSON, readable JSON, or compact binary
let json = User_skir.User.serializer.toJson(user)
let bytes = User_skir.User.serializer.toBytes(user)
let restored = try User_skir.User.serializer.fromBytes(bytes)

assert(restored == user)
```

## Installation

Add `skir-swift-client` to your `Package.swift` (requires **Swift >= 5.9**; macOS 12+, iOS 15+, watchOS 8+, tvOS 15+, or Linux):

```swift
dependencies: [
  .package(url: "https://github.com/gepheum/skir-swift-client", from: "0.1.0"),
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [
      .product(name: "SkirClient", package: "skir-swift-client"),
    ]
  ),
]
```

## HTTP/2 & streaming RPCs

`SkirClient` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone SwiftNIO HTTP/2 + HTTP/1.1 server and streaming client (unary, response, request, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`SkirRpc`](https://github.com/gepheum/skir-swift-rpc).

## Learn more

- [Skir for Swift guide](https://skir.build/docs/swift)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Swift example repository](https://github.com/gepheum/skir-swift-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
