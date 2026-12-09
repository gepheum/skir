///|
/// A single decoded 5-byte length-prefixed SkirRPC frame.
#derive(Eq, Debug)
pub(all) struct DecodedFrame {
  flags : Byte
  payload : Bytes
}

///|
/// Returns `true` if this frame has the `FRAME_FLAG_COMPRESSED` (`0x01`) bit set.
pub fn DecodedFrame::is_compressed(self : DecodedFrame) -> Bool {
  (self.flags.to_int() & 0x01) != 0
}

///|
/// Returns `true` if this frame has the `FRAME_FLAG_END_STREAM` (`0x02`) bit set.
pub fn DecodedFrame::is_end_stream(self : DecodedFrame) -> Bool {
  (self.flags.to_int() & 0x02) != 0
}

///|
/// Encodes a single 5-byte length-prefixed SkirRPC frame:
/// `[flags: u8][length: u32 BE][payload]`.
pub fn encode_frame(flags : Byte, payload : Bytes) -> Bytes {
  let len = payload.length()
  let out = FixedArray::make(5 + len, b'\x00')
  out[0] = flags
  out[1] = ((len >> 24) & 0xFF).to_byte()
  out[2] = ((len >> 16) & 0xFF).to_byte()
  out[3] = ((len >> 8) & 0xFF).to_byte()
  out[4] = (len & 0xFF).to_byte()
  for i in 0..<len {
    out[5 + i] = payload[i]
  }
  Bytes::from_array(out)
}

///|
/// Encodes a SkirRPC message payload with optional compression and send-size
/// enforcement.
pub async fn encode_message_frame(
  payload : Bytes,
  codec : CompressionCodec,
  min_compression_bytes : Int32,
  max_send_message_bytes : Int32,
) -> Bytes raise @client.RpcError {
  if payload.length() > max_send_message_bytes {
    raise @client.RpcError::new(
      @client.RpcErrorCode::ResourceExhausted,
      "outbound message size " +
      payload.length().to_string() +
      " exceeds max_send_message_bytes (" +
      max_send_message_bytes.to_string() +
      ")",
    )
  }
  if codec.name != "identity" && payload.length() >= min_compression_bytes {
    let compressed = (codec.compress)(payload) catch {
      err =>
        raise @client.RpcError::new(
          @client.RpcErrorCode::Internal,
          "compression failed: " + err.to_string(),
        )
    }
    encode_frame(frame_flag_compressed, compressed)
  } else {
    encode_frame(frame_flag_none, payload)
  }
}

///|
/// Decoded terminal `0x02` End-Of-Stream JSON envelope.
pub(all) struct EndStreamEnvelope {
  /// Wire status code: `0` for OK, `1..16` for canonical `RpcErrorCode`.
  code : Int32
  /// Optional human-readable error message.
  message : String
  /// Optional raw typed error details.
  details : Array[@client.RawErrorDetail]
  /// Optional trailing response headers.
  trailers : @client.Headers
}

///|
/// Encodes an `EndStreamEnvelope` into a `0x02` SkirRPC frame.
pub fn encode_end_stream_frame(envelope : EndStreamEnvelope) -> Bytes {
  let fields : Array[(String, Json)] = [
    ("code", ToJson::to_json(envelope.code)),
  ]
  if envelope.message != "" {
    fields.push(("message", ToJson::to_json(envelope.message)))
  }
  if !envelope.details.is_empty() {
    fields.push(
      (
        "details",
        ToJson::to_json(@client.encode_error_details_base64(envelope.details)),
      ),
    )
  }
  if !envelope.trailers.is_empty() {
    let trailer_fields : Array[(String, Json)] = []
    for k, vals in envelope.trailers.to_multi_map() {
      let json_vals : Array[Json] = []
      for v in vals {
        json_vals.push(ToJson::to_json(v))
      }
      trailer_fields.push((k, Json::array(json_vals)))
    }
    fields.push(("trailers", Json::object(Map(trailer_fields))))
  }
  let json_bytes = @utf8.encode(Json::object(Map(fields)).stringify())
  encode_frame(frame_flag_end_stream, json_bytes)
}

