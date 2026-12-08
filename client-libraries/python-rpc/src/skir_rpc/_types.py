import asyncio
from collections.abc import AsyncIterable, AsyncIterator, Awaitable, Callable, Sequence
from dataclasses import dataclass, field
from typing import Any, Generic, Literal, Protocol, TypeAlias, TypeVar, Union

from skir import AnyMethod, Headers, HeadersInit, RpcError, RpcErrorCode
from skir._impl.headers import to_headers

from skir_rpc._timeout import DeadlineInput

Req = TypeVar("Req")
Res = TypeVar("Res")
AuthMeta = TypeVar("AuthMeta")


@dataclass(frozen=True)
class RetryPolicy:
    """Policy controlling automatic client retries on transient unary RPC failures."""

    max_attempts: int = 3
    """Maximum total attempts (including the initial attempt). Defaults to ``3``."""

    initial_backoff_secs: float = 0.1
    """Initial backoff delay in seconds before attempt #2. Defaults to ``0.1``."""

    max_backoff_secs: float = 5.0
    """Maximum backoff cap in seconds. Defaults to ``5.0``."""

    backoff_multiplier: float = 2.0
    """Exponential backoff multiplier. Defaults to ``2.0``."""

    jitter_ratio: float = 0.2
    """Symmetric random jitter ratio applied to backoff delays (``0.2`` adds +/-20% jitter). Defaults to ``0.2``."""

    retryable_status_codes: Sequence[RpcErrorCode] = ("unavailable",)
    """Status codes eligible for automatic retry. Defaults to ``("unavailable",)``."""


@dataclass
class ServerCallContext(Generic[AuthMeta]):
    """Server-side per-call context passed to every method handler and server interceptor."""

    method: AnyMethod[Any, Any]
    """The RPC method descriptor being invoked."""

    request_headers: Headers
    """Incoming HTTP request headers."""

    response_headers: Headers.Builder
    """Mutable initial response headers builder. Populate before yielding/returning the
    first response message (or call :meth:`flush_response_headers` to send them
    immediately on streaming RPCs).
    """

    response_trailers: Headers.Builder
    """Mutable trailing response headers builder sent in the terminal End-Of-Stream
    envelope when the call finishes (both on success and when raising an
    :class:`skir.RpcError`).
    """

    cancelled: asyncio.Event
    """Cooperative cancellation event set on client stream cancellation or deadline expiry."""

    deadline_epoch_ms: float | None
    """Absolute deadline in Unix epoch milliseconds, if a timeout was set."""

    peer: str
    """Remote peer address (``ip:port``)."""

    authority: str
    """Target ``:authority`` / ``Host`` header."""

    protocol: Literal["framed", "simple"]
    """Wire protocol over which this call arrived (``"framed"`` or ``"simple"``)."""

    tls_peer_certificate: dict[str, Any] | bytes | None
    """Verified peer TLS certificate when running with TLS/mTLS, or ``None``."""

    auth: AuthMeta
    """Custom authentication/application context produced by ``auth_extractor``."""

    _flush_headers_fn: Callable[[], None] = field(repr=False, default=lambda: None)
    _cancel_callbacks: list[Callable[[], None]] = field(
        repr=False, default_factory=list
    )

    def flush_response_headers(self) -> None:
        """Explicitly flushes initial HTTP response headers before the first response message."""
        self._flush_headers_fn()

    @property
    def is_cancelled(self) -> bool:
        """``True`` once the client cancels/disconnects or the call deadline expires."""
        return self.cancelled.is_set()

    def add_cancel_callback(self, callback: Callable[[], None]) -> None:
        """Registers a callback invoked immediately if already cancelled, or when cancelled."""
        if self.cancelled.is_set():
            callback()
        else:
            self._cancel_callbacks.append(callback)

    def _trigger_cancel(self) -> None:
        if not self.cancelled.is_set():
            self.cancelled.set()
            for cb in list(self._cancel_callbacks):
                try:
                    cb()
                except Exception:
                    pass
            self._cancel_callbacks.clear()

    def remaining_time_secs(self) -> float | None:
        """Seconds remaining before `deadline_epoch_ms`, or `None` if unbounded."""
        if self.deadline_epoch_ms is None:
            return None
        import time

        return max(0.0, (self.deadline_epoch_ms - (time.time() * 1000.0)) / 1000.0)


@dataclass(frozen=True)
class ServerErrorInfo(Generic[AuthMeta]):
    """Error details passed to `RpcServer` `error_logger` and `can_send_unknown_error_message`."""

    error: BaseException
    method: AnyMethod[Any, Any]
    context: ServerCallContext[AuthMeta]


@dataclass(frozen=True)
class ServerInterceptCall(Generic[AuthMeta]):
    """Call descriptor passed into :data:`ServerInterceptor` functions."""

    context: ServerCallContext[AuthMeta]
    requests: AsyncIterable[Any]


ServerInterceptor: TypeAlias = Callable[
    [
        ServerInterceptCall[Any],
        Callable[[AsyncIterable[Any]], AsyncIterable[Any]],
    ],
    AsyncIterable[Any],
]
"""Unified server-side interceptor supporting all 4 RPC cardinalities."""


