import json
from typing import Any, Final, Literal, TypeAlias, TypeVar, cast

from skir._impl.headers import Headers, HeadersInit, to_headers
from skir._impl.serializer import Serializer

T = TypeVar("T")

RpcErrorCode: TypeAlias = Literal[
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
]
"""Canonical error status codes for SkirRPC, aligned 1:1 with the 16 non-OK
gRPC status codes (``1`` through ``16``).
"""

VALID_RPC_ERROR_CODES: Final[frozenset[str]] = frozenset(
    {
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
    }
)


def get_serializer_type_id(serializer: Serializer[Any]) -> str:
    """Computes a deterministic cross-language type identifier matching TypeScript's `getSerializerTypeId`."""
    desc = serializer.type_descriptor.as_json()
    if isinstance(desc, dict):
        sig = desc.get("type")
        if isinstance(sig, dict):
            kind = sig.get("kind")
            val = sig.get("value")
            if isinstance(kind, str):
                if isinstance(val, str):
                    return f"{kind}:{val}"
                return f"{kind}:{json.dumps(val, separators=(',', ':'))}"
    return "unknown"


class RpcError(RuntimeError):
    """Structured error raised by SkirRPC method handlers on the server and surfaced on the client.

    Subclasses `RuntimeError` for backwards compatibility with callers catching `RuntimeError`.
    """

    code: Final[RpcErrorCode]
    """Canonical :data:`RpcErrorCode` status string."""

    message: Final[str]
    """Human-readable error message (defaults to ``code`` when omitted)."""

    headers: Final[Headers]
    """Response headers or trailers associated with this error."""

    _skir_error_details: list[tuple[str, bytes]]

    def __init__(
        self,
        code: RpcErrorCode,
        message: str | None = None,
        *,
        headers: HeadersInit = None,
        cause: BaseException | None = None,
    ) -> None:
        resolved: RpcErrorCode = (
            cast(RpcErrorCode, code)
            if isinstance(code, str) and code in VALID_RPC_ERROR_CODES
            else "unknown"
        )
        resolved_msg = message if message is not None else resolved
        super().__init__(resolved_msg)
        self.code = resolved
        self.message = resolved_msg
        self.headers = to_headers(headers)
        self._skir_error_details = []
        if cause is not None:
            self.__cause__ = cause

    def with_detail(self, serializer: Serializer[T], value: T) -> "RpcError":
        """Attaches a typed Skir detail payload to this error and returns `self`."""
        type_id = get_serializer_type_id(serializer)
        payload = serializer.to_json_code(value).encode("utf-8")
        self._skir_error_details.append((type_id, payload))
        return self

    def get_detail(
        self,
        serializer: Serializer[T],
        *,
        keep_unrecognized_values: bool = True,
    ) -> T | None:
        """Decodes the first attached detail matching `serializer`, or `None`."""
        target_id = get_serializer_type_id(serializer)
        for entry_id, payload in self._skir_error_details:
            if entry_id == target_id:
                return serializer.from_bytes(
                    payload,
                    keep_unrecognized_values=keep_unrecognized_values,
                )
        return None

    def get_details(
        self,
        serializer: Serializer[T],
        *,
        keep_unrecognized_values: bool = True,
    ) -> list[T]:
        """Decodes all attached details matching `serializer`."""
        target_id = get_serializer_type_id(serializer)
        out: list[T] = []
        for entry_id, payload in self._skir_error_details:
            if entry_id == target_id:
                out.append(
                    serializer.from_bytes(
                        payload,
                        keep_unrecognized_values=keep_unrecognized_values,
                    )
                )
        return out

    def __repr__(self) -> str:
        return f"RpcError({self.code!r}, {self.message!r})"


def http_status_to_rpc_error_code(http_status: int) -> RpcErrorCode:
    if http_status in (400, 422):
        return "invalid_argument"
    if http_status == 401:
        return "unauthenticated"
    if http_status == 403:
        return "permission_denied"
    if http_status == 404:
        return "not_found"
    if http_status == 409:
        return "already_exists"
    if http_status == 412:
        return "failed_precondition"
    if http_status == 416:
        return "out_of_range"
    if http_status == 429:
        return "resource_exhausted"
    if http_status == 499:
        return "cancelled"
    if http_status == 501:
        return "unimplemented"
    if http_status in (502, 503):
        return "unavailable"
    if http_status in (408, 504):
        return "deadline_exceeded"
    return "failed_precondition" if 400 <= http_status < 500 else "internal"


_ERROR_CODE_TO_HTTP_STATUS: Final[dict[str, int]] = {
    "cancelled": 499,
    "unknown": 500,
    "invalid_argument": 400,
    "deadline_exceeded": 504,
    "not_found": 404,
    "already_exists": 409,
    "permission_denied": 403,
    "resource_exhausted": 429,
    "failed_precondition": 400,
    "aborted": 409,
    "out_of_range": 400,
    "unimplemented": 501,
    "internal": 500,
    "unavailable": 503,
    "data_loss": 500,
    "unauthenticated": 401,
}


def rpc_error_code_to_http_status(code: RpcErrorCode) -> int:
    return _ERROR_CODE_TO_HTTP_STATUS.get(code, 500)
