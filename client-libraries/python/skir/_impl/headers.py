from collections.abc import Iterable, Iterator, Mapping, MutableMapping, Sequence
from typing import Any, TypeAlias, Union


class Headers(MutableMapping[str, str]):
    """Case-insensitive, multi-value HTTP/RPC headers container.

    Supports both standard Python mapping operations (`headers["authorization"]`,
    `headers.get("authorization")`, `"x-key" in headers`) and multi-value operations
    (`headers.append("x-tag", "a")`, `headers.get_list("x-tag")`).
    """

    __slots__ = ("_entries",)

    _entries: dict[str, list[str]]

    def __init__(self, init: "HeadersInit" = None) -> None:
        self._entries = {}
        if init is None:
            return
        if isinstance(init, Headers):
            for key, values in init._entries.items():
                self._entries[key] = list(values)
        elif isinstance(init, Mapping):
            for raw_key, raw_val in init.items():
                if raw_val is None:
                    continue
                if isinstance(raw_val, (str, bytes)):
                    self.set(
                        str(raw_key),
                        (
                            raw_val.decode("latin-1")
                            if isinstance(raw_val, bytes)
                            else raw_val
                        ),
                    )
                elif isinstance(raw_val, Sequence):
                    for item in raw_val:
                        self.append(str(raw_key), str(item))
                else:
                    self.set(str(raw_key), str(raw_val))
        else:
            for raw_key, raw_val in init:
                self.append(str(raw_key), str(raw_val))

    def __getitem__(self, key: str) -> str:
        k = key.lower()
        values = self._entries.get(k)
        if not values:
            raise KeyError(key)
        return ", ".join(values)

    def __setitem__(self, key: str, value: str) -> None:
        self.set(key, value)

    def __delitem__(self, key: str) -> None:
        k = key.lower()
        if k not in self._entries:
            raise KeyError(key)
        del self._entries[k]

    def __iter__(self) -> Iterator[str]:
        return iter(self._entries)

    def __len__(self) -> int:
        return len(self._entries)

    def __contains__(self, key: object) -> bool:
        if not isinstance(key, str):
            return False
        return key.lower() in self._entries

    def __eq__(self, other: Any) -> bool:
        if isinstance(other, Headers):
            return self._entries == other._entries
        if isinstance(other, Mapping):
            return dict(self.items()) == {
                str(k).lower(): str(v) for k, v in other.items()
            }
        return NotImplemented

    def __repr__(self) -> str:
        pairs = ", ".join(f"{k!r}: {self[k]!r}" for k in self._entries)
        return f"Headers({{{pairs}}})"

    def set(self, key: str, value: str) -> None:
        """Replaces any existing values for `key` with `[value]`."""
        self._entries[key.lower()] = [str(value)]

    def append(self, key: str, value: str) -> None:
        """Appends an additional value for `key`."""
        k = key.lower()
        bucket = self._entries.get(k)
        if bucket is None:
            self._entries[k] = [str(value)]
        else:
            bucket.append(str(value))

    def add(self, key: str, value: str) -> None:
        """Alias for `append(key, value)`."""
        self.append(key, value)

    def delete(self, key: str) -> None:
        """Removes all values for `key` if present (no-op if absent)."""
        self._entries.pop(key.lower(), None)

    def get_list(self, key: str) -> list[str]:
        """Returns a list of all individual values stored for `key`."""
        vals = self._entries.get(key.lower())
        return list(vals) if vals else []

    def get_all(self, key: str) -> list[str]:
        """Alias for `get_list(key)`."""
        return self.get_list(key)

    def multi_items(self) -> list[tuple[str, str]]:
        """Returns all `(lowercase_key, value)` pairs preserving duplicates."""
        out: list[tuple[str, str]] = []
        for k, vals in self._entries.items():
            for v in vals:
                out.append((k, v))
        return out

    def to_multi_dict(self) -> dict[str, list[str]]:
        """Returns a copy of the underlying `{lowercase_key: [values...]}` dictionary."""
        return {k: list(v) for k, v in self._entries.items()}

    def copy(self) -> "Headers":
        """Returns a shallow copy of this `Headers` object."""
        return Headers(self)


HeadersInit: TypeAlias = Union[
    Headers,
    Mapping[str, Union[str, Sequence[str], None]],
    Iterable[tuple[str, str]],
    None,
]
"""Accepted initializer forms for HTTP/RPC :class:`Headers`."""


def to_headers(init: HeadersInit = None) -> Headers:
    """Converts any :data:`HeadersInit` value into a fresh :class:`Headers` instance."""
    return Headers(init)


def override_headers(base: Headers, extra: HeadersInit = None) -> Headers:
    """Returns a copy of ``base`` where any key present in ``extra`` replaces
    matching keys from ``base`` (preserving multi-values within ``extra``).
    """
    out = base.copy()
    if extra is None:
        return out
    parsed = Headers(extra)
    for k in parsed._entries:
        out.delete(k)
    for k, v in parsed.multi_items():
        out.append(k, v)
    return out


def merge_headers(base: Headers, extra: HeadersInit = None) -> Headers:
    """Returns a copy of ``base`` with all entries from ``extra`` appended."""
    out = base.copy()
    if extra is None:
        return out
    parsed = Headers(extra)
    for k, v in parsed.multi_items():
        out.append(k, v)
    return out
