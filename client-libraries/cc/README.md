# Skir for C++ (`skir-cc-client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (C++, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Zig, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic C++17 structs, tagged unions, serializers, static & dynamic reflection, GoogleTest matchers, and type-safe RPC bindings.

## Why Skir for C++?

- **Idiomatic, zero-overhead native structs**: Generated types are plain C++17 structs with designated-initializer support and `Struct::whole` compile-time completeness checks so adding a field catches every call site at compile time—plus Abseil-compatible equality and hashing (`absl::flat_hash_set` / `absl::flat_hash_map`).
- **Tagged unions with exhaustive switches & visitors**: Skir `enum`s compile to type-safe tagged unions mixing stateless variants and data-carrying variants, supporting exhaustive `switch (x.kind())` and `.visit(...)`—with an implicit `kUnknown` variant for forward compatibility.
- **Dense JSON, readable JSON & compact binary**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary via `skir::ToDenseJson`, `skir::ToReadableJson`, `skir::ToBytes`, and `skir::Parse<T>()`—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across 20 languages via GitHub**: Keep C++ services in lockstep with TypeScript, Python, Go, Rust, Swift, or Java/Kotlin clients and import shared `.skir` schemas directly from GitHub repositories—no paid schema registry required.
- **Built-in HTTP RPCs**: Includes a framework-agnostic HTTP/1.1 `Service` and zero-networking-dependency `SimpleRpcClient` (Abseil only). Need HTTP/2 and full streaming? Pair with [`skir-cc-rpc`](https://github.com/gepheum/skir-cc-rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for `skir::keyed_items` O(1) hash lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.
- **Static reflection & GoogleTest matchers**: Inspect and transform generated types generically at compile time, and write expressive assertions with `StructIs<T>` and generated enum matchers.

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
  - mod: skir-cc-gen
    outDir: ./src/skirout
    config:
      writeGoogleTestHeaders: true
```

Use the generated C++17 code:

```cpp
#include <cassert>
#include <iostream>
#include <string>

#include "absl/time/time.h"
#include "skirout/user.h"

using ::skirout_user::SubscriptionStatus;
using ::skirout_user::User;

int main() {
  // User::whole enforces initializing every field at compile time (alphabetical order)
  User user = User::whole{
      .name = "Alice",
      .status = SubscriptionStatus::wrap_trial(absl::FromUnixSeconds(1767225600)),
      .user_id = 42,
  };

  // Exhaustive switch on tagged unions
  switch (user.status.kind()) {
    case SubscriptionStatus::kind_type::kUnknown:
      std::cout << "Unknown\n";
      break;
    case SubscriptionStatus::kind_type::kFreeConst:
      std::cout << "Free\n";
      break;
    case SubscriptionStatus::kind_type::kPremiumConst:
      std::cout << "Premium\n";
      break;
    case SubscriptionStatus::kind_type::kTrialWrapper:
      std::cout << "Trial since " << user.status.as_trial() << "\n";
      break;
  }

  // Serialize to rename-safe dense JSON, readable JSON, or compact binary
  std::string json = skir::ToDenseJson(user);
  skir::ByteString bytes = skir::ToBytes(user);
  absl::StatusOr<User> restored = skir::Parse<User>(bytes.as_string());

  assert(restored.ok() && *restored == user);
}
```

## Installation

Add `skir-cc-client` to your `CMakeLists.txt` with `FetchContent` (requires **C++17** and CMake **>= 3.20**; Abseil is linked if already present or fetched automatically):

```cmake
include(FetchContent)

FetchContent_Declare(
  skir-client
  GIT_REPOSITORY https://github.com/gepheum/skir-cc-client.git
  GIT_TAG        main  # Or pin a release tag such as v0.1.0
)
FetchContent_MakeAvailable(skir-client)

target_link_libraries(my_app PRIVATE skir)
```

For GoogleTest matchers, link `skir_testing` into your test targets.

## HTTP/2 & streaming RPCs

`skir-cc-client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and embeddable `Service`). For a standalone HTTP/2 + HTTP/1.1 server and multiplexed streaming client (unary, response, request, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir-cc-rpc`](https://github.com/gepheum/skir-cc-rpc).

## Learn more

- [Skir for C++ guide](https://skir.build/docs/cpp)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full C++ example repository](https://github.com/gepheum/skir-cc-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
