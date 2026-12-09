///|
/// Client-side load balancing policy for multi-endpoint and `dns:///` targets.
#derive(Eq, Hash, Debug)
pub(all) enum LoadBalancingPolicy {
  RoundRobin
  PickFirst
}

///|
/// TLS configuration for `StreamingRpcClient`.
pub(all) struct TlsClientOptions {
  trust : @tls.TrustedRoot
  sni : Bool
  host : String?
}

///|
/// Constructs `TlsClientOptions` (defaults to system root certificates with SNI).
pub fn TlsClientOptions::new(
  trust~ : @tls.TrustedRoot = @tls.TrustedRoot::SystemRoot,
  sni~ : Bool = true,
  host? : String,
) -> TlsClientOptions {
  { trust, sni, host, }
}

///|
/// Opt-in retry policy for unary `StreamingRpcClient::invoke_remote` calls.
pub(all) struct RetryPolicy {
  /// Total attempts including the initial try (default `3`).
  max_attempts : Int32
  /// Initial retry delay in milliseconds (default `100`).
  initial_backoff_ms : Int32
  /// Maximum retry delay in milliseconds (default `5000`).
  max_backoff_ms : Int32
  /// Exponential backoff multiplier (default `2.0`).
  backoff_multiplier : Double
  /// Fractional jitter (+/- `jitter`, default `0.2`).
  jitter : Double
  /// Canonical error codes eligible for retry (default `[Unavailable]`).
  retryable_status_codes : Array[@client.RpcErrorCode]
}

///|
/// Creates a `RetryPolicy` with canonical SkirRPC defaults.
pub fn RetryPolicy::new(
  max_attempts~ : Int32 = 3,
  initial_backoff_ms~ : Int32 = 100,
  max_backoff_ms~ : Int32 = 5000,
  backoff_multiplier~ : Double = 2.0,
  jitter~ : Double = 0.2,
  retryable_status_codes~ : Array[@client.RpcErrorCode] = [
    @client.RpcErrorCode::Unavailable,
  ],
) -> RetryPolicy {
  {
    max_attempts,
    initial_backoff_ms,
    max_backoff_ms,
    backoff_multiplier,
    jitter,
    retryable_status_codes,
  }
}

///|
/// Type-erased parent call handle for cascading deadlines and cancellation from
/// an inbound `ServerCallContext` to an outgoing `StreamingRpcClient` call.
pub struct ParentContext {
  priv deadline_epoch_ms : Int64?
  priv is_cancelled_fn : () -> Bool
  priv on_cancel_fn : (() -> Unit) -> Unit
}

///|
/// Creates a `ParentContext` linked to an active `ServerCallContext[Auth]`.
pub fn[Auth] ParentContext::from_server_context(
  ctx : ServerCallContext[Auth],
) -> ParentContext {
  {
    deadline_epoch_ms: ctx.deadline_epoch_ms,
    is_cancelled_fn: () => ctx.is_cancelled(),
    on_cancel_fn: cb => ctx.on_cancel(cb),
  }
}

///|
/// Per-call options passed to `StreamingRpcClient` invocation methods.
pub(all) struct CallOptions {
  headers : @client.Headers
  timeout_ms : Int32?
  deadline_ms : Int64?
  request_compression : String?
  wait_for_ready : Bool?
  retry_policy : RetryPolicy?
  parent_context : ParentContext?
  on_headers : ((@client.Headers) -> Unit)?
  on_trailers : ((@client.Headers) -> Unit)?
}

///|
/// Creates `CallOptions` with sensible defaults.
pub fn CallOptions::new(
  headers~ : @client.Headers = @client.Headers::empty(),
  timeout_ms? : Int32,
  deadline_ms? : Int64,
  request_compression? : String,
  wait_for_ready? : Bool,
  retry_policy? : RetryPolicy,
  parent_context? : ParentContext,
  on_headers? : (@client.Headers) -> Unit,
  on_trailers? : (@client.Headers) -> Unit,
) -> CallOptions {
  {
    headers,
    timeout_ms,
    deadline_ms,
    request_compression,
    wait_for_ready,
    retry_policy,
    parent_context,
    on_headers,
    on_trailers,
  }
}

///|
/// Call metadata & headers passed to a `ClientInterceptor`.
pub struct ClientInterceptCall {
  method_meta : @client.MethodMetadata
  headers : @client.Headers
}

///|
/// Returns a copy of this call with header `name` set to `value`.
pub fn ClientInterceptCall::with_header(
  self : ClientInterceptCall,
  name : String,
  value : String,
) -> ClientInterceptCall {
  let next = self.headers.copy()
  next.set(name, value)
  { method_meta: self.method_meta, headers: next, }
}

///|
/// Returns a copy of this call with `extra` overriding existing headers.
pub fn ClientInterceptCall::with_headers(
  self : ClientInterceptCall,
  extra : @client.Headers,
) -> ClientInterceptCall {
  {
    method_meta: self.method_meta,
    headers: self.headers.overridden_with(extra),
  }
}

///|
/// Client-side interceptor invoked before every RPC call.
///
/// Interceptors can inspect or mutate `call.headers`, record telemetry, or
/// raise `@client.RpcError` to abort the call.
pub(all) struct ClientInterceptor {
  intercept : async (ClientInterceptCall, async (ClientInterceptCall) -> Unit) -> Unit
}

///|
/// Active response-streaming call handle returned by
/// `StreamingRpcClient::invoke_response_stream`.
pub struct ServerStreamingCall[Resp] {
  priv next_fn : async () -> Resp? raise @client.RpcError
  priv cancel_fn : async () -> Unit
  priv headers_fn : () -> @client.Headers
  priv trailers_fn : () -> @client.Headers
}

///|
/// Reads the next response message, or `None` when the server finishes cleanly.
pub async fn[Resp] ServerStreamingCall::next(
  self : ServerStreamingCall[Resp],
) -> Resp? raise @client.RpcError {
  (self.next_fn)()
}

///|
/// Collects all remaining response messages into an `Array[Resp]`.
pub async fn[Resp] ServerStreamingCall::collect(
  self : ServerStreamingCall[Resp],
) -> Array[Resp] raise @client.RpcError {
  let out : Array[Resp] = []
  while true {
    match self.next() {
      Some(v) => out.push(v)
      None => break
    }
  }
  out
}

