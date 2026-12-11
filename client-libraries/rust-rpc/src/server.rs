use std::any::Any;
use std::collections::HashMap;
use std::future::Future;
use std::io;
use std::net::SocketAddr;
use std::panic::AssertUnwindSafe;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::{Bytes, BytesMut};
use futures_core::Stream;
use futures_util::{FutureExt, StreamExt};
use skir_client::{
    AnyMethod, BidiStreamingMethod, DeserializeOptions, Headers, JsonFlavor, Method,
    RequestStreamingMethod, ResponseStreamingMethod, RpcError, RpcErrorCode, UnrecognizedValues,
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, watch, Notify};
use tokio_rustls::TlsAcceptor;

use crate::compression::{CompressionCodec, CompressionRegistry};
use crate::framing::{
    deserialize_message_with_max_depth, encode_end_stream_frame, encode_envelope_frame,
    is_framed_content_type, serialize_message, DecodedFrame, EndStreamEnvelope, FrameDecoder,
    CONTENT_TYPE_SKIR, DEFAULT_MAX_MESSAGE_BYTES, DEFAULT_MIN_COMPRESSION_BYTES,
};
use crate::health::{health_check_method, health_watch_method, HealthRegistry, ServingStatus};
use crate::status::{
    append_custom_headers_to_http_map, encode_status_message, headers_from_http_map,
    percent_decode_uri_component, service_error_to_rpc_error, RpcStatus,
};
use crate::timeout::{now_epoch_ms, parse_timeout_header};
use crate::tls::TlsServerOptions;

const DEFAULT_INBOUND_HIGH_WATER_MARK: usize = 16;
const DEFAULT_MAX_CONCURRENT_STREAMS: u32 = 256;
const H1_HEADER_READ_TIMEOUT: Duration = Duration::from_secs(30);
const H1_IDLE_TIMEOUT: Duration = Duration::from_secs(60);
const DEFAULT_STUDIO_URL: &str =
    "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

/// Type-erased message boxed inside interceptor pipelines.
pub type BoxMessage = Box<dyn Any + Send>;

/// Type-erased asynchronous message stream passed through [`ServerInterceptor`]s.
pub type BoxServerStream = Pin<Box<dyn Stream<Item = Result<BoxMessage, HandlerFailure>> + Send>>;

/// Internal failure representation distinguishing intentional [`RpcError`]s
/// from unexpected errors or panics so `error_logger` and
/// `can_send_unknown_error_message` behave identically to TypeScript.
#[derive(Debug)]
pub enum HandlerFailure {
    /// Intentional structured [`RpcError`].
    Rpc(RpcError),
    /// Unexpected error or caught panic message.
    Unknown(String),
}

impl From<RpcError> for HandlerFailure {
    fn from(err: RpcError) -> Self {
        HandlerFailure::Rpc(err)
    }
}

/// Inbound stream of decoded `Req` items passed to request-streaming and
/// bidirectional-streaming method handlers on [`RpcServer`].
///
/// Implements [`Stream<Item = Result<Req, RpcError>>`] and [`Unpin`], so it can
/// be consumed directly with `while let Some(item) = requests.next().await`.
pub struct RequestStream<Req> {
    inner: Pin<Box<dyn Stream<Item = Result<Req, RpcError>> + Send>>,
}

impl<Req> RequestStream<Req> {
    pub(crate) fn new(stream: impl Stream<Item = Result<Req, RpcError>> + Send + 'static) -> Self {
        Self {
            inner: Box::pin(stream),
        }
    }
}

impl<Req> Stream for RequestStream<Req> {
    type Item = Result<Req, RpcError>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.inner.as_mut().poll_next(cx)
    }
}

// =============================================================================
// ServerCallContext
// =============================================================================

struct CancellationState {
    cancelled: AtomicBool,
    notify: Notify,
    reason: Mutex<Option<RpcError>>,
    callbacks: Mutex<Vec<Box<dyn FnOnce() + Send>>>,
}

impl CancellationState {
    fn new() -> Self {
        Self {
            cancelled: AtomicBool::new(false),
            notify: Notify::new(),
            reason: Mutex::new(None),
            callbacks: Mutex::new(Vec::new()),
        }
    }

    fn cancel(&self, err: RpcError) {
        if self
            .cancelled
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
        {
            *self.reason.lock().unwrap() = Some(err);
            self.notify.notify_waiters();
            let cbs = std::mem::take(&mut *self.callbacks.lock().unwrap());
            for cb in cbs {
                cb();
            }
        }
    }

    fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    async fn cancelled(&self) {
        if self.is_cancelled() {
            return;
        }
        let notified = self.notify.notified();
        if self.is_cancelled() {
            return;
        }
        notified.await;
    }

    fn reason(&self) -> Option<RpcError> {
        self.reason.lock().unwrap().clone()
    }

    fn add_callback(&self, cb: Box<dyn FnOnce() + Send>) {
        let mut guard = self.callbacks.lock().unwrap();
        if self.is_cancelled() {
            drop(guard);
            cb();
        } else {
            guard.push(cb);
        }
    }
}

struct CallContextInner<AuthMeta> {
    method: Arc<dyn AnyMethod>,
    request_headers: Headers,
    response_headers: Mutex<Headers>,
    response_trailers: Mutex<Headers>,
    flush_requested: AtomicBool,
    flush_notify: Notify,
    cancel_state: Arc<CancellationState>,
    deadline_epoch_ms: Option<i64>,
    peer: String,
    authority: String,
    protocol: &'static str,
    tls_peer_certificates: Vec<Vec<u8>>,
    auth: AuthMeta,
}

/// Server-side per-call context passed to every method handler and
/// [`ServerInterceptor`] on [`RpcServer`].
///
/// Cloning a `ServerCallContext` is cheap (`Arc`-backed) and shares the same
/// response headers, trailers, flush trigger, and cooperative cancellation state.
pub struct ServerCallContext<AuthMeta = ()> {
    inner: Arc<CallContextInner<AuthMeta>>,
}

impl<AuthMeta> Clone for ServerCallContext<AuthMeta> {
    fn clone(&self) -> Self {
        Self {
            inner: Arc::clone(&self.inner),
        }
    }
}

impl<AuthMeta: std::fmt::Debug> std::fmt::Debug for ServerCallContext<AuthMeta> {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ServerCallContext")
            .field("method", &self.inner.method.name())
            .field("peer", &self.inner.peer)
            .field("authority", &self.inner.authority)
            .field("protocol", &self.inner.protocol)
            .field("deadline_epoch_ms", &self.inner.deadline_epoch_ms)
            .field("is_cancelled", &self.is_cancelled())
            .field("auth", &self.inner.auth)
            .finish()
    }
}

impl<AuthMeta> ServerCallContext<AuthMeta> {
    #[allow(clippy::too_many_arguments)]
    fn new(
        method: Arc<dyn AnyMethod>,
        request_headers: Headers,
        cancel_state: Arc<CancellationState>,
        deadline_epoch_ms: Option<i64>,
        peer: String,
        authority: String,
        protocol: &'static str,
        tls_peer_certificates: Vec<Vec<u8>>,
        auth: AuthMeta,
    ) -> Self {
        Self {
            inner: Arc::new(CallContextInner {
                method,
                request_headers,
                response_headers: Mutex::new(Headers::new()),
                response_trailers: Mutex::new(Headers::new()),
                flush_requested: AtomicBool::new(false),
                flush_notify: Notify::new(),
                cancel_state,
                deadline_epoch_ms,
                peer,
                authority,
                protocol,
                tls_peer_certificates,
                auth,
            }),
        }
    }

    pub(crate) fn with_auth<NewAuth>(&self, auth: NewAuth) -> ServerCallContext<NewAuth> {
        let resp_hdrs = self.inner.response_headers.lock().unwrap().clone();
        let resp_trls = self.inner.response_trailers.lock().unwrap().clone();
        let flush_req = self.inner.flush_requested.load(Ordering::SeqCst);
        ServerCallContext {
            inner: Arc::new(CallContextInner {
                method: Arc::clone(&self.inner.method),
                request_headers: self.inner.request_headers.clone(),
                response_headers: Mutex::new(resp_hdrs),
                response_trailers: Mutex::new(resp_trls),
                flush_requested: AtomicBool::new(flush_req),
                flush_notify: Notify::new(),
                cancel_state: Arc::clone(&self.inner.cancel_state),
                deadline_epoch_ms: self.inner.deadline_epoch_ms,
                peer: self.inner.peer.clone(),
                authority: self.inner.authority.clone(),
                protocol: self.inner.protocol,
                tls_peer_certificates: self.inner.tls_peer_certificates.clone(),
                auth,
            }),
        }
    }

    /// The RPC method descriptor being invoked.
    pub fn method(&self) -> &dyn AnyMethod {
        self.inner.method.as_ref()
    }

    /// Incoming HTTP request headers.
    pub fn request_headers(&self) -> &Headers {
        &self.inner.request_headers
    }

    /// Mutable access to initial response headers.
    ///
    /// Populate before yielding/returning the first response message, or call
    /// [`flush_response_headers`][Self::flush_response_headers] to flush them
    /// immediately on streaming RPCs.
    pub fn response_headers(&self) -> MutexGuard<'_, Headers> {
        self.inner.response_headers.lock().unwrap()
    }

    /// Mutable access to trailing response headers sent in the terminal
    /// End-Of-Stream envelope when the call finishes (both on success and when
    /// returning an [`RpcError`]).
    pub fn response_trailers(&self) -> MutexGuard<'_, Headers> {
        self.inner.response_trailers.lock().unwrap()
    }

    /// Explicitly flushes initial HTTP `200` response headers immediately
    /// before the first response message is produced.
    pub fn flush_response_headers(&self) {
        self.inner.flush_requested.store(true, Ordering::SeqCst);
        self.inner.flush_notify.notify_waiters();
    }

    /// Returns `true` if the client cancelled the stream or the call deadline
    /// expired.
    pub fn is_cancelled(&self) -> bool {
        self.inner.cancel_state.is_cancelled()
    }

    /// Awaits cooperative cancellation (client `RST_STREAM` / disconnect or
    /// server deadline expiry). Completes immediately if already cancelled.
    pub async fn cancelled(&self) {
        self.inner.cancel_state.cancelled().await;
    }

    /// Registers a callback invoked once when this call is cancelled. If the
    /// call is already cancelled, `cb` is invoked synchronously before returning.
    pub fn add_cancel_callback(&self, cb: impl FnOnce() + Send + 'static) {
        self.inner.cancel_state.add_callback(Box::new(cb));
    }

    /// Absolute deadline in Unix epoch milliseconds, if a timeout was set via
    /// `skir-timeout`.
    pub fn deadline_epoch_ms(&self) -> Option<i64> {
        self.inner.deadline_epoch_ms
    }

    /// Remaining time before [`deadline_epoch_ms`][Self::deadline_epoch_ms],
    /// clamped to `Duration::ZERO` when expired, or `None` if unbounded.
    pub fn remaining_time(&self) -> Option<Duration> {
        let dl = self.inner.deadline_epoch_ms?;
        let rem_ms = (dl - now_epoch_ms()).max(0) as u64;
        Some(Duration::from_millis(rem_ms))
    }

    /// Remote peer socket address (`"ip:port"`).
    pub fn peer(&self) -> &str {
        &self.inner.peer
    }

    /// Target `:authority` or `Host` header value.
    pub fn authority(&self) -> &str {
        &self.inner.authority
    }

    /// Wire protocol over which this call arrived (`"framed"` or `"simple"`).
    pub fn protocol(&self) -> &'static str {
        self.inner.protocol
    }

    /// Verified peer TLS certificate chain (DER-encoded X.509 certificates)
    /// when running with TLS/mTLS, or an empty slice if cleartext or
    /// unauthenticated.
    pub fn tls_peer_certificates(&self) -> &[Vec<u8>] {
        &self.inner.tls_peer_certificates
    }

    /// Custom authentication/application metadata produced by `auth_extractor`.
    pub fn auth(&self) -> &AuthMeta {
        &self.inner.auth
    }

    pub(crate) fn cancel_reason(&self) -> Option<RpcError> {
        self.inner.cancel_state.reason()
    }
}

// =============================================================================
// ServerStreamWriter & using_stream_writer
// =============================================================================

/// Push-based writer passed to [`using_stream_writer`] callbacks for
/// response-streaming and bidirectional-streaming handlers.
///
/// Applies bounded backpressure (`high_water_mark`, default `16`) when the
/// client reads slower than the handler produces items.
pub struct ServerStreamWriter<Res> {
    tx: Mutex<Option<mpsc::Sender<Result<Res, HandlerFailure>>>>,
    cancel_state: Arc<CancellationState>,
}

impl<Res> Clone for ServerStreamWriter<Res> {
    fn clone(&self) -> Self {
        let cloned_tx = self.tx.lock().unwrap().clone();
        Self {
            tx: Mutex::new(cloned_tx),
            cancel_state: Arc::clone(&self.cancel_state),
        }
    }
}

impl<Res: Send + 'static> ServerStreamWriter<Res> {
    /// Pushes a response message onto the outbound stream, awaiting consumer
    /// drain if the outbound buffer has reached `high_water_mark`.
    ///
    /// Returns `Err(RpcError)` if the stream was already closed or cancelled.
    pub async fn write(&self, message: Res) -> Result<(), RpcError> {
        if self.cancel_state.is_cancelled() {
            return Err(self
                .cancel_state
                .reason()
                .unwrap_or_else(|| RpcError::new(RpcErrorCode::Cancelled, "Stream cancelled")));
        }
        let sender = {
            let guard = self.tx.lock().unwrap();
            guard.clone()
        };
        let Some(tx) = sender else {
            return Err(RpcError::new(
                RpcErrorCode::FailedPrecondition,
                "Stream writer is already closed",
            ));
        };

        tokio::select! {
            biased;
            _ = self.cancel_state.cancelled() => {
                Err(self
                    .cancel_state
                    .reason()
                    .unwrap_or_else(|| RpcError::new(RpcErrorCode::Cancelled, "Stream cancelled")))
            }
            permit_res = tx.reserve() => {
                match permit_res {
                    Ok(permit) => {
                        permit.send(Ok(message));
                        Ok(())
                    }
                    Err(_) => Err(self
                        .cancel_state
                        .reason()
                        .unwrap_or_else(|| RpcError::new(RpcErrorCode::Cancelled, "Stream closed"))),
                }
            }
        }
    }

    /// Explicitly closes the outbound stream before the callback returns.
    pub fn close(&self) {
        *self.tx.lock().unwrap() = None;
    }
}

/// Stream returned by [`using_stream_writer`].
pub struct WriterResponseStream<Res> {
    rx: mpsc::Receiver<Result<Res, HandlerFailure>>,
}

impl<Res> Stream for WriterResponseStream<Res> {
    type Item = Result<Res, RpcError>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        match self.rx.poll_recv(cx) {
            Poll::Ready(Some(Ok(msg))) => Poll::Ready(Some(Ok(msg))),
            Poll::Ready(Some(Err(HandlerFailure::Rpc(e)))) => Poll::Ready(Some(Err(e))),
            Poll::Ready(Some(Err(HandlerFailure::Unknown(msg)))) => {
                // Propagate panic so outer catch_unwind / unknown-error handler processes it!
                std::panic::panic_any(CaughtHandlerPanic(msg));
            }
            Poll::Ready(None) => Poll::Ready(None),
            Poll::Pending => Poll::Pending,
        }
    }
}

struct CaughtHandlerPanic(String);

/// Push-writer handler adapter returned by [`using_stream_writer`] and
/// [`using_stream_writer_with_options`].
pub struct StreamWriterHandler<Input, Res, AuthMeta, F> {
    handler: F,
    high_water_mark: usize,
    _phantom: std::marker::PhantomData<fn(Input, ServerCallContext<AuthMeta>) -> Res>,
}

/// Adapts an imperative push-based async callback (`writer.write(msg).await?`)
/// into a streaming handler compatible with [`RpcServer::add_method`] for
/// response-streaming and bidirectional-streaming methods (using the default
/// `high_water_mark` of `16`).
///
/// When the callback resolves with `Ok(())`, the stream closes automatically;
/// if it returns `Err(rpc_err)`, the stream terminates with `rpc_err`.
///
/// # Example
///
/// ```no_run
/// use skir_client::{ResponseStreamingMethod, Serializer};
/// use skir_rpc::{using_stream_writer, RpcServer};
///
/// let watch = ResponseStreamingMethod::new(
///     "Watch",
///     1,
///     Serializer::int32(),
///     Serializer::int32(),
///     "",
/// );
/// let mut server = RpcServer::new();
/// server.add_method(
///     &watch,
///     using_stream_writer(|count, writer, _ctx| async move {
///         for i in 0..count {
///             writer.write(i).await?;
///         }
///         Ok(())
///     }),
/// );
/// ```
pub fn using_stream_writer<Input, Res, AuthMeta, F, Fut>(
    handler: F,
) -> StreamWriterHandler<Input, Res, AuthMeta, F>
where
    F: Fn(Input, ServerStreamWriter<Res>, ServerCallContext<AuthMeta>) -> Fut,
    Fut: Future<Output = Result<(), RpcError>>,
{
    using_stream_writer_with_options(DEFAULT_INBOUND_HIGH_WATER_MARK, handler)
}

