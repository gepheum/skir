# Skir Go example

Example project demonstrating [Skir's Go code generator](https://skir.build/docs/go), deeply immutable generated structs and enums, JSON/binary serialization, keyed lists, reflection, and **SkirRPC** across embedded HTTP/1.1 services (`skir.Service`), standalone HTTP/2 servers (`skirrpc.RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and structured error details |
| [`snippets.go`](./snippets.go) | Walkthrough of generated structs, enums, visitors, JSON/binary serialization, keyed lists, and reflection |
| [`cmd/start-service/main.go`](./cmd/start-service/main.go) | HTTP/1.1 SkirRPC `Service` (`skir-go-client`) embedded in Go's standard `net/http` server |
| [`cmd/standalone-server/main.go`](./cmd/standalone-server/main.go) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir-go-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`cmd/call-service/main.go`](./cmd/call-service/main.go) | `SimpleRpcClient` (`skir-go-client`) — zero-extra-dependency HTTP/1.1 unary client |
| [`cmd/streaming-client/main.go`](./cmd/streaming-client/main.go) | `StreamingRpcClient` (`skir-go-rpc`) — multiplexed HTTP/2 client covering all 4 streaming modes |
| [`rpc_test.go`](./rpc_test.go) | Automated end-to-end tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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

Both clients share `skir.Headers` and statically enforce which RPC modes they accept:

| Client type | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` | `github.com/gepheum/skir-go-client` | Unary (`POST`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `github.com/gepheum/skir-go-rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-go-example.git
cd skir-go-example

# Run Skir-to-Go codegen
npx skir gen

# Run serialization walkthrough & end-to-end RPC tests
go run .
go test -race -count=1 ./...
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir-go-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
go run ./cmd/standalone-server
```

While `standalone-server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
go run ./cmd/streaming-client

# 2. HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
go run ./cmd/call-service
```

---

## Running the embedded `Service` example (`skir-go-client`)

Start the embedded `net/http` service in Terminal 1:

```shell
go run ./cmd/start-service
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
go run ./cmd/call-service
```
