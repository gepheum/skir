use std::borrow::Borrow;
use std::collections::{HashMap, HashSet, VecDeque};
use std::future::Future;
use std::net::{IpAddr, SocketAddr};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, SystemTime};

use bytes::Bytes;
use futures_core::Stream;
use futures_util::StreamExt;
use rustls::pki_types::ServerName;
use skir_client::{
    AnyMethod, BidiStreamingMethod, Headers, Method, RequestStreamingMethod,
    ResponseStreamingMethod, RpcError, RpcErrorCode,
};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot, Notify};
use tokio_rustls::TlsConnector;

use crate::compression::{CompressionCodec, CompressionRegistry};
use crate::framing::{
    deserialize_message, encode_envelope_frame, serialize_message, DecodedFrame, EndStreamEnvelope,
    FrameDecoder, CONTENT_TYPE_SKIR, DEFAULT_MAX_MESSAGE_BYTES, DEFAULT_MIN_COMPRESSION_BYTES,
};
use crate::health::{health_check_method, health_watch_method, ServingStatus};
use crate::server::{BoxMessage, ServerCallContext};
use crate::status::{
    append_custom_headers_to_http_map, decode_error_details_base64, decode_status_message,
    headers_from_http_map, parse_wire_status_str, percent_encode_uri_component, RpcStatus,
};
use crate::timeout::{format_timeout_header, now_epoch_ms, resolve_effective_deadline_epoch_ms};
use crate::tls::TlsClientOptions;

const DEFAULT_MAX_SESSIONS_PER_ENDPOINT: usize = 4;
const DEFAULT_DNS_REFRESH_INTERVAL: Duration = Duration::from_secs(30);
const DEFAULT_KEEPALIVE_TIMEOUT: Duration = Duration::from_secs(5);
const DEFAULT_STREAM_HIGH_WATER_MARK: usize = 16;

// =============================================================================
// RpcCancellationToken
// =============================================================================

struct TokenInner {
    cancelled: AtomicBool,
    reason: Mutex<Option<RpcError>>,
    notify: Notify,
}

/// Cooperative cancellation token for cancelling in-flight client RPCs via
/// [`CallOptions::with_cancellation_token`].
#[derive(Clone)]
pub struct RpcCancellationToken {
    inner: Arc<TokenInner>,
}

impl Default for RpcCancellationToken {
    fn default() -> Self {
        Self::new()
    }
}

impl std::fmt::Debug for RpcCancellationToken {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RpcCancellationToken")
            .field("is_cancelled", &self.is_cancelled())
            .finish()
    }
}

impl RpcCancellationToken {
    /// Creates a new uncancelled [`RpcCancellationToken`].
    pub fn new() -> Self {
        Self {
            inner: Arc::new(TokenInner {
                cancelled: AtomicBool::new(false),
                reason: Mutex::new(None),
                notify: Notify::new(),
            }),
        }
    }

    /// Cancels any RPC watching this token with `RpcErrorCode::Cancelled`.
    pub fn cancel(&self) {
        self.cancel_with_reason("Call cancelled");
    }

    /// Cancels any RPC watching this token with a custom cancellation message.
    pub fn cancel_with_reason(&self, message: impl Into<String>) {
        self.cancel_with_error(RpcError::new(RpcErrorCode::Cancelled, message));
    }

    pub(crate) fn cancel_with_error(&self, err: RpcError) {
        if self
            .inner
            .cancelled
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
        {
            *self.inner.reason.lock().unwrap() = Some(err);
            self.inner.notify.notify_waiters();
        }
    }

    /// Returns `true` if this token has been cancelled.
    pub fn is_cancelled(&self) -> bool {
        self.inner.cancelled.load(Ordering::SeqCst)
    }

    /// Awaits cancellation of this token. Completes immediately if already cancelled.
    pub async fn cancelled(&self) {
        if self.is_cancelled() {
            return;
        }
        let notified = self.inner.notify.notified();
        if self.is_cancelled() {
            return;
        }
        notified.await;
    }

    pub(crate) fn error(&self) -> RpcError {
        self.inner
            .reason
            .lock()
            .unwrap()
            .clone()
            .unwrap_or_else(|| RpcError::new(RpcErrorCode::Cancelled, "Call cancelled"))
    }
}

// =============================================================================
// RetryPolicy, LoadBalancingPolicy & CallOptions
// =============================================================================

/// Client-side load-balancing policy across multiple static or `dns:///`
/// endpoints.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub enum LoadBalancingPolicy {
    /// Distributes outgoing RPCs evenly across healthy endpoints (default).
    #[default]
    RoundRobin,
    /// Uses the first reachable endpoint until it disconnects.
    PickFirst,
}

/// Policy controlling automatic client retries on transient unary RPC failures.
#[derive(Debug, Clone)]
pub struct RetryPolicy {
    /// Maximum total attempts (including the initial attempt). Defaults to `3`
    /// when constructed via [`RetryPolicy::new`].
    pub max_attempts: usize,
    /// Initial backoff delay before attempt #2. Defaults to `50ms`.
    pub initial_backoff: Duration,
    /// Maximum backoff cap. Defaults to `2s`.
    pub max_backoff: Duration,
    /// Exponential backoff multiplier. Defaults to `2.0`.
    pub backoff_multiplier: f64,
    /// Status codes eligible for retry. Defaults to `[RpcErrorCode::Unavailable]`.
    pub retryable_status_codes: Vec<RpcErrorCode>,
    /// Adds `+/-20%` random jitter to backoff intervals. Defaults to `true`.
    pub jitter: bool,
}

impl Default for RetryPolicy {
    fn default() -> Self {
        Self::new(3)
    }
}

impl RetryPolicy {
    /// Creates a [`RetryPolicy`] with the given `max_attempts` and standard
    /// exponential backoff defaults (`50ms` initial, `2s` max, `2.0x` multiplier,
    /// `jitter = true`, retrying [`RpcErrorCode::Unavailable`]).
    pub fn new(max_attempts: usize) -> Self {
        Self {
            max_attempts: max_attempts.max(1),
            initial_backoff: Duration::from_millis(50),
            max_backoff: Duration::from_millis(2_000),
            backoff_multiplier: 2.0,
            retryable_status_codes: vec![RpcErrorCode::Unavailable],
            jitter: true,
        }
    }

    /// Sets the initial backoff duration before attempt #2.
    pub fn with_initial_backoff(mut self, backoff: Duration) -> Self {
        self.initial_backoff = backoff;
        self
    }

    /// Sets the maximum backoff cap.
    pub fn with_max_backoff(mut self, max_backoff: Duration) -> Self {
        self.max_backoff = max_backoff;
        self
    }

    /// Sets the exponential backoff multiplier.
    pub fn with_backoff_multiplier(mut self, multiplier: f64) -> Self {
        self.backoff_multiplier = multiplier;
        self
    }

    /// Sets the status codes eligible for retry.
    pub fn with_retryable_status_codes(
        mut self,
        codes: impl IntoIterator<Item = RpcErrorCode>,
    ) -> Self {
        self.retryable_status_codes = codes.into_iter().collect();
        self
    }

    /// Enables or disables `+/-20%` backoff jitter.
    pub fn with_jitter(mut self, jitter: bool) -> Self {
        self.jitter = jitter;
        self
    }
}

#[derive(Clone, Debug)]
enum RetryOverride {
    Inherit,
    Disabled,
    Custom(RetryPolicy),
}

/// Per-call options accepted by [`StreamingRpcClient`].
#[derive(Clone)]
pub struct CallOptions {
    /// Additional per-call HTTP headers overriding matching client default
    /// header keys.
    pub headers: Headers,
    /// Relative timeout duration for this call.
    pub timeout: Option<Duration>,
    /// Absolute wall-clock deadline for this call.
    pub deadline: Option<SystemTime>,
    /// Inherited deadline from an incoming [`ServerCallContext`].
    parent_deadline_epoch_ms: Option<i64>,
    /// Inherited cooperative cancellation token from an incoming [`ServerCallContext`].
    parent_cancel_token: Option<RpcCancellationToken>,
    /// External cancellation token to abort the in-flight RPC (`RST_STREAM(CANCEL)`).
    pub cancellation_token: Option<RpcCancellationToken>,
    retry_override: RetryOverride,
    /// Per-call request compression override (`"identity"`, `"gzip"`,
    /// `"deflate"`, `"br"`, or custom codec name).
    pub request_compression: Option<String>,
    /// Per-call `wait_for_ready` override.
    pub wait_for_ready: Option<bool>,
    /// Invoked once initial response headers arrive.
    pub on_headers: Option<Arc<dyn Fn(&Headers) + Send + Sync>>,
    /// Invoked once trailing response headers arrive at stream completion.
    pub on_trailers: Option<Arc<dyn Fn(&Headers) + Send + Sync>>,
}

impl Default for CallOptions {
    fn default() -> Self {
        Self::new()
    }
}

impl std::fmt::Debug for CallOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CallOptions")
            .field("headers", &self.headers)
            .field("timeout", &self.timeout)
            .field("deadline", &self.deadline)
            .field("parent_deadline_epoch_ms", &self.parent_deadline_epoch_ms)
            .field("request_compression", &self.request_compression)
            .field("wait_for_ready", &self.wait_for_ready)
            .finish()
    }
}

impl CallOptions {
    /// Creates default [`CallOptions`].
    pub fn new() -> Self {
        Self {
            headers: Headers::new(),
            timeout: None,
            deadline: None,
            parent_deadline_epoch_ms: None,
            parent_cancel_token: None,
            cancellation_token: None,
            retry_override: RetryOverride::Inherit,
            request_compression: None,
            wait_for_ready: None,
            on_headers: None,
            on_trailers: None,
        }
    }

    /// Sets per-call [`Headers`] overriding matching client default header keys.
    pub fn with_headers(mut self, headers: impl Into<Headers>) -> Self {
        self.headers = headers.into();
        self
    }

    /// Sets a single per-call header key.
    pub fn with_header(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.headers.set(name, value);
        self
    }

    /// Sets a relative timeout duration for this call.
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = Some(timeout);
        self
    }

    /// Sets an absolute [`SystemTime`] deadline for this call.
    pub fn with_deadline(mut self, deadline: SystemTime) -> Self {
        self.deadline = Some(deadline);
        self
    }

    /// Propagates the remaining deadline budget and cooperative cancellation
    /// from an incoming [`ServerCallContext`] to this outgoing downstream RPC.
    pub fn with_parent_context<AuthMeta>(mut self, parent: &ServerCallContext<AuthMeta>) -> Self {
        self.parent_deadline_epoch_ms = parent.deadline_epoch_ms();
        let token = RpcCancellationToken::new();
        let token_clone = token.clone();
        parent.add_cancel_callback(move || {
            token_clone.cancel_with_reason("Parent server call cancelled");
        });
        self.parent_cancel_token = Some(token);
        self
    }

    /// Attaches an external [`RpcCancellationToken`] to cancel this call.
    pub fn with_cancellation_token(mut self, token: RpcCancellationToken) -> Self {
        self.cancellation_token = Some(token);
        self
    }

    /// Overrides the unary [`RetryPolicy`] for this call.
    pub fn with_retry_policy(mut self, policy: RetryPolicy) -> Self {
        self.retry_override = RetryOverride::Custom(policy);
        self
    }

    /// Disables unary retries for this specific call even if a client-wide
    /// `retry_policy` is configured.
    pub fn without_retries(mut self) -> Self {
        self.retry_override = RetryOverride::Disabled;
        self
    }

    /// Overrides the request payload compression codec for this call.
    pub fn with_request_compression(mut self, codec_name: impl Into<String>) -> Self {
        self.request_compression = Some(codec_name.into());
        self
    }

    /// Overrides `wait_for_ready` for this call.
    pub fn with_wait_for_ready(mut self, wait: bool) -> Self {
        self.wait_for_ready = Some(wait);
        self
    }

    /// Registers a callback invoked once initial response headers arrive.
    pub fn with_on_headers(mut self, cb: impl Fn(&Headers) + Send + Sync + 'static) -> Self {
        self.on_headers = Some(Arc::new(cb));
        self
    }

    /// Registers a callback invoked once trailing response headers arrive.
    pub fn with_on_trailers(mut self, cb: impl Fn(&Headers) + Send + Sync + 'static) -> Self {
        self.on_trailers = Some(Arc::new(cb));
        self
    }
}

// =============================================================================
// Client Interceptors
// =============================================================================

/// Boxed type-erased outbound request stream passed through [`ClientInterceptor`]s.
pub type BoxClientRequestStream = Pin<Box<dyn Stream<Item = BoxMessage> + Send>>;

/// Boxed type-erased inbound response stream returned through [`ClientInterceptor`]s.
pub type BoxClientResponseStream = Pin<Box<dyn Stream<Item = Result<BoxMessage, RpcError>> + Send>>;

/// Outgoing call metadata passed to [`ClientInterceptor::intercept`].
pub struct ClientInterceptCall {
    /// The RPC method descriptor being invoked.
    pub method: Arc<dyn AnyMethod>,
    /// Mutable outgoing request headers. Interceptors may add or modify headers
    /// before passing `call` to `next`.
    pub headers: Headers,
    /// Effective deadline in Unix epoch milliseconds, if set.
    pub deadline_epoch_ms: Option<i64>,
}

#[derive(Clone)]
struct SharedHeadersSlot {
    value: Arc<Mutex<Option<Result<Headers, RpcError>>>>,
    notify: Arc<Notify>,
}

impl SharedHeadersSlot {
    fn new() -> Self {
        Self {
            value: Arc::new(Mutex::new(None)),
            notify: Arc::new(Notify::new()),
        }
    }

    fn resolve(&self, headers: Headers) {
        let mut guard = self.value.lock().unwrap();
        if guard.is_none() {
            *guard = Some(Ok(headers));
            drop(guard);
            self.notify.notify_waiters();
        }
    }

    fn reject(&self, err: RpcError) {
        let mut guard = self.value.lock().unwrap();
        if guard.is_none() {
            *guard = Some(Err(err));
            drop(guard);
            self.notify.notify_waiters();
        }
    }

    async fn wait(&self) -> Result<Headers, RpcError> {
        loop {
            if let Some(res) = self.value.lock().unwrap().clone() {
                return res;
            }
            let notified = self.notify.notified();
            if let Some(res) = self.value.lock().unwrap().clone() {
                return res;
            }
            notified.await;
        }
    }
}