///|
/// Cancels the stream immediately by sending HTTP/2 `RST_STREAM(CANCEL)`.
pub async fn[Resp] ServerStreamingCall::cancel(
  self : ServerStreamingCall[Resp],
) -> Unit {
  (self.cancel_fn)()
}

///|
/// Returns the initial response headers received from the server.
pub fn[Resp] ServerStreamingCall::headers(
  self : ServerStreamingCall[Resp],
) -> @client.Headers {
  (self.headers_fn)()
}

///|
/// Returns the trailing headers received in the `0x02` End-Of-Stream frame.
pub fn[Resp] ServerStreamingCall::trailers(
  self : ServerStreamingCall[Resp],
) -> @client.Headers {
  (self.trailers_fn)()
}

///|
/// Push-based client-streaming call handle returned by
/// `StreamingRpcClient::open_client_stream`.
pub struct ClientWritableCall[Req, Resp] {
  priv write_fn : async (Req) -> Unit raise @client.RpcError
  priv end_fn : async () -> Unit raise @client.RpcError
  priv response_fn : async () -> Resp raise @client.RpcError
  priv cancel_fn : async () -> Unit
  priv headers_fn : () -> @client.Headers
  priv trailers_fn : () -> @client.Headers
}

///|
/// Sends a single request message on the client stream.
pub async fn[Req, Resp] ClientWritableCall::write(
  self : ClientWritableCall[Req, Resp],
  msg : Req,
) -> Unit raise @client.RpcError {
  (self.write_fn)(msg)
}

///|
/// Half-closes the client send stream so the server can finalize its response.
pub async fn[Req, Resp] ClientWritableCall::end(
  self : ClientWritableCall[Req, Resp],
) -> Unit raise @client.RpcError {
  (self.end_fn)()
}

///|
/// Awaits the single response message from the server.
pub async fn[Req, Resp] ClientWritableCall::response(
  self : ClientWritableCall[Req, Resp],
) -> Resp raise @client.RpcError {
  (self.response_fn)()
}

///|
/// Cancels the call immediately via HTTP/2 `RST_STREAM(CANCEL)`.
pub async fn[Req, Resp] ClientWritableCall::cancel(
  self : ClientWritableCall[Req, Resp],
) -> Unit {
  (self.cancel_fn)()
}

///|
/// Returns the initial response headers received from the server.
pub fn[Req, Resp] ClientWritableCall::headers(
  self : ClientWritableCall[Req, Resp],
) -> @client.Headers {
  (self.headers_fn)()
}

///|
/// Returns the trailing headers received in the `0x02` End-Of-Stream frame.
pub fn[Req, Resp] ClientWritableCall::trailers(
  self : ClientWritableCall[Req, Resp],
) -> @client.Headers {
  (self.trailers_fn)()
}

///|
/// Full-duplex bidirectional streaming call handle returned by
/// `StreamingRpcClient::open_bidi_stream`.
pub struct BidiDuplexCall[Req, Resp] {
  priv write_fn : async (Req) -> Unit raise @client.RpcError
  priv end_fn : async () -> Unit raise @client.RpcError
  priv next_fn : async () -> Resp? raise @client.RpcError
  priv cancel_fn : async () -> Unit
  priv headers_fn : () -> @client.Headers
  priv trailers_fn : () -> @client.Headers
}

///|
/// Sends a request message on the bidirectional stream.
pub async fn[Req, Resp] BidiDuplexCall::write(
  self : BidiDuplexCall[Req, Resp],
  msg : Req,
) -> Unit raise @client.RpcError {
  (self.write_fn)(msg)
}

///|
/// Half-closes the client send direction while continuing to read responses.
pub async fn[Req, Resp] BidiDuplexCall::end(
  self : BidiDuplexCall[Req, Resp],
) -> Unit raise @client.RpcError {
  (self.end_fn)()
}

///|
/// Reads the next response message, or `None` when the server closes cleanly.
pub async fn[Req, Resp] BidiDuplexCall::next(
  self : BidiDuplexCall[Req, Resp],
) -> Resp? raise @client.RpcError {
  (self.next_fn)()
}

///|
/// Collects all remaining response messages into an `Array[Resp]`.
pub async fn[Req, Resp] BidiDuplexCall::collect(
  self : BidiDuplexCall[Req, Resp],
) -> Array[Resp] raise @client.RpcError {
  let out : Array[Resp] = []
  while true {
    match self.next() {
      Some(v) => out.push(v)
      None => break
    }
  }
  out
}

///|
/// Cancels both directions via HTTP/2 `RST_STREAM(CANCEL)`.
pub async fn[Req, Resp] BidiDuplexCall::cancel(
  self : BidiDuplexCall[Req, Resp],
) -> Unit {
  (self.cancel_fn)()
}

///|
/// Returns the initial response headers received from the server.
pub fn[Req, Resp] BidiDuplexCall::headers(
  self : BidiDuplexCall[Req, Resp],
) -> @client.Headers {
  (self.headers_fn)()
}

///|
/// Returns the trailing headers received in the `0x02` End-Of-Stream frame.
pub fn[Req, Resp] BidiDuplexCall::trailers(
  self : BidiDuplexCall[Req, Resp],
) -> @client.Headers {
  (self.trailers_fn)()
}

///|
priv struct ParsedEndpoint {
  scheme : String
  host : String
  port : Int32
  authority : String
  base_path : String
  key : String
}

///|
priv struct DnsTargetConfig {
  scheme : String
  hostname : String
  port : Int32
  base_path : String
}

///|
/// Multiplexed HTTP/2 SkirRPC client supporting all 4 RPC modes (unary,
/// response-streaming, request-streaming, bidirectional streaming), connection
/// pooling, `dns:///` load balancing, `wait_for_ready`, `PING` keepalives,
/// opt-in unary retries, message compression, TLS, and interceptors.
pub struct StreamingRpcClient {
  priv dns_target : DnsTargetConfig?
  priv mut endpoints : Array[ParsedEndpoint]
  priv lb_policy : LoadBalancingPolicy
  priv mut rr_index : Int32
  priv sessions_by_endpoint : Map[String, Array[H2Connection]]
  priv max_sessions_per_endpoint : Int32
  priv default_headers : @client.Headers
  priv request_compression : String
  priv min_compression_bytes : Int32
  priv max_receive_message_bytes : Int32
  priv max_send_message_bytes : Int32
  priv keep_unrecognized_values : Bool
  priv default_timeout_ms : Int32?
  priv wait_for_ready : Bool
  priv retry_policy : RetryPolicy?
  priv keepalive_interval_ms : Int32?
  priv keepalive_timeout_ms : Int32
  priv dns_refresh_interval_ms : Int32
  priv dns_resolver : (async (String) -> Array[String])?
  priv codec_map : Map[String, CompressionCodec]
  priv interceptors : Array[ClientInterceptor]
  priv tls : TlsClientOptions?
  priv pool_mutex : @async.Mutex
  priv mut bg_started : Bool
  priv mut closed : Bool
}

