# Skir Gleam example

Example project demonstrating [Skir's Gleam code generator](https://skir.build/docs/gleam), immutable data types, JSON/binary serialization, `gleeunit` testing, and **SkirRPC** across an embedded HTTP/1.1 service (`Service` on `mist`), a standalone HTTP/2 server (`RpcServer` in `skir_gleam_rpc`), and both RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`src/snippets.gleam`](./src/snippets.gleam) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`src/start_service.gleam`](./src/start_service.gleam) | Embedded HTTP/1.1 SkirRPC `Service` (`skir_client/service`) on `mist` |
| [`src/standalone_server.gleam`](./src/standalone_server.gleam) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir_rpc/server`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/simple_client.gleam`](./src/simple_client.gleam) | `SimpleRpcClient` (`skir_client/simple_rpc_client`) — zero-dependency HTTP/1.1 unary client (`:httpc`) |
| [`src/streaming_client.gleam`](./src/streaming_client.gleam) | `StreamingRpcClient` (`skir_rpc/client`) — multiplexed HTTP/2 client covering all 4 RPC modes, typed error details, and health checks |
| [`test/rpc_test.gleam`](./test/rpc_test.gleam) | Automated end-to-end `gleeunit` tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

---

## Defining unary & streaming methods in `.skir`

In [`skir-src/service.skir`](./skir-src/service.skir), `stream` before the request type, response type, or both generates strongly-typed streaming method descriptors (`RequestStreamingMethod`, `ResponseStreamingMethod`, `BidiStreamingMethod`) alongside unary `Method` descriptors:

```skir
method GetUser(GetUserRequest): GetUserResponse = 12345;
method AddUser(AddUserRequest): AddUserResponse = 23456;
method WatchUsers(WatchUsersRequest): stream UserAddedEvent = 34567;
method BatchAddUsers(stream User): BatchAddUsersSummary = 45678;
method SupportChat(stream ChatMessage): stream ChatMessage = 56789;
```

---

## Choosing an RPC client

Both clients share immutable case-insensitive `Headers` and statically enforce which RPC modes they accept:

| Client | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` | `skir_client` *(zero networking deps)* | Unary (`POST` via Erlang `:httpc`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `skir_gleam_rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-gleam-example.git
cd skir-gleam-example

# Run Skir-to-Gleam codegen
npx skir gen

# Build, run snippets, and run end-to-end RPC tests
gleam build
gleam run -m snippets
gleam test
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir_gleam_rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
gleam run -m standalone_server
```

While `standalone_server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat, health)
gleam run -m streaming_client

# 2. Zero-dependency HTTP/1.1 unary client (compatible with both embedded Service and standalone RpcServer)
gleam run -m simple_client
```

---

## Running the embedded `Service` example (`skir_client`)

Start the embedded HTTP/1.1 `mist` service in Terminal 1:

```shell
gleam run -m start_service
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
gleam run -m simple_client
```
