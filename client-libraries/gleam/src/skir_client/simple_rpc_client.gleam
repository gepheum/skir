import gleam/bit_array
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri
import skir_client/headers.{type Headers}
import skir_client/method.{type Method}
import skir_client/rpc_error.{type RpcError}
import skir_client/serializer

/// Configuration options for `SimpleRpcClient`.
pub type SimpleRpcClientOptions {
  SimpleRpcClientOptions(
    /// Default HTTP headers sent with every invocation. Per-call `headers` in
    /// `SimpleCallOptions` override matching header names.
    default_headers: Headers,
    /// Optional default per-call timeout in milliseconds.
    default_timeout_ms: Option(Int),
    /// Whether to keep unrecognized values when deserializing responses.
    /// Defaults to `True`.
    keep_unrecognized_values: Bool,
  )
}

/// Returns the default `SimpleRpcClientOptions`:
/// - `default_headers`: empty
/// - `default_timeout_ms`: `None`
/// - `keep_unrecognized_values`: `True`
pub fn default_options() -> SimpleRpcClientOptions {
  SimpleRpcClientOptions(
    default_headers: headers.empty(),
    default_timeout_ms: None,
    keep_unrecognized_values: True,
  )
}

/// Per-call options for `SimpleRpcClient.invoke_remote_with_options`.
pub type SimpleCallOptions {
  SimpleCallOptions(
    /// Per-call HTTP headers that override matching `default_headers`.
    headers: Headers,
    /// Optional per-call timeout in milliseconds.
    timeout_ms: Option(Int),
    /// Optional absolute deadline as Unix epoch milliseconds.
    deadline_ms: Option(Int),
    /// Optional callback invoked with the server's HTTP response headers.
    on_headers: Option(fn(Headers) -> Nil),
  )
}

/// Returns empty `SimpleCallOptions`.
pub fn default_call_options() -> SimpleCallOptions {
  SimpleCallOptions(
    headers: headers.empty(),
    timeout_ms: None,
    deadline_ms: None,
    on_headers: None,
  )
}

/// Simple HTTP/1.1 SkirRPC client built on Erlang's standard `:httpc` module
/// with zero third-party dependencies.
///
/// Compatible with **both** HTTP/1.1 (`Service`) and HTTP/2 (`RpcServer`)
/// SkirRPC services. For streaming RPCs, HTTP/2 multiplexing, message
/// compression, interceptors, trailing headers, and typed `RpcError` details,
/// use `StreamingRpcClient` in the `skir_rpc` package.
pub opaque type SimpleRpcClient {
  SimpleRpcClient(service_url: String, options: SimpleRpcClientOptions)
}

/// Creates a `SimpleRpcClient` pointing at `service_url` using default options.
///
/// `service_url` must be a valid `http://` or `https://` URL with no query
/// string or fragment (for example `"http://127.0.0.1:8787/myapi"`).
pub fn new(service_url: String) -> Result(SimpleRpcClient, String) {
  new_with_options(service_url, default_options())
}

/// Creates a `SimpleRpcClient` pointing at `service_url` with custom options.
///
/// `service_url` must be a valid `http://` or `https://` URL with no query
/// string or fragment.
pub fn new_with_options(
  service_url: String,
  options: SimpleRpcClientOptions,
) -> Result(SimpleRpcClient, String) {
  case string.contains(service_url, "?"), string.contains(service_url, "#") {
    True, _ -> Error("service URL must not contain a query string")
    _, True -> Error("service URL must not contain a fragment")
    False, False ->
      case uri.parse(service_url) {
        Error(_) -> Error("service URL is not a valid URL: " <> service_url)
        Ok(parsed) ->
          case parsed.scheme, parsed.host {
            Some("http"), Some(h) if h != "" ->
              Ok(SimpleRpcClient(service_url: service_url, options: options))
            Some("https"), Some(h) if h != "" ->
              Ok(SimpleRpcClient(service_url: service_url, options: options))
            _, _ ->
              Error(
                "service URL must use http:// or https:// with a host: "
                <> service_url,
              )
          }
      }
  }
}

/// Invokes a unary `method` on the remote server over HTTP/1.1 `POST` using
/// default call options.
pub fn invoke_remote(
  client: SimpleRpcClient,
  method: Method(req, res),
  request_value: req,
) -> Result(res, RpcError) {
  invoke_remote_with_options(
    client,
    method,
    request_value,
    default_call_options(),
  )
}