///|
/// Creates a new `StreamingRpcClient` targeting a single URL (`http://...`,
/// `https://...`, `dns:///host:port/path`, or `dns+https:///host:port/path`).
///
/// Parameters:
/// - `default_headers`: Default headers sent on every request.
/// - `request_compression`: Outbound request compression codec (default `"identity"`).
/// - `min_compression_bytes`: Minimum uncompressed size before compressing (default `256`).
/// - `keep_unrecognized_values`: Whether to keep unrecognized values when
///   deserializing responses. Defaults to `true`.
/// - `wait_for_ready`: Retry connection establishment until ready/deadline (default `false`).
/// - `keepalive_timeout_ms`: Timeout for `PING` keepalive replies (default `5000`).
pub fn StreamingRpcClient::new(
  target : String,
  default_headers~ : @client.Headers = @client.Headers::empty(),
  load_balancing_policy~ : LoadBalancingPolicy = LoadBalancingPolicy::RoundRobin,
  max_sessions_per_endpoint~ : Int32 = 4,
  request_compression~ : String = "identity",
  min_compression_bytes~ : Int32 = default_min_compression_bytes,
  max_receive_message_bytes~ : Int32 = default_max_message_bytes,
  max_send_message_bytes~ : Int32 = default_max_message_bytes,
  keep_unrecognized_values~ : Bool = true,
  default_timeout_ms? : Int32,
  wait_for_ready~ : Bool = false,
  retry_policy? : RetryPolicy,
  keepalive_interval_ms? : Int32,
  keepalive_timeout_ms~ : Int32 = default_keepalive_timeout_ms,
  dns_refresh_interval_ms~ : Int32 = 30000,
  dns_resolver? : async (String) -> Array[String],
  codecs~ : Array[CompressionCodec] = [],
  interceptors~ : Array[ClientInterceptor] = [],
  tls? : TlsClientOptions,
) -> StreamingRpcClient raise @client.RpcError {
  StreamingRpcClient::from_targets(
    [target],
    default_headers~,
    load_balancing_policy~,
    max_sessions_per_endpoint~,
    request_compression~,
    min_compression_bytes~,
    max_receive_message_bytes~,
    max_send_message_bytes~,
    keep_unrecognized_values~,
    default_timeout_ms?,
    wait_for_ready~,
    retry_policy?,
    keepalive_interval_ms?,
    keepalive_timeout_ms~,
    dns_refresh_interval_ms~,
    dns_resolver?,
    codecs~,
    interceptors~,
    tls?,
  )
}

///|
/// Creates a new `StreamingRpcClient` targeting one or more static endpoint
/// URLs (or a single `dns:///` / `dns+https:///` target).
pub fn StreamingRpcClient::from_targets(
  targets : Array[String],
  default_headers~ : @client.Headers = @client.Headers::empty(),
  load_balancing_policy~ : LoadBalancingPolicy = LoadBalancingPolicy::RoundRobin,
  max_sessions_per_endpoint~ : Int32 = 4,
  request_compression~ : String = "identity",
  min_compression_bytes~ : Int32 = default_min_compression_bytes,
  max_receive_message_bytes~ : Int32 = default_max_message_bytes,
  max_send_message_bytes~ : Int32 = default_max_message_bytes,
  keep_unrecognized_values~ : Bool = true,
  default_timeout_ms? : Int32,
  wait_for_ready~ : Bool = false,
  retry_policy? : RetryPolicy,
  keepalive_interval_ms? : Int32,
  keepalive_timeout_ms~ : Int32 = default_keepalive_timeout_ms,
  dns_refresh_interval_ms~ : Int32 = 30000,
  dns_resolver? : async (String) -> Array[String],
  codecs~ : Array[CompressionCodec] = [],
  interceptors~ : Array[ClientInterceptor] = [],
  tls? : TlsClientOptions,
) -> StreamingRpcClient raise @client.RpcError {
  if targets.is_empty() {
    raise @client.RpcError::new(
      @client.RpcErrorCode::InvalidArgument,
      "at least one target URL is required",
    )
  }
  let mut dns_target : DnsTargetConfig? = None
  let endpoints : Array[ParsedEndpoint] = []
  if targets.length() == 1 && is_dns_target(targets[0]) {
    dns_target = Some(parse_dns_target(targets[0]))
  } else {
    for t in targets {
      endpoints.push(parse_http_endpoint(t))
    }
  }
  {
    dns_target,
    endpoints,
    lb_policy: load_balancing_policy,
    rr_index: 0,
    sessions_by_endpoint: Map([]),
    max_sessions_per_endpoint: if max_sessions_per_endpoint < 1 {
      1
    } else {
      max_sessions_per_endpoint
    },
    default_headers: default_headers.copy(),
    request_compression: request_compression.to_lower(),
    min_compression_bytes,
    max_receive_message_bytes,
    max_send_message_bytes,
    keep_unrecognized_values,
    default_timeout_ms,
    wait_for_ready,
    retry_policy,
    keepalive_interval_ms,
    keepalive_timeout_ms,
    dns_refresh_interval_ms,
    dns_resolver,
    codec_map: build_codec_map(codecs),
    interceptors: interceptors.copy(),
    tls,
    pool_mutex: @async.Mutex(),
    bg_started: false,
    closed: false,
  }
}

///|
/// Pre-warms DNS resolution and HTTP/2 session(s) in `group`.
///
/// Also starts background DNS refresh and `PING` keepalive loops when
/// configured.
pub async fn[G] StreamingRpcClient::connect(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
) -> Unit raise @client.RpcError {
  if self.closed {
    raise @client.RpcError::new(
      @client.RpcErrorCode::Cancelled,
      "StreamingRpcClient is closed",
    )
  }
  self.ensure_dns_resolved()
  self.start_background_tasks(group)
  let _ = self.acquire_session(group, None, self.wait_for_ready)
}

