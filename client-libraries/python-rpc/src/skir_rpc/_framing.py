import asyncio
import json
import struct
from collections import deque
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from typing import Any, Final, Generic, Literal, TypeVar, Union

from skir import Headers, RpcError, Serializer

from skir_rpc._compression import (
    IDENTITY_CODEC,
    CompressionCodec,
    run_compress,
    run_decompress,
)
from skir_rpc._headers import headers_from_wire_multimap, headers_to_wire_multimap
from skir_rpc._status import (
    PackedErrorDetail,
    RpcStatusCode,
    decode_error_details_base64,
    encode_error_details_base64,
    parse_rpc_status_code,
    rpc_status_code_to_wire_number,
)

T = TypeVar("T")

CONTENT_TYPE_SKIR: Final[str] = "application/skir"
DEFAULT_MAX_MESSAGE_BYTES: Final[int] = 4 * 1024 * 1024  # 4 MiB
DEFAULT_MIN_COMPRESSION_BYTES: Final[int] = 256

FRAME_FLAG_COMPRESSED: Final[int] = 0x01
FRAME_FLAG_END_STREAM: Final[int] = 0x02
FRAME_HEADER_BYTES: Final[int] = 5


@dataclass(frozen=True)
class EndStreamEnvelope:
    code: RpcStatusCode
    trailers: Headers
    message: str | None = None
    details: Sequence[PackedErrorDetail] | None = None


@dataclass(frozen=True)
class MessageFrame:
    kind: Literal["message"]
    payload: bytes


@dataclass(frozen=True)
class EndStreamFrame:
    kind: Literal["end-stream"]
    envelope: EndStreamEnvelope


DecodedFrame = Union[MessageFrame, EndStreamFrame]


def is_framed_content_type(content_type: str | None) -> bool:
    """Returns `True` if `content_type` identifies a SkirRPC framed stream (`application/skir`)."""
    if not content_type:
        return False
    media_type = content_type.split(";", 1)[0].strip().lower()
    return media_type == CONTENT_TYPE_SKIR


def serialize_message(serializer: Serializer[T], value: T) -> bytes:
    """Serializes a typed Skir message to compact Skir binary payload bytes."""
    return serializer.to_bytes(value)


def deserialize_message(
    serializer: Serializer[T],
    payload: bytes,
    keep_unrecognized_values: bool,
    max_nesting_depth: int = -1,
) -> T:
    """Deserializes raw uncompressed payload bytes via `serializer.from_bytes()` (JSON or Skir binary)."""
    try:
        return serializer.from_bytes(
            payload,
            keep_unrecognized_values=keep_unrecognized_values,
            max_nesting_depth=max_nesting_depth,
        )
    except Exception as exc:
        raise RpcError(
            "invalid_argument",
            f"Failed to decode Skir message: {exc}",
            cause=exc,
        ) from exc


def _build_raw_frame(flags: int, wire_payload: bytes) -> bytes:
    return struct.pack("!BI", flags, len(wire_payload)) + wire_payload


async def encode_envelope_frame(
    uncompressed_payload: bytes,
    *,
    codec: CompressionCodec = IDENTITY_CODEC,
    min_compression_bytes: int = DEFAULT_MIN_COMPRESSION_BYTES,
    max_send_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
) -> bytes:
    if len(uncompressed_payload) > max_send_message_bytes:
        raise RpcError(
            "resource_exhausted",
            f"Outbound message size ({len(uncompressed_payload)} bytes) exceeds maximum ({max_send_message_bytes} bytes)",
        )
    flags = 0
    wire_payload = uncompressed_payload
    if codec.name != "identity" and len(uncompressed_payload) >= min_compression_bytes:
        wire_payload = await run_compress(codec, uncompressed_payload)
        flags |= FRAME_FLAG_COMPRESSED
    return _build_raw_frame(flags, wire_payload)


