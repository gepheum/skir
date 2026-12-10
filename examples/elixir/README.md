# Skir Elixir example

Example project demonstrating [Skir's Elixir code generator](https://skir.build/docs/elixir) (`skir-elixir-gen`), [`skir_elixir`](https://hex.pm/packages/skir_elixir), and [`skir_elixir_rpc`](https://hex.pm/packages/skir_elixir_rpc), covering structs, enums, JSON/binary serialization, constants, keyed arrays, reflection, embedded Plug + Bandit HTTP/1.1 services (`Skir.RPC.Service`), standalone HTTP/2 + HTTP/1.1 servers (`SkirRpc.RpcServer`), and both RPC clients (`Skir.SimpleRpcClient` and `SkirRpc.StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details (`InvalidUserDetail`) |
| [`scripts/snippets.exs`](./scripts/snippets.exs) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`lib/skir_example/rpc.ex`](./lib/skir_example/rpc.ex) & [`router.ex`](./lib/skir_example/router.ex) | Embedded HTTP/1.1 SkirRPC `Skir.RPC.Service` (`skir_elixir`) mounted in a supervised Plug + Bandit router |
| [`lib/skir_example/standalone_server.ex`](./lib/skir_example/standalone_server.ex) & [`scripts/standalone_server.exs`](./scripts/standalone_server.exs) | Standalone HTTP/2 + HTTP/1.1 SkirRPC `SkirRpc.RpcServer` (`skir_elixir_rpc`) supporting unary and all 3 streaming modes, typed error details, health checks, and Skir Studio |
| [`scripts/streaming_client.exs`](./scripts/streaming_client.exs) | `SkirRpc.StreamingRpcClient` (`skir_elixir_rpc`) — HTTP/2 client calling all 5 methods, health checks, and typed error details |
| [`scripts/simple_client.exs`](./scripts/simple_client.exs) | `Skir.SimpleRpcClient` (`skir_elixir`) — zero-dependency HTTP/1.1 unary client compatible with both embedded `Service` and standalone `RpcServer` |
| [`test/rpc_server_test.exs`](./test/rpc_server_test.exs) & [`test/http_test.exs`](./test/http_test.exs) | Automated end-to-end ExUnit tests for `RpcServer`, `StreamingRpcClient`, `SimpleRpcClient`, and the embedded Plug + Bandit service |

---

## Defining unary & streaming methods in `.skir`

In [`skir-src/service.skir`](./skir-src/service.skir), `stream` before the request type, response type, or both generates strongly-typed streaming method descriptors (`Skir.RequestStreamingMethod`, `Skir.ResponseStreamingMethod`, `Skir.BidiStreamingMethod`) alongside unary `Skir.Method` descriptors:

```skir
method GetUser(GetUserRequest): GetUserResponse = 12345;
method AddUser(AddUserRequest): AddUserResponse = 23456;
method WatchUsers(WatchUsersRequest): stream UserAddedEvent = 34567;
method BatchAddUsers(stream User): BatchAddUsersSummary = 45678;
method SupportChat(stream ChatMessage): stream ChatMessage = 56789;
```

---

## Choosing an RPC client

| Client module | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `Skir.SimpleRpcClient` | `skir_elixir` *(zero dependencies)* | Unary (`HTTP/1.1 POST`) | Embedded `Skir.RPC.Service` & standalone `SkirRpc.RpcServer` |
| `SkirRpc.StreamingRpcClient` | `skir_elixir_rpc` | Unary, response, request, and full-duplex bidi (`HTTP/2`, `dns:///` LB, `gzip`/`deflate`) | Standalone `SkirRpc.RpcServer` |

---

## Prerequisites

- **Elixir 1.18+** and **Erlang/OTP 27+**
- **Node.js 20+** (for `npx skir`)

---

## Install, generate, and test

```bash
npx skir gen
mix deps.get
mix compile --warnings-as-errors
mix run --no-start scripts/snippets.exs
mix test --warnings-as-errors
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir_elixir_rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```bash
mix run --no-start scripts/standalone_server.exs
```

While `standalone_server.exs` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Method & type discovery:** <http://127.0.0.1:8787/myapi?list>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```bash
# 1. HTTP/2 client (health check, unary, typed error details, request-streaming, response-streaming, bidi chat)
mix run --no-start scripts/streaming_client.exs

# 2. Zero-dependency HTTP/1.1 unary client
mix run --no-start scripts/simple_client.exs
```

---

## Running the embedded Plug + Bandit service (`skir_elixir`)

Start the supervised Plug + Bandit service in Terminal 1:

```bash
iex -S mix
```

Then run either HTTP/1.1 client in Terminal 2:

```bash
mix run --no-start scripts/simple_client.exs
# or
mix run --no-start scripts/call_service.exs
```

For full documentation, visit [skir.build/docs/elixir](https://skir.build/docs/elixir).