///|
/// Closes all pooled HTTP/2 connections and stops background tasks.
pub fn StreamingRpcClient::close(self : StreamingRpcClient) -> Unit {
  if self.closed {
    return
  }
  self.closed = true
  for _, conns in self.sessions_by_endpoint {
    for c in conns {
      c.close()
    }
  }
  self.sessions_by_endpoint.clear()
}

///|
/// Invokes a unary RPC method (`Request -> Response`) over multiplexed HTTP/2.
///
/// Honors opt-in `RetryPolicy` (on client or `CallOptions`), `wait_for_ready`,
/// `parent_context` cascading deadlines/cancellation, compression, and
/// interceptors.
pub async fn[Req, Resp, G] StreamingRpcClient::invoke_remote(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  rpc_method : @client.Method[Req, Resp],
  request : Req,
  options~ : CallOptions = CallOptions::new(),
) -> Resp raise @client.RpcError {
  let effective_retry = match options.retry_policy {
    Some(p) => Some(p)
    None => self.retry_policy
  }
  let max_attempts = match effective_retry {
    Some(p) => if p.max_attempts < 1 { 1 } else { p.max_attempts }
    None => 1
  }
  let mut attempt : Int32 = 1
  while true {
    let res : Result[Resp, @client.RpcError] = Ok(
      self.invoke_unary_once(group, rpc_method, request, options),
    ) catch {
      e => Err(e)
    }
    match res {
      Ok(v) => return v
      Err(err) => {
        if attempt >= max_attempts {
          raise err
        }
        match effective_retry {
          Some(policy) => {
            if !policy.retryable_status_codes.contains(err.code()) {
              raise err
            }
            let delay_ms = compute_retry_backoff_ms(policy, attempt)
            @async.sleep(delay_ms)
            attempt = attempt + 1
          }
          None => raise err
        }
      }
    }
  }
  panic()
}

///|
async fn[Req, Resp, G] StreamingRpcClient::invoke_unary_once(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  rpc_method : @client.Method[Req, Resp],
  request : Req,
  options : CallOptions,
) -> Resp raise @client.RpcError {
  let stream_call = self.open_raw_stream(
    group,
    rpc_method.metadata(),
    rpc_method.response_serializer,
    options,
  )
  let req_bytes = @utf8.encode(
    rpc_method.request_serializer.to_dense_json_code(request),
  )
  (stream_call.write_bytes)(req_bytes)
  (stream_call.end_send)()
  let first = (stream_call.read_next)()
  match first {
    Some(resp) => {
      // Drain until End-Of-Stream frame so trailers & error status are processed
      while (stream_call.read_next)() is Some(_) {
        ()
      }
      resp
    }
    None =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::Internal,
        "server closed unary stream without a response message",
        headers=(stream_call.get_trailers)(),
      )
  }
}

///|
/// Invokes a response-streaming RPC method (`Request -> Stream<Response>`).
pub async fn[Req, Resp, G] StreamingRpcClient::invoke_response_stream(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  rpc_method : @client.ResponseStreamingMethod[Req, Resp],
  request : Req,
  options~ : CallOptions = CallOptions::new(),
) -> ServerStreamingCall[Resp] raise @client.RpcError {
  let stream_call = self.open_raw_stream(
    group,
    rpc_method.metadata(),
    rpc_method.response_serializer,
    options,
  )
  let req_bytes = @utf8.encode(
    rpc_method.request_serializer.to_dense_json_code(request),
  )
  (stream_call.write_bytes)(req_bytes)
  (stream_call.end_send)()
  {
    next_fn: stream_call.read_next,
    cancel_fn: stream_call.cancel,
    headers_fn: stream_call.get_headers,
    trailers_fn: stream_call.get_trailers,
  }
}

///|
/// Invokes a request-streaming RPC method (`Stream<Request> -> Response`) by
/// sending all messages in `requests` and awaiting the single response.
pub async fn[Req, Resp, G] StreamingRpcClient::invoke_request_stream(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  rpc_method : @client.RequestStreamingMethod[Req, Resp],
  requests : Array[Req],
  options~ : CallOptions = CallOptions::new(),
) -> Resp raise @client.RpcError {
  let call = self.open_client_stream(group, rpc_method, options~)
  for r in requests {
    call.write(r)
  }
  call.end()
  call.response()
}

///|
/// Opens an imperative push-based client-streaming call
/// (`Stream<Request> -> Response`).
pub async fn[Req, Resp, G] StreamingRpcClient::open_client_stream(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  rpc_method : @client.RequestStreamingMethod[Req, Resp],
  options~ : CallOptions = CallOptions::new(),
) -> ClientWritableCall[Req, Resp] raise @client.RpcError {
  let stream_call = self.open_raw_stream(
    group,
    rpc_method.metadata(),
    rpc_method.response_serializer,
    options,
  )
  {
    write_fn: msg => {
      let payload = @utf8.encode(
        rpc_method.request_serializer.to_dense_json_code(msg),
      )
      (stream_call.write_bytes)(payload)
    },
    end_fn: stream_call.end_send,
    response_fn: () => {
      let first = (stream_call.read_next)()
      match first {
        Some(resp) => {
          while (stream_call.read_next)() is Some(_) {
            ()
          }
          resp
        }
        None =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Internal,
            "server closed request-streaming call without a response message",
            headers=(stream_call.get_trailers)(),
          )
      }
    },
    cancel_fn: stream_call.cancel,
    headers_fn: stream_call.get_headers,
    trailers_fn: stream_call.get_trailers,
  }
}

///|
/// Opens a full-duplex bidirectional streaming call
/// (`Stream<Request> -> Stream<Response>`).
pub async fn[Req, Resp, G] StreamingRpcClient::open_bidi_stream(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  rpc_method : @client.BidiStreamingMethod[Req, Resp],
  options~ : CallOptions = CallOptions::new(),
) -> BidiDuplexCall[Req, Resp] raise @client.RpcError {
  let stream_call = self.open_raw_stream(
    group,
    rpc_method.metadata(),
    rpc_method.response_serializer,
    options,
  )
  {
    write_fn: msg => {
      let payload = @utf8.encode(
        rpc_method.request_serializer.to_dense_json_code(msg),
      )
      (stream_call.write_bytes)(payload)
    },
    end_fn: stream_call.end_send,
    next_fn: stream_call.read_next,
    cancel_fn: stream_call.cancel,
    headers_fn: stream_call.get_headers,
    trailers_fn: stream_call.get_trailers,
  }
}

