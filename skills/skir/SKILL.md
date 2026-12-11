---
name: skir
description: Author, format, evolve, and compile Skir (.skir) data schemas, constants, and SkirRPC methods, configure skir.yml, and integrate generated code across TypeScript, Python, PHP, Ruby, Java, Kotlin, Scala, C++, C#, F#, Go, Rust, Dart, Swift, Zig, Gleam, MoonBit, OCaml, Roc, and Elixir. Use whenever working with .skir files, skir.yml, skir-snapshot.json, skirout directories, npx skir, or SkirRPC services.
---

# Skir

Skir is a declarative schema language for data types, constants, and RPC methods. You write `.skir` files in `skir-src/` and compile them with `npx skir gen` into deeply immutable, type-safe native code (`skirout/`) for 20 languages.

Full documentation for LLMs: `https://skir.build/llms.txt` (single-file bundle: `https://skir.build/llms-full.txt`).

## Project layout

- `skir.yml`: Project configuration at the project root (`generators`, `dependencies`, `githubTokenEnvVar`).
- `skir-src/`: Directory containing `.skir` schema files (may use subdirectories).
- `skirout/`: Generated output directories (every `outDir` in `skir.yml` **must** end with `/skirout`). **Never edit files inside `skirout/` by hand** — they are overwritten by `npx skir gen`.
- `skir-snapshot.json`: Optional schema snapshot committed to git for automated breaking-change detection via `npx skir snapshot`.
- `skir-external/`: Downloaded GitHub schema dependencies (add to `.gitignore`).

## CLI workflow

Always run `npx skir format` and `npx skir gen` after editing `.skir` files or `skir.yml`:

```bash
npx skir init                # Scaffold skir.yml and skir-src/hello_world.skir
npx skir gen                 # Compile .skir files and generate code (--watch / -w)
npx skir format              # Auto-format all .skir files and resolve `?` stable IDs (--ci to check only)
npx skir snapshot            # Verify no breaking changes against skir-snapshot.json and update it
npx skir snapshot --dry-run  # Check for breaking changes without updating skir-snapshot.json
npx skir snapshot --ci       # CI check: fail if breaking changes exist or snapshot is out of date
npx skir snapshot --view     # Display the last snapshot
```

Pass `--root <dir>` (or `-r <dir>`) to any command if `skir.yml` is not in the current working directory.

## `skir.yml` configuration

```yaml
generators:
  - mod: skir-typescript-gen
    outDir: ./src/skirout
    config: {}
  - mod: skir-python-gen
    outDir: ./backend/src/skirout
    config: {}

# Optional: import .skir files directly from GitHub repositories by tag
dependencies:
  "@gepheum/skir-fantasy-game-example": v1.0.2

# Optional: env var holding a GitHub PAT when dependencies include private repos
githubTokenEnvVar: MY_GITHUB_TOKEN
```

Note: `outDir` can be a single string or an array of strings (all ending with `/skirout`).

### Built-in generators, config options & runtime packages

