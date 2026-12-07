import asyncio
from collections.abc import AsyncIterable, AsyncIterator, Awaitable, Callable, Sequence
from dataclasses import dataclass, field
from typing import Any, Generic, Literal, Protocol, TypeAlias, TypeVar, Union

from skir import AnyMethod, Headers, HeadersInit, RpcError, RpcErrorCode

from skir_rpc._timeout import DeadlineInput

Req = TypeVar("Req")
Res = TypeVar("Res")
AuthMeta = TypeVar("AuthMeta")


@dataclass(frozen=True)
class RetryPolicy:
    """Automatic retry configuration for idempotent unary RPCs."""

    max_attempts: int = 3
    initial_backoff_secs: float = 0.1
    max_backoff_secs: float = 5.0
    backoff_multiplier: float = 2.0
    jitter_ratio: float = 0.2
    retryable_status_codes: Sequence[RpcErrorCode] = ("unavailable",)


@dataclass
class ServerCallContext(Generic[AuthMeta]):
    """Server-side per-call context passed to method handlers and server interceptors."""

    method: AnyMethod[Any, Any]
    request_headers: Headers
    response_headers: Headers
    response_trailers: Headers
    cancelled: asyncio.Event
    deadline_epoch_ms: float | None
    peer: str
    authority: str
    protocol: Literal["framed", "simple"]
    tls_peer_certificate: dict[str, Any] | bytes | None
    auth: AuthMeta
    _flush_headers_fn: Callable[[], None] = field(repr=False, default=lambda: None)
    _cancel_callbacks: list[Callable[[], None]] = field(
        repr=False, default_factory=list
    )

    def flush_response_headers(self) -> None:
        """Explicitly flushes initial HTTP response headers before the first response message."""
        self._flush_headers_fn()

    @property
    def is_cancelled(self) -> bool:
        return self.cancelled.is_set()

    def add_cancel_callback(self, callback: Callable[[], None]) -> None:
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
class RpcServerErrorInfo(Generic[AuthMeta]):
    """Error details passed to `RpcServer` `error_logger` and `can_send_unknown_error_message`."""

    error: BaseException
    method: AnyMethod[Any, Any]
    context: ServerCallContext[AuthMeta]


@dataclass(frozen=True)
class ServerInterceptCall(Generic[AuthMeta]):
    context: ServerCallContext[AuthMeta]
    requests: AsyncIterable[Any]


ServerInterceptor: TypeAlias = Callable[
    [
        ServerInterceptCall[Any],
        Callable[[AsyncIterable[Any]], AsyncIterable[Any]],
    ],
    AsyncIterable[Any],
]


class ServerStreamWriter(Protocol[Res]):
    """Push-based writer passed to `using_stream_writer` handlers."""

    async def write(self, message: Res) -> None: ...

    def close(self) -> None: ...


@dataclass(frozen=True)
class BoundServerAddress:
    """Bound address returned by `await RpcServer.listen(...)`."""

    host: str
    port: int
    base_path: str
    protocol: Literal["http", "https"]
    url: str


@dataclass(frozen=True)
class CallOptions:
    """Per-call options shared across `StreamingRpcClient` calls."""

    headers: HeadersInit = None
    timeout_secs: float | None = None
    deadline: DeadlineInput | None = None
    cancel_event: asyncio.Event | None = None
    parent_context: ServerCallContext[Any] | None = None
    request_compression: str | None = None
    wait_for_ready: bool | None = None
    retry: Union[RetryPolicy, bool, None] = None
    on_headers: Callable[[Headers], None] | None = None
    on_trailers: Callable[[Headers], None] | None = None


@dataclass
class ClientInterceptCall:
    """Call descriptor passed to `ClientInterceptor`."""

    method: AnyMethod[Any, Any]
    headers: Headers
    deadline_epoch_ms: float | None
    cancel_event: asyncio.Event
    options: CallOptions


@dataclass(frozen=True)
class InterceptedClientStream(Generic[Res]):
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


class ServerStreamingCall(Generic[Res]):
    """Async-iterable handle returned by response-streaming and bidi-streaming RPCs."""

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
        return self._ensure_started().headers

    @property
    def trailers(self) -> Awaitable[Headers]:
        return self._ensure_started().trailers

    def cancel(self, reason: str | None = None) -> None:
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
    """Push-based handle returned by `client.open_stream(request_streaming_method)`."""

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
        await self._write_fn(message)

    def end(self) -> None:
        self._end_fn()

    @property
    def response(self) -> Awaitable[Res]:
        return self._response_fut

    @property
    def headers(self) -> Awaitable[Headers]:
        return self._headers_fut

    @property
    def trailers(self) -> Awaitable[Headers]:
        return self._trailers_fut

    def cancel(self, reason: str | None = None) -> None:
        self._cancel_fn(reason)

    async def __aenter__(self) -> "ClientWritableCall[Req, Res]":
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if exc_type is not None:
            self.cancel()
        else:
            self.end()


class BidiDuplexCall(ServerStreamingCall[Res], Generic[Req, Res]):
    """Full-duplex handle returned by `client.open_stream(bidi_streaming_method)`."""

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
        self._ensure_started()
        await self._write_fn(message)

    def end(self) -> None:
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
        value = item
        got_value = True
    if not got_value:
        raise RpcError(
            "internal",
            f"Unary/request-streaming call '{method_name}' completed without a response message",
        )
    return value  # type: ignore[return-value]
