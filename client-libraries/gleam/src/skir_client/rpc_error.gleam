import gleam/bit_array
import gleam/bytes_tree
import gleam/int
import gleam/result
import gleam/string
import skir_client/headers.{type Headers}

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

/// Canonical SkirRPC error returned by both embedded HTTP/1.1 `Service` and
/// standalone HTTP/2 `RpcServer` handlers, as well as `SimpleRpcClient` and
/// `StreamingRpcClient`.
pub type RpcError {
  RpcError(
    /// Canonical SkirRPC error code.
    code: RpcErrorCode,
    /// Human-readable error message.
    message: String,
    /// Optional plain UTF-8 string error detail (for example a JSON-serialized
    /// Skir payload).
    detail: String,
    /// Initial response headers received with the error, if any.
    headers: Headers,
    /// Trailing response headers received with the error, if any.
    trailers: Headers,
  )
}

/// Constructs an `RpcError` with the given `code` and `message`, empty
/// `detail`, and empty headers and trailers.
pub fn new(code: RpcErrorCode, message: String) -> RpcError {
  RpcError(
    code: code,
    message: message,
    detail: "",
    headers: headers.empty(),
    trailers: headers.empty(),
  )
}

/// Returns a copy of `err` with `detail` attached.
pub fn with_detail(err: RpcError, detail: String) -> RpcError {
  RpcError(..err, detail: detail)
}

/// Returns a copy of `err` with `headers` attached.
pub fn with_headers(err: RpcError, hdrs: Headers) -> RpcError {
  RpcError(..err, headers: hdrs)
}

/// Returns a copy of `err` with `trailers` attached.
pub fn with_trailers(err: RpcError, trls: Headers) -> RpcError {
  RpcError(..err, trailers: trls)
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
// Percent-Encoding for skir-message and skir-detail Headers
// =============================================================================

/// Percent-encodes non-printable-ASCII bytes and `%` for HTTP header safety
/// in `skir-message` and `skir-detail`.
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

/// Decodes a percent-encoded `skir-message` or `skir-detail` header value back
/// into UTF-8.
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
