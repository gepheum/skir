import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import skir_client/headers.{type Headers}
import skir_client/rpc_error.{type PackedErrorDetail, type RpcError}
import skir_rpc/compression.{type CompressionCodec}

/// Frame flag bit 0 (`0x01`): payload is compressed with the negotiated
/// `skir-encoding` codec.
pub const frame_flag_compressed = 0x01

/// Frame flag bit 1 (`0x02`): terminal End-Of-Stream UTF-8 JSON status
/// envelope.
pub const frame_flag_end_stream = 0x02

/// A decoded SkirRPC envelope frame.
pub type DecodedFrame {
  /// A decompressed Skir message payload (JSON or binary).
  MessageFrame(payload: BitArray)
  /// Terminal End-Of-Stream status envelope.
  EndStreamFrame(envelope: EndOfStreamEnvelope)
}

/// Terminal End-Of-Stream status envelope carried in `0x02` frames.
pub type EndOfStreamEnvelope {
  EndOfStreamEnvelope(
    /// Wire status integer: `0` for OK, or `1..16` for an `RpcErrorCode`.
    code: Int,
    /// Optional error message.
    message: Option(String),
    /// Optional packed typed Skir error details.
    details: List(PackedErrorDetail),
    /// Response trailers.
    trailers: Headers,
  )
}

/// Encodes an outbound message frame with optional compression and
/// `max_send_message_bytes` validation.
pub fn encode_message_frame(
  uncompressed: BitArray,
  codec: CompressionCodec,
  min_compression_bytes: Int,
  max_send_message_bytes: Int,
) -> Result(BitArray, RpcError) {
  let raw_len = bit_array.byte_size(uncompressed)
  case raw_len > max_send_message_bytes {
    True ->
      Error(rpc_error.new(
        rpc_error.ResourceExhausted,
        "Outbound message size "
          <> int.to_string(raw_len)
          <> " exceeds max_send_message_bytes "
          <> int.to_string(max_send_message_bytes),
      ))
    False -> {
      let should_compress =
        string.lowercase(codec.name) != "identity"
        && raw_len >= min_compression_bytes
      case should_compress {
        False -> Ok(wrap_raw_frame(0, uncompressed))
        True -> {
          use compressed <- result.try(codec.compress(uncompressed))
          Ok(wrap_raw_frame(frame_flag_compressed, compressed))
        }
      }
    }
  }
}

/// Encodes a terminal `0x02` End-Of-Stream JSON envelope frame.
pub fn encode_end_stream_frame(envelope: EndOfStreamEnvelope) -> BitArray {
  let payload = bit_array.from_string(encode_eos_json(envelope))
  wrap_raw_frame(frame_flag_end_stream, payload)
}

/// Wraps a raw payload with the 5-byte SkirRPC frame header.
pub fn wrap_raw_frame(flags: Int, payload: BitArray) -> BitArray {
  let len = bit_array.byte_size(payload)
  <<flags:8, len:32-big, payload:bits>>
}

/// Incremental streaming frame decoder for `application/skir` byte streams.
pub opaque type FrameDecoder {
  FrameDecoder(
    buffer: BitArray,
    max_receive_message_bytes: Int,
    codec: Option(CompressionCodec),
  )
}

/// Creates a new `FrameDecoder`.
pub fn new_decoder(
  max_receive_message_bytes: Int,
  codec: Option(CompressionCodec),
) -> FrameDecoder {
  FrameDecoder(
    buffer: <<>>,
    max_receive_message_bytes: max_receive_message_bytes,
    codec: codec,
  )
}

/// Feeds a chunk of wire bytes into `decoder` and returns all complete decoded
/// frames along with the updated decoder state.
pub fn decode_chunk(
  decoder: FrameDecoder,
  chunk: BitArray,
) -> Result(#(List(DecodedFrame), FrameDecoder), RpcError) {
  let buf = bit_array.append(decoder.buffer, chunk)
  decode_loop(FrameDecoder(..decoder, buffer: buf), [])
}

/// Verifies that no truncated partial frame bytes remain at EOF.
/// Returns `Error(RpcError(DataLoss, ...))` if leftover bytes exist.
pub fn finish_decoder(decoder: FrameDecoder) -> Result(Nil, RpcError) {
  case bit_array.byte_size(decoder.buffer) {
    0 -> Ok(Nil)
    n ->
      Error(rpc_error.new(
        rpc_error.DataLoss,
        "Truncated SkirRPC frame at EOF ("
          <> int.to_string(n)
          <> " leftover bytes)",
      ))
  }
}

