# Skir Java example

Example project demonstrating [Skir's Java code generator](https://skir.build/docs/java), immutable classes & builders, JSON/binary serialization, reflection, and **SkirRPC** across an embedded HTTP/1.1 service (`Service` on Spring Boot), a standalone HTTP/2 server (`RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`src/main/java/examples/Snippets.java`](./src/main/java/examples/Snippets.java) | Walkthrough of generated structs, builders, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`src/main/java/examples/StartService.java`](./src/main/java/examples/StartService.java) | HTTP/1.1 SkirRPC `Service` (`build.skir:skir-client`) embedded in a Spring Boot app |
| [`src/main/java/examples/StandaloneServer.java`](./src/main/java/examples/StandaloneServer.java) | Standalone HTTP/2 SkirRPC `RpcServer` (`build.skir:skir-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/main/java/examples/SimpleClient.java`](./src/main/java/examples/SimpleClient.java) | `SimpleRpcClient` (`build.skir:skir-client`) — zero-extra-dependency JDK `HttpClient` HTTP/1.1 client |
| [`src/main/java/examples/StreamingClient.java`](./src/main/java/examples/StreamingClient.java) | `StreamingRpcClient` (`build.skir:skir-rpc`) — Netty HTTP/2 client covering all 4 streaming modes |
| [`src/test/java/examples/RpcTest.java`](./src/test/java/examples/RpcTest.java) | Automated end-to-end JUnit tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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

| Client class | Artifact | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` *(subclassed by `ServiceClient`)* | `build.skir:skir-client` *(JDK `HttpClient`)* | Unary (`POST`, `invokeRemoteBlocking`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `build.skir:skir-rpc` | Unary, Response, Request, and Full-Duplex Bidi (Netty HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Build, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-java-example.git
cd skir-java-example

# Run Skir-to-Java codegen
npx skir gen

# Run Spotless formatting check, build, and end-to-end RPC tests
./gradlew spotlessCheck test

# Run serialization walkthrough
./gradlew run
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`build.skir:skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
./gradlew run -PmainClass=examples.StandaloneServer
```

While `StandaloneServer` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
./gradlew run -PmainClass=examples.StreamingClient

# 2. Zero-extra-dependency HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
./gradlew run -PmainClass=examples.SimpleClient
```

---

## Running the embedded `Service` example (`build.skir:skir-client`)

Start the Spring Boot server in Terminal 1:

```shell
./gradlew bootRun -PmainClass=examples.StartService
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
./gradlew run -PmainClass=examples.SimpleClient
```
