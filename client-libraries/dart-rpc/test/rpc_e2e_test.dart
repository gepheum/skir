import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:skir_client/skir_client.dart';
import 'package:skir_rpc/skir_rpc.dart';
import 'package:test/test.dart';

final _echoMethod = Method<String, String>(
  'Echo',
  1,
  Serializers.string,
  Serializers.string,
  'Echoes the input string.',
);

final _countStreamMethod = ResponseStreamingMethod<int, int>(
  'CountStream',
  2,
  Serializers.int32,
  Serializers.int32,
  'Streams integers from 0 to n-1.',
);

final _sumStreamMethod = RequestStreamingMethod<int, int>(
  'SumStream',
  3,
  Serializers.int32,
  Serializers.int32,
  'Sums a stream of integers.',
);

final _chatBidiMethod = BidiStreamingMethod<String, String>(
  'Chat',
  4,
  Serializers.string,
  Serializers.string,
  'Echoes each chat message.',
);

final _failMethod = Method<String, String>(
  'Fail',
  5,
  Serializers.string,
  Serializers.string,
);

final _slowMethod = Method<int, String>(
  'Slow',
  6,
  Serializers.int32,
  Serializers.string,
);

final _pushWriterMethod = ResponseStreamingMethod<int, String>(
  'PushWriter',
  7,
  Serializers.int32,
  Serializers.string,
);

