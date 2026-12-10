///|
/// Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an
/// existing HTTP/1.1 server, router, or serverless handler.
///
/// For a standalone HTTP/2 + streaming server (supporting unary,
/// response-streaming, request-streaming, and bidirectional streaming), see
/// `RpcServer` in `gepheum/skir-rpc`.
///
/// ## Handling Request Metadata
///
/// The `Meta` type parameter passes per-request context (headers, auth info,
/// trace IDs, etc.) into every method handler:
/// - **Approach 1 (Framework request/headers directly):** Use your HTTP
///   framework's request or headers type as `Meta` when you want handlers to
///   read arbitrary headers directly.
/// - **Approach 2 (Decoupled domain metadata):** Extract a small custom struct
///   (e.g. `AuthInfo`) in your HTTP handler before calling `handle_request`,
///   decoupling method implementations from the HTTP layer for straightforward
///   unit testing. Handlers can raise `@client.RpcError` (e.g.
///   `Unauthenticated`, `InvalidArgument`, `NotFound`) to return structured
///   HTTP status codes and Skir error headers.
///
/// ## Embedded `Service` (`skir-client-async`) vs Standalone `RpcServer` (`skir-rpc`)
///
/// - **Use `Service` (`gepheum/skir-client-async`)** when you want a
///   framework-agnostic unary JSON dispatcher mounted inside an existing
///   HTTP/1.1 server or router.
/// - **Use `RpcServer` (`gepheum/skir-rpc`)** when you want a standalone
///   single-port HTTP/2 + HTTP/1.1 server with all 4 streaming RPC modes,
///   compression, deadlines, cancellation, interceptors, health checking, and
///   full backward compatibility with `SimpleRpcClient` and Skir Studio.
pub struct Service[Meta] {
  priv unrecognized_values : @client.UnrecognizedValues
  priv max_nesting_depth : Int32
  priv can_send_unknown_error_message : (MethodErrorInfo[Meta]) -> Bool
  priv error_logger : (MethodErrorInfo[Meta]) -> Unit
  priv studio_app_js_url : String
  priv expose_schema : Bool
  priv by_num : @hashmap.HashMap[Int32, MethodEntry[Meta]]
  priv by_name : @hashmap.HashMap[String, Int32]
}

///|
/// Handles a single incoming request body and returns a `RawResponse`.
///
/// The `body` parameter must match the HTTP method:
/// - for `POST` requests, pass the raw HTTP request body text;
/// - for `GET` requests, pass the percent-decoded query fragment obtained via
///   `get_percent_decoded_query_from_url(request.path)`.
///
/// Forward `response.headers` along with `Content-Type: response.content_type`
/// so structured SkirRPC error headers (`skir-status`, `skir-message`,
/// `skir-error-details-bin`) are preserved for `SimpleRpcClient`.
pub async fn[Meta] Service::handle_request(
  self : Service[Meta],
  body : String,
  meta : Meta,
) -> RawResponse {
  match body {
    "" | "studio" => {
      if !self.expose_schema {
        return raw_not_found("not found")
      }
      return serve_studio(self.studio_app_js_url)
    }
    "list" => {
      if !self.expose_schema {
        return raw_not_found("not found")
      }
      return self.serve_list()
    }
    _ => ()
  }

  if body.has_prefix("{") ||
    body.has_prefix(" ") ||
    body.has_prefix("\n") ||
    body.has_prefix("\t") {
    self.handle_json_request(body, meta)
  } else {
    self.handle_colon_request(body, meta)
  }
}

///|
/// Raw HTTP-like response returned by `Service::handle_request`.
pub(all) struct RawResponse {
  data : String
  status_code : Int32
  status_text : String
  content_type : String
  /// Additional HTTP response headers (including `skir-status`, `skir-message`,
  /// `skir-error-details-bin`, and any custom headers from `RpcError`).
  headers : @client.Headers
}

