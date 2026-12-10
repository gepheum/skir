# Skir Swift example

Example project demonstrating [Skir's Swift code generator](https://skir.build/docs/swift), immutable structs, enums, JSON/binary serialization, unit testing, and **SkirRPC** across an embedded HTTP/1.1 service (`Service` on Vapor), a standalone HTTP/2 server (`RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/service.skir`](./skir-src/service.skir) | User struct, enums, keyed arrays, constants (`TARZAN`), unary & streaming (`stream`) RPC methods, and typed error details |
| [`Sources/Snippets/main.swift`](./Sources/Snippets/main.swift) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`Sources/StartService/main.swift`](./Sources/StartService/main.swift) | HTTP/1.1 SkirRPC `Service` (`SkirClient`) embedded in a Vapor app |
| [`Sources/StandaloneServer/main.swift`](./Sources/StandaloneServer/main.swift) | Standalone HTTP/2 SkirRPC `RpcServer` (`SkirRpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`Sources/UserRpcServer/UserRpcServer.swift`](./Sources/UserRpcServer/UserRpcServer.swift) | Shared `UserStore` actor and `RpcServer` method registrations |
| [`Sources/SimpleClient/main.swift`](./Sources/SimpleClient/main.swift) | `SimpleRpcClient` (`SkirClient`) — zero-dependency HTTP/1.1 unary client |
| [`Sources/StreamingClient/main.swift`](./Sources/StreamingClient/main.swift) | `StreamingRpcClient` (`SkirRpc`) — HTTP/2 client covering unary, typed error details, all 3 streaming modes, and health checks |
| [`Tests/RpcTests/RpcTests.swift`](./Tests/RpcTests/RpcTests.swift) | Automated end-to-end tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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

| Client class | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` | `SkirClient` *(zero third-party dependencies)* | Unary (`POST` via `URLSession`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `SkirRpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Build, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-swift-example.git
cd skir-swift-example

# Run Skir-to-Swift codegen
npx skir gen

# Run serialization walkthrough & end-to-end RPC tests
swift run Snippets
swift test
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`SkirRpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
swift run StandaloneServer
```

While `StandaloneServer` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
swift run StreamingClient

# 2. Zero-dependency HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
swift run SimpleClient
```

---

## Running the embedded `Service` example (`SkirClient`)

Start the Vapor server in Terminal 1:

```shell
swift run StartService
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
swift run SimpleClient
```