class ServerStreamWriter(Protocol[Res]):
    """Push-based writer passed to :func:`using_stream_writer` handlers."""

    async def write(self, message: Res) -> None:
        """Writes a response message to the outbound stream, awaiting backpressure if full."""
        ...

    def close(self) -> None:
        """Closes the outbound response stream early."""
        ...


@dataclass(frozen=True)
class BoundServerAddress:
    """Bound address returned by ``await RpcServer.listen(...)``."""

    host: str
    port: int
    base_path: str
    protocol: Literal["http", "https"]
    url: str
    """Full base URL suitable for passing directly to ``StreamingRpcClient(addr.url)``
    or ``SimpleRpcClient(addr.url)``.
    """


@dataclass(frozen=True)
class CallOptions:
    """Per-call options accepted by :class:`StreamingRpcClient` calls."""

    headers: HeadersInit = None
    """Additional per-call HTTP headers overriding matching client default header keys."""

    timeout_secs: float | None = None
    """Relative timeout in seconds for this call."""

    deadline: DeadlineInput | None = None
    """Absolute deadline (``datetime``, Skir ``Timestamp``, or Unix epoch seconds ``float``)."""

    cancel_event: asyncio.Event | None = None
    """External :class:`asyncio.Event` to cancel the RPC (sends HTTP/2 ``RST_STREAM``)."""

    parent_context: ServerCallContext[Any] | None = None
    """Propagates remaining deadline budget and cooperative cancellation
    (``cancelled``) from an incoming server handler context to a downstream
    outgoing RPC.
    """

    request_compression: str | None = None
    """Per-call request compression override (``"identity"``, ``"gzip"``, ``"deflate"``, ``"br"``, etc.)."""

    wait_for_ready: bool | None = None
    """Per-call ``wait_for_ready`` override."""

    retry_policy: Union[RetryPolicy, bool, None] = None
    """Per-call unary retry policy override (``False`` disables retries for this call)."""

    on_headers: Callable[[Headers], None] | None = None
    """Invoked once initial response headers arrive."""

    on_trailers: Callable[[Headers], None] | None = None
    """Invoked once trailing headers arrive at the end of the call."""


@dataclass
class ClientInterceptCall:
    """Call descriptor passed to :data:`ClientInterceptor`."""

    method: AnyMethod[Any, Any]
    headers: Headers
    deadline_epoch_ms: float | None
    cancel_event: asyncio.Event
    options: CallOptions

    def with_header(self, key: str, value: str) -> "ClientInterceptCall":
        """Returns a copy of this call descriptor with ``key`` set to ``value`` in ``headers``."""
        return ClientInterceptCall(
            method=self.method,
            headers=self.headers.with_set(key, value),
            deadline_epoch_ms=self.deadline_epoch_ms,
            cancel_event=self.cancel_event,
            options=self.options,
        )

    def with_headers(self, headers: HeadersInit) -> "ClientInterceptCall":
        """Returns a copy of this call descriptor with ``headers`` replaced."""
        return ClientInterceptCall(
            method=self.method,
            headers=to_headers(headers),
            deadline_epoch_ms=self.deadline_epoch_ms,
            cancel_event=self.cancel_event,
            options=self.options,
        )


@dataclass(frozen=True)
class InterceptedClientStream(Generic[Res]):
    """Low-level duplex stream abstraction returned through the client interceptor chain."""

    responses: AsyncIterable[Res]
    headers: Awaitable[Headers]
    trailers: Awaitable[Headers]
    cancel: Callable[[str | None], None]


ClientInterceptor: TypeAlias = Callable[
    [
        ClientInterceptCall,
        AsyncIterable[Any],
        Callable[
            [ClientInterceptCall, AsyncIterable[Any]], InterceptedClientStream[Any]
        ],
    ],
    InterceptedClientStream[Any],
]
"""Unified client-side interceptor wrapping unary, response-streaming,
request-streaming, and bidirectional-streaming RPCs.
"""


class ServerStreamingCall(Generic[Res]):
    """Returned by response-streaming (and iterable-input bidi-streaming) client
    calls. Can be consumed directly via ``async for msg in call:`` while
    exposing :attr:`headers`, :attr:`trailers`, and :meth:`cancel`. Exiting the
    async iterator early automatically cancels the underlying HTTP/2 stream.
    """

    def __init__(
        self,
        start_fn: Callable[[], InterceptedClientStream[Res]],
    ) -> None:
        self._start_fn = start_fn
        self._started: InterceptedClientStream[Res] | None = None
        self._cancelled = False
        self._cancel_reason: str | None = None

    def _ensure_started(self) -> InterceptedClientStream[Res]:
        if self._started is None:
            self._started = self._start_fn()
            if self._cancelled:
                self._started.cancel(self._cancel_reason)
        return self._started

    @property
    def headers(self) -> Awaitable[Headers]:
        """Awaitable resolving when initial response headers are received from the server."""
        return self._ensure_started().headers

    @property
    def trailers(self) -> Awaitable[Headers]:
        """Awaitable resolving when response trailers are received at stream completion."""
        return self._ensure_started().trailers

    def cancel(self, reason: str | None = None) -> None:
        """Cancels the in-flight stream immediately (sends HTTP/2 ``RST_STREAM``)."""
        self._cancelled = True
        self._cancel_reason = reason
        if self._started is not None:
            self._started.cancel(reason)

    async def __aenter__(self) -> "ServerStreamingCall[Res]":
        self._ensure_started()
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.cancel()

    def __aiter__(self) -> AsyncIterator[Res]:
        return self._iterate()

    async def _iterate(self) -> AsyncIterator[Res]:
        inner = self._ensure_started()
        completed_normally = False
        try:
            async for item in inner.responses:
                yield item
            completed_normally = True
        finally:
            if not completed_normally and not self._cancelled:
                inner.cancel("Consumer exited async iteration early")