///|
/// HTTP status codes used by legacy `ServiceError`.
#derive(Eq, Hash, Debug)
pub(all) enum HttpErrorCode {
  Code_400_BadRequest
  Code_401_Unauthorized
  Code_402_PaymentRequired
  Code_403_Forbidden
  Code_404_NotFound
  Code_405_MethodNotAllowed
  Code_406_NotAcceptable
  Code_407_ProxyAuthenticationRequired
  Code_408_RequestTimeout
  Code_409_Conflict
  Code_410_Gone
  Code_411_LengthRequired
  Code_412_PreconditionFailed
  Code_413_ContentTooLarge
  Code_414_UriTooLong
  Code_415_UnsupportedMediaType
  Code_416_RangeNotSatisfiable
  Code_417_ExpectationFailed
  Code_418_ImATeapot
  Code_421_MisdirectedRequest
  Code_422_UnprocessableContent
  Code_423_Locked
  Code_424_FailedDependency
  Code_425_TooEarly
  Code_426_UpgradeRequired
  Code_428_PreconditionRequired
  Code_429_TooManyRequests
  Code_431_RequestHeaderFieldsTooLarge
  Code_451_UnavailableForLegalReasons
  Code_500_InternalServerError
  Code_501_NotImplemented
  Code_502_BadGateway
  Code_503_ServiceUnavailable
  Code_504_GatewayTimeout
  Code_505_HttpVersionNotSupported
  Code_506_VariantAlsoNegotiates
  Code_507_InsufficientStorage
  Code_508_LoopDetected
  Code_510_NotExtended
  Code_511_NetworkAuthenticationRequired
}

///|
/// Converts a status enum value to its integer HTTP code.
pub fn HttpErrorCode::as_int(self : HttpErrorCode) -> Int32 {
  match self {
    Code_400_BadRequest => 400
    Code_401_Unauthorized => 401
    Code_402_PaymentRequired => 402
    Code_403_Forbidden => 403
    Code_404_NotFound => 404
    Code_405_MethodNotAllowed => 405
    Code_406_NotAcceptable => 406
    Code_407_ProxyAuthenticationRequired => 407
    Code_408_RequestTimeout => 408
    Code_409_Conflict => 409
    Code_410_Gone => 410
    Code_411_LengthRequired => 411
    Code_412_PreconditionFailed => 412
    Code_413_ContentTooLarge => 413
    Code_414_UriTooLong => 414
    Code_415_UnsupportedMediaType => 415
    Code_416_RangeNotSatisfiable => 416
    Code_417_ExpectationFailed => 417
    Code_418_ImATeapot => 418
    Code_421_MisdirectedRequest => 421
    Code_422_UnprocessableContent => 422
    Code_423_Locked => 423
    Code_424_FailedDependency => 424
    Code_425_TooEarly => 425
    Code_426_UpgradeRequired => 426
    Code_428_PreconditionRequired => 428
    Code_429_TooManyRequests => 429
    Code_431_RequestHeaderFieldsTooLarge => 431
    Code_451_UnavailableForLegalReasons => 451
    Code_500_InternalServerError => 500
    Code_501_NotImplemented => 501
    Code_502_BadGateway => 502
    Code_503_ServiceUnavailable => 503
    Code_504_GatewayTimeout => 504
    Code_505_HttpVersionNotSupported => 505
    Code_506_VariantAlsoNegotiates => 506
    Code_507_InsufficientStorage => 507
    Code_508_LoopDetected => 508
    Code_510_NotExtended => 510
    Code_511_NetworkAuthenticationRequired => 511
  }
}

///|
/// Legacy error returned by method implementations.
///
/// Prefer raising `@client.RpcError` with `MethodEntry::rpc` for structured
/// status codes, headers, and typed error details.
#deprecated("Use @client.RpcError with MethodEntry::rpc instead")
pub(all) struct ServiceError {
  message : String
  status_code : HttpErrorCode?
}

///|
/// Builds a legacy `ServiceError`.
#deprecated("Use @client.RpcError::new instead")
pub fn ServiceError::new(
  message : String,
  status_code~ : HttpErrorCode? = None,
) -> ServiceError {
  { status_code, message, }
}

///|
/// Context passed to error hooks configured in `Service::new`.
pub(all) struct MethodErrorInfo[Meta] {
  error_message : String
  method_name : String
  status_code : HttpErrorCode?
  request_meta : Meta
}

///|
enum InvocationOutcome {
  Success(String)
  LegacyError(ServiceError)
  StructuredError(@client.RpcError)
  UnknownError(String)
}

