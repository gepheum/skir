import gleam/bit_array
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import skir_client/headers.{type Headers}
import skir_client/method.{
  type BidiStreamingMethod, type Method, type MethodMetadata,
  type RequestStreamingMethod, type ResponseStreamingMethod,
}
import skir_client/rpc_error.{type RpcError, type RpcErrorCode}
import skir_client/serializer.{type Serializer}
import skir_rpc/compression.{type CompressionCodec}
import skir_rpc/framing
import skir_rpc/health.{type ServingStatus}
import skir_rpc/internal/sys.{type Cell, type ParentContext}
import skir_rpc/stream.{
  type BidiDuplexCall, type ClientWritableCall, type ServerStreamingCall,
}
import skir_rpc/timeout
import skir_rpc/tls.{type TlsClientOptions}

const default_max_message_bytes = 4_194_304

// =============================================================================
// Public Types & Options
// =============================================================================

/// Client-side load balancing policy for multi-endpoint and `dns:///` targets.
pub type LoadBalancingPolicy {
  /// Distributes calls evenly across all resolved endpoints (default).
  RoundRobin
  /// Always uses the first healthy endpoint.
  PickFirst
}

/// Opt-in retry policy for unary RPCs (`invoke_remote`).
///
/// Defaults from `default_retry_policy()`:
/// - `max_attempts`: `3`
/// - `initial_backoff_ms`: `100`
/// - `max_backoff_ms`: `5000`
/// - `backoff_multiplier`: `2.0`
/// - `jitter`: `0.2` (+/- 20%)
/// - `retryable_codes`: `[rpc_error.Unavailable]`
pub type RetryPolicy {
  RetryPolicy(
    max_attempts: Int,
    initial_backoff_ms: Int,
    max_backoff_ms: Int,
    backoff_multiplier: Float,
    jitter: Float,
    retryable_codes: List(RpcErrorCode),
  )
}

/// Returns the canonical default `RetryPolicy`.
pub fn default_retry_policy() -> RetryPolicy {
  RetryPolicy(
    max_attempts: 3,
    initial_backoff_ms: 100,
    max_backoff_ms: 5000,
    backoff_multiplier: 2.0,
    jitter: 0.2,
    retryable_codes: [rpc_error.Unavailable],
  )
}

/// Call descriptor passed to a `ClientInterceptor`.
pub type ClientInterceptCall {
  ClientInterceptCall(
    method: MethodMetadata,
    headers: Headers,
    deadline_epoch_ms: Option(Int),
  )
}

/// Returns a copy of `call` with header `name` set (replaced) to `value`.
pub fn intercept_with_header(
  call: ClientInterceptCall,
  name: String,
  value: String,
) -> ClientInterceptCall {
  ClientInterceptCall(..call, headers: headers.set(call.headers, name, value))
}

/// Returns a copy of `call` with `extra` overriding matching header names.
pub fn intercept_with_headers(
  call: ClientInterceptCall,
  extra: Headers,
) -> ClientInterceptCall {
  ClientInterceptCall(
    ..call,
    headers: headers.overridden_with(call.headers, extra),
  )
}

/// Client-side interceptor wrapping every outgoing RPC invocation.
///
/// Interceptors may inspect or modify `call.headers` before invoking
/// `next(modified_call)`.
pub type ClientInterceptor =
  fn(ClientInterceptCall, fn(ClientInterceptCall) -> Result(Nil, RpcError)) ->
    Result(Nil, RpcError)

/// Configuration options for `StreamingRpcClient`.
pub type StreamingRpcClientOptions {
  StreamingRpcClientOptions(
    /// Default headers sent with every outgoing RPC. Per-call `headers` in
    /// `CallOptions` override matching header names.
    default_headers: Headers,
    /// Outbound request compression encoding (`"identity"`, `"gzip"`,
    /// `"deflate"`, or a custom codec name). Defaults to `"identity"`.
    request_compression: String,
    /// Minimum uncompressed payload size in bytes before compressing an
    /// outbound frame. Defaults to `256`.
    min_compression_bytes: Int,
    /// Maximum allowed inbound message size in bytes (both wire and
    /// decompressed). Defaults to 4 MiB.
    max_receive_message_bytes: Int,
    /// Maximum allowed outbound message size in bytes. Defaults to 4 MiB.
    max_send_message_bytes: Int,
    /// Whether to keep unrecognized values when deserializing responses.
    /// Defaults to `True`.
    keep_unrecognized_values: Bool,
    /// Optional default per-call timeout in milliseconds.
    default_timeout_ms: Option(Int),
    /// When `True`, retries connection establishment with exponential backoff
    /// until connected, deadline expires, or cancelled. Defaults to `False`.
    wait_for_ready: Bool,
    /// Optional HTTP/2 `PING` keepalive interval in milliseconds.
    keepalive_interval_ms: Option(Int),
    /// Timeout in milliseconds to wait for a `PING ACK` before closing an
    /// unresponsive HTTP/2 session. Defaults to `5000`.
    keepalive_timeout_ms: Int,
    /// Maximum number of concurrent HTTP/2 sessions per endpoint.
    /// Defaults to `4`.
    max_sessions_per_endpoint: Int,
    /// Client-side load balancing policy (`RoundRobin` or `PickFirst`).
    /// Defaults to `RoundRobin`.
    load_balancing_policy: LoadBalancingPolicy,
    /// Interval in milliseconds for periodic background DNS re-resolution on
    /// `dns:///` targets. Defaults to `30_000`.
    dns_refresh_interval_ms: Int,
    /// Optional custom DNS resolver (`host -> Result(List(ip), String)`).
    dns_resolver: Option(fn(String) -> Result(List(String), String)),
    /// Optional unary retry policy (`None` disables retries by default).
    retry_policy: Option(RetryPolicy),
    /// Additional custom compression codecs.
    codecs: List(CompressionCodec),
    /// Client interceptors applied in order around every RPC.
    interceptors: List(ClientInterceptor),
    /// Optional TLS / mTLS client configuration.
    tls: Option(TlsClientOptions),
  )
}

/// Returns default `StreamingRpcClientOptions`.
pub fn default_options() -> StreamingRpcClientOptions {
  StreamingRpcClientOptions(
    default_headers: headers.empty(),
    request_compression: "identity",
    min_compression_bytes: 256,
    max_receive_message_bytes: default_max_message_bytes,
    max_send_message_bytes: default_max_message_bytes,
    keep_unrecognized_values: True,
    default_timeout_ms: None,
    wait_for_ready: False,
    keepalive_interval_ms: None,
    keepalive_timeout_ms: 5000,
    max_sessions_per_endpoint: 4,
    load_balancing_policy: RoundRobin,
    dns_refresh_interval_ms: 30_000,
    dns_resolver: None,
    retry_policy: None,
    codecs: [],
    interceptors: [],
    tls: None,
  )
}

/// Per-call options for `StreamingRpcClient` methods.
pub type CallOptions {
  CallOptions(
    /// Per-call headers overriding matching `default_headers`.
    headers: Headers,
    /// Optional per-call timeout in milliseconds.
    timeout_ms: Option(Int),
    /// Optional absolute deadline in Unix epoch milliseconds.
    deadline_ms: Option(Int),
    /// Optional parent `ServerCallContext` (obtained via
    /// `server.as_parent_context(ctx)`) for cascading deadlines and
    /// cooperative cancellation to downstream RPCs.
    parent_context: Option(ParentContext),
    /// Optional per-call override for `request_compression`.
    request_compression: Option(String),
    /// Optional per-call override for `wait_for_ready`.
    wait_for_ready: Option(Bool),
    /// Optional per-call override for unary `retry_policy`.
    retry_policy: Option(RetryPolicy),
    /// Optional callback invoked when initial response headers arrive.
    on_headers: Option(fn(Headers) -> Nil),
    /// Optional callback invoked when trailing response headers arrive.
    on_trailers: Option(fn(Headers) -> Nil),
  )
}

