use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;

use super::depth;
use super::method::Method;
use super::rpc_error::RpcError;
use super::serializer::{DeserializeOptions, JsonFlavor, UnrecognizedValues};

// =============================================================================
// RawResponse
// =============================================================================

/// The raw HTTP response returned by [`Service::handle_request`].
///
/// Pass these fields directly to your HTTP framework's response writer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawResponse {
    /// The serialized response body string.
    pub data: String,
    /// The HTTP status code (e.g. `200`, `400`, `500`).
    pub status_code: u16,
    /// The value for the `Content-Type` response header.
    pub content_type: &'static str,
}

impl RawResponse {
    fn ok_json(data: String) -> Self {
        Self {
            data,
            status_code: 200,
            content_type: "application/json",
        }
    }

    fn ok_html(data: String) -> Self {
        Self {
            data,
            status_code: 200,
            content_type: "text/html; charset=utf-8",
        }
    }

    fn bad_request(msg: impl Into<String>) -> Self {
        Self {
            data: msg.into(),
            status_code: 400,
            content_type: "text/plain; charset=utf-8",
        }
    }

    fn not_found(msg: impl Into<String>) -> Self {
        Self {
            data: msg.into(),
            status_code: 404,
            content_type: "text/plain; charset=utf-8",
        }
    }

    fn server_error(msg: impl Into<String>, status_code: u16) -> Self {
        Self {
            data: msg.into(),
            status_code,
            content_type: "text/plain; charset=utf-8",
        }
    }
}

// =============================================================================
// HttpErrorCode
// =============================================================================

/// An HTTP error status code (`4xx` or `5xx`) used with [`ServiceError`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u16)]
#[allow(non_camel_case_types)]
pub enum HttpErrorCode {
    _400_BadRequest = 400,
    _401_Unauthorized = 401,
    _402_PaymentRequired = 402,
    _403_Forbidden = 403,
    _404_NotFound = 404,
    _405_MethodNotAllowed = 405,
    _406_NotAcceptable = 406,
    _407_ProxyAuthenticationRequired = 407,
    _408_RequestTimeout = 408,
    _409_Conflict = 409,
    _410_Gone = 410,
    _411_LengthRequired = 411,
    _412_PreconditionFailed = 412,
    _413_ContentTooLarge = 413,
    _414_UriTooLong = 414,
    _415_UnsupportedMediaType = 415,
    _416_RangeNotSatisfiable = 416,
    _417_ExpectationFailed = 417,
    _418_ImATeapot = 418,
    _421_MisdirectedRequest = 421,
    _422_UnprocessableContent = 422,
    _423_Locked = 423,
    _424_FailedDependency = 424,
    _425_TooEarly = 425,
    _426_UpgradeRequired = 426,
    _428_PreconditionRequired = 428,
    _429_TooManyRequests = 429,
    _431_RequestHeaderFieldsTooLarge = 431,
    _451_UnavailableForLegalReasons = 451,
    _500_InternalServerError = 500,
    _501_NotImplemented = 501,
    _502_BadGateway = 502,
    _503_ServiceUnavailable = 503,
    _504_GatewayTimeout = 504,
    _505_HttpVersionNotSupported = 505,
    _506_VariantAlsoNegotiates = 506,
    _507_InsufficientStorage = 507,
    _508_LoopDetected = 508,
    _510_NotExtended = 510,
    _511_NetworkAuthenticationRequired = 511,
}

impl HttpErrorCode {
    /// Returns the numeric HTTP status code.
    pub fn as_u16(self) -> u16 {
        self as u16
    }
}

impl std::fmt::Display for HttpErrorCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.as_u16())
    }
}

// =============================================================================
// ServiceError (Deprecated)
// =============================================================================

/// Return this from a method implementation (via [`anyhow::Error`]) to control
/// the HTTP response sent to the client on error.
///
/// Any other error type (other than [`RpcError`]) propagated through `anyhow`
/// results in a `500` response; the message is optionally forwarded to the
/// client via [`ServiceBuilder::set_can_send_unknown_error_message`].
#[deprecated(note = "Use RpcError instead")]
#[derive(Debug)]
pub struct ServiceError {
    /// The HTTP status code to send (e.g. 400, 403, 404, 500).
    pub status_code: HttpErrorCode,
    /// The message to send to the client.
    pub message: String,
    /// An optional underlying cause, not sent to the client.
    pub source: Option<anyhow::Error>,
}

#[allow(deprecated)]
impl std::fmt::Display for ServiceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "service error ({}): {}", self.status_code, self.message)
    }
}