fn decode_loop(
  decoder: FrameDecoder,
  acc: List(DecodedFrame),
) -> Result(#(List(DecodedFrame), FrameDecoder), RpcError) {
  case decoder.buffer {
    <<flags:8, len:32-big, rest:bits>> -> {
      // Validate unknown flag bits immediately
      case int.bitwise_and(flags, 0xFC) != 0 {
        True ->
          Error(rpc_error.new(
            rpc_error.Internal,
            "Unknown SkirRPC frame flags: " <> int.to_string(flags),
          ))
        False ->
          case len > decoder.max_receive_message_bytes {
            True ->
              Error(rpc_error.new(
                rpc_error.ResourceExhausted,
                "Inbound frame length "
                  <> int.to_string(len)
                  <> " exceeds max_receive_message_bytes "
                  <> int.to_string(decoder.max_receive_message_bytes),
              ))
            False ->
              case rest {
                <<raw_payload:bytes-size(len), tail:bits>> -> {
                  let is_compressed =
                    int.bitwise_and(flags, frame_flag_compressed) != 0
                  let is_end_stream =
                    int.bitwise_and(flags, frame_flag_end_stream) != 0
                  use payload <- result.try(case is_compressed {
                    False -> Ok(raw_payload)
                    True ->
                      case decoder.codec {
                        None ->
                          Error(rpc_error.new(
                            rpc_error.Internal,
                            "Received compressed frame without a negotiated skir-encoding header",
                          ))
                        Some(codec) ->
                          codec.decompress(
                            raw_payload,
                            decoder.max_receive_message_bytes,
                          )
                      }
                  })
                  use frame <- result.try(case is_end_stream {
                    False -> Ok(MessageFrame(payload))
                    True -> {
                      use env <- result.try(decode_eos_payload(payload))
                      Ok(EndStreamFrame(env))
                    }
                  })
                  decode_loop(FrameDecoder(..decoder, buffer: tail), [
                    frame,
                    ..acc
                  ])
                }
                _ -> Ok(#(list.reverse(acc), decoder))
              }
          }
      }
    }
    _ -> Ok(#(list.reverse(acc), decoder))
  }
}

// =============================================================================
// End-Of-Stream Envelope JSON Encoding & Decoding
// =============================================================================

/// Encodes an `EndOfStreamEnvelope` to compact UTF-8 JSON.
pub fn encode_eos_json(env: EndOfStreamEnvelope) -> String {
  let fields = [#("code", json.int(env.code))]
  let fields = case env.message {
    Some(msg) if msg != "" ->
      list.append(fields, [#("message", json.string(msg))])
    _ -> fields
  }
  let fields = case env.details {
    [] -> fields
    ds ->
      list.append(fields, [
        #("details", json.string(rpc_error.pack_details_base64(ds))),
      ])
  }
  let fields = case headers.is_empty(env.trailers) {
    True -> fields
    False -> {
      let trailer_entries =
        headers.to_multi_map(env.trailers)
        |> dict.to_list()
        |> list.map(fn(kv) { #(kv.0, json.array(kv.1, json.string)) })
      list.append(fields, [#("trailers", json.object(trailer_entries))])
    }
  }
  json.to_string(json.object(fields))
}

/// Decodes a UTF-8 JSON End-Of-Stream envelope payload.
pub fn decode_eos_payload(
  payload: BitArray,
) -> Result(EndOfStreamEnvelope, RpcError) {
  case bit_array.to_string(payload) {
    Error(_) ->
      Error(rpc_error.new(
        rpc_error.DataLoss,
        "Invalid UTF-8 in End-Of-Stream envelope",
      ))
    Ok(text) -> decode_eos_json(text)
  }
}

/// Decodes an End-Of-Stream JSON string.
pub fn decode_eos_json(text: String) -> Result(EndOfStreamEnvelope, RpcError) {
  let trailer_val_decoder =
    decode.one_of(decode.list(decode.string), [
      decode.map(decode.string, fn(s) { [s] }),
    ])
  let trailers_decoder =
    decode.dict(decode.string, trailer_val_decoder)
    |> decode.map(headers.from_multi_map)

  let eos_decoder = {
    use code <- decode.optional_field("code", 0, decode.int)
    use message <- decode.optional_field(
      "message",
      None,
      decode.optional(decode.string),
    )
    use details_b64 <- decode.optional_field(
      "details",
      None,
      decode.optional(decode.string),
    )
    use trailers <- decode.optional_field(
      "trailers",
      headers.empty(),
      trailers_decoder,
    )
    decode.success(#(code, message, details_b64, trailers))
  }

  case json.parse(text, eos_decoder) {
    Error(_) ->
      Error(rpc_error.new(
        rpc_error.DataLoss,
        "Malformed End-Of-Stream JSON envelope",
      ))
    Ok(#(code, message, details_b64, trailers)) -> {
      let details = case details_b64 {
        None -> []
        Some(b64) ->
          rpc_error.unpack_details_base64(b64)
          |> result.unwrap([])
      }
      Ok(EndOfStreamEnvelope(
        code: code,
        message: message,
        details: details,
        trailers: trailers,
      ))
    }
  }
}