///|
/// Precompiled method entry consumed by `Service::new`.
///
/// Create entries with `MethodEntry::rpc` (recommended, using `@client.RpcError`)
/// or the legacy `MethodEntry::new` (using `ServiceError`).
pub struct MethodEntry[Meta] {
  priv name : String
  priv number : Int32
  priv doc : String
  priv request_type_descriptor_json : Json
  priv response_type_descriptor_json : Json
  priv invoke : async (String, @client.UnrecognizedValues, Int32, Bool, Meta) -> InvocationOutcome
}

///|
/// Creates a method entry backed by an async handler that returns `Resp` and
/// may raise `@client.RpcError` (or any other `Error`).
///
/// - Raised `@client.RpcError` values are never masked: they are mapped to
///   their canonical HTTP status code and include `skir-status`,
///   percent-encoded `skir-message`, `skir-error-details-bin` (when details
///   are attached), and any custom headers from the error.
/// - Any other raised `Error` is treated as an unexpected `500 Internal Server
///   Error`, governed by `can_send_unknown_error_message`.
pub fn[Req, Resp, Meta] MethodEntry::rpc(
  rpc_method : @client.Method[Req, Resp],
  impl_fn : async (Req, Meta) -> Resp,
) -> MethodEntry[Meta] {
  let req_serializer = rpc_method.request_serializer
  let resp_serializer = rpc_method.response_serializer
  {
    name: rpc_method.name,
    number: rpc_method.number,
    doc: rpc_method.doc,
    request_type_descriptor_json: req_serializer.type_descriptor().as_json(),
    response_type_descriptor_json: resp_serializer.type_descriptor().as_json(),
    invoke: (
      request_json,
      unrecognized_values,
      max_nesting_depth,
      readable,
      meta,
    ) => {
      let req = match
        req_serializer.from_json_code(
          request_json,
          unrecognized_values~,
          max_nesting_depth~,
        ) {
        Ok(v) => v
        Err(e) =>
          return LegacyError({
            message: "bad request: can't parse JSON: " + e,
            status_code: Some(HttpErrorCode::Code_400_BadRequest),
          })
      }

      let resp = impl_fn(req, meta) catch {
        @client.RpcError(..) as rpc_err => return StructuredError(rpc_err)
        err => return UnknownError(err.to_string())
      }
      let response_json = if readable {
        resp_serializer.to_readable_json(resp).stringify()
      } else {
        resp_serializer.to_dense_json_code(resp)
      }
      Success(response_json)
    },
  }
}

///|
/// Creates a method entry using the legacy `Result[Resp, ServiceError]` handler
/// signature.
///
/// Prefer `MethodEntry::rpc` with `@client.RpcError` for new code.
pub fn[Req, Resp, Meta] MethodEntry::new(
  rpc_method : @client.Method[Req, Resp],
  impl_fn : async (Req, Meta) -> Result[Resp, ServiceError],
) -> MethodEntry[Meta] {
  let req_serializer = rpc_method.request_serializer
  let resp_serializer = rpc_method.response_serializer
  {
    name: rpc_method.name,
    number: rpc_method.number,
    doc: rpc_method.doc,
    request_type_descriptor_json: req_serializer.type_descriptor().as_json(),
    response_type_descriptor_json: resp_serializer.type_descriptor().as_json(),
    invoke: (
      request_json,
      unrecognized_values,
      max_nesting_depth,
      readable,
      meta,
    ) => {
      let req = match
        req_serializer.from_json_code(
          request_json,
          unrecognized_values~,
          max_nesting_depth~,
        ) {
        Ok(v) => v
        Err(e) =>
          return LegacyError({
            message: "bad request: can't parse JSON: " + e,
            status_code: Some(HttpErrorCode::Code_400_BadRequest),
          })
      }

      let res = impl_fn(req, meta) catch {
        @client.RpcError(..) as rpc_err => return StructuredError(rpc_err)
        err => return UnknownError(err.to_string())
      }
      match res {
        Ok(resp) => {
          let response_json = if readable {
            resp_serializer.to_readable_json(resp).stringify()
          } else {
            resp_serializer.to_dense_json_code(resp)
          }
          Success(response_json)
        }
        Err(service_err) => LegacyError(service_err)
      }
    },
  }
}

