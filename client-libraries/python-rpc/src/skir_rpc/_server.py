import asyncio
import html
import inspect
import json
import logging
import re
import ssl
import time
from collections.abc import (
    AsyncIterable,
    AsyncIterator,
    Awaitable,
    Callable,
    Iterable,
    Sequence,
)
from dataclasses import dataclass
from typing import Any, Final, Generic, TypeVar, Union, cast, overload
from urllib.parse import parse_qs, unquote

import h2.config
import h2.connection
import h2.errors
import h2.events
import h2.exceptions
import h2.settings
from h2.connection import ConnectionInputs, ConnectionState
from skir import (
    AnyMethod,
    BidiStreamingMethod,
    Headers,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
    ServiceError,
)
from skir._impl.depth_utils import expect_json_depth_within_limit
from skir._impl.headers import merge_headers
from skir._impl.rpc_error import rpc_error_code_to_http_status

from skir_rpc._compression import IDENTITY_CODEC, CompressionCodec, CompressionRegistry
from skir_rpc._framing import (
    CONTENT_TYPE_SKIR,
    DEFAULT_MAX_MESSAGE_BYTES,
    DEFAULT_MIN_COMPRESSION_BYTES,
    AsyncPushQueue,
    EndStreamEnvelope,
    FrameDecoder,
    deserialize_message,
    encode_end_stream_frame,
    encode_envelope_frame,
    is_framed_content_type,
    serialize_message,
)
from skir_rpc._headers import headers_from_incoming_pairs, headers_to_outgoing_pairs
from skir_rpc._health import (
    HealthCheckMethod,
    HealthRegistry,
    HealthWatchMethod,
    ServingStatus,
)
from skir_rpc._status import (
    RpcStatusCode,
    encode_status_message,
    service_error_to_rpc_error,
)
from skir_rpc._timeout import parse_timeout_header
from skir_rpc._tls import TlsServerOptions, build_server_ssl_context
from skir_rpc._types import (
    BoundServerAddress,
    ServerCallContext,
    ServerErrorInfo,
    ServerInterceptCall,
    ServerInterceptor,
    ServerStreamWriter,
)

_logger = logging.getLogger(__name__)

Req = TypeVar("Req")
Res = TypeVar("Res")
AuthMeta = TypeVar("AuthMeta")

_H2_PREFACE: Final[bytes] = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
_DEFAULT_STUDIO_URL: Final[str] = (
    "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js"
)
_MAX_H1_HEADER_BYTES: Final[int] = 64 * 1024
_H1_HEADER_TIMEOUT_SECS: Final[float] = 30.0
_H1_KEEPALIVE_TIMEOUT_SECS: Final[float] = 60.0
_SIGNED_INT_RE: Final[re.Pattern[str]] = re.compile(r"^-?[0-9]+$")


@dataclass(frozen=True)
class _RegisteredMethod(Generic[AuthMeta]):
    method: AnyMethod[Any, Any]
    is_builtin: bool
    invoke_stream: Callable[
        [AsyncIterable[Any], ServerCallContext[AuthMeta]], AsyncIterable[Any]
    ]


@dataclass
class _ServerTransportAdapter:
    raw_headers: list[tuple[str, str]]
    header_lookup: dict[str, str]
    pathname: str
    peer: str
    authority: str
    tls_peer_certificate: dict[str, Any] | bytes | None
    is_closed: Callable[[], bool]
    send_initial_headers: Callable[[list[tuple[str, str]]], Awaitable[None]]
    write_frame: Callable[[bytes], Awaitable[None]]
    end: Callable[[], Awaitable[None]]
    set_inbound_callbacks: Callable[
        [
            Callable[[bytes], Awaitable[None]],
            Callable[[], Awaitable[None]],
            Callable[[BaseException], None],
        ],
        None,
    ]
    pause_reading: Callable[[], None]
    resume_reading: Callable[[], None]
    on_peer_cancel: Callable[[Callable[[], None]], Callable[[], None]]


class _PushStreamWriter(Generic[Res]):
    def __init__(
        self,
        queue: AsyncPushQueue[Res],
        cancel_event: asyncio.Event,
    ) -> None:
        self._queue = queue
        self._cancel_event = cancel_event

    async def write(self, message: Res) -> None:
        await self._queue.push_async(message, self._cancel_event)

    def close(self) -> None:
        self._queue.close()


T_Input = TypeVar("T_Input")
_DEFAULT_INBOUND_STREAM_HIGH_WATER_MARK: Final[int] = 16


@overload
def using_stream_writer(
    handler: Callable[[T_Input, ServerStreamWriter[Res]], Union[None, Awaitable[None]]],
    *,
    high_water_mark: int = 16,
) -> Callable[[T_Input, ServerCallContext[Any]], AsyncIterable[Res]]: ...


@overload
def using_stream_writer(
    handler: Callable[
        [T_Input, ServerStreamWriter[Res], ServerCallContext[AuthMeta]],
        Union[None, Awaitable[None]],
    ],
    *,
    high_water_mark: int = 16,
) -> Callable[[T_Input, ServerCallContext[AuthMeta]], AsyncIterable[Res]]: ...


def using_stream_writer(
    handler: Callable[..., Union[None, Awaitable[None]]],
    *,
    high_water_mark: int = 16,
) -> Callable[[Any, ServerCallContext[Any]], AsyncIterable[Any]]:
    """Adapts an imperative push-based callback (``await writer.write(msg)``)
    into a streaming handler compatible with :meth:`RpcServer.add_method` for
    response-streaming and bidirectional-streaming methods.

    Useful when pushing messages from event-listener callbacks instead of an
    ``async def`` generator (``yield``). When ``handler`` returns normally,
    ``writer.close()`` is called automatically; if it raises, the stream aborts
    with that error.

    Example::

        async def watch_users(req: WatchRequest, writer: ServerStreamWriter[UserEvent], ctx: ServerCallContext[None]) -> None:
            await writer.write(event)

        server.add_method(WatchUsers, using_stream_writer(watch_users))

    Args:
        handler: Sync or async callback accepting ``(input, writer)`` or
            ``(input, writer, context)``.
        high_water_mark: Outbound message buffer high-water mark before
            ``await writer.write(...)`` applies backpressure. Defaults to ``16``.
    """
    arity = _inspect_handler_arity(handler, min_args=2, max_args=3)
    hwm = max(1, high_water_mark)

    async def adapted(arg: Any, ctx: ServerCallContext[Any]) -> AsyncIterator[Any]:
        queue: AsyncPushQueue[Any] = AsyncPushQueue(high_water_mark=hwm)
        writer = _PushStreamWriter(queue, ctx.cancelled)

        async def driver() -> None:
            try:
                res = handler(arg, writer) if arity == 2 else handler(arg, writer, ctx)
                if inspect.isawaitable(res):
                    await res
                queue.close()
            except BaseException as exc:
                queue.abort(exc)

        driver_task = asyncio.create_task(driver())
        try:
            async for item in queue:
                yield item
        finally:
            if not driver_task.done():
                driver_task.cancel()
                await asyncio.gather(driver_task, return_exceptions=True)

    return adapted


