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
/// Raw wire representation of a typed Skir error detail attached to an `RpcError`.
#derive(Eq, Debug)
pub(all) struct RawErrorDetail {
  /// Deterministic cross-language type identifier (e.g. `"record:errors.skir:QuotaFailure"`).
  type_id : String
  /// Serialized Skir payload bytes (UTF-8 dense JSON or Skir binary).
  payload : Bytes
}

///|
/// Structured SkirRPC error carrying a canonical `RpcErrorCode`, human-readable
/// message, optional trailing `Headers`, and zero or more typed Skir detail
/// payloads.
///
/// Can be raised directly from RPC handlers and interceptors, or returned as a
/// value.
pub suberror RpcError {
  RpcError(
    code~ : RpcErrorCode,
    message~ : String,
    headers~ : Headers,
    details~ : Array[RawErrorDetail],
  )
}

///|
/// Constructs a new `RpcError` with the given `code` and `message`.
pub fn RpcError::new(
  code : RpcErrorCode,
  message : String,
  headers~ : Headers = Headers::empty(),
  details~ : Array[RawErrorDetail] = [],
) -> RpcError {
  RpcError(code~, message~, headers~, details~)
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
/// Returns the response/trailing `Headers` attached to this error.
pub fn RpcError::headers(self : RpcError) -> Headers {
  match self {
    RpcError(headers~, ..) => headers
  }
}

///|
/// Returns the raw detail entries attached to this error.
pub fn RpcError::raw_details(self : RpcError) -> Array[RawErrorDetail] {
  match self {
    RpcError(details~, ..) => details.copy()
  }
}

///|
/// Attaches a typed Skir error detail payload and returns a new `RpcError`
/// with the detail appended.
pub fn[T] RpcError::with_detail(
  self : RpcError,
  serializer : Serializer[T],
  detail : T,
) -> RpcError {
  match self {
    RpcError(code~, message~, headers~, details~) => {
      let next_details = details.copy()
      let type_id = serializer_type_id(serializer)
      let payload = @utf8.encode(serializer.to_dense_json_code(detail))
      next_details.push({ type_id, payload, })
      RpcError(code~, message~, headers~, details=next_details)
    }
  }
}

///|
/// Returns the first typed error detail matching `serializer`, or `None` if no
/// matching detail is attached or decoding fails.
pub fn[T] RpcError::get_detail(
  self : RpcError,
  serializer : Serializer[T],
) -> T? {
  let target_id = serializer_type_id(serializer)
  match self {
    RpcError(details~, ..) => {
      for d in details {
        if d.type_id == target_id {
          match
            serializer.from_bytes(
              d.payload,
              unrecognized_values=UnrecognizedValues::Keep,
            ) {
            Ok(v) => return Some(v)
            Err(_) => ()
          }
        }
      }
      None
    }
  }
}

///|
/// Returns all typed error details matching `serializer`.
pub fn[T] RpcError::get_details(
  self : RpcError,
  serializer : Serializer[T],
) -> Array[T] {
  let target_id = serializer_type_id(serializer)
  let out : Array[T] = []
  match self {
    RpcError(details~, ..) =>
      for d in details {
        if d.type_id == target_id {
          match
            serializer.from_bytes(
              d.payload,
              unrecognized_values=UnrecognizedValues::Keep,
            ) {
            Ok(v) => out.push(v)
            Err(_) => ()
          }
        }
      }
  }
  out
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
/// Computes the deterministic cross-language `type_id` for a `Serializer[T]`.
///
/// Matches the SkirRPC specification: inspects `typeDescriptor.asJson()["type"]`
/// (`{"kind": k, "value": v}`):
/// - If `v` is a JSON string, returns `"{k}:{v}"` (e.g. `"record:errors.skir:QuotaFailure"`,
///   `"primitive:string"`).
/// - Otherwise returns `"{k}:{compactJson(v)}"`.
pub fn[T] serializer_type_id(serializer : Serializer[T]) -> String {
  let td = serializer.type_descriptor()
  type_signature_to_type_id(td.root_type)
}

///|
fn type_signature_to_type_id(sig : TypeSignature) -> String {
  match sig {
    TypeSignature::Primitive(p) => "primitive:" + primitive_type_to_string(p)
    TypeSignature::Record(record_id) => "record:" + record_id
    TypeSignature::Optional(inner) =>
      "optional:" + compact_type_signature_json(inner)
    TypeSignature::Array(arr) => "array:" + compact_array_value_json(arr)
  }
}

///|
fn compact_type_signature_json(sig : TypeSignature) -> String {
  match sig {
    TypeSignature::Primitive(p) =>
      "{\"kind\":\"primitive\",\"value\":" +
      json_quoted_string(primitive_type_to_string(p)) +
      "}"
    TypeSignature::Record(record_id) =>
      "{\"kind\":\"record\",\"value\":" + json_quoted_string(record_id) + "}"
    TypeSignature::Optional(inner) =>
      "{\"kind\":\"optional\",\"value\":" +
      compact_type_signature_json(inner) +
      "}"
    TypeSignature::Array(arr) =>
      "{\"kind\":\"array\",\"value\":" + compact_array_value_json(arr) + "}"
  }
}

///|
fn compact_array_value_json(arr : ArraySignature) -> String {
  if arr.key_extractor != "" {
    "{\"item\":" +
    compact_type_signature_json(arr.item_type) +
    ",\"key_extractor\":" +
    json_quoted_string(arr.key_extractor) +
    "}"
  } else {
    "{\"item\":" + compact_type_signature_json(arr.item_type) + "}"
  }
}

///|
/// Encodes a list of `RawErrorDetail` entries into the canonical SkirRPC
/// binary wire format:
/// `[count: u16 BE]` followed by `count` entries of
/// `[typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload]`.
pub fn encode_error_details_bin(details : Array[RawErrorDetail]) -> Bytes {
  let out : Array[Byte] = []
  let count = details.length()
  out.push(((count >> 8) & 0xFF).to_byte())
  out.push((count & 0xFF).to_byte())
  for d in details {
    let id_bytes = @utf8.encode(d.type_id)
    let id_len = id_bytes.length()
    out.push(((id_len >> 8) & 0xFF).to_byte())
    out.push((id_len & 0xFF).to_byte())
    for i in 0..<id_len {
      out.push(id_bytes[i])
    }
    let payload_len = d.payload.length()
    out.push(((payload_len >> 24) & 0xFF).to_byte())
    out.push(((payload_len >> 16) & 0xFF).to_byte())
    out.push(((payload_len >> 8) & 0xFF).to_byte())
    out.push((payload_len & 0xFF).to_byte())
    for i in 0..<payload_len {
      out.push(d.payload[i])
    }
  }
  Bytes::from_array(out)
}

///|
/// Decodes a binary error-details blob produced by `encode_error_details_bin`.
///
/// Returns an empty array if `data` is malformed or truncated.
pub fn decode_error_details_bin(data : Bytes) -> Array[RawErrorDetail] {
  if data.length() < 2 {
    return []
  }
  let count = (data[0].to_int() << 8) | data[1].to_int()
  let mut offset = 2
  let out : Array[RawErrorDetail] = []
  for _ in 0..<count {
    if offset + 2 > data.length() {
      return out
    }
    let id_len = (data[offset].to_int() << 8) | data[offset + 1].to_int()
    offset = offset + 2
    if offset + id_len > data.length() {
      return out
    }
    let type_id = @utf8.decode(data[offset:offset + id_len]) catch {
      _ => return out
    }
    offset = offset + id_len
    if offset + 4 > data.length() {
      return out
    }
    let payload_len = (data[offset].to_int() << 24) |
      (data[offset + 1].to_int() << 16) |
      (data[offset + 2].to_int() << 8) |
      data[offset + 3].to_int()
    offset = offset + 4
    if payload_len < 0 || offset + payload_len > data.length() {
      return out
    }
    let payload_arr : Array[Byte] = []
    for i in 0..<payload_len {
      payload_arr.push(data[offset + i])
    }
    offset = offset + payload_len
    out.push({ type_id, payload: Bytes::from_array(payload_arr), })
  }
  out
}

///|
/// Encodes `details` to Base64 for the `0x02` End-Of-Stream JSON envelope
/// `"details"` field and `skir-error-details-bin` header.
pub fn encode_error_details_base64(details : Array[RawErrorDetail]) -> String {
  if details.is_empty() {
    return ""
  }
  @base64.encode(encode_error_details_bin(details)[:])
}

///|
/// Decodes a Base64-encoded error details string into `Array[RawErrorDetail]`.
pub fn decode_error_details_base64(encoded : String) -> Array[RawErrorDetail] {
  if encoded == "" {
    return []
  }
  let bytes = @base64.decode(encoded[:]) catch { _ => return [] }
  decode_error_details_bin(bytes)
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
/// `skir-message` header safety.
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
/// Decodes a percent-encoded `skir-message` header back into a UTF-8 `String`.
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