///|
/// Builds a `Service` from method entries and runtime hooks.
///
/// Parameters:
/// - `methods`: registered unary RPC methods (required).
/// - `keep_unrecognized_values`: Whether to keep unrecognized fields/variants
///   when deserializing incoming requests. Defaults to `false`.
///
///   **WARNING:** Only enable this for data from trusted sources. Malicious
///   actors could inject fields with IDs not yet defined in your schema. If
///   you preserve this data and later define those IDs in a future schema
///   version, the injected data could be deserialized as valid fields, leading
///   to security vulnerabilities or data corruption.
/// - `unrecognized_values`: Legacy enum form of `keep_unrecognized_values`
///   (defaults to `Drop`). If either `keep_unrecognized_values = true` or
///   `unrecognized_values = Keep` is passed, unrecognized values are preserved.
/// - `max_nesting_depth`: Maximum allowed container nesting depth when
///   deserializing incoming request payloads. Setting a non-negative limit
///   protects the server from denial-of-service attacks (such as stack
///   overflow) caused by maliciously crafted, deeply nested JSON payloads.
///   Requests exceeding this limit are rejected with HTTP 400 before recursive
///   parsing occurs. Negative values disable the check. Defaults to `128`.
/// - `can_send_unknown_error_message`: decides whether unknown/internal error
///   details can be sent back to clients (default: `_ => false`). Never masks
///   explicit `@client.RpcError` values.
/// - `error_logger`: receives method error context for logging/observability.
/// - `studio_app_js_url`: JS bundle URL used by the built-in `"studio"`
///   endpoint. Only used when `expose_schema` is `true` (the default).
/// - `expose_schema`: Whether to expose the service's method signatures and
///   schema via the `"list"` endpoint and the `"studio"` (or empty query) Skir
///   Studio web UI. When `false`, requests to `"list"`, `"studio"`, or an empty
///   query return HTTP 404 (`"not found"`), while normal RPC calls continue to
///   work. Defaults to `true`.
pub fn[Meta] Service::new(
  methods : Array[MethodEntry[Meta]],
  keep_unrecognized_values~ : Bool = false,
  unrecognized_values~ : @client.UnrecognizedValues = @client.UnrecognizedValues::Drop,
  max_nesting_depth~ : Int32 = 128,
  can_send_unknown_error_message~ : (MethodErrorInfo[Meta]) -> Bool = _ => false,
  error_logger~ : (MethodErrorInfo[Meta]) -> Unit = info => {
    println(
      "skir: error in method \"" +
      info.method_name +
      "\": " +
      info.error_message,
    )
  },
  studio_app_js_url~ : String = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
  expose_schema~ : Bool = true,
) -> Result[Service[Meta], String] {
  let effective_unrecognized = if keep_unrecognized_values {
    @client.UnrecognizedValues::Keep
  } else {
    unrecognized_values
  }
  let by_num = @hashmap.HashMap([], capacity=methods.length())
  let by_name = @hashmap.HashMap([], capacity=methods.length())
  for _, entry in methods {
    if by_num.contains(entry.number) {
      return Err(
        "skir: method number " +
        entry.number.to_string() +
        " already registered",
      )
    }
    by_name.set(entry.name, entry.number)
    by_num.set(entry.number, entry)
  }

  Ok({
    unrecognized_values: effective_unrecognized,
    max_nesting_depth,
    can_send_unknown_error_message,
    error_logger,
    studio_app_js_url,
    expose_schema,
    by_num,
    by_name,
  })
}

///|
fn[Meta] Service::serve_list(self : Service[Meta]) -> RawResponse {
  let methods : Array[Json] = []
  for _, entry in self.by_num {
    let fields : Array[(String, Json)] = [
      ("method", ToJson::to_json(entry.name)),
      ("number", ToJson::to_json(entry.number)),
      ("request", entry.request_type_descriptor_json),
      ("response", entry.response_type_descriptor_json),
    ]
    if entry.doc != "" {
      fields.push(("doc", ToJson::to_json(entry.doc)))
    }
    methods.push(Json::object(Map(fields)))
  }
  raw_ok_json(
    Json::object(Map([("methods", ToJson::to_json(methods))])).stringify(
      indent=2,
    ),
  )
}

