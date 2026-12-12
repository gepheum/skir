[![Gem Version](https://img.shields.io/gem/v/skir-client)](https://rubygems.org/gems/skir-client)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# Skir for Ruby (`skir-client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Ruby, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable Ruby classes with `# typed: strict` [Sorbet](https://sorbet.org) signatures, serializers, and type-safe RPC bindings.

## Why Skir for Ruby?

- **Deeply immutable models with strict constructors**: Generated structs are deeply frozen and require every field as a keyword argument at construction time so adding a field catches every call site—with `.partial(...)`, `.replace(...)`, and `::Mutable` builders when you want mutability.
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile to Ruby classes with a Sorbet `Kind < T::Enum` (`T.absurd` exhaustiveness) and Ruby 3 `case ... in` structural pattern matching, mixing stateless variants and data-carrying variants—with an implicit `UNKNOWN` variant for forward compatibility.
- **Dense JSON, readable JSON & compact binary**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across 20 languages via GitHub**: Keep your Ruby/Rails backend in lockstep with TypeScript, Python, Go, Rust, Swift, or Java/Kotlin services and import shared `.skir` schemas directly from GitHub repositories—no paid schema registry required.
- **Built-in HTTP RPCs**: Includes a zero-extra-transport-dependency HTTP/1.1 `Skir::SimpleRpcClient` (`Net::HTTP`) and embeddable `Skir::Service` (works with Rails, Sinatra, Rack, or WEBrick). Need HTTP/2 and full streaming? Pair with [`skir-rpc`](https://rubygems.org/gems/skir-rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) `find` / `find_or_default` lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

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
  - mod: skir-ruby-gen
    outDir: ./lib/skirout
    config: {}
```

Use the generated Ruby code:

```ruby
require_relative "skirout/user_skir"

User = Skirout::UserSkir::User
SubscriptionStatus = Skirout::UserSkir::SubscriptionStatus

user = User.new(
  user_id: 42,
  name: "Alice",
  status: SubscriptionStatus.wrap_trial(Time.utc(2026, 1, 1))
)

# Exhaustive pattern matching on tagged unions
label = case user.status.kind
when SubscriptionStatus::Kind::UNKNOWN
  "Unknown"
when SubscriptionStatus::Kind::FREE
  "Free"
when SubscriptionStatus::Kind::PREMIUM
  "Premium"
when SubscriptionStatus::Kind::TRIAL
  "Trial since #{user.status.as_trial}"
end

# Serialize to rename-safe dense JSON, readable JSON, or compact binary
json = User.serializer.to_json_code(user)
bytes = User.serializer.to_bytes(user)
restored = User.serializer.from_bytes(bytes)

raise unless restored == user
```

## Installation

```bash
gem install skir-client
```

Or add to your `Gemfile`:

```ruby
gem "skir-client", "~> 0.1.18"
```

Requires **Ruby >= 3.1**.

## HTTP/2 & streaming RPCs

`skir-client` includes HTTP/1.1 unary RPC support (`Skir::SimpleRpcClient` and `Skir::Service`). For a standalone HTTP/2 + HTTP/1.1 server and multiplexed streaming client (unary, response, request, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir-rpc`](https://rubygems.org/gems/skir-rpc).

## Learn more

- [Skir for Ruby guide](https://skir.build/docs/ruby)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Ruby example repository](https://github.com/gepheum/skir-ruby-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
