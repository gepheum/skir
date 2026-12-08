import asyncio
import datetime
import http.client
import inspect
import re
import socket
import ssl
import time
from collections.abc import Awaitable, Callable
from typing import Any, Final, Literal, Mapping, Protocol, Union, cast, overload
from urllib.parse import quote, urlparse

from skir._impl.headers import Headers, HeadersInit, override_headers
from skir._impl.method import Method, Request, Response
from skir._impl.rpc_error import RpcError, http_status_to_rpc_error_code
from skir._impl.timestamp import Timestamp

HeaderProvider = Callable[
    [Method[Any, Any]],
    Union[HeadersInit, Awaitable[HeadersInit]],
]

DeadlineInput = Union[datetime.datetime, Timestamp, float]


class _AiohttpClientSession(Protocol):
    def post(
        self,
        url: str,
        *,
        data: str | bytes,
        headers: Mapping[str, str],
    ) -> Any: ...


class SimpleRpcClient:
    """Simple HTTP/1.1 SkirRPC unary client built on the Python standard library.

    Compatible with both HTTP/1.1 (:class:`Service` / :class:`ServiceAsync`) and
    HTTP/2 (``RpcServer`` in ``skir-rpc``) SkirRPC services. For streaming RPCs,
    HTTP/2 multiplexing, ``dns:///`` load balancing, message compression,
    interceptors, trailing headers, and typed :class:`RpcError` details, use
    ``StreamingRpcClient`` (in the ``skir-rpc`` package).

    Zero third-party dependencies: supports synchronous :meth:`invoke_remote`
    via :mod:`http.client` and asynchronous :meth:`invoke_remote_async` via
    stdlib :mod:`asyncio` (while remaining backwards-compatible with callers
    passing an ``aiohttp.ClientSession`` as the first argument).
    """

    _scheme: Final[str]
    _netloc: Final[str]
    _hostname: Final[str]
    _port: Final[int]
    _path: Final[str]
    _default_headers: Final[Union[HeadersInit, HeaderProvider]]
    _default_timeout_secs: Final[float | None]
    _keep_unrecognized_values: Final[bool]
    _ssl_context: Final[ssl.SSLContext | None]

    def __init__(
        self,
        url: str,
        *,
        headers: Union[HeadersInit, HeaderProvider] = None,
        default_timeout_secs: float | None = None,
        keep_unrecognized_values: bool = True,
        ssl_context: ssl.SSLContext | None = None,
    ) -> None:
        """Initializes a :class:`SimpleRpcClient`.

        Args:
            url: Base ``http://`` or ``https://`` URL of the SkirRPC service
                (must not contain a query string or fragment).
            headers: Default HTTP headers (or sync/async header provider
                receiving the :class:`Method`, e.g. for OAuth bearer token
                refresh) sent on every outgoing RPC.
            default_timeout_secs: Default per-call timeout in seconds if neither
                ``timeout_secs`` nor ``deadline`` is supplied on the call.
            keep_unrecognized_values: Whether to retain unrecognized schema
                fields/variants in responses. Defaults to ``True``.
            ssl_context: Optional custom :class:`ssl.SSLContext` for ``https://``
                requests.
        """
        parsed_url = urlparse(url)
        if parsed_url.query or parsed_url.fragment:
            raise ValueError("Service URL must not contain a query string or fragment")
        scheme = parsed_url.scheme
        if scheme not in ("http", "https"):
            raise ValueError("Service URL must start with http:// or https://")
        if not parsed_url.hostname:
            raise ValueError("Service URL must include a hostname")
        self._scheme = scheme
        self._netloc = parsed_url.netloc
        self._hostname = parsed_url.hostname
        self._port = parsed_url.port or (443 if scheme == "https" else 80)
        self._path = parsed_url.path or "/"
        self._default_headers = headers
        self._default_timeout_secs = default_timeout_secs
        self._keep_unrecognized_values = keep_unrecognized_values
        self._ssl_context = ssl_context

    def invoke_remote(
        self,
        method: Method[Request, Response],
        request: Request,
        headers: HeadersInit = None,
        *,
        http_method: Literal["POST", "GET"] = "POST",
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        on_headers: Callable[[Headers], None] | None = None,
    ) -> Response:
        """Synchronously invokes ``method`` on the remote server over HTTP/1.1.

        Args:
            method: Generated unary :class:`Method` descriptor.
            request: Request payload to serialize and send.
            headers: Additional per-call HTTP headers overriding matching client
                default header keys.
            http_method: HTTP method (``"POST"`` by default, or ``"GET"`` for
                cacheable query-string requests).
            timeout_secs: Relative timeout in seconds for this call.
            deadline: Absolute deadline (``datetime``, Skir ``Timestamp``, or
                Unix epoch seconds ``float``).
            on_headers: Optional callback invoked once HTTP response headers
                arrive.
        """
        _ensure_unary_method(method)
        effective_timeout = _resolve_timeout_secs(
            method_name=method.name,
            timeout_secs=timeout_secs,
            deadline=deadline,
            default_timeout_secs=self._default_timeout_secs,
        )

        body = _encode_request_body(method, request)
        merged_headers = self._resolve_sync_headers(method, headers)

        if http_method == "GET":
            target_path = f"{self._path}?{quote(body, safe='')}"
            body_bytes: bytes | None = None
            wire_headers = dict(merged_headers.items())
        elif http_method == "POST":
            target_path = self._path
            body_bytes = body.encode("utf-8")
            wire_headers = {
                **dict(merged_headers.items()),
                "content-type": "text/plain; charset=utf-8",
                "content-length": str(len(body_bytes)),
            }
        else:
            raise ValueError(f"Unsupported http_method: {http_method!r}")

        conn_kwargs: dict[str, Any] = {}
        if effective_timeout is not None:
            conn_kwargs["timeout"] = effective_timeout
        if self._scheme == "https":
            if self._ssl_context is not None:
                conn_kwargs["context"] = self._ssl_context
            conn: http.client.HTTPConnection = http.client.HTTPSConnection(
                self._netloc, **conn_kwargs
            )
        else:
            conn = http.client.HTTPConnection(self._netloc, **conn_kwargs)

        try:
            conn.request(
                http_method,
                target_path,
                body=body_bytes,
                headers=wire_headers,
            )
            response = conn.getresponse()
            status_code = response.status
            resp_headers = Headers(response.getheaders())
            if on_headers is not None:
                on_headers(resp_headers)
            response_data = response.read().decode("utf-8", errors="ignore")
        except RpcError:
            raise
        except (TimeoutError, socket.timeout) as exc:
            raise RpcError(
                "deadline_exceeded",
                f"Deadline exceeded calling {method.name}",
                cause=exc,
            ) from exc
        except OSError as exc:
            raise RpcError(
                "unavailable",
                f"Network error calling {method.name}: {exc}",
                cause=exc,
            ) from exc
        finally:
            conn.close()

        return self._decode_or_raise(
            method=method,
            status_code=status_code,
            resp_headers=resp_headers,
            response_data=response_data,
        )

    @overload
    async def invoke_remote_async(
        self,
        method: Method[Request, Response],
        request: Request,
        headers: HeadersInit = None,
        *,
        http_method: Literal["POST", "GET"] = "POST",
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        on_headers: Callable[[Headers], None] | None = None,
    ) -> Response: ...

    @overload
    async def invoke_remote_async(
        self,
        aiohttp_client_session: _AiohttpClientSession,
        method: Method[Request, Response],
        request: Request,
        headers: HeadersInit = None,
    ) -> Response: ...

    async def invoke_remote_async(
        self,
        *args: Any,
        headers: HeadersInit = None,
        http_method: Literal["POST", "GET"] = "POST",
        timeout_secs: float | None = None,
        deadline: DeadlineInput | None = None,
        on_headers: Callable[[Headers], None] | None = None,
    ) -> Any:
        """Asynchronously invokes ``method`` on the remote server over HTTP/1.1
        (``"POST"`` by default, or ``"GET"`` via ``http_method="GET"``).

        Can be called directly with zero third-party dependencies::

            response = await client.invoke_remote_async(
                method,
                request,
                headers=...,
                http_method="POST",
                timeout_secs=5.0,
            )

        Also accepts the legacy ``aiohttp.ClientSession`` first-argument form::

            response = await client.invoke_remote_async(session, method, request, headers)
        """
        if len(args) < 2:
            raise TypeError(
                "invoke_remote_async() missing required positional arguments"
            )

        first_arg = args[0]
        if not isinstance(first_arg, Method) and hasattr(first_arg, "post"):
            if len(args) < 3 or len(args) > 4:
                raise TypeError(
                    "Legacy invoke_remote_async(session, method, request, [headers]) expects 3 or 4 positional arguments"
                )
            legacy_hdrs = cast(HeadersInit, args[3]) if len(args) == 4 else headers
            return await self._invoke_with_aiohttp_session(
                session=cast(_AiohttpClientSession, first_arg),
                method=cast(Method[Any, Any], args[1]),
                request=args[2],
                headers=legacy_hdrs,
            )

        if len(args) > 3:
            raise TypeError(
                "invoke_remote_async(method, request, [headers]) takes at most 3 positional arguments"
            )
        method = cast(Method[Any, Any], first_arg)
        request = args[1]
        per_call_headers = cast(HeadersInit, args[2]) if len(args) == 3 else headers
        _ensure_unary_method(method)

        effective_timeout = _resolve_timeout_secs(
            method_name=method.name,
            timeout_secs=timeout_secs,
            deadline=deadline,
            default_timeout_secs=self._default_timeout_secs,
        )
        body = _encode_request_body(method, request)
        merged_headers = await self._resolve_async_headers(method, per_call_headers)

        try:
            coro = self._send_asyncio_http1(
                http_method=http_method,
                body=body,
                merged_headers=merged_headers,
            )
            if effective_timeout is not None:
                status_code, resp_headers, response_data = await asyncio.wait_for(
                    coro, timeout=effective_timeout
                )
            else:
                status_code, resp_headers, response_data = await coro
        except asyncio.TimeoutError as exc:
            raise RpcError(
                "deadline_exceeded",
                f"Deadline exceeded calling {method.name}",
                cause=exc,
            ) from exc
        except asyncio.CancelledError:
            raise
        except RpcError:
            raise
        except OSError as exc:
            raise RpcError(
                "unavailable",
                f"Network error calling {method.name}: {exc}",
                cause=exc,
            ) from exc

        if on_headers is not None:
            on_headers(resp_headers)

        return self._decode_or_raise(
            method=method,
            status_code=status_code,
            resp_headers=resp_headers,
            response_data=response_data,
        )

    def close(self) -> None:
        """No-op close method for lifecycle symmetry with `StreamingRpcClient`."""

    async def aclose(self) -> None:
        """No-op async close method for lifecycle symmetry with `StreamingRpcClient`."""

    def __enter__(self) -> "SimpleRpcClient":
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    async def __aenter__(self) -> "SimpleRpcClient":
        return self

    async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        await self.aclose()

    def _resolve_sync_headers(
        self,
        method: Method[Any, Any],
        per_call: HeadersInit,
    ) -> Headers:
        base = Headers()
        if callable(self._default_headers):
            provided = self._default_headers(method)
            if inspect.isawaitable(provided):
                if inspect.iscoroutine(provided):
                    provided.close()
                raise TypeError(
                    "Async headers provider cannot be used with synchronous invoke_remote(); "
                    "use invoke_remote_async() instead"
                )
            base = override_headers(base, cast(HeadersInit, provided))
        elif self._default_headers is not None:
            base = override_headers(base, self._default_headers)
        return override_headers(base, per_call)

    async def _resolve_async_headers(
        self,
        method: Method[Any, Any],
        per_call: HeadersInit,
    ) -> Headers:
        base = Headers()
        if callable(self._default_headers):
            provided = self._default_headers(method)
            if inspect.isawaitable(provided):
                resolved = await cast(Awaitable[HeadersInit], provided)
            else:
                resolved = cast(HeadersInit, provided)
            base = override_headers(base, resolved)
        elif self._default_headers is not None:
            base = override_headers(base, self._default_headers)
        return override_headers(base, per_call)

    async def _invoke_with_aiohttp_session(
        self,
        session: _AiohttpClientSession,
        method: Method[Request, Response],
        request: Request,
        headers: HeadersInit,
    ) -> Response:
        _ensure_unary_method(method)
        body = _encode_request_body(method, request)
        body_bytes = body.encode("utf-8")
        merged = await self._resolve_async_headers(method, headers)
        request_headers = {
            **dict(merged.items()),
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": str(len(body_bytes)),
        }
        url = f"{self._scheme}://{self._netloc}{self._path}"
        async with session.post(
            url,
            data=body_bytes,
            headers=request_headers,
        ) as response:
            status_code = response.status
            raw_hdrs = (
                list(response.headers.items())
                if hasattr(response.headers, "items")
                else []
            )
            resp_headers = Headers(raw_hdrs)
            response_data = await response.text(encoding="utf-8", errors="ignore")

        return self._decode_or_raise(
            method=method,
            status_code=status_code,
            resp_headers=resp_headers,
            response_data=response_data,
        )

    async def _send_asyncio_http1(
        self,
        *,
        http_method: Literal["POST", "GET"],
        body: str,
        merged_headers: Headers,
    ) -> tuple[int, Headers, str]:
        ssl_arg: ssl.SSLContext | bool | None = None
        if self._scheme == "https":
            ssl_arg = self._ssl_context if self._ssl_context is not None else True

        reader, writer = await asyncio.open_connection(
            self._hostname,
            self._port,
            ssl=ssl_arg,
            server_hostname=self._hostname if self._scheme == "https" else None,
        )
        try:
            if http_method == "GET":
                target = f"{self._path}?{quote(body, safe='')}"
                body_bytes = b""
            elif http_method == "POST":
                target = self._path
                body_bytes = body.encode("utf-8")
            else:
                raise ValueError(f"Unsupported http_method: {http_method!r}")

            lines = [
                f"{http_method} {target} HTTP/1.1",
                f"Host: {self._netloc}",
                "Connection: close",
            ]
            for k, v in merged_headers.multi_items():
                if k in ("host", "connection", "content-type", "content-length"):
                    continue
                lines.append(f"{k}: {v}")
            if http_method == "POST":
                lines.append("Content-Type: text/plain; charset=utf-8")
                lines.append(f"Content-Length: {len(body_bytes)}")
            raw_head = ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1")
            writer.write(raw_head + body_bytes)
            await writer.drain()

            status_line = await reader.readline()
            if not status_line:
                raise RpcError("unavailable", "Empty HTTP response from server")
            parts = (
                status_line.decode("latin-1", errors="replace").strip().split(" ", 2)
            )
            if len(parts) < 2 or not parts[1].isdigit():
                raise RpcError(
                    "internal",
                    f"Malformed HTTP status line: {status_line!r}",
                )
            status_code = int(parts[1])

            resp_headers = Headers()
            while True:
                hline = await reader.readline()
                if hline in (b"\r\n", b"\n", b""):
                    break
                decoded_line = hline.decode("latin-1", errors="replace").rstrip("\r\n")
                colon = decoded_line.find(":")
                if colon > 0:
                    resp_headers.append(
                        decoded_line[:colon].strip(),
                        decoded_line[colon + 1 :].strip(),
                    )

            transfer_encoding = (resp_headers.get("transfer-encoding") or "").lower()
            content_length_raw = resp_headers.get("content-length")

            if "chunked" in transfer_encoding:
                chunks: list[bytes] = []
                while True:
                    size_line = await reader.readline()
                    if not size_line:
                        break
                    size_str = size_line.decode("latin-1").strip().split(";", 1)[0]
                    chunk_size = int(size_str, 16)
                    if chunk_size == 0:
                        # Consume trailing CRLF / trailers
                        while True:
                            trl = await reader.readline()
                            if trl in (b"\r\n", b"\n", b""):
                                break
                        break
                    data = await reader.readexactly(chunk_size)
                    chunks.append(data)
                    await reader.readexactly(2)
                raw_body = b"".join(chunks)
            elif content_length_raw is not None and content_length_raw.isdigit():
                length = int(content_length_raw)
                raw_body = await reader.readexactly(length) if length > 0 else b""
            else:
                raw_body = await reader.read()

            return status_code, resp_headers, raw_body.decode("utf-8", errors="ignore")
        finally:
            writer.close()
            try:
                await writer.wait_closed()
            except Exception:
                pass

    def _decode_or_raise(
        self,
        *,
        method: Method[Request, Response],
        status_code: int,
        resp_headers: Headers,
        response_data: str,
    ) -> Response:
        if 200 <= status_code < 300:
            return method.response_serializer.from_json_code(
                response_data,
                keep_unrecognized_values=self._keep_unrecognized_values,
            )
        content_type = resp_headers.get("content-type") or ""
        message = f"HTTP status {status_code}"
        if re.match(r"text/plain\b", content_type) and response_data:
            message = f"{message}: {response_data}"
        raise RpcError(
            http_status_to_rpc_error_code(status_code),
            message,
            headers=resp_headers,
        )


