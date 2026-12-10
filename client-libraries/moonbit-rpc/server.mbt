///|
/// TLS configuration for `RpcServer`.
pub(all) struct TlsServerOptions {
  certificate_file : String
  private_key_file : String
  certificate_type : @tls.X509FileType
  private_key_type : @tls.X509FileType
}

///|
/// Constructs `TlsServerOptions` using PEM files by default.
pub fn TlsServerOptions::new(
  certificate_file~ : String,
  private_key_file~ : String,
  certificate_type~ : @tls.X509FileType = @tls.X509FileType::PEM,
  private_key_type~ : @tls.X509FileType = @tls.X509FileType::PEM,
) -> TlsServerOptions {
  { certificate_file, private_key_file, certificate_type, private_key_type, }
}

///|
/// Bound listening address returned by `RpcServer::listen`.
#derive(Eq, Debug)
pub(all) struct ServerAddress {
  host : String
  port : Int32
  url : String
}

///|
/// Error metadata passed to `RpcServer`'s `error_logger` and
/// `can_send_unknown_error_message` callbacks.
pub(all) struct ServerErrorInfo[Auth] {
  method_meta : @client.MethodMetadata
  error_message : String
  code : @client.RpcErrorCode
  auth : Auth?
  request_headers : @client.Headers
}

///|
/// Per-call server context passed to every RPC handler and server interceptor.
pub struct ServerCallContext[Auth] {
  /// Authenticated caller metadata returned by `auth_extractor`.
  auth : Auth
  /// Incoming request headers (lowercase keys).
  request_headers : @client.Headers
  /// Mutable initial response headers sent before the first response message.
  response_headers : @client.Headers
  /// Mutable trailing headers delivered inside the `0x02` End-Of-Stream frame.
  response_trailers : @client.Headers
  /// Absolute epoch deadline in milliseconds parsed from `skir-timeout`, if any.
  deadline_epoch_ms : Int64?
  /// Verified peer certificate DER bytes when TLS is enabled, if available.
  peer_certificate : Bytes?
  priv mut cancelled : Bool
  priv cancel_callbacks : Array[() -> Unit]
  priv flush_headers_fn : async () -> Unit
}

///|
/// Returns `true` if this call has been cancelled (by client `RST_STREAM`,
/// disconnect, or deadline expiration).
pub fn[Auth] ServerCallContext::is_cancelled(
  self : ServerCallContext[Auth],
) -> Bool {
  self.cancelled
}

///|
/// Registers a callback invoked immediately if/when this call is cancelled.
pub fn[Auth] ServerCallContext::on_cancel(
  self : ServerCallContext[Auth],
  cb : () -> Unit,
) -> Unit {
  if self.cancelled {
    cb()
  } else {
    self.cancel_callbacks.push(cb)
  }
}

///|
fn[Auth] ServerCallContext::trigger_cancel(
  self : ServerCallContext[Auth],
) -> Unit {
  if !self.cancelled {
    self.cancelled = true
    for cb in self.cancel_callbacks {
      cb()
    }
    self.cancel_callbacks.clear()
  }
}

///|
/// Flushes initial HTTP `200` response headers immediately before sending the
/// first response message.
pub async fn[Auth] ServerCallContext::flush_response_headers(
  self : ServerCallContext[Auth],
) -> Unit {
  (self.flush_headers_fn)()
}

///|
/// Async reader of decoded inbound request messages for request-streaming and
/// bidirectional streaming handlers.
pub struct ServerStreamReader[T] {
  priv next_fn : async () -> T?
}

///|
/// Reads the next request message, or `None` when the client closes its send
/// side cleanly.
pub async fn[T] ServerStreamReader::next(self : ServerStreamReader[T]) -> T? {
  (self.next_fn)()
}

///|
/// Collects all remaining request messages into an `Array[T]`.
pub async fn[T] ServerStreamReader::collect(
  self : ServerStreamReader[T],
) -> Array[T] {
  let out : Array[T] = []
  while true {
    match self.next() {
      Some(v) => out.push(v)
      None => break
    }
  }
  out
}

///|
/// Push-based writer passed to response-streaming and bidirectional streaming
/// handlers to emit response messages incrementally.
pub struct StreamWriter[T] {
  priv write_fn : async (T) -> Unit
}

///|
/// Writes a single response message to the client stream.
pub async fn[T] StreamWriter::write(self : StreamWriter[T], msg : T) -> Unit {
  (self.write_fn)(msg)
}

///|
/// Identity helper matching `usingStreamWriter` in TypeScript/Kotlin/Python
/// for push-based response-streaming and bidi-streaming handlers.
pub fn[Req, Resp, Auth] using_stream_writer(
  handler : async (Req, StreamWriter[Resp], ServerCallContext[Auth]) -> Unit,
) -> async (Req, StreamWriter[Resp], ServerCallContext[Auth]) -> Unit {
  handler
}

///|
/// Metadata & context passed to a `ServerInterceptor`.
pub(all) struct ServerInterceptCall[Auth] {
  method_meta : @client.MethodMetadata
  ctx : ServerCallContext[Auth]
}

///|
/// Server-side interceptor wrapping every framed and unary RPC invocation.
///
/// Invoke `next()` to proceed to the next interceptor or method handler, or
/// raise `@client.RpcError` to short-circuit the call.
pub(all) struct ServerInterceptor[Auth] {
  intercept : async (ServerInterceptCall[Auth], async () -> Unit) -> Unit
}

///|
priv struct RegisteredMethod[Auth] {
  meta : @client.MethodMetadata
  request_type_descriptor_json : Json
  response_type_descriptor_json : Json
  /// Handles a framed `application/skir` stream (all 4 modes).
  handle_framed : async (
    ServerStreamReader[Bytes],
    async (Bytes) -> Unit,
    ServerCallContext[Auth],
    @client.UnrecognizedValues,
    Int32,
  ) -> Unit
  /// Handles a simple HTTP/1.1 unary JSON request (returns `None` for streaming methods).
  handle_simple_unary : (async (
    String,
    @client.UnrecognizedValues,
    Int32,
    Bool,
    ServerCallContext[Auth],
  ) -> String)?
}

///|
/// Standalone single-port HTTP/2 (`h2` / `h2c`) + HTTP/1.1 SkirRPC server.
///
/// Supports all 4 RPC modes (unary, response-streaming, request-streaming,
/// bidirectional streaming), message compression, deadlines, cooperative
/// cancellation, interceptors, built-in health checking (`skir.health.Check`,
/// `skir.health.Watch`, `GET /healthz`), `?list` reflection, Skir Studio
/// (`?studio`), and full backward compatibility with `SimpleRpcClient` and
/// browser `WebStreamingRpcClient`.
pub struct RpcServer[Auth] {
  priv base_path : String
  priv auth_extractor : async (@client.Headers) -> Auth
  priv keep_unrecognized_values : Bool
  priv max_nesting_depth : Int32
  priv response_compression : String
  priv min_compression_bytes : Int32
  priv max_receive_message_bytes : Int32
  priv max_send_message_bytes : Int32
  priv max_concurrent_streams : Int32
  priv max_rapid_resets : Int32
  priv header_read_timeout_ms : Int32
  priv idle_timeout_ms : Int32
  priv codec_map : Map[String, CompressionCodec]
  priv enable_cors : Bool
  priv enable_health_service : Bool
  priv studio_app_js_url : String
  priv expose_schema : Bool
  priv can_send_unknown_error_message : (ServerErrorInfo[Auth]) -> Bool
  priv error_logger : (ServerErrorInfo[Auth]) -> Unit
  priv interceptors : Array[ServerInterceptor[Auth]]
  priv tls : TlsServerOptions?
  priv by_num : @hashmap.HashMap[Int32, RegisteredMethod[Auth]]
  priv by_name : @hashmap.HashMap[String, Int32]
  priv health_statuses : Map[String, ServingStatus]
  priv health_watchers : Map[String, Array[@aqueue.Queue[ServingStatus]]]
  priv active_h2_conns : Array[H2Connection]
  priv mut tcp_server : @socket.TcpServer?
  priv mut shutting_down : Bool
  priv mut in_flight_calls : Int32
}

