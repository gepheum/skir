[![PyPI](https://img.shields.io/pypi/v/skir-rpc)](https://pypi.org/project/skir-rpc/)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# SkirRPC for Python (`skir-rpc`)

Asyncio HTTP/2 streaming RPC server and client for Python — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Python, TypeScript, Go, Rust, Java, Kotlin, Dart, Swift, C++, and 11 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic Python code with `npx skir gen`, and talk between Python `asyncio` services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` calls, and backends in any supported language—with built-in interactive RPC Studio (`?studio`).

> New to Skir? See the [Python guide](https://skir.build/docs/python), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary (`skir.Method`), response-streaming (`skir.ResponseStreamingMethod`), request-streaming (`skir.RequestStreamingMethod`), and full-duplex bidirectional streaming (`skir.BidiStreamingMethod`).
- **Consistent client ladder (`invoke_remote` + `Headers` everywhere):**
  - `SimpleRpcClient` (`skir-client`, aliased by deprecated `ServiceClient`) — zero-dependency stdlib HTTP/1.1 client (`POST`, both sync and `asyncio`) compatible with both HTTP/1.1 services (`skir.Service`, `skir.ServiceAsync`) and HTTP/2 services (`skir_rpc.RpcServer`).
  - `StreamingRpcClient` (`skir-rpc`) — full-duplex `asyncio` HTTP/2 client for HTTP/2 services (`RpcServer`), supporting all 4 RPC modes, connection pooling, `dns:///` & `dns+https:///` load balancing, `wait_for_ready`, `PING` keepalives, `gzip`/`deflate`/`br`, and mTLS.
- **Self-hosted HTTP/2 server (`RpcServer`):** Runs HTTP/2 and HTTP/1.1 on a single port (TLS/mTLS ALPN `h2` + `http/1.1`, or cleartext `h2c` prior knowledge + `http/1.1`) with graceful `GOAWAY` draining, browser `WebStreamingRpcClient` support, and full backward compatibility with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and uses JSON for HTTP/1.1 unary calls) while decoding via `from_bytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical error codes (`RpcErrorCode`: `"cancelled"`, `"not_found"`, `"invalid_argument"`, `"unauthenticated"`, …), initial & trailing `Headers`, and optional string `err.detail` (for passing serialized Skir JSON or plain text).
- **Compression:** Built-in `gzip` and `deflate`, optional Brotli (`pip install "skir-rpc[brotli]"`), decompression-bomb protection (`max_receive_message_bytes`), and pluggable custom `CompressionCodec` implementations.
- **Built-in operational services:** Health checking (`check_health`, streaming `watch_health`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```bash
pip install skir-rpc skir-client
# Optional Brotli ('br') codec support:
pip install "skir-rpc[brotli]"
```

Requires **Python >= 3.10**.

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`skir-client`) | `StreamingRpcClient` (`skir-rpc`) |
|---|---|---|
| Underlying transport | Stdlib `http.client` & `asyncio` (HTTP/1.1 JSON) | `asyncio` + `h2` (`h2` TLS ALPN & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`, sync & async) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service`, `ServiceAsync`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer` across Python, TypeScript, Kotlin, …) |
| Client-side LB & `dns:///` | Standard HTTP | `round_robin`, `pick_first`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Built-in compression | Standard HTTP | Per-message `gzip`, `deflate`, optional `br`, custom `CompressionCodec` |

---

## Quick start

### 1. Start an `RpcServer`