class RpcServer(Generic[AuthMeta]):
    """Standalone HTTP/2 SkirRPC server built on ``asyncio`` and ``h2``, with
    full single-port backward compatibility for HTTP/1.1 SkirRPC clients
    (``SimpleRpcClient`` / ``ServiceClient``).

    Supports:

    - HTTP/2 (``h2`` with TLS/mTLS ALPN and cleartext ``h2c`` prior knowledge)
    - Browser / Edge ``fetch()`` streaming over HTTP/1.1 & HTTP/2 via ``0x02``
      End-Of-Stream frames
    - Unary, response-streaming, request-streaming, and bidirectional-streaming
      RPCs
    - HTTP/1.1 unary client compatibility (``POST`` & ``GET``) on the same port
    - Built-in Health Checking (``skir.health.Check``, ``skir.health.Watch``,
      ``GET /healthz``), Server Reflection (``?list``), interactive Skir Studio
      (``?studio``), compression, deadlines, cooperative cancellation,
      interceptors, and graceful ``GOAWAY`` drain.
    """

    def __init__(
        self,
        *,
        base_path: str = "/",
        auth_extractor: (
            Callable[
                [Headers, ServerCallContext[Any]],
                Union[AuthMeta, Awaitable[AuthMeta]],
            ]
            | None
        ) = None,
        interceptors: Sequence[ServerInterceptor] = (),
        response_compression: str | None = None,
        min_compression_bytes: int = DEFAULT_MIN_COMPRESSION_BYTES,
        compression_codecs: Sequence[CompressionCodec] = (),
        keep_unrecognized_values: bool = False,
        max_nesting_depth: int = 128,
        can_send_unknown_error_message: Union[
            bool, Callable[[ServerErrorInfo[AuthMeta]], bool]
        ] = False,
        error_logger: Callable[[ServerErrorInfo[AuthMeta]], None] | None = None,
        tls: TlsServerOptions | None = None,
        max_receive_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
        max_send_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
        max_concurrent_streams: int = 256,
        enable_health_service: bool = True,
        enable_cors: bool = True,
        studio_app_js_url: str = _DEFAULT_STUDIO_URL,
        expose_schema: bool = True,
    ) -> None:
        """Initializes an :class:`RpcServer`.

        Args:
            base_path: URL path prefix where RPC endpoints are mounted (e.g.
                ``"/myapi"`` or ``"/"``). Defaults to ``"/"``.
            auth_extractor: Extracts typed ``AuthMeta`` from incoming request
                headers and call context before invoking method handlers. May
                raise an :class:`skir.RpcError` (e.g. ``"unauthenticated"`` or
                ``"permission_denied"``).
            interceptors: Server-side interceptors executed in registration
                order around every RPC.
            response_compression: Default server response compression when
                accepted by the client (``"gzip"``, ``"deflate"``, ``"br"``,
                ``"identity"``, or ``None``).
            min_compression_bytes: Minimum bytes before compressing a response
                message. Defaults to ``256``.
            compression_codecs: Custom :class:`CompressionCodec` implementations
                to register alongside built-in ``gzip``, ``deflate``, and
                optional ``br``.
            keep_unrecognized_values: Whether to keep unrecognized values when
                deserializing requests.
                **WARNING:** Only enable this for data from trusted sources.
                Malicious actors could inject fields with IDs not yet defined in
                your schema. If you preserve this data and later define those
                IDs in a future schema version, the injected data could be
                deserialized as valid fields, leading to security
                vulnerabilities or data corruption. Defaults to ``False``.
            max_nesting_depth: Maximum allowed container nesting depth when
                deserializing incoming request payloads (both Skir binary and
                JSON). Setting a non-negative limit protects the server from
                denial-of-service attacks (such as ``RecursionError``) caused
                by maliciously crafted, deeply nested payloads. Requests
                exceeding this limit are rejected with ``"invalid_argument"``
                (framed) or HTTP 400 (HTTP/1.1 unary) before recursive parsing
                occurs. Negative values disable the check. Defaults to ``128``.
            can_send_unknown_error_message: Whether unexpected (non-``RpcError``,
                non-``ServiceError``) error messages may be exposed to clients.
                Defaults to ``False`` (masks as ``"internal server error"``).
            error_logger: Callback invoked when an unexpected error is raised in
                a method handler.
            tls: Optional TLS / mTLS configuration (:class:`TlsServerOptions`).
                When ``None``, runs cleartext ``h2c`` + HTTP/1.1.
            max_receive_message_bytes: Maximum inbound uncompressed message size
                in bytes. Defaults to 4 MiB.
            max_send_message_bytes: Maximum outbound uncompressed message size
                in bytes. Defaults to 4 MiB.
            max_concurrent_streams: HTTP/2 ``SETTINGS_MAX_CONCURRENT_STREAMS``
                per connection. Defaults to ``256``.
            enable_health_service: Enables built-in Health Check
                (``skir.health.Check``, ``skir.health.Watch``, ``GET /healthz``).
                Defaults to ``True``.
            enable_cors: Enables permissive CORS headers for browser /
                ``WebStreamingRpcClient`` / Skir Studio clients. Defaults to
                ``True``.
            studio_app_js_url: Custom URL for the Skir Studio standalone JS
                bundle. Only used when ``expose_schema`` is ``True`` (the
                default).
            expose_schema: Whether to expose the service's method signatures and
                schema via the ``?list`` reflection endpoint and the ``?studio``
                (or empty query) Skir Studio web UI. Set to ``False`` in
                production if you do not want clients to inspect your service's
                schema or access Skir Studio. When ``False``, requests to
                ``?list``, ``?studio``, or an empty query return HTTP 404.
                Defaults to ``True``.
        """
        self._base_path = _normalize_base_path(base_path)
        self._auth_extractor = auth_extractor
        self._interceptors: list[ServerInterceptor] = list(interceptors)
        self._response_compression = response_compression
        self._min_compression_bytes = min_compression_bytes
        self._compression_registry = CompressionRegistry(compression_codecs)
        self._keep_unrecognized_values = keep_unrecognized_values
        self._max_nesting_depth = max_nesting_depth
        self._can_send_unknown_error_message = can_send_unknown_error_message
        self._error_logger = error_logger
        self._tls = tls
        self._max_receive_message_bytes = max_receive_message_bytes
        self._max_send_message_bytes = max_send_message_bytes
        self._max_concurrent_streams = max(1, max_concurrent_streams)
        self._enable_health_service = enable_health_service
        self._enable_cors = enable_cors
        self._studio_app_js_url = studio_app_js_url
        self._expose_schema = expose_schema

        self._methods_by_number: dict[int, _RegisteredMethod[AuthMeta]] = {}
        self._health_registry = HealthRegistry()
        self._server: asyncio.Server | None = None
        self._bound_address: BoundServerAddress | None = None
        self._shutting_down = False
        self._in_flight_calls = 0
        self._drain_event = asyncio.Event()
        self._drain_event.set()
        self._active_writers: set[asyncio.StreamWriter] = set()
        self._active_h2_sessions: set["_H2ServerSession[AuthMeta]"] = set()
        self._connection_tasks: set[asyncio.Task[Any]] = set()

        if self._enable_health_service:
            self._register_internal_method(
                HealthCheckMethod,
                is_builtin=True,
                invoke_stream=self._invoke_health_check,
            )
            self._register_internal_method(
                HealthWatchMethod,
                is_builtin=True,
                invoke_stream=self._invoke_health_watch,
            )

    @property
    def address(self) -> BoundServerAddress | None:
        """Bound server address once `await listen(...)` succeeds, or `None`."""
        return self._bound_address

    def use(self, interceptor: ServerInterceptor) -> "RpcServer[AuthMeta]":
        """Appends a server interceptor covering all unary and streaming calls."""
        self._interceptors.append(interceptor)
        return self

    def set_health_status(
        self, service: str, status: ServingStatus
    ) -> "RpcServer[AuthMeta]":
        """Updates health status for `service` (`''` for overall server) and notifies watchers."""
        self._health_registry.set_status(service, status)
        return self

    @overload
    def add_method(
        self,
        method: Method[Req, Res],
        handler: Union[
            Callable[[Req], Union[Res, Awaitable[Res]]],
            Callable[[Req, ServerCallContext[AuthMeta]], Union[Res, Awaitable[Res]]],
        ],
    ) -> "RpcServer[AuthMeta]": ...

    @overload
    def add_method(
        self,
        method: ResponseStreamingMethod[Req, Res],
        handler: Union[
            Callable[
                [Req],
                Union[
                    AsyncIterable[Res],
                    Iterable[Res],
                    Awaitable[Union[AsyncIterable[Res], Iterable[Res]]],
                ],
            ],
            Callable[
                [Req, ServerCallContext[AuthMeta]],
                Union[
                    AsyncIterable[Res],
                    Iterable[Res],
                    Awaitable[Union[AsyncIterable[Res], Iterable[Res]]],
                ],
            ],
        ],
    ) -> "RpcServer[AuthMeta]": ...

    @overload
    def add_method(
        self,
        method: RequestStreamingMethod[Req, Res],
        handler: Union[
            Callable[[AsyncIterable[Req]], Union[Res, Awaitable[Res]]],
            Callable[
                [AsyncIterable[Req], ServerCallContext[AuthMeta]],
                Union[Res, Awaitable[Res]],
            ],
        ],
    ) -> "RpcServer[AuthMeta]": ...

    @overload
    def add_method(
        self,
        method: BidiStreamingMethod[Req, Res],
        handler: Union[
            Callable[
                [AsyncIterable[Req]],
                Union[
                    AsyncIterable[Res],
                    Iterable[Res],
                    Awaitable[Union[AsyncIterable[Res], Iterable[Res]]],
                ],
            ],
            Callable[
                [AsyncIterable[Req], ServerCallContext[AuthMeta]],
                Union[
                    AsyncIterable[Res],
                    Iterable[Res],
                    Awaitable[Union[AsyncIterable[Res], Iterable[Res]]],
                ],
            ],
        ],
    ) -> "RpcServer[AuthMeta]": ...

    def add_method(
        self,
        method: AnyMethod[Any, Any],
        handler: Callable[..., Any],
    ) -> "RpcServer[AuthMeta]":
        """Registers a unary, response-streaming, request-streaming, or bidi-streaming method."""
        arity = _inspect_handler_arity(handler, min_args=1, max_args=2)

        def call_handler(arg: Any, ctx: ServerCallContext[AuthMeta]) -> Any:
            if arity == 1:
                return handler(arg)
            return handler(arg, ctx)

        if not method.request_stream and not method.response_stream:

            async def unary_stream(
                requests: AsyncIterable[Any], ctx: ServerCallContext[AuthMeta]
            ) -> AsyncIterator[Any]:
                req = await _take_single_request(requests, method.name)
                result = call_handler(req, ctx)
                if inspect.isawaitable(result):
                    result = await result
                yield result

            return self._register_internal_method(
                method, is_builtin=False, invoke_stream=unary_stream
            )

        if not method.request_stream and method.response_stream:

            async def response_stream(
                requests: AsyncIterable[Any], ctx: ServerCallContext[AuthMeta]
            ) -> AsyncIterator[Any]:
                req = await _take_single_request(requests, method.name)
                iterable = call_handler(req, ctx)
                if inspect.isawaitable(iterable):
                    iterable = await iterable
                async for item in _to_async_iterator(iterable):
                    yield item

            return self._register_internal_method(
                method, is_builtin=False, invoke_stream=response_stream
            )

        if method.request_stream and not method.response_stream:

            async def request_stream(
                requests: AsyncIterable[Any], ctx: ServerCallContext[AuthMeta]
            ) -> AsyncIterator[Any]:
                result = call_handler(requests, ctx)
                if inspect.isawaitable(result):
                    result = await result
                yield result

            return self._register_internal_method(
                method, is_builtin=False, invoke_stream=request_stream
            )

        async def bidi_stream(
            requests: AsyncIterable[Any], ctx: ServerCallContext[AuthMeta]
        ) -> AsyncIterator[Any]:
            iterable = call_handler(requests, ctx)
            if inspect.isawaitable(iterable):
                iterable = await iterable
            async for item in _to_async_iterator(iterable):
                yield item

        return self._register_internal_method(
            method, is_builtin=False, invoke_stream=bidi_stream
        )

    async def listen(
        self,
        port: int = 0,
        host: str = "127.0.0.1",
        *,
        base_path: str | None = None,
    ) -> BoundServerAddress:
        """Starts listening on `host:port` (pass `port=0` for an OS-assigned ephemeral port)."""
        if self._server is not None:
            raise RuntimeError("RpcServer is already listening")
        if base_path is not None:
            self._base_path = _normalize_base_path(base_path)
        self._shutting_down = False

        ssl_ctx = build_server_ssl_context(self._tls) if self._tls is not None else None
        self._server = await asyncio.start_server(
            self._on_client_connected,
            host=host,
            port=port,
            ssl=ssl_ctx,
            start_serving=True,
        )

        bound_host = host
        bound_port = port
        sockets = self._server.sockets
        if sockets:
            sockname = sockets[0].getsockname()
            bound_host = str(sockname[0])
            bound_port = int(sockname[1])

        protocol = "https" if self._tls is not None else "http"
        url_host = f"[{bound_host}]" if ":" in bound_host else bound_host
        path_suffix = "" if self._base_path == "/" else self._base_path
        self._bound_address = BoundServerAddress(
            host=bound_host,
            port=bound_port,
            base_path=self._base_path,
            protocol=protocol,
            url=f"{protocol}://{url_host}:{bound_port}{path_suffix}",
        )
        return self._bound_address

    async def shutdown(self, *, grace_period_secs: float = 5.0) -> None:
        """Stops accepting new connections, sends HTTP/2 `GOAWAY`, drains in-flight calls, and closes."""
        if self._server is None or self._shutting_down:
            return
        self._shutting_down = True

        srv = self._server
        self._server = None
        self._bound_address = None
        srv.close()

        for session in list(self._active_h2_sessions):
            await session.send_goaway()

        if self._in_flight_calls > 0 and grace_period_secs > 0:
            try:
                await asyncio.wait_for(
                    self._drain_event.wait(), timeout=grace_period_secs
                )
            except asyncio.TimeoutError:
                pass

        for session in list(self._active_h2_sessions):
            session.force_close()
        self._active_h2_sessions.clear()

        for writer in list(self._active_writers):
            try:
                writer.close()
            except Exception:
                pass
        self._active_writers.clear()

        for task in list(self._connection_tasks):
            task.cancel()
        if self._connection_tasks:
            await asyncio.gather(*self._connection_tasks, return_exceptions=True)
        self._connection_tasks.clear()

        try:
            await srv.wait_closed()
        except Exception:
            pass

    async def __aenter__(self) -> "RpcServer[AuthMeta]":
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        await self.shutdown()

    # =========================================================================
    # Internal Helpers
    # =========================================================================

    async def _invoke_health_check(
        self, requests: AsyncIterable[Any], ctx: ServerCallContext[AuthMeta]
    ) -> AsyncIterator[Any]:
        service = await _take_single_request(requests, HealthCheckMethod.name)
        yield self._health_registry.handle_check(str(service))

    async def _invoke_health_watch(
        self, requests: AsyncIterable[Any], ctx: ServerCallContext[AuthMeta]
    ) -> AsyncIterator[Any]:
        service = await _take_single_request(requests, HealthWatchMethod.name)
        async for status in self._health_registry.handle_watch(
            str(service), ctx.cancelled
        ):
            yield status

    def _register_internal_method(
        self,
        method: AnyMethod[Any, Any],
        *,
        is_builtin: bool,
        invoke_stream: Callable[
            [AsyncIterable[Any], ServerCallContext[AuthMeta]], AsyncIterable[Any]
        ],
    ) -> "RpcServer[AuthMeta]":
        if method.number in self._methods_by_number:
            raise ValueError(
                f"Method with number {method.number} ('{method.name}') is already registered"
            )
        self._methods_by_number[method.number] = _RegisteredMethod(
            method=method,
            is_builtin=is_builtin,
            invoke_stream=invoke_stream,
        )
        return self

    def _on_call_start(self) -> None:
        self._in_flight_calls += 1
        self._drain_event.clear()

    def _on_call_end(self) -> None:
        self._in_flight_calls = max(0, self._in_flight_calls - 1)
        if self._in_flight_calls == 0:
            self._drain_event.set()

    def _cors_header_pairs(self) -> list[tuple[str, str]]:
        if not self._enable_cors:
            return []
        return [
            ("access-control-allow-origin", "*"),
            ("access-control-allow-methods", "GET, POST, OPTIONS"),
            ("access-control-allow-headers", "*"),
            ("access-control-expose-headers", "*"),
        ]

    def _is_health_http_path(self, pathname: str) -> bool:
        if pathname == "/healthz":
            return True
        return self._base_path != "/" and pathname == f"{self._base_path}/healthz"

    def _matches_base_path(self, pathname: str) -> bool:
        if self._base_path == "/":
            return pathname == "/"
        return pathname == self._base_path or pathname == f"{self._base_path}/"

    def _parse_framed_subpath(
        self, pathname: str
    ) -> tuple[str | None, int | None] | None:
        if self._base_path == "/":
            if not pathname.startswith("/") or len(pathname) <= 1:
                return None
            suffix = pathname[1:]
        else:
            prefix = self._base_path + "/"
            if not pathname.startswith(prefix) or len(pathname) <= len(prefix):
                return None
            suffix = pathname[len(prefix) :]

        if "/" in suffix:
            return None
        decoded = unquote(suffix)
        colon_idx = decoded.rfind(":")
        if colon_idx >= 0:
            name_part = decoded[:colon_idx]
            num_part = decoded[colon_idx + 1 :]
            if not _SIGNED_INT_RE.match(num_part):
                raise RpcError(
                    "invalid_argument",
                    f"Invalid method number in path '{pathname}'",
                )
            return (name_part or None, int(num_part))
        if _SIGNED_INT_RE.match(decoded):
            return (None, int(decoded))
        return (decoded, None)

    def _resolve_method(
        self, method_number: int | None, method_name: str | None
    ) -> _RegisteredMethod[AuthMeta]:
        if method_number is not None:
            found = self._methods_by_number.get(method_number)
            if found is None:
                raise RpcError(
                    "unimplemented",
                    f"Method not found: {method_name or '?'} (number: {method_number})",
                )
            return found
        if not method_name:
            raise RpcError("invalid_argument", "Missing method identifier")
        matches = [
            entry
            for entry in self._methods_by_number.values()
            if entry.method.name == method_name
        ]
        if not matches:
            raise RpcError("unimplemented", f"Method not found: {method_name}")
        if len(matches) > 1:
            raise RpcError(
                "invalid_argument",
                f"Method name '{method_name}' is ambiguous; specify method number",
            )
        return matches[0]

    def _get_reflected_methods_payload(self) -> dict[str, Any]:
        methods: list[dict[str, Any]] = []
        for entry in self._methods_by_number.values():
            if entry.is_builtin:
                continue
            m = entry.method
            item: dict[str, Any] = {
                "method": m.name,
                "number": m.number,
                "requestStream": m.request_stream,
                "responseStream": m.response_stream,
                "request": m.request_serializer.type_descriptor.as_json(),
                "response": m.response_serializer.type_descriptor.as_json(),
            }
            if m.doc:
                item["doc"] = m.doc
            methods.append(item)
        return {"methods": methods}

    def _build_interceptor_chain(
        self,
        registered: _RegisteredMethod[AuthMeta],
        ctx: ServerCallContext[AuthMeta],
    ) -> Callable[[AsyncIterable[Any]], AsyncIterable[Any]]:
        def leaf(reqs: AsyncIterable[Any]) -> AsyncIterable[Any]:
            return registered.invoke_stream(reqs, ctx)

        next_fn: Callable[[AsyncIterable[Any]], AsyncIterable[Any]] = leaf
        for interceptor in reversed(self._interceptors):
            downstream = next_fn

            def make_step(
                ic: ServerInterceptor,
                ds: Callable[[AsyncIterable[Any]], AsyncIterable[Any]],
            ) -> Callable[[AsyncIterable[Any]], AsyncIterable[Any]]:
                return lambda reqs: ic(
                    ServerInterceptCall(context=ctx, requests=reqs), ds
                )

            next_fn = make_step(interceptor, downstream)
        return next_fn

    def _normalize_unknown_error(
        self,
        err: BaseException,
        method: AnyMethod[Any, Any],
        ctx: ServerCallContext[AuthMeta],
        abort_reason: RpcError | None = None,
    ) -> RpcError:
        if isinstance(err, RpcError):
            return err
        if isinstance(err, ServiceError):
            return service_error_to_rpc_error(err)
        if ctx.is_cancelled and abort_reason is not None:
            return abort_reason
        if isinstance(err, asyncio.CancelledError) and ctx.is_cancelled:
            return abort_reason or RpcError("cancelled", "Call cancelled")

        info = ServerErrorInfo(error=err, method=method, context=ctx)
        if self._error_logger is not None:
            try:
                self._error_logger(info)
            except Exception:
                pass
        else:
            _logger.error("Error in method %s: %s", method.name, err, exc_info=err)

        allow = (
            self._can_send_unknown_error_message(info)
            if callable(self._can_send_unknown_error_message)
            else bool(self._can_send_unknown_error_message)
        )
        msg = f"server error: {err}" if allow else "internal server error"
        return RpcError("internal", msg, cause=err)

    # =========================================================================
    # Connection Dispatch (Single-Port HTTP/2 + HTTP/1.1)
    # =========================================================================

    def _on_client_connected(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        task = asyncio.create_task(self._handle_connection(reader, writer))
        self._connection_tasks.add(task)
        task.add_done_callback(self._connection_tasks.discard)

    async def _handle_connection(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        if self._shutting_down:
            writer.close()
            return

        self._active_writers.add(writer)
        sock = writer.get_extra_info("socket")
        if sock is not None:
            try:
                import socket as _socket

                sock.setsockopt(_socket.IPPROTO_TCP, _socket.TCP_NODELAY, 1)
            except Exception:
                pass

        try:
            ssl_obj: ssl.SSLObject | None = writer.get_extra_info("ssl_object")
            if ssl_obj is not None:
                alpn = ssl_obj.selected_alpn_protocol()
                if alpn == "h2":
                    await self._handle_h2_connection(reader, writer, b"")
                else:
                    await self._handle_h1_connection(reader, writer, b"")
                return

            buf = bytearray()
            while len(buf) < len(_H2_PREFACE):
                try:
                    chunk = await asyncio.wait_for(
                        reader.read(65536), timeout=_H1_HEADER_TIMEOUT_SECS
                    )
                except asyncio.TimeoutError:
                    return
                if not chunk:
                    break
                buf.extend(chunk)
                if not _H2_PREFACE.startswith(buf[: len(_H2_PREFACE)]):
                    break

            if not buf:
                return

            if buf.startswith(_H2_PREFACE):
                await self._handle_h2_connection(reader, writer, bytes(buf))
            else:
                await self._handle_h1_connection(reader, writer, bytes(buf))
        except (ConnectionError, asyncio.IncompleteReadError, ssl.SSLError):
            pass
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            _logger.debug("Connection handler error: %s", exc)
        finally:
            self._active_writers.discard(writer)
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass

    async def _handle_h2_connection(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        initial_data: bytes,
    ) -> None:
        session = _H2ServerSession(self, reader, writer)
        self._active_h2_sessions.add(session)
        try:
            await session.run(initial_data)
        finally:
            self._active_h2_sessions.discard(session)

    # =========================================================================
    # HTTP/1.1 Connection Loop (Framed `fetch()` + Unary + Studio + Healthz)
    # =========================================================================

    async def _handle_h1_connection(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        initial_data: bytes,
    ) -> None:
        buf = bytearray(initial_data)
        peer = _extract_peer(writer)
        tls_cert = _extract_tls_peer_cert(writer)

        while not self._shutting_down:
            header_end = buf.find(b"\r\n\r\n")
            while header_end < 0:
                if len(buf) > _MAX_H1_HEADER_BYTES:
                    await _write_h1_simple_response(
                        writer,
                        431,
                        "text/plain; charset=utf-8",
                        b"Request Header Fields Too Large",
                        self._cors_header_pairs(),
                        keep_alive=False,
                    )
                    return
                timeout = (
                    _H1_KEEPALIVE_TIMEOUT_SECS if not buf else _H1_HEADER_TIMEOUT_SECS
                )
                try:
                    chunk = await asyncio.wait_for(reader.read(65536), timeout=timeout)
                except asyncio.TimeoutError:
                    if buf:
                        await _write_h1_simple_response(
                            writer,
                            408,
                            "text/plain; charset=utf-8",
                            b"Request Timeout",
                            self._cors_header_pairs(),
                            keep_alive=False,
                        )
                    return
                if not chunk:
                    return
                buf.extend(chunk)
                header_end = buf.find(b"\r\n\r\n")

            raw_header_block = bytes(buf[:header_end])
            del buf[: header_end + 4]

            lines = raw_header_block.decode("latin-1").split("\r\n")
            req_line_parts = lines[0].split(" ")
            if len(req_line_parts) != 3:
                await _write_h1_simple_response(
                    writer,
                    400,
                    "text/plain; charset=utf-8",
                    b"Bad Request",
                    self._cors_header_pairs(),
                    keep_alive=False,
                )
                return

            http_method = req_line_parts[0].upper()
            raw_target = req_line_parts[1]
            http_version = req_line_parts[2].upper()

            raw_headers: list[tuple[str, str]] = []
            header_lookup: dict[str, str] = {}
            for line in lines[1:]:
                if not line:
                    continue
                colon = line.find(":")
                if colon <= 0:
                    continue
                k = line[:colon].strip().lower()
                v = line[colon + 1 :].strip()
                raw_headers.append((k, v))
                if k in header_lookup:
                    header_lookup[k] = f"{header_lookup[k]}, {v}"
                else:
                    header_lookup[k] = v

            expect_val = header_lookup.get("expect", "").lower()
            if "100-continue" in expect_val:
                writer.write(b"HTTP/1.1 100 Continue\r\n\r\n")
                await writer.drain()

            conn_hdr = header_lookup.get("connection", "").lower()
            if http_version == "HTTP/1.0":
                keep_alive = "keep-alive" in conn_hdr and not self._shutting_down
            else:
                keep_alive = "close" not in conn_hdr and not self._shutting_down

            q_idx = raw_target.find("?")
            pathname = raw_target[:q_idx] if q_idx >= 0 else raw_target
            raw_query = raw_target[q_idx + 1 :] if q_idx >= 0 else ""

            transfer_encoding = header_lookup.get("transfer-encoding", "").lower()
            is_chunked = "chunked" in transfer_encoding
            content_length: int | None = None
            if not is_chunked and "content-length" in header_lookup:
                try:
                    content_length = int(header_lookup["content-length"])
                    if content_length < 0:
                        raise ValueError("negative content-length")
                except ValueError:
                    await _write_h1_simple_response(
                        writer,
                        400,
                        "text/plain; charset=utf-8",
                        b"Bad Request: invalid Content-Length",
                        self._cors_header_pairs(),
                        keep_alive=False,
                    )
                    return

            if http_method == "OPTIONS" and self._enable_cors:
                await _drain_h1_request_body(reader, buf, is_chunked, content_length)
                await _write_h1_simple_response(
                    writer,
                    204,
                    "text/plain; charset=utf-8",
                    b"",
                    self._cors_header_pairs(),
                    keep_alive=keep_alive,
                )
                if not keep_alive:
                    return
                continue

            if (
                http_method == "GET"
                and self._enable_health_service
                and self._is_health_http_path(pathname)
            ):
                await _drain_h1_request_body(reader, buf, is_chunked, content_length)
                code, body_text = self._resolve_http_health(raw_query)
                await _write_h1_simple_response(
                    writer,
                    code,
                    "text/plain; charset=utf-8",
                    body_text.encode("utf-8"),
                    self._cors_header_pairs(),
                    keep_alive=keep_alive,
                )
                if not keep_alive:
                    return
                continue

            content_type = header_lookup.get("content-type")
            if http_method == "POST" and is_framed_content_type(content_type):
                authority = header_lookup.get("host", "")
                keep_alive = await self._handle_h1_framed_call(
                    reader=reader,
                    writer=writer,
                    buf=buf,
                    is_chunked=is_chunked,
                    content_length=content_length,
                    raw_headers=raw_headers,
                    header_lookup=header_lookup,
                    pathname=pathname,
                    peer=peer,
                    authority=authority,
                    tls_cert=tls_cert,
                    keep_alive=keep_alive,
                )
                if not keep_alive:
                    return
                continue

            if not self._matches_base_path(pathname):
                await _drain_h1_request_body(reader, buf, is_chunked, content_length)
                await _write_h1_simple_response(
                    writer,
                    404,
                    "text/plain; charset=utf-8",
                    b"Not Found",
                    self._cors_header_pairs(),
                    keep_alive=keep_alive,
                )
                if not keep_alive:
                    return
                continue

            if http_method == "GET":
                await _drain_h1_request_body(reader, buf, is_chunked, content_length)
                try:
                    req_body = _decode_percent_strict(raw_query)
                except ValueError:
                    await _write_h1_simple_response(
                        writer,
                        400,
                        "text/plain; charset=utf-8",
                        b"bad request: invalid query encoding",
                        self._cors_header_pairs(),
                        keep_alive=keep_alive,
                    )
                    if not keep_alive:
                        return
                    continue
            elif http_method == "POST":
                try:
                    body_bytes = await _read_full_h1_body(
                        reader,
                        buf,
                        is_chunked=is_chunked,
                        content_length=content_length,
                        max_bytes=self._max_receive_message_bytes,
                    )
                    req_body = body_bytes.decode("utf-8")
                except RpcError as rpc_err:
                    status = 413 if rpc_err.code == "resource_exhausted" else 400
                    await _write_h1_simple_response(
                        writer,
                        status,
                        "text/plain; charset=utf-8",
                        rpc_err.message.encode("utf-8"),
                        self._cors_header_pairs(),
                        keep_alive=False,
                    )
                    return
                except Exception:
                    await _write_h1_simple_response(
                        writer,
                        400,
                        "text/plain; charset=utf-8",
                        b"bad request: failed to read request body",
                        self._cors_header_pairs(),
                        keep_alive=False,
                    )
                    return
            else:
                await _drain_h1_request_body(reader, buf, is_chunked, content_length)
                await _write_h1_simple_response(
                    writer,
                    405,
                    "text/plain; charset=utf-8",
                    b"Method Not Allowed",
                    self._cors_header_pairs(),
                    keep_alive=keep_alive,
                )
                if not keep_alive:
                    return
                continue

            status_code, resp_ct, resp_data, extra_hdrs = (
                await self._execute_simple_request(
                    req_body=req_body,
                    raw_headers=raw_headers,
                    header_lookup=header_lookup,
                    peer=peer,
                    tls_cert=tls_cert,
                )
            )
            await _write_h1_simple_response(
                writer,
                status_code,
                resp_ct,
                resp_data.encode("utf-8"),
                extra_hdrs + self._cors_header_pairs(),
                keep_alive=keep_alive,
            )
            if not keep_alive:
                return

    async def _handle_h1_framed_call(
        self,
        *,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        buf: bytearray,
        is_chunked: bool,
        content_length: int | None,
        raw_headers: list[tuple[str, str]],
        header_lookup: dict[str, str],
        pathname: str,
        peer: str,
        authority: str,
        tls_cert: dict[str, Any] | bytes | None,
        keep_alive: bool,
    ) -> bool:
        headers_sent = False
        ended = False
        peer_disconnected = False
        cancel_listeners: list[Callable[[], None]] = []
        pause_gate = asyncio.Event()
        pause_gate.set()

        on_data_cb: Callable[[bytes], Awaitable[None]] | None = None
        on_end_cb: Callable[[], Awaitable[None]] | None = None
        on_err_cb: Callable[[BaseException], None] | None = None

        def trigger_peer_cancel() -> None:
            nonlocal peer_disconnected
            if not peer_disconnected:
                peer_disconnected = True
                for cb in list(cancel_listeners):
                    cb()

        async def send_initial_headers(extra: list[tuple[str, str]]) -> None:
            nonlocal headers_sent
            if headers_sent or ended or writer.is_closing():
                return
            headers_sent = True
            conn_val = (
                "keep-alive" if keep_alive and not self._shutting_down else "close"
            )
            lines = [
                "HTTP/1.1 200 OK",
                "transfer-encoding: chunked",
                "cache-control: no-store",
                "x-content-type-options: nosniff",
                f"connection: {conn_val}",
            ]
            for k, v in extra:
                lines.append(f"{k}: {v}")
            lines.append("\r\n")
            writer.write("\r\n".join(lines).encode("latin-1"))
            await writer.drain()

        async def write_frame(frame: bytes) -> None:
            if ended or writer.is_closing() or not frame:
                return
            chunk_hdr = f"{len(frame):x}\r\n".encode("ascii")
            writer.write(chunk_hdr + frame + b"\r\n")
            await writer.drain()

        async def end_response() -> None:
            nonlocal ended
            if ended:
                return
            ended = True
            if headers_sent and not writer.is_closing():
                writer.write(b"0\r\n\r\n")
                await writer.drain()

        def set_inbound_callbacks(
            on_data: Callable[[bytes], Awaitable[None]],
            on_end: Callable[[], Awaitable[None]],
            on_err: Callable[[BaseException], None],
        ) -> None:
            nonlocal on_data_cb, on_end_cb, on_err_cb
            on_data_cb = on_data
            on_end_cb = on_end
            on_err_cb = on_err

        def add_peer_cancel(cb: Callable[[], None]) -> Callable[[], None]:
            cancel_listeners.append(cb)
            return lambda: (
                cancel_listeners.remove(cb) if cb in cancel_listeners else None
            )

        adapter = _ServerTransportAdapter(
            raw_headers=raw_headers,
            header_lookup=header_lookup,
            pathname=pathname,
            peer=peer,
            authority=authority,
            tls_peer_certificate=tls_cert,
            is_closed=lambda: ended or peer_disconnected or writer.is_closing(),
            send_initial_headers=send_initial_headers,
            write_frame=write_frame,
            end=end_response,
            set_inbound_callbacks=set_inbound_callbacks,
            pause_reading=pause_gate.clear,
            resume_reading=pause_gate.set,
            on_peer_cancel=add_peer_cancel,
        )

        body_consumed = False

        async def pump_h1_inbound() -> None:
            nonlocal body_consumed
            try:
                async for chunk in _iter_h1_body_chunks(
                    reader, buf, is_chunked=is_chunked, content_length=content_length
                ):
                    await pause_gate.wait()
                    if on_data_cb is not None:
                        await on_data_cb(chunk)
                body_consumed = True
                if on_end_cb is not None:
                    await on_end_cb()
                # Once request body is complete, watch for early client socket disconnect
                # (e.g. browser AbortController or RPC Studio "Stop Stream").
                if not ended and not buf:
                    peek = await reader.read(65536)
                    if not peek:
                        trigger_peer_cancel()
                    else:
                        buf.extend(peek)
            except asyncio.CancelledError:
                raise
            except BaseException as exc:
                trigger_peer_cancel()
                if on_err_cb is not None:
                    on_err_cb(exc)

        call_task = asyncio.create_task(self._execute_framed_call(adapter))
        pump_task = asyncio.create_task(pump_h1_inbound())
        try:
            await call_task
        finally:
            if not pump_task.done():
                pump_task.cancel()
                await asyncio.gather(pump_task, return_exceptions=True)

        return (
            keep_alive
            and body_consumed
            and not peer_disconnected
            and not self._shutting_down
        )

    def _resolve_http_health(self, raw_query: str) -> tuple[int, str]:
        params = parse_qs(raw_query, keep_blank_values=True)
        svc_list = params.get("service")
        svc = svc_list[0] if svc_list else ""
        status = self._health_registry.get_status(svc)
        code = 200 if status == "SERVING" else (404 if status is None else 503)
        return (code, status or "SERVICE_UNKNOWN")

    # =========================================================================
    # Unified Framed Call Engine (HTTP/2 & HTTP/1.1 `fetch()` Streaming)
    # =========================================================================

    async def _execute_framed_call(self, adapter: _ServerTransportAdapter) -> None:
        if self._shutting_down:
            await self._send_early_framed_error(
                adapter,
                RpcError("unavailable", "Server is shutting down"),
            )
            return

        self._on_call_start()
        deadline_handle: asyncio.TimerHandle | None = None
        abort_reason: RpcError | None = None

        try:
            # 1. Parse path & resolve method.
            try:
                parsed = self._parse_framed_subpath(adapter.pathname)
                if parsed is None:
                    raise RpcError(
                        "unimplemented",
                        f"Invalid SkirRPC endpoint path '{adapter.pathname}'",
                    )
                method_name, method_number = parsed
                registered = self._resolve_method(method_number, method_name)
            except BaseException as exc:
                rpc_err = (
                    exc
                    if isinstance(exc, RpcError)
                    else RpcError("invalid_argument", str(exc))
                )
                await self._send_early_framed_error(adapter, rpc_err)
                return

            # 2. Negotiate inbound & outbound compression codecs.
            req_encoding = adapter.header_lookup.get("skir-encoding")
            inbound_codec = self._compression_registry.get(req_encoding)
            if inbound_codec is None:
                await self._send_early_framed_error(
                    adapter,
                    RpcError(
                        "unimplemented",
                        f"Unsupported request compression encoding '{req_encoding}'",
                    ),
                )
                return

            accept_encoding = adapter.header_lookup.get("skir-accept-encoding")
            outbound_codec: CompressionCodec = IDENTITY_CODEC
            if self._response_compression == "identity":
                outbound_codec = IDENTITY_CODEC
            elif self._response_compression:
                preferred = self._compression_registry.get(self._response_compression)
                if preferred is not None and accept_encoding:
                    tokens = [
                        tok.split(";", 1)[0].strip().lower()
                        for tok in accept_encoding.split(",")
                    ]
                    if preferred.name in tokens:
                        outbound_codec = preferred
            elif accept_encoding:
                outbound_codec = (
                    self._compression_registry.negotiate(accept_encoding)
                    or IDENTITY_CODEC
                )

            # 3. Set up deadline & cancellation event.
            cancelled_event = asyncio.Event()
            raw_timeout = adapter.header_lookup.get(
                "skir-timeout"
            ) or adapter.header_lookup.get("grpc-timeout")
            timeout_ms = parse_timeout_header(raw_timeout)
            deadline_epoch_ms = (
                (time.time() * 1000.0) + timeout_ms if timeout_ms is not None else None
            )

            request_headers = headers_from_incoming_pairs(adapter.raw_headers)
            response_headers = Headers.builder()
            response_trailers = Headers.builder()
            initial_headers_sent = False
            flush_scheduled: asyncio.Task[None] | None = None

            async def send_initial_headers_if_needed() -> None:
                nonlocal initial_headers_sent
                if initial_headers_sent or adapter.is_closed():
                    return
                initial_headers_sent = True
                out_pairs: list[tuple[str, str]] = [
                    ("content-type", CONTENT_TYPE_SKIR),
                    (
                        "skir-accept-encoding",
                        self._compression_registry.accept_encoding_header_value(),
                    ),
                ]
                if outbound_codec.name != "identity":
                    out_pairs.append(("skir-encoding", outbound_codec.name))
                out_pairs.extend(self._cors_header_pairs())
                out_pairs.extend(headers_to_outgoing_pairs(response_headers))
                await adapter.send_initial_headers(out_pairs)

            def schedule_flush_headers() -> None:
                nonlocal flush_scheduled
                if not initial_headers_sent and flush_scheduled is None:
                    flush_scheduled = asyncio.create_task(
                        send_initial_headers_if_needed()
                    )

            ctx: ServerCallContext[Any] = ServerCallContext(
                method=registered.method,
                request_headers=request_headers,
                response_headers=response_headers,
                response_trailers=response_trailers,
                cancelled=cancelled_event,
                deadline_epoch_ms=deadline_epoch_ms,
                peer=adapter.peer,
                authority=adapter.authority,
                protocol="framed",
                tls_peer_certificate=adapter.tls_peer_certificate,
                auth=None,
                _flush_headers_fn=schedule_flush_headers,
            )

            handler_task: asyncio.Task[None] | None = None

            def trigger_abort(reason: RpcError) -> None:
                nonlocal abort_reason
                if abort_reason is None:
                    abort_reason = reason
                ctx._trigger_cancel()
                if handler_task is not None and not handler_task.done():
                    handler_task.cancel()

            if timeout_ms is not None:
                loop = asyncio.get_running_loop()
                deadline_handle = loop.call_later(
                    max(0.0, timeout_ms / 1000.0),
                    lambda: trigger_abort(
                        RpcError(
                            "deadline_exceeded",
                            f"Deadline exceeded ({int(timeout_ms)}ms)",
                        )
                    ),
                )

            response_completed = False
            remove_peer_cancel = adapter.on_peer_cancel(
                lambda: (
                    trigger_abort(RpcError("cancelled", "Client cancelled stream"))
                    if not response_completed
                    else None
                )
            )

            try:
                # 4. Run auth_extractor if configured.
                if self._auth_extractor is not None:
                    try:
                        maybe_auth = self._auth_extractor(request_headers, ctx)
                        if inspect.isawaitable(maybe_auth):
                            maybe_auth = await maybe_auth
                        ctx.auth = maybe_auth
                    except BaseException as auth_err:
                        rpc_err = self._normalize_unknown_error(
                            auth_err, registered.method, ctx, abort_reason
                        )
                        await send_initial_headers_if_needed()
                        await self._write_terminal_status_frame(
                            adapter=adapter,
                            codec=outbound_codec,
                            code=rpc_err.code,
                            message=rpc_err.message,
                            detail=rpc_err.detail,
                            trailers=merge_headers(response_trailers, rpc_err.headers),
                        )
                        return

                # 5. Wire inbound FrameDecoder -> AsyncPushQueue<Req>.
                request_queue: AsyncPushQueue[Any] = AsyncPushQueue(
                    high_water_mark=_DEFAULT_INBOUND_STREAM_HIGH_WATER_MARK,
                    on_pause=adapter.pause_reading,
                    on_resume=adapter.resume_reading,
                )
                decoder = FrameDecoder(
                    max_receive_message_bytes=self._max_receive_message_bytes,
                    codec=inbound_codec,
                )

                async def on_inbound_data(chunk: bytes) -> None:
                    try:
                        frames = await decoder.push(chunk)
                        for frame in frames:
                            if frame.kind == "message":
                                msg = deserialize_message(
                                    registered.method.request_serializer,
                                    frame.payload,
                                    self._keep_unrecognized_values,
                                    self._max_nesting_depth,
                                )
                                request_queue.push(msg)
                    except BaseException as exc:
                        request_queue.abort(exc)

                async def on_inbound_end() -> None:
                    try:
                        decoder.finish()
                        request_queue.close()
                    except BaseException as exc:
                        request_queue.abort(exc)

                def on_inbound_error(exc: BaseException) -> None:
                    rpc_exc = (
                        exc
                        if isinstance(exc, RpcError)
                        else RpcError(
                            "unavailable",
                            f"Inbound stream error: {exc}",
                            cause=exc,
                        )
                    )
                    request_queue.abort(rpc_exc)

                ctx.add_cancel_callback(
                    lambda: request_queue.abort(
                        abort_reason or RpcError("cancelled", "Call cancelled")
                    )
                )
                adapter.set_inbound_callbacks(
                    on_inbound_data, on_inbound_end, on_inbound_error
                )

                # 6. Run interceptor + method handler pipeline & stream frames back.
                pipeline = self._build_interceptor_chain(
                    registered, cast(ServerCallContext[AuthMeta], ctx)
                )

                async def run_pipeline() -> None:
                    responses = pipeline(request_queue)
                    async for res_msg in responses:
                        if ctx.is_cancelled:
                            raise abort_reason or RpcError(
                                "cancelled", "Call cancelled"
                            )
                        raw_bytes = serialize_message(
                            registered.method.response_serializer,
                            res_msg,
                        )
                        frame = await encode_envelope_frame(
                            raw_bytes,
                            codec=outbound_codec,
                            min_compression_bytes=self._min_compression_bytes,
                            max_send_message_bytes=self._max_send_message_bytes,
                        )
                        if flush_scheduled is not None:
                            await flush_scheduled
                        await send_initial_headers_if_needed()
                        await adapter.write_frame(frame)

                    if ctx.is_cancelled:
                        raise abort_reason or RpcError("cancelled", "Call cancelled")

                handler_task = asyncio.create_task(run_pipeline())
                try:
                    await handler_task
                    response_completed = True
                    if flush_scheduled is not None:
                        await flush_scheduled
                    await send_initial_headers_if_needed()
                    await self._write_terminal_status_frame(
                        adapter=adapter,
                        codec=outbound_codec,
                        code="ok",
                        message=None,
                        detail="",
                        trailers=response_trailers.build(),
                    )
                except BaseException as err:
                    response_completed = True
                    rpc_err = self._normalize_unknown_error(
                        err,
                        registered.method,
                        cast(ServerCallContext[AuthMeta], ctx),
                        abort_reason,
                    )
                    if flush_scheduled is not None:
                        await asyncio.gather(flush_scheduled, return_exceptions=True)
                    await send_initial_headers_if_needed()
                    await self._write_terminal_status_frame(
                        adapter=adapter,
                        codec=outbound_codec,
                        code=rpc_err.code,
                        message=rpc_err.message,
                        detail=rpc_err.detail,
                        trailers=merge_headers(response_trailers, rpc_err.headers),
                    )
            finally:
                remove_peer_cancel()
        finally:
            if deadline_handle is not None:
                deadline_handle.cancel()
            self._on_call_end()

    async def _send_early_framed_error(
        self, adapter: _ServerTransportAdapter, err: RpcError
    ) -> None:
        if adapter.is_closed():
            return
        out_pairs = [
            ("content-type", CONTENT_TYPE_SKIR),
            (
                "skir-accept-encoding",
                self._compression_registry.accept_encoding_header_value(),
            ),
        ] + self._cors_header_pairs()
        await adapter.send_initial_headers(out_pairs)
        await self._write_terminal_status_frame(
            adapter=adapter,
            codec=IDENTITY_CODEC,
            code=err.code,
            message=err.message,
            detail=err.detail,
            trailers=err.headers,
        )

    async def _write_terminal_status_frame(
        self,
        *,
        adapter: _ServerTransportAdapter,
        codec: CompressionCodec,
        code: RpcStatusCode,
        message: str | None,
        detail: str,
        trailers: Headers,
    ) -> None:
        if adapter.is_closed():
            return
        try:
            end_frame = await encode_end_stream_frame(
                EndStreamEnvelope(
                    code=code,
                    message=message,
                    detail=detail,
                    trailers=trailers,
                ),
                codec=codec,
                min_compression_bytes=self._min_compression_bytes,
                max_send_message_bytes=self._max_send_message_bytes,
            )
            await adapter.write_frame(end_frame)
        except Exception:
            pass
        finally:
            try:
                await adapter.end()
            except Exception:
                pass

    # =========================================================================
    # HTTP/1.1 & HTTP/2 Unary Simple Protocol Compatibility (?list, ?studio, POST/GET)
    # =========================================================================

    async def _execute_simple_request(
        self,
        *,
        req_body: str,
        raw_headers: list[tuple[str, str]],
        header_lookup: dict[str, str],
        peer: str,
        tls_cert: dict[str, Any] | bytes | None,
    ) -> tuple[int, str, str, list[tuple[str, str]]]:
        if req_body == "list":
            if not self._expose_schema:
                return (404, "text/plain; charset=utf-8", "not found", [])
            data = json.dumps(self._get_reflected_methods_payload(), indent=2)
            return (200, "application/json", data, [])

        if req_body in ("", "studio"):
            if not self._expose_schema:
                return (404, "text/plain; charset=utf-8", "not found", [])
            return (
                200,
                "text/html; charset=utf-8",
                _get_studio_html(self._studio_app_js_url),
                [],
            )

        method_name: str | None = None
        method_number: int | None = None
        readable_format: bool
        request_data: tuple[str, Any]

        first_char = req_body[0]
        if first_char.isspace() or first_char == "{":
            if self._max_nesting_depth >= 0:
                try:
                    expect_json_depth_within_limit(
                        req_body, self._max_nesting_depth + 1
                    )
                except Exception as exc:
                    return (
                        400,
                        "text/plain; charset=utf-8",
                        f"bad request: {exc}",
                        [],
                    )
            try:
                parsed_json = json.loads(req_body)
            except Exception:
                return (
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: invalid JSON",
                    [],
                )
            if not isinstance(parsed_json, dict):
                return (
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: expected JSON object",
                    [],
                )
            if "method" not in parsed_json:
                return (
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: missing 'method' field in JSON",
                    [],
                )
            method_field = parsed_json["method"]
            if isinstance(method_field, str):
                method_name = method_field
            elif isinstance(method_field, int) and not isinstance(method_field, bool):
                method_number = method_field
            else:
                return (
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: 'method' field must be a string or a number",
                    [],
                )
            if "request" not in parsed_json:
                return (
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: missing 'request' field in JSON",
                    [],
                )
            readable_format = True
            request_data = ("json", parsed_json["request"])
        else:
            parts = req_body.split(":", 3)
            if len(parts) != 4:
                return (
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: invalid request format",
                    [],
                )
            method_name = parts[0] or None
            num_str = parts[1]
            readable_format = parts[2] == "readable"
            request_data = ("json-code", parts[3])
            if num_str:
                if not _SIGNED_INT_RE.match(num_str):
                    return (
                        400,
                        "text/plain; charset=utf-8",
                        "bad request: can't parse method number",
                        [],
                    )
                method_number = int(num_str)

        try:
            registered = self._resolve_method(method_number, method_name)
        except BaseException as exc:
            msg = exc.message if isinstance(exc, RpcError) else str(exc)
            return (400, "text/plain; charset=utf-8", f"bad request: {msg}", [])

        if registered.method.request_stream or registered.method.response_stream:
            return (
                400,
                "text/plain; charset=utf-8",
                f"bad request: streaming method '{registered.method.name}' requires the SkirRPC framed protocol",
                [],
            )

        try:
            if request_data[0] == "json":
                decoded_req = registered.method.request_serializer.from_json(
                    request_data[1],
                    keep_unrecognized_values=self._keep_unrecognized_values,
                )
            else:
                decoded_req = registered.method.request_serializer.from_json_code(
                    request_data[1],
                    keep_unrecognized_values=self._keep_unrecognized_values,
                    max_nesting_depth=self._max_nesting_depth,
                )
        except Exception as exc:
            return (
                400,
                "text/plain; charset=utf-8",
                f"bad request: can't parse JSON: {exc}",
                [],
            )

        self._on_call_start()
        ctx: ServerCallContext[Any] = ServerCallContext(
            method=registered.method,
            request_headers=headers_from_incoming_pairs(raw_headers),
            response_headers=Headers.builder(),
            response_trailers=Headers.builder(),
            cancelled=asyncio.Event(),
            deadline_epoch_ms=None,
            peer=peer,
            authority=header_lookup.get(":authority") or header_lookup.get("host", ""),
            protocol="simple",
            tls_peer_certificate=tls_cert,
            auth=None,
        )
        try:
            if self._auth_extractor is not None:
                maybe_auth = self._auth_extractor(ctx.request_headers, ctx)
                if inspect.isawaitable(maybe_auth):
                    maybe_auth = await maybe_auth
                ctx.auth = maybe_auth

            pipeline = self._build_interceptor_chain(
                registered, cast(ServerCallContext[AuthMeta], ctx)
            )
            has_resp = False
            resp_val: Any = None
            async for item in pipeline(_single_value_async_iter(decoded_req)):
                resp_val = item
                has_resp = True
            if not has_resp:
                raise RpcError("internal", "Unary handler produced no response")

            json_code = registered.method.response_serializer.to_json_code(
                resp_val, readable=readable_format
            )
            return (
                200,
                "application/json",
                json_code,
                headers_to_outgoing_pairs(ctx.response_headers),
            )
        except ServiceError as svc_err:
            raw = svc_err.to_raw_response()
            return (raw.status_code, raw.content_type, raw.data, [])
        except BaseException as err:
            rpc_err = self._normalize_unknown_error(
                err, registered.method, cast(ServerCallContext[AuthMeta], ctx)
            )
            extra_headers: list[tuple[str, str]] = []
            if rpc_err.detail:
                extra_headers.append(
                    ("skir-detail", encode_status_message(rpc_err.detail))
                )
            return (
                rpc_error_code_to_http_status(rpc_err.code),
                "text/plain; charset=utf-8",
                rpc_err.message,
                extra_headers,
            )
        finally:
            self._on_call_end()


# =============================================================================
# HTTP/2 Server Session State Machine (`hyper-h2`)
# =============================================================================


class _H2StreamState:
    def __init__(self, stream_id: int) -> None:
        self.stream_id = stream_id
        self.reset = False
        self.closed = False
        self.headers_sent = False
        self.paused = False
        self.unacknowledged_bytes = 0
        self.pending_chunks: list[bytes] = []
        self.inbound_ended = False
        self.on_data: Callable[[bytes], Awaitable[None]] | None = None
        self.on_end: Callable[[], Awaitable[None]] | None = None
        self.on_err: Callable[[BaseException], None] | None = None
        self.cancel_callbacks: list[Callable[[], None]] = []
        self.pump_queue: asyncio.Queue[tuple[str, Any]] = asyncio.Queue()


class _H2ServerSession(Generic[AuthMeta]):
    def __init__(
        self,
        server: RpcServer[AuthMeta],
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
    ) -> None:
        self._server = server
        self._reader = reader
        self._writer = writer
        self._peer = _extract_peer(writer)
        self._tls_cert = _extract_tls_peer_cert(writer)

        cfg = h2.config.H2Configuration(client_side=False, header_encoding=None)
        self._conn = h2.connection.H2Connection(config=cfg)
        # Allow in-flight streams to continue sending HEADERS/DATA after sending GOAWAY.
        self._conn.state_machine._transitions = dict(
            self._conn.state_machine._transitions
        )
        self._conn.state_machine._transitions[
            (ConnectionState.SERVER_OPEN, ConnectionInputs.SEND_GOAWAY)
        ] = (None, ConnectionState.SERVER_OPEN)

        self._streams: dict[int, _H2StreamState] = {}
        self._stream_tasks: set[asyncio.Task[Any]] = set()
        self._window_event = asyncio.Event()
        self._write_lock = asyncio.Lock()
        self._closed = False
        self._goaway_sent = False

    async def send_goaway(self) -> None:
        if self._closed or self._goaway_sent or self._writer.is_closing():
            return
        self._goaway_sent = True
        try:
            self._conn.close_connection(error_code=h2.errors.ErrorCodes.NO_ERROR)
            await self._flush()
        except Exception:
            pass

    def force_close(self) -> None:
        self._closed = True
        self._window_event.set()
        for st in list(self._streams.values()):
            self._mark_stream_aborted(st, RpcError("cancelled", "Connection closed"))
        try:
            self._writer.close()
        except Exception:
            pass

    async def run(self, initial_data: bytes) -> None:
        self._conn.initiate_connection()
        self._conn.update_settings(
            {
                h2.settings.SettingCodes.MAX_CONCURRENT_STREAMS: self._server._max_concurrent_streams,
                h2.settings.SettingCodes.INITIAL_WINDOW_SIZE: 1024 * 1024,
            }
        )
        self._conn.increment_flow_control_window(1024 * 1024)
        await self._flush()

        data = initial_data
        try:
            while not self._closed:
                if data:
                    try:
                        events = self._conn.receive_data(data)
                    except h2.exceptions.ProtocolError:
                        await self._flush()
                        break
                    await self._flush()
                    for ev in events:
                        await self._handle_event(ev)
                    await self._flush()
                    if self._goaway_sent and not self._streams:
                        break

                chunk = await self._reader.read(65536)
                if not chunk:
                    break
                data = chunk
        finally:
            self._closed = True
            self._window_event.set()
            for st in list(self._streams.values()):
                self._mark_stream_aborted(
                    st, RpcError("cancelled", "Peer disconnected")
                )
            for t in list(self._stream_tasks):
                if not t.done():
                    t.cancel()
            if self._stream_tasks:
                await asyncio.gather(*self._stream_tasks, return_exceptions=True)

    async def _flush(self) -> None:
        if self._writer.is_closing():
            return
        async with self._write_lock:
            if self._writer.is_closing():
                return
            out = self._conn.data_to_send()
            if out:
                self._writer.write(out)
                await self._writer.drain()

    def _mark_stream_aborted(self, st: _H2StreamState, err: BaseException) -> None:
        if st.closed:
            return
        st.reset = True
        st.closed = True
        st.pump_queue.put_nowait(("err", err))
        for cb in list(st.cancel_callbacks):
            try:
                cb()
            except Exception:
                pass
        self._window_event.set()

    async def _handle_event(self, ev: h2.events.Event) -> None:
        if isinstance(ev, h2.events.RequestReceived):
            if self._goaway_sent:
                try:
                    self._conn.reset_stream(
                        ev.stream_id, error_code=h2.errors.ErrorCodes.REFUSED_STREAM
                    )
                except Exception:
                    pass
                return
            st = _H2StreamState(ev.stream_id)
            self._streams[ev.stream_id] = st
            raw_hdrs: list[tuple[str, str]] = []
            lookup: dict[str, str] = {}
            for rk, rv in ev.headers:
                k = rk.decode("latin-1").lower()
                v = rv.decode("latin-1")
                raw_hdrs.append((k, v))
                if k in lookup and not k.startswith(":"):
                    lookup[k] = f"{lookup[k]}, {v}"
                else:
                    lookup[k] = v
            if ev.stream_ended:
                st.inbound_ended = True
                st.pump_queue.put_nowait(("end", None))
            t = asyncio.create_task(self._dispatch_stream(st, raw_hdrs, lookup))
            self._stream_tasks.add(t)
            t.add_done_callback(self._stream_tasks.discard)

        elif isinstance(ev, h2.events.DataReceived):
            st = self._streams.get(ev.stream_id)
            if st is None or st.closed:
                if ev.flow_controlled_length > 0:
                    try:
                        self._conn.acknowledge_received_data(
                            ev.flow_controlled_length, ev.stream_id
                        )
                    except Exception:
                        pass
                return
            if st.paused:
                st.unacknowledged_bytes += ev.flow_controlled_length
            elif ev.flow_controlled_length > 0:
                try:
                    self._conn.acknowledge_received_data(
                        ev.flow_controlled_length, ev.stream_id
                    )
                except Exception:
                    pass
            if ev.data:
                st.pump_queue.put_nowait(("data", bytes(ev.data)))
            if ev.stream_ended and not st.inbound_ended:
                st.inbound_ended = True
                st.pump_queue.put_nowait(("end", None))

        elif isinstance(ev, h2.events.StreamEnded):
            st = self._streams.get(ev.stream_id)
            if st is not None and not st.inbound_ended:
                st.inbound_ended = True
                st.pump_queue.put_nowait(("end", None))

        elif isinstance(ev, h2.events.StreamReset):
            st = self._streams.get(ev.stream_id)
            if st is not None:
                self._mark_stream_aborted(
                    st, RpcError("cancelled", "Client reset HTTP/2 stream")
                )

        elif isinstance(ev, h2.events.WindowUpdated):
            self._window_event.set()

        elif isinstance(ev, h2.events.ConnectionTerminated):
            self._closed = True
            self._window_event.set()

    async def _send_headers(
        self,
        st: _H2StreamState,
        headers: list[tuple[str, str]],
        *,
        end_stream: bool = False,
    ) -> None:
        if self._closed or st.reset or st.closed or self._writer.is_closing():
            return
        st.headers_sent = True
        if end_stream:
            st.closed = True
        byte_headers = [(k.encode("latin-1"), v.encode("latin-1")) for k, v in headers]
        try:
            self._conn.send_headers(st.stream_id, byte_headers, end_stream=end_stream)
            await self._flush()
        except h2.exceptions.StreamClosedError:
            st.closed = True

    async def _send_data(
        self, st: _H2StreamState, payload: bytes, *, end_stream: bool = False
    ) -> None:
        if self._closed or st.reset or st.closed or self._writer.is_closing():
            return
        view = memoryview(payload)
        offset = 0
        total = len(view)

        while offset < total:
            if self._closed or st.reset or st.closed or self._writer.is_closing():
                return
            try:
                win = self._conn.local_flow_control_window(st.stream_id)
            except h2.exceptions.StreamClosedError:
                st.closed = True
                return
            if win <= 0:
                self._window_event.clear()
                if self._closed or st.reset or st.closed:
                    return
                await self._window_event.wait()
                continue
            max_frame = self._conn.max_outbound_frame_size
            chunk_len = min(total - offset, win, max_frame)
            is_last = end_stream and (offset + chunk_len == total)
            if is_last:
                st.closed = True
            try:
                self._conn.send_data(
                    st.stream_id,
                    bytes(view[offset : offset + chunk_len]),
                    end_stream=is_last,
                )
                offset += chunk_len
                await self._flush()
            except h2.exceptions.StreamClosedError:
                st.closed = True
                return

        if total == 0 and end_stream and not st.closed:
            st.closed = True
            try:
                self._conn.send_data(st.stream_id, b"", end_stream=True)
                await self._flush()
            except h2.exceptions.StreamClosedError:
                pass

    async def _dispatch_stream(
        self,
        st: _H2StreamState,
        raw_headers: list[tuple[str, str]],
        header_lookup: dict[str, str],
    ) -> None:
        try:
            http_method = header_lookup.get(":method", "GET").upper()
            raw_path = header_lookup.get(":path", "/")
            q_idx = raw_path.find("?")
            pathname = raw_path[:q_idx] if q_idx >= 0 else raw_path
            raw_query = raw_path[q_idx + 1 :] if q_idx >= 0 else ""

            if http_method == "OPTIONS" and self._server._enable_cors:
                await self._send_headers(
                    st,
                    [(":status", "204")] + self._server._cors_header_pairs(),
                    end_stream=True,
                )
                return

            if (
                http_method == "GET"
                and self._server._enable_health_service
                and self._server._is_health_http_path(pathname)
            ):
                code, body_text = self._server._resolve_http_health(raw_query)
                await self._send_headers(
                    st,
                    [
                        (":status", str(code)),
                        ("content-type", "text/plain; charset=utf-8"),
                    ]
                    + self._server._cors_header_pairs(),
                )
                await self._send_data(st, body_text.encode("utf-8"), end_stream=True)
                return

            content_type = header_lookup.get("content-type")
            if http_method == "POST" and is_framed_content_type(content_type):
                await self._run_h2_framed_stream(
                    st, raw_headers, header_lookup, pathname
                )
                return

            if self._server._matches_base_path(pathname):
                await self._run_h2_simple_stream(
                    st, http_method, raw_query, raw_headers, header_lookup
                )
                return

            await self._send_h2_plain(st, 404, "Not Found")
        finally:
            self._streams.pop(st.stream_id, None)
            if self._goaway_sent and not self._streams:
                self._window_event.set()

    async def _send_h2_plain(self, st: _H2StreamState, status: int, text: str) -> None:
        await self._send_headers(
            st,
            [(":status", str(status)), ("content-type", "text/plain; charset=utf-8")]
            + self._server._cors_header_pairs(),
        )
        await self._send_data(st, text.encode("utf-8"), end_stream=True)

    async def _run_h2_simple_stream(
        self,
        st: _H2StreamState,
        http_method: str,
        raw_query: str,
        raw_headers: list[tuple[str, str]],
        header_lookup: dict[str, str],
    ) -> None:
        if http_method == "GET":
            try:
                req_body = _decode_percent_strict(raw_query)
            except ValueError:
                await self._send_h2_plain(
                    st, 400, "bad request: invalid query encoding"
                )
                return
        elif http_method == "POST":
            cl_str = header_lookup.get("content-length")
            if cl_str is not None:
                try:
                    if int(cl_str.strip()) > self._server._max_receive_message_bytes:
                        await self._send_h2_plain(
                            st,
                            413,
                            f"Request body exceeds maximum size ({self._server._max_receive_message_bytes} bytes)",
                        )
                        return
                except ValueError:
                    pass
            chunks: list[bytes] = []
            total = 0
            while True:
                kind, payload = await st.pump_queue.get()
                if kind == "data":
                    total += len(payload)
                    if total > self._server._max_receive_message_bytes:
                        await self._send_h2_plain(
                            st,
                            413,
                            f"Request body exceeds maximum size ({self._server._max_receive_message_bytes} bytes)",
                        )
                        return
                    chunks.append(payload)
                elif kind == "end":
                    break
                elif kind == "err":
                    return
            try:
                req_body = b"".join(chunks).decode("utf-8")
            except UnicodeDecodeError:
                await self._send_h2_plain(st, 400, "bad request: invalid UTF-8 body")
                return
        else:
            await self._send_h2_plain(st, 405, "Method Not Allowed")
            return

        code, ct, data_str, extra = await self._server._execute_simple_request(
            req_body=req_body,
            raw_headers=raw_headers,
            header_lookup=header_lookup,
            peer=self._peer,
            tls_cert=self._tls_cert,
        )
        await self._send_headers(
            st,
            [(":status", str(code)), ("content-type", ct)]
            + extra
            + self._server._cors_header_pairs(),
        )
        await self._send_data(st, data_str.encode("utf-8"), end_stream=True)

    async def _run_h2_framed_stream(
        self,
        st: _H2StreamState,
        raw_headers: list[tuple[str, str]],
        header_lookup: dict[str, str],
        pathname: str,
    ) -> None:
        authority = header_lookup.get(":authority") or header_lookup.get("host", "")

        def pause_reading() -> None:
            st.paused = True

        def resume_reading() -> None:
            if not st.paused:
                return
            st.paused = False
            if st.unacknowledged_bytes > 0 and not st.closed and not self._closed:
                ack = st.unacknowledged_bytes
                st.unacknowledged_bytes = 0
                try:
                    self._conn.acknowledge_received_data(ack, st.stream_id)
                    asyncio.create_task(self._flush())
                except Exception:
                    pass

        def set_callbacks(
            on_data: Callable[[bytes], Awaitable[None]],
            on_end: Callable[[], Awaitable[None]],
            on_err: Callable[[BaseException], None],
        ) -> None:
            st.on_data = on_data
            st.on_end = on_end
            st.on_err = on_err

        def add_peer_cancel(cb: Callable[[], None]) -> Callable[[], None]:
            if st.reset:
                cb()
                return lambda: None
            st.cancel_callbacks.append(cb)
            return lambda: (
                st.cancel_callbacks.remove(cb) if cb in st.cancel_callbacks else None
            )

        adapter = _ServerTransportAdapter(
            raw_headers=raw_headers,
            header_lookup=header_lookup,
            pathname=pathname,
            peer=self._peer,
            authority=authority,
            tls_peer_certificate=self._tls_cert,
            is_closed=lambda: self._closed or st.reset or st.closed,
            send_initial_headers=lambda extra: self._send_headers(
                st, [(":status", "200")] + extra
            ),
            write_frame=lambda frame: self._send_data(st, frame, end_stream=False),
            end=lambda: self._send_data(st, b"", end_stream=True),
            set_inbound_callbacks=set_callbacks,
            pause_reading=pause_reading,
            resume_reading=resume_reading,
            on_peer_cancel=add_peer_cancel,
        )

        async def pump_inbound() -> None:
            while True:
                kind, val = await st.pump_queue.get()
                if kind == "data":
                    if st.on_data is not None:
                        await st.on_data(val)
                elif kind == "end":
                    if st.on_end is not None:
                        await st.on_end()
                    return
                elif kind == "err":
                    if st.on_err is not None:
                        st.on_err(val)
                    return

        call_task = asyncio.create_task(self._server._execute_framed_call(adapter))
        pump_task = asyncio.create_task(pump_inbound())
        try:
            await call_task
        finally:
            if not pump_task.done():
                pump_task.cancel()
                await asyncio.gather(pump_task, return_exceptions=True)


# =============================================================================
# Standalone Utility Functions
# =============================================================================


def _normalize_base_path(raw: str | None) -> str:
    if not raw or raw == "/":
        return "/"
    p = raw.strip()
    if not p.startswith("/"):
        p = "/" + p
    while len(p) > 1 and p.endswith("/"):
        p = p[:-1]
    return p


def _get_studio_html(studio_app_js_url: str) -> str:
    escaped_url = html.escape(studio_app_js_url, quote=True)
    icon_href = (
        "data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 "
        "viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>"
    )
    return f"""<!DOCTYPE html>
<html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="{icon_href}">
    <script src="{escaped_url}"></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>
"""


def _inspect_handler_arity(
    handler: Callable[..., Any], *, min_args: int, max_args: int
) -> int:
    sig = inspect.Signature.from_callable(handler)
    positional = 0
    has_varargs = False
    for param in sig.parameters.values():
        if param.kind in (
            inspect.Parameter.POSITIONAL_ONLY,
            inspect.Parameter.POSITIONAL_OR_KEYWORD,
        ):
            positional += 1
        elif param.kind == inspect.Parameter.VAR_POSITIONAL:
            has_varargs = True
    if has_varargs:
        return max_args
    if positional < min_args or positional > max_args:
        raise ValueError(
            f"Method handler must accept between {min_args} and {max_args} positional parameters, got {positional}"
        )
    return positional


T_Req = TypeVar("T_Req")


async def _take_single_request(
    requests: AsyncIterable[T_Req], method_name: str
) -> T_Req:
    aiter = requests.__aiter__()
    try:
        first = await aiter.__anext__()
    except StopAsyncIteration as exc:
        raise RpcError(
            "invalid_argument",
            f"Missing request message for method '{method_name}'",
        ) from exc
    try:
        await aiter.__anext__()
        raise RpcError(
            "invalid_argument",
            f"Method '{method_name}' expects a single request message, received multiple",
        )
    except StopAsyncIteration:
        return first


async def _single_value_async_iter(val: T_Req) -> AsyncIterator[T_Req]:
    yield val


async def _to_async_iterator(
    source: Union[AsyncIterable[T_Req], Iterable[T_Req]],
) -> AsyncIterator[T_Req]:
    if hasattr(source, "__aiter__"):
        async for item in cast(AsyncIterable[T_Req], source):
            yield item
    else:
        for item in cast(Iterable[T_Req], source):
            yield item


def _extract_peer(writer: asyncio.StreamWriter) -> str:
    peername = writer.get_extra_info("peername")
    if isinstance(peername, tuple) and len(peername) >= 2:
        return f"{peername[0]}:{peername[1]}"
    return str(peername) if peername else "unknown"


def _extract_tls_peer_cert(
    writer: asyncio.StreamWriter,
) -> dict[str, Any] | bytes | None:
    ssl_obj: ssl.SSLObject | None = writer.get_extra_info("ssl_object")
    if ssl_obj is None:
        return None
    try:
        cert = ssl_obj.getpeercert(binary_form=False)
        if cert:
            return cert
        raw = ssl_obj.getpeercert(binary_form=True)
        return raw if raw else None
    except Exception:
        return None


def _decode_percent_strict(raw: str) -> str:
    # Verify any `%XX` sequences are valid UTF-8 just like JS decodeURIComponent.
    return unquote(raw, errors="strict")


_HTTP_REASON: Final[dict[int, str]] = {
    200: "OK",
    204: "No Content",
    400: "Bad Request",
    401: "Unauthorized",
    403: "Forbidden",
    404: "Not Found",
    405: "Method Not Allowed",
    408: "Request Timeout",
    409: "Conflict",
    412: "Precondition Failed",
    413: "Payload Too Large",
    429: "Too Many Requests",
    431: "Request Header Fields Too Large",
    499: "Client Closed Request",
    500: "Internal Server Error",
    501: "Not Implemented",
    503: "Service Unavailable",
    504: "Gateway Timeout",
}


async def _write_h1_simple_response(
    writer: asyncio.StreamWriter,
    status_code: int,
    content_type: str,
    body: bytes,
    extra_headers: list[tuple[str, str]],
    *,
    keep_alive: bool,
) -> None:
    if writer.is_closing():
        return
    reason = _HTTP_REASON.get(status_code, "Response")
    conn_val = "keep-alive" if keep_alive else "close"
    lines = [
        f"HTTP/1.1 {status_code} {reason}",
        f"content-type: {content_type}",
        f"content-length: {len(body)}",
        f"connection: {conn_val}",
    ]
    for k, v in extra_headers:
        lines.append(f"{k}: {v}")
    lines.append("\r\n")
    writer.write("\r\n".join(lines).encode("latin-1") + body)
    await writer.drain()


async def _iter_h1_body_chunks(
    reader: asyncio.StreamReader,
    buf: bytearray,
    *,
    is_chunked: bool,
    content_length: int | None,
    max_bytes: int | None = None,
) -> AsyncIterator[bytes]:
    total_yielded = 0
    if is_chunked:
        while True:
            crlf = buf.find(b"\r\n")
            while crlf < 0:
                if len(buf) > 4096:
                    raise RpcError(
                        "invalid_argument", "Malformed chunk size line in HTTP/1.1 body"
                    )
                more = await reader.read(65536)
                if not more:
                    raise RpcError(
                        "invalid_argument", "Truncated chunked HTTP/1.1 body"
                    )
                buf.extend(more)
                crlf = buf.find(b"\r\n")
            size_line = bytes(buf[:crlf]).decode("latin-1").split(";", 1)[0].strip()
            del buf[: crlf + 2]
            try:
                chunk_size = int(size_line, 16)
                if chunk_size < 0:
                    raise ValueError("negative chunk size")
            except ValueError as exc:
                raise RpcError(
                    "invalid_argument", "Malformed chunk size in HTTP/1.1 body"
                ) from exc

            if chunk_size == 0:
                # Consume trailing headers + final CRLF (usually just `\r\n`).
                while True:
                    if buf.startswith(b"\r\n"):
                        del buf[:2]
                        return
                    end_trl = buf.find(b"\r\n\r\n")
                    if end_trl >= 0:
                        del buf[: end_trl + 4]
                        return
                    more = await reader.read(65536)
                    if not more:
                        return
                    buf.extend(more)

            if max_bytes is not None and total_yielded + chunk_size > max_bytes:
                raise RpcError(
                    "resource_exhausted",
                    f"Request body exceeds maximum ({max_bytes} bytes)",
                )

            needed = chunk_size + 2
            while len(buf) < needed:
                more = await reader.read(65536)
                if not more:
                    raise RpcError(
                        "invalid_argument", "Truncated HTTP/1.1 chunk payload"
                    )
                buf.extend(more)
            payload = bytes(buf[:chunk_size])
            if buf[chunk_size : chunk_size + 2] != b"\r\n":
                raise RpcError("invalid_argument", "Missing CRLF after HTTP/1.1 chunk")
            del buf[:needed]
            total_yielded += chunk_size
            yield payload
        return

    remaining = content_length or 0
    while remaining > 0:
        if buf:
            take = min(len(buf), remaining)
            out = bytes(buf[:take])
            del buf[:take]
            remaining -= take
            total_yielded += take
            yield out
        else:
            more = await reader.read(min(65536, remaining))
            if not more:
                raise RpcError("invalid_argument", "Truncated HTTP/1.1 request body")
            remaining -= len(more)
            total_yielded += len(more)
            yield more


async def _read_full_h1_body(
    reader: asyncio.StreamReader,
    buf: bytearray,
    *,
    is_chunked: bool,
    content_length: int | None,
    max_bytes: int,
) -> bytes:
    if content_length is not None and content_length > max_bytes:
        raise RpcError(
            "resource_exhausted",
            f"Request body ({content_length} bytes) exceeds maximum ({max_bytes} bytes)",
        )
    parts: list[bytes] = []
    total = 0
    async for chunk in _iter_h1_body_chunks(
        reader,
        buf,
        is_chunked=is_chunked,
        content_length=content_length,
        max_bytes=max_bytes,
    ):
        total += len(chunk)
        if total > max_bytes:
            raise RpcError(
                "resource_exhausted",
                f"Request body exceeds maximum ({max_bytes} bytes)",
            )
        parts.append(chunk)
    return b"".join(parts)


async def _drain_h1_request_body(
    reader: asyncio.StreamReader,
    buf: bytearray,
    is_chunked: bool,
    content_length: int | None,
) -> None:
    try:
        async for _ in _iter_h1_body_chunks(
            reader, buf, is_chunked=is_chunked, content_length=content_length
        ):
            pass
    except Exception:
        pass
