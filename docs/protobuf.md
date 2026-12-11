# Skir vs Protobuf

Skir shares the core goals of [Protocol Buffers](https://protobuf.dev/) and [gRPC](https://grpc.io/): language-agnostic schemas, compact binary serialization, backward-compatible schema evolution, and multiplexed HTTP/2 streaming.

This comparison assumes a modern Protobuf setup using [Buf](https://buf.build/), which already addresses much of `protoc`'s original workflow friction with a single CLI and YAML configuration. The differences below focus on what remains—in the schema language, generated code, serialization formats, dependency model, and RPC stack.

## At a glance

| Area | Protocol Buffers (with Buf) / gRPC | Skir / SkirRPC |
| --- | --- | --- |
| Polymorphism | Separate `enum` (stateless) and `oneof` (stateful) | Unified tagged union `enum` with implicit `unknown` variant |
| Struct construction | Omitted fields silently take default values | Compile-time error on omitted fields (`.partial()` opt-out) |
| Mutability | Mutable types in Python, Go, C++, C#, JS/TS | Immutable types everywhere except C++ and Zig |
| Associative containers | `map<K, V>` (key is often repeated inside `V`) | Keyed arrays (`[User\|id]`, serialized as a plain array on the wire with O(1) lookup by key) |
| Schema constants | Not supported | Cross-language `const` values compiled into native code |
| Serialization | Binary + readable JSON (field-name-based, not rename-safe) | Dense JSON (rename-safe), readable JSON, and binary |
| Breaking-change checks | `buf breaking` (renaming a type is a breaking change) | `npx skir snapshot` (types can be renamed freely via stable numeric IDs) |
| Dependencies | Buf Schema Registry (paid for private schemas beyond a small free tier) | Direct GitHub imports (public or private repos, no registry fees) |
| Watch mode | Not built in (requires an external file watcher) | Built in (`npx skir gen --watch`) |
| RPC hosting | Dedicated gRPC server | Standalone HTTP/2 server (`RpcServer`) or embedded `Service` in any HTTP framework |
| Browser clients | Requires Envoy or gRPC-Web proxy | Direct `fetch()` via lightweight client (unary + response streaming) |
| RPC debugging | Requires `grpcurl` / `grpcui` + server reflection | Plain JSON `curl` on the same port + built-in `?studio` UI |

## Schema language and generated code

### Tagged unions instead of `enum` + `oneof`

Protobuf separates stateless variants (`enum`) from stateful variants (`oneof`). Mixing the two in one type forces awkward workarounds:

```protobuf [Protobuf]
// poker.proto

message PokerAction {
  enum Enum {
    POKER_ACTION_UNSPECIFIED = 0;
    CHECK = 1;
    BET = 2;
    CALL = 3;
    FOLD = 4;
    RAISE = 5;
  }
  Enum action = 1;
  // Only meaningful when action is BET or RAISE
  int32 amount = 2;
}
```

Skir unifies both into a tagged union (`enum`). A single type can freely mix constant variants and data-carrying variants, and generated code maps to exhaustive pattern matching or discriminated unions in each target language:

```skir [Skir]
enum PokerAction {
  check;           // Constant variant
  bet: int32;      // Wrapper variant (holds the amount)
  fold;
  call;
  raise: int32;
}
```

Every Skir `enum` also has an implicit `unknown` variant at index `0`. You never have to write `*_UNSPECIFIED = 0` boilerplate (as required by the [Protobuf Style Guide](https://protobuf.dev/programming-guides/style/)): `unknown` automatically serves as the default value and captures unrecognized variants deserialized from newer schemas.

### Compile-time enforcement of struct fields

Protobuf and Skir make opposite bets on what should happen when you add a field to a record:

- **Protobuf**: Adding a field never breaks existing construction sites. Any call site you forget to update silently leaves the new field at its default value (`0`, `""`, `false`).
- **Skir**: Adding a field produces a compile-time error at every construction site that does not specify it. When you add a field to a struct, you usually want to audit every place that constructs one; strict constructors make the compiler find those sites for you.

```python [Protobuf]
# Adding 'email' to User does not break this code;
# email silently defaults to "".
user = User()
user.id = 123
user.name = "Alice"
```

```python [Skir]
# Static type checkers report an error if 'email' is added to User
# and this call site is not updated.
user = User(
    id=123,
    name="Alice",
)
```

When you intentionally want default values—such as in unit test fixtures—Skir generates an explicit `.partial(...)` constructor:

```python [Skir (explicit opt-out)]
user = User.partial(
    id=123,
    # omitted fields take their default values
)
```

When deserializing older payloads that do not contain the new field, both Protobuf and Skir assign the field's default value.

### Immutable generated types

Protobuf generates mutable types in Python, Go, C++, C#, JavaScript/TypeScript, and several other languages, making accidental mutation across call boundaries easy.

Skir generates deeply immutable types everywhere except C++ and Zig. In languages where mutability is also useful when assembling objects (such as TypeScript and Python), Skir generates both an immutable type and a separate mutable builder/class with explicit conversions between them.

### Keyed arrays instead of `map<K, V>`

Proto3 introduced `map<K, V>` to avoid linear scans over repeated fields, but in practice the lookup key is usually already a field on the value:

```protobuf [Protobuf]
message User {
  string id = 1;
  string name = 2;
}

message UserRegistry {
  // 'id' is stored both as the map key and inside User
  map<string, User> users = 1;
}
```

This duplicates the key on the wire and leaves it to application code to keep the map key consistent with `user.id`.

Skir replaces `map` with **keyed arrays**, specifying which field of the element type indexes the array:

```skir [Skir]
struct User {
  id: string;
  name: string;
}

struct UserRegistry {
  // Serialized as a plain array; indexed by 'id' in generated code
  users: [User|id];
}
```

On the wire, `users` is a regular array with no duplicated keys. In generated code, Skir provides O(1) lookup methods keyed by `id`.

### Cross-language constants

Protobuf has no mechanism for sharing typed data values across languages. Skir lets you declare `const` values—primitives, structs, enums, and arrays—directly in `.skir` files and compiles them into native constants in every target language:

```skir [config.skir]
struct Config {
  timeout_ms: int32;
  retries: int32;
  supported_locales: [string];
}

const DEFAULT_CONFIG: Config = {
  timeout_ms = 5000,
  retries = 3,
  supported_locales = ["en-US", "ja-JP", "fr-FR"],
};
```

Frontend and backend services import `DEFAULT_CONFIG` directly from generated code without parsing runtime config files.

## Serialization formats

Protobuf provides two formats: **Binary** and **Proto3 JSON**. Proto3 JSON uses field names, which makes it human-readable but unsafe for storage or long-lived APIs: renaming a field breaks compatibility with previously written JSON.

Skir provides three formats:

- **Dense JSON** (default): Structs serialize as positional JSON arrays (`[val1, val2]`) indexed by field number rather than field name. It stays close to binary in size, remains safe when fields are renamed, and works directly with JSON databases (such as PostgreSQL `JSONB`), logs, and standard JSON tooling.
- **Readable JSON**: Uses field names, like Proto3 JSON. Intended for debugging, tests, and human-authored input rather than long-term persistence.
- **Binary**: Compact binary format comparable to Protobuf binary, used automatically by SkirRPC over HTTP/2 and available anywhere byte size or throughput matters most.

Skir can also serialize **schemas themselves** as JSON type descriptors. That makes generic schema-aware tooling straightforward: for example, the [Skir converter](https://skir.build/converter.html) loads a schema from a type descriptor or a GitHub URL and converts payloads between dense JSON, readable JSON, and binary.

<HoverVideo src="/skir-converter-github.mp4" />

## Schema evolution

Both [`buf breaking`](https://buf.build/docs/breaking/) and `npx skir snapshot` automate breaking-change detection in CI so unsafe schema edits (such as reusing a removed field number or making an incompatible type change) are caught before merge.

The difference is how they track type identity:

- **`buf breaking`** identifies types by their fully-qualified name. Renaming a message or moving it to another package is treated as deleting the old type and creating a new one, breaking its compatibility history.
- **`npx skir snapshot`** lets you attach a [stable numeric identifier](/docs/schema-evolution#tracked-types-and-stable-identifiers) to top-level types. Because the snapshot tool tracks types by that internal number rather than their name, you can rename or reorganize types freely without losing compatibility tracking—and every nested type they reference is tracked automatically.

Two smaller schema-level differences are also worth noting:

- **Sequential field numbers**: Skir numbers struct fields sequentially starting from `0` (with explicit `removed;` placeholders for deleted fields), rather than Protobuf's sparse 1-based numbering. Dense positional indexing is what makes Dense JSON compact without repeating field tags.
- **Compile-time safe recursion**: Skir allows recursive types through optionals (`Node?`), arrays (`[Node]`), and tagged unions, but rejects direct self-referential struct fields (`struct Foo { foo: Foo; }`) at compile time so a default value can never recurse infinitely.

## Workflow and dependencies

### Direct GitHub imports instead of a paid registry

Buf solves Protobuf's lack of a package manager through the Buf Schema Registry (BSR)—a separate hosted service with its own authentication and publishing workflow. Public modules are free, but private schemas beyond a small free tier require a paid subscription (billed per private type per month).

Skir imports schemas directly from GitHub repositories (similar to Go and Swift):

1. Declare dependencies in `skir.yml`, pointing to any public or private GitHub repository and a tag or ref.
2. Import symbols explicitly: `import { User } from "@my-org/common-types/user.skir";`
3. Run `npx skir gen`.

Skir downloads, caches, and resolves external repositories automatically using your existing GitHub access—public or private, with no separate registry to operate or pay for.

### Built-in watch mode

`buf generate` does not include a built-in watch mode, so automatic regeneration on save requires wiring up an external file watcher (such as `watchexec` or `nodemon`).

Skir includes watch mode out of the box: run `npx skir gen --watch` and generated code updates automatically whenever you save a `.skir` file.

## SkirRPC vs gRPC

gRPC is fast and well-specified, but it imposes three operational costs: you have to run a dedicated gRPC server alongside your HTTP stack, browsers cannot call it without a translation proxy (Envoy / gRPC-Web), and inspecting endpoints requires specialized tools like `grpcurl` or `grpcui` plus server reflection.

[SkirRPC](/docs/skirrpc) keeps the same HTTP/2 transport model while removing those constraints:

- **All four streaming modes over HTTP/2**: Unary, response streaming, request streaming, and full-duplex bidirectional streaming using compact Skir binary framing—plus deadlines, cascading cancellation, `gzip`/`br`/`deflate` compression, TLS/mTLS, `dns:///` load balancing, retries, health checks (`skir.health.Check`/`Watch` and `/healthz`), and graceful `GOAWAY` draining.
- **Standalone or embedded hosting**: Run a standalone `RpcServer` (HTTP/2 `h2`/`h2c` + HTTP/1.1) just like gRPC, or mount a zero-extra-dependency `Service` inside an existing HTTP framework (Express, FastAPI, Spring Boot, Ktor, Axum, `net/http`, ASP.NET Core, Shelf, Vapor, etc.). Clients call both identically, so you can start embedded and move to a standalone server later without changing callers.
- **Direct browser access without a proxy**: Browsers connect directly over native `fetch()` (`WebStreamingRpcClient` for unary and response streaming; `SimpleRpcClient` for unary). No Envoy or gRPC-Web proxy is needed.
- **Plain `curl` and built-in RPC Studio**: `RpcServer` serves compact Skir binary over HTTP/2 and JSON over HTTP/1.1 on the same endpoint, so unary methods can be tested directly with `curl`. Every server also ships with **RPC Studio** at `?studio` to browse schemas, invoke unary or streaming methods from the browser, and download agent-ready API instructions (disable in production with `exposeSchema: false`).
- **Standalone methods and simpler errors**: Instead of grouping RPCs into rigid `service` blocks, Skir declares standalone `method` definitions that you compose onto whichever server or gateway owns them. For errors, SkirRPC uses 16 gRPC-aligned status codes (`RpcErrorCode`) with an optional UTF-8 `detail` string (for example, serialized Skir JSON) rather than `google.protobuf.Any` packing boilerplate—while tagged union return types handle method-specific domain errors directly in the response type.

<HoverVideo src="/rpc-studio.mp4" />

## When Protobuf and gRPC still make sense

Protobuf and gRPC remain the right choice in a few concrete situations:

- **Existing `.proto` ecosystems**: If you integrate heavily with APIs published as `.proto` files (Google Cloud APIs, Envoy xDS, OpenTelemetry) or have a large existing fleet of Protobuf schemas, staying on Protobuf avoids translation boundaries.
- **Existing gRPC infrastructure**: If your organization already runs gRPC-native service meshes, load balancers, or observability pipelines that inspect Protobuf/gRPC traffic directly, switching protocols carries migration cost.