/// Returns default empty `CallOptions`.
pub fn default_call_options() -> CallOptions {
  CallOptions(
    headers: headers.empty(),
    timeout_ms: None,
    deadline_ms: None,
    parent_context: None,
    request_compression: None,
    wait_for_ready: None,
    retry_policy: None,
    on_headers: None,
    on_trailers: None,
  )
}

type Endpoint {
  Endpoint(scheme: String, host: String, port: Int, base_path: String)
}

type TargetConfig {
  StaticTargets(endpoints: List(Endpoint))
  DnsTarget(scheme: String, host: String, port: Int, base_path: String)
}

/// Multiplexed HTTP/2 (`h2` & `h2c`) SkirRPC client supporting all 4 RPC modes
/// (unary, response-streaming, request-streaming, and full-duplex bidi),
/// connection pooling, `dns:///` load balancing, `wait_for_ready`, `PING`
/// keepalives, unary retries, per-message compression, TLS/mTLS, and
/// interceptors.
pub opaque type StreamingRpcClient {
  StreamingRpcClient(
    options: StreamingRpcClientOptions,
    target: TargetConfig,
    endpoints_cell: Cell(List(Endpoint)),
    rr_index_cell: Cell(Int),
    closed_cell: Cell(Bool),
    pool: ClientPoolPid,
  )
}

// =============================================================================
// Client Construction & Lifecycle
// =============================================================================

/// Creates a `StreamingRpcClient` targeting `target_url` with default options.
///
/// Supported target formats:
/// - `"http://host:port/basePath"` (cleartext HTTP/2 `h2c`)
/// - `"https://host:port/basePath"` (TLS HTTP/2 `h2`)
/// - `"dns:///host:port/basePath"` (dynamic DNS discovery over `h2c`)
/// - `"dns+https:///host:port/basePath"` or `"dnss:///host:port/basePath"`
///   (dynamic DNS discovery over `h2` TLS)
pub fn new(target_url: String) -> Result(StreamingRpcClient, String) {
  new_with_options(target_url, default_options())
}

/// Creates a `StreamingRpcClient` targeting `target_url` with custom options.
pub fn new_with_options(
  target_url: String,
  options: StreamingRpcClientOptions,
) -> Result(StreamingRpcClient, String) {
  use target_cfg <- result.try(parse_target(target_url))
  init_client(target_cfg, options)
}

/// Creates a `StreamingRpcClient` load-balancing across a static list of
/// endpoint URLs (`http://...` or `https://...`).
pub fn new_multi(
  target_urls: List(String),
  options: StreamingRpcClientOptions,
) -> Result(StreamingRpcClient, String) {
  case target_urls {
    [] -> Error("at least one target URL is required")
    _ -> {
      use endpoints <- result.try(list.try_map(
        target_urls,
        parse_static_endpoint,
      ))
      init_client(StaticTargets(endpoints), options)
    }
  }
}

fn init_client(
  target_cfg: TargetConfig,
  options: StreamingRpcClientOptions,
) -> Result(StreamingRpcClient, String) {
  let tls_arg = case options.tls {
    None -> None
    Some(t) ->
      Some(#(
        t.ca_pem,
        t.cert_pem,
        t.key_pem,
        t.server_name,
        t.reject_unauthorized,
      ))
  }
  let pool =
    ffi_pool_new(
      options.max_sessions_per_endpoint,
      options.keepalive_interval_ms,
      options.keepalive_timeout_ms,
      tls_arg,
    )
  let initial_endpoints = case target_cfg {
    StaticTargets(eps) -> eps
    DnsTarget(scheme, host, port, base_path) ->
      resolve_dns_endpoints(options, scheme, host, port, base_path)
      |> result.unwrap([])
  }
  let endpoints_cell = sys.cell_new(initial_endpoints)
  let closed_cell = sys.cell_new(False)

  // Spawn background periodic DNS refresh loop for dns:/// targets
  case target_cfg {
    DnsTarget(scheme, host, port, base_path) -> {
      let interval = int.max(50, options.dns_refresh_interval_ms)
      sys.spawn_fn(fn() {
        dns_refresh_loop(
          options,
          scheme,
          host,
          port,
          base_path,
          interval,
          endpoints_cell,
          closed_cell,
        )
      })
    }
    StaticTargets(_) -> Nil
  }

  Ok(StreamingRpcClient(
    options: options,
    target: target_cfg,
    endpoints_cell: endpoints_cell,
    rr_index_cell: sys.cell_new(0),
    closed_cell: closed_cell,
    pool: pool,
  ))
}

fn dns_refresh_loop(
  options: StreamingRpcClientOptions,
  scheme: String,
  host: String,
  port: Int,
  base_path: String,
  interval_ms: Int,
  endpoints_cell: Cell(List(Endpoint)),
  closed_cell: Cell(Bool),
) -> Nil {
  sys.sleep_ms(interval_ms)
  case sys.cell_get(closed_cell) {
    True -> Nil
    False -> {
      case resolve_dns_endpoints(options, scheme, host, port, base_path) {
        Ok(eps) if eps != [] -> sys.cell_set(endpoints_cell, eps)
        _ -> Nil
      }
      dns_refresh_loop(
        options,
        scheme,
        host,
        port,
        base_path,
        interval_ms,
        endpoints_cell,
        closed_cell,
      )
    }
  }
}

/// Pre-warms an HTTP/2 connection to the next selected endpoint.
pub fn connect(client: StreamingRpcClient) -> Result(Nil, RpcError) {
  use ep <- result.try(pick_endpoint(client))
  case ffi_pool_connect(client.pool, ep.scheme, ep.host, ep.port) {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> Error(rpc_error.new(rpc_error.Unavailable, reason))
  }
}

/// Closes the client, stopping background DNS refresh and closing all pooled
/// HTTP/2 sessions.
pub fn close(client: StreamingRpcClient) -> Nil {
  sys.cell_set(client.closed_cell, True)
  ffi_pool_close(client.pool)
}

// =============================================================================
// 1. Unary RPC
// =============================================================================

/// Invokes a unary RPC method with default call options.
pub fn invoke_remote(
  client: StreamingRpcClient,
  m: Method(req, res),
  request_value: req,
) -> Result(res, RpcError) {
  invoke_remote_with_options(client, m, request_value, default_call_options())
}

/// Invokes a unary RPC method with per-call `CallOptions` (including optional
/// retries via `retry_policy`, deadlines, `parent_context`, headers, and
/// compression).
pub fn invoke_remote_with_options(
  client: StreamingRpcClient,
  m: Method(req, res),
  request_value: req,
  call_opts: CallOptions,
) -> Result(res, RpcError) {
  let effective_retry = case call_opts.retry_policy {
    Some(p) -> Some(p)
    None -> client.options.retry_policy
  }
  let max_attempts = case effective_retry {
    Some(p) -> int.max(1, p.max_attempts)
    None -> 1
  }
  unary_retry_loop(
    client,
    m,
    request_value,
    call_opts,
    effective_retry,
    1,
    max_attempts,
  )
}

