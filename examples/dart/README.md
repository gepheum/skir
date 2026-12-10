# Skir Dart example

Example project demonstrating [Skir's Dart code generator](https://skir.build/docs/dart), immutable & mutable structs, enums, JSON/binary serialization, and **SkirRPC** across an embedded HTTP/1.1 service (`Service` on Shelf), a standalone HTTP/2 server (`RpcServer`), and both RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`bin/snippets.dart`](./bin/snippets.dart) | Walkthrough of generated frozen/mutable structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`bin/start_service.dart`](./bin/start_service.dart) | HTTP/1.1 SkirRPC `Service` (`skir_client`) embedded in a Shelf server |
| [`bin/call_service.dart`](./bin/call_service.dart) | Legacy `ServiceClient` (`skir_client`) calling the embedded HTTP/1.1 service |
| [`lib/standalone_server.dart`](./lib/standalone_server.dart) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir_rpc`) factory supporting unary and all 3 streaming modes |
| [`bin/standalone_server.dart`](./bin/standalone_server.dart) | Entrypoint launching the standalone HTTP/2 `RpcServer` on port `8787` (backward-compatible with HTTP/1.1 clients) |
| [`bin/simple_client.dart`](./bin/simple_client.dart) | `SimpleRpcClient` (`skir_client`) — HTTP/1.1 unary client compatible with both `Service` and `RpcServer` |
| [`bin/streaming_client.dart`](./bin/streaming_client.dart) | `StreamingRpcClient` (`skir_rpc`) — HTTP/2 client covering all 4 streaming modes, health checks, and typed error details |
| [`test/rpc_test.dart`](./test/rpc_test.dart) | Automated end-to-end tests for `RpcServer`, `StreamingRpcClient`, and `SimpleRpcClient` |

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
| `StreamingRpcClient` | `skir_rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-dart-example.git
cd skir-dart-example

# Retrieve dependencies
dart pub get

# Run Skir-to-Dart codegen
npx skir gen

# Run static analysis, serialization walkthrough, and end-to-end RPC tests
dart analyze
dart run --enable-asserts bin/snippets.dart
dart test
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir_rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
dart run bin/standalone_server.dart
```

While `standalone_server.dart` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
dart run bin/streaming_client.dart

# 2. HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
dart run bin/simple_client.dart
```

---

## Running the embedded HTTP/1.1 `Service` example (`skir_client`)

In Terminal 1:

```shell
dart run bin/start_service.dart
```

In Terminal 2:

```shell
dart run bin/simple_client.dart
```
