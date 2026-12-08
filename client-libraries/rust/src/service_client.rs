use std::sync::Arc;
use std::time::{Duration, SystemTime};

use super::headers::Headers;
use super::method::Method;
use super::serializer::{JsonFlavor, UnrecognizedValues};

// Re-export RpcError from `service_client` for 100% backward compatibility with
// callers importing `skir_client::service_client::RpcError`.
pub use super::rpc_error::{PackedErrorDetail, RpcError, RpcErrorCode};

/// Configuration options for [`SimpleRpcClient`].
#[derive(Clone)]
pub struct SimpleRpcClientOptions {
    /// Static default HTTP headers attached to every outgoing RPC.
    pub default_headers: Headers,
    /// Default per-call timeout if not overridden in [`SimpleCallOptions`].
    pub default_timeout: Option<Duration>,
    /// Whether to retain unrecognized schema fields and enum variants when
    /// deserializing responses. Defaults to `true`.
    pub keep_unrecognized_values: bool,
    /// Optional custom `reqwest::Client` (e.g. for custom TLS roots or proxies).
    pub http_client: Option<reqwest::Client>,
}

impl Default for SimpleRpcClientOptions {
    fn default() -> Self {
        Self::new()
    }
}

impl std::fmt::Debug for SimpleRpcClientOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SimpleRpcClientOptions")
            .field("default_headers", &self.default_headers)
            .field("default_timeout", &self.default_timeout)
            .field("keep_unrecognized_values", &self.keep_unrecognized_values)
            .field("has_http_client", &self.http_client.is_some())
            .finish()
    }
}

impl SimpleRpcClientOptions {
    /// Creates default [`SimpleRpcClientOptions`] (`keep_unrecognized_values = true`).
    pub fn new() -> Self {
        Self {
            default_headers: Headers::new(),
            default_timeout: None,
            keep_unrecognized_values: true,
            http_client: None,
        }
    }

    /// Sets static default [`Headers`] sent on every outgoing RPC.
    pub fn with_default_headers(mut self, headers: impl Into<Headers>) -> Self {
        self.default_headers = headers.into();
        self
    }

    /// Appends or overrides a single static default header key.
    pub fn with_default_header(
        mut self,
        name: impl Into<String>,
        value: impl Into<String>,
    ) -> Self {
        self.default_headers.set(name, value);
        self
    }

    /// Sets the default per-call timeout.
    pub fn with_default_timeout(mut self, timeout: Duration) -> Self {
        self.default_timeout = Some(timeout);
        self
    }

    /// Configures whether unrecognized schema fields and enum variants are
    /// retained when deserializing responses. Defaults to `true`.
    pub fn with_keep_unrecognized_values(mut self, keep: bool) -> Self {
        self.keep_unrecognized_values = keep;
        self
    }

    /// Supplies a pre-configured [`reqwest::Client`].
    pub fn with_http_client(mut self, client: reqwest::Client) -> Self {
        self.http_client = Some(client);
        self
    }
}

/// Per-call options for [`SimpleRpcClient::invoke_remote_with_options`].
#[derive(Clone, Default)]
pub struct SimpleCallOptions {
    /// Additional per-call HTTP headers overriding matching client default
    /// header keys.
    pub headers: Headers,
    /// Relative timeout duration for this call.
    pub timeout: Option<Duration>,
    /// Absolute wall-clock deadline for this call.
    pub deadline: Option<SystemTime>,
    /// Callback invoked once HTTP response headers arrive.
    pub on_headers: Option<Arc<dyn Fn(&Headers) + Send + Sync>>,
}

impl std::fmt::Debug for SimpleCallOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SimpleCallOptions")
            .field("headers", &self.headers)
            .field("timeout", &self.timeout)
            .field("deadline", &self.deadline)
            .field("has_on_headers", &self.on_headers.is_some())
            .finish()
    }
}

impl SimpleCallOptions {
    /// Creates default [`SimpleCallOptions`].
    pub fn new() -> Self {
        Self::default()
    }

    /// Sets per-call [`Headers`] (overriding matching client default header keys).
    pub fn with_headers(mut self, headers: impl Into<Headers>) -> Self {
        self.headers = headers.into();
        self
    }