/// Low-level duplex stream handle returned through the [`ClientInterceptor`] chain.
pub struct InterceptedClientStream {
    headers_slot: SharedHeadersSlot,
    trailers_slot: SharedHeadersSlot,
    /// Inbound response message stream.
    pub responses: BoxClientResponseStream,
    cancel_token: RpcCancellationToken,
}

impl InterceptedClientStream {
    /// Awaits initial response headers from the server.
    pub async fn headers(&self) -> Result<Headers, RpcError> {
        self.headers_slot.wait().await
    }

    /// Awaits trailing response headers from the server.
    pub async fn trailers(&self) -> Result<Headers, RpcError> {
        self.trailers_slot.wait().await
    }

    /// Cancels the underlying transport stream (`RST_STREAM(CANCEL)`).
    pub fn cancel(&self, reason: Option<&str>) {
        self.cancel_token
            .cancel_with_reason(reason.unwrap_or("Call cancelled"));
    }
}

/// Downstream continuation passed to [`ClientInterceptor::intercept`].
pub type ClientInterceptorNext = Arc<
    dyn Fn(ClientInterceptCall, BoxClientRequestStream) -> InterceptedClientStream + Send + Sync,
>;

/// Unified client-side interceptor wrapping unary, response-streaming,
/// request-streaming, and bidirectional-streaming RPCs.
pub trait ClientInterceptor: Send + Sync {
    /// Intercepts an outgoing RPC call. Modify `call.headers` or wrap
    /// `requests` / `InterceptedClientStream::responses` as needed.
    fn intercept(
        &self,
        call: ClientInterceptCall,
        requests: BoxClientRequestStream,
        next: ClientInterceptorNext,
    ) -> InterceptedClientStream;
}

impl<F> ClientInterceptor for F
where
    F: Fn(
            ClientInterceptCall,
            BoxClientRequestStream,
            ClientInterceptorNext,
        ) -> InterceptedClientStream
        + Send
        + Sync,
{
    fn intercept(
        &self,
        call: ClientInterceptCall,
        requests: BoxClientRequestStream,
        next: ClientInterceptorNext,
    ) -> InterceptedClientStream {
        (self)(call, requests, next)
    }
}

// =============================================================================
// Call Handle Types (`ServerStreamingCall`, `ClientWritableCall`, `BidiDuplexCall`)
// =============================================================================

/// Returned by response-streaming (and iterable-input bidirectional-streaming)
/// calls on [`StreamingRpcClient`].
///
/// Implements [`Stream<Item = Result<Res, RpcError>>`] and **automatically
/// cancels the underlying HTTP/2 stream (`RST_STREAM(CANCEL)`) on [`Drop`]** if
/// dropped before reaching normal stream completion (for example, when breaking
/// early out of `while let Some(msg) = call.next().await`).
pub struct ServerStreamingCall<Res> {
    headers_slot: SharedHeadersSlot,
    trailers_slot: SharedHeadersSlot,
    responses: Pin<Box<dyn Stream<Item = Result<Res, RpcError>> + Send>>,
    cancel_token: RpcCancellationToken,
    completed: Arc<AtomicBool>,
}

impl<Res> ServerStreamingCall<Res> {
    /// Awaits initial response [`Headers`] from the server.
    pub async fn headers(&self) -> Result<Headers, RpcError> {
        self.headers_slot.wait().await
    }

    /// Awaits trailing response [`Headers`] at stream completion.
    pub async fn trailers(&self) -> Result<Headers, RpcError> {
        self.trailers_slot.wait().await
    }

    /// Cancels the in-flight stream immediately (`RST_STREAM(CANCEL)`).
    pub fn cancel(&self, reason: Option<&str>) {
        self.completed.store(true, Ordering::SeqCst);
        self.cancel_token
            .cancel_with_reason(reason.unwrap_or("Client cancelled stream"));
    }
}

impl<Res> Stream for ServerStreamingCall<Res> {
    type Item = Result<Res, RpcError>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        match self.responses.as_mut().poll_next(cx) {
            Poll::Ready(Some(Ok(val))) => Poll::Ready(Some(Ok(val))),
            Poll::Ready(Some(Err(err))) => {
                self.completed.store(true, Ordering::SeqCst);
                Poll::Ready(Some(Err(err)))
            }
            Poll::Ready(None) => {
                self.completed.store(true, Ordering::SeqCst);
                Poll::Ready(None)
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

impl<Res> Drop for ServerStreamingCall<Res> {
    fn drop(&mut self) {
        if !self.completed.load(Ordering::SeqCst) {
            self.cancel_token
                .cancel_with_reason("ServerStreamingCall dropped before completion");
        }
    }
}

/// Returned by [`StreamingRpcClient::open_stream`] for a
/// [`RequestStreamingMethod`] (`write` / `end` / `response().await`).
pub struct ClientWritableCall<Req, Res> {
    tx: Mutex<Option<mpsc::Sender<BoxMessage>>>,
    headers_slot: SharedHeadersSlot,
    trailers_slot: SharedHeadersSlot,
    response_rx: Mutex<Option<oneshot::Receiver<Result<Res, RpcError>>>>,
    cancel_token: RpcCancellationToken,
    completed: Arc<AtomicBool>,
    _phantom: std::marker::PhantomData<fn(Req)>,
}

impl<Req: Send + 'static, Res: Send + 'static> ClientWritableCall<Req, Res> {
    /// Writes a request message onto the outbound stream (respecting bounded
    /// stream backpressure).
    pub async fn write(&self, message: Req) -> Result<(), RpcError> {
        if self.cancel_token.is_cancelled() {
            return Err(self.cancel_token.error());
        }
        let sender = self.tx.lock().unwrap().clone();
        let Some(tx) = sender else {
            return Err(RpcError::new(
                RpcErrorCode::FailedPrecondition,
                "Client stream already ended",
            ));
        };
        tokio::select! {
            biased;
            _ = self.cancel_token.cancelled() => Err(self.cancel_token.error()),
            res = tx.reserve() => {
                match res {
                    Ok(permit) => {
                        permit.send(Box::new(message) as BoxMessage);
                        Ok(())
                    }
                    Err(_) => Err(if self.cancel_token.is_cancelled() {
                        self.cancel_token.error()
                    } else {
                        RpcError::new(RpcErrorCode::Unavailable, "Request stream closed")
                    }),
                }
            }
        }
    }

    /// Signals half-close (end of client requests) so the server can finish and
    /// return its unary response.
    pub fn end(&self) {
        *self.tx.lock().unwrap() = None;
    }

    /// Awaits the server's unary response once the call completes.
    ///
    /// Automatically half-closes the request stream if [`end`][Self::end] has
    /// not yet been called.
    pub async fn response(self) -> Result<Res, RpcError> {
        self.end();
        let rx = self.response_rx.lock().unwrap().take();
        let Some(rx) = rx else {
            return Err(RpcError::new(
                RpcErrorCode::FailedPrecondition,
                "Response already awaited",
            ));
        };
        let res = rx.await.unwrap_or_else(|_| {
            Err(RpcError::new(
                RpcErrorCode::Unavailable,
                "Response task cancelled",
            ))
        });
        self.completed.store(true, Ordering::SeqCst);
        res
    }

    /// Awaits initial response [`Headers`] from the server.
    pub async fn headers(&self) -> Result<Headers, RpcError> {
        self.headers_slot.wait().await
    }

    /// Awaits trailing response [`Headers`] from the server.
    pub async fn trailers(&self) -> Result<Headers, RpcError> {
        self.trailers_slot.wait().await
    }

    /// Cancels the in-flight stream immediately (`RST_STREAM(CANCEL)`).
    pub fn cancel(&self, reason: Option<&str>) {
        self.completed.store(true, Ordering::SeqCst);
        self.end();
        self.cancel_token
            .cancel_with_reason(reason.unwrap_or("Client cancelled stream"));
    }
}

impl<Req, Res> Drop for ClientWritableCall<Req, Res> {
    fn drop(&mut self) {
        if !self.completed.load(Ordering::SeqCst) {
            self.cancel_token
                .cancel_with_reason("ClientWritableCall dropped before completion");
        }
    }
}

/// Returned by [`StreamingRpcClient::open_stream`] for a
/// [`BidiStreamingMethod`]: push requests via [`write`][Self::write] /
/// [`end`][Self::end] while reading server responses via
/// [`StreamExt::next`] (`while let Some(reply) = call.next().await`).
///
/// Automatically sends `RST_STREAM(CANCEL)` on [`Drop`] if dropped before the
/// server response stream finishes.
pub struct BidiDuplexCall<Req, Res> {
    tx: Mutex<Option<mpsc::Sender<BoxMessage>>>,
    server_stream: ServerStreamingCall<Res>,
    _phantom: std::marker::PhantomData<fn(Req)>,
}

impl<Req: Send + 'static, Res: Send + 'static> BidiDuplexCall<Req, Res> {
    /// Writes a request message onto the outbound stream (respecting bounded
    /// stream backpressure).
    pub async fn write(&self, message: Req) -> Result<(), RpcError> {
        if self.server_stream.cancel_token.is_cancelled() {
            return Err(self.server_stream.cancel_token.error());
        }
        let sender = self.tx.lock().unwrap().clone();
        let Some(tx) = sender else {
            return Err(RpcError::new(
                RpcErrorCode::FailedPrecondition,
                "Client stream already ended",
            ));
        };
        tokio::select! {
            biased;
            _ = self.server_stream.cancel_token.cancelled() => {
                Err(self.server_stream.cancel_token.error())
            }
            res = tx.reserve() => {
                match res {
                    Ok(permit) => {
                        permit.send(Box::new(message) as BoxMessage);
                        Ok(())
                    }
                    Err(_) => Err(if self.server_stream.cancel_token.is_cancelled() {
                        self.server_stream.cancel_token.error()
                    } else {
                        RpcError::new(RpcErrorCode::Unavailable, "Request stream closed")
                    }),
                }
            }
        }
    }

    /// Signals half-close (end of client requests) while continuing to read
    /// server responses.
    pub fn end(&self) {
        *self.tx.lock().unwrap() = None;
    }

    /// Awaits initial response [`Headers`] from the server.
    pub async fn headers(&self) -> Result<Headers, RpcError> {
        self.server_stream.headers().await
    }

    /// Awaits trailing response [`Headers`] from the server.
    pub async fn trailers(&self) -> Result<Headers, RpcError> {
        self.server_stream.trailers().await
    }

    /// Cancels the in-flight bidirectional stream immediately (`RST_STREAM(CANCEL)`).
    pub fn cancel(&self, reason: Option<&str>) {
        self.end();
        self.server_stream.cancel(reason);
    }
}

impl<Req, Res> Stream for BidiDuplexCall<Req, Res> {
    type Item = Result<Res, RpcError>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        Pin::new(&mut self.server_stream).poll_next(cx)
    }
}

// =============================================================================
// StreamingRpcClientOptions, DNS & Targets
// =============================================================================

/// Resolved endpoint record returned by a custom [`DnsResolver`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedDnsRecord {
    /// Resolved IPv4 or IPv6 address.
    pub address: IpAddr,
    /// Optional per-record TCP port override (e.g. from SRV records or custom
    /// service discovery). When `None`, uses the port from the `dns:///` URL.
    pub port: Option<u16>,
}

impl ResolvedDnsRecord {
    /// Creates a [`ResolvedDnsRecord`] for `address` using the target URL's port.
    pub fn new(address: IpAddr) -> Self {
        Self {
            address,
            port: None,
        }
    }

    /// Creates a [`ResolvedDnsRecord`] with a per-record `port` override.
    pub fn with_port(address: IpAddr, port: u16) -> Self {
        Self {
            address,
            port: Some(port),
        }
    }
}

/// Custom asynchronous DNS / service-discovery resolver function type.
pub type DnsResolver = Arc<
    dyn Fn(
            String,
            u16,
        ) -> Pin<Box<dyn Future<Output = Result<Vec<ResolvedDnsRecord>, String>> + Send>>
        + Send
        + Sync,
>;

/// Configuration options for [`StreamingRpcClient`].
#[derive(Clone)]
pub struct StreamingRpcClientOptions {
    /// Static default HTTP headers attached to every outgoing RPC.
    pub default_headers: Headers,

    /// Client interceptors executed in registration order around every RPC.
    pub interceptors: Vec<Arc<dyn ClientInterceptor>>,

    /// Request payload compression (`"gzip"`, `"br"`, `"deflate"`, `"identity"`,
    /// or custom codec name). Defaults to `"identity"`.
    pub request_compression: String,

    /// Minimum uncompressed payload bytes before compressing a request message.
    /// Defaults to `256`.
    pub min_compression_bytes: usize,

    /// Custom compression codecs registered alongside `"gzip"`, `"deflate"`,
    /// and `"br"`.
    pub compression_codecs: Vec<Arc<dyn CompressionCodec>>,

    /// Whether to retain unrecognized schema fields and enum variants when
    /// deserializing responses. Defaults to `true`.
    pub keep_unrecognized_values: bool,

    /// Default per-call timeout if not overridden in [`CallOptions`].
    pub default_timeout: Option<Duration>,

    /// Maximum inbound uncompressed response message size in bytes. Defaults to `4 MiB`.
    pub max_receive_message_bytes: usize,

    /// Maximum outbound uncompressed request message size in bytes. Defaults to `4 MiB`.
    pub max_send_message_bytes: usize,

    /// Inbound/outbound stream message buffer high-water mark before applying
    /// flow-control backpressure. Defaults to `16`.
    pub stream_high_water_mark: usize,

    /// TLS / mTLS options when connecting to `https://` or `dns+https:///`
    /// (`dnss:///`) endpoints.
    pub tls: Option<TlsClientOptions>,

    /// Load-balancing policy when multiple endpoints or `dns:///` targets are
    /// configured. Defaults to [`LoadBalancingPolicy::RoundRobin`].
    pub load_balancing_policy: LoadBalancingPolicy,

    /// Maximum HTTP/2 sessions opened to a single endpoint when active streams
    /// reach the server's `SETTINGS_MAX_CONCURRENT_STREAMS` limit. Defaults to `4`.
    pub max_sessions_per_endpoint: usize,

