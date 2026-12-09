import gleam/bit_array
import gleam/bytes_tree
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import skir_client/headers.{type Headers}
import skir_client/serializer.{type Serializer}
import skir_client/type_descriptor.{type PrimitiveType, type TypeSignature}

/// Canonical SkirRPC error codes, aligned 1:1 with gRPC status codes `1..16`.
pub type RpcErrorCode {
  /// The operation was cancelled, typically by the caller (wire `1`, HTTP `499`).
  Cancelled
  /// Unknown or unmapped error (wire `2`, HTTP `500`).
  Unknown
  /// The client specified an invalid argument (wire `3`, HTTP `400`).
  InvalidArgument
  /// The deadline expired before the operation could complete (wire `4`, HTTP `504`).
  DeadlineExceeded
  /// The requested entity was not found (wire `5`, HTTP `404`).
  NotFound
  /// The entity that a client attempted to create already exists (wire `6`, HTTP `409`).
  AlreadyExists
  /// The caller does not have permission to execute the operation (wire `7`, HTTP `403`).
  PermissionDenied
  /// Some resource has been exhausted (wire `8`, HTTP `429`).
  ResourceExhausted
  /// The system is not in a state required for execution (wire `9`, HTTP `400`).
  FailedPrecondition
  /// The operation was aborted, typically due to a concurrency issue (wire `10`, HTTP `409`).
  Aborted
  /// The operation was attempted past the valid range (wire `11`, HTTP `400`).
  OutOfRange
  /// The operation is not implemented or not supported (wire `12`, HTTP `501`).
  Unimplemented
  /// Internal server error (wire `13`, HTTP `500`).
  Internal
  /// The service is currently unavailable (wire `14`, HTTP `503`).
  Unavailable
  /// Unrecoverable data loss or corruption (wire `15`, HTTP `500`).
  DataLoss
  /// The request does not have valid authentication credentials (wire `16`, HTTP `401`).
  Unauthenticated
}

/// A serialized typed Skir error detail attached to an `RpcError`.
pub type PackedErrorDetail {
  PackedErrorDetail(
    /// Deterministic cross-language Skir type identifier
    /// (e.g. `"record:errors.skir:QuotaFailure"` or `"primitive:string"`).
    type_id: String,
    /// Encoded Skir payload bytes (UTF-8 dense JSON or Skir binary).
    payload: BitArray,
  )
}

/// Canonical SkirRPC error returned by both embedded HTTP/1.1 `Service` and
/// standalone HTTP/2 `RpcServer` handlers, as well as `SimpleRpcClient` and
/// `StreamingRpcClient`.
pub type RpcError {
  RpcError(
    /// Canonical SkirRPC error code.
    code: RpcErrorCode,
    /// Human-readable error message.
    message: String,
    /// Initial response headers received with the error, if any.
    headers: Headers,
    /// Trailing response headers received with the error, if any.
    trailers: Headers,
    /// Attached typed Skir error details.
    details: List(PackedErrorDetail),
  )
}

/// Constructs an `RpcError` with the given `code` and `message`, empty headers
/// and trailers, and no details.
pub fn new(code: RpcErrorCode, message: String) -> RpcError {
  RpcError(
    code: code,
    message: message,
    headers: headers.empty(),
    trailers: headers.empty(),
    details: [],
  )
}

/// Returns a copy of `err` with `headers` attached.
pub fn with_headers(err: RpcError, hdrs: Headers) -> RpcError {
  RpcError(..err, headers: hdrs)
}

/// Returns a copy of `err` with `trailers` attached.
pub fn with_trailers(err: RpcError, trls: Headers) -> RpcError {
  RpcError(..err, trailers: trls)
}