///|
/// Calls the built-in `skir.health.Check` (`number = -1`) method and returns
/// the parsed `ServingStatus`.
pub async fn[G] StreamingRpcClient::check_health(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  service_name~ : String = "",
  options~ : CallOptions = CallOptions::new(),
) -> ServingStatus raise @client.RpcError {
  let raw = self.invoke_remote(
    group,
    health_check_method(),
    service_name,
    options~,
  )
  ServingStatus::from_string(raw)
}

///|
/// Calls the built-in `skir.health.Watch` (`number = -2`) streaming method and
/// returns a `ServerStreamingCall[ServingStatus]`.
pub async fn[G] StreamingRpcClient::watch_health(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  service_name~ : String = "",
  options~ : CallOptions = CallOptions::new(),
) -> ServerStreamingCall[ServingStatus] raise @client.RpcError {
  let raw_call = self.invoke_response_stream(
    group,
    health_watch_method(),
    service_name,
    options~,
  )
  {
    next_fn: () => {
      match raw_call.next() {
        Some(s) => Some(ServingStatus::from_string(s))
        None => None
      }
    },
    cancel_fn: () => raw_call.cancel(),
    headers_fn: () => raw_call.headers(),
    trailers_fn: () => raw_call.trailers(),
  }
}

///|
priv struct RawClientStream[Resp] {
  write_bytes : async (Bytes) -> Unit raise @client.RpcError
  end_send : async () -> Unit raise @client.RpcError
  read_next : async () -> Resp? raise @client.RpcError
  cancel : async () -> Unit
  get_headers : () -> @client.Headers
  get_trailers : () -> @client.Headers
}

///|
async fn[Resp, G] StreamingRpcClient::open_raw_stream(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  meta : @client.MethodMetadata,
  resp_serializer : @client.Serializer[Resp],
  options : CallOptions,
) -> RawClientStream[Resp] raise @client.RpcError {
  if self.closed {
    raise @client.RpcError::new(
      @client.RpcErrorCode::Cancelled,
      "StreamingRpcClient is closed",
    )
  }

  // Check parent cancellation before starting
  match options.parent_context {
    Some(parent) =>
      if (parent.is_cancelled_fn)() {
        raise @client.RpcError::new(
          @client.RpcErrorCode::Cancelled,
          "parent context already cancelled",
        )
      }
    None => ()
  }

  // Run client interceptors to finalize outbound headers
  let merged_headers = self.default_headers.overridden_with(options.headers)
  let mut final_call : ClientInterceptCall = {
    method_meta: meta,
    headers: merged_headers,
  }
  self.run_client_interceptors(final_call, 0, c => final_call = c)

  // Compute effective deadline (combining default_timeout_ms, timeout_ms, deadline_ms, parent_context)
  let deadline_epoch_ms = compute_call_deadline_ms(
    self.default_timeout_ms,
    options.timeout_ms,
    options.deadline_ms,
    options.parent_context,
  )
  match deadline_epoch_ms {
    Some(dl) =>
      if dl <= @async.now() {
        raise @client.RpcError::new(
          @client.RpcErrorCode::DeadlineExceeded,
          "deadline exceeded before sending request",
        )
      }
    None => ()
  }

  let effective_wait = match options.wait_for_ready {
    Some(v) => v
    None => self.wait_for_ready
  }

  self.ensure_dns_resolved()
  self.start_background_tasks(group)
  let (endpoint, conn) = self.acquire_session(
    group, deadline_epoch_ms, effective_wait,
  )

  let req_comp_name = match options.request_compression {
    Some(c) => c.to_lower()
    None => self.request_compression
  }
  let req_codec = match self.codec_map.get(req_comp_name) {
    Some(c) => c
    None =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::InvalidArgument,
        "unknown request_compression codec: " + req_comp_name,
      )
  }

  let stream = conn.open_client_stream()
  let path = build_rpc_path(endpoint.base_path, meta.name, meta.number)
  let h2_headers : Array[(String, String)] = [
    (":method", "POST"),
    (":scheme", endpoint.scheme),
    (":authority", endpoint.authority),
    (":path", path),
    ("content-type", skir_content_type),
  ]
  if req_codec.name != "identity" {
    h2_headers.push((header_skir_encoding, req_codec.name))
  }
  let accept_enc = accept_encoding_header(self.codec_map)
  if accept_enc != "" {
    h2_headers.push((header_skir_accept_encoding, accept_enc))
  }
  match deadline_epoch_ms {
    Some(dl) => {
      let rem = dl - @async.now()
      h2_headers.push((header_skir_timeout, format_skir_timeout(rem)))
    }
    None => ()
  }
  for pair in final_call.headers.entries() {
    let (k, v) = pair
    if !k.has_prefix(":") && k != "content-type" && k != "host" {
      h2_headers.push((k, v))
    }
  }

  stream.send_headers(h2_headers, end_stream=false) catch {
    err =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::Unavailable,
        "failed to send HTTP/2 headers: " + err.to_string(),
      )
  }

  // Propagate parent_context cancellation to HTTP/2 RST_STREAM
  match options.parent_context {
    Some(parent) =>
      (parent.on_cancel_fn)(() => {
        group.spawn_bg(no_wait=true, allow_failure=true, () => {
          stream.send_rst_stream()
        })
      })
    None => ()
  }

  let response_headers = @client.Headers::empty()
  let response_trailers = @client.Headers::empty()
  let mut http_status : Int32 = 200
  let mut resp_codec : CompressionCodec = identity_codec()
  let mut headers_received = false
  let mut stream_done = false
  let mut eos_received = false
  let decoder = FrameDecoder::new(
    max_receive_message_bytes=self.max_receive_message_bytes,
  )
  let pending_frames : Array[DecodedFrame] = []
  let unrecognized = if self.keep_unrecognized_values {
    @client.UnrecognizedValues::Keep
  } else {
    @client.UnrecognizedValues::Drop
  }

  let read_next = async fn() -> Resp? raise @client.RpcError {
    while true {
      if !pending_frames.is_empty() {
        let frame = pending_frames.remove(0)
        let payload = if frame.is_compressed() {
          (resp_codec.decompress)(frame.payload, self.max_receive_message_bytes) catch {
            @client.RpcError(..) as e => raise e
            e =>
              raise @client.RpcError::new(
                @client.RpcErrorCode::DataLoss,
                "decompression failed: " + e.to_string(),
              )
          }
        } else {
          frame.payload
        }
        if frame.is_end_stream() {
          eos_received = true
          stream_done = true
          let env = decode_end_stream_envelope(payload)
          for pair in env.trailers.entries() {
            let (k, v) = pair
            response_trailers.append(k, v)
          }
          match options.on_trailers {
            Some(cb) => cb(response_trailers.copy())
            None => ()
          }
          if env.code != 0 {
            let code = match @client.RpcErrorCode::from_wire_number(env.code) {
              Some(c) => c
              None => @client.RpcErrorCode::Unknown
            }
            raise @client.RpcError::new(
              code,
              env.message,
              headers=response_trailers.copy(),
              details=env.details,
            )
          }
          return None
        }
        match
          resp_serializer.from_bytes(payload, unrecognized_values=unrecognized) {
          Ok(v) => return Some(v)
          Err(e) =>
            raise @client.RpcError::new(
              @client.RpcErrorCode::Internal,
              "failed to decode response message: " + e,
              headers=response_headers.copy(),
            )
        }
      }

      if stream_done {
        if !eos_received {
          decoder.finish()
          if http_status != 200 || response_headers.has(header_skir_status) {
            raise decode_h2_header_error(http_status, response_headers)
          }
        }
        return None
      }

      let ev = match deadline_epoch_ms {
        Some(dl) => {
          let rem = dl - @async.now()
          if rem <= 0L {
            stream.send_rst_stream()
            raise @client.RpcError::new(
              @client.RpcErrorCode::DeadlineExceeded,
              "deadline exceeded",
            )
          }
          let rem_i32 = if rem > 2_147_483_647L {
            2_147_483_647
          } else {
            rem.to_int()
          }
          @async.with_timeout(rem_i32, () => stream.events.get()) catch {
            @async.TimeoutError => {
              stream.send_rst_stream()
              raise @client.RpcError::new(
                @client.RpcErrorCode::DeadlineExceeded,
                "deadline exceeded",
              )
            }
            _ => H2StreamEvent::Eof
          }
        }
        None => stream.events.get() catch { _ => H2StreamEvent::Eof }
      }

      match ev {
        Headers(hdrs, end_stream) => {
          if !headers_received {
            headers_received = true
            for pair in hdrs {
              let (k, v) = pair
              if k == ":status" {
                http_status = @string.parse_int(v) catch { _ => 200 }
              } else if !k.has_prefix(":") {
                response_headers.append(k, v)
              }
            }
            match response_headers.get_first(header_skir_encoding) {
              Some(enc) => {
                let name = enc.trim().to_owned().to_lower()
                match self.codec_map.get(name) {
                  Some(c) => resp_codec = c
                  None =>
                    if name != "" && name != "identity" {
                      raise @client.RpcError::new(
                        @client.RpcErrorCode::Unimplemented,
                        "unsupported response skir-encoding: " + name,
                      )
                    }
                }
              }
              None => ()
            }
            match options.on_headers {
              Some(cb) => cb(response_headers.copy())
              None => ()
            }
          } else {
            for pair in hdrs {
              let (k, v) = pair
              if !k.has_prefix(":") {
                response_trailers.append(k, v)
              }
            }
          }
          if end_stream {
            stream_done = true
          }
        }
        Data(chunk, end_stream) => {
          if chunk.length() > 0 {
            let frames = decoder.push(chunk)
            for f in frames {
              pending_frames.push(f)
            }
          }
          if end_stream {
            stream_done = true
          }
        }
        Reset(_) =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Cancelled,
            "stream reset by peer",
          )
        Eof => stream_done = true
      }
    }
    None
  }

  {
    write_bytes: payload => {
      let framed = encode_message_frame(
        payload,
        req_codec,
        self.min_compression_bytes,
        self.max_send_message_bytes,
      )
      stream.send_data(framed, end_stream=false) catch {
        err =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Unavailable,
            "failed to send frame: " + err.to_string(),
          )
      }
    },
    end_send: () => {
      stream.send_data(b"", end_stream=true) catch {
        err =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Unavailable,
            "failed to end request stream: " + err.to_string(),
          )
      }
    },
    read_next,
    cancel: () => stream.send_rst_stream(),
    get_headers: () => response_headers.copy(),
    get_trailers: () => response_trailers.copy(),
  }
}

