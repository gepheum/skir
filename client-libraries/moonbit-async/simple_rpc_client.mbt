///|
/// Lightweight HTTP/1.1 unary SkirRPC client compatible with **both** HTTP/1.1
/// (`Service`) and HTTP/2 (`RpcServer`) SkirRPC services.
///
/// Always sends `POST` requests with compact dense JSON bodies and decodes
/// structured SkirRPC error headers (`skir-status`, `skir-message`,
/// `skir-error-details-bin`) into `@client.RpcError`.
///
/// For streaming RPCs (response-streaming, request-streaming, bidirectional),
/// HTTP/2 multiplexing, message compression, interceptors, trailing headers,
/// connection pooling, or `dns:///` load balancing, use `StreamingRpcClient`
/// in `gepheum/skir-rpc`.
pub struct SimpleRpcClient {
  priv service_url : String
  priv default_headers : @client.Headers
  priv keep_unrecognized_values : Bool
  priv default_timeout_ms : Int32?
  priv mut closed : Bool
}

///|
/// Creates a new `SimpleRpcClient` targeting `service_url`.
///
/// `service_url` must be a valid `http://` or `https://` URL with no query
/// string or fragment.
///
/// Parameters:
/// - `default_headers`: Default headers sent on every request (can be
///   overridden per call via `headers` on `invoke_remote`).
/// - `keep_unrecognized_values`: Whether to keep unrecognized values when
///   deserializing responses. Defaults to `true`.
/// - `default_timeout_ms`: Optional default timeout in milliseconds applied
///   when a call does not specify `timeout_ms` or `deadline_ms`.
pub fn SimpleRpcClient::new(
  service_url : String,
  default_headers~ : @client.Headers = @client.Headers::empty(),
  keep_unrecognized_values~ : Bool = true,
  default_timeout_ms? : Int32,
) -> SimpleRpcClient raise @client.RpcError {
  if !(service_url.has_prefix("http://") || service_url.has_prefix("https://")) {
    raise @client.RpcError::new(
      @client.RpcErrorCode::InvalidArgument,
      "service_url must start with http:// or https://",
    )
  }
  if service_url.find("?") is Some(_) || service_url.find("#") is Some(_) {
    raise @client.RpcError::new(
      @client.RpcErrorCode::InvalidArgument,
      "service_url must not contain a query string or fragment",
    )
  }
  {
    service_url,
    default_headers: default_headers.copy(),
    keep_unrecognized_values,
    default_timeout_ms,
    closed: false,
  }
}

///|
/// Marks this client closed. Subsequent `invoke_remote` calls fail with
/// `RpcErrorCode::Cancelled`.
pub fn SimpleRpcClient::close(self : SimpleRpcClient) -> Unit {
  self.closed = true
}

