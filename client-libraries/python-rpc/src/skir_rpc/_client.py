import asyncio
import inspect
import os
import random
import socket
import ssl
import time
from collections.abc import (
    AsyncIterable,
    AsyncIterator,
    Awaitable,
    Callable,
    Coroutine,
    Iterable,
    Sequence,
)
from dataclasses import dataclass, field, replace
from typing import Any, Final, Literal, TypeVar, Union, cast, overload
from urllib.parse import quote, urlsplit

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
    HeadersInit,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
)
from skir._impl.headers import merge_headers, override_headers, to_headers
from skir._impl.rpc_error import http_status_to_rpc_error_code

from skir_rpc._compression import IDENTITY_CODEC, CompressionCodec, CompressionRegistry
from skir_rpc._framing import (
    CONTENT_TYPE_SKIR,
    DEFAULT_MAX_MESSAGE_BYTES,
    DEFAULT_MIN_COMPRESSION_BYTES,
    AsyncPushQueue,
    EndStreamEnvelope,
    FrameDecoder,
    deserialize_message,
    encode_envelope_frame,
    serialize_message,
)
from skir_rpc._headers import headers_from_incoming_pairs, headers_to_outgoing_pairs
from skir_rpc._health import HealthCheckMethod, HealthWatchMethod, ServingStatus
from skir_rpc._status import (
    attach_packed_error_details,
    decode_error_details_base64,
    decode_status_message,
    parse_rpc_status_code,
)
from skir_rpc._timeout import (
    DeadlineInput,
    format_timeout_header,
    resolve_effective_deadline_ms,
)
from skir_rpc._tls import TlsClientOptions, build_client_ssl_context
from skir_rpc._types import (
    BidiDuplexCall,
    CallOptions,
    ClientInterceptCall,
    ClientInterceptor,
    ClientWritableCall,
    InterceptedClientStream,
    RetryPolicy,
    ServerCallContext,
    ServerStreamingCall,
    collect_single_response,
    execute_client_call_pipeline,
)

Req = TypeVar("Req")
Res = TypeVar("Res")

_DEFAULT_DNS_REFRESH_SECS: Final[float] = 30.0
_DEFAULT_MAX_SESSIONS_PER_ENDPOINT: Final[int] = 4


@dataclass(frozen=True)
class DnsRecord:
    """Resolved address entry returned by ``dns_lookup`` for ``dns:///`` and
    ``dns+https:///`` targets.
    """

    address: str
    """Resolved IPv4/IPv6 literal or hostname."""

    family: int = socket.AF_INET
    """Socket address family (e.g. ``socket.AF_INET`` or ``socket.AF_INET6``)."""

    port: int | None = None
    """Optional per-record port override (e.g. from SRV records or custom service discovery)."""


@dataclass(frozen=True)
class _ParsedEndpoint:
    origin: str
    base_path: str
    is_secure: bool
    hostname: str
    port: int
    authority: str


@dataclass(eq=False)
class _PendingDial:
    future: asyncio.Future["_H2ClientSession"]
    reserved_slots: int = 1


@dataclass
class _EndpointSubchannel:
    endpoint: _ParsedEndpoint
    connections: list["_H2ClientSession"] = field(default_factory=list)
    pending_dials: set[_PendingDial] = field(default_factory=set)
    slot_waiters: list[asyncio.Future[None]] = field(default_factory=list)
    known_max_streams: int = 100
    evicted: bool = False


@dataclass(frozen=True)
class _AcquiredStreamSlot:
    session: "_H2ClientSession"
    endpoint: _ParsedEndpoint
    release: Callable[[], None]