    /// Sets a single per-call header key.
    pub fn with_header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.headers.set(name, value);
        self
    }

    /// Sets a relative timeout for this call.
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = Some(timeout);
        self
    }

    /// Sets an absolute [`SystemTime`] deadline for this call.
    pub fn with_deadline(mut self, deadline: SystemTime) -> Self {
        self.deadline = Some(deadline);
        self
    }

    /// Registers a callback invoked once HTTP response headers arrive.
    pub fn with_on_headers(mut self, cb: impl Fn(&Headers) + Send + Sync + 'static) -> Self {
        self.on_headers = Some(Arc::new(cb));
        self
    }
}

// =============================================================================
// SimpleRpcClient
// =============================================================================

/// Simple HTTP/1.1 SkirRPC client for unary RPCs (`POST`).
///
/// Compatible with **both** HTTP/1.1 SkirRPC services ([`Service`][super::Service])
/// and HTTP/2 SkirRPC services (`RpcServer` in `skir-rpc`).
///
/// For streaming RPCs, single-connection HTTP/2 multiplexing, `dns:///` load
/// balancing, message compression, interceptors, trailing headers, and typed
/// [`RpcError`] details, use `StreamingRpcClient` in the `skir-rpc` crate.
///
/// # Example
///
/// ```no_run
/// use skir_client::{Method, Serializer, SimpleRpcClient};
///
/// # async fn example() -> Result<(), Box<dyn std::error::Error>> {
/// let client = SimpleRpcClient::new("http://127.0.0.1:8787/myapi")?;
/// let echo = Method::new("Echo", 1, Serializer::string(), Serializer::string(), "");
/// let reply = client.invoke_remote(&echo, &"hello".to_owned()).await?;
/// # Ok(())
/// # }
/// ```
#[derive(Clone, Debug)]
pub struct SimpleRpcClient {
    service_url: String,
    options: SimpleRpcClientOptions,
    http_client: reqwest::Client,
}

impl SimpleRpcClient {
    /// Creates a [`SimpleRpcClient`] pointing at `service_url` with default options.
    ///
    /// # Errors
    ///
    /// Returns an error if `service_url` does not use `http://` or `https://`,
    /// or if it contains a query string (`?`) or fragment (`#`).
    pub fn new(service_url: impl Into<String>) -> Result<Self, String> {
        Self::with_options(service_url, SimpleRpcClientOptions::new())
    }

    /// Creates a [`SimpleRpcClient`] pointing at `service_url` with custom
    /// [`SimpleRpcClientOptions`].
    ///
    /// # Errors
    ///
    /// Returns an error if `service_url` does not use `http://` or `https://`,
    /// or if it contains a query string (`?`) or fragment (`#`).
    pub fn with_options(
        service_url: impl Into<String>,
        options: SimpleRpcClientOptions,
    ) -> Result<Self, String> {
        let url = validate_service_url(service_url.into())?;
        let http_client = options.http_client.clone().unwrap_or_default();
        Ok(Self {
            service_url: url,
            options,
            http_client,
        })
    }

    /// Returns the base service URL configured on this client.
    pub fn service_url(&self) -> &str {
        &self.service_url
    }

    /// Invokes unary `method` on the remote server over HTTP/1.1 `POST` with
    /// default call options.
    pub async fn invoke_remote<Req, Resp>(
        &self,
        method: &Method<Req, Resp>,
        request: &Req,
    ) -> Result<Resp, RpcError>
    where
        Req: 'static,
        Resp: 'static,
    {
        self.invoke_remote_with_options(method, request, SimpleCallOptions::new())
            .await
    }

