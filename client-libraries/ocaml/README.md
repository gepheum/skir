# Skir for OCaml (`skir_client`)

Runtime library for [**Skir**](https://skir.build) — an open-source schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (OCaml, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, Dart, and 10 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, immutable OCaml modules, JSON and binary serializers, and type-safe RPC bindings.

## Why Skir for OCaml?

- **Immutable OCaml records & submodules**: Every `.skir` struct compiles to a submodule with an immutable record `type t`, labeled `make` constructor, `default`, and `copy` helper—working seamlessly with OCaml's native `{ x with ... }` update syntax.
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile to native OCaml variant types scoped to their submodule so you can mix stateless variants and data-carrying variants in a single `match` expression—with an implicit `Unknown` variant for forward compatibility and zero constructor collisions.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across OCaml and 19 other languages**: Keep your OCaml services in lockstep with TypeScript, Python, Go, Rust, Java, Kotlin, Swift, or Dart clients, and import shared schemas directly from GitHub repositories without a paid schema registry.
- **Built-in HTTP RPCs**: Includes zero-extra-dependency `Skir.Simple_rpc_client` and embeddable `Skir.Service` for HTTP/1.1 unary RPCs. Need HTTP/2, full streaming, TLS/mTLS, or load balancing? Pair with [`skir_rpc`](https://github.com/gepheum/skir-ocaml-rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

## Quick example

Define a schema in `skir-src/user.skir`:

```skir
struct User {
  user_id: int64;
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
  - mod: skir-ocaml-gen
    outDir: ./skirout
    config: {}
```

Use the generated OCaml code:

```ocaml
module User_skir = Skirout_user

let () =
  let user =
    User_skir.User.make
      ~user_id:42L
      ~name:"Alice"
      ~status:
        (User_skir.SubscriptionStatus.Trial
           (Skir.Timestamp.from_unix_millis 1767225600000L))
      ()
  in

  (* Exhaustive pattern matching on tagged unions *)
  let _label =
    match user.status with
    | User_skir.SubscriptionStatus.Unknown _ -> "Unknown"
    | User_skir.SubscriptionStatus.Free -> "Free"
    | User_skir.SubscriptionStatus.Premium -> "Premium"
    | User_skir.SubscriptionStatus.Trial ts ->
      "Trial since " ^ Skir.Timestamp.to_iso8601 ts
  in

  (* Serialize to rename-safe dense JSON or compact binary *)
  let serializer = User_skir.User.serializer () in
  let _json = Skir.to_dense_json_code serializer user in
  let bytes = Skir.to_bytes serializer user in
  assert (Skir.from_bytes serializer bytes = Ok user)
```

## Installation

Install `skir_client` with `opam`:

```bash
opam pin add skir_client https://github.com/gepheum/skir-ocaml-client.git -y
```

Then add `skir_client` to your `dune` file and include the `skirout` subdirectory:

```lisp
(include_subdirs unqualified)

(executable
 (name main)
 (libraries skir_client unix))
```

Requires **OCaml >= 4.14** and **Dune >= 3.0**.

## HTTP/2 & streaming RPCs

`skir_client` includes HTTP/1.1 unary RPC support (`Skir.Simple_rpc_client` and `Skir.Service`). For a standalone HTTP/2 server and streaming client (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir_rpc`](https://github.com/gepheum/skir-ocaml-rpc).

## Learn more

- [Skir for OCaml guide](https://skir.build/docs/ocaml)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full OCaml example repository](https://github.com/gepheum/skir-ocaml-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
