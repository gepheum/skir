import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import skir_client/internal/depth_utils
import skir_client/internal/json_utils
import skir_client/method.{type Method}
import skir_client/rpc_error.{type RpcError}
import skir_client/serializer
import skir_client/type_descriptor

// =============================================================================
// ServiceError
// =============================================================================

/// A controlled error that is sent back to the caller as a non-2xx HTTP
/// response.  Use this in your method implementations to signal expected
/// failures (e.g. "not found", "permission denied").
pub type HttpErrorCode {
  E400xBadRequest
  E401xUnauthorized
  E402xPaymentRequired
  E403xForbidden
  E404xNotFound
  E405xMethodNotAllowed
  E406xNotAcceptable
  E407xProxyAuthenticationRequired
  E408xRequestTimeout
  E409xConflict
  E410xGone
  E411xLengthRequired
  E412xPreconditionFailed
  E413xContentTooLarge
  E414xUriTooLong
  E415xUnsupportedMediaType
  E416xRangeNotSatisfiable
  E417xExpectationFailed
  E418xImATeapot
  E421xMisdirectedRequest
  E422xUnprocessableContent
  E423xLocked
  E424xFailedDependency
  E425xTooEarly
  E426xUpgradeRequired
  E428xPreconditionRequired
  E429xTooManyRequests
  E431xRequestHeaderFieldsTooLarge
  E451xUnavailableForLegalReasons
  E500xInternalServerError
  E501xNotImplemented
  E502xBadGateway
  E503xServiceUnavailable
  E504xGatewayTimeout
  E505xHttpVersionNotSupported
  E506xVariantAlsoNegotiates
  E507xInsufficientStorage
  E508xLoopDetected
  E510xNotExtended
  E511xNetworkAuthenticationRequired
}

pub type ServiceError {
  /// A controlled error with an explicit HTTP status code and message.
  /// Use this to signal expected failures (e.g. not found, permission denied).
  ServiceError(status: HttpErrorCode, message: String)
  /// An unexpected internal error. The message is only forwarded to the client
  /// if can_send_unknown_error_message is enabled on the service.
  UnknownError(message: String)
}

// =============================================================================
// RawResponse
// =============================================================================

/// The return value of handle_request.
///
/// Write these fields directly to your HTTP framework response.
pub type RawResponse {
  RawResponse(status_code: Int, content_type: String, data: String)
}

// =============================================================================
// ErrorInfo
// =============================================================================

/// Context passed to service hooks when a method returns an error.
pub type ServiceErrorInfo(req_meta, state) {
  ErrorInfo(
    error: ServiceError,
    message: String,
    method_name: String,
    req_meta: req_meta,
    /// Application state
    state: state,
  )
}

// =============================================================================
// Internal: type-erased method
// =============================================================================

type HandlerError {
  LegacyServiceError(ServiceError)
  CanonicalRpcError(RpcError)
}

type RequestInput {
  JsonDynamic(dynamic.Dynamic)
  JsonCode(String)
}

type InvokeFn(req_meta, state, message) =
  fn(RequestInput, Bool, Int, Bool, req_meta, state) ->
    #(Result(String, HandlerError), req_meta, message)

type ErasedMethod(req_meta, state, message) {
  ErasedMethod(
    name: String,
    number: Int,
    doc: String,
    request_type_descriptor_json: String,
    response_type_descriptor_json: String,
    invoke: InvokeFn(req_meta, state, message),
  )
}

