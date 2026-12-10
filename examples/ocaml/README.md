# Skir OCaml example

Example project demonstrating [Skir's OCaml code generator](https://skir.build/docs/ocaml), immutable records, variants, JSON/binary serialization, unit testing, and **SkirRPC** across an embedded HTTP/1.1 service (`Skir.Service`), a standalone HTTP/2 server (`Skir_rpc.Rpc_server`), and the two RPC clients (`Skir.Simple_rpc_client` and `Skir_rpc.Streaming_rpc_client`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`src/snippets.ml`](./src/snippets.ml) | Walkthrough of generated records, variants, JSON/binary serialization, keyed arrays, and reflection |
| [`src/start_service.ml`](./src/start_service.ml) | HTTP/1.1 SkirRPC `Skir.Service` (`skir_client`) embedded in a raw `Unix` HTTP server |
| [`src/user_rpc_server.ml`](./src/user_rpc_server.ml) | Shared thread-safe `User_store` and `Rpc_server` method registrations |
| [`src/standalone_server.ml`](./src/standalone_server.ml) | Standalone HTTP/2 SkirRPC `Rpc_server` (`skir_rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`src/simple_client.ml`](./src/simple_client.ml) | `Skir.Simple_rpc_client` (`skir_client`) — zero-extra-dependency HTTP/1.1 unary client |
| [`src/streaming_client.ml`](./src/streaming_client.ml) | `Skir_rpc.Streaming_rpc_client` (`skir_rpc`) — HTTP/2 client covering unary, typed error details, all 3 streaming modes, and health checks |
| [`src/test_rpc.ml`](./src/test_rpc.ml) | Automated end-to-end tests for `Skir.Service`, `Rpc_server`, `Simple_rpc_client`, and `Streaming_rpc_client` |

---

## Defining unary & streaming methods in `.skir`

In [`skir-src/service.skir`](./skir-src/service.skir), `stream` before the request type, response type, or both generates strongly-typed streaming method descriptors (`Request_streaming_method.t`, `Response_streaming_method.t`, `Bidi_streaming_method.t`) alongside unary `Method.t` descriptors:

```skir
method GetUser(GetUserRequest): GetUserResponse = 12345;
method AddUser(AddUserRequest): AddUserResponse = 23456;
method WatchUsers(WatchUsersRequest): stream UserAddedEvent = 34567;
method BatchAddUsers(stream User): BatchAddUsersSummary = 45678;
method SupportChat(stream ChatMessage): stream ChatMessage = 56789;
```

---

## Choosing an RPC client

Both clients share immutable `Skir.Headers` and statically enforce which RPC modes they accept:

| Client module | Package | Supported RPC modes | Compatible services |
|---|---|---|---|
| `Skir.Simple_rpc_client` | `skir_client` *(zero extra dependencies)* | Unary (`POST`) | HTTP/1.1 (`Skir.Service`) & HTTP/2 (`Rpc_server`) |
| `Skir_rpc.Streaming_rpc_client` | `skir_rpc` | Unary, Response, Request, and Full-Duplex Bidi (HTTP/2, `dns:///` LB, `gzip`/`deflate`) | HTTP/2 (`Rpc_server`) |

---

## Install, generate, and test

Requires **OCaml >= 4.14**, **Dune >= 3.0**, OpenSSL (`libssl` / `libcrypto`), and `zlib`.

```shell
# Download this repository
git clone https://github.com/gepheum/skir-ocaml-example.git
cd skir-ocaml-example

# Install the Skir OCaml client and RPC libraries via opam
opam pin add skir_client https://github.com/gepheum/skir-ocaml-client.git -y
opam pin add skir_rpc https://github.com/gepheum/skir-ocaml-rpc.git#v0.1.0 -y

# Run Skir-to-OCaml codegen
npx skir gen

# Build, run serialization walkthrough, and run end-to-end RPC tests
dune build
dune exec ./snippets.exe
dune runtest
```

---

## Running the standalone HTTP/2 `Rpc_server` examples (`skir_rpc`)

Start the standalone HTTP/2 `Rpc_server` in Terminal 1:

```shell
dune exec ./standalone_server.exe
```

While `standalone_server.exe` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
dune exec ./streaming_client.exe

# 2. Zero-extra-dependency HTTP/1.1 client (compatible with both embedded Service and standalone Rpc_server)
dune exec ./simple_client.exe
```

---

## Running the embedded `Skir.Service` example (`skir_client`)

Start the HTTP/1.1 server in Terminal 1:

```shell
dune exec ./start_service.exe
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
dune exec ./simple_client.exe
```
