///|
/// Canonical SkirRPC error codes, aligned 1:1 with gRPC status codes `1..16`.
///
/// Wire code `0` represents internal `"ok"` and is not an error code.
#derive(Eq, Hash, Debug)
pub(all) enum RpcErrorCode {
  Cancelled
  Unknown
  InvalidArgument
  DeadlineExceeded
  NotFound
  AlreadyExists
  PermissionDenied
  ResourceExhausted
  FailedPrecondition
  Aborted
  OutOfRange
  Unimplemented
  Internal
  Unavailable
  DataLoss
  Unauthenticated
}

///|
/// Returns the canonical wire number (`1..16`) for this error code.
pub fn RpcErrorCode::wire_number(self : RpcErrorCode) -> Int32 {
  match self {
    Cancelled => 1
    Unknown => 2
    InvalidArgument => 3
    DeadlineExceeded => 4
    NotFound => 5
    AlreadyExists => 6
    PermissionDenied => 7
    ResourceExhausted => 8
    FailedPrecondition => 9
    Aborted => 10
    OutOfRange => 11
    Unimplemented => 12
    Internal => 13
    Unavailable => 14
    DataLoss => 15
    Unauthenticated => 16
  }
}

///|
/// Converts a canonical wire number (`1..16`) to its `RpcErrorCode`.
pub fn RpcErrorCode::from_wire_number(n : Int32) -> RpcErrorCode? {
  match n {
    1 => Some(Cancelled)
    2 => Some(Unknown)
    3 => Some(InvalidArgument)
    4 => Some(DeadlineExceeded)
    5 => Some(NotFound)
    6 => Some(AlreadyExists)
    7 => Some(PermissionDenied)
    8 => Some(ResourceExhausted)
    9 => Some(FailedPrecondition)
    10 => Some(Aborted)
    11 => Some(OutOfRange)
    12 => Some(Unimplemented)
    13 => Some(Internal)
    14 => Some(Unavailable)
    15 => Some(DataLoss)
    16 => Some(Unauthenticated)
    _ => None
  }
}

///|
/// Returns the canonical lowercase snake_case string code (e.g. `"not_found"`).
pub fn RpcErrorCode::to_string(self : RpcErrorCode) -> String {
  match self {
    Cancelled => "cancelled"
    Unknown => "unknown"
    InvalidArgument => "invalid_argument"
    DeadlineExceeded => "deadline_exceeded"
    NotFound => "not_found"
    AlreadyExists => "already_exists"
    PermissionDenied => "permission_denied"
    ResourceExhausted => "resource_exhausted"
    FailedPrecondition => "failed_precondition"
    Aborted => "aborted"
    OutOfRange => "out_of_range"
    Unimplemented => "unimplemented"
    Internal => "internal"
    Unavailable => "unavailable"
    DataLoss => "data_loss"
    Unauthenticated => "unauthenticated"
  }
}

///|
/// Parses a canonical string code (e.g. `"not_found"`, case-insensitive).
pub fn RpcErrorCode::from_string(code : String) -> RpcErrorCode? {
  match code.to_lower() {
    "cancelled" | "canceled" => Some(Cancelled)
    "unknown" => Some(Unknown)
    "invalid_argument" => Some(InvalidArgument)
    "deadline_exceeded" => Some(DeadlineExceeded)
    "not_found" => Some(NotFound)
    "already_exists" => Some(AlreadyExists)
    "permission_denied" => Some(PermissionDenied)
    "resource_exhausted" => Some(ResourceExhausted)
    "failed_precondition" => Some(FailedPrecondition)
    "aborted" => Some(Aborted)
    "out_of_range" => Some(OutOfRange)
    "unimplemented" => Some(Unimplemented)
    "internal" => Some(Internal)
    "unavailable" => Some(Unavailable)
    "data_loss" => Some(DataLoss)
    "unauthenticated" => Some(Unauthenticated)
    _ => None
  }
}

///|
/// Maps this `RpcErrorCode` to its canonical HTTP status code.
pub fn RpcErrorCode::to_http_status(self : RpcErrorCode) -> Int32 {
  match self {
    Cancelled => 499
    Unknown => 500
    InvalidArgument => 400
    DeadlineExceeded => 504
    NotFound => 404
    AlreadyExists => 409
    PermissionDenied => 403
    ResourceExhausted => 429
    FailedPrecondition => 400
    Aborted => 409
    OutOfRange => 400
    Unimplemented => 501
    Internal => 500
    Unavailable => 503
    DataLoss => 500
    Unauthenticated => 401
  }
}

///|
/// Maps an HTTP status code to the corresponding `RpcErrorCode`.
pub fn RpcErrorCode::from_http_status(status : Int32) -> RpcErrorCode {
  match status {
    400 | 422 => InvalidArgument
    401 => Unauthenticated
    403 => PermissionDenied
    404 => NotFound
    408 | 504 => DeadlineExceeded
    409 => AlreadyExists
    412 => FailedPrecondition
    416 => OutOfRange
    429 => ResourceExhausted
    499 => Cancelled
    500 => Internal
    501 => Unimplemented
    502 | 503 => Unavailable
    _ =>
      if status >= 400 && status < 500 {
        FailedPrecondition
      } else if status >= 500 && status < 600 {
        Internal
      } else {
        Unknown
      }
  }
}