fn make_erased_method(
  method: Method(req, resp),
  empty_message: message,
  handler: fn(req, req_meta, state) ->
    #(Result(resp, ServiceError), req_meta, message),
) -> ErasedMethod(req_meta, state, message) {
  let request_td_json =
    method.request_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()
  let response_td_json =
    method.response_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()

  let invoke = fn(
    request_input,
    keep_bool,
    max_nesting_depth,
    readable,
    req_meta,
    state,
  ) {
    let decoded = case request_input {
      JsonDynamic(request_dynamic) ->
        decode.run(
          request_dynamic,
          serializer.json_decoder_with_options(
            method.request_serializer,
            keep_unrecognized_values: keep_bool,
          ),
        )
        |> result.map_error(json_utils.decode_errors_to_string)
      JsonCode(request_json) ->
        serializer.from_json_code_with_options(
          method.request_serializer,
          request_json,
          keep_unrecognized_values: keep_bool,
          max_nesting_depth: max_nesting_depth,
        )
    }
    case decoded {
      Error(err_msg) -> #(
        Error(
          LegacyServiceError(ServiceError(
            status: E400xBadRequest,
            message: "bad request: " <> err_msg,
          )),
        ),
        req_meta,
        empty_message,
      )
      Ok(req) ->
        case handler(req, req_meta, state) {
          #(Error(e), new_req_meta, new_state) -> #(
            Error(LegacyServiceError(e)),
            new_req_meta,
            new_state,
          )
          #(Ok(response_value), new_req_meta, new_state) -> {
            let json_str = case readable {
              True ->
                serializer.to_readable_json_code(
                  method.response_serializer,
                  response_value,
                )
              False ->
                serializer.to_dense_json_code(
                  method.response_serializer,
                  response_value,
                )
            }
            #(Ok(json_str), new_req_meta, new_state)
          }
        }
    }
  }

  ErasedMethod(
    name: method.name,
    number: method.number,
    doc: method.doc,
    request_type_descriptor_json: request_td_json,
    response_type_descriptor_json: response_td_json,
    invoke: invoke,
  )
}

fn make_erased_rpc_method(
  method: Method(req, resp),
  empty_message: message,
  handler: fn(req, req_meta, state) ->
    #(Result(resp, RpcError), req_meta, message),
) -> ErasedMethod(req_meta, state, message) {
  let request_td_json =
    method.request_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()
  let response_td_json =
    method.response_serializer
    |> serializer.type_descriptor()
    |> type_descriptor.type_descriptor_to_json()

  let invoke = fn(
    request_input,
    keep_bool,
    max_nesting_depth,
    readable,
    req_meta,
    state,
  ) {
    let decoded = case request_input {
      JsonDynamic(request_dynamic) ->
        decode.run(
          request_dynamic,
          serializer.json_decoder_with_options(
            method.request_serializer,
            keep_unrecognized_values: keep_bool,
          ),
        )
        |> result.map_error(json_utils.decode_errors_to_string)
      JsonCode(request_json) ->
        serializer.from_json_code_with_options(
          method.request_serializer,
          request_json,
          keep_unrecognized_values: keep_bool,
          max_nesting_depth: max_nesting_depth,
        )
    }
    case decoded {
      Error(err_msg) -> #(
        Error(
          CanonicalRpcError(rpc_error.new(
            rpc_error.InvalidArgument,
            "bad request: " <> err_msg,
          )),
        ),
        req_meta,
        empty_message,
      )
      Ok(req) ->
        case handler(req, req_meta, state) {
          #(Error(e), new_req_meta, new_state) -> #(
            Error(CanonicalRpcError(e)),
            new_req_meta,
            new_state,
          )
          #(Ok(response_value), new_req_meta, new_state) -> {
            let json_str = case readable {
              True ->
                serializer.to_readable_json_code(
                  method.response_serializer,
                  response_value,
                )
              False ->
                serializer.to_dense_json_code(
                  method.response_serializer,
                  response_value,
                )
            }
            #(Ok(json_str), new_req_meta, new_state)
          }
        }
    }
  }

  ErasedMethod(
    name: method.name,
    number: method.number,
    doc: method.doc,
    request_type_descriptor_json: request_td_json,
    response_type_descriptor_json: response_td_json,
    invoke: invoke,
  )
}

// =============================================================================
// Service
// =============================================================================

/// Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an
/// existing HTTP/1.1 server, router, or serverless handler (for example Mist
/// or Wisp). For a standalone HTTP/2 + streaming server, see `RpcServer` in
/// the `skir_rpc` package.
///
/// ## Handling Request Metadata
///
/// The `req_meta` type parameter lets you pass per-request context (such as
/// authentication or HTTP headers) into your method handlers:
///
/// - **Approach 1 (Direct framework request / headers):** Use your HTTP
///   framework's request or headers type directly as `req_meta`.
/// - **Approach 2 (Custom metadata type — recommended):** Define a small
///   application-specific `RequestMeta` record (e.g. `AuthContext(user_id)`)
///   constructed in your HTTP handler before calling `handle_request`. This
///   decouples your RPC handlers from the HTTP framework and makes unit
///   testing trivial. Return `Error(rpc_error.new(...))` via `add_rpc_method`
///   to signal canonical RPC errors.
///
/// ## Embedded `Service` (`skir_client`) vs Standalone `RpcServer` (`skir_rpc`)
///
/// - Use **`Service`** when you want to mount unary JSON SkirRPC endpoints
///   inside an existing HTTP/1.1 web application with zero extra dependencies.
/// - Use **`RpcServer`** (`skir_rpc`) when you want a standalone single-port
///   HTTP/2 + HTTP/1.1 server with all 4 RPC streaming modes, compression,
///   interceptors, deadlines, trailing headers, TLS/mTLS, and built-in health
///   checking.
///
/// Type parameters:
/// - `req_meta`: per-request metadata supplied by your HTTP handler
/// - `state`: application state
/// - `message`: application state update, returned by `handle_request`
///
/// Example setup:
/// ```gleam
/// service.new(empty_message: option.None)
/// |> service.add_rpc_method(user_out.get_user_method(), get_user)
/// |> service.add_rpc_method(user_out.add_user_method(), add_user)
/// ```
pub opaque type Service(req_meta, state, message) {
  Service(
    keep_unrecognized: Bool,
    max_nesting_depth: Int,
    can_send_unknown_error_message: fn(ServiceErrorInfo(req_meta, state)) ->
      Bool,
    error_logger: fn(ServiceErrorInfo(req_meta, state)) -> Nil,
    empty_message: message,
    studio_url: String,
    expose_schema: Bool,
    by_number: Dict(Int, ErasedMethod(req_meta, state, message)),
    by_name: Dict(String, ErasedMethod(req_meta, state, message)),
  )
}

// =============================================================================
// Service setup
// =============================================================================

/// Creates a new service.
///
/// Default behavior:
/// - unrecognized values when deserializing requests are dropped.
/// - unknown error messages are not exposed to clients.
/// - errors are not logged.
///
/// `empty_message` is returned by `handle_request` when no method-produced
/// message is available (for example `"list"`, `"studio"`, malformed input
/// or unknown method).
pub fn new(
  empty_message empty_message: message,
) -> Service(req_meta, state, message) {
  Service(
    keep_unrecognized: False,
    max_nesting_depth: 128,
    can_send_unknown_error_message: fn(_info) { False },
    error_logger: noop_error_logger,
    empty_message: empty_message,
    studio_url: default_studio_url,
    expose_schema: True,
    by_number: dict.new(),
    by_name: dict.new(),
  )
}

/// Registers one method implementation.
///
/// Your `handler` receives the deserialized request, request metadata, and
/// application state, and returns:
/// - `Ok(response)` for success
/// - `Error(ServiceError(...))` for controlled HTTP errors
/// - a message which will be returned by `handle_request` and can be used to
///     update the application state.
pub fn add_method(
  service: Service(req_meta, state, message),
  method: Method(req, resp),
  handler: fn(req, req_meta, state) ->
    #(Result(resp, ServiceError), req_meta, message),
) -> Service(req_meta, state, message) {
  let erased = make_erased_method(method, service.empty_message, handler)
  Service(
    ..service,
    by_number: dict.insert(service.by_number, erased.number, erased),
    by_name: dict.insert(service.by_name, erased.name, erased),
  )
}

