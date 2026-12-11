import gleam/bit_array
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import skir_client/headers.{type Headers}
import skir_client/method.{
  type BidiStreamingMethod, type Method, type MethodMetadata,
  type RequestStreamingMethod, type ResponseStreamingMethod,
}
import skir_client/rpc_error.{type RpcError}
import skir_client/serializer
import skir_client/type_descriptor
import skir_rpc/compression.{type CompressionCodec}
import skir_rpc/framing
import skir_rpc/health.{type ServingStatus}
import skir_rpc/internal/sys.{type CancelToken, type Cell, type HealthRegistry}
import skir_rpc/stream.{type StreamReader, type StreamWriter}
import skir_rpc/timeout
import skir_rpc/tls.{type TlsServerOptions}

const default_studio_url = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js"

const default_max_message_bytes = 4_194_304

const default_max_concurrent_streams = 256

const default_header_read_timeout_ms = 30_000

const default_idle_timeout_ms = 60_000

// =============================================================================
// Public Types
// =============================================================================

/// Context passed to every `RpcServer` method handler and `ServerInterceptor`.
pub opaque type ServerCallContext(auth_meta) {
  ServerCallContext(
    /// Authentication metadata returned by `auth_extractor`.
    auth: auth_meta,
    /// Incoming request headers (immutable, case-insensitive).
    request_headers: Headers,
    /// Optional call deadline as Unix epoch milliseconds (parsed from
    /// `skir-timeout`).
    deadline_epoch_ms: Option(Int),
    /// Verified client certificate DER bytes when mTLS is enabled.
    peer_cert_der: Option(BitArray),
    resp_headers_cell: Cell(Headers),
    resp_trailers_cell: Cell(Headers),
    cancel_token: CancelToken,
    flush_fn: fn() -> Nil,
  )
}

/// Returns the authentication metadata produced by `auth_extractor`.
pub fn auth(ctx: ServerCallContext(auth_meta)) -> auth_meta {
  ctx.auth
}

/// Returns the immutable incoming request headers.
pub fn request_headers(ctx: ServerCallContext(auth_meta)) -> Headers {
  ctx.request_headers
}

/// Returns the call deadline in Unix epoch milliseconds, if `skir-timeout` was
/// provided by the client.
pub fn deadline_epoch_ms(ctx: ServerCallContext(auth_meta)) -> Option(Int) {
  ctx.deadline_epoch_ms
}

/// Returns the verified peer certificate DER bytes on mTLS connections, if any.
pub fn peer_cert_der(ctx: ServerCallContext(auth_meta)) -> Option(BitArray) {
  ctx.peer_cert_der
}

/// Returns `True` if the call has been cancelled (by client `RST_STREAM`,
/// disconnect, or deadline expiration).
pub fn is_cancelled(ctx: ServerCallContext(auth_meta)) -> Bool {
  sys.cancel_is_cancelled(ctx.cancel_token)
}

/// Registers a callback invoked immediately when the call is cancelled.
/// If already cancelled, invokes `callback` right away.
pub fn on_cancel(
  ctx: ServerCallContext(auth_meta),
  callback: fn() -> Nil,
) -> Nil {
  sys.cancel_on_cancel(ctx.cancel_token, callback)
}

/// Sets (replaces) an initial response header to be sent before the first
/// response frame.
pub fn set_response_header(
  ctx: ServerCallContext(auth_meta),
  name: String,
  value: String,
) -> Nil {
  let _ =
    sys.cell_update(ctx.resp_headers_cell, fn(h) { headers.set(h, name, value) })
  Nil
}

/// Appends an initial response header value.
pub fn append_response_header(
  ctx: ServerCallContext(auth_meta),
  name: String,
  value: String,
) -> Nil {
  let _ =
    sys.cell_update(ctx.resp_headers_cell, fn(h) {
      headers.append(h, name, value)
    })
  Nil
}

/// Returns the current initial response headers.
pub fn response_headers(ctx: ServerCallContext(auth_meta)) -> Headers {
  sys.cell_get(ctx.resp_headers_cell)
}

/// Sets (replaces) a trailing response header delivered in the terminal `0x02`
/// End-Of-Stream envelope.
pub fn set_response_trailer(
  ctx: ServerCallContext(auth_meta),
  name: String,
  value: String,
) -> Nil {
  let _ =
    sys.cell_update(ctx.resp_trailers_cell, fn(h) {
      headers.set(h, name, value)
    })
  Nil
}

/// Appends a trailing response header value.
pub fn append_response_trailer(
  ctx: ServerCallContext(auth_meta),
  name: String,
  value: String,
) -> Nil {
  let _ =
    sys.cell_update(ctx.resp_trailers_cell, fn(h) {
      headers.append(h, name, value)
    })
  Nil
}

/// Returns the current trailing response headers.
pub fn response_trailers(ctx: ServerCallContext(auth_meta)) -> Headers {
  sys.cell_get(ctx.resp_trailers_cell)
}

/// Flushes initial HTTP `200` response headers immediately (useful at the
/// start of long-lived response-streaming or bidi-streaming handlers before
/// emitting the first message).
pub fn flush_response_headers(ctx: ServerCallContext(auth_meta)) -> Nil {
  ctx.flush_fn()
}

/// Converts `ctx` into a type-erased `ParentContext` that can be passed to
/// `CallOptions.parent_context` on `StreamingRpcClient` to cascade deadlines
/// and cancellation automatically to downstream RPCs.
pub fn as_parent_context(ctx: ServerCallContext(auth_meta)) -> sys.ParentContext {
  sys.ParentContext(
    deadline_epoch_ms: ctx.deadline_epoch_ms,
    cancel_token: ctx.cancel_token,
  )
}

/// Information passed to `error_logger` and `can_send_unknown_error_message`
/// when a server handler returns an error.
pub type ServerErrorInfo(auth_meta) {
  ServerErrorInfo(
    error: RpcError,
    method: MethodMetadata,
    context: ServerCallContext(auth_meta),
  )
}

/// Metadata passed to a `ServerInterceptor`.
pub type ServerInterceptCall(auth_meta) {
  ServerInterceptCall(
    method: MethodMetadata,
    context: ServerCallContext(auth_meta),
  )
}

/// Server-side interceptor wrapping every RPC invocation.
///
/// Invoke `next()` to proceed to the next interceptor or the method handler.
pub type ServerInterceptor(auth_meta) =
  fn(ServerInterceptCall(auth_meta), fn() -> Result(Nil, RpcError)) ->
    Result(Nil, RpcError)