    /// Periodic background re-resolution interval for `dns:///` and
    /// `dns+https:///` (`dnss:///`) targets. Defaults to `30s` (`Duration::ZERO`
    /// disables periodic background refresh).
    pub dns_refresh_interval: Duration,

    /// Optional custom DNS / service-discovery resolver for `dns:///` targets.
    /// Defaults to `tokio::net::lookup_host`.
    pub dns_resolver: Option<DnsResolver>,

    /// When `true`, RPC calls made while the server is temporarily unreachable
    /// wait and retry connection establishment with exponential backoff until
    /// connected, call deadline expiry, or cancellation. Defaults to `false`
    /// (fail fast with [`RpcErrorCode::Unavailable`]).
    pub wait_for_ready: bool,

    /// Default unary retry policy. Disabled (`None`) unless configured.
    pub retry_policy: Option<RetryPolicy>,

    /// Interval between HTTP/2 `PING` keepalive frames on pooled sessions.
    /// Disabled (`None`) unless configured.
    pub keepalive_interval: Option<Duration>,

    /// Timeout waiting for an HTTP/2 `PING` ACK before closing a dead session.
    /// Defaults to `5s`.
    pub keepalive_timeout: Duration,
}

impl Default for StreamingRpcClientOptions {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamingRpcClientOptions {
    /// Creates default [`StreamingRpcClientOptions`] (`keep_unrecognized_values = true`).
    pub fn new() -> Self {
        Self {
            default_headers: Headers::new(),
            interceptors: Vec::new(),
            request_compression: "identity".to_owned(),
            min_compression_bytes: DEFAULT_MIN_COMPRESSION_BYTES,
            compression_codecs: Vec::new(),
            keep_unrecognized_values: true,
            default_timeout: None,
            max_receive_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
            max_send_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
            stream_high_water_mark: DEFAULT_STREAM_HIGH_WATER_MARK,
            tls: None,
            load_balancing_policy: LoadBalancingPolicy::RoundRobin,
            max_sessions_per_endpoint: DEFAULT_MAX_SESSIONS_PER_ENDPOINT,
            dns_refresh_interval: DEFAULT_DNS_REFRESH_INTERVAL,
            dns_resolver: None,
            wait_for_ready: false,
            retry_policy: None,
            keepalive_interval: None,
            keepalive_timeout: DEFAULT_KEEPALIVE_TIMEOUT,
        }
    }

    /// Sets static default [`Headers`] sent on every outgoing RPC.
    pub fn with_default_headers(mut self, headers: impl Into<Headers>) -> Self {
        self.default_headers = headers.into();
        self
    }

    /// Sets a single static default header key.
    pub fn with_default_header(
        mut self,
        name: impl Into<String>,
        value: impl Into<String>,
    ) -> Self {
        self.default_headers.set(name, value);
        self
    }

    /// Appends a closure [`ClientInterceptor`].
    pub fn with_interceptor<F>(mut self, interceptor: F) -> Self
    where
        F: Fn(
                ClientInterceptCall,
                BoxClientRequestStream,
                ClientInterceptorNext,
            ) -> InterceptedClientStream
            + Send
            + Sync
            + 'static,
    {
        self.interceptors.push(Arc::new(interceptor));
        self
    }

    /// Appends a trait-object [`ClientInterceptor`].
    pub fn with_interceptor_obj(mut self, interceptor: impl ClientInterceptor + 'static) -> Self {
        self.interceptors.push(Arc::new(interceptor));
        self
    }

    /// Sets the default outbound request compression codec (`"gzip"`, `"br"`,
    /// `"deflate"`, `"identity"`).
    pub fn with_request_compression(mut self, codec_name: impl Into<String>) -> Self {
        self.request_compression = codec_name.into();
        self
    }

    /// Sets the minimum uncompressed payload bytes before compressing requests.
    pub fn with_min_compression_bytes(mut self, min_bytes: usize) -> Self {
        self.min_compression_bytes = min_bytes;
        self
    }

    /// Registers a custom [`CompressionCodec`] alongside `"gzip"`, `"deflate"`,
    /// and `"br"`.
    pub fn with_compression_codec(mut self, codec: Arc<dyn CompressionCodec>) -> Self {
        self.compression_codecs.push(codec);
        self
    }

    /// Configures whether unrecognized schema fields and enum variants are
    /// retained when deserializing responses. Defaults to `true`.
    pub fn with_keep_unrecognized_values(mut self, keep: bool) -> Self {
        self.keep_unrecognized_values = keep;
        self
    }

    /// Sets the default per-call timeout.
    pub fn with_default_timeout(mut self, timeout: Duration) -> Self {
        self.default_timeout = Some(timeout);
        self
    }

    /// Sets the maximum inbound uncompressed response message size in bytes.
    pub fn with_max_receive_message_bytes(mut self, max_bytes: usize) -> Self {
        self.max_receive_message_bytes = max_bytes;
        self
    }

    /// Sets the maximum outbound uncompressed request message size in bytes.
    pub fn with_max_send_message_bytes(mut self, max_bytes: usize) -> Self {
        self.max_send_message_bytes = max_bytes;
        self
    }

    /// Sets the stream message buffer high-water mark (default `16`).
    pub fn with_stream_high_water_mark(mut self, mark: usize) -> Self {
        self.stream_high_water_mark = mark.max(1);
        self
    }

    /// Sets TLS / mTLS options for `https://` and `dns+https:///` (`dnss:///`)
    /// endpoints.
    pub fn with_tls(mut self, tls: TlsClientOptions) -> Self {
        self.tls = Some(tls);
        self
    }

    /// Sets the client-side [`LoadBalancingPolicy`].
    pub fn with_load_balancing_policy(mut self, policy: LoadBalancingPolicy) -> Self {
        self.load_balancing_policy = policy;
        self
    }

    /// Sets the maximum HTTP/2 sessions opened per endpoint (default `4`).
    pub fn with_max_sessions_per_endpoint(mut self, max_sessions: usize) -> Self {
        self.max_sessions_per_endpoint = max_sessions.max(1);
        self
    }

    /// Sets the periodic background DNS re-resolution interval (`Duration::ZERO`
    /// disables periodic refresh).
    pub fn with_dns_refresh_interval(mut self, interval: Duration) -> Self {
        self.dns_refresh_interval = interval;
        self
    }

    /// Sets a custom asynchronous DNS / service-discovery resolver for
    /// `dns:///` targets.
    pub fn with_dns_resolver<F, Fut>(mut self, resolver: F) -> Self
    where
        F: Fn(String, u16) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<Vec<ResolvedDnsRecord>, String>> + Send + 'static,
    {
        self.dns_resolver = Some(Arc::new(move |host, port| Box::pin(resolver(host, port))));
        self
    }

    /// Configures `wait_for_ready` behavior when endpoints are temporarily
    /// unreachable. Defaults to `false`.
    pub fn with_wait_for_ready(mut self, wait: bool) -> Self {
        self.wait_for_ready = wait;
        self
    }

    /// Sets the default unary [`RetryPolicy`].
    pub fn with_retry_policy(mut self, policy: RetryPolicy) -> Self {
        self.retry_policy = Some(policy);
        self
    }

    /// Sets the HTTP/2 `PING` keepalive interval on pooled sessions.
    pub fn with_keepalive_interval(mut self, interval: Duration) -> Self {
        self.keepalive_interval = Some(interval);
        self
    }

    /// Sets the HTTP/2 `PING` ACK timeout before closing a dead session (default `5s`).
    pub fn with_keepalive_timeout(mut self, timeout: Duration) -> Self {
        self.keepalive_timeout = timeout;
        self
    }
}

/// Target specification accepted by [`StreamingRpcClient::new`] and
/// [`StreamingRpcClient::with_options`] (either a single URL / `dns:///` string
/// or a slice/array/`Vec` of endpoint URLs).
pub enum RpcTarget {
    /// Single `http://`, `https://`, `dns:///`, `dns+https:///`, or `dnss:///` URL.
    Single(String),
    /// Static list of multiple endpoint URLs.
    Multiple(Vec<String>),
}

impl From<&str> for RpcTarget {
    fn from(s: &str) -> Self {
        RpcTarget::Single(s.to_owned())
    }
}

impl From<String> for RpcTarget {
    fn from(s: String) -> Self {
        RpcTarget::Single(s)
    }
}

impl From<&String> for RpcTarget {
    fn from(s: &String) -> Self {
        RpcTarget::Single(s.clone())
    }
}

impl From<&[&str]> for RpcTarget {
    fn from(list: &[&str]) -> Self {
        RpcTarget::Multiple(list.iter().map(|s| (*s).to_owned()).collect())
    }
}

impl<const N: usize> From<[&str; N]> for RpcTarget {
    fn from(list: [&str; N]) -> Self {
        RpcTarget::Multiple(list.into_iter().map(ToOwned::to_owned).collect())
    }
}

impl From<Vec<String>> for RpcTarget {
    fn from(list: Vec<String>) -> Self {
        RpcTarget::Multiple(list)
    }
}

impl From<&[String]> for RpcTarget {
    fn from(list: &[String]) -> Self {
        RpcTarget::Multiple(list.to_vec())
    }
}

// =============================================================================
// Sealed Method Dispatch Traits (`InvokeRpcMethod`, `OpenStreamMethod`, `IntoRequestStream`)
// =============================================================================

/// Converts a collection or asynchronous [`Stream`] of request items into an
/// outbound request stream for [`StreamingRpcClient::invoke_remote`].
pub trait IntoRequestStream<Req: Send + 'static> {
    #[doc(hidden)]
    fn into_request_stream(self) -> Pin<Box<dyn Stream<Item = Req> + Send>>;
}

impl<Req: Send + 'static> IntoRequestStream<Req> for Vec<Req> {
    fn into_request_stream(self) -> Pin<Box<dyn Stream<Item = Req> + Send>> {
        Box::pin(futures_util::stream::iter(self))
    }
}

impl<Req: Send + 'static> IntoRequestStream<Req> for VecDeque<Req> {
    fn into_request_stream(self) -> Pin<Box<dyn Stream<Item = Req> + Send>> {
        Box::pin(futures_util::stream::iter(self))
    }
}

impl<Req: Send + 'static, const N: usize> IntoRequestStream<Req> for [Req; N] {
    fn into_request_stream(self) -> Pin<Box<dyn Stream<Item = Req> + Send>> {
        Box::pin(futures_util::stream::iter(self))
    }
}

impl<Req: Clone + Send + 'static> IntoRequestStream<Req> for &[Req] {
    fn into_request_stream(self) -> Pin<Box<dyn Stream<Item = Req> + Send>> {
        let owned = self.to_vec();
        Box::pin(futures_util::stream::iter(owned))
    }
}

impl<Req: Send + 'static> IntoRequestStream<Req> for Pin<Box<dyn Stream<Item = Req> + Send>> {
    fn into_request_stream(self) -> Pin<Box<dyn Stream<Item = Req> + Send>> {
        self
    }
}

mod private {
    pub trait Sealed {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::Method<Req, Res> {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::ResponseStreamingMethod<Req, Res> {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::RequestStreamingMethod<Req, Res> {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::BidiStreamingMethod<Req, Res> {}
}

/// Boxed unary / request-streaming response future returned by
/// [`StreamingRpcClient::invoke_remote`].
pub type UnaryCallFuture<Res> = Pin<Box<dyn Future<Output = Result<Res, RpcError>> + Send>>;

/// Sealed trait enabling unified [`StreamingRpcClient::invoke_remote`] dispatch
/// across all 4 Skir method descriptor types.
pub trait InvokeRpcMethod<Input>: private::Sealed {
    /// Return type (`UnaryCallFuture<Res>` for unary and request-streaming;
    /// `ServerStreamingCall<Res>` for response-streaming and bidi-streaming).
    type Output;

    #[doc(hidden)]
    fn invoke_on_client(
        &self,
        client: &StreamingRpcClient,
        input: Input,
        options: CallOptions,
    ) -> Self::Output;
}

impl<Req, Res, B> InvokeRpcMethod<B> for Method<Req, Res>
where
    Req: Clone + Send + Sync + 'static,
    Res: Send + 'static,
    B: Borrow<Req>,
{
    type Output = UnaryCallFuture<Res>;

    fn invoke_on_client(
        &self,
        client: &StreamingRpcClient,
        input: B,
        options: CallOptions,
    ) -> Self::Output {
        let req = input.borrow().clone();
        let method = self.clone();
        let client = client.clone();
        Box::pin(async move { client.invoke_unary_with_retry(&method, req, options).await })
    }
}

impl<Req, Res, B> InvokeRpcMethod<B> for ResponseStreamingMethod<Req, Res>
where
    Req: Clone + Send + Sync + 'static,
    Res: Send + 'static,
    B: Borrow<Req>,
{
    type Output = ServerStreamingCall<Res>;

    fn invoke_on_client(
        &self,
        client: &StreamingRpcClient,
        input: B,
        options: CallOptions,
    ) -> Self::Output {
        let req = input.borrow().clone();
        let req_stream: BoxClientRequestStream = Box::pin(futures_util::stream::once(async move {
            Box::new(req) as BoxMessage
        }));
        client.start_server_streaming_call(
            Arc::new(self.clone()),
            self.request_serializer.clone(),
            self.response_serializer.clone(),
            req_stream,
            options,
        )
    }
}

impl<Req, Res, S> InvokeRpcMethod<S> for RequestStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    S: IntoRequestStream<Req>,
{
    type Output = UnaryCallFuture<Res>;

    fn invoke_on_client(
        &self,
        client: &StreamingRpcClient,
        input: S,
        options: CallOptions,
    ) -> Self::Output {
        let req_stream: BoxClientRequestStream = Box::pin(
            input
                .into_request_stream()
                .map(|item| Box::new(item) as BoxMessage),
        );
        let method_arc: Arc<dyn AnyMethod> = Arc::new(self.clone());
        let method_name = self.name.clone();
        let req_ser = self.request_serializer.clone();
        let res_ser = self.response_serializer.clone();
        let client = client.clone();
        Box::pin(async move {
            let intercepted = client
                .execute_client_pipeline(method_arc, req_ser, res_ser, req_stream, options)
                .await?;
            collect_single_client_response::<Res>(intercepted, &method_name).await
        })
    }
}

impl<Req, Res, S> InvokeRpcMethod<S> for BidiStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    S: IntoRequestStream<Req>,
{
    type Output = ServerStreamingCall<Res>;