///|
/// Invokes a remote unary SkirRPC method over HTTP/1.1 `POST`.
///
/// Parameters:
/// - `rpc_method`: Unary `Method[Req, Resp]` descriptor.
/// - `request`: Request payload value.
/// - `headers`: Per-call headers overriding `default_headers`.
/// - `timeout_ms`: Optional per-call timeout in milliseconds.
/// - `deadline_ms`: Optional absolute epoch deadline in milliseconds.
/// - `on_headers`: Optional callback invoked with response headers.
pub async fn[Req, Resp] SimpleRpcClient::invoke_remote(
  self : SimpleRpcClient,
  rpc_method : @client.Method[Req, Resp],
  request : Req,
  headers? : @client.Headers,
  timeout_ms? : Int32,
  deadline_ms? : Int64,
  on_headers? : (@client.Headers) -> Unit,
) -> Resp raise @client.RpcError {
  if self.closed {
    raise @client.RpcError::new(
      @client.RpcErrorCode::Cancelled,
      "SimpleRpcClient is closed",
    )
  }

  let effective_timeout_ms : Int32? = compute_effective_timeout_ms(
    self.default_timeout_ms,
    timeout_ms,
    deadline_ms,
  )
  match effective_timeout_ms {
    Some(ms) if ms <= 0 =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::DeadlineExceeded,
        "deadline exceeded before sending request",
      )
    _ => ()
  }

  let request_json = rpc_method.request_serializer.to_dense_json_code(request)
  let wire_body = rpc_method.name +
    ":" +
    rpc_method.number.to_string() +
    "::" +
    request_json

  let merged = match headers {
    Some(per_call) => self.default_headers.overridden_with(per_call)
    None => self.default_headers.copy()
  }
  let http_headers : Array[(@http.CaseInsensitiveString, String)] = []
  for k, values in merged.to_multi_map() {
    let joined = join_header_values(values)
    http_headers.push((@http.CaseInsensitiveString(k), joined))
  }
  http_headers.push(
    (@http.CaseInsensitiveString("Content-Type"), "text/plain; charset=utf-8"),
  )

  let (response, body) = match effective_timeout_ms {
    Some(ms) =>
      @async.with_timeout(ms, () => {
        @http.post(self.service_url, wire_body, headers=Map(http_headers))
      }) catch {
        @async.TimeoutError =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::DeadlineExceeded,
            "request timed out after " + ms.to_string() + "ms",
          )
        err =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Unavailable,
            err.to_string(),
          )
      }
    None =>
      @http.post(self.service_url, wire_body, headers=Map(http_headers)) catch {
        err =>
          raise @client.RpcError::new(
            @client.RpcErrorCode::Unavailable,
            err.to_string(),
          )
      }
  }

  let resp_headers = @client.Headers::empty()
  for k, v in response.headers {
    resp_headers.append(k.to_string(), v)
  }
  match on_headers {
    Some(cb) => cb(resp_headers)
    None => ()
  }

  let body_text = body.text() catch {
    err =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::DataLoss,
        "failed to read response body: " + err.to_string(),
      )
  }

  if response.code < 200 || response.code >= 300 {
    raise decode_http_rpc_error(response.code, resp_headers, body_text)
  }

  let unrecognized_values = if self.keep_unrecognized_values {
    @client.UnrecognizedValues::Keep
  } else {
    @client.UnrecognizedValues::Drop
  }
  match
    rpc_method.response_serializer.from_json_code(
      body_text,
      unrecognized_values~,
    ) {
    Ok(resp) => resp
    Err(e) =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::Internal,
        "failed to decode response: " + e,
        headers=resp_headers,
      )
  }
}

///|
fn compute_effective_timeout_ms(
  default_timeout_ms : Int32?,
  timeout_ms : Int32?,
  deadline_ms : Int64?,
) -> Int32? {
  let mut result : Int32? = match timeout_ms {
    Some(ms) => Some(ms)
    None => default_timeout_ms
  }
  match deadline_ms {
    Some(dl) => {
      let remaining = dl - @async.now()
      let remaining_i32 = if remaining > 2_147_483_647L {
        2_147_483_647
      } else if remaining < -2_147_483_648L {
        -2_147_483_648
      } else {
        remaining.to_int()
      }
      result = match result {
        Some(existing) =>
          if remaining_i32 < existing {
            Some(remaining_i32)
          } else {
            Some(existing)
          }
        None => Some(remaining_i32)
      }
    }
    None => ()
  }
  result
}

///|
fn join_header_values(values : Array[String]) -> String {
  if values.length() == 1 {
    return values[0]
  }
  let sb = StringBuilder()
  for i, v in values {
    if i > 0 {
      sb.write_string(", ")
    }
    sb.write_string(v)
  }
  sb.to_string()
}

///|
fn decode_http_rpc_error(
  http_status : Int32,
  resp_headers : @client.Headers,
  body_text : String,
) -> @client.RpcError {
  let code = match resp_headers.get_first("skir-status") {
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

  let message = match resp_headers.get_first("skir-message") {
    Some(enc) => @client.percent_decode_rpc_message(enc)
    None => body_text
  }

  let details = match resp_headers.get_first("skir-error-details-bin") {
    Some(b64) => @client.decode_error_details_base64(b64)
    None =>
      match resp_headers.get_first("skir-status-details-bin") {
        Some(b64) => @client.decode_error_details_base64(b64)
        None => []
      }
  }

  @client.RpcError::new(code, message, headers=resp_headers, details~)
}