///|
async fn[Meta] Service::handle_json_request(
  self : Service[Meta],
  body : String,
  meta : Meta,
) -> RawResponse {
  if self.max_nesting_depth >= 0 {
    match check_json_nesting_depth(body, self.max_nesting_depth + 1) {
      Err(e) => return raw_bad_request("bad request: " + e)
      Ok(_) => ()
    }
  }
  let root = @json.parse(body) catch {
    _ => return raw_bad_request("bad request: invalid JSON")
  }

  let obj = match root {
    Json::Object(v) => v
    _ => return raw_bad_request("bad request: expected JSON object")
  }

  let entry = match obj.get("method") {
    Some(Json::Number(n, ..)) => {
      let number = n.to_int()
      match self.by_num.get(number) {
        Some(e) => e
        None =>
          return raw_bad_request(
            "bad request: method not found: " + number.to_string(),
          )
      }
    }
    Some(Json::String(name)) =>
      match self.by_name.get(name) {
        Some(number) =>
          match self.by_num.get(number) {
            Some(e) => e
            None =>
              return raw_bad_request("bad request: method index out of sync")
          }
        None => return raw_bad_request("bad request: method not found: " + name)
      }
    Some(_) =>
      return raw_bad_request(
        "bad request: 'method' field must be a string or integer",
      )
    None =>
      return raw_bad_request("bad request: missing 'method' field in JSON")
  }

  let request_val = match obj.get("request") {
    Some(v) => v
    None =>
      return raw_bad_request("bad request: missing 'request' field in JSON")
  }

  self.invoke_entry(
    entry,
    request_val.stringify(),
    self.unrecognized_values,
    true,
    meta,
  )
}

///|
async fn[Meta] Service::handle_colon_request(
  self : Service[Meta],
  body : String,
  meta : Meta,
) -> RawResponse {
  let chunks = body.split(":").collect()
  if chunks.length() < 4 {
    return raw_bad_request("bad request: invalid request format")
  }

  let name_str = chunks[0].to_owned()
  let number_str = chunks[1].to_owned()
  let format = chunks[2].to_owned()

  let request_builder = StringBuilder()
  for i in 3..<chunks.length() {
    if i > 3 {
      request_builder.write_char(':')
    }
    request_builder.write_string(chunks[i].to_owned())
  }
  let request_json = if request_builder.is_empty() {
    "{}"
  } else {
    request_builder.to_string()
  }

  let entry = if number_str == "" {
    match self.by_name.get(name_str) {
      Some(number) =>
        match self.by_num.get(number) {
          Some(e) => e
          None =>
            return raw_bad_request("bad request: method index out of sync")
        }
      None =>
        return raw_bad_request("bad request: method not found: " + name_str)
    }
  } else {
    let number = @string.parse_int(number_str) catch {
      _ => return raw_bad_request("bad request: can't parse method number")
    }
    match self.by_num.get(number) {
      Some(e) => e
      None =>
        return raw_bad_request(
          "bad request: method not found: " +
          name_str +
          "; number: " +
          number.to_string(),
        )
    }
  }

  self.invoke_entry(
    entry,
    request_json,
    self.unrecognized_values,
    format == "readable",
    meta,
  )
}

///|
async fn[Meta] Service::invoke_entry(
  self : Service[Meta],
  entry : MethodEntry[Meta],
  request_json : String,
  unrecognized_values : @client.UnrecognizedValues,
  readable : Bool,
  meta : Meta,
) -> RawResponse {
  match
    (entry.invoke)(
      request_json,
      unrecognized_values,
      self.max_nesting_depth,
      readable,
      meta,
    ) {
    Success(response_json) => raw_ok_json(response_json)
    StructuredError(rpc_err) => {
      let code = rpc_err.code()
      let http_status = code.to_http_status()
      let msg = rpc_err.message()
      let info : MethodErrorInfo[Meta] = {
        error_message: msg,
        method_name: entry.name,
        status_code: http_status_to_error_code(http_status),
        request_meta: meta,
      }
      (self.error_logger)(info)
      let headers = rpc_err.headers().copy()
      headers.set("skir-status", code.wire_number().to_string())
      if msg != "" {
        headers.set("skir-message", @client.percent_encode_rpc_message(msg))
      }
      let details = rpc_err.raw_details()
      if !details.is_empty() {
        headers.set(
          "skir-error-details-bin",
          @client.encode_error_details_base64(details),
        )
      }
      {
        data: msg,
        status_code: http_status,
        status_text: http_status_int_text(http_status),
        content_type: "text/plain; charset=utf-8",
        headers,
      }
    }
    LegacyError(service_error) =>
      match service_error.status_code {
        Some(status_code) => {
          let msg = if service_error.message == "" {
            http_status_text(status_code)
          } else {
            service_error.message
          }
          let info : MethodErrorInfo[Meta] = {
            error_message: msg,
            method_name: entry.name,
            status_code: Some(status_code),
            request_meta: meta,
          }
          (self.error_logger)(info)
          raw_server_error(msg, status_code)
        }
        None => {
          let info : MethodErrorInfo[Meta] = {
            error_message: service_error.message,
            method_name: entry.name,
            status_code: None,
            request_meta: meta,
          }
          let can_send = (self.can_send_unknown_error_message)(info)
          (self.error_logger)(info)
          let msg = if can_send {
            if service_error.message == "" {
              "server error"
            } else {
              "server error: " + service_error.message
            }
          } else {
            "server error"
          }
          raw_server_error(msg, HttpErrorCode::Code_500_InternalServerError)
        }
      }
    UnknownError(err_msg) => {
      let info : MethodErrorInfo[Meta] = {
        error_message: err_msg,
        method_name: entry.name,
        status_code: None,
        request_meta: meta,
      }
      let can_send = (self.can_send_unknown_error_message)(info)
      (self.error_logger)(info)
      let msg = if can_send {
        if err_msg == "" {
          "server error"
        } else {
          "server error: " + err_msg
        }
      } else {
        "server error"
      }
      raw_server_error(msg, HttpErrorCode::Code_500_InternalServerError)
    }
  }
}