///|
/// Creates a new `RpcServer[Auth]` with an `auth_extractor`.
///
/// Parameters:
/// - `keep_unrecognized_values`: Whether to keep unrecognized fields/variants
///   when deserializing incoming requests. Defaults to `false`.
///
///   **WARNING:** Only enable this for data from trusted sources. Malicious
///   actors could inject fields with IDs not yet defined in your schema. If
///   you preserve this data and later define those IDs in a future schema
///   version, the injected data could be deserialized as valid fields, leading
///   to security vulnerabilities or data corruption.
/// - `max_nesting_depth`: Maximum allowed container nesting depth when
///   deserializing incoming request payloads (both Skir binary and JSON).
///   Setting a non-negative limit protects the server from denial-of-service
///   attacks (such as stack overflow) caused by maliciously crafted, deeply
///   nested payloads. Requests exceeding this limit are rejected with
///   `InvalidArgument` (framed) or HTTP 400 (HTTP/1.1 unary) before recursive
///   parsing occurs. Negative values disable the check. Defaults to `128`.
/// - `response_compression`: Preferred outbound response compression codec
///   (defaults to `"identity"`).
/// - `min_compression_bytes`: Minimum uncompressed payload size in bytes
///   before compressing outbound frames (defaults to `256`).
/// - `studio_app_js_url`: Custom URL for the Skir Studio standalone JS bundle.
///   Only used when `expose_schema` is `true` (the default).
/// - `expose_schema`: Whether to expose the service's method signatures and
///   schema via the `?list` reflection endpoint and the `?studio` (or empty
///   query) Skir Studio web UI. When `false`, requests to `?list`, `?studio`,
///   or an empty query return HTTP 404 (`"not found"`), while normal RPC calls
///   continue to work. Defaults to `true`.
pub fn[Auth] RpcServer::new(
  auth_extractor~ : async (@client.Headers) -> Auth,
  base_path~ : String = "/",
  keep_unrecognized_values~ : Bool = false,
  max_nesting_depth~ : Int32 = 128,
  response_compression~ : String = "identity",
  min_compression_bytes~ : Int32 = default_min_compression_bytes,
  max_receive_message_bytes~ : Int32 = default_max_message_bytes,
  max_send_message_bytes~ : Int32 = default_max_message_bytes,
  max_concurrent_streams~ : Int32 = default_max_concurrent_streams,
  max_rapid_resets? : Int32,
  header_read_timeout_ms~ : Int32 = default_header_read_timeout_ms,
  idle_timeout_ms~ : Int32 = default_idle_timeout_ms,
  codecs~ : Array[CompressionCodec] = [],
  enable_cors~ : Bool = false,
  enable_health_service~ : Bool = true,
  studio_app_js_url~ : String = default_studio_app_js_url,
  expose_schema~ : Bool = true,
  can_send_unknown_error_message~ : (ServerErrorInfo[Auth]) -> Bool = _ => false,
  error_logger~ : (ServerErrorInfo[Auth]) -> Unit = _ => (),
  interceptors~ : Array[ServerInterceptor[Auth]] = [],
  tls? : TlsServerOptions,
) -> RpcServer[Auth] {
  let normalized_base = normalize_base_path(base_path)
  let health_statuses : Map[String, ServingStatus] = Map([])
  health_statuses.set("", ServingStatus::Serving)
  let resolved_max_rapid_resets = match max_rapid_resets {
    Some(v) => v
    None => {
      let doubled = max_concurrent_streams * 2
      if doubled > 100 {
        doubled
      } else {
        100
      }
    }
  }
  let server : RpcServer[Auth] = {
    base_path: normalized_base,
    auth_extractor,
    keep_unrecognized_values,
    max_nesting_depth,
    response_compression: response_compression.to_lower(),
    min_compression_bytes,
    max_receive_message_bytes,
    max_send_message_bytes,
    max_concurrent_streams,
    max_rapid_resets: resolved_max_rapid_resets,
    header_read_timeout_ms,
    idle_timeout_ms,
    codec_map: build_codec_map(codecs),
    enable_cors,
    enable_health_service,
    studio_app_js_url,
    expose_schema,
    can_send_unknown_error_message,
    error_logger,
    interceptors: interceptors.copy(),
    tls,
    by_num: @hashmap.HashMap([]),
    by_name: @hashmap.HashMap([]),
    health_statuses,
    health_watchers: Map([]),
    active_h2_conns: [],
    tcp_server: None,
    shutting_down: false,
    in_flight_calls: 0,
  }
  if enable_health_service {
    server.register_health_methods()
  }
  server
}

///|
/// Creates a new `RpcServer[Unit]` with no authentication required.
///
/// See `RpcServer::new` for parameter documentation (including the
/// `**WARNING:**` on `keep_unrecognized_values`).
pub fn RpcServer::new_unauthenticated(
  base_path~ : String = "/",
  keep_unrecognized_values~ : Bool = false,
  max_nesting_depth~ : Int32 = 128,
  response_compression~ : String = "identity",
  min_compression_bytes~ : Int32 = default_min_compression_bytes,
  max_receive_message_bytes~ : Int32 = default_max_message_bytes,
  max_send_message_bytes~ : Int32 = default_max_message_bytes,
  max_concurrent_streams~ : Int32 = default_max_concurrent_streams,
  max_rapid_resets? : Int32,
  header_read_timeout_ms~ : Int32 = default_header_read_timeout_ms,
  idle_timeout_ms~ : Int32 = default_idle_timeout_ms,
  codecs~ : Array[CompressionCodec] = [],
  enable_cors~ : Bool = false,
  enable_health_service~ : Bool = true,
  studio_app_js_url~ : String = default_studio_app_js_url,
  expose_schema~ : Bool = true,
  can_send_unknown_error_message~ : (ServerErrorInfo[Unit]) -> Bool = _ => false,
  error_logger~ : (ServerErrorInfo[Unit]) -> Unit = _ => (),
  interceptors~ : Array[ServerInterceptor[Unit]] = [],
  tls? : TlsServerOptions,
) -> RpcServer[Unit] {
  RpcServer::new(
    auth_extractor=_ => (),
    base_path~,
    keep_unrecognized_values~,
    max_nesting_depth~,
    response_compression~,
    min_compression_bytes~,
    max_receive_message_bytes~,
    max_send_message_bytes~,
    max_concurrent_streams~,
    max_rapid_resets?,
    header_read_timeout_ms~,
    idle_timeout_ms~,
    codecs~,
    enable_cors~,
    enable_health_service~,
    studio_app_js_url~,
    expose_schema~,
    can_send_unknown_error_message~,
    error_logger~,
    interceptors~,
    tls?,
  )
}

///|
fn[Auth] RpcServer::register_health_methods(self : RpcServer[Auth]) -> Unit {
  self.add_method(health_check_method(), (service_name, _ctx) => {
    match self.health_statuses.get(service_name) {
      Some(status) => status.to_string()
      None =>
        raise @client.RpcError::new(
          @client.RpcErrorCode::NotFound,
          "unknown service: " + service_name,
        )
    }
  })
  self.add_response_streaming_method(health_watch_method(), (
    service_name,
    writer,
    ctx,
  ) => {
    ctx.flush_response_headers()
    let initial = match self.health_statuses.get(service_name) {
      Some(s) => s
      None => ServingStatus::ServiceUnknown
    }
    writer.write(initial.to_string())
    let q : @aqueue.Queue[ServingStatus] = @aqueue.Queue(
      kind=@aqueue.Kind::Unbounded,
    )
    match self.health_watchers.get(service_name) {
      Some(arr) => arr.push(q)
      None => self.health_watchers.set(service_name, [q])
    }
    ctx.on_cancel(() => q.close())
    let mut last = initial
    while !ctx.is_cancelled() {
      let next = q.get() catch { _ => break }
      if next != last {
        last = next
        writer.write(next.to_string()) catch {
          _ => break
        }
      }
    }
  })
}

///|
/// Updates the serving status for `service_name` (`""` for overall server
/// health) and notifies any active `skir.health.Watch` subscribers.
pub fn[Auth] RpcServer::set_health_status(
  self : RpcServer[Auth],
  service_name : String,
  status : ServingStatus,
) -> Unit {
  self.health_statuses.set(service_name, status)
  match self.health_watchers.get(service_name) {
    Some(arr) =>
      for q in arr {
        let _ = q.try_put(status) catch { _ => false }
      }
    None => ()
  }
}

///|
/// Returns the registered `ServingStatus` for `service_name`, or `None`.
pub fn[Auth] RpcServer::get_health_status(
  self : RpcServer[Auth],
  service_name : String,
) -> ServingStatus? {
  self.health_statuses.get(service_name)
}

///|
/// Registers a unary RPC method (`Request -> Response`).
pub fn[Req, Resp, Auth] RpcServer::add_method(
  self : RpcServer[Auth],
  rpc_method : @client.Method[Req, Resp],
  handler : async (Req, ServerCallContext[Auth]) -> Resp,
) -> Unit {
  let req_ser = rpc_method.request_serializer
  let resp_ser = rpc_method.response_serializer
  let meta = rpc_method.metadata()
  let entry : RegisteredMethod[Auth] = {
    meta,
    request_type_descriptor_json: req_ser.type_descriptor().as_json(),
    response_type_descriptor_json: resp_ser.type_descriptor().as_json(),
    handle_framed: (reader, write_bytes, ctx, unrecognized, max_nesting_depth) => {
      let raw_req = match reader.next() {
        Some(b) => b
        None =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::InvalidArgument,
            "missing request message for unary method " + meta.name,
          )
      }
      let req = match
        req_ser.from_bytes(
          raw_req,
          unrecognized_values=unrecognized,
          max_nesting_depth~,
        ) {
        Ok(v) => v
        Err(e) =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::InvalidArgument,
            "failed to decode request: " + e,
          )
      }
      let resp = handler(req, ctx)
      write_bytes(resp_ser.to_bytes(resp))
    },
    handle_simple_unary: Some((
      req_json,
      unrecognized,
      max_nesting_depth,
      readable,
      ctx,
    ) => {
      let req = match
        req_ser.from_json_code(
          req_json,
          unrecognized_values=unrecognized,
          max_nesting_depth~,
        ) {
        Ok(v) => v
        Err(e) =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::InvalidArgument,
            "bad request: can't parse JSON: " + e,
          )
      }
      let resp = handler(req, ctx)
      if readable {
        resp_ser.to_readable_json(resp).stringify()
      } else {
        resp_ser.to_dense_json_code(resp)
      }
    }),
  }
  self.by_num.set(meta.number, entry)
  self.by_name.set(meta.name, meta.number)
}

///|
/// Registers a response-streaming RPC method (`Request -> Stream<Response>`).
pub fn[Req, Resp, Auth] RpcServer::add_response_streaming_method(
  self : RpcServer[Auth],
  rpc_method : @client.ResponseStreamingMethod[Req, Resp],
  handler : async (Req, StreamWriter[Resp], ServerCallContext[Auth]) -> Unit,
) -> Unit {
  let req_ser = rpc_method.request_serializer
  let resp_ser = rpc_method.response_serializer
  let meta = rpc_method.metadata()
  let entry : RegisteredMethod[Auth] = {
    meta,
    request_type_descriptor_json: req_ser.type_descriptor().as_json(),
    response_type_descriptor_json: resp_ser.type_descriptor().as_json(),
    handle_framed: (reader, write_bytes, ctx, unrecognized, max_nesting_depth) => {
      let raw_req = match reader.next() {
        Some(b) => b
        None =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::InvalidArgument,
            "missing request message for response-streaming method " + meta.name,
          )
      }
      let req = match
        req_ser.from_bytes(
          raw_req,
          unrecognized_values=unrecognized,
          max_nesting_depth~,
        ) {
        Ok(v) => v
        Err(e) =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::InvalidArgument,
            "failed to decode request: " + e,
          )
      }
      let writer : StreamWriter[Resp] = {
        write_fn: msg => write_bytes(resp_ser.to_bytes(msg)),
      }
      handler(req, writer, ctx)
    },
    handle_simple_unary: None,
  }
  self.by_num.set(meta.number, entry)
  self.by_name.set(meta.name, meta.number)
}