async def encode_end_stream_frame(
    envelope: EndStreamEnvelope,
    *,
    codec: CompressionCodec = IDENTITY_CODEC,
    min_compression_bytes: int = DEFAULT_MIN_COMPRESSION_BYTES,
    max_send_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
) -> bytes:
    wire_obj: dict[str, Any] = {"code": rpc_status_code_to_wire_number(envelope.code)}
    if envelope.message:
        wire_obj["message"] = envelope.message
    if envelope.details:
        wire_obj["details"] = encode_error_details_base64(envelope.details)
    multi = headers_to_wire_multimap(envelope.trailers)
    if multi:
        wire_obj["trailers"] = multi

    uncompressed_payload = json.dumps(wire_obj, separators=(",", ":")).encode("utf-8")
    if len(uncompressed_payload) > max_send_message_bytes:
        raise RpcError(
            "resource_exhausted",
            f"End-of-stream frame ({len(uncompressed_payload)} bytes) exceeds maximum ({max_send_message_bytes} bytes)",
        )
    flags = FRAME_FLAG_END_STREAM
    wire_payload = uncompressed_payload
    if codec.name != "identity" and len(uncompressed_payload) >= min_compression_bytes:
        wire_payload = await run_compress(codec, uncompressed_payload)
        flags |= FRAME_FLAG_COMPRESSED
    return _build_raw_frame(flags, wire_payload)


def decode_end_stream_payload(payload: bytes) -> EndStreamEnvelope:
    try:
        parsed = json.loads(payload.decode("utf-8"))
    except Exception as exc:
        raise RpcError(
            "internal",
            f"Invalid JSON in SkirRPC end-of-stream frame: {exc}",
            cause=exc,
        ) from exc

    if not isinstance(parsed, dict):
        raise RpcError("internal", "Malformed SkirRPC end-of-stream frame payload")

    code = parse_rpc_status_code(parsed.get("code"))
    raw_msg = parsed.get("message")
    message = raw_msg if isinstance(raw_msg, str) else None

    details: list[PackedErrorDetail] | None = None
    raw_details = parsed.get("details")
    if isinstance(raw_details, str) and raw_details:
        try:
            details = decode_error_details_base64(raw_details)
        except Exception as exc:
            raise RpcError(
                "internal",
                f"Malformed error details in end-of-stream frame: {exc}",
                cause=exc,
            ) from exc

    trailers = headers_from_wire_multimap(parsed.get("trailers"))
    return EndStreamEnvelope(
        code=code,
        message=message,
        details=details,
        trailers=trailers,
    )


class FrameDecoder:
    """Stateful streaming decoder for 5-byte length-prefixed SkirRPC frames."""

    def __init__(
        self,
        *,
        max_receive_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
        codec: CompressionCodec = IDENTITY_CODEC,
    ) -> None:
        self._buffer = bytearray()
        self._end_stream_received = False
        self._max_receive_message_bytes = max_receive_message_bytes
        self._codec = codec

    @property
    def has_received_end_stream(self) -> bool:
        return self._end_stream_received

    async def push(self, chunk: bytes | bytearray | memoryview) -> list[DecodedFrame]:
        if not chunk:
            return []
        self._buffer.extend(chunk)
        frames: list[DecodedFrame] = []

        while len(self._buffer) >= FRAME_HEADER_BYTES:
            if self._end_stream_received:
                raise RpcError(
                    "internal",
                    "Received unexpected trailing bytes after End-Of-Stream frame",
                )
            flags, payload_len = struct.unpack_from("!BI", self._buffer, 0)
            unknown_flags = flags & ~(FRAME_FLAG_COMPRESSED | FRAME_FLAG_END_STREAM)
            if unknown_flags != 0:
                raise RpcError(
                    "internal",
                    f"Unsupported SkirRPC frame flags: 0x{flags:02x}",
                )

            is_compressed = (flags & FRAME_FLAG_COMPRESSED) != 0
            wire_cap = (
                max(
                    self._max_receive_message_bytes + 4096,
                    self._max_receive_message_bytes * 2,
                )
                if is_compressed
                else self._max_receive_message_bytes
            )
            if payload_len > wire_cap:
                raise RpcError(
                    "resource_exhausted",
                    f"Inbound frame length ({payload_len} bytes) exceeds maximum ({self._max_receive_message_bytes} bytes)",
                )

            total_frame_len = FRAME_HEADER_BYTES + payload_len
            if len(self._buffer) < total_frame_len:
                break

            wire_payload = bytes(self._buffer[FRAME_HEADER_BYTES:total_frame_len])
            del self._buffer[:total_frame_len]

            if is_compressed:
                if self._codec.name == "identity":
                    raise RpcError(
                        "internal",
                        "Received compressed frame (flag 0x01) without negotiated skir-encoding",
                    )
                uncompressed = await run_decompress(
                    self._codec,
                    wire_payload,
                    self._max_receive_message_bytes,
                )
            else:
                if len(wire_payload) > self._max_receive_message_bytes:
                    raise RpcError(
                        "resource_exhausted",
                        f"Inbound message ({len(wire_payload)} bytes) exceeds "
                        f"maximum ({self._max_receive_message_bytes} bytes)",
                    )
                uncompressed = wire_payload

            if (flags & FRAME_FLAG_END_STREAM) != 0:
                self._end_stream_received = True
                envelope = decode_end_stream_payload(uncompressed)
                frames.append(EndStreamFrame(kind="end-stream", envelope=envelope))
            else:
                frames.append(MessageFrame(kind="message", payload=uncompressed))

        return frames

    def finish(self) -> None:
        if len(self._buffer) > 0:
            raise RpcError(
                "internal",
                f"Truncated SkirRPC frame at end of stream ({len(self._buffer)} trailing bytes)",
            )


