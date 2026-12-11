import 'dart:convert';
import 'dart:typed_data';

import 'package:skir_client/skir_client.dart';

/// Wire content-type for framed SkirRPC streams.
const String contentTypeSkir = 'application/skir';

/// Frame flag indicating the payload is compressed with the stream's codec.
const int frameFlagCompressed = 0x01;

/// Frame flag indicating the terminal End-Of-Stream JSON status envelope.
const int frameFlagEndStream = 0x02;

/// Default maximum message size (4 MiB) for both send and receive.
const int defaultMaxMessageBytes = 4 * 1024 * 1024;

/// Default minimum payload size (256 bytes) before applying compression.
const int defaultMinCompressionBytes = 256;

/// Header name for request/response message compression codec.
const String headerSkirEncoding = 'skir-encoding';

/// Header name advertising accepted compression codecs.
const String headerSkirAcceptEncoding = 'skir-accept-encoding';

/// Header name carrying the call timeout (e.g. `5000m`, `10S`).
const String headerSkirTimeout = 'skir-timeout';

/// Header name carrying the wire status code on pre-stream HTTP errors.
const String headerSkirStatus = 'skir-status';

/// Header name carrying percent-encoded error message on pre-stream HTTP errors.
const String headerSkirMessage = 'skir-message';

/// Header name carrying percent-encoded error detail on pre-stream / HTTP/1.1 errors.
const String headerSkirDetail = 'skir-detail';

/// Percent-encodes `%`, non-ASCII, and control characters for `skir-message`
/// and `skir-detail` header/trailer safety.
String encodeStatusMessage(String message) {
  if (message.isEmpty) return '';
  final bytes = utf8.encode(message);
  final sb = StringBuffer();
  for (final b in bytes) {
    if ((b >= 0x20 && b <= 0x24) || (b >= 0x26 && b <= 0x7E)) {
      sb.writeCharCode(b);
    } else {
      sb.write('%');
      sb.write(b.toRadixString(16).toUpperCase().padLeft(2, '0'));
    }
  }
  return sb.toString();
}

/// Decodes a percent-encoded `skir-message` or `skir-detail` header/trailer
/// back into UTF-8.
String decodeStatusMessage(String? encoded) {
  if (encoded == null || encoded.isEmpty) return '';
  try {
    return Uri.decodeComponent(encoded);
  } catch (_) {
    return encoded;
  }
}

/// A decoded 5-byte length-prefixed SkirRPC frame.
final class SkirFrame {
  final int flags;
  final Uint8List payload;

  const SkirFrame(this.flags, this.payload);

  bool get isCompressed => (flags & frameFlagCompressed) != 0;
  bool get isEndStream => (flags & frameFlagEndStream) != 0;
}

/// Encodes a single 5-byte length-prefixed SkirRPC frame:
/// `[flags: 1B u8][length: 4B u32 BE][payload: length bytes]`.
Uint8List encodeFrame(int flags, Uint8List payload) {
  final out = Uint8List(5 + payload.length);
  out[0] = flags & 0xFF;
  final view = ByteData.sublistView(out);
  view.setUint32(1, payload.length, Endian.big);
  out.setRange(5, 5 + payload.length, payload);
  return out;
}

/// Incremental decoder for 5-byte length-prefixed SkirRPC frames.
///
/// Enforces [maxReceiveMessageBytes] before allocating payload buffers and
/// rejects unknown flag bits with [RpcErrorCode.internal].
final class FrameDecoder {
  final int maxReceiveMessageBytes;
  final List<int> _buffer = <int>[];

  FrameDecoder({this.maxReceiveMessageBytes = defaultMaxMessageBytes});

  /// Feeds [chunk] into the decoder and returns all complete frames available.
  List<SkirFrame> addChunk(List<int> chunk) {
    if (chunk.isEmpty) return const <SkirFrame>[];
    _buffer.addAll(chunk);
    final frames = <SkirFrame>[];
    var offset = 0;

    while (_buffer.length - offset >= 5) {
      final flags = _buffer[offset];
      if ((flags & ~0x03) != 0) {
        _buffer.clear();
        throw RpcError(
          RpcErrorCode.internal,
          'Invalid SkirRPC frame flags: 0x${flags.toRadixString(16)}',
        );
      }
      final length =
          ((_buffer[offset + 1] & 0xFF) << 24) |
          ((_buffer[offset + 2] & 0xFF) << 16) |
          ((_buffer[offset + 3] & 0xFF) << 8) |
          (_buffer[offset + 4] & 0xFF);

      if (length > maxReceiveMessageBytes) {
        _buffer.clear();
        throw RpcError(
          RpcErrorCode.resourceExhausted,
          'Received SkirRPC frame of $length bytes exceeds '
          'maxReceiveMessageBytes ($maxReceiveMessageBytes)',
        );
      }

      if (_buffer.length - offset < 5 + length) {
        break;
      }

      final payload = Uint8List.fromList(
        _buffer.sublist(offset + 5, offset + 5 + length),
      );
      frames.add(SkirFrame(flags, payload));
      offset += 5 + length;
    }

    if (offset > 0) {
      if (offset == _buffer.length) {
        _buffer.clear();
      } else {
        _buffer.removeRange(0, offset);
      }
    }
    return frames;
  }