```python
import asyncio
from collections.abc import AsyncIterable, AsyncIterator
from dataclasses import dataclass

from skir_rpc import Headers, RpcError, RpcServer, ServerCallContext
from skirout.service_skir import (
    Chat,
    ChatReply,
    GetUser,
    GetUserRequest,
    UploadLogs,
    UploadSummary,
    User,
    WatchUsers,
)


@dataclass(frozen=True)
class AuthContext:
    user_id: str


async def extract_auth(
    headers: Headers, ctx: ServerCallContext[AuthContext]
) -> AuthContext:
    token = headers.get("authorization")
    if not token or not token.startswith("Bearer "):
        raise RpcError("unauthenticated", "Missing bearer token")
    return AuthContext(user_id=token.removeprefix("Bearer "))


server = RpcServer[AuthContext](
    base_path="/myapi",
    response_compression="gzip",
    auth_extractor=extract_auth,
)


# 1. Unary RPC (Request -> Response)
async def get_user(req: GetUserRequest, ctx: ServerCallContext[AuthContext]) -> User:
    ctx.response_headers.set("x-served-by", "node-1")
    ctx.response_trailers.set("x-caller", ctx.auth.user_id)
    return await find_user(req.user_id)


# 2. Response-Streaming RPC (Request -> AsyncIterator[Response])
async def watch_users(req, ctx: ServerCallContext[AuthContext]):
    # Flush initial headers immediately before waiting for the first event
    ctx.flush_response_headers()
    while not ctx.is_cancelled:
        yield await next_user_event(req, ctx.cancelled)


# 3. Request-Streaming RPC (AsyncIterable[Request] -> Response)
async def upload_logs(
    requests: AsyncIterable, ctx: ServerCallContext[AuthContext]
) -> UploadSummary:
    count = 0
    async for entry in requests:
        await save_log(entry)
        count += 1
    return UploadSummary(accepted_count=count)


# 4. Bidirectional-Streaming RPC (AsyncIterable[Request] -> AsyncIterator[Response])
async def chat(requests: AsyncIterable) -> AsyncIterator[ChatReply]:
    async for msg in requests:
        yield ChatReply(text=f"Echo: {msg.text}")


server.add_method(GetUser, get_user)
server.add_method(WatchUsers, watch_users)
server.add_method(UploadLogs, upload_logs)
server.add_method(Chat, chat)


async def main() -> None:
    address = await server.listen(port=8787, host="0.0.0.0")
    print(f"Listening on {address.url}")
    # Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio
    try:
        await asyncio.Event().wait()
    finally:
        await server.shutdown(grace_period_secs=10.0)


if __name__ == "__main__":
    asyncio.run(main())
```

> **Push-writer alternative:** Prefer imperative `await writer.write(msg)` over `async def` generators (e.g. when pushing from event-listener callbacks)? Wrap your callback with `using_stream_writer`:
> `server.add_method(WatchUsers, using_stream_writer(my_push_callback))`.

---

### 2. Call methods (`StreamingRpcClient`)

```python
import asyncio
from skir_rpc import RetryPolicy, StreamingRpcClient
from skirout.service_skir import (
    Chat,
    ChatMessage,
    GetUser,
    GetUserRequest,
    UploadLogs,
    WatchUsers,
)


async def main() -> None:
    async with StreamingRpcClient(
        "http://127.0.0.1:8787/myapi",
        headers=lambda: {"authorization": f"Bearer {get_access_token()}"},
        request_compression="gzip",
        default_timeout_secs=5.0,
        wait_for_ready=True,
        keepalive_interval_secs=30.0,
        retry_policy=RetryPolicy(
            max_attempts=3,
            initial_backoff_secs=0.05,
            retryable_status_codes=("unavailable",),
        ),
    ) as client:
        # 1. Unary call (optionally inspect response headers & trailers via callbacks)
        user = await client.invoke_remote(
            GetUser,
            GetUserRequest(user_id="42"),
            on_headers=lambda h: print("Request ID:", h.get("x-request-id")),
            on_trailers=lambda t: print("Caller:", t.get("x-caller")),
        )

        # 2. Response-streaming call
        user_stream = client.invoke_remote(WatchUsers, watch_req, timeout_secs=60.0)
        async for event in user_stream:
            print("Event:", event)
            if should_stop(event):
                user_stream.cancel("done watching")  # Sends HTTP/2 RST_STREAM -> sets ctx.cancelled on server

        # 3. Request-streaming call (pass an Iterable/AsyncIterable to invoke_remote, or push via open_stream)
        summary = await client.invoke_remote(UploadLogs, [log1, log2, log3])

        async with client.open_stream(UploadLogs) as writable:
            await writable.write(log1)
            await writable.write(log2)
            writable.end()
            summary2 = await writable.response

        # 4. Full-duplex bidirectional streaming
        async with client.open_stream(Chat) as duplex:
            await duplex.write(ChatMessage(text="hello"))
            async for reply in duplex:
                print("Reply:", reply.text)
                duplex.end()


if __name__ == "__main__":
    asyncio.run(main())
```

---

## Errors & error details

Raise `RpcError` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` string literals, optional trailing `Headers`, and an optional string `detail` payload (e.g., JSON serialized from a Skir type):

```python
from skir import RpcError
from skirout.errors_skir import QuotaFailure

# Server side:
raise RpcError(
    "resource_exhausted",
    "API quota exceeded",
    detail=QuotaFailure.serializer.to_json_code(
        QuotaFailure(limit=100, subject="user:42")
    ),
    headers={"x-retry-after-ms": "1000"},
)

# Client side:
try:
    await client.invoke_remote(GetUser, req)
except RpcError as err:
    if err.code == "resource_exhausted":
        quota = (
            QuotaFailure.serializer.from_json_code(err.detail)
            if err.detail
            else None
        )
        retry_after = err.headers.get("x-retry-after-ms")
        print(err.code, err.message, quota, retry_after)