///|
async fn StreamingRpcClient::run_client_interceptors(
  self : StreamingRpcClient,
  call : ClientInterceptCall,
  idx : Int32,
  terminal : async (ClientInterceptCall) -> Unit,
) -> Unit raise @client.RpcError {
  if idx >= self.interceptors.length() {
    terminal(call) catch {
      @client.RpcError(..) as e => raise e
      e =>
        raise @client.RpcError::new(
          @client.RpcErrorCode::Internal,
          e.to_string(),
        )
    }
  } else {
    let interceptor = self.interceptors[idx]
    (interceptor.intercept)(call, next_call => {
      self.run_client_interceptors(next_call, idx + 1, terminal)
    }) catch {
      @client.RpcError(..) as e => raise e
      e =>
        raise @client.RpcError::new(
          @client.RpcErrorCode::Internal,
          e.to_string(),
        )
    }
  }
}

///|
fn[G] StreamingRpcClient::start_background_tasks(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
) -> Unit {
  if self.bg_started {
    return
  }
  self.bg_started = true
  // Periodic DNS re-resolution
  if self.dns_target is Some(_) && self.dns_refresh_interval_ms > 0 {
    group.spawn_bg(no_wait=true, allow_failure=true, () => {
      while !self.closed {
        @async.sleep(self.dns_refresh_interval_ms)
        if self.closed {
          break
        }
        self.refresh_dns_endpoints() catch {
          _ => ()
        }
      }
    })
  }
  // Periodic PING keepalives
  match self.keepalive_interval_ms {
    Some(interval_ms) if interval_ms > 0 =>
      group.spawn_bg(no_wait=true, allow_failure=true, () => {
        while !self.closed {
          @async.sleep(interval_ms)
          if self.closed {
            break
          }
          for _, conns in self.sessions_by_endpoint {
            for c in conns {
              if !c.closed {
                let ok = c.ping(self.keepalive_timeout_ms)
                if !ok {
                  c.close()
                }
              }
            }
          }
        }
      })
    _ => ()
  }
}

///|
async fn StreamingRpcClient::ensure_dns_resolved(
  self : StreamingRpcClient,
) -> Unit raise @client.RpcError {
  if self.dns_target is Some(_) && self.endpoints.is_empty() {
    self.refresh_dns_endpoints()
  }
}