  /// Verifies that no truncated partial frame remains at EOF.
  ///
  /// Throws [RpcError] with [RpcErrorCode.dataLoss] if trailing bytes remain.
  void verifyEndOfStream() {
    if (_buffer.isNotEmpty) {
      final remaining = _buffer.length;
      _buffer.clear();
      throw RpcError(
        RpcErrorCode.dataLoss,
        'Truncated SkirRPC frame at end of stream ($remaining trailing bytes)',
      );
    }
  }
}

/// Terminal `0x02` End-Of-Stream JSON envelope sent as the final frame of a
/// SkirRPC response stream.
final class EndOfStreamEnvelope {
  /// Wire status code: `0` for OK, or `1..16` matching [RpcErrorCode.wireNumber].
  final int code;

  /// Optional human-readable error message.
  final String? message;

  /// Optional UTF-8 error detail string (defaults to `''`).
  final String detail;

  /// Trailing headers sent by the server.
  final Headers trailers;

  const EndOfStreamEnvelope({
    required this.code,
    this.message,
    this.detail = '',
    this.trailers = Headers.empty,
  });

  /// Encodes this envelope to UTF-8 JSON bytes.
  Uint8List toUtf8Bytes() {
    final map = <String, dynamic>{'code': code};
    if (message != null && message!.isNotEmpty) {
      map['message'] = message;
    }
    if (detail.isNotEmpty) {
      map['detail'] = detail;
    }
    if (trailers.isNotEmpty) {
      map['trailers'] = trailers.toMultiMap();
    }
    return Uint8List.fromList(utf8.encode(jsonEncode(map)));
  }

  /// Decodes an [EndOfStreamEnvelope] from UTF-8 JSON bytes.
  static EndOfStreamEnvelope fromUtf8Bytes(Uint8List bytes) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } catch (e) {
      throw RpcError(
        RpcErrorCode.dataLoss,
        'Invalid End-Of-Stream JSON envelope: $e',
        cause: e,
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw RpcError(
        RpcErrorCode.dataLoss,
        'Expected JSON object in End-Of-Stream envelope',
      );
    }

    final rawCode = decoded['code'];
    final int code;
    if (rawCode is int) {
      code = rawCode;
    } else if (rawCode is String) {
      if (rawCode == 'ok') {
        code = 0;
      } else {
        code =
            RpcErrorCode.fromCode(rawCode)?.wireNumber ??
            RpcErrorCode.unknown.wireNumber;
      }
    } else {
      throw RpcError(
        RpcErrorCode.dataLoss,
        'Missing or invalid status code in End-Of-Stream envelope',
      );
    }

    final message =
        decoded['message'] is String ? decoded['message'] as String : null;

    final detail =
        decoded['detail'] is String ? decoded['detail'] as String : '';

    final trailersBuilder = HeadersBuilder();
    final rawTrailers = decoded['trailers'];
    if (rawTrailers is Map) {
      for (final entry in rawTrailers.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (value is List) {
          for (final item in value) {
            trailersBuilder.append(key, item.toString());
          }
        } else if (value != null) {
          trailersBuilder.append(key, value.toString());
        }
      }
    }

    return EndOfStreamEnvelope(
      code: code,
      message: message,
      detail: detail,
      trailers: trailersBuilder.build(),
    );
  }
}

/// Formats a [Duration] into a `skir-timeout` header value
/// (`<1..8 digits><unit>` where unit is `H`, `M`, `S`, `m`, `u`, or `n`).
String formatSkirTimeout(Duration duration) {
  final us = duration.inMicroseconds;
  if (us <= 0) return '1m';
  final ms = (us + 999) ~/ 1000;
  if (ms <= 99999999) return '${ms}m';
  final seconds = (ms + 999) ~/ 1000;
  if (seconds <= 99999999) return '${seconds}S';
  final minutes = (seconds + 59) ~/ 60;
  if (minutes <= 99999999) return '${minutes}M';
  final hours = (minutes + 59) ~/ 60;
  return '${hours.clamp(1, 99999999)}H';
}

final RegExp _timeoutPattern = RegExp(r'^([0-9]{1,8})([HMSmun])$');

/// Parses a `skir-timeout` header value into a [Duration], or returns `null`
/// if malformed.
Duration? parseSkirTimeout(String raw) {
  final match = _timeoutPattern.firstMatch(raw.trim());
  if (match == null) return null;
  final value = int.tryParse(match.group(1)!);
  if (value == null) return null;
  final unit = match.group(2)!;
  switch (unit) {
    case 'H':
      return Duration(hours: value);
    case 'M':
      return Duration(minutes: value);
    case 'S':
      return Duration(seconds: value);
    case 'm':
      return Duration(milliseconds: value);
    case 'u':
      return Duration(microseconds: value);
    case 'n':
      return Duration(microseconds: (value + 999) ~/ 1000);
    default:
      return null;
  }
}