#[allow(deprecated)]
impl std::error::Error for ServiceError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        self.source.as_ref().map(|e| e.as_ref())
    }
}

// =============================================================================
// MethodErrorInfo
// =============================================================================

/// Context passed to the error logger and `can_send_unknown_error_message`
/// predicate when a method implementation returns an error.
pub struct MethodErrorInfo<'a, Meta> {
    /// The error returned by the method. Downcast to [`RpcError`] (or legacy
    /// `ServiceError`) to distinguish intentional RPC errors from unexpected
    /// internal errors.
    pub error: anyhow::Error,
    /// The name of the method that failed.
    pub method_name: &'a str,
    /// The raw JSON of the request that caused the error.
    pub raw_request: &'a str,
    /// The per-request metadata supplied by the HTTP handler.
    pub request_meta: &'a Meta,
}

// =============================================================================
// Service
// =============================================================================

/// Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an
/// existing HTTP/1.1 server, router, or serverless handler.
/// For a standalone HTTP/2 + streaming server, see `RpcServer` in `skir-rpc`.
///
/// Usage: create a [`ServiceBuilder`], call [`ServiceBuilder::add_method`] to
/// register method implementations, call [`ServiceBuilder::build`], and mount
/// the resulting `Service` on your HTTP framework (Axum, Actix Web, Warp,
/// Hyper, AWS Lambda, Cloudflare Workers, etc.) by calling
/// [`Service::handle_request`] from your route handler and writing the returned
/// [`RawResponse`] (`status_code`, `content_type`, `data`).
///
/// ## Handling Request Metadata
///
/// The `Meta` type parameter specifies what metadata (authentication, headers,
/// etc.) your method implementations receive. Use `()` if you do not need
/// per-request metadata. Otherwise, there are two approaches:
///
/// ### Approach 1: Use the framework's headers or request parts type directly
///
/// Set `Meta` to your framework's request metadata type (for example, Axum's
/// `http::HeaderMap` or [`Headers`][super::Headers]). All method
/// implementations will receive the full headers container:
///
/// ```no_run
/// use skir_client::{Headers, Method, RpcError, RpcErrorCode, Serializer, ServiceBuilder};
///
/// let echo = Method::new("Echo", 1, Serializer::string(), Serializer::string(), "");
///
/// let service = ServiceBuilder::<Headers>::new()
///     .add_method(&echo, |req, headers| async move {
///         let is_admin = headers.get_first("x-role") == Some("admin");
///         if !is_admin {
///             return Err(RpcError::new(RpcErrorCode::PermissionDenied, "Forbidden").into());
///         }
///         Ok(req)
///     })
///     .unwrap()
///     .build();
/// ```
///
/// ### Approach 2: Use a simplified custom type
///
/// Set `Meta` to a minimal application struct containing only what your service
/// needs, and extract it in your HTTP route handler before calling
/// [`Service::handle_request`]:
///
/// ```no_run
/// use skir_client::{Method, RpcError, RpcErrorCode, Serializer, ServiceBuilder};
///
/// #[derive(Clone)]
/// struct RequestMeta {
///     is_admin: bool,
/// }
///
/// let echo = Method::new("Echo", 1, Serializer::string(), Serializer::string(), "");
///
/// let service = ServiceBuilder::<RequestMeta>::new()
///     .add_method(&echo, |req, meta| async move {
///         // Implementation is framework-agnostic and easy to unit test
///         if !meta.is_admin {
///             return Err(RpcError::new(RpcErrorCode::PermissionDenied, "Forbidden").into());
///         }
///         Ok(req)
///     })
///     .unwrap()
///     .build();
/// ```
///
/// This approach decouples your service from the HTTP framework, making it
/// easier to unit test and clearer about what request data it actually uses.
///
/// ## Embedded `Service` (`skir-client`) vs Standalone `RpcServer` (`skir-rpc`)
///
/// Both `Service` and `RpcServer` (from the `skir-rpc` crate) register the same
/// generated [`Method`] descriptors, route by stable method numbers, and expose
/// built-in `?list` reflection and the interactive `?studio` Skir Studio web
/// UI. `RpcServer` is an unconditional wire superset of `Service`: existing
/// [`SimpleRpcClient`][super::SimpleRpcClient] / `ServiceClient` callers
/// continue to work unchanged against an `RpcServer`, and legacy
/// `ServiceError` errors returned inside `RpcServer` handlers are automatically
/// translated.
///
/// When to use which:
/// - **Use `Service` (`skir-client`)** when you want a framework-agnostic
///   dispatcher (`handle_request(body, meta) -> RawResponse`) that embeds into
///   an existing HTTP app, router, or serverless function (Axum, Actix Web,
///   Poem, Rocket, Hyper, AWS Lambda, Cloudflare Workers, etc.) and you only
///   need unary JSON RPCs.
/// - **Use `RpcServer` (`skir-rpc`)** when you want an opinionated, standalone
///   HTTP/2 + HTTP/1.1 server (`server.listen("0.0.0.0", 8787).await`) offering
///   gRPC feature parity: unary, response-streaming, request-streaming, and
///   bidirectional-streaming RPCs (for `StreamingRpcClient` and browser
///   `WebStreamingRpcClient`), length-prefixed framing, message compression
///   (`gzip`/`br`/`deflate`), deadlines & cooperative cancellation,
///   interceptors, initial/trailing headers, structured [`RpcError`] details,
///   TLS/mTLS, built-in health checking (`Check`/`Watch`/`/healthz`), and
///   graceful `GOAWAY` connection draining.
pub struct Service<Meta> {
    keep_unrecognized_values: bool,
    max_nesting_depth: i32,
    can_send_unknown_error_message:
        Box<dyn for<'a> Fn(&MethodErrorInfo<'a, Meta>) -> bool + Send + Sync>,
    error_logger: Box<dyn for<'a> Fn(&MethodErrorInfo<'a, Meta>) + Send + Sync>,
    studio_app_js_url: String,
    expose_schema: bool,
    by_num: HashMap<i64, MethodEntry<Meta>>,
    by_name: HashMap<String, Vec<i64>>,
}

