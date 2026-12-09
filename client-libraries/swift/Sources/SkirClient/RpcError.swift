import Foundation

// =============================================================================
// RpcErrorCode
// =============================================================================

/// Canonical SkirRPC error codes, aligned 1:1 with gRPC status codes `1..16`.
///
/// Wire number `0` represents `"ok"` internally and is never an `RpcErrorCode`.
public enum RpcErrorCode: String, Sendable, CaseIterable, Hashable, CustomStringConvertible {
  /// The operation was cancelled, typically by the caller.
  case cancelled = "cancelled"
  /// Unknown error.
  case unknown = "unknown"
  /// The client specified an invalid argument.
  case invalidArgument = "invalid_argument"
  /// The deadline expired before the operation could complete.
  case deadlineExceeded = "deadline_exceeded"
  /// Some requested entity was not found.
  case notFound = "not_found"
  /// The entity that a client attempted to create already exists.
  case alreadyExists = "already_exists"
  /// The caller does not have permission to execute the specified operation.
  case permissionDenied = "permission_denied"
  /// Some resource has been exhausted (e.g. per-user quota or message size limit).
  case resourceExhausted = "resource_exhausted"
  /// The system is not in a state required for the operation's execution.
  case failedPrecondition = "failed_precondition"
  /// The operation was aborted (e.g. concurrency conflict or transaction abort).
  case aborted = "aborted"
  /// The operation was attempted past the valid range.
  case outOfRange = "out_of_range"
  /// The operation is not implemented or not supported/enabled in this service.
  case unimplemented = "unimplemented"
  /// Internal error.
  case `internal` = "internal"
  /// The service is currently unavailable (transient failure; safe to retry).
  case unavailable = "unavailable"
  /// Unrecoverable data loss or corruption.
  case dataLoss = "data_loss"
  /// The request does not have valid authentication credentials.
  case unauthenticated = "unauthenticated"

  /// Canonical lowercase snake_case string code (e.g. `"not_found"`).
  public var code: String { rawValue }

  /// Canonical wire integer (`1..16`).
  public var wireNumber: Int {
    switch self {
    case .cancelled: return 1
    case .unknown: return 2
    case .invalidArgument: return 3
    case .deadlineExceeded: return 4
    case .notFound: return 5
    case .alreadyExists: return 6
    case .permissionDenied: return 7
    case .resourceExhausted: return 8
    case .failedPrecondition: return 9
    case .aborted: return 10
    case .outOfRange: return 11
    case .unimplemented: return 12
    case .internal: return 13
    case .unavailable: return 14
    case .dataLoss: return 15
    case .unauthenticated: return 16
    }
  }

  /// Closest HTTP status code for HTTP/1.1 responses.
  public var httpStatus: Int {
    switch self {
    case .cancelled: return 499
    case .unknown: return 500
    case .invalidArgument: return 400
    case .deadlineExceeded: return 504
    case .notFound: return 404
    case .alreadyExists: return 409
    case .permissionDenied: return 403
    case .resourceExhausted: return 429
    case .failedPrecondition: return 400
    case .aborted: return 409
    case .outOfRange: return 400
    case .unimplemented: return 501
    case .internal: return 500
    case .unavailable: return 503
    case .dataLoss: return 500
    case .unauthenticated: return 401
    }
  }

  /// Parses a canonical wire number (`1..16`) into an `RpcErrorCode`, or `nil` if out of range.
  public static func fromWireNumber(_ number: Int) -> RpcErrorCode? {
    switch number {
    case 1: return .cancelled
    case 2: return .unknown
    case 3: return .invalidArgument
    case 4: return .deadlineExceeded
    case 5: return .notFound
    case 6: return .alreadyExists
    case 7: return .permissionDenied
    case 8: return .resourceExhausted
    case 9: return .failedPrecondition
    case 10: return .aborted
    case 11: return .outOfRange
    case 12: return .unimplemented
    case 13: return .internal
    case 14: return .unavailable
    case 15: return .dataLoss
    case 16: return .unauthenticated
    default: return nil
    }
  }