fn unary_retry_loop(
  client: StreamingRpcClient,
  m: Method(req, res),
  request_value: req,
  call_opts: CallOptions,
  retry_opt: Option(RetryPolicy),
  attempt: Int,
  max_attempts: Int,
) -> Result(res, RpcError) {
  let res = invoke_unary_once(client, m, request_value, call_opts)
  case res {
    Ok(val) -> Ok(val)
    Error(err) ->
      case attempt < max_attempts, retry_opt {
        True, Some(policy) ->
          case list.contains(policy.retryable_codes, err.code) {
            False -> Error(err)
            True -> {
              let backoff_ms = compute_backoff_ms(policy, attempt)
              sys.sleep_ms(backoff_ms)
              unary_retry_loop(
                client,
                m,
                request_value,
                call_opts,
                retry_opt,
                attempt + 1,
                max_attempts,
              )
            }
          }
        _, _ -> Error(err)
      }
  }
}

fn invoke_unary_once(
  client: StreamingRpcClient,
  m: Method(req, res),
  request_value: req,
  call_opts: CallOptions,
) -> Result(res, RpcError) {
  let meta = method.unary_metadata(m)
  let result_cell =
    sys.cell_new(Error(rpc_error.new(rpc_error.Internal, "not executed")))

  let run_fn = fn(icall: ClientInterceptCall) -> Result(Nil, RpcError) {
    let req_bytes =
      bit_array.from_string(serializer.to_dense_json_code(
        m.request_serializer,
        request_value,
      ))
    let out_codec = resolve_outbound_codec(client, call_opts)
    use req_frame <- result.try(framing.encode_message_frame(
      req_bytes,
      out_codec,
      client.options.min_compression_bytes,
      client.options.max_send_message_bytes,
    ))
    use #(handle, resp_headers, _in_codec) <- result.try(open_rpc_stream(
      client,
      meta,
      icall,
      call_opts,
      out_codec,
      False,
    ))
    ffi_stream_send_data(handle, req_frame, True)

    // Link parent cancellation
    link_parent_cancel(call_opts.parent_context, handle)

    use #(final_headers, messages, final_trailers) <- result.try(
      read_all_stream_messages(
        client,
        handle,
        resp_headers,
        icall.deadline_epoch_ms,
        call_opts,
      ),
    )
    case messages {
      [first_bytes, ..] ->
        case
          serializer.from_bytes_with_options(
            m.response_serializer,
            first_bytes,
            keep_unrecognized_values: client.options.keep_unrecognized_values,
            max_nesting_depth: -1,
          )
        {
          Ok(val) -> {
            sys.cell_set(result_cell, Ok(val))
            Ok(Nil)
          }
          Error(e) ->
            Error(
              rpc_error.new(
                rpc_error.DataLoss,
                "Failed to decode response for " <> m.name <> ": " <> e,
              )
              |> rpc_error.with_headers(final_headers)
              |> rpc_error.with_trailers(final_trailers),
            )
        }
      [] ->
        Error(
          rpc_error.new(
            rpc_error.Internal,
            "Server returned empty response for unary method " <> m.name,
          )
          |> rpc_error.with_headers(final_headers)
          |> rpc_error.with_trailers(final_trailers),
        )
    }
  }

  use Nil <- result.try(run_client_interceptors(client, meta, call_opts, run_fn))
  sys.cell_get(result_cell)
}

// =============================================================================
// 2. Response-Streaming RPC
// =============================================================================

/// Invokes a response-streaming RPC method with default call options.
pub fn invoke_response_stream(
  client: StreamingRpcClient,
  m: ResponseStreamingMethod(req, res),
  request_value: req,
) -> Result(ServerStreamingCall(res), RpcError) {
  invoke_response_stream_with_options(
    client,
    m,
    request_value,
    default_call_options(),
  )
}

/// Invokes a response-streaming RPC method with per-call `CallOptions`.
pub fn invoke_response_stream_with_options(
  client: StreamingRpcClient,
  m: ResponseStreamingMethod(req, res),
  request_value: req,
  call_opts: CallOptions,
) -> Result(ServerStreamingCall(res), RpcError) {
  let meta = method.response_streaming_metadata(m)
  let call_cell = sys.cell_new(None)

  let run_fn = fn(icall: ClientInterceptCall) -> Result(Nil, RpcError) {
    let req_bytes =
      bit_array.from_string(serializer.to_dense_json_code(
        m.request_serializer,
        request_value,
      ))
    let out_codec = resolve_outbound_codec(client, call_opts)
    use req_frame <- result.try(framing.encode_message_frame(
      req_bytes,
      out_codec,
      client.options.min_compression_bytes,
      client.options.max_send_message_bytes,
    ))
    use #(handle, _init_headers, _in_codec) <- result.try(open_rpc_stream(
      client,
      meta,
      icall,
      call_opts,
      out_codec,
      False,
    ))
    ffi_stream_send_data(handle, req_frame, True)
    link_parent_cancel(call_opts.parent_context, handle)

    let s_call =
      make_server_streaming_call(
        client,
        handle,
        m.response_serializer,
        icall.deadline_epoch_ms,
        call_opts,
      )
    sys.cell_set(call_cell, Some(s_call))
    Ok(Nil)
  }

  use Nil <- result.try(run_client_interceptors(client, meta, call_opts, run_fn))
  case sys.cell_get(call_cell) {
    Some(c) -> Ok(c)
    None ->
      Error(rpc_error.new(rpc_error.Internal, "Interceptor did not call next"))
  }
}

// =============================================================================
// 3. Request-Streaming RPC (List convenience + imperative ClientWritableCall)
// =============================================================================

/// Invokes a request-streaming RPC by sending all items in `requests` and
/// returning the server's single response.
pub fn invoke_request_stream(
  client: StreamingRpcClient,
  m: RequestStreamingMethod(req, res),
  requests: List(req),
) -> Result(res, RpcError) {
  invoke_request_stream_with_options(
    client,
    m,
    requests,
    default_call_options(),
  )
}

/// Invokes a request-streaming RPC with `CallOptions`, sending all items in
/// `requests`.
pub fn invoke_request_stream_with_options(
  client: StreamingRpcClient,
  m: RequestStreamingMethod(req, res),
  requests: List(req),
  call_opts: CallOptions,
) -> Result(res, RpcError) {
  use call <- result.try(open_client_stream_with_options(client, m, call_opts))
  use Nil <- result.try(
    list.try_each(requests, fn(item) { stream.write_request(call, item) }),
  )
  use Nil <- result.try(stream.end_requests(call))
  stream.await_response(call)
}

/// Opens an imperative push-based request-streaming call (`ClientWritableCall`).
pub fn open_client_stream(
  client: StreamingRpcClient,
  m: RequestStreamingMethod(req, res),
) -> Result(ClientWritableCall(req, res), RpcError) {
  open_client_stream_with_options(client, m, default_call_options())
}

