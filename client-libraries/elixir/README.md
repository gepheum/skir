# Skir for Elixir (`skir_elixir`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Elixir, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Dart, Gleam, and 10 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, immutable Elixir structs with typespecs, serializers, and type-safe RPC bindings running natively on the BEAM.

## Why Skir for Elixir?

- **Immutable structs with strict constructors**: Generated structs expose `new/1` (requiring every field and raising on missing or unknown keys) so adding a field catches incomplete call sites immediately — plus `partial/1` and `default/0` when you want zero-value defaults.
- **Tagged unions with idiomatic pattern matching**: Skir `enum`s compile to atoms (`:free`, `:premium`) and `{:variant, payload}` tuples so you can mix stateless variants and data-carrying variants in a single `case` expression — with an implicit `:unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary — with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Elixir and your stack**: Keep your Elixir/Phoenix services in lockstep with TypeScript, Python, Go, Rust, Swift, Dart, or Gleam services, and import shared `.skir` schemas directly from GitHub repositories without a paid registry.
- **Built-in HTTP RPCs**: Includes `Skir.SimpleRpcClient` (using OTP `:httpc`) and embeddable `Skir.Service` (plugs straight into Plug/Phoenix/Bandit) with zero third-party runtime dependencies. Need HTTP/2 and full streaming? Pair with [`skir_elixir_rpc`](https://hex.pm/packages/skir_elixir_rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for generated `index_users/1` O(1) map lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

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
  - mod: skir-elixir-gen
    outDir: ./lib/skirout
    config: {}
```

Use the generated Elixir code:

```elixir
alias Skir.Generated.UserSkir.User

started_ms = ~U[2026-01-01 00:00:00Z] |> DateTime.to_unix(:millisecond)

user =
  User.new(
    user_id: 42,
    name: "Alice",
    status: {:trial, started_ms}
  )

# Pattern matching on tagged unions
_label =
  case user.status do
    :free -> "Free"
    :premium -> "Premium"
    {:trial, ms} -> "Trial since #{ms}"
    :unknown -> "Unknown"
    {:unknown, _metadata} -> "Unknown"
  end

# Serialize to rename-safe dense JSON or compact binary
_json = User.encode_json!(user)
bytes = User.encode!(user)
^user = User.decode!(bytes)
```

## Installation

Add `skir_elixir` to your `mix.exs` dependencies:

```elixir
def deps do
  [
    {:skir_elixir, "~> 1.0.7"}
  ]
end
```

Requires **Elixir >= 1.18** and **Erlang/OTP >= 27**.

## HTTP/2 & streaming RPCs

`skir_elixir` includes HTTP/1.1 unary RPC support (`Skir.SimpleRpcClient` and `Skir.Service`). For a standalone pure-Elixir HTTP/2 server and streaming client (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio — with zero third-party runtime dependencies), see [`skir_elixir_rpc`](https://hex.pm/packages/skir_elixir_rpc).

## Learn more

- [Skir for Elixir guide](https://skir.build/docs/elixir)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Elixir example repository](https://github.com/gepheum/skir-elixir-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