/// Like [`using_stream_writer`], with a custom outbound message buffer
/// `high_water_mark` before `writer.write()` applies backpressure.
pub fn using_stream_writer_with_options<Input, Res, AuthMeta, F, Fut>(
    high_water_mark: usize,
    handler: F,
) -> StreamWriterHandler<Input, Res, AuthMeta, F>
where
    F: Fn(Input, ServerStreamWriter<Res>, ServerCallContext<AuthMeta>) -> Fut,
    Fut: Future<Output = Result<(), RpcError>>,
{
    StreamWriterHandler {
        handler,
        high_water_mark: high_water_mark.max(1),
        _phantom: std::marker::PhantomData,
    }
}

fn spawn_stream_writer<Input, Res, AuthMeta, F, Fut>(
    handler: &Arc<F>,
    high_water_mark: usize,
    input: Input,
    ctx: ServerCallContext<AuthMeta>,
) -> WriterResponseStream<Res>
where
    Input: Send + 'static,
    Res: Send + 'static,
    AuthMeta: Send + Sync + 'static,
    F: Fn(Input, ServerStreamWriter<Res>, ServerCallContext<AuthMeta>) -> Fut
        + Send
        + Sync
        + 'static,
    Fut: Future<Output = Result<(), RpcError>> + Send + 'static,
{
    let (tx, rx) = mpsc::channel::<Result<Res, HandlerFailure>>(high_water_mark.max(1));
    let writer = ServerStreamWriter {
        tx: Mutex::new(Some(tx.clone())),
        cancel_state: Arc::clone(&ctx.inner.cancel_state),
    };
    let h = Arc::clone(handler);
    tokio::spawn(async move {
        let fut = AssertUnwindSafe(h(input, writer.clone(), ctx));
        match fut.catch_unwind().await {
            Ok(Ok(())) => {
                writer.close();
            }
            Ok(Err(rpc_err)) => {
                writer.close();
                let _ = tx.send(Err(HandlerFailure::Rpc(rpc_err))).await;
            }
            Err(panic_payload) => {
                writer.close();
                let _ = tx
                    .send(Err(HandlerFailure::Unknown(panic_to_string(panic_payload))))
                    .await;
            }
        }
    });
    WriterResponseStream { rx }
}

// =============================================================================
// ServerInterceptor & Error Info
// =============================================================================

/// Downstream continuation passed to [`ServerInterceptor::intercept`].
pub type ServerInterceptorNext<AuthMeta> =
    Arc<dyn Fn(BoxServerStream, ServerCallContext<AuthMeta>) -> BoxServerStream + Send + Sync>;

/// Unified server-side interceptor wrapping unary, response-streaming,
/// request-streaming, and bidirectional-streaming RPCs.
pub trait ServerInterceptor<AuthMeta = ()>: Send + Sync {
    /// Intercepts an incoming RPC call. Call `next(requests, context)` to invoke
    /// the remaining interceptor chain and method handler.
    fn intercept(
        &self,
        requests: BoxServerStream,
        context: ServerCallContext<AuthMeta>,
        next: ServerInterceptorNext<AuthMeta>,
    ) -> BoxServerStream;
}

impl<AuthMeta, F> ServerInterceptor<AuthMeta> for F
where
    F: Fn(
            BoxServerStream,
            ServerCallContext<AuthMeta>,
            ServerInterceptorNext<AuthMeta>,
        ) -> BoxServerStream
        + Send
        + Sync,
{
    fn intercept(
        &self,
        requests: BoxServerStream,
        context: ServerCallContext<AuthMeta>,
        next: ServerInterceptorNext<AuthMeta>,
    ) -> BoxServerStream {
        (self)(requests, context, next)
    }
}

/// Diagnostic context passed to [`RpcServerOptions::error_logger`] and
/// [`RpcServerOptions::can_send_unknown_error_message`] when an unexpected
/// error occurs in a method handler.
pub struct ServerErrorInfo<'a, AuthMeta> {
    /// Description of the unexpected error or panic.
    pub error_message: &'a str,
    /// The method descriptor that failed.
    pub method: &'a dyn AnyMethod,
    /// The per-call context of the failing invocation.
    pub context: &'a ServerCallContext<AuthMeta>,
}

// =============================================================================
// RpcServerOptions & BoundServerAddress
// =============================================================================

/// Asynchronous authentication extractor function type for [`RpcServerOptions`].
pub type AuthExtractor<AuthMeta> = Arc<
    dyn Fn(
            Headers,
            ServerCallContext<()>,
        ) -> Pin<Box<dyn Future<Output = Result<AuthMeta, RpcError>> + Send>>
        + Send
        + Sync,
>;

/// Configuration options for [`RpcServer`].
pub struct RpcServerOptions<AuthMeta = ()> {
    /// URL path prefix where RPC endpoints are mounted (e.g. `"/myapi"` or `"/"`).
    /// Defaults to `"/"`.
    pub base_path: String,

    /// Optional TLS / mTLS configuration. When `None`, runs cleartext `h2c`
    /// (prior knowledge) + HTTP/1.1 on the same port.
    pub tls: Option<TlsServerOptions>,

    /// Extracts typed `AuthMeta` from incoming request headers and call context
    /// before invoking method handlers. May return `Err(RpcError)` (e.g.
    /// `RpcErrorCode::Unauthenticated` or `RpcErrorCode::PermissionDenied`).
    pub auth_extractor: Option<AuthExtractor<AuthMeta>>,

    /// Server-side interceptors executed in registration order around every RPC.
    pub interceptors: Vec<Arc<dyn ServerInterceptor<AuthMeta>>>,

    /// Whether to keep unrecognized values when deserializing requests.
    ///
    /// **WARNING:** Only enable this for data from trusted sources. Malicious
    /// actors could inject fields with IDs not yet defined in your schema. If
    /// you preserve this data and later define those IDs in a future schema
    /// version, the injected data could be deserialized as valid fields,
    /// leading to security vulnerabilities or data corruption.
    ///
    /// Defaults to `false`.
    pub keep_unrecognized_values: bool,

    /// Maximum allowed container nesting depth when deserializing incoming
    /// request payloads (both Skir binary and JSON).
    ///
    /// Setting a non-negative limit protects the server from denial-of-service
    /// attacks (such as stack overflow) caused by maliciously crafted, deeply
    /// nested payloads. Requests exceeding this limit are rejected with
    /// `InvalidArgument` (framed) or HTTP 400 (HTTP/1.1 unary) before recursive
    /// parsing occurs.
    ///
    /// Negative values disable the check. Defaults to `128`.
    pub max_nesting_depth: i32,

    /// Predicate controlling whether unexpected (non-[`RpcError`],
    /// non-`ServiceError`) error messages may be exposed to clients. Defaults
    /// to `false` (masks as `"internal server error"`).
    pub can_send_unknown_error_message:
        Arc<dyn for<'a> Fn(&ServerErrorInfo<'a, AuthMeta>) -> bool + Send + Sync>,

    /// Callback invoked when an unexpected error occurs in a handler.
    pub error_logger: Arc<dyn for<'a> Fn(&ServerErrorInfo<'a, AuthMeta>) + Send + Sync>,

    /// Maximum inbound uncompressed message size in bytes. Defaults to `4 MiB`.
    pub max_receive_message_bytes: usize,

    /// Maximum outbound uncompressed message size in bytes. Defaults to `4 MiB`.
    pub max_send_message_bytes: usize,

    /// Preferred server response compression when accepted by the client
    /// (`"gzip"`, `"br"`, `"deflate"`, `"identity"`, or custom codec name).
    /// When `None`, automatically negotiates from the client's
    /// `skir-accept-encoding` header. Set `Some("identity".to_owned())` to
    /// disable response compression even when clients advertise
    /// `skir-accept-encoding`.
    pub response_compression: Option<String>,

    /// Minimum uncompressed bytes before compressing a response message.
    /// Defaults to `256`.
    pub min_compression_bytes: usize,

    /// Custom compression codecs registered alongside `"gzip"`, `"deflate"`,
    /// and `"br"`.
    pub compression_codecs: Vec<Arc<dyn CompressionCodec>>,

    /// HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` per connection. Defaults to `256`.
    pub max_concurrent_streams: u32,

    /// Enables built-in Health Check (`skir.health.Check`, `skir.health.Watch`,
    /// `GET /healthz`). Defaults to `true`.
    pub enable_health_service: bool,

    /// Enables permissive CORS headers for browser / `WebStreamingRpcClient` /
    /// Skir Studio clients. Defaults to `true`.
    pub enable_cors: bool,

    /// Custom URL for the Skir Studio standalone JS bundle.
    ///
    /// Only used when `expose_schema` is `true` (the default).
    pub studio_app_js_url: String,

    /// Whether to expose the service's method signatures and schema via the
    /// `?list` reflection endpoint and the `?studio` (or empty query) Skir
    /// Studio web UI.
    ///
    /// Set to `false` in production if you do not want clients to inspect your
    /// service's schema or access Skir Studio. When `false`, requests to
    /// `?list`, `?studio`, or an empty query return HTTP `404` (`"not found"`).
    ///
    /// Defaults to `true`.
    pub expose_schema: bool,
}

impl<AuthMeta> Default for RpcServerOptions<AuthMeta> {
    fn default() -> Self {
        Self::new()
    }
}

impl<AuthMeta> RpcServerOptions<AuthMeta> {
    /// Creates default [`RpcServerOptions`] (`keep_unrecognized_values = false`).
    pub fn new() -> Self {
        Self {
            base_path: "/".to_owned(),
            tls: None,
            auth_extractor: None,
            interceptors: Vec::new(),
            keep_unrecognized_values: false,
            max_nesting_depth: 128,
            can_send_unknown_error_message: Arc::new(|_| false),
            error_logger: Arc::new(|info| {
                eprintln!(
                    "skir-rpc: error in method {:?}: {}",
                    info.method.name(),
                    info.error_message
                );
            }),
            max_receive_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
            max_send_message_bytes: DEFAULT_MAX_MESSAGE_BYTES,
            response_compression: None,
            min_compression_bytes: DEFAULT_MIN_COMPRESSION_BYTES,
            compression_codecs: Vec::new(),
            max_concurrent_streams: DEFAULT_MAX_CONCURRENT_STREAMS,
            enable_health_service: true,
            enable_cors: true,
            studio_app_js_url: DEFAULT_STUDIO_URL.to_owned(),
            expose_schema: true,
        }
    }

    /// Sets the URL path prefix (e.g. `"/myapi"` or `"/"`).
    pub fn with_base_path(mut self, base_path: impl Into<String>) -> Self {
        self.base_path = base_path.into();
        self
    }

    /// Sets TLS / mTLS options.
    pub fn with_tls(mut self, tls: TlsServerOptions) -> Self {
        self.tls = Some(tls);
        self
    }

    /// Sets an asynchronous `auth_extractor` producing `AuthMeta` per call.
    pub fn with_auth_extractor<F, Fut>(mut self, extractor: F) -> Self
    where
        F: Fn(Headers, ServerCallContext<()>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<AuthMeta, RpcError>> + Send + 'static,
    {
        self.auth_extractor = Some(Arc::new(move |hdrs, ctx| Box::pin(extractor(hdrs, ctx))));
        self
    }

    /// Sets a synchronous `auth_extractor` producing `AuthMeta` per call.
    pub fn with_sync_auth_extractor<F>(mut self, extractor: F) -> Self
    where
        AuthMeta: Send + 'static,
        F: Fn(&Headers, &ServerCallContext<()>) -> Result<AuthMeta, RpcError>
            + Send
            + Sync
            + 'static,
    {
        self.auth_extractor = Some(Arc::new(move |hdrs, ctx| {
            let res = extractor(&hdrs, &ctx);
            Box::pin(async move { res })
        }));
        self
    }

    /// Appends a [`ServerInterceptor`] (either a closure or a type implementing
    /// [`ServerInterceptor`]).
    pub fn with_interceptor(
        mut self,
        interceptor: impl ServerInterceptor<AuthMeta> + 'static,
    ) -> Self {
        self.interceptors.push(Arc::new(interceptor));
        self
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
    pub fn with_keep_unrecognized_values(mut self, keep: bool) -> Self {
        self.keep_unrecognized_values = keep;
        self
    }

    /// Sets the maximum allowed container nesting depth when deserializing
    /// incoming request payloads (both Skir binary and JSON).
    ///
    /// Setting a non-negative limit protects the server from denial-of-service
    /// attacks caused by deeply nested payloads. Negative values disable the
    /// check. Defaults to `128`.
    pub fn with_max_nesting_depth(mut self, max_nesting_depth: i32) -> Self {
        self.max_nesting_depth = max_nesting_depth;
        self
    }

    /// Sets whether unexpected (non-[`RpcError`], non-`ServiceError`) error
    /// messages may be sent to clients. Defaults to `false`.
    pub fn with_can_send_unknown_error_message(mut self, allow: bool) -> Self {
        self.can_send_unknown_error_message = Arc::new(move |_| allow);
        self
    }

    /// Sets a per-error predicate controlling whether unexpected error messages
    /// may be sent to clients.
    pub fn with_can_send_unknown_error_message_fn(
        mut self,
        pred: impl for<'a> Fn(&ServerErrorInfo<'a, AuthMeta>) -> bool + Send + Sync + 'static,
    ) -> Self {
        self.can_send_unknown_error_message = Arc::new(pred);
        self
    }

    /// Sets the callback invoked when an unexpected error occurs in a handler.
    pub fn with_error_logger(
        mut self,
        logger: impl for<'a> Fn(&ServerErrorInfo<'a, AuthMeta>) + Send + Sync + 'static,
    ) -> Self {
        self.error_logger = Arc::new(logger);
        self
    }

    /// Sets the maximum inbound uncompressed message size in bytes (default `4 MiB`).
    pub fn with_max_receive_message_bytes(mut self, max_bytes: usize) -> Self {
        self.max_receive_message_bytes = max_bytes;
        self
    }

    /// Sets the maximum outbound uncompressed message size in bytes (default `4 MiB`).
    pub fn with_max_send_message_bytes(mut self, max_bytes: usize) -> Self {
        self.max_send_message_bytes = max_bytes;
        self
    }

    /// Sets the preferred server response compression codec (`"gzip"`, `"br"`,
    /// `"deflate"`, `"identity"`).
    pub fn with_response_compression(mut self, codec_name: impl Into<String>) -> Self {
        self.response_compression = Some(codec_name.into());
        self
    }

    /// Sets the minimum uncompressed payload bytes before compressing a response.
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

    /// Sets HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` per connection (default `256`).
    pub fn with_max_concurrent_streams(mut self, max_streams: u32) -> Self {
        self.max_concurrent_streams = max_streams;
        self
    }

    /// Enables or disables the built-in health checking service (default `true`).
    pub fn with_enable_health_service(mut self, enable: bool) -> Self {
        self.enable_health_service = enable;
        self
    }

    /// Enables or disables permissive CORS headers (default `true`).
    pub fn with_enable_cors(mut self, enable: bool) -> Self {
        self.enable_cors = enable;
        self
    }

    /// Sets a custom URL for the Skir Studio standalone JavaScript bundle.
    ///
    /// Only used when `expose_schema` is `true` (the default).
    pub fn with_studio_app_js_url(mut self, url: impl Into<String>) -> Self {
        self.studio_app_js_url = url.into();
        self
    }

    /// Sets whether to expose the service's method signatures and schema via
    /// `?list` and `?studio` (or empty query).
    ///
    /// When `false`, requests to `?list`, `?studio`, or an empty query return
    /// HTTP `404` (`"not found"`) while normal RPC calls continue to work.
    /// Defaults to `true`.
    pub fn with_expose_schema(mut self, expose: bool) -> Self {
        self.expose_schema = expose;
        self
    }
}

/// Bound socket address and full URL returned by [`RpcServer::listen`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BoundServerAddress {
    /// Bound host IP literal (e.g. `"0.0.0.0"` or `"127.0.0.1"`).
    pub host: String,
    /// Bound TCP port.
    pub port: u16,
    /// Normalized URL path prefix (e.g. `"/"` or `"/myapi"`).
    pub base_path: String,
    /// `"http"` or `"https"`.
    pub protocol: &'static str,
    /// Full base URL suitable for passing directly to
    /// `StreamingRpcClient::new(&addr.url)` or `SimpleRpcClient::new(&addr.url)`.
    pub url: String,
}

// =============================================================================
// Sealed Method Registration Trait (`RegisterRpcMethod`)
// =============================================================================