    fn invoke_on_client(
        &self,
        client: &StreamingRpcClient,
        input: S,
        options: CallOptions,
    ) -> Self::Output {
        let req_stream: BoxClientRequestStream = Box::pin(
            input
                .into_request_stream()
                .map(|item| Box::new(item) as BoxMessage),
        );
        client.start_server_streaming_call(
            Arc::new(self.clone()),
            self.request_serializer.clone(),
            self.response_serializer.clone(),
            req_stream,
            options,
        )
    }
}

/// Sealed trait enabling unified [`StreamingRpcClient::open_stream`] dispatch
/// for [`RequestStreamingMethod`] and [`BidiStreamingMethod`].
pub trait OpenStreamMethod: private::Sealed {
    /// Handle type (`ClientWritableCall<Req, Res>` or `BidiDuplexCall<Req, Res>`).
    type Handle;

    #[doc(hidden)]
    fn open_on_client(&self, client: &StreamingRpcClient, options: CallOptions) -> Self::Handle;
}

impl<Req, Res> OpenStreamMethod for RequestStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
{
    type Handle = ClientWritableCall<Req, Res>;

    fn open_on_client(&self, client: &StreamingRpcClient, options: CallOptions) -> Self::Handle {
        client.open_request_stream_impl(self, options)
    }
}

impl<Req, Res> OpenStreamMethod for BidiStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
{
    type Handle = BidiDuplexCall<Req, Res>;

    fn open_on_client(&self, client: &StreamingRpcClient, options: CallOptions) -> Self::Handle {
        client.open_bidi_stream_impl(self, options)
    }
}

// =============================================================================
// Endpoint & HTTP/2 Connection Pool Internals
// =============================================================================

#[derive(Debug, Clone)]
struct ParsedEndpoint {
    origin: String,
    base_path: String,
    is_secure: bool,
    hostname: String,
    port: u16,
}

fn parse_endpoint_url(raw: &str) -> Result<ParsedEndpoint, String> {
    let trimmed = raw.trim();
    if trimmed.contains('?') || trimmed.contains('#') {
        return Err(format!(
            "Endpoint URL must not contain query or fragment: '{trimmed}'"
        ));
    }
    let (is_secure, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = trimmed.strip_prefix("http://") {
        (false, r)
    } else {
        return Err(format!(
            "Unsupported endpoint scheme in '{trimmed}' (expected 'http://', 'https://', 'dns:///', or 'dns+https:///')"
        ));
    };

    let (authority_part, raw_path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, "/"),
    };
    if authority_part.is_empty() {
        return Err(format!("Endpoint URL is missing host: '{trimmed}'"));
    }

    let (hostname, port) = if let Some(bracketed) = authority_part.strip_prefix('[') {
        let Some(end_bracket) = bracketed.find(']') else {
            return Err(format!("Malformed IPv6 host in '{trimmed}'"));
        };
        let host = &bracketed[..end_bracket];
        let after = &bracketed[end_bracket + 1..];
        let p = if let Some(port_str) = after.strip_prefix(':') {
            port_str
                .parse::<u16>()
                .map_err(|_| format!("Invalid port in '{trimmed}'"))?
        } else if after.is_empty() {
            if is_secure {
                443
            } else {
                80
            }
        } else {
            return Err(format!("Malformed authority in '{trimmed}'"));
        };
        (host.to_owned(), p)
    } else if let Some((h, port_str)) = authority_part.rsplit_once(':') {
        let p = port_str
            .parse::<u16>()
            .map_err(|_| format!("Invalid port in '{trimmed}'"))?;
        (h.to_owned(), p)
    } else {
        (authority_part.to_owned(), if is_secure { 443 } else { 80 })
    };

    if hostname.is_empty() {
        return Err(format!("Endpoint URL is missing host: '{trimmed}'"));
    }

    let mut base_path = raw_path.to_owned();
    while base_path.len() > 1 && base_path.ends_with('/') {
        base_path.pop();
    }

    let scheme = if is_secure { "https" } else { "http" };
    let host_for_origin = if hostname.contains(':') {
        format!("[{hostname}]")
    } else {
        hostname.clone()
    };
    let origin = format!("{scheme}://{host_for_origin}:{port}");

    Ok(ParsedEndpoint {
        origin,
        base_path,
        is_secure,
        hostname,
        port,
    })
}

struct PooledH2Connection {
    send_request: h2::client::SendRequest<Bytes>,
    in_flight_streams: AtomicUsize,
    remote_max_streams: Arc<AtomicUsize>,
    healthy: Arc<AtomicBool>,
    driver_task: tokio::task::JoinHandle<()>,
}

struct SubchannelState {
    connections: Vec<Arc<PooledH2Connection>>,
    pending_dials: usize,
    known_max_streams: usize,
    evicted: bool,
}

struct EndpointSubchannel {
    endpoint: ParsedEndpoint,
    state: Mutex<SubchannelState>,
    slot_notify: Notify,
}

impl EndpointSubchannel {
    fn new(endpoint: ParsedEndpoint) -> Arc<Self> {
        Arc::new(Self {
            endpoint,
            state: Mutex::new(SubchannelState {
                connections: Vec::new(),
                pending_dials: 0,
                known_max_streams: 100,
                evicted: false,
            }),
            slot_notify: Notify::new(),
        })
    }
}

struct AcquiredStreamSlot {
    subchannel: Arc<EndpointSubchannel>,
    connection: Arc<PooledH2Connection>,
    released: bool,
}

impl AcquiredStreamSlot {
    fn new(subchannel: Arc<EndpointSubchannel>, connection: Arc<PooledH2Connection>) -> Self {
        connection.in_flight_streams.fetch_add(1, Ordering::SeqCst);
        Self {
            subchannel,
            connection,
            released: false,
        }
    }

    fn mark_connection_unhealthy(&self) {
        self.connection.healthy.store(false, Ordering::SeqCst);
        let mut guard = self.subchannel.state.lock().unwrap();
        guard
            .connections
            .retain(|c| !Arc::ptr_eq(c, &self.connection) && c.healthy.load(Ordering::SeqCst));
        drop(guard);
        self.subchannel.slot_notify.notify_waiters();
    }
}

impl Drop for AcquiredStreamSlot {
    fn drop(&mut self) {
        if !self.released {
            self.released = true;
            self.connection
                .in_flight_streams
                .fetch_sub(1, Ordering::SeqCst);
            self.subchannel.slot_notify.notify_waiters();
        }
    }
}

struct DnsTargetConfig {
    template: ParsedEndpoint,
    is_https: bool,
}

struct PoolState {
    subchannels_by_origin: HashMap<String, Arc<EndpointSubchannel>>,
    subchannels: Vec<Arc<EndpointSubchannel>>,
    dns_refresh_task: Option<tokio::task::JoinHandle<()>>,
}

struct ClientInner {
    dns_config: Option<DnsTargetConfig>,
    options: StreamingRpcClientOptions,
    interceptors: Mutex<Vec<Arc<dyn ClientInterceptor>>>,
    compression_registry: CompressionRegistry,
    tls_connector: Option<TlsConnector>,
    pool: Mutex<PoolState>,
    dns_refresh_lock: tokio::sync::Mutex<()>,
    rr_cursor: AtomicUsize,
    closed: AtomicBool,
}

// =============================================================================
// StreamingRpcClient
// =============================================================================

/// Multiplexed HTTP/2 SkirRPC client supporting all 4 RPC modes (unary,
/// response-streaming, request-streaming, and full-duplex bidirectional
/// streaming), session pooling with `SETTINGS_MAX_CONCURRENT_STREAMS` scaling,
/// `dns:///` & `dns+https:///` (`dnss:///`) service discovery and load
/// balancing, `wait_for_ready`, `PING` keepalives, deadlines & cascading
/// `parent_context`, unary retries, `gzip`/`br`/`deflate` compression,
/// TLS/mTLS, and interceptors.
///
/// Cloning a `StreamingRpcClient` is cheap (`Arc`-backed) and shares the
/// underlying multiplexed HTTP/2 connection pool.
#[derive(Clone)]
pub struct StreamingRpcClient {
    inner: Arc<ClientInner>,
}

impl std::fmt::Debug for StreamingRpcClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StreamingRpcClient")
            .field("active_session_count", &self.active_session_count())
            .field("closed", &self.inner.closed.load(Ordering::SeqCst))
            .finish()
    }
}

impl StreamingRpcClient {
    /// Creates a new [`StreamingRpcClient`] targeting `target` (a single
    /// `"http://..."`, `"https://..."`, `"dns:///..."`, `"dns+https:///..."`,
    /// or `"dnss:///..."` URL, or a list of static endpoint URLs) with default
    /// options.
    pub fn new(target: impl Into<RpcTarget>) -> Result<Self, String> {
        Self::with_options(target, StreamingRpcClientOptions::new())
    }

    /// Creates a new [`StreamingRpcClient`] targeting `target` with custom
    /// [`StreamingRpcClientOptions`].
    pub fn with_options(
        target: impl Into<RpcTarget>,
        options: StreamingRpcClientOptions,
    ) -> Result<Self, String> {
        let target = target.into();
        let mut dns_config = None;
        let mut subchannels_by_origin = HashMap::new();
        let mut subchannels = Vec::new();
        let mut needs_tls = options.tls.is_some();

        match target {
            RpcTarget::Single(raw) => {
                let trimmed = raw.trim();
                if trimmed.starts_with("dns://")
                    || trimmed.starts_with("dns+https://")
                    || trimmed.starts_with("dnss://")
                {
                    let is_https =
                        trimmed.starts_with("dns+https://") || trimmed.starts_with("dnss://");
                    if is_https {
                        needs_tls = true;
                    }
                    let rest = trimmed
                        .strip_prefix("dns+https://")
                        .or_else(|| trimmed.strip_prefix("dnss://"))
                        .or_else(|| trimmed.strip_prefix("dns://"))
                        .unwrap_or("");
                    let host_and_path = rest.strip_prefix('/').unwrap_or(rest);
                    let normalized = format!(
                        "{}://{}",
                        if is_https { "https" } else { "http" },
                        host_and_path
                    );
                    let template = parse_endpoint_url(&normalized)?;
                    dns_config = Some(DnsTargetConfig { template, is_https });
                } else {
                    let ep = parse_endpoint_url(trimmed)?;
                    if ep.is_secure {
                        needs_tls = true;
                    }
                    let sc = EndpointSubchannel::new(ep.clone());
                    subchannels_by_origin.insert(ep.origin, Arc::clone(&sc));
                    subchannels.push(sc);
                }
            }
            RpcTarget::Multiple(list) => {
                if list.is_empty() {
                    return Err("StreamingRpcClient endpoints list must not be empty".to_owned());
                }
                for u in list {
                    let ep = parse_endpoint_url(&u)?;
                    if ep.is_secure {
                        needs_tls = true;
                    }
                    let sc = subchannels_by_origin
                        .entry(ep.origin.clone())
                        .or_insert_with(|| EndpointSubchannel::new(ep))
                        .clone();
                    subchannels.push(sc);
                }
            }
        }

        let tls_connector = if needs_tls {
            let tls_opts = options.tls.clone().unwrap_or_default();
            Some(TlsConnector::from(tls_opts.build_client_config()?))
        } else {
            None
        };

        let compression_registry = CompressionRegistry::new(&options.compression_codecs);
        let interceptors = Mutex::new(options.interceptors.clone());

        Ok(Self {
            inner: Arc::new(ClientInner {
                dns_config,
                options,
                interceptors,
                compression_registry,
                tls_connector,
                pool: Mutex::new(PoolState {
                    subchannels_by_origin,
                    subchannels,
                    dns_refresh_task: None,
                }),
                dns_refresh_lock: tokio::sync::Mutex::new(()),
                rr_cursor: AtomicUsize::new(0),
                closed: AtomicBool::new(false),
            }),
        })
    }

    /// Number of currently open and healthy HTTP/2 sessions across all
    /// endpoints.
    pub fn active_session_count(&self) -> usize {
        let guard = self.inner.pool.lock().unwrap();
        let mut count = 0;
        for sc in guard.subchannels_by_origin.values() {
            let sc_guard = sc.state.lock().unwrap();
            count += sc_guard
                .connections
                .iter()
                .filter(|c| c.healthy.load(Ordering::SeqCst) && !c.driver_task.is_finished())
                .count();
        }
        count
    }

    /// Appends a closure [`ClientInterceptor`] to this client.
    pub fn add_interceptor<F>(&self, interceptor: F) -> &Self
    where
        F: Fn(
                ClientInterceptCall,
                BoxClientRequestStream,
                ClientInterceptorNext,
            ) -> InterceptedClientStream
            + Send
            + Sync
            + 'static,
    {
        self.inner
            .interceptors
            .lock()
            .unwrap()
            .push(Arc::new(interceptor));
        self
    }

    /// Appends a trait-object [`ClientInterceptor`] to this client.
    pub fn add_interceptor_obj(&self, interceptor: impl ClientInterceptor + 'static) -> &Self {
        self.inner
            .interceptors
            .lock()
            .unwrap()
            .push(Arc::new(interceptor));
        self
    }

    /// Pre-establishes HTTP/2 session(s) to the configured endpoint(s).
    pub async fn connect(&self) -> Result<(), RpcError> {
        let entries = self.ensure_subchannels().await?;
        if entries.is_empty() {
            return Err(RpcError::new(
                RpcErrorCode::Unavailable,
                "No endpoints available",
            ));
        }
        match self.inner.options.load_balancing_policy {
            LoadBalancingPolicy::PickFirst => {
                let _slot = self.acquire_slot_on_subchannel(&entries[0], None).await?;
            }
            LoadBalancingPolicy::RoundRobin => {
                for sc in &entries {
                    let _slot = self.acquire_slot_on_subchannel(sc, None).await?;
                }
            }
        }
        Ok(())
    }

    /// Triggers an immediate DNS re-resolution when configured with a `dns:///`
    /// or `dns+https:///` (`dnss:///`) target.
    pub async fn refresh_dns(&self) -> Result<(), RpcError> {
        if self.inner.dns_config.is_none() || self.inner.closed.load(Ordering::SeqCst) {
            return Ok(());
        }
        self.perform_dns_refresh().await.map(|_| ())
    }