///|
/// Registers a request-streaming RPC method (`Stream<Request> -> Response`).
pub fn[Req, Resp, Auth] RpcServer::add_request_streaming_method(
  self : RpcServer[Auth],
  rpc_method : @client.RequestStreamingMethod[Req, Resp],
  handler : async (ServerStreamReader[Req], ServerCallContext[Auth]) -> Resp,
) -> Unit {
  let req_ser = rpc_method.request_serializer
  let resp_ser = rpc_method.response_serializer
  let meta = rpc_method.metadata()
  let entry : RegisteredMethod[Auth] = {
    meta,
    request_type_descriptor_json: req_ser.type_descriptor().as_json(),
    response_type_descriptor_json: resp_ser.type_descriptor().as_json(),
    handle_framed: (reader, write_bytes, ctx, unrecognized, max_nesting_depth) => {
      let typed_reader : ServerStreamReader[Req] = {
        next_fn: () => {
          match reader.next() {
            Some(raw) =>
              match
                req_ser.from_bytes(
                  raw,
                  unrecognized_values=unrecognized,
                  max_nesting_depth~,
                ) {
                Ok(v) => Some(v)
                Err(e) =>
                  raise @client.RpcError::new(
                    @client.RpcErrorCode::InvalidArgument,
                    "failed to decode streamed request: " + e,
                  )
              }
            None => None
          }
        },
      }
      let resp = handler(typed_reader, ctx)
      write_bytes(resp_ser.to_bytes(resp))
    },
    handle_simple_unary: None,
  }
  self.by_num.set(meta.number, entry)
  self.by_name.set(meta.name, meta.number)
}

///|
/// Registers a bidirectional streaming RPC method
/// (`Stream<Request> -> Stream<Response>`).
pub fn[Req, Resp, Auth] RpcServer::add_bidi_streaming_method(
  self : RpcServer[Auth],
  rpc_method : @client.BidiStreamingMethod[Req, Resp],
  handler : async (
    ServerStreamReader[Req],
    StreamWriter[Resp],
    ServerCallContext[Auth],
  ) -> Unit,
) -> Unit {
  let req_ser = rpc_method.request_serializer
  let resp_ser = rpc_method.response_serializer
  let meta = rpc_method.metadata()
  let entry : RegisteredMethod[Auth] = {
    meta,
    request_type_descriptor_json: req_ser.type_descriptor().as_json(),
    response_type_descriptor_json: resp_ser.type_descriptor().as_json(),
    handle_framed: (reader, write_bytes, ctx, unrecognized, max_nesting_depth) => {
      let typed_reader : ServerStreamReader[Req] = {
        next_fn: () => {
          match reader.next() {
            Some(raw) =>
              match
                req_ser.from_bytes(
                  raw,
                  unrecognized_values=unrecognized,
                  max_nesting_depth~,
                ) {
                Ok(v) => Some(v)
                Err(e) =>
                  raise @client.RpcError::new(
                    @client.RpcErrorCode::InvalidArgument,
                    "failed to decode streamed request: " + e,
                  )
              }
            None => None
          }
        },
      }
      let writer : StreamWriter[Resp] = {
        write_fn: msg => write_bytes(resp_ser.to_bytes(msg)),
      }
      handler(typed_reader, writer, ctx)
    },
    handle_simple_unary: None,
  }
  self.by_num.set(meta.number, entry)
  self.by_name.set(meta.name, meta.number)
}

///|
/// Binds to `host:port` (defaults to `127.0.0.1:0`) and spawns the connection
/// accept loop in `group`.
///
/// Returns the resolved `ServerAddress` (including the ephemeral port when
/// `port = 0`).
pub async fn[Auth, G] RpcServer::listen(
  self : RpcServer[Auth],
  group : @async.TaskGroup[G],
  host~ : String = "127.0.0.1",
  port~ : Int32 = 0,
) -> ServerAddress {
  let addr = @socket.Addr::parse(host + ":" + port.to_string())
  let tcp_server = @socket.TcpServer::TcpServer(addr, reuse_addr=true)
  self.tcp_server = Some(tcp_server)
  let bound_port = tcp_server.addr.port()
  let scheme = match self.tls {
    Some(_) => "https"
    None => "http"
  }
  let path_suffix = if self.base_path == "/" { "" } else { self.base_path }
  let url = scheme + "://" + host + ":" + bound_port.to_string() + path_suffix

  group.spawn_bg(no_wait=true, allow_failure=true, () => {
    while !self.shutting_down {
      let (tcp, _peer) = tcp_server.accept() catch { _ => break }
      group.spawn_bg(no_wait=true, allow_failure=true, () => {
        self.handle_connection(group, tcp)
      })
    }
  })

  { host, port: bound_port, url, }
}

///|
/// Gracefully shuts down the server:
/// 1. Stops accepting new connections and sets `""` health to `NotServing`.
/// 2. Sends HTTP/2 `GOAWAY(NO_ERROR)` to all active connections.
/// 3. Waits up to `grace_period_ms` for in-flight RPCs to complete.
/// 4. Closes remaining sockets.
pub async fn[Auth] RpcServer::shutdown(
  self : RpcServer[Auth],
  grace_period_ms~ : Int32 = 5000,
) -> Unit {
  if self.shutting_down {
    return
  }
  self.shutting_down = true
  self.set_health_status("", ServingStatus::NotServing)
  match self.tcp_server {
    Some(s) => {
      s.close()
      self.tcp_server = None
    }
    None => ()
  }
  for conn in self.active_h2_conns {
    conn.send_goaway()
  }
  let deadline = @async.now() + grace_period_ms.to_int64()
  while self.in_flight_calls > 0 && @async.now() < deadline {
    @async.sleep(10)
  }
  for conn in self.active_h2_conns {
    conn.close()
  }
  self.active_h2_conns.clear()
}

///|
async fn[Auth, G] RpcServer::handle_connection(
  self : RpcServer[Auth],
  group : @async.TaskGroup[G],
  tcp : @socket.Tcp,
) -> Unit {
  match self.tls {
    Some(tls_opts) => {
      let tls_conn = @tls.Tls::server(
        tcp,
        private_key_file=tls_opts.private_key_file,
        private_key_type=tls_opts.private_key_type,
        certificate_file=tls_opts.certificate_file,
        certificate_type=tls_opts.certificate_type,
      ) catch {
        _ => {
          tcp.close()
          return
        }
      }
      let peer_cert = tls_conn.get_peer_certificate() catch { _ => None }
      self.demux_and_serve(
        group,
        tls_conn,
        tls_conn,
        () => tls_conn.close(),
        peer_cert,
      )
    }
    None => self.demux_and_serve(group, tcp, tcp, () => tcp.close(), None)
  }
}

///|
/// Peeks the first 4 bytes of a connection: `"PRI "` routes to HTTP/2 (`h2c`),
/// anything else routes to HTTP/1.1.
async fn[Auth, G] RpcServer::demux_and_serve(
  self : RpcServer[Auth],
  group : @async.TaskGroup[G],
  reader : &@io.Reader,
  writer : &@io.Writer,
  close_fn : () -> Unit,
  peer_cert : Bytes?,
) -> Unit {
  let start_ms = @async.now()
  let first4_opt : Bytes? = if self.header_read_timeout_ms > 0 {
    @async.with_timeout_opt(self.header_read_timeout_ms, () => {
      reader.read_exactly(4)
    }) catch {
      _ => None
    }
  } else {
    Some(reader.read_exactly(4)) catch {
      _ => None
    }
  }
  let first4 = match first4_opt {
    Some(b) => b
    None => {
      close_fn()
      return
    }
  }
  let remaining_header_ms = if self.header_read_timeout_ms > 0 {
    let elapsed = (@async.now() - start_ms).to_int()
    let rem = self.header_read_timeout_ms - elapsed
    if rem <= 1 {
      1
    } else {
      rem
    }
  } else {
    0
  }
  let prefixed = PrefixedReader::new(first4, reader)
  if first4 == b"PRI " {
    let conn = H2Connection::new(
      is_server=true,
      prefixed,
      writer,
      close_fn,
      local_max_concurrent_streams=self.max_concurrent_streams,
      max_rapid_resets=self.max_rapid_resets,
      header_read_timeout_ms=remaining_header_ms,
      idle_timeout_ms=self.idle_timeout_ms,
    )
    self.active_h2_conns.push(conn)
    conn.send_initial_settings() catch {
      _ => {
        conn.close()
        return
      }
    }
    conn.run_read_loop((stream, req_headers, end_stream) => {
      group.spawn_bg(no_wait=true, allow_failure=true, () => {
        self.handle_h2_stream(stream, req_headers, end_stream, peer_cert)
      })
    })
  } else {
    self.handle_http1_connection(
      prefixed, writer, close_fn, peer_cert, remaining_header_ms,
    )
  }
}