mod private {
    pub trait Sealed {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::Method<Req, Res> {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::ResponseStreamingMethod<Req, Res> {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::RequestStreamingMethod<Req, Res> {}
    impl<Req: 'static, Res: 'static> Sealed for skir_client::BidiStreamingMethod<Req, Res> {}
}

/// Sealed trait enabling unified [`RpcServer::add_method`] overload resolution
/// across all 4 Skir method descriptor types (`Method`,
/// `ResponseStreamingMethod`, `RequestStreamingMethod`, and
/// `BidiStreamingMethod`).
pub trait RegisterRpcMethod<AuthMeta, H>: private::Sealed {
    #[doc(hidden)]
    fn build_registered(&self, handler: H, is_builtin: bool) -> RegisteredMethod<AuthMeta>;
}

impl<Req, Res, AuthMeta, H, Fut> RegisterRpcMethod<AuthMeta, H> for Method<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    AuthMeta: Send + Sync + 'static,
    H: Fn(Req, ServerCallContext<AuthMeta>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<Res, RpcError>> + Send + 'static,
{
    fn build_registered(&self, handler: H, is_builtin: bool) -> RegisteredMethod<AuthMeta> {
        let handler = Arc::new(handler);
        let req_ser = self.request_serializer.clone();
        let req_ser_simple = self.request_serializer.clone();
        let res_ser = self.response_serializer.clone();
        let res_ser_simple = self.response_serializer.clone();
        let method_name = self.name.clone();
        let method_arc: Arc<dyn AnyMethod> = Arc::new(self.clone());

        RegisteredMethod {
            method: method_arc,
            is_builtin,
            decode_req: Arc::new(move |bytes, keep, max_depth| {
                let val = deserialize_message_with_max_depth(&req_ser, bytes, keep, max_depth)?;
                Ok(Box::new(val) as BoxMessage)
            }),
            decode_simple_json: Some(Arc::new(move |json_code, keep, max_depth| {
                let policy = if keep {
                    UnrecognizedValues::Keep
                } else {
                    UnrecognizedValues::Drop
                };
                let opts = DeserializeOptions::new()
                    .with_unrecognized_values(policy)
                    .with_max_nesting_depth(max_depth);
                let val = req_ser_simple
                    .from_json_with_options(json_code, opts)
                    .map_err(|e| e.to_string())?;
                Ok(Box::new(val) as BoxMessage)
            })),
            encode_res: Arc::new(move |boxed| {
                let val = boxed.downcast::<Res>().expect("response type mismatch");
                serialize_message(&res_ser, &val)
            }),
            encode_simple_json: Some(Arc::new(move |boxed, flavor| {
                let val = boxed.downcast::<Res>().expect("response type mismatch");
                res_ser_simple.to_json(&val, flavor)
            })),
            invoke: Arc::new(move |mut reqs, ctx| {
                let h = Arc::clone(&handler);
                let m_name = method_name.clone();
                Box::pin(futures_util::stream::once(async move {
                    let req_box = take_single_request(&mut reqs, &m_name).await?;
                    let req = *req_box.downcast::<Req>().expect("request type mismatch");
                    match AssertUnwindSafe(h(req, ctx)).catch_unwind().await {
                        Ok(Ok(res)) => Ok(Box::new(res) as BoxMessage),
                        Ok(Err(rpc_err)) => Err(HandlerFailure::Rpc(rpc_err)),
                        Err(p) => Err(HandlerFailure::Unknown(panic_to_string(p))),
                    }
                }))
            }),
        }
    }
}

impl<Req, Res, AuthMeta, H, St> RegisterRpcMethod<AuthMeta, H> for ResponseStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    AuthMeta: Send + Sync + 'static,
    H: Fn(Req, ServerCallContext<AuthMeta>) -> St + Send + Sync + 'static,
    St: Stream<Item = Result<Res, RpcError>> + Send + 'static,
{
    fn build_registered(&self, handler: H, is_builtin: bool) -> RegisteredMethod<AuthMeta> {
        let handler = Arc::new(handler);
        let req_ser = self.request_serializer.clone();
        let res_ser = self.response_serializer.clone();
        let method_name = self.name.clone();
        let method_arc: Arc<dyn AnyMethod> = Arc::new(self.clone());

        RegisteredMethod {
            method: method_arc,
            is_builtin,
            decode_req: Arc::new(move |bytes, keep, max_depth| {
                let val = deserialize_message_with_max_depth(&req_ser, bytes, keep, max_depth)?;
                Ok(Box::new(val) as BoxMessage)
            }),
            decode_simple_json: None,
            encode_res: Arc::new(move |boxed| {
                let val = boxed.downcast::<Res>().expect("response type mismatch");
                serialize_message(&res_ser, &val)
            }),
            encode_simple_json: None,
            invoke: Arc::new(move |mut reqs, ctx| {
                let h = Arc::clone(&handler);
                let m_name = method_name.clone();
                let init_fut = async move {
                    let req_box = take_single_request(&mut reqs, &m_name).await?;
                    let req = *req_box.downcast::<Req>().expect("request type mismatch");
                    let st = match std::panic::catch_unwind(AssertUnwindSafe(|| h(req, ctx))) {
                        Ok(s) => s,
                        Err(p) => return Err(HandlerFailure::Unknown(panic_to_string(p))),
                    };
                    Ok(wrap_catching_stream(st))
                };
                flatten_result_stream(init_fut)
            }),
        }
    }
}

impl<Req, Res, AuthMeta, H, Fut> RegisterRpcMethod<AuthMeta, H> for RequestStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    AuthMeta: Send + Sync + 'static,
    H: Fn(RequestStream<Req>, ServerCallContext<AuthMeta>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<Res, RpcError>> + Send + 'static,
{
    fn build_registered(&self, handler: H, is_builtin: bool) -> RegisteredMethod<AuthMeta> {
        let handler = Arc::new(handler);
        let req_ser = self.request_serializer.clone();
        let res_ser = self.response_serializer.clone();
        let method_arc: Arc<dyn AnyMethod> = Arc::new(self.clone());

        RegisteredMethod {
            method: method_arc,
            is_builtin,
            decode_req: Arc::new(move |bytes, keep, max_depth| {
                let val = deserialize_message_with_max_depth(&req_ser, bytes, keep, max_depth)?;
                Ok(Box::new(val) as BoxMessage)
            }),
            decode_simple_json: None,
            encode_res: Arc::new(move |boxed| {
                let val = boxed.downcast::<Res>().expect("response type mismatch");
                serialize_message(&res_ser, &val)
            }),
            encode_simple_json: None,
            invoke: Arc::new(move |reqs, ctx| {
                let h = Arc::clone(&handler);
                let typed_reqs = downcast_request_stream::<Req>(reqs);
                Box::pin(futures_util::stream::once(async move {
                    match AssertUnwindSafe(h(typed_reqs, ctx)).catch_unwind().await {
                        Ok(Ok(res)) => Ok(Box::new(res) as BoxMessage),
                        Ok(Err(rpc_err)) => Err(HandlerFailure::Rpc(rpc_err)),
                        Err(p) => Err(HandlerFailure::Unknown(panic_to_string(p))),
                    }
                }))
            }),
        }
    }
}

impl<Req, Res, AuthMeta, H, St> RegisterRpcMethod<AuthMeta, H> for BidiStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    AuthMeta: Send + Sync + 'static,
    H: Fn(RequestStream<Req>, ServerCallContext<AuthMeta>) -> St + Send + Sync + 'static,
    St: Stream<Item = Result<Res, RpcError>> + Send + 'static,
{
    fn build_registered(&self, handler: H, is_builtin: bool) -> RegisteredMethod<AuthMeta> {
        let handler = Arc::new(handler);
        let req_ser = self.request_serializer.clone();
        let res_ser = self.response_serializer.clone();
        let method_arc: Arc<dyn AnyMethod> = Arc::new(self.clone());

        RegisteredMethod {
            method: method_arc,
            is_builtin,
            decode_req: Arc::new(move |bytes, keep, max_depth| {
                let val = deserialize_message_with_max_depth(&req_ser, bytes, keep, max_depth)?;
                Ok(Box::new(val) as BoxMessage)
            }),
            decode_simple_json: None,
            encode_res: Arc::new(move |boxed| {
                let val = boxed.downcast::<Res>().expect("response type mismatch");
                serialize_message(&res_ser, &val)
            }),
            encode_simple_json: None,
            invoke: Arc::new(move |reqs, ctx| {
                let h = Arc::clone(&handler);
                let typed_reqs = downcast_request_stream::<Req>(reqs);
                match std::panic::catch_unwind(AssertUnwindSafe(|| h(typed_reqs, ctx))) {
                    Ok(st) => wrap_catching_stream(st),
                    Err(p) => Box::pin(futures_util::stream::once(async move {
                        Err(HandlerFailure::Unknown(panic_to_string(p)))
                    })),
                }
            }),
        }
    }
}

impl<Req, Res, AuthMeta, F, Fut>
    RegisterRpcMethod<AuthMeta, StreamWriterHandler<Req, Res, AuthMeta, F>>
    for ResponseStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    AuthMeta: Send + Sync + 'static,
    F: Fn(Req, ServerStreamWriter<Res>, ServerCallContext<AuthMeta>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<(), RpcError>> + Send + 'static,
{
    fn build_registered(
        &self,
        writer_handler: StreamWriterHandler<Req, Res, AuthMeta, F>,
        is_builtin: bool,
    ) -> RegisteredMethod<AuthMeta> {
        let handler = Arc::new(writer_handler.handler);
        let hwm = writer_handler.high_water_mark;
        self.build_registered(
            move |req: Req, ctx: ServerCallContext<AuthMeta>| {
                spawn_stream_writer(&handler, hwm, req, ctx)
            },
            is_builtin,
        )
    }
}

impl<Req, Res, AuthMeta, F, Fut>
    RegisterRpcMethod<AuthMeta, StreamWriterHandler<RequestStream<Req>, Res, AuthMeta, F>>
    for BidiStreamingMethod<Req, Res>
where
    Req: Send + 'static,
    Res: Send + 'static,
    AuthMeta: Send + Sync + 'static,
    F: Fn(RequestStream<Req>, ServerStreamWriter<Res>, ServerCallContext<AuthMeta>) -> Fut
        + Send
        + Sync
        + 'static,
    Fut: Future<Output = Result<(), RpcError>> + Send + 'static,
{
    fn build_registered(
        &self,
        writer_handler: StreamWriterHandler<RequestStream<Req>, Res, AuthMeta, F>,
        is_builtin: bool,
    ) -> RegisteredMethod<AuthMeta> {
        let handler = Arc::new(writer_handler.handler);
        let hwm = writer_handler.high_water_mark;
        self.build_registered(
            move |reqs: RequestStream<Req>, ctx: ServerCallContext<AuthMeta>| {
                spawn_stream_writer(&handler, hwm, reqs, ctx)
            },
            is_builtin,
        )
    }
}

#[doc(hidden)]
pub struct RegisteredMethod<AuthMeta> {
    method: Arc<dyn AnyMethod>,
    is_builtin: bool,
    decode_req: Arc<dyn Fn(&[u8], bool, i32) -> Result<BoxMessage, RpcError> + Send + Sync>,
    decode_simple_json:
        Option<Arc<dyn Fn(&str, bool, i32) -> Result<BoxMessage, String> + Send + Sync>>,
    encode_res: Arc<dyn Fn(BoxMessage) -> Vec<u8> + Send + Sync>,
    encode_simple_json: Option<Arc<dyn Fn(BoxMessage, JsonFlavor) -> String + Send + Sync>>,
    invoke:
        Arc<dyn Fn(BoxServerStream, ServerCallContext<AuthMeta>) -> BoxServerStream + Send + Sync>,
}

// =============================================================================
// RpcServer
// =============================================================================

struct ServerSharedState<AuthMeta> {
    methods_by_number: HashMap<i64, Arc<RegisteredMethod<AuthMeta>>>,
    interceptors: Vec<Arc<dyn ServerInterceptor<AuthMeta>>>,
    compression_registry: CompressionRegistry,
    health_registry: Arc<HealthRegistry>,
    options: RpcServerOptions<AuthMeta>,
    base_path: String,
    default_auth_factory: Option<Arc<dyn Fn() -> AuthMeta + Send + Sync>>,
    shutting_down: AtomicBool,
    in_flight_calls: AtomicUsize,
    drain_notify: Notify,
}

/// Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server.
///
/// `RpcServer` is an unconditional wire superset of [`skir_client::Service`]:
/// - **HTTP/2 (`h2` over TLS/mTLS and cleartext `h2c` prior knowledge)** for
///   multiplexed unary, response-streaming, request-streaming, and full-duplex
///   bidirectional-streaming RPCs (`StreamingRpcClient`).
/// - **HTTP/1.1 & HTTP/2 framed `application/skir` streaming** via `0x02`
///   End-Of-Stream envelopes for browser and Edge `WebStreamingRpcClient`
///   callers without an Envoy / `grpc-web` proxy.
/// - **HTTP/1.1 simple unary protocol (`POST` & `GET`, `?list`, `?studio`)** on
///   the exact same port for `SimpleRpcClient` and legacy `ServiceClient`
///   callers.
/// - Built-in Health Checking (`skir.health.Check`, `skir.health.Watch`,
///   `GET /healthz`), `gzip`/`deflate`/`br` compression, deadlines, cooperative
///   cancellation, interceptors, structured [`RpcError`] details, and graceful
///   HTTP/2 `GOAWAY` connection draining.
pub struct RpcServer<AuthMeta = ()> {
    options: RpcServerOptions<AuthMeta>,
    base_path: String,
    methods_by_number: HashMap<i64, Arc<RegisteredMethod<AuthMeta>>>,
    health_registry: Arc<HealthRegistry>,
    default_auth_factory: Option<Arc<dyn Fn() -> AuthMeta + Send + Sync>>,

    // Runtime state once listening
    shared: Option<Arc<ServerSharedState<AuthMeta>>>,
    bound_address: Option<BoundServerAddress>,
    accept_task: Option<tokio::task::JoinHandle<()>>,
    goaway_tx: Option<watch::Sender<bool>>,
    conn_tasks: Arc<Mutex<Vec<tokio::task::JoinHandle<()>>>>,
}

impl Default for RpcServer<()> {
    fn default() -> Self {
        Self::new()
    }
}

impl RpcServer<()> {
    /// Creates a new [`RpcServer`] with `AuthMeta = ()` and default options.
    pub fn new() -> Self {
        let mut srv = Self::build_internal(RpcServerOptions::new(), Some(Arc::new(|| ())));
        srv.register_builtin_health_if_enabled();
        srv
    }

    /// Creates a new [`RpcServer`] with `AuthMeta = ()` and custom
    /// [`RpcServerOptions`].
    pub fn with_options(options: RpcServerOptions<()>) -> Self {
        let mut srv = Self::build_internal(options, Some(Arc::new(|| ())));
        srv.register_builtin_health_if_enabled();
        srv
    }
}

impl<AuthMeta: Send + Sync + 'static> RpcServer<AuthMeta> {
    /// Creates a new [`RpcServer`] with custom `AuthMeta` and options.
    ///
    /// When `AuthMeta` does not implement [`Default`], configure
    /// [`RpcServerOptions::with_auth_extractor`] (or [`RpcServer::with_default_auth`]).
    pub fn with_auth_options(options: RpcServerOptions<AuthMeta>) -> Self {
        let mut srv = Self::build_internal(options, None);
        srv.register_builtin_health_if_enabled();
        srv
    }

    /// Creates a new [`RpcServer`] where `AuthMeta: Default` falls back to
    /// `AuthMeta::default()` if no `auth_extractor` is configured.
    pub fn with_default_auth(options: RpcServerOptions<AuthMeta>) -> Self
    where
        AuthMeta: Default,
    {
        let mut srv = Self::build_internal(options, Some(Arc::new(AuthMeta::default)));
        srv.register_builtin_health_if_enabled();
        srv
    }

    fn build_internal(
        options: RpcServerOptions<AuthMeta>,
        default_auth_factory: Option<Arc<dyn Fn() -> AuthMeta + Send + Sync>>,
    ) -> Self {
        let base_path = normalize_base_path(&options.base_path);
        Self {
            options,
            base_path,
            methods_by_number: HashMap::new(),
            health_registry: Arc::new(HealthRegistry::new()),
            default_auth_factory,
            shared: None,
            bound_address: None,
            accept_task: None,
            goaway_tx: None,
            conn_tasks: Arc::new(Mutex::new(Vec::new())),
        }
    }

    fn register_builtin_health_if_enabled(&mut self) {
        if !self.options.enable_health_service {
            return;
        }
        let hr_check = Arc::clone(&self.health_registry);
        let check_reg = health_check_method().build_registered(
            move |service: String, _ctx: ServerCallContext<AuthMeta>| {
                let hr = Arc::clone(&hr_check);
                async move { hr.handle_check(&service) }
            },
            true,
        );
        self.methods_by_number
            .insert(health_check_method().number, Arc::new(check_reg));

        let hr_watch = Arc::clone(&self.health_registry);
        let watch_reg = health_watch_method().build_registered(
            move |service: String, _ctx: ServerCallContext<AuthMeta>| {
                hr_watch.watch_stream(&service)
            },
            true,
        );
        self.methods_by_number
            .insert(health_watch_method().number, Arc::new(watch_reg));
    }

    /// Appends a [`ServerInterceptor`] (either a closure or a type implementing
    /// [`ServerInterceptor`]) to this server (must be called before
    /// [`listen`][Self::listen]).
    pub fn add_interceptor(
        &mut self,
        interceptor: impl ServerInterceptor<AuthMeta> + 'static,
    ) -> &mut Self {
        self.options.interceptors.push(Arc::new(interceptor));
        self
    }

    /// Updates the serving health status reported by `skir.health.Check`,
    /// `skir.health.Watch`, and `GET /healthz`.
    ///
    /// Pass `""` as `service` to update overall server health.
    pub fn set_health_status(&self, service: &str, status: ServingStatus) {
        self.health_registry.set_status(service, status);
    }

    /// Registers a method implementation (unary, response-streaming,
    /// request-streaming, or bidirectional-streaming), inferring the handler
    /// signature from the method descriptor type.
    ///
    /// # Panics
    ///
    /// Panics if a method with the same `number` has already been registered.
    pub fn add_method<M, H>(&mut self, method: &M, handler: H) -> &mut Self
    where
        M: RegisterRpcMethod<AuthMeta, H>,
    {
        let reg = method.build_registered(handler, false);
        let num = reg.method.number();
        if self.methods_by_number.contains_key(&num) {
            panic!(
                "Method with number {} ('{}') is already registered",
                num,
                reg.method.name()
            );
        }
        self.methods_by_number.insert(num, Arc::new(reg));
        self
    }

    /// Registers a unary [`Method`] whose handler returns a boxed `std::error::Error`
    /// (allowing `?` on arbitrary errors or legacy `ServiceError`).
    ///
    /// Downcasts [`RpcError`] first, deprecated [`skir_client::ServiceError`]
    /// second, and passes any other error to `error_logger` and
    /// `can_send_unknown_error_message`.
    #[allow(deprecated)]
    pub fn add_fallible_method<Req, Res, H, Fut>(
        &mut self,
        method: &Method<Req, Res>,
        handler: H,
    ) -> &mut Self
    where
        Req: Send + 'static,
        Res: Send + 'static,
        H: Fn(Req, ServerCallContext<AuthMeta>) -> Fut + Send + Sync + 'static,
        Fut:
            Future<Output = Result<Res, Box<dyn std::error::Error + Send + Sync>>> + Send + 'static,
    {
        let handler = Arc::new(handler);
        let req_ser = method.request_serializer.clone();
        let req_ser_simple = method.request_serializer.clone();
        let res_ser = method.response_serializer.clone();
        let res_ser_simple = method.response_serializer.clone();
        let method_name = method.name.clone();
        let method_arc: Arc<dyn AnyMethod> = Arc::new(method.clone());

        let reg = RegisteredMethod {
            method: method_arc,
            is_builtin: false,
            decode_req: Arc::new(move |bytes, keep, max_depth| {
                let val = deserialize_message_with_max_depth(&req_ser, bytes, keep, max_depth)?;
                Ok(Box::new(val) as BoxMessage)
            }),
            decode_simple_json: Some(Arc::new(move |json_code, keep, max_depth| {
                let policy = if keep {
                    UnrecognizedValues::Keep
                } else {
                    UnrecognizedValues::Drop
                };
                let opts = DeserializeOptions::new()
                    .with_unrecognized_values(policy)
                    .with_max_nesting_depth(max_depth);
                let val = req_ser_simple
                    .from_json_with_options(json_code, opts)
                    .map_err(|e| e.to_string())?;
                Ok(Box::new(val) as BoxMessage)
            })),
            encode_res: Arc::new(move |boxed| {
                let val = boxed.downcast::<Res>().expect("response type mismatch");
                serialize_message(&res_ser, &val)
            }),
            encode_simple_json: Some(Arc::new(move |boxed, flavor| {
                let val = boxed.downcast::<Res>().expect("response type mismatch");
                res_ser_simple.to_json(&val, flavor)
            })),
            invoke: Arc::new(move |mut reqs, ctx| {
                let h = Arc::clone(&handler);
                let m_name = method_name.clone();
                Box::pin(futures_util::stream::once(async move {
                    let req_box = take_single_request(&mut reqs, &m_name).await?;
                    let req = *req_box.downcast::<Req>().expect("request type mismatch");
                    match AssertUnwindSafe(h(req, ctx)).catch_unwind().await {
                        Ok(Ok(res)) => Ok(Box::new(res) as BoxMessage),
                        Ok(Err(err)) => {
                            if let Some(rpc_err) = err.downcast_ref::<RpcError>() {
                                Err(HandlerFailure::Rpc(rpc_err.clone()))
                            } else if let Some(svc_err) =
                                err.downcast_ref::<skir_client::ServiceError>()
                            {
                                Err(HandlerFailure::Rpc(service_error_to_rpc_error(svc_err)))
                            } else {
                                Err(HandlerFailure::Unknown(err.to_string()))
                            }
                        }
                        Err(p) => Err(HandlerFailure::Unknown(panic_to_string(p))),
                    }
                }))
            }),
        };

        let num = reg.method.number();
        if self.methods_by_number.contains_key(&num) {
            panic!(
                "Method with number {} ('{}') is already registered",
                num,
                reg.method.name()
            );
        }
        self.methods_by_number.insert(num, Arc::new(reg));
        self
    }

    /// Returns the currently bound address if listening, or `None`.
    pub fn address(&self) -> Option<&BoundServerAddress> {
        self.bound_address.as_ref()
    }

    /// Binds a TCP listener on `(host, port)` (`port = 0` selects an ephemeral
    /// available port) and starts serving HTTP/2 and HTTP/1.1 SkirRPC traffic.
    pub async fn listen(&mut self, host: &str, port: u16) -> Result<BoundServerAddress, String> {
        if self.accept_task.is_some() {
            return Err("RpcServer is already listening".to_owned());
        }
        if self.options.auth_extractor.is_none() && self.default_auth_factory.is_none() {
            return Err(
                "RpcServer with custom AuthMeta requires RpcServerOptions::with_auth_extractor or RpcServer::with_default_auth"
                    .to_owned(),
            );
        }

        let tls_acceptor = match &self.options.tls {
            Some(tls_opts) => Some(TlsAcceptor::from(tls_opts.build_server_config()?)),
            None => None,
        };

        let bind_target = if host.contains(':') && !host.starts_with('[') {
            format!("[{host}]:{port}")
        } else {
            format!("{host}:{port}")
        };
        let listener = TcpListener::bind(&bind_target)
            .await
            .map_err(|e| format!("Failed to bind '{bind_target}': {e}"))?;
        let local_addr = listener
            .local_addr()
            .map_err(|e| format!("Failed to inspect bound address: {e}"))?;

        let compression_registry = CompressionRegistry::new(&self.options.compression_codecs);
        let copied_opts = RpcServerOptions {
            base_path: self.options.base_path.clone(),
            tls: self.options.tls.clone(),
            auth_extractor: self.options.auth_extractor.clone(),
            interceptors: self.options.interceptors.clone(),
            keep_unrecognized_values: self.options.keep_unrecognized_values,
            max_nesting_depth: self.options.max_nesting_depth,
            can_send_unknown_error_message: Arc::clone(
                &self.options.can_send_unknown_error_message,
            ),
            error_logger: Arc::clone(&self.options.error_logger),
            max_receive_message_bytes: self.options.max_receive_message_bytes,
            max_send_message_bytes: self.options.max_send_message_bytes,
            response_compression: self.options.response_compression.clone(),
            min_compression_bytes: self.options.min_compression_bytes,
            compression_codecs: self.options.compression_codecs.clone(),
            max_concurrent_streams: self.options.max_concurrent_streams,
            enable_health_service: self.options.enable_health_service,
            enable_cors: self.options.enable_cors,
            studio_app_js_url: self.options.studio_app_js_url.clone(),
            expose_schema: self.options.expose_schema,
        };

        let shared = Arc::new(ServerSharedState {
            methods_by_number: self.methods_by_number.clone(),
            interceptors: self.options.interceptors.clone(),
            compression_registry,
            health_registry: Arc::clone(&self.health_registry),
            options: copied_opts,
            base_path: self.base_path.clone(),
            default_auth_factory: self.default_auth_factory.clone(),
            shutting_down: AtomicBool::new(false),
            in_flight_calls: AtomicUsize::new(0),
            drain_notify: Notify::new(),
        });

        let (goaway_tx, goaway_rx) = watch::channel(false);
        let conn_tasks = Arc::clone(&self.conn_tasks);
        let shared_for_loop = Arc::clone(&shared);

        let accept_task = tokio::spawn(async move {
            loop {
                let (tcp_stream, peer_addr) = match listener.accept().await {
                    Ok(pair) => pair,
                    Err(_) => break,
                };
                let _ = tcp_stream.set_nodelay(true);
                let st = Arc::clone(&shared_for_loop);
                let tls_acc = tls_acceptor.clone();
                let mut conn_goaway = goaway_rx.clone();

                let handle = tokio::spawn(async move {
                    if let Some(acceptor) = tls_acc {
                        let Ok(Ok(tls_stream)) = tokio::time::timeout(
                            Duration::from_secs(10),
                            acceptor.accept(tcp_stream),
                        )
                        .await
                        else {
                            return;
                        };
                        let (_, server_conn) = tls_stream.get_ref();
                        let alpn = server_conn.alpn_protocol().map(|b| b.to_vec());
                        let peer_certs: Vec<Vec<u8>> = server_conn
                            .peer_certificates()
                            .map(|certs| certs.iter().map(|c| c.as_ref().to_vec()).collect())
                            .unwrap_or_default();

                        if alpn.as_deref() == Some(b"h2") {
                            serve_h2_connection(
                                tls_stream,
                                peer_addr,
                                peer_certs,
                                st,
                                &mut conn_goaway,
                            )
                            .await;
                        } else {
                            serve_h1_connection(
                                tls_stream,
                                peer_addr,
                                peer_certs,
                                st,
                                &mut conn_goaway,
                            )
                            .await;
                        }
                    } else {
                        match demux_cleartext_connection(tcp_stream).await {
                            Ok((true, io)) => {
                                serve_h2_connection(
                                    io,
                                    peer_addr,
                                    Vec::new(),
                                    st,
                                    &mut conn_goaway,
                                )
                                .await;
                            }
                            Ok((false, io)) => {
                                serve_h1_connection(
                                    io,
                                    peer_addr,
                                    Vec::new(),
                                    st,
                                    &mut conn_goaway,
                                )
                                .await;
                            }
                            Err(_) => {}
                        }
                    }
                });

                let mut tasks_guard = conn_tasks.lock().unwrap();
                tasks_guard.retain(|h| !h.is_finished());
                tasks_guard.push(handle);
            }
        });

        let protocol = if self.options.tls.is_some() {
            "https"
        } else {
            "http"
        };
        let connect_host = match local_addr.ip() {
            std::net::IpAddr::V4(ip) if ip.is_unspecified() => "127.0.0.1".to_owned(),
            std::net::IpAddr::V6(ip) if ip.is_unspecified() => "127.0.0.1".to_owned(),
            std::net::IpAddr::V4(ip) => ip.to_string(),
            std::net::IpAddr::V6(ip) => format!("[{ip}]"),
        };
        let path_part = if self.base_path == "/" {
            ""
        } else {
            &self.base_path
        };
        let bound = BoundServerAddress {
            host: local_addr.ip().to_string(),
            port: local_addr.port(),
            base_path: self.base_path.clone(),
            protocol,
            url: format!(
                "{protocol}://{connect_host}:{}{path_part}",
                local_addr.port()
            ),
        };

        self.shared = Some(shared);
        self.bound_address = Some(bound.clone());
        self.accept_task = Some(accept_task);
        self.goaway_tx = Some(goaway_tx);

        Ok(bound)
    }

    /// Gracefully drains active RPCs (setting `""` health to
    /// [`ServingStatus::NotServing`], stopping new accepts, sending HTTP/2
    /// `GOAWAY` to connected clients, and waiting up to `grace_period` for
    /// in-flight calls to complete) before closing remaining connections.
    pub async fn shutdown(&mut self, grace_period: Duration) {
        let Some(accept_task) = self.accept_task.take() else {
            return;
        };
        accept_task.abort();
        self.bound_address = None;

        self.health_registry
            .set_status("", ServingStatus::NotServing);

        if let Some(shared) = &self.shared {
            shared.shutting_down.store(true, Ordering::SeqCst);
        }
        if let Some(tx) = self.goaway_tx.take() {
            let _ = tx.send(true);
        }

        let handles: Vec<tokio::task::JoinHandle<()>> =
            std::mem::take(&mut *self.conn_tasks.lock().unwrap());

        if !grace_period.is_zero() {
            if let Some(shared) = &self.shared {
                let drain_fut = async {
                    loop {
                        if shared.in_flight_calls.load(Ordering::SeqCst) == 0 {
                            break;
                        }
                        let notified = shared.drain_notify.notified();
                        if shared.in_flight_calls.load(Ordering::SeqCst) == 0 {
                            break;
                        }
                        notified.await;
                    }
                    // Give h2 connections a brief moment to flush final GOAWAY / DATA frames.
                    let deadline = tokio::time::Instant::now() + Duration::from_millis(50);
                    for h in &handles {
                        if !h.is_finished() {
                            let rem =
                                deadline.saturating_duration_since(tokio::time::Instant::now());
                            if rem.is_zero() {
                                break;
                            }
                            tokio::time::sleep(Duration::from_millis(5).min(rem)).await;
                        }
                    }
                };
                let _ = tokio::time::timeout(grace_period, drain_fut).await;
            }
        }

        for h in handles {
            h.abort();
        }
        self.shared = None;
    }
}

// =============================================================================
// Cleartext Demux (`"PRI "` 4-byte peek)
// =============================================================================

struct PrefixedIo<S> {
    prefix: Bytes,
    inner: S,
}

impl<S: AsyncRead + Unpin> AsyncRead for PrefixedIo<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        if !self.prefix.is_empty() {
            let to_copy = self.prefix.len().min(buf.remaining());
            buf.put_slice(&self.prefix.split_to(to_copy));
            return Poll::Ready(Ok(()));
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for PrefixedIo<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

async fn demux_cleartext_connection<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: S,
) -> io::Result<(bool, PrefixedIo<S>)> {
    const H2_MAGIC: &[u8; 4] = b"PRI ";
    let mut prefix = BytesMut::with_capacity(4);
    let mut byte = [0u8; 4];

    let read_res = tokio::time::timeout(Duration::from_secs(10), async {
        while prefix.len() < 4 {
            let n = stream.read(&mut byte[..4 - prefix.len()]).await?;
            if n == 0 {
                break;
            }
            prefix.extend_from_slice(&byte[..n]);
            // Early exit as soon as any byte differs from "PRI "
            let mismatch = prefix
                .iter()
                .enumerate()
                .any(|(idx, &b)| b != H2_MAGIC[idx]);
            if mismatch {
                return Ok::<bool, io::Error>(false);
            }
        }
        Ok(prefix.as_ref() == H2_MAGIC)
    })
    .await;

    match read_res {
        Ok(Ok(is_h2)) => Ok((
            is_h2,
            PrefixedIo {
                prefix: prefix.freeze(),
                inner: stream,
            },
        )),
        Ok(Err(e)) => Err(e),
        Err(_) => Err(io::Error::new(io::ErrorKind::TimedOut, "demux timed out")),
    }
}

// =============================================================================
// HTTP/2 Connection & Stream Execution
// =============================================================================

async fn serve_h2_connection<S, AuthMeta>(
    io: S,
    peer_addr: SocketAddr,
    peer_certs: Vec<Vec<u8>>,
    shared: Arc<ServerSharedState<AuthMeta>>,
    goaway_rx: &mut watch::Receiver<bool>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    AuthMeta: Send + Sync + 'static,
{
    let mut builder = h2::server::Builder::new();
    builder.max_concurrent_streams(shared.options.max_concurrent_streams);
    builder.max_frame_size(1_048_576);

    let Ok(mut conn) = builder.handshake(io).await else {
        return;
    };

    let mut graceful_started = false;
    loop {
        if !graceful_started && *goaway_rx.borrow() {
            conn.graceful_shutdown();
            graceful_started = true;
        }

        let next_stream = if graceful_started {
            conn.accept().await
        } else {
            tokio::select! {
                biased;
                changed = goaway_rx.changed() => {
                    if changed.is_ok() && *goaway_rx.borrow() {
                        conn.graceful_shutdown();
                        graceful_started = true;
                    }
                    continue;
                }
                res = conn.accept() => res,
            }
        };

        match next_stream {
            Some(Ok((req, respond))) => {
                let st = Arc::clone(&shared);
                let certs = peer_certs.clone();
                tokio::spawn(async move {
                    handle_h2_stream(req, respond, peer_addr, certs, st).await;
                });
            }
            Some(Err(_)) | None => break,
        }
    }
}

async fn handle_h2_stream<AuthMeta>(
    req: http::Request<h2::RecvStream>,
    mut respond: h2::server::SendResponse<Bytes>,
    peer_addr: SocketAddr,
    peer_certs: Vec<Vec<u8>>,
    shared: Arc<ServerSharedState<AuthMeta>>,
) where
    AuthMeta: Send + Sync + 'static,
{
    let method = req.method().as_str().to_ascii_uppercase();
    let pathname = req.uri().path().to_owned();
    let raw_query = req.uri().query().unwrap_or("").to_owned();

    if method == "OPTIONS" && shared.options.enable_cors {
        let mut resp = http::Response::builder().status(204).body(()).unwrap();
        insert_cors_headers(&shared, resp.headers_mut());
        let _ = respond.send_response(resp, true);
        return;
    }

    if method == "GET"
        && shared.options.enable_health_service
        && shared.is_health_http_path(&pathname)
    {
        let svc = extract_query_param(&raw_query, "service").unwrap_or_default();
        let (code, body) = match shared.health_registry.get_status(&svc) {
            Some(ServingStatus::Serving) => (200, "SERVING"),
            Some(other) => (503, other.as_str()),
            None => (404, "SERVICE_UNKNOWN"),
        };
        send_h2_plain(
            &shared,
            &mut respond,
            code,
            "text/plain; charset=utf-8",
            body,
            None,
        );
        return;
    }

    let content_type = req
        .headers()
        .get(http::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok());

    if method == "POST" && is_framed_content_type(content_type) {
        let authority = req
            .uri()
            .authority()
            .map(|a| a.as_str().to_owned())
            .or_else(|| {
                req.headers()
                    .get(http::header::HOST)
                    .and_then(|v| v.to_str().ok())
                    .map(ToOwned::to_owned)
            })
            .unwrap_or_default();
        let (parts, recv_body) = req.into_parts();
        execute_h2_framed_call(
            parts.headers,
            pathname,
            peer_addr,
            peer_certs,
            authority,
            recv_body,
            respond,
            shared,
        )
        .await;
        return;
    }

    // Unconditional HTTP/1.1 simple unary compatibility on base_path over HTTP/2
    if shared.matches_base_path(&pathname) {
        let authority = req
            .uri()
            .authority()
            .map(|a| a.as_str().to_owned())
            .unwrap_or_default();
        let (parts, mut recv_body) = req.into_parts();
        let req_body = if method == "GET" {
            match percent_decode_uri_component(&raw_query) {
                Ok(s) => s,
                Err(_) => {
                    send_h2_plain(
                        &shared,
                        &mut respond,
                        400,
                        "text/plain; charset=utf-8",
                        "bad request: invalid query encoding",
                        None,
                    );
                    return;
                }
            }
        } else if method == "POST" {
            if let Some(cl) = parts
                .headers
                .get(http::header::CONTENT_LENGTH)
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.trim().parse::<usize>().ok())
            {
                if cl > shared.options.max_receive_message_bytes {
                    send_h2_plain(
                        &shared,
                        &mut respond,
                        413,
                        "text/plain; charset=utf-8",
                        &format!(
                            "Request body exceeds maximum size ({} bytes)",
                            shared.options.max_receive_message_bytes
                        ),
                        None,
                    );
                    return;
                }
            }
            match read_full_h2_body_utf8(&mut recv_body, shared.options.max_receive_message_bytes)
                .await
            {
                Ok(s) => s,
                Err(SimpleReadError::TooLarge(msg)) => {
                    send_h2_plain(
                        &shared,
                        &mut respond,
                        413,
                        "text/plain; charset=utf-8",
                        &msg,
                        None,
                    );
                    return;
                }
                Err(SimpleReadError::BadBody) => {
                    send_h2_plain(
                        &shared,
                        &mut respond,
                        400,
                        "text/plain; charset=utf-8",
                        "bad request: failed to read body",
                        None,
                    );
                    return;
                }
            }
        } else {
            send_h2_plain(
                &shared,
                &mut respond,
                405,
                "text/plain; charset=utf-8",
                "Method Not Allowed",
                None,
            );
            return;
        };

        let simple_resp = shared
            .execute_simple_request(&req_body, &parts.headers, peer_addr, peer_certs, authority)
            .await;
        send_h2_plain(
            &shared,
            &mut respond,
            simple_resp.status_code,
            simple_resp.content_type,
            &simple_resp.data,
            Some(&simple_resp.extra_headers),
        );
        return;
    }

    send_h2_plain(
        &shared,
        &mut respond,
        404,
        "text/plain; charset=utf-8",
        "Not Found",
        None,
    );
}

enum H2Responder {
    WaitingHeaders(h2::server::SendResponse<Bytes>),
    Streaming(h2::SendStream<Bytes>),
    Closed,
}

impl H2Responder {
    fn poll_reset(&mut self, cx: &mut Context<'_>) -> Poll<Result<h2::Reason, h2::Error>> {
        match self {
            H2Responder::WaitingHeaders(r) => r.poll_reset(cx),
            H2Responder::Streaming(s) => s.poll_reset(cx),
            H2Responder::Closed => Poll::Pending,
        }
    }

    fn flush_headers<AuthMeta>(
        &mut self,
        shared: &ServerSharedState<AuthMeta>,
        outbound_codec_name: &str,
        custom_headers: &Headers,
    ) {
        let taken = std::mem::replace(self, H2Responder::Closed);
        match taken {
            H2Responder::WaitingHeaders(mut r) => {
                let mut resp = http::Response::builder().status(200).body(()).unwrap();
                let hdrs = resp.headers_mut();
                hdrs.insert(
                    http::header::CONTENT_TYPE,
                    http::HeaderValue::from_static(CONTENT_TYPE_SKIR),
                );
                if let Ok(accept_val) = http::HeaderValue::from_str(
                    shared.compression_registry.accept_encoding_header_value(),
                ) {
                    hdrs.insert("skir-accept-encoding", accept_val);
                }
                insert_cors_headers(shared, hdrs);
                append_custom_headers_to_http_map(custom_headers, hdrs);
                if outbound_codec_name != "identity" {
                    if let Ok(enc_val) = http::HeaderValue::from_str(outbound_codec_name) {
                        hdrs.insert("skir-encoding", enc_val);
                    }
                }
                match r.send_response(resp, false) {
                    Ok(send_stream) => *self = H2Responder::Streaming(send_stream),
                    Err(_) => *self = H2Responder::Closed,
                }
            }
            other => *self = other,
        }
    }

    async fn send_frame(&mut self, frame: Bytes, end_of_stream: bool) -> Result<(), ()> {
        let H2Responder::Streaming(send_stream) = self else {
            return Err(());
        };
        if frame.is_empty() {
            return send_stream
                .send_data(Bytes::new(), end_of_stream)
                .map_err(|_| ());
        }
        let mut remaining = frame;
        while !remaining.is_empty() {
            send_stream.reserve_capacity(remaining.len());
            let cap_res = std::future::poll_fn(|cx| send_stream.poll_capacity(cx)).await;
            let Some(Ok(cap)) = cap_res else {
                *self = H2Responder::Closed;
                return Err(());
            };
            if cap == 0 {
                continue;
            }
            let to_send = remaining.len().min(cap);
            let chunk = remaining.split_to(to_send);
            let is_last = end_of_stream && remaining.is_empty();
            if send_stream.send_data(chunk, is_last).is_err() {
                *self = H2Responder::Closed;
                return Err(());
            }
        }
        if end_of_stream {
            *self = H2Responder::Closed;
        }
        Ok(())
    }
}

async fn poll_h2_reset_fut(responder: &mut H2Responder) -> Result<h2::Reason, h2::Error> {
    std::future::poll_fn(|cx| responder.poll_reset(cx)).await
}

#[allow(clippy::too_many_arguments)]
async fn execute_h2_framed_call<AuthMeta>(
    raw_headers: http::HeaderMap,
    pathname: String,
    peer_addr: SocketAddr,
    peer_certs: Vec<Vec<u8>>,
    authority: String,
    mut recv_body: h2::RecvStream,
    respond: h2::server::SendResponse<Bytes>,
    shared: Arc<ServerSharedState<AuthMeta>>,
) where
    AuthMeta: Send + Sync + 'static,
{
    let mut responder = H2Responder::WaitingHeaders(respond);

    if shared.shutting_down.load(Ordering::SeqCst) {
        send_early_h2_framed_error(
            &shared,
            &mut responder,
            RpcError::new(RpcErrorCode::Unavailable, "Server is shutting down"),
        )
        .await;
        return;
    }

    let _call_guard = InFlightCallGuard::new(&shared);

    // 1. Parse path & look up method.
    let registered = match shared
        .parse_framed_subpath(&pathname)
        .and_then(|(name, num)| shared.resolve_method(num, name.as_deref()))
    {
        Ok(reg) => reg,
        Err(rpc_err) => {
            send_early_h2_framed_error(&shared, &mut responder, rpc_err).await;
            return;
        }
    };

    // 2. Negotiate inbound & outbound compression codecs.
    let req_encoding = raw_headers
        .get("skir-encoding")
        .and_then(|v| v.to_str().ok());
    let Some(inbound_codec) = shared.compression_registry.get(req_encoding) else {
        send_early_h2_framed_error(
            &shared,
            &mut responder,
            RpcError::new(
                RpcErrorCode::Unimplemented,
                format!(
                    "Unsupported request compression encoding '{}'",
                    req_encoding.unwrap_or("")
                ),
            ),
        )
        .await;
        return;
    };

    let accept_encoding = raw_headers
        .get("skir-accept-encoding")
        .and_then(|v| v.to_str().ok());
    let outbound_codec = shared.negotiate_outbound_codec(accept_encoding);

    // 3. Deadline & cooperative cancellation state.
    let cancel_state = Arc::new(CancellationState::new());
    let raw_timeout = raw_headers
        .get("skir-timeout")
        .or_else(|| raw_headers.get("grpc-timeout"))
        .and_then(|v| v.to_str().ok());
    let timeout_dur = raw_timeout.and_then(parse_timeout_header);
    let deadline_epoch_ms =
        timeout_dur.map(|d| now_epoch_ms().saturating_add(d.as_millis() as i64));

    let deadline_timer_handle = timeout_dur.map(|dur| {
        let cs = Arc::clone(&cancel_state);
        tokio::spawn(async move {
            tokio::time::sleep(dur).await;
            cs.cancel(RpcError::new(
                RpcErrorCode::DeadlineExceeded,
                format!("Deadline exceeded ({}ms)", dur.as_millis()),
            ));
        })
    });

    // 4. Construct CallContext & run auth_extractor BEFORE draining `recv_body`
    //    (because `h2::RecvStream` is pull-based, zero DATA or END_STREAM frames
    //    are dropped or raced while `auth_extractor` executes asynchronously!).
    let request_headers = headers_from_http_map(&raw_headers);
    let peer_str = peer_addr.to_string();
    let pre_auth_ctx = ServerCallContext::new(
        Arc::clone(&registered.method),
        request_headers.clone(),
        Arc::clone(&cancel_state),
        deadline_epoch_ms,
        peer_str,
        authority,
        "framed",
        peer_certs,
        (),
    );

    let auth_val = match shared.extract_auth(&request_headers, &pre_auth_ctx).await {
        Ok(val) => val,
        Err(failure) => {
            if let Some(h) = deadline_timer_handle {
                h.abort();
            }
            let rpc_err = match failure {
                HandlerFailure::Rpc(e) => e,
                HandlerFailure::Unknown(msg) => RpcError::new(
                    RpcErrorCode::Internal,
                    format!("auth_extractor failed: {msg}"),
                ),
            };
            let custom_hdrs = pre_auth_ctx.response_headers().clone();
            responder.flush_headers(&shared, outbound_codec.name(), &custom_hdrs);
            let merged_trailers = pre_auth_ctx
                .response_trailers()
                .merged_with(&rpc_err.headers);
            let detail = rpc_err.detail;
            write_h2_terminal_status(
                &shared,
                &mut responder,
                outbound_codec.as_ref(),
                RpcStatus::Error(rpc_err.code),
                Some(rpc_err.message),
                detail,
                merged_trailers,
            )
            .await;
            return;
        }
    };

    let ctx = pre_auth_ctx.with_auth(auth_val);

    // 5. Spawn pull-based inbound FrameDecoder task releasing HTTP/2 flow-control
    //    window only as items enter the bounded `mpsc` channel (backpressure!).
    let (req_tx, req_rx) =
        mpsc::channel::<Result<BoxMessage, HandlerFailure>>(DEFAULT_INBOUND_HIGH_WATER_MARK);
    let max_recv = shared.options.max_receive_message_bytes;
    let keep_unrecognized = shared.options.keep_unrecognized_values;
    let max_nesting_depth = shared.options.max_nesting_depth;
    let decode_req = Arc::clone(&registered.decode_req);
    let cancel_for_reader = Arc::clone(&cancel_state);

    let reader_task = tokio::spawn(async move {
        let mut decoder = FrameDecoder::new(max_recv, inbound_codec);
        while let Some(chunk_res) = recv_body.data().await {
            if cancel_for_reader.is_cancelled() {
                return;
            }
            let chunk = match chunk_res {
                Ok(c) => c,
                Err(e) => {
                    let code = if e.reason() == Some(h2::Reason::CANCEL) {
                        RpcErrorCode::Cancelled
                    } else {
                        RpcErrorCode::Unavailable
                    };
                    let _ = req_tx
                        .send(Err(HandlerFailure::Rpc(RpcError::new(
                            code,
                            format!("Inbound stream error: {e}"),
                        ))))
                        .await;
                    return;
                }
            };
            let chunk_len = chunk.len();
            match decoder.push(&chunk) {
                Ok(frames) => {
                    let _ = recv_body.flow_control().release_capacity(chunk_len);
                    for frame in frames {
                        if let DecodedFrame::Message(payload) = frame {
                            match (decode_req)(&payload, keep_unrecognized, max_nesting_depth) {
                                Ok(msg) => {
                                    if req_tx.send(Ok(msg)).await.is_err() {
                                        return;
                                    }
                                }
                                Err(rpc_err) => {
                                    let _ = req_tx.send(Err(HandlerFailure::Rpc(rpc_err))).await;
                                    return;
                                }
                            }
                        }
                    }
                }
                Err(rpc_err) => {
                    let _ = req_tx.send(Err(HandlerFailure::Rpc(rpc_err))).await;
                    return;
                }
            }
        }
        if let Err(rpc_err) = decoder.finish() {
            let _ = req_tx.send(Err(HandlerFailure::Rpc(rpc_err))).await;
        }
    });

    // 6. Execute interceptor + handler pipeline while monitoring peer RST_STREAM,
    //    cooperative cancellation / deadline, and explicit `flush_response_headers()`.
    let req_stream: BoxServerStream =
        Box::pin(futures_util::stream::unfold(req_rx, |mut rx| async move {
            rx.recv().await.map(|item| (item, rx))
        }));
    let mut responses = shared.invoke_pipeline(&registered, req_stream, ctx.clone());

    let terminal_result = run_h2_response_loop(
        &shared,
        &registered,
        &ctx,
        &mut responder,
        outbound_codec.as_ref(),
        &mut responses,
    )
    .await;

    reader_task.abort();
    if let Some(h) = deadline_timer_handle {
        h.abort();
    }

    match terminal_result {
        H2LoopOutcome::PeerReset => {
            // Peer already sent RST_STREAM; nothing left to write.
        }
        H2LoopOutcome::Ok => {
            let custom_hdrs = ctx.response_headers().clone();
            responder.flush_headers(&shared, outbound_codec.name(), &custom_hdrs);
            let trailers = ctx.response_trailers().clone();
            write_h2_terminal_status(
                &shared,
                &mut responder,
                outbound_codec.as_ref(),
                RpcStatus::Ok,
                None,
                String::new(),
                trailers,
            )
            .await;
        }
        H2LoopOutcome::Err(failure) => {
            let rpc_err = shared.normalize_failure(failure, registered.method.as_ref(), &ctx);
            let custom_hdrs = ctx.response_headers().clone();
            responder.flush_headers(&shared, outbound_codec.name(), &custom_hdrs);
            let merged_trailers = ctx.response_trailers().merged_with(&rpc_err.headers);
            let detail = rpc_err.detail;
            write_h2_terminal_status(
                &shared,
                &mut responder,
                outbound_codec.as_ref(),
                RpcStatus::Error(rpc_err.code),
                Some(rpc_err.message),
                detail,
                merged_trailers,
            )
            .await;
        }
    }
}

enum H2LoopOutcome {
    Ok,
    Err(HandlerFailure),
    PeerReset,
}

async fn run_h2_response_loop<AuthMeta>(
    shared: &ServerSharedState<AuthMeta>,
    registered: &RegisteredMethod<AuthMeta>,
    ctx: &ServerCallContext<AuthMeta>,
    responder: &mut H2Responder,
    outbound_codec: &dyn CompressionCodec,
    responses: &mut BoxServerStream,
) -> H2LoopOutcome {
    loop {
        if ctx.inner.flush_requested.swap(false, Ordering::SeqCst) {
            let custom_hdrs = ctx.response_headers().clone();
            responder.flush_headers(shared, outbound_codec.name(), &custom_hdrs);
        }
        if let Some(reason_err) = ctx.cancel_reason() {
            return H2LoopOutcome::Err(HandlerFailure::Rpc(reason_err));
        }

        let next_item = tokio::select! {
            biased;
            _ = poll_h2_reset_fut(responder) => {
                ctx.inner.cancel_state.cancel(RpcError::new(
                    RpcErrorCode::Cancelled,
                    "Client cancelled HTTP/2 stream",
                ));
                return H2LoopOutcome::PeerReset;
            }
            _ = ctx.inner.flush_notify.notified(), if matches!(responder, H2Responder::WaitingHeaders(_)) => {
                ctx.inner.flush_requested.store(false, Ordering::SeqCst);
                let custom_hdrs = ctx.response_headers().clone();
                responder.flush_headers(shared, outbound_codec.name(), &custom_hdrs);
                continue;
            }
            _ = ctx.cancelled() => {
                let err = ctx
                    .cancel_reason()
                    .unwrap_or_else(|| RpcError::new(RpcErrorCode::Cancelled, "Call cancelled"));
                return H2LoopOutcome::Err(HandlerFailure::Rpc(err));
            }
            item = responses.next() => item,
        };

        match next_item {
            None => return H2LoopOutcome::Ok,
            Some(Err(failure)) => return H2LoopOutcome::Err(failure),
            Some(Ok(boxed_msg)) => {
                let raw_bytes = (registered.encode_res)(boxed_msg);
                let frame = match encode_envelope_frame(
                    &raw_bytes,
                    outbound_codec,
                    shared.options.min_compression_bytes,
                    shared.options.max_send_message_bytes,
                ) {
                    Ok(f) => f,
                    Err(rpc_err) => return H2LoopOutcome::Err(HandlerFailure::Rpc(rpc_err)),
                };

                let custom_hdrs = ctx.response_headers().clone();
                responder.flush_headers(shared, outbound_codec.name(), &custom_hdrs);

                if responder.send_frame(frame, false).await.is_err() {
                    ctx.inner.cancel_state.cancel(RpcError::new(
                        RpcErrorCode::Cancelled,
                        "Client disconnected during stream write",
                    ));
                    return H2LoopOutcome::PeerReset;
                }
            }
        }
    }
}

async fn send_early_h2_framed_error<AuthMeta>(
    shared: &ServerSharedState<AuthMeta>,
    responder: &mut H2Responder,
    err: RpcError,
) {
    let identity = shared.compression_registry.identity();
    responder.flush_headers(shared, "identity", &Headers::new());
    let detail = err.detail;
    write_h2_terminal_status(
        shared,
        responder,
        identity.as_ref(),
        RpcStatus::Error(err.code),
        Some(err.message),
        detail,
        err.headers,
    )
    .await;
}

async fn write_h2_terminal_status<AuthMeta>(
    shared: &ServerSharedState<AuthMeta>,
    responder: &mut H2Responder,
    codec: &dyn CompressionCodec,
    status: RpcStatus,
    message: Option<String>,
    detail: String,
    trailers: Headers,
) {
    let env = EndStreamEnvelope {
        status,
        message,
        detail,
        trailers,
    };
    if let Ok(end_frame) = encode_end_stream_frame(
        &env,
        codec,
        shared.options.min_compression_bytes,
        shared.options.max_send_message_bytes,
    ) {
        let _ = responder.send_frame(end_frame, true).await;
    }
}

fn send_h2_plain<AuthMeta>(
    shared: &ServerSharedState<AuthMeta>,
    respond: &mut h2::server::SendResponse<Bytes>,
    status: u16,
    content_type: &str,
    body: &str,
    extra_headers: Option<&Headers>,
) {
    let mut resp = http::Response::builder().status(status).body(()).unwrap();
    let hdrs = resp.headers_mut();
    if let Ok(ct) = http::HeaderValue::from_str(content_type) {
        hdrs.insert(http::header::CONTENT_TYPE, ct);
    }
    if let Some(extra) = extra_headers {
        append_custom_headers_to_http_map(extra, hdrs);
    }
    insert_cors_headers(shared, hdrs);
    if body.is_empty() {
        let _ = respond.send_response(resp, true);
    } else if let Ok(mut send_stream) = respond.send_response(resp, false) {
        let _ = send_stream.send_data(Bytes::copy_from_slice(body.as_bytes()), true);
    }
}

enum SimpleReadError {
    TooLarge(String),
    BadBody,
}

async fn read_full_h2_body_utf8(
    recv: &mut h2::RecvStream,
    max_bytes: usize,
) -> Result<String, SimpleReadError> {
    let mut out = Vec::new();
    while let Some(chunk_res) = recv.data().await {
        let chunk = chunk_res.map_err(|_| SimpleReadError::BadBody)?;
        let len = chunk.len();
        if out.len() + len > max_bytes {
            return Err(SimpleReadError::TooLarge(format!(
                "Request body exceeds maximum size ({max_bytes} bytes)"
            )));
        }
        out.extend_from_slice(&chunk);
        let _ = recv.flow_control().release_capacity(len);
    }
    String::from_utf8(out).map_err(|_| SimpleReadError::BadBody)
}

// =============================================================================
// HTTP/1.1 Connection & Request Execution (Simple Unary + Framed Chunked)
// =============================================================================

async fn serve_h1_connection<S, AuthMeta>(
    mut io: S,
    peer_addr: SocketAddr,
    peer_certs: Vec<Vec<u8>>,
    shared: Arc<ServerSharedState<AuthMeta>>,
    goaway_rx: &mut watch::Receiver<bool>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    AuthMeta: Send + Sync + 'static,
{
    let mut read_buf = BytesMut::with_capacity(8192);
    loop {
        if *goaway_rx.borrow() || shared.shutting_down.load(Ordering::SeqCst) {
            break;
        }
        let parsed_head = tokio::select! {
            biased;
            _ = goaway_rx.changed() => break,
            res = read_h1_request_head(&mut io, &mut read_buf) => res,
        };
        let Some(head) = parsed_head else {
            break;
        };

        let keep_alive = head.keep_alive && !shared.shutting_down.load(Ordering::SeqCst);
        let q_idx = head.target.find('?');
        let pathname = q_idx.map_or(head.target.as_str(), |i| &head.target[..i]);
        let raw_query = q_idx.map_or("", |i| &head.target[i + 1..]);

        if head.method == "OPTIONS" && shared.options.enable_cors {
            if write_h1_fixed_response(
                &mut io,
                &shared,
                204,
                "text/plain; charset=utf-8",
                "",
                None,
                keep_alive,
            )
            .await
            .is_err()
            {
                break;
            }
            if !keep_alive {
                break;
            }
            continue;
        }

        if head.method == "GET"
            && shared.options.enable_health_service
            && shared.is_health_http_path(pathname)
        {
            let svc = extract_query_param(raw_query, "service").unwrap_or_default();
            let (code, body) = match shared.health_registry.get_status(&svc) {
                Some(ServingStatus::Serving) => (200, "SERVING"),
                Some(other) => (503, other.as_str()),
                None => (404, "SERVICE_UNKNOWN"),
            };
            if write_h1_fixed_response(
                &mut io,
                &shared,
                code,
                "text/plain; charset=utf-8",
                body,
                None,
                keep_alive,
            )
            .await
            .is_err()
            {
                break;
            }
            if !keep_alive {
                break;
            }
            continue;
        }

        let content_type = head
            .headers
            .get(http::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok());

        if head.method == "POST" && is_framed_content_type(content_type) {
            let pathname_owned = pathname.to_owned();
            execute_h1_framed_call(
                &mut io,
                &mut read_buf,
                head,
                pathname_owned,
                peer_addr,
                peer_certs.clone(),
                &shared,
            )
            .await;
            // Always close socket after a chunked streaming call for clean EOF boundaries.
            break;
        }

        if !shared.matches_base_path(pathname) {
            let _ = write_h1_fixed_response(
                &mut io,
                &shared,
                404,
                "text/plain; charset=utf-8",
                "Not Found",
                None,
                false,
            )
            .await;
            break;
        }

        let req_body = if head.method == "GET" {
            match percent_decode_uri_component(raw_query) {
                Ok(s) => s,
                Err(_) => {
                    let _ = write_h1_fixed_response(
                        &mut io,
                        &shared,
                        400,
                        "text/plain; charset=utf-8",
                        "bad request: invalid query encoding",
                        None,
                        false,
                    )
                    .await;
                    break;
                }
            }
        } else if head.method == "POST" {
            match read_h1_full_body(
                &mut io,
                &mut read_buf,
                &head.body_mode,
                shared.options.max_receive_message_bytes,
            )
            .await
            {
                Ok(bytes) => match String::from_utf8(bytes) {
                    Ok(s) => s,
                    Err(_) => {
                        let _ = write_h1_fixed_response(
                            &mut io,
                            &shared,
                            400,
                            "text/plain; charset=utf-8",
                            "bad request: body is not valid UTF-8",
                            None,
                            false,
                        )
                        .await;
                        break;
                    }
                },
                Err(SimpleReadError::TooLarge(_)) => {
                    let _ = write_h1_fixed_response(
                        &mut io,
                        &shared,
                        413,
                        "text/plain; charset=utf-8",
                        "Payload Too Large",
                        None,
                        false,
                    )
                    .await;
                    break;
                }
                Err(SimpleReadError::BadBody) => {
                    let _ = write_h1_fixed_response(
                        &mut io,
                        &shared,
                        400,
                        "text/plain; charset=utf-8",
                        "bad request: failed to read request body",
                        None,
                        false,
                    )
                    .await;
                    break;
                }
            }
        } else {
            let _ = write_h1_fixed_response(
                &mut io,
                &shared,
                405,
                "text/plain; charset=utf-8",
                "Method Not Allowed",
                None,
                false,
            )
            .await;
            break;
        };

        let authority = head
            .headers
            .get(http::header::HOST)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_owned();
        let resp = shared
            .execute_simple_request(
                &req_body,
                &head.headers,
                peer_addr,
                peer_certs.clone(),
                authority,
            )
            .await;
        if write_h1_fixed_response(
            &mut io,
            &shared,
            resp.status_code,
            resp.content_type,
            &resp.data,
            Some(&resp.extra_headers),
            keep_alive,
        )
        .await
        .is_err()
        {
            break;
        }
        if !keep_alive {
            break;
        }
    }
}

enum H1BodyMode {
    ContentLength(usize),
    Chunked,
}

struct H1RequestHead {
    method: String,
    target: String,
    headers: http::HeaderMap,
    body_mode: H1BodyMode,
    keep_alive: bool,
}

async fn read_h1_request_head<S: AsyncRead + Unpin>(
    io: &mut S,
    buf: &mut BytesMut,
) -> Option<H1RequestHead> {
    let mut tmp = [0u8; 4096];
    let mut header_deadline: Option<tokio::time::Instant> = if buf.is_empty() {
        None
    } else {
        Some(tokio::time::Instant::now() + H1_HEADER_READ_TIMEOUT)
    };
    let header_end = loop {
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos;
        }
        if buf.len() > 65_536 {
            return None;
        }
        let read_res = match header_deadline {
            None => tokio::time::timeout(H1_IDLE_TIMEOUT, io.read(&mut tmp))
                .await
                .ok()?,
            Some(deadline) => tokio::time::timeout_at(deadline, io.read(&mut tmp))
                .await
                .ok()?,
        };
        let n = read_res.ok()?;
        if n == 0 {
            return None;
        }
        if header_deadline.is_none() {
            header_deadline = Some(tokio::time::Instant::now() + H1_HEADER_READ_TIMEOUT);
        }
        buf.extend_from_slice(&tmp[..n]);
    };

    let head_bytes = buf.split_to(header_end + 4);
    let head_str = std::str::from_utf8(&head_bytes[..header_end]).ok()?;
    let mut lines = head_str.split("\r\n");
    let req_line = lines.next()?;
    let mut parts = req_line.split_whitespace();
    let method = parts.next()?.to_ascii_uppercase();
    let target = parts.next()?.to_owned();
    let version = parts.next().unwrap_or("HTTP/1.1");

    let mut headers = http::HeaderMap::new();
    let mut is_chunked = false;
    let mut content_length = 0usize;
    let mut conn_close = false;
    let mut conn_keep_alive = false;

    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let k_trim = k.trim();
            let v_trim = v.trim();
            if k_trim.eq_ignore_ascii_case("transfer-encoding")
                && v_trim.to_ascii_lowercase().contains("chunked")
            {
                is_chunked = true;
            } else if k_trim.eq_ignore_ascii_case("content-length") {
                content_length = v_trim.parse().ok()?;
            } else if k_trim.eq_ignore_ascii_case("connection") {
                let lower = v_trim.to_ascii_lowercase();
                if lower.contains("close") {
                    conn_close = true;
                } else if lower.contains("keep-alive") {
                    conn_keep_alive = true;
                }
            }
            if let (Ok(hn), Ok(hv)) = (
                http::header::HeaderName::from_bytes(k_trim.as_bytes()),
                http::header::HeaderValue::from_str(v_trim),
            ) {
                headers.append(hn, hv);
            }
        }
    }

    let keep_alive = if version.eq_ignore_ascii_case("HTTP/1.0") {
        conn_keep_alive && !conn_close
    } else {
        !conn_close
    };

    let body_mode = if is_chunked {
        H1BodyMode::Chunked
    } else {
        H1BodyMode::ContentLength(content_length)
    };

    Some(H1RequestHead {
        method,
        target,
        headers,
        body_mode,
        keep_alive,
    })
}

async fn read_h1_full_body<S: AsyncRead + Unpin>(
    io: &mut S,
    buf: &mut BytesMut,
    mode: &H1BodyMode,
    max_bytes: usize,
) -> Result<Vec<u8>, SimpleReadError> {
    match *mode {
        H1BodyMode::ContentLength(len) => {
            if len > max_bytes {
                return Err(SimpleReadError::TooLarge("Payload Too Large".to_owned()));
            }
            let mut tmp = [0u8; 8192];
            while buf.len() < len {
                let n = io
                    .read(&mut tmp)
                    .await
                    .map_err(|_| SimpleReadError::BadBody)?;
                if n == 0 {
                    return Err(SimpleReadError::BadBody);
                }
                buf.extend_from_slice(&tmp[..n]);
            }
            Ok(buf.split_to(len).to_vec())
        }
        H1BodyMode::Chunked => {
            let mut out = Vec::new();
            let mut tmp = [0u8; 8192];
            loop {
                let line_end = loop {
                    if let Some(pos) = buf.windows(2).position(|w| w == b"\r\n") {
                        break pos;
                    }
                    if buf.len() > 8192 {
                        return Err(SimpleReadError::BadBody);
                    }
                    let n = io
                        .read(&mut tmp)
                        .await
                        .map_err(|_| SimpleReadError::BadBody)?;
                    if n == 0 {
                        return Err(SimpleReadError::BadBody);
                    }
                    buf.extend_from_slice(&tmp[..n]);
                };
                let size_line = buf.split_to(line_end + 2);
                let size_str = std::str::from_utf8(&size_line[..line_end])
                    .map_err(|_| SimpleReadError::BadBody)?
                    .split(';')
                    .next()
                    .unwrap_or("")
                    .trim();
                let chunk_len =
                    usize::from_str_radix(size_str, 16).map_err(|_| SimpleReadError::BadBody)?;
                if chunk_len == 0 {
                    // Consume trailing CRLF (or trailer lines + empty line)
                    loop {
                        if let Some(pos) = buf.windows(2).position(|w| w == b"\r\n") {
                            let line = buf.split_to(pos + 2);
                            if line.as_ref() == b"\r\n" {
                                break;
                            }
                            continue;
                        }
                        if buf.len() > 8192 {
                            return Err(SimpleReadError::BadBody);
                        }
                        let n = io
                            .read(&mut tmp)
                            .await
                            .map_err(|_| SimpleReadError::BadBody)?;
                        if n == 0 {
                            break;
                        }
                        buf.extend_from_slice(&tmp[..n]);
                    }
                    break;
                }
                if out.len().saturating_add(chunk_len) > max_bytes {
                    return Err(SimpleReadError::TooLarge("Payload Too Large".to_owned()));
                }
                while buf.len() < chunk_len + 2 {
                    let n = io
                        .read(&mut tmp)
                        .await
                        .map_err(|_| SimpleReadError::BadBody)?;
                    if n == 0 {
                        return Err(SimpleReadError::BadBody);
                    }
                    buf.extend_from_slice(&tmp[..n]);
                }
                let data = buf.split_to(chunk_len);
                let crlf = buf.split_to(2);
                if crlf.as_ref() != b"\r\n" {
                    return Err(SimpleReadError::BadBody);
                }
                out.extend_from_slice(&data);
            }
            Ok(out)
        }
    }
}

async fn execute_h1_framed_call<S: AsyncRead + AsyncWrite + Unpin, AuthMeta>(
    io: &mut S,
    read_buf: &mut BytesMut,
    head: H1RequestHead,
    pathname: String,
    peer_addr: SocketAddr,
    peer_certs: Vec<Vec<u8>>,
    shared: &Arc<ServerSharedState<AuthMeta>>,
) where
    AuthMeta: Send + Sync + 'static,
{
    if shared.shutting_down.load(Ordering::SeqCst) {
        let _ = write_h1_early_framed_error(
            io,
            shared,
            RpcError::new(RpcErrorCode::Unavailable, "Server is shutting down"),
        )
        .await;
        return;
    }

    let _call_guard = InFlightCallGuard::new(shared);

    let registered = match shared
        .parse_framed_subpath(&pathname)
        .and_then(|(name, num)| shared.resolve_method(num, name.as_deref()))
    {
        Ok(reg) => reg,
        Err(rpc_err) => {
            let _ = write_h1_early_framed_error(io, shared, rpc_err).await;
            return;
        }
    };

    let req_encoding = head
        .headers
        .get("skir-encoding")
        .and_then(|v| v.to_str().ok());
    let Some(inbound_codec) = shared.compression_registry.get(req_encoding) else {
        let _ = write_h1_early_framed_error(
            io,
            shared,
            RpcError::new(
                RpcErrorCode::Unimplemented,
                format!(
                    "Unsupported request compression encoding '{}'",
                    req_encoding.unwrap_or("")
                ),
            ),
        )
        .await;
        return;
    };

    let accept_encoding = head
        .headers
        .get("skir-accept-encoding")
        .and_then(|v| v.to_str().ok());
    let outbound_codec = shared.negotiate_outbound_codec(accept_encoding);

    let cancel_state = Arc::new(CancellationState::new());
    let raw_timeout = head
        .headers
        .get("skir-timeout")
        .or_else(|| head.headers.get("grpc-timeout"))
        .and_then(|v| v.to_str().ok());
    let timeout_dur = raw_timeout.and_then(parse_timeout_header);
    let deadline_epoch_ms =
        timeout_dur.map(|d| now_epoch_ms().saturating_add(d.as_millis() as i64));

    let deadline_timer_handle = timeout_dur.map(|dur| {
        let cs = Arc::clone(&cancel_state);
        tokio::spawn(async move {
            tokio::time::sleep(dur).await;
            cs.cancel(RpcError::new(
                RpcErrorCode::DeadlineExceeded,
                format!("Deadline exceeded ({}ms)", dur.as_millis()),
            ));
        })
    });

    let authority = head
        .headers
        .get(http::header::HOST)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_owned();
    let request_headers = headers_from_http_map(&head.headers);
    let pre_auth_ctx = ServerCallContext::new(
        Arc::clone(&registered.method),
        request_headers.clone(),
        Arc::clone(&cancel_state),
        deadline_epoch_ms,
        peer_addr.to_string(),
        authority,
        "framed",
        peer_certs,
        (),
    );

    let auth_val = match shared.extract_auth(&request_headers, &pre_auth_ctx).await {
        Ok(val) => val,
        Err(failure) => {
            if let Some(h) = deadline_timer_handle {
                h.abort();
            }
            let rpc_err = match failure {
                HandlerFailure::Rpc(e) => e,
                HandlerFailure::Unknown(msg) => RpcError::new(
                    RpcErrorCode::Internal,
                    format!("auth_extractor failed: {msg}"),
                ),
            };
            let _ = write_h1_early_framed_error(io, shared, rpc_err).await;
            return;
        }
    };

    // Read full HTTP/1.1 framed request body (WebStreamingRpcClient sends all
    // request frames in a single POST body, then streams chunked response frames).
    // Note: allow multiple frames up to a generous total bound while FrameDecoder
    // enforces `max_receive_message_bytes` per individual message frame!
    let body_cap = shared
        .options
        .max_receive_message_bytes
        .saturating_mul(16)
        .max(64 * 1024 * 1024);
    let raw_body_res = read_h1_full_body(io, read_buf, &head.body_mode, body_cap).await;

    let mut decoder = FrameDecoder::new(shared.options.max_receive_message_bytes, inbound_codec);
    let mut initial_items: Vec<Result<BoxMessage, HandlerFailure>> = Vec::new();
    match raw_body_res {
        Ok(raw_bytes) => match decoder.push(&raw_bytes).and_then(|frames| {
            decoder.finish()?;
            Ok(frames)
        }) {
            Ok(frames) => {
                for frame in frames {
                    if let DecodedFrame::Message(payload) = frame {
                        match (registered.decode_req)(
                            &payload,
                            shared.options.keep_unrecognized_values,
                            shared.options.max_nesting_depth,
                        ) {
                            Ok(msg) => initial_items.push(Ok(msg)),
                            Err(e) => {
                                initial_items.push(Err(HandlerFailure::Rpc(e)));
                                break;
                            }
                        }
                    }
                }
            }
            Err(e) => initial_items.push(Err(HandlerFailure::Rpc(e))),
        },
        Err(SimpleReadError::TooLarge(msg)) => {
            initial_items.push(Err(HandlerFailure::Rpc(RpcError::new(
                RpcErrorCode::ResourceExhausted,
                msg,
            ))));
        }
        Err(SimpleReadError::BadBody) => {
            initial_items.push(Err(HandlerFailure::Rpc(RpcError::new(
                RpcErrorCode::DataLoss,
                "Malformed HTTP/1.1 request body",
            ))));
        }
    }

    let ctx = pre_auth_ctx.with_auth(auth_val);
    let req_stream: BoxServerStream = Box::pin(futures_util::stream::iter(initial_items));
    let mut responses = shared.invoke_pipeline(&registered, req_stream, ctx.clone());

    let mut headers_sent = false;
    let mut disconnect_probe = [0u8; 1];

    let outcome: Result<(), HandlerFailure> = async {
        loop {
            if !headers_sent && ctx.inner.flush_requested.swap(false, Ordering::SeqCst) {
                let custom_hdrs = ctx.response_headers().clone();
                if write_h1_chunked_headers(io, shared, outbound_codec.name(), &custom_hdrs)
                    .await
                    .is_err()
                {
                    ctx.inner.cancel_state.cancel(RpcError::new(
                        RpcErrorCode::Cancelled,
                        "Client closed HTTP/1.1 connection",
                    ));
                    return Ok(());
                }
                headers_sent = true;
            }

            let next_item = tokio::select! {
                biased;
                read_res = io.read(&mut disconnect_probe) => {
                    if matches!(read_res, Ok(0) | Err(_)) {
                        ctx.inner.cancel_state.cancel(RpcError::new(
                            RpcErrorCode::Cancelled,
                            "Client closed HTTP/1.1 connection",
                        ));
                        return Ok(());
                    }
                    continue;
                }
                _ = ctx.inner.flush_notify.notified(), if !headers_sent => {
                    ctx.inner.flush_requested.store(false, Ordering::SeqCst);
                    let custom_hdrs = ctx.response_headers().clone();
                    if write_h1_chunked_headers(io, shared, outbound_codec.name(), &custom_hdrs)
                        .await
                        .is_err()
                    {
                        ctx.inner.cancel_state.cancel(RpcError::new(
                            RpcErrorCode::Cancelled,
                            "Client closed HTTP/1.1 connection",
                        ));
                        return Ok(());
                    }
                    headers_sent = true;
                    continue;
                }
                _ = ctx.cancelled() => {
                    let err = ctx
                        .cancel_reason()
                        .unwrap_or_else(|| RpcError::new(RpcErrorCode::Cancelled, "Call cancelled"));
                    return Err(HandlerFailure::Rpc(err));
                }
                item = responses.next() => item,
            };

            match next_item {
                None => return Ok(()),
                Some(Err(f)) => return Err(f),
                Some(Ok(boxed_msg)) => {
                    let raw_bytes = (registered.encode_res)(boxed_msg);
                    let frame = encode_envelope_frame(
                        &raw_bytes,
                        outbound_codec.as_ref(),
                        shared.options.min_compression_bytes,
                        shared.options.max_send_message_bytes,
                    )
                    .map_err(HandlerFailure::Rpc)?;
                    if !headers_sent {
                        let custom_hdrs = ctx.response_headers().clone();
                        if write_h1_chunked_headers(io, shared, outbound_codec.name(), &custom_hdrs)
                            .await
                            .is_err()
                        {
                            ctx.inner.cancel_state.cancel(RpcError::new(
                                RpcErrorCode::Cancelled,
                                "Client closed HTTP/1.1 connection",
                            ));
                            return Ok(());
                        }
                        headers_sent = true;
                    }
                    if write_h1_chunk(io, &frame).await.is_err() {
                        ctx.inner.cancel_state.cancel(RpcError::new(
                            RpcErrorCode::Cancelled,
                            "Client closed HTTP/1.1 connection",
                        ));
                        return Ok(());
                    }
                }
            }
        }
    }
    .await;

    if let Some(h) = deadline_timer_handle {
        h.abort();
    }

    if !headers_sent {
        let custom_hdrs = ctx.response_headers().clone();
        if write_h1_chunked_headers(io, shared, outbound_codec.name(), &custom_hdrs)
            .await
            .is_err()
        {
            return;
        }
    }

    let env = match outcome {
        Ok(()) => EndStreamEnvelope {
            status: RpcStatus::Ok,
            message: None,
            detail: String::new(),
            trailers: ctx.response_trailers().clone(),
        },
        Err(failure) => {
            let rpc_err = shared.normalize_failure(failure, registered.method.as_ref(), &ctx);
            let merged_trailers = ctx.response_trailers().merged_with(&rpc_err.headers);
            let detail = rpc_err.detail;
            EndStreamEnvelope {
                status: RpcStatus::Error(rpc_err.code),
                message: Some(rpc_err.message),
                detail,
                trailers: merged_trailers,
            }
        }
    };

    if let Ok(end_frame) = encode_end_stream_frame(
        &env,
        outbound_codec.as_ref(),
        shared.options.min_compression_bytes,
        shared.options.max_send_message_bytes,
    ) {
        let _ = write_h1_chunk(io, &end_frame).await;
    }
    let _ = io.write_all(b"0\r\n\r\n").await;
    let _ = io.flush().await;
}

async fn write_h1_early_framed_error<S: AsyncWrite + Unpin, AuthMeta>(
    io: &mut S,
    shared: &ServerSharedState<AuthMeta>,
    err: RpcError,
) -> io::Result<()> {
    write_h1_chunked_headers(io, shared, "identity", &Headers::new()).await?;
    let identity = shared.compression_registry.identity();
    let detail = err.detail;
    let env = EndStreamEnvelope {
        status: RpcStatus::Error(err.code),
        message: Some(err.message),
        detail,
        trailers: err.headers,
    };
    if let Ok(end_frame) = encode_end_stream_frame(
        &env,
        identity.as_ref(),
        shared.options.min_compression_bytes,
        shared.options.max_send_message_bytes,
    ) {
        write_h1_chunk(io, &end_frame).await?;
    }
    io.write_all(b"0\r\n\r\n").await?;
    io.flush().await
}

async fn write_h1_chunked_headers<S: AsyncWrite + Unpin, AuthMeta>(
    io: &mut S,
    shared: &ServerSharedState<AuthMeta>,
    outbound_codec_name: &str,
    custom_headers: &Headers,
) -> io::Result<()> {
    let mut head = String::with_capacity(512);
    head.push_str("HTTP/1.1 200 OK\r\n");
    head.push_str("Content-Type: application/skir\r\n");
    head.push_str("Transfer-Encoding: chunked\r\n");
    head.push_str("Cache-Control: no-store\r\n");
    head.push_str("X-Content-Type-Options: nosniff\r\n");
    head.push_str("Connection: close\r\n");
    head.push_str("skir-accept-encoding: ");
    head.push_str(shared.compression_registry.accept_encoding_header_value());
    head.push_str("\r\n");
    if outbound_codec_name != "identity" {
        head.push_str("skir-encoding: ");
        head.push_str(outbound_codec_name);
        head.push_str("\r\n");
    }
    append_h1_cors_headers(shared, &mut head);
    append_h1_custom_headers(custom_headers, &mut head);
    head.push_str("\r\n");
    io.write_all(head.as_bytes()).await?;
    io.flush().await
}

async fn write_h1_chunk<S: AsyncWrite + Unpin>(io: &mut S, data: &[u8]) -> io::Result<()> {
    if data.is_empty() {
        return Ok(());
    }
    let header = format!("{:X}\r\n", data.len());
    io.write_all(header.as_bytes()).await?;
    io.write_all(data).await?;
    io.write_all(b"\r\n").await?;
    io.flush().await
}

async fn write_h1_fixed_response<S: AsyncWrite + Unpin, AuthMeta>(
    io: &mut S,
    shared: &ServerSharedState<AuthMeta>,
    status: u16,
    content_type: &str,
    body: &str,
    extra_headers: Option<&Headers>,
    keep_alive: bool,
) -> io::Result<()> {
    let reason = http_reason_phrase(status);
    let body_bytes = body.as_bytes();
    let mut out = String::with_capacity(256 + body_bytes.len());
    out.push_str(&format!("HTTP/1.1 {status} {reason}\r\n"));
    out.push_str(&format!("Content-Type: {content_type}\r\n"));
    out.push_str(&format!("Content-Length: {}\r\n", body_bytes.len()));
    out.push_str(if keep_alive {
        "Connection: keep-alive\r\n"
    } else {
        "Connection: close\r\n"
    });
    append_h1_cors_headers(shared, &mut out);
    if let Some(extra) = extra_headers {
        append_h1_custom_headers(extra, &mut out);
    }
    out.push_str("\r\n");
    io.write_all(out.as_bytes()).await?;
    if !body_bytes.is_empty() {
        io.write_all(body_bytes).await?;
    }
    io.flush().await
}

// =============================================================================
// Shared Routing, Simple HTTP/1.1 Execution, Reflection & Helpers
// =============================================================================

struct SimpleResponsePayload {
    status_code: u16,
    content_type: &'static str,
    data: String,
    extra_headers: Headers,
}

impl SimpleResponsePayload {
    fn bad_request(msg: impl Into<String>) -> Self {
        Self {
            status_code: 400,
            content_type: "text/plain; charset=utf-8",
            data: msg.into(),
            extra_headers: Headers::new(),
        }
    }
}

struct InFlightCallGuard<'a, AuthMeta> {
    shared: &'a ServerSharedState<AuthMeta>,
}

impl<'a, AuthMeta> InFlightCallGuard<'a, AuthMeta> {
    fn new(shared: &'a ServerSharedState<AuthMeta>) -> Self {
        shared.in_flight_calls.fetch_add(1, Ordering::SeqCst);
        Self { shared }
    }
}

impl<AuthMeta> Drop for InFlightCallGuard<'_, AuthMeta> {
    fn drop(&mut self) {
        if self.shared.in_flight_calls.fetch_sub(1, Ordering::SeqCst) == 1 {
            self.shared.drain_notify.notify_waiters();
        }
    }
}

impl<AuthMeta: Send + Sync + 'static> ServerSharedState<AuthMeta> {
    fn is_health_http_path(&self, pathname: &str) -> bool {
        if pathname == "/healthz" {
            return true;
        }
        self.base_path != "/" && pathname == format!("{}/healthz", self.base_path)
    }

