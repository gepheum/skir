# Skir MoonBit example

Example project demonstrating [Skir's MoonBit code generator](https://skir.build/docs/moonbit), immutable structs and enums, JSON/binary serialization, unit testing, and **SkirRPC** across an embedded HTTP/1.1 service (`Service` in `gepheum/skir-client-async`), a standalone HTTP/2 server (`RpcServer` in `gepheum/skir-rpc`), and both RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`src/snippets.mbt`](./src/snippets.mbt) | Walkthrough of generated immutable structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`src/start_service.mbt`](./src/start_service.mbt) | Embedded HTTP/1.1 SkirRPC `Service` (`gepheum/skir-client-async`) |
| [`src/standalone_server/main.mbt`](./src/standalone_server/main.mbt) | Standalone HTTP/2 SkirRPC `RpcServer` (`gepheum/skir-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/simple_client/main.mbt`](./src/simple_client/main.mbt) | `SimpleRpcClient` (`gepheum/skir-client-async`) — lightweight HTTP/1.1 unary client |
| [`src/streaming_client/main.mbt`](./src/streaming_client/main.mbt) | `StreamingRpcClient` (`gepheum/skir-rpc`) — multiplexed HTTP/2 client covering all 4 RPC modes, typed error details, and health checks |
| [`src/rpc_wbtest.mbt`](./src/rpc_wbtest.mbt) | Automated end-to-end tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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

Both clients share case-insensitive `Headers` and statically enforce which RPC modes they accept:

| Client | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` | `gepheum/skir-client-async` | Unary (`POST`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `gepheum/skir-rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`) | HTTP/2 (`RpcServer`) |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-moonbit-example.git
cd skir-moonbit-example

# Run Skir-to-MoonBit codegen
npx skir gen

# Typecheck and run all snippet & end-to-end RPC tests (native target)
moon check --target native
moon test src --target native
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`gepheum/skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
moon run src/standalone_server --target native
```

While `standalone_server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat, health)
moon run src/streaming_client --target native

# 2. HTTP/1.1 unary client (compatible with both embedded Service and standalone RpcServer)
moon run src/simple_client --target native
```

---

## Running the embedded `Service` example (`gepheum/skir-client-async`)

Start the embedded HTTP/1.1 service in Terminal 1:

```shell
moon run src --target native
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
moon run src/simple_client --target native
```