/// Registers one method implementation returning canonical `RpcError` values.
///
/// Your `handler` receives the deserialized request, request metadata, and
/// application state, and returns:
/// - `Ok(response)` for success
/// - `Error(RpcError)` for canonical SkirRPC errors (mapped to HTTP status
///   via `rpc_error.to_http_status`, never masked by
///   `can_send_unknown_error_message`)
/// - a message which will be returned by `handle_request` and can be used to
///   update the application state.
pub fn add_rpc_method(
  service: Service(req_meta, state, message),
  method: Method(req, resp),
  handler: fn(req, req_meta, state) ->
    #(Result(resp, RpcError), req_meta, message),
) -> Service(req_meta, state, message) {
  let erased = make_erased_rpc_method(method, service.empty_message, handler)
  Service(
    ..service,
    by_number: dict.insert(service.by_number, erased.number, erased),
    by_name: dict.insert(service.by_name, erased.name, erased),
  )
}

/// Controls whether unknown request fields are preserved while decoding.
/// Defaults to `False`.
///
/// **WARNING:** Only enable this for data from trusted sources. Malicious
/// actors could inject fields with IDs not yet defined in your schema. If you
/// preserve this data and later define those IDs in a future schema version,
/// the injected data could be deserialized as valid fields, leading to
/// security vulnerabilities or data corruption.
pub fn set_keep_unrecognized_values(
  service: Service(req_meta, state, message),
  keep: Bool,
) -> Service(req_meta, state, message) {
  Service(..service, keep_unrecognized: keep)
}

/// Sets the maximum allowed container nesting depth when deserializing incoming
/// request payloads.
///
/// Setting a non-negative limit protects the server from denial-of-service
/// attacks (such as stack exhaustion) caused by maliciously crafted, deeply
/// nested JSON payloads. Requests exceeding this limit are rejected with HTTP
/// 400 before recursive parsing occurs.
///
/// Negative values disable the check. Defaults to `128`.
pub fn set_max_nesting_depth(
  service: Service(req_meta, state, message),
  max_nesting_depth: Int,
) -> Service(req_meta, state, message) {
  Service(..service, max_nesting_depth: max_nesting_depth)
}

/// Decides whether unknown internal error messages may be sent to clients.
///
/// The safe default is `False`. Expose messages only when you are sure they do
/// not leak sensitive information.
pub fn set_can_send_unknown_error_message(
  service: Service(req_meta, state, message),
  can_send: fn(ServiceErrorInfo(req_meta, state)) -> Bool,
) -> Service(req_meta, state, message) {
  Service(..service, can_send_unknown_error_message: can_send)
}

/// Sets a callback invoked whenever a method returns an error.
/// for logging the error.
pub fn set_error_logger(
  service: Service(req_meta, state, message),
  logger: fn(ServiceErrorInfo(req_meta, state)) -> Nil,
) -> Service(req_meta, state, message) {
  Service(..service, error_logger: logger)
}

/// Sets the JavaScript URL used by the built-in `"studio"` endpoint.
///
/// Only used when `expose_schema` is `True` (the default).
pub fn set_studio_app_js_url(
  service: Service(req_meta, state, message),
  url: String,
) -> Service(req_meta, state, message) {
  Service(..service, studio_url: url)
}

/// Controls whether to expose the service's method signatures and schema via
/// the `"list"` endpoint and the `"studio"` (or empty query) Skir Studio web UI.
///
/// Set to `False` in production if you do not want clients to inspect your
/// service's schema or access Skir Studio. When `False`, requests to `"list"`,
/// `"studio"`, or an empty query return HTTP 404 (`"not found"`), while normal
/// RPC calls continue to work.
///
/// Defaults to `True`.
pub fn set_expose_schema(
  service: Service(req_meta, state, message),
  expose_schema: Bool,
) -> Service(req_meta, state, message) {
  Service(..service, expose_schema: expose_schema)
}

// =============================================================================
// handle_request
// =============================================================================

