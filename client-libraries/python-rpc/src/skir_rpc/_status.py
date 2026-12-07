import base64
import struct
from collections.abc import Sequence
from dataclasses import dataclass
from typing import Final, Literal, TypeAlias, TypeVar, Union, cast
from urllib.parse import unquote

from skir import RpcError, RpcErrorCode, Serializer, ServiceError
from skir._impl.rpc_error import (
    get_serializer_type_id,
    http_status_to_rpc_error_code,
    rpc_error_code_to_http_status,
)

T = TypeVar("T")

RpcStatusCode: TypeAlias = Union[Literal["ok"], RpcErrorCode]

_WIRE_NUMBER_TO_STATUS_CODE: Final[tuple[RpcStatusCode, ...]] = (
    "ok",
    "cancelled",
    "unknown",
    "invalid_argument",
    "deadline_exceeded",
    "not_found",
    "already_exists",
    "permission_denied",
    "resource_exhausted",
    "failed_precondition",
    "aborted",
    "out_of_range",
    "unimplemented",
    "internal",
    "unavailable",
    "data_loss",
    "unauthenticated",
)

_STATUS_CODE_TO_WIRE_NUMBER: Final[dict[str, int]] = {
    code: idx for idx, code in enumerate(_WIRE_NUMBER_TO_STATUS_CODE)
}


@dataclass(frozen=True)
class PackedErrorDetail:
    """Serialized error detail attached to an `RpcError`."""

    type_id: str
    payload: bytes


def rpc_status_code_to_wire_number(code: RpcStatusCode) -> int:
    return _STATUS_CODE_TO_WIRE_NUMBER.get(code, 2)


def parse_rpc_status_code(raw: str | int | None) -> RpcStatusCode:
    if raw is None or raw == "":
        return "unknown"
    if isinstance(raw, int) and not isinstance(raw, bool):
        if 0 <= raw < len(_WIRE_NUMBER_TO_STATUS_CODE):
            return _WIRE_NUMBER_TO_STATUS_CODE[raw]
        return "unknown"
    if isinstance(raw, str):
        if raw.isdigit():
            parsed = int(raw)
            if 0 <= parsed < len(_WIRE_NUMBER_TO_STATUS_CODE):
                return _WIRE_NUMBER_TO_STATUS_CODE[parsed]
            return "unknown"
        normalized = raw.strip().lower()
        if normalized in _STATUS_CODE_TO_WIRE_NUMBER:
            return cast(RpcStatusCode, normalized)
    return "unknown"


def pack_error_detail(serializer: Serializer[T], value: T) -> PackedErrorDetail:
    return PackedErrorDetail(
        type_id=get_serializer_type_id(serializer),
        payload=serializer.to_json_code(value).encode("utf-8"),
    )


def encode_error_details_wire(details: Sequence[PackedErrorDetail]) -> bytes:
    """Encodes `PackedErrorDetail` entries into `[count: u16 BE] ([id_len: u16 BE][id][len: u32 BE][payload])*`."""
    parts = [struct.pack("!H", len(details))]
    for item in details:
        id_bytes = item.type_id.encode("utf-8")
        parts.append(struct.pack("!H", len(id_bytes)))
        parts.append(id_bytes)
        parts.append(struct.pack("!I", len(item.payload)))
        parts.append(item.payload)
    return b"".join(parts)


def decode_error_details_wire(
    buf: bytes | bytearray | memoryview,
) -> list[PackedErrorDetail]:
    raw = bytes(buf)
    if len(raw) < 2:
        return []
    (count,) = struct.unpack_from("!H", raw, 0)
    offset = 2
    out: list[PackedErrorDetail] = []
    for _ in range(count):
        if offset + 2 > len(raw):
            break
        (id_len,) = struct.unpack_from("!H", raw, offset)
        offset += 2
        if offset + id_len + 4 > len(raw):
            break
        type_id = raw[offset : offset + id_len].decode("utf-8", errors="replace")
        offset += id_len
        (payload_len,) = struct.unpack_from("!I", raw, offset)
        offset += 4
        if offset + payload_len > len(raw):
            break
        payload = raw[offset : offset + payload_len]
        offset += payload_len
        out.append(PackedErrorDetail(type_id=type_id, payload=payload))
    return out


def encode_error_details_base64(details: Sequence[PackedErrorDetail]) -> str:
    return base64.b64encode(encode_error_details_wire(details)).decode("ascii")


def decode_error_details_base64(b64: str) -> list[PackedErrorDetail]:
    padded = b64 + ("=" * ((4 - len(b64) % 4) % 4))
    return decode_error_details_wire(base64.b64decode(padded))


def attach_packed_error_details(
    err: RpcError,
    details: Sequence[PackedErrorDetail] | None,
) -> RpcError:
    if details:
        err._skir_error_details = [(d.type_id, d.payload) for d in details]
    return err


def get_packed_error_details(err: RpcError) -> list[PackedErrorDetail]:
    raw_list = getattr(err, "_skir_error_details", None) or []
    return [
        PackedErrorDetail(type_id=tid, payload=payload) for tid, payload in raw_list
    ]


def service_error_to_rpc_error(err: ServiceError) -> RpcError:
    return RpcError(
        http_status_to_rpc_error_code(err.status_code),
        err.message,
        cause=err,
    )


def encode_status_message(message: str) -> str:
    """Percent-encodes `%`, non-ASCII, and control characters for HTTP/2 `skir-message` header/trailer safety."""
    out: list[str] = []
    for ch in message:
        code = ord(ch)
        if (0x20 <= code <= 0x24) or (0x26 <= code <= 0x7E):
            out.append(ch)
        else:
            for b in ch.encode("utf-8"):
                out.append(f"%{b:02X}")
    return "".join(out)


def decode_status_message(encoded: str | None) -> str:
    if not encoded:
        return ""
    try:
        return unquote(encoded, errors="strict")
    except UnicodeDecodeError:
        return unquote(encoded, errors="replace")


__all__ = [
    "PackedErrorDetail",
    "RpcError",
    "RpcErrorCode",
    "RpcStatusCode",
    "attach_packed_error_details",
    "decode_error_details_base64",
    "decode_error_details_wire",
    "decode_status_message",
    "encode_error_details_base64",
    "encode_error_details_wire",
    "encode_status_message",
    "get_packed_error_details",
    "get_serializer_type_id",
    "http_status_to_rpc_error_code",
    "pack_error_detail",
    "parse_rpc_status_code",
    "rpc_error_code_to_http_status",
    "rpc_status_code_to_wire_number",
    "service_error_to_rpc_error",
]