    fn matches_base_path(&self, pathname: &str) -> bool {
        if self.base_path == "/" {
            pathname == "/"
        } else {
            pathname == self.base_path || pathname == format!("{}/", self.base_path)
        }
    }

    fn parse_framed_subpath(
        &self,
        pathname: &str,
    ) -> Result<(Option<String>, Option<i64>), RpcError> {
        let suffix = if self.base_path == "/" {
            if !pathname.starts_with('/') || pathname.len() <= 1 {
                return Err(RpcError::new(
                    RpcErrorCode::Unimplemented,
                    format!("Invalid SkirRPC endpoint path '{pathname}'"),
                ));
            }
            &pathname[1..]
        } else {
            let prefix = format!("{}/", self.base_path);
            if !pathname.starts_with(&prefix) || pathname.len() <= prefix.len() {
                return Err(RpcError::new(
                    RpcErrorCode::Unimplemented,
                    format!("Invalid SkirRPC endpoint path '{pathname}'"),
                ));
            }
            &pathname[prefix.len()..]
        };

        if suffix.contains('/') {
            return Err(RpcError::new(
                RpcErrorCode::Unimplemented,
                format!("Invalid SkirRPC endpoint path '{pathname}'"),
            ));
        }

        let decoded = percent_decode_uri_component(suffix).map_err(|_| {
            RpcError::new(
                RpcErrorCode::InvalidArgument,
                format!("Invalid percent-encoding in path '{pathname}'"),
            )
        })?;

        if let Some(colon_idx) = decoded.rfind(':') {
            let name_part = &decoded[..colon_idx];
            let num_part = &decoded[colon_idx + 1..];
            let num: i64 = parse_strict_i64(num_part).ok_or_else(|| {
                RpcError::new(
                    RpcErrorCode::InvalidArgument,
                    format!("Invalid method number in path '{pathname}'"),
                )
            })?;
            let opt_name = if name_part.is_empty() {
                None
            } else {
                Some(name_part.to_owned())
            };
            return Ok((opt_name, Some(num)));
        }

        if let Some(num) = parse_strict_i64(&decoded) {
            return Ok((None, Some(num)));
        }
        Ok((Some(decoded), None))
    }