```

*(Note: raising a legacy `skir.ServiceError` inside an `RpcServer` handler is also supported and automatically mapped to the matching `RpcErrorCode`.)*

---

## Request headers & trailing headers

All clients and `RpcServer` use the immutable case-insensitive multi-value `Headers` container (`HeadersInit` on input, `Headers` on `on_headers`, `on_trailers`, and `ctx.request_headers`, plus `Headers.Builder` on `ctx.response_headers` and `ctx.response_trailers`):

```python
from skir import Headers

headers = (
    Headers.builder({"x-request-id": "req-123"})
    .append("x-tag", "blue")
    .append("x-tag", "green")
    .build()
)

await client.invoke_remote(GetUser, req, headers=headers)
```

---

## Deadlines & cascading cancellation

Set `timeout_secs` or `deadline` (`datetime`, Skir `Timestamp`, or epoch seconds `float`) on any call. When calling downstream services from inside a server handler, pass `parent_context=ctx` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.cancelled`):

```python
async def get_order_dashboard(req, ctx):
    user, orders = await asyncio.gather(
        user_client.invoke_remote(
            GetUser,
            GetUserRequest(user_id=req.user_id),
            parent_context=ctx,
        ),
        order_client.invoke_remote(
            ListOrders,
            ListOrdersRequest(user_id=req.user_id),
            parent_context=ctx,
        ),
    )
    return build_dashboard(user, orders)
```

---

## Load balancing, dynamic DNS & session scaling (`StreamingRpcClient`)

- **Static multi-endpoint pool:**
  ```python
  client = StreamingRpcClient(
      ["http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"],
      load_balancing_policy="round_robin",  # or "pick_first"
  )
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```python
  client = StreamingRpcClient(
      "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
      load_balancing_policy="round_robin",
      dns_refresh_interval_secs=30.0,  # Periodically diffs pod IPs without dropping healthy sessions
      max_sessions_per_endpoint=4,     # Scales HTTP/2 sessions per pod when MAX_CONCURRENT_STREAMS fills
      wait_for_ready=True,             # Waits with backoff during pod rollouts up to call deadline
  )
  ```

---

## TLS & mutual TLS (mTLS)

```python
from skir_rpc import RpcServer, StreamingRpcClient, TlsClientOptions, TlsServerOptions

server = RpcServer(
    tls=TlsServerOptions(
        cert="server-cert.pem",
        key="server-key.pem",
        ca="client-ca.pem",
        require_client_cert=True,  # Inspect verified cert via `ctx.tls_peer_certificate`
    )
)

client = StreamingRpcClient(
    "https://rpc.example.com:8443",
    tls=TlsClientOptions(
        ca="server-ca.pem",
        cert="client-cert.pem",
        key="client-key.pem",
    ),
)
```

---

## Interceptors

Both `ServerInterceptor` and `ClientInterceptor` use a single unified async-streaming signature that wraps unary and streaming RPCs alike:

```python
import time
import uuid


# Server logging & timing interceptor
async def server_timing_interceptor(call, next_handler):
    start = time.perf_counter()
    try:
        async for response in next_handler(call.requests):
            yield response
    finally:
        ms = (time.perf_counter() - start) * 1000.0
        print(f"{call.context.method.name} took {ms:.1f}ms")


server.use(server_timing_interceptor)


# Client header-injection interceptor
def client_correlation_interceptor(call, requests, next_handler):
    return next_handler(
        call.with_header("x-correlation-id", str(uuid.uuid4())), requests
    )


client.use(client_correlation_interceptor)
```

---

## Built-in health checking & server reflection

Built in on every `RpcServer` (health checking configurable via `enable_health_service`):

```python
# Update overall ("") or per-service health on the server:
server.set_health_status("orders", "SERVING")  # "SERVING" | "NOT_SERVING" | "UNKNOWN"

# 1. Unary RPC health check:
status = await client.check_health("orders")

# 2. Real-time streaming health watch:
async for next_status in client.watch_health("orders"):
    print("Orders health:", next_status)

# 3. Plain HTTP probe for Kubernetes / ALB load balancers:
# GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

# 4. Schema discovery & interactive Skir Studio UI:
# GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
# GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip` and `deflate` are built in (plus `br` when `brotli` is installed). To register custom codecs (e.g. Zstandard), implement the `CompressionCodec` protocol (`name`, `compress`, `decompress`) and pass `compression_codecs=[zstd_codec]` to `RpcServer` and `StreamingRpcClient`.

---

## See also

- [Skir for Python guide](https://skir.build/docs/python)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Python example repository](https://github.com/gepheum/skir-python-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir-client` on PyPI](https://pypi.org/project/skir-client/)