    /// Invokes unary `method` on the remote server over HTTP/1.1 `POST` with
    /// custom [`SimpleCallOptions`] (per-call headers, timeout/deadline,
    /// `on_headers` callback).
    pub async fn invoke_remote_with_options<Req, Resp>(
        &self,
        method: &Method<Req, Resp>,
        request: &Req,
        options: SimpleCallOptions,
    ) -> Result<Resp, RpcError>
    where
        Req: 'static,
        Resp: 'static,
    {
        let effective_remaining = resolve_remaining_timeout(
            options.timeout.or(self.options.default_timeout),
            options.deadline,
            &method.name,
        )?;

        let mut merged_headers = self.options.default_headers.clone();
        if !options.headers.is_empty() {
            merged_headers = merged_headers.overridden_with(&options.headers);
        }
        if let Some(rem) = effective_remaining {
            if !merged_headers.has("skir-timeout") {
                merged_headers.set("skir-timeout", format_timeout_header(rem));
            }
        }

        let request_json = method
            .request_serializer
            .to_json(request, JsonFlavor::Dense);
        let wire_body = format!("{}:{}::{}", method.name, method.number, request_json);

        let mut req_builder = self.http_client.post(&self.service_url);
        if !merged_headers.has("content-type") {
            req_builder = req_builder.header("content-type", "text/plain; charset=utf-8");
        }
        req_builder = req_builder.body(wire_body);

        let mut header_map = reqwest::header::HeaderMap::new();
        for (k, v) in merged_headers.iter() {
            if let (Ok(hname), Ok(hval)) = (
                reqwest::header::HeaderName::from_bytes(k.as_bytes()),
                reqwest::header::HeaderValue::from_str(v),
            ) {
                header_map.append(hname, hval);
            }
        }
        req_builder = req_builder.headers(header_map);
        if let Some(rem) = effective_remaining {
            req_builder = req_builder.timeout(rem);
        }

        let resp = req_builder
            .send()
            .await
            .map_err(|e| map_reqwest_error(e, &method.name))?;

        let mut resp_headers = Headers::new();
        for (name, val) in resp.headers() {
            if let Ok(s) = val.to_str() {
                resp_headers.append(name.as_str(), s);
            }
        }
        if let Some(on_headers) = &options.on_headers {
            on_headers(&resp_headers);
        }

        let status = resp.status();
        if status.is_success() {
            let resp_body = resp
                .text()
                .await
                .map_err(|e| map_reqwest_error(e, &method.name))?;
            let policy = if self.options.keep_unrecognized_values {
                UnrecognizedValues::Keep
            } else {
                UnrecognizedValues::Drop
            };
            method
                .response_serializer
                .from_json(&resp_body, policy)
                .map_err(|e| {
                    RpcError::new(
                        RpcErrorCode::Internal,
                        format!("failed to decode response: {e}"),
                    )
                })
        } else {
            let http_status = status.as_u16();
            let is_text_plain = resp_headers
                .get_first("content-type")
                .map(|ct| ct.to_ascii_lowercase().contains("text/plain"))
                .unwrap_or(false);
            let detail_text = if is_text_plain {
                resp.text().await.unwrap_or_default()
            } else {
                String::new()
            };
            let code = resp_headers
                .get_first("skir-status")
                .or_else(|| resp_headers.get_first("x-skir-rpc-code"))
                .and_then(parse_header_error_code)
                .unwrap_or_else(|| RpcErrorCode::from_http_status(http_status));
            let message = resp_headers
                .get_first("skir-message")
                .filter(|m| !m.is_empty())
                .map(percent_decode_status_message)
                .unwrap_or_else(|| {
                    if detail_text.is_empty() {
                        format!("HTTP status {http_status}")
                    } else {
                        detail_text
                    }
                });
            let details = resp_headers
                .get_first("skir-error-details-bin")
                .or_else(|| resp_headers.get_first("skir-status-details-bin"))
                .and_then(decode_base64)
                .map(|raw| decode_error_details_wire(&raw))
                .unwrap_or_default();
            let mut err = RpcError::new(code, message)
                .with_status_code(http_status)
                .with_headers(resp_headers);
            if !details.is_empty() {
                err = err.with_packed_details(details);
            }
            Err(err)
        }
    }

    /// No-op close method for lifecycle symmetry with `StreamingRpcClient`.
    pub async fn close(&self) {}
}

// =============================================================================
// ServiceClient (Deprecated backward-compatibility wrapper)
// =============================================================================

/// Sends unary RPCs to a SkirRPC service.
///
/// Retained with its original signature for backward compatibility; prefer
/// [`SimpleRpcClient`] in new code.
#[deprecated(note = "Use SimpleRpcClient instead")]
pub struct ServiceClient {
    service_url: String,
    default_headers: Vec<(String, String)>,
    http_client: reqwest::Client,
}

#[allow(deprecated)]
impl ServiceClient {
    /// Creates a `ServiceClient` pointing at `service_url`.
    ///
    /// # Errors
    ///
    /// Returns an error if `service_url` contains a query string.
    pub fn new(service_url: impl Into<String>) -> Result<Self, String> {
        let url = service_url.into();
        if url.contains('?') {
            return Err("service URL must not contain a query string".to_owned());
        }
        Ok(Self {
            service_url: url,
            default_headers: Vec::new(),
            http_client: reqwest::Client::new(),
        })
    }

