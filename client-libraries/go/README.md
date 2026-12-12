[![Go Reference](https://pkg.go.dev/badge/github.com/gepheum/skir-go-client.svg)](https://pkg.go.dev/github.com/gepheum/skir-go-client)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# Skir for Go (`github.com/gepheum/skir-go-client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Go, TypeScript, Python, Rust, Java, Kotlin, Dart, Swift, C++, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable Go interfaces, serializers, and type-safe RPC bindings.

## Why Skir for Go?

- **Deeply immutable models with strict ordered builders**: `User_builder()` enforces setting every field in alphabetical order at compile time so adding a field catches every call site (with `User_partialBuilder()` and `.ToBuilder()` when you want partial construction or modified copies).
- **Tagged unions with compile-time exhaustive visitors**: Skir `enum`s go beyond Go `iota` constants, supporting stateless and data-carrying variants in a single type—with both `switch status.Kind()` and a compile-time exhaustive `Visitor[T]` interface, plus an implicit `unknown` variant for forward compatibility.
- **Dense JSON, readable JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Go and other languages without a paid registry**: Keep your Go backend in lockstep with TypeScript/browser, Python, Rust, Java, Kotlin, Dart, or Swift clients, and import shared schemas directly from GitHub repositories.
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) indexed lookups (`Users_SearchByUserId(id)`) serialized identically to `[User]` on the wire, and share typed `const` values across languages.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` and embeddable `Service` (works with standard `net/http`) with zero extra transport dependencies. Need HTTP/2 and full streaming? Pair with [`github.com/gepheum/skir-go-rpc`](https://pkg.go.dev/github.com/gepheum/skir-go-rpc).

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
  - mod: skir-go-gen
    outDir: ./skirout
    config:
      goModuleName: "github.com/my-org/my-project"
```

Use the generated Go code:

```go
package main

import (
	"fmt"
	"time"

	skir "github.com/gepheum/skir-go-client"
	user "github.com/my-org/my-project/skirout/user"
)

func main() {
	// Ordered builder: all fields must be set in alphabetical order
	alice := user.User_builder().
		SetName("Alice").
		SetStatus(user.SubscriptionStatus_trialWrapper(
			time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC),
		)).
		SetUserId(42).
		Build()

	// Branch on tagged union variants (or use SubscriptionStatus_accept for compile-time exhaustiveness)
	var label string
	switch alice.Status().Kind() {
	case user.SubscriptionStatus_kind_freeConst:
		label = "Free"
	case user.SubscriptionStatus_kind_premiumConst:
		label = "Premium"
	case user.SubscriptionStatus_kind_trialWrapper:
		label = fmt.Sprintf("Trial since %v", alice.Status().UnwrapTrial())
	default:
		label = "Unknown"
	}
	fmt.Println(label)

	// Serialize to rename-safe dense JSON, readable JSON, or compact binary
	serializer := user.User_serializer()
	denseJson := serializer.ToJson(alice)
	readableJson := serializer.ToJson(alice, skir.Readable{})
	rawBytes := serializer.ToBytes(alice)
	restored, err := serializer.FromBytes(rawBytes)
	if err != nil {
		panic(err)
	}
	fmt.Println(denseJson, readableJson, restored.Name())
}
```

## Installation

```bash
go get github.com/gepheum/skir-go-client
```

## HTTP/2 & streaming RPCs

`skir-go-client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 server and streaming client built directly on Go's standard `net/http` (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`github.com/gepheum/skir-go-rpc`](https://pkg.go.dev/github.com/gepheum/skir-go-rpc).

## Learn more

- [Skir for Go guide](https://skir.build/docs/go)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Go example repository](https://github.com/gepheum/skir-go-example)
- [Skir on GitHub](https://github.com/gepheum/skir)

## License

MIT
