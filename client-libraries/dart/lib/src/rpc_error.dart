part of "../skir_client.dart";

/// Canonical SkirRPC error codes, aligned 1:1 with gRPC status codes `1..16`.
enum RpcErrorCode {
  /// The operation was cancelled, typically by the caller.
  cancelled(1, 'cancelled', 499),

  /// Unknown error.
  unknown(2, 'unknown', 500),

  /// The client specified an invalid argument.
  invalidArgument(3, 'invalid_argument', 400),

  /// The deadline expired before the operation could complete.
  deadlineExceeded(4, 'deadline_exceeded', 504),

  /// Some requested entity was not found.
  notFound(5, 'not_found', 404),

  /// The entity that a client attempted to create already exists.
  alreadyExists(6, 'already_exists', 409),

  /// The caller does not have permission to execute the specified operation.
  permissionDenied(7, 'permission_denied', 403),

  /// Some resource has been exhausted (e.g., per-user quota or message size).
  resourceExhausted(8, 'resource_exhausted', 429),

  /// The system is not in a state required for the operation's execution.
  failedPrecondition(9, 'failed_precondition', 400),

  /// The operation was aborted, typically due to a concurrency issue.
  aborted(10, 'aborted', 409),

  /// The operation was attempted past the valid range.
  outOfRange(11, 'out_of_range', 400),

  /// The operation is not implemented or is not supported/enabled.
  unimplemented(12, 'unimplemented', 501),

  /// Internal server error.
  internal(13, 'internal', 500),

  /// The service is currently unavailable.
  unavailable(14, 'unavailable', 503),

  /// Unrecoverable data loss or corruption.
  dataLoss(15, 'data_loss', 500),

  /// The request does not have valid authentication credentials.
  unauthenticated(16, 'unauthenticated', 401);

  /// The numeric SkirRPC/gRPC wire status code (`1..16`).
  final int wireNumber;

  /// The canonical snake_case string code (e.g., `'not_found'`).
  final String code;

  /// The corresponding HTTP status code.
  final int httpStatus;

  const RpcErrorCode(this.wireNumber, this.code, this.httpStatus);

  /// Looks up an [RpcErrorCode] by its numeric [wireNumber] (`1..16`), or
  /// returns `null` if unknown.
  static RpcErrorCode? fromWireNumber(int wireNumber) {
    for (final value in RpcErrorCode.values) {
      if (value.wireNumber == wireNumber) return value;
    }
    return null;
  }

  /// Looks up an [RpcErrorCode] by its canonical string [code]
  /// (e.g., `'not_found'`), or returns `null` if unknown.
  static RpcErrorCode? fromCode(String code) {
    for (final value in RpcErrorCode.values) {
      if (value.code == code) return value;
    }
    return null;
  }

  /// Maps an HTTP status code to the corresponding [RpcErrorCode].
  static RpcErrorCode fromHttpStatus(int statusCode) {
    switch (statusCode) {
      case 400:
      case 422:
        return RpcErrorCode.invalidArgument;
      case 401:
        return RpcErrorCode.unauthenticated;
      case 403:
        return RpcErrorCode.permissionDenied;
      case 404:
        return RpcErrorCode.notFound;
      case 408:
      case 504:
        return RpcErrorCode.deadlineExceeded;
      case 409:
        return RpcErrorCode.alreadyExists;
      case 412:
        return RpcErrorCode.failedPrecondition;
      case 416:
        return RpcErrorCode.outOfRange;
      case 429:
        return RpcErrorCode.resourceExhausted;
      case 499:
        return RpcErrorCode.cancelled;
      case 500:
        return RpcErrorCode.internal;
      case 501:
        return RpcErrorCode.unimplemented;
      case 502:
      case 503:
        return RpcErrorCode.unavailable;
      default:
        if (statusCode >= 400 && statusCode < 500) {
          return RpcErrorCode.failedPrecondition;
        }
        if (statusCode >= 500 && statusCode < 600) {
          return RpcErrorCode.internal;
        }
        return RpcErrorCode.unknown;
    }
  }
}

/// An RPC error thrown by SkirRPC handlers, interceptors, or clients.
///
/// Carries a canonical [RpcErrorCode], a human-readable [message], an optional
/// UTF-8 [detail] string, and optional trailing [headers].
class RpcError implements Exception {
  /// The canonical SkirRPC error code.
  final RpcErrorCode code;

  /// A human-readable description of the error.
  final String message;

  /// Optional UTF-8 error detail string (defaults to `''`).
  final String detail;

  /// Optional headers or trailers associated with the error.
  final Headers headers;

  /// Optional underlying cause of this error.
  final Object? cause;

  /// Creates an [RpcError] with the given [code] and [message].
  RpcError(
    this.code,
    this.message, {
    this.detail = '',
    Headers? headers,
    this.cause,
  }) : headers = headers ?? Headers.empty;

  /// The HTTP status code corresponding to [code].
  int get httpStatus => code.httpStatus;

  @override
  String toString() => 'RpcError(${code.code}): $message';
}
