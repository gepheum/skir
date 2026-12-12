<div align="center">
  <h1>Skir</h1>
  <p><strong>The single source of truth for your data types.</strong></p>

  <p>
    <a href="https://skir.build/"><b>skir.build</b></a> ·
    <a href="https://skir.build/docs/protobuf"><b>Skir vs Protobuf/gRPC</b></a> ·
    <a href="https://discord.gg/FsKrGwJ9AP"><b>Discord</b></a> ·
    <a href="https://x.com/gepheum"><b>@gepheum</b></a>
  </p>

  [![npm](https://img.shields.io/npm/v/skir?style=flat-square)](https://www.npmjs.com/package/skir)
  [![build](https://github.com/gepheum/skir/workflows/Build/badge.svg?style=flat-square)](https://github.com/gepheum/skir/actions)
</div>

<br />

**Skir** is a schema language for data models and type-safe RPCs.  
Write once in a `.skir` file — generate immutable types, serializers, and RPC bindings in TypeScript, Python, Java, Go, Rust, and 15 more.

## Quick demo

![Quick demo](https://raw.githubusercontent.com/gepheum/skir/main/.github/assets/greet.gif)

## Features

- 🧩 **One schema, 20 languages, zero headaches** — Configure your targets in a single `skir.yml` and run `npx skir gen`—no compiler binaries or language plugins to install. Turn on watch mode (`-w`) to regenerate code automatically on every save.
- ⚡ **End-to-end type safety with SkirRPC** — Define RPC signatures once in `.skir` files to keep clients and servers in lockstep across 20 languages. Run a standalone HTTP/2 server (`RpcServer`) or embed a `Service` into your existing web framework. Send RPCs from microservices, apps, or browsers (`fetch()`, no Envoy/gRPC-Web proxy). Supports request & response streaming, typed errors, cascading deadlines, retries, compression, health checks, TLS/mTLS, plain JSON `curl`, and a built-in **RPC Studio** (`?studio`).
- 🕰️ **Safe schema evolution** — Built-in breaking-change checks (`npx skir snapshot`) with stable numeric type IDs let you rename and evolve schemas safely.
- 📦 **GitHub imports** — Import types directly from any public or private GitHub repository pinned to a tag or ref—no separate paid schema registry.
- 🔁 **Serialization to JSON or binary** — Choose between dense JSON (rename-safe, works directly in databases), readable JSON for debugging, or binary for disk storage and HTTP/2 transport.
- 🧬 **Polymorphism done right** — Model polymorphism clearly with tagged unions (`enum`) that mix constant variants and typed data payloads, with an implicit `unknown` variant at index `0`.
- 🔒 **Prioritizes immutability** — Generates deeply immutable types (everywhere except C++ and Zig) with all fields required at construction time, so you never forget one.
- 📌 **Cross-language constants** — Define simple or complex constants once in `.skir` files. They ship in generated code, with no runtime config reads.
- 🗂️ **Keyed arrays** — Declare arrays like `[User|user_id]` for O(1) key-based lookups, serialized identically to `[User]` on the wire.
- 🛠️ **First-class IDE support** — [VS Code](https://marketplace.visualstudio.com/items?itemName=gepheum.skir-lang) / [Open VSX](https://open-vsx.org/extension/gepheum/skir-lang) extension and LSP (`skir-language-server`) with validation, completion, and auto-formatting.

## Syntax example

```d
// robot.skir

enum RobotAction {
  wave;
  say: string;
  move: Point;
}

struct Point {
  x: int32;
  y: int32;
}

const GREET_ACTIONS: [RobotAction] = [
  "wave",
  {
    kind: "say",
    value: "Hi!",
  },
];

method PerformAction(RobotAction): bool = 12345;
method WatchActions(Point): stream RobotAction = 12346;
```

Skir compiles these definitions into native, type-safe code you can use in your project:

```python
# my_project.py

from skirout.robot_skir import Point, RobotAction

wave = RobotAction.WAVE
say_hi = RobotAction.wrap_say("Hi!")
move_origin = RobotAction.wrap_move(Point(x=0, y=0))

# Round-trip serialization to JSON
action_json = RobotAction.serializer.to_json(say_hi)
restored = RobotAction.serializer.from_json(action_json)

assert restored == say_hi
assert move_origin.union.kind == "move"
```

Try the interactive RPC Studio demo locally:

```bash
npx skir-studio-demo
```

## Using with AI coding agents

If you use an AI coding agent (Claude Code, Cursor, Codex, etc.), install the Skir skill so your agent knows the `.skir` syntax, CLI workflow, SkirRPC, and generated code APIs:

```bash
npx skills add gepheum/skir
```

## Documentation

- [Getting started: setup & workflow](https://skir.build/docs/setup)
- [Schema reference](https://skir.build/docs/schema-reference)
- [SkirRPC](https://skir.build/docs/skirrpc)
- [Serialization](https://skir.build/docs/serialization)
- [Schema evolution](https://skir.build/docs/schema-evolution)
- [GitHub imports](https://skir.build/docs/github-imports)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)

## Supported languages

| Language | Documentation | Example |
| :--- | :--- | :--- |
| ⚡ **C++** | [Documentation](https://skir.build/docs/cpp) | [Example](https://github.com/gepheum/skir-cc-example) |
| #️⃣ **C#** | [Documentation](https://skir.build/docs/csharp) | [Example](https://github.com/gepheum/skir-csharp-example) |
| 🎯 **Dart** | [Documentation](https://skir.build/docs/dart) | [Example](https://github.com/gepheum/skir-dart-example) |
| 💧 **Elixir** | [Documentation](https://skir.build/docs/elixir) | [Example](https://github.com/gepheum/skir-elixir-example) |
| 🔷 **F#** | [Documentation](https://skir.build/docs/fsharp) | [Example](https://github.com/gepheum/skir-fsharp-example) |
| ✨ **Gleam** | [Documentation](https://skir.build/docs/gleam) | [Example](https://github.com/gepheum/skir-gleam-example) |
| 🐹 **Go** | [Documentation](https://skir.build/docs/go) | [Example](https://github.com/gepheum/skir-go-example) |
| ☕ **Java** | [Documentation](https://skir.build/docs/java) | [Example](https://github.com/gepheum/skir-java-example) |
| 💜 **Kotlin** | [Documentation](https://skir.build/docs/kotlin) | [Example](https://github.com/gepheum/skir-kotlin-example) |
| 🌙 **MoonBit** | [Documentation](https://skir.build/docs/moonbit) | [Example](https://github.com/gepheum/skir-moonbit-example) |
| 🐫 **OCaml** | [Documentation](https://skir.build/docs/ocaml) | [Example](https://github.com/gepheum/skir-ocaml-example) |
| 🐘 **PHP** | [Documentation](https://skir.build/docs/php) | [Example](https://github.com/gepheum/skir-php-example) |
| 🐍 **Python** | [Documentation](https://skir.build/docs/python) | [Example](https://github.com/gepheum/skir-python-example) |
| 🦅 **Roc** | [Documentation](https://skir.build/docs/roc) | [Example](https://github.com/gepheum/skir-roc-example) |
| 💎 **Ruby** | [Documentation](https://skir.build/docs/ruby) | [Example](https://github.com/gepheum/skir-ruby-example) |
| 🦀 **Rust** | [Documentation](https://skir.build/docs/rust) | [Example](https://github.com/gepheum/skir-rust-example) |
| 🔴 **Scala** | [Documentation](https://skir.build/docs/scala) | [Example](https://github.com/gepheum/skir-scala-example) |
| 🐦 **Swift** | [Documentation](https://skir.build/docs/swift) | [Example](https://github.com/gepheum/skir-swift-example) |
| 🟦 **TypeScript** | [Documentation](https://skir.build/docs/typescript) | [Example](https://github.com/gepheum/skir-typescript-example) |
| ⚡ **Zig** | [Documentation](https://skir.build/docs/zig) | [Example](https://github.com/gepheum/skir-zig-example) |
