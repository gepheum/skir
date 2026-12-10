# Skir PHP example

Example project demonstrating [Skir's PHP code generator](https://skir.build/docs/php), immutable data classes, JSON/binary serialization, static type checking (`phpstan` level 8), PHPUnit testing, and **SkirRPC** across an embedded HTTP/1.1 service (`Service`), a standalone HTTP/2 + HTTP/1.1 server (`RpcServer`), and both RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details (`InvalidUserDetail`) |
| [`snippets.php`](./snippets.php) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`start_service.php`](./start_service.php) | Embedded HTTP/1.1 SkirRPC `Service` (`gepheum/skir-client`) served via PHP's built-in server |
| [`standalone_server.php`](./standalone_server.php) | Standalone HTTP/2 + HTTP/1.1 SkirRPC `RpcServer` (`gepheum/skir-rpc`) supporting unary and all 3 streaming modes, typed error details, health checks, and Skir Studio |
| [`streaming_client.php`](./streaming_client.php) | `StreamingRpcClient` (`gepheum/skir-rpc`) — pure-PHP HTTP/2 client calling all 5 methods, health checks, and typed error details |
| [`simple_client.php`](./simple_client.php) | `SimpleRpcClient` (`gepheum/skir-client`) — zero-dependency HTTP/1.1 unary client compatible with both embedded `Service` and standalone `RpcServer` |
| [`tests/RpcTest.php`](./tests/RpcTest.php) | Automated end-to-end PHPUnit test suite covering all 5 methods, typed error details, health checks, and `SimpleRpcClient` |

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

| Client class | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` *(aliased as `ServiceClient`)* | `gepheum/skir-client` *(zero dependencies)* | Unary (`HTTP/1.1 POST`) | Embedded `Service` & standalone `RpcServer` |
| `StreamingRpcClient` | `gepheum/skir-rpc` | Unary, response, request, and full-duplex bidi (`HTTP/2`, `dns:///` LB, `gzip`/`deflate`) | Standalone `RpcServer` |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-php-example.git
cd skir-php-example

# Install dependencies
composer install

# Run Skir-to-PHP codegen
npx skir gen

# Run PHPStan static type checker (level 8)
vendor/bin/phpstan analyse

# Run snippets and end-to-end RPC tests
php snippets.php
vendor/bin/phpunit
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`gepheum/skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
php standalone_server.php
```

While `standalone_server.php` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Method & type discovery:** <http://127.0.0.1:8787/myapi?list>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (health check, unary, typed error details, request-streaming, response-streaming, bidi chat)
php streaming_client.php

# 2. Zero-dependency HTTP/1.1 unary client
php simple_client.php
```

---

## Running the embedded HTTP/1.1 `Service` example (`gepheum/skir-client`)

Start the embedded service in Terminal 1:

```shell
php -S localhost:8787 start_service.php
```

Then run either HTTP/1.1 client in Terminal 2:

```shell
php simple_client.php
# or
php call_service.php
```