/// Attaches a typed Skir error detail to `err` using `serializer`.
///
/// The client can decode this detail via `get_detail` or `get_details` using
/// the same Skir type's serializer (even across different programming languages).
pub fn with_detail(err: RpcError, ser: Serializer(a), value: a) -> RpcError {
  let tid = type_id(ser)
  let payload = bit_array.from_string(serializer.to_dense_json_code(ser, value))
  let detail = PackedErrorDetail(type_id: tid, payload: payload)
  RpcError(..err, details: list.append(err.details, [detail]))
}

/// Decodes and returns the first error detail matching `serializer`, or
/// `Error(Nil)` if no matching detail is present or decoding fails.
pub fn get_detail(err: RpcError, ser: Serializer(a)) -> Result(a, Nil) {
  case get_details(err, ser) {
    [first, ..] -> Ok(first)
    [] -> Error(Nil)
  }
}

/// Decodes and returns all error details matching `serializer`.
pub fn get_details(err: RpcError, ser: Serializer(a)) -> List(a) {
  let expected = type_id(ser)
  list.filter_map(err.details, fn(d) {
    case d.type_id == expected {
      False -> Error(Nil)
      True ->
        serializer.from_bytes_with_options(
          ser,
          d.payload,
          keep_unrecognized_values: True,
          max_nesting_depth: -1,
        )
        |> result.replace_error(Nil)
    }
  })
}

// =============================================================================
// RpcErrorCode conversions
// =============================================================================

/// Maps an `RpcErrorCode` to its canonical wire integer (`1..16`).
pub fn wire_number(code: RpcErrorCode) -> Int {
  case code {
    Cancelled -> 1
    Unknown -> 2
    InvalidArgument -> 3
    DeadlineExceeded -> 4
    NotFound -> 5
    AlreadyExists -> 6
    PermissionDenied -> 7
    ResourceExhausted -> 8
    FailedPrecondition -> 9
    Aborted -> 10
    OutOfRange -> 11
    Unimplemented -> 12
    Internal -> 13
    Unavailable -> 14
    DataLoss -> 15
    Unauthenticated -> 16
  }
}

/// Maps a canonical wire integer (`1..16`) to an `RpcErrorCode`.
/// Returns `Error(Nil)` for `0` ("ok") or out-of-range integers.
pub fn from_wire_number(n: Int) -> Result(RpcErrorCode, Nil) {
  case n {
    1 -> Ok(Cancelled)
    2 -> Ok(Unknown)
    3 -> Ok(InvalidArgument)
    4 -> Ok(DeadlineExceeded)
    5 -> Ok(NotFound)
    6 -> Ok(AlreadyExists)
    7 -> Ok(PermissionDenied)
    8 -> Ok(ResourceExhausted)
    9 -> Ok(FailedPrecondition)
    10 -> Ok(Aborted)
    11 -> Ok(OutOfRange)
    12 -> Ok(Unimplemented)
    13 -> Ok(Internal)
    14 -> Ok(Unavailable)
    15 -> Ok(DataLoss)
    16 -> Ok(Unauthenticated)
    _ -> Error(Nil)
  }
}

/// Maps an `RpcErrorCode` to its canonical lowercase snake_case string name.
pub fn to_string(code: RpcErrorCode) -> String {
  case code {
    Cancelled -> "cancelled"
    Unknown -> "unknown"
    InvalidArgument -> "invalid_argument"
    DeadlineExceeded -> "deadline_exceeded"
    NotFound -> "not_found"
    AlreadyExists -> "already_exists"
    PermissionDenied -> "permission_denied"
    ResourceExhausted -> "resource_exhausted"
    FailedPrecondition -> "failed_precondition"
    Aborted -> "aborted"
    OutOfRange -> "out_of_range"
    Unimplemented -> "unimplemented"
    Internal -> "internal"
    Unavailable -> "unavailable"
    DataLoss -> "data_loss"
    Unauthenticated -> "unauthenticated"
  }
}

