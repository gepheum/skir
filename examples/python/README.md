# Skir Python example

Example project demonstrating [Skir's Python code generator](https://skir.build/docs/python), immutable data classes, JSON/binary serialization, static type checking (`pyright`), unit testing, and **SkirRPC** across embedded HTTP/1.1 services (`Service` / `ServiceAsync` on Flask, FastAPI, and Litestar), standalone HTTP/2 servers (`RpcServer`), and the two RPC clients (`SimpleRpcClient` and `StreamingRpcClient`).

---

## Project layout

| File | Description |
|---|---|
| [`skir-src/user.skir`](./skir-src/user.skir) | User struct, nested structs, enums, keyed arrays, and constants (`TARZAN`) |
| [`skir-src/service.skir`](./skir-src/service.skir) | Unary & streaming (`stream`) RPC method definitions, request/response messages, and typed error details |
| [`snippets.py`](./snippets.py) | Walkthrough of generated frozen/mutable structs, enums, JSON/binary serialization, keyed arrays, and reflection |
| [`embedded_service_flask.py`](./embedded_service_flask.py) | HTTP/1.1 SkirRPC `Service` (`skir-client`) embedded in a Flask app |
| [`embedded_service_fastapi.py`](./embedded_service_fastapi.py) | HTTP/1.1 SkirRPC `ServiceAsync` (`skir-client`) embedded in a FastAPI app |
| [`embedded_service_litestar.py`](./embedded_service_litestar.py) | HTTP/1.1 SkirRPC `ServiceAsync` (`skir-client`) embedded in a Litestar app |
| [`standalone_server.py`](./standalone_server.py) | Standalone HTTP/2 SkirRPC `RpcServer` (`skir-rpc`) supporting unary and all 3 streaming modes (backward-compatible with HTTP/1.1 clients) |
| [`simple_client.py`](./simple_client.py) | `SimpleRpcClient` (`skir-client`) — zero-dependency HTTP/1.1 client (`POST` & `GET`, sync & async) |
| [`streaming_client.py`](./streaming_client.py) | `StreamingRpcClient` (`skir-rpc`) — `asyncio` HTTP/2 client covering all 4 streaming modes |
| [`test_rpc.py`](./test_rpc.py) | Automated end-to-end unit tests for `Service`, `ServiceAsync`, `RpcServer`, `SimpleRpcClient`, and `StreamingRpcClient` |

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
| `SimpleRpcClient` *(aliased as `ServiceClient`)* | `skir-client` *(zero dependencies)* | Unary (`POST` & `GET`, sync `invoke_remote` & async `invoke_remote_async`) | HTTP/1.1 (`Service` / `ServiceAsync`) & HTTP/2 (`RpcServer`) |
| `StreamingRpcClient` | `skir-rpc` | Unary, Response, Request, and Full-Duplex Bidi (`asyncio` HTTP/2, `dns:///` LB, `gzip`/`br`/`deflate`) | HTTP/2 (`RpcServer`) |

---

## Install, generate, and test

```shell
# Download this repository
git clone https://github.com/gepheum/skir-python-example.git
cd skir-python-example

# Install dependencies
pip install -r requirements.txt

# Run Skir-to-Python codegen
npx skir gen

# Run serialization walkthrough & end-to-end RPC tests
python snippets.py
python -m unittest discover -s . -p "test_*.py"
```

---

## Running the standalone HTTP/2 `RpcServer` examples (`skir-rpc`)

Start the standalone HTTP/2 `RpcServer` in Terminal 1:

```shell
python standalone_server.py
```

While `standalone_server.py` is running:
- **Interactive Skir Studio UI:** <http://127.0.0.1:8787/myapi?studio>
- **Health check endpoint:** <http://127.0.0.1:8787/myapi/healthz?service=users>

In Terminal 2, run either client against it:

```shell
# 1. HTTP/2 client (unary, error details, request-streaming, response-streaming, bidi chat)
python streaming_client.py

# 2. Zero-dependency HTTP/1.1 client (compatible with both embedded Service and standalone RpcServer)
python simple_client.py
```

---

## Running the embedded `Service` / `ServiceAsync` examples (`skir-client`)

Choose any of the three web framework integrations in Terminal 1:

```shell
# Flask (synchronous Service)
python embedded_service_flask.py

# FastAPI (async ServiceAsync)
uvicorn embedded_service_fastapi:app --host localhost --port 8787

# Litestar (async ServiceAsync)
litestar --app embedded_service_litestar:app run --host localhost --port 8787
```

Then run the HTTP/1.1 client in Terminal 2:

```shell
python simple_client.py
```