void main() {
  group('RpcServer & StreamingRpcClient E2E (h2c)', () {
    late RpcServer<String> server;
    late ServerAddress addr;
    late StreamingRpcClient client;

    setUp(() async {
      server = RpcServer<String>(
        basePath: '/api',
        responseCompression: 'gzip',
        errorLogger: (_) {},
        authExtractor: (headers, _) {
          final auth = headers.getFirst('authorization');
          if (auth == 'Bearer invalid') {
            throw RpcError(RpcErrorCode.unauthenticated, 'Invalid token');
          }
          return auth ?? 'anonymous';
        },
      );

      server.addMethod(_echoMethod, (req, ctx) async {
        ctx.responseHeaders.set('x-auth', ctx.auth);
        ctx.responseTrailers.append('x-trailer', 't1');
        ctx.responseTrailers.append('x-trailer', 't2');
        return 'echo(${ctx.auth}):$req';
      });

      server.addResponseStreamingMethod(_countStreamMethod, (n, ctx) async* {
        ctx.responseHeaders.set('x-stream-count', '$n');
        ctx.flushResponseHeaders();
        for (var i = 0; i < n; i++) {
          if (ctx.isCancelled) break;
          yield i;
        }
        ctx.responseTrailers.set('x-done', 'yes');
      });

      server.addResponseStreamingMethod(
        _pushWriterMethod,
        usingStreamWriter<int, String, String>((count, writer, ctx) async {
          for (var i = 0; i < count; i++) {
            await writer.write('item-$i');
          }
        }),
      );

      server.addRequestStreamingMethod(_sumStreamMethod, (reqs, ctx) async {
        var total = 0;
        await for (final n in reqs) {
          total += n;
        }
        ctx.responseTrailers.set('x-total', '$total');
        return total;
      });

      server.addBidiStreamingMethod(_chatBidiMethod, (reqs, ctx) async* {
        ctx.responseHeaders.set('x-bidi', 'true');
        await for (final msg in reqs) {
          if (msg == 'FAIL_MID_STREAM') {
            throw RpcError(
              RpcErrorCode.aborted,
              'mid-stream abort',
            ).withDetail(Serializers.string, 'detail-mid');
          }
          yield 'reply:$msg';
        }
      });

      server.addMethod(_failMethod, (req, ctx) async {
        if (req == 'unknown') {
          throw StateError('secret internal detail');
        }
        throw RpcError(
              RpcErrorCode.resourceExhausted,
              'Quota exceeded for $req',
              headers: Headers.of({'x-retry-after': '500'}),
            )
            .withDetail(Serializers.string, 'subject:$req')
            .withDetail(Serializers.int32, 42);
      });

      server.addMethod(_slowMethod, (ms, ctx) async {
        final completer = Completer<String>();
        final timer = Timer(Duration(milliseconds: ms), () {
          if (!completer.isCompleted) completer.complete('done');
        });
        ctx.onCancel.then((_) {
          timer.cancel();
          if (!completer.isCompleted) {
            completer.completeError(
              RpcError(RpcErrorCode.cancelled, 'cancelled on server'),
            );
          }
        });
        return completer.future;
      });

      addr = await server.listen();
      client = StreamingRpcClient(
        addr.url,
        defaultHeaders: Headers.of({'authorization': 'Bearer alice'}),
        requestCompression: 'gzip',
      );
    });

    tearDown(() async {
      await client.close();
      await server.shutdown(gracePeriod: const Duration(seconds: 2));
    });

    test('unary RPC with headers, trailers, and gzip compression', () async {
      Headers? respHeaders;
      Headers? respTrailers;
      final largePayload = 'A' * 1024; // > 256B triggers gzip
      final res = await client.invokeRemote(
        _echoMethod,
        largePayload,
        options: CallOptions(
          onHeaders: (h) => respHeaders = h,
          onTrailers: (t) => respTrailers = t,
        ),
      );
      expect(res, equals('echo(Bearer alice):$largePayload'));
      expect(respHeaders?.getFirst('x-auth'), equals('Bearer alice'));
      expect(respHeaders?.getFirst('skir-encoding'), equals('gzip'));
      expect(respTrailers?.getAll('x-trailer'), equals(['t1', 't2']));
    });

    test('deflate compression round-trip', () async {
      final largePayload = 'deflate-test-' * 60;
      final res = await client.invokeRemote(
        _echoMethod,
        largePayload,
        options: const CallOptions(requestCompression: 'deflate'),
      );
      expect(res, equals('echo(Bearer alice):$largePayload'));
    });

    test('response streaming & usingStreamWriter', () async {
      final call = client.invokeResponseStreaming(_countStreamMethod, 5);
      final items = await call.toList();
      expect(items, equals([0, 1, 2, 3, 4]));
      expect((await call.headers).getFirst('x-stream-count'), equals('5'));
      expect((await call.trailers).getFirst('x-done'), equals('yes'));

      final pushed =
          await client.invokeResponseStreaming(_pushWriterMethod, 3).toList();
      expect(pushed, equals(['item-0', 'item-1', 'item-2']));
    });

    test('request streaming (Stream and openRequestStream)', () async {
      final sum1 = await client.invokeRequestStreaming(
        _sumStreamMethod,
        Stream<int>.fromIterable([10, 20, 30, 40]),
      );
      expect(sum1, equals(100));

      final writable = client.openRequestStream(_sumStreamMethod);
      await writable.write(1);
      await writable.write(2);
      await writable.write(3);
      await writable.end();
      expect(await writable.response, equals(6));
      expect((await writable.trailers).getFirst('x-total'), equals('6'));
    });

    test('full-duplex bidirectional streaming & mid-stream error', () async {
      final duplex = client.openStream(_chatBidiMethod);
      final received = <String>[];
      final done = Completer<void>();

      duplex.listen(
        (msg) async {
          received.add(msg);
          if (received.length == 1) {
            await duplex.write('second');
          } else if (received.length == 2) {
            await duplex.end();
          }
        },
        onDone: done.complete,
        onError: done.completeError,
      );

      await duplex.write('first');
      await done.future;
      expect(received, equals(['reply:first', 'reply:second']));
      expect((await duplex.headers).getFirst('x-bidi'), equals('true'));

      // Mid-stream error
      final duplex2 = client.openStream(_chatBidiMethod);
      await duplex2.write('ok');
      await duplex2.write('FAIL_MID_STREAM');
      await duplex2.end();

      final items2 = <String>[];
      RpcError? caught;
      try {
        await for (final item in duplex2) {
          items2.add(item);
        }
      } on RpcError catch (e) {
        caught = e;
      }
      expect(items2, equals(['reply:ok']));
      expect(caught?.code, equals(RpcErrorCode.aborted));
      expect(caught?.getDetail(Serializers.string), equals('detail-mid'));
    });

    test(
      'typed RpcError details, auth failure, and masked unknown errors',
      () async {
        try {
          await client.invokeRemote(_failMethod, 'bob');
          fail('Expected RpcError');
        } on RpcError catch (e) {
          expect(e.code, equals(RpcErrorCode.resourceExhausted));
          expect(e.message, equals('Quota exceeded for bob'));
          expect(e.headers.getFirst('x-retry-after'), equals('500'));
          expect(e.getDetail(Serializers.string), equals('subject:bob'));
          expect(e.getDetail(Serializers.int32), equals(42));
        }

        // Auth failure
        await expectLater(
          () => client.invokeRemote(
            _echoMethod,
            'hi',
            options: CallOptions(
              headers: Headers.of({'authorization': 'Bearer invalid'}),
            ),
          ),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              RpcErrorCode.unauthenticated,
            ),
          ),
        );

        // Masked unknown error
        await expectLater(
          () => client.invokeRemote(_failMethod, 'unknown'),
          throwsA(
            isA<RpcError>()
                .having((e) => e.code, 'code', RpcErrorCode.internal)
                .having((e) => e.message, 'message', 'server error'),
          ),
        );
      },
    );

    test(
      'deadlines and early stream cancellation propagate RST_STREAM',
      () async {
        await expectLater(
          () => client.invokeRemote(
            _slowMethod,
            500,
            options: const CallOptions(timeout: Duration(milliseconds: 50)),
          ),
          throwsA(
            isA<RpcError>().having(
              (e) => e.code,
              'code',
              RpcErrorCode.deadlineExceeded,
            ),
          ),
        );

        // Early break on infinite/large response stream sends RST_STREAM
        final serverCancelled = Completer<void>();
        final infiniteMethod = ResponseStreamingMethod<String, int>(
          'Infinite',
          99,
          Serializers.string,
          Serializers.int32,
        );
        server.addResponseStreamingMethod(infiniteMethod, (req, ctx) async* {
          ctx.onCancel.then((_) {
            if (!serverCancelled.isCompleted) serverCancelled.complete();
          });
          var i = 0;
          while (!ctx.isCancelled) {
            yield i++;
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        });

        final stream = client.invokeResponseStreaming(infiniteMethod, 'go');
        final firstTwo = await stream.take(2).toList();
        expect(firstTwo, equals([0, 1]));
        await serverCancelled.future.timeout(const Duration(seconds: 2));
      },
    );

    test('health Check, Watch, and HTTP /healthz', () async {
      expect(await client.checkHealth(), equals(ServingStatus.serving));
      server.setHealthStatus('orders', ServingStatus.serving);
      expect(await client.checkHealth('orders'), equals(ServingStatus.serving));

      await expectLater(
        () => client.checkHealth('unknown-svc'),
        throwsA(
          isA<RpcError>().having((e) => e.code, 'code', RpcErrorCode.notFound),
        ),
      );

      final watch = client.watchHealth('orders');
      final statuses = <ServingStatus>[];
      final gotTwo = Completer<void>();
      final sub = watch.listen((s) {
        statuses.add(s);
        if (statuses.length == 1) {
          server.setHealthStatus('orders', ServingStatus.notServing);
        } else if (statuses.length == 2 && !gotTwo.isCompleted) {
          gotTwo.complete();
        }
      });
      await gotTwo.future.timeout(const Duration(seconds: 2));
      await sub.cancel();
      expect(
        statuses,
        equals([ServingStatus.serving, ServingStatus.notServing]),
      );

      // Plain HTTP/1.1 GET /api/healthz?service=orders -> 503 NOT_SERVING
      final httpClient = HttpClient();
      addTearDown(httpClient.close);
      final req = await httpClient.getUrl(
        Uri.parse('${addr.url}/healthz?service=orders'),
      );
      final resp = await req.close();
      final body = await utf8.decodeStream(resp);
      expect(resp.statusCode, equals(503));
      expect(body, equals('NOT_SERVING'));
    });

    test(
      'SimpleRpcClient, ?list, ?studio, GET query, and OPTIONS CORS',
      () async {
        final simple = SimpleRpcClient(
          addr.url,
          defaultHeaders: Headers.of({'authorization': 'Bearer simple-user'}),
        );
        addTearDown(simple.close);

        final echoRes = await simple.invokeRemote(_echoMethod, 'from-simple');
        expect(echoRes, equals('echo(Bearer simple-user):from-simple'));

        // SimpleRpcClient decodes structured error details from RpcServer!
        try {
          await simple.invokeRemote(_failMethod, 'simple-bob');
          fail('Expected RpcError');
        } on RpcError catch (e) {
          expect(e.code, equals(RpcErrorCode.resourceExhausted));
          expect(e.getDetail(Serializers.string), equals('subject:simple-bob'));
        }

        // ?list
        final httpClient = HttpClient();
        addTearDown(httpClient.close);
        final listReq = await httpClient.getUrl(Uri.parse('${addr.url}?list'));
        final listResp = await listReq.close();
        final listJson =
            jsonDecode(await utf8.decodeStream(listResp))
                as Map<String, dynamic>;
        final methods =
            (listJson['methods'] as List<dynamic>).cast<Map<String, dynamic>>();
        expect(listResp.statusCode, equals(200));
        // Built-in health methods (-1, -2) must be excluded
        expect(methods.any((m) => (m['number'] as int) < 0), isFalse);
        final chatMeta = methods.firstWhere((m) => m['method'] == 'Chat');
        expect(chatMeta['requestStream'], isTrue);
        expect(chatMeta['responseStream'], isTrue);

        // ?studio
        final studioReq = await httpClient.getUrl(
          Uri.parse('${addr.url}?studio'),
        );
        final studioResp = await studioReq.close();
        final studioHtml = await utf8.decodeStream(studioResp);
        expect(studioResp.statusCode, equals(200));
        expect(studioHtml, contains('skir-studio-app'));

        // GET query unary RPC (browser TS client compatibility)
        final query = Uri.encodeComponent('Echo:1::"via-get"');
        final getReq = await httpClient.getUrl(Uri.parse('${addr.url}?$query'));
        final getResp = await getReq.close();
        expect(getResp.statusCode, equals(200));
        expect(
          await utf8.decodeStream(getResp),
          equals('"echo(anonymous):via-get"'),
        );

        // OPTIONS CORS preflight
        final optReq = await httpClient.openUrl('OPTIONS', Uri.parse(addr.url));
        final optResp = await optReq.close();
        await optResp.drain<void>();
        expect(optResp.statusCode, equals(204));
        expect(
          optResp.headers.value('access-control-allow-methods'),
          contains('POST'),
        );
      },
    );
  });

  group(
    'Interceptors, Retries, parentContext, DNS LB, waitForReady & TLS/mTLS',
    () {
      test('server & client interceptors + parentContext cascading', () async {
        final backend = RpcServer.create(errorLogger: (_) {});
        backend.addMethod(_echoMethod, (req, ctx) async {
          final cid = ctx.requestHeaders.getFirst('x-corr') ?? 'none';
          final hasDeadline = ctx.deadline != null;
          return '$req|$cid|dl=$hasDeadline';
        });
        final backendAddr = await backend.listen();
        addTearDown(
          () => backend.shutdown(gracePeriod: const Duration(seconds: 1)),
        );

        final backendClient = StreamingRpcClient(backendAddr.url);
        addTearDown(backendClient.close);

        final frontend = RpcServer.create(errorLogger: (_) {});
        final serverLogs = <String>[];
        frontend.use((call, next) async* {
          serverLogs.add('before:${call.context.method.name}');
          yield* next(call.requests);
          serverLogs.add('after:${call.context.method.name}');
        });
        frontend.addMethod(_echoMethod, (req, ctx) async {
          return backendClient.invokeRemote(
            _echoMethod,
            'hop:$req',
            options: CallOptions(
              parentContext: ctx,
              headers: Headers.of({
                'x-corr': ctx.requestHeaders.getFirst('x-corr') ?? '',
              }),
            ),
          );
        });
        final frontendAddr = await frontend.listen();
        addTearDown(
          () => frontend.shutdown(gracePeriod: const Duration(seconds: 1)),
        );

        final frontendClient = StreamingRpcClient(frontendAddr.url);
        frontendClient.use((call, reqs, next) {
          return next(call.withHeader('x-corr', 'trace-999'), reqs);
        });
        addTearDown(frontendClient.close);

        final res = await frontendClient.invokeRemote(
          _echoMethod,
          'hello',
          options: const CallOptions(timeout: Duration(seconds: 5)),
        );
        expect(res, equals('hop:hello|trace-999|dl=true'));
        expect(serverLogs, equals(['before:Echo', 'after:Echo']));
      });

      test('unary RetryPolicy retries transient unavailable errors', () async {
        var attempts = 0;
        final server = RpcServer.create(errorLogger: (_) {});
        server.addMethod(_echoMethod, (req, ctx) async {
          attempts++;
          if (attempts < 3) {
            throw RpcError(RpcErrorCode.unavailable, 'try again #$attempts');
          }
          return 'ok-on-$attempts';
        });
        final addr = await server.listen();
        addTearDown(
          () => server.shutdown(gracePeriod: const Duration(seconds: 1)),
        );

        final client = StreamingRpcClient(
          addr.url,
          retryPolicy: const RetryPolicy(
            maxAttempts: 3,
            initialBackoff: Duration(milliseconds: 10),
            maxBackoff: Duration(milliseconds: 50),
          ),
        );
        addTearDown(client.close);

        final res = await client.invokeRemote(_echoMethod, 'go');
        expect(res, equals('ok-on-3'));
        expect(attempts, equals(3));
      });

      test(
        'multi-endpoint roundRobin, dns:/// resolver, and waitForReady',
        () async {
          final s1 = RpcServer.create(errorLogger: (_) {});
          s1.addMethod(_echoMethod, (req, ctx) async => 's1:$req');
          final a1 = await s1.listen();
          addTearDown(
            () => s1.shutdown(gracePeriod: const Duration(seconds: 1)),
          );

          final s2 = RpcServer.create(errorLogger: (_) {});
          s2.addMethod(_echoMethod, (req, ctx) async => 's2:$req');
          final a2 = await s2.listen();
          addTearDown(
            () => s2.shutdown(gracePeriod: const Duration(seconds: 1)),
          );

          final lbClient = StreamingRpcClient.multi(
            [a1.url, a2.url],
            loadBalancingPolicy: LoadBalancingPolicy.roundRobin,
            keepaliveInterval: const Duration(milliseconds: 200),
          );
          addTearDown(lbClient.close);
          await lbClient.connect();

          final results = <String>[];
          for (var i = 0; i < 4; i++) {
            results.add(await lbClient.invokeRemote(_echoMethod, '$i'));
          }
          expect(results.where((r) => r.startsWith('s1:')).length, equals(2));
          expect(results.where((r) => r.startsWith('s2:')).length, equals(2));

          // dns:/// with custom dnsResolver
          final dnsClient = StreamingRpcClient(
            'dns:///my-service.local:${a1.port}',
            dnsResolver: (host) async => [InternetAddress.loopbackIPv4],
          );
          addTearDown(dnsClient.close);
          expect(
            await dnsClient.invokeRemote(_echoMethod, 'dns'),
            equals('s1:dns'),
          );

          // waitForReady waits until server starts listening on the port
          final tempSock = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final reservedPort = tempSock.port;
          await tempSock.close();

          final wfrClient = StreamingRpcClient(
            'http://127.0.0.1:$reservedPort',
            waitForReady: true,
          );
          addTearDown(wfrClient.close);

          final delayedServer = RpcServer.create(errorLogger: (_) {});
          delayedServer.addMethod(
            _echoMethod,
            (req, ctx) async => 'ready:$req',
          );
          addTearDown(
            () =>
                delayedServer.shutdown(gracePeriod: const Duration(seconds: 1)),
          );

          final callFuture = wfrClient.invokeRemote(
            _echoMethod,
            'hi',
            options: const CallOptions(timeout: Duration(seconds: 5)),
          );
          await Future<void>.delayed(const Duration(milliseconds: 120));
          await delayedServer.listen(port: reservedPort);

          expect(await callFuture, equals('ready:hi'));
        },
      );

      test('TLS & mutual TLS (mTLS) with verified client certificate', () async {
        final tmpDir = await Directory.systemTemp.createTemp('skir_dart_mtls_');
        addTearDown(() => tmpDir.delete(recursive: true));

        Future<void> runOpenssl(List<String> args) async {
          final res = await Process.run(
            'openssl',
            args,
            workingDirectory: tmpDir.path,
          );
          if (res.exitCode != 0) {
            throw StateError('openssl failed: ${res.stderr}');
          }
        }

        // Generate CA, server cert (SAN=IP:127.0.0.1,DNS:localhost), and client cert
        await runOpenssl([
          'req',
          '-x509',
          '-newkey',
          'rsa:2048',
          '-nodes',
          '-keyout',
          'ca.key',
          '-out',
          'ca.crt',
          '-days',
          '1',
          '-subj',
          '/CN=TestCA',
          '-addext',
          'basicConstraints=critical,CA:TRUE',
          '-addext',
          'keyUsage=critical,keyCertSign,cRLSign',
        ]);
        await File('${tmpDir.path}/ext.cnf').writeAsString(
          'basicConstraints=CA:FALSE\n'
          'keyUsage=digitalSignature,keyEncipherment\n'
          'extendedKeyUsage=serverAuth\n'
          'subjectAltName=IP:127.0.0.1,DNS:localhost\n',
        );
        await File('${tmpDir.path}/client_ext.cnf').writeAsString(
          'basicConstraints=CA:FALSE\n'
          'keyUsage=digitalSignature\n'
          'extendedKeyUsage=clientAuth\n',
        );
        await runOpenssl([
          'req',
          '-newkey',
          'rsa:2048',
          '-nodes',
          '-keyout',
          'server.key',
          '-out',
          'server.csr',
          '-subj',
          '/CN=localhost',
        ]);
        await runOpenssl([
          'x509',
          '-req',
          '-in',
          'server.csr',
          '-CA',
          'ca.crt',
          '-CAkey',
          'ca.key',
          '-CAcreateserial',
          '-out',
          'server.crt',
          '-days',
          '1',
          '-extfile',
          'ext.cnf',
        ]);
        await runOpenssl([
          'req',
          '-newkey',
          'rsa:2048',
          '-nodes',
          '-keyout',
          'client.key',
          '-out',
          'client.csr',
          '-subj',
          '/CN=dart-mtls-client',
        ]);
        await runOpenssl([
          'x509',
          '-req',
          '-in',
          'client.csr',
          '-CA',
          'ca.crt',
          '-CAkey',
          'ca.key',
          '-CAcreateserial',
          '-out',
          'client.crt',
          '-days',
          '1',
          '-extfile',
          'client_ext.cnf',
        ]);

        final serverCtx =
            SecurityContext(withTrustedRoots: false)
              ..useCertificateChain('${tmpDir.path}/server.crt')
              ..usePrivateKey('${tmpDir.path}/server.key')
              ..setTrustedCertificates('${tmpDir.path}/ca.crt')
              ..setClientAuthorities('${tmpDir.path}/ca.crt');

        final server = RpcServer.create(
          tls: TlsServerOptions(
            securityContext: serverCtx,
            requireClientCert: true,
          ),
          errorLogger: (_) {},
        );
        server.addMethod(_echoMethod, (req, ctx) async {
          final subject = ctx.tlsPeerCertificate?.subject ?? 'none';
          return '$req|$subject';
        });
        final addr = await server.listen();
        addTearDown(
          () => server.shutdown(gracePeriod: const Duration(seconds: 2)),
        );

        final clientCtx =
            SecurityContext(withTrustedRoots: false)
              ..setTrustedCertificates('${tmpDir.path}/ca.crt')
              ..useCertificateChain('${tmpDir.path}/client.crt')
              ..usePrivateKey('${tmpDir.path}/client.key');

        final client = StreamingRpcClient(
          addr.url,
          tls: TlsClientOptions(securityContext: clientCtx),
        );
        addTearDown(client.close);

        final res = await client.invokeRemote(_echoMethod, 'secure');
        expect(res, contains('secure|'));
        expect(res, contains('dart-mtls-client'));
      });
    },
  );

  test(
    'framed binary wire format, JSON frame acceptance, and maxNestingDepth',
    () async {
      final nestedSer = Serializers.iterable(
        Serializers.iterable(Serializers.int32),
      );
      final deepSer = Serializers.iterable(nestedSer);
      final nestedMethod = Method<Iterable<Iterable<int>>, String>(
        'Nested',
        71001,
        nestedSer,
        Serializers.string,
        '',
      );
      final deepMethod = Method<Iterable<Iterable<Iterable<int>>>, String>(
        'Deep',
        71002,
        deepSer,
        Serializers.string,
        '',
      );

      final server = RpcServer.create(maxNestingDepth: 2, errorLogger: (_) {});
      server.addMethod(nestedMethod, (req, _) async => 'n=${req.length}');
      server.addMethod(deepMethod, (req, _) async => 'd=${req.length}');
      final addr = await server.listen();
      addTearDown(
        () => server.shutdown(gracePeriod: const Duration(seconds: 2)),
      );

      final client = StreamingRpcClient(addr.url);
      addTearDown(client.close);

      // 1. Framed call with StreamingRpcClient: at limit succeeds, above limit fails with invalidArgument
      final ok = await client.invokeRemote(nestedMethod, const [
        [1, 2],
      ]);
      expect(ok, equals('n=1'));

      await expectLater(
        () => client.invokeRemote(deepMethod, const [
          [
            [1],
          ],
        ]),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcErrorCode.invalidArgument,
          ),
        ),
      );

      // 2. Raw HTTP/1.1 framed POST with JSON payload: accepted transparently, response is Skir binary
      final httpClient = HttpClient();
      addTearDown(() => httpClient.close(force: true));

      final framedReq = await httpClient.postUrl(
        Uri.parse('${addr.url}/Nested:71001'),
      );
      framedReq.headers.set('content-type', 'application/skir');
      framedReq.add(
        encodeFrame(0x00, Uint8List.fromList(utf8.encode('[[1,2]]'))),
      );
      final framedResp = await framedReq.close();
      expect(framedResp.statusCode, equals(200));
      final respBytes = await framedResp.fold<List<int>>(
        <int>[],
        (acc, chunk) => acc..addAll(chunk),
      );
      final dec = FrameDecoder();
      final frames = dec.addChunk(respBytes);
      dec.verifyEndOfStream();
      final msgFrames = frames.where((f) => !f.isEndStream).toList();
      expect(msgFrames, hasLength(1));
      expect(ascii.decode(msgFrames[0].payload.sublist(0, 4)), equals('skir'));
      expect(Serializers.string.fromBytes(msgFrames[0].payload), equals('n=1'));

      // 3. HTTP/1.1 unary fallback enforces maxNestingDepth
      Future<int> postSimple(String body) async {
        final req = await httpClient.postUrl(Uri.parse(addr.url));
        req.headers.set('content-type', 'text/plain; charset=utf-8');
        req.write(body);
        final resp = await req.close();
        await resp.drain<void>();
        return resp.statusCode;
      }

      expect(await postSimple('Nested:71001:dense:[[1,2]]'), equals(200));
      expect(
        await postSimple('{"method":"Nested","request":[[1,2]]}'),
        equals(200),
      );
      expect(await postSimple('Deep:71002:dense:[[[1]]]'), equals(400));
      expect(
        await postSimple('{"method":"Deep","request":[[[1]]]}'),
        equals(400),
      );
    },
  );

  test(
    'HTTP/1.1 unary POST enforces maxReceiveMessageBytes with 413',
    () async {
      final server = RpcServer.create(
        maxReceiveMessageBytes: 64,
        errorLogger: (_) {},
      );
      server.addMethod(_echoMethod, (req, _) async => 'echo:$req');
      final addr = await server.listen();
      addTearDown(
        () => server.shutdown(gracePeriod: const Duration(seconds: 2)),
      );

      final httpClient = HttpClient();
      addTearDown(() => httpClient.close(force: true));

      // Payload within limit succeeds with 200
      final okReq = await httpClient.postUrl(Uri.parse(addr.url));
      okReq.headers.set('content-type', 'text/plain; charset=utf-8');
      okReq.write('Echo:${_echoMethod.number}::"hi"');
      final okResp = await okReq.close();
      expect(okResp.statusCode, equals(200));
      final okBody = await utf8.decodeStream(okResp);
      expect(okBody, equals('"echo:hi"'));

      // Payload exceeding limit with Content-Length returns 413
      final bigBody = 'Echo:${_echoMethod.number}::"${'a' * 200}"';
      final bigReq = await httpClient.postUrl(Uri.parse(addr.url));
      bigReq.headers.set('content-type', 'text/plain; charset=utf-8');
      bigReq.contentLength = utf8.encode(bigBody).length;
      bigReq.write(bigBody);
      final bigResp = await bigReq.close();
      expect(bigResp.statusCode, equals(413));
      await bigResp.drain<void>();

      // Chunked POST exceeding limit (no Content-Length) returns 413
      final sock = await Socket.connect('127.0.0.1', addr.port);
      try {
        final chunk1 = 'Echo:${_echoMethod.number}::"${'b' * 40}';
        final chunk2 = '${'b' * 40}"';
        sock.write(
          'POST / HTTP/1.1\r\n'
          'Host: 127.0.0.1:${addr.port}\r\n'
          'Transfer-Encoding: chunked\r\n'
          'Content-Type: text/plain; charset=utf-8\r\n\r\n'
          '${chunk1.length.toRadixString(16)}\r\n$chunk1\r\n'
          '${chunk2.length.toRadixString(16)}\r\n$chunk2\r\n'
          '0\r\n\r\n',
        );
        await sock.flush();
        final responseText = await utf8.decoder.bind(sock).join();
        expect(responseText, startsWith('HTTP/1.1 413 '));
      } finally {
        sock.destroy();
      }
    },
  );

  test('exposeSchema option controls list and studio endpoints', () async {
    final httpClient = HttpClient();
    addTearDown(() => httpClient.close(force: true));

    // Default (exposeSchema = true): ?list, ?studio, and empty query return 200
    final defaultServer = RpcServer.create(
      basePath: '/api',
      errorLogger: (_) {},
    );
    defaultServer.addMethod(_echoMethod, (req, _) async => req);
    final defaultAddr = await defaultServer.listen();
    addTearDown(
      () => defaultServer.shutdown(gracePeriod: const Duration(seconds: 2)),
    );

    for (final suffix in ['?list', '?studio', '']) {
      final req = await httpClient.getUrl(
        Uri.parse('${defaultAddr.url}$suffix'),
      );
      final resp = await req.close();
      expect(resp.statusCode, equals(200));
      await resp.drain<void>();
    }

    // Disabled (exposeSchema = false): ?list, ?studio, and empty query return 404
    final privateServer = RpcServer.create(
      basePath: '/api',
      exposeSchema: false,
      errorLogger: (_) {},
    );
    privateServer.addMethod(_echoMethod, (req, _) async => req);
    final privateAddr = await privateServer.listen();
    addTearDown(
      () => privateServer.shutdown(gracePeriod: const Duration(seconds: 2)),
    );

    for (final suffix in ['?list', '?studio', '']) {
      final req = await httpClient.getUrl(
        Uri.parse('${privateAddr.url}$suffix'),
      );
      final resp = await req.close();
      expect(resp.statusCode, equals(404));
      expect(
        resp.headers.value('content-type'),
        equals('text/plain; charset=utf-8'),
      );
      expect(await utf8.decodeStream(resp), equals('not found'));
    }

    // Normal RPC calls still succeed (HTTP/1.1 simple and HTTP/2 streaming client)
    final simpleClient = SimpleRpcClient(privateAddr.url);
    addTearDown(simpleClient.close);
    expect(
      await simpleClient.invokeRemote(_echoMethod, 'hello'),
      equals('hello'),
    );

    final streamingClient = StreamingRpcClient(privateAddr.url);
    addTearDown(streamingClient.close);
    expect(
      await streamingClient.invokeRemote(_echoMethod, 'world'),
      equals('world'),
    );
  });
}
