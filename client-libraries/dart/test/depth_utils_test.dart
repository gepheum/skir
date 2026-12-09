import 'dart:convert';
import 'dart:typed_data';
import 'package:skir_client/skir_client.dart';
import 'package:test/test.dart';

void main() {
  group('DepthUtils', () {
    test('JSON depth counts containers rather than scalar values', () {
      for (final json in ['0', 'true', 'null', '"text"']) {
        internal__expectJsonDepthWithinLimit(json, 0);
      }
      for (final json in ['[]', '{}', '[0]', '{"key":0}', '[0,1,2]']) {
        internal__expectJsonDepthWithinLimit(json, 1);
        expect(
          () => internal__expectJsonDepthWithinLimit(json, 0),
          throwsA(isA<FormatException>()),
        );
      }
      for (final json in ['[[0]]', '{"key":[]}', '[{},[]]']) {
        internal__expectJsonDepthWithinLimit(json, 2);
        expect(
          () => internal__expectJsonDepthWithinLimit(json, 1),
          throwsA(isA<FormatException>()),
        );
      }
    });

    test(
      'JSON strings ignore delimiters and handle escaped quotes and backslashes',
      () {
        const value = '[{]}"\\"\\\\';
        internal__expectJsonDepthWithinLimit(
          Serializers.string.toJsonCode(value),
          0,
        );
        internal__expectJsonDepthWithinLimit(
          Serializers.iterable(Serializers.string).toJsonCode([value]),
          1,
        );
        internal__expectJsonDepthWithinLimit('{"[\\"{" : 0}', 1);
        expect(
          () => internal__expectJsonDepthWithinLimit(
            '[${Serializers.string.toJsonCode(value)},[]]',
            1,
          ),
          throwsA(isA<FormatException>()),
        );
      },
    );

    test('JSON rejects unmatched closing delimiters and unterminated inputs',
        () {
      for (final bad in [']', '}', '[', '"']) {
        expect(
          () => internal__expectJsonDepthWithinLimit(bad, 1),
          throwsA(isA<FormatException>()),
        );
      }
    });

    test('binary buffer starts at the value and remains unchanged', () {
      final buffer = Uint8List.fromList([247, 0]);
      final original = Uint8List.fromList(buffer);
      internal__expectBinaryDepthWithinLimit(buffer, 0, 1);
      expect(
        () => internal__expectBinaryDepthWithinLimit(buffer, 0, 0),
        throwsA(isA<FormatException>()),
      );
      expect(buffer, equals(original));
    });

    test('binary depth counts arrays including empty arrays', () {
      final scalar = Serializers.int32.toBytes(42);
      internal__expectBinaryDepthWithinLimit(scalar, 4, 0);
      final listInt32 = Serializers.iterable(Serializers.int32);
      for (final values in [
        <int>[],
        <int>[0],
        <int>[0, 1],
        <int>[0, 1, 2],
        <int>[0, 1, 2, 3],
      ]) {
        final buffer = listInt32.toBytes(values);
        final original = Uint8List.fromList(buffer);
        internal__expectBinaryDepthWithinLimit(buffer, 4, 1);
        expect(
          () => internal__expectBinaryDepthWithinLimit(buffer, 4, 0),
          throwsA(isA<FormatException>()),
        );
        expect(buffer, equals(original));
      }
      final nested = Serializers.iterable(listInt32);
      for (final values in [
        <List<int>>[<int>[]],
        <List<int>>[
          <int>[0]
        ],
      ]) {
        final buffer = nested.toBytes(values);
        internal__expectBinaryDepthWithinLimit(buffer, 4, 2);
        expect(
          () => internal__expectBinaryDepthWithinLimit(buffer, 4, 1),
          throwsA(isA<FormatException>()),
        );
      }
    });

    test('binary skips scalar payloads rather than interpreting as nesting',
        () {
      final payloads = <Uint8List>[
        Serializers.int32.toBytes(-1),
        Serializers.int32.toBytes(-1000),
        Serializers.int32.toBytes(-2147483648),
        Serializers.int32.toBytes(1000),
        Serializers.int32.toBytes(2147483647),
        Serializers.int64.toBytes(-9223372036854775808),
        Serializers.hash64.toBytes(BigInt.parse('18446744073709551615')),
        Serializers.float32.toBytes(1.5),
        Serializers.float64.toBytes(1.5),
        Serializers.string.toBytes('[[[{'),
        Serializers.bytes.toBytes(ByteString.copy([247, 250])),
      ];
      for (final payload in payloads) {
        internal__expectBinaryDepthWithinLimit(payload, 4, 0);
      }
    });

    test('binary enum wrappers add nesting levels', () {
      for (int wire = 251; wire <= 254; ++wire) {
        final buffer = Uint8List.fromList([wire, 247, 0]);
        internal__expectBinaryDepthWithinLimit(buffer, 0, 2);
        expect(
          () => internal__expectBinaryDepthWithinLimit(buffer, 0, 1),
          throwsA(isA<FormatException>()),
        );
      }
    });

    test('depth checks are iterative for deeply nested inputs', () {
      const depth = 10000;
      final json = '${'[' * depth}0${']' * depth}';
      internal__expectJsonDepthWithinLimit(json, depth);
      expect(
        () => internal__expectJsonDepthWithinLimit(json, depth - 1),
        throwsA(isA<FormatException>()),
      );
      final binary = Uint8List(depth + 1);
      binary.fillRange(0, depth, 247);
      binary[depth] = 0;
      internal__expectBinaryDepthWithinLimit(binary, 0, depth);
      expect(
        () => internal__expectBinaryDepthWithinLimit(binary, 0, depth - 1),
        throwsA(isA<FormatException>()),
      );
    });

    test('negative depth limits are rejected', () {
      expect(
        () => internal__expectJsonDepthWithinLimit('0', -1),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => internal__expectBinaryDepthWithinLimit(
          Uint8List.fromList([0]),
          0,
          -1,
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('trailing binary bytes are rejected', () {
      expect(
        () => internal__expectBinaryDepthWithinLimit(
          Uint8List.fromList([0, 0]),
          0,
          0,
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('Serializer maxNestingDepth', () {
    test('deserialization enforces depth limits in JSON and binary formats',
        () {
      final serializer = Serializers.iterable(
        Serializers.iterable(Serializers.int32),
      );
      final value = [
        [42],
      ];
      final json = serializer.toJsonCode(value);
      final binary = serializer.toBytes(value);
      final jsonBytes = Uint8List.fromList(utf8.encode(json));
      for (final keep in [false, true]) {
        expect(
          serializer.fromJsonCode(
            json,
            keepUnrecognizedValues: keep,
            maxNestingDepth: 2,
          ),
          equals(value),
        );
        expect(
          () => serializer.fromJsonCode(
            json,
            keepUnrecognizedValues: keep,
            maxNestingDepth: 1,
          ),
          throwsA(isA<FormatException>()),
        );
        for (final bytes in [binary, jsonBytes]) {
          expect(
            serializer.fromBytes(
              bytes,
              keepUnrecognizedValues: keep,
              maxNestingDepth: 2,
            ),
            equals(value),
          );
          expect(
            () => serializer.fromBytes(
              bytes,
              keepUnrecognizedValues: keep,
              maxNestingDepth: 1,
            ),
            throwsA(isA<FormatException>()),
          );
        }
      }
    });

    test('negative depth limits disable checks', () {
      final serializer = Serializers.iterable(Serializers.int32);
      final value = [42];
      final json = serializer.toJsonCode(value);
      final binary = serializer.toBytes(value);
      final jsonBytes = Uint8List.fromList(utf8.encode(json));
      for (final limit in [-1, -2]) {
        expect(
          serializer.fromJsonCode(json, maxNestingDepth: limit),
          equals(value),
        );
        for (final bytes in [binary, jsonBytes]) {
          expect(
            serializer.fromBytes(bytes, maxNestingDepth: limit),
            equals(value),
          );
        }
      }
    });

    test('zero depth allows scalars and rejects containers', () {
      expect(
          Serializers.int32.fromJsonCode('42', maxNestingDepth: 0), equals(42));
      for (final bytes in [
        Serializers.int32.toBytes(42),
        Uint8List.fromList(utf8.encode('42')),
      ]) {
        expect(
            Serializers.int32.fromBytes(bytes, maxNestingDepth: 0), equals(42));
      }
      final listInt32 = Serializers.iterable(Serializers.int32);
      expect(
        () => listInt32.fromJsonCode('[]', maxNestingDepth: 0),
        throwsA(isA<FormatException>()),
      );
      for (final bytes in [
        listInt32.toBytes(<int>[]),
        Uint8List.fromList(utf8.encode('[]')),
      ]) {
        expect(
          () => listInt32.fromBytes(bytes, maxNestingDepth: 0),
          throwsA(isA<FormatException>()),
        );
      }
    });
  });
}