///|
async fn[Auth] RpcServer::handle_h2_stream(
  self : RpcServer[Auth],
  stream : H2Stream,
  raw_headers : Array[(String, String)],
  initial_end_stream : Bool,
  peer_cert : Bytes?,
) -> Unit {
  self.in_flight_calls = self.in_flight_calls + 1
  let mut http_method = "POST"
  let mut raw_path = "/"
  let req_headers = @client.Headers::empty()
  for pair in raw_headers {
    let (k, v) = pair
    if k == ":method" {
      http_method = v
    } else if k == ":path" {
      raw_path = v
    } else if !k.has_prefix(":") {
      req_headers.append(k, v)
    }
  }

  let (path_only, query_str) = split_path_and_query(raw_path)
  let content_type = match req_headers.get_first("content-type") {
    Some(v) => v.to_lower()
    None => ""
  }

  if http_method == "OPTIONS" && self.enable_cors {
    let cors = self.cors_headers_list()
    let hdrs : Array[(String, String)] = [(":status", "204")]
    for pair in cors {
      hdrs.push(pair)
    }
    stream.send_headers(hdrs, end_stream=true) catch {
      _ => ()
    }
    self.in_flight_calls = self.in_flight_calls - 1
    return
  }

  if http_method == "GET" &&
    self.enable_health_service &&
    self.is_healthz_path(path_only) {
    let (status, body) = self.evaluate_healthz(query_str)
    let hdrs : Array[(String, String)] = [
      (":status", status.to_string()),
      ("content-type", "text/plain; charset=utf-8"),
    ]
    self.append_cors_headers(hdrs)
    stream.send_headers(hdrs, end_stream=false) catch {
      _ => ()
    }
    stream.send_data(@utf8.encode(body), end_stream=true) catch {
      _ => ()
    }
    self.in_flight_calls = self.in_flight_calls - 1
    return
  }

  if http_method == "POST" && content_type.has_prefix(skir_content_type) {
    self.handle_h2_framed_rpc(
      stream, path_only, req_headers, initial_end_stream, peer_cert,
    )
    self.in_flight_calls = self.in_flight_calls - 1
    return
  }

  // Fallback: simple HTTP/1.1 unary protocol over HTTP/2
  if http_method != "GET" {
    match req_headers.get_first("content-length") {
      Some(cl_raw) =>
        match parse_content_length_i64(cl_raw) {
          Some(cl) =>
            if self.max_receive_message_bytes >= 0 &&
              cl > self.max_receive_message_bytes.to_int64() {
              let hdrs : Array[(String, String)] = [
                (":status", "413"),
                ("content-type", "text/plain; charset=utf-8"),
              ]
              self.append_cors_headers(hdrs)
              stream.send_headers(hdrs, end_stream=false) catch {
                _ => ()
              }
              stream.send_data(
                @utf8.encode("payload too large"),
                end_stream=true,
              ) catch {
                _ => ()
              }
              self.in_flight_calls = self.in_flight_calls - 1
              return
            }
          None => {
            let hdrs : Array[(String, String)] = [
              (":status", "400"),
              ("content-type", "text/plain; charset=utf-8"),
            ]
            self.append_cors_headers(hdrs)
            stream.send_headers(hdrs, end_stream=false) catch {
              _ => ()
            }
            stream.send_data(
              @utf8.encode("bad request: invalid content-length"),
              end_stream=true,
            ) catch {
              _ => ()
            }
            self.in_flight_calls = self.in_flight_calls - 1
            return
          }
        }
      None => ()
    }
  }
  let body_text = if http_method == "GET" {
    percent_decode_query(query_str)
  } else if initial_end_stream {
    ""
  } else {
    match
      read_all_h2_stream_data_bounded(stream, self.max_receive_message_bytes) {
      Some(bytes) => @utf8.decode(bytes[:]) catch { _ => "" }
      None => {
        let hdrs : Array[(String, String)] = [
          (":status", "413"),
          ("content-type", "text/plain; charset=utf-8"),
        ]
        self.append_cors_headers(hdrs)
        stream.send_headers(hdrs, end_stream=false) catch {
          _ => ()
        }
        stream.send_data(@utf8.encode("payload too large"), end_stream=true) catch {
          _ => ()
        }
        self.in_flight_calls = self.in_flight_calls - 1
        return
      }
    }
  }
  let (status, ct, extra_hdrs, resp_body) = self.dispatch_simple_unary(
    body_text, req_headers, peer_cert,
  )
  let hdrs : Array[(String, String)] = [
    (":status", status.to_string()),
    ("content-type", ct),
  ]
  self.append_cors_headers(hdrs)
  for pair in extra_hdrs.entries() {
    hdrs.push(pair)
  }
  stream.send_headers(hdrs, end_stream=false) catch {
    _ => ()
  }
  stream.send_data(@utf8.encode(resp_body), end_stream=true) catch {
    _ => ()
  }
  self.in_flight_calls = self.in_flight_calls - 1
}

///|
async fn[Auth] RpcServer::handle_h2_framed_rpc(
  self : RpcServer[Auth],
  stream : H2Stream,
  path_only : String,
  req_headers : @client.Headers,
  initial_end_stream : Bool,
  peer_cert : Bytes?,
) -> Unit {
  let entry = match self.resolve_framed_method(path_only) {
    Some(e) => e
    None => {
      let err = @client.RpcError::new(
        @client.RpcErrorCode::Unimplemented,
        "method not found: " + path_only,
      )
      self.send_h2_framed_error(stream, err, @client.Headers::empty())
      return
    }
  }

  let req_encoding = match req_headers.get_first(header_skir_encoding) {
    Some(v) => v.trim().to_owned().to_lower()
    None => "identity"
  }
  let req_codec = match self.codec_map.get(req_encoding) {
    Some(c) => c
    None => {
      let err = @client.RpcError::new(
        @client.RpcErrorCode::Unimplemented,
        "unsupported skir-encoding: " + req_encoding,
      )
      self.send_h2_framed_error(stream, err, @client.Headers::empty())
      return
    }
  }
  let resp_codec = negotiate_response_codec(
    self.response_compression,
    req_headers.get_first(header_skir_accept_encoding),
    self.codec_map,
  )

  let deadline_epoch_ms : Int64? = match
    req_headers.get_first(header_skir_timeout) {
    Some(raw) =>
      match parse_skir_timeout(raw) {
        Some(ms) => Some(@async.now() + ms)
        None => None
      }
    None => None
  }

  let auth = (self.auth_extractor)(req_headers) catch {
    @client.RpcError(..) as rpc_err => {
      self.log_server_error(entry.meta, rpc_err, None, req_headers)
      self.send_h2_framed_error(stream, rpc_err, @client.Headers::empty())
      return
    }
    err => {
      let rpc_err = @client.RpcError::new(
        @client.RpcErrorCode::Unauthenticated,
        err.to_string(),
      )
      self.log_server_error(entry.meta, rpc_err, None, req_headers)
      self.send_h2_framed_error(stream, rpc_err, @client.Headers::empty())
      return
    }
  }

  let mut headers_sent = false
  let response_headers = @client.Headers::empty()
  let response_trailers = @client.Headers::empty()

  let flush_headers = async fn() {
    if headers_sent {
      return
    }
    headers_sent = true
    let hdrs : Array[(String, String)] = [
      (":status", "200"),
      ("content-type", skir_content_type),
    ]
    if resp_codec.name != "identity" {
      hdrs.push((header_skir_encoding, resp_codec.name))
    }
    let accept_enc = accept_encoding_header(self.codec_map)
    if accept_enc != "" {
      hdrs.push((header_skir_accept_encoding, accept_enc))
    }
    self.append_cors_headers(hdrs)
    for pair in response_headers.entries() {
      hdrs.push(pair)
    }
    stream.send_headers(hdrs, end_stream=false) catch {
      _ => ()
    }
  }

  let ctx : ServerCallContext[Auth] = {
    auth,
    request_headers: req_headers,
    response_headers,
    response_trailers,
    deadline_epoch_ms,
    peer_certificate: peer_cert,
    cancelled: false,
    cancel_callbacks: [],
    flush_headers_fn: flush_headers,
  }
  stream.on_reset(() => ctx.trigger_cancel())

  // Incremental request frame reader
  let decoder = FrameDecoder::new(
    max_receive_message_bytes=self.max_receive_message_bytes,
  )
  let pending_frames : Array[DecodedFrame] = []
  let mut inbound_eof = initial_end_stream

  let req_reader : ServerStreamReader[Bytes] = {
    next_fn: () => {
      while pending_frames.is_empty() {
        if inbound_eof {
          decoder.finish()
          return None
        }
        let ev = stream.events.get() catch {
          _ => {
            inbound_eof = true
            decoder.finish()
            return None
          }
        }
        match ev {
          Data(chunk, end_stream) => {
            let decoded = decoder.push(chunk)
            for f in decoded {
              pending_frames.push(f)
            }
            if end_stream {
              inbound_eof = true
            }
          }
          Headers(_, end_stream) => if end_stream { inbound_eof = true }
          Reset(_) => {
            ctx.trigger_cancel()
            raise @client.RpcError::new(
              @client.RpcErrorCode::Cancelled,
              "stream cancelled by client",
            )
          }
          Eof => inbound_eof = true
        }
      }
      let frame = pending_frames.remove(0)
      if frame.is_compressed() {
        Some(
          (req_codec.decompress)(frame.payload, self.max_receive_message_bytes),
        )
      } else {
        Some(frame.payload)
      }
    },
  }

  let write_response_bytes = async fn(payload : Bytes) {
    if ctx.is_cancelled() {
      raise @client.RpcError::new(
        @client.RpcErrorCode::Cancelled,
        "call cancelled",
      )
    }
    flush_headers()
    let framed = encode_message_frame(
      payload,
      resp_codec,
      self.min_compression_bytes,
      self.max_send_message_bytes,
    )
    stream.send_data(framed, end_stream=false) catch {
      err =>
        raise @client.RpcError::new(
          @client.RpcErrorCode::Cancelled,
          "failed to write response frame: " + err.to_string(),
        )
    }
  }

  let unrecognized = if self.keep_unrecognized_values {
    @client.UnrecognizedValues::Keep
  } else {
    @client.UnrecognizedValues::Drop
  }

  let run_with_interceptors = async fn() {
    self.execute_interceptors(entry.meta, ctx, 0, () => {
      (entry.handle_framed)(
        req_reader,
        write_response_bytes,
        ctx,
        unrecognized,
        self.max_nesting_depth,
      )
    })
  }

  let outcome : Result[Unit, Error] = match deadline_epoch_ms {
    Some(dl) => {
      let rem = dl - @async.now()
      if rem <= 0L {
        ctx.trigger_cancel()
        Err(
          @client.RpcError::new(
            @client.RpcErrorCode::DeadlineExceeded,
            "deadline exceeded",
          ),
        )
      } else {
        let timeout_i32 = if rem > 2_147_483_647L {
          2_147_483_647
        } else {
          rem.to_int()
        }
        Ok(@async.with_timeout(timeout_i32, run_with_interceptors)) catch {
          @async.TimeoutError => {
            ctx.trigger_cancel()
            Err(
              @client.RpcError::new(
                @client.RpcErrorCode::DeadlineExceeded,
                "deadline exceeded",
              ),
            )
          }
          e => Err(e)
        }
      }
    }
    None => Ok(run_with_interceptors()) catch { e => Err(e) }
  }

  match outcome {
    Ok(_) => {
      flush_headers()
      let eos = encode_end_stream_frame({
        code: 0,
        message: "",
        details: [],
        trailers: response_trailers,
      })
      stream.send_data(eos, end_stream=true) catch {
        _ => ()
      }
    }
    Err(@client.RpcError(..) as rpc_err) => {
      self.log_server_error(entry.meta, rpc_err, Some(auth), req_headers)
      flush_headers()
      let merged_trailers = response_trailers.overridden_with(rpc_err.headers())
      let eos = encode_end_stream_frame({
        code: rpc_err.code().wire_number(),
        message: rpc_err.message(),
        details: rpc_err.raw_details(),
        trailers: merged_trailers,
      })
      stream.send_data(eos, end_stream=true) catch {
        _ => ()
      }
    }
    Err(err) => {
      let raw_msg = err.to_string()
      let info : ServerErrorInfo[Auth] = {
        method_meta: entry.meta,
        error_message: raw_msg,
        code: @client.RpcErrorCode::Internal,
        auth: Some(auth),
        request_headers: req_headers,
      }
      (self.error_logger)(info)
      let public_msg = if (self.can_send_unknown_error_message)(info) {
        raw_msg
      } else {
        "internal server error"
      }
      flush_headers()
      let eos = encode_end_stream_frame({
        code: @client.RpcErrorCode::Internal.wire_number(),
        message: public_msg,
        details: [],
        trailers: response_trailers,
      })
      stream.send_data(eos, end_stream=true) catch {
        _ => ()
      }
    }
  }
}