/// Parses a canonical error code string (case-insensitive) or numeric wire
/// string (`"1".."16"`) into an `RpcErrorCode`.
pub fn from_string(raw: String) -> Result(RpcErrorCode, Nil) {
  let normalized =
    raw
    |> string.trim()
    |> string.lowercase()
  case normalized {
    "cancelled" | "1" -> Ok(Cancelled)
    "unknown" | "2" -> Ok(Unknown)
    "invalid_argument" | "3" -> Ok(InvalidArgument)
    "deadline_exceeded" | "4" -> Ok(DeadlineExceeded)
    "not_found" | "5" -> Ok(NotFound)
    "already_exists" | "6" -> Ok(AlreadyExists)
    "permission_denied" | "7" -> Ok(PermissionDenied)
    "resource_exhausted" | "8" -> Ok(ResourceExhausted)
    "failed_precondition" | "9" -> Ok(FailedPrecondition)
    "aborted" | "10" -> Ok(Aborted)
    "out_of_range" | "11" -> Ok(OutOfRange)
    "unimplemented" | "12" -> Ok(Unimplemented)
    "internal" | "13" -> Ok(Internal)
    "unavailable" | "14" -> Ok(Unavailable)
    "data_loss" | "15" -> Ok(DataLoss)
    "unauthenticated" | "16" -> Ok(Unauthenticated)
    _ -> Error(Nil)
  }
}

/// Maps an `RpcErrorCode` to its canonical HTTP status code.
pub fn to_http_status(code: RpcErrorCode) -> Int {
  case code {
    Cancelled -> 499
    Unknown -> 500
    InvalidArgument -> 400
    DeadlineExceeded -> 504
    NotFound -> 404
    AlreadyExists -> 409
    PermissionDenied -> 403
    ResourceExhausted -> 429
    FailedPrecondition -> 400
    Aborted -> 409
    OutOfRange -> 400
    Unimplemented -> 501
    Internal -> 500
    Unavailable -> 503
    DataLoss -> 500
    Unauthenticated -> 401
  }
}

/// Maps a non-2xx HTTP status code to a canonical `RpcErrorCode`.
pub fn from_http_status(status: Int) -> RpcErrorCode {
  case status {
    400 | 422 -> InvalidArgument
    401 -> Unauthenticated
    403 -> PermissionDenied
    404 -> NotFound
    408 | 504 -> DeadlineExceeded
    409 -> AlreadyExists
    412 -> FailedPrecondition
    416 -> OutOfRange
    429 -> ResourceExhausted
    499 -> Cancelled
    501 -> Unimplemented
    502 | 503 -> Unavailable
    500 -> Internal
    s if s >= 400 && s < 500 -> FailedPrecondition
    s if s >= 500 && s < 600 -> Internal
    _ -> Unknown
  }
}

// =============================================================================
// Deterministic Cross-Language Type ID
// =============================================================================

/// Computes the deterministic cross-language type identifier for `ser` used
/// when packing and matching typed `RpcError` details.
pub fn type_id(ser: Serializer(a)) -> String {
  let td = serializer.type_descriptor(ser)
  type_signature_to_type_id(td.type_sig)
}

fn type_signature_to_type_id(sig: TypeSignature) -> String {
  case sig {
    type_descriptor.Primitive(p) -> "primitive:" <> primitive_name(p)
    type_descriptor.Record(id) -> "record:" <> id
    type_descriptor.Optional(inner) ->
      "optional:" <> json.to_string(type_signature_to_compact_json(inner))
    type_descriptor.Array(item_type, key_extractor) ->
      "array:"
      <> json.to_string(array_value_to_compact_json(item_type, key_extractor))
  }
}

