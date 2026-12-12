# SkirRPC for Roc (`skir-roc-rpc`)

Streaming RPC server and client for Roc 0.1.0 — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (Roc, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, Dart, and 10 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic Roc code with `npx skir gen`, and talk between Roc services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl`, built-in RPC Studio, and backends in any supported language.

It implements the wire-compatible SkirRPC `application/skir` 5-byte length-prefixed framing protocol, `skir-timeout` header encoding/parsing, built-in health checking (`skir.health.Check`, `skir.health.Watch`, and `GET /healthz`), a platform-agnostic `RpcServer` supporting all 4 RPC modes (plus HTTP/1.1 `?list`, `?studio`, and `GET`/`POST` unary), and `StreamingRpcClient`.

> New to Skir? See the [Roc guide](https://skir.build/docs/roc), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Roc 0.1.0 platform architecture

In Roc 0.1.0, packages are pure (or effectful only through host-platform-supplied callbacks) and do not open raw TCP, TLS, or HTTP/2 sockets directly — the **host platform** owns network I/O and exposes `http.Request` / `http.Response` (from `roc-lang/http`).

`SkirRpc` is designed specifically for this model:

- **`RpcServer`** takes an incoming `http.Request` (from `basic-webserver`, a serverless/edge Roc platform, or a custom HTTP/2 host platform) and returns an `http.Response`. It transparently handles both framed `application/skir` requests (all 4 RPC cardinalities) and HTTP/1.1 simple unary requests (`?studio`, `?list`, `GET` query unary, `POST` colon/JSON unary) plus `GET /healthz`.
- **`StreamingRpcClient`** builds framed `application/skir` `http.Request` values and decodes `http.Response` frames (including terminal `0x02` End-Of-Stream status, string error detail, and trailing headers), invoking a platform-supplied `send! : Request => Try(Response, Str)` callback (such as `Http.send!` in `basic-cli`).
- **Incremental `FrameDecoder`** lets custom streaming platforms push chunks as they arrive and detect truncated frames (`DataLoss`), unknown flags (`Internal`), and oversized messages (`ResourceExhausted`).

## Features

- **All 4 RPC Cardinalities:** Unary (`Method`), Server-Streaming (`ResponseStreamingMethod`), Client-Streaming (`RequestStreamingMethod`), and Bidirectional-Streaming (`BidiStreamingMethod`).
- **Wire-Compatible 5-Byte Framing (`application/skir`):** Exact `[flags: u8][length: u32 BE][payload]` framing and terminal `0x02` End-Of-Stream JSON envelope (`{ code, message?, detail?, trailers? }`) compatible with TypeScript, Python, Kotlin, Go, Rust, and all other SkirRPC implementations.
- **Unconditional Superset of `Service`:** `RpcServer` serves `POST /rpc/{Method}:{Number}` (`application/skir`), `GET /rpc/healthz`, `GET /rpc?list`, `GET /rpc?studio`, and HTTP/1.1 `GET`/`POST` unary calls on the same endpoint.
- **Structured Errors & String Detail:** Canonical 16-code `Skir.RpcError` with an optional plain UTF-8 string `detail` (`with_detail`, `.detail`), serialized as JSON or percent-encoded in `skir-detail`.
- **Interceptors, Headers & Trailing Metadata:** `ServerInterceptor`, `ClientInterceptor`, immutable case-insensitive multi-value `Skir.Headers`, and response trailers in `0x02` envelopes.
- **Deadlines & Built-in Health:** `skir-timeout` (`n`/`u`/`m`/`S`/`M`/`H`), `GET /healthz?service=...`, `skir.health.Check` (`-1`), and `skir.health.Watch` (`-2`).

## Installation

Add both `skir` (`skir-roc-client`) and `skir_rpc` (`skir-roc-rpc`) in your Roc `app` header:

```roc
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/<version>/<bundle>.tar.zst",
	skir_rpc: "https://github.com/gepheum/skir-roc-rpc/releases/download/<version>/<bundle>.tar.zst",
}
```

## Choosing an RPC client / server

| Use Case | Package | Type |
| :--- | :--- | :--- |
| Embedded HTTP/1.1 unary JSON endpoints | `skir` (`skir-roc-client`) | `Skir.Service` / `Skir.EffectfulService` |
| Lightweight HTTP/1.1 `POST` unary client | `skir` (`skir-roc-client`) | `Skir.SimpleRpcClient` |
| All 4 RPC modes, `application/skir` framing, trailers, interceptors, `/healthz` | `skir_rpc` (`skir-roc-rpc`) | `SkirRpc.RpcServer` |
| Framed `application/skir` client (all 4 modes, interceptors, trailers, health) | `skir_rpc` (`skir-roc-rpc`) | `SkirRpc.StreamingRpcClient` |

## Quick start

### Server (`RpcServer`)

```roc
import skir.Skir
import skir_rpc.SkirRpc