class StreamingRpcClient:
    """Multiplexed ``asyncio`` HTTP/2 SkirRPC client supporting all 4 RPC modes
    (unary, response-streaming, request-streaming, and full-duplex bidirectional
    streaming), session pooling, ``dns:///`` load balancing, ``wait_for_ready``,
    ``PING`` keepalives, deadlines, retries, ``gzip``/``deflate``/``br``
    compression, mTLS, and interceptors.

    Compatible with HTTP/2 SkirRPC services (:class:`RpcServer`).
    """

    def __init__(
        self,
        target: Union[str, Sequence[str]],
        *,
        headers: Union[
            HeadersInit,
            Callable[[], Union[HeadersInit, Awaitable[HeadersInit]]],
            Callable[[AnyMethod[Any, Any]], Union[HeadersInit, Awaitable[HeadersInit]]],
        ] = None,
        default_timeout_secs: float | None = None,
        request_compression: str | None = None,
        min_compression_bytes: int = DEFAULT_MIN_COMPRESSION_BYTES,
        compression_codecs: Sequence[CompressionCodec] = (),
        keep_unrecognized_values: bool = True,
        tls: TlsClientOptions | None = None,
        max_receive_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
        max_send_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
        stream_high_water_mark: int = 16,
        interceptors: Sequence[ClientInterceptor] = (),
        retry_policy: RetryPolicy | None = None,
        load_balancing_policy: Literal["pick_first", "round_robin"] = "round_robin",
        max_sessions_per_endpoint: int = _DEFAULT_MAX_SESSIONS_PER_ENDPOINT,
        wait_for_ready: bool = False,
        dns_refresh_interval_secs: float = _DEFAULT_DNS_REFRESH_SECS,
        dns_lookup: (
            Callable[[str], Union[Sequence[DnsRecord], Awaitable[Sequence[DnsRecord]]]]
            | None
        ) = None,
        keepalive_interval_secs: float | None = None,
        keepalive_timeout_secs: float = 5.0,
    ) -> None:
        """Initializes a :class:`StreamingRpcClient`.

        Args:
            target: Single ``http://`` or ``https://`` endpoint URL, a sequence
                of static endpoint URLs, or a ``dns:///host:port/path`` /
                ``dns+https:///host:port/path`` dynamic discovery URI.
            headers: Default HTTP headers (or sync/async provider, e.g. OAuth
                bearer token refresh) attached to every outgoing RPC.
            default_timeout_secs: Default per-call timeout in seconds if not
                overridden in :class:`CallOptions`.
            request_compression: Request payload compression (``"gzip"``,
                ``"deflate"``, ``"br"``, ``"identity"``, or ``None``). Defaults
                to ``"identity"``.
            min_compression_bytes: Minimum bytes before compressing a request
                message. Defaults to ``256``.
            compression_codecs: Custom :class:`CompressionCodec` implementations
                to register alongside ``gzip``, ``deflate``, and optional ``br``.
            keep_unrecognized_values: Whether to retain unrecognized schema
                fields/variants in responses. Defaults to ``True``.
            tls: TLS / mTLS options (:class:`TlsClientOptions`) when connecting
                to ``https://`` or ``dns+https:///`` endpoints.
            max_receive_message_bytes: Maximum inbound uncompressed response
                message size in bytes. Defaults to 4 MiB.
            max_send_message_bytes: Maximum outbound uncompressed request
                message size in bytes. Defaults to 4 MiB.
            stream_high_water_mark: Inbound stream message buffer high-water
                mark before applying HTTP/2 flow-control backpressure. Defaults
                to ``16``.
            interceptors: Client interceptors executed in registration order
                around every RPC.
            retry_policy: Default unary :class:`RetryPolicy`. Disabled unless
                configured.
            load_balancing_policy: Load-balancing policy when multiple endpoints
                (or ``dns:///``) are configured (``"round_robin"`` or
                ``"pick_first"``). Defaults to ``"round_robin"``.
            max_sessions_per_endpoint: Maximum HTTP/2 sessions opened to a
                single endpoint when active streams reach the server's
                ``MAX_CONCURRENT_STREAMS`` limit. Defaults to ``4``.
            wait_for_ready: When ``True``, RPC calls made while the server is
                temporarily unreachable wait and retry connection establishment
                with backoff until connected, the call ``deadline`` expires, or
                ``cancel_event`` cancels the call. Defaults to ``False`` (fail
                fast with ``"unavailable"``).
            dns_refresh_interval_secs: Periodic background re-resolution
                interval in seconds for ``dns:///`` and ``dns+https:///``
                targets. Defaults to ``30.0`` (``<= 0`` disables periodic
                refresh).
            dns_lookup: Optional custom DNS / service-discovery resolver
                function for ``dns:///`` and ``dns+https:///`` targets.
            keepalive_interval_secs: Interval in seconds between HTTP/2 ``PING``
                keepalive frames on idle/active sessions. Disabled if ``None``.
            keepalive_timeout_secs: Timeout in seconds waiting for an HTTP/2
                ``PING`` ACK before closing a dead session. Defaults to ``5.0``.
        """
        self._default_headers = headers
        self._default_timeout_secs = default_timeout_secs
        self._request_compression = request_compression
        self._min_compression_bytes = min_compression_bytes
        self._compression_registry = CompressionRegistry(compression_codecs)
        self._keep_unrecognized_values = keep_unrecognized_values
        self._tls = tls
        self._max_receive_message_bytes = max_receive_message_bytes
        self._max_send_message_bytes = max_send_message_bytes
        self._stream_high_water_mark = max(1, stream_high_water_mark)
        self._interceptors: list[ClientInterceptor] = list(interceptors)
        self._retry_policy = retry_policy
        self._lb_policy = load_balancing_policy
        self._max_sessions_per_endpoint = max(1, max_sessions_per_endpoint)
        self._wait_for_ready = wait_for_ready
        self._dns_refresh_interval_secs = dns_refresh_interval_secs
        self._dns_lookup = dns_lookup
        self._keepalive_interval_secs = keepalive_interval_secs
        self._keepalive_timeout_secs = keepalive_timeout_secs

        self._subchannels_by_origin: dict[str, _EndpointSubchannel] = {}
        self._subchannels: list[_EndpointSubchannel] | None = None
        self._resolving_dns: asyncio.Task[list[_EndpointSubchannel]] | None = None
        self._dns_refresh_task: asyncio.Task[None] | None = None
        self._dns_debounce_handle: asyncio.TimerHandle | None = None
        self._rr_cursor = 0
        self._closed = False

        if isinstance(target, str) and (
            target.startswith("dns://") or target.startswith("dns+https://")
        ):
            self._is_dns_target = True
            is_https = target.startswith("dns+https://")
            if is_https:
                rest = target[len("dns+https://") :].lstrip("/")
                normalized = f"https://{rest}"
            else:
                rest = target[len("dns://") :].lstrip("/")
                normalized = f"http://{rest}"
            self._dns_template: tuple[_ParsedEndpoint, bool] | None = (
                _parse_endpoint_url(normalized),
                is_https,
            )
        elif isinstance(target, str):
            self._is_dns_target = False
            self._dns_template = None
            ep = _parse_endpoint_url(target)
            sc = _EndpointSubchannel(endpoint=ep)
            self._subchannels_by_origin[ep.origin] = sc
            self._subchannels = [sc]
        else:
            self._is_dns_target = False
            self._dns_template = None
            if len(target) == 0:
                raise ValueError(
                    "StreamingRpcClient endpoints sequence must not be empty"
                )
            sc_list: list[_EndpointSubchannel] = []
            for raw_url in target:
                ep = _parse_endpoint_url(raw_url)
                sc = self._subchannels_by_origin.get(ep.origin)
                if sc is None:
                    sc = _EndpointSubchannel(endpoint=ep)
                    self._subchannels_by_origin[ep.origin] = sc
                sc_list.append(sc)
            self._subchannels = sc_list

    @property
    def active_session_count(self) -> int:
        """Number of currently open and healthy HTTP/2 sessions across all endpoints."""
        count = 0
        for sc in self._subchannels_by_origin.values():
            for conn in sc.connections:
                if conn.is_healthy:
                    count += 1
        return count

    def use(self, interceptor: ClientInterceptor) -> "StreamingRpcClient":
        """Appends a client interceptor to this client."""
        self._interceptors.append(interceptor)
        return self

    async def connect(self) -> None:
        """Pre-establishes HTTP/2 session(s) to the configured endpoint(s)."""
        entries = await self._ensure_subchannels()
        if not entries:
            return
        if self._lb_policy == "pick_first":
            slot = await self._acquire_slot_on_subchannel(entries[0], None)
            slot.release()
        else:

            async def dial_one(sc: _EndpointSubchannel) -> None:
                slot = await self._acquire_slot_on_subchannel(sc, None)
                slot.release()

            await asyncio.gather(*(dial_one(sc) for sc in entries))

    async def refresh_dns(self) -> None:
        """Triggers an immediate DNS re-resolution when configured with a `dns://` target."""
        if not self._is_dns_target or self._closed:
            return
        await self._perform_dns_refresh()

    async def close(self) -> None:
        """Closes all pooled HTTP/2 sessions, stops background DNS/keepalive tasks, and releases resources."""
        if self._closed:
            return
        self._closed = True

        if self._dns_debounce_handle is not None:
            self._dns_debounce_handle.cancel()
            self._dns_debounce_handle = None

        if self._dns_refresh_task is not None:
            self._dns_refresh_task.cancel()
            await asyncio.gather(self._dns_refresh_task, return_exceptions=True)
            self._dns_refresh_task = None

        all_scs = list(self._subchannels_by_origin.values())
        self._subchannels_by_origin.clear()
        self._subchannels = []

        await asyncio.gather(
            *(self._close_subchannel(sc, destroy_immediately=True) for sc in all_scs),
            return_exceptions=True,
        )

    async def aclose(self) -> None:
        """Alias for `await close()`."""
        await self.close()

    async def __aenter__(self) -> "StreamingRpcClient":
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        await self.close()

    # =========================================================================
    # Built-in Health Helpers
    # =========================================================================

    async def check_health(
        self,
        service: str = "",
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        wait_for_ready: bool | None = None,
    ) -> ServingStatus:
        """Invokes the built-in `skir.health.Check` RPC."""
        merged = _merge_call_options(
            options,
            headers=headers,
            timeout_secs=timeout_secs,
            deadline=deadline,
            cancel_event=cancel_event,
            parent_context=parent_context,
            wait_for_ready=wait_for_ready,
        )
        res = await self.invoke_remote(HealthCheckMethod, service, merged)
        return cast(ServingStatus, res)

    def watch_health(
        self,
        service: str = "",
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        wait_for_ready: bool | None = None,
    ) -> ServerStreamingCall[ServingStatus]:
        """Subscribes to real-time health status changes via `skir.health.Watch`."""
        merged = _merge_call_options(
            options,
            headers=headers,
            timeout_secs=timeout_secs,
            deadline=deadline,
            cancel_event=cancel_event,
            parent_context=parent_context,
            wait_for_ready=wait_for_ready,
        )
        return cast(
            ServerStreamingCall[ServingStatus],
            self.invoke_remote(HealthWatchMethod, service, merged),
        )

    # =========================================================================
    # RPC Invocation Methods (`invoke_remote` & `open_stream`)
    # =========================================================================

    @overload
    def invoke_remote(
        self,
        method: Method[Req, Res],
        request: Req,
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        retry: Union[RetryPolicy, bool, None] = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> Coroutine[Any, Any, Res]: ...

    @overload
    def invoke_remote(
        self,
        method: ResponseStreamingMethod[Req, Res],
        request: Req,
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        retry: Union[RetryPolicy, bool, None] = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> ServerStreamingCall[Res]: ...

    @overload
    def invoke_remote(
        self,
        method: RequestStreamingMethod[Req, Res],
        requests: Union[AsyncIterable[Req], Iterable[Req]],
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        retry: Union[RetryPolicy, bool, None] = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> Coroutine[Any, Any, Res]: ...

    @overload
    def invoke_remote(
        self,
        method: BidiStreamingMethod[Req, Res],
        requests: Union[AsyncIterable[Req], Iterable[Req]],
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        retry: Union[RetryPolicy, bool, None] = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> ServerStreamingCall[Res]: ...

    def invoke_remote(
        self,
        method: AnyMethod[Any, Any],
        request_or_requests: Any,
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        retry: Union[RetryPolicy, bool, None] = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> Any:
        """Invokes an RPC method (unary, response-streaming, request-streaming,
        or bidirectional-streaming), inferring request and response types from
        the method descriptor.
        """
        merged_opts = _merge_call_options(
            options,
            headers=headers,
            timeout_secs=timeout_secs,
            deadline=deadline,
            cancel_event=cancel_event,
            parent_context=parent_context,
            request_compression=request_compression,
            wait_for_ready=wait_for_ready,
            retry=retry,
            on_headers=on_headers,
            on_trailers=on_trailers,
        )
        if method.request_stream and method.response_stream:
            return ServerStreamingCall(
                lambda: self._start_pipeline_sync(
                    method, _to_async_iterable(request_or_requests), merged_opts
                )
            )
        if method.request_stream:
            return self._invoke_request_stream(
                cast(RequestStreamingMethod[Any, Any], method),
                request_or_requests,
                merged_opts,
            )
        if method.response_stream:
            return ServerStreamingCall(
                lambda: self._start_pipeline_sync(
                    method, _single_item_async_iter(request_or_requests), merged_opts
                )
            )
        return self._invoke_unary_with_retry(
            cast(Method[Any, Any], method),
            request_or_requests,
            merged_opts,
        )

    @overload
    def open_stream(
        self,
        method: RequestStreamingMethod[Req, Res],
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> ClientWritableCall[Req, Res]: ...

    @overload
    def open_stream(
        self,
        method: BidiStreamingMethod[Req, Res],
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> BidiDuplexCall[Req, Res]: ...

    def open_stream(
        self,
        method: Union[RequestStreamingMethod[Any, Any], BidiStreamingMethod[Any, Any]],
        options: CallOptions | None = None,
        *,
        headers: HeadersInit = None,
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        cancel_event: asyncio.Event | None = None,
        parent_context: ServerCallContext[Any] | None = None,
        request_compression: str | None = None,
        wait_for_ready: bool | None = None,
        on_headers: Callable[[Headers], None] | None = None,
        on_trailers: Callable[[Headers], None] | None = None,
    ) -> Any:
        """Opens an imperative push-based stream (``await call.write(msg)``,
        ``call.end()``) for a request-streaming (:class:`ClientWritableCall`) or
        bidirectional-streaming (:class:`BidiDuplexCall`) method.
        """
        if not method.request_stream:
            raise TypeError(
                f"open_stream requires a request-streaming or bidi-streaming method, got '{method.name}'"
            )
        merged_opts = _merge_call_options(
            options,
            headers=headers,
            timeout_secs=timeout_secs,
            deadline=deadline,
            cancel_event=cancel_event,
            parent_context=parent_context,
            request_compression=request_compression,
            wait_for_ready=wait_for_ready,
            on_headers=on_headers,
            on_trailers=on_trailers,
        )
        write_cancel = _combine_cancel_events(
            merged_opts.cancel_event,
            (
                merged_opts.parent_context.cancelled
                if merged_opts.parent_context
                else None
            ),
        )
        outbound_queue: AsyncPushQueue[Any] = AsyncPushQueue(
            high_water_mark=self._stream_high_water_mark
        )

        if method.response_stream:

            def start_bidi() -> InterceptedClientStream[Any]:
                inner = self._start_pipeline_sync(method, outbound_queue, merged_opts)

                def cancel_both(reason: str | None = None) -> None:
                    outbound_queue.abort(
                        RpcError("cancelled", reason or "Client cancelled stream")
                    )
                    inner.cancel(reason)

                return InterceptedClientStream(
                    responses=inner.responses,
                    headers=inner.headers,
                    trailers=inner.trailers,
                    cancel=cancel_both,
                )

            return BidiDuplexCall(
                write_fn=lambda msg: outbound_queue.push_async(msg, write_cancel),
                end_fn=outbound_queue.close,
                start_fn=start_bidi,
            )

        inner_stream = self._start_pipeline_sync(method, outbound_queue, merged_opts)
        response_task = asyncio.create_task(
            collect_single_response(inner_stream.responses, method.name)
        )
        response_task.add_done_callback(
            lambda t: t.exception() if not t.cancelled() else None
        )

        def cancel_req_stream(reason: str | None = None) -> None:
            outbound_queue.abort(
                RpcError("cancelled", reason or "Client cancelled stream")
            )
            inner_stream.cancel(reason)

        return ClientWritableCall(
            write_fn=lambda msg: outbound_queue.push_async(msg, write_cancel),
            end_fn=outbound_queue.close,
            response_fut=response_task,
            headers_fut=inner_stream.headers,
            trailers_fut=inner_stream.trailers,
            cancel_fn=cancel_req_stream,
        )

    # =========================================================================
    # Unary Retries, Pipeline Construction, & HTTP/2 Transport
    # =========================================================================

    async def _invoke_request_stream(
        self,
        method: RequestStreamingMethod[Req, Res],
        requests: Union[AsyncIterable[Req], Iterable[Req]],
        options: CallOptions,
    ) -> Res:
        stream = await self._start_pipeline_async(
            method, _to_async_iterable(requests), options
        )
        return await collect_single_response(stream.responses, method.name)

    async def _invoke_unary_with_retry(
        self,
        method: Method[Req, Res],
        request: Req,
        options: CallOptions,
    ) -> Res:
        policy: RetryPolicy | None = None
        if options.retry is False:
            policy = None
        elif isinstance(options.retry, RetryPolicy):
            policy = options.retry
        elif options.retry is True:
            policy = self._retry_policy or RetryPolicy()
        else:
            policy = self._retry_policy

        max_attempts = max(1, policy.max_attempts) if policy is not None else 1
        retryable_codes = (
            set(policy.retryable_status_codes) if policy is not None else set()
        )
        backoff_secs = policy.initial_backoff_secs if policy is not None else 0.1

        overall_deadline_ms = resolve_effective_deadline_ms(
            timeout_secs=options.timeout_secs,
            deadline=options.deadline,
            parent_deadline_epoch_ms=(
                options.parent_context.deadline_epoch_ms
                if options.parent_context is not None
                else None
            ),
            default_timeout_secs=self._default_timeout_secs,
        )
        combined_cancel = _combine_cancel_events(
            options.cancel_event,
            options.parent_context.cancelled if options.parent_context else None,
        )

        attempt_opts = (
            replace(
                options,
                timeout_secs=None,
                deadline=overall_deadline_ms / 1000.0,
            )
            if overall_deadline_ms is not None
            else options
        )

        for attempt in range(1, max_attempts + 1):
            if self._closed:
                raise RpcError("failed_precondition", "StreamingRpcClient is closed")
            if combined_cancel is not None and combined_cancel.is_set():
                raise RpcError("cancelled", "Call cancelled")
            try:
                stream = await self._start_pipeline_async(
                    method, _single_item_async_iter(request), attempt_opts
                )
                return await collect_single_response(stream.responses, method.name)
            except RpcError as err:
                is_last = attempt >= max_attempts
                can_retry = (
                    not is_last
                    and policy is not None
                    and err.code in retryable_codes
                    and not (combined_cancel is not None and combined_cancel.is_set())
                )
                if not can_retry:
                    raise
                assert policy is not None
                jitter = (
                    1.0 + ((random.random() * 2.0 - 1.0) * policy.jitter_ratio)
                    if policy.jitter_ratio > 0
                    else 1.0
                )
                sleep_secs = max(0.001, backoff_secs * jitter)
                if overall_deadline_ms is not None:
                    rem_secs = (overall_deadline_ms - (time.time() * 1000.0)) / 1000.0
                    if rem_secs <= 0 or sleep_secs >= rem_secs:
                        raise RpcError(
                            "deadline_exceeded",
                            "Deadline exceeded during retry backoff",
                            cause=err,
                        ) from err
                await _sleep_with_cancel(sleep_secs, combined_cancel)
                backoff_secs = min(
                    policy.max_backoff_secs,
                    backoff_secs * policy.backoff_multiplier,
                )

        raise RpcError("internal", "Unreachable retry state")

    def _invoke_header_provider(
        self, method: AnyMethod[Any, Any]
    ) -> Union[HeadersInit, Awaitable[HeadersInit]]:
        provider = self._default_headers
        assert callable(provider)
        try:
            sig = inspect.signature(provider)
            params = [
                p
                for p in sig.parameters.values()
                if p.kind
                in (
                    inspect.Parameter.POSITIONAL_ONLY,
                    inspect.Parameter.POSITIONAL_OR_KEYWORD,
                )
            ]
            has_varargs = any(
                p.kind == inspect.Parameter.VAR_POSITIONAL
                for p in sig.parameters.values()
            )
            takes_method = has_varargs or len(params) >= 1
        except (TypeError, ValueError):
            takes_method = False
        if takes_method:
            return cast(Any, provider)(method)
        return cast(Any, provider)()

    async def _resolve_initial_headers(
        self, call_headers: HeadersInit, method: AnyMethod[Any, Any] | None = None
    ) -> Headers:
        base_init: HeadersInit = None
        if callable(self._default_headers):
            maybe = (
                self._invoke_header_provider(method)
                if method is not None
                else cast(Any, self._default_headers)()
            )
            base_init = await maybe if inspect.isawaitable(maybe) else maybe
        else:
            base_init = self._default_headers
        base = to_headers(base_init)
        return override_headers(base, call_headers)

    def _build_intercept_call(
        self,
        method: AnyMethod[Any, Any],
        resolved_headers: Headers,
        options: CallOptions,
    ) -> ClientInterceptCall:
        deadline_ms = resolve_effective_deadline_ms(
            timeout_secs=options.timeout_secs,
            deadline=options.deadline,
            parent_deadline_epoch_ms=(
                options.parent_context.deadline_epoch_ms
                if options.parent_context is not None
                else None
            ),
            default_timeout_secs=self._default_timeout_secs,
        )
        cancel_ev = (
            _combine_cancel_events(
                options.cancel_event,
                options.parent_context.cancelled if options.parent_context else None,
            )
            or asyncio.Event()
        )
        return ClientInterceptCall(
            method=method,
            headers=resolved_headers,
            deadline_epoch_ms=deadline_ms,
            cancel_event=cancel_ev,
            options=options,
        )

    async def _start_pipeline_async(
        self,
        method: AnyMethod[Any, Any],
        requests: AsyncIterable[Any],
        options: CallOptions,
    ) -> InterceptedClientStream[Any]:
        if self._closed:
            raise RpcError("failed_precondition", "StreamingRpcClient is closed")
        hdrs = await self._resolve_initial_headers(options.headers)
        initial_call = self._build_intercept_call(method, hdrs, options)
        return execute_client_call_pipeline(
            initial_call=initial_call,
            requests=requests,
            interceptors=self._interceptors,
            transport=self._invoke_h2_transport,
        )

    def _start_pipeline_sync(
        self,
        method: AnyMethod[Any, Any],
        requests: AsyncIterable[Any],
        options: CallOptions,
    ) -> InterceptedClientStream[Any]:
        if self._closed:
            return _failed_client_stream(
                RpcError("failed_precondition", "StreamingRpcClient is closed")
            )
        if callable(self._default_headers):
            maybe = self._invoke_header_provider(method)
            if inspect.isawaitable(maybe):
                return self._start_pipeline_deferred_async(
                    method, requests, options, cast(Awaitable[HeadersInit], maybe)
                )
            resolved = override_headers(
                to_headers(cast(HeadersInit, maybe)), options.headers
            )
        else:
            resolved = override_headers(
                to_headers(self._default_headers), options.headers
            )

        initial_call = self._build_intercept_call(method, resolved, options)
        return execute_client_call_pipeline(
            initial_call=initial_call,
            requests=requests,
            interceptors=self._interceptors,
            transport=self._invoke_h2_transport,
        )

    def _start_pipeline_deferred_async(
        self,
        method: AnyMethod[Any, Any],
        requests: AsyncIterable[Any],
        options: CallOptions,
        pending_headers: Awaitable[HeadersInit],
    ) -> InterceptedClientStream[Any]:
        loop = asyncio.get_running_loop()
        headers_fut: asyncio.Future[Headers] = loop.create_future()
        trailers_fut: asyncio.Future[Headers] = loop.create_future()
        headers_fut.add_done_callback(
            lambda f: f.exception() if not f.cancelled() else None
        )
        trailers_fut.add_done_callback(
            lambda f: f.exception() if not f.cancelled() else None
        )

        queue: AsyncPushQueue[Any] = AsyncPushQueue(
            high_water_mark=self._stream_high_water_mark
        )
        inner_holder: list[InterceptedClientStream[Any]] = []
        cancelled = False
        cancel_reason: str | None = None

        async def runner() -> None:
            try:
                base_init = await pending_headers
                resolved = override_headers(to_headers(base_init), options.headers)
                initial_call = self._build_intercept_call(method, resolved, options)
                inner = execute_client_call_pipeline(
                    initial_call=initial_call,
                    requests=requests,
                    interceptors=self._interceptors,
                    transport=self._invoke_h2_transport,
                )
                inner_holder.append(inner)
                if cancelled:
                    inner.cancel(cancel_reason)
                    return

                asyncio.ensure_future(inner.headers).add_done_callback(
                    lambda f: _chain_future(f, headers_fut)
                )
                asyncio.ensure_future(inner.trailers).add_done_callback(
                    lambda f: _chain_future(f, trailers_fut)
                )
                async for item in inner.responses:
                    queue.push(item)
                queue.close()
            except BaseException as exc:
                if not headers_fut.done():
                    headers_fut.set_exception(exc)
                if not trailers_fut.done():
                    trailers_fut.set_exception(exc)
                queue.abort(exc)

        asyncio.create_task(runner())

        def cancel_fn(reason: str | None = None) -> None:
            nonlocal cancelled, cancel_reason
            cancelled = True
            cancel_reason = reason
            if inner_holder:
                inner_holder[0].cancel(reason)
            else:
                err = RpcError("cancelled", reason or "Call cancelled")
                if not headers_fut.done():
                    headers_fut.set_exception(err)
                if not trailers_fut.done():
                    trailers_fut.set_exception(err)
                queue.abort(err)

        return InterceptedClientStream(
            responses=queue,
            headers=headers_fut,
            trailers=trailers_fut,
            cancel=cancel_fn,
        )

    def _invoke_h2_transport(
        self,
        call: ClientInterceptCall,
        requests: AsyncIterable[Any],
    ) -> InterceptedClientStream[Any]:
        loop = asyncio.get_running_loop()
        headers_fut: asyncio.Future[Headers] = loop.create_future()
        trailers_fut: asyncio.Future[Headers] = loop.create_future()
        headers_fut.add_done_callback(
            lambda f: f.exception() if not f.cancelled() else None
        )
        trailers_fut.add_done_callback(
            lambda f: f.exception() if not f.cancelled() else None
        )

        local_cancel = asyncio.Event()
        abort_reason: RpcError | None = None
        deadline_handle: asyncio.TimerHandle | None = None
        active_stream: _H2ClientStream | None = None

        response_queue: AsyncPushQueue[Any] = AsyncPushQueue(
            high_water_mark=self._stream_high_water_mark,
            on_pause=lambda: active_stream.pause_reading() if active_stream else None,
            on_resume=lambda: active_stream.resume_reading() if active_stream else None,
        )

        def settle_headers(hdrs: Headers) -> None:
            if not headers_fut.done():
                headers_fut.set_result(hdrs)
                if call.options.on_headers is not None:
                    try:
                        call.options.on_headers(hdrs)
                    except Exception:
                        pass

        def settle_trailers(trls: Headers) -> None:
            if not trailers_fut.done():
                trailers_fut.set_result(trls)
                if call.options.on_trailers is not None:
                    try:
                        call.options.on_trailers(trls)
                    except Exception:
                        pass

        def settle_failure(err: BaseException) -> None:
            nonlocal deadline_handle
            if deadline_handle is not None:
                deadline_handle.cancel()
                deadline_handle = None
            if not headers_fut.done():
                headers_fut.set_exception(err)
            if not trailers_fut.done():
                trailers_fut.set_exception(err)
            response_queue.abort(err)

        def trigger_abort(reason: RpcError) -> None:
            nonlocal abort_reason
            if local_cancel.is_set():
                return
            abort_reason = reason
            local_cancel.set()
            if active_stream is not None:
                active_stream.reset()
            settle_failure(reason)

        if call.cancel_event.is_set():
            trigger_abort(RpcError("cancelled", "Call cancelled"))
        else:

            async def watch_ext_cancel() -> None:
                await call.cancel_event.wait()
                trigger_abort(RpcError("cancelled", "Call cancelled"))

            ext_watch_task = asyncio.create_task(watch_ext_cancel())
            trailers_fut.add_done_callback(lambda _: ext_watch_task.cancel())

        if call.deadline_epoch_ms is not None:
            rem_ms = call.deadline_epoch_ms - (time.time() * 1000.0)
            if rem_ms <= 0:
                trigger_abort(RpcError("deadline_exceeded", "Deadline already expired"))
            else:
                deadline_handle = loop.call_later(
                    rem_ms / 1000.0,
                    lambda: trigger_abort(
                        RpcError(
                            "deadline_exceeded",
                            f"Deadline exceeded ({int(rem_ms)}ms)",
                        )
                    ),
                )

        def cancel_fn(reason: str | None = None) -> None:
            trigger_abort(RpcError("cancelled", reason or "Call cancelled"))

        async def run_call() -> None:
            nonlocal active_stream
            if local_cancel.is_set():
                return

            req_enc_name = (
                call.options.request_compression
                or self._request_compression
                or "identity"
            )
            outbound_codec = self._compression_registry.get(req_enc_name)
            if outbound_codec is None:
                settle_failure(
                    RpcError(
                        "invalid_argument",
                        f"Unknown request compression codec '{req_enc_name}'",
                    )
                )
                return

            wait_for_ready = (
                call.options.wait_for_ready
                if call.options.wait_for_ready is not None
                else self._wait_for_ready
            )

            try:
                acquired = await self._acquire_stream_slot(
                    wait_for_ready=wait_for_ready,
                    deadline_epoch_ms=call.deadline_epoch_ms,
                    cancel_event=local_cancel,
                    abort_reason_getter=lambda: abort_reason,
                )
            except BaseException as exc:
                settle_failure(
                    exc
                    if isinstance(exc, RpcError)
                    else RpcError(
                        "unavailable",
                        f"Failed to connect HTTP/2 session: {exc}",
                        cause=exc,
                    )
                )
                return

            if local_cancel.is_set():
                acquired.release()
                return

            session = acquired.session
            endpoint = acquired.endpoint
            prefix = "" if endpoint.base_path == "/" else endpoint.base_path
            encoded_name = quote(call.method.name, safe="")
            req_path = f"{prefix}/{encoded_name}:{call.method.number}"
            scheme = "https" if endpoint.is_secure else "http"

            out_headers: list[tuple[str, str]] = [
                (":method", "POST"),
                (":scheme", scheme),
                (":authority", endpoint.authority),
                (":path", req_path),
                ("content-type", CONTENT_TYPE_SKIR),
                ("te", "trailers"),
                (
                    "skir-accept-encoding",
                    self._compression_registry.accept_encoding_header_value(),
                ),
            ]
            if outbound_codec.name != "identity":
                out_headers.append(("skir-encoding", outbound_codec.name))
            if call.deadline_epoch_ms is not None:
                rem = max(1.0, call.deadline_epoch_ms - (time.time() * 1000.0))
                out_headers.append(("skir-timeout", format_timeout_header(rem)))
            out_headers.extend(headers_to_outgoing_pairs(call.headers))

            try:
                stream = await session.open_stream(
                    out_headers, on_close=acquired.release
                )
            except BaseException as exc:
                acquired.release()
                settle_failure(
                    exc
                    if isinstance(exc, RpcError)
                    else RpcError(
                        "unavailable",
                        f"Failed to open HTTP/2 stream: {exc}",
                        cause=exc,
                    )
                )
                return

            active_stream = stream
            if local_cancel.is_set():
                stream.reset()
                return

            async def pump_outbound() -> None:
                try:
                    async for req_msg in requests:
                        if (
                            local_cancel.is_set()
                            or stream.is_closed
                            or trailers_fut.done()
                        ):
                            break
                        raw_bytes = serialize_message(
                            call.method.request_serializer,
                            req_msg,
                        )
                        frame = await encode_envelope_frame(
                            raw_bytes,
                            codec=outbound_codec,
                            min_compression_bytes=self._min_compression_bytes,
                            max_send_message_bytes=self._max_send_message_bytes,
                        )
                        await stream.send_data(frame, end_stream=False)
                    if not local_cancel.is_set() and not stream.is_closed:
                        await stream.send_data(b"", end_stream=True)
                except BaseException as send_err:
                    if not trailers_fut.done() and not local_cancel.is_set():
                        stream.reset()
                        settle_failure(send_err)

            async def pump_inbound() -> None:
                nonlocal deadline_handle
                http_status = 200
                initial_pairs: list[tuple[str, str]] = []
                initial_lookup: dict[str, str] = {}
                trailing_pairs: list[tuple[str, str]] | None = None
                trailing_lookup: dict[str, str] | None = None
                end_envelope: EndStreamEnvelope | None = None
                decoder = FrameDecoder(
                    max_receive_message_bytes=self._max_receive_message_bytes,
                    codec=IDENTITY_CODEC,
                )

                try:
                    while True:
                        ev_kind, ev_val = await stream.inbound_queue.get()
                        if ev_kind == "headers":
                            initial_pairs, initial_lookup = ev_val
                            raw_st = initial_lookup.get(":status", "200")
                            http_status = int(raw_st) if raw_st.isdigit() else 200

                            resp_enc = initial_lookup.get("skir-encoding")
                            in_codec = self._compression_registry.get(resp_enc)
                            if in_codec is None:
                                stream.reset(h2.errors.ErrorCodes.INTERNAL_ERROR)
                                settle_failure(
                                    RpcError(
                                        "internal",
                                        f"Server responded with unsupported compression '{resp_enc}'",
                                    )
                                )
                                return
                            decoder = FrameDecoder(
                                max_receive_message_bytes=self._max_receive_message_bytes,
                                codec=in_codec,
                            )
                            if (
                                "skir-status" not in initial_lookup
                                and http_status == 200
                            ):
                                settle_headers(
                                    headers_from_incoming_pairs(initial_pairs)
                                )

                        elif ev_kind == "data":
                            if http_status != 200:
                                continue
                            frames = await decoder.push(ev_val)
                            for frame in frames:
                                if frame.kind == "message":
                                    decoded = deserialize_message(
                                        call.method.response_serializer,
                                        frame.payload,
                                        self._keep_unrecognized_values,
                                    )
                                    response_queue.push(decoded)
                                else:
                                    end_envelope = frame.envelope
                                    if frame.envelope.code != "ok":
                                        settle_headers(
                                            headers_from_incoming_pairs(initial_pairs)
                                        )
                                        settle_trailers(frame.envelope.trailers)
                                        settle_failure(
                                            attach_packed_error_details(
                                                RpcError(
                                                    frame.envelope.code,
                                                    frame.envelope.message,
                                                    headers=frame.envelope.trailers,
                                                ),
                                                frame.envelope.details,
                                            )
                                        )
                                        return

                        elif ev_kind == "trailers":
                            trailing_pairs, trailing_lookup = ev_val

                        elif ev_kind == "end":
                            if deadline_handle is not None:
                                deadline_handle.cancel()
                                deadline_handle = None

                            if http_status == 200:
                                decoder.finish()

                            if end_envelope is not None:
                                final_trailers = (
                                    merge_headers(
                                        headers_from_incoming_pairs(trailing_pairs),
                                        end_envelope.trailers,
                                    )
                                    if trailing_pairs is not None
                                    else end_envelope.trailers
                                )
                                settle_headers(
                                    headers_from_incoming_pairs(initial_pairs)
                                )
                                settle_trailers(final_trailers)
                                if end_envelope.code != "ok":
                                    settle_failure(
                                        attach_packed_error_details(
                                            RpcError(
                                                end_envelope.code,
                                                end_envelope.message,
                                                headers=final_trailers,
                                            ),
                                            end_envelope.details,
                                        )
                                    )
                                    return
                                response_queue.close()
                                return

                            # Fallback for HTTP/2 Trailers-Only responses or proxy HTTP errors.
                            status_lookup = (
                                trailing_lookup
                                if trailing_lookup is not None
                                else initial_lookup
                            )
                            status_pairs = (
                                trailing_pairs
                                if trailing_pairs is not None
                                else initial_pairs
                            )
                            raw_status = status_lookup.get("skir-status")
                            parsed_hdrs = headers_from_incoming_pairs(status_pairs)

                            settle_headers(
                                headers_from_incoming_pairs(initial_pairs)
                                if trailing_pairs is not None
                                else Headers()
                            )
                            settle_trailers(parsed_hdrs)

                            if raw_status is None:
                                if http_status != 200:
                                    settle_failure(
                                        RpcError(
                                            http_status_to_rpc_error_code(http_status),
                                            f"HTTP status {http_status}",
                                            headers=parsed_hdrs,
                                        )
                                    )
                                    return
                                settle_failure(
                                    RpcError(
                                        "unavailable",
                                        "Stream closed before receiving SkirRPC end-of-stream frame",
                                        headers=parsed_hdrs,
                                    )
                                )
                                return

                            code = parse_rpc_status_code(raw_status)
                            if code != "ok":
                                raw_msg = status_lookup.get("skir-message")
                                msg = (
                                    decode_status_message(raw_msg) if raw_msg else None
                                )
                                raw_details = status_lookup.get(
                                    "skir-error-details-bin"
                                )
                                details = (
                                    decode_error_details_base64(raw_details)
                                    if raw_details
                                    else None
                                )
                                settle_failure(
                                    attach_packed_error_details(
                                        RpcError(code, msg, headers=parsed_hdrs),
                                        details,
                                    )
                                )
                                return
                            response_queue.close()
                            return

                        elif ev_kind == "err":
                            if not local_cancel.is_set() and not trailers_fut.done():
                                settle_failure(ev_val)
                            return
                except BaseException as exc:
                    if not local_cancel.is_set() and not trailers_fut.done():
                        settle_failure(exc)

            send_task = asyncio.create_task(pump_outbound())
            recv_task = asyncio.create_task(pump_inbound())
            try:
                await recv_task
            finally:
                if not send_task.done():
                    send_task.cancel()
                    await asyncio.gather(send_task, return_exceptions=True)

        asyncio.create_task(run_call())

        return InterceptedClientStream(
            responses=response_queue,
            headers=headers_fut,
            trailers=trailers_fut,
            cancel=cancel_fn,
        )

    # =========================================================================
    # Subchannel Pool, Dynamic DNS, `wait_for_ready`, & Session Scaling
    # =========================================================================

    def _notify_slot_waiters(self, sc: _EndpointSubchannel) -> None:
        while sc.slot_waiters:
            fut = sc.slot_waiters.pop(0)
            if not fut.done():
                fut.set_result(None)

    async def _close_subchannel(
        self, sc: _EndpointSubchannel, *, destroy_immediately: bool
    ) -> None:
        sc.evicted = True
        self._notify_slot_waiters(sc)
        conns = list(sc.connections)
        sc.connections.clear()
        for conn in conns:
            if destroy_immediately:
                await conn.close(force=True)
            else:
                conn.mark_draining()

    def _start_dns_refresh_loop_if_needed(self) -> None:
        if (
            not self._is_dns_target
            or self._dns_refresh_task is not None
            or self._closed
            or self._dns_refresh_interval_secs <= 0
        ):
            return

        async def loop_fn() -> None:
            while not self._closed:
                await asyncio.sleep(self._dns_refresh_interval_secs)
                if not self._closed:
                    try:
                        await self._perform_dns_refresh()
                    except Exception:
                        pass

        self._dns_refresh_task = asyncio.create_task(loop_fn())

    def _schedule_debounced_dns_refresh(self) -> None:
        if (
            not self._is_dns_target
            or self._closed
            or self._dns_debounce_handle is not None
        ):
            return
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return

        def fire() -> None:
            self._dns_debounce_handle = None
            if not self._closed:
                t = asyncio.create_task(self._perform_dns_refresh())
                t.add_done_callback(
                    lambda fut: fut.exception() if not fut.cancelled() else None
                )

        self._dns_debounce_handle = loop.call_later(0.2, fire)

    async def _ensure_subchannels(self) -> list[_EndpointSubchannel]:
        if self._subchannels:
            return self._subchannels
        return await self._perform_dns_refresh()

    async def _perform_dns_refresh(self) -> list[_EndpointSubchannel]:
        if self._dns_template is None:
            return self._subchannels or []
        if self._resolving_dns is not None:
            return await self._resolving_dns

        async def resolve_impl() -> list[_EndpointSubchannel]:
            assert self._dns_template is not None
            template, is_https = self._dns_template
            if self._dns_lookup is not None:
                maybe_recs = self._dns_lookup(template.hostname)
                records = (
                    await maybe_recs
                    if inspect.isawaitable(maybe_recs)
                    else cast(Sequence[DnsRecord], maybe_recs)
                )
            else:
                records = await _default_dns_lookup(template.hostname, template.port)

            if not records:
                if self._subchannels:
                    return self._subchannels
                raise RpcError(
                    "unavailable",
                    f"DNS lookup returned no addresses for '{template.hostname}'",
                )

            scheme = "https" if is_https else "http"
            path_suffix = "" if template.base_path == "/" else template.base_path
            next_origins: set[str] = set()
            next_list: list[_EndpointSubchannel] = []

            for rec in records:
                host_lit = (
                    f"[{rec.address}]"
                    if rec.family == socket.AF_INET6 and not rec.address.startswith("[")
                    else rec.address
                )
                port = rec.port if rec.port is not None else template.port
                ep = _parse_endpoint_url(f"{scheme}://{host_lit}:{port}{path_suffix}")
                if ep.origin in next_origins:
                    continue
                next_origins.add(ep.origin)
                sc = self._subchannels_by_origin.get(ep.origin)
                if sc is None:
                    sc = _EndpointSubchannel(endpoint=ep)
                    self._subchannels_by_origin[ep.origin] = sc
                next_list.append(sc)

            for origin in list(self._subchannels_by_origin.keys()):
                if origin not in next_origins:
                    evicted = self._subchannels_by_origin.pop(origin)
                    await self._close_subchannel(evicted, destroy_immediately=False)

            self._subchannels = next_list
            self._start_dns_refresh_loop_if_needed()
            return next_list

        task = asyncio.create_task(resolve_impl())
        self._resolving_dns = task
        try:
            return await task
        finally:
            self._resolving_dns = None

    async def _acquire_stream_slot(
        self,
        *,
        wait_for_ready: bool,
        deadline_epoch_ms: float | None,
        cancel_event: asyncio.Event,
        abort_reason_getter: Callable[[], RpcError | None],
    ) -> _AcquiredStreamSlot:
        backoff_secs = 0.025
        max_backoff_secs = 0.25

        while True:
            if self._closed:
                raise RpcError("failed_precondition", "StreamingRpcClient is closed")
            if cancel_event.is_set():
                raise abort_reason_getter() or RpcError("cancelled", "Call cancelled")

            try:
                return await self._pick_slot_across_subchannels(cancel_event)
            except BaseException as err:
                if not wait_for_ready or self._closed or cancel_event.is_set():
                    raise
                now_ms = time.time() * 1000.0
                if deadline_epoch_ms is not None and now_ms >= deadline_epoch_ms:
                    raise RpcError(
                        "deadline_exceeded",
                        "Deadline exceeded while waiting for channel to become ready",
                        cause=err,
                    ) from err
                sleep_secs = (
                    min(backoff_secs, max(0.001, (deadline_epoch_ms - now_ms) / 1000.0))
                    if deadline_epoch_ms is not None
                    else backoff_secs
                )
                await _sleep_with_cancel(sleep_secs, cancel_event)
                backoff_secs = min(max_backoff_secs, backoff_secs * 1.6)
                if self._is_dns_target:
                    try:
                        await self._perform_dns_refresh()
                    except Exception:
                        pass

    async def _pick_slot_across_subchannels(
        self, cancel_event: asyncio.Event | None
    ) -> _AcquiredStreamSlot:
        entries = await self._ensure_subchannels()
        n = len(entries)
        if n == 0:
            raise RpcError("unavailable", "No endpoints available")
        if n == 1:
            return await self._acquire_slot_on_subchannel(entries[0], cancel_event)

        if self._lb_policy == "round_robin":
            start_idx = self._rr_cursor % n
            self._rr_cursor += 1
        else:
            start_idx = 0

        last_err: BaseException | None = None
        for offset in range(n):
            entry = entries[(start_idx + offset) % n]
            try:
                return await self._acquire_slot_on_subchannel(entry, cancel_event)
            except BaseException as err:
                last_err = err

        if isinstance(last_err, RpcError):
            raise last_err
        raise RpcError(
            "unavailable",
            f"All {n} configured endpoints failed to connect: {last_err}",
            cause=last_err,
        )

    def _prune_dead_connections(self, sc: _EndpointSubchannel) -> None:
        sc.connections = [c for c in sc.connections if c.is_healthy]

    def _make_slot(
        self, sc: _EndpointSubchannel, conn: "_H2ClientSession"
    ) -> _AcquiredStreamSlot:
        conn.in_flight_streams += 1
        released = False

        def release() -> None:
            nonlocal released
            if not released:
                released = True
                conn.in_flight_streams = max(0, conn.in_flight_streams - 1)
                self._notify_slot_waiters(sc)

        return _AcquiredStreamSlot(
            session=conn,
            endpoint=sc.endpoint,
            release=release,
        )

    async def _wait_for_available_slot(
        self, sc: _EndpointSubchannel, cancel_event: asyncio.Event | None
    ) -> None:
        if cancel_event is not None and cancel_event.is_set():
            raise RpcError("cancelled", "Call cancelled")
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[None] = loop.create_future()
        sc.slot_waiters.append(fut)
        if cancel_event is None:
            await fut
            return
        cancel_task = asyncio.create_task(cancel_event.wait())
        try:
            done, _ = await asyncio.wait(
                {fut, cancel_task}, return_when=asyncio.FIRST_COMPLETED
            )
            if cancel_task in done and not fut.done():
                if fut in sc.slot_waiters:
                    sc.slot_waiters.remove(fut)
                raise RpcError("cancelled", "Call cancelled")
            await fut
        finally:
            cancel_task.cancel()

    async def _acquire_slot_on_subchannel(
        self, sc: _EndpointSubchannel, cancel_event: asyncio.Event | None
    ) -> _AcquiredStreamSlot:
        while True:
            if self._closed or sc.evicted:
                raise RpcError("unavailable", "Subchannel closed")
            self._prune_dead_connections(sc)

            best: _H2ClientSession | None = None
            for conn in sc.connections:
                if conn.in_flight_streams < conn.remote_max_streams:
                    if best is None or conn.in_flight_streams < best.in_flight_streams:
                        best = conn
            if best is not None:
                return self._make_slot(sc, best)

            if not sc.connections and sc.pending_dials:
                first_dial = next(iter(sc.pending_dials))
                await asyncio.shield(first_dial.future)
                continue

            joined_dial: _PendingDial | None = None
            for dial in sc.pending_dials:
                if dial.reserved_slots < sc.known_max_streams:
                    dial.reserved_slots += 1
                    joined_dial = dial
                    break
            if joined_dial is not None:
                conn = await asyncio.shield(joined_dial.future)
                if conn.is_healthy and conn.in_flight_streams < conn.remote_max_streams:
                    return self._make_slot(sc, conn)
                continue

            if (
                len(sc.connections) + len(sc.pending_dials)
                < self._max_sessions_per_endpoint
            ):
                conn = await self._dial_new_connection(sc)
                if conn.is_healthy and conn.in_flight_streams < conn.remote_max_streams:
                    return self._make_slot(sc, conn)
                continue

            if sc.pending_dials:
                pending = next(iter(sc.pending_dials))
                await asyncio.shield(pending.future)
                continue

            await self._wait_for_available_slot(sc, cancel_event)

    async def _dial_new_connection(self, sc: _EndpointSubchannel) -> "_H2ClientSession":
        loop = asyncio.get_running_loop()
        dial_fut: asyncio.Future[_H2ClientSession] = loop.create_future()
        dial_fut.add_done_callback(
            lambda f: f.exception() if not f.cancelled() else None
        )
        dial_entry = _PendingDial(future=dial_fut, reserved_slots=1)
        sc.pending_dials.add(dial_entry)

        def on_session_dead() -> None:
            if sc in self._subchannels_by_origin.values():
                self._notify_slot_waiters(sc)
                if not sc.evicted:
                    self._schedule_debounced_dns_refresh()

        try:
            ssl_ctx = (
                build_client_ssl_context(self._tls) if sc.endpoint.is_secure else None
            )
            sni = (
                (
                    self._tls.server_name_override
                    if self._tls and self._tls.server_name_override
                    else sc.endpoint.hostname
                )
                if sc.endpoint.is_secure
                else None
            )
            session = _H2ClientSession(
                endpoint=sc.endpoint,
                ssl_context=ssl_ctx,
                server_hostname=sni,
                initial_max_streams=sc.known_max_streams,
                keepalive_interval_secs=self._keepalive_interval_secs,
                keepalive_timeout_secs=self._keepalive_timeout_secs,
                on_dead=on_session_dead,
            )
            await session.connect()
            sc.pending_dials.discard(dial_entry)

            if self._closed or sc.evicted:
                await session.close(force=True)
                self._notify_slot_waiters(sc)
                err = RpcError("cancelled", "Subchannel closed while dialing")
                dial_fut.set_exception(err)
                raise err

            sc.known_max_streams = session.remote_max_streams
            sc.connections.append(session)
            self._notify_slot_waiters(sc)
            dial_fut.set_result(session)
            return session
        except BaseException as exc:
            sc.pending_dials.discard(dial_entry)
            self._notify_slot_waiters(sc)
            rpc_err = (
                exc
                if isinstance(exc, RpcError)
                else RpcError(
                    "unavailable",
                    f"HTTP/2 connection error ({sc.endpoint.origin}): {exc}",
                    cause=exc,
                )
            )
            if not dial_fut.done():
                dial_fut.set_exception(rpc_err)
            raise rpc_err from exc


# =============================================================================
# HTTP/2 Client Session & Stream (`hyper-h2`)
# =============================================================================


class _H2ClientStream:
    def __init__(
        self,
        session: "_H2ClientSession",
        stream_id: int,
        on_close: Callable[[], None],
    ) -> None:
        self._session = session
        self.stream_id = stream_id
        self._on_close = on_close
        self.inbound_queue: asyncio.Queue[tuple[str, Any]] = asyncio.Queue()
        self.is_closed = False
        self.inbound_ended = False
        self.paused = False
        self.unacknowledged_bytes = 0
        self._close_notified = False

    def notify_closed(self) -> None:
        self.is_closed = True
        if not self._close_notified:
            self._close_notified = True
            try:
                self._on_close()
            except Exception:
                pass

    def pause_reading(self) -> None:
        self.paused = True

    def resume_reading(self) -> None:
        if not self.paused:
            return
        self.paused = False
        if self.unacknowledged_bytes > 0 and not self.is_closed:
            ack = self.unacknowledged_bytes
            self.unacknowledged_bytes = 0
            self._session.acknowledge_stream_data(self.stream_id, ack)

    async def send_data(self, payload: bytes, *, end_stream: bool = False) -> None:
        await self._session.send_stream_data(self, payload, end_stream=end_stream)

    def reset(self, error_code: int = h2.errors.ErrorCodes.CANCEL) -> None:
        self._session.reset_stream(self, error_code=error_code)


class _H2ClientSession:
    def __init__(
        self,
        *,
        endpoint: _ParsedEndpoint,
        ssl_context: ssl.SSLContext | None,
        server_hostname: str | None,
        initial_max_streams: int,
        keepalive_interval_secs: float | None,
        keepalive_timeout_secs: float,
        on_dead: Callable[[], None],
    ) -> None:
        self._endpoint = endpoint
        self._ssl_context = ssl_context
        self._server_hostname = server_hostname
        self.remote_max_streams = initial_max_streams
        self.in_flight_streams = 0
        self._keepalive_interval_secs = keepalive_interval_secs
        self._keepalive_timeout_secs = keepalive_timeout_secs
        self._on_dead = on_dead

        cfg = h2.config.H2Configuration(client_side=True, header_encoding=None)
        self._conn = h2.connection.H2Connection(config=cfg)
        # RFC 9113: allow in-flight streams (stream_id <= last_stream_id) to finish
        # receiving HEADERS/DATA frames after the peer sends a graceful GOAWAY frame.
        self._conn.state_machine._transitions = dict(
            self._conn.state_machine._transitions
        )
        self._conn.state_machine._transitions[
            (ConnectionState.CLIENT_OPEN, ConnectionInputs.RECV_GOAWAY)
        ] = (None, ConnectionState.CLIENT_OPEN)

        self._reader: asyncio.StreamReader | None = None
        self._writer: asyncio.StreamWriter | None = None
        self._streams: dict[int, _H2ClientStream] = {}
        self._window_event = asyncio.Event()
        self._settings_event = asyncio.Event()
        self._write_lock = asyncio.Lock()
        self._read_task: asyncio.Task[None] | None = None
        self._keepalive_task: asyncio.Task[None] | None = None
        self._ping_waiters: dict[bytes, asyncio.Future[None]] = {}
        self._healthy = False
        self._draining = False
        self._closed = False
        self._fatal_error: RpcError | None = None

    @property
    def is_healthy(self) -> bool:
        return self._healthy and not self._draining and not self._closed

    def mark_draining(self) -> None:
        if self._draining:
            return
        self._draining = True
        self._healthy = False
        self._on_dead()
        if not self._streams:
            asyncio.create_task(self.close(force=False))

    async def connect(self) -> None:
        reader, writer = await asyncio.open_connection(
            host=self._endpoint.hostname,
            port=self._endpoint.port,
            ssl=self._ssl_context,
            server_hostname=self._server_hostname,
        )
        self._reader = reader
        self._writer = writer

        sock = writer.get_extra_info("socket")
        if sock is not None:
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except Exception:
                pass

        if self._endpoint.is_secure:
            ssl_obj: ssl.SSLObject | None = writer.get_extra_info("ssl_object")
            alpn = ssl_obj.selected_alpn_protocol() if ssl_obj is not None else None
            if alpn is not None and alpn != "h2":
                writer.close()
                raise RpcError(
                    "unavailable",
                    f"Server negotiated ALPN '{alpn}' instead of HTTP/2 ('h2')",
                )

        self._conn.initiate_connection()
        self._conn.update_settings(
            {h2.settings.SettingCodes.INITIAL_WINDOW_SIZE: 1024 * 1024}
        )
        self._conn.increment_flow_control_window(1024 * 1024)
        await self._flush()

        self._healthy = True
        self._read_task = asyncio.create_task(self._read_loop())

        # Wait briefly (up to 30ms) for the peer's initial SETTINGS frame so we
        # discover MAX_CONCURRENT_STREAMS or catch immediate HTTP/1.1 rejections.
        try:
            await asyncio.wait_for(self._settings_event.wait(), timeout=0.03)
        except asyncio.TimeoutError:
            pass

        if self._closed or self._fatal_error is not None:
            raise self._fatal_error or RpcError(
                "unavailable",
                f"Connection closed before HTTP/2 session established ({self._endpoint.origin})",
            )

        if self._keepalive_interval_secs and self._keepalive_interval_secs > 0:
            self._keepalive_task = asyncio.create_task(self._keepalive_loop())

    async def open_stream(
        self,
        headers: list[tuple[str, str]],
        *,
        on_close: Callable[[], None],
    ) -> _H2ClientStream:
        if not self.is_healthy or self._writer is None or self._writer.is_closing():
            raise RpcError("unavailable", "HTTP/2 session is not healthy")

        # Keep stream_id allocation and send_headers synchronous (no `await` in between)
        # so HTTP/2 stream IDs are always emitted in strictly ascending order.
        stream_id = self._conn.get_next_available_stream_id()
        st = _H2ClientStream(self, stream_id, on_close)
        self._streams[stream_id] = st
        byte_headers = [(k.encode("latin-1"), v.encode("latin-1")) for k, v in headers]
        try:
            self._conn.send_headers(stream_id, byte_headers, end_stream=False)
        except BaseException as exc:
            self._streams.pop(stream_id, None)
            st.notify_closed()
            raise RpcError(
                "unavailable", f"Failed to send HTTP/2 headers: {exc}", cause=exc
            ) from exc

        await self._flush()
        return st

    def acknowledge_stream_data(self, stream_id: int, length: int) -> None:
        if self._closed or length <= 0:
            return
        try:
            self._conn.acknowledge_received_data(length, stream_id)
            asyncio.create_task(self._flush())
        except Exception:
            pass

    def reset_stream(
        self,
        st: _H2ClientStream,
        *,
        error_code: int = h2.errors.ErrorCodes.CANCEL,
    ) -> None:
        if st.is_closed:
            return
        self._streams.pop(st.stream_id, None)
        st.inbound_queue.put_nowait(("err", RpcError("cancelled", "Stream cancelled")))
        st.notify_closed()
        self._window_event.set()
        if not self._closed:
            try:
                self._conn.reset_stream(st.stream_id, error_code=error_code)
                asyncio.create_task(self._flush())
            except Exception:
                pass
        if self._draining and not self._streams:
            asyncio.create_task(self.close(force=False))

    async def send_stream_data(
        self,
        st: _H2ClientStream,
        payload: bytes,
        *,
        end_stream: bool = False,
    ) -> None:
        if self._closed or st.is_closed:
            return
        view = memoryview(payload)
        offset = 0
        total = len(view)

        while offset < total:
            if self._closed or st.is_closed:
                return
            try:
                win = self._conn.local_flow_control_window(st.stream_id)
            except h2.exceptions.StreamClosedError:
                return
            if win <= 0:
                self._window_event.clear()
                if self._closed or st.is_closed:
                    return
                await self._window_event.wait()
                continue
            max_frame = self._conn.max_outbound_frame_size
            chunk_len = min(total - offset, win, max_frame)
            is_last = end_stream and (offset + chunk_len == total)
            try:
                self._conn.send_data(
                    st.stream_id,
                    bytes(view[offset : offset + chunk_len]),
                    end_stream=is_last,
                )
                offset += chunk_len
                await self._flush()
            except h2.exceptions.StreamClosedError:
                return

        if total == 0 and end_stream and not self._closed and not st.is_closed:
            try:
                self._conn.send_data(st.stream_id, b"", end_stream=True)
                await self._flush()
            except h2.exceptions.StreamClosedError:
                pass

    async def close(self, *, force: bool) -> None:
        if self._closed:
            return
        self._closed = True
        self._healthy = False
        self._window_event.set()
        self._settings_event.set()

        if self._keepalive_task is not None:
            self._keepalive_task.cancel()
            await asyncio.gather(self._keepalive_task, return_exceptions=True)
            self._keepalive_task = None

        for pw in list(self._ping_waiters.values()):
            if not pw.done():
                pw.set_exception(RpcError("unavailable", "Session closed"))
        self._ping_waiters.clear()

        for st in list(self._streams.values()):
            self._abort_stream(st, RpcError("cancelled", "HTTP/2 session closed"))

        if not force and self._writer is not None and not self._writer.is_closing():
            try:
                self._conn.close_connection()
                await self._flush()
            except Exception:
                pass

        if self._writer is not None:
            try:
                self._writer.close()
            except Exception:
                pass

        if (
            self._read_task is not None
            and self._read_task is not asyncio.current_task()
        ):
            self._read_task.cancel()
            await asyncio.gather(self._read_task, return_exceptions=True)
            self._read_task = None

    async def _flush(self) -> None:
        if self._writer is None or self._writer.is_closing():
            return
        async with self._write_lock:
            if self._writer is None or self._writer.is_closing():
                return
            out = self._conn.data_to_send()
            if out:
                self._writer.write(out)
                await self._writer.drain()

    def _abort_stream(self, st: _H2ClientStream, err: RpcError) -> None:
        self._streams.pop(st.stream_id, None)
        if not st.is_closed:
            st.inbound_queue.put_nowait(("err", err))
            st.notify_closed()

    async def _keepalive_loop(self) -> None:
        assert self._keepalive_interval_secs is not None
        loop = asyncio.get_running_loop()
        while not self._closed and self.is_healthy:
            await asyncio.sleep(self._keepalive_interval_secs)
            if self._closed or not self.is_healthy:
                return
            ping_data = os.urandom(8)
            fut: asyncio.Future[None] = loop.create_future()
            self._ping_waiters[ping_data] = fut
            try:
                self._conn.ping(ping_data)
                await self._flush()
                await asyncio.wait_for(fut, timeout=self._keepalive_timeout_secs)
            except Exception:
                self._ping_waiters.pop(ping_data, None)
                self._healthy = False
                self._on_dead()
                await self.close(force=True)
                return

    async def _read_loop(self) -> None:
        assert self._reader is not None
        try:
            while not self._closed:
                chunk = await self._reader.read(65536)
                if not chunk:
                    break
                try:
                    events = self._conn.receive_data(chunk)
                except h2.exceptions.ProtocolError as proto_err:
                    self._fatal_error = RpcError(
                        "unavailable",
                        f"HTTP/2 protocol error ({self._endpoint.origin}): {proto_err}",
                        cause=proto_err,
                    )
                    break

                await self._flush()
                for ev in events:
                    self._handle_event(ev)
                await self._flush()

                if self._draining and not self._streams:
                    break
        except asyncio.CancelledError:
            raise
        except BaseException as exc:
            self._fatal_error = RpcError(
                "unavailable",
                f"HTTP/2 transport read error ({self._endpoint.origin}): {exc}",
                cause=exc,
            )
        finally:
            was_healthy = self._healthy
            self._healthy = False
            self._closed = True
            self._window_event.set()
            self._settings_event.set()
            if was_healthy:
                self._on_dead()
            err = self._fatal_error or RpcError(
                "unavailable",
                f"HTTP/2 connection closed by peer ({self._endpoint.origin})",
            )
            for st in list(self._streams.values()):
                self._abort_stream(st, err)
            if self._writer is not None:
                try:
                    self._writer.close()
                except Exception:
                    pass

    def _handle_event(self, ev: h2.events.Event) -> None:
        if isinstance(ev, h2.events.RemoteSettingsChanged):
            max_st = ev.changed_settings.get(
                h2.settings.SettingCodes.MAX_CONCURRENT_STREAMS
            )
            if max_st is not None and 0 < max_st.new_value < 0x7FFFFFFF:
                self.remote_max_streams = int(max_st.new_value)
            self._settings_event.set()

        elif isinstance(ev, h2.events.SettingsAcknowledged):
            self._settings_event.set()

        elif isinstance(ev, h2.events.ResponseReceived):
            st = self._streams.get(ev.stream_id)
            if st is None:
                return
            pairs, lookup = _decode_h2_headers(ev.headers)
            st.inbound_queue.put_nowait(("headers", (pairs, lookup)))
            if ev.stream_ended and not st.inbound_ended:
                st.inbound_ended = True
                self._finish_inbound_stream(st)

        elif isinstance(ev, h2.events.DataReceived):
            st = self._streams.get(ev.stream_id)
            if st is None:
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
                st.inbound_queue.put_nowait(("data", bytes(ev.data)))
            if ev.stream_ended and not st.inbound_ended:
                st.inbound_ended = True
                self._finish_inbound_stream(st)

        elif isinstance(ev, h2.events.TrailersReceived):
            st = self._streams.get(ev.stream_id)
            if st is None:
                return
            pairs, lookup = _decode_h2_headers(ev.headers)
            st.inbound_queue.put_nowait(("trailers", (pairs, lookup)))
            if ev.stream_ended and not st.inbound_ended:
                st.inbound_ended = True
                self._finish_inbound_stream(st)

        elif isinstance(ev, h2.events.StreamEnded):
            st = self._streams.get(ev.stream_id)
            if st is not None and not st.inbound_ended:
                st.inbound_ended = True
                self._finish_inbound_stream(st)

        elif isinstance(ev, h2.events.StreamReset):
            st = self._streams.get(ev.stream_id)
            if st is not None:
                code = (
                    "cancelled"
                    if ev.error_code == h2.errors.ErrorCodes.CANCEL
                    else "unavailable"
                )
                self._abort_stream(
                    st,
                    RpcError(
                        code,
                        f"HTTP/2 stream reset by peer (error_code={int(ev.error_code)})",
                    ),
                )

        elif isinstance(ev, h2.events.WindowUpdated):
            self._window_event.set()

        elif isinstance(ev, h2.events.PingAckReceived):
            fut = self._ping_waiters.pop(ev.ping_data, None)
            if fut is not None and not fut.done():
                fut.set_result(None)

        elif isinstance(ev, h2.events.ConnectionTerminated):
            self._draining = True
            self._healthy = False
            self._on_dead()
            err_code = int(ev.error_code) if ev.error_code is not None else 0
            last_id = ev.last_stream_id if ev.last_stream_id is not None else 0
            for st in list(self._streams.values()):
                if err_code != 0 or st.stream_id > last_id:
                    self._abort_stream(
                        st,
                        RpcError(
                            "unavailable",
                            f"HTTP/2 session received GOAWAY (error_code={err_code})",
                        ),
                    )

    def _finish_inbound_stream(self, st: _H2ClientStream) -> None:
        self._streams.pop(st.stream_id, None)
        st.inbound_queue.put_nowait(("end", None))
        st.notify_closed()


# =============================================================================
# Standalone Helpers
# =============================================================================


def _parse_endpoint_url(raw: str) -> _ParsedEndpoint:
    parsed = urlsplit(raw)
    if parsed.query or parsed.fragment:
        raise ValueError(f"Endpoint URL must not contain query or fragment: '{raw}'")
    scheme = parsed.scheme.lower()
    if scheme not in ("http", "https"):
        raise ValueError(f"Unsupported endpoint protocol '{parsed.scheme}' in '{raw}'")
    is_secure = scheme == "https"
    hostname = parsed.hostname
    if not hostname:
        raise ValueError(f"Missing hostname in endpoint URL '{raw}'")
    port = parsed.port if parsed.port is not None else (443 if is_secure else 80)
    base_path = parsed.path or "/"
    while len(base_path) > 1 and base_path.endswith("/"):
        base_path = base_path[:-1]

    host_bracketed = f"[{hostname}]" if ":" in hostname else hostname
    default_port = 443 if is_secure else 80
    origin_port = "" if parsed.port is None and port == default_port else f":{port}"
    origin = f"{scheme}://{host_bracketed}{origin_port}"
    authority = f"{host_bracketed}:{port}"
    return _ParsedEndpoint(
        origin=origin,
        base_path=base_path,
        is_secure=is_secure,
        hostname=hostname,
        port=port,
        authority=authority,
    )


async def _default_dns_lookup(hostname: str, port: int) -> list[DnsRecord]:
    loop = asyncio.get_running_loop()
    infos = await loop.getaddrinfo(hostname, port, type=socket.SOCK_STREAM)
    seen: set[tuple[str, int]] = set()
    records: list[DnsRecord] = []
    for family, _, _, _, sockaddr in infos:
        addr = str(sockaddr[0])
        resolved_port = int(sockaddr[1])
        key = (addr, resolved_port)
        if key not in seen:
            seen.add(key)
            records.append(DnsRecord(address=addr, family=family, port=resolved_port))
    return records


def _decode_h2_headers(
    raw_list: Iterable[tuple[bytes, bytes]],
) -> tuple[list[tuple[str, str]], dict[str, str]]:
    pairs: list[tuple[str, str]] = []
    lookup: dict[str, str] = {}
    for rk, rv in raw_list:
        k = rk.decode("latin-1").lower()
        v = rv.decode("latin-1")
        pairs.append((k, v))
        if k in lookup and not k.startswith(":"):
            lookup[k] = f"{lookup[k]}, {v}"
        else:
            lookup[k] = v
    return (pairs, lookup)


def _merge_call_options(
    base: CallOptions | None,
    *,
    headers: HeadersInit = None,
    timeout_secs: float | None = None,
    deadline: DeadlineInput | None = None,
    cancel_event: asyncio.Event | None = None,
    parent_context: ServerCallContext[Any] | None = None,
    request_compression: str | None = None,
    wait_for_ready: bool | None = None,
    retry: Union[RetryPolicy, bool, None] = None,
    on_headers: Callable[[Headers], None] | None = None,
    on_trailers: Callable[[Headers], None] | None = None,
) -> CallOptions:
    if base is None:
        return CallOptions(
            headers=headers,
            timeout_secs=timeout_secs,
            deadline=deadline,
            cancel_event=cancel_event,
            parent_context=parent_context,
            request_compression=request_compression,
            wait_for_ready=wait_for_ready,
            retry=retry,
            on_headers=on_headers,
            on_trailers=on_trailers,
        )
    merged_hdrs: HeadersInit = (
        override_headers(to_headers(base.headers), headers)
        if headers is not None
        else base.headers
    )
    return CallOptions(
        headers=merged_hdrs,
        timeout_secs=timeout_secs if timeout_secs is not None else base.timeout_secs,
        deadline=deadline if deadline is not None else base.deadline,
        cancel_event=cancel_event if cancel_event is not None else base.cancel_event,
        parent_context=(
            parent_context if parent_context is not None else base.parent_context
        ),
        request_compression=(
            request_compression
            if request_compression is not None
            else base.request_compression
        ),
        wait_for_ready=(
            wait_for_ready if wait_for_ready is not None else base.wait_for_ready
        ),
        retry=retry if retry is not None else base.retry,
        on_headers=on_headers if on_headers is not None else base.on_headers,
        on_trailers=on_trailers if on_trailers is not None else base.on_trailers,
    )


def _combine_cancel_events(
    a: asyncio.Event | None, b: asyncio.Event | None
) -> asyncio.Event | None:
    if a is None:
        return b
    if b is None or a is b:
        return a
    combined = asyncio.Event()
    if a.is_set() or b.is_set():
        combined.set()
        return combined

    async def watcher(ev: asyncio.Event) -> None:
        await ev.wait()
        combined.set()

    t1 = asyncio.create_task(watcher(a))
    t2 = asyncio.create_task(watcher(b))
    combined_done = lambda _: (t1.cancel(), t2.cancel())  # noqa: E731
    t1.add_done_callback(combined_done)
    t2.add_done_callback(combined_done)
    return combined


async def _sleep_with_cancel(
    duration_secs: float, cancel_event: asyncio.Event | None
) -> None:
    if cancel_event is None:
        await asyncio.sleep(duration_secs)
        return
    if cancel_event.is_set():
        raise RpcError("cancelled", "Call cancelled")
    sleep_task = asyncio.create_task(asyncio.sleep(duration_secs))
    cancel_task = asyncio.create_task(cancel_event.wait())
    try:
        done, _ = await asyncio.wait(
            {sleep_task, cancel_task}, return_when=asyncio.FIRST_COMPLETED
        )
        if cancel_task in done:
            raise RpcError("cancelled", "Call cancelled")
    finally:
        sleep_task.cancel()
        cancel_task.cancel()


async def _single_item_async_iter(val: Req) -> AsyncIterator[Req]:
    yield val


async def _to_async_iterable(
    source: Union[AsyncIterable[Req], Iterable[Req]],
) -> AsyncIterator[Req]:
    if hasattr(source, "__aiter__"):
        async for item in cast(AsyncIterable[Req], source):
            yield item
    else:
        for item in cast(Iterable[Req], source):
            yield item


def _failed_client_stream(err: RpcError) -> InterceptedClientStream[Any]:
    loop = asyncio.get_running_loop()
    hf: asyncio.Future[Headers] = loop.create_future()
    tf: asyncio.Future[Headers] = loop.create_future()
    hf.set_exception(err)
    tf.set_exception(err)
    hf.add_done_callback(lambda f: f.exception())
    tf.add_done_callback(lambda f: f.exception())
    q: AsyncPushQueue[Any] = AsyncPushQueue()
    q.abort(err)
    return InterceptedClientStream(
        responses=q,
        headers=hf,
        trailers=tf,
        cancel=lambda _: None,
    )


def _chain_future(src: "asyncio.Future[Any]", dst: "asyncio.Future[Any]") -> None:
    if dst.done():
        return
    if src.cancelled():
        dst.cancel()
    elif src.exception() is not None:
        dst.set_exception(src.exception())  # type: ignore[arg-type]
    else:
        dst.set_result(src.result())