ServiceClient = SimpleRpcClient
"""Alias for :class:`SimpleRpcClient`, retained for backward compatibility.

.. deprecated:: 1.1.2
    Use :class:`SimpleRpcClient` instead.
"""


def _ensure_unary_method(method: Any) -> None:
    if method.request_stream or method.response_stream:
        raise TypeError(
            f"SimpleRpcClient only supports unary Method descriptors, got streaming method '{method.name}'. "
            "Use StreamingRpcClient from 'skir-rpc' for streaming methods."
        )


def _encode_request_body(method: Method[Request, Any], request: Request) -> str:
    request_json = method.request_serializer.to_json_code(request)
    return ":".join([method.name, str(method.number), "", request_json])


def _resolve_timeout_secs(
    *,
    method_name: str,
    timeout_secs: float | None,
    deadline: DeadlineInput | None,
    default_timeout_secs: float | None,
) -> float | None:
    candidates: list[float] = []
    if timeout_secs is not None:
        candidates.append(timeout_secs)
    elif default_timeout_secs is not None and deadline is None:
        candidates.append(default_timeout_secs)

    if deadline is not None:
        if isinstance(deadline, Timestamp):
            deadline_epoch = deadline.unix_seconds
        elif isinstance(deadline, datetime.datetime):
            if deadline.tzinfo is None:
                deadline_epoch = deadline.timestamp()
            else:
                deadline_epoch = deadline.timestamp()
        else:
            deadline_epoch = float(deadline)
        candidates.append(deadline_epoch - time.time())

    if not candidates:
        return None
    remaining = min(candidates)
    if remaining <= 0:
        raise RpcError(
            "deadline_exceeded",
            f"Deadline exceeded before calling {method_name}",
        )
    return remaining