/// Invokes a unary `method` on the remote server over HTTP/1.1 `POST` with
/// per-call options (`headers`, `timeout_ms`, `deadline_ms`, `on_headers`).
pub fn invoke_remote_with_options(
  client: SimpleRpcClient,
  method: Method(req, res),
  request_value: req,
  call_options: SimpleCallOptions,
) -> Result(res, RpcError) {
  let effective_timeout = resolve_timeout_ms(client.options, call_options)
  case effective_timeout {
    Some(ms) if ms <= 0 ->
      Error(rpc_error.new(
        rpc_error.DeadlineExceeded,
        "Deadline exceeded before calling " <> method.name,
      ))
    _ -> {
      let request_json =
        serializer.to_dense_json_code(method.request_serializer, request_value)
      let wire_body =
        method.name
        <> ":"
        <> int.to_string(method.number)
        <> "::"
        <> request_json

      let merged_headers =
        headers.overridden_with(
          client.options.default_headers,
          call_options.headers,
        )
      let req_headers = headers.entries(merged_headers)
      let timeout_arg = option.unwrap(effective_timeout, -1)

      case
        ffi_post(
          client.service_url,
          req_headers,
          bit_array.from_string(wire_body),
          timeout_arg,
        )
      {
        Error(FfiTimeout) ->
          Error(rpc_error.new(
            rpc_error.DeadlineExceeded,
            "Deadline exceeded calling " <> method.name,
          ))
        Error(FfiTransport(reason)) ->
          Error(rpc_error.new(
            rpc_error.Unavailable,
            "Transport error calling " <> method.name <> ": " <> reason,
          ))
        Ok(#(status_code, raw_resp_headers, body_bytes)) -> {
          let resp_headers = headers.from_list(raw_resp_headers)
          case call_options.on_headers {
            Some(cb) -> cb(resp_headers)
            None -> Nil
          }
          case status_code >= 200 && status_code < 300 {
            True ->
              serializer.from_bytes_with_options(
                method.response_serializer,
                body_bytes,
                keep_unrecognized_values: client.options.keep_unrecognized_values,
                max_nesting_depth: -1,
              )
              |> result.map_error(fn(e) {
                rpc_error.new(
                  rpc_error.DataLoss,
                  "Failed to decode response for " <> method.name <> ": " <> e,
                )
                |> rpc_error.with_headers(resp_headers)
              })
            False ->
              Error(decode_http_error(status_code, resp_headers, body_bytes))
          }
        }
      }
    }
  }
}

/// Closes the client and releases any associated resources.
pub fn close(_client: SimpleRpcClient) -> Nil {
  Nil
}

fn resolve_timeout_ms(
  client_opts: SimpleRpcClientOptions,
  call_opts: SimpleCallOptions,
) -> Option(Int) {
  let now = ffi_now_ms()
  let from_timeout = case call_opts.timeout_ms {
    Some(ms) -> Some(ms)
    None -> client_opts.default_timeout_ms
  }
  let from_deadline = case call_opts.deadline_ms {
    Some(dl) -> Some(dl - now)
    None -> None
  }
  case from_timeout, from_deadline {
    Some(a), Some(b) -> Some(int.min(a, b))
    Some(a), None -> Some(a)
    None, Some(b) -> Some(b)
    None, None -> None
  }
}

fn decode_http_error(
  status_code: Int,
  resp_headers: Headers,
  body_bytes: BitArray,
) -> RpcError {
  let code = case headers.get_first(resp_headers, "skir-status") {
    Ok(raw_status) ->
      case rpc_error.from_string(raw_status) {
        Ok(c) -> c
        Error(_) -> rpc_error.from_http_status(status_code)
      }
    Error(_) -> rpc_error.from_http_status(status_code)
  }

  let message = case headers.get_first(resp_headers, "skir-message") {
    Ok(encoded) -> rpc_error.decode_status_message(encoded)
    Error(_) -> {
      let is_text = case headers.get_first(resp_headers, "content-type") {
        Ok(ct) -> string.contains(string.lowercase(ct), "text/plain")
        Error(_) -> False
      }
      case is_text {
        True -> bit_array.to_string(body_bytes) |> result.unwrap("")
        False -> "HTTP " <> int.to_string(status_code)
      }
    }
  }

  let details_b64 = case
    headers.get_first(resp_headers, "skir-error-details-bin")
  {
    Ok(v) -> Ok(v)
    Error(_) -> headers.get_first(resp_headers, "skir-status-details-bin")
  }
  let details = case details_b64 {
    Ok(b64) ->
      rpc_error.unpack_details_base64(b64)
      |> result.unwrap([])
    Error(_) -> []
  }

  rpc_error.RpcError(
    code: code,
    message: message,
    headers: resp_headers,
    trailers: headers.empty(),
    details: details,
  )
}

type FfiHttpError {
  FfiTimeout
  FfiTransport(String)
}

@external(erlang, "skir_client_http1_ffi", "post")
fn ffi_post(
  url: String,
  headers: List(#(String, String)),
  body: BitArray,
  timeout_ms: Int,
) -> Result(#(Int, List(#(String, String)), BitArray), FfiHttpError)

@external(erlang, "skir_client_http1_ffi", "now_ms")
fn ffi_now_ms() -> Int