///|
async fn[Auth] RpcServer::send_h2_framed_error(
  self : RpcServer[Auth],
  stream : H2Stream,
  rpc_err : @client.RpcError,
  response_headers : @client.Headers,
) -> Unit {
  let hdrs : Array[(String, String)] = [
    (":status", "200"),
    ("content-type", skir_content_type),
  ]
  self.append_cors_headers(hdrs)
  for pair in response_headers.entries() {
    hdrs.push(pair)
  }
  stream.send_headers(hdrs, end_stream=false) catch {
    _ => ()
  }
  let eos = encode_end_stream_frame({
    code: rpc_err.code().wire_number(),
    message: rpc_err.message(),
    details: rpc_err.raw_details(),
    trailers: rpc_err.headers(),
  })
  stream.send_data(eos, end_stream=true) catch {
    _ => ()
  }
}

///|
async fn[Auth] RpcServer::execute_interceptors(
  self : RpcServer[Auth],
  meta : @client.MethodMetadata,
  ctx : ServerCallContext[Auth],
  idx : Int32,
  terminal : async () -> Unit,
) -> Unit {
  if idx >= self.interceptors.length() {
    terminal()
  } else {
    let interceptor = self.interceptors[idx]
    let call : ServerInterceptCall[Auth] = { method_meta: meta, ctx, }
    (interceptor.intercept)(call, () => {
      self.execute_interceptors(meta, ctx, idx + 1, terminal)
    })
  }
}

///|
fn[Auth] RpcServer::log_server_error(
  self : RpcServer[Auth],
  meta : @client.MethodMetadata,
  err : @client.RpcError,
  auth : Auth?,
  req_headers : @client.Headers,
) -> Unit {
  let info : ServerErrorInfo[Auth] = {
    method_meta: meta,
    error_message: err.message(),
    code: err.code(),
    auth,
    request_headers: req_headers,
  }
  (self.error_logger)(info)
}

///|
/// Handles an HTTP/1.1 connection (supports keep-alive, `OPTIONS` CORS,
/// `GET /healthz`, framed `POST /{name}:{num}` with `application/skir` over
/// chunked transfer for `WebStreamingRpcClient`, and simple unary `GET`/`POST`
/// for `SimpleRpcClient`, `?list`, and `?studio`).
async fn[Auth] RpcServer::handle_http1_connection(
  self : RpcServer[Auth],
  reader : &@io.Reader,
  writer : &@io.Writer,
  close_fn : () -> Unit,
  peer_cert : Bytes?,
  initial_header_timeout_ms : Int32,
) -> Unit {
  let http1_reader = Http1Reader::new(reader)
  let mut is_first_request = true
  while !self.shutting_down {
    if !is_first_request {
      let has_data = if self.idle_timeout_ms > 0 {
        match
          (@async.with_timeout_opt(self.idle_timeout_ms, () => {
            http1_reader.wait_for_data()
          }) catch {
            _ => None
          }) {
          Some(ok) => ok
          None => false
        }
      } else {
        http1_reader.wait_for_data()
      }
      if !has_data {
        break
      }
    }
    let head_timeout = if is_first_request {
      initial_header_timeout_ms
    } else {
      self.header_read_timeout_ms
    }
    is_first_request = false

    let head_res : Http1HeadResult = if head_timeout > 0 {
      match
        (@async.with_timeout_opt(head_timeout, () => {
          read_http1_request_head(http1_reader, default_max_header_bytes)
        }) catch {
          _ => None
        }) {
        Some(res) => res
        None => Http1HeadResult::Timeout
      }
    } else {
      read_http1_request_head(http1_reader, default_max_header_bytes)
    }

    let (http_method, raw_path, req_headers, content_length, is_chunked) = match
      head_res {
      Http1HeadResult::Ok(m, p, h, cl, ch) => (m, p, h, cl, ch)
      Http1HeadResult::TooLarge => {
        let hdrs : Array[(String, String)] = [
          ("Content-Type", "text/plain; charset=utf-8"),
          ("Connection", "close"),
        ]
        self.append_cors_headers(hdrs)
        write_http1_response(
          writer,
          431,
          http1_reason(431),
          hdrs,
          @utf8.encode("request header fields too large"),
        ) catch {
          _ => ()
        }
        break
      }
      Http1HeadResult::BadRequest => {
        let hdrs : Array[(String, String)] = [
          ("Content-Type", "text/plain; charset=utf-8"),
          ("Connection", "close"),
        ]
        self.append_cors_headers(hdrs)
        write_http1_response(
          writer,
          400,
          http1_reason(400),
          hdrs,
          @utf8.encode("bad request"),
        ) catch {
          _ => ()
        }
        break
      }
      Http1HeadResult::Timeout | Http1HeadResult::Eof => break
    }

    let (path_only, query_str) = split_path_and_query(raw_path)
    let content_type = match req_headers.get_first("content-type") {
      Some(v) => v.to_lower()
      None => ""
    }
    let is_framed = http_method == "POST" &&
      content_type.has_prefix(skir_content_type)
    let body_cap : Int32 = if is_framed {
      -1
    } else {
      self.max_receive_message_bytes
    }

    if !is_chunked && body_cap >= 0 && content_length > body_cap.to_int64() {
      let hdrs : Array[(String, String)] = [
        ("Content-Type", "text/plain; charset=utf-8"),
        ("Connection", "close"),
      ]
      self.append_cors_headers(hdrs)
      write_http1_response(
        writer,
        413,
        http1_reason(413),
        hdrs,
        @utf8.encode("payload too large"),
      ) catch {
        _ => ()
      }
      break
    }

    let body_bytes : Bytes = if is_chunked {
      match read_http1_chunked_body_bounded(http1_reader, body_cap) {
        ChunkedReadResult::Ok(b) => b
        ChunkedReadResult::PayloadTooLarge => {
          let hdrs : Array[(String, String)] = [
            ("Content-Type", "text/plain; charset=utf-8"),
            ("Connection", "close"),
          ]
          self.append_cors_headers(hdrs)
          write_http1_response(
            writer,
            413,
            http1_reason(413),
            hdrs,
            @utf8.encode("payload too large"),
          ) catch {
            _ => ()
          }
          break
        }
        ChunkedReadResult::BadRequest => {
          let hdrs : Array[(String, String)] = [
            ("Content-Type", "text/plain; charset=utf-8"),
            ("Connection", "close"),
          ]
          self.append_cors_headers(hdrs)
          write_http1_response(
            writer,
            400,
            http1_reason(400),
            hdrs,
            @utf8.encode("bad request"),
          ) catch {
            _ => ()
          }
          break
        }
      }
    } else if content_length > 0L {
      if content_length > 2_147_483_647L {
        let hdrs : Array[(String, String)] = [
          ("Content-Type", "text/plain; charset=utf-8"),
          ("Connection", "close"),
        ]
        self.append_cors_headers(hdrs)
        write_http1_response(
          writer,
          413,
          http1_reason(413),
          hdrs,
          @utf8.encode("payload too large"),
        ) catch {
          _ => ()
        }
        break
      }
      let buf : Array[Byte] = []
      if !http1_reader.read_exact_into(content_length.to_int(), buf) {
        break
      }
      Bytes::from_array(buf)
    } else {
      b""
    }

    self.in_flight_calls = self.in_flight_calls + 1

    if http_method == "OPTIONS" && self.enable_cors {
      let hdrs : Array[(String, String)] = []
      self.append_cors_headers(hdrs)
      write_http1_response(writer, 204, "No Content", hdrs, b"") catch {
        _ => ()
      }
      self.in_flight_calls = self.in_flight_calls - 1
    } else if http_method == "GET" &&
      self.enable_health_service &&
      self.is_healthz_path(path_only) {
      let (status, body) = self.evaluate_healthz(query_str)
      let hdrs : Array[(String, String)] = [
        ("Content-Type", "text/plain; charset=utf-8"),
      ]
      self.append_cors_headers(hdrs)
      write_http1_response(
        writer,
        status,
        http1_reason(status),
        hdrs,
        @utf8.encode(body),
      ) catch {
        _ => ()
      }
      self.in_flight_calls = self.in_flight_calls - 1
    } else if http_method == "POST" &&
      content_type.has_prefix(skir_content_type) {
      self.handle_http1_framed_rpc(
        writer, path_only, req_headers, body_bytes, peer_cert,
      )
      self.in_flight_calls = self.in_flight_calls - 1
    } else {
      let body_text = if http_method == "GET" {
        percent_decode_query(query_str)
      } else {
        @utf8.decode(body_bytes[:]) catch {
          _ => ""
        }
      }
      let (status, ct, extra_hdrs, resp_body) = self.dispatch_simple_unary(
        body_text, req_headers, peer_cert,
      )
      let hdrs : Array[(String, String)] = [("Content-Type", ct)]
      self.append_cors_headers(hdrs)
      for pair in extra_hdrs.entries() {
        hdrs.push(pair)
      }
      write_http1_response(
        writer,
        status,
        http1_reason(status),
        hdrs,
        @utf8.encode(resp_body),
      ) catch {
        _ => ()
      }
      self.in_flight_calls = self.in_flight_calls - 1
    }

    match req_headers.get_first("connection") {
      Some(v) if v.to_lower() == "close" => break
      _ => ()
    }
  }
  close_fn()
}

