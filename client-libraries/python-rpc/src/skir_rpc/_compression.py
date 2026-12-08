import inspect
import zlib
from collections.abc import Awaitable, Sequence
from typing import Protocol, Union, cast

from skir import RpcError

try:
    import brotli as _brotli
except ImportError:  # pragma: no cover
    _brotli = None  # type: ignore[assignment]


class CompressionCodec(Protocol):
    """Pluggable per-message compression codec negotiated via ``skir-encoding``
    and ``skir-accept-encoding`` headers.
    """

    @property
    def name(self) -> str:
        """Wire encoding name (e.g. ``"gzip"``, ``"deflate"``, ``"br"``, ``"zstd"``)."""
        ...

    def compress(self, payload: bytes) -> Union[bytes, Awaitable[bytes]]:
        """Compresses an uncompressed frame payload (sync or async)."""
        ...

    def decompress(
        self, payload: bytes, max_output_bytes: int
    ) -> Union[bytes, Awaitable[bytes]]:
        """Decompresses a compressed frame payload, raising
        ``RpcError("resource_exhausted", ...)`` if the output exceeds
        ``max_output_bytes``.
        """
        ...


class _IdentityCodec:
    name = "identity"

    def compress(self, payload: bytes) -> bytes:
        return payload

    def decompress(self, payload: bytes, max_output_bytes: int) -> bytes:
        if len(payload) > max_output_bytes:
            raise RpcError(
                "resource_exhausted",
                f"Message size ({len(payload)} bytes) exceeds maximum ({max_output_bytes} bytes)",
            )
        return payload


class _GzipCodec:
    name = "gzip"

    def compress(self, payload: bytes) -> bytes:
        comp = zlib.compressobj(level=6, method=zlib.DEFLATED, wbits=31)
        return comp.compress(payload) + comp.flush()

    def decompress(self, payload: bytes, max_output_bytes: int) -> bytes:
        return _decompress_zlib_bounded(
            payload, max_output_bytes, wbits=31, codec_name="gzip"
        )


class _DeflateCodec:
    name = "deflate"

    def compress(self, payload: bytes) -> bytes:
        comp = zlib.compressobj(level=6, method=zlib.DEFLATED, wbits=15)
        return comp.compress(payload) + comp.flush()

    def decompress(self, payload: bytes, max_output_bytes: int) -> bytes:
        try:
            return _decompress_zlib_bounded(
                payload, max_output_bytes, wbits=15, codec_name="deflate"
            )
        except RpcError as err:
            if err.code == "resource_exhausted":
                raise
            return _decompress_zlib_bounded(
                payload, max_output_bytes, wbits=-15, codec_name="deflate"
            )


class _BrotliCodec:
    name = "br"

    def compress(self, payload: bytes) -> bytes:
        if _brotli is None:
            raise RpcError(
                "unimplemented", "Brotli ('br') codec requires 'brotli' package"
            )
        return cast(bytes, _brotli.compress(payload, quality=4))

    def decompress(self, payload: bytes, max_output_bytes: int) -> bytes:
        if _brotli is None:
            raise RpcError(
                "unimplemented", "Brotli ('br') codec requires 'brotli' package"
            )
        dec = _brotli.Decompressor()
        out = bytearray()
        view = memoryview(payload)
        step = 16_384
        try:
            for idx in range(0, len(view), step):
                chunk = dec.process(bytes(view[idx : idx + step]))
                out.extend(chunk)
                if len(out) > max_output_bytes:
                    raise RpcError(
                        "resource_exhausted",
                        f"Decompressed 'br' message exceeds maximum size ({max_output_bytes} bytes)",
                    )
            if not dec.is_finished():
                raise RpcError("internal", "Truncated 'br' compressed frame")
        except RpcError:
            raise
        except Exception as exc:
            raise RpcError(
                "internal",
                f"Failed to decompress 'br' frame: {exc}",
                cause=exc,
            ) from exc
        return bytes(out)


def _decompress_zlib_bounded(
    payload: bytes,
    max_output_bytes: int,
    *,
    wbits: int,
    codec_name: str,
) -> bytes:
    try:
        dec = zlib.decompressobj(wbits=wbits)
        out = bytearray(dec.decompress(payload, max_output_bytes + 1))
        if len(out) > max_output_bytes or dec.unconsumed_tail:
            raise RpcError(
                "resource_exhausted",
                f"Decompressed '{codec_name}' message exceeds maximum size ({max_output_bytes} bytes)",
            )
        tail = dec.flush()
        out.extend(tail)
        if len(out) > max_output_bytes:
            raise RpcError(
                "resource_exhausted",
                f"Decompressed '{codec_name}' message exceeds maximum size ({max_output_bytes} bytes)",
            )
        return bytes(out)
    except RpcError:
        raise
    except zlib.error as exc:
        raise RpcError(
            "internal",
            f"Failed to decompress '{codec_name}' frame: {exc}",
            cause=exc,
        ) from exc


IDENTITY_CODEC = _IdentityCodec()
GZIP_CODEC = _GzipCodec()
DEFLATE_CODEC = _DeflateCodec()
BROTLI_CODEC = _BrotliCodec()


async def run_compress(codec: CompressionCodec, payload: bytes) -> bytes:
    res = codec.compress(payload)
    if inspect.isawaitable(res):
        return await cast(Awaitable[bytes], res)
    return cast(bytes, res)


async def run_decompress(
    codec: CompressionCodec, payload: bytes, max_output_bytes: int
) -> bytes:
    res = codec.decompress(payload, max_output_bytes)
    if inspect.isawaitable(res):
        return await cast(Awaitable[bytes], res)
    return cast(bytes, res)


class CompressionRegistry:
    def __init__(self, extra_codecs: Sequence[CompressionCodec] | None = None) -> None:
        self._codecs: dict[str, CompressionCodec] = {
            IDENTITY_CODEC.name: IDENTITY_CODEC,
            GZIP_CODEC.name: GZIP_CODEC,
            DEFLATE_CODEC.name: DEFLATE_CODEC,
        }
        if _brotli is not None:
            self._codecs[BROTLI_CODEC.name] = BROTLI_CODEC
        if extra_codecs:
            for codec in extra_codecs:
                self._codecs[codec.name.strip().lower()] = codec

    def get(self, name: str | None) -> CompressionCodec | None:
        if not name or name.strip() == "":
            return IDENTITY_CODEC
        return self._codecs.get(name.strip().lower())

    def accept_encoding_header_value(self) -> str:
        names = [name for name in self._codecs if name != "identity"]
        return ", ".join(names)

    def negotiate(self, accept_encoding: str | None) -> CompressionCodec | None:
        if not accept_encoding:
            return None
        for raw_token in accept_encoding.split(","):
            name = raw_token.split(";", 1)[0].strip().lower()
            if not name or name == "identity":
                continue
            found = self._codecs.get(name)
            if found is not None:
                return found
        return None
