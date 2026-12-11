# Skir C++ example

Example project demonstrating [Skir's C++ code generator](https://skir.build/docs/cpp), generated C++17 structs and enums, JSON/binary serialization, keyed arrays, GoogleTest matchers, and **SkirRPC** across embedded HTTP/1.1 services (`skir::service` on `cpp-httplib`), standalone HTTP/2 servers (`skir::rpc::RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and structured error details |
| [`example.cc`](./example.cc) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`service_start.cc`](./service_start.cc) | HTTP/1.1 SkirRPC service (`skir-cc-client`) embedded in a `cpp-httplib` server |
| [`standalone_server.cc`](./standalone_server.cc) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir-cc-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`service_client.cc`](./service_client.cc) | `SimpleRpcClient` (`skir-cc-client`) — zero-dependency HTTP/1.1 unary client |
| [`streaming_client.cc`](./streaming_client.cc) | `StreamingRpcClient` (`skir-cc-rpc`) — multiplexed HTTP/2 client covering all 4 streaming modes |
| [`example.test.cc`](./example.test.cc) | Unit tests demonstrating Skir's generated GoogleTest matchers |
| [`rpc.test.cc`](./rpc.test.cc) | Automated end-to-end GoogleTest suite for embedded `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

---

## Defining unary & streaming methods in `.skir`

In [`skir-src/service.skir`](./skir-src/service.skir), `stream` before the request type, response type, or both generates strongly-typed streaming method descriptors alongside unary method descriptors:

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

| Client class | Library | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` | `skir-cc-client` *(Abseil only)* | Unary (`POST`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `skir-cc-rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Prerequisites

- **Node.js** — for running the Skir code generator
- **CMake 3.20+** and a **C++17 compiler** (Clang, GCC, or MSVC)
- **`libnghttp2`**, **OpenSSL**, and **`zlib`** — required by `skir-cc-rpc`

```shell
# macOS (Homebrew)
brew install cmake node libnghttp2 openssl@3

# Ubuntu / Debian
sudo apt-get install -y cmake libnghttp2-dev libssl-dev zlib1g-dev pkg-config
```

---

## Install, generate, build, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-cc-example.git
cd skir-cc-example

# Run Skir-to-C++ codegen
npx skir gen

# Configure, build, and run tests
cmake -B build
cmake --build build -j
ctest --test-dir build --output-on-failure

# Run serialization walkthrough
./build/example
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir-cc-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
./build/standalone_server
```

While `standalone_server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
./build/streaming_client

# 2. Zero-dependency HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
./build/service_client
```

---

## Running the embedded `Service` example (`skir-cc-client`)

Start the embedded `cpp-httplib` service in Terminal 1:

```shell
./build/service_start
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
./build/service_client
```
