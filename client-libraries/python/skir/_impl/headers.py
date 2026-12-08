from collections.abc import Iterable, Iterator, Mapping, Sequence
from typing import Any, ClassVar, Optional, TypeAlias, Union


class Headers(Mapping[str, str]):
    """Immutable case-insensitive, multi-value HTTP/RPC headers container.

    Supports standard read-only Python mapping operations (`headers["authorization"]`,
    `headers.get("authorization")`, `"x-key" in headers`), multi-value lookups
    (`headers.get_list("x-tag")`, `headers.multi_items()`), static factory helpers
    (`Headers.empty()`, `Headers.of(...)`, `Headers.from_dict(...)`), non-mutating
    copy helpers (`with_set`, `with_appended`, `without`, `overridden_with`,
    `merged_with`), and incremental construction via :class:`Headers.Builder`
    (`Headers.builder()`).
    """

    __slots__ = ("_entries",)

    _EMPTY: ClassVar[Optional["Headers"]] = None
    _entries: dict[str, tuple[str, ...]]

    class Builder:
        """Mutable builder for constructing an immutable :class:`Headers` instance
        (also used for staging outgoing response headers and trailers on
        ``ServerCallContext``).
        """

        __slots__ = ("_entries",)

        _entries: dict[str, list[str]]

        def __init__(self, init: "HeadersInit" = None) -> None:
            self._entries = {}
            self._populate(init)

        def _populate(self, init: "HeadersInit") -> None:
            if init is None:
                return
            if isinstance(init, Headers):
                for key, values in init._entries.items():
                    if values:
                        self._entries.setdefault(key, []).extend(values)
            elif isinstance(init, Headers.Builder):
                for key, values in init._entries.items():
                    if values:
                        self._entries.setdefault(key, []).extend(values)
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
            k = key.strip().lower()
            values = self._entries.get(k)
            if not values:
                raise KeyError(key)
            return ", ".join(values)

        def __setitem__(self, key: str, value: str) -> None:
            self.set(key, value)

        def __delitem__(self, key: str) -> None:
            k = key.strip().lower()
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
            return key.strip().lower() in self._entries

        def get(self, key: str, default: str | None = None) -> str | None:
            vals = self._entries.get(key.strip().lower())
            return ", ".join(vals) if vals else default

        def get_first(self, key: str) -> str | None:
            vals = self._entries.get(key.strip().lower())
            return vals[0] if vals else None

        def get_list(self, key: str) -> list[str]:
            vals = self._entries.get(key.strip().lower())
            return list(vals) if vals else []

        def get_all(self, key: str) -> list[str]:
            return self.get_list(key)

        def set(self, key: str, value: str) -> "Headers.Builder":
            """Replaces any existing values for ``key`` with ``[value]``."""
            k = key.strip().lower()
            if k:
                self._entries[k] = [str(value)]
            return self

        def append(self, key: str, value: str) -> "Headers.Builder":
            """Appends an additional value for ``key``."""
            k = key.strip().lower()
            if k:
                bucket = self._entries.get(k)
                if bucket is None:
                    self._entries[k] = [str(value)]
                else:
                    bucket.append(str(value))
            return self

        def add(self, key: str, value: str) -> "Headers.Builder":
            """Alias for :meth:`append`."""
            return self.append(key, value)

        def delete(self, key: str) -> "Headers.Builder":
            """Removes all values for ``key`` if present (no-op if absent)."""
            self._entries.pop(key.strip().lower(), None)
            return self

        def clear(self) -> "Headers.Builder":
            """Removes all staged headers."""
            self._entries.clear()
            return self

        def multi_items(self) -> list[tuple[str, str]]:
            out: list[tuple[str, str]] = []
            for k, vals in self._entries.items():
                for v in vals:
                    out.append((k, v))
            return out

        def to_multi_dict(self) -> dict[str, list[str]]:
            return {k: list(v) for k, v in self._entries.items()}

        def build(self) -> "Headers":
            """Builds an immutable :class:`Headers` snapshot of the staged entries."""
            if not self._entries:
                return Headers.empty()
            return Headers._from_normalized(
                {k: tuple(v) for k, v in self._entries.items() if v}
            )

    def __init__(self, init: "HeadersInit" = None) -> None:
        if init is None:
            self._entries = {}
        elif isinstance(init, Headers):
            self._entries = dict(init._entries)
        else:
            b = Headers.Builder(init)
            self._entries = {k: tuple(v) for k, v in b._entries.items() if v}

    @classmethod
    def _from_normalized(cls, entries: dict[str, tuple[str, ...]]) -> "Headers":
        inst = object.__new__(cls)
        inst._entries = entries
        return inst

    @classmethod
    def empty(cls) -> "Headers":
        """Returns the shared empty immutable :class:`Headers` singleton."""
        if cls._EMPTY is None:
            cls._EMPTY = cls._from_normalized({})
        return cls._EMPTY

    @classmethod
    def builder(cls, init: "HeadersInit" = None) -> "Headers.Builder":
        """Creates a new mutable :class:`Headers.Builder`, optionally seeded with ``init``."""
        return cls.Builder(init)

    @classmethod
    def of(cls, *pairs: tuple[str, str], **kwargs: str) -> "Headers":
        """Constructs an immutable :class:`Headers` from ``(name, value)`` pairs and/or keyword arguments."""
        b = cls.Builder()
        for k, v in pairs:
            b.append(k, v)
        for k, v in kwargs.items():
            b.append(k, v)
        return b.build()

    @classmethod
    def from_dict(
        cls, mapping: Mapping[str, Union[str, Sequence[str], None]]
    ) -> "Headers":
        """Constructs an immutable :class:`Headers` from a mapping."""
        return cls(mapping)

    def __getitem__(self, key: str) -> str:
        k = key.strip().lower()
        values = self._entries.get(k)
        if not values:
            raise KeyError(key)
        return ", ".join(values)

    def __iter__(self) -> Iterator[str]:
        return iter(self._entries)

    def __len__(self) -> int:
        return len(self._entries)

    def __contains__(self, key: object) -> bool:
        if not isinstance(key, str):
            return False
        return key.strip().lower() in self._entries

    def __eq__(self, other: Any) -> bool:
        if isinstance(other, Headers):
            return self._entries == other._entries
        if isinstance(other, Mapping):
            return dict(self.items()) == {
                str(k).strip().lower(): str(v) for k, v in other.items()
            }
        return NotImplemented

    def __hash__(self) -> int:
        return hash(frozenset(self._entries.items()))

    def __repr__(self) -> str:
        pairs = ", ".join(f"{k!r}: {self[k]!r}" for k in self._entries)
        return f"Headers({{{pairs}}})"

    def get_first(self, key: str) -> str | None:
        """Returns the first value stored for ``key``, or ``None`` if absent."""
        vals = self._entries.get(key.strip().lower())
        return vals[0] if vals else None

    def get_list(self, key: str) -> list[str]:
        """Returns a list of all individual values stored for ``key``."""
        vals = self._entries.get(key.strip().lower())
        return list(vals) if vals else []

    def get_all(self, key: str) -> list[str]:
        """Alias for :meth:`get_list`."""
        return self.get_list(key)

    def multi_items(self) -> list[tuple[str, str]]:
        """Returns all ``(lowercase_key, value)`` pairs preserving duplicates."""
        out: list[tuple[str, str]] = []
        for k, vals in self._entries.items():
            for v in vals:
                out.append((k, v))
        return out

    def to_multi_dict(self) -> dict[str, list[str]]:
        """Returns a copy of the underlying ``{lowercase_key: [values...]}`` dictionary."""
        return {k: list(v) for k, v in self._entries.items()}

    def to_builder(self) -> "Headers.Builder":
        """Returns a mutable :class:`Headers.Builder` pre-populated with these headers."""
        return Headers.Builder(self)

    def with_set(self, key: str, value: str) -> "Headers":
        """Returns a new :class:`Headers` with ``key`` replaced by ``[value]``."""
        return self.to_builder().set(key, value).build()

    def with_appended(self, key: str, value: str) -> "Headers":
        """Returns a new :class:`Headers` with ``value`` appended to ``key``."""
        return self.to_builder().append(key, value).build()

    def without(self, key: str) -> "Headers":
        """Returns a new :class:`Headers` with all values for ``key`` removed."""
        if key.strip().lower() not in self._entries:
            return self
        return self.to_builder().delete(key).build()

    def overridden_with(self, extra: "HeadersInit" = None) -> "Headers":
        """Returns a new :class:`Headers` where any key in ``extra`` replaces matching keys."""
        return override_headers(self, extra)

    def merged_with(self, extra: "HeadersInit" = None) -> "Headers":
        """Returns a new :class:`Headers` with all entries from ``extra`` appended."""
        return merge_headers(self, extra)

    def copy(self) -> "Headers":
        """Returns this immutable :class:`Headers` instance."""
        return self


