import 'dart:io';
import 'dart:typed_data';

import 'package:skir_client/skir_client.dart';
import 'package:test/test.dart';

void main() {
  group('Method descriptors', () {
    test('all 4 method descriptor types expose correct stream flags', () {
      final unary = Method<String, int>(
        'GetCount',
        10,
        Serializers.string,
        Serializers.int32,
        'Unary doc',
      );
      final serverStream = ResponseStreamingMethod<String, int>(
        'WatchCount',
        11,
        Serializers.string,
        Serializers.int32,
        'Server stream doc',
      );
      final clientStream = RequestStreamingMethod<String, int>(
        'UploadItems',
        12,
        Serializers.string,
        Serializers.int32,
        'Client stream doc',
      );
      final bidiStream = BidiStreamingMethod<String, int>(
        'Chat',
        13,
        Serializers.string,
        Serializers.int32,
        'Bidi doc',
      );

      final all = <AnyMethod<String, int>>[
        unary,
        serverStream,
        clientStream,
        bidiStream,
      ];

      expect(unary.requestStream, isFalse);
      expect(unary.responseStream, isFalse);
      expect(serverStream.requestStream, isFalse);
      expect(serverStream.responseStream, isTrue);
      expect(clientStream.requestStream, isTrue);
      expect(clientStream.responseStream, isFalse);
      expect(bidiStream.requestStream, isTrue);
      expect(bidiStream.responseStream, isTrue);

      for (final m in all) {
        final label = switch (m) {
          Method() => 'unary',
          ResponseStreamingMethod() => 'response_stream',
          RequestStreamingMethod() => 'request_stream',
          BidiStreamingMethod() => 'bidi_stream',
        };
        expect(label, isNotEmpty);
        expect(m.number, greaterThan(0));
      }
    });
  });

  group('Headers & HeadersBuilder', () {
    test('case-insensitive multi-value operations and immutability', () {
      expect(Headers.empty.isEmpty, isTrue);
      expect(Headers.empty.get('x-foo'), isNull);
      expect(Headers.empty.getAll('x-foo'), isEmpty);

      final h1 =
          Headers.of({'X-Request-Id': 'abc', 'Authorization': 'Bearer 1'});
      expect(h1.has('x-request-id'), isTrue);
      expect(h1.get('X-REQUEST-ID'), equals('abc'));
      expect(h1.getFirst('authorization'), equals('Bearer 1'));

      final h2 = h1.withAppended('x-request-id', 'def');
      expect(h1.getAll('x-request-id'), equals(['abc']));
      expect(h2.getAll('x-request-id'), equals(['abc', 'def']));
      expect(h2.get('x-request-id'), equals('abc, def'));
      expect(h2.getFirst('x-request-id'), equals('abc'));

      final h3 = h2.withSet('X-Request-Id', 'only');
      expect(h3.getAll('x-request-id'), equals(['only']));

      final h4 = h3.without('Authorization');
      expect(h4.has('authorization'), isFalse);
      expect(h4.has('x-request-id'), isTrue);

      final overridden = h2.overriddenWith(
        Headers.fromMap({'x-request-id': 'override', 'x-new': 'v'}),
      );
      expect(overridden.getAll('x-request-id'), equals(['override']));
      expect(overridden.get('x-new'), equals('v'));
      expect(overridden.get('authorization'), equals('Bearer 1'));

      final merged = h1.mergedWith(
        Headers.fromMultiMap({
          'X-Request-Id': ['2', '3'],
        }),
      );
      expect(merged.getAll('x-request-id'), equals(['abc', '2', '3']));

      final rebuilt = Headers.builder()
        ..set('X-A', '1')
        ..append('x-a', '2')
        ..add('X-B', '3')
        ..delete('x-b');
      final built = rebuilt.build();
      expect(built.getAll('x-a'), equals(['1', '2']));
      expect(built.has('x-b'), isFalse);

      // Value equality & hashCode
      final same = Headers.fromMultiMap({
        'X-A': ['1', '2'],
      });
      expect(built, equals(same));
      expect(built.hashCode, equals(same.hashCode));
      expect(
          built.toMultiMap(),
          equals({
            'x-a': ['1', '2']
          }));
      expect(
        built.entries.map((e) => '${e.key}=${e.value}').toList(),
        equals(['x-a=1', 'x-a=2']),
      );
    });
  });

  group('RpcError & RpcErrorCode', () {
    test('all 16 codes round-trip wireNumber, code, and httpStatus', () {
      expect(RpcErrorCode.values.length, equals(16));
      for (var i = 1; i <= 16; i++) {
        final code = RpcErrorCode.fromWireNumber(i);
        expect(code, isNotNull);
        expect(code!.wireNumber, equals(i));
        expect(RpcErrorCode.fromCode(code.code), equals(code));
      }
      expect(RpcErrorCode.fromWireNumber(0), isNull);
      expect(RpcErrorCode.fromWireNumber(17), isNull);
      expect(RpcErrorCode.fromCode('nonexistent'), isNull);

      expect(RpcErrorCode.fromHttpStatus(400),
          equals(RpcErrorCode.invalidArgument));
      expect(RpcErrorCode.fromHttpStatus(422),
          equals(RpcErrorCode.invalidArgument));
      expect(RpcErrorCode.fromHttpStatus(401),
          equals(RpcErrorCode.unauthenticated));
      expect(RpcErrorCode.fromHttpStatus(403),
          equals(RpcErrorCode.permissionDenied));
      expect(RpcErrorCode.fromHttpStatus(404), equals(RpcErrorCode.notFound));
      expect(RpcErrorCode.fromHttpStatus(408),
          equals(RpcErrorCode.deadlineExceeded));
      expect(RpcErrorCode.fromHttpStatus(504),
          equals(RpcErrorCode.deadlineExceeded));
      expect(
          RpcErrorCode.fromHttpStatus(409), equals(RpcErrorCode.alreadyExists));
      expect(RpcErrorCode.fromHttpStatus(412),
          equals(RpcErrorCode.failedPrecondition));
      expect(RpcErrorCode.fromHttpStatus(416), equals(RpcErrorCode.outOfRange));
      expect(RpcErrorCode.fromHttpStatus(429),
          equals(RpcErrorCode.resourceExhausted));
      expect(RpcErrorCode.fromHttpStatus(499), equals(RpcErrorCode.cancelled));
      expect(RpcErrorCode.fromHttpStatus(500), equals(RpcErrorCode.internal));
      expect(
          RpcErrorCode.fromHttpStatus(501), equals(RpcErrorCode.unimplemented));
      expect(
          RpcErrorCode.fromHttpStatus(502), equals(RpcErrorCode.unavailable));
      expect(
          RpcErrorCode.fromHttpStatus(503), equals(RpcErrorCode.unavailable));
      expect(RpcErrorCode.fromHttpStatus(418),
          equals(RpcErrorCode.failedPrecondition));
      expect(RpcErrorCode.fromHttpStatus(599), equals(RpcErrorCode.internal));
    });

    test('typed error details encode and decode across wire packing', () {
      final err = RpcError(
        RpcErrorCode.resourceExhausted,
        'Quota exceeded',
        headers: Headers.of({'x-retry-after': '1000'}),
      )
          .withDetail(Serializers.string, 'user:42')
          .withDetail(Serializers.int32, 100)
          .withDetail(Serializers.string, 'plan:free');

      expect(err.getDetail(Serializers.string), equals('user:42'));
      expect(
          err.getDetails(Serializers.string), equals(['user:42', 'plan:free']));
      expect(err.getDetail(Serializers.int32), equals(100));
      expect(err.getDetail(Serializers.bool), isNull);

      final encoded = encodeErrorDetailsBase64(err.rawDetails);
      final decoded = decodeErrorDetailsBase64(encoded);
      final restored = RpcError(
        err.code,
        err.message,
        headers: err.headers,
        details: decoded,
      );

      expect(restored.getDetail(Serializers.string), equals('user:42'));
      expect(
        restored.getDetails(Serializers.string),
        equals(['user:42', 'plan:free']),
      );
      expect(restored.getDetail(Serializers.int32), equals(100));
      expect(
          getSerializerTypeId(Serializers.string), equals('primitive:string'));
    });

    test('decodeErrorDetails rejects truncated payloads', () {
      expect(
        () => decodeErrorDetails(Uint8List(1)),
        throwsFormatException,
      );
    });
  });

  group('Service with RpcError and optional request', () {
    test('handles RpcError without masking message', () async {
      final service = Service<void>();
      service.options.errorLogger = (_) {};
      service.addMethod(
        Method<String, String>(
          'Fail',
          1,
          Serializers.string,
          Serializers.string,
        ),
        (req, _) async {
          throw RpcError(RpcErrorCode.notFound, 'user $req not found');
        },
      );

      final resp = await service.handleRequest('Fail:1::"alice"', null);
      expect(resp.statusCode, equals(404));
      expect(resp.data, equals('user alice not found'));
    });

    test('handles JSON object request with explicit null optional payload',
        () async {
      final service = Service<void>();
      service.addMethod(
        Method<String?, String>(
          'MaybeGreet',
          2,
          Serializers.optional(Serializers.string),
          Serializers.string,
        ),
        (req, _) async => req == null ? 'hello anonymous' : 'hello $req',
      );

      final resp = await service.handleRequest(
        '{"method": "MaybeGreet", "request": null}',
        null,
      );
      expect(resp.statusCode, equals(200));
      expect(resp.data, equals('"hello anonymous"'));
    });
  });

  group('SimpleRpcClient', () {
    late HttpServer server;
    late Service<Headers> service;

    final echoMethod = Method<String, String>(
      'Echo',
      1,
      Serializers.string,
      Serializers.string,
    );
    final failMethod = Method<String, String>(
      'Fail',
      2,
      Serializers.string,
      Serializers.string,
    );
    final slowMethod = Method<String, String>(
      'Slow',
      3,
      Serializers.string,
      Serializers.string,
    );

    setUp(() async {
      service = Service<Headers>();
      service.options.errorLogger = (_) {};
      service.addMethod(echoMethod, (req, headers) async {
        final caller = headers.getFirst('x-caller') ?? 'anon';
        return '$caller:$req';
      });
      service.addMethod(failMethod, (req, headers) async {
        throw RpcError(RpcErrorCode.permissionDenied, 'forbidden: $req');
      });
      service.addMethod(slowMethod, (req, headers) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return req;
      });

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        if (req.uri.path == '/structured-error') {
          final details = encodeErrorDetailsBase64(
            RpcError(RpcErrorCode.resourceExhausted, 'limit')
                .withDetail(Serializers.string, 'quota-detail')
                .rawDetails,
          );
          req.response.statusCode = 429;
          req.response.headers.set('skir-status', 'resource_exhausted');
          req.response.headers.set(
            'skir-message',
            Uri.encodeComponent('Quota exceeded: 100%'),
          );
          req.response.headers.set('skir-error-details-bin', details);
          req.response.headers.set('x-server-header', 'custom-val');
          req.response.write('fallback body');
          await req.response.close();
          return;
        }

        final body = await req
            .cast<List<int>>()
            .transform(const SystemEncoding().decoder)
            .join();
        final hdrs = HeadersBuilder();
        req.headers.forEach((name, values) {
          for (final v in values) {
            hdrs.append(name, v);
          }
        });
        final raw = await service.handleRequest(body, hdrs.build());
        req.response.statusCode = raw.statusCode;
        req.response.headers.set('content-type', raw.contentType);
        req.response.headers.set('x-echo-resp', 'ok');
        req.response.write(raw.data);
        await req.response.close();
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('validates URL', () {
      expect(
        () => SimpleRpcClient('https://example.com?q=1'),
        throwsArgumentError,
      );
      expect(
        () => SimpleRpcClient('https://example.com#frag'),
        throwsArgumentError,
      );
      expect(
        () => SimpleRpcClient('ftp://example.com'),
        throwsArgumentError,
      );
    });

    test('invokes unary method with default & per-call headers and onHeaders',
        () async {
      final client = SimpleRpcClient(
        'http://127.0.0.1:${server.port}/rpc',
        defaultHeaders: Headers.of({'x-caller': 'default-user'}),
      );
      addTearDown(client.close);

      Headers? seenHeaders;
      final r1 = await client.invokeRemote(
        echoMethod,
        'hello',
        onHeaders: (h) => seenHeaders = h,
      );
      expect(r1, equals('default-user:hello'));
      expect(seenHeaders?.getFirst('x-echo-resp'), equals('ok'));

      final r2 = await client.invokeRemote(
        echoMethod,
        'world',
        headers: Headers.of({'x-caller': 'override-user'}),
      );
      expect(r2, equals('override-user:world'));
    });

    test('maps HTTP errors and structured skir-* error headers to RpcError',
        () async {
      final client = SimpleRpcClient('http://127.0.0.1:${server.port}/rpc');
      addTearDown(client.close);

      await expectLater(
        () => client.invokeRemote(failMethod, 'secret'),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', RpcErrorCode.permissionDenied)
              .having((e) => e.message, 'message', 'forbidden: secret'),
        ),
      );

      final structuredClient = SimpleRpcClient(
        'http://127.0.0.1:${server.port}/structured-error',
      );
      addTearDown(structuredClient.close);

      try {
        await structuredClient.invokeRemote(echoMethod, 'test');
        fail('Expected RpcError');
      } on RpcError catch (e) {
        expect(e.code, equals(RpcErrorCode.resourceExhausted));
        expect(e.message, equals('Quota exceeded: 100%'));
        expect(e.headers.getFirst('x-server-header'), equals('custom-val'));
        expect(e.getDetail(Serializers.string), equals('quota-detail'));
      }
    });

    test('enforces timeout and past deadline', () async {
      final client = SimpleRpcClient('http://127.0.0.1:${server.port}/rpc');
      addTearDown(client.close);

      await expectLater(
        () => client.invokeRemote(
          slowMethod,
          'hi',
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', RpcErrorCode.deadlineExceeded),
        ),
      );

      await expectLater(
        () => client.invokeRemote(
          echoMethod,
          'hi',
          deadline: DateTime.now().subtract(const Duration(seconds: 1)),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', RpcErrorCode.deadlineExceeded),
        ),
      );
    });
  });
}
