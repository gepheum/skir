import gleam/bit_array
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import skir_client
import skir_client/headers
import skir_client/rpc_error
import skir_rpc/compression
import skir_rpc/framing
import skir_rpc/health
import skir_rpc/timeout

// =============================================================================
// Timeout Header Formatting & Parsing
// =============================================================================

pub fn timeout_header_roundtrip_test() {
  timeout.format_timeout_header(500) |> should.equal("500m")
  timeout.parse_timeout_header("500m") |> should.equal(Ok(500))
  timeout.parse_timeout_header("3S") |> should.equal(Ok(3000))
  timeout.parse_timeout_header("2M") |> should.equal(Ok(120_000))
  timeout.parse_timeout_header("1H") |> should.equal(Ok(3_600_000))
  timeout.parse_timeout_header("1500u") |> should.equal(Ok(2))
  timeout.parse_timeout_header("500n") |> should.equal(Ok(1))
  timeout.parse_timeout_header("0m") |> should.equal(Ok(0))
  timeout.parse_timeout_header("bad") |> should.be_error()
  timeout.parse_timeout_header("10X") |> should.be_error()
}

// =============================================================================
// Compression & Zip-Bomb Protection
// =============================================================================

pub fn gzip_and_deflate_roundtrip_test() {
  let payload = bit_array.from_string(string.repeat("hello skir rpc! ", 100))

  let gzip = compression.gzip_codec()
  let assert Ok(gz) = gzip.compress(payload)
  { bit_array.byte_size(gz) < bit_array.byte_size(payload) }
  |> should.be_true()
  let assert Ok(unpacked_gz) = gzip.decompress(gz, 100_000)
  unpacked_gz |> should.equal(payload)

  let deflate = compression.deflate_codec()
  let assert Ok(df) = deflate.compress(payload)
  let assert Ok(unpacked_df) = deflate.decompress(df, 100_000)
  unpacked_df |> should.equal(payload)
}

pub fn zip_bomb_protection_test() {
  // 200 KiB of repetitive bytes compresses to a tiny payload, then must abort
  // immediately with ResourceExhausted when decompressed with a 4 KiB cap.
  let big = bit_array.from_string(string.repeat("A", 200_000))

  let gzip = compression.gzip_codec()
  let assert Ok(gz_bomb) = gzip.compress(big)
  let assert Error(err_gz) = gzip.decompress(gz_bomb, 4096)
  err_gz.code |> should.equal(rpc_error.ResourceExhausted)

  let deflate = compression.deflate_codec()
  let assert Ok(df_bomb) = deflate.compress(big)
  let assert Error(err_df) = deflate.decompress(df_bomb, 4096)
  err_df.code |> should.equal(rpc_error.ResourceExhausted)
}

pub fn accept_encoding_negotiation_test() {
  let codecs = compression.all_codecs([])
  let hdr = compression.accept_encoding_header(codecs)
  compression.peer_accepts_encoding(hdr, "gzip") |> should.be_true()
  compression.peer_accepts_encoding(hdr, "deflate") |> should.be_true()
  compression.peer_accepts_encoding(hdr, "identity") |> should.be_true()
  compression.peer_accepts_encoding(hdr, "zstd") |> should.be_false()
}

// =============================================================================
// 5-Byte Framing & End-Of-Stream Envelope
// =============================================================================