/// Configuration options for `RpcServer`.
pub type RpcServerOptions(auth_meta) {
  RpcServerOptions(
    /// Optional URL path prefix (e.g. `"/myapi"`). Defaults to `""`.
    base_path: String,
    /// Extracts authentication metadata from incoming request headers.
    /// Return `Error(rpc_error.new(rpc_error.Unauthenticated, "..."))` to
    /// reject unauthenticated calls.
    auth_extractor: fn(Headers) -> Result(auth_meta, RpcError),
    /// Outbound response compression encoding (`"identity"`, `"gzip"`,
    /// `"deflate"`, or a custom codec name). Defaults to `"identity"`.
    response_compression: String,
    /// Minimum uncompressed payload size in bytes before compressing an
    /// outbound frame. Defaults to `256`.
    min_compression_bytes: Int,
    /// Maximum allowed inbound message size in bytes (both wire and
    /// decompressed, protecting against zip bombs). Defaults to 4 MiB.
    max_receive_message_bytes: Int,
    /// Maximum allowed outbound message size in bytes. Defaults to 4 MiB.
    max_send_message_bytes: Int,
    /// Whether to preserve unrecognized fields when deserializing incoming
    /// requests. Defaults to `False`.
    ///
    /// **WARNING:** Only enable this for data from trusted sources. Malicious
    /// actors could inject fields with IDs not yet defined in your schema. If
    /// you preserve this data and later define those IDs in a future schema
    /// version, the injected data could be deserialized as valid fields,
    /// leading to security vulnerabilities or data corruption.
    keep_unrecognized_values: Bool,
    /// Maximum allowed container nesting depth when deserializing incoming
    /// request payloads (both Skir binary and JSON).
    ///
    /// Setting a non-negative limit protects the server from denial-of-service
    /// attacks (such as stack exhaustion) caused by maliciously crafted, deeply
    /// nested payloads. Requests exceeding this limit are rejected with
    /// `InvalidArgument` (framed) or HTTP 400 (HTTP/1.1 unary) before recursive
    /// parsing occurs.
    ///
    /// Negative values disable the check. Defaults to `128`.
    max_nesting_depth: Int,
    /// Whether to handle CORS `OPTIONS` preflight requests and emit CORS
    /// headers. Defaults to `True`.
    enable_cors: Bool,
    /// Whether to enable the built-in health service (`skir.health.Check`,
    /// `skir.health.Watch`, and `GET {base_path}/healthz`). Defaults to `True`.
    enable_health_service: Bool,
    /// JavaScript bundle URL for the built-in Skir Studio UI (`?studio`).
    ///
    /// Only used when `expose_schema` is `True` (the default).
    studio_app_js_url: String,
    /// Whether to expose the service's method signatures and schema via the
    /// `?list` reflection endpoint and the `?studio` (or empty query) Skir
    /// Studio web UI.
    ///
    /// Set to `False` in production if you do not want clients to inspect your
    /// service's schema or access Skir Studio. When `False`, requests to
    /// `?list`, `?studio`, or an empty query return HTTP 404 (`"not found"`),
    /// while normal RPC calls continue to work.
    ///
    /// Defaults to `True`.
    expose_schema: Bool,
    /// Predicate controlling whether internal/unknown error messages may be
    /// forwarded to clients. Defaults to always returning `False`.
    can_send_unknown_error_message: fn(ServerErrorInfo(auth_meta)) -> Bool,
    /// Optional error logging callback invoked on handler errors.
    error_logger: fn(ServerErrorInfo(auth_meta)) -> Nil,
    /// Additional custom compression codecs.
    codecs: List(CompressionCodec),
    /// Server interceptors applied in order around every method invocation.
    interceptors: List(ServerInterceptor(auth_meta)),
    /// Optional TLS / mTLS server configuration.
    tls: Option(TlsServerOptions),
    /// Maximum number of concurrent active HTTP/2 streams permitted per
    /// connection (`SETTINGS_MAX_CONCURRENT_STREAMS`). Defaults to `256`.
    max_concurrent_streams: Int,
    /// Maximum number of client `RST_STREAM` frames allowed per 10-second
    /// window on a single HTTP/2 connection before closing with
    /// `GOAWAY(ENHANCE_YOUR_CALM)` (CVE-2023-44487 protection).
    /// `0` uses `max(max_concurrent_streams * 2, 100)`. Defaults to `0`.
    max_rapid_resets: Int,
    /// Maximum time in milliseconds allowed to read an HTTP/1.1 request head
    /// or HTTP/2 connection preface (Slowloris protection). Defaults to `30_000`.
    header_read_timeout_ms: Int,
    /// Maximum time in milliseconds an HTTP/2 connection with no active
    /// streams may remain idle before being closed cleanly. Defaults to `60_000`.
    idle_timeout_ms: Int,
  )
}

/// Returns default `RpcServerOptions` with `Nil` auth metadata.
pub fn default_options() -> RpcServerOptions(Nil) {
  default_options_with_auth(fn(_headers) { Ok(Nil) })
}

/// Returns default `RpcServerOptions` with a custom `auth_extractor`.
pub fn default_options_with_auth(
  auth_extractor: fn(Headers) -> Result(auth_meta, RpcError),
) -> RpcServerOptions(auth_meta) {
  RpcServerOptions(
    base_path: "",
    auth_extractor: auth_extractor,
    response_compression: "identity",
    min_compression_bytes: 256,
    max_receive_message_bytes: default_max_message_bytes,
    max_send_message_bytes: default_max_message_bytes,
    keep_unrecognized_values: False,
    max_nesting_depth: 128,
    enable_cors: True,
    enable_health_service: True,
    studio_app_js_url: default_studio_url,
    expose_schema: True,
    can_send_unknown_error_message: fn(_info) { False },
    error_logger: fn(_info) { Nil },
    codecs: [],
    interceptors: [],
    tls: None,
    max_concurrent_streams: default_max_concurrent_streams,
    max_rapid_resets: 0,
    header_read_timeout_ms: default_header_read_timeout_ms,
    idle_timeout_ms: default_idle_timeout_ms,
  )
}

/// Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server.
///
/// `RpcServer` is an unconditional wire superset of `Service`:
/// - On TLS ports, negotiates ALPN `["h2", "http/1.1"]` (with optional mTLS).
/// - On cleartext ports, peeks the first 4 bytes (`"PRI "`) to demultiplex
///   HTTP/2 prior knowledge (`h2c`) and HTTP/1.1 on the exact same port.
/// - Serves all 4 framed SkirRPC modes (`application/skir`), HTTP/1.1 unary
///   `SimpleRpcClient` (`POST` & `GET`), `?list`, `?studio`, `GET /healthz`,
///   and `OPTIONS` CORS.
pub opaque type RpcServer(auth_meta) {
  RpcServer(
    options: RpcServerOptions(auth_meta),
    by_number: Dict(Int, RegisteredMethod(auth_meta)),
    by_name: Dict(String, RegisteredMethod(auth_meta)),
    health_registry: HealthRegistry,
  )
}

/// A live, listening `RpcServer` instance returned by `listen` / `listen_on`.
pub opaque type RunningServer(auth_meta) {
  RunningServer(
    mgr_pid: ServerMgrPid,
    scheme: String,
    host: String,
    port: Int,
    url: String,
    health_registry: HealthRegistry,
  )
}

/// Returns the full base URL of a running server (e.g. `"http://127.0.0.1:54321/myapi"`).
pub fn url(running: RunningServer(auth_meta)) -> String {
  running.url
}

/// Returns the bound host of a running server.
pub fn host(running: RunningServer(auth_meta)) -> String {
  running.host
}

/// Returns the bound port of a running server.
pub fn port(running: RunningServer(auth_meta)) -> Int {
  running.port
}

// =============================================================================
// Server Construction & Method Registration
// =============================================================================

/// Creates a new `RpcServer` with default options (`Nil` auth metadata).
pub fn new() -> RpcServer(Nil) {
  new_with_options(default_options())
}

/// Creates a new `RpcServer` with custom `RpcServerOptions`.
pub fn new_with_options(
  options: RpcServerOptions(auth_meta),
) -> RpcServer(auth_meta) {
  let norm_base = normalize_base_path(options.base_path)
  RpcServer(
    options: RpcServerOptions(..options, base_path: norm_base),
    by_number: dict.new(),
    by_name: dict.new(),
    health_registry: sys.health_new(),
  )
}

/// Sets the health status for `service_name` (use `""` for overall server
/// health) before starting the server.
pub fn set_health_status(
  server: RpcServer(auth_meta),
  service_name: String,
  status: ServingStatus,
) -> RpcServer(auth_meta) {
  sys.health_set(
    server.health_registry,
    service_name,
    health.serving_status_to_string(status),
  )
  server
}

/// Updates the health status for `service_name` on an already-running server,
/// immediately notifying all active `skir.health.Watch` streams.
pub fn set_running_health_status(
  running: RunningServer(auth_meta),
  service_name: String,
  status: ServingStatus,
) -> Nil {
  sys.health_set(
    running.health_registry,
    service_name,
    health.serving_status_to_string(status),
  )
}

/// Registers a unary RPC method (`request -> Result(response, RpcError)`).
pub fn add_method(
  server: RpcServer(auth_meta),
  m: Method(req, res),
  handler: fn(req, ServerCallContext(auth_meta)) -> Result(res, RpcError),
) -> RpcServer(auth_meta) {
  let meta = method.unary_metadata(m)
  let req_td =
    m.request_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()
  let res_td =
    m.response_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()

  let framed_handler = fn(
    reader: StreamReader(BitArray),
    writer: StreamWriter(BitArray),
    ctx: ServerCallContext(auth_meta),
    keep_unrecognized: Bool,
    max_nesting_depth: Int,
  ) {
    use first_opt <- result.try(stream.next(reader))
    case first_opt {
      None ->
        Error(rpc_error.new(
          rpc_error.InvalidArgument,
          "Missing request message for unary method " <> m.name,
        ))
      Some(req_bytes) -> {
        use req <- result.try(
          serializer.from_bytes_with_options(
            m.request_serializer,
            req_bytes,
            keep_unrecognized_values: keep_unrecognized,
            max_nesting_depth: max_nesting_depth,
          )
          |> result.map_error(fn(e) {
            rpc_error.new(rpc_error.InvalidArgument, "Invalid request: " <> e)
          }),
        )
        use res <- result.try(handler(req, ctx))
        let res_bytes = serializer.to_bytes(m.response_serializer, res)
        stream.write(writer, res_bytes)
      }
    }
  }

  let simple_handler = fn(
    req_json: String,
    readable: Bool,
    ctx: ServerCallContext(auth_meta),
    keep_unrecognized: Bool,
    max_nesting_depth: Int,
  ) {
    use req <- result.try(
      serializer.from_json_code_with_options(
        m.request_serializer,
        req_json,
        keep_unrecognized_values: keep_unrecognized,
        max_nesting_depth: max_nesting_depth,
      )
      |> result.map_error(fn(e) {
        rpc_error.new(rpc_error.InvalidArgument, "bad request: " <> e)
      }),
    )
    use res <- result.try(handler(req, ctx))
    let out = case readable {
      True -> serializer.to_readable_json_code(m.response_serializer, res)
      False -> serializer.to_dense_json_code(m.response_serializer, res)
    }
    Ok(out)
  }

  let reg =
    RegisteredMethod(
      meta: meta,
      request_td_json: req_td,
      response_td_json: res_td,
      framed_handler: framed_handler,
      simple_handler: Some(simple_handler),
    )
  register_method(server, reg)
}

