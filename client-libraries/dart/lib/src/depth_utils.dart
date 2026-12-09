part of "../skir_client.dart";

/// Rejects JSON whose container nesting exceeds [maxNestingDepth], without
/// recursive parsing. Scalars have depth 0; arrays and objects add one level,
/// even when empty. This is a depth check, not a full JSON validator.
void internal__expectJsonDepthWithinLimit(
  String jsonCode,
  int maxNestingDepth,
) {
  if (maxNestingDepth < 0) {
    throw ArgumentError('maxNestingDepth must be non-negative');
  }
  int depth = 0;
  bool inString = false;
  bool escaped = false;
  for (int i = 0; i < jsonCode.length; ++i) {
    final ch = jsonCode.codeUnitAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (ch == 0x5c /* '\\' */) {
        escaped = true;
      } else if (ch == 0x22 /* '"' */) {
        inString = false;
      }
    } else {
      if (ch == 0x22 /* '"' */) {
        inString = true;
      } else if (ch == 0x5b /* '[' */ || ch == 0x7b /* '{' */) {
        depth++;
        if (depth > maxNestingDepth) {
          throw FormatException(
            'Maximum JSON nesting depth $maxNestingDepth exceeded',
          );
        }
      } else if (ch == 0x5d /* ']' */ || ch == 0x7d /* '}' */) {
        depth--;
        if (depth < 0) {
          throw FormatException('Unmatched JSON closing delimiter');
        }
      }
    }
  }
  if (inString || depth != 0) {
    throw FormatException('Unterminated JSON string or container');
  }
}

void _skipBytes(_ByteStream stream, int count) {
  if (count < 0 || count > stream.bytes.length - stream.position) {
    throw FormatException('Truncated binary payload');
  }
  stream.position += count;
}

int _decodeNonNegativeLength(_ByteStream stream, String errorMessage) {
  if (stream.position >= stream.bytes.length) {
    throw FormatException('Truncated binary payload');
  }
  final raw = stream.decodeNumber();
  if (raw.isNaN || raw.isInfinite || raw < 0) {
    throw FormatException(errorMessage);
  }
  return raw.toInt();
}

/// Checks Skir binary data starting at [offset] (positioned right after the
/// "skir" prefix when called from [Serializer.fromBytes]). Leaves [bytes]
/// unchanged. Binary arrays and value-bearing enum wrappers add one nesting
/// level; scalar values have depth 0.
void internal__expectBinaryDepthWithinLimit(
  Uint8List bytes,
  int offset,
  int maxNestingDepth,
) {
  if (maxNestingDepth < 0) {
    throw ArgumentError('maxNestingDepth must be non-negative');
  }
  final stream = _ByteStream(bytes, offset);
  final remaining = <int>[1];
  while (remaining.isNotEmpty) {
    if (remaining.last == 0) {
      remaining.removeLast();
      continue;
    }
    remaining[remaining.length - 1] -= 1;
    if (stream.position >= bytes.length) {
      throw FormatException('Truncated binary payload');
    }
    final wire = stream.readByte() & 0xFF;
    int children = 0;
    switch (wire) {
      case 232:
      case 236:
        _skipBytes(stream, 2);
        break;
      case 233:
      case 237:
      case 240:
        _skipBytes(stream, 4);
        break;
      case 234:
      case 238:
      case 239:
      case 241:
        _skipBytes(stream, 8);
        break;
      case 235:
        _skipBytes(stream, 1);
        break;
      case 243:
      case 245:
        final length = _decodeNonNegativeLength(
          stream,
          'Negative binary byte length',
        );
        _skipBytes(stream, length);
        break;
      case 247:
      case 251:
      case 252:
      case 253:
      case 254:
        children = 1;
        break;
      case 248:
        children = 2;
        break;
      case 249:
        children = 3;
        break;
      case 250:
        children = _decodeNonNegativeLength(
          stream,
          'Negative binary element count',
        );
        break;
      default:
        break;
    }
    if (wire >= 246 && wire <= 254) {
      if (remaining.length > maxNestingDepth) {
        throw FormatException(
          'Maximum binary nesting depth $maxNestingDepth exceeded',
        );
      }
    }
    if (children > 0) {
      remaining.add(children);
    }
  }
  if (stream.position != bytes.length) {
    throw FormatException('Extra bytes after binary value');
  }
}