server =
	SkirRpc.RpcServer.with_options({
		base_path: "/rpc",
		enable_cors: True,
	})
		.add_unary_method(
			my_unary_method,
			|req, ctx| Ok((handle_unary(req, ctx), Skir.Headers.empty.set("x-done", "true"))),
		)
		.add_response_streaming_method(
			my_server_stream_method,
			|req, _ctx| Ok((generate_items(req), Skir.Headers.empty)),
		)
		.add_request_streaming_method(
			my_client_stream_method,
			|reqs, _ctx| Ok((aggregate(reqs), Skir.Headers.empty)),
		)
		.add_bidi_streaming_method(
			my_bidi_method,
			|reqs, _ctx| Ok((transform_all(reqs), Skir.Headers.empty)),
		)

# Inside your Roc web platform's HTTP handler:
handle_request = |http_req| server.handle_http_request(http_req, {})
```

### Client (`StreamingRpcClient`)

```roc
import skir.Skir
import skir_rpc.SkirRpc

client = SkirRpc.StreamingRpcClient.with_options(
	"http://localhost:8787/rpc",
	{
		default_headers: Skir.Headers.empty.set("authorization", "Bearer my-token"),
	},
)?

# Invoke with your platform's HTTP send! callback (e.g., Http.send! in basic-cli):
unary_res = client.invoke_unary!(send!, my_unary_method, req, { timeout_ms: Some(5_000) })?
stream_res = client.invoke_response_streaming!(send!, my_server_stream_method, req, {})?
upload_res = client.invoke_request_streaming!(send!, my_client_stream_method, req_list, {})?
bidi_res = client.invoke_bidi_streaming!(send!, my_bidi_method, req_list, {})?
```

## Errors & error details

```roc
err =
	Skir.RpcError.new(ResourceExhausted, "quota exceeded")
		.with_detail(QuotaFailure.serializer().to_dense_json(quota_failure))

# On the client:
if !Str.is_empty(err.detail) {
	match QuotaFailure.serializer().from_json(err.detail) {
		Ok(detail) => handle_quota(detail)
		Err(_) => handle_generic(err)
	}
} else {
	handle_generic(err)
}
```

## Built-in health checking

`RpcServer` enables health checking by default (`enable_health_service = True`), registering `""` as `Serving`:

- `GET {base_path}/healthz` (or `?service=billing`) returns `200 SERVING`, `503 NOT_SERVING`, or `404 SERVICE_UNKNOWN`.
- `client.check_health!(send!, "", {})` calls `skir.health.Check` (`-1`).
- `client.watch_health!(send!, "billing", {})` calls `skir.health.Watch` (`-2`).
- Update health status via `server.set_health_status("billing", NotServing)`.

## Development

```sh
./pre_commit.sh
```

This checks formatting (`roc fmt --check .`) and runs all unit and wire-format tests (`roc test SkirRpc.roc`).

---

## See also

- [Skir for Roc guide](https://skir.build/docs/roc)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full Roc example repository](https://github.com/gepheum/skir-roc-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir-roc-client` on GitHub](https://github.com/gepheum/skir-roc-client)