/// Registers a response-streaming RPC method
/// (`(request, StreamWriter(response), ctx) -> Result(Nil, RpcError)`).
pub fn add_response_streaming_method(
  server: RpcServer(auth_meta),
  m: ResponseStreamingMethod(req, res),
  handler: fn(req, StreamWriter(res), ServerCallContext(auth_meta)) ->
    Result(Nil, RpcError),
) -> RpcServer(auth_meta) {
  let meta = method.response_streaming_metadata(m)
  let req_td =
    m.request_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()
  let res_td =
    m.response_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()

  let framed_handler = fn(
    reader: StreamReader(BitArray),
    raw_writer: StreamWriter(BitArray),
    ctx: ServerCallContext(auth_meta),
    keep_unrecognized: Bool,
    max_nesting_depth: Int,
  ) {
    use first_opt <- result.try(stream.next(reader))
    case first_opt {
      None ->
        Error(rpc_error.new(
          rpc_error.InvalidArgument,
          "Missing request message for response-streaming method " <> m.name,
        ))
      Some(req_bytes) -> {
        use req <- result.try(
          serializer.from_bytes_with_options(
            m.request_serializer,
            req_bytes,
            keep_unrecognized_values: keep_unrecognized,
            max_nesting_depth: max_nesting_depth,
          )
          |> result.map_error(fn(e) {
            rpc_error.new(rpc_error.InvalidArgument, "Invalid request: " <> e)
          }),
        )
        let typed_writer =
          stream.new_writer(
            fn(val) {
              let bytes = serializer.to_bytes(m.response_serializer, val)
              stream.write(raw_writer, bytes)
            },
            fn() { stream.close_writer(raw_writer) },
          )
        handler(req, typed_writer, ctx)
      }
    }
  }

  let reg =
    RegisteredMethod(
      meta: meta,
      request_td_json: req_td,
      response_td_json: res_td,
      framed_handler: framed_handler,
      simple_handler: None,
    )
  register_method(server, reg)
}

/// Push-writer helper adapter for response-streaming and bidi-streaming
/// handlers, provided for cross-language API parity with `usingStreamWriter`.
pub fn using_stream_writer(
  handler: fn(req_or_reqs, StreamWriter(res), ServerCallContext(auth_meta)) ->
    Result(Nil, RpcError),
) -> fn(req_or_reqs, StreamWriter(res), ServerCallContext(auth_meta)) ->
  Result(Nil, RpcError) {
  handler
}

/// Registers a request-streaming RPC method
/// (`(StreamReader(request), ctx) -> Result(response, RpcError)`).
pub fn add_request_streaming_method(
  server: RpcServer(auth_meta),
  m: RequestStreamingMethod(req, res),
  handler: fn(StreamReader(req), ServerCallContext(auth_meta)) ->
    Result(res, RpcError),
) -> RpcServer(auth_meta) {
  let meta = method.request_streaming_metadata(m)
  let req_td =
    m.request_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()
  let res_td =
    m.response_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()

  let framed_handler = fn(
    raw_reader: StreamReader(BitArray),
    raw_writer: StreamWriter(BitArray),
    ctx: ServerCallContext(auth_meta),
    keep_unrecognized: Bool,
    max_nesting_depth: Int,
  ) {
    let typed_reader =
      make_typed_reader(
        raw_reader,
        m.request_serializer,
        keep_unrecognized,
        max_nesting_depth,
      )
    use res <- result.try(handler(typed_reader, ctx))
    let res_bytes = serializer.to_bytes(m.response_serializer, res)
    stream.write(raw_writer, res_bytes)
  }

  let reg =
    RegisteredMethod(
      meta: meta,
      request_td_json: req_td,
      response_td_json: res_td,
      framed_handler: framed_handler,
      simple_handler: None,
    )
  register_method(server, reg)
}

/// Registers a bidirectional-streaming RPC method
/// (`(StreamReader(request), StreamWriter(response), ctx) -> Result(Nil, RpcError)`).
pub fn add_bidi_streaming_method(
  server: RpcServer(auth_meta),
  m: BidiStreamingMethod(req, res),
  handler: fn(
    StreamReader(req),
    StreamWriter(res),
    ServerCallContext(auth_meta),
  ) ->
    Result(Nil, RpcError),
) -> RpcServer(auth_meta) {
  let meta = method.bidi_streaming_metadata(m)
  let req_td =
    m.request_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()
  let res_td =
    m.response_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()

  let framed_handler = fn(
    raw_reader: StreamReader(BitArray),
    raw_writer: StreamWriter(BitArray),
    ctx: ServerCallContext(auth_meta),
    keep_unrecognized: Bool,
    max_nesting_depth: Int,
  ) {
    let typed_reader =
      make_typed_reader(
        raw_reader,
        m.request_serializer,
        keep_unrecognized,
        max_nesting_depth,
      )
    let typed_writer =
      stream.new_writer(
        fn(val) {
          let bytes = serializer.to_bytes(m.response_serializer, val)
          stream.write(raw_writer, bytes)
        },
        fn() { stream.close_writer(raw_writer) },
      )
    handler(typed_reader, typed_writer, ctx)
  }

  let reg =
    RegisteredMethod(
      meta: meta,
      request_td_json: req_td,
      response_td_json: res_td,
      framed_handler: framed_handler,
      simple_handler: None,
    )
  register_method(server, reg)
}

/// Starts listening on the default address `host = "127.0.0.1"`, `port = 0`
/// (OS-assigned ephemeral port).
pub fn listen(
  server: RpcServer(auth_meta),
) -> Result(RunningServer(auth_meta), String) {
  listen_on(server, "127.0.0.1", 0)
}

/// Starts listening on the specified `host` and `port` (pass `0` for an
/// ephemeral port).
pub fn listen_on(
  server: RpcServer(auth_meta),
  bind_host: String,
  bind_port: Int,
) -> Result(RunningServer(auth_meta), String) {
  let server_with_health = case server.options.enable_health_service {
    True -> attach_health_methods(server)
    False -> server
  }

  let tls_arg = case server_with_health.options.tls {
    None -> None
    Some(t) -> Some(#(t.cert_pem, t.key_pem, t.ca_pem, t.require_client_cert))
  }

  let on_request = fn(
    http_method: String,
    raw_path: String,
    raw_headers: List(#(String, String)),
    peer_cert: Option(BitArray),
    handle: ServerStreamHandle,
  ) {
    dispatch_request(
      server_with_health,
      http_method,
      raw_path,
      headers.from_list(raw_headers),
      peer_cert,
      handle,
    )
  }

  let transport_opts = #(
    server_with_health.options.max_receive_message_bytes,
    server_with_health.options.max_concurrent_streams,
    server_with_health.options.max_rapid_resets,
    server_with_health.options.header_read_timeout_ms,
    server_with_health.options.idle_timeout_ms,
  )

  use #(mgr_pid, scheme, actual_host, actual_port) <- result.try(
    ffi_start_server(bind_host, bind_port, tls_arg, transport_opts, on_request),
  )
  let base = server_with_health.options.base_path
  let full_url =
    scheme <> "://" <> actual_host <> ":" <> int.to_string(actual_port) <> base
  Ok(RunningServer(
    mgr_pid: mgr_pid,
    scheme: scheme,
    host: actual_host,
    port: actual_port,
    url: full_url,
    health_registry: server_with_health.health_registry,
  ))
}

/// Gracefully shuts down the server:
/// 1. Marks overall health `""` as `NotServing`.
/// 2. Stops accepting new connections.
/// 3. Sends HTTP/2 `GOAWAY(NO_ERROR)` on all active sessions.
/// 4. Waits up to `grace_period_ms` for in-flight RPCs to complete, then closes
///    remaining sockets.
pub fn shutdown(running: RunningServer(auth_meta), grace_period_ms: Int) -> Nil {
  sys.health_set(running.health_registry, "", "NOT_SERVING")
  ffi_shutdown_server(running.mgr_pid, grace_period_ms)
}

