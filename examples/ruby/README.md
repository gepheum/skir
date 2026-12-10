# Skir Ruby example

Example project demonstrating [Skir's Ruby code generator](https://skir.build/docs/ruby), immutable data classes, JSON/binary serialization, Sorbet static type checking (`srb tc`), Minitest testing, and **SkirRPC** across an embedded HTTP/1.1 service (`Skir::Service` on WEBrick), a standalone HTTP/2 + HTTP/1.1 server (`SkirRpc::RpcServer`), and both RPC clients (`Skir::SimpleRpcClient` and `SkirRpc::StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details (`InvalidUserDetail`) |
| [`snippets.rb`](./snippets.rb) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`start_service.rb`](./start_service.rb) | Embedded HTTP/1.1 SkirRPC `Skir::Service` (`skir-client`) served with WEBrick |
| [`standalone_server.rb`](./standalone_server.rb) | Standalone HTTP/2 + HTTP/1.1 SkirRPC `SkirRpc::RpcServer` (`skir-rpc`) supporting unary and all 3 streaming modes, typed error details, health checks, and Skir Studio |
| [`streaming_client.rb`](./streaming_client.rb) | `SkirRpc::StreamingRpcClient` (`skir-rpc`) — HTTP/2 client calling all 5 methods, health checks, and typed error details |
| [`simple_client.rb`](./simple_client.rb) | `Skir::SimpleRpcClient` (`skir-client`) — zero-extra-dependency HTTP/1.1 unary client compatible with both embedded `Service` and standalone `RpcServer` |
| [`test_rpc.rb`](./test_rpc.rb) | Automated end-to-end Minitest suite covering all 5 methods, typed error details, health checks, and `SimpleRpcClient` |

---

## Defining unary & streaming methods in `.skir`

In [`skir-src/service.skir`](./skir-src/service.skir), `stream` before the request type, response type, or both generates strongly-typed streaming method descriptors (`Skir::RequestStreamingMethod`, `Skir::ResponseStreamingMethod`, `Skir::BidiStreamingMethod`) alongside unary `Skir::Method` descriptors:

```skir
method GetUser(GetUserRequest): GetUserResponse = 12345;
method AddUser(AddUserRequest): AddUserResponse = 23456;
method WatchUsers(WatchUsersRequest): stream UserAddedEvent = 34567;
method BatchAddUsers(stream User): BatchAddUsersSummary = 45678;
method SupportChat(stream ChatMessage): stream ChatMessage = 56789;
```

---

## Choosing an RPC client

| Client class | Gem | Supported RPC modes | Compatible services |
|---|---|---|---|
| `Skir::SimpleRpcClient` *(aliased as `Skir::ServiceClient`)* | `skir-client` *(zero extra dependencies)* | Unary (`HTTP/1.1 POST`) | Embedded `Skir::Service` & standalone `SkirRpc::RpcServer` |
| `SkirRpc::StreamingRpcClient` | `skir-rpc` | Unary, response, request, and full-duplex bidi (`HTTP/2`, `dns:///` LB, `gzip`/`deflate`) | Standalone `SkirRpc::RpcServer` |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-ruby-example.git
cd skir-ruby-example

# Install dependencies
bundle install

# Run Skir-to-Ruby codegen
npx skir gen

# Run Sorbet static type checker
bundle exec srb tc "$(bundle info --path skir-client)/lib" "$(bundle info --path skir-rpc)/lib"

# Run snippets and end-to-end RPC tests
bundle exec ruby snippets.rb
bundle exec ruby test_rpc.rb
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
bundle exec ruby standalone_server.rb
```

While `standalone_server.rb` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Method & type discovery:** <http://127.0.0.1:8787/myapi?list>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (health check, unary, typed error details, request-streaming, response-streaming, bidi chat)
bundle exec ruby streaming_client.rb

# 2. Zero-extra-dependency HTTP/1.1 unary client
bundle exec ruby simple_client.rb
```

---

## Running the embedded WEBrick `Skir::Service` example (`skir-client`)

Start the embedded service in Terminal 1:

```shell
bundle exec ruby start_service.rb
```

Then run either HTTP/1.1 client in Terminal 2:

```shell
bundle exec ruby simple_client.rb
# or
bundle exec ruby call_service.rb
```
