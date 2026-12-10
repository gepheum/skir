# Skir F# example

Example project demonstrating [Skir's F# code generator](https://skir.build/docs/fsharp), immutable structs, discriminated unions, JSON/binary serialization, and **SkirRPC** across an embedded HTTP/1.1 service (`Service<TMeta>`), a standalone HTTP/2 server (`RpcServer<TAuthMeta>`), and both RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`Snippets.fs`](./Snippets.fs) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`StartService.fs`](./StartService.fs) | HTTP/1.1 SkirRPC `Service` (`skir_client`) embedded in an ASP.NET Core minimal API app |
| [`CallService.fs`](./CallService.fs) | `SimpleRpcClient` (`skir_client`) calling the embedded HTTP/1.1 service |
| [`StandaloneServer.fs`](./StandaloneServer.fs) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir_rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`SimpleClient.fs`](./SimpleClient.fs) | `SimpleRpcClient` (`skir_client`) — HTTP/1.1 unary client compatible with both `Service` and `RpcServer` |
| [`StreamingClient.fs`](./StreamingClient.fs) | `StreamingRpcClient` (`skir_rpc`) — HTTP/2 client covering all 4 streaming modes, health checks, and typed error details |
| [`RpcTests.fs`](./RpcTests.fs) | Automated end-to-end tests for `RpcServer`, `StreamingRpcClient`, and `SimpleRpcClient` |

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
| `SimpleRpcClient` | `skir_client` | Unary (`POST`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `skir_rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`/`br`) | HTTP/2 (`RpcServer`) |

---

## Build, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-fsharp-example.git
cd skir-fsharp-example

# Run Skir-to-F# codegen
npx skir gen

# Run serialization walkthrough & end-to-end RPC tests
dotnet run --project FsharpExample.fsproj
dotnet run --project FsharpExample.fsproj -- test-rpc
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir_rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
dotnet run --project FsharpExample.fsproj -- standalone-server
```

While `standalone-server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
dotnet run --project FsharpExample.fsproj -- streaming-client

# 2. HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
dotnet run --project FsharpExample.fsproj -- simple-client
```

---

## Running the embedded HTTP/1.1 `Service` example (`skir_client`)

In Terminal 1:

```shell
dotnet run --project FsharpExample.fsproj -- start-service
```

In Terminal 2:

```shell
dotnet run --project FsharpExample.fsproj -- simple-client
```