/// Handles one incoming request body and returns `(raw_response, message)`.
///
/// The value passed to `body` must depend on the request type:
/// - For POST requests, pass the raw request body text.
/// - For GET requests, pass the decoded query payload.
///
/// Example:
/// ```gleam
/// let #(raw, message) =
///   service.handle_request(svc, input, Nil, state)
/// process.send(reply, raw)
/// case message {
///   option.Some(new_state) -> state_loop(subject, svc, new_state)
///   option.None -> state_loop(subject, svc, state)
/// }
/// ```
pub fn handle_request(
  service: Service(req_meta, state, message),
  body: String,
  req_meta: req_meta,
  state: state,
) -> #(RawResponse, message) {
  let trimmed = string.trim(body)
  case trimmed {
    "" | "studio" ->
      case service.expose_schema {
        True -> #(serve_studio(service), service.empty_message)
        False -> #(
          RawResponse(
            status_code: 404,
            content_type: "text/plain; charset=utf-8",
            data: "not found",
          ),
          service.empty_message,
        )
      }
    "list" ->
      case service.expose_schema {
        True -> #(serve_list(service), service.empty_message)
        False -> #(
          RawResponse(
            status_code: 404,
            content_type: "text/plain; charset=utf-8",
            data: "not found",
          ),
          service.empty_message,
        )
      }
    _ -> {
      case string.first(trimmed) {
        Ok("{") -> handle_json_request(service, trimmed, req_meta, state)
        _ -> handle_colon_request(service, trimmed, req_meta, state)
      }
    }
  }
}

// =============================================================================
// Private: request handling
// =============================================================================

fn handle_json_request(
  service: Service(req_meta, state, message),
  body: String,
  req_meta: req_meta,
  state: state,
) -> #(RawResponse, message) {
  let depth_check = case service.max_nesting_depth >= 0 {
    True ->
      depth_utils.expect_json_depth_within_limit(
        body,
        service.max_nesting_depth + 1,
      )
    False -> Ok(Nil)
  }
  case depth_check {
    Error(msg) -> #(
      RawResponse(
        status_code: 400,
        content_type: "text/plain",
        data: "bad request: " <> msg,
      ),
      service.empty_message,
    )
    Ok(Nil) ->
      case parse_json_format(body) {
        Error(msg) -> #(
          RawResponse(status_code: 400, content_type: "text/plain", data: msg),
          service.empty_message,
        )
        Ok(#(method_id, request_dynamic)) ->
          case lookup_method(service, method_id) {
            Error(_) -> #(
              RawResponse(
                status_code: 404,
                content_type: "text/plain",
                data: "method not found",
              ),
              service.empty_message,
            )
            Ok(entry) ->
              invoke_entry(
                service,
                entry,
                JsonDynamic(request_dynamic),
                readable: True,
                req_meta: req_meta,
                state: state,
              )
          }
      }
  }
}

fn handle_colon_request(
  service: Service(req_meta, state, message),
  body: String,
  req_meta: req_meta,
  state: state,
) -> #(RawResponse, message) {
  case parse_colon_format(body) {
    Error(msg) -> #(
      RawResponse(status_code: 400, content_type: "text/plain", data: msg),
      service.empty_message,
    )
    Ok(#(method_id, readable, request_json)) ->
      case lookup_method(service, method_id) {
        Error(_) -> #(
          RawResponse(
            status_code: 404,
            content_type: "text/plain",
            data: "method not found",
          ),
          service.empty_message,
        )
        Ok(entry) ->
          invoke_entry(
            service,
            entry,
            JsonCode(request_json),
            readable: readable,
            req_meta: req_meta,
            state: state,
          )
      }
  }
}

fn lookup_method(
  service: Service(req_meta, state, message),
  method_id: MethodId,
) -> Result(ErasedMethod(req_meta, state, message), Nil) {
  case method_id {
    MethodIdName(name) -> dict.get(service.by_name, name)
    MethodIdNumber(n) -> dict.get(service.by_number, n)
  }
}

