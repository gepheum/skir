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

/// Percent-encodes non-ASCII / control / `%` characters for safe HTTP header transport
/// (`skir-message` and `skir-detail`).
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

/// Decodes a percent-encoded `skir-message` or `skir-detail` header back into UTF-8.
public func decodeSkirStatusMessage(_ encoded: String) -> String {
  encoded.removingPercentEncoding ?? encoded
}

// =============================================================================
// RpcError
// =============================================================================

/// Canonical error thrown by SkirRPC server handlers, interceptors, and clients.
///
/// Carries one of the 16 canonical ``RpcErrorCode`` values, a human-readable message,
/// optional trailing ``Headers``, and an optional UTF-8 `detail` string (e.g. a
/// JSON-serialized Skir struct) attached via `init(..., detail:)` or ``withDetail(_:)``.
public struct RpcError: Error, Sendable, CustomStringConvertible {
  /// The canonical SkirRPC error code.
  public let code: RpcErrorCode
  /// A human-readable description of the error.
  public let message: String
  /// Optional response/trailing headers attached to the error.
  public let headers: Headers
  /// Optional UTF-8 error detail string (e.g. JSON-serialized Skir payload). Defaults to `""`.
  public let detail: String
  /// Optional explicit HTTP status code override (used only for legacy `init(statusCode:message:)`).
  private let legacyStatusCode: Int?

  /// The HTTP status code corresponding to this error.
  public var statusCode: Int {
    legacyStatusCode ?? code.httpStatus
  }

  /// Creates an `RpcError` with the given canonical error code and optional message,
  /// headers, and detail string.
  public init(
    _ code: RpcErrorCode,
    _ message: String = "",
    headers: Headers = .empty,
    detail: String = ""
  ) {
    self.code = code
    self.message = message
    self.headers = headers
    self.detail = detail
    self.legacyStatusCode = nil
  }

  /// Creates an `RpcError` with labeled `code:` and `message:` parameters.
  public init(
    code: RpcErrorCode,
    message: String = "",
    headers: Headers = .empty,
    detail: String = ""
  ) {
    self.init(code, message, headers: headers, detail: detail)
  }

  /// Legacy initializer preserved for backward compatibility with `ServiceClient`.
  @available(*, deprecated, message: "Use init(_:_:headers:) with RpcErrorCode instead.")
  public init(statusCode: Int, message: String) {
    self.code = statusCode == 0 ? .unavailable : RpcErrorCode.fromHttpStatus(statusCode)
    self.message = message
    self.headers = .empty
    self.detail = ""
    self.legacyStatusCode = statusCode
  }

  /// Returns a new `RpcError` with the given UTF-8 `detail` string attached.
  public func withDetail(_ detail: String) -> RpcError {
    RpcError(code, message, headers: headers, detail: detail)
  }

  public var description: String {
    if message.isEmpty {
      return "RpcError(\(code.rawValue))"
    }
    return "RpcError(\(code.rawValue)): \(message)"
  }
}