impl<Meta> Service<Meta>
where
    Meta: Clone + Send + Sync + 'static,
{
    /// Parses `body` and dispatches to the appropriate registered method.
    ///
    /// For `GET` requests in a standard HTTP stack, pass the URL-decoded query
    /// string (the part of the URL after `'?'`) as `body`. For `POST` requests,
    /// pass the raw UTF-8 request body.
    pub async fn handle_request(&self, body: &str, meta: Meta) -> RawResponse {
        match body {
            "" | "studio" => {
                if !self.expose_schema {
                    return RawResponse::not_found("not found");
                }
                return serve_studio(&self.studio_app_js_url);
            }
            "list" => {
                if !self.expose_schema {
                    return RawResponse::not_found("not found");
                }
                return self.serve_list();
            }
            _ => {}
        }
        let first = body.chars().next().unwrap_or(' ');
        if first == '{' || first.is_ascii_whitespace() {
            self.handle_json_request(body, meta).await
        } else {
            self.handle_colon_request(body, meta).await
        }
    }

    fn serve_list(&self) -> RawResponse {
        let mut entries: Vec<&MethodEntry<Meta>> = self.by_num.values().collect();
        entries.sort_by_key(|e| e.number);

        let methods: Vec<serde_json::Value> = entries
            .iter()
            .map(|e| {
                let mut obj = serde_json::Map::new();
                obj.insert("method".into(), serde_json::Value::String(e.name.clone()));
                obj.insert("number".into(), serde_json::Value::Number(e.number.into()));
                obj.insert(
                    "request".into(),
                    serde_json::from_str(&e.request_type_descriptor_json)
                        .unwrap_or(serde_json::Value::Null),
                );
                obj.insert(
                    "response".into(),
                    serde_json::from_str(&e.response_type_descriptor_json)
                        .unwrap_or(serde_json::Value::Null),
                );
                if !e.doc.is_empty() {
                    obj.insert("doc".into(), serde_json::Value::String(e.doc.clone()));
                }
                serde_json::Value::Object(obj)
            })
            .collect();

        let mut result = serde_json::Map::new();
        result.insert("methods".into(), methods.into());
        RawResponse::ok_json(
            serde_json::to_string_pretty(&serde_json::Value::Object(result))
                .unwrap_or_else(|_| "{}".into()),
        )
    }

    fn resolve_by_name(&self, name: &str) -> Result<&MethodEntry<Meta>, RawResponse> {
        match self.by_name.get(name).map(Vec::as_slice) {
            None | Some([]) => Err(RawResponse::bad_request(format!(
                "bad request: method not found: {name}"
            ))),
            Some([number]) => Ok(self.by_num.get(number).expect("by_name/by_num out of sync")),
            Some(_) => Err(RawResponse::bad_request(format!(
                "bad request: method name '{name}' is ambiguous; use method number instead"
            ))),
        }
    }

    async fn handle_json_request(&self, body: &str, meta: Meta) -> RawResponse {
        if self.max_nesting_depth >= 0 {
            if let Err(err) = depth::expect_json_depth_within_limit(
                body,
                self.max_nesting_depth.saturating_add(1),
            ) {
                return RawResponse::bad_request(format!("bad request: {err}"));
            }
        }
        let v: serde_json::Value = match serde_json::from_str(body) {
            Ok(v) => v,
            Err(_) => return RawResponse::bad_request("bad request: invalid JSON"),
        };
        let obj = match v.as_object() {
            Some(obj) => obj,
            None => return RawResponse::bad_request("bad request: expected JSON object"),
        };
        let method_val = match obj.get("method") {
            Some(v) => v,
            None => return RawResponse::bad_request("bad request: missing 'method' field in JSON"),
        };
        let entry: &MethodEntry<Meta> = match method_val {
            serde_json::Value::Number(n) => {
                let number = match n.as_i64() {
                    Some(n) => n,
                    None => {
                        return RawResponse::bad_request("bad request: 'method' number is invalid");
                    }
                };
                match self.by_num.get(&number) {
                    Some(e) => e,
                    None => {
                        return RawResponse::bad_request(format!(
                            "bad request: method not found: {number}"
                        ));
                    }
                }
            }
            serde_json::Value::String(name) => match self.resolve_by_name(name) {
                Ok(e) => e,
                Err(resp) => return resp,
            },
            _ => {
                return RawResponse::bad_request(
                    "bad request: 'method' field must be a string or integer",
                );
            }
        };
        let request_val = match obj.get("request") {
            Some(v) => v,
            None => {
                return RawResponse::bad_request("bad request: missing 'request' field in JSON");
            }
        };
        let request_json = request_val.to_string();
        self.invoke_entry(
            entry,
            request_json,
            self.keep_unrecognized_values,
            true, // readable
            meta,
        )
        .await
    }

    async fn handle_colon_request(&self, body: &str, meta: Meta) -> RawResponse {
        // Format: "name:number:format:requestJson"
        // number may be empty (lookup by name); format may be empty (dense).
        let parts: Vec<&str> = body.splitn(4, ':').collect();
        if parts.len() != 4 {
            return RawResponse::bad_request("bad request: invalid request format");
        }
        let (name_str, number_str, format, request_json) = (parts[0], parts[1], parts[2], parts[3]);
        let request_json: String = if request_json.is_empty() {
            "{}".to_owned()
        } else {
            request_json.to_owned()
        };

        let entry: &MethodEntry<Meta> = if number_str.is_empty() {
            match self.resolve_by_name(name_str) {
                Ok(e) => e,
                Err(resp) => return resp,
            }
        } else {
            let number: i64 = match number_str.parse() {
                Ok(n) => n,
                Err(_) => {
                    return RawResponse::bad_request("bad request: can't parse method number");
                }
            };
            match self.by_num.get(&number) {
                Some(e) => e,
                None => {
                    return RawResponse::bad_request(format!(
                        "bad request: method not found: {name_str}; number: {number}"
                    ));
                }
            }
        };

        let readable = format == "readable";
        self.invoke_entry(
            entry,
            request_json,
            self.keep_unrecognized_values,
            readable,
            meta,
        )
        .await
    }

    #[allow(deprecated)]
    async fn invoke_entry(
        &self,
        entry: &MethodEntry<Meta>,
        request_json: String,
        keep_unrecognized: bool,
        readable: bool,
        meta: Meta,
    ) -> RawResponse {
        let raw_request = request_json.clone();
        match (entry.invoke)(
            request_json,
            keep_unrecognized,
            self.max_nesting_depth,
            readable,
            meta.clone(),
        )
        .await
        {
            Ok(Ok(response_json)) => RawResponse::ok_json(response_json),
            Ok(Err(bad_req_msg)) => RawResponse::bad_request(bad_req_msg),
            Err(e) => {
                let info = MethodErrorInfo {
                    error: e,
                    method_name: &entry.name,
                    raw_request: &raw_request,
                    request_meta: &meta,
                };
                (self.error_logger)(&info);

                if let Some(rpc_err) = info.error.downcast_ref::<RpcError>() {
                    RawResponse::server_error(rpc_err.message.clone(), rpc_err.code.http_status())
                } else if let Some(svc) = info.error.downcast_ref::<ServiceError>() {
                    let msg = if svc.message.is_empty() {
                        http_status_text(svc.status_code.as_u16()).to_owned()
                    } else {
                        svc.message.clone()
                    };
                    RawResponse::server_error(msg, svc.status_code.as_u16())
                } else {
                    let msg = if (self.can_send_unknown_error_message)(&info) {
                        format!("server error: {}", info.error)
                    } else {
                        "server error".to_owned()
                    };
                    RawResponse::server_error(msg, 500)
                }
            }
        }
    }
}