    /// Adds a default HTTP header sent with every invocation.
    ///
    /// Can be chained: `client.with_default_header("Authorization", "Bearer …")`.
    pub fn with_default_header(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        self.default_headers.push((key.into(), value.into()));
        self
    }

    /// Invokes `method` on the remote service with the given `request`.
    ///
    /// `extra_headers` is a slice of `(name, value)` pairs added to the default
    /// headers for this specific call only.
    pub async fn invoke_remote<Req, Resp>(
        &self,
        method: &Method<Req, Resp>,
        request: &Req,
        extra_headers: &[(&str, &str)],
    ) -> Result<Resp, RpcError>
    where
        Req: 'static,
        Resp: 'static,
    {
        let request_json = method
            .request_serializer
            .to_json(request, JsonFlavor::Dense);
        let wire_body = format!("{}:{}::{}", method.name, method.number, request_json);

        let mut req_builder = self
            .http_client
            .post(&self.service_url)
            .header("Content-Type", "text/plain; charset=utf-8");
        for (k, v) in &self.default_headers {
            req_builder = req_builder.header(k.as_str(), v.as_str());
        }
        for &(k, v) in extra_headers {
            req_builder = req_builder.header(k, v);
        }

        let resp = req_builder.body(wire_body).send().await.map_err(|e| {
            let status_code = e.status().map(|s| s.as_u16()).unwrap_or(0);
            let code = if e.is_timeout() {
                RpcErrorCode::DeadlineExceeded
            } else if status_code != 0 {
                RpcErrorCode::from_http_status(status_code)
            } else {
                RpcErrorCode::Unavailable
            };
            RpcError::new(code, e.to_string()).with_status_code(status_code)
        })?;

        let status = resp.status();
        if !status.is_success() {
            let status_code = status.as_u16();
            let mut resp_headers = Headers::new();
            for (name, val) in resp.headers() {
                if let Ok(s) = val.to_str() {
                    resp_headers.append(name.as_str(), s);
                }
            }
            let message = if resp
                .headers()
                .get("content-type")
                .and_then(|ct| ct.to_str().ok())
                .map(|ct| ct.to_ascii_lowercase().contains("text/plain"))
                .unwrap_or(false)
            {
                resp.text().await.unwrap_or_default()
            } else {
                String::new()
            };
            return Err(
                RpcError::new(RpcErrorCode::from_http_status(status_code), message)
                    .with_status_code(status_code)
                    .with_headers(resp_headers),
            );
        }

        let resp_body = resp.text().await.map_err(|e| {
            RpcError::new(
                RpcErrorCode::Unavailable,
                format!("failed to read response body: {e}"),
            )
            .with_status_code(0)
        })?;

        method
            .response_serializer
            .from_json(&resp_body, UnrecognizedValues::Keep)
            .map_err(|e| {
                RpcError::new(
                    RpcErrorCode::Internal,
                    format!("failed to decode response: {e}"),
                )
                .with_status_code(0)
            })
    }
}

// =============================================================================
// Internal Helpers
// =============================================================================

fn validate_service_url(url: String) -> Result<String, String> {
    let trimmed = url.trim();
    if trimmed.contains('?') {
        return Err("Service URL must not contain a query string".to_owned());
    }
    if trimmed.contains('#') {
        return Err("Service URL must not contain a URL fragment".to_owned());
    }
    let lower = trimmed.to_ascii_lowercase();
    let rest = if let Some(r) = lower.strip_prefix("http://") {
        r
    } else if let Some(r) = lower.strip_prefix("https://") {
        r
    } else {
        return Err(format!(
            "Service URL must start with 'http://' or 'https://': '{trimmed}'"
        ));
    };
    let host_part = rest.split('/').next().unwrap_or("");
    if host_part.is_empty() {
        return Err(format!("Service URL is missing host: '{trimmed}'"));
    }
    Ok(trimmed.to_owned())
}