///|
async fn StreamingRpcClient::refresh_dns_endpoints(
  self : StreamingRpcClient,
) -> Unit raise @client.RpcError {
  let cfg = match self.dns_target {
    Some(c) => c
    None => return
  }
  let hosts : Array[String] = match self.dns_resolver {
    Some(resolver) =>
      resolver(cfg.hostname) catch {
        err =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Unavailable,
            "DNS resolution failed: " + err.to_string(),
          )
      }
    None => {
      let addr = @socket.Addr::resolve(cfg.hostname, port=cfg.port) catch {
        err =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Unavailable,
            "DNS resolution failed: " + err.to_string(),
          )
      }
      let full = addr.to_string()
      let ip_only = match full.rev_find(":") {
        Some(i) => full[:i].to_owned()
        None => full
      }
      [ip_only]
    }
  }
  if hosts.is_empty() {
    return
  }
  let next_endpoints : Array[ParsedEndpoint] = []
  let kept_keys : Map[String, Bool] = Map([])
  for h in hosts {
    let ep_host = h
    let ep_port = cfg.port
    let key = cfg.scheme + "://" + ep_host + ":" + ep_port.to_string()
    kept_keys.set(key, true)
    next_endpoints.push({
      scheme: cfg.scheme,
      host: ep_host,
      port: ep_port,
      authority: cfg.hostname + ":" + ep_port.to_string(),
      base_path: cfg.base_path,
      key,
    })
  }
  self.endpoints = next_endpoints
  // Close sessions for endpoints removed by DNS diff without touching healthy kept ones
  let stale_keys : Array[String] = []
  for k, _ in self.sessions_by_endpoint {
    if !kept_keys.contains(k) {
      stale_keys.push(k)
    }
  }
  for k in stale_keys {
    match self.sessions_by_endpoint.get(k) {
      Some(conns) =>
        for c in conns {
          c.close()
        }
      None => ()
    }
    self.sessions_by_endpoint.remove(k)
  }
}

///|
async fn[G] StreamingRpcClient::acquire_session(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  deadline_epoch_ms : Int64?,
  wait_for_ready : Bool,
) -> (ParsedEndpoint, H2Connection) raise @client.RpcError {
  let mut backoff_ms : Int32 = 25
  while true {
    if self.closed {
      raise @client.RpcError::new(
        @client.RpcErrorCode::Cancelled,
        "StreamingRpcClient is closed",
      )
    }
    if self.endpoints.is_empty() {
      self.refresh_dns_endpoints() catch {
        e => if !wait_for_ready { raise e }
      }
    }
    if !self.endpoints.is_empty() {
      let endpoint = self.pick_endpoint()
      let res : Result[H2Connection, @client.RpcError] = Ok(
        self.get_or_create_h2_session(group, endpoint),
      ) catch {
        e => Err(e)
      }
      match res {
        Ok(conn) => return (endpoint, conn)
        Err(e) => if !wait_for_ready { raise e }
      }
    } else if !wait_for_ready {
      raise @client.RpcError::new(
        @client.RpcErrorCode::Unavailable,
        "no endpoints available",
      )
    }
    match deadline_epoch_ms {
      Some(dl) =>
        if @async.now() >= dl {
          raise @client.RpcError::new(
            @client.RpcErrorCode::DeadlineExceeded,
            "deadline exceeded waiting for endpoint ready",
          )
        }
      None => ()
    }
    @async.sleep(backoff_ms)
    backoff_ms = if backoff_ms * 2 > 1000 { 1000 } else { backoff_ms * 2 }
  }
  panic()
}

///|
fn StreamingRpcClient::pick_endpoint(
  self : StreamingRpcClient,
) -> ParsedEndpoint {
  match self.lb_policy {
    PickFirst => self.endpoints[0]
    RoundRobin => {
      let idx = self.rr_index % self.endpoints.length()
      self.rr_index = self.rr_index + 1
      self.endpoints[idx]
    }
  }
}

///|
async fn[G] StreamingRpcClient::get_or_create_h2_session(
  self : StreamingRpcClient,
  group : @async.TaskGroup[G],
  endpoint : ParsedEndpoint,
) -> H2Connection raise @client.RpcError {
  self.pool_mutex.acquire()
  let existing = match self.sessions_by_endpoint.get(endpoint.key) {
    Some(arr) => arr
    None => {
      let arr : Array[H2Connection] = []
      self.sessions_by_endpoint.set(endpoint.key, arr)
      arr
    }
  }
  // Prune closed sessions and find a non-draining session with capacity
  let alive : Array[H2Connection] = []
  let mut best : H2Connection? = None
  for c in existing {
    if !c.closed {
      alive.push(c)
      if !c.goaway_received &&
        c.active_stream_count() < c.peer_max_concurrent_streams {
        match best {
          None => best = Some(c)
          Some(b) =>
            if c.active_stream_count() < b.active_stream_count() {
              best = Some(c)
            }
        }
      }
    }
  }
  self.sessions_by_endpoint.set(endpoint.key, alive)

  match best {
    Some(conn) => {
      self.pool_mutex.release()
      return conn
    }
    None =>
      if alive.length() >= self.max_sessions_per_endpoint {
        // All sessions at cap: reuse least-loaded non-draining session
        let fallback = alive[0]
        self.pool_mutex.release()
        return fallback
      }
  }
  self.pool_mutex.release()

  let tcp = @socket.Tcp::connect_to_host(endpoint.host[:], port=endpoint.port) catch {
    err =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::Unavailable,
        "failed to connect to " + endpoint.key + ": " + err.to_string(),
      )
  }

  let conn = if endpoint.scheme == "https" {
    let tls_opts = match self.tls {
      Some(t) => t
      None => TlsClientOptions::new()
    }
    let sni_host = match tls_opts.host {
      Some(h) => h
      None => endpoint.host
    }
    let tls_conn = @tls.Tls::client(
      tcp,
      host=sni_host,
      sni=tls_opts.sni,
      trust=tls_opts.trust,
    ) catch {
      err => {
        tcp.close()
        raise @client.RpcError::new(
          @client.RpcErrorCode::Unavailable,
          "TLS handshake failed: " + err.to_string(),
        )
      }
    }
    H2Connection::new(is_server=false, tls_conn, tls_conn, () => {
      tls_conn.close()
    })
  } else {
    H2Connection::new(is_server=false, tcp, tcp, () => tcp.close())
  }

  conn.send_initial_settings() catch {
    err => {
      conn.close()
      raise @client.RpcError::new(
        @client.RpcErrorCode::Unavailable,
        "HTTP/2 handshake failed: " + err.to_string(),
      )
    }
  }

  group.spawn_bg(no_wait=true, allow_failure=true, () => {
    conn.run_read_loop((_, _, _) => ())
  })

  self.pool_mutex.acquire()
  match self.sessions_by_endpoint.get(endpoint.key) {
    Some(arr) => arr.push(conn)
    None => self.sessions_by_endpoint.set(endpoint.key, [conn])
  }
  self.pool_mutex.release()
  conn
}