    fn resolve_method(
        &self,
        method_number: Option<i64>,
        method_name: Option<&str>,
    ) -> Result<Arc<RegisteredMethod<AuthMeta>>, RpcError> {
        if let Some(num) = method_number {
            return self.methods_by_number.get(&num).cloned().ok_or_else(|| {
                RpcError::new(
                    RpcErrorCode::Unimplemented,
                    format!(
                        "Method not found: {} (number: {num})",
                        method_name.unwrap_or("?")
                    ),
                )
            });
        }
        let Some(name) = method_name.filter(|s| !s.is_empty()) else {
            return Err(RpcError::new(
                RpcErrorCode::InvalidArgument,
                "Missing method identifier",
            ));
        };
        let matches: Vec<&Arc<RegisteredMethod<AuthMeta>>> = self
            .methods_by_number
            .values()
            .filter(|m| m.method.name() == name)
            .collect();
        match matches.as_slice() {
            [] => Err(RpcError::new(
                RpcErrorCode::Unimplemented,
                format!("Method not found: {name}"),
            )),
            [single] => Ok(Arc::clone(single)),
            _ => Err(RpcError::new(
                RpcErrorCode::InvalidArgument,
                format!("Method name '{name}' is ambiguous; specify method number"),
            )),
        }
    }

