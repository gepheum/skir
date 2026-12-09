///|
test "timeout formatting and parsing" {
  assert_eq(format_skir_timeout(500L), "500m")
  assert_eq(format_skir_timeout(0L), "1m")
  assert_eq(parse_skir_timeout("500m"), Some(500L))
  assert_eq(parse_skir_timeout("5S"), Some(5000L))
  assert_eq(parse_skir_timeout("2M"), Some(120000L))
  assert_eq(parse_skir_timeout("1H"), Some(3600000L))
  assert_eq(parse_skir_timeout("2500u"), Some(3L))
  assert_eq(parse_skir_timeout("2500000n"), Some(3L))
  assert_eq(parse_skir_timeout("bad"), None)
  assert_eq(parse_skir_timeout("12X"), None)
}

///|
test "FrameDecoder handles split chunks, unknown flags, oversized frames, and truncated EOF" {
  let payload = b"{\"hello\":\"world\"}"
  let frame = encode_frame(frame_flag_none, payload)
  let dec = FrameDecoder::new(max_receive_message_bytes=1024)
  // Feed byte by byte
  let decoded : Array[DecodedFrame] = []
  for i in 0..<frame.length() {
    let part = Bytes::from_array([frame[i]])
    for f in dec.push(part) {
      decoded.push(f)
    }
  }
  dec.finish()
  assert_eq(decoded.length(), 1)
  assert_eq(decoded[0].flags, frame_flag_none)
  assert_eq(decoded[0].payload, payload)

  // Unknown flags -> Internal
  let dec_bad_flag = FrameDecoder::new()
  let mut bad_flag_code : @client.RpcErrorCode? = None
  let _ = dec_bad_flag.push(
    Bytes::from_array([b'\x04', b'\x00', b'\x00', b'\x00', b'\x00']),
  ) catch {
    @client.RpcError(code~, ..) => {
      bad_flag_code = Some(code)
      []
    }
  }
  assert_eq(bad_flag_code, Some(@client.RpcErrorCode::Internal))

  // Oversized frame -> ResourceExhausted
  let dec_small = FrameDecoder::new(max_receive_message_bytes=4)
  let mut big_code : @client.RpcErrorCode? = None
  let _ = dec_small.push(encode_frame(frame_flag_none, b"123456")) catch {
    @client.RpcError(code~, ..) => {
      big_code = Some(code)
      []
    }
  }
  assert_eq(big_code, Some(@client.RpcErrorCode::ResourceExhausted))

  // Truncated EOF -> DataLoss
  let dec_trunc = FrameDecoder::new()
  let _ = dec_trunc.push(
    Bytes::from_array([b'\x00', b'\x00', b'\x00', b'\x00', b'\x0A', b'a']),
  )
  let mut trunc_code : @client.RpcErrorCode? = None
  dec_trunc.finish() catch {
    @client.RpcError(code~, ..) => trunc_code = Some(code)
  }
  assert_eq(trunc_code, Some(@client.RpcErrorCode::DataLoss))
}

///|
test "EndStreamEnvelope round-trip with typed details and trailers" {
  let err = @client.RpcError::new(
    @client.RpcErrorCode::PermissionDenied,
    "forbidden",
  ).with_detail(@client.string_serializer(), "scope:admin")
  let trailers = @client.Headers::of([
    ("x-trace-id", "t1"),
    ("x-tag", "a"),
    ("x-tag", "b"),
  ])
  let frame = encode_end_stream_frame({
    code: err.code().wire_number(),
    message: err.message(),
    details: err.raw_details(),
    trailers,
  })
  let dec = FrameDecoder::new()
  let frames = dec.push(frame)
  dec.finish()
  assert_eq(frames.length(), 1)
  assert_eq(frames[0].is_end_stream(), true)
  let env = decode_end_stream_envelope(frames[0].payload)
  assert_eq(env.code, 7)
  assert_eq(env.message, "forbidden")
  assert_eq(env.trailers.get("x-trace-id"), Some("t1"))
  assert_eq(env.trailers.get_all("x-tag"), ["a", "b"])
  let reconstructed = @client.RpcError::new(
    @client.RpcErrorCode::PermissionDenied,
    env.message,
    details=env.details,
  )
  assert_eq(
    reconstructed.get_detail(@client.string_serializer()),
    Some("scope:admin"),
  )
}

///|
async test "gzip compression round-trip and zip-bomb protection" {
  let codec = gzip_codec()
  let sb = StringBuilder()
  for _ in 0..<200 {
    sb.write_string("aaaaaaaaaa")
  }
  let raw = @utf8.encode(sb.to_string()) // 2000 bytes
  let compressed = (codec.compress)(raw)
  assert_true(compressed.length() < raw.length())
  let decompressed = (codec.decompress)(compressed, 4096)
  assert_eq(decompressed, raw)

  // Zip-bomb protection: limit smaller than decompressed size -> ResourceExhausted
  let mut bomb_code : @client.RpcErrorCode? = None
  let _ = (codec.decompress)(compressed, 512) catch {
    @client.RpcError(code~, ..) => {
      bomb_code = Some(code)
      b""
    }
    _ => b""
  }
  assert_eq(bomb_code, Some(@client.RpcErrorCode::ResourceExhausted))
}

///|
test "HPACK encode/decode and Huffman decoding" {
  let headers = [
    (":method", "POST"),
    (":scheme", "http"),
    (":path", "/myapi/Echo:101"),
    ("content-type", "application/skir"),
    ("x-custom-header", "hello-world"),
  ]
  let encoded = encode_hpack_headers(headers)
  let dec = HpackDecoder::new()
  let decoded = dec.decode(encoded)
  assert_eq(decoded, headers)

  // RFC 7541 Appendix C.4.1 Huffman-encoded "www.example.com"
  let huff_bytes = Bytes::from_array([
    b'\xF1', b'\xE3', b'\xC2', b'\xE5', b'\xF2', b'\x3A', b'\x6B', b'\xA0', b'\xAB',
    b'\x90', b'\xF4', b'\xFF',
  ])
  let plain = hpack_huffman_decode(huff_bytes, 0, huff_bytes.length())
  assert_eq(@utf8.decode(plain[:]), "www.example.com")
}