///|
pub impl Show for RpcErrorCode with fn output(self, logger) {
  logger.write_string(self.to_string())
}

///|
/// Structured SkirRPC error carrying a canonical `RpcErrorCode`, human-readable
/// message, optional plain UTF-8 string `detail`, and optional trailing
/// `Headers`.
///
/// Can be raised directly from RPC handlers and interceptors, or returned as a
/// value.
pub suberror RpcError {
  RpcError(
    code~ : RpcErrorCode,
    message~ : String,
    detail~ : String,
    headers~ : Headers,
  )
}

///|
/// Constructs a new `RpcError` with the given `code` and `message`.
pub fn RpcError::new(
  code : RpcErrorCode,
  message : String,
  detail~ : String = "",
  headers~ : Headers = Headers::empty(),
) -> RpcError {
  RpcError(code~, message~, detail~, headers~)
}

///|
/// Returns the canonical `RpcErrorCode` of this error.
pub fn RpcError::code(self : RpcError) -> RpcErrorCode {
  match self {
    RpcError(code~, ..) => code
  }
}

///|
/// Returns the human-readable error message.
pub fn RpcError::message(self : RpcError) -> String {
  match self {
    RpcError(message~, ..) => message
  }
}

///|
/// Returns the optional plain UTF-8 string error detail.
pub fn RpcError::detail(self : RpcError) -> String {
  match self {
    RpcError(detail~, ..) => detail
  }
}

///|
/// Returns the response/trailing `Headers` attached to this error.
pub fn RpcError::headers(self : RpcError) -> Headers {
  match self {
    RpcError(headers~, ..) => headers
  }
}

///|
/// Attaches a plain UTF-8 string error detail and returns a new `RpcError`.
pub fn RpcError::with_detail(self : RpcError, detail : String) -> RpcError {
  match self {
    RpcError(code~, message~, headers~, ..) =>
      RpcError(code~, message~, detail~, headers~)
  }
}

///|
pub impl Show for RpcError with fn output(self, logger) {
  match self {
    RpcError(code~, message~, ..) => {
      logger.write_string("RpcError(")
      logger.write_string(code.to_string())
      if message != "" {
        logger.write_string(": ")
        logger.write_string(message)
      }
      logger.write_string(")")
    }
  }
}

///|
fn hex_upper_nibble(n : Int32) -> Char {
  match n & 0x0F {
    0 => '0'
    1 => '1'
    2 => '2'
    3 => '3'
    4 => '4'
    5 => '5'
    6 => '6'
    7 => '7'
    8 => '8'
    9 => '9'
    10 => 'A'
    11 => 'B'
    12 => 'C'
    13 => 'D'
    14 => 'E'
    _ => 'F'
  }
}

///|
fn hex_nibble_value(b : Byte) -> Int32? {
  if b >= b'0' && b <= b'9' {
    Some((b - b'0').to_int())
  } else if b >= b'a' && b <= b'f' {
    Some(10 + (b - b'a').to_int())
  } else if b >= b'A' && b <= b'F' {
    Some(10 + (b - b'A').to_int())
  } else {
    None
  }
}

///|
/// Percent-encodes non-ASCII, `%`, and control characters for HTTP/2
/// `skir-message` and `skir-detail` header safety.
pub fn percent_encode_rpc_message(message : String) -> String {
  let bytes = @utf8.encode(message)
  let sb = StringBuilder()
  for i in 0..<bytes.length() {
    let b = bytes[i].to_int()
    if b >= 0x20 && b <= 0x7E && b != 0x25 {
      sb.write_char(Int32::unsafe_to_char(b))
    } else {
      sb.write_char('%')
      sb.write_char(hex_upper_nibble(b >> 4))
      sb.write_char(hex_upper_nibble(b))
    }
  }
  sb.to_string()
}

///|
/// Decodes a percent-encoded `skir-message` or `skir-detail` header back into a UTF-8 `String`.
pub fn percent_decode_rpc_message(encoded : String) -> String {
  let bytes = @utf8.encode(encoded)
  let out : Array[Byte] = []
  let mut i = 0
  while i < bytes.length() {
    let c = bytes[i]
    if c == b'%' && i + 2 < bytes.length() {
      match (hex_nibble_value(bytes[i + 1]), hex_nibble_value(bytes[i + 2])) {
        (Some(hi), Some(lo)) => {
          out.push(((hi << 4) | lo).to_byte())
          i = i + 3
        }
        _ => {
          out.push(c)
          i = i + 1
        }
      }
    } else {
      out.push(c)
      i = i + 1
    }
  }
  @utf8.decode(Bytes::from_array(out)[:]) catch {
    _ => encoded
  }
}