pub fn framing_fragmented_decode_and_eos_test() {
  let gzip = compression.gzip_codec()
  let msg1 = bit_array.from_string("\"short\"")
  let msg2 = bit_array.from_string("\"" <> string.repeat("x", 500) <> "\"")

  // msg1 < 256 bytes stays uncompressed; msg2 >= 256 bytes gets gzip-compressed
  let assert Ok(f1) = framing.encode_message_frame(msg1, gzip, 256, 10_000)
  let assert <<0:8, _:bits>> = f1

  let assert Ok(f2) = framing.encode_message_frame(msg2, gzip, 256, 10_000)
  let assert <<1:8, _:bits>> = f2

  let err_with_detail =
    rpc_error.new(rpc_error.InvalidArgument, "bad field")
    |> rpc_error.with_detail(skir_client.string_serializer(), "detail-payload")
  let eos_env =
    framing.EndOfStreamEnvelope(
      code: rpc_error.wire_number(rpc_error.InvalidArgument),
      message: Some("bad field"),
      details: err_with_detail.details,
      trailers: headers.of([#("x-trace", "t1"), #("x-trace", "t2")]),
    )
  let f3 = framing.encode_end_stream_frame(eos_env)

  let combined =
    f1
    |> bit_array.append(f2)
    |> bit_array.append(f3)

  // Feed in tiny 3-byte chunks to verify incremental reassembly
  let dec0 = framing.new_decoder(10_000, Some(gzip))
  let assert Ok(#(frames, dec_end)) = feed_in_slices(combined, 3, dec0, [])
  framing.finish_decoder(dec_end) |> should.equal(Ok(Nil))

  case frames {
    [
      framing.MessageFrame(p1),
      framing.MessageFrame(p2),
      framing.EndStreamFrame(env),
    ] -> {
      p1 |> should.equal(msg1)
      p2 |> should.equal(msg2)
      env.code |> should.equal(3)
      env.message |> should.equal(Some("bad field"))
      headers.get_all(env.trailers, "x-trace") |> should.equal(["t1", "t2"])
      let restored = rpc_error.RpcError(..err_with_detail, details: env.details)
      rpc_error.get_detail(restored, skir_client.string_serializer())
      |> should.equal(Ok("detail-payload"))
    }
    _ -> should.fail()
  }
}

pub fn framing_error_conditions_test() {
  let id_codec = compression.identity_codec()

  // Oversized outbound message -> ResourceExhausted
  let assert Error(e1) =
    framing.encode_message_frame(<<1, 2, 3, 4, 5>>, id_codec, 256, 4)
  e1.code |> should.equal(rpc_error.ResourceExhausted)

  // Unknown flag bits -> Internal
  let bad_flags = framing.wrap_raw_frame(0x04, <<"hi">>)
  let dec0 = framing.new_decoder(1024, None)
  let assert Error(e2) = framing.decode_chunk(dec0, bad_flags)
  e2.code |> should.equal(rpc_error.Internal)

  // Compressed frame without negotiated codec -> Internal
  let comp_frame = framing.wrap_raw_frame(0x01, <<"hi">>)
  let assert Error(e3) = framing.decode_chunk(dec0, comp_frame)
  e3.code |> should.equal(rpc_error.Internal)

  // Oversized inbound frame -> ResourceExhausted
  let big_frame = framing.wrap_raw_frame(0x00, <<"1234567890">>)
  let small_dec = framing.new_decoder(5, None)
  let assert Error(e4) = framing.decode_chunk(small_dec, big_frame)
  e4.code |> should.equal(rpc_error.ResourceExhausted)

  // Truncated frame at EOF -> DataLoss
  let assert Ok(#([], dec_partial)) = framing.decode_chunk(dec0, <<0, 0, 0>>)
  let assert Error(e5) = framing.finish_decoder(dec_partial)
  e5.code |> should.equal(rpc_error.DataLoss)
}

pub fn health_descriptors_test() {
  let chk = health.health_check_method()
  chk.name |> should.equal("skir.health.Check")
  chk.number |> should.equal(-1)

  let wtc = health.health_watch_method()
  wtc.name |> should.equal("skir.health.Watch")
  wtc.number |> should.equal(-2)

  health.serving_status_from_string("SERVING") |> should.equal(health.Serving)
  health.serving_status_from_string("NOT_SERVING")
  |> should.equal(health.NotServing)
  health.serving_status_from_string("SERVICE_UNKNOWN")
  |> should.equal(health.ServiceUnknown)
  health.serving_status_from_string("UNKNOWN") |> should.equal(health.Unknown)
}

fn feed_in_slices(
  rest: BitArray,
  step: Int,
  dec: framing.FrameDecoder,
  acc: List(framing.DecodedFrame),
) -> Result(
  #(List(framing.DecodedFrame), framing.FrameDecoder),
  rpc_error.RpcError,
) {
  let size = bit_array.byte_size(rest)
  case size == 0 {
    True -> Ok(#(acc, dec))
    False -> {
      let take = case size < step {
        True -> size
        False -> step
      }
      let assert Ok(chunk) = bit_array.slice(rest, 0, take)
      let assert Ok(tail) = bit_array.slice(rest, take, size - take)
      case framing.decode_chunk(dec, chunk) {
        Error(e) -> Error(e)
        Ok(#(frames, next_dec)) ->
          feed_in_slices(tail, step, next_dec, append_all(acc, frames))
      }
    }
  }
}

fn append_all(a: List(x), b: List(x)) -> List(x) {
  case a {
    [] -> b
    [h, ..t] -> [h, ..append_all(t, b)]
  }
}