fn invoke_entry(
  service: Service(req_meta, state, message),
  entry: ErasedMethod(req_meta, state, message),
  request_input: RequestInput,
  readable readable: Bool,
  req_meta req_meta: req_meta,
  state state: state,
) -> #(RawResponse, message) {
  let #(result, new_req_meta, new_state) =
    entry.invoke(
      request_input,
      service.keep_unrecognized,
      service.max_nesting_depth,
      readable,
      req_meta,
      state,
    )
  let raw = case result {
    Ok(response_json) ->
      RawResponse(
        status_code: 200,
        content_type: "application/json",
        data: response_json,
      )
    Error(LegacyServiceError(ServiceError(status: status, message: msg) as err)) -> {
      let info =
        ErrorInfo(
          error: err,
          message: msg,
          method_name: entry.name,
          req_meta: new_req_meta,
          state: state,
        )
      service.error_logger(info)
      RawResponse(
        status_code: error_status_to_http_code(status),
        content_type: "text/plain; charset=utf-8",
        data: msg,
      )
    }
    Error(LegacyServiceError(UnknownError(message: msg) as err)) -> {
      let info =
        ErrorInfo(
          error: err,
          message: msg,
          method_name: entry.name,
          req_meta: new_req_meta,
          state: state,
        )
      service.error_logger(info)
      RawResponse(
        status_code: 500,
        content_type: "text/plain; charset=utf-8",
        data: case service.can_send_unknown_error_message(info) {
          True -> "server error: " <> msg
          False -> "server error"
        },
      )
    }
    Error(CanonicalRpcError(err)) -> {
      let http_status = rpc_error.to_http_status(err.code)
      let info =
        ErrorInfo(
          error: UnknownError(message: err.message),
          message: err.message,
          method_name: entry.name,
          req_meta: new_req_meta,
          state: state,
        )
      service.error_logger(info)
      RawResponse(
        status_code: http_status,
        content_type: "text/plain; charset=utf-8",
        data: err.message,
      )
    }
  }
  #(raw, new_state)
}

// =============================================================================
// Private: list endpoint
// =============================================================================