/// Opens an imperative push-based request-streaming call (`ClientWritableCall`)
/// with custom `CallOptions`.
pub fn open_client_stream_with_options(
  client: StreamingRpcClient,
  m: RequestStreamingMethod(req, res),
  call_opts: CallOptions,
) -> Result(ClientWritableCall(req, res), RpcError) {
  let meta = method.request_streaming_metadata(m)
  let call_cell = sys.cell_new(None)

  let run_fn = fn(icall: ClientInterceptCall) -> Result(Nil, RpcError) {
    let out_codec = resolve_outbound_codec(client, call_opts)
    use #(handle, _init_headers, _in_codec) <- result.try(open_rpc_stream(
      client,
      meta,
      icall,
      call_opts,
      out_codec,
      False,
    ))
    link_parent_cancel(call_opts.parent_context, handle)

    let headers_cell = sys.cell_new(headers.empty())
    let trailers_cell = sys.cell_new(headers.empty())

    let write_fn = fn(val: req) {
      let raw =
        bit_array.from_string(serializer.to_dense_json_code(
          m.request_serializer,
          val,
        ))
      use frame <- result.try(framing.encode_message_frame(
        raw,
        out_codec,
        client.options.min_compression_bytes,
        client.options.max_send_message_bytes,
      ))
      ffi_stream_send_data(handle, frame, False)
      Ok(Nil)
    }

    let end_fn = fn() {
      ffi_stream_send_data(handle, <<>>, True)
      Ok(Nil)
    }

    let response_fn = fn() {
      use #(final_headers, messages, final_trailers) <- result.try(
        read_all_stream_messages(
          client,
          handle,
          headers.empty(),
          icall.deadline_epoch_ms,
          call_opts,
        ),
      )
      sys.cell_set(headers_cell, final_headers)
      sys.cell_set(trailers_cell, final_trailers)
      case messages {
        [first_bytes, ..] ->
          serializer.from_bytes_with_options(
            m.response_serializer,
            first_bytes,
            keep_unrecognized_values: client.options.keep_unrecognized_values,
            max_nesting_depth: -1,
          )
          |> result.map_error(fn(e) {
            rpc_error.new(
              rpc_error.DataLoss,
              "Failed to decode response for " <> m.name <> ": " <> e,
            )
            |> rpc_error.with_headers(final_headers)
            |> rpc_error.with_trailers(final_trailers)
          })
        [] ->
          Error(
            rpc_error.new(
              rpc_error.Internal,
              "Server returned empty response for request-streaming method "
                <> m.name,
            )
            |> rpc_error.with_headers(final_headers)
            |> rpc_error.with_trailers(final_trailers),
          )
      }
    }

    let c_call =
      stream.new_client_writable_call(
        write_fn,
        end_fn,
        response_fn,
        fn() { sys.cell_get(headers_cell) },
        fn() { sys.cell_get(trailers_cell) },
        fn() { ffi_stream_reset(handle) },
      )
    sys.cell_set(call_cell, Some(c_call))
    Ok(Nil)
  }

  use Nil <- result.try(run_client_interceptors(client, meta, call_opts, run_fn))
  case sys.cell_get(call_cell) {
    Some(c) -> Ok(c)
    None ->
      Error(rpc_error.new(rpc_error.Internal, "Interceptor did not call next"))
  }
}

// =============================================================================
// 4. Bidirectional-Streaming RPC
// =============================================================================

/// Opens a full-duplex bidirectional-streaming call (`BidiDuplexCall`).
pub fn open_bidi_stream(
  client: StreamingRpcClient,
  m: BidiStreamingMethod(req, res),
) -> Result(BidiDuplexCall(req, res), RpcError) {
  open_bidi_stream_with_options(client, m, default_call_options())
}

/// Opens a full-duplex bidirectional-streaming call (`BidiDuplexCall`) with
/// custom `CallOptions`.
pub fn open_bidi_stream_with_options(
  client: StreamingRpcClient,
  m: BidiStreamingMethod(req, res),
  call_opts: CallOptions,
) -> Result(BidiDuplexCall(req, res), RpcError) {
  let meta = method.bidi_streaming_metadata(m)
  let call_cell = sys.cell_new(None)

  let run_fn = fn(icall: ClientInterceptCall) -> Result(Nil, RpcError) {
    let out_codec = resolve_outbound_codec(client, call_opts)
    use #(handle, _init_headers, _in_codec) <- result.try(open_rpc_stream(
      client,
      meta,
      icall,
      call_opts,
      out_codec,
      False,
    ))
    link_parent_cancel(call_opts.parent_context, handle)

    let s_call =
      make_server_streaming_call(
        client,
        handle,
        m.response_serializer,
        icall.deadline_epoch_ms,
        call_opts,
      )

    let write_fn = fn(val: req) {
      let raw =
        bit_array.from_string(serializer.to_dense_json_code(
          m.request_serializer,
          val,
        ))
      use frame <- result.try(framing.encode_message_frame(
        raw,
        out_codec,
        client.options.min_compression_bytes,
        client.options.max_send_message_bytes,
      ))
      ffi_stream_send_data(handle, frame, False)
      Ok(Nil)
    }

    let end_fn = fn() {
      ffi_stream_send_data(handle, <<>>, True)
      Ok(Nil)
    }

    let b_call =
      stream.new_bidi_duplex_call(
        write_fn,
        end_fn,
        fn() { stream.next_response(s_call) },
        fn() { stream.server_stream_headers(s_call) },
        fn() { stream.server_stream_trailers(s_call) },
        fn() { stream.cancel_server_stream(s_call) },
      )
    sys.cell_set(call_cell, Some(b_call))
    Ok(Nil)
  }

  use Nil <- result.try(run_client_interceptors(client, meta, call_opts, run_fn))
  case sys.cell_get(call_cell) {
    Some(c) -> Ok(c)
    None ->
      Error(rpc_error.new(rpc_error.Internal, "Interceptor did not call next"))
  }
}

// =============================================================================
// Built-in Health Checking
// =============================================================================

/// Calls the server's built-in `skir.health.Check` method (`-1`) for
/// `service_name` (pass `""` for overall server health).
pub fn check_health(
  client: StreamingRpcClient,
  service_name: String,
) -> Result(ServingStatus, RpcError) {
  check_health_with_options(client, service_name, default_call_options())
}

/// Calls `skir.health.Check` with custom `CallOptions`.
pub fn check_health_with_options(
  client: StreamingRpcClient,
  service_name: String,
  call_opts: CallOptions,
) -> Result(ServingStatus, RpcError) {
  use status_str <- result.try(invoke_remote_with_options(
    client,
    health.health_check_method(),
    service_name,
    call_opts,
  ))
  Ok(health.serving_status_from_string(status_str))
}

/// Opens a streaming `skir.health.Watch` (`-2`) call returning live
/// `ServingStatus` updates.
pub fn watch_health(
  client: StreamingRpcClient,
  service_name: String,
) -> Result(ServerStreamingCall(ServingStatus), RpcError) {
  watch_health_with_options(client, service_name, default_call_options())
}

/// Opens a streaming `skir.health.Watch` call with custom `CallOptions`.
pub fn watch_health_with_options(
  client: StreamingRpcClient,
  service_name: String,
  call_opts: CallOptions,
) -> Result(ServerStreamingCall(ServingStatus), RpcError) {
  use raw_call <- result.try(invoke_response_stream_with_options(
    client,
    health.health_watch_method(),
    service_name,
    call_opts,
  ))
  Ok(
    stream.new_server_streaming_call(
      fn() {
        case stream.next_response(raw_call) {
          Ok(Some(s)) -> Ok(Some(health.serving_status_from_string(s)))
          Ok(None) -> Ok(None)
          Error(e) -> Error(e)
        }
      },
      fn() { stream.cancel_server_stream(raw_call) },
      fn() { stream.server_stream_headers(raw_call) },
      fn() { stream.server_stream_trailers(raw_call) },
    ),
  )
}