///|
/// Handles framed `application/skir` requests over HTTP/1.1 using chunked
/// transfer encoding (used by browser `WebStreamingRpcClient`!).
async fn[Auth] RpcServer::handle_http1_framed_rpc(
  self : RpcServer[Auth],
  writer : &@io.Writer,
  path_only : String,
  req_headers : @client.Headers,
  body_bytes : Bytes,
  peer_cert : Bytes?,
) -> Unit {
  let entry = match self.resolve_framed_method(path_only) {
    Some(e) => e
    None => {
      let eos = encode_end_stream_frame({
        code: @client.RpcErrorCode::Unimplemented.wire_number(),
        message: "method not found: " + path_only,
        details: [],
        trailers: @client.Headers::empty(),
      })
      let hdrs : Array[(String, String)] = [("Content-Type", skir_content_type)]
      self.append_cors_headers(hdrs)
      write_http1_response(writer, 200, "OK", hdrs, eos) catch {
        _ => ()
      }
      return
    }
  }

  let req_encoding = match req_headers.get_first(header_skir_encoding) {
    Some(v) => v.trim().to_owned().to_lower()
    None => "identity"
  }
  let req_codec = match self.codec_map.get(req_encoding) {
    Some(c) => c
    None => {
      let eos = encode_end_stream_frame({
        code: @client.RpcErrorCode::Unimplemented.wire_number(),
        message: "unsupported skir-encoding: " + req_encoding,
        details: [],
        trailers: @client.Headers::empty(),
      })
      let hdrs : Array[(String, String)] = [("Content-Type", skir_content_type)]
      self.append_cors_headers(hdrs)
      write_http1_response(writer, 200, "OK", hdrs, eos) catch {
        _ => ()
      }
      return
    }
  }
  let resp_codec = negotiate_response_codec(
    self.response_compression,
    req_headers.get_first(header_skir_accept_encoding),
    self.codec_map,
  )

  let auth = (self.auth_extractor)(req_headers) catch {
    @client.RpcError(..) as rpc_err => {
      let eos = encode_end_stream_frame({
        code: rpc_err.code().wire_number(),
        message: rpc_err.message(),
        details: rpc_err.raw_details(),
        trailers: rpc_err.headers(),
      })
      let hdrs : Array[(String, String)] = [("Content-Type", skir_content_type)]
      self.append_cors_headers(hdrs)
      write_http1_response(writer, 200, "OK", hdrs, eos) catch {
        _ => ()
      }
      return
    }
    err => {
      let eos = encode_end_stream_frame({
        code: @client.RpcErrorCode::Unauthenticated.wire_number(),
        message: err.to_string(),
        details: [],
        trailers: @client.Headers::empty(),
      })
      let hdrs : Array[(String, String)] = [("Content-Type", skir_content_type)]
      self.append_cors_headers(hdrs)
      write_http1_response(writer, 200, "OK", hdrs, eos) catch {
        _ => ()
      }
      return
    }
  }

  let mut headers_sent = false
  let response_headers = @client.Headers::empty()
  let response_trailers = @client.Headers::empty()

  let flush_headers = async fn() {
    if headers_sent {
      return
    }
    headers_sent = true
    let sb = StringBuilder()
    sb.write_string("HTTP/1.1 200 OK\r\n")
    sb.write_string("Content-Type: " + skir_content_type + "\r\n")
    sb.write_string("Transfer-Encoding: chunked\r\n")
    if resp_codec.name != "identity" {
      sb.write_string(header_skir_encoding + ": " + resp_codec.name + "\r\n")
    }
    let cors : Array[(String, String)] = []
    self.append_cors_headers(cors)
    for pair in cors {
      let (k, v) = pair
      sb.write_string(k + ": " + v + "\r\n")
    }
    for pair in response_headers.entries() {
      let (k, v) = pair
      sb.write_string(k + ": " + v + "\r\n")
    }
    sb.write_string("\r\n")
    writer.write(@utf8.encode(sb.to_string())) catch {
      _ => ()
    }
  }

  let deadline_epoch_ms : Int64? = match
    req_headers.get_first(header_skir_timeout) {
    Some(raw) =>
      match parse_skir_timeout(raw) {
        Some(ms) => Some(@async.now() + ms)
        None => None
      }
    None => None
  }

  let ctx : ServerCallContext[Auth] = {
    auth,
    request_headers: req_headers,
    response_headers,
    response_trailers,
    deadline_epoch_ms,
    peer_certificate: peer_cert,
    cancelled: false,
    cancel_callbacks: [],
    flush_headers_fn: flush_headers,
  }

  let decoder = FrameDecoder::new(
    max_receive_message_bytes=self.max_receive_message_bytes,
  )
  let decoded_frames : Result[Array[DecodedFrame], Error] = Ok(
    {
      let fs = decoder.push(body_bytes)
      decoder.finish()
      fs
    },
  ) catch {
    e => Err(e)
  }

  let mut frame_idx = 0
  let req_reader : ServerStreamReader[Bytes] = {
    next_fn: () => {
      match decoded_frames {
        Err(e) => raise e
        Ok(fs) =>
          if frame_idx < fs.length() {
            let f = fs[frame_idx]
            frame_idx = frame_idx + 1
            if f.is_compressed() {
              Some(
                (req_codec.decompress)(
                  f.payload,
                  self.max_receive_message_bytes,
                ),
              )
            } else {
              Some(f.payload)
            }
          } else {
            None
          }
      }
    },
  }

  let write_chunk = async fn(data : Bytes) {
    let len_hex = int_to_hex(data.length())
    writer.write(@utf8.encode(len_hex + "\r\n")) catch {
      _ => ()
    }
    writer.write(data) catch {
      _ => ()
    }
    writer.write(b"\r\n") catch {
      _ => ()
    }
  }

  let write_response_bytes = async fn(payload : Bytes) {
    flush_headers()
    let framed = encode_message_frame(
      payload,
      resp_codec,
      self.min_compression_bytes,
      self.max_send_message_bytes,
    )
    write_chunk(framed)
  }

  let unrecognized = if self.keep_unrecognized_values {
    @client.UnrecognizedValues::Keep
  } else {
    @client.UnrecognizedValues::Drop
  }

  let outcome : Result[Unit, Error] = Ok(
    self.execute_interceptors(entry.meta, ctx, 0, () => {
      (entry.handle_framed)(
        req_reader,
        write_response_bytes,
        ctx,
        unrecognized,
        self.max_nesting_depth,
      )
    }),
  ) catch {
    e => Err(e)
  }

  flush_headers()
  match outcome {
    Ok(_) => {
      let eos = encode_end_stream_frame({
        code: 0,
        message: "",
        details: [],
        trailers: response_trailers,
      })
      write_chunk(eos)
    }
    Err(@client.RpcError(..) as rpc_err) => {
      let eos = encode_end_stream_frame({
        code: rpc_err.code().wire_number(),
        message: rpc_err.message(),
        details: rpc_err.raw_details(),
        trailers: response_trailers.overridden_with(rpc_err.headers()),
      })
      write_chunk(eos)
    }
    Err(err) => {
      let eos = encode_end_stream_frame({
        code: @client.RpcErrorCode::Internal.wire_number(),
        message: err.to_string(),
        details: [],
        trailers: response_trailers,
      })
      write_chunk(eos)
    }
  }
  writer.write(b"0\r\n\r\n") catch {
    _ => ()
  }
}