| Language | `mod` in `skir.yml` | `config` options | Runtime dependency | Streaming RPC package (`RpcServer` / `StreamingRpcClient`) | Language guide |
| --- | --- | --- | --- | --- | --- |
| TypeScript | `skir-typescript-gen` | `importPathExtension?: "" \| ".js"` (default `".js"`), `clientModulePath?: string` | `npm i skir-client` | `npm i skir-rpc` (includes `skir-rpc/web` for browser/Edge) | `https://skir.build/docs/typescript.md` |
| Python | `skir-python-gen` | `packagePrefix?: string` (e.g. `"my_pkg."`) | `pip install skir-client` | `pip install skir-rpc` | `https://skir.build/docs/python.md` |
| PHP | `skir-php-gen` | `namespacePrefix?: string` (e.g. `"MyApp\\\\"`) | `composer require gepheum/skir-client` + `classmap: ["skirout/"]` | `composer require gepheum/skir-rpc` | `https://skir.build/docs/php.md` |
| Ruby | `skir-ruby-gen` | `modulePrefix?: string` (e.g. `"MyApp::"`) | `gem install skir-client` | `gem install skir-rpc` | `https://skir.build/docs/ruby.md` |
| Java | `skir-java-gen` | `packagePrefix?: string` (e.g. `"com.myproject."`) | `build.skir:skir-client:latest.release` | `build.skir:skir-rpc:latest.release` | `https://skir.build/docs/java.md` |
| Kotlin | `skir-kotlin-gen` | `packagePrefix?: string` (e.g. `"com.myproject."`) | `build.skir:skir-client:latest.release` | `build.skir:skir-rpc:latest.release` | `https://skir.build/docs/kotlin.md` |
| Scala | `skir-scala-gen` | `packagePrefix?: string` (e.g. `"com.myproject."`) | `build.skir:skir-client:latest.release` | `build.skir:skir-rpc:latest.release` | `https://skir.build/docs/scala.md` |
| C++ | `skir-cc-gen` | `writeGoogleTestHeaders?: boolean` | CMake `FetchContent` from `gepheum/skir-cc-gen` (`client` subdir) + `absl` | `client-libraries/cc-rpc` (`skir-rpc` CMake target + `libnghttp2`) | `https://skir.build/docs/cpp.md` |
| C# | `skir-csharp-gen` | `{}` | `dotnet add package skir_client` | `dotnet add package skir_rpc` | `https://skir.build/docs/csharp.md` |
| F# | `skir-fsharp-gen` | `{}` | `dotnet add package skir_client` (plus `<Compile Include="skirout/Skirout.fs" />` in `.fsproj`) | `dotnet add package skir_rpc` | `https://skir.build/docs/fsharp.md` |
| Go | `skir-go-gen` | `goModuleName: string` (**required**, must match `go.mod`) | `go get github.com/gepheum/skir-go-client` | `go get github.com/gepheum/skir-go-rpc` | `https://skir.build/docs/go.md` |
| Rust | `skir-rust-gen` | `{}` | `cargo add skir-client` (plus `src/skirout.rs` with `pub mod base;`) | `cargo add skir-rpc` | `https://skir.build/docs/rust.md` |
| Dart | `skir-dart-gen` | `importUriPrefix?: string` | `dart pub add skir_client` | `dart pub add skir_rpc` | `https://skir.build/docs/dart.md` |
| Swift | `skir-swift-gen` | `public?: boolean` (default `false`) | SwiftPM `https://github.com/gepheum/skir-swift-client` (`SkirClient`) | SwiftPM `https://github.com/gepheum/skir-swift-rpc` (`SkirRpc`) | `https://skir.build/docs/swift.md` |
| Zig | `skir-zig-gen` | `{}` | `zig fetch` `https://github.com/gepheum/skir-zig-client` (`skir_client`) | `zig fetch` `https://github.com/gepheum/skir-zig-rpc` (`skir_rpc`) | `https://skir.build/docs/zig.md` |
| Gleam | `skir-gleam-gen` | `importPathToSkirout?: string` (default `"skirout"`) | `gleam add skir_client` | `gleam add skir_gleam_rpc` | `https://skir.build/docs/gleam.md` |
| MoonBit | `skir-moonbit-gen` | `{}` | `moon add gepheum/skir-client` | `moon add gepheum/skir-rpc` | `https://skir.build/docs/moonbit.md` |
| OCaml | `skir-ocaml-gen` | `{}` | `skir_client` (`Skir` module via Dune `(include_subdirs unqualified)`) | `skir_rpc` (Dune/opam) | `https://skir.build/docs/ocaml.md` |
| Roc | `skir-roc-gen` | `{}` | `skir` bundle from `https://github.com/gepheum/skir-roc-client/releases` | `skir_rpc` bundle from `https://github.com/gepheum/skir-roc-rpc/releases` | `https://skir.build/docs/roc.md` |
| Elixir | `skir-elixir-gen` | `namespace?: string` (default `"Skir.Generated"`) | `{:skir_elixir, "~> 1.0"}` | `{:skir_elixir_rpc, "~> 1.0"}` | `https://skir.build/docs/elixir.md` |

## `.skir` schema language syntax

```skir
import { Quest } from "@gepheum/skir-fantasy-game-example/fantasy_game.skir";
import { Address } from "common/address.skir";
import * as billing from "billing.skir";

/// A registered user in the system.
/// See [UserRegistry.users] for lookup by [user_id].
struct User(500996846) {
  user_id: int64;
  name: string;
  removed;
  quote: string;

  struct Pet {
    name: string;
    height_in_meters: float32;
    picture: string;
  }
  pets: [Pet];

  subscription_status: SubscriptionStatus;
  email: string?;
}

enum SubscriptionStatus {
  free;
  premium;
  trial: struct {
    start_time: timestamp;
  };
}

struct UserRegistry {
  /// O(1) lookup by user_id in generated code.
  users: [User|user_id];
}

const TARZAN: User = {
  user_id: 123,
  name: "Tarzan",
  quote: "AAAAaAaAaAyAAAAaAaAaAyAAAAaAaAaA",
  pets: [
    {
      name: "Cheeta",
      height_in_meters: 1.67,
      picture: "🐒",
    },
  ],
  subscription_status: {
    kind: "trial",
    value: {
      start_time: "2025-04-02T11:13:29Z",
    },
  },
  email: null,
};

/// Returns the user with the given ID.
method GetUser(
  struct {
    user_id: int64;
  }
): enum {
  ok: User;
  not_found;
} = ?;

/// Streams user activity events (server streaming).
method WatchUsers(struct { include_existing: bool; }): stream User = ?;
```

