# Skir Elixir Example

Minimal example project demonstrating how to use Skir-generated Elixir code (`skir-elixir-gen` and [`skir_elixir`](https://hex.pm/packages/skir_elixir)), including structs, enums, JSON/binary serialization, constants, keyed arrays, reflection, and a supervised Plug + Bandit SkirRPC HTTP service.

## Prerequisites

- **Elixir 1.18+** and **Erlang/OTP 27+**
- **Node.js 20+** (for `npx skir`)

## Quickstart

Generate the Elixir modules from `skir-src/` and compile:

```bash
npx skir gen
mix deps.get
mix compile --warnings-as-errors
```

### Run serialization & reflection snippets

```bash
mix run --no-start scripts/snippets.exs
```

### Start the SkirRPC HTTP server

```bash
iex -S mix
```

- Interactive Skir Studio: `http://127.0.0.1:8787/myapi?studio`
- Method & type discovery: `http://127.0.0.1:8787/myapi?list`
- Health check: `http://127.0.0.1:8787/health`

In another terminal, call the running service from Elixir:

```bash
mix run --no-start scripts/call_service.exs
```

### Run tests

```bash
mix test --warnings-as-errors
```

For full documentation, visit [skir.build/docs/elixir](https://skir.build/docs/elixir).