class AsyncPushQueue(Generic[T]):
    """Bounded async push queue with high/low water-mark backpressure hooks."""

    def __init__(
        self,
        *,
        high_water_mark: int = 16,
        on_pause: Callable[[], None] | None = None,
        on_resume: Callable[[], None] | None = None,
    ) -> None:
        self._items: deque[T] = deque()
        self._waiters: deque[
            asyncio.Future[tuple[Literal["item"], T] | tuple[Literal["done"], None]]
        ] = deque()
        self._closed = False
        self._error: BaseException | None = None
        self._paused = False
        self._high_water_mark = max(1, high_water_mark)
        self._low_water_mark = max(1, high_water_mark // 2)
        self._on_pause = on_pause
        self._on_resume = on_resume
        self._resume_waiters: deque[asyncio.Future[None]] = deque()

    @property
    def buffered_count(self) -> int:
        return len(self._items)

    @property
    def is_paused(self) -> bool:
        return self._paused

    async def push_async(
        self,
        item: T,
        cancel_event: asyncio.Event | None = None,
    ) -> None:
        if cancel_event is not None and cancel_event.is_set():
            raise RpcError("cancelled", "Stream cancelled")
        if self._error is not None:
            raise self._error
        if self._closed:
            raise RpcError("cancelled", "Stream is closed")
        self.push(item)
        if not self._paused:
            return
        loop = asyncio.get_running_loop()
        resume_fut: asyncio.Future[None] = loop.create_future()
        self._resume_waiters.append(resume_fut)
        if cancel_event is None:
            await resume_fut
            return
        cancel_task = asyncio.create_task(cancel_event.wait())
        try:
            done, _ = await asyncio.wait(
                {resume_fut, cancel_task},
                return_when=asyncio.FIRST_COMPLETED,
            )
            if cancel_task in done and not resume_fut.done():
                raise RpcError("cancelled", "Stream cancelled")
            await resume_fut
        finally:
            cancel_task.cancel()

    def push(self, item: T) -> None:
        if self._closed or self._error is not None:
            return
        while self._waiters:
            waiter = self._waiters.popleft()
            if not waiter.done():
                waiter.set_result(("item", item))
                return
        self._items.append(item)
        if not self._paused and len(self._items) >= self._high_water_mark:
            self._paused = True
            if self._on_pause is not None:
                self._on_pause()

    def close(self) -> None:
        if self._closed or self._error is not None:
            return
        self._closed = True
        while self._waiters:
            waiter = self._waiters.popleft()
            if not waiter.done():
                waiter.set_result(("done", None))
        while self._resume_waiters:
            rw = self._resume_waiters.popleft()
            if not rw.done():
                rw.set_result(None)

    def abort(self, error: BaseException) -> None:
        if self._error is not None:
            return
        self._error = error
        self._closed = True
        while self._waiters:
            waiter = self._waiters.popleft()
            if not waiter.done():
                waiter.set_exception(error)
        while self._resume_waiters:
            rw = self._resume_waiters.popleft()
            if not rw.done():
                rw.set_exception(error)

    def __aiter__(self) -> "AsyncPushQueue[T]":
        return self

    async def __anext__(self) -> T:
        if self._items:
            item = self._items.popleft()
            if self._paused and len(self._items) < self._low_water_mark:
                self._paused = False
                if self._on_resume is not None:
                    self._on_resume()
                while self._resume_waiters:
                    rw = self._resume_waiters.popleft()
                    if not rw.done():
                        rw.set_result(None)
            return item
        if self._error is not None:
            raise self._error
        if self._closed:
            raise StopAsyncIteration
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[
            tuple[Literal["item"], T] | tuple[Literal["done"], None]
        ] = loop.create_future()
        self._waiters.append(fut)
        tag, val = await fut
        if tag == "done":
            raise StopAsyncIteration
        return val  # type: ignore[return-value]
