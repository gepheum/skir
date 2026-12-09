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

/// A raw serialized error detail attached to an [RpcError].
final class RpcErrorDetail {
  /// The deterministic cross-language Skir type identifier (e.g.
  /// `'record:errors.skir:QuotaFailure'` or `'primitive:string'`).
  final String typeId;

  /// The serialized payload bytes (UTF-8 dense JSON or Skir binary).
  final Uint8List payload;

  const RpcErrorDetail(this.typeId, this.payload);
}

/// An RPC error thrown by SkirRPC handlers, interceptors, or clients.
///
/// Carries a canonical [RpcErrorCode], a human-readable [message], optional
/// trailing [headers], and zero or more typed Skir detail payloads attached
/// via [withDetail] and extracted via [getDetail] / [getDetails].
class RpcError implements Exception {
  /// The canonical SkirRPC error code.
  final RpcErrorCode code;

  /// A human-readable description of the error.
  final String message;

  /// Optional headers or trailers associated with the error.
  final Headers headers;

  /// Optional underlying cause of this error.
  final Object? cause;

  final List<RpcErrorDetail> _details;

  /// Creates an [RpcError] with the given [code] and [message].
  RpcError(
    this.code,
    this.message, {
    Headers? headers,
    this.cause,
    Iterable<RpcErrorDetail>? details,
  })  : headers = headers ?? Headers.empty,
        _details = details != null
            ? List<RpcErrorDetail>.of(details)
            : <RpcErrorDetail>[];

  /// The HTTP status code corresponding to [code].
  int get httpStatus => code.httpStatus;

  /// An unmodifiable view of the raw serialized details attached to this error.
  List<RpcErrorDetail> get rawDetails =>
      List<RpcErrorDetail>.unmodifiable(_details);

  /// Attaches a typed Skir detail payload to this error and returns `this`
  /// for fluent chaining.
  RpcError withDetail<T>(Serializer<T> serializer, T value) {
    final typeId = getSerializerTypeId(serializer);
    final payload =
        Uint8List.fromList(utf8.encode(serializer.toJsonCode(value)));
    _details.add(RpcErrorDetail(typeId, payload));
    return this;
  }

  /// Extracts the first detail matching [serializer]'s type, or returns `null`
  /// if no matching detail is attached.
  T? getDetail<T>(Serializer<T> serializer) {
    final expectedTypeId = getSerializerTypeId(serializer);
    for (final detail in _details) {
      if (detail.typeId == expectedTypeId) {
        return serializer.fromBytes(
          detail.payload,
          keepUnrecognizedValues: true,
        );
      }
    }
    return null;
  }

  /// Extracts all details matching [serializer]'s type.
  List<T> getDetails<T>(Serializer<T> serializer) {
    final expectedTypeId = getSerializerTypeId(serializer);
    final results = <T>[];
    for (final detail in _details) {
      if (detail.typeId == expectedTypeId) {
        results.add(
          serializer.fromBytes(
            detail.payload,
            keepUnrecognizedValues: true,
          ),
        );
      }
    }
    return results;
  }

  @override
  String toString() => 'RpcError(${code.code}): $message';
}

/// Computes the deterministic cross-language type identifier for [serializer].
///
/// Examples:
/// - `'record:errors.skir:QuotaFailure'`
/// - `'primitive:string'`
String getSerializerTypeId(Serializer<dynamic> serializer) {
  final typeJson =
      serializer.typeDescriptor.asJson['type'] as Map<String, dynamic>;
  final kind = typeJson['kind'] as String;
  final value = typeJson['value'];
  if (value is String) {
    return '$kind:$value';
  }
  return '$kind:${jsonEncode(value)}';
}

/// Packs a list of [RpcErrorDetail] entries into the canonical SkirRPC binary
/// format: `[count: u16 BE]` followed by `count` entries of
/// `[typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload bytes]`.
Uint8List encodeErrorDetails(List<RpcErrorDetail> details) {
  if (details.length > 0xFFFF) {
    throw ArgumentError('Too many error details: ${details.length}');
  }
  final encodedTypeIds = <List<int>>[];
  var totalLength = 2;
  for (final detail in details) {
    final typeIdBytes = utf8.encode(detail.typeId);
    if (typeIdBytes.length > 0xFFFF) {
      throw ArgumentError('Error detail typeId too long: ${detail.typeId}');
    }
    encodedTypeIds.add(typeIdBytes);
    totalLength += 2 + typeIdBytes.length + 4 + detail.payload.length;
  }

  final out = Uint8List(totalLength);
  final view = ByteData.sublistView(out);
  var offset = 0;
  view.setUint16(offset, details.length, Endian.big);
  offset += 2;
  for (var i = 0; i < details.length; i++) {
    final typeIdBytes = encodedTypeIds[i];
    final payload = details[i].payload;
    view.setUint16(offset, typeIdBytes.length, Endian.big);
    offset += 2;
    out.setRange(offset, offset + typeIdBytes.length, typeIdBytes);
    offset += typeIdBytes.length;
    view.setUint32(offset, payload.length, Endian.big);
    offset += 4;
    out.setRange(offset, offset + payload.length, payload);
    offset += payload.length;
  }
  return out;
}

/// Decodes [RpcErrorDetail] entries from the canonical SkirRPC binary packing.
List<RpcErrorDetail> decodeErrorDetails(Uint8List bytes) {
  if (bytes.length < 2) {
    throw const FormatException('Truncated error details payload');
  }
  final view = ByteData.sublistView(bytes);
  var offset = 0;
  final count = view.getUint16(offset, Endian.big);
  offset += 2;
  final result = <RpcErrorDetail>[];
  for (var i = 0; i < count; i++) {
    if (offset + 2 > bytes.length) {
      throw const FormatException('Truncated error detail typeId length');
    }
    final typeIdLen = view.getUint16(offset, Endian.big);
    offset += 2;
    if (offset + typeIdLen + 4 > bytes.length) {
      throw const FormatException('Truncated error detail header');
    }
    final typeId = utf8.decode(bytes.sublist(offset, offset + typeIdLen));
    offset += typeIdLen;
    final payloadLen = view.getUint32(offset, Endian.big);
    offset += 4;
    if (offset + payloadLen > bytes.length) {
      throw const FormatException('Truncated error detail payload');
    }
    final payload = Uint8List.fromList(
      bytes.sublist(offset, offset + payloadLen),
    );
    offset += payloadLen;
    result.add(RpcErrorDetail(typeId, payload));
  }
  return result;
}

/// Encodes [details] as Base64 of [encodeErrorDetails].
String encodeErrorDetailsBase64(List<RpcErrorDetail> details) {
  return base64Encode(encodeErrorDetails(details));
}

/// Decodes [RpcErrorDetail] entries from a Base64-encoded string (tolerating
/// missing `=` padding).
List<RpcErrorDetail> decodeErrorDetailsBase64(String encoded) {
  final normalized = base64.normalize(encoded.trim());
  return decodeErrorDetails(Uint8List.fromList(base64Decode(normalized)));
}