    fn negotiate_outbound_codec(&self, accept_encoding: Option<&str>) -> Arc<dyn CompressionCodec> {
        if let Some(pref_name) = &self.options.response_compression {
            if pref_name.eq_ignore_ascii_case("identity") {
                return self.compression_registry.identity();
            }
            if let Some(pref_codec) = self.compression_registry.get(Some(pref_name)) {
                if let Some(accept) = accept_encoding {
                    let accepted = accept.split(',').any(|e| {
                        e.split(';')
                            .next()
                            .unwrap_or("")
                            .trim()
                            .eq_ignore_ascii_case(pref_codec.name())
                    });
                    if accepted {
                        return pref_codec;
                    }
                }
            }
            return self.compression_registry.identity();
        }
        if let Some(accept) = accept_encoding {
            return self
                .compression_registry
                .negotiate(accept)
                .unwrap_or_else(|| self.compression_registry.identity());
        }
        self.compression_registry.identity()
    }

    async fn extract_auth(
        &self,
        headers: &Headers,
        ctx: &ServerCallContext<()>,
    ) -> Result<AuthMeta, HandlerFailure> {
        if let Some(extractor) = &self.options.auth_extractor {
            let fut = AssertUnwindSafe(extractor(headers.clone(), ctx.clone()));
            match fut.catch_unwind().await {
                Ok(Ok(val)) => Ok(val),
                Ok(Err(rpc_err)) => Err(HandlerFailure::Rpc(rpc_err)),
                Err(p) => Err(HandlerFailure::Unknown(panic_to_string(p))),
            }
        } else if let Some(factory) = &self.default_auth_factory {
            Ok(factory())
        } else {
            Err(HandlerFailure::Rpc(RpcError::new(
                RpcErrorCode::Internal,
                "Missing auth_extractor configuration",
            )))
        }
    }