### Data types

- **Primitives**:
  - `bool` (default `false`)
  - `int32` (signed 32-bit int, default `0`)
  - `int64` (signed 64-bit int, default `0` — serialized as string in JSON when outside JS safe integer range)
  - `hash64` (unsigned 64-bit int, default `0` — use for hashes/IDs; use `int64` for counts)
  - `float32`, `float64` (IEEE floats, default `0.0`; supports `"NaN"`, `"Infinity"`, `"-Infinity"`)
  - `string` (UTF-8 string, default `""`)
  - `bytes` (byte sequence, default empty; `"hex:..."` in `.skir` constants, Base64 in dense JSON)
  - `timestamp` (instant in time as Unix epoch milliseconds, default epoch `0`; ISO-8601 string in `.skir` constants)
- **Arrays**: `[T]` (default `[]`).
- **Keyed arrays**: `[Item|key_field]` or chained `[Item|a.b.c]`. `Item` must be a struct, and the key must be a primitive or an enum (for enum keys, append `.kind`: `[Item|weekday.kind]`). Generates O(1) hash-indexed lookup methods on the array.
- **Optionals**: `T?` (either `T` or `null`, default `null`).

### Records (`struct` and `enum`)

- **Naming conventions**:
  - Record (`struct`/`enum`) and `method` names: `PascalCase`.
  - Struct fields and enum variants (both constant and wrapper variants): `snake_case`.
  - Constants (`const`): `UPPER_SNAKE_CASE`.
- **Field & variant numbering**:
  - Implicit numbering is recommended: struct fields are 0-based (`0, 1, 2, ...`); enum variants are 1-based (`1, 2, ...`, because `0` is reserved for the implicit `unknown` variant present on every enum).
  - Explicit numbering is also supported (`field_name: type = 0;`), cannot mix implicit and explicit in the same record.
  - When deleting a field or variant, replace it with `removed;` (implicit) or `removed 2..4, 6;` (explicit) so its number is never reused.
- **Nested & inline records**:
  - Records can be nested inside a `struct` or `enum` and referenced with dot notation (`User.Pet`).
  - Inline record shorthand: `field_name: struct { ... }` or `variant_name: struct { ... }` or `field_name: enum { ... }` automatically defines a nested record named `PascalCase(field_name)`.
  - **Restriction**: Inline records **cannot** be wrapped in an array or optional (`[struct { ... }]` and `struct { ... }?` are syntax errors — define a named nested record instead).
- **Recursive records**:
  - Records can reference themselves directly or indirectly (for example, `struct Folder { name: string; entries: [Entry]; }` with `enum Entry { file: string; folder: Folder; }`).
  - Recursive cycles through a `struct` must pass through an optional (`?`), an array (`[]`), or an `enum`; direct or mutual non-optional struct cycles (e.g. `struct Foo { foo: Foo; }`) are compile-time errors.
- **Stable identifiers**:
  - Top-level persisted records can have a stable ID in parentheses: `struct User(500996846) { ... }` or `struct User(?) { ... }`.
  - Every `method` **must** have a stable numeric ID: `method Foo(Req): Resp = 12345;` or `= ?;`.
  - Add `stream` before the request type, response type, or both to define client-streaming (`stream Req`), response-streaming (`stream Resp`), or bidirectional-streaming (`stream Req -> stream Resp`) RPCs.
  - **Tip**: Always write `?` for new record or method IDs and run `npx skir format` — the formatter replaces `?` with a random unique 32-bit integer automatically.
- **Doc comments**:
  - Use `///` before records, fields, variants, methods, or constants.
  - Reference other schema symbols in square brackets (`/// See [User.name] or [user_id].`). The compiler validates all `[...]` references at build time.

### Constants (`const`)

- JSON-like syntax with unquoted object keys, trailing commas allowed, single or double quotes for strings, `"hex:..."` for `bytes`, and ISO-8601 strings for `timestamp`.
- Enum constant variants are written as strings (`"free"` or `"FREE"`).
- Enum wrapper variants are written as `{ kind: "trial", value: ... }`.
- Full struct literal `{ ... }` requires all fields; partial struct literal `{| ... |}` initializes omitted fields to their default values.

## Serialization formats

Every generated struct and enum exposes a serializer supporting 3 formats:

