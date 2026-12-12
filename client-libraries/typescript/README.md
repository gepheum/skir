[![npm](https://img.shields.io/npm/v/skir-client)](https://www.npmjs.com/package/skir-client)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# Skir for TypeScript & JavaScript (`skir-client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (TypeScript, Python, Go, Rust, Java, Kotlin, Dart, Swift, C++, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable TypeScript classes, serializers, and type-safe RPC bindings for Node.js, Deno, Bun, and the browser.

## Why Skir for TypeScript?

- **Deeply immutable models with strict constructors**: `User.create({ ... })` requires every field so adding a field catches every call site at compile time, with `User.create<"partial">({ ... })` and `User.Mutable` builders when you want partial or mutable construction.
- **Tagged unions with exhaustive `switch` narrowing**: Skir `enum`s compile to discriminated unions (`status.union.kind` / `status.union.value`) mixing stateless variants and data-carrying variants—with an implicit `"UNKNOWN"` variant for forward compatibility.
- **Dense JSON, readable JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across frontend and backend without a paid registry**: Keep your browser or Node.js app in lockstep with a Go, Python, Rust, Java, Kotlin, or Dart backend, and import shared schemas directly from GitHub repositories.
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) indexed lookups (`searchUsers(id)`) serialized identically to `[User]` on the wire, and share typed `const` values across languages.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` (zero-dependency `fetch()`) and embeddable `Service` (works with Express or any HTTP server). Need HTTP/2, streaming, or browser response-streaming without Envoy? Pair with [`skir-rpc`](https://www.npmjs.com/package/skir-rpc).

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
  - mod: skir-typescript-gen
    outDir: ./skirout
    config: {}
```

Use the generated TypeScript code:

```typescript
import { Timestamp } from "skir-client";
import { SubscriptionStatus, User } from "./skirout/user.js";

const user = User.create({
  userId: 42,
  name: "Alice",
  status: SubscriptionStatus.create({
    kind: "trial",
    value: Timestamp.fromUnixMillis(Date.UTC(2026, 0, 1)),
  }),
});

// Exhaustive switch on tagged unions
function describeStatus(status: SubscriptionStatus): string {
  switch (status.union.kind) {
    case "UNKNOWN":
      return "Unknown";
    case "FREE":
      return "Free";
    case "PREMIUM":
      return "Premium";
    case "trial":
      return `Trial since ${status.union.value}`;
  }
}

// Serialize to rename-safe dense JSON, readable JSON, or compact binary
const denseJson = User.serializer.toJsonCode(user);
const readableJson = User.serializer.toJsonCode(user, "readable");
const bytes = User.serializer.toBytes(user);
const restored = User.serializer.fromBytes(bytes.toBuffer());

console.assert(restored.name === user.name);
```

## Installation

```bash
npm install skir-client
```

Works in Node.js, Deno, Bun, and modern browsers (ESM and CommonJS).

## HTTP/2 & streaming RPCs

`skir-client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 server, Node.js streaming client (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), and a zero-Node-dependency browser `fetch()` streaming client (`WebStreamingRpcClient`), see [`skir-rpc`](https://www.npmjs.com/package/skir-rpc).

## Learn more

- [Skir for TypeScript guide](https://skir.build/docs/typescript)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full TypeScript example repository](https://github.com/gepheum/skir-typescript-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