// =============================================================================
// Internal: Built-in Health Service
// =============================================================================

fn attach_health_methods(server: RpcServer(auth_meta)) -> RpcServer(auth_meta) {
  let reg = server.health_registry
  server
  |> add_method(health.health_check_method(), fn(service_name, _ctx) {
    case sys.health_get(reg, service_name) {
      Ok(status_str) -> Ok(status_str)
      Error(_) ->
        Error(rpc_error.new(
          rpc_error.NotFound,
          "Unknown health service: " <> service_name,
        ))
    }
  })
  |> add_response_streaming_method(
    health.health_watch_method(),
    fn(service_name, writer, ctx) {
      flush_response_headers(ctx)
      let #(sub_id, chan) = sys.health_subscribe(reg, service_name)
      on_cancel(ctx, fn() { sys.health_unsubscribe(reg, service_name, sub_id) })
      let res = health_watch_loop(chan, writer, ctx)
      sys.health_unsubscribe(reg, service_name, sub_id)
      res
    },
  )
}

fn health_watch_loop(
  chan: sys.Channel(String),
  writer: StreamWriter(String),
  ctx: ServerCallContext(auth_meta),
) -> Result(Nil, RpcError) {
  case is_cancelled(ctx) {
    True -> Ok(Nil)
    False ->
      case sys.chan_pop(chan, 200) {
        sys.ChanItem(status_str) ->
          case stream.write(writer, status_str) {
            Ok(Nil) -> health_watch_loop(chan, writer, ctx)
            Error(e) -> Error(e)
          }
        sys.ChanClosed -> Ok(Nil)
        sys.ChanTimeout -> health_watch_loop(chan, writer, ctx)
      }
  }
}

// =============================================================================
// Internal: Request Routing & Dispatch
// =============================================================================

type RegisteredMethod(auth_meta) {
  RegisteredMethod(
    meta: MethodMetadata,
    request_td_json: String,
    response_td_json: String,
    framed_handler: fn(
      StreamReader(BitArray),
      StreamWriter(BitArray),
      ServerCallContext(auth_meta),
      Bool,
      Int,
    ) ->
      Result(Nil, RpcError),
    simple_handler: Option(
      fn(String, Bool, ServerCallContext(auth_meta), Bool, Int) ->
        Result(String, RpcError),
    ),
  )
}

fn register_method(
  server: RpcServer(auth_meta),
  reg: RegisteredMethod(auth_meta),
) -> RpcServer(auth_meta) {
  RpcServer(
    ..server,
    by_number: dict.insert(server.by_number, reg.meta.number, reg),
    by_name: dict.insert(server.by_name, reg.meta.name, reg),
  )
}