fn resolve_remaining_timeout(
    timeout: Option<Duration>,
    deadline: Option<SystemTime>,
    method_name: &str,
) -> Result<Option<Duration>, RpcError> {
    let mut result: Option<Duration> = None;
    if let Some(dl) = deadline {
        match dl.duration_since(SystemTime::now()) {
            Ok(rem) if !rem.is_zero() => {
                result = Some(rem);
            }
            _ => {
                return Err(RpcError::new(
                    RpcErrorCode::DeadlineExceeded,
                    format!("Deadline exceeded before calling {method_name}"),
                ));
            }
        }
    }
    if let Some(t) = timeout {
        if t.is_zero() {
            return Err(RpcError::new(
                RpcErrorCode::DeadlineExceeded,
                format!("Deadline exceeded before calling {method_name}"),
            ));
        }
        result = Some(match result {
            Some(existing) => existing.min(t),
            None => t,
        });
    }
    Ok(result)
}

fn map_reqwest_error(e: reqwest::Error, method_name: &str) -> RpcError {
    if e.is_timeout() {
        RpcError::new(
            RpcErrorCode::DeadlineExceeded,
            format!("Deadline exceeded calling {method_name}: {e}"),
        )
    } else {
        RpcError::new(
            RpcErrorCode::Unavailable,
            format!("Network error calling {method_name}: {e}"),
        )
    }
}

/// Formats a `Duration` into the compact `skir-timeout` wire format (`<1..8 digits><unit>`).
pub(crate) fn format_timeout_header(duration: Duration) -> String {
    let millis = duration.as_millis();
    if millis == 0 {
        let micros = duration.as_micros();
        if micros == 0 {
            let nanos = duration.as_nanos().max(1);
            if nanos < 100_000_000 {
                return format!("{nanos}n");
            }
        } else if micros < 100_000_000 {
            return format!("{micros}u");
        }
        return "1m".to_owned();
    }
    if millis < 100_000_000 {
        return format!("{millis}m");
    }
    let seconds = millis.div_ceil(1_000);
    if seconds < 100_000_000 {
        return format!("{seconds}S");
    }
    let minutes = seconds.div_ceil(60);
    if minutes < 100_000_000 {
        return format!("{minutes}M");
    }
    let hours = minutes.div_ceil(60).min(99_999_999);
    format!("{hours}H")
}

fn parse_header_error_code(raw: &str) -> Option<RpcErrorCode> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return trimmed
            .parse::<i64>()
            .ok()
            .and_then(RpcErrorCode::from_wire_number);
    }
    RpcErrorCode::from_code_str(trimmed)
}

fn percent_decode_status_message(encoded: &str) -> String {
    let bytes = encoded.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return encoded.to_owned();
            }
            let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) else {
                return encoded.to_owned();
            };
            let Ok(val) = u8::from_str_radix(hex_str, 16) else {
                return encoded.to_owned();
            };
            out.push(val);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| encoded.to_owned())
}

fn decode_base64(input: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(input.len() * 3 / 4);
    let mut buf: u32 = 0;
    let mut bits: u8 = 0;
    for b in input.bytes() {
        if b.is_ascii_whitespace() {
            continue;
        }
        if b == b'=' {
            break;
        }
        let val: u32 = match b {
            b'A'..=b'Z' => (b - b'A') as u32,
            b'a'..=b'z' => (b - b'a' + 26) as u32,
            b'0'..=b'9' => (b - b'0' + 52) as u32,
            b'+' => 62,
            b'/' => 63,
            _ => return None,
        };
        buf = (buf << 6) | val;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xff) as u8);
        }
    }
    Some(out)
}

fn decode_error_details_wire(buf: &[u8]) -> Vec<PackedErrorDetail> {
    if buf.len() < 2 {
        return Vec::new();
    }
    let count = u16::from_be_bytes([buf[0], buf[1]]) as usize;
    let mut offset = 2usize;
    let mut out = Vec::with_capacity(count.min(16));
    for _ in 0..count {
        if offset + 2 > buf.len() {
            break;
        }
        let id_len = u16::from_be_bytes([buf[offset], buf[offset + 1]]) as usize;
        offset += 2;
        if offset + id_len + 4 > buf.len() {
            break;
        }
        let type_id = String::from_utf8_lossy(&buf[offset..offset + id_len]).into_owned();
        offset += id_len;
        let payload_len = u32::from_be_bytes([
            buf[offset],
            buf[offset + 1],
            buf[offset + 2],
            buf[offset + 3],
        ]) as usize;
        offset += 4;
        if offset + payload_len > buf.len() {
            break;
        }
        let payload = buf[offset..offset + payload_len].to_vec();
        offset += payload_len;
        out.push(PackedErrorDetail { type_id, payload });
    }
    out
}