HeadersBuilder = Headers.Builder

HeadersInit: TypeAlias = Union[
    Headers,
    Headers.Builder,
    Mapping[str, Union[str, Sequence[str], None]],
    Iterable[tuple[str, str]],
    None,
]
"""Accepted initializer forms for HTTP/RPC :class:`Headers`."""


def to_headers(init: HeadersInit = None) -> Headers:
    """Converts any :data:`HeadersInit` value into an immutable :class:`Headers` instance."""
    if init is None:
        return Headers.empty()
    if isinstance(init, Headers):
        return init
    if isinstance(init, Headers.Builder):
        return init.build()
    return Headers(init)


def override_headers(
    base: Union[Headers, Headers.Builder], extra: HeadersInit = None
) -> Headers:
    """Returns an immutable :class:`Headers` starting from ``base`` where any key
    present in ``extra`` replaces matching keys from ``base`` (preserving
    multi-values within ``extra``).
    """
    base_hdrs = base.build() if isinstance(base, Headers.Builder) else base
    if extra is None:
        return base_hdrs
    parsed = to_headers(extra)
    if not parsed._entries:
        return base_hdrs
    if not base_hdrs._entries:
        return parsed
    b = base_hdrs.to_builder()
    for k in parsed._entries:
        b.delete(k)
    for k, v in parsed.multi_items():
        b.append(k, v)
    return b.build()


def merge_headers(
    base: Union[Headers, Headers.Builder], extra: HeadersInit = None
) -> Headers:
    """Returns an immutable :class:`Headers` containing ``base`` with all entries from ``extra`` appended."""
    base_hdrs = base.build() if isinstance(base, Headers.Builder) else base
    if extra is None:
        return base_hdrs
    parsed = to_headers(extra)
    if not parsed._entries:
        return base_hdrs
    if not base_hdrs._entries:
        return parsed
    b = base_hdrs.to_builder()
    for k, v in parsed.multi_items():
        b.append(k, v)
    return b.build()