fn dispatch_request(
  server: RpcServer(auth_meta),
  http_method: String,
  raw_path: String,
  req_headers: Headers,
  peer_cert: Option(BitArray),
  handle: ServerStreamHandle,
) -> Nil {
  let #(path_part, query_part) = split_path_query(raw_path)
  let cors_hdrs = case server.options.enable_cors {
    True -> cors_headers()
    False -> []
  }

  case string.uppercase(http_method) {
    "OPTIONS" ->
      case server.options.enable_cors {
        True -> ffi_send_simple_response(handle, 204, cors_hdrs, <<>>)
        False ->
          ffi_send_simple_response(
            handle,
            405,
            [#("content-type", "text/plain; charset=utf-8")],
            <<"Method Not Allowed">>,
          )
      }
    upper_method -> {
      let base = server.options.base_path
      let healthz_path = base <> "/healthz"
      case
        upper_method == "GET"
        && path_part == healthz_path
        && server.options.enable_health_service
      {
        True -> handle_healthz(server, query_part, cors_hdrs, handle)
        False -> {
          let content_type =
            headers.get_first(req_headers, "content-type")
            |> result.unwrap("")
            |> string.lowercase()
          let is_framed =
            upper_method == "POST"
            && string.starts_with(content_type, "application/skir")

          case is_framed {
            True ->
              handle_framed_rpc(
                server,
                path_part,
                req_headers,
                peer_cert,
                cors_hdrs,
                handle,
              )
            False ->
              handle_simple_http_rpc(
                server,
                upper_method,
                path_part,
                query_part,
                req_headers,
                peer_cert,
                cors_hdrs,
                handle,
              )
          }
        }
      }
    }
  }
}

fn handle_healthz(
  server: RpcServer(auth_meta),
  query_part: String,
  cors_hdrs: List(#(String, String)),
  handle: ServerStreamHandle,
) -> Nil {
  let svc_name = extract_query_param(query_part, "service")
  let hdrs =
    list.append([#("content-type", "text/plain; charset=utf-8")], cors_hdrs)
  case sys.health_get(server.health_registry, svc_name) {
    Ok("SERVING") -> ffi_send_simple_response(handle, 200, hdrs, <<"SERVING">>)
    Ok(other) ->
      ffi_send_simple_response(handle, 503, hdrs, bit_array.from_string(other))
    Error(_) ->
      ffi_send_simple_response(handle, 404, hdrs, <<"SERVICE_UNKNOWN">>)
  }
}

// =============================================================================
// Internal: Framed SkirRPC (application/skir) Handler
// =============================================================================

fn handle_framed_rpc(
  server: RpcServer(auth_meta),
  path_part: String,
  req_headers: Headers,
  peer_cert: Option(BitArray),
  cors_hdrs: List(#(String, String)),
  handle: ServerStreamHandle,
) -> Nil {
  let codecs = compression.all_codecs(server.options.codecs)

  // Parse /{base_path}/{urlEncodedMethodName}:{methodNumber}
  let suffix = strip_base_path(path_part, server.options.base_path)
  let method_res = resolve_framed_method(server, suffix)

  case method_res {
    Error(err) -> send_framed_immediate_error(handle, err, cors_hdrs)
    Ok(reg) -> {
      // Negotiate inbound encoding
      let in_enc =
        headers.get_first(req_headers, "skir-encoding")
        |> result.unwrap("identity")
      let in_codec_res = case string.lowercase(string.trim(in_enc)) {
        "" | "identity" -> Ok(None)
        enc_name ->
          case compression.find_codec(codecs, enc_name) {
            Ok(c) -> Ok(Some(c))
            Error(_) ->
              Error(rpc_error.new(
                rpc_error.Unimplemented,
                "Unsupported skir-encoding: " <> enc_name,
              ))
          }
      }

      case in_codec_res {
        Error(err) -> send_framed_immediate_error(handle, err, cors_hdrs)
        Ok(in_codec) -> {
          // Negotiate outbound encoding
          let accept_enc =
            headers.get_first(req_headers, "skir-accept-encoding")
            |> result.unwrap("")
          let out_codec = negotiate_outbound_codec(server, codecs, accept_enc)

          // Parse deadline from skir-timeout
          let deadline_opt = case
            headers.get_first(req_headers, "skir-timeout")
          {
            Ok(raw_to) ->
              case timeout.parse_timeout_header(raw_to) {
                Ok(ms) -> Some(timeout.now_ms() + ms)
                Error(_) -> None
              }
            Error(_) -> None
          }

          let cancel_token = sys.cancel_new()
          let timed_out_cell = sys.cell_new(False)

          // Check already-expired deadline
          let already_expired = case deadline_opt {
            Some(dl) -> dl <= timeout.now_ms()
            None -> False
          }
          case already_expired {
            True ->
              send_framed_immediate_error(
                handle,
                rpc_error.new(rpc_error.DeadlineExceeded, "Deadline exceeded"),
                cors_hdrs,
              )
            False -> {
              // Start deadline timer process if deadline is set
              let done_cell = sys.cell_new(False)
              case deadline_opt {
                Some(dl) -> {
                  let wait_ms = int.max(1, dl - timeout.now_ms())
                  sys.spawn_fn(fn() {
                    sys.sleep_ms(wait_ms)
                    case sys.cell_get(done_cell) {
                      True -> Nil
                      False -> {
                        sys.cell_set(timed_out_cell, True)
                        sys.cancel_trigger(cancel_token)
                      }
                    }
                  })
                }
                None -> Nil
              }

              // Authenticate (skip auth for built-in health methods? No, let
              // auth_extractor run unless health? Actually in TypeScript/Python,
              // health methods bypass auth_extractor so load balancers / probes
              // can check health without user tokens!)
              let is_health_method =
                reg.meta.number == -1 || reg.meta.number == -2
              let auth_res = case is_health_method {
                True ->
                  case server.options.auth_extractor(req_headers) {
                    Ok(a) -> Ok(a)
                    Error(e) -> Error(e)
                  }
                False -> server.options.auth_extractor(req_headers)
              }

              case auth_res {
                Error(auth_err) -> {
                  sys.cell_set(done_cell, True)
                  send_framed_immediate_error(handle, auth_err, cors_hdrs)
                }
                Ok(auth_val) -> {
                  let resp_headers_cell = sys.cell_new(headers.empty())
                  let resp_trailers_cell = sys.cell_new(headers.empty())
                  let headers_sent_cell = sys.cell_new(False)

                  let send_initial_headers = fn() {
                    let should_send = sys.cell_get(headers_sent_cell) == False
                    case should_send {
                      False -> Nil
                      True -> {
                        sys.cell_set(headers_sent_cell, True)
                        let base_hdrs = [
                          #("content-type", "application/skir"),
                          #(
                            "skir-accept-encoding",
                            compression.accept_encoding_header(codecs),
                          ),
                        ]
                        let base_hdrs = case
                          string.lowercase(out_codec.name) != "identity"
                        {
                          True ->
                            list.append(base_hdrs, [
                              #("skir-encoding", out_codec.name),
                            ])
                          False -> base_hdrs
                        }
                        let user_hdrs =
                          headers.entries(sys.cell_get(resp_headers_cell))
                        let all_hdrs =
                          list.flatten([base_hdrs, user_hdrs, cors_hdrs])
                        ffi_send_headers(handle, 200, all_hdrs, False)
                      }
                    }
                  }

                  let ctx =
                    ServerCallContext(
                      auth: auth_val,
                      request_headers: req_headers,
                      deadline_epoch_ms: deadline_opt,
                      peer_cert_der: peer_cert,
                      resp_headers_cell: resp_headers_cell,
                      resp_trailers_cell: resp_trailers_cell,
                      cancel_token: cancel_token,
                      flush_fn: send_initial_headers,
                    )

                  // Create inbound frame reader backed by a background pump
                  // so RST_STREAM triggers cancel_token immediately even if the
                  // handler is busy waiting on something else (e.g. Watch!).
                  let msg_chan = sys.chan_new()
                  sys.spawn_fn(fn() {
                    let dec =
                      framing.new_decoder(
                        server.options.max_receive_message_bytes,
                        in_codec,
                      )
                    pump_inbound_frames(
                      handle,
                      dec,
                      msg_chan,
                      cancel_token,
                      done_cell,
                    )
                  })

                  let raw_reader =
                    stream.new_reader(
                      fn() {
                        read_inbound_message(
                          msg_chan,
                          deadline_opt,
                          cancel_token,
                          timed_out_cell,
                        )
                      },
                      fn() { sys.cancel_trigger(cancel_token) },
                    )

                  let raw_writer =
                    stream.new_writer(
                      fn(payload_bytes) {
                        case sys.cancel_is_cancelled(cancel_token) {
                          True ->
                            case sys.cell_get(timed_out_cell) {
                              True ->
                                Error(rpc_error.new(
                                  rpc_error.DeadlineExceeded,
                                  "Deadline exceeded",
                                ))
                              False ->
                                Error(rpc_error.new(
                                  rpc_error.Cancelled,
                                  "Call cancelled",
                                ))
                            }
                          False -> {
                            send_initial_headers()
                            use frame_bytes <- result.try(
                              framing.encode_message_frame(
                                payload_bytes,
                                out_codec,
                                server.options.min_compression_bytes,
                                server.options.max_send_message_bytes,
                              ),
                            )
                            ffi_send_data(handle, frame_bytes, False)
                            Ok(Nil)
                          }
                        }
                      },
                      fn() { Nil },
                    )

                  // Execute interceptor chain + handler
                  let call_meta =
                    ServerInterceptCall(method: reg.meta, context: ctx)
                  let run_handler = fn() {
                    reg.framed_handler(
                      raw_reader,
                      raw_writer,
                      ctx,
                      server.options.keep_unrecognized_values,
                      server.options.max_nesting_depth,
                    )
                  }
                  let result_val =
                    run_interceptors(
                      server.options.interceptors,
                      call_meta,
                      run_handler,
                    )

                  sys.cell_set(done_cell, True)

                  // Send terminal 0x02 End-Of-Stream envelope
                  send_initial_headers()
                  let trailers = sys.cell_get(resp_trailers_cell)
                  let eos = case sys.cell_get(timed_out_cell), result_val {
                    True, _ ->
                      framing.EndOfStreamEnvelope(
                        code: rpc_error.wire_number(rpc_error.DeadlineExceeded),
                        message: Some("Deadline exceeded"),
                        detail: None,
                        trailers: trailers,
                      )
                    False, Ok(Nil) ->
                      framing.EndOfStreamEnvelope(
                        code: 0,
                        message: None,
                        detail: None,
                        trailers: trailers,
                      )
                    False, Error(err) -> {
                      let info =
                        ServerErrorInfo(
                          error: err,
                          method: reg.meta,
                          context: ctx,
                        )
                      server.options.error_logger(info)
                      let merged_trailers =
                        headers.merged_with(trailers, err.trailers)
                      let detail_opt = case err.detail {
                        "" -> None
                        d -> Some(d)
                      }
                      framing.EndOfStreamEnvelope(
                        code: rpc_error.wire_number(err.code),
                        message: Some(err.message),
                        detail: detail_opt,
                        trailers: merged_trailers,
                      )
                    }
                  }
                  let eos_frame = framing.encode_end_stream_frame(eos)
                  ffi_send_data(handle, eos_frame, True)
                }
              }
            }
          }
        }
      }
    }
  }
}

type InboundItem {
  InboundMsg(BitArray)
  InboundErr(RpcError)
  InboundEof
}

fn pump_inbound_frames(
  handle: ServerStreamHandle,
  decoder: framing.FrameDecoder,
  chan: sys.Channel(InboundItem),
  cancel_token: CancelToken,
  done_cell: Cell(Bool),
) -> Nil {
  case ffi_read_event(handle, 100) {
    EvData(chunk) ->
      case framing.decode_chunk(decoder, chunk) {
        Ok(#(frames, next_dec)) -> {
          list.each(frames, fn(f) {
            case f {
              framing.MessageFrame(payload) ->
                sys.chan_push(chan, InboundMsg(payload))
              framing.EndStreamFrame(_) -> Nil
            }
          })
          pump_inbound_frames(handle, next_dec, chan, cancel_token, done_cell)
        }
        Error(err) -> {
          sys.chan_push(chan, InboundErr(err))
          sys.chan_close(chan)
        }
      }
    EvEndStream -> {
      case framing.finish_decoder(decoder) {
        Ok(Nil) -> sys.chan_push(chan, InboundEof)
        Error(err) -> sys.chan_push(chan, InboundErr(err))
      }
      sys.chan_close(chan)
      // Keep watching the stream handle for RST_STREAM(CANCEL) until the
      // handler completes so half-closed unary/response-streaming calls
      // observe client cancellation immediately!
      watch_for_cancel_loop(handle, cancel_token, done_cell)
    }
    EvPayloadTooLarge -> {
      sys.chan_push(
        chan,
        InboundErr(rpc_error.new(
          rpc_error.ResourceExhausted,
          "Payload too large",
        )),
      )
      sys.chan_close(chan)
    }
    EvCancelled -> {
      sys.cancel_trigger(cancel_token)
      sys.chan_push(
        chan,
        InboundErr(rpc_error.new(rpc_error.Cancelled, "Client cancelled stream")),
      )
      sys.chan_close(chan)
    }
    EvTimeout ->
      case sys.cell_get(done_cell) || sys.cancel_is_cancelled(cancel_token) {
        True -> sys.chan_close(chan)
        False ->
          pump_inbound_frames(handle, decoder, chan, cancel_token, done_cell)
      }
  }
}

fn watch_for_cancel_loop(
  handle: ServerStreamHandle,
  cancel_token: CancelToken,
  done_cell: Cell(Bool),
) -> Nil {
  case sys.cell_get(done_cell) || sys.cancel_is_cancelled(cancel_token) {
    True -> Nil
    False ->
      case ffi_read_event(handle, 50) {
        EvCancelled -> sys.cancel_trigger(cancel_token)
        EvTimeout -> watch_for_cancel_loop(handle, cancel_token, done_cell)
        _ -> Nil
      }
  }
}

fn read_inbound_message(
  chan: sys.Channel(InboundItem),
  deadline_opt: Option(Int),
  cancel_token: CancelToken,
  timed_out_cell: Cell(Bool),
) -> Result(Option(BitArray), RpcError) {
  case sys.cancel_is_cancelled(cancel_token) {
    True ->
      case sys.cell_get(timed_out_cell) {
        True ->
          Error(rpc_error.new(rpc_error.DeadlineExceeded, "Deadline exceeded"))
        False -> Error(rpc_error.new(rpc_error.Cancelled, "Call cancelled"))
      }
    False -> {
      let wait_ms = case deadline_opt {
        Some(dl) -> int.max(1, int.min(200, dl - timeout.now_ms()))
        None -> 200
      }
      case sys.chan_pop(chan, wait_ms) {
        sys.ChanItem(InboundMsg(bytes)) -> Ok(Some(bytes))
        sys.ChanItem(InboundEof) -> Ok(None)
        sys.ChanItem(InboundErr(err)) -> Error(err)
        sys.ChanClosed -> Ok(None)
        sys.ChanTimeout ->
          read_inbound_message(chan, deadline_opt, cancel_token, timed_out_cell)
      }
    }
  }
}

fn send_framed_immediate_error(
  handle: ServerStreamHandle,
  err: RpcError,
  cors_hdrs: List(#(String, String)),
) -> Nil {
  let hdrs =
    list.flatten([
      [
        #("content-type", "application/skir"),
        #("skir-status", int.to_string(rpc_error.wire_number(err.code))),
        #("skir-message", rpc_error.encode_status_message(err.message)),
      ],
      case err.detail {
        "" -> []
        d -> [#("skir-detail", rpc_error.encode_status_message(d))]
      },
      cors_hdrs,
    ])
  let detail_opt = case err.detail {
    "" -> None
    d -> Some(d)
  }
  let eos =
    framing.EndOfStreamEnvelope(
      code: rpc_error.wire_number(err.code),
      message: Some(err.message),
      detail: detail_opt,
      trailers: err.trailers,
    )
  ffi_send_headers(handle, 200, hdrs, False)
  ffi_send_data(handle, framing.encode_end_stream_frame(eos), True)
}

fn run_interceptors(
  interceptors: List(ServerInterceptor(auth_meta)),
  call: ServerInterceptCall(auth_meta),
  terminal: fn() -> Result(Nil, RpcError),
) -> Result(Nil, RpcError) {
  case interceptors {
    [] -> terminal()
    [first, ..rest] ->
      first(call, fn() { run_interceptors(rest, call, terminal) })
  }
}

// =============================================================================
// Internal: Simple HTTP/1.1 Unary Protocol (?studio, ?list, GET/POST unary)
// =============================================================================

type SimpleBodyError {
  SimpleMethodNotAllowed
  SimplePayloadTooLarge
  SimpleBadBody(String)
}

fn handle_simple_http_rpc(
  server: RpcServer(auth_meta),
  http_method: String,
  _path_part: String,
  query_part: String,
  req_headers: Headers,
  peer_cert: Option(BitArray),
  cors_hdrs: List(#(String, String)),
  handle: ServerStreamHandle,
) -> Nil {
  let max_bytes = server.options.max_receive_message_bytes
  let raw_body_res = case http_method {
    "GET" -> Ok(sys.url_decode(query_part))
    "POST" -> {
      let cl_exceeded = case
        max_bytes > 0,
        headers.get_first(req_headers, "content-length")
      {
        True, Ok(cl_str) ->
          case int.parse(string.trim(cl_str)) {
            Ok(cl) -> cl > max_bytes
            Error(_) -> False
          }
        _, _ -> False
      }
      case cl_exceeded {
        True -> Error(SimplePayloadTooLarge)
        False -> read_full_body(handle, bytes_tree.new(), 0, max_bytes)
      }
    }
    _ -> Error(SimpleMethodNotAllowed)
  }

  case raw_body_res {
    Error(SimpleMethodNotAllowed) ->
      ffi_send_simple_response(
        handle,
        405,
        list.append([#("content-type", "text/plain; charset=utf-8")], cors_hdrs),
        <<"method not allowed">>,
      )
    Error(SimplePayloadTooLarge) ->
      ffi_send_simple_response(
        handle,
        413,
        list.append([#("content-type", "text/plain; charset=utf-8")], cors_hdrs),
        <<"Payload Too Large">>,
      )
    Error(SimpleBadBody(msg)) ->
      ffi_send_simple_response(
        handle,
        400,
        list.append([#("content-type", "text/plain; charset=utf-8")], cors_hdrs),
        bit_array.from_string(msg),
      )
    Ok(raw_body) -> {
      let trimmed = string.trim(raw_body)
      case trimmed {
        "" | "studio" ->
          case server.options.expose_schema {
            True -> {
              let html = build_studio_html(server.options.studio_app_js_url)
              ffi_send_simple_response(
                handle,
                200,
                list.append(
                  [#("content-type", "text/html; charset=utf-8")],
                  cors_hdrs,
                ),
                bit_array.from_string(html),
              )
            }
            False ->
              ffi_send_simple_response(
                handle,
                404,
                list.append(
                  [#("content-type", "text/plain; charset=utf-8")],
                  cors_hdrs,
                ),
                <<"not found">>,
              )
          }
        "list" ->
          case server.options.expose_schema {
            True -> {
              let list_json = build_list_json(server)
              ffi_send_simple_response(
                handle,
                200,
                list.append(
                  [#("content-type", "application/json; charset=utf-8")],
                  cors_hdrs,
                ),
                bit_array.from_string(list_json),
              )
            }
            False ->
              ffi_send_simple_response(
                handle,
                404,
                list.append(
                  [#("content-type", "text/plain; charset=utf-8")],
                  cors_hdrs,
                ),
                <<"not found">>,
              )
          }
        _ ->
          handle_simple_unary_invoke(
            server,
            trimmed,
            req_headers,
            peer_cert,
            cors_hdrs,
            handle,
          )
      }
    }
  }
}

fn handle_simple_unary_invoke(
  server: RpcServer(auth_meta),
  body: String,
  req_headers: Headers,
  peer_cert: Option(BitArray),
  cors_hdrs: List(#(String, String)),
  handle: ServerStreamHandle,
) -> Nil {
  let parsed = case string.starts_with(body, "{") {
    True -> {
      let depth_check = case server.options.max_nesting_depth >= 0 {
        True ->
          check_json_nesting_depth(body, server.options.max_nesting_depth + 1)
        False -> Ok(Nil)
      }
      use _ <- result.try(depth_check)
      parse_simple_json_body(body)
    }
    False -> parse_simple_colon_body(body)
  }

  case parsed {
    Error(msg) ->
      ffi_send_simple_response(
        handle,
        400,
        list.append([#("content-type", "text/plain; charset=utf-8")], cors_hdrs),
        bit_array.from_string("bad request: " <> msg),
      )
    Ok(#(method_id, readable, req_json)) -> {
      let lookup = case method_id {
        SimpleMethodNumber(n) -> dict.get(server.by_number, n)
        SimpleMethodName(name) -> dict.get(server.by_name, name)
      }
      case lookup {
        Error(_) ->
          ffi_send_simple_response(
            handle,
            404,
            list.append(
              [#("content-type", "text/plain; charset=utf-8")],
              cors_hdrs,
            ),
            <<"method not found">>,
          )
        Ok(reg) ->
          case reg.simple_handler {
            None ->
              ffi_send_simple_response(
                handle,
                400,
                list.append(
                  [#("content-type", "text/plain; charset=utf-8")],
                  cors_hdrs,
                ),
                <<"streaming method requires application/skir">>,
              )
            Some(simple_fn) ->
              case server.options.auth_extractor(req_headers) {
                Error(err) -> send_simple_rpc_error(handle, err, cors_hdrs)
                Ok(auth_val) -> {
                  let resp_headers_cell = sys.cell_new(headers.empty())
                  let resp_trailers_cell = sys.cell_new(headers.empty())
                  let cancel_token = sys.cancel_new()
                  let ctx =
                    ServerCallContext(
                      auth: auth_val,
                      request_headers: req_headers,
                      deadline_epoch_ms: None,
                      peer_cert_der: peer_cert,
                      resp_headers_cell: resp_headers_cell,
                      resp_trailers_cell: resp_trailers_cell,
                      cancel_token: cancel_token,
                      flush_fn: fn() { Nil },
                    )
                  case
                    simple_fn(
                      req_json,
                      readable,
                      ctx,
                      server.options.keep_unrecognized_values,
                      server.options.max_nesting_depth,
                    )
                  {
                    Ok(resp_json) -> {
                      let user_hdrs =
                        headers.entries(sys.cell_get(resp_headers_cell))
                      let hdrs =
                        list.flatten([
                          [#("content-type", "application/json; charset=utf-8")],
                          user_hdrs,
                          cors_hdrs,
                        ])
                      ffi_send_simple_response(
                        handle,
                        200,
                        hdrs,
                        bit_array.from_string(resp_json),
                      )
                    }
                    Error(err) -> {
                      let info =
                        ServerErrorInfo(
                          error: err,
                          method: reg.meta,
                          context: ctx,
                        )
                      server.options.error_logger(info)
                      send_simple_rpc_error(handle, err, cors_hdrs)
                    }
                  }
                }
              }
          }
      }
    }
  }
}

fn send_simple_rpc_error(
  handle: ServerStreamHandle,
  err: RpcError,
  cors_hdrs: List(#(String, String)),
) -> Nil {
  let http_status = rpc_error.to_http_status(err.code)
  let hdrs =
    list.flatten([
      [
        #("content-type", "text/plain; charset=utf-8"),
        #("skir-status", int.to_string(rpc_error.wire_number(err.code))),
        #("skir-message", rpc_error.encode_status_message(err.message)),
      ],
      case err.detail {
        "" -> []
        d -> [#("skir-detail", rpc_error.encode_status_message(d))]
      },
      cors_hdrs,
    ])
  ffi_send_simple_response(
    handle,
    http_status,
    hdrs,
    bit_array.from_string(err.message),
  )
}

fn read_full_body(
  handle: ServerStreamHandle,
  acc: bytes_tree.BytesTree,
  acc_size: Int,
  max_bytes: Int,
) -> Result(String, SimpleBodyError) {
  case ffi_read_event(handle, 10_000) {
    EvData(chunk) -> {
      let next_size = acc_size + bit_array.byte_size(chunk)
      case max_bytes > 0 && next_size > max_bytes {
        True -> Error(SimplePayloadTooLarge)
        False ->
          read_full_body(
            handle,
            bytes_tree.append(acc, chunk),
            next_size,
            max_bytes,
          )
      }
    }
    EvPayloadTooLarge -> Error(SimplePayloadTooLarge)
    EvEndStream ->
      acc
      |> bytes_tree.to_bit_array()
      |> bit_array.to_string()
      |> result.replace_error(SimpleBadBody("invalid UTF-8 body"))
    EvCancelled -> Error(SimpleBadBody("connection closed"))
    EvTimeout -> Error(SimpleBadBody("request body timeout"))
  }
}

type SimpleMethodId {
  SimpleMethodName(String)
  SimpleMethodNumber(Int)
}

fn parse_simple_colon_body(
  body: String,
) -> Result(#(SimpleMethodId, Bool, String), String) {
  case string.split_once(body, ":") {
    Error(_) -> Error("invalid colon request format")
    Ok(#(name, rest1)) ->
      case string.split_once(rest1, ":") {
        Error(_) -> Error("invalid colon request format")
        Ok(#(num_str, rest2)) ->
          case string.split_once(rest2, ":") {
            Error(_) -> Error("invalid colon request format")
            Ok(#(fmt, req_json)) -> {
              let mid = case num_str {
                "" -> SimpleMethodName(name)
                _ ->
                  case int.parse(num_str) {
                    Ok(n) -> SimpleMethodNumber(n)
                    Error(_) -> SimpleMethodName(name)
                  }
              }
              Ok(#(mid, fmt == "readable", req_json))
            }
          }
      }
  }
}

fn parse_simple_json_body(
  body: String,
) -> Result(#(SimpleMethodId, Bool, String), String) {
  let method_dec =
    decode.one_of(decode.map(decode.string, SimpleMethodName), [
      decode.map(decode.int, SimpleMethodNumber),
    ])
  let obj_dec = {
    use mid <- decode.field("method", method_dec)
    use _req <- decode.field("request", decode.dynamic)
    decode.success(mid)
  }
  use mid <- result.try(
    json.parse(body, obj_dec)
    |> result.replace_error("invalid JSON request object"),
  )
  // Extract raw "request" JSON substring via a clean parser or re-encode
  // For simplicity, extract the value after "request": using a small helper
  case extract_json_field_raw(body, "request") {
    Ok(req_raw) -> Ok(#(mid, True, req_raw))
    Error(e) -> Error(e)
  }
}

fn extract_json_field_raw(body: String, field: String) -> Result(String, String) {
  let needle = "\"" <> field <> "\""
  case string.split_once(body, needle) {
    Error(_) -> Error("missing '" <> field <> "' field")
    Ok(#(_, after_key)) ->
      case string.split_once(after_key, ":") {
        Error(_) -> Error("malformed JSON object")
        Ok(#(_, after_colon)) -> {
          let trimmed = string.trim_start(after_colon)
          // Strip trailing "}" of the outer object if needed by balancing
          Ok(take_json_value(trimmed))
        }
      }
  }
}

fn take_json_value(s: String) -> String {
  let graphemes = string.to_graphemes(s)
  take_json_val_loop(graphemes, 0, False, False, [])
}

fn take_json_val_loop(
  chars: List(String),
  depth: Int,
  in_str: Bool,
  escaped: Bool,
  acc: List(String),
) -> String {
  case chars {
    [] -> string.concat(list.reverse(acc))
    [c, ..rest] ->
      case in_str {
        True ->
          case escaped {
            True -> take_json_val_loop(rest, depth, True, False, [c, ..acc])
            False ->
              case c {
                "\\" -> take_json_val_loop(rest, depth, True, True, [c, ..acc])
                "\"" ->
                  case depth == 0 {
                    True -> string.concat(list.reverse([c, ..acc]))
                    False ->
                      take_json_val_loop(rest, depth, False, False, [c, ..acc])
                  }
                _ -> take_json_val_loop(rest, depth, True, False, [c, ..acc])
              }
          }
        False ->
          case c {
            "\"" -> take_json_val_loop(rest, depth, True, False, [c, ..acc])
            "{" | "[" ->
              take_json_val_loop(rest, depth + 1, False, False, [c, ..acc])
            "}" | "]" ->
              case depth {
                0 -> string.concat(list.reverse(acc))
                1 -> string.concat(list.reverse([c, ..acc]))
                _ ->
                  take_json_val_loop(rest, depth - 1, False, False, [c, ..acc])
              }
            "," if depth == 0 -> string.concat(list.reverse(acc))
            _ -> take_json_val_loop(rest, depth, False, False, [c, ..acc])
          }
      }
  }
}

// =============================================================================
// Internal: Helpers
// =============================================================================

fn make_typed_reader(
  raw_reader: StreamReader(BitArray),
  ser: serializer.Serializer(a),
  keep_unrecognized: Bool,
  max_nesting_depth: Int,
) -> StreamReader(a) {
  stream.new_reader(
    fn() {
      case stream.next(raw_reader) {
        Ok(None) -> Ok(None)
        Error(e) -> Error(e)
        Ok(Some(bytes)) ->
          serializer.from_bytes_with_options(
            ser,
            bytes,
            keep_unrecognized_values: keep_unrecognized,
            max_nesting_depth: max_nesting_depth,
          )
          |> result.map(Some)
          |> result.map_error(fn(e) {
            rpc_error.new(
              rpc_error.InvalidArgument,
              "Invalid stream message: " <> e,
            )
          })
      }
    },
    fn() { stream.cancel_reader(raw_reader) },
  )
}

fn check_json_nesting_depth(
  json_code: String,
  max_nesting_depth: Int,
) -> Result(Nil, String) {
  scan_json_depth_bytes(
    bit_array.from_string(json_code),
    max_nesting_depth,
    0,
    False,
    False,
  )
}

fn scan_json_depth_bytes(
  bits: BitArray,
  max_nesting_depth: Int,
  depth: Int,
  in_string: Bool,
  escaped: Bool,
) -> Result(Nil, String) {
  case bits {
    <<>> ->
      case in_string || depth != 0 {
        True -> Error("Unterminated JSON string or container")
        False -> Ok(Nil)
      }
    <<byte, rest:bits>> ->
      case in_string {
        True ->
          case escaped {
            True ->
              scan_json_depth_bytes(rest, max_nesting_depth, depth, True, False)
            False ->
              case byte {
                92 ->
                  scan_json_depth_bytes(
                    rest,
                    max_nesting_depth,
                    depth,
                    True,
                    True,
                  )
                34 ->
                  scan_json_depth_bytes(
                    rest,
                    max_nesting_depth,
                    depth,
                    False,
                    False,
                  )
                _ ->
                  scan_json_depth_bytes(
                    rest,
                    max_nesting_depth,
                    depth,
                    True,
                    False,
                  )
              }
          }
        False ->
          case byte {
            34 ->
              scan_json_depth_bytes(rest, max_nesting_depth, depth, True, False)
            91 | 123 -> {
              let next_depth = depth + 1
              case next_depth > max_nesting_depth {
                True ->
                  Error(
                    "Maximum JSON nesting depth "
                    <> int.to_string(max_nesting_depth)
                    <> " exceeded",
                  )
                False ->
                  scan_json_depth_bytes(
                    rest,
                    max_nesting_depth,
                    next_depth,
                    False,
                    False,
                  )
              }
            }
            93 | 125 -> {
              let next_depth = depth - 1
              case next_depth < 0 {
                True -> Error("Unmatched JSON closing delimiter")
                False ->
                  scan_json_depth_bytes(
                    rest,
                    max_nesting_depth,
                    next_depth,
                    False,
                    False,
                  )
              }
            }
            _ ->
              scan_json_depth_bytes(
                rest,
                max_nesting_depth,
                depth,
                False,
                False,
              )
          }
      }
    _ -> Error("Invalid non-byte-aligned JSON input")
  }
}

fn resolve_framed_method(
  server: RpcServer(auth_meta),
  suffix: String,
) -> Result(RegisteredMethod(auth_meta), RpcError) {
  let clean = case string.starts_with(suffix, "/") {
    True -> string.drop_start(suffix, 1)
    False -> suffix
  }
  case string.split_once(clean, ":") {
    Ok(#(enc_name, num_str)) ->
      case int.parse(num_str) {
        Ok(num) ->
          case dict.get(server.by_number, num) {
            Ok(reg) -> Ok(reg)
            Error(_) ->
              Error(rpc_error.new(
                rpc_error.Unimplemented,
                "Method not found: "
                  <> sys.url_decode(enc_name)
                  <> ":"
                  <> num_str,
              ))
          }
        Error(_) ->
          case dict.get(server.by_name, sys.url_decode(enc_name)) {
            Ok(reg) -> Ok(reg)
            Error(_) ->
              Error(rpc_error.new(
                rpc_error.Unimplemented,
                "Method not found: " <> clean,
              ))
          }
      }
    Error(_) ->
      case dict.get(server.by_name, sys.url_decode(clean)) {
        Ok(reg) -> Ok(reg)
        Error(_) ->
          Error(rpc_error.new(
            rpc_error.Unimplemented,
            "Method not found: " <> clean,
          ))
      }
  }
}

fn negotiate_outbound_codec(
  server: RpcServer(auth_meta),
  codecs: List(CompressionCodec),
  accept_enc: String,
) -> CompressionCodec {
  let desired =
    string.lowercase(string.trim(server.options.response_compression))
  case desired {
    "" | "identity" -> compression.identity_codec()
    name ->
      case compression.peer_accepts_encoding(accept_enc, name) {
        False -> compression.identity_codec()
        True ->
          compression.find_codec(codecs, name)
          |> result.unwrap(compression.identity_codec())
      }
  }
}

fn normalize_base_path(path: String) -> String {
  let trimmed = string.trim(path)
  case trimmed {
    "" | "/" -> ""
    p -> {
      let with_leading = case string.starts_with(p, "/") {
        True -> p
        False -> "/" <> p
      }
      case string.ends_with(with_leading, "/") {
        True -> string.drop_end(with_leading, 1)
        False -> with_leading
      }
    }
  }
}

fn strip_base_path(path: String, base_path: String) -> String {
  case base_path {
    "" -> path
    bp ->
      case string.starts_with(path, bp) {
        True -> string.drop_start(path, string.length(bp))
        False -> path
      }
  }
}

fn split_path_query(raw: String) -> #(String, String) {
  case string.split_once(raw, "?") {
    Ok(#(p, q)) -> #(p, q)
    Error(_) -> #(raw, "")
  }
}

fn extract_query_param(query: String, key: String) -> String {
  query
  |> string.split("&")
  |> list.find_map(fn(pair) {
    case string.split_once(pair, "=") {
      Ok(#(k, v)) if k == key -> Ok(sys.url_decode(v))
      _ -> Error(Nil)
    }
  })
  |> result.unwrap("")
}

fn cors_headers() -> List(#(String, String)) {
  [
    #("access-control-allow-origin", "*"),
    #("access-control-allow-methods", "GET, POST, OPTIONS"),
    #(
      "access-control-allow-headers",
      "content-type, skir-encoding, skir-accept-encoding, skir-timeout, authorization, *",
    ),
    #(
      "access-control-expose-headers",
      "content-type, skir-encoding, skir-accept-encoding, skir-timeout, skir-status, skir-message, skir-detail, *",
    ),
  ]
}

fn build_studio_html(studio_url: String) -> String {
  "<!DOCTYPE html>"
  <> "<html><head><meta charset=\"utf-8\"><title>Skir Studio</title>"
  <> "<link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>\">"
  <> "<script src=\""
  <> studio_url
  <> "\"></script>"
  <> "</head><body><skir-studio-app></skir-studio-app></body></html>"
}

fn build_list_json(server: RpcServer(auth_meta)) -> String {
  let methods_json =
    server.by_number
    |> dict.values()
    |> list.filter(fn(m) { m.meta.number != -1 && m.meta.number != -2 })
    |> list.map(fn(m) {
      let req_json = indent_multiline(m.request_td_json, "      ")
      let res_json = indent_multiline(m.response_td_json, "      ")
      let doc_line = case m.meta.doc {
        "" -> ""
        d -> ",\n      \"doc\": " <> json.to_string(json.string(d))
      }
      let req_stream = case m.meta.request_stream {
        True -> "true"
        False -> "false"
      }
      let res_stream = case m.meta.response_stream {
        True -> "true"
        False -> "false"
      }
      "    {\n"
      <> "      \"method\": "
      <> json.to_string(json.string(m.meta.name))
      <> ",\n      \"number\": "
      <> int.to_string(m.meta.number)
      <> doc_line
      <> ",\n      \"request\": "
      <> req_json
      <> ",\n      \"response\": "
      <> res_json
      <> ",\n      \"requestStream\": "
      <> req_stream
      <> ",\n      \"responseStream\": "
      <> res_stream
      <> "\n    }"
    })
    |> string.join(",\n")
  "{\n  \"methods\": [\n" <> methods_json <> "\n  ]\n}"
}

fn indent_multiline(text: String, indent: String) -> String {
  case string.split(text, "\n") {
    [] -> text
    [first, ..rest] ->
      first
      <> case rest {
        [] -> ""
        _ ->
          "\n"
          <> rest
          |> list.map(fn(line) { indent <> line })
          |> string.join("\n")
      }
  }
}

// =============================================================================
// FFI Bindings
// =============================================================================

type ServerMgrPid

type ServerStreamHandle

type ServerStreamEvent {
  EvData(BitArray)
  EvEndStream
  EvPayloadTooLarge
  EvCancelled
  EvTimeout
}

@external(erlang, "skir_rpc_server_ffi", "start_server")
fn ffi_start_server(
  host: String,
  port: Int,
  tls_opt: Option(#(String, String, Option(String), Bool)),
  transport_opts: #(Int, Int, Int, Int, Int),
  on_request: fn(
    String,
    String,
    List(#(String, String)),
    Option(BitArray),
    ServerStreamHandle,
  ) ->
    Nil,
) -> Result(#(ServerMgrPid, String, String, Int), String)

@external(erlang, "skir_rpc_server_ffi", "shutdown_server")
fn ffi_shutdown_server(mgr_pid: ServerMgrPid, grace_period_ms: Int) -> Nil

@external(erlang, "skir_rpc_server_ffi", "send_headers")
fn ffi_send_headers(
  handle: ServerStreamHandle,
  status: Int,
  headers: List(#(String, String)),
  end_stream: Bool,
) -> Nil

@external(erlang, "skir_rpc_server_ffi", "send_data")
fn ffi_send_data(
  handle: ServerStreamHandle,
  data: BitArray,
  end_stream: Bool,
) -> Nil

@external(erlang, "skir_rpc_server_ffi", "send_simple_response")
fn ffi_send_simple_response(
  handle: ServerStreamHandle,
  status: Int,
  headers: List(#(String, String)),
  body: BitArray,
) -> Nil

@external(erlang, "skir_rpc_server_ffi", "read_event")
fn ffi_read_event(
  handle: ServerStreamHandle,
  timeout_ms: Int,
) -> ServerStreamEvent