// =============================================================================
// Internal: Stream Reader State Machine (Shared by all 4 modes)
// =============================================================================

type ReaderState {
  ReaderState(
    headers_received: Bool,
    http_status: Int,
    resp_headers: Headers,
    resp_trailers: Headers,
    decoder: framing.FrameDecoder,
    pending_messages: List(BitArray),
    eos_received: Bool,
    eos_envelope: Option(framing.EndOfStreamEnvelope),
    done: Bool,
  )
}

fn make_server_streaming_call(
  client: StreamingRpcClient,
  handle: ClientStreamHandle,
  response_serializer: Serializer(res),
  deadline_opt: Option(Int),
  call_opts: CallOptions,
) -> ServerStreamingCall(res) {
  let init_state =
    ReaderState(
      headers_received: False,
      http_status: 200,
      resp_headers: headers.empty(),
      resp_trailers: headers.empty(),
      decoder: framing.new_decoder(
        client.options.max_receive_message_bytes,
        None,
      ),
      pending_messages: [],
      eos_received: False,
      eos_envelope: None,
      done: False,
    )
  let state_cell = sys.cell_new(init_state)

  let next_fn = fn() -> Result(Option(res), RpcError) {
    case
      read_next_raw_message(client, handle, state_cell, deadline_opt, call_opts)
    {
      Ok(None) -> Ok(None)
      Error(e) -> Error(e)
      Ok(Some(bytes)) -> {
        let st = sys.cell_get(state_cell)
        serializer.from_bytes_with_options(
          response_serializer,
          bytes,
          keep_unrecognized_values: client.options.keep_unrecognized_values,
          max_nesting_depth: -1,
        )
        |> result.map(Some)
        |> result.map_error(fn(e) {
          rpc_error.new(
            rpc_error.DataLoss,
            "Failed to decode stream response: " <> e,
          )
          |> rpc_error.with_headers(st.resp_headers)
          |> rpc_error.with_trailers(st.resp_trailers)
        })
      }
    }
  }

  stream.new_server_streaming_call(
    next_fn,
    fn() { ffi_stream_reset(handle) },
    fn() { sys.cell_get(state_cell).resp_headers },
    fn() { sys.cell_get(state_cell).resp_trailers },
  )
}

fn read_all_stream_messages(
  client: StreamingRpcClient,
  handle: ClientStreamHandle,
  _init_headers: Headers,
  deadline_opt: Option(Int),
  call_opts: CallOptions,
) -> Result(#(Headers, List(BitArray), Headers), RpcError) {
  let init_state =
    ReaderState(
      headers_received: False,
      http_status: 200,
      resp_headers: headers.empty(),
      resp_trailers: headers.empty(),
      decoder: framing.new_decoder(
        client.options.max_receive_message_bytes,
        None,
      ),
      pending_messages: [],
      eos_received: False,
      eos_envelope: None,
      done: False,
    )
  let state_cell = sys.cell_new(init_state)
  collect_raw_loop(client, handle, state_cell, deadline_opt, call_opts, [])
}

fn collect_raw_loop(
  client: StreamingRpcClient,
  handle: ClientStreamHandle,
  state_cell: Cell(ReaderState),
  deadline_opt: Option(Int),
  call_opts: CallOptions,
  acc: List(BitArray),
) -> Result(#(Headers, List(BitArray), Headers), RpcError) {
  case
    read_next_raw_message(client, handle, state_cell, deadline_opt, call_opts)
  {
    Ok(Some(msg)) ->
      collect_raw_loop(client, handle, state_cell, deadline_opt, call_opts, [
        msg,
        ..acc
      ])
    Ok(None) -> {
      let st = sys.cell_get(state_cell)
      Ok(#(st.resp_headers, list.reverse(acc), st.resp_trailers))
    }
    Error(err) -> Error(err)
  }
}

fn read_next_raw_message(
  client: StreamingRpcClient,
  handle: ClientStreamHandle,
  state_cell: Cell(ReaderState),
  deadline_opt: Option(Int),
  call_opts: CallOptions,
) -> Result(Option(BitArray), RpcError) {
  let st = sys.cell_get(state_cell)
  case st.pending_messages {
    [first, ..rest] -> {
      sys.cell_set(state_cell, ReaderState(..st, pending_messages: rest))
      Ok(Some(first))
    }
    [] ->
      case st.done {
        True -> finalize_reader_state(st)
        False -> {
          // Check parent cancellation & deadline
          let parent_cancelled = case call_opts.parent_context {
            Some(p) -> sys.cancel_is_cancelled(p.cancel_token)
            None -> False
          }
          case parent_cancelled {
            True -> {
              ffi_stream_reset(handle)
              Error(rpc_error.new(
                rpc_error.Cancelled,
                "Parent context cancelled",
              ))
            }
            False -> {
              let wait_ms = case deadline_opt {
                None -> -1
                Some(dl) -> {
                  let rem = dl - timeout.now_ms()
                  case rem <= 0 {
                    True -> 0
                    False -> rem
                  }
                }
              }
              case wait_ms == 0 {
                True -> {
                  ffi_stream_reset(handle)
                  Error(rpc_error.new(
                    rpc_error.DeadlineExceeded,
                    "Deadline exceeded",
                  ))
                }
                False ->
                  case ffi_stream_read_event(handle, wait_ms) {
                    CevTimeout -> {
                      ffi_stream_reset(handle)
                      Error(rpc_error.new(
                        rpc_error.DeadlineExceeded,
                        "Deadline exceeded",
                      ))
                    }
                    CevRst(_code) -> {
                      sys.cell_set(state_cell, ReaderState(..st, done: True))
                      Error(
                        rpc_error.new(
                          rpc_error.Cancelled,
                          "Stream reset by peer",
                        )
                        |> rpc_error.with_headers(st.resp_headers),
                      )
                    }
                    CevConnClosed -> {
                      sys.cell_set(state_cell, ReaderState(..st, done: True))
                      Error(
                        rpc_error.new(
                          rpc_error.Unavailable,
                          "Connection closed before stream completed",
                        )
                        |> rpc_error.with_headers(st.resp_headers),
                      )
                    }
                    CevHeaders(raw_hdrs) -> {
                      let #(http_status, resp_headers) =
                        parse_response_headers(raw_hdrs)
                      case call_opts.on_headers {
                        Some(cb) -> cb(resp_headers)
                        None -> Nil
                      }
                      let codecs = compression.all_codecs(client.options.codecs)
                      let in_codec = case
                        headers.get_first(resp_headers, "skir-encoding")
                      {
                        Ok(enc) ->
                          case string.lowercase(string.trim(enc)) {
                            "" | "identity" -> None
                            name ->
                              compression.find_codec(codecs, name)
                              |> option.from_result()
                          }
                        Error(_) -> None
                      }
                      let dec =
                        framing.new_decoder(
                          client.options.max_receive_message_bytes,
                          in_codec,
                        )
                      sys.cell_set(
                        state_cell,
                        ReaderState(
                          ..st,
                          headers_received: True,
                          http_status: http_status,
                          resp_headers: resp_headers,
                          decoder: dec,
                        ),
                      )
                      read_next_raw_message(
                        client,
                        handle,
                        state_cell,
                        deadline_opt,
                        call_opts,
                      )
                    }
                    CevTrailers(raw_trls) -> {
                      let trls = headers.from_list(raw_trls)
                      let merged = headers.merged_with(st.resp_trailers, trls)
                      sys.cell_set(
                        state_cell,
                        ReaderState(..st, resp_trailers: merged),
                      )
                      read_next_raw_message(
                        client,
                        handle,
                        state_cell,
                        deadline_opt,
                        call_opts,
                      )
                    }
                    CevData(chunk) ->
                      case framing.decode_chunk(st.decoder, chunk) {
                        Error(err) -> {
                          ffi_stream_reset(handle)
                          sys.cell_set(
                            state_cell,
                            ReaderState(..st, done: True),
                          )
                          Error(
                            err
                            |> rpc_error.with_headers(st.resp_headers)
                            |> rpc_error.with_trailers(st.resp_trailers),
                          )
                        }
                        Ok(#(frames, next_dec)) -> {
                          let #(msgs, eos_opt) = split_decoded_frames(frames)
                          let #(eos_rec, eos_env, new_trailers) = case eos_opt {
                            None -> #(
                              st.eos_received,
                              st.eos_envelope,
                              st.resp_trailers,
                            )
                            Some(env) -> {
                              let merged_t =
                                headers.merged_with(
                                  st.resp_trailers,
                                  env.trailers,
                                )
                              #(True, Some(env), merged_t)
                            }
                          }
                          sys.cell_set(
                            state_cell,
                            ReaderState(
                              ..st,
                              decoder: next_dec,
                              pending_messages: list.append(
                                st.pending_messages,
                                msgs,
                              ),
                              eos_received: eos_rec,
                              eos_envelope: eos_env,
                              resp_trailers: new_trailers,
                            ),
                          )
                          read_next_raw_message(
                            client,
                            handle,
                            state_cell,
                            deadline_opt,
                            call_opts,
                          )
                        }
                      }
                    CevEndStream -> {
                      let st1 = ReaderState(..st, done: True)
                      sys.cell_set(state_cell, st1)
                      case call_opts.on_trailers {
                        Some(cb) -> cb(st1.resp_trailers)
                        None -> Nil
                      }
                      case framing.finish_decoder(st1.decoder) {
                        Error(err) ->
                          Error(
                            err
                            |> rpc_error.with_headers(st1.resp_headers)
                            |> rpc_error.with_trailers(st1.resp_trailers),
                          )
                        Ok(Nil) -> finalize_reader_state(st1)
                      }
                    }
                  }
              }
            }
          }
        }
      }
  }
}