    /// Closes all pooled HTTP/2 sessions, stops background DNS/keepalive tasks,
    /// and releases resources.
    pub async fn close(&self) {
        if self
            .inner
            .closed
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        let (dns_task, all_subchannels) = {
            let mut guard = self.inner.pool.lock().unwrap();
            let dns_task = guard.dns_refresh_task.take();
            let all: Vec<Arc<EndpointSubchannel>> =
                guard.subchannels_by_origin.values().cloned().collect();
            guard.subchannels_by_origin.clear();
            guard.subchannels.clear();
            (dns_task, all)
        };
        if let Some(t) = dns_task {
            t.abort();
        }
        for sc in all_subchannels {
            close_subchannel(&sc, true);
        }
    }

    // =========================================================================
    // Built-in Health Helpers
    // =========================================================================

    /// Invokes the built-in `skir.health.Check` unary RPC (`""` checks overall
    /// server health).
    pub async fn check_health(&self, service: &str) -> Result<ServingStatus, RpcError> {
        self.check_health_with_options(service, CallOptions::new())
            .await
    }

    /// Invokes `skir.health.Check` with custom [`CallOptions`].
    pub async fn check_health_with_options(
        &self,
        service: &str,
        options: CallOptions,
    ) -> Result<ServingStatus, RpcError> {
        let raw = self
            .invoke_remote_with_options(health_check_method(), service.to_owned(), options)
            .await?;
        Ok(ServingStatus::from_wire_str(&raw).unwrap_or(ServingStatus::Unknown))
    }

    /// Subscribes to real-time health status changes via `skir.health.Watch`
    /// (`""` watches overall server health).
    pub fn watch_health(&self, service: &str) -> ServerStreamingCall<ServingStatus> {
        self.watch_health_with_options(service, CallOptions::new())
    }

    /// Subscribes to `skir.health.Watch` with custom [`CallOptions`].
    pub fn watch_health_with_options(
        &self,
        service: &str,
        options: CallOptions,
    ) -> ServerStreamingCall<ServingStatus> {
        let raw_call =
            self.invoke_remote_with_options(health_watch_method(), service.to_owned(), options);
        let headers_slot = raw_call.headers_slot.clone();
        let trailers_slot = raw_call.trailers_slot.clone();
        let cancel_token = raw_call.cancel_token.clone();
        let completed = Arc::clone(&raw_call.completed);
        let mapped = Box::pin(raw_call.map(|item| {
            item.map(|s| ServingStatus::from_wire_str(&s).unwrap_or(ServingStatus::Unknown))
        }));
        ServerStreamingCall {
            headers_slot,
            trailers_slot,
            responses: mapped,
            cancel_token,
            completed,
        }
    }

    // =========================================================================
    // Primary RPC Invocation Methods
    // =========================================================================

    /// Invokes an RPC method (unary, response-streaming, request-streaming, or
    /// bidirectional-streaming) with default [`CallOptions`], inferring request
    /// and response types from the method descriptor.
    pub fn invoke_remote<M, Input>(&self, method: &M, input: Input) -> M::Output
    where
        M: InvokeRpcMethod<Input>,
    {
        method.invoke_on_client(self, input, CallOptions::new())
    }

    /// Invokes an RPC method with custom [`CallOptions`].
    pub fn invoke_remote_with_options<M, Input>(
        &self,
        method: &M,
        input: Input,
        options: CallOptions,
    ) -> M::Output
    where
        M: InvokeRpcMethod<Input>,
    {
        method.invoke_on_client(self, input, options)
    }

    /// Opens an imperative push-based stream (`write` / `end`) for a
    /// [`RequestStreamingMethod`] or [`BidiStreamingMethod`] with default
    /// [`CallOptions`].
    pub fn open_stream<M>(&self, method: &M) -> M::Handle
    where
        M: OpenStreamMethod,
    {
        method.open_on_client(self, CallOptions::new())
    }

    /// Opens an imperative push-based stream (`write` / `end`) with custom
    /// [`CallOptions`].
    pub fn open_stream_with_options<M>(&self, method: &M, options: CallOptions) -> M::Handle
    where
        M: OpenStreamMethod,
    {
        method.open_on_client(self, options)
    }

    // =========================================================================
    // Pipeline & Transport Implementation
    // =========================================================================

    async fn invoke_unary_with_retry<Req, Res>(
        &self,
        method: &Method<Req, Res>,
        request: Req,
        options: CallOptions,
    ) -> Result<Res, RpcError>
    where
        Req: Clone + Send + Sync + 'static,
        Res: Send + 'static,
    {
        let retry_policy = match &options.retry_override {
            RetryOverride::Disabled => None,
            RetryOverride::Custom(p) => Some(p.clone()),
            RetryOverride::Inherit => self.inner.options.retry_policy.clone(),
        };

        let max_attempts = retry_policy
            .as_ref()
            .map(|p| p.max_attempts.max(1))
            .unwrap_or(1);
        let retryable: HashSet<RpcErrorCode> = retry_policy
            .as_ref()
            .map(|p| p.retryable_status_codes.iter().copied().collect())
            .unwrap_or_else(|| HashSet::from([RpcErrorCode::Unavailable]));
        let mut backoff_ms = retry_policy
            .as_ref()
            .map(|p| p.initial_backoff.as_millis() as f64)
            .unwrap_or(50.0);
        let max_backoff_ms = retry_policy
            .as_ref()
            .map(|p| p.max_backoff.as_millis() as f64)
            .unwrap_or(2_000.0);
        let multiplier = retry_policy
            .as_ref()
            .map(|p| p.backoff_multiplier)
            .unwrap_or(2.0);
        let use_jitter = retry_policy.as_ref().map(|p| p.jitter).unwrap_or(true);

        let overall_deadline_epoch_ms = resolve_effective_deadline_epoch_ms(
            options.timeout.or(self.inner.options.default_timeout),
            options.deadline,
            options.parent_deadline_epoch_ms,
        );
        let combined_cancel = combine_cancel_tokens(
            options.cancellation_token.as_ref(),
            options.parent_cancel_token.as_ref(),
        );

        let method_arc: Arc<dyn AnyMethod> = Arc::new(method.clone());

        for attempt in 1..=max_attempts {
            let mut attempt_opts = options.clone();
            attempt_opts.timeout = None;
            attempt_opts.deadline =
                overall_deadline_epoch_ms.map(crate::timeout::epoch_ms_to_system_time);

            let req_clone = request.clone();
            let req_stream: BoxClientRequestStream =
                Box::pin(futures_util::stream::once(async move {
                    Box::new(req_clone) as BoxMessage
                }));

            let attempt_res = async {
                let intercepted = self
                    .execute_client_pipeline(
                        Arc::clone(&method_arc),
                        method.request_serializer.clone(),
                        method.response_serializer.clone(),
                        req_stream,
                        attempt_opts,
                    )
                    .await?;
                collect_single_client_response::<Res>(intercepted, &method.name).await
            }
            .await;

            match attempt_res {
                Ok(res) => return Ok(res),
                Err(err) => {
                    let externally_cancelled = combined_cancel
                        .as_ref()
                        .map(|t| t.is_cancelled())
                        .unwrap_or(false);
                    if self.inner.closed.load(Ordering::SeqCst)
                        || externally_cancelled
                        || attempt >= max_attempts
                        || !retryable.contains(&err.code)
                    {
                        return Err(err);
                    }

                    let jitter_factor = if use_jitter {
                        0.8 + next_random_f64() * 0.4
                    } else {
                        1.0
                    };
                    let wait_ms = (backoff_ms * jitter_factor)
                        .round()
                        .min(max_backoff_ms)
                        .max(1.0) as u64;
                    if let Some(dl) = overall_deadline_epoch_ms {
                        if now_epoch_ms().saturating_add(wait_ms as i64) >= dl {
                            return Err(err);
                        }
                    }
                    sleep_with_cancel(Duration::from_millis(wait_ms), combined_cancel.as_ref())
                        .await?;
                    backoff_ms = (backoff_ms * multiplier).min(max_backoff_ms);
                }
            }
        }

        Err(RpcError::new(
            RpcErrorCode::Internal,
            "Unreachable retry state",
        ))
    }

    fn start_server_streaming_call<Req, Res>(
        &self,
        method: Arc<dyn AnyMethod>,
        req_serializer: skir_client::Serializer<Req>,
        res_serializer: skir_client::Serializer<Res>,
        requests: BoxClientRequestStream,
        options: CallOptions,
    ) -> ServerStreamingCall<Res>
    where
        Req: Send + 'static,
        Res: Send + 'static,
    {
        let headers_slot = SharedHeadersSlot::new();
        let trailers_slot = SharedHeadersSlot::new();
        let cancel_token = RpcCancellationToken::new();
        let completed = Arc::new(AtomicBool::new(false));

        let client = self.clone();
        let h_slot = headers_slot.clone();
        let t_slot = trailers_slot.clone();
        let c_tok = cancel_token.clone();

        let (item_tx, item_rx) =
            mpsc::channel::<Result<Res, RpcError>>(self.inner.options.stream_high_water_mark);

        tokio::spawn(async move {
            // Link `c_tok` into `options`
            let mut merged_opts = options;
            merged_opts.cancellation_token = match merged_opts.cancellation_token.take() {
                Some(existing) => Some(link_two_tokens(&existing, &c_tok)),
                None => Some(c_tok.clone()),
            };

            let intercepted = match client
                .execute_client_pipeline(
                    method,
                    req_serializer,
                    res_serializer,
                    requests,
                    merged_opts,
                )
                .await
            {
                Ok(s) => s,
                Err(err) => {
                    h_slot.reject(err.clone());
                    t_slot.reject(err.clone());
                    let _ = item_tx.send(Err(err)).await;
                    return;
                }
            };

            let InterceptedClientStream {
                headers_slot: int_h,
                trailers_slot: int_t,
                mut responses,
                cancel_token: int_cancel,
            } = intercepted;

            // Forward headers and trailers asynchronously
            let int_h_clone = int_h.clone();
            let out_h = h_slot.clone();
            tokio::spawn(async move {
                match int_h_clone.wait().await {
                    Ok(h) => out_h.resolve(h),
                    Err(e) => out_h.reject(e),
                }
            });

            let int_t_clone = int_t.clone();
            let out_t = t_slot.clone();
            tokio::spawn(async move {
                match int_t_clone.wait().await {
                    Ok(t) => out_t.resolve(t),
                    Err(e) => out_t.reject(e),
                }
            });

            while let Some(item) = responses.next().await {
                let is_err = item.is_err();
                let typed = item.map(|boxed| *boxed.downcast::<Res>().expect("response type"));
                if item_tx.send(typed).await.is_err() {
                    int_cancel.cancel_with_reason("Consumer dropped response stream");
                    return;
                }
                if is_err {
                    return;
                }
            }
            // Wait for terminal trailers status to ensure no mid-close error occurred
            if let Err(err) = int_t.wait().await {
                let _ = item_tx.send(Err(err)).await;
            }
        });

        let stream = Box::pin(futures_util::stream::unfold(item_rx, |mut rx| async move {
            rx.recv().await.map(|v| (v, rx))
        }));

        ServerStreamingCall {
            headers_slot,
            trailers_slot,
            responses: stream,
            cancel_token,
            completed,
        }
    }

    fn open_request_stream_impl<Req, Res>(
        &self,
        method: &RequestStreamingMethod<Req, Res>,
        options: CallOptions,
    ) -> ClientWritableCall<Req, Res>
    where
        Req: Send + 'static,
        Res: Send + 'static,
    {
        let (tx, rx) = mpsc::channel::<BoxMessage>(self.inner.options.stream_high_water_mark);
        let req_stream: BoxClientRequestStream =
            Box::pin(futures_util::stream::unfold(rx, |mut r| async move {
                r.recv().await.map(|v| (v, r))
            }));

        let headers_slot = SharedHeadersSlot::new();
        let trailers_slot = SharedHeadersSlot::new();
        let cancel_token = combine_cancel_tokens(
            options.cancellation_token.as_ref(),
            options.parent_cancel_token.as_ref(),
        )
        .unwrap_or_default();
        let completed = Arc::new(AtomicBool::new(false));
        let (resp_tx, resp_rx) = oneshot::channel::<Result<Res, RpcError>>();

        let client = self.clone();
        let method_arc: Arc<dyn AnyMethod> = Arc::new(method.clone());
        let method_name = method.name.clone();
        let req_ser = method.request_serializer.clone();
        let res_ser = method.response_serializer.clone();
        let h_slot = headers_slot.clone();
        let t_slot = trailers_slot.clone();
        let c_tok = cancel_token.clone();

        tokio::spawn(async move {
            let mut merged_opts = options;
            merged_opts.cancellation_token = Some(c_tok);

            let intercepted = match client
                .execute_client_pipeline(method_arc, req_ser, res_ser, req_stream, merged_opts)
                .await
            {
                Ok(s) => s,
                Err(err) => {
                    h_slot.reject(err.clone());
                    t_slot.reject(err.clone());
                    let _ = resp_tx.send(Err(err));
                    return;
                }
            };

            let int_h = intercepted.headers_slot.clone();
            let out_h = h_slot.clone();
            tokio::spawn(async move {
                match int_h.wait().await {
                    Ok(h) => out_h.resolve(h),
                    Err(e) => out_h.reject(e),
                }
            });

            let int_t = intercepted.trailers_slot.clone();
            let out_t = t_slot.clone();
            tokio::spawn(async move {
                match int_t.wait().await {
                    Ok(t) => out_t.resolve(t),
                    Err(e) => out_t.reject(e),
                }
            });

            let res = collect_single_client_response::<Res>(intercepted, &method_name).await;
            let _ = resp_tx.send(res);
        });

        ClientWritableCall {
            tx: Mutex::new(Some(tx)),
            headers_slot,
            trailers_slot,
            response_rx: Mutex::new(Some(resp_rx)),
            cancel_token,
            completed,
            _phantom: std::marker::PhantomData,
        }
    }