fn serve_list(service: Service(req_meta, state, message)) -> RawResponse {
  let methods_json =
    service.by_name
    |> dict.values()
    |> list.map(fn(m) {
      let request_json =
        indent_multiline(m.request_type_descriptor_json, "      ")
      let response_json =
        indent_multiline(m.response_type_descriptor_json, "      ")
      "    {\n"
      <> "      \"method\": "
      <> json.to_string(json.string(m.name))
      <> ",\n      \"number\": "
      <> int.to_string(m.number)
      <> ",\n      \"doc\": "
      <> json.to_string(json.string(m.doc))
      <> ",\n      \"request\": "
      <> request_json
      <> ",\n      \"response\": "
      <> response_json
      <> "\n    }"
    })
    |> string.join(",\n")
  RawResponse(
    status_code: 200,
    content_type: "application/json",
    data: "{\n  \"methods\": [\n" <> methods_json <> "\n  ]\n}",
  )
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
// Private: studio endpoint
// =============================================================================

fn serve_studio(service: Service(req_meta, state, message)) -> RawResponse {
  let html =
    "<!DOCTYPE html>"
    <> "<html><head><meta charset=\"utf-8\"><title>Skir Studio</title>"
    <> "<link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>\">"
    <> "<script src=\""
    <> service.studio_url
    <> "\"></script>"
    <> "</head><body><skir-studio-app></skir-studio-app></body></html>"
  RawResponse(
    status_code: 200,
    content_type: "text/html; charset=utf-8",
    data: html,
  )
}

// =============================================================================
// Private: body parsers
// =============================================================================

type MethodId {
  MethodIdName(String)
  MethodIdNumber(Int)
}

fn parse_json_format(
  body: String,
) -> Result(#(MethodId, dynamic.Dynamic), String) {
  let decoder = {
    use method_dyn <- decode.field("method", decode.dynamic)
    use request_dyn <- decode.field("request", decode.dynamic)
    decode.success(#(method_dyn, request_dyn))
  }
  use #(method_dyn, request_dyn) <- result.try(
    json.parse(body, decoder)
    |> result.map_error(fn(_) { "invalid JSON body" }),
  )

  let method_id_result = case decode.run(method_dyn, decode.string) {
    Ok(s) -> Ok(MethodIdName(s))
    Error(_) ->
      case decode.run(method_dyn, decode.int) {
        Ok(n) -> Ok(MethodIdNumber(n))
        Error(_) -> Error("'method' field must be a string or integer")
      }
  }
  use mid <- result.try(method_id_result)

  Ok(#(mid, request_dyn))
}

fn parse_colon_format(body: String) -> Result(#(MethodId, Bool, String), String) {
  case split_colon4(body) {
    Error(_) ->
      Error("invalid request format; expected name:number:format:requestJson")
    Ok(#(name, number_str, format, request_json)) -> {
      let method_id = case number_str {
        "" -> MethodIdName(name)
        _ ->
          case int.parse(number_str) {
            Ok(n) -> MethodIdNumber(n)
            Error(_) -> MethodIdName(name)
          }
      }
      let readable = format == "readable"
      Ok(#(method_id, readable, request_json))
    }
  }
}

fn split_colon4(s: String) -> Result(#(String, String, String, String), Nil) {
  case string.split_once(s, ":") {
    Error(_) -> Error(Nil)
    Ok(#(a, rest1)) ->
      case string.split_once(rest1, ":") {
        Error(_) -> Error(Nil)
        Ok(#(b, rest2)) ->
          case string.split_once(rest2, ":") {
            Error(_) -> Error(Nil)
            Ok(#(c, d)) -> Ok(#(a, b, c, d))
          }
      }
  }
}

fn error_status_to_http_code(status: HttpErrorCode) -> Int {
  case status {
    E400xBadRequest -> 400
    E401xUnauthorized -> 401
    E402xPaymentRequired -> 402
    E403xForbidden -> 403
    E404xNotFound -> 404
    E405xMethodNotAllowed -> 405
    E406xNotAcceptable -> 406
    E407xProxyAuthenticationRequired -> 407
    E408xRequestTimeout -> 408
    E409xConflict -> 409
    E410xGone -> 410
    E411xLengthRequired -> 411
    E412xPreconditionFailed -> 412
    E413xContentTooLarge -> 413
    E414xUriTooLong -> 414
    E415xUnsupportedMediaType -> 415
    E416xRangeNotSatisfiable -> 416
    E417xExpectationFailed -> 417
    E418xImATeapot -> 418
    E421xMisdirectedRequest -> 421
    E422xUnprocessableContent -> 422
    E423xLocked -> 423
    E424xFailedDependency -> 424
    E425xTooEarly -> 425
    E426xUpgradeRequired -> 426
    E428xPreconditionRequired -> 428
    E429xTooManyRequests -> 429
    E431xRequestHeaderFieldsTooLarge -> 431
    E451xUnavailableForLegalReasons -> 451
    E500xInternalServerError -> 500
    E501xNotImplemented -> 501
    E502xBadGateway -> 502
    E503xServiceUnavailable -> 503
    E504xGatewayTimeout -> 504
    E505xHttpVersionNotSupported -> 505
    E506xVariantAlsoNegotiates -> 506
    E507xInsufficientStorage -> 507
    E508xLoopDetected -> 508
    E510xNotExtended -> 510
    E511xNetworkAuthenticationRequired -> 511
  }
}

// =============================================================================
// Private: default error logger (no-op)
// =============================================================================

fn noop_error_logger(_info: ServiceErrorInfo(req_meta, state)) -> Nil {
  Nil
}

// Studio JS CDN URL — override with set_studio_app_js_url if needed.
const default_studio_url = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js"
