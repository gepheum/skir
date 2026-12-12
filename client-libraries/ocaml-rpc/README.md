# SkirRPC for OCaml (`skir_rpc`)

HTTP/2 streaming RPC server and client for OCaml — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (OCaml, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, Dart, and 10 more).

Define your data models and RPC methods once in `.skir` files, generate idiomatic OCaml code with `npx skir gen`, and talk between OCaml services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl`, built-in RPC Studio, and backends in any supported language—powered by pure OCaml HTTP/2 + HPACK framing with lightweight C bindings to OpenSSL and `zlib`.

> New to Skir? See the [OCaml guide](https://skir.build/docs/ocaml), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.
- **Consistent client ladder (`invoke_remote` + immutable `Skir.Headers` everywhere):**
  - `Skir.Simple_rpc_client` (`skir_client`) — zero-extra-dependency HTTP/1.1 unary client (`POST`) compatible with both HTTP/1.1 services (`Skir.Service`) and HTTP/2 services (`Skir_rpc.Rpc_server`).
  - `Skir_rpc.Streaming_rpc_client` (`skir_rpc`) — full-duplex multiplexed HTTP/2 client (`h2` TLS/mTLS & cleartext `h2c`) supporting all 4 RPC modes, connection pooling, `dns:///` & `dns+https:///` load balancing, `wait_for_ready`, `PING` keepalives, unary retries, `gzip`/`deflate` compression, and interceptors.