fn finalize_reader_state(st: ReaderState) -> Result(Option(BitArray), RpcError) {
  case st.eos_envelope {
    Some(env) ->
      case env.code {
        0 -> Ok(None)
        code_num -> {
          let code =
            rpc_error.from_wire_number(code_num)
            |> result.unwrap(rpc_error.Unknown)
          let msg = option.unwrap(env.message, rpc_error.to_string(code))
          Error(rpc_error.RpcError(
            code: code,
            message: msg,
            headers: st.resp_headers,
            trailers: st.resp_trailers,
            details: env.details,
          ))
        }
      }
    None ->
      // Fallback: check skir-status header or non-200 HTTP status
      case headers.get_first(st.resp_headers, "skir-status") {
        Ok(raw_status) ->
          case string.trim(raw_status) {
            "0" | "ok" -> Ok(None)
            _ -> {
              let code =
                rpc_error.from_string(raw_status)
                |> result.unwrap(rpc_error.from_http_status(st.http_status))
              let msg = case
                headers.get_first(st.resp_headers, "skir-message")
              {
                Ok(enc) -> rpc_error.decode_status_message(enc)
                Error(_) -> rpc_error.to_string(code)
              }
              let details = case
                headers.get_first(st.resp_headers, "skir-error-details-bin")
              {
                Ok(b64) ->
                  rpc_error.unpack_details_base64(b64) |> result.unwrap([])
                Error(_) ->
                  case
                    headers.get_first(
                      st.resp_headers,
                      "skir-status-details-bin",
                    )
                  {
                    Ok(b64) ->
                      rpc_error.unpack_details_base64(b64) |> result.unwrap([])
                    Error(_) -> []
                  }
              }
              Error(rpc_error.RpcError(
                code: code,
                message: msg,
                headers: st.resp_headers,
                trailers: st.resp_trailers,
                details: details,
              ))
            }
          }
        Error(_) ->
          case st.http_status >= 200 && st.http_status < 300 {
            True -> Ok(None)
            False ->
              Error(
                rpc_error.new(
                  rpc_error.from_http_status(st.http_status),
                  "HTTP " <> int.to_string(st.http_status),
                )
                |> rpc_error.with_headers(st.resp_headers)
                |> rpc_error.with_trailers(st.resp_trailers),
              )
          }
      }
  }
}

fn split_decoded_frames(
  frames: List(framing.DecodedFrame),
) -> #(List(BitArray), Option(framing.EndOfStreamEnvelope)) {
  list.fold(frames, #([], None), fn(acc, f) {
    let #(msgs, eos) = acc
    case f {
      framing.MessageFrame(payload) -> #(list.append(msgs, [payload]), eos)
      framing.EndStreamFrame(env) -> #(msgs, Some(env))
    }
  })
}

// =============================================================================
// Internal: Opening Streams, wait_for_ready, Interceptors, LB & DNS
// =============================================================================

fn run_client_interceptors(
  client: StreamingRpcClient,
  meta: MethodMetadata,
  call_opts: CallOptions,
  terminal: fn(ClientInterceptCall) -> Result(Nil, RpcError),
) -> Result(Nil, RpcError) {
  let merged_headers =
    headers.overridden_with(client.options.default_headers, call_opts.headers)
  let deadline = resolve_deadline_ms(client.options, call_opts)
  let initial_call =
    ClientInterceptCall(
      method: meta,
      headers: merged_headers,
      deadline_epoch_ms: deadline,
    )
  run_client_interceptors_loop(
    client.options.interceptors,
    initial_call,
    terminal,
  )
}

fn run_client_interceptors_loop(
  interceptors: List(ClientInterceptor),
  call: ClientInterceptCall,
  terminal: fn(ClientInterceptCall) -> Result(Nil, RpcError),
) -> Result(Nil, RpcError) {
  case interceptors {
    [] -> terminal(call)
    [first, ..rest] ->
      first(call, fn(next_call) {
        run_client_interceptors_loop(rest, next_call, terminal)
      })
  }
}

fn open_rpc_stream(
  client: StreamingRpcClient,
  meta: MethodMetadata,
  icall: ClientInterceptCall,
  call_opts: CallOptions,
  out_codec: CompressionCodec,
  end_stream: Bool,
) -> Result(#(ClientStreamHandle, Headers, Option(CompressionCodec)), RpcError) {
  // Check parent cancellation before starting
  case call_opts.parent_context {
    Some(p) ->
      case sys.cancel_is_cancelled(p.cancel_token) {
        True ->
          Error(rpc_error.new(rpc_error.Cancelled, "Parent context cancelled"))
        False ->
          do_open_rpc_stream(
            client,
            meta,
            icall,
            call_opts,
            out_codec,
            end_stream,
          )
      }
    None ->
      do_open_rpc_stream(client, meta, icall, call_opts, out_codec, end_stream)
  }
}