///|
/// Dispatches simple HTTP/1.1 unary requests (`""`/`"studio"`, `"list"`,
/// colon-separated, or JSON object).
async fn[Auth] RpcServer::dispatch_simple_unary(
  self : RpcServer[Auth],
  body : String,
  req_headers : @client.Headers,
  peer_cert : Bytes?,
) -> (Int32, String, @client.Headers, String) {
  match body {
    "" | "studio" => {
      if !self.expose_schema {
        return (
          404,
          "text/plain; charset=utf-8",
          @client.Headers::empty(),
          "not found",
        )
      }
      return (
        200,
        "text/html; charset=utf-8",
        @client.Headers::empty(),
        studio_html(self.studio_app_js_url),
      )
    }
    "list" => {
      if !self.expose_schema {
        return (
          404,
          "text/plain; charset=utf-8",
          @client.Headers::empty(),
          "not found",
        )
      }
      return (
        200,
        "application/json",
        @client.Headers::empty(),
        self.list_json(),
      )
    }
    _ => ()
  }

  let mut entry_opt : RegisteredMethod[Auth]? = None
  let mut req_json = "{}"
  let mut readable = false

  if body.has_prefix("{") ||
    body.has_prefix(" ") ||
    body.has_prefix("\n") ||
    body.has_prefix("\t") {
    if self.max_nesting_depth >= 0 {
      match check_json_nesting_depth(body, self.max_nesting_depth + 1) {
        Err(e) =>
          return (
            400,
            "text/plain; charset=utf-8",
            @client.Headers::empty(),
            "bad request: " + e,
          )
        Ok(_) => ()
      }
    }
    let root = @json.parse(body) catch {
      _ =>
        return (
          400,
          "text/plain; charset=utf-8",
          @client.Headers::empty(),
          "bad request: invalid JSON",
        )
    }
    let obj = match root {
      Json::Object(m) => m
      _ =>
        return (
          400,
          "text/plain; charset=utf-8",
          @client.Headers::empty(),
          "bad request: expected JSON object",
        )
    }
    entry_opt = match obj.get("method") {
      Some(Json::Number(n, ..)) => self.by_num.get(n.to_int())
      Some(Json::String(name)) =>
        match self.by_name.get(name) {
          Some(num) => self.by_num.get(num)
          None => None
        }
      _ =>
        return (
          400,
          "text/plain; charset=utf-8",
          @client.Headers::empty(),
          "bad request: invalid 'method' field",
        )
    }
    match obj.get("request") {
      Some(v) => req_json = v.stringify()
      None =>
        return (
          400,
          "text/plain; charset=utf-8",
          @client.Headers::empty(),
          "bad request: missing 'request' field",
        )
    }
    readable = true
  } else {
    let chunks = body.split(":").collect()
    if chunks.length() < 4 {
      return (
        400,
        "text/plain; charset=utf-8",
        @client.Headers::empty(),
        "bad request: invalid request format",
      )
    }
    let name_str = chunks[0].to_owned()
    let number_str = chunks[1].to_owned()
    let format = chunks[2].to_owned()
    let sb = StringBuilder()
    for i in 3..<chunks.length() {
      if i > 3 {
        sb.write_char(':')
      }
      sb.write_string(chunks[i].to_owned())
    }
    req_json = if sb.is_empty() { "{}" } else { sb.to_string() }
    readable = format == "readable"
    entry_opt = if number_str == "" {
      match self.by_name.get(name_str) {
        Some(num) => self.by_num.get(num)
        None => None
      }
    } else {
      let num = @string.parse_int(number_str) catch {
        _ =>
          return (
            400,
            "text/plain; charset=utf-8",
            @client.Headers::empty(),
            "bad request: can't parse method number",
          )
      }
      self.by_num.get(num)
    }
  }

  let entry = match entry_opt {
    Some(e) => e
    None =>
      return (
        400,
        "text/plain; charset=utf-8",
        @client.Headers::empty(),
        "bad request: method not found",
      )
  }

  let unary_fn = match entry.handle_simple_unary {
    Some(f) => f
    None =>
      return (
        400,
        "text/plain; charset=utf-8",
        @client.Headers::empty(),
        "bad request: streaming method requires application/skir",
      )
  }

  let auth = (self.auth_extractor)(req_headers) catch {
    @client.RpcError(..) as rpc_err => return format_simple_rpc_error(rpc_err)
    err =>
      return format_simple_rpc_error(
        @client.RpcError::new(
          @client.RpcErrorCode::Unauthenticated,
          err.to_string(),
        ),
      )
  }

  let response_headers = @client.Headers::empty()
  let ctx : ServerCallContext[Auth] = {
    auth,
    request_headers: req_headers,
    response_headers,
    response_trailers: @client.Headers::empty(),
    deadline_epoch_ms: None,
    peer_certificate: peer_cert,
    cancelled: false,
    cancel_callbacks: [],
    flush_headers_fn: () => (),
  }
  let unrecognized = if self.keep_unrecognized_values {
    @client.UnrecognizedValues::Keep
  } else {
    @client.UnrecognizedValues::Drop
  }

  let mut resp_json = ""
  let outcome : Result[Unit, Error] = Ok(
    self.execute_interceptors(entry.meta, ctx, 0, () => {
      resp_json = unary_fn(
        req_json,
        unrecognized,
        self.max_nesting_depth,
        readable,
        ctx,
      )
    }),
  ) catch {
    e => Err(e)
  }

  match outcome {
    Ok(_) => (200, "application/json", response_headers, resp_json)
    Err(@client.RpcError(..) as rpc_err) => {
      self.log_server_error(entry.meta, rpc_err, Some(auth), req_headers)
      format_simple_rpc_error(rpc_err)
    }
    Err(err) => {
      let info : ServerErrorInfo[Auth] = {
        method_meta: entry.meta,
        error_message: err.to_string(),
        code: @client.RpcErrorCode::Internal,
        auth: Some(auth),
        request_headers: req_headers,
      }
      (self.error_logger)(info)
      let msg = if (self.can_send_unknown_error_message)(info) {
        "server error: " + err.to_string()
      } else {
        "server error"
      }
      (500, "text/plain; charset=utf-8", @client.Headers::empty(), msg)
    }
  }
}

///|
fn format_simple_rpc_error(
  rpc_err : @client.RpcError,
) -> (Int32, String, @client.Headers, String) {
  let code = rpc_err.code()
  let http_status = code.to_http_status()
  let hdrs = rpc_err.headers().copy()
  hdrs.set(header_skir_status, code.wire_number().to_string())
  if rpc_err.message() != "" {
    hdrs.set(
      header_skir_message,
      @client.percent_encode_rpc_message(rpc_err.message()),
    )
  }
  let details = rpc_err.raw_details()
  if !details.is_empty() {
    hdrs.set(
      header_skir_error_details_bin,
      @client.encode_error_details_base64(details),
    )
  }
  (http_status, "text/plain; charset=utf-8", hdrs, rpc_err.message())
}

///|
fn[Auth] RpcServer::list_json(self : RpcServer[Auth]) -> String {
  let methods : Array[Json] = []
  for _, entry in self.by_num {
    // Exclude built-in health methods (-1, -2)
    if entry.meta.number == -1 || entry.meta.number == -2 {
      continue
    }
    let fields : Array[(String, Json)] = [
      ("method", ToJson::to_json(entry.meta.name)),
      ("number", ToJson::to_json(entry.meta.number)),
      ("request", entry.request_type_descriptor_json),
      ("response", entry.response_type_descriptor_json),
      ("requestStream", ToJson::to_json(entry.meta.request_stream)),
      ("responseStream", ToJson::to_json(entry.meta.response_stream)),
    ]
    if entry.meta.doc != "" {
      fields.push(("doc", ToJson::to_json(entry.meta.doc)))
    }
    methods.push(Json::object(Map(fields)))
  }
  Json::object(Map([("methods", ToJson::to_json(methods))])).stringify(indent=2)
}

///|
fn[Auth] RpcServer::resolve_framed_method(
  self : RpcServer[Auth],
  path_only : String,
) -> RegisteredMethod[Auth]? {
  let rel = if self.base_path == "/" {
    if path_only.has_prefix("/") {
      path_only[1:].to_owned()
    } else {
      path_only
    }
  } else if path_only.has_prefix(self.base_path + "/") {
    path_only[self.base_path.length() + 1:].to_owned()
  } else {
    return None
  }
  match rel.rev_find(":") {
    Some(colon) => {
      let num_str = rel[colon + 1:].to_owned()
      let num = @string.parse_int(num_str) catch { _ => return None }
      self.by_num.get(num)
    }
    None =>
      match self.by_name.get(percent_decode_query(rel)) {
        Some(num) => self.by_num.get(num)
        None => None
      }
  }
}

///|
fn[Auth] RpcServer::is_healthz_path(
  self : RpcServer[Auth],
  path_only : String,
) -> Bool {
  if self.base_path == "/" {
    path_only == "/healthz"
  } else {
    path_only == self.base_path + "/healthz"
  }
}

///|
fn[Auth] RpcServer::evaluate_healthz(
  self : RpcServer[Auth],
  query_str : String,
) -> (Int32, String) {
  let mut service_name = ""
  if query_str != "" {
    for part in query_str.split("&") {
      let s = part.to_owned()
      if s.has_prefix("service=") {
        service_name = percent_decode_query(s[8:].to_owned())
      }
    }
  }
  match self.health_statuses.get(service_name) {
    Some(ServingStatus::Serving) => (200, "SERVING")
    Some(status) => (503, status.to_string())
    None => (404, "SERVICE_UNKNOWN")
  }
}

///|
fn[Auth] RpcServer::cors_headers_list(
  self : RpcServer[Auth],
) -> Array[(String, String)] {
  if !self.enable_cors {
    return []
  }
  [
    ("access-control-allow-origin", "*"),
    ("access-control-allow-methods", "POST, GET, OPTIONS"),
    (
      "access-control-allow-headers", "content-type, skir-encoding, skir-accept-encoding, skir-timeout, authorization, *",
    ),
    (
      "access-control-expose-headers", "content-type, skir-encoding, skir-accept-encoding, skir-status, skir-message, skir-error-details-bin, *",
    ),
  ]
}

///|
fn[Auth] RpcServer::append_cors_headers(
  self : RpcServer[Auth],
  hdrs : Array[(String, String)],
) -> Unit {
  for pair in self.cors_headers_list() {
    hdrs.push(pair)
  }
}

///|
fn normalize_base_path(p : String) -> String {
  let trimmed = p.trim().to_owned()
  if trimmed == "" || trimmed == "/" {
    return "/"
  }
  let mut s = if trimmed.has_prefix("/") { trimmed } else { "/" + trimmed }
  while s.length() > 1 && s.has_suffix("/") {
    s = s[:s.length() - 1].to_owned()
  }
  s
}

///|
fn split_path_and_query(raw_path : String) -> (String, String) {
  match raw_path.find("?") {
    Some(i) => (raw_path[:i].to_owned(), raw_path[i + 1:].to_owned())
    None => (raw_path, "")
  }
}

///|
fn percent_decode_query(s : String) -> String {
  @client.percent_decode_rpc_message(s)
}

///|
async fn read_all_h2_stream_data_bounded(
  stream : H2Stream,
  max_bytes : Int32,
) -> Bytes? {
  let out : Array[Byte] = []
  while true {
    let ev = stream.events.get() catch { _ => break }
    match ev {
      Data(chunk, end_stream) => {
        if max_bytes >= 0 && out.length() + chunk.length() > max_bytes {
          return None
        }
        for i in 0..<chunk.length() {
          out.push(chunk[i])
        }
        if end_stream {
          break
        }
      }
      Headers(_, end_stream) => if end_stream { break }
      Reset(_) | Eof => break
    }
  }
  Some(Bytes::from_array(out))
}

///|
priv struct Http1Reader {
  inner : &@io.Reader
  mut buf : Bytes
  mut pos : Int32
}

///|
fn Http1Reader::new(inner : &@io.Reader) -> Http1Reader {
  { inner, buf: b"", pos: 0, }
}

///|
async fn Http1Reader::wait_for_data(self : Http1Reader) -> Bool {
  if self.pos < self.buf.length() {
    return true
  }
  match (self.inner.read_some(max_len=4096) catch { _ => None }) {
    Some(chunk) =>
      if chunk.length() > 0 {
        self.buf = chunk
        self.pos = 0
        true
      } else {
        false
      }
    None => false
  }
}

///|
priv enum ReadLineResult {
  Line(String, Int32)
  TooLarge
  Eof
}