    fn open_bidi_stream_impl<Req, Res>(
        &self,
        method: &BidiStreamingMethod<Req, Res>,
        options: CallOptions,
    ) -> BidiDuplexCall<Req, Res>
    where
        Req: Send + 'static,
        Res: Send + 'static,
    {
        let (tx, rx) = mpsc::channel::<BoxMessage>(self.inner.options.stream_high_water_mark);
        let req_stream: BoxClientRequestStream =
            Box::pin(futures_util::stream::unfold(rx, |mut r| async move {
                r.recv().await.map(|v| (v, r))
            }));

        let server_stream = self.start_server_streaming_call(
            Arc::new(method.clone()),
            method.request_serializer.clone(),
            method.response_serializer.clone(),
            req_stream,
            options,
        );

        BidiDuplexCall {
            tx: Mutex::new(Some(tx)),
            server_stream,
            _phantom: std::marker::PhantomData,
        }
    }

    async fn execute_client_pipeline<Req, Res>(
        &self,
        method: Arc<dyn AnyMethod>,
        req_serializer: skir_client::Serializer<Req>,
        res_serializer: skir_client::Serializer<Res>,
        requests: BoxClientRequestStream,
        options: CallOptions,
    ) -> Result<InterceptedClientStream, RpcError>
    where
        Req: Send + 'static,
        Res: Send + 'static,
    {
        if self.inner.closed.load(Ordering::SeqCst) {
            return Err(RpcError::new(
                RpcErrorCode::FailedPrecondition,
                "StreamingRpcClient is closed",
            ));
        }

        let mut headers = self.inner.options.default_headers.clone();
        if !options.headers.is_empty() {
            headers = headers.overridden_with(&options.headers);
        }

        let deadline_epoch_ms = resolve_effective_deadline_epoch_ms(
            options.timeout.or(self.inner.options.default_timeout),
            options.deadline,
            options.parent_deadline_epoch_ms,
        );
        let combined_cancel = combine_cancel_tokens(
            options.cancellation_token.as_ref(),
            options.parent_cancel_token.as_ref(),
        );

        let call_info = ClientInterceptCall {
            method,
            headers,
            deadline_epoch_ms,
        };

        let on_headers = options.on_headers.clone();
        let on_trailers = options.on_trailers.clone();
        let req_compression = options.request_compression.clone();
        let wait_for_ready = options.wait_for_ready;

        let client_for_transport = self.clone();
        let mut next: ClientInterceptorNext = Arc::new(move |call, reqs| {
            client_for_transport.invoke_h2_transport(
                call,
                reqs,
                req_serializer.clone(),
                res_serializer.clone(),
                combined_cancel.clone(),
                req_compression.clone(),
                wait_for_ready,
            )
        });

        let snapshot_interceptors = self.inner.interceptors.lock().unwrap().clone();
        for interceptor in snapshot_interceptors.into_iter().rev() {
            let downstream = Arc::clone(&next);
            next = Arc::new(move |call, reqs| {
                interceptor.intercept(call, reqs, Arc::clone(&downstream))
            });
        }

        let stream = next(call_info, requests);

        if let Some(cb) = on_headers {
            let slot = stream.headers_slot.clone();
            tokio::spawn(async move {
                if let Ok(h) = slot.wait().await {
                    cb(&h);
                }
            });
        }
        if let Some(cb) = on_trailers {
            let slot = stream.trailers_slot.clone();
            tokio::spawn(async move {
                if let Ok(t) = slot.wait().await {
                    cb(&t);
                }
            });
        }

        Ok(stream)
    }

    #[allow(clippy::too_many_arguments)]
    fn invoke_h2_transport<Req, Res>(
        &self,
        call: ClientInterceptCall,
        mut requests: BoxClientRequestStream,
        req_serializer: skir_client::Serializer<Req>,
        res_serializer: skir_client::Serializer<Res>,
        external_cancel: Option<RpcCancellationToken>,
        req_compression_override: Option<String>,
        wait_for_ready_override: Option<bool>,
    ) -> InterceptedClientStream
    where
        Req: Send + 'static,
        Res: Send + 'static,
    {
        let headers_slot = SharedHeadersSlot::new();
        let trailers_slot = SharedHeadersSlot::new();
        let call_cancel = match external_cancel {
            Some(ext) => link_two_tokens(&ext, &RpcCancellationToken::new()),
            None => RpcCancellationToken::new(),
        };

        let (resp_tx, resp_rx) = mpsc::channel::<Result<BoxMessage, RpcError>>(
            self.inner.options.stream_high_water_mark,
        );

        let client = self.clone();
        let h_slot = headers_slot.clone();
        let t_slot = trailers_slot.clone();
        let cancel_tok = call_cancel.clone();

        tokio::spawn(async move {
            let settle_failure = |err: RpcError| {
                h_slot.reject(err.clone());
                t_slot.reject(err.clone());
            };

            if cancel_tok.is_cancelled() {
                let err = cancel_tok.error();
                settle_failure(err.clone());
                let _ = resp_tx.send(Err(err)).await;
                return;
            }

            // Set up deadline timer if deadline is configured.
            let mut deadline_timer: Option<tokio::task::JoinHandle<()>> = None;
            if let Some(dl_ms) = call.deadline_epoch_ms {
                let rem_ms = dl_ms - now_epoch_ms();
                if rem_ms <= 0 {
                    let err =
                        RpcError::new(RpcErrorCode::DeadlineExceeded, "Deadline already expired");
                    settle_failure(err.clone());
                    let _ = resp_tx.send(Err(err)).await;
                    return;
                }
                let tok = cancel_tok.clone();
                deadline_timer = Some(tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(rem_ms as u64)).await;
                    tok.cancel_with_error(RpcError::new(
                        RpcErrorCode::DeadlineExceeded,
                        format!("Deadline exceeded ({rem_ms}ms)"),
                    ));
                }));
            }

            let encoding_name = req_compression_override
                .as_deref()
                .unwrap_or(&client.inner.options.request_compression);
            let Some(outbound_codec) = client.inner.compression_registry.get(Some(encoding_name))
            else {
                if let Some(t) = deadline_timer {
                    t.abort();
                }
                let err = RpcError::new(
                    RpcErrorCode::InvalidArgument,
                    format!("Unknown request compression codec '{encoding_name}'"),
                );
                settle_failure(err.clone());
                let _ = resp_tx.send(Err(err)).await;
                return;
            };

            let wait_for_ready =
                wait_for_ready_override.unwrap_or(client.inner.options.wait_for_ready);

            // Acquire HTTP/2 stream slot & open stream (retrying seamlessly if a
            // pooled session just received GOAWAY right before `send_request`!).
            let (slot, response_fut, mut send_stream) = {
                let mut attempts = 0usize;
                loop {
                    attempts += 1;
                    let slot = match client
                        .acquire_stream_slot(wait_for_ready, call.deadline_epoch_ms, &cancel_tok)
                        .await
                    {
                        Ok(s) => s,
                        Err(err) => {
                            if let Some(t) = deadline_timer {
                                t.abort();
                            }
                            settle_failure(err.clone());
                            let _ = resp_tx.send(Err(err)).await;
                            return;
                        }
                    };

                    let ep = &slot.subchannel.endpoint;
                    let prefix = if ep.base_path == "/" {
                        ""
                    } else {
                        &ep.base_path
                    };
                    let uri = format!(
                        "{}{}/{}:{}",
                        ep.origin,
                        prefix,
                        percent_encode_uri_component(call.method.name()),
                        call.method.number()
                    );

                    let mut req_builder = http::Request::builder().method("POST").uri(&uri);
                    let mut hmap = http::HeaderMap::new();
                    hmap.insert(
                        http::header::CONTENT_TYPE,
                        http::HeaderValue::from_static(CONTENT_TYPE_SKIR),
                    );
                    hmap.insert("te", http::HeaderValue::from_static("trailers"));
                    if let Ok(accept_val) = http::HeaderValue::from_str(
                        client
                            .inner
                            .compression_registry
                            .accept_encoding_header_value(),
                    ) {
                        hmap.insert("skir-accept-encoding", accept_val);
                    }
                    append_custom_headers_to_http_map(&call.headers, &mut hmap);
                    if outbound_codec.name() != "identity" {
                        if let Ok(enc_val) = http::HeaderValue::from_str(outbound_codec.name()) {
                            hmap.insert("skir-encoding", enc_val);
                        }
                    }
                    if let Some(dl_ms) = call.deadline_epoch_ms {
                        let rem_ms = (dl_ms - now_epoch_ms()).max(1) as u64;
                        let formatted = format_timeout_header(Duration::from_millis(rem_ms));
                        if let Ok(tv) = http::HeaderValue::from_str(&formatted) {
                            hmap.insert("skir-timeout", tv);
                        }
                    }
                    for (k, v) in hmap.iter() {
                        req_builder = req_builder.header(k, v);
                    }
                    let http_req = match req_builder.body(()) {
                        Ok(r) => r,
                        Err(e) => {
                            if let Some(t) = deadline_timer {
                                t.abort();
                            }
                            let err = RpcError::new(
                                RpcErrorCode::InvalidArgument,
                                format!("Failed to build HTTP/2 request: {e}"),
                            );
                            settle_failure(err.clone());
                            let _ = resp_tx.send(Err(err)).await;
                            return;
                        }
                    };

                    let sender = slot.connection.send_request.clone();
                    let ready_res = tokio::select! {
                        biased;
                        _ = cancel_tok.cancelled() => {
                            if let Some(t) = deadline_timer {
                                t.abort();
                            }
                            let err = cancel_tok.error();
                            settle_failure(err.clone());
                            let _ = resp_tx.send(Err(err)).await;
                            return;
                        }
                        r = sender.ready() => r,
                    };

                    match ready_res.and_then(|mut s| s.send_request(http_req, false)) {
                        Ok((rf, ss)) => break (slot, rf, ss),
                        Err(e) => {
                            slot.mark_connection_unhealthy();
                            drop(slot);
                            if attempts < 3 && !cancel_tok.is_cancelled() {
                                continue;
                            }
                            if let Some(t) = deadline_timer {
                                t.abort();
                            }
                            let err = RpcError::new(
                                RpcErrorCode::Unavailable,
                                format!("Failed to open HTTP/2 stream: {e}"),
                            );
                            settle_failure(err.clone());
                            let _ = resp_tx.send(Err(err)).await;
                            return;
                        }
                    }
                }
            };

            // Spawn outbound request sender task that ALSO watches `cancel_tok`
            // AFTER all requests are sent so `send_stream.send_reset(Reason::CANCEL)`
            // fires immediately even on unary & response-streaming calls!
            let (send_err_tx, mut send_err_rx) = oneshot::channel::<RpcError>();
            let cancel_for_sender = cancel_tok.clone();
            let (stream_done_tx, mut stream_done_rx) = oneshot::channel::<()>();
            let min_comp = client.inner.options.min_compression_bytes;
            let max_send = client.inner.options.max_send_message_bytes;

            let sender_task = tokio::spawn(async move {
                let mut send_failed = false;
                while let Some(boxed_req) = tokio::select! {
                    biased;
                    _ = cancel_for_sender.cancelled() => {
                        send_stream.send_reset(h2::Reason::CANCEL);
                        return;
                    }
                    _ = &mut stream_done_rx => {
                        return;
                    }
                    item = requests.next() => item,
                } {
                    let typed_req = boxed_req.downcast::<Req>().expect("request type mismatch");
                    let raw_bytes = serialize_message(&req_serializer, &typed_req);
                    let frame = match encode_envelope_frame(
                        &raw_bytes,
                        outbound_codec.as_ref(),
                        min_comp,
                        max_send,
                    ) {
                        Ok(f) => f,
                        Err(rpc_err) => {
                            send_stream.send_reset(h2::Reason::CANCEL);
                            let _ = send_err_tx.send(rpc_err);
                            return;
                        }
                    };

                    if send_h2_client_frame(&mut send_stream, frame, false, &cancel_for_sender)
                        .await
                        .is_err()
                    {
                        send_failed = true;
                        break;
                    }
                }

                if !send_failed && !cancel_for_sender.is_cancelled() {
                    let _ = send_stream.send_data(Bytes::new(), true);
                }

                // Keep `send_stream` alive until either the response finishes OR
                // cancellation fires (so `send_reset(CANCEL)` works after client half-close!).
                tokio::select! {
                    biased;
                    _ = cancel_for_sender.cancelled() => {
                        send_stream.send_reset(h2::Reason::CANCEL);
                    }
                    _ = &mut stream_done_rx => {}
                }
            });

