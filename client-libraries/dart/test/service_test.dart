// ignore_for_file: strict_raw_type, inference_failure_on_collection_literal
import 'package:test/test.dart';
import 'package:skir_client/skir_client.dart';

void main() {
  group('RawResponse', () {
    test('status codes are correct', () {
      expect(
        const RawResponse(
          data: '',
          statusCode: 200,
          contentType: 'application/json',
        ).statusCode,
        equals(200),
      );
      expect(
        const RawResponse(
          data: '',
          statusCode: 200,
          contentType: 'text/html; charset=utf-8',
        ).statusCode,
        equals(200),
      );
      expect(
        const RawResponse(
          data: '',
          statusCode: 400,
          contentType: 'text/plain; charset=utf-8',
        ).statusCode,
        equals(400),
      );
      expect(
        const RawResponse(
          data: '',
          statusCode: 500,
          contentType: 'text/plain; charset=utf-8',
        ).statusCode,
        equals(500),
      );
    });

    test('content types are correct', () {
      expect(
        const RawResponse(
          data: '',
          statusCode: 200,
          contentType: 'application/json',
        ).contentType,
        equals('application/json'),
      );
      expect(
        const RawResponse(
          data: '',
          statusCode: 200,
          contentType: 'text/html; charset=utf-8',
        ).contentType,
        equals('text/html; charset=utf-8'),
      );
      expect(
        const RawResponse(
          data: '',
          statusCode: 400,
          contentType: 'text/plain; charset=utf-8',
        ).contentType,
        equals('text/plain; charset=utf-8'),
      );
      expect(
        const RawResponse(
          data: '',
          statusCode: 500,
          contentType: 'text/plain; charset=utf-8',
        ).contentType,
        equals('text/plain; charset=utf-8'),
      );
    });
  });

  group('ServiceBuilder', () {
    test('prevents duplicate method numbers', () {
      final builder = Service<Map<String, dynamic>>();

      // Create a mock method
      final method1 = Method<String, String>(
        'test1',
        1,
        Serializers.string,
        Serializers.string,
        "doc text",
      );

      final method2 = Method<String, String>(
        'test2',
        1, // Same number as method1
        Serializers.string,
        Serializers.string,
        "doc text",
      );

      builder.addMethod(method1, (request, meta) async => 'response1');

      expect(
        () => builder.addMethod(method2, (request, meta) async => 'response2'),
        throwsArgumentError,
      );
    });

    test('allows different method numbers', () {
      final builder = Service<Map<String, dynamic>>();

      final method1 = Method<String, String>(
        'test1',
        1,
        Serializers.string,
        Serializers.string,
        "doc text",
      );

      final method2 = Method<String, String>(
        'test2',
        2, // Different number
        Serializers.string,
        Serializers.string,
        "doc text",
      );

      expect(() {
        builder.addMethod(method1, (request, meta) async => 'response1');
        builder.addMethod(method2, (request, meta) async => 'response2');
      }, returnsNormally);
    });
  });

  group('Service', () {
    late Service<Map<String, dynamic>> service;

    setUp(() {
      final method = Method<String, String>(
        'echo',
        1,
        Serializers.string,
        Serializers.string,
        "doc text",
      );

      service = Service<Map<String, dynamic>>();
      service.addMethod(method, (request, meta) async => 'echo: $request');
    });

    test('handles empty request body with studio', () async {
      final response = await service.handleRequest('', {});

      expect(response.statusCode, equals(200));
      expect(response.contentType, equals('text/html; charset=utf-8'));
      expect(response.data, contains('RPC Studio'));
      expect(response.data, contains('<!DOCTYPE html>'));
    });

    test('handles "list" request with method list', () async {
      final response = await service.handleRequest('list', {});

      expect(response.statusCode, equals(200));
      expect(response.contentType, equals('application/json'));
      expect(response.data, contains('methods'));
    });

    test('handles "studio" request', () async {
      final response = await service.handleRequest('studio', {});

      expect(response.statusCode, equals(200));
      expect(response.contentType, equals('text/html; charset=utf-8'));
      expect(response.data, contains('RPC Studio'));
      expect(response.data, contains('<!DOCTYPE html>'));
    });

    test('handles invalid request format', () async {
      final response = await service.handleRequest('invalid', {});

      expect(response.statusCode, equals(400));
      expect(response.contentType, equals('text/plain; charset=utf-8'));
      expect(response.data, contains('invalid request format'));
    });

    test('handles invalid method number', () async {
      final response = await service.handleRequest('method:abc::{}', {});

      expect(response.statusCode, equals(400));
      expect(response.contentType, equals('text/plain; charset=utf-8'));
      expect(response.data, contains('can\'t parse method number'));
    });

    test('handles method not found', () async {
      final response = await service.handleRequest('unknown:999::{}', {});

      expect(response.statusCode, equals(400));
      expect(response.contentType, equals('text/plain; charset=utf-8'));
      expect(response.data, contains('method not found'));
    });

    test('handles successful method call', () async {
      final response = await service.handleRequest(
        'echo:1::"test message"',
        {},
      );

      expect(response.statusCode, equals(200));
      expect(response.contentType, equals('application/json'));
      expect(response.data, equals('"echo: test message"'));
    });

    test('handles readable format', () async {
      final response = await service.handleRequest(
        'echo:1:readable:"test"',
        {},
      );

      expect(response.statusCode, equals(200));
      expect(response.contentType, equals('application/json'));
      // Should be prettified JSON
      expect(response.data, equals('"echo: test"'));
    });
  });

  group('Service with custom metadata', () {
    test('passes custom metadata correctly', () async {
      final service = Service<String>();

      service.addMethod<String, String>(
        Method('echo', 1, Serializers.string, Serializers.string, "doc text"),
        (request, token) async => 'User $token: $request',
      );

      // Simulate extraction
      final headers = {'authorization': 'Bearer user123'};
      final auth = headers['authorization'] ?? '';
      final token =
          auth.startsWith('Bearer ') ? auth.substring(7) : 'anonymous';

      final response = await service.handleRequest('echo:1::"hello"', token);

      expect(response.statusCode, equals(200));
      expect(response.data, equals('"User user123: hello"'));
    });

    test('enforces maxNestingDepth', () async {
      final nestedSer = Serializers.iterable(
        Serializers.iterable(Serializers.int32),
      );
      final deepSer = Serializers.iterable(nestedSer);
      final nestedMethod = Method<Iterable<Iterable<int>>, int>(
        'Nested',
        70001,
        nestedSer,
        Serializers.int32,
        '',
      );
      final deepMethod = Method<Iterable<Iterable<Iterable<int>>>, int>(
        'Deep',
        70002,
        deepSer,
        Serializers.int32,
        '',
      );

      final service = Service<void>();
      service.options.maxNestingDepth = 2;
      service.addMethod(nestedMethod, (req, _) async => req.length);
      service.addMethod(deepMethod, (req, _) async => req.length);

      // At limit (depth 2)
      final okColon = await service.handleRequest(
        'Nested:70001:dense:[[1,2]]',
        null,
      );
      expect(okColon.statusCode, equals(200));
      expect(okColon.data, equals('1'));

      final okJson = await service.handleRequest(
        '{"method":"Nested","request":[[1,2]]}',
        null,
      );
      expect(okJson.statusCode, equals(200));
      expect(okJson.data, equals('1'));

      // Above limit (depth 3)
      final badColon = await service.handleRequest(
        'Deep:70002:dense:[[[1]]]',
        null,
      );
      expect(badColon.statusCode, equals(400));

      final badJson = await service.handleRequest(
        '{"method":"Deep","request":[[[1]]]}',
        null,
      );
      expect(badJson.statusCode, equals(400));
    });

    test('exposeSchema option controls list and studio endpoints', () async {
      final echoMethod = Method<String, String>(
        'Echo',
        70101,
        Serializers.string,
        Serializers.string,
        'Echoes string',
      );

      // Default (exposeSchema = true): list, studio, and empty query return 200
      final defaultService = Service<void>();
      expect(defaultService.options.exposeSchema, isTrue);
      defaultService.addMethod(echoMethod, (req, _) async => req);
      expect(
        (await defaultService.handleRequest('list', null)).statusCode,
        equals(200),
      );
      expect(
        (await defaultService.handleRequest('studio', null)).statusCode,
        equals(200),
      );
      expect(
        (await defaultService.handleRequest('', null)).statusCode,
        equals(200),
      );

      // Disabled (exposeSchema = false): list, studio, and empty query return 404
      final privateService = Service<void>();
      privateService.options.exposeSchema = false;
      privateService.addMethod(echoMethod, (req, _) async => req);

      for (final query in ['list', 'studio', '']) {
        final resp = await privateService.handleRequest(query, null);
        expect(resp.statusCode, equals(404));
        expect(resp.contentType, equals('text/plain; charset=utf-8'));
        expect(resp.data, equals('not found'));
      }

      // Normal RPC call still succeeds
      final rpcResp = await privateService.handleRequest(
        'Echo:70101:dense:"hi"',
        null,
      );
      expect(rpcResp.statusCode, equals(200));
      expect(rpcResp.data, equals('"hi"'));
    });
  });
}
