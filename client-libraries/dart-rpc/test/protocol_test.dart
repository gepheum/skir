import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:skir_client/skir_client.dart';
import 'package:skir_rpc/skir_rpc.dart';
import 'package:test/test.dart';

void main() {
  group('Frame encoding & decoding', () {
    test('round-trips single and split chunks', () {
      final f1 = encodeFrame(0x00, Uint8List.fromList(utf8.encode('"hello"')));
      final f2 = encodeFrame(
        frameFlagCompressed,
        Uint8List.fromList([1, 2, 3, 4]),
      );
      final combined = Uint8List.fromList([...f1, ...f2]);

      final decoder = FrameDecoder();
      final decoded = <SkirFrame>[];
      // Feed 1 byte at a time to exercise incremental buffering.
      for (var i = 0; i < combined.length; i++) {
        decoded.addAll(decoder.addChunk([combined[i]]));
      }
      decoder.verifyEndOfStream();

      expect(decoded.length, equals(2));
      expect(decoded[0].flags, equals(0x00));
      expect(utf8.decode(decoded[0].payload), equals('"hello"'));
      expect(decoded[1].isCompressed, isTrue);
      expect(decoded[1].payload, equals([1, 2, 3, 4]));
    });

    test('rejects unknown flag bits with internal', () {
      final bad = encodeFrame(0x04, Uint8List(0));
      final decoder = FrameDecoder();
      expect(
        () => decoder.addChunk(bad),
        throwsA(
          isA<RpcError>().having((e) => e.code, 'code', RpcErrorCode.internal),
        ),
      );
    });

    test('rejects oversized frame with resourceExhausted', () {
      final big = encodeFrame(0x00, Uint8List(100));
      final decoder = FrameDecoder(maxReceiveMessageBytes: 50);
      expect(
        () => decoder.addChunk(big),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcErrorCode.resourceExhausted,
          ),
        ),
      );
    });

    test('rejects truncated frame at EOF with dataLoss', () {
      final frame = encodeFrame(0x00, Uint8List(10));
      final decoder = FrameDecoder();
      decoder.addChunk(frame.sublist(0, 8));
      expect(
        decoder.verifyEndOfStream,
        throwsA(
          isA<RpcError>().having((e) => e.code, 'code', RpcErrorCode.dataLoss),
        ),
      );
    });
  });

  group('EndOfStreamEnvelope', () {
    test('round-trips code, message, details, and trailers', () {
      final err = RpcError(
        RpcErrorCode.notFound,
        'missing',
      ).withDetail(Serializers.string, 'item-42');
      final env = EndOfStreamEnvelope(
        code: err.code.wireNumber,
        message: err.message,
        details: err.rawDetails,
        trailers: Headers.fromMultiMap({
          'x-trace': ['a', 'b'],
        }),
      );

      final parsed = EndOfStreamEnvelope.fromUtf8Bytes(env.toUtf8Bytes());
      expect(parsed.code, equals(RpcErrorCode.notFound.wireNumber));
      expect(parsed.message, equals('missing'));
      expect(parsed.trailers.getAll('x-trace'), equals(['a', 'b']));
      final restored = RpcError(
        RpcErrorCode.fromWireNumber(parsed.code)!,
        parsed.message!,
        details: parsed.details,
      );
      expect(restored.getDetail(Serializers.string), equals('item-42'));
    });
  });

  group('skir-timeout formatting & parsing', () {
    test('formats and parses all units', () {
      expect(
        formatSkirTimeout(const Duration(milliseconds: 500)),
        equals('500m'),
      );
      expect(
        parseSkirTimeout('500m'),
        equals(const Duration(milliseconds: 500)),
      );
      expect(parseSkirTimeout('10S'), equals(const Duration(seconds: 10)));
      expect(parseSkirTimeout('2M'), equals(const Duration(minutes: 2)));
      expect(parseSkirTimeout('1H'), equals(const Duration(hours: 1)));
      expect(
        parseSkirTimeout('250u'),
        equals(const Duration(microseconds: 250)),
      );
      expect(parseSkirTimeout('bad'), isNull);
    });
  });

  group('Compression codecs & zip-bomb protection', () {
    test('gzip and deflate round-trip', () {
      final input = Uint8List.fromList(utf8.encode('hello world! ' * 100));
      for (final codec in [gzipCodec, deflateCodec]) {
        final compressed = codec.compress(input);
        expect(compressed.length, lessThan(input.length));
        final decompressed = codec.decompress(compressed, input.length);
        expect(decompressed, equals(input));
      }
    });

    test('zip bomb aborts with resourceExhausted', () {
      final zeros = Uint8List(512 * 1024); // 512 KiB of zeros compresses tiny
      final gzipBomb = Uint8List.fromList(
        ZLibEncoder(gzip: true).convert(zeros),
      );
      final deflateBomb = Uint8List.fromList(
        ZLibEncoder(gzip: false).convert(zeros),
      );

      expect(gzipBomb.length, lessThan(2048));
      expect(
        () => gzipCodec.decompress(gzipBomb, 4096),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcErrorCode.resourceExhausted,
          ),
        ),
      );
      expect(
        () => deflateCodec.decompress(deflateBomb, 4096),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcErrorCode.resourceExhausted,
          ),
        ),
      );
    });
  });
}