///|
fn raw_ok_json(data : String) -> RawResponse {
  {
    data,
    status_code: 200,
    status_text: "OK",
    content_type: "application/json",
    headers: @client.Headers::empty(),
  }
}

///|
fn raw_ok_html(data : String) -> RawResponse {
  {
    data,
    status_code: 200,
    status_text: "OK",
    content_type: "text/html; charset=utf-8",
    headers: @client.Headers::empty(),
  }
}

///|
fn raw_bad_request(msg : String) -> RawResponse {
  {
    data: msg,
    status_code: 400,
    status_text: "Bad Request",
    content_type: "text/plain; charset=utf-8",
    headers: @client.Headers::empty(),
  }
}

///|
fn raw_not_found(msg : String) -> RawResponse {
  {
    data: msg,
    status_code: 404,
    status_text: "Not Found",
    content_type: "text/plain; charset=utf-8",
    headers: @client.Headers::empty(),
  }
}

///|
fn raw_server_error(msg : String, status_code : HttpErrorCode) -> RawResponse {
  {
    data: msg,
    status_code: status_code.as_int(),
    status_text: http_status_text(status_code),
    content_type: "text/plain; charset=utf-8",
    headers: @client.Headers::empty(),
  }
}

///|
fn serve_studio(js_url : String) -> RawResponse {
  raw_ok_html(studio_html(js_url))
}

///|
fn studio_html(js_url : String) -> String {
  let safe = html_escape_attr(js_url)
  "<!DOCTYPE html><html><head><meta charset=\"utf-8\" />" +
  "<title>RPC Studio</title>" +
  "<script src=\"" +
  safe +
  "\"></script></head><body style=\"margin: 0; padding: 0;\">" +
  "<skir-studio-app></skir-studio-app></body></html>"
}

///|
fn html_escape_attr(s : String) -> String {
  s
  .replace_all(old="&", new="&amp;")
  .replace_all(old="\"", new="&#34;")
  .replace_all(old="<", new="&lt;")
  .replace_all(old=">", new="&gt;")
}

///|
/// Extracts the query section from a URL path and percent-decodes it.
///
/// Returns `""` if the URL has no `?query` section.
pub fn get_percent_decoded_query_from_url(path : String) -> String {
  let i = match path.find("?") {
    Some(v) => v
    None => return ""
  }
  let raw = path[i + 1:]
  percent_decode(raw)
}

///|
fn percent_decode(input : StringView) -> String {
  let bytes = @utf8.encode(input.to_owned())
  let out : Array[Byte] = []
  let mut i = 0
  while i < bytes.length() {
    let c = bytes[i]
    if c == b'%' && i + 2 < bytes.length() {
      match (hex_value(bytes[i + 1]), hex_value(bytes[i + 2])) {
        (Some(hi), Some(lo)) => {
          out.push((hi * 16 + lo).to_byte())
          i = i + 3
        }
        _ => {
          out.push(c)
          i = i + 1
        }
      }
    } else {
      out.push(c)
      i = i + 1
    }
  }
  @utf8.decode(Bytes::from_array(out)[:]) catch {
    _ => input.to_owned()
  }
}

