# Skir Zig example

Example project demonstrating [Skir's Zig code generator](https://skir.build/docs/zig), structs, enums, JSON/binary serialization, unit testing, and **SkirRPC** across an embedded HTTP/1.1 service (`Service` on `httpz`), a standalone HTTP/2 server (`RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`src/snippets.zig`](./src/snippets.zig) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`src/start_service.zig`](./src/start_service.zig) | HTTP/1.1 SkirRPC `Service` (`skir_client`) embedded in an `httpz` server |
| [`src/standalone_server.zig`](./src/standalone_server.zig) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir_rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/simple_client.zig`](./src/simple_client.zig) | `SimpleRpcClient` (`skir_client`) — zero-dependency HTTP/1.1 unary client |
| [`src/streaming_client.zig`](./src/streaming_client.zig) | `StreamingRpcClient` (`skir_rpc`) — HTTP/2 client covering unary, typed error details, all 3 streaming modes, and health checks |
| [`src/rpc_test.zig`](./src/rpc_test.zig) | Automated end-to-end tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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

Both clients share `Headers` options and statically enforce which RPC modes they accept:

| Client type | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` | `skir_client` *(zero C dependencies)* | Unary (`POST`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `skir_rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Build, generate, and test

Requires **Zig 0.15.0+** and system OpenSSL (`openssl@3` / `libssl-dev`) + `zlib`.

```shell
# Download this repository
git clone https://github.com/gepheum/skir-zig-example.git
cd skir-zig-example

# Run Skir-to-Zig codegen
npx skir gen

# Run serialization walkthrough & end-to-end RPC tests
zig build run
zig build test
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir_rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
zig build run-standalone-server
```

While `standalone-server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
zig build run-streaming-client

# 2. Zero-dependency HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
zig build run-simple-client
```

---

## Running the embedded `Service` example (`skir_client`)

Start the `httpz` server in Terminal 1:

```shell
zig build run-start-service
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
zig build run-simple-client
```