fn do_open_rpc_stream(
  client: StreamingRpcClient,
  meta: MethodMetadata,
  icall: ClientInterceptCall,
  call_opts: CallOptions,
  out_codec: CompressionCodec,
  end_stream: Bool,
) -> Result(#(ClientStreamHandle, Headers, Option(CompressionCodec)), RpcError) {
  let wait_for_ready =
    option.unwrap(call_opts.wait_for_ready, client.options.wait_for_ready)
  open_with_wait_for_ready(
    client,
    meta,
    icall,
    call_opts,
    out_codec,
    end_stream,
    wait_for_ready,
    25,
  )
}

fn open_with_wait_for_ready(
  client: StreamingRpcClient,
  meta: MethodMetadata,
  icall: ClientInterceptCall,
  call_opts: CallOptions,
  out_codec: CompressionCodec,
  end_stream: Bool,
  wait_for_ready: Bool,
  backoff_ms: Int,
) -> Result(#(ClientStreamHandle, Headers, Option(CompressionCodec)), RpcError) {
  // Check deadline before dialing
  let rem_opt = case icall.deadline_epoch_ms {
    Some(dl) -> Some(dl - timeout.now_ms())
    None -> None
  }
  case rem_opt {
    Some(r) if r <= 0 ->
      Error(rpc_error.new(
        rpc_error.DeadlineExceeded,
        "Deadline exceeded before calling " <> meta.name,
      ))
    _ -> {
      let attempt_res = {
        use ep <- result.try(pick_endpoint(client))
        let h2_headers =
          build_h2_request_headers(
            client,
            ep,
            meta,
            icall.headers,
            out_codec,
            rem_opt,
          )
        case
          ffi_pool_open_stream(
            client.pool,
            ep.scheme,
            ep.host,
            ep.port,
            h2_headers,
            end_stream,
          )
        {
          Ok(handle) -> Ok(#(handle, headers.empty(), None))
          Error(reason) -> Error(rpc_error.new(rpc_error.Unavailable, reason))
        }
      }

      case attempt_res {
        Ok(v) -> Ok(v)
        Error(err) ->
          case wait_for_ready {
            False -> Error(err)
            True -> {
              let cancelled = case call_opts.parent_context {
                Some(p) -> sys.cancel_is_cancelled(p.cancel_token)
                None -> False
              }
              case cancelled {
                True ->
                  Error(rpc_error.new(
                    rpc_error.Cancelled,
                    "Cancelled while waiting for server",
                  ))
                False -> {
                  let sleep_time = case icall.deadline_epoch_ms {
                    Some(dl) ->
                      int.min(backoff_ms, int.max(1, dl - timeout.now_ms()))
                    None -> backoff_ms
                  }
                  sys.sleep_ms(sleep_time)
                  open_with_wait_for_ready(
                    client,
                    meta,
                    icall,
                    call_opts,
                    out_codec,
                    end_stream,
                    True,
                    int.min(1000, backoff_ms * 2),
                  )
                }
              }
            }
          }
      }
    }
  }
}

fn build_h2_request_headers(
  client: StreamingRpcClient,
  ep: Endpoint,
  meta: MethodMetadata,
  user_headers: Headers,
  out_codec: CompressionCodec,
  rem_timeout_ms: Option(Int),
) -> List(#(String, String)) {
  let path =
    ep.base_path
    <> "/"
    <> sys.url_encode(meta.name)
    <> ":"
    <> int.to_string(meta.number)
  let authority = ep.host <> ":" <> int.to_string(ep.port)
  let codecs = compression.all_codecs(client.options.codecs)

  let pseudo = [
    #(":method", "POST"),
    #(":scheme", ep.scheme),
    #(":authority", authority),
    #(":path", path),
  ]

  let protocol_hdrs = [
    #("content-type", "application/skir"),
    #("skir-accept-encoding", compression.accept_encoding_header(codecs)),
  ]
  let protocol_hdrs = case string.lowercase(out_codec.name) != "identity" {
    True -> list.append(protocol_hdrs, [#("skir-encoding", out_codec.name)])
    False -> protocol_hdrs
  }
  let protocol_hdrs = case rem_timeout_ms {
    Some(ms) ->
      list.append(protocol_hdrs, [
        #("skir-timeout", timeout.format_timeout_header(ms)),
      ])
    None -> protocol_hdrs
  }

  let filtered_user =
    headers.entries(user_headers)
    |> list.filter(fn(kv) {
      let k = kv.0
      !string.starts_with(k, ":")
      && k != "content-type"
      && k != "skir-encoding"
      && k != "skir-accept-encoding"
      && k != "skir-timeout"
      && k != "host"
    })

  list.flatten([pseudo, protocol_hdrs, filtered_user])
}

fn parse_response_headers(raw: List(#(String, String))) -> #(Int, Headers) {
  let status =
    list.find_map(raw, fn(kv) {
      case kv.0 == ":status" {
        True -> int.parse(kv.1)
        False -> Error(Nil)
      }
    })
    |> result.unwrap(200)
  let regular =
    raw
    |> list.filter(fn(kv) { !string.starts_with(kv.0, ":") })
    |> headers.from_list()
  #(status, regular)
}

fn resolve_outbound_codec(
  client: StreamingRpcClient,
  call_opts: CallOptions,
) -> CompressionCodec {
  let name =
    option.unwrap(
      call_opts.request_compression,
      client.options.request_compression,
    )
  let codecs = compression.all_codecs(client.options.codecs)
  compression.find_codec(codecs, name)
  |> result.unwrap(compression.identity_codec())
}

fn resolve_deadline_ms(
  client_opts: StreamingRpcClientOptions,
  call_opts: CallOptions,
) -> Option(Int) {
  let now = timeout.now_ms()
  let from_timeout = case call_opts.timeout_ms {
    Some(ms) -> Some(now + ms)
    None ->
      case client_opts.default_timeout_ms {
        Some(ms) -> Some(now + ms)
        None -> None
      }
  }
  let from_call_dl = call_opts.deadline_ms
  let from_parent_dl = case call_opts.parent_context {
    Some(p) -> p.deadline_epoch_ms
    None -> None
  }
  min_opt(min_opt(from_timeout, from_call_dl), from_parent_dl)
}

fn min_opt(a: Option(Int), b: Option(Int)) -> Option(Int) {
  case a, b {
    Some(x), Some(y) -> Some(int.min(x, y))
    Some(x), None -> Some(x)
    None, Some(y) -> Some(y)
    None, None -> None
  }
}

fn link_parent_cancel(
  parent_opt: Option(ParentContext),
  handle: ClientStreamHandle,
) -> Nil {
  case parent_opt {
    None -> Nil
    Some(p) ->
      sys.cancel_on_cancel(p.cancel_token, fn() { ffi_stream_reset(handle) })
  }
}

fn compute_backoff_ms(policy: RetryPolicy, attempt: Int) -> Int {
  let exp = pow_float(policy.backoff_multiplier, attempt - 1)
  let raw = int.to_float(policy.initial_backoff_ms) *. exp
  let capped = float.min(raw, int.to_float(policy.max_backoff_ms))
  let jitter_factor =
    1.0 +. { sys.random_float() *. 2.0 -. 1.0 } *. policy.jitter
  int.max(1, float.round(capped *. jitter_factor))
}

fn pow_float(base: Float, exp: Int) -> Float {
  case exp <= 0 {
    True -> 1.0
    False -> base *. pow_float(base, exp - 1)
  }
}

fn pick_endpoint(client: StreamingRpcClient) -> Result(Endpoint, RpcError) {
  let eps = case sys.cell_get(client.endpoints_cell) {
    [] ->
      case client.target {
        StaticTargets(static_eps) -> static_eps
        DnsTarget(scheme, host, port, base_path) ->
          case
            resolve_dns_endpoints(client.options, scheme, host, port, base_path)
          {
            Ok(resolved) -> {
              sys.cell_set(client.endpoints_cell, resolved)
              resolved
            }
            Error(_) -> []
          }
      }
    existing -> existing
  }
  let count = list.length(eps)
  case count {
    0 ->
      Error(rpc_error.new(
        rpc_error.Unavailable,
        "No endpoints available for target",
      ))
    _ ->
      case client.options.load_balancing_policy {
        PickFirst ->
          case eps {
            [first, ..] -> Ok(first)
            [] ->
              Error(rpc_error.new(
                rpc_error.Unavailable,
                "No endpoints available",
              ))
          }
        RoundRobin -> {
          let idx = sys.cell_update(client.rr_index_cell, fn(n) { n + 1 }) - 1
          let pos = idx % count
          case list_at(eps, pos) {
            Ok(ep) -> Ok(ep)
            Error(_) ->
              Error(rpc_error.new(
                rpc_error.Unavailable,
                "No endpoints available",
              ))
          }
        }
      }
  }
}

fn list_at(xs: List(a), idx: Int) -> Result(a, Nil) {
  case xs, idx {
    [], _ -> Error(Nil)
    [x, ..], 0 -> Ok(x)
    [_, ..rest], n -> list_at(rest, n - 1)
  }
}

fn resolve_dns_endpoints(
  options: StreamingRpcClientOptions,
  scheme: String,
  host: String,
  port: Int,
  base_path: String,
) -> Result(List(Endpoint), String) {
  let resolver = case options.dns_resolver {
    Some(f) -> f
    None -> sys.dns_resolve
  }
  use addrs <- result.try(resolver(host))
  Ok(
    list.map(addrs, fn(addr) {
      Endpoint(scheme: scheme, host: addr, port: port, base_path: base_path)
    }),
  )
}

fn parse_target(raw: String) -> Result(TargetConfig, String) {
  case string.starts_with(raw, "dns:///") {
    True -> parse_dns_target("http", string.drop_start(raw, 7))
    False ->
      case string.starts_with(raw, "dns+https:///") {
        True -> parse_dns_target("https", string.drop_start(raw, 13))
        False ->
          case string.starts_with(raw, "dnss:///") {
            True -> parse_dns_target("https", string.drop_start(raw, 8))
            False -> {
              use ep <- result.try(parse_static_endpoint(raw))
              Ok(StaticTargets([ep]))
            }
          }
      }
  }
}

fn parse_dns_target(
  scheme: String,
  rest: String,
) -> Result(TargetConfig, String) {
  let #(host_port, base_path) = case string.split_once(rest, "/") {
    Ok(#(hp, p)) -> #(hp, normalize_base_path("/" <> p))
    Error(_) -> #(rest, "")
  }
  use #(host, port) <- result.try(parse_host_port(host_port, scheme))
  Ok(DnsTarget(scheme: scheme, host: host, port: port, base_path: base_path))
}

fn parse_static_endpoint(raw: String) -> Result(Endpoint, String) {
  case string.contains(raw, "?"), string.contains(raw, "#") {
    True, _ -> Error("target URL must not contain a query string")
    _, True -> Error("target URL must not contain a fragment")
    False, False -> {
      use #(scheme, rest) <- result.try(
        case string.starts_with(raw, "https://") {
          True -> Ok(#("https", string.drop_start(raw, 8)))
          False ->
            case string.starts_with(raw, "http://") {
              True -> Ok(#("http", string.drop_start(raw, 7)))
              False ->
                Error(
                  "unsupported target URL scheme (expected http://, https://, dns:///, or dns+https:///): "
                  <> raw,
                )
            }
        },
      )
      let #(host_port, base_path) = case string.split_once(rest, "/") {
        Ok(#(hp, p)) -> #(hp, normalize_base_path("/" <> p))
        Error(_) -> #(rest, "")
      }
      use #(host, port) <- result.try(parse_host_port(host_port, scheme))
      Ok(Endpoint(scheme: scheme, host: host, port: port, base_path: base_path))
    }
  }
}

fn parse_host_port(
  host_port: String,
  scheme: String,
) -> Result(#(String, Int), String) {
  let default_port = case scheme {
    "https" -> 443
    _ -> 80
  }
  case string.starts_with(host_port, "[") {
    True ->
      case string.split_once(string.drop_start(host_port, 1), "]") {
        Ok(#(ipv6_host, after)) ->
          case after {
            "" -> Ok(#(ipv6_host, default_port))
            ":" <> p_str ->
              int.parse(p_str)
              |> result.map(fn(p) { #(ipv6_host, p) })
              |> result.replace_error("invalid port: " <> p_str)
            _ -> Error("invalid host:port: " <> host_port)
          }
        Error(_) -> Error("unterminated IPv6 host: " <> host_port)
      }
    False ->
      case string.split_once(host_port, ":") {
        Ok(#(h, p_str)) if h != "" ->
          int.parse(p_str)
          |> result.map(fn(p) { #(h, p) })
          |> result.replace_error("invalid port: " <> p_str)
        Error(_) if host_port != "" -> Ok(#(host_port, default_port))
        _ -> Error("missing host in target URL")
      }
  }
}

fn normalize_base_path(path: String) -> String {
  let trimmed = string.trim(path)
  case trimmed {
    "" | "/" -> ""
    p ->
      case string.ends_with(p, "/") {
        True -> string.drop_end(p, 1)
        False -> p
      }
  }
}

// =============================================================================
// FFI Bindings
// =============================================================================

type ClientPoolPid

type ClientStreamHandle

type ClientStreamEvent {
  CevHeaders(List(#(String, String)))
  CevTrailers(List(#(String, String)))
  CevData(BitArray)
  CevEndStream
  CevRst(Int)
  CevConnClosed
  CevTimeout
}

@external(erlang, "skir_rpc_client_ffi", "pool_new")
fn ffi_pool_new(
  max_sessions: Int,
  keepalive_interval_ms: Option(Int),
  keepalive_timeout_ms: Int,
  tls_opt: Option(
    #(Option(String), Option(String), Option(String), Option(String), Bool),
  ),
) -> ClientPoolPid

@external(erlang, "skir_rpc_client_ffi", "pool_connect")
fn ffi_pool_connect(
  pool: ClientPoolPid,
  scheme: String,
  host: String,
  port: Int,
) -> Result(Nil, String)

@external(erlang, "skir_rpc_client_ffi", "pool_open_stream")
fn ffi_pool_open_stream(
  pool: ClientPoolPid,
  scheme: String,
  host: String,
  port: Int,
  headers: List(#(String, String)),
  end_stream: Bool,
) -> Result(ClientStreamHandle, String)

@external(erlang, "skir_rpc_client_ffi", "pool_close")
fn ffi_pool_close(pool: ClientPoolPid) -> Nil

@external(erlang, "skir_rpc_client_ffi", "stream_send_data")
fn ffi_stream_send_data(
  handle: ClientStreamHandle,
  data: BitArray,
  end_stream: Bool,
) -> Nil

@external(erlang, "skir_rpc_client_ffi", "stream_reset")
fn ffi_stream_reset(handle: ClientStreamHandle) -> Nil

@external(erlang, "skir_rpc_client_ffi", "stream_read_event")
fn ffi_stream_read_event(
  handle: ClientStreamHandle,
  timeout_ms: Int,
) -> ClientStreamEvent