class ClientWritableCall(Generic[Req, Res]):
    """Returned by ``client.open_stream(request_streaming_method)`` for
    imperative push-based request streaming (``await call.write(...)``,
    ``call.end()``, ``await call.response``).
    """

    def __init__(
        self,
        write_fn: Callable[[Req], Awaitable[None]],
        end_fn: Callable[[], None],
        response_fut: Awaitable[Res],
        headers_fut: Awaitable[Headers],
        trailers_fut: Awaitable[Headers],
        cancel_fn: Callable[[str | None], None],
    ) -> None:
        self._write_fn = write_fn
        self._end_fn = end_fn
        self._response_fut = response_fut
        self._headers_fut = headers_fut
        self._trailers_fut = trailers_fut
        self._cancel_fn = cancel_fn

    async def write(self, message: Req) -> None:
        """Writes a request message to the outbound stream (respecting stream backpressure)."""
        await self._write_fn(message)

    def end(self) -> None:
        """Signals half-close (end of client requests) so the server can finish and respond."""
        self._end_fn()

    @property
    def response(self) -> Awaitable[Res]:
        """Awaitable resolving to the server's unary response once the call completes."""
        return self._response_fut

    @property
    def headers(self) -> Awaitable[Headers]:
        """Awaitable resolving when initial response headers arrive."""
        return self._headers_fut

    @property
    def trailers(self) -> Awaitable[Headers]:
        """Awaitable resolving when response trailers arrive at stream completion."""
        return self._trailers_fut

    def cancel(self, reason: str | None = None) -> None:
        """Cancels the in-flight stream immediately (sends HTTP/2 ``RST_STREAM``)."""
        self._cancel_fn(reason)

    async def __aenter__(self) -> "ClientWritableCall[Req, Res]":
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if exc_type is not None:
            self.cancel()
        else:
            self.end()


class BidiDuplexCall(ServerStreamingCall[Res], Generic[Req, Res]):
    """Returned by ``client.open_stream(bidi_streaming_method)`` for full-duplex
    bidirectional streaming: push requests via :meth:`write` / :meth:`end` while
    concurrently reading responses via ``async for reply in call:``.
    """

    def __init__(
        self,
        write_fn: Callable[[Req], Awaitable[None]],
        end_fn: Callable[[], None],
        start_fn: Callable[[], InterceptedClientStream[Res]],
    ) -> None:
        super().__init__(start_fn)
        self._write_fn = write_fn
        self._end_fn = end_fn

    async def write(self, message: Req) -> None:
        """Writes a request message to the outbound stream (respecting stream backpressure)."""
        self._ensure_started()
        await self._write_fn(message)

    def end(self) -> None:
        """Signals half-close (end of client requests) while continuing to read server responses."""
        self._ensure_started()
        self._end_fn()

    async def __aenter__(self) -> "BidiDuplexCall[Req, Res]":
        self._ensure_started()
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if exc_type is not None:
            self.cancel()
        else:
            self.end()


def execute_client_call_pipeline(
    *,
    initial_call: ClientInterceptCall,
    requests: AsyncIterable[Any],
    interceptors: Sequence[ClientInterceptor],
    transport: Callable[
        [ClientInterceptCall, AsyncIterable[Any]], InterceptedClientStream[Any]
    ],
) -> InterceptedClientStream[Any]:
    def dispatch(
        index: int, call: ClientInterceptCall, reqs: AsyncIterable[Any]
    ) -> InterceptedClientStream[Any]:
        if index >= len(interceptors):
            return transport(call, reqs)
        interceptor = interceptors[index]
        return interceptor(
            call,
            reqs,
            lambda next_call, next_reqs: dispatch(index + 1, next_call, next_reqs),
        )

    return dispatch(0, initial_call, requests)


async def collect_single_response(
    responses: AsyncIterable[Res],
    method_name: str,
) -> Res:
    got_value = False
    value: Any = None
    async for item in responses:
        if got_value:
            raise RpcError(
                "internal",
                f"Unary/request-streaming call '{method_name}' received more than one response message",
            )
        value = item
        got_value = True
    if not got_value:
        raise RpcError(
            "internal",
            f"Unary/request-streaming call '{method_name}' completed without a response message",
        )
    return value  # type: ignore[return-value]