            // Inbound response headers & frames loop
            let inbound_outcome: Result<(), RpcError> = async {
                let http_resp = tokio::select! {
                    biased;
                    _ = cancel_tok.cancelled() => return Err(cancel_tok.error()),
                    Ok(send_err) = &mut send_err_rx => return Err(send_err),
                    res = response_fut => match res {
                        Ok(r) => r,
                        Err(e) => {
                            if e.is_go_away() || e.is_io() {
                                slot.mark_connection_unhealthy();
                            }
                            let code = if e.reason() == Some(h2::Reason::CANCEL) {
                                RpcErrorCode::Cancelled
                            } else {
                                RpcErrorCode::Unavailable
                            };
                            return Err(RpcError::new(
                                code,
                                format!("HTTP/2 response error: {e}"),
                            ));
                        }
                    }
                };

                let http_status = http_resp.status().as_u16();
                let (resp_parts, mut recv_body) = http_resp.into_parts();
                let initial_headers = headers_from_http_map(&resp_parts.headers);

                let resp_encoding = resp_parts
                    .headers
                    .get("skir-encoding")
                    .and_then(|v| v.to_str().ok());
                let Some(inbound_codec) = client.inner.compression_registry.get(resp_encoding)
                else {
                    return Err(RpcError::new(
                        RpcErrorCode::Internal,
                        format!(
                            "Server responded with unsupported compression '{}'",
                            resp_encoding.unwrap_or("")
                        ),
                    ));
                };

                if resp_parts.headers.get("skir-status").is_none() && http_status == 200 {
                    h_slot.resolve(initial_headers.clone());
                }

                let mut decoder = FrameDecoder::new(
                    client.inner.options.max_receive_message_bytes,
                    inbound_codec,
                );
                let keep_unrecognized = client.inner.options.keep_unrecognized_values;
                let mut end_envelope: Option<EndStreamEnvelope> = None;

                loop {
                    let chunk_opt = tokio::select! {
                        biased;
                        _ = cancel_tok.cancelled() => return Err(cancel_tok.error()),
                        Ok(send_err) = &mut send_err_rx => return Err(send_err),
                        c = recv_body.data() => c,
                    };

                    let Some(chunk_res) = chunk_opt else {
                        break;
                    };
                    let chunk = chunk_res.map_err(|e| {
                        let code = if e.reason() == Some(h2::Reason::CANCEL) {
                            RpcErrorCode::Cancelled
                        } else {
                            RpcErrorCode::Unavailable
                        };
                        RpcError::new(code, format!("HTTP/2 stream error: {e}"))
                    })?;

                    let chunk_len = chunk.len();
                    if http_status != 200 {
                        let _ = recv_body.flow_control().release_capacity(chunk_len);
                        continue;
                    }

                    let frames = decoder.push(&chunk)?;
                    let _ = recv_body.flow_control().release_capacity(chunk_len);

                    for frame in frames {
                        match frame {
                            DecodedFrame::Message(payload) => {
                                let msg = deserialize_message(
                                    &res_serializer,
                                    &payload,
                                    keep_unrecognized,
                                )?;
                                if resp_tx.send(Ok(Box::new(msg) as BoxMessage)).await.is_err() {
                                    return Err(RpcError::new(
                                        RpcErrorCode::Cancelled,
                                        "Consumer dropped response stream",
                                    ));
                                }
                            }
                            DecodedFrame::EndStream(env) => {
                                end_envelope = Some(env);
                            }
                        }
                    }
                }

                let trailing_map = tokio::select! {
                    biased;
                    _ = cancel_tok.cancelled() => return Err(cancel_tok.error()),
                    tr = recv_body.trailers() => tr.ok().flatten(),
                };

                if http_status == 200 {
                    decoder.finish()?;
                }

                if let Some(env) = end_envelope {
                    let final_trailers = match &trailing_map {
                        Some(tmap) => headers_from_http_map(tmap).merged_with(&env.trailers),
                        None => env.trailers,
                    };
                    h_slot.resolve(initial_headers);
                    t_slot.resolve(final_trailers.clone());

                    return match env.status {
                        RpcStatus::Ok => Ok(()),
                        RpcStatus::Error(code) => {
                            let msg = env.message.unwrap_or_else(|| code.as_str().to_owned());
                            Err(RpcError::new(code, msg)
                                .with_headers(final_trailers)
                                .with_packed_details(env.details))
                        }
                    };
                }

                // Fallback for HTTP/2 Trailers-Only responses or proxy HTTP status errors
                let status_source = trailing_map.as_ref().unwrap_or(&resp_parts.headers);
                let parsed_trailers = headers_from_http_map(status_source);
                h_slot.resolve(if trailing_map.is_some() {
                    initial_headers
                } else {
                    Headers::new()
                });
                t_slot.resolve(parsed_trailers.clone());

                if let Some(raw_status) = status_source
                    .get("skir-status")
                    .and_then(|v| v.to_str().ok())
                {
                    match parse_wire_status_str(raw_status) {
                        RpcStatus::Ok => return Ok(()),
                        RpcStatus::Error(code) => {
                            let msg = status_source
                                .get("skir-message")
                                .and_then(|v| v.to_str().ok())
                                .map(decode_status_message)
                                .filter(|s| !s.is_empty())
                                .unwrap_or_else(|| code.as_str().to_owned());
                            let details = status_source
                                .get("skir-status-details-bin")
                                .or_else(|| status_source.get("skir-error-details-bin"))
                                .and_then(|v| v.to_str().ok())
                                .and_then(|b64| decode_error_details_base64(b64).ok())
                                .unwrap_or_default();
                            return Err(RpcError::new(code, msg)
                                .with_headers(parsed_trailers)
                                .with_packed_details(details));
                        }
                    }
                }

                if http_status != 200 {
                    return Err(RpcError::new(
                        RpcErrorCode::from_http_status(http_status),
                        format!("HTTP status {http_status}"),
                    )
                    .with_status_code(http_status)
                    .with_headers(parsed_trailers));
                }

                Err(RpcError::new(
                    RpcErrorCode::Unavailable,
                    "Stream closed before receiving SkirRPC end-of-stream frame",
                )
                .with_headers(parsed_trailers))
            }
            .await;

            if let Some(t) = deadline_timer {
                t.abort();
            }
            let _ = stream_done_tx.send(());

            if let Err(err) = inbound_outcome {
                cancel_tok.cancel_with_error(err.clone());
                settle_failure(err.clone());
                let _ = resp_tx.send(Err(err)).await;
            }
            let _ = sender_task.await;
            drop(slot);
        });

        let responses: BoxClientResponseStream =
            Box::pin(futures_util::stream::unfold(resp_rx, |mut rx| async move {
                rx.recv().await.map(|v| (v, rx))
            }));

        InterceptedClientStream {
            headers_slot,
            trailers_slot,
            responses,
            cancel_token: call_cancel,
        }
    }

    // =========================================================================
    // Subchannel Pool, Dynamic DNS, `wait_for_ready` & Session Scaling
    // =========================================================================

    async fn ensure_subchannels(&self) -> Result<Vec<Arc<EndpointSubchannel>>, RpcError> {
        {
            let guard = self.inner.pool.lock().unwrap();
            if !guard.subchannels.is_empty() {
                return Ok(guard.subchannels.clone());
            }
        }
        if self.inner.dns_config.is_some() {
            self.perform_dns_refresh().await
        } else {
            Ok(Vec::new())
        }
    }

    async fn perform_dns_refresh(&self) -> Result<Vec<Arc<EndpointSubchannel>>, RpcError> {
        let Some(dns_cfg) = &self.inner.dns_config else {
            return Ok(self.inner.pool.lock().unwrap().subchannels.clone());
        };

        let _dns_guard = self.inner.dns_refresh_lock.lock().await;
        if self.inner.closed.load(Ordering::SeqCst) {
            return Err(RpcError::new(
                RpcErrorCode::FailedPrecondition,
                "StreamingRpcClient is closed",
            ));
        }

        let records = if let Some(custom) = &self.inner.options.dns_resolver {
            custom(dns_cfg.template.hostname.clone(), dns_cfg.template.port)
                .await
                .map_err(|e| {
                    RpcError::new(
                        RpcErrorCode::Unavailable,
                        format!("DNS lookup failed for '{}': {e}", dns_cfg.template.hostname),
                    )
                })?
        } else {
            let host_port = format!("{}:{}", dns_cfg.template.hostname, dns_cfg.template.port);
            let addrs: Vec<SocketAddr> = tokio::net::lookup_host(&host_port)
                .await
                .map_err(|e| {
                    RpcError::new(
                        RpcErrorCode::Unavailable,
                        format!("DNS lookup failed for '{}': {e}", dns_cfg.template.hostname),
                    )
                })?
                .collect();
            addrs
                .into_iter()
                .map(|sa| ResolvedDnsRecord::with_port(sa.ip(), sa.port()))
                .collect()
        };

        if records.is_empty() {
            let existing = self.inner.pool.lock().unwrap().subchannels.clone();
            if !existing.is_empty() {
                return Ok(existing);
            }
            return Err(RpcError::new(
                RpcErrorCode::Unavailable,
                format!(
                    "DNS lookup returned no addresses for '{}'",
                    dns_cfg.template.hostname
                ),
            ));
        }

        let scheme = if dns_cfg.is_https { "https" } else { "http" };
        let path_suffix = if dns_cfg.template.base_path == "/" {
            ""
        } else {
            &dns_cfg.template.base_path
        };

        let mut next_origins = HashSet::new();
        let mut next_eps = Vec::new();
        for rec in records {
            let host_lit = match rec.address {
                IpAddr::V4(v4) => v4.to_string(),
                IpAddr::V6(v6) => format!("[{v6}]"),
            };
            let port = rec.port.unwrap_or(dns_cfg.template.port);
            if let Ok(ep) =
                parse_endpoint_url(&format!("{scheme}://{host_lit}:{port}{path_suffix}"))
            {
                if next_origins.insert(ep.origin.clone()) {
                    next_eps.push(ep);
                }
            }
        }

        let mut evicted_list = Vec::new();
        let next_list = {
            let mut guard = self.inner.pool.lock().unwrap();
            let mut list = Vec::with_capacity(next_eps.len());
            for ep in next_eps {
                let sc = guard
                    .subchannels_by_origin
                    .entry(ep.origin.clone())
                    .or_insert_with(|| EndpointSubchannel::new(ep))
                    .clone();
                list.push(sc);
            }

            let stale_origins: Vec<String> = guard
                .subchannels_by_origin
                .keys()
                .filter(|origin| !next_origins.contains(*origin))
                .cloned()
                .collect();
            for origin in stale_origins {
                if let Some(removed) = guard.subchannels_by_origin.remove(&origin) {
                    evicted_list.push(removed);
                }
            }

            guard.subchannels = list.clone();
            list
        };

        self.start_dns_refresh_timer_if_needed();

        for evicted in evicted_list {
            // Graceful eviction: mark evicted so new calls don't pick it, while
            // existing open streams finish naturally!
            close_subchannel(&evicted, false);
        }

        Ok(next_list)
    }

    fn start_dns_refresh_timer_if_needed(&self) {
        if self.inner.options.dns_refresh_interval.is_zero()
            || self.inner.closed.load(Ordering::SeqCst)
        {
            return;
        }
        let mut guard = self.inner.pool.lock().unwrap();
        if guard.dns_refresh_task.is_some() {
            return;
        }
        let interval = self.inner.options.dns_refresh_interval;
        let weak_inner = Arc::downgrade(&self.inner);
        guard.dns_refresh_task = Some(tokio::spawn(async move {
            let mut ticker = tokio::time::interval(interval);
            ticker.tick().await;
            loop {
                ticker.tick().await;
                let Some(strong) = weak_inner.upgrade() else {
                    break;
                };
                if strong.closed.load(Ordering::SeqCst) {
                    break;
                }
                let temp_client = StreamingRpcClient { inner: strong };
                let _ = temp_client.perform_dns_refresh().await;
            }
        }));
    }

    async fn acquire_stream_slot(
        &self,
        wait_for_ready: bool,
        deadline_epoch_ms: Option<i64>,
        cancel_tok: &RpcCancellationToken,
    ) -> Result<AcquiredStreamSlot, RpcError> {
        let mut backoff_ms = 25u64;
        let max_backoff_ms = 250u64;

        loop {
            if self.inner.closed.load(Ordering::SeqCst) {
                return Err(RpcError::new(
                    RpcErrorCode::FailedPrecondition,
                    "StreamingRpcClient is closed",
                ));
            }
            if cancel_tok.is_cancelled() {
                return Err(cancel_tok.error());
            }

            match self.pick_slot_across_subchannels(Some(cancel_tok)).await {
                Ok(slot) => return Ok(slot),
                Err(err) => {
                    if !wait_for_ready
                        || self.inner.closed.load(Ordering::SeqCst)
                        || cancel_tok.is_cancelled()
                    {
                        return Err(if cancel_tok.is_cancelled() {
                            cancel_tok.error()
                        } else {
                            err
                        });
                    }
                    let now = now_epoch_ms();
                    if let Some(dl) = deadline_epoch_ms {
                        if now >= dl {
                            return Err(RpcError::new(
                                RpcErrorCode::DeadlineExceeded,
                                "Deadline exceeded while waiting for channel to become ready",
                            ));
                        }
                    }
                    let sleep_ms = match deadline_epoch_ms {
                        Some(dl) => backoff_ms.min((dl - now).max(1) as u64),
                        None => backoff_ms,
                    };
                    sleep_with_cancel(Duration::from_millis(sleep_ms), Some(cancel_tok)).await?;
                    backoff_ms = ((backoff_ms as f64 * 1.6).round() as u64).min(max_backoff_ms);
                    if self.inner.dns_config.is_some() {
                        let _ = self.perform_dns_refresh().await;
                    }
                }
            }
        }
    }

    async fn pick_slot_across_subchannels(
        &self,
        cancel_tok: Option<&RpcCancellationToken>,
    ) -> Result<AcquiredStreamSlot, RpcError> {
        let entries = self.ensure_subchannels().await?;
        let n = entries.len();
        if n == 0 {
            return Err(RpcError::new(
                RpcErrorCode::Unavailable,
                "No endpoints available",
            ));
        }
        if n == 1 {
            return self
                .acquire_slot_on_subchannel(&entries[0], cancel_tok)
                .await;
        }

        let start_idx = match self.inner.options.load_balancing_policy {
            LoadBalancingPolicy::RoundRobin => {
                self.inner.rr_cursor.fetch_add(1, Ordering::Relaxed) % n
            }
            LoadBalancingPolicy::PickFirst => 0,
        };

        let mut last_err: Option<RpcError> = None;
        for offset in 0..n {
            let entry = &entries[(start_idx + offset) % n];
            match self.acquire_slot_on_subchannel(entry, cancel_tok).await {
                Ok(slot) => return Ok(slot),
                Err(e) => {
                    if let Some(tok) = cancel_tok {
                        if tok.is_cancelled() {
                            return Err(tok.error());
                        }
                    }
                    last_err = Some(e);
                }
            }
        }

        Err(last_err.unwrap_or_else(|| {
            RpcError::new(
                RpcErrorCode::Unavailable,
                format!("All {n} configured endpoints failed to connect"),
            )
        }))
    }

    async fn acquire_slot_on_subchannel(
        &self,
        sc: &Arc<EndpointSubchannel>,
        cancel_tok: Option<&RpcCancellationToken>,
    ) -> Result<AcquiredStreamSlot, RpcError> {
        let max_sessions = self.inner.options.max_sessions_per_endpoint.max(1);

        loop {
            if self.inner.closed.load(Ordering::SeqCst) {
                return Err(RpcError::new(
                    RpcErrorCode::Unavailable,
                    "StreamingRpcClient is closed",
                ));
            }
            if let Some(tok) = cancel_tok {
                if tok.is_cancelled() {
                    return Err(tok.error());
                }
            }

            let action = {
                let mut guard = sc.state.lock().unwrap();
                if guard.evicted {
                    return Err(RpcError::new(
                        RpcErrorCode::Unavailable,
                        "Subchannel evicted",
                    ));
                }
                guard
                    .connections
                    .retain(|c| c.healthy.load(Ordering::SeqCst) && !c.driver_task.is_finished());

                // 1. Prefer an existing healthy connection with spare stream capacity
                let mut best: Option<(usize, Arc<PooledH2Connection>)> = None;
                for conn in &guard.connections {
                    let in_flight = conn.in_flight_streams.load(Ordering::SeqCst);
                    let max_streams = conn.remote_max_streams.load(Ordering::SeqCst);
                    if in_flight < max_streams {
                        match &best {
                            None => best = Some((in_flight, Arc::clone(conn))),
                            Some((best_in_flight, _)) if in_flight < *best_in_flight => {
                                best = Some((in_flight, Arc::clone(conn)));
                            }
                            _ => {}
                        }
                    }
                }
                if let Some((_, chosen)) = best {
                    return Ok(AcquiredStreamSlot::new(Arc::clone(sc), chosen));
                }

                // 2. If no connection has completed initial SETTINGS discovery yet
                //    and a dial is already in progress, wait for that dial first so
                //    we learn `SETTINGS_MAX_CONCURRENT_STREAMS` before opening extra sessions.
                if guard.connections.is_empty() && guard.pending_dials > 0 {
                    SlotAction::WaitNotify(sc.slot_notify.notified())
                } else if guard.connections.len() + guard.pending_dials < max_sessions {
                    guard.pending_dials += 1;
                    SlotAction::DialNew
                } else {
                    SlotAction::WaitNotify(sc.slot_notify.notified())
                }
            };

            match action {
                SlotAction::DialNew => {
                    let dial_res = self.dial_new_connection(sc).await;
                    let mut guard = sc.state.lock().unwrap();
                    guard.pending_dials = guard.pending_dials.saturating_sub(1);
                    match dial_res {
                        Ok(conn) => {
                            if self.inner.closed.load(Ordering::SeqCst) || guard.evicted {
                                conn.healthy.store(false, Ordering::SeqCst);
                                conn.driver_task.abort();
                                drop(guard);
                                sc.slot_notify.notify_waiters();
                                return Err(RpcError::new(
                                    RpcErrorCode::Cancelled,
                                    "Subchannel closed while dialing",
                                ));
                            }
                            let discovered_max = conn.remote_max_streams.load(Ordering::SeqCst);
                            guard.known_max_streams = discovered_max;
                            guard.connections.push(Arc::clone(&conn));
                            drop(guard);
                            sc.slot_notify.notify_waiters();

                            let in_flight = conn.in_flight_streams.load(Ordering::SeqCst);
                            if in_flight < discovered_max {
                                return Ok(AcquiredStreamSlot::new(Arc::clone(sc), conn));
                            }
                        }
                        Err(err) => {
                            drop(guard);
                            sc.slot_notify.notify_waiters();
                            return Err(err);
                        }
                    }
                }
                SlotAction::WaitNotify(notified) => {
                    if let Some(tok) = cancel_tok {
                        tokio::select! {
                            biased;
                            _ = tok.cancelled() => return Err(tok.error()),
                            _ = notified => {}
                        }
                    } else {
                        notified.await;
                    }
                }
            }
        }
    }

    async fn dial_new_connection(
        &self,
        sc: &Arc<EndpointSubchannel>,
    ) -> Result<Arc<PooledH2Connection>, RpcError> {
        let ep = &sc.endpoint;
        let connect_host = if ep.hostname.contains(':') {
            format!("[{}]:{}", ep.hostname, ep.port)
        } else {
            format!("{}:{}", ep.hostname, ep.port)
        };

        let tcp_stream = TcpStream::connect(&connect_host).await.map_err(|e| {
            RpcError::new(
                RpcErrorCode::Unavailable,
                format!("Failed to connect to '{}': {e}", ep.origin),
            )
        })?;
        let _ = tcp_stream.set_nodelay(true);

        let mut h2_builder = h2::client::Builder::new();
        h2_builder.max_frame_size(1_048_576);

        if ep.is_secure {
            let Some(connector) = &self.inner.tls_connector else {
                return Err(RpcError::new(
                    RpcErrorCode::Internal,
                    "Missing TLS connector for https:// endpoint",
                ));
            };
            let sni_host = self
                .inner
                .options
                .tls
                .as_ref()
                .and_then(|t| t.server_name.as_deref())
                .or_else(|| {
                    self.inner
                        .dns_config
                        .as_ref()
                        .map(|d| d.template.hostname.as_str())
                })
                .unwrap_or(&ep.hostname);

            let server_name = ServerName::try_from(sni_host.to_owned()).map_err(|e| {
                RpcError::new(
                    RpcErrorCode::InvalidArgument,
                    format!("Invalid TLS server name '{sni_host}': {e}"),
                )
            })?;

            let tls_stream = connector
                .connect(server_name, tcp_stream)
                .await
                .map_err(|e| {
                    RpcError::new(
                        RpcErrorCode::Unavailable,
                        format!("TLS handshake failed for '{}': {e}", ep.origin),
                    )
                })?;

            let (send_req, conn) = h2_builder.handshake(tls_stream).await.map_err(|e| {
                RpcError::new(
                    RpcErrorCode::Unavailable,
                    format!("HTTP/2 handshake failed for '{}': {e}", ep.origin),
                )
            })?;
            self.spawn_h2_driver(sc, send_req, conn).await
        } else {
            let (send_req, conn) = h2_builder.handshake(tcp_stream).await.map_err(|e| {
                RpcError::new(
                    RpcErrorCode::Unavailable,
                    format!("HTTP/2 handshake failed for '{}': {e}", ep.origin),
                )
            })?;
            self.spawn_h2_driver(sc, send_req, conn).await
        }
    }

    async fn spawn_h2_driver<S>(
        &self,
        sc: &Arc<EndpointSubchannel>,
        send_request: h2::client::SendRequest<Bytes>,
        mut conn: h2::client::Connection<S, Bytes>,
    ) -> Result<Arc<PooledH2Connection>, RpcError>
    where
        S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
    {
        let mut ping_pong = conn.ping_pong();

        // Synchronize initial server SETTINGS frame by sending one initial PING
        // (with a short 50ms fallback) so `max_concurrent_send_streams()` reflects
        // the server's `SETTINGS_MAX_CONCURRENT_STREAMS` immediately!
        if let Some(pp) = &mut ping_pong {
            let sync_fut = async {
                let mut ping_fut = Box::pin(pp.ping(h2::Ping::opaque()));
                tokio::select! {
                    biased;
                    res = &mut conn => match res {
                        Ok(()) => Err(RpcError::new(
                            RpcErrorCode::Unavailable,
                            "HTTP/2 connection closed during preface",
                        )),
                        Err(e) => Err(RpcError::new(
                            RpcErrorCode::Unavailable,
                            format!("HTTP/2 connection error during preface: {e}"),
                        )),
                    },
                    _ = &mut ping_fut => Ok(()),
                }
            };
            if let Ok(Err(err)) = tokio::time::timeout(Duration::from_millis(50), sync_fut).await {
                return Err(err);
            }
        }

        let initial_max = normalize_max_streams(conn.max_concurrent_send_streams());
        let remote_max_streams = Arc::new(AtomicUsize::new(initial_max));
        let healthy = Arc::new(AtomicBool::new(true));

        let max_clone = Arc::clone(&remote_max_streams);
        let healthy_clone = Arc::clone(&healthy);
        let sc_weak = Arc::downgrade(sc);
        let keepalive_interval = self.inner.options.keepalive_interval;
        let keepalive_timeout = self.inner.options.keepalive_timeout;

        let driver_task = tokio::spawn(async move {
            let mut conn_fut = std::future::poll_fn(|cx| {
                let updated = normalize_max_streams(conn.max_concurrent_send_streams());
                max_clone.store(updated, Ordering::Relaxed);
                Pin::new(&mut conn).poll(cx)
            });

            if let (Some(interval), Some(mut pp)) =
                (keepalive_interval.filter(|d| !d.is_zero()), ping_pong)
            {
                let mut ticker = tokio::time::interval(interval);
                ticker.tick().await;
                loop {
                    tokio::select! {
                        biased;
                        _ = &mut conn_fut => break,
                        _ = ticker.tick() => {
                            let ping_ack = tokio::select! {
                                biased;
                                _ = &mut conn_fut => break,
                                res = tokio::time::timeout(keepalive_timeout, pp.ping(h2::Ping::opaque())) => res,
                            };
                            if !matches!(ping_ack, Ok(Ok(_))) {
                                // Peer failed to ACK keepalive PING in time; tear down dead session!
                                break;
                            }
                        }
                    }
                }
            } else {
                let _ = conn_fut.await;
            }

            healthy_clone.store(false, Ordering::SeqCst);
            if let Some(strong_sc) = sc_weak.upgrade() {
                strong_sc.slot_notify.notify_waiters();
            }
        });

        Ok(Arc::new(PooledH2Connection {
            send_request,
            in_flight_streams: AtomicUsize::new(0),
            remote_max_streams,
            healthy,
            driver_task,
        }))
    }
}

