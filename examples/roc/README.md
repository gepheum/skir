# Skir Roc example

Example project demonstrating [Skir's Roc code generator](https://skir.build/docs/roc) (targeting Roc 0.1.0), nominal structs and tag-union enums, JSON/binary serialization, `expect` unit tests, and **SkirRPC** across an embedded HTTP/1.1 service (`Skir.EffectfulService` / `Skir.Service`), a platform-agnostic `SkirRpc.RpcServer` (`skir-roc-rpc`), and both RPC clients (`Skir.SimpleRpcClient` and `SkirRpc.StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`snippets.roc`](./snippets.roc) | Walkthrough of generated nominal structs, enums, JSON/binary serialization, constants, and reflection |
| [`start_service.roc`](./start_service.roc) | Embedded HTTP/1.1 SkirRPC `EffectfulService` (`skir-roc-client`) on `basic-webserver` + SQLite |
| [`standalone_server.roc`](./standalone_server.roc) | Standalone `SkirRpc.RpcServer` (`skir-roc-rpc`) on `basic-webserver` supporting unary and all 3 streaming modes, typed error details, `/healthz`, `?list`, `?studio`, and HTTP/1.1 interop |
| [`call_service.roc`](./call_service.roc) | `Skir.SimpleRpcClient` (`skir-roc-client`) — lightweight HTTP/1.1 unary client |
| [`streaming_client.roc`](./streaming_client.roc) | `SkirRpc.StreamingRpcClient` (`skir-roc-rpc`) — framed `application/skir` client covering all 4 RPC modes, typed error details, and health checks |
| [`rpc_example.roc`](./rpc_example.roc) | Self-contained in-process demo & `expect` tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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

Both clients share immutable case-insensitive `Skir.Headers` and statically enforce which RPC modes they accept:

| Client | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `Skir.SimpleRpcClient` | `skir-roc-client` | Unary (`POST`) | `Skir.Service` / `Skir.EffectfulService` & `SkirRpc.RpcServer` |
| `SkirRpc.StreamingRpcClient` | `skir-roc-rpc` | Unary, Response, Request, and Bidi (`application/skir` framing, trailers, interceptors, health) | `SkirRpc.RpcServer` (and any SkirRPC server) |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-roc-example.git
cd skir-roc-example

# Run Skir-to-Roc codegen
npx skir gen

# Typecheck, run snippets, and run end-to-end RPC expect tests
roc check snippets.roc
roc snippets.roc
roc test rpc_example.roc
roc rpc_example.roc
```

---

## Running the standalone `RpcServer` examples (`skir-roc-rpc`)

Start `standalone_server.roc` in Terminal 1:

```shell
roc standalone_server.roc
```

While `standalone_server.roc` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. Framed application/skir client (unary, error details, request-streaming, response-streaming, bidi chat, health)
roc streaming_client.roc

# 2. HTTP/1.1 unary client (compatible with both embedded EffectfulService and standalone RpcServer)
roc call_service.roc
```

---

## Running the embedded `EffectfulService` example (`skir-roc-client`)

Start the embedded HTTP/1.1 service in Terminal 1:

```shell
roc start_service.roc
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
roc call_service.roc
```
