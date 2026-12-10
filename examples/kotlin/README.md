# Skir Kotlin example

Example project demonstrating [Skir's Kotlin code generator](https://skir.build/docs/kotlin), immutable data classes, JSON/binary serialization, reflection, and **SkirRPC** across an embedded HTTP/1.1 service (`Service` on Ktor), a standalone HTTP/2 server (`RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`src/main/kotlin/Snippets.kt`](./src/main/kotlin/Snippets.kt) | Walkthrough of generated structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`src/main/kotlin/startservice/StartService.kt`](./src/main/kotlin/startservice/StartService.kt) | HTTP/1.1 SkirRPC `Service` (`build.skir:skir-client`) embedded in a Ktor server |
| [`src/main/kotlin/rpc/StandaloneServer.kt`](./src/main/kotlin/rpc/StandaloneServer.kt) | Standalone HTTP/2 SkirRPC `RpcServer` (`build.skir:skir-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/main/kotlin/rpc/SimpleClient.kt`](./src/main/kotlin/rpc/SimpleClient.kt) | `SimpleRpcClient` (`build.skir:skir-client`) — zero-extra-dependency JDK `HttpClient` HTTP/1.1 client |
| [`src/main/kotlin/rpc/StreamingClient.kt`](./src/main/kotlin/rpc/StreamingClient.kt) | `StreamingRpcClient` (`build.skir:skir-rpc`) — Netty HTTP/2 coroutine client covering all 4 streaming modes |
| [`src/test/kotlin/examples/RpcTest.kt`](./src/test/kotlin/examples/RpcTest.kt) | Automated end-to-end JUnit tests for `Service`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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
| `SimpleRpcClient` *(subclassed by `ServiceClient`)* | `build.skir:skir-client` *(JDK `HttpClient`)* | Unary (`POST`, suspend `invokeRemote` & `invokeRemoteBlocking`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `build.skir:skir-rpc` | Unary, Response, Request, and Full-Duplex Bidi (Netty HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Build, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-kotlin-example.git
cd skir-kotlin-example

# Run Skir-to-Kotlin codegen
npx skir gen

# Run ktlint, build, and end-to-end RPC tests
./gradlew ktlintCheck test

# Run serialization walkthrough
./gradlew run
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`build.skir:skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
./gradlew run -PmainClass=examples.rpc.StandaloneServerKt
```

While `StandaloneServerKt` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
./gradlew run -PmainClass=examples.rpc.StreamingClientKt

# 2. Zero-extra-dependency HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
./gradlew run -PmainClass=examples.rpc.SimpleClientKt
```

---

## Running the embedded `Service` example (`build.skir:skir-client`)

Start the Ktor server in Terminal 1:

```shell
./gradlew run -PmainClass=examples.startservice.StartServiceKt
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
./gradlew run -PmainClass=examples.rpc.SimpleClientKt
```