///|
fn is_dns_target(target : String) -> Bool {
  target.has_prefix("dns:///") ||
  target.has_prefix("dns+https:///") ||
  target.has_prefix("dnss:///")
}

///|
fn parse_dns_target(target : String) -> DnsTargetConfig raise @client.RpcError {
  let (scheme, rest) = if target.has_prefix("dns+https:///") {
    ("https", target[13:].to_owned())
  } else if target.has_prefix("dnss:///") {
    ("https", target[8:].to_owned())
  } else if target.has_prefix("dns:///") {
    ("http", target[7:].to_owned())
  } else {
    raise @client.RpcError::new(
      @client.RpcErrorCode::InvalidArgument,
      "invalid dns target: " + target,
    )
  }
  let (host_port, base_path) = match rest.find("/") {
    Some(i) => (rest[:i].to_owned(), normalize_base_path(rest[i:].to_owned()))
    None => (rest, "/")
  }
  let default_port : Int32 = if scheme == "https" { 443 } else { 80 }
  let (hostname, port) = parse_host_port(host_port, default_port)
  { scheme, hostname, port, base_path, }
}

///|
fn parse_http_endpoint(
  target : String,
) -> ParsedEndpoint raise @client.RpcError {
  let (scheme, rest) = if target.has_prefix("https://") {
    ("https", target[8:].to_owned())
  } else if target.has_prefix("http://") {
    ("http", target[7:].to_owned())
  } else {
    raise @client.RpcError::new(
      @client.RpcErrorCode::InvalidArgument,
      "target URL must start with http://, https://, dns:///, or dns+https:///: " +
      target,
    )
  }
  let (host_port, base_path) = match rest.find("/") {
    Some(i) => (rest[:i].to_owned(), normalize_base_path(rest[i:].to_owned()))
    None => (rest, "/")
  }
  let default_port : Int32 = if scheme == "https" { 443 } else { 80 }
  let (host, port) = parse_host_port(host_port, default_port)
  let authority = host + ":" + port.to_string()
  let key = scheme + "://" + authority
  { scheme, host, port, authority, base_path, key, }
}

///|
fn parse_host_port(
  host_port : String,
  default_port : Int32,
) -> (String, Int32) raise @client.RpcError {
  match host_port.rev_find(":") {
    Some(colon) => {
      let host = host_port[:colon].to_owned()
      let port_str = host_port[colon + 1:].to_owned()
      let port = @string.parse_int(port_str) catch {
        _ =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::InvalidArgument,
            "invalid port in target: " + host_port,
          )
      }
      (host, port)
    }
    None => (host_port, default_port)
  }
}

///|
fn build_rpc_path(
  base_path : String,
  method_name : String,
  method_number : Int32,
) -> String {
  let segment = method_name + ":" + method_number.to_string()
  if base_path == "/" {
    "/" + segment
  } else {
    base_path + "/" + segment
  }
}

///|
fn compute_call_deadline_ms(
  default_timeout_ms : Int32?,
  timeout_ms : Int32?,
  deadline_ms : Int64?,
  parent_context : ParentContext?,
) -> Int64? {
  let now = @async.now()
  let mut dl : Int64? = match timeout_ms {
    Some(ms) => Some(now + ms.to_int64())
    None =>
      match default_timeout_ms {
        Some(ms) => Some(now + ms.to_int64())
        None => None
      }
  }
  match deadline_ms {
    Some(d) =>
      dl = match dl {
        Some(existing) => if d < existing { Some(d) } else { Some(existing) }
        None => Some(d)
      }
    None => ()
  }
  match parent_context {
    Some(p) =>
      match p.deadline_epoch_ms {
        Some(pd) =>
          dl = match dl {
            Some(existing) =>
              if pd < existing {
                Some(pd)
              } else {
                Some(existing)
              }
            None => Some(pd)
          }
        None => ()
      }
    None => ()
  }
  dl
}

///|
fn compute_retry_backoff_ms(policy : RetryPolicy, attempt : Int32) -> Int32 {
  let mut delay = policy.initial_backoff_ms.to_double()
  for _ in 1..<attempt {
    delay = delay * policy.backoff_multiplier
  }
  let max_d = policy.max_backoff_ms.to_double()
  if delay > max_d {
    delay = max_d
  }
  // Deterministic lightweight jitter in [-jitter, +jitter] using clock low bits
  if policy.jitter > 0.0 {
    let frac = (@async.now() & 0xFFL).to_double() / 127.5 - 1.0
    delay = delay * (1.0 + frac * policy.jitter)
  }
  let ms = delay.to_int()
  if ms < 1 {
    1
  } else {
    ms
  }
}

///|
fn decode_h2_header_error(
  http_status : Int32,
  hdrs : @client.Headers,
) -> @client.RpcError {
  let code = match hdrs.get_first(header_skir_status) {
    Some(raw) => {
      let trimmed = raw.trim().to_owned()
      match @client.RpcErrorCode::from_string(trimmed) {
        Some(c) => c
        None => {
          let parsed = @string.parse_int(trimmed) catch { _ => -1 }
          match @client.RpcErrorCode::from_wire_number(parsed) {
            Some(c) => c
            None => @client.RpcErrorCode::from_http_status(http_status)
          }
        }
      }
    }
    None => @client.RpcErrorCode::from_http_status(http_status)
  }
  let msg = match hdrs.get_first(header_skir_message) {
    Some(enc) => @client.percent_decode_rpc_message(enc)
    None => "HTTP " + http_status.to_string()
  }
  let details = match hdrs.get_first(header_skir_error_details_bin) {
    Some(b64) => @client.decode_error_details_base64(b64)
    None => []
  }
  @client.RpcError::new(code, msg, headers=hdrs.copy(), details~)
}
