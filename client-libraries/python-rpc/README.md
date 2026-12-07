# SkirRPC for Python (`skir-rpc`)

Full-featured `asyncio` HTTP/2 + HTTP/1.1 SkirRPC server and multiplexed HTTP/2 streaming client for Python.

## Features

- **All 4 RPC modes**:
  - Unary (`skir.Method`)
  - Response-streaming (`skir.ResponseStreamingMethod`)
  - Request-streaming (`skir.RequestStreamingMethod`)
  - Full-duplex bidirectional streaming (`skir.BidiStreamingMethod`)
- **Single-port HTTP/2 + HTTP/1.1 `RpcServer`**:
  - Multiplexed HTTP/2 (`h2` over TLS ALPN or cleartext `h2c`) for `StreamingRpcClient` across Python, TypeScript, and other languages
  - Chunked HTTP/1.1 framed streaming for browser `WebStreamingRpcClient` and RPC Studio
  - Unconditional HTTP/1.1 unary compatibility (`POST`, `GET`, `?list` reflection, `?studio` web UI) for `SimpleRpcClient` (`skir.ServiceClient`)
  - Built-in health service (`skir.health.Check`, `skir.health.Watch`, and HTTP `GET /healthz`)
  - Graceful shutdown (`GOAWAY` + draining in-flight calls)
- **Multiplexed HTTP/2 `StreamingRpcClient`**:
  - Single-connection stream multiplexing & automatic session scaling up to `max_sessions_per_endpoint`
  - Static multi-endpoint & dynamic `dns:///host:port` / `dns+https:///host:port` client-side load balancing (`round_robin` and `pick_first`)
  - `wait_for_ready`, HTTP/2 `PING` keepalives, deadlines & cascading `parent_context` cancellation, unary retries with exponential backoff & jitter
- **Compression, Metadata, Errors & Security**:
  - Per-message `gzip`, `deflate`, optional Brotli (`pip install "skir-rpc[brotli]"`), and custom `CompressionCodec` plugins with zip-bomb protection
  - Case-insensitive multi-value `Headers` & trailers (`on_headers`, `on_trailers`)
  - Structured `RpcErrorCode` + `RpcError` with strongly typed Skir error details (`err.with_detail(Serializer, value)` / `err.get_detail(Serializer)`)
  - TLS & mutual TLS (mTLS) with peer certificate inspection
  - Unified client & server streaming interceptors

## Compatibility Matrix

| Client | Package | Compatible Services | Supported Methods |
| :--- | :--- | :--- | :--- |
| `SimpleRpcClient` (`ServiceClient`) | `skir-client` (`import skir`) | HTTP/1.1 (`skir.Service`, `skir.ServiceAsync`) and HTTP/2 (`skir_rpc.RpcServer`) | Unary (`Method`) |
| `StreamingRpcClient` | `skir-rpc` (`import skir_rpc`) | HTTP/2 (`skir_rpc.RpcServer`, TypeScript `RpcServer`) | Unary, response-streaming, request-streaming, bidi-streaming |

## Quick Start

### Server (`RpcServer`)

```python
import asyncio
from collections.abc import AsyncIterable, AsyncIterator
import skir
from skir_rpc import RpcServer, ServerCallContext

Ping = skir.Method("Ping", 1, skir.primitive_serializer("string"), skir.primitive_serializer("string"))
Countdown = skir.ResponseStreamingMethod(
    "Countdown", 2, skir.primitive_serializer("int32"), skir.primitive_serializer("int32")
)
Chat = skir.BidiStreamingMethod(
    "Chat", 3, skir.primitive_serializer("string"), skir.primitive_serializer("string")
)


async def handle_ping(msg: str, ctx: ServerCallContext[None]) -> str:
    return f"pong: {msg}"


async def handle_countdown(start: int, ctx: ServerCallContext[None]) -> AsyncIterator[int]:
    for n in range(start, -1, -1):
        if ctx.is_cancelled:
            return
        yield n
        await asyncio.sleep(0.1)


async def handle_chat(messages: AsyncIterable[str]) -> AsyncIterator[str]:
    async for msg in messages:
        yield msg.upper()


async def main() -> None:
    server = RpcServer()
    server.add_method(Ping, handle_ping)
    server.add_method(Countdown, handle_countdown)
    server.add_method(Chat, handle_chat)

    addr = await server.listen(port=8787)
    print(f"Listening on {addr.url} (Studio: {addr.url}?studio)")
    await asyncio.Event().wait()


if __name__ == "__main__":
    asyncio.run(main())
```

### Client (`StreamingRpcClient`)

```python
import asyncio
from skir_rpc import StreamingRpcClient


async def main() -> None:
    async with StreamingRpcClient("http://127.0.0.1:8787") as client:
        # Unary
        reply = await client.invoke_remote(Ping, "hello")

        # Response-streaming
        async for tick in client.invoke_remote(Countdown, 3):
            print("tick:", tick)

        # Push-based bidirectional streaming
        async with client.open_stream(Chat) as stream:
            await stream.write("hello")
            await stream.write("skir")
            stream.end()
            async for echoed in stream:
                print("echo:", echoed)


if __name__ == "__main__":
    asyncio.run(main())
```
