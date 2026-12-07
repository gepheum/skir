# Skir TypeScript Example

Example project demonstrating [Skir's TypeScript code generator](https://skir.build/docs/languages/typescript), immutable data classes, JSON/binary serialization, unit testing, and **SkirRPC** across embedded HTTP/1.1 services (`Service` on Express), standalone HTTP/2 servers (`RpcServer`), and the three RPC clients (`SimpleRpcClient`, `WebStreamingRpcClient`, and `StreamingRpcClient`).

---

## Project Layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`src/snippets.ts`](./src/snippets.ts) | Walkthrough of generated frozen/mutable structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`src/snippets.test.ts`](./src/snippets.test.ts) | Unit testing Skir structs with Mocha + `buckwheat` |
| [`src/embedded-service.ts`](./src/embedded-service.ts) | HTTP/1.1 SkirRPC `Service` (`skir-client`) embedded in an Express app |
| [`src/standalone-server.ts`](./src/standalone-server.ts) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/simple-client.ts`](./src/simple-client.ts) | `SimpleRpcClient` (`skir-client`) — HTTP/1.1 client (`POST` & `GET`) for Node.js & browsers |
| [`src/web-streaming-client.ts`](./src/web-streaming-client.ts) | `WebStreamingRpcClient` (`skir-rpc/web`) — Browser & Edge streaming client over `fetch()` + `ReadableStream` |
| [`src/streaming-client.ts`](./src/streaming-client.ts) | `StreamingRpcClient` (`skir-rpc`) — Node.js HTTP/2 client covering all 4 streaming modes |
| [`src/rpc.test.ts`](./src/rpc.test.ts) | Automated end-to-end tests for `Service`, `RpcServer`, and all three RPC clients |

---

## Defining Unary & Streaming Methods in `.skir`

In [`skir-src/service.skir`](./skir-src/service.skir), `stream` before the request type, response type, or both generates strongly-typed streaming method descriptors (`RequestStreamingMethod`, `ResponseStreamingMethod`, `BidiStreamingMethod`) alongside unary `Method` descriptors:

```skir
method GetUser(GetUserRequest): GetUserResponse = 12345;
method AddUser(AddUserRequest): AddUserResponse = 23456;
method WatchUsers(WatchUsersRequest): stream UserAddedEvent = 34567;
method BatchAddUsers(stream User): BatchAddUsersSummary = 45678;
method SupportChat(stream ChatMessage): stream ChatMessage = 56789;
```

---

## Choosing an RPC Client

All three clients share `.invokeRemote(...)` and Web `Headers` options while statically enforcing which RPC modes they accept:

| Client class | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `SimpleRpcClient` *(aliased as `ServiceClient`)* | `skir-client` | Unary (`POST` & `GET`) | HTTP/1.1 (`Service`) & HTTP/2 (`RpcServer`) |
| `WebStreamingRpcClient` | `skir-rpc/web` | Unary & Response-Streaming (`fetch` + `ReadableStream`, `gzip`/`deflate`) | HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `skir-rpc` | Unary, Response, Request, and Full-Duplex Bidi (`node:http2`, `dns:///` LB, `gzip`/`br`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Install, Build, and Test

```shell
npm install
npm run build
npm test
npm run snippets
```

---

## Running the Standalone HTTP/2 `RpcServer` Examples (`skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
npm run standalone-server
```

While `standalone-server` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run any of the clients against it:

```shell
# 1. Node.js HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
npm run streaming-client

# 2. Zero-Node-dependency browser/Edge client over fetch() + ReadableStream
npm run web-streaming-client

# 3. HTTP/1.1 client (compatible with both embedded HTTP/1.1 Service and standalone HTTP/2 RpcServer)
npm run simple-client
```

To test `WebStreamingRpcClient` directly in a browser, open [`static/web-streaming.html`](./static/web-streaming.html) (bundled automatically by `npm run standalone-server` or `npm run bundle`) and inspect the developer console.

---

## Running the Embedded Express `Service` Example (`skir-client`)

Start the Express server in Terminal 1:

```shell
npm run embedded-service
```

Then either open <http://localhost:8787/> in your browser (loads `static/index.html` + `static/bundle.js`) or run the HTTP/1.1 client in Terminal 2:

```shell
npm run simple-client
```