fn type_signature_to_compact_json(sig: TypeSignature) -> json.Json {
  case sig {
    type_descriptor.Primitive(p) ->
      json.object([
        #("kind", json.string("primitive")),
        #("value", json.string(primitive_name(p))),
      ])
    type_descriptor.Record(id) ->
      json.object([
        #("kind", json.string("record")),
        #("value", json.string(id)),
      ])
    type_descriptor.Optional(inner) ->
      json.object([
        #("kind", json.string("optional")),
        #("value", type_signature_to_compact_json(inner)),
      ])
    type_descriptor.Array(item_type, key_extractor) ->
      json.object([
        #("kind", json.string("array")),
        #("value", array_value_to_compact_json(item_type, key_extractor)),
      ])
  }
}

fn array_value_to_compact_json(
  item_type: TypeSignature,
  key_extractor: String,
) -> json.Json {
  case key_extractor {
    "" -> json.object([#("item", type_signature_to_compact_json(item_type))])
    key ->
      json.object([
        #("item", type_signature_to_compact_json(item_type)),
        #("key_extractor", json.string(key)),
      ])
  }
}

fn primitive_name(p: PrimitiveType) -> String {
  case p {
    type_descriptor.Bool -> "bool"
    type_descriptor.Int32 -> "int32"
    type_descriptor.Int64 -> "int64"
    type_descriptor.Hash64 -> "hash64"
    type_descriptor.Float32 -> "float32"
    type_descriptor.Float64 -> "float64"
    type_descriptor.Timestamp -> "timestamp"
    type_descriptor.StringType -> "string"
    type_descriptor.Bytes -> "bytes"
  }
}

// =============================================================================
// Binary / Base64 Wire Packing for Error Details
// =============================================================================

/// Packs a list of `PackedErrorDetail` entries into the canonical SkirRPC
/// binary wire format:
/// `[count: u16 BE]([type_id_len: u16 BE][type_id_utf8][payload_len: u32 BE][payload])*`
pub fn pack_details(details: List(PackedErrorDetail)) -> BitArray {
  let count = list.length(details)
  let init = bytes_tree.from_bit_array(<<count:16-big>>)
  list.fold(details, init, fn(acc, d) {
    let tid_bytes = bit_array.from_string(d.type_id)
    let tid_len = bit_array.byte_size(tid_bytes)
    let payload_len = bit_array.byte_size(d.payload)
    acc
    |> bytes_tree.append(<<tid_len:16-big>>)
    |> bytes_tree.append(tid_bytes)
    |> bytes_tree.append(<<payload_len:32-big>>)
    |> bytes_tree.append(d.payload)
  })
  |> bytes_tree.to_bit_array()
}

/// Unpacks a list of `PackedErrorDetail` entries from the canonical SkirRPC
/// binary wire format.
pub fn unpack_details(
  bytes: BitArray,
) -> Result(List(PackedErrorDetail), String) {
  case bytes {
    <<>> -> Ok([])
    <<count:16-big, rest:bits>> -> unpack_details_loop(rest, count, [])
    _ -> Error("truncated error details header")
  }
}

fn unpack_details_loop(
  rest: BitArray,
  remaining: Int,
  acc: List(PackedErrorDetail),
) -> Result(List(PackedErrorDetail), String) {
  case remaining {
    0 -> Ok(list.reverse(acc))
    _ ->
      case rest {
        <<
          tid_len:16-big,
          tid_bytes:bytes-size(tid_len),
          payload_len:32-big,
          payload:bytes-size(payload_len),
          tail:bits,
        >> ->
          case bit_array.to_string(tid_bytes) {
            Ok(tid) ->
              unpack_details_loop(tail, remaining - 1, [
                PackedErrorDetail(type_id: tid, payload: payload),
                ..acc
              ])
            Error(_) -> Error("invalid UTF-8 in error detail type_id")
          }
        _ -> Error("truncated error detail entry")
      }
  }
}

/// Packs a list of `PackedErrorDetail` entries and Base64-encodes the result
/// for the `0x02` End-Of-Stream JSON envelope or `skir-error-details-bin` header.
pub fn pack_details_base64(details: List(PackedErrorDetail)) -> String {
  details
  |> pack_details()
  |> bit_array.base64_encode(True)
}

/// Decodes a Base64-encoded error details payload.
pub fn unpack_details_base64(
  encoded: String,
) -> Result(List(PackedErrorDetail), String) {
  case string.trim(encoded) {
    "" -> Ok([])
    trimmed ->
      case bit_array.base64_decode(trimmed) {
        Ok(bytes) -> unpack_details(bytes)
        Error(_) -> Error("invalid base64 in error details")
      }
  }
}

// =============================================================================
// Percent-Encoding for skir-message Header
// =============================================================================

/// Percent-encodes non-printable-ASCII bytes and `%` for HTTP header safety
/// in `skir-message`.
pub fn encode_status_message(message: String) -> String {
  let bytes = bit_array.from_string(message)
  encode_status_bytes(bytes, bytes_tree.new())
  |> bytes_tree.to_bit_array()
  |> bit_array.to_string()
  |> result.unwrap("")
}

fn encode_status_bytes(
  rest: BitArray,
  acc: bytes_tree.BytesTree,
) -> bytes_tree.BytesTree {
  case rest {
    <<>> -> acc
    <<b:8, tail:bits>> ->
      case b >= 0x20 && b <= 0x7E && b != 0x25 {
        True -> encode_status_bytes(tail, bytes_tree.append(acc, <<b:8>>))
        False -> {
          let hex = byte_to_upper_hex(b)
          encode_status_bytes(tail, bytes_tree.append_string(acc, "%" <> hex))
        }
      }
    _ -> acc
  }
}

fn byte_to_upper_hex(b: Int) -> String {
  let hi = int.bitwise_shift_right(b, 4)
  let lo = int.bitwise_and(b, 0x0F)
  nibble_to_hex(hi) <> nibble_to_hex(lo)
}

fn nibble_to_hex(n: Int) -> String {
  case n {
    0 -> "0"
    1 -> "1"
    2 -> "2"
    3 -> "3"
    4 -> "4"
    5 -> "5"
    6 -> "6"
    7 -> "7"
    8 -> "8"
    9 -> "9"
    10 -> "A"
    11 -> "B"
    12 -> "C"
    13 -> "D"
    14 -> "E"
    _ -> "F"
  }
}

/// Decodes a percent-encoded `skir-message` header value back into UTF-8.
pub fn decode_status_message(encoded: String) -> String {
  let bytes = bit_array.from_string(encoded)
  let decoded =
    decode_status_bytes(bytes, bytes_tree.new())
    |> bytes_tree.to_bit_array()
  case bit_array.to_string(decoded) {
    Ok(s) -> s
    Error(_) -> encoded
  }
}

fn decode_status_bytes(
  rest: BitArray,
  acc: bytes_tree.BytesTree,
) -> bytes_tree.BytesTree {
  case rest {
    <<>> -> acc
    <<0x25, h1:8, h2:8, tail:bits>> ->
      case hex_nibble(h1), hex_nibble(h2) {
        Ok(a), Ok(b) -> {
          let byte = int.bitwise_or(int.bitwise_shift_left(a, 4), b)
          decode_status_bytes(tail, bytes_tree.append(acc, <<byte:8>>))
        }
        _, _ ->
          decode_status_bytes(
            <<h1:8, h2:8, tail:bits>>,
            bytes_tree.append(acc, <<0x25>>),
          )
      }
    <<b:8, tail:bits>> ->
      decode_status_bytes(tail, bytes_tree.append(acc, <<b:8>>))
    _ -> acc
  }
}

fn hex_nibble(b: Int) -> Result(Int, Nil) {
  case b {
    c if c >= 0x30 && c <= 0x39 -> Ok(c - 0x30)
    c if c >= 0x41 && c <= 0x46 -> Ok(c - 0x41 + 10)
    c if c >= 0x61 && c <= 0x66 -> Ok(c - 0x61 + 10)
    _ -> Error(Nil)
  }
}
