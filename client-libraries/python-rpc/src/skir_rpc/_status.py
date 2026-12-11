from typing import Final, Literal, TypeAlias, Union, cast
from urllib.parse import unquote

from skir import RpcError, RpcErrorCode, ServiceError
from skir._impl.rpc_error import (
    http_status_to_rpc_error_code,
    rpc_error_code_to_http_status,
)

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


def service_error_to_rpc_error(err: ServiceError) -> RpcError:
    return RpcError(
        http_status_to_rpc_error_code(err.status_code),
        err.message,
        cause=err,
    )


def encode_status_message(message: str) -> str:
    """Percent-encodes `%`, non-ASCII, and control chars for `skir-message` / `skir-detail`."""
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
    "RpcError",
    "RpcErrorCode",
    "RpcStatusCode",
    "decode_status_message",
    "encode_status_message",
    "http_status_to_rpc_error_code",
    "parse_rpc_status_code",
    "rpc_error_code_to_http_status",
    "rpc_status_code_to_wire_number",
    "service_error_to_rpc_error",
]