///|
fn hex_value(b : Byte) -> Int32? {
  if b >= b'0' && b <= b'9' {
    Some((b - b'0').to_int())
  } else if b >= b'a' && b <= b'f' {
    Some(10 + (b - b'a').to_int())
  } else if b >= b'A' && b <= b'F' {
    Some(10 + (b - b'A').to_int())
  } else {
    None
  }
}

///|
fn http_status_to_error_code(status : Int32) -> HttpErrorCode? {
  match status {
    400 => Some(Code_400_BadRequest)
    401 => Some(Code_401_Unauthorized)
    403 => Some(Code_403_Forbidden)
    404 => Some(Code_404_NotFound)
    408 => Some(Code_408_RequestTimeout)
    409 => Some(Code_409_Conflict)
    412 => Some(Code_412_PreconditionFailed)
    416 => Some(Code_416_RangeNotSatisfiable)
    422 => Some(Code_422_UnprocessableContent)
    429 => Some(Code_429_TooManyRequests)
    500 => Some(Code_500_InternalServerError)
    501 => Some(Code_501_NotImplemented)
    502 => Some(Code_502_BadGateway)
    503 => Some(Code_503_ServiceUnavailable)
    504 => Some(Code_504_GatewayTimeout)
    _ => None
  }
}

///|
fn http_status_int_text(status : Int32) -> String {
  match status {
    200 => "OK"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    408 => "Request Timeout"
    409 => "Conflict"
    429 => "Too Many Requests"
    499 => "Client Closed Request"
    500 => "Internal Server Error"
    501 => "Not Implemented"
    502 => "Bad Gateway"
    503 => "Service Unavailable"
    504 => "Gateway Timeout"
    _ => "Error"
  }
}

///|
fn http_status_text(code : HttpErrorCode) -> String {
  match code {
    Code_400_BadRequest => "Bad Request"
    Code_401_Unauthorized => "Unauthorized"
    Code_402_PaymentRequired => "Payment Required"
    Code_403_Forbidden => "Forbidden"
    Code_404_NotFound => "Not Found"
    Code_405_MethodNotAllowed => "Method Not Allowed"
    Code_406_NotAcceptable => "Not Acceptable"
    Code_407_ProxyAuthenticationRequired => "Proxy Authentication Required"
    Code_408_RequestTimeout => "Request Timeout"
    Code_409_Conflict => "Conflict"
    Code_410_Gone => "Gone"
    Code_411_LengthRequired => "Length Required"
    Code_412_PreconditionFailed => "Precondition Failed"
    Code_413_ContentTooLarge => "Content Too Large"
    Code_414_UriTooLong => "URI Too Long"
    Code_415_UnsupportedMediaType => "Unsupported Media Type"
    Code_416_RangeNotSatisfiable => "Range Not Satisfiable"
    Code_417_ExpectationFailed => "Expectation Failed"
    Code_418_ImATeapot => "I'm a Teapot"
    Code_421_MisdirectedRequest => "Misdirected Request"
    Code_422_UnprocessableContent => "Unprocessable Content"
    Code_423_Locked => "Locked"
    Code_424_FailedDependency => "Failed Dependency"
    Code_425_TooEarly => "Too Early"
    Code_426_UpgradeRequired => "Upgrade Required"
    Code_428_PreconditionRequired => "Precondition Required"
    Code_429_TooManyRequests => "Too Many Requests"
    Code_431_RequestHeaderFieldsTooLarge => "Request Header Fields Too Large"
    Code_451_UnavailableForLegalReasons => "Unavailable For Legal Reasons"
    Code_500_InternalServerError => "Internal Server Error"
    Code_501_NotImplemented => "Not Implemented"
    Code_502_BadGateway => "Bad Gateway"
    Code_503_ServiceUnavailable => "Service Unavailable"
    Code_504_GatewayTimeout => "Gateway Timeout"
    Code_505_HttpVersionNotSupported => "HTTP Version Not Supported"
    Code_506_VariantAlsoNegotiates => "Variant Also Negotiates"
    Code_507_InsufficientStorage => "Insufficient Storage"
    Code_508_LoopDetected => "Loop Detected"
    Code_510_NotExtended => "Not Extended"
    Code_511_NetworkAuthenticationRequired => "Network Authentication Required"
  }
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