  /// Parses a canonical string code (or numeric string `"1".."16"`) into an `RpcErrorCode`.
  public static func fromCode(_ code: String) -> RpcErrorCode? {
    let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let parsed = Int(trimmed) {
      return fromWireNumber(parsed)
    }
    return RpcErrorCode(rawValue: trimmed)
  }

  /// Maps a non-200 HTTP status code to the corresponding canonical `RpcErrorCode`.
  public static func fromHttpStatus(_ status: Int) -> RpcErrorCode {
    switch status {
    case 400, 422: return .invalidArgument
    case 401: return .unauthenticated
    case 403: return .permissionDenied
    case 404: return .notFound
    case 409: return .alreadyExists
    case 412: return .failedPrecondition
    case 416: return .outOfRange
    case 429: return .resourceExhausted
    case 499: return .cancelled
    case 501: return .unimplemented
    case 502, 503: return .unavailable
    case 408, 504: return .deadlineExceeded
    default:
      if (400..<500).contains(status) {
        return .failedPrecondition
      }
      return .internal
    }
  }

  public var description: String { rawValue }
}

// =============================================================================
// Typed Error Details (Wire Packing & Deterministic Type ID)
// =============================================================================

/// A serialized typed Skir error detail attached to an ``RpcError``.
public struct RpcErrorDetail: Sendable, Hashable {
  /// Deterministic cross-language Skir type identifier (e.g. `"record:errors.skir:QuotaFailure"`
  /// or `"primitive:string"`).
  public let typeId: String
  /// Serialized Skir payload bytes (UTF-8 dense JSON or Skir binary).
  public let payload: [UInt8]

  public init(typeId: String, payload: [UInt8]) {
    self.typeId = typeId
    self.payload = payload
  }
}

/// Computes the deterministic cross-language Skir type identifier for `serializer`.
///
/// Inspects `serializer.typeDescriptor.asJson()["type"]` (`{ "kind": k, "value": v }`).
/// If `v` is a string, returns `"\(k):\(v)"`; otherwise returns `"\(k):\(compactJson(v))"`.
public func skirErrorDetailTypeId<T>(for serializer: Serializer<T>) -> String {
  skirTypeId(from: serializer.typeDescriptor)
}

func skirTypeId(from td: Reflection.TypeDescriptor) -> String {
  switch td {
  case .primitive(let p):
    return "primitive:\(p.rawValue)"
  case .structRecord(let s):
    return "record:\(s.modulePath):\(s.qualifiedName)"
  case .enumRecord(let e):
    return "record:\(e.modulePath):\(e.qualifiedName)"
  case .optional(let inner):
    return "optional:\(compactTypeSignatureJson(inner))"
  case .array(let arr):
    var inner = "{\"item\":\(compactTypeSignatureJson(arr.itemType))"
    if !arr.keyExtractor.isEmpty {
      inner += ",\"key_extractor\":\(compactJsonString(arr.keyExtractor))"
    }
    inner += "}"
    return "array:\(inner)"
  }
}

private func compactTypeSignatureJson(_ td: Reflection.TypeDescriptor) -> String {
  switch td {
  case .primitive(let p):
    return "{\"kind\":\"primitive\",\"value\":\(compactJsonString(p.rawValue))}"
  case .optional(let inner):
    return "{\"kind\":\"optional\",\"value\":\(compactTypeSignatureJson(inner))}"
  case .array(let arr):
    var val = "{\"item\":\(compactTypeSignatureJson(arr.itemType))"
    if !arr.keyExtractor.isEmpty {
      val += ",\"key_extractor\":\(compactJsonString(arr.keyExtractor))"
    }
    val += "}"
    return "{\"kind\":\"array\",\"value\":\(val)}"
  case .structRecord(let s):
    return
      "{\"kind\":\"record\",\"value\":\(compactJsonString("\(s.modulePath):\(s.qualifiedName)"))}"
  case .enumRecord(let e):
    return
      "{\"kind\":\"record\",\"value\":\(compactJsonString("\(e.modulePath):\(e.qualifiedName)"))}"
  }
}

