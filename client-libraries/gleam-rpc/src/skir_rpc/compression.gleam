import gleam/bit_array
import gleam/list
import gleam/string
import skir_client/rpc_error.{type RpcError}
import skir_rpc/internal/sys

/// A pluggable compression codec for SkirRPC message frames.
///
/// Built-in codecs are `identity_codec()`, `gzip_codec()`, and
/// `deflate_codec()`. Custom codecs can be registered on `RpcServer` and
/// `StreamingRpcClient` via the `codecs` option.
pub type CompressionCodec {
  CompressionCodec(
    /// Wire encoding name used in `skir-encoding` and `skir-accept-encoding`
    /// headers (e.g. `"gzip"`, `"deflate"`, `"identity"`).
    name: String,
    /// Compresses uncompressed payload bytes.
    compress: fn(BitArray) -> Result(BitArray, RpcError),
    /// Decompresses compressed payload bytes, aborting with `ResourceExhausted`
    /// if the uncompressed size exceeds `max_bytes` (zip-bomb protection).
    decompress: fn(BitArray, Int) -> Result(BitArray, RpcError),
  )
}

/// No-op `"identity"` codec.
pub fn identity_codec() -> CompressionCodec {
  CompressionCodec(
    name: "identity",
    compress: fn(data) { Ok(data) },
    decompress: fn(data, max_bytes) {
      case bit_array.byte_size(data) > max_bytes {
        True ->
          Error(rpc_error.new(
            rpc_error.ResourceExhausted,
            "Message exceeds max_receive_message_bytes",
          ))
        False -> Ok(data)
      }
    },
  )
}

/// Built-in `"gzip"` codec backed by Erlang `:zlib` with streaming zip-bomb
/// protection bounded to `max_bytes`.
pub fn gzip_codec() -> CompressionCodec {
  CompressionCodec(
    name: "gzip",
    compress: fn(data) {
      case sys.gzip_compress(data) {
        Ok(out) -> Ok(out)
        Error(msg) -> Error(rpc_error.new(rpc_error.Internal, msg))
      }
    },
    decompress: fn(data, max_bytes) {
      case sys.gzip_decompress_bounded(data, max_bytes) {
        Ok(out) -> Ok(out)
        Error(sys.ResourceExhausted) ->
          Error(rpc_error.new(
            rpc_error.ResourceExhausted,
            "Decompressed gzip message exceeds max_receive_message_bytes",
          ))
        Error(sys.DataError(msg)) ->
          Error(rpc_error.new(rpc_error.DataLoss, msg))
      }
    },
  )
}

/// Built-in `"deflate"` codec backed by Erlang `:zlib` with streaming zip-bomb
/// protection bounded to `max_bytes`.
pub fn deflate_codec() -> CompressionCodec {
  CompressionCodec(
    name: "deflate",
    compress: fn(data) {
      case sys.deflate_compress(data) {
        Ok(out) -> Ok(out)
        Error(msg) -> Error(rpc_error.new(rpc_error.Internal, msg))
      }
    },
    decompress: fn(data, max_bytes) {
      case sys.deflate_decompress_bounded(data, max_bytes) {
        Ok(out) -> Ok(out)
        Error(sys.ResourceExhausted) ->
          Error(rpc_error.new(
            rpc_error.ResourceExhausted,
            "Decompressed deflate message exceeds max_receive_message_bytes",
          ))
        Error(sys.DataError(msg)) ->
          Error(rpc_error.new(rpc_error.DataLoss, msg))
      }
    },
  )
}

/// Returns the default built-in codecs (`identity`, `gzip`, `deflate`) merged
/// with any custom user-supplied codecs (custom codecs take precedence if a
/// name matches).
pub fn all_codecs(custom: List(CompressionCodec)) -> List(CompressionCodec) {
  list.append(custom, [gzip_codec(), deflate_codec(), identity_codec()])
}

/// Looks up a codec by case-insensitive wire name.
pub fn find_codec(
  codecs: List(CompressionCodec),
  name: String,
) -> Result(CompressionCodec, Nil) {
  let target =
    name
    |> string.trim()
    |> string.lowercase()
  list.find(codecs, fn(c) { string.lowercase(c.name) == target })
}

/// Formats the `skir-accept-encoding` header value listing all non-identity
/// codec names.
pub fn accept_encoding_header(codecs: List(CompressionCodec)) -> String {
  codecs
  |> list.filter(fn(c) { string.lowercase(c.name) != "identity" })
  |> list.map(fn(c) { string.lowercase(c.name) })
  |> list.unique()
  |> string.join(", ")
}

/// Checks whether a peer's `skir-accept-encoding` header advertises support
/// for `encoding_name`.
pub fn peer_accepts_encoding(
  accept_header: String,
  encoding_name: String,
) -> Bool {
  let target = string.lowercase(string.trim(encoding_name))
  case target {
    "identity" | "" -> True
    _ ->
      accept_header
      |> string.split(",")
      |> list.any(fn(part) { string.lowercase(string.trim(part)) == target })
  }
}
