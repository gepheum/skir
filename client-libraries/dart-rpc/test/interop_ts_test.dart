import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:skir_client/skir_client.dart';
import 'package:skir_rpc/skir_rpc.dart';
import 'package:test/test.dart';

final _echoMethod = Method<String, String>(
  'Echo',
  1,
  Serializers.string,
  Serializers.string,
);

final _countMethod = ResponseStreamingMethod<int, int>(
  'Count',
  2,
  Serializers.int32,
  Serializers.int32,
);

final _sumMethod = RequestStreamingMethod<int, int>(
  'Sum',
  3,
  Serializers.int32,
  Serializers.int32,
);

final _chatMethod = BidiStreamingMethod<String, String>(
  'Chat',
  4,
  Serializers.string,
  Serializers.string,
);

final _failMethod = Method<String, String>(
  'Fail',
  5,
  Serializers.string,
  Serializers.string,
);

String _resolveRepoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    final tsRpcDist = File(
      '${dir.path}/client-libraries/typescript-rpc/dist/esm/index.js',
    );
    if (tsRpcDist.existsSync()) {
      return dir.path;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError(
        'Could not find client-libraries/typescript-rpc/dist/esm/index.js',
      );
    }
    dir = parent;
  }
}

void main() {
  final repoRoot = _resolveRepoRoot();
  final tsClientUrl =
      Uri.file(
        '$repoRoot/client-libraries/typescript/dist/esm/skir-client.js',
      ).toString();
  final tsRpcUrl =
      Uri.file(
        '$repoRoot/client-libraries/typescript-rpc/dist/esm/index.js',
      ).toString();
  final tsWebUrl =
      Uri.file(
        '$repoRoot/client-libraries/typescript-rpc/dist/esm/web-client.js',
      ).toString();

  group('Cross-language interop with TypeScript (skir-rpc)', () {
    test(
      'Dart StreamingRpcClient & SimpleRpcClient -> TypeScript RpcServer',
      () async {
        final serverScript = '''
import { primitiveSerializer, RpcError } from "$tsClientUrl";
import { RpcServer } from "$tsRpcUrl";

const Echo = {
  name: "Echo",
  number: 1,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  doc: "",
  requestStream: false,
  responseStream: false,
};
const Count = {
  name: "Count",
  number: 2,
  requestSerializer: primitiveSerializer("int32"),
  responseSerializer: primitiveSerializer("int32"),
  doc: "",
  requestStream: false,
  responseStream: true,
};
const Sum = {
  name: "Sum",
  number: 3,
  requestSerializer: primitiveSerializer("int32"),
  responseSerializer: primitiveSerializer("int32"),
  doc: "",
  requestStream: true,
  responseStream: false,
};
const Chat = {
  name: "Chat",
  number: 4,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  doc: "",
  requestStream: true,
  responseStream: true,
};
const Fail = {
  name: "Fail",
  number: 5,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  doc: "",
  requestStream: false,
  responseStream: false,
};

const server = new RpcServer({
  basePath: "/interop",
  responseCompression: "gzip",
  errorLogger: () => {},
});

server.addMethod(Echo, async (req, ctx) => {
  const caller = ctx.requestHeaders.get("x-caller") ?? "none";
  ctx.responseHeaders.set("x-from-ts", "yes");
  ctx.responseTrailers.append("x-ts-trailer", "alpha");
  ctx.responseTrailers.append("x-ts-trailer", "beta");
  return `ts(\${caller}):\${req}`;
});

server.addMethod(Count, async function* (n, ctx) {
  ctx.flushResponseHeaders();
  for (let i = 0; i < n; i++) {
    if (ctx.signal.aborted) break;
    yield i * 10;
  }
});

server.addMethod(Sum, async (reqs, ctx) => {
  let total = 0;
  for await (const x of reqs) total += x;
  ctx.responseTrailers.set("x-sum", String(total));
  return total;
});

server.addMethod(Chat, async function* (reqs) {
  for await (const msg of reqs) {
    if (msg === "BOOM") {
      throw new RpcError("aborted", "ts mid-stream boom")
        .withDetail(primitiveSerializer("string"), "ts-mid-detail");
    }
    yield `ts-reply:\${msg}`;
  }
});

server.addMethod(Fail, async (req) => {
  throw new RpcError("resource_exhausted", `ts quota: \${req}`, {
    headers: { "x-retry-ms": "250" },
  }).withDetail(primitiveSerializer("string"), `ts-detail:\${req}`);
});

const addr = await server.listen({ port: 0, host: "127.0.0.1" });
console.log("READY:" + addr.url);
''';

        final proc = await Process.start('node', [
          '--input-type=module',
          '-e',
          serverScript,
        ]);
        addTearDown(() async {
          proc.kill(ProcessSignal.sigterm);
          await proc.exitCode;
        });

        final urlCompleter = Completer<String>();
        final stderrBuf = StringBuffer();
        proc.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (line.startsWith('READY:') && !urlCompleter.isCompleted) {
                urlCompleter.complete(line.substring('READY:'.length).trim());
              }
            });
        proc.stderr.transform(utf8.decoder).listen(stderrBuf.write);

        final tsUrl = await urlCompleter.future.timeout(
          const Duration(seconds: 10),
          onTimeout:
              () =>
                  throw StateError(
                    'TS server did not start. stderr: $stderrBuf',
                  ),
        );

        final client = StreamingRpcClient(
          tsUrl,
          defaultHeaders: Headers.of({'x-caller': 'dart-client'}),
          requestCompression: 'gzip',
        );
        addTearDown(client.close);

        // 1. Unary + gzip + headers + trailers
        Headers? respHeaders;
        Headers? respTrailers;
        final big = 'hello-ts-' * 60;
        final unaryRes = await client.invokeRemote(
          _echoMethod,
          big,
          options: CallOptions(
            onHeaders: (h) => respHeaders = h,
            onTrailers: (t) => respTrailers = t,
          ),
        );
        expect(unaryRes, equals('ts(dart-client):$big'));
        expect(respHeaders?.getFirst('x-from-ts'), equals('yes'));
        expect(respHeaders?.getFirst('skir-encoding'), equals('gzip'));
        expect(respTrailers?.get('x-ts-trailer'), equals('alpha, beta'));

        // 2. Response streaming + early cancel
        final streamed =
            await client.invokeResponseStreaming(_countMethod, 4).toList();
        expect(streamed, equals([0, 10, 20, 30]));
        final early =
            await client
                .invokeResponseStreaming(_countMethod, 1000)
                .take(2)
                .toList();
        expect(early, equals([0, 10]));

        // 3. Request streaming
        final writable = client.openRequestStream(_sumMethod);
        await writable.write(5);
        await writable.write(7);
        await writable.write(8);
        await writable.end();
        expect(await writable.response, equals(20));
        expect((await writable.trailers).getFirst('x-sum'), equals('20'));

        // 4. Bidi streaming + mid-stream error with typed detail
        final duplex = client.openStream(_chatMethod);
        await duplex.write('ping');
        await duplex.write('BOOM');
        await duplex.end();
        final replies = <String>[];
        RpcError? midErr;
        try {
          await for (final r in duplex) {
            replies.add(r);
          }
        } on RpcError catch (e) {
          midErr = e;
        }
        expect(replies, equals(['ts-reply:ping']));
        expect(midErr?.code, equals(RpcErrorCode.aborted));
        expect(midErr?.getDetail(Serializers.string), equals('ts-mid-detail'));

        // 5. Typed RpcError details
        try {
          await client.invokeRemote(_failMethod, 'alice');
          fail('Expected RpcError');
        } on RpcError catch (e) {
          expect(e.code, equals(RpcErrorCode.resourceExhausted));
          expect(e.message, equals('ts quota: alice'));
          expect(e.headers.getFirst('x-retry-ms'), equals('250'));
          expect(e.getDetail(Serializers.string), equals('ts-detail:alice'));
        }

        // 6. Health check
        expect(await client.checkHealth(), equals(ServingStatus.serving));

        // 7. SimpleRpcClient -> TS RpcServer
        final simple = SimpleRpcClient(
          tsUrl,
          defaultHeaders: Headers.of({'x-caller': 'dart-simple'}),
        );
        addTearDown(simple.close);
        expect(
          await simple.invokeRemote(_echoMethod, 'hi'),
          equals('ts(dart-simple):hi'),
        );
      },
    );

    test(
      'TypeScript StreamingRpcClient, WebStreamingRpcClient & SimpleRpcClient -> Dart RpcServer',
      () async {
        final server = RpcServer.create(
          basePath: '/interop',
          responseCompression: 'gzip',
          errorLogger: (_) {},
        );

        server.addMethod(_echoMethod, (req, ctx) async {
          final caller = ctx.requestHeaders.getFirst('x-caller') ?? 'none';
          ctx.responseHeaders.set('x-from-dart', 'yes');
          ctx.responseTrailers.append('x-dart-trailer', 'one');
          ctx.responseTrailers.append('x-dart-trailer', 'two');
          return 'dart($caller):$req';
        });

        server.addResponseStreamingMethod(_countMethod, (n, ctx) async* {
          ctx.flushResponseHeaders();
          for (var i = 0; i < n; i++) {
            if (ctx.isCancelled) break;
            yield i * 10;
          }
        });

        server.addRequestStreamingMethod(_sumMethod, (reqs, ctx) async {
          var total = 0;
          await for (final x in reqs) {
            total += x;
          }
          ctx.responseTrailers.set('x-sum', '$total');
          return total;
        });

        server.addBidiStreamingMethod(_chatMethod, (reqs, ctx) async* {
          await for (final msg in reqs) {
            if (msg == 'BOOM') {
              throw RpcError(
                RpcErrorCode.aborted,
                'dart mid-stream boom',
              ).withDetail(Serializers.string, 'dart-mid-detail');
            }
            yield 'dart-reply:$msg';
          }
        });

        server.addMethod(_failMethod, (req, ctx) async {
          throw RpcError(
            RpcErrorCode.resourceExhausted,
            'dart quota: $req',
            headers: Headers.of({'x-retry-ms': '300'}),
          ).withDetail(Serializers.string, 'dart-detail:$req');
        });

        final addr = await server.listen();
        addTearDown(
          () => server.shutdown(gracePeriod: const Duration(seconds: 2)),
        );

        final clientScript = '''
import assert from "node:assert/strict";
import { primitiveSerializer, RpcError, SimpleRpcClient } from "$tsClientUrl";
import { StreamingRpcClient } from "$tsRpcUrl";
import { WebStreamingRpcClient } from "$tsWebUrl";

const targetUrl = ${jsonEncode(addr.url)};

const Echo = {
  name: "Echo",
  number: 1,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  doc: "",
  requestStream: false,
  responseStream: false,
};
const Count = {
  name: "Count",
  number: 2,
  requestSerializer: primitiveSerializer("int32"),
  responseSerializer: primitiveSerializer("int32"),
  doc: "",
  requestStream: false,
  responseStream: true,
};
const Sum = {
  name: "Sum",
  number: 3,
  requestSerializer: primitiveSerializer("int32"),
  responseSerializer: primitiveSerializer("int32"),
  doc: "",
  requestStream: true,
  responseStream: false,
};
const Chat = {
  name: "Chat",
  number: 4,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  doc: "",
  requestStream: true,
  responseStream: true,
};
const Fail = {
  name: "Fail",
  number: 5,
  requestSerializer: primitiveSerializer("string"),
  responseSerializer: primitiveSerializer("string"),
  doc: "",
  requestStream: false,
  responseStream: false,
};

// 1. StreamingRpcClient (HTTP/2 h2c)
const client = new StreamingRpcClient(targetUrl, {
  headers: { "x-caller": "ts-h2" },
  requestCompression: "gzip",
});

let respHeaders;
let respTrailers;
const big = "hello-dart-".repeat(60);
const unaryRes = await client.invokeRemote(Echo, big, {
  onHeaders: (h) => { respHeaders = h; },
  onTrailers: (t) => { respTrailers = t; },
});
assert.equal(unaryRes, `dart(ts-h2):\${big}`);
assert.equal(respHeaders.get("x-from-dart"), "yes");
assert.equal(respTrailers.get("x-dart-trailer"), "one, two");

// Response streaming
const counts = [];
for await (const n of client.invokeRemote(Count, 4)) {
  counts.push(n);
}
assert.deepEqual(counts, [0, 10, 20, 30]);

// Request streaming
const sum = await client.invokeRemote(Sum, [10, 20, 30]);
assert.equal(sum, 60);

// Bidi streaming + mid-stream error
const duplex = client.openStream(Chat);
await duplex.write("hello");
await duplex.write("BOOM");
duplex.end();
const replies = [];
let midErr;
try {
  for await (const r of duplex) replies.push(r);
} catch (e) {
  midErr = e;
}
assert.deepEqual(replies, ["dart-reply:hello"]);
assert.ok(midErr instanceof RpcError);
assert.equal(midErr.code, "aborted");
assert.equal(midErr.getDetail(primitiveSerializer("string")), "dart-mid-detail");

// Typed error detail
let failErr;
try {
  await client.invokeRemote(Fail, "bob");
} catch (e) {
  failErr = e;
}
assert.ok(failErr instanceof RpcError);
assert.equal(failErr.code, "resource_exhausted");
assert.equal(failErr.message, "dart quota: bob");
assert.equal(failErr.headers.get("x-retry-ms"), "300");
assert.equal(failErr.getDetail(primitiveSerializer("string")), "dart-detail:bob");

// Health check
const health = await client.checkHealth("");
assert.equal(health, "SERVING");
await client.close();

// 2. WebStreamingRpcClient (HTTP/1.1 chunked application/skir)
const webClient = new WebStreamingRpcClient(targetUrl, {
  headers: { "x-caller": "ts-web" },
  requestCompression: "gzip",
});
const webUnary = await webClient.invokeRemote(Echo, big);
assert.equal(webUnary, `dart(ts-web):\${big}`);

const webCounts = [];
for await (const n of webClient.invokeRemote(Count, 3)) {
  webCounts.push(n);
}
assert.deepEqual(webCounts, [0, 10, 20]);

let webFailErr;
try {
  await webClient.invokeRemote(Fail, "web-bob");
} catch (e) {
  webFailErr = e;
}
assert.ok(webFailErr instanceof RpcError);
assert.equal(webFailErr.code, "resource_exhausted");
assert.equal(webFailErr.getDetail(primitiveSerializer("string")), "dart-detail:web-bob");

// 3. SimpleRpcClient (HTTP/1.1 POST & GET)
const simpleClient = new SimpleRpcClient(targetUrl, {
  headers: { "x-caller": "ts-simple" },
});
assert.equal(await simpleClient.invokeRemote(Echo, "post-hi"), "dart(ts-simple):post-hi");
assert.equal(
  await simpleClient.invokeRemote(Echo, "get-hi", { httpMethod: "GET" }),
  "dart(ts-simple):get-hi",
);

console.log("INTEROP_OK");
''';

        final result = await Process.run('node', [
          '--input-type=module',
          '-e',
          clientScript,
        ]);
        expect(
          result.exitCode,
          equals(0),
          reason:
              'Node interop client failed:\nstdout: ${result.stdout}\nstderr: ${result.stderr}',
        );
        expect(result.stdout.toString().trim(), contains('INTEROP_OK'));
      },
    );
  });
}