1. **Dense JSON** (default, **recommended for storage and network**): Structs are encoded as positional JSON arrays indexed by field number (`[42, "John"]`), and enums as variant numbers or `[number, value]` pairs. Compact and **safe across field/variant/type renames**.
2. **Readable JSON** (**debugging only — never persist**): Formatted JSON objects with field names. Breaks if fields are renamed.
3. **Binary**: Compact binary wire format, also rename-safe and compatible across all languages.

Deserializers automatically accept both dense and readable JSON. When round-tripping data through older services, pass the `keep-unrecognized-values` option during deserialization (only for trusted inputs) so unknown future fields are preserved.

## Schema evolution rules

- **Safe changes** (backward & forward compatible):
  - Adding fields to the end of a struct (or with a new explicit number).
  - Adding variants to the end of an enum (or with a new explicit number).
  - Renaming any struct, enum, field, variant, method, or `.skir` file.
  - Removing a field or variant by marking its slot `removed;`.
  - Converting a constant enum variant (`error;`) into a wrapper variant (`error: string;`).
  - Adding, changing, or removing the `|key` on a keyed array `[T|key]`.
  - Widening types: `int32` → `int64`, `float32` ↔ `float64`, `bool` → `int32`/`int64`/`hash64`.
- **Breaking changes** (caught by `npx skir snapshot --dry-run`):
  - Reordering fields/variants with implicit numbering, or changing explicit numbers.
  - Deleting a field/variant without `removed;`, or reusing a removed number.
  - Converting a wrapper enum variant into a constant variant.
  - Changing a method's `= <id>` number.

## SkirRPC

SkirRPC lets you choose between running a standalone HTTP/2 server or embedding a unary dispatcher inside an existing HTTP framework—and clients call both identically:

- **Server models**:
  - **Standalone `RpcServer`** (in each language's `-rpc` package): Single-port HTTP/2 (`h2` TLS/mTLS or cleartext `h2c`) and HTTP/1.1 server supporting all 4 streaming modes, Skir binary framing on HTTP/2 + automatic JSON fallback on HTTP/1.1, compression, interceptors, health checks (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`), graceful `GOAWAY` draining, and RPC Studio.
  - **Embedded `Service`** (in the core client package): Zero extra transport dependencies; mounts unary HTTP/1.1 JSON RPCs directly inside Express, FastAPI, Spring Boot, Ktor, Axum, `net/http`, Shelf, Vapor, or serverless handlers.
- **Client ladder**:
  - `SimpleRpcClient` (core package): Zero-dependency HTTP/1.1 unary client compatible with **both** `Service` and `RpcServer` (replaces deprecated `ServiceClient`).
  - `StreamingRpcClient` (`-rpc` package): Multiplexed HTTP/2 client for `RpcServer` supporting all 4 streaming modes, `dns:///` load balancing, retries, keepalives, compression, TLS/mTLS, and interceptors.
  - `WebStreamingRpcClient` (`skir-rpc/web` in TypeScript): Browser/Edge `fetch()` unary and response-streaming client directly against `RpcServer` without Envoy or a gRPC-Web proxy.
- **Errors, deadlines & safe defaults**:
  - `RpcError` (or `RpcException` on JVM) carries 16 canonical status codes and an optional `detail` string (which can hold JSON serialized from a Skir type). Unexpected server exceptions are masked by default (`canSendUnknownErrorMessage`).
  - Deadlines and client cancellations propagate cleanly via `parentContext`.
  - Safe defaults: `maxNestingDepth` (`128`), `maxReceiveMessageBytes` (`4 MiB` with decompression-bomb protection), and `exposeSchema` (default `true`; set `false` to disable `?studio` and `?list`).
- **Tooling**: Built-in RPC Studio (`?studio`) for interactive browser testing and schema browsing, plus plain JSON `curl` for unary inspection. Full guide: `https://skir.build/docs/skirrpc.md`.

## Schema design best practices

1. **Wrap in a struct for extensibility**:
   - Wrap array elements (`[Tag]` where `struct Tag { value: string; }` instead of `[string]`) if metadata might be attached later.
   - Always use inline structs (or named structs/enums) for `method` requests and responses (`method GetUser(struct { user_id: int64; }): ...`) rather than bare primitives so you can add fields later without breaking callers.
2. **Model expected outcomes in the method response**: Use an `enum` response (`enum { ok: Product; not_found; invalid_id: string; }`) for domain outcomes instead of relying on HTTP transport errors.
3. **Use `timestamp` for instants** and encode units in numeric duration/quantity field names (`timeout_millis: int64`, `height_in_meters: float32`).
4. **Don't overuse `T?`**: When the zero/empty default (`""`, `0`, `[]`) suffices for "not set", prefer a non-optional field.
5. **Keep nested type names short**: Inside `UserHistory`, name the nested struct `Action` (`UserHistory.Action`), not `HistoricalUserAction`.