private func compactJsonString(_ s: String) -> String {
  var out = "\""
  for scalar in s.unicodeScalars {
    switch scalar.value {
    case 0x22: out += "\\\""
    case 0x5C: out += "\\\\"
    case 0x08: out += "\\b"
    case 0x0C: out += "\\f"
    case 0x0A: out += "\\n"
    case 0x0D: out += "\\r"
    case 0x09: out += "\\t"
    case 0x00...0x1F:
      let hex = String(scalar.value, radix: 16, uppercase: false)
      out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
    default:
      out.unicodeScalars.append(scalar)
    }
  }
  out += "\""
  return out
}

/// Encodes a list of ``RpcErrorDetail`` entries into the canonical binary wire format:
/// `[count: u16 BE]` followed by `count` entries of
/// `[typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload bytes]`.
public func encodeRpcErrorDetails(_ details: [RpcErrorDetail]) -> [UInt8] {
  var out: [UInt8] = []
  let count = UInt16(min(details.count, Int(UInt16.max)))
  out.append(UInt8((count >> 8) & 0xFF))
  out.append(UInt8(count & 0xFF))
  for i in 0..<Int(count) {
    let d = details[i]
    let idBytes = Array(d.typeId.utf8)
    let idLen = UInt16(min(idBytes.count, Int(UInt16.max)))
    out.append(UInt8((idLen >> 8) & 0xFF))
    out.append(UInt8(idLen & 0xFF))
    out.append(contentsOf: idBytes.prefix(Int(idLen)))
    let payloadLen = UInt32(d.payload.count)
    out.append(UInt8((payloadLen >> 24) & 0xFF))
    out.append(UInt8((payloadLen >> 16) & 0xFF))
    out.append(UInt8((payloadLen >> 8) & 0xFF))
    out.append(UInt8(payloadLen & 0xFF))
    out.append(contentsOf: d.payload)
  }
  return out
}

/// Decodes a canonical binary error-details buffer into `[RpcErrorDetail]`.
public func decodeRpcErrorDetails(_ bytes: [UInt8]) -> [RpcErrorDetail] {
  guard bytes.count >= 2 else { return [] }
  let count = Int((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
  var offset = 2
  var result: [RpcErrorDetail] = []
  result.reserveCapacity(min(count, 64))
  for _ in 0..<count {
    guard offset + 2 <= bytes.count else { break }
    let idLen = Int((UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1]))
    offset += 2
    guard offset + idLen + 4 <= bytes.count else { break }
    let typeId = String(decoding: bytes[offset..<(offset + idLen)], as: UTF8.self)
    offset += idLen
    let payloadLen =
      Int(
        (UInt32(bytes[offset]) << 24)
          | (UInt32(bytes[offset + 1]) << 16)
          | (UInt32(bytes[offset + 2]) << 8)
          | UInt32(bytes[offset + 3])
      )
    offset += 4
    guard offset + payloadLen <= bytes.count else { break }
    let payload = Array(bytes[offset..<(offset + payloadLen)])
    offset += payloadLen
    result.append(RpcErrorDetail(typeId: typeId, payload: payload))
  }
  return result
}

/// Encodes error details into a Base64 string for wire headers and `0x02` End-Of-Stream frames.
public func encodeRpcErrorDetailsBase64(_ details: [RpcErrorDetail]) -> String {
  Data(encodeRpcErrorDetails(details)).base64EncodedString()
}

/// Decodes a Base64-encoded error-details string into `[RpcErrorDetail]`.
public func decodeRpcErrorDetailsBase64(_ base64: String) -> [RpcErrorDetail] {
  guard let data = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines))
  else {
    return []
  }
  return decodeRpcErrorDetails(Array(data))
}

/// Percent-encodes non-ASCII / control / `%` characters for safe HTTP header transport
/// (`skir-message`).
public func encodeSkirStatusMessage(_ message: String) -> String {
  var out = ""
  for byte in message.utf8 {
    if byte >= 0x20 && byte <= 0x7E && byte != 0x25 {
      out.append(Character(UnicodeScalar(byte)))
    } else {
      let hex = String(byte, radix: 16, uppercase: true)
      out += "%" + (hex.count == 1 ? "0" + hex : hex)
    }
  }
  return out
}