    fn invoke_pipeline(
        &self,
        registered: &Arc<RegisteredMethod<AuthMeta>>,
        requests: BoxServerStream,
        ctx: ServerCallContext<AuthMeta>,
    ) -> BoxServerStream {
        let reg = Arc::clone(registered);
        let mut next: ServerInterceptorNext<AuthMeta> =
            Arc::new(move |reqs, c| (reg.invoke)(reqs, c));

        for interceptor in self.interceptors.iter().rev() {
            let ic = Arc::clone(interceptor);
            let downstream = Arc::clone(&next);
            next = Arc::new(move |reqs, c| {
                let ds = Arc::clone(&downstream);
                match std::panic::catch_unwind(AssertUnwindSafe(|| ic.intercept(reqs, c, ds))) {
                    Ok(st) => st,
                    Err(p) => Box::pin(futures_util::stream::once(async move {
                        Err(HandlerFailure::Unknown(panic_to_string(p)))
                    })),
                }
            });
        }

        next(requests, ctx)
    }

    fn normalize_failure(
        &self,
        failure: HandlerFailure,
        method: &dyn AnyMethod,
        ctx: &ServerCallContext<AuthMeta>,
    ) -> RpcError {
        match failure {
            HandlerFailure::Rpc(err) => err,
            HandlerFailure::Unknown(msg) => {
                if let Some(cancel_err) = ctx.cancel_reason() {
                    return cancel_err;
                }
                let info = ServerErrorInfo {
                    error_message: &msg,
                    method,
                    context: ctx,
                };
                (self.options.error_logger)(&info);
                let allow = (self.options.can_send_unknown_error_message)(&info);
                let client_msg = if allow {
                    format!("server error: {msg}")
                } else {
                    "internal server error".to_owned()
                };
                RpcError::new(RpcErrorCode::Internal, client_msg)
            }
        }
    }