///|
/// Decodes a `0x02` End-Of-Stream JSON envelope payload.
pub fn decode_end_stream_envelope(
  payload : Bytes,
) -> EndStreamEnvelope raise @client.RpcError {
  let text = @utf8.decode(payload[:]) catch {
    _ =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::DataLoss,
        "invalid UTF-8 in End-Of-Stream frame",
      )
  }
  let root = @json.parse(text) catch {
    _ =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::DataLoss,
        "invalid JSON in End-Of-Stream frame",
      )
  }
  let obj = match root {
    Json::Object(m) => m
    _ =>
      raise @client.RpcError::new(
        @client.RpcErrorCode::DataLoss,
        "End-Of-Stream frame must be a JSON object",
      )
  }
  let code = match obj.get("code") {
    Some(Json::Number(n, ..)) => n.to_int()
    Some(Json::String(s)) =>
      match @client.RpcErrorCode::from_string(s) {
        Some(c) => c.wire_number()
        None => if s == "ok" || s == "OK" { 0 } else { 2 }
      }
    _ => 0
  }
  let message = match obj.get("message") {
    Some(Json::String(s)) => s
    _ => ""
  }
  let details = match obj.get("details") {
    Some(Json::String(b64)) => @client.decode_error_details_base64(b64)
    _ => []
  }
  let trailers = @client.Headers::empty()
  match obj.get("trailers") {
    Some(Json::Object(tmap)) =>
      for k, v in tmap {
        match v {
          Json::String(s) => trailers.append(k, s)
          Json::Array(arr) =>
            for item in arr {
              match item {
                Json::String(s) => trailers.append(k, s)
                _ => ()
              }
            }
          _ => ()
        }
      }
    _ => ()
  }
  { code, message, details, trailers, }
}

///|
/// Incremental decoder for 5-byte length-prefixed SkirRPC frames.
///
/// Enforces unknown-flag rejection (`Internal`), max frame size
/// (`ResourceExhausted`), and truncated-frame detection at EOF (`DataLoss`).
pub struct FrameDecoder {
  priv max_receive_message_bytes : Int32
  priv buf : Array[Byte]
}

///|
/// Creates a new `FrameDecoder` with the given `max_receive_message_bytes`.
pub fn FrameDecoder::new(
  max_receive_message_bytes~ : Int32 = default_max_message_bytes,
) -> FrameDecoder {
  { max_receive_message_bytes, buf: [], }
}

///|
/// Appends incoming chunk bytes and returns all complete frames decoded so far.
pub fn FrameDecoder::push(
  self : FrameDecoder,
  chunk : Bytes,
) -> Array[DecodedFrame] raise @client.RpcError {
  for i in 0..<chunk.length() {
    self.buf.push(chunk[i])
  }
  let frames : Array[DecodedFrame] = []
  let mut offset = 0
  while self.buf.length() - offset >= 5 {
    let flags = self.buf[offset]
    if (flags.to_int() & 0xFC) != 0 {
      raise @client.RpcError::new(
        @client.RpcErrorCode::Internal,
        "unknown SkirRPC frame flag bits: " + flags.to_int().to_string(),
      )
    }
    let length = (self.buf[offset + 1].to_int() << 24) |
      (self.buf[offset + 2].to_int() << 16) |
      (self.buf[offset + 3].to_int() << 8) |
      self.buf[offset + 4].to_int()
    if length < 0 || length > self.max_receive_message_bytes {
      raise @client.RpcError::new(
        @client.RpcErrorCode::ResourceExhausted,
        "inbound frame size " +
        length.to_string() +
        " exceeds max_receive_message_bytes (" +
        self.max_receive_message_bytes.to_string() +
        ")",
      )
    }
    if self.buf.length() - offset < 5 + length {
      break
    }
    let payload_arr = FixedArray::make(length, b'\x00')
    for i in 0..<length {
      payload_arr[i] = self.buf[offset + 5 + i]
    }
    frames.push({ flags, payload: Bytes::from_array(payload_arr), })
    offset = offset + 5 + length
  }
  if offset > 0 {
    let remaining = self.buf.length() - offset
    let next : Array[Byte] = []
    for i in 0..<remaining {
      next.push(self.buf[offset + i])
    }
    self.buf.clear()
    for b in next {
      self.buf.push(b)
    }
  }
  frames
}

///|
/// Verifies that no truncated partial frame bytes remain at EOF.
///
/// Raises `RpcError(DataLoss, ...)` if any leftover bytes remain.
pub fn FrameDecoder::finish(self : FrameDecoder) -> Unit raise @client.RpcError {
  if !self.buf.is_empty() {
    raise @client.RpcError::new(
      @client.RpcErrorCode::DataLoss,
      "truncated SkirRPC frame at EOF (" +
      self.buf.length().to_string() +
      " trailing bytes)",
    )
  }
}