enum SlotAction<'a> {
    DialNew,
    WaitNotify(tokio::sync::futures::Notified<'a>),
}

fn normalize_max_streams(raw: usize) -> usize {
    if raw == 0 || raw >= 0x7fff_ffff {
        100
    } else {
        raw
    }
}

fn close_subchannel(sc: &Arc<EndpointSubchannel>, abort_immediately: bool) {
    let conns = {
        let mut guard = sc.state.lock().unwrap();
        guard.evicted = true;
        std::mem::take(&mut guard.connections)
    };
    sc.slot_notify.notify_waiters();
    for conn in conns {
        conn.healthy.store(false, Ordering::SeqCst);
        if abort_immediately {
            conn.driver_task.abort();
        }
    }
}

async fn send_h2_client_frame(
    send_stream: &mut h2::SendStream<Bytes>,
    frame: Bytes,
    end_of_stream: bool,
    cancel_tok: &RpcCancellationToken,
) -> Result<(), ()> {
    if frame.is_empty() {
        return send_stream
            .send_data(Bytes::new(), end_of_stream)
            .map_err(|_| ());
    }
    let mut remaining = frame;
    while !remaining.is_empty() {
        send_stream.reserve_capacity(remaining.len());
        let cap_res = tokio::select! {
            biased;
            _ = cancel_tok.cancelled() => {
                send_stream.send_reset(h2::Reason::CANCEL);
                return Err(());
            }
            res = std::future::poll_fn(|cx| send_stream.poll_capacity(cx)) => res,
        };
        let Some(Ok(cap)) = cap_res else {
            return Err(());
        };
        if cap == 0 {
            continue;
        }
        let to_send = remaining.len().min(cap);
        let chunk = remaining.split_to(to_send);
        let is_last = end_of_stream && remaining.is_empty();
        if send_stream.send_data(chunk, is_last).is_err() {
            return Err(());
        }
    }
    Ok(())
}

async fn collect_single_client_response<Res: Send + 'static>(
    stream: InterceptedClientStream,
    method_name: &str,
) -> Result<Res, RpcError> {
    let InterceptedClientStream {
        headers_slot,
        trailers_slot,
        mut responses,
        cancel_token,
    } = stream;
    let mut response_val: Option<Res> = None;
    while let Some(item) = responses.next().await {
        let boxed = item?;
        if response_val.is_some() {
            cancel_token.cancel_with_reason("Received multiple responses for single-response call");
            return Err(RpcError::new(
                RpcErrorCode::Internal,
                format!("Received multiple response messages for '{method_name}'"),
            ));
        }
        let val = *boxed.downcast::<Res>().expect("response type mismatch");
        response_val = Some(val);
    }

    headers_slot.wait().await?;
    trailers_slot.wait().await?;

    response_val.ok_or_else(|| {
        RpcError::new(
            RpcErrorCode::Internal,
            format!("Server closed stream without returning a response for '{method_name}'"),
        )
    })
}

fn combine_cancel_tokens(
    a: Option<&RpcCancellationToken>,
    b: Option<&RpcCancellationToken>,
) -> Option<RpcCancellationToken> {
    match (a, b) {
        (Some(ta), Some(tb)) => Some(link_two_tokens(ta, tb)),
        (Some(ta), None) => Some(ta.clone()),
        (None, Some(tb)) => Some(tb.clone()),
        (None, None) => None,
    }
}

fn link_two_tokens(a: &RpcCancellationToken, b: &RpcCancellationToken) -> RpcCancellationToken {
    let combined = RpcCancellationToken::new();
    if a.is_cancelled() {
        combined.cancel_with_error(a.error());
        return combined;
    }
    if b.is_cancelled() {
        combined.cancel_with_error(b.error());
        return combined;
    }
    let a_clone = a.clone();
    let b_clone = b.clone();
    let out = combined.clone();
    tokio::spawn(async move {
        tokio::select! {
            _ = a_clone.cancelled() => out.cancel_with_error(a_clone.error()),
            _ = b_clone.cancelled() => out.cancel_with_error(b_clone.error()),
        }
    });
    combined
}

async fn sleep_with_cancel(
    dur: Duration,
    cancel_tok: Option<&RpcCancellationToken>,
) -> Result<(), RpcError> {
    if dur.is_zero() {
        return Ok(());
    }
    if let Some(tok) = cancel_tok {
        if tok.is_cancelled() {
            return Err(tok.error());
        }
        tokio::select! {
            biased;
            _ = tok.cancelled() => Err(tok.error()),
            _ = tokio::time::sleep(dur) => Ok(()),
        }
    } else {
        tokio::time::sleep(dur).await;
        Ok(())
    }
}

fn next_random_f64() -> f64 {
    static SEED: AtomicU64 = AtomicU64::new(0);
    let mut s = SEED.load(Ordering::Relaxed);
    if s == 0 {
        let init = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64)
            .unwrap_or(0x9e37_79b9_7f4a_7c15)
            | 1;
        s = SEED
            .compare_exchange(0, init, Ordering::Relaxed, Ordering::Relaxed)
            .unwrap_or_else(|cur| cur);
    }
    let mut x = SEED
        .fetch_add(0x9e37_79b9_7f4a_7c15, Ordering::Relaxed)
        .wrapping_add(s);
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    let out = x.wrapping_mul(0x2545_f491_4f6c_dd1d);
    (out >> 11) as f64 / ((1u64 << 53) as f64)
}
