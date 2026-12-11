# Skir Rust example

Example project demonstrating [Skir's Rust code generator](https://skir.build/docs/rust), strongly-typed generated structs and enums, JSON/binary serialization, keyed lists, reflection, and **SkirRPC** across embedded HTTP/1.1 services (`skir_client::Service` on Axum), standalone HTTP/2 servers (`skir_rpc::RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and structured error details |
| [`src/bin/snippets.rs`](./src/bin/snippets.rs) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`src/bin/start_service.rs`](./src/bin/start_service.rs) | HTTP/1.1 SkirRPC `Service` (`skir-client`) embedded in an Axum router |
| [`src/bin/standalone_server.rs`](./src/bin/standalone_server.rs) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/bin/call_service.rs`](./src/bin/call_service.rs) | `SimpleRpcClient` (`skir-client`) — HTTP/1.1 unary client |
| [`src/bin/streaming_client.rs`](./src/bin/streaming_client.rs) | `StreamingRpcClient` (`skir-rpc`) — multiplexed HTTP/2 client covering all 4 streaming modes |
| [`tests/rpc_e2e.rs`](./tests/rpc_e2e.rs) | Automated end-to-end tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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

Both clients share `Headers` and statically enforce which RPC modes they accept:

| Client type | Crate | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` | `skir-client` | Unary (`POST`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `skir-rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`br`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-rust-example.git
cd skir-rust-example

# Run Skir-to-Rust codegen
npx skir gen

# Run serialization walkthrough & end-to-end RPC tests
cargo run --bin snippets
cargo test
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
cargo run --bin standalone-server
```

While `standalone-server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
cargo run --bin streaming-client

# 2. HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
cargo run --bin call-service
```

---

## Running the embedded `Service` example (`skir-client`)

Start the embedded Axum service in Terminal 1:

```shell
cargo run --bin start-service
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
cargo run --bin call-service
```
