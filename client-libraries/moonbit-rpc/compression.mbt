///|
/// Pluggable message compression codec for SkirRPC `application/skir` frames.
pub(all) struct CompressionCodec {
  /// Wire encoding name sent in `skir-encoding` / `skir-accept-encoding`
  /// (e.g. `"identity"`, `"gzip"`).
  name : String
  /// Compresses `input` bytes.
  compress : async (Bytes) -> Bytes
  /// Decompresses `input` bytes, enforcing `max_output_bytes` to defend
  /// against decompression bombs (raising `@client.RpcError` with
  /// `ResourceExhausted` if exceeded).
  decompress : async (Bytes, Int32) -> Bytes
}

///|
/// No-op `"identity"` compression codec.
pub fn identity_codec() -> CompressionCodec {
  {
    name: "identity",
    compress: data => data,
    decompress: (data, max_bytes) => {
      if data.length() > max_bytes {
        raise @client.RpcError::new(
          @client.RpcErrorCode::ResourceExhausted,
          "message exceeds max receive size of " +
          max_bytes.to_string() +
          " bytes",
        )
      }
      data
    },
  }
}

///|
/// Built-in `"gzip"` compression codec backed by `moonbitlang/async/gzip` with
/// streaming decompression-bomb protection (`max_output_bytes + 1` cap).
pub fn gzip_codec() -> CompressionCodec {
  {
    name: "gzip",
    compress: data => gzip_compress(data),
    decompress: (data, max_bytes) => gzip_decompress(data, max_bytes),
  }
}

///|
/// Helper `@io.Writer` collecting written bytes into an in-memory buffer.
priv struct BytesCollector {
  buf : Array[Byte]
}

///|
impl @io.Writer for BytesCollector with fn write_once(self, data, offset~, len~) {
  for i in 0..<len {
    self.buf.push(data[offset + i])
  }
  len
}

///|
/// Helper `@io.Reader` reading from an in-memory `Bytes` slice.
priv struct BytesReader {
  data : Bytes
  mut pos : Int32
  rbuf : @io.ReaderBuffer
}

///|
impl @io.Reader for BytesReader with fn _get_internal_buffer(self) {
  self.rbuf
}

///|
impl @io.Reader for BytesReader with fn _direct_read(
  self,
  dst,
  offset~,
  max_len~,
) {
  let remaining = self.data.length() - self.pos
  if remaining <= 0 {
    return 0
  }
  let n = if remaining < max_len { remaining } else { max_len }
  for i in 0..<n {
    dst[offset + i] = self.data[self.pos + i]
  }
  self.pos = self.pos + n
  n
}

///|
async fn gzip_compress(data : Bytes) -> Bytes {
  let collector : BytesCollector = { buf: [], }
  let encoder = @gzip.Encoder::Encoder(collector)
  encoder.write(data)
  encoder.end()
  Bytes::from_array(collector.buf)
}

///|
async fn gzip_decompress(
  data : Bytes,
  max_output_bytes : Int32,
) -> Bytes raise @client.RpcError {
  let reader : BytesReader = { data, pos: 0, rbuf: @io.ReaderBuffer::new(), }
  let decoder = @gzip.Decoder::Decoder(reader)
  let out : Array[Byte] = []
  let chunk = FixedArray::make(8192, b'\x00')
  while true {
    let n = decoder.read(chunk, offset=0, max_len=8192) catch {
      err =>
        raise @client.RpcError::new(
          @client.RpcErrorCode::DataLoss,
          "gzip decompression failed: " + err.to_string(),
        )
    }
    if n <= 0 {
      break
    }
    if out.length() + n > max_output_bytes {
      raise @client.RpcError::new(
        @client.RpcErrorCode::ResourceExhausted,
        "decompressed message exceeds max receive size of " +
        max_output_bytes.to_string() +
        " bytes",
      )
    }
    for i in 0..<n {
      out.push(chunk[i])
    }
  }
  Bytes::from_array(out)
}

///|
/// Builds the default codec registry (`identity`, `gzip`) plus any custom
/// codecs supplied by the caller.
pub fn build_codec_map(
  custom_codecs : Array[CompressionCodec],
) -> Map[String, CompressionCodec] {
  let map : Map[String, CompressionCodec] = Map([])
  let id = identity_codec()
  let gz = gzip_codec()
  map.set(id.name, id)
  map.set(gz.name, gz)
  for c in custom_codecs {
    map.set(c.name.to_lower(), c)
  }
  map
}

///|
/// Builds the `skir-accept-encoding` header value listing all non-identity
/// codecs in `codec_map`.
pub fn accept_encoding_header(
  codec_map : Map[String, CompressionCodec],
) -> String {
  let names : Array[String] = []
  for name, _ in codec_map {
    if name != "identity" {
      names.push(name)
    }
  }
  let sb = StringBuilder()
  for i, name in names {
    if i > 0 {
      sb.write_string(", ")
    }
    sb.write_string(name)
  }
  sb.to_string()
}

///|
/// Negotiates an outbound response compression codec from the server's
/// preferred `response_compression` and the client's `skir-accept-encoding`.
pub fn negotiate_response_codec(
  preferred : String,
  client_accept_encoding : String?,
  codec_map : Map[String, CompressionCodec],
) -> CompressionCodec {
  let pref = preferred.to_lower()
  if pref == "" || pref == "identity" {
    return identity_codec()
  }
  match client_accept_encoding {
    Some(accept) => {
      let accepted : Array[String] = []
      for part in accept.split(",") {
        let name = part.trim().to_owned().to_lower()
        if name != "" {
          accepted.push(name)
        }
      }
      if accepted.contains(pref) {
        match codec_map.get(pref) {
          Some(c) => return c
          None => ()
        }
      }
      identity_codec()
    }
    None => identity_codec()
  }
}
