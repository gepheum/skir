import 'dart:io';
import 'dart:typed_data';

import 'package:skir_client/skir_client.dart';

/// Compression codec for SkirRPC message frames.
///
/// Built-in codecs are [identityCodec], [gzipCodec], and [deflateCodec].
/// Custom codecs (e.g. Zstandard) can be implemented and registered via
/// `compressionCodecs` on `RpcServer` and `StreamingRpcClient`.
abstract interface class CompressionCodec {
  /// Wire encoding name used in `skir-encoding` and `skir-accept-encoding`
  /// headers (e.g. `'gzip'`, `'deflate'`, `'identity'`).
  String get name;

  /// Compresses [data].
  Uint8List compress(Uint8List data);

  /// Decompresses [data], aborting with [RpcErrorCode.resourceExhausted] if
  /// the decompressed output exceeds [maxDecompressedBytes].
  Uint8List decompress(Uint8List data, int maxDecompressedBytes);
}

/// No-op identity compression codec.
final class IdentityCompressionCodec implements CompressionCodec {
  const IdentityCompressionCodec();

  @override
  String get name => 'identity';

  @override
  Uint8List compress(Uint8List data) => data;

  @override
  Uint8List decompress(Uint8List data, int maxDecompressedBytes) {
    if (data.length > maxDecompressedBytes) {
      throw RpcError(
        RpcErrorCode.resourceExhausted,
        'Payload of ${data.length} bytes exceeds maxReceiveMessageBytes '
        '($maxDecompressedBytes)',
      );
    }
    return data;
  }
}

/// Built-in `identity` codec.
const CompressionCodec identityCodec = IdentityCompressionCodec();

/// Streaming bounded decompression sink that aborts immediately if output
/// exceeds [maxBytes], preventing decompression-bomb (zip-bomb) attacks.
final class _BoundedBytesSink implements Sink<List<int>> {
  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  int _total = 0;

  _BoundedBytesSink(this.maxBytes);

  @override
  void add(List<int> data) {
    _total += data.length;
    if (_total > maxBytes) {
      throw RpcError(
        RpcErrorCode.resourceExhausted,
        'Decompressed message exceeds maxReceiveMessageBytes ($maxBytes)',
      );
    }
    _builder.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

/// Built-in `gzip` compression codec with decompression-bomb protection.
final class GzipCompressionCodec implements CompressionCodec {
  final ZLibEncoder _encoder;
  final ZLibDecoder _decoder;

  GzipCompressionCodec({int level = ZLibOption.defaultLevel})
    : _encoder = ZLibEncoder(gzip: true, level: level),
      _decoder = ZLibDecoder();

  @override
  String get name => 'gzip';

  @override
  Uint8List compress(Uint8List data) {
    return Uint8List.fromList(_encoder.convert(data));
  }

  @override
  Uint8List decompress(Uint8List data, int maxDecompressedBytes) {
    final sink = _BoundedBytesSink(maxDecompressedBytes);
    try {
      final chunked = _decoder.startChunkedConversion(sink);
      // Feed in small slices so a zip bomb aborts immediately without
      // materializing a huge decompressed buffer in memory.
      const sliceSize = 4096;
      for (var i = 0; i < data.length; i += sliceSize) {
        final end = (i + sliceSize < data.length) ? i + sliceSize : data.length;
        chunked.add(Uint8List.sublistView(data, i, end));
      }
      chunked.close();
      return sink.takeBytes();
    } on RpcError {
      rethrow;
    } catch (e) {
      throw RpcError(
        RpcErrorCode.dataLoss,
        'Failed to decompress gzip frame: $e',
        cause: e,
      );
    }
  }
}

/// Built-in `deflate` (zlib) compression codec with decompression-bomb
/// protection.
final class DeflateCompressionCodec implements CompressionCodec {
  final ZLibEncoder _encoder;
  final ZLibDecoder _decoder;

  DeflateCompressionCodec({int level = ZLibOption.defaultLevel})
    : _encoder = ZLibEncoder(gzip: false, level: level),
      _decoder = ZLibDecoder();

  @override
  String get name => 'deflate';

  @override
  Uint8List compress(Uint8List data) {
    return Uint8List.fromList(_encoder.convert(data));
  }

  @override
  Uint8List decompress(Uint8List data, int maxDecompressedBytes) {
    final sink = _BoundedBytesSink(maxDecompressedBytes);
    try {
      final chunked = _decoder.startChunkedConversion(sink);
      const sliceSize = 4096;
      for (var i = 0; i < data.length; i += sliceSize) {
        final end = (i + sliceSize < data.length) ? i + sliceSize : data.length;
        chunked.add(Uint8List.sublistView(data, i, end));
      }
      chunked.close();
      return sink.takeBytes();
    } on RpcError {
      rethrow;
    } catch (e) {
      throw RpcError(
        RpcErrorCode.dataLoss,
        'Failed to decompress deflate frame: $e',
        cause: e,
      );
    }
  }
}

/// Built-in `gzip` codec instance.
final CompressionCodec gzipCodec = GzipCompressionCodec();

/// Built-in `deflate` codec instance.
final CompressionCodec deflateCodec = DeflateCompressionCodec();

/// Registry of available compression codecs by wire name.
final class CodecRegistry {
  final Map<String, CompressionCodec> _codecs = <String, CompressionCodec>{};

  CodecRegistry([Iterable<CompressionCodec>? customCodecs]) {
    register(identityCodec);
    register(gzipCodec);
    register(deflateCodec);
    if (customCodecs != null) {
      for (final codec in customCodecs) {
        register(codec);
      }
    }
  }

  void register(CompressionCodec codec) {
    _codecs[codec.name.toLowerCase()] = codec;
  }

  CompressionCodec? get(String name) => _codecs[name.toLowerCase()];

  /// Comma-separated list of non-identity encodings for `skir-accept-encoding`.
  String get acceptEncodingHeader {
    return _codecs.keys.where((k) => k != 'identity').join(', ');
  }

  /// Negotiates a response codec given a preferred encoding and the client's
  /// `skir-accept-encoding` header.
  CompressionCodec negotiate(String preferred, String? acceptEncodingHeader) {
    final prefLower = preferred.toLowerCase();
    if (prefLower == 'identity' || prefLower.isEmpty) return identityCodec;
    final codec = _codecs[prefLower];
    if (codec == null) return identityCodec;
    if (acceptEncodingHeader == null || acceptEncodingHeader.trim().isEmpty) {
      return identityCodec;
    }
    final accepted =
        acceptEncodingHeader
            .split(',')
            .map((s) => s.trim().toLowerCase())
            .where((s) => s.isNotEmpty)
            .toSet();
    if (accepted.contains(prefLower)) {
      return codec;
    }
    return identityCodec;
  }
}