    fn reflected_methods_json(&self) -> String {
        let mut entries: Vec<&Arc<RegisteredMethod<AuthMeta>>> = self
            .methods_by_number
            .values()
            .filter(|e| !e.is_builtin)
            .collect();
        entries.sort_by_key(|e| e.method.number());

        let methods: Vec<serde_json::Value> = entries
            .into_iter()
            .map(|e| {
                let m = e.method.as_ref();
                let mut obj = serde_json::Map::new();
                obj.insert(
                    "method".to_owned(),
                    serde_json::Value::String(m.name().to_owned()),
                );
                obj.insert(
                    "number".to_owned(),
                    serde_json::Value::Number(m.number().into()),
                );
                obj.insert(
                    "requestStream".to_owned(),
                    serde_json::Value::Bool(m.request_stream()),
                );
                obj.insert(
                    "responseStream".to_owned(),
                    serde_json::Value::Bool(m.response_stream()),
                );
                obj.insert(
                    "request".to_owned(),
                    serde_json::from_str(&m.request_type_descriptor_json())
                        .unwrap_or(serde_json::Value::Null),
                );
                obj.insert(
                    "response".to_owned(),
                    serde_json::from_str(&m.response_type_descriptor_json())
                        .unwrap_or(serde_json::Value::Null),
                );
                if !m.doc().is_empty() {
                    obj.insert(
                        "doc".to_owned(),
                        serde_json::Value::String(m.doc().to_owned()),
                    );
                }
                serde_json::Value::Object(obj)
            })
            .collect();

        let mut root = serde_json::Map::new();
        root.insert("methods".to_owned(), serde_json::Value::Array(methods));
        serde_json::to_string_pretty(&serde_json::Value::Object(root))
            .unwrap_or_else(|_| "{}".to_owned())
    }

    async fn execute_simple_request(
        &self,
        req_body: &str,
        incoming_headers: &http::HeaderMap,
        peer_addr: SocketAddr,
        peer_certs: Vec<Vec<u8>>,
        authority: String,
    ) -> SimpleResponsePayload {
        if req_body == "list" {
            if !self.options.expose_schema {
                return SimpleResponsePayload {
                    status_code: 404,
                    content_type: "text/plain; charset=utf-8",
                    data: "not found".to_owned(),
                    extra_headers: Headers::new(),
                };
            }
            return SimpleResponsePayload {
                status_code: 200,
                content_type: "application/json",
                data: self.reflected_methods_json(),
                extra_headers: Headers::new(),
            };
        }
        if req_body.is_empty() || req_body == "studio" {
            if !self.options.expose_schema {
                return SimpleResponsePayload {
                    status_code: 404,
                    content_type: "text/plain; charset=utf-8",
                    data: "not found".to_owned(),
                    extra_headers: Headers::new(),
                };
            }
            return SimpleResponsePayload {
                status_code: 200,
                content_type: "text/html; charset=utf-8",
                data: studio_html(&self.options.studio_app_js_url),
                extra_headers: Headers::new(),
            };
        }

        let first = req_body.chars().next().unwrap_or(' ');
        let (method_name, method_number, flavor, request_json) = if first == '{'
            || first.is_ascii_whitespace()
        {
            if self.options.max_nesting_depth >= 0 {
                if let Err(err) =
                    check_json_depth(req_body, self.options.max_nesting_depth.saturating_add(1))
                {
                    return SimpleResponsePayload::bad_request(format!("bad request: {err}"));
                }
            }
            let Ok(v) = serde_json::from_str::<serde_json::Value>(req_body) else {
                return SimpleResponsePayload::bad_request("bad request: invalid JSON");
            };
            let Some(obj) = v.as_object() else {
                return SimpleResponsePayload::bad_request("bad request: expected JSON object");
            };
            let Some(method_val) = obj.get("method") else {
                return SimpleResponsePayload::bad_request(
                    "bad request: missing 'method' field in JSON",
                );
            };
            let (m_name, m_num) = match method_val {
                serde_json::Value::String(s) => (Some(s.clone()), None),
                serde_json::Value::Number(n) => match n.as_i64() {
                    Some(num) => (None, Some(num)),
                    None => {
                        return SimpleResponsePayload::bad_request(
                            "bad request: 'method' number is invalid",
                        );
                    }
                },
                _ => {
                    return SimpleResponsePayload::bad_request(
                        "bad request: 'method' field must be a string or a number",
                    );
                }
            };
            let Some(req_val) = obj.get("request") else {
                return SimpleResponsePayload::bad_request(
                    "bad request: missing 'request' field in JSON",
                );
            };
            (m_name, m_num, JsonFlavor::Readable, req_val.to_string())
        } else {
            let parts: Vec<&str> = req_body.splitn(4, ':').collect();
            if parts.len() != 4 {
                return SimpleResponsePayload::bad_request("bad request: invalid request format");
            }
            let m_name = if parts[0].is_empty() {
                None
            } else {
                Some(parts[0].to_owned())
            };
            let m_num = if parts[1].is_empty() {
                None
            } else {
                match parse_strict_i64(parts[1]) {
                    Some(n) => Some(n),
                    None => {
                        return SimpleResponsePayload::bad_request(
                            "bad request: can't parse method number",
                        );
                    }
                }
            };
            let flv = if parts[2] == "readable" {
                JsonFlavor::Readable
            } else {
                JsonFlavor::Dense
            };
            let req_str = if parts[3].is_empty() {
                "{}".to_owned()
            } else {
                parts[3].to_owned()
            };
            (m_name, m_num, flv, req_str)
        };

        let registered = match self.resolve_method(method_number, method_name.as_deref()) {
            Ok(reg) => reg,
            Err(err) => {
                return SimpleResponsePayload::bad_request(format!("bad request: {}", err.message));
            }
        };

        if registered.method.request_stream() || registered.method.response_stream() {
            return SimpleResponsePayload::bad_request(format!(
                "bad request: streaming method '{}' requires the SkirRPC framed protocol",
                registered.method.name()
            ));
        }

        let (Some(decode_json), Some(encode_json)) = (
            &registered.decode_simple_json,
            &registered.encode_simple_json,
        ) else {
            return SimpleResponsePayload::bad_request("bad request: method is not unary");
        };

        let decoded_req = match decode_json(
            &request_json,
            self.options.keep_unrecognized_values,
            self.options.max_nesting_depth,
        ) {
            Ok(r) => r,
            Err(e) => {
                return SimpleResponsePayload::bad_request(format!(
                    "bad request: can't parse JSON: {e}"
                ));
            }
        };

        let _call_guard = InFlightCallGuard::new(self);
        let cancel_state = Arc::new(CancellationState::new());
        let request_headers = headers_from_http_map(incoming_headers);
        let pre_auth_ctx = ServerCallContext::new(
            Arc::clone(&registered.method),
            request_headers.clone(),
            Arc::clone(&cancel_state),
            None,
            peer_addr.to_string(),
            authority,
            "simple",
            peer_certs,
            (),
        );

        let auth_val = match self.extract_auth(&request_headers, &pre_auth_ctx).await {
            Ok(val) => val,
            Err(failure) => {
                let rpc_err = match failure {
                    HandlerFailure::Rpc(e) => e,
                    HandlerFailure::Unknown(msg) => RpcError::new(
                        RpcErrorCode::Internal,
                        format!("auth_extractor failed: {msg}"),
                    ),
                };
                let mut extra_headers = pre_auth_ctx
                    .response_headers()
                    .merged_with(&rpc_err.headers);
                if !rpc_err.detail.is_empty() {
                    extra_headers.set("skir-detail", encode_status_message(&rpc_err.detail));
                }
                return SimpleResponsePayload {
                    status_code: rpc_err.code.http_status(),
                    content_type: "text/plain; charset=utf-8",
                    data: rpc_err.message,
                    extra_headers,
                };
            }
        };

        let ctx = pre_auth_ctx.with_auth(auth_val);
        let single_req: BoxServerStream =
            Box::pin(futures_util::stream::once(async move { Ok(decoded_req) }));
        let mut pipeline_out = self.invoke_pipeline(&registered, single_req, ctx.clone());

        let mut response_val: Option<BoxMessage> = None;
        while let Some(item) = pipeline_out.next().await {
            match item {
                Ok(v) => response_val = Some(v),
                Err(failure) => {
                    let rpc_err = self.normalize_failure(failure, registered.method.as_ref(), &ctx);
                    let mut extra_headers = ctx.response_headers().merged_with(&rpc_err.headers);
                    if !rpc_err.detail.is_empty() {
                        extra_headers.set("skir-detail", encode_status_message(&rpc_err.detail));
                    }
                    return SimpleResponsePayload {
                        status_code: rpc_err.status_code,
                        content_type: "text/plain; charset=utf-8",
                        data: rpc_err.message,
                        extra_headers,
                    };
                }
            }
        }

        let Some(boxed_res) = response_val else {
            return SimpleResponsePayload {
                status_code: 500,
                content_type: "text/plain; charset=utf-8",
                data: "Unary handler produced no response".to_owned(),
                extra_headers: Headers::new(),
            };
        };

        let json_code = encode_json(boxed_res, flavor);
        let extra_headers = ctx.response_headers().clone();
        SimpleResponsePayload {
            status_code: 200,
            content_type: "application/json",
            data: json_code,
            extra_headers,
        }
    }
}

async fn take_single_request(
    reqs: &mut BoxServerStream,
    method_name: &str,
) -> Result<BoxMessage, HandlerFailure> {
    let Some(first) = reqs.next().await else {
        return Err(HandlerFailure::Rpc(RpcError::new(
            RpcErrorCode::InvalidArgument,
            format!("Missing request message for method '{method_name}'"),
        )));
    };
    let val = first?;
    if let Some(second) = reqs.next().await {
        second?;
        return Err(HandlerFailure::Rpc(RpcError::new(
            RpcErrorCode::InvalidArgument,
            format!("Method '{method_name}' expects a single request message, received multiple"),
        )));
    }
    Ok(val)
}

fn downcast_request_stream<Req: Send + 'static>(reqs: BoxServerStream) -> RequestStream<Req> {
    RequestStream::new(reqs.map(|item| match item {
        Ok(boxed) => Ok(*boxed.downcast::<Req>().expect("request type mismatch")),
        Err(HandlerFailure::Rpc(e)) => Err(e),
        Err(HandlerFailure::Unknown(msg)) => Err(RpcError::new(RpcErrorCode::Internal, msg)),
    }))
}

fn wrap_catching_stream<Res, St>(stream: St) -> BoxServerStream
where
    Res: Send + 'static,
    St: Stream<Item = Result<Res, RpcError>> + Send + 'static,
{
    Box::pin(CatchingStream {
        inner: Box::pin(stream),
        done: false,
    })
}

struct CatchingStream<Res> {
    inner: Pin<Box<dyn Stream<Item = Result<Res, RpcError>> + Send>>,
    done: bool,
}

impl<Res: Send + 'static> Stream for CatchingStream<Res> {
    type Item = Result<BoxMessage, HandlerFailure>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        if self.done {
            return Poll::Ready(None);
        }
        let res = std::panic::catch_unwind(AssertUnwindSafe(|| self.inner.as_mut().poll_next(cx)));
        match res {
            Ok(Poll::Ready(Some(Ok(val)))) => Poll::Ready(Some(Ok(Box::new(val) as BoxMessage))),
            Ok(Poll::Ready(Some(Err(rpc_err)))) => {
                self.done = true;
                Poll::Ready(Some(Err(HandlerFailure::Rpc(rpc_err))))
            }
            Ok(Poll::Ready(None)) => {
                self.done = true;
                Poll::Ready(None)
            }
            Ok(Poll::Pending) => Poll::Pending,
            Err(p) => {
                self.done = true;
                Poll::Ready(Some(Err(HandlerFailure::Unknown(panic_to_string(p)))))
            }
        }
    }
}

fn flatten_result_stream<Fut>(fut: Fut) -> BoxServerStream
where
    Fut: Future<Output = Result<BoxServerStream, HandlerFailure>> + Send + 'static,
{
    Box::pin(futures_util::stream::once(fut).flat_map(|res| match res {
        Ok(st) => st,
        Err(e) => Box::pin(futures_util::stream::once(async move { Err(e) })),
    }))
}

fn panic_to_string(payload: Box<dyn Any + Send>) -> String {
    if let Some(caught) = payload.downcast_ref::<CaughtHandlerPanic>() {
        return caught.0.clone();
    }
    if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_owned()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "handler panicked".to_owned()
    }
}

fn normalize_base_path(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "/" {
        return "/".to_owned();
    }
    let mut p = if trimmed.starts_with('/') {
        trimmed.to_owned()
    } else {
        format!("/{trimmed}")
    };
    while p.len() > 1 && p.ends_with('/') {
        p.pop();
    }
    p
}

fn parse_strict_i64(s: &str) -> Option<i64> {
    if s.is_empty() {
        return None;
    }
    let digits = s.strip_prefix('-').unwrap_or(s);
    if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<i64>().ok()
}

fn extract_query_param(raw_query: &str, target_key: &str) -> Option<String> {
    for pair in raw_query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        if k == target_key {
            let plus_fixed = v.replace('+', " ");
            return Some(percent_decode_uri_component(&plus_fixed).unwrap_or(plus_fixed));
        }
    }
    None
}

fn insert_cors_headers<AuthMeta>(shared: &ServerSharedState<AuthMeta>, hdrs: &mut http::HeaderMap) {
    if !shared.options.enable_cors {
        return;
    }
    hdrs.insert(
        "access-control-allow-origin",
        http::HeaderValue::from_static("*"),
    );
    hdrs.insert(
        "access-control-allow-methods",
        http::HeaderValue::from_static("GET, POST, OPTIONS"),
    );
    hdrs.insert(
        "access-control-allow-headers",
        http::HeaderValue::from_static("*"),
    );
    hdrs.insert(
        "access-control-expose-headers",
        http::HeaderValue::from_static("*"),
    );
}

fn append_h1_cors_headers<AuthMeta>(shared: &ServerSharedState<AuthMeta>, dst: &mut String) {
    if !shared.options.enable_cors {
        return;
    }
    dst.push_str("access-control-allow-origin: *\r\n");
    dst.push_str("access-control-allow-methods: GET, POST, OPTIONS\r\n");
    dst.push_str("access-control-allow-headers: *\r\n");
    dst.push_str("access-control-expose-headers: *\r\n");
}

fn append_h1_custom_headers(src: &Headers, dst: &mut String) {
    for (k, v) in src.iter() {
        if k.starts_with(':')
            || crate::status::is_reserved_transport_header(k)
            || k.contains(['\r', '\n'])
            || v.contains(['\r', '\n'])
        {
            continue;
        }
        dst.push_str(k);
        dst.push_str(": ");
        dst.push_str(v);
        dst.push_str("\r\n");
    }
}

fn studio_html(js_url: &str) -> String {
    let safe = js_url
        .replace('&', "&amp;")
        .replace('"', "&#34;")
        .replace('<', "&lt;")
        .replace('>', "&gt;");
    format!(
        r#"<!DOCTYPE html>
<html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>">
    <script src="{safe}"></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>
"#
    )
}

fn http_reason_phrase(status: u16) -> &'static str {
    match status {
        200 => "OK",
        204 => "No Content",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        412 => "Precondition Failed",
        413 => "Payload Too Large",
        416 => "Range Not Satisfiable",
        422 => "Unprocessable Content",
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

fn check_json_depth(json_code: &str, max_nesting_depth: i32) -> Result<(), String> {
    let limit = max_nesting_depth as usize;
    let mut depth: usize = 0;
    let mut in_string = false;
    let mut escaped = false;
    for byte in json_code.bytes() {
        if in_string {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
        } else {
            match byte {
                b'"' => in_string = true,
                b'[' | b'{' => {
                    depth += 1;
                    if depth > limit {
                        return Err(format!(
                            "maximum JSON nesting depth {max_nesting_depth} exceeded"
                        ));
                    }
                }
                b']' | b'}' => {
                    if depth == 0 {
                        return Err("unmatched JSON closing delimiter".to_owned());
                    }
                    depth -= 1;
                }
                _ => {}
            }
        }
    }
    if in_string || depth != 0 {
        return Err("unterminated JSON string or container".to_owned());
    }
    Ok(())
}