// =============================================================================
// ServiceBuilder
// =============================================================================

/// Builder for [`Service`].
///
/// Register unary [`Method`] implementations with [`add_method`][Self::add_method],
/// configure options with the `set_*` methods, then call [`build`][Self::build].
pub struct ServiceBuilder<Meta> {
    keep_unrecognized_values: bool,
    max_nesting_depth: i32,
    can_send_unknown_error_message:
        Box<dyn for<'a> Fn(&MethodErrorInfo<'a, Meta>) -> bool + Send + Sync>,
    error_logger: Box<dyn for<'a> Fn(&MethodErrorInfo<'a, Meta>) + Send + Sync>,
    studio_app_js_url: String,
    expose_schema: bool,
    by_num: HashMap<i64, MethodEntry<Meta>>,
    by_name: HashMap<String, Vec<i64>>,
}

impl<Meta> Default for ServiceBuilder<Meta>
where
    Meta: Clone + Send + Sync + 'static,
{
    fn default() -> Self {
        Self::new()
    }
}

impl<Meta> ServiceBuilder<Meta>
where
    Meta: Clone + Send + Sync + 'static,
{
    /// Creates a new `ServiceBuilder` with sensible defaults.
    pub fn new() -> Self {
        Self {
            keep_unrecognized_values: false,
            max_nesting_depth: 128,
            can_send_unknown_error_message: Box::new(|_| false),
            error_logger: Box::new(|info| {
                eprintln!(
                    "skir: error in method {:?}: {}",
                    info.method_name, info.error
                );
            }),
            studio_app_js_url: DEFAULT_STUDIO_APP_JS_URL.to_owned(),
            expose_schema: true,
            by_num: HashMap::new(),
            by_name: HashMap::new(),
        }
    }

    /// Registers the implementation of a unary [`Method`].
    ///
    /// The closure receives the deserialized request and the per-request
    /// metadata, and must return an [`anyhow::Result`]. Return an [`RpcError`]
    /// (or deprecated `ServiceError`) to send a specific HTTP status code and
    /// message to the client; any other error type results in a `500` response
    /// treated as an unknown internal error.
    ///
    /// Returns an error if a method with the same number has already been
    /// registered.
    pub fn add_method<Req, Resp, Fut>(
        mut self,
        method: &Method<Req, Resp>,
        impl_fn: impl Fn(Req, Meta) -> Fut + Send + Sync + 'static,
    ) -> Result<Self, String>
    where
        Req: 'static,
        Resp: 'static,
        Fut: Future<Output = anyhow::Result<Resp>> + Send + 'static,
    {
        if self.by_num.contains_key(&method.number) {
            return Err(format!(
                "skir: method number {} already registered",
                method.number
            ));
        }
        let req_serializer = method.request_serializer.clone();
        let resp_serializer: super::Serializer<Resp> = method.response_serializer.clone();
        let entry = MethodEntry {
            name: method.name.clone(),
            number: method.number,
            doc: method.doc.clone(),
            request_type_descriptor_json: method.request_serializer.type_descriptor().as_json(),
            response_type_descriptor_json: method.response_serializer.type_descriptor().as_json(),
            invoke: Box::new(
                move |request_json: String,
                      keep_unrecognized: bool,
                      max_nesting_depth: i32,
                      readable: bool,
                      meta: Meta| {
                    let policy = if keep_unrecognized {
                        UnrecognizedValues::Keep
                    } else {
                        UnrecognizedValues::Drop
                    };
                    let opts = DeserializeOptions::new()
                        .with_unrecognized_values(policy)
                        .with_max_nesting_depth(max_nesting_depth);
                    let req = match req_serializer.from_json_with_options(&request_json, opts) {
                        Ok(r) => r,
                        Err(e) => {
                            let msg = format!("bad request: can't parse JSON: {e}");
                            return Box::pin(async move { Ok(Err(msg)) })
                                as Pin<
                                    Box<
                                        dyn Future<Output = anyhow::Result<Result<String, String>>>
                                            + Send,
                                    >,
                                >;
                        }
                    };
                    let fut = impl_fn(req, meta);
                    let resp_serializer = resp_serializer.clone();
                    Box::pin(async move {
                        let resp = fut.await?;
                        let flavor = if readable {
                            JsonFlavor::Readable
                        } else {
                            JsonFlavor::Dense
                        };
                        Ok(Ok(resp_serializer.to_json(&resp, flavor)))
                    })
                        as Pin<
                            Box<dyn Future<Output = anyhow::Result<Result<String, String>>> + Send>,
                        >
                },
            ),
        };
        self.by_name
            .entry(method.name.clone())
            .or_default()
            .push(method.number);
        self.by_num.insert(method.number, entry);
        Ok(self)
    }

    /// Whether to keep unrecognized values when deserializing requests.
    ///
    /// **WARNING:** Only enable this for data from trusted sources. Malicious
    /// actors could inject fields with IDs not yet defined in your schema. If
    /// you preserve this data and later define those IDs in a future schema
    /// version, the injected data could be deserialized as valid fields,
    /// leading to security vulnerabilities or data corruption.
    ///
    /// Defaults to `false`.
    pub fn set_keep_unrecognized_values(mut self, keep: bool) -> Self {
        self.keep_unrecognized_values = keep;
        self
    }

    /// Maximum allowed container nesting depth when deserializing incoming
    /// request payloads.
    ///
    /// Setting a non-negative limit protects the server from denial-of-service
    /// attacks (such as stack overflow) caused by maliciously crafted, deeply
    /// nested JSON payloads. Requests exceeding this limit are rejected with
    /// HTTP 400 before recursive parsing occurs.
    ///
    /// Negative values disable the check. Defaults to `128`.
    pub fn set_max_nesting_depth(mut self, max_nesting_depth: i32) -> Self {
        self.max_nesting_depth = max_nesting_depth;
        self
    }

    /// Whether the message of an unknown error (i.e. not an [`RpcError`] or
    /// deprecated `ServiceError`) can be sent to the client in the response
    /// body, which can help with debugging.
    ///
    /// By default, unknown errors are masked and the client receives a generic
    /// `"server error"` message with HTTP status `500` to avoid leaking
    /// sensitive internal details. Intentional [`RpcError`] (and deprecated
    /// `ServiceError`) errors always send their message and mapped HTTP status
    /// code regardless of this setting.
    ///
    /// Defaults to `false`.
    pub fn set_can_send_unknown_error_message(mut self, can: bool) -> Self {
        self.can_send_unknown_error_message = Box::new(move |_| can);
        self
    }

    /// Per-invocation predicate controlling whether to expose unknown
    /// (non-[`RpcError`], non-`ServiceError`) error messages to the client.
    ///
    /// For example, you can expose internal error details only when the
    /// authenticated caller in `info.request_meta` is an administrator.
    pub fn set_can_send_unknown_error_message_fn(
        mut self,
        f: impl for<'a> Fn(&MethodErrorInfo<'a, Meta>) -> bool + Send + Sync + 'static,
    ) -> Self {
        self.can_send_unknown_error_message = Box::new(f);
        self
    }

    /// Callback invoked whenever an error is returned during method execution.
    ///
    /// Use this to log errors for monitoring, debugging, or alerting purposes.
    /// Defaults to printing the method name and error message to `stderr`.
    pub fn set_error_logger(
        mut self,
        logger: impl for<'a> Fn(&MethodErrorInfo<'a, Meta>) + Send + Sync + 'static,
    ) -> Self {
        self.error_logger = Box::new(logger);
        self
    }

    /// URL to the JavaScript bundle for the Skir Studio web app.
    ///
    /// Skir Studio is an interactive web interface for exploring and testing
    /// your SkirRPC service. It is served when the request body is `""` or
    /// `"studio"` (e.g. `GET ${service_url}?studio`).
    ///
    /// Only used when [`set_expose_schema`][Self::set_expose_schema] is `true`
    /// (the default). Defaults to the jsDelivr CDN-hosted bundle.
    pub fn set_studio_app_js_url(mut self, url: impl Into<String>) -> Self {
        self.studio_app_js_url = url.into();
        self
    }

    /// Whether to expose the service's method signatures and schema via the
    /// `?list` endpoint and the `?studio` (or empty query) Skir Studio web UI.
    ///
    /// Set to `false` in production if you do not want clients to inspect your
    /// service's schema or access Skir Studio. When `false`, requests to
    /// `?list`, `?studio`, or an empty query return HTTP `404` (`"not found"`).
    ///
    /// Defaults to `true`.
    pub fn set_expose_schema(mut self, expose: bool) -> Self {
        self.expose_schema = expose;
        self
    }

    /// Builds the [`Service`].
    pub fn build(self) -> Service<Meta> {
        Service {
            keep_unrecognized_values: self.keep_unrecognized_values,
            max_nesting_depth: self.max_nesting_depth,
            can_send_unknown_error_message: self.can_send_unknown_error_message,
            error_logger: self.error_logger,
            studio_app_js_url: self.studio_app_js_url,
            expose_schema: self.expose_schema,
            by_num: self.by_num,
            by_name: self.by_name,
        }
    }
}

