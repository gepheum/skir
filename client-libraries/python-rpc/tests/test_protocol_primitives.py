import struct
import unittest
import zlib

import skir
from skir import Headers, RpcError

from skir_rpc._compression import (
    BROTLI_CODEC,
    DEFLATE_CODEC,
    GZIP_CODEC,
    IDENTITY_CODEC,
    CompressionRegistry,
    run_compress,
)
from skir_rpc._framing import (
    FRAME_FLAG_COMPRESSED,
    EndStreamEnvelope,
    EndStreamFrame,
    FrameDecoder,
    MessageFrame,
    deserialize_message,
    encode_end_stream_frame,
    encode_envelope_frame,
    serialize_message,
)
from skir_rpc._headers import (
    headers_from_incoming_pairs,
    headers_from_wire_multimap,
    headers_to_outgoing_pairs,
    headers_to_wire_multimap,
)
from skir_rpc._status import (
    PackedErrorDetail,
    decode_error_details_base64,
    decode_error_details_wire,
    decode_status_message,
    encode_error_details_base64,
    encode_error_details_wire,
    encode_status_message,
)
from skir_rpc._timeout import (
    format_timeout_header,
    parse_timeout_header,
    resolve_effective_deadline_ms,
)


class TestProtocolPrimitives(unittest.IsolatedAsyncioTestCase):
    async def test_framing_chunk_splits_and_end_stream(self) -> None:
        f1 = await encode_envelope_frame(b'"hello"')
        f2 = await encode_envelope_frame(b'"world"')
        trl = Headers({"x-trailer": ["t1", "t2"], "skir-status": "ignored"})
        end = await encode_end_stream_frame(
            EndStreamEnvelope(
                code="permission_denied",
                message="nope: 100% blocked 🚫",
                details=[
                    PackedErrorDetail(type_id="primitive:string", payload=b'"reason"')
                ],
                trailers=trl,
            )
        )
        wire = f1 + f2 + end

        decoder = FrameDecoder()
        collected = []
        # Feed 1 byte at a time to exercise partial header & payload buffering
        for idx in range(len(wire)):
            collected.extend(await decoder.push(wire[idx : idx + 1]))
        decoder.finish()

        self.assertEqual(len(collected), 3)
        self.assertIsInstance(collected[0], MessageFrame)
        self.assertEqual(collected[0].payload, b'"hello"')
        self.assertIsInstance(collected[1], MessageFrame)
        self.assertEqual(collected[1].payload, b'"world"')
        self.assertIsInstance(collected[2], EndStreamFrame)
        env = collected[2].envelope
        self.assertEqual(env.code, "permission_denied")
        self.assertEqual(env.message, "nope: 100% blocked 🚫")
        self.assertEqual(env.trailers.get_all("x-trailer"), ["t1", "t2"])
        self.assertIsNone(env.trailers.get("skir-status"))
        assert env.details is not None
        self.assertEqual(len(env.details), 1)
        self.assertEqual(env.details[0].type_id, "primitive:string")
        self.assertEqual(env.details[0].payload, b'"reason"')

    async def test_framing_errors_truncated_trailing_and_unknown_flags(self) -> None:
        frame = await encode_envelope_frame(b'"abc"')
        dec_trunc = FrameDecoder()
        await dec_trunc.push(frame[:-1])
        with self.assertRaises(RpcError) as ctx:
            dec_trunc.finish()
        self.assertEqual(ctx.exception.code, "internal")

        end = await encode_end_stream_frame(
            EndStreamEnvelope(code="ok", trailers=Headers())
        )
        dec_trail = FrameDecoder()
        with self.assertRaises(RpcError) as ctx2:
            await dec_trail.push(end + frame)
        self.assertEqual(ctx2.exception.code, "internal")

        bad_flag_frame = struct.pack("!BI", 0x80, 2) + b"{}"
        dec_flag = FrameDecoder()
        with self.assertRaises(RpcError) as ctx3:
            await dec_flag.push(bad_flag_frame)
        self.assertEqual(ctx3.exception.code, "internal")

    async def test_compression_codecs_and_zip_bomb_protection(self) -> None:
        registry = CompressionRegistry()
        payload = b"skir-streaming-payload-" * 200
        for name in ("gzip", "deflate", "br"):
            codec = registry.get(name)
            assert codec is not None
            frame = await encode_envelope_frame(
                payload, codec=codec, min_compression_bytes=32
            )
            self.assertTrue(frame[0] & FRAME_FLAG_COMPRESSED)
            self.assertLess(len(frame), len(payload))

            dec = FrameDecoder(
                codec=codec, max_receive_message_bytes=len(payload) + 100
            )
            frames = await dec.push(frame)
            self.assertEqual(len(frames), 1)
            assert isinstance(frames[0], MessageFrame)
            self.assertEqual(frames[0].payload, payload)

            # Zip-bomb guard: compressed wire bytes are tiny, uncompressed exceeds cap
            small_cap_dec = FrameDecoder(codec=codec, max_receive_message_bytes=512)
            with self.assertRaises(RpcError) as bomb_ctx:
                await small_cap_dec.push(frame)
            self.assertEqual(bomb_ctx.exception.code, "resource_exhausted")

        # Raw deflate (wbits=-15) compatibility
        raw_comp = zlib.compressobj(level=6, method=zlib.DEFLATED, wbits=-15)
        raw_deflated = raw_comp.compress(payload) + raw_comp.flush()
        raw_frame = (
            struct.pack("!BI", FRAME_FLAG_COMPRESSED, len(raw_deflated)) + raw_deflated
        )
        dec_raw = FrameDecoder(codec=DEFLATE_CODEC)
        out_raw = await dec_raw.push(raw_frame)
        assert isinstance(out_raw[0], MessageFrame)
        self.assertEqual(out_raw[0].payload, payload)

        # Compressed frame sent without negotiated codec must fail with INTERNAL
        dec_identity = FrameDecoder(codec=IDENTITY_CODEC)
        gzip_bytes = await run_compress(GZIP_CODEC, payload)
        bad_comp_frame = (
            struct.pack("!BI", FRAME_FLAG_COMPRESSED, len(gzip_bytes)) + gzip_bytes
        )
        with self.assertRaises(RpcError) as no_codec_ctx:
            await dec_identity.push(bad_comp_frame)
        self.assertEqual(no_codec_ctx.exception.code, "internal")
        self.assertIsNotNone(BROTLI_CODEC)

    def test_error_details_wire_and_status_percent_encoding(self) -> None:
        details = [
            PackedErrorDetail(
                type_id="record:foo.skir:QuotaFailure", payload=b'["disk",95]'
            ),
            PackedErrorDetail(type_id="primitive:int32", payload=b"42"),
        ]
        wire = encode_error_details_wire(details)
        self.assertEqual(decode_error_details_wire(wire), details)

        b64 = encode_error_details_base64(details)
        self.assertEqual(decode_error_details_base64(b64), details)

        msg = "Rate limit 100% exceeded — retry in 5s 🚀\nline2"
        encoded = encode_status_message(msg)
        self.assertNotIn("\n", encoded)
        self.assertTrue(encoded.isascii())
        self.assertEqual(decode_status_message(encoded), msg)

        str_ser = skir.primitive_serializer("string")
        int_ser = skir.primitive_serializer("int32")
        err = (
            RpcError("resource_exhausted", "quota")
            .with_detail(str_ser, "burst")
            .with_detail(int_ser, 100)
            .with_detail(str_ser, "daily")
        )
        self.assertEqual(err.get_detail(str_ser), "burst")
        self.assertEqual(err.get_detail(int_ser), 100)
        self.assertEqual(err.get_details(str_ser), ["burst", "daily"])

    def test_timeout_headers_and_deadlines(self) -> None:
        self.assertEqual(format_timeout_header(250), "250m")
        self.assertEqual(parse_timeout_header("250m"), 250.0)
        self.assertEqual(parse_timeout_header("5S"), 5000.0)
        self.assertEqual(parse_timeout_header("2M"), 120000.0)
        self.assertEqual(parse_timeout_header("1H"), 3600000.0)
        self.assertEqual(parse_timeout_header("1500u"), 2.0)
        self.assertEqual(parse_timeout_header("500n"), 1.0)
        self.assertIsNone(parse_timeout_header("invalid"))

        d_ms = resolve_effective_deadline_ms(
            timeout_secs=10.0,
            parent_deadline_epoch_ms=5000.0,
        )
        self.assertEqual(d_ms, 5000.0)

    def test_headers_filtering_and_multimap(self) -> None:
        incoming = headers_from_incoming_pairs(
            [
                (b":status", b"200"),
                (b"content-type", b"application/skir"),
                (b"skir-encoding", b"gzip"),
                (b"X-Custom", b"one"),
                (b"x-custom", b"two"),
                (b"Authorization", b"Bearer tok"),
            ]
        )
        self.assertIsNone(incoming.get(":status"))
        self.assertIsNone(incoming.get("content-type"))
        self.assertIsNone(incoming.get("skir-encoding"))
        self.assertEqual(incoming.get_all("X-CUSTOM"), ["one", "two"])
        self.assertEqual(incoming.get("authorization"), "Bearer tok")

        outgoing = headers_to_outgoing_pairs(
            Headers({"X-Trace": ["a", "b"], "skir-timeout": "10m", "host": "evil"})
        )
        self.assertEqual(outgoing, [("x-trace", "a"), ("x-trace", "b")])

        multimap = headers_to_wire_multimap(
            Headers({"X-Trail": ["1", "2"], "te": "trailers"})
        )
        self.assertEqual(multimap, {"x-trail": ["1", "2"]})
        roundtripped = headers_from_wire_multimap(multimap)
        self.assertEqual(roundtripped.get_all("X-Trail"), ["1", "2"])

    def test_serialize_message_uses_skir_binary_and_deserializes_both(self) -> None:
        ser = skir.array_serializer(
            skir.array_serializer(skir.primitive_serializer("int32"))
        )
        encoded = serialize_message(ser, ((1, 2), (3,)))
        self.assertTrue(encoded.startswith(b"skir"))
        self.assertEqual(deserialize_message(ser, encoded, False), ((1, 2), (3,)))
        # JSON payload is also accepted transparently
        self.assertEqual(
            deserialize_message(ser, b"[[1,2],[3]]", False), ((1, 2), (3,))
        )
        # Depth limit enforced on both binary and JSON
        self.assertEqual(
            deserialize_message(ser, encoded, False, max_nesting_depth=2),
            ((1, 2), (3,)),
        )
        with self.assertRaises(RpcError) as bin_err:
            deserialize_message(ser, encoded, False, max_nesting_depth=1)
        self.assertEqual(bin_err.exception.code, "invalid_argument")
        with self.assertRaises(RpcError) as json_err:
            deserialize_message(ser, b"[[1,2],[3]]", False, max_nesting_depth=1)
        self.assertEqual(json_err.exception.code, "invalid_argument")


if __name__ == "__main__":
    unittest.main()
