import re
from collections.abc import Iterable, Mapping, Sequence
from typing import Any, Final

from skir import Headers, HeadersInit
from skir._impl.headers import merge_headers, override_headers, to_headers

__all__ = [
    "Headers",
    "HeadersInit",
    "RESERVED_PROTOCOL_HEADERS",
    "headers_from_incoming_pairs",
    "headers_from_wire_multimap",
    "headers_to_outgoing_pairs",
    "headers_to_wire_multimap",
    "merge_headers",
    "override_headers",
    "to_headers",
]

VALID_HEADER_KEY: Final[re.Pattern[str]] = re.compile(r"^[a-z0-9._-]+$")

RESERVED_PROTOCOL_HEADERS: Final[frozenset[str]] = frozenset(
    {
        "content-type",
        "content-length",
        "content-encoding",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "upgrade",
        "host",
        "te",
        "skir-status",
        "skir-message",
        "skir-error-details-bin",
        "skir-encoding",
        "skir-accept-encoding",
        "skir-timeout",
    }
)


def headers_to_outgoing_pairs(
    headers: Headers | Headers.Builder,
) -> list[tuple[str, str]]:
    """Serializes user `Headers` into lowercase `(key, value)` pairs, filtering reserved protocol headers."""
    out: list[tuple[str, str]] = []
    for raw_key, value in headers.multi_items():
        k = raw_key.lower()
        if k in RESERVED_PROTOCOL_HEADERS or not VALID_HEADER_KEY.match(k):
            continue
        out.append((k, value))
    return out


def headers_to_wire_multimap(
    headers: Headers | Headers.Builder,
) -> dict[str, list[str]]:
    """Serializes user `Headers` to a `dict[str, list[str]]` for the `0x02` End-Of-Stream JSON envelope."""
    out: dict[str, list[str]] = {}
    for raw_key, values in headers.to_multi_dict().items():
        k = raw_key.lower()
        if k in RESERVED_PROTOCOL_HEADERS or not VALID_HEADER_KEY.match(k):
            continue
        if values:
            out[k] = list(values)
    return out


def headers_from_wire_multimap(
    record: Mapping[str, Sequence[Any]] | None,
) -> Headers:
    """Parses a `dict[str, list[str]]` from a `0x02` End-Of-Stream JSON envelope into `Headers`."""
    if not record or not isinstance(record, Mapping):
        return Headers.empty()
    headers = Headers.builder()
    for raw_key, vals in record.items():
        if not isinstance(raw_key, str):
            continue
        k = raw_key.lower()
        if (
            k in RESERVED_PROTOCOL_HEADERS
            or not VALID_HEADER_KEY.match(k)
            or not isinstance(vals, (list, tuple))
        ):
            continue
        for val in vals:
            if isinstance(val, str):
                headers.append(k, val)
    return headers.build()


def headers_from_incoming_pairs(
    pairs: Iterable[tuple[str | bytes, str | bytes]],
) -> Headers:
    """Converts incoming HTTP/1.1 or HTTP/2 `(key, value)` pairs into `Headers`, filtering protocol headers."""
    out = Headers.builder()
    for raw_key, raw_val in pairs:
        k_str = (
            raw_key.decode("latin-1", errors="ignore")
            if isinstance(raw_key, (bytes, bytearray))
            else str(raw_key)
        )
        if k_str.startswith(":"):
            continue
        k = k_str.lower()
        if k in RESERVED_PROTOCOL_HEADERS or not VALID_HEADER_KEY.match(k):
            continue
        v_str = (
            raw_val.decode("latin-1", errors="ignore")
            if isinstance(raw_val, (bytes, bytearray))
            else str(raw_val)
        )
        out.append(k, v_str)
    return out.build()