- **Self-hosted HTTP/2 + HTTP/1.1 server (`Rpc_server`):** Serves HTTP/2 (`h2` TLS/mTLS ALPN or cleartext `h2c` prior-knowledge `"PRI "` peek) and HTTP/1.1 (`POST`, `GET` query-string for browser clients, chunked `application/skir` for `WebStreamingRpcClient`, `?list`, `?studio`, `GET /healthz`, `OPTIONS` CORS) on a **single port**, with graceful `GOAWAY` draining.
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and JSON for HTTP/1.1 unary calls) while decoding framed messages via `Skir.from_bytes` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & error details:** All 16 canonical error codes (`Skir.rpc_error_code`: `Cancelled`, `Not_found`, `Invalid_argument`, `Unauthenticated`, ...), initial & trailing `Skir.Headers`, and a plain UTF-8 string `detail` field (`Rpc_error.with_detail` / `err.detail`).
- **Compression:** Built-in `gzip` and `deflate` with streaming decompression-bomb protection (`max_receive_message_bytes`), plus pluggable custom codecs.
- **Built-in operational services:** Health checking (`check_health`, streaming `watch_health`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

Install `skir_client` and `skir_rpc` with `opam`:

```bash
opam pin add skir_client https://github.com/gepheum/skir-ocaml-client.git -y
opam pin add skir_rpc https://github.com/gepheum/skir-ocaml-rpc.git -y
```

Then add `skir_rpc` (and `skir_client`) to your `dune` library dependencies:

```lisp
(libraries skir_client skir_rpc)
```

Requires **OCaml >= 4.14**, **Dune >= 3.0**, OpenSSL (`libssl` / `libcrypto`), and `zlib` (`libz`).

### Choosing an RPC client

| Capability | `Skir.Simple_rpc_client` (`skir_client`) | `Skir_rpc.Streaming_rpc_client` (`skir_rpc`) |
|---|---|---|
| Underlying transport | `Unix` TCP HTTP/1.1 (`POST`) + pluggable `~transport` | Multiplexed HTTP/2 (`h2` TLS/mTLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`POST`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Skir.Service`) & HTTP/2 (`Rpc_server`) | HTTP/2 (`Rpc_server`) |
| Client-side LB & `dns:///` | Standard HTTP | `Round_robin`, `Pick_first`, periodic DNS refresh, `wait_for_ready`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, custom codecs |

---

## Quick start

### 1. Start an `Rpc_server`

```ocaml
open Skir_rpc

type auth_context = { user_id : string }

let () =
  let server =
    Rpc_server.create_with_auth
      ~base_path:"/myapi"
      ~response_compression:"gzip"
      ~auth_extractor:(fun headers ->
        match Headers.get_first "authorization" headers with
        | Some tok when String.length tok > 7 && String.sub tok 0 7 = "Bearer " ->
          { user_id = String.sub tok 7 (String.length tok - 7) }
        | _ -> Rpc_error.raise_error Skir.Unauthenticated "Missing bearer token")
      ()
  in

  (* 1. Unary RPC (Request -> Response) *)
  Rpc_server.add_method server get_user_method (fun req ctx ->
      Headers.Builder.set ctx.response_headers "x-served-by" "ocaml-1";
      Headers.Builder.set ctx.response_trailers "x-caller" ctx.auth.user_id;
      find_user req);

  (* 2. Response-Streaming RPC (Request -> Response Seq.t) *)
  Rpc_server.add_response_streaming_method server watch_users_method
    (Rpc_server.using_stream_writer (fun req writer ctx ->
         Rpc_server.flush_response_headers ctx;
         writer.write (next_event req)));

  (* 3. Request-Streaming RPC (Request stream_reader -> Response) *)
  Rpc_server.add_request_streaming_method server upload_logs_method
    (fun reader _ctx ->
      let count = ref 0 in
      Rpc_server.stream_reader_iter (fun _entry -> incr count) reader;
      !count);

  (* 4. Bidirectional-Streaming RPC (Request stream_reader -> Response Seq.t) *)
  Rpc_server.add_bidi_streaming_method server chat_method
    (Rpc_server.using_stream_writer (fun reader writer _ctx ->
         Rpc_server.stream_reader_iter
           (fun msg -> writer.write ("Echo: " ^ msg))
           reader));

  let addr = Rpc_server.listen ~port:8787 server in
  Printf.printf "Listening on %s\n%!" addr.url
  (* Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio *)
```

> **Push-writer alternative:** Prefer imperative `writer.write msg` over building a `Seq.t`? Wrap your handler with `Rpc_server.using_stream_writer (fun input writer ctx -> ...)`.

### 2. Call methods with `Streaming_rpc_client`

```ocaml
open Skir_rpc

let () =
  let client =
    Streaming_rpc_client.create
      ~default_headers:(Headers.of_list [ ("authorization", "Bearer secret") ])
      ~request_compression:"gzip"
      [ "http://127.0.0.1:8787/myapi" ]
  in

  (* 1. Unary *)
  let _ = Streaming_rpc_client.invoke_remote client get_user_method req in

  (* 2. Response streaming *)
  (match Streaming_rpc_client.invoke_response_stream client watch_users_method req with
  | Ok stream ->
    ignore (Streaming_rpc_client.response_stream_to_list stream);
    stream.cancel ()
  | Error err -> prerr_endline (Rpc_error.to_string err));

  (* 3. Request streaming (push-based) *)
  (match Streaming_rpc_client.open_client_stream client upload_logs_method with
  | Ok call ->
    ignore (call.write "log-1");
    ignore (call.write "log-2");
    call.end_write ();
    ignore (call.response ())
  | Error err -> prerr_endline (Rpc_error.to_string err));

  (* 4. Bidirectional streaming *)
  (match Streaming_rpc_client.open_bidi_stream client chat_method with
  | Ok call ->
    ignore (call.write "hello");
    ignore (call.next ());
    call.end_write ();
    call.cancel ()
  | Error err -> prerr_endline (Rpc_error.to_string err));

  Streaming_rpc_client.close client
```

---

## Errors & error details

Handlers raise `Rpc_error.Rpc_exn` (or `Rpc_error.raise_error`) with any of the 16 canonical `Skir.rpc_error_code` variants and an optional plain UTF-8 string `detail` (for example a JSON-serialized Skir struct):

```ocaml
(* Server *)
let err =
  Rpc_error.create Skir.Resource_exhausted "Daily quota exceeded"
  |> Rpc_error.with_detail
       (Skir.to_dense_json_code quota_failure_serializer failure_record)
in
raise (Rpc_error.Rpc_exn err)

(* Client *)
match Streaming_rpc_client.invoke_remote client my_method req with
| Error err ->
  if err.detail <> "" then (
    match Skir.from_json_code quota_failure_serializer err.detail with
    | Ok detail -> ...
    | Error _ -> ...)
  else ...
| Ok resp -> ...
```

---

## Request headers & trailing headers

`Skir.Headers` is an immutable, case-insensitive, multi-value container (`empty`, `of_list`, `from_multi_map`, `set`, `append`, `delete`, `get`, `get_first`, `get_all`, `has`, `entries`, `to_multi_map`, `overridden_with`, `merged_with`).

- Set default client headers via `~default_headers` on `Streaming_rpc_client.create` or `Simple_rpc_client.create`, and override per call via `call_options.headers`.
- On the server, inspect `ctx.request_headers` and mutate `ctx.response_headers` / `ctx.response_trailers` via `Headers.Builder.set` / `Headers.Builder.append`.
- On the client, observe response headers and trailers via `call_options.on_headers` / `call_options.on_trailers` or `stream.headers ()` / `stream.trailers ()`.

---

## Deadlines & cascading cancellation

- Set per-call deadlines via `call_options.timeout_ms` or `call_options.deadline_epoch_ms` (transmitted via `skir-timeout`).
- Pass `parent_context = Some (Streaming_rpc_client.parent_context_of ctx)` in a server handler's downstream `call_options` to automatically propagate the earlier deadline and link upstream cancellation (`RST_STREAM(CANCEL)`) to downstream calls.

---

## Load balancing & dynamic DNS

- Pass multiple static URLs or a `dns:///host:port/path` (cleartext `h2c`) / `dns+https:///host:port/path` (`h2` TLS) target to `Streaming_rpc_client.create`.
- Configure `~load_balancing_policy:Round_robin` (default) or `Pick_first`, optional `~dns_resolver`, `~dns_refresh_interval_ms` (default `30_000`), `~keepalive_interval_ms` / `~keepalive_timeout_ms` (default `5000`), `wait_for_ready = true`, and opt-in unary `~retry_policy:Streaming_rpc_client.default_retry_policy`.

---

## TLS & mTLS

Pass `~tls:{ cert_pem; key_pem; ca_pem; require_client_cert }` to `Rpc_server.create` and `~tls:{ ca_pem; cert_pem; key_pem; insecure_skip_verify; server_name_override }` to `Streaming_rpc_client.create`. Both inline PEM strings and file paths are supported. When `require_client_cert = true`, verified peer certificate subjects are exposed via `ctx.client_cert_subject`.

---

## Interceptors

- **Server interceptors:** `server_interceptor = 'auth server_intercept_call -> (unit -> unit) -> unit`
- **Client interceptors:** `client_interceptor = client_intercept_call -> (unit -> unit) -> unit` (mutate headers via `Streaming_rpc_client.with_header` / `with_headers`).

---

## Built-in health checking & server reflection

- `Rpc_server` automatically enables `skir.health.Check` (`-1`), `skir.health.Watch` (`-2`), and HTTP `GET /healthz?service=...`. Update status at runtime with `Rpc_server.set_health_status server ~service:"" Health.Not_serving`.
- Clients can call `Streaming_rpc_client.check_health` and `Streaming_rpc_client.watch_health`.
- Reflection (`?list`) and interactive Skir Studio (`?studio`) are served automatically on the same port.

---

## Custom compression codecs

Provide custom `Compression.codec` records via `~custom_codecs` on both `Rpc_server.create` and `Streaming_rpc_client.create`, then select them via `~response_compression` / `~request_compression`.

---

## See also

- [Skir for OCaml guide](https://skir.build/docs/ocaml)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [Full OCaml example repository](https://github.com/gepheum/skir-ocaml-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir_client` on GitHub](https://github.com/gepheum/skir-ocaml-client)