/// Decodes a percent-encoded `skir-message` header back into UTF-8.
public func decodeSkirStatusMessage(_ encoded: String) -> String {
  encoded.removingPercentEncoding ?? encoded
}

// =============================================================================
// RpcError
// =============================================================================

/// Canonical error thrown by SkirRPC server handlers, interceptors, and clients.
///
/// Carries one of the 16 canonical ``RpcErrorCode`` values, a human-readable message,
/// optional trailing ``Headers``, and zero or more typed Skir detail payloads attached
/// via ``withDetail(_:_:)`` and decoded via ``getDetail(_:)`` / ``getDetails(_:)``.
public struct RpcError: Error, Sendable, CustomStringConvertible {
  /// The canonical SkirRPC error code.
  public let code: RpcErrorCode
  /// A human-readable description of the error.
  public let message: String
  /// Optional response/trailing headers attached to the error.
  public let headers: Headers
  /// Raw packed Skir error detail payloads.
  public let rawDetails: [RpcErrorDetail]
  /// Optional explicit HTTP status code override (used only for legacy `init(statusCode:message:)`).
  private let legacyStatusCode: Int?

  /// The HTTP status code corresponding to this error.
  public var statusCode: Int {
    legacyStatusCode ?? code.httpStatus
  }

  /// Creates an `RpcError` with the given canonical error code and optional message,
  /// headers, and packed details.
  public init(
    _ code: RpcErrorCode,
    _ message: String = "",
    headers: Headers = .empty,
    details: [RpcErrorDetail] = []
  ) {
    self.code = code
    self.message = message
    self.headers = headers
    self.rawDetails = details
    self.legacyStatusCode = nil
  }

  /// Creates an `RpcError` with labeled `code:` and `message:` parameters.
  public init(
    code: RpcErrorCode,
    message: String = "",
    headers: Headers = .empty,
    details: [RpcErrorDetail] = []
  ) {
    self.init(code, message, headers: headers, details: details)
  }

  /// Legacy initializer preserved for backward compatibility with `ServiceClient`.
  @available(*, deprecated, message: "Use init(_:_:headers:) with RpcErrorCode instead.")
  public init(statusCode: Int, message: String) {
    self.code = statusCode == 0 ? .unavailable : RpcErrorCode.fromHttpStatus(statusCode)
    self.message = message
    self.headers = .empty
    self.rawDetails = []
    self.legacyStatusCode = statusCode
  }

  /// Returns a new `RpcError` with an additional typed Skir error detail attached.
  ///
  /// The detail is encoded as UTF-8 dense JSON and tagged with the deterministic
  /// cross-language Skir `typeId` for `serializer`.
  public func withDetail<T>(_ serializer: Serializer<T>, _ value: T) -> RpcError {
    let typeId = skirErrorDetailTypeId(for: serializer)
    let payload = Array(serializer.toJson(value, readable: false).utf8)
    var next = rawDetails
    next.append(RpcErrorDetail(typeId: typeId, payload: payload))
    return RpcError(code, message, headers: headers, details: next)
  }

  /// Decodes and returns the first attached error detail matching `serializer`, or `nil`
  /// if no matching detail is present.
  public func getDetail<T>(_ serializer: Serializer<T>) -> T? {
    let expectedTypeId = skirErrorDetailTypeId(for: serializer)
    for detail in rawDetails where detail.typeId == expectedTypeId {
      if let value = try? serializer.fromBytes(detail.payload, keepUnrecognized: true) {
        return value
      }
    }
    return nil
  }

  /// Decodes and returns all attached error details matching `serializer`.
  public func getDetails<T>(_ serializer: Serializer<T>) -> [T] {
    let expectedTypeId = skirErrorDetailTypeId(for: serializer)
    var results: [T] = []
    for detail in rawDetails where detail.typeId == expectedTypeId {
      if let value = try? serializer.fromBytes(detail.payload, keepUnrecognized: true) {
        results.append(value)
      }
    }
    return results
  }

  public var description: String {
    if message.isEmpty {
      return "RpcError(\(code.rawValue))"
    }
    return "RpcError(\(code.rawValue)): \(message)"
  }
}