///|
async fn Http1Reader::read_line_bounded(
  self : Http1Reader,
  max_len : Int32,
) -> ReadLineResult {
  let out : Array[Byte] = []
  while true {
    while self.pos < self.buf.length() {
      let b = self.buf[self.pos]
      self.pos = self.pos + 1
      out.push(b)
      let n = out.length()
      if n >= 2 && out[n - 2] == b'\r' && out[n - 1] == b'\n' {
        let line_bytes = FixedArray::make(n - 2, b'\x00')
        for i in 0..<(n - 2) {
          line_bytes[i] = out[i]
        }
        let s = @utf8.decode(Bytes::from_array(line_bytes)[:]) catch {
          _ => return ReadLineResult::Eof
        }
        return ReadLineResult::Line(s, n)
      }
      if n > max_len {
        return ReadLineResult::TooLarge
      }
    }
    match (self.inner.read_some(max_len=4096) catch { _ => None }) {
      Some(chunk) =>
        if chunk.length() > 0 {
          self.buf = chunk
          self.pos = 0
        } else {
          return ReadLineResult::Eof
        }
      None => return ReadLineResult::Eof
    }
  }
  ReadLineResult::Eof
}

///|
async fn Http1Reader::read_exact_into(
  self : Http1Reader,
  len : Int32,
  out : Array[Byte],
) -> Bool {
  let mut rem = len
  while rem > 0 {
    let avail = self.buf.length() - self.pos
    if avail > 0 {
      let take = if avail < rem { avail } else { rem }
      for i in 0..<take {
        out.push(self.buf[self.pos + i])
      }
      self.pos = self.pos + take
      rem = rem - take
    } else {
      let to_read = if rem < 65_536 { rem } else { 65_536 }
      match (self.inner.read_some(max_len=to_read) catch { _ => None }) {
        Some(chunk) =>
          if chunk.length() > 0 {
            self.buf = chunk
            self.pos = 0
          } else {
            return false
          }
        None => return false
      }
    }
  }
  true
}

///|
priv enum Http1HeadResult {
  Ok(String, String, @client.Headers, Int64, Bool)
  TooLarge
  BadRequest
  Timeout
  Eof
}

///|
async fn read_http1_request_head(
  reader : Http1Reader,
  max_header_bytes : Int32,
) -> Http1HeadResult {
  let mut remaining = max_header_bytes
  let req_line = match reader.read_line_bounded(remaining) {
    ReadLineResult::Line(line, n) => {
      remaining = remaining - n
      line
    }
    ReadLineResult::TooLarge => return Http1HeadResult::TooLarge
    ReadLineResult::Eof => return Http1HeadResult::Eof
  }
  let parts = req_line.split(" ").collect()
  if parts.length() < 2 {
    return Http1HeadResult::BadRequest
  }
  let http_method = parts[0].to_owned().to_upper()
  let raw_path = parts[1].to_owned()

  let req_headers = @client.Headers::empty()
  let mut content_length : Int64 = 0L
  let mut has_content_length = false
  let mut is_chunked = false
  while true {
    if remaining <= 0 {
      return Http1HeadResult::TooLarge
    }
    let line = match reader.read_line_bounded(remaining) {
      ReadLineResult::Line(l, n) => {
        remaining = remaining - n
        l
      }
      ReadLineResult::TooLarge => return Http1HeadResult::TooLarge
      ReadLineResult::Eof => return Http1HeadResult::Eof
    }
    if line == "" {
      break
    }
    match line.find(":") {
      Some(colon) => {
        let k = line[:colon].to_owned().trim().to_owned().to_lower()
        let v = line[colon + 1:].to_owned().trim().to_owned()
        req_headers.append(k, v)
        if k == "content-length" {
          match parse_content_length_i64(v) {
            Some(cl) => {
              if has_content_length && cl != content_length {
                return Http1HeadResult::BadRequest
              }
              content_length = cl
              has_content_length = true
            }
            None => return Http1HeadResult::BadRequest
          }
        } else if k == "transfer-encoding" && v.to_lower().contains("chunked") {
          is_chunked = true
        }
      }
      None => return Http1HeadResult::BadRequest
    }
  }
  Http1HeadResult::Ok(
    http_method, raw_path, req_headers, content_length, is_chunked,
  )
}

///|
priv enum ChunkedReadResult {
  Ok(Bytes)
  PayloadTooLarge
  BadRequest
}

///|
async fn read_http1_chunked_body_bounded(
  reader : Http1Reader,
  max_bytes : Int32,
) -> ChunkedReadResult {
  let out : Array[Byte] = []
  while true {
    let size_line = match reader.read_line_bounded(1024) {
      ReadLineResult::Line(l, _) => l
      ReadLineResult::TooLarge | ReadLineResult::Eof =>
        return ChunkedReadResult::BadRequest
    }
    let chunk_size = match parse_hex_chunk_size(size_line) {
      Some(v) => v
      None => return ChunkedReadResult::BadRequest
    }
    if chunk_size == 0L {
      // Consume optional trailer headers and final CRLF
      while true {
        match reader.read_line_bounded(4096) {
          ReadLineResult::Line(l, _) => if l == "" { break }
          ReadLineResult::TooLarge | ReadLineResult::Eof => break
        }
      }
      break
    }
    if max_bytes >= 0 &&
      (
        chunk_size > max_bytes.to_int64() ||
        out.length().to_int64() + chunk_size > max_bytes.to_int64()
      ) {
      return ChunkedReadResult::PayloadTooLarge
    }
    if chunk_size > 2_147_483_647L {
      return ChunkedReadResult::PayloadTooLarge
    }
    if !reader.read_exact_into(chunk_size.to_int(), out) {
      return ChunkedReadResult::BadRequest
    }
    match reader.read_line_bounded(16) {
      ReadLineResult::Line(l, _) =>
        if l != "" {
          return ChunkedReadResult::BadRequest
        }
      ReadLineResult::TooLarge | ReadLineResult::Eof =>
        return ChunkedReadResult::BadRequest
    }
  }
  ChunkedReadResult::Ok(Bytes::from_array(out))
}

///|
fn parse_content_length_i64(s : String) -> Int64? {
  let t = s.trim().to_owned()
  if t.is_empty() {
    return None
  }
  let mut val : Int64 = 0L
  for i in 0..<t.length() {
    let c = t[i]
    if c < '0' || c > '9' {
      return None
    }
    let d = (c.to_int() - '0'.to_int()).to_int64()
    if val > (9_223_372_036_854_775_807L - d) / 10L {
      val = 9_223_372_036_854_775_807L
    } else {
      val = val * 10L + d
    }
  }
  Some(val)
}

///|
fn parse_hex_chunk_size(s : String) -> Int64? {
  let core = match s.find(";") {
    Some(idx) => s[:idx].to_owned().trim().to_owned()
    None => s.trim().to_owned()
  }
  if core.is_empty() {
    return None
  }
  let mut val : Int64 = 0L
  for i in 0..<core.length() {
    let c = core[i]
    let d : Int64 = if c >= '0' && c <= '9' {
      (c.to_int() - '0'.to_int()).to_int64()
    } else if c >= 'a' && c <= 'f' {
      (10 + c.to_int() - 'a'.to_int()).to_int64()
    } else if c >= 'A' && c <= 'F' {
      (10 + c.to_int() - 'A'.to_int()).to_int64()
    } else {
      return None
    }
    if val > (9_223_372_036_854_775_807L - d) / 16L {
      val = 9_223_372_036_854_775_807L
    } else {
      val = val * 16L + d
    }
  }
  Some(val)
}

///|
async fn write_http1_response(
  writer : &@io.Writer,
  status : Int32,
  reason : String,
  headers : Array[(String, String)],
  body : Bytes,
) -> Unit {
  let sb = StringBuilder()
  sb.write_string("HTTP/1.1 " + status.to_string() + " " + reason + "\r\n")
  sb.write_string("Content-Length: " + body.length().to_string() + "\r\n")
  for pair in headers {
    let (k, v) = pair
    sb.write_string(k + ": " + v + "\r\n")
  }
  sb.write_string("\r\n")
  writer.write(@utf8.encode(sb.to_string()))
  if body.length() > 0 {
    writer.write(body)
  }
}

///|
fn http1_reason(status : Int32) -> String {
  match status {
    200 => "OK"
    204 => "No Content"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    408 => "Request Timeout"
    409 => "Conflict"
    413 => "Payload Too Large"
    429 => "Too Many Requests"
    431 => "Request Header Fields Too Large"
    499 => "Client Closed Request"
    500 => "Internal Server Error"
    501 => "Not Implemented"
    503 => "Service Unavailable"
    504 => "Gateway Timeout"
    _ => "Error"
  }
}

///|
fn studio_html(js_url : String) -> String {
  let safe = js_url
    .replace_all(old="&", new="&amp;")
    .replace_all(old="\"", new="&#34;")
    .replace_all(old="<", new="&lt;")
    .replace_all(old=">", new="&gt;")
  "<!DOCTYPE html><html><head><meta charset=\"utf-8\" />" +
  "<title>RPC Studio</title>" +
  "<script src=\"" +
  safe +
  "\"></script></head><body style=\"margin: 0; padding: 0;\">" +
  "<skir-studio-app></skir-studio-app></body></html>"
}

///|
fn int_to_hex(n : Int32) -> String {
  if n == 0 {
    return "0"
  }
  let digits = "0123456789abcdef"
  let chars : Array[Char] = []
  let mut v = n
  while v > 0 {
    let d = v & 0xF
    chars.push(Int32::unsafe_to_char(digits[d].to_int()))
    v = v >> 4
  }
  let sb = StringBuilder()
  let mut i = chars.length() - 1
  while i >= 0 {
    sb.write_char(chars[i])
    i = i - 1
  }
  sb.to_string()
}

///|
fn check_json_nesting_depth(
  json_code : String,
  max_nesting_depth : Int32,
) -> Result[Unit, String] {
  if max_nesting_depth < 0 {
    return Err("max_nesting_depth must be non-negative")
  }
  let mut depth = 0
  let mut in_string = false
  let mut escaped = false
  for c in json_code {
    if in_string {
      if escaped {
        escaped = false
      } else if c == '\\' {
        escaped = true
      } else if c == '"' {
        in_string = false
      }
    } else if c == '"' {
      in_string = true
    } else if c == '[' || c == '{' {
      depth += 1
      if depth > max_nesting_depth {
        return Err(
          "Maximum JSON nesting depth " +
          max_nesting_depth.to_string() +
          " exceeded",
        )
      }
    } else if c == ']' || c == '}' {
      depth -= 1
      if depth < 0 {
        return Err("Unmatched JSON closing delimiter")
      }
    }
  }
  if in_string || depth != 0 {
    return Err("Unterminated JSON string or container")
  }
  Ok(())
}