// =============================================================================
// Helpers
// =============================================================================

struct MethodEntry<Meta> {
    name: String,
    number: i64,
    doc: String,
    request_type_descriptor_json: String,
    response_type_descriptor_json: String,
    invoke: Box<
        dyn Fn(
                String,
                bool,
                i32,
                bool,
                Meta,
            )
                -> Pin<Box<dyn Future<Output = anyhow::Result<Result<String, String>>> + Send>>
            + Send
            + Sync,
    >,
}

fn serve_studio(js_url: &str) -> RawResponse {
    RawResponse::ok_html(studio_html(js_url))
}

fn studio_html(js_url: &str) -> String {
    let safe = html_escape_attr(js_url);
    // Copied from https://github.com/gepheum/skir/blob/main/packages/studio/index.jsdeliver.html
    format!(
        r#"<!DOCTYPE html><html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>">
    <script src="{safe}"></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>"#
    )
}

fn html_escape_attr(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('"', "&#34;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn http_status_text(code: u16) -> &'static str {
    match code {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        422 => "Unprocessable Entity",
        429 => "Too Many Requests",
        499 => "Client Closed Request",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        _ => "Error",
    }
}

const DEFAULT_STUDIO_APP_JS_URL: &str =
    "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

#[cfg(test)]
mod tests {
    use std::future::Future;
    use std::pin::Pin;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;
    use std::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};

    use super::*;
    use crate::rpc_error::RpcErrorCode;
    use crate::serializer::Serializer;

    fn block_on<F: Future>(mut fut: F) -> F::Output {
        fn noop(_: *const ()) {}
        fn clone(p: *const ()) -> RawWaker {
            RawWaker::new(p, &VTABLE)
        }
        static VTABLE: RawWakerVTable = RawWakerVTable::new(clone, noop, noop, noop);
        let waker = unsafe { Waker::from_raw(RawWaker::new(std::ptr::null(), &VTABLE)) };
        let mut cx = Context::from_waker(&waker);
        let mut fut = unsafe { Pin::new_unchecked(&mut fut) };
        match fut.as_mut().poll(&mut cx) {
            Poll::Ready(out) => out,
            Poll::Pending => panic!("future returned Pending in synchronous test"),
        }
    }

    fn echo_method() -> Method<i32, i32> {
        Method {
            name: "Echo".to_owned(),
            number: 1,
            request_serializer: Serializer::int32(),
            response_serializer: Serializer::int32(),
            doc: String::new(),
        }
    }

    #[test]
    fn malformed_request_json_returns_400_without_invoking_error_logger() {
        let log_count = Arc::new(AtomicUsize::new(0));
        let log_count_clone = Arc::clone(&log_count);

        let service = ServiceBuilder::<()>::new()
            .set_error_logger(move |_| {
                log_count_clone.fetch_add(1, Ordering::SeqCst);
            })
            .add_method(&echo_method(), |req, _| async move { Ok(req) })
            .unwrap()
            .build();

        let resp = block_on(service.handle_request("Echo:1::not_valid_json", ()));
        assert_eq!(resp.status_code, 400);
        assert_eq!(log_count.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn handler_error_invokes_error_logger() {
        let log_count = Arc::new(AtomicUsize::new(0));
        let log_count_clone = Arc::clone(&log_count);

        let service = ServiceBuilder::<()>::new()
            .set_error_logger(move |_| {
                log_count_clone.fetch_add(1, Ordering::SeqCst);
            })
            .add_method(&echo_method(), |_, _| async move {
                Err(anyhow::anyhow!("boom"))
            })
            .unwrap()
            .build();

        let resp = block_on(service.handle_request("Echo:1::42", ()));
        assert_eq!(resp.status_code, 500);
        assert_eq!(resp.data, "server error");
        assert_eq!(log_count.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn rpc_error_is_unmasked_and_mapped_to_http_status() {
        let service = ServiceBuilder::<()>::new()
            .set_error_logger(|_| {})
            .add_method(&echo_method(), |_, _| async move {
                Err(RpcError::new(RpcErrorCode::NotFound, "user 42 missing").into())
            })
            .unwrap()
            .build();

        let resp = block_on(service.handle_request("Echo:1::42", ()));
        assert_eq!(resp.status_code, 404);
        assert_eq!(resp.data, "user 42 missing");
    }

    #[test]
    #[allow(deprecated)]
    fn deprecated_service_error_still_works() {
        let service = ServiceBuilder::<()>::new()
            .set_error_logger(|_| {})
            .add_method(&echo_method(), |_, _| async move {
                Err(ServiceError {
                    status_code: HttpErrorCode::_403_Forbidden,
                    message: "denied".to_owned(),
                    source: None,
                }
                .into())
            })
            .unwrap()
            .build();

        let resp = block_on(service.handle_request("Echo:1::42", ()));
        assert_eq!(resp.status_code, 403);
        assert_eq!(resp.data, "denied");
    }

    #[test]
    fn optional_null_request_in_json_object_succeeds() {
        let opt_method = Method::new(
            "OptEcho",
            10,
            Serializer::optional(Serializer::string()),
            Serializer::optional(Serializer::string()),
            "Echo optional string",
        );
        let service = ServiceBuilder::<()>::new()
            .add_method(&opt_method, |req, _| async move { Ok(req) })
            .unwrap()
            .build();

        let resp =
            block_on(service.handle_request(r#"{"method": "OptEcho", "request": null}"#, ()));
        assert_eq!(resp.status_code, 200);
        assert_eq!(resp.data, "null");
    }

    #[test]
    fn ambiguous_method_name_returns_400_when_called_without_number() {
        let m1 = Method::new("Dup", 1, Serializer::int32(), Serializer::int32(), "");
        let m2 = Method::new("Dup", 2, Serializer::int32(), Serializer::int32(), "");
        let service = ServiceBuilder::<()>::new()
            .add_method(&m1, |req, _| async move { Ok(req + 1) })
            .unwrap()
            .add_method(&m2, |req, _| async move { Ok(req + 2) })
            .unwrap()
            .build();

        let err_resp = block_on(service.handle_request("Dup:::10", ()));
        assert_eq!(err_resp.status_code, 400);
        assert!(err_resp.data.contains("ambiguous"));

        let ok1 = block_on(service.handle_request("Dup:1::10", ()));
        assert_eq!(ok1.status_code, 200);
        assert_eq!(ok1.data, "11");

        let ok2 = block_on(service.handle_request("Dup:2::10", ()));
        assert_eq!(ok2.status_code, 200);
        assert_eq!(ok2.data, "12");
    }

    #[test]
    fn max_nesting_depth_enforced_for_colon_and_json_requests() {
        let nested_ser = Serializer::array(Serializer::array(Serializer::string()));
        let nested_method = Method::new("Nested", 9001, nested_ser.clone(), nested_ser, "");
        let service = ServiceBuilder::<()>::new()
            .set_max_nesting_depth(2)
            .add_method(&nested_method, |req, _| async move { Ok(req) })
            .unwrap()
            .build();

        // At limit (depth 2: [["a"]])
        let ok_colon = block_on(service.handle_request(r#"Nested:9001::[["a"]]"#, ()));
        assert_eq!(ok_colon.status_code, 200);

        let ok_json =
            block_on(service.handle_request(r#"{"method":"Nested","request":[["a"]]}"#, ()));
        assert_eq!(ok_json.status_code, 200);

        // Above limit (depth 3: [[["a"]]])
        let bad_colon = block_on(service.handle_request(r#"Nested:9001::[[["a"]]]"#, ()));
        assert_eq!(bad_colon.status_code, 400);

        let bad_json =
            block_on(service.handle_request(r#"{"method":"Nested","request":[[["a"]]]}"#, ()));
        assert_eq!(bad_json.status_code, 400);
    }

    #[test]
    fn expose_schema_option_controls_list_studio_and_empty_query() {
        // Default (true): list, studio, and empty query return 200.
        let default_service = ServiceBuilder::<()>::new()
            .add_method(&echo_method(), |req, _| async move { Ok(req) })
            .unwrap()
            .build();
        for body in ["list", "studio", ""] {
            let resp = block_on(default_service.handle_request(body, ()));
            assert_eq!(resp.status_code, 200, "body={body:?}");
        }

        // expose_schema = false: list, studio, and empty query return 404; RPC calls still work.
        let hidden_service = ServiceBuilder::<()>::new()
            .set_expose_schema(false)
            .add_method(&echo_method(), |req, _| async move { Ok(req) })
            .unwrap()
            .build();
        for body in ["list", "studio", ""] {
            let resp = block_on(hidden_service.handle_request(body, ()));
            assert_eq!(resp.status_code, 404, "body={body:?}");
            assert_eq!(resp.content_type, "text/plain; charset=utf-8");
            assert_eq!(resp.data, "not found");
        }

        let rpc_resp = block_on(hidden_service.handle_request("Echo:1::42", ()));
        assert_eq!(rpc_resp.status_code, 200);
        assert_eq!(rpc_resp.data, "42");
    }
}
