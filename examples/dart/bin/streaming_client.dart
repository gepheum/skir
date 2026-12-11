// Dart HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir_rpc`).
//
// Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection:
//   1. Built-in health check (`checkHealth`)
//   2. Unary RPCs (`AddUser`, `GetUser`) with headers & trailers callbacks
//   3. Structured `RpcError` handling + typed `InvalidUserDetail` decoding
//   4. Request-streaming RPC (`BatchAddUsers`) via both `invokeRequestStreaming`
//      and `openRequestStream`
//   5. Real-time response-streaming RPC (`WatchUsers`) with cancellation
//   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `openStream`
//
// Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
//   dart run bin/standalone_server.dart
//
// Then run:
//   dart run bin/streaming_client.dart

import 'package:skir_rpc/skir_rpc.dart';
import 'package:skir_dart_example/skirout/service.dart';
import 'package:skir_dart_example/skirout/user.dart';

User _newUser(int userId, String name) => User(
  userId: userId,
  name: name,
  quote: '',
  pets: const [],
  subscriptionStatus: SubscriptionStatus.free,
);

Future<void> runStreamingClientDemo([
  String serviceUrl = 'http://127.0.0.1:8787/myapi',
]) async {
  final client = StreamingRpcClient(
    serviceUrl,
    defaultHeaders: Headers.of({'x-client-name': 'dart-h2-client'}),
    requestCompression: 'gzip',
    defaultTimeout: const Duration(seconds: 5),
  );

  try {
    // 1. Built-in health check
    final health = await client.checkHealth('users');
    print("1. Health status of 'users': ${health.name}");

    // 2. Unary RPCs with response headers & trailers
    var totalUsersTrailer = '?';
    await client.invokeRemote(
      addUserMethod,
      AddUserRequest(user: tarzan),
      options: CallOptions(
        onHeaders: (headers) {
          print(
            '2. AddUser handled by: ${headers.getFirst('x-handled-by') ?? '?'}',
          );
        },
        onTrailers: (trailers) {
          totalUsersTrailer = trailers.getFirst('x-total-users') ?? '?';
        },
      ),
    );
    final fetched = await client.invokeRemote(
      getUserMethod,
      GetUserRequest(userId: tarzan.userId),
    );
    print(
      '   Retrieved user: ${fetched.user?.name} '
      '(total users trailer: $totalUsersTrailer)',
    );

    // 3. Structured `RpcError` with JSON detail payload
    try {
      await client.invokeRemote(
        addUserMethod,
        AddUserRequest(user: _newUser(1, '')),
      );
    } on RpcError catch (err) {
      if (err.code == RpcErrorCode.invalidArgument) {
        final detail =
            err.detail.isNotEmpty
                ? InvalidUserDetail.serializer.fromJsonCode(err.detail)
                : null;
        print(
          '3. Caught expected ${err.code.code}: "${err.message}" -> '
          "detail: field='${detail?.field}', reason='${detail?.reason}'",
        );
      } else {
        rethrow;
      }
    }

    // 4. Request-streaming RPC (`BatchAddUsers`)
    // Option A: pass a Stream directly to `invokeRequestStreaming`
    final summary1 = await client.invokeRequestStreaming(
      batchAddUsersMethod,
      Stream.fromIterable([
        _newUser(10, 'Jane Porter'),
        _newUser(11, 'Professor Porter'),
      ]),
    );
    print(
      '4a. BatchAddUsers (stream): added ${summary1.addedCount} users '
      '(${summary1.userIds.join(', ')})',
    );

    // Option B: push messages imperatively with `openRequestStream`
    final upload = client.openRequestStream(batchAddUsersMethod);
    await upload.write(_newUser(12, 'Kala'));
    await upload.write(_newUser(13, 'Terk'));
    await upload.end();
    final summary2 = await upload.response;
    print(
      '4b. BatchAddUsers (openRequestStream): added ${summary2.addedCount} users '
      '(${summary2.userIds.join(', ')})',
    );

    // 5. Response-streaming RPC (`WatchUsers`)
    final watchCall = client.invokeResponseStreaming(
      watchUsersMethod,
      WatchUsersRequest(includeExisting: false),
    );
    await watchCall.headers;

    final insertFuture = client.invokeRemote(
      addUserMethod,
      AddUserRequest(user: _newUser(99, 'Tantor')),
    );

    await for (final event in watchCall) {
      print(
        '5. WatchUsers live event: user #${event.user.userId} '
        '(${event.user.name}) added at ${event.addedAt.toIso8601String()}',
      );
      watchCall.cancel('done watching');
      break;
    }

    await insertFuture;

    // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
    final chat = client.openStream(supportChatMethod);
    final outgoing = ['Hi there!', 'Are my users saved?'];
    var outIdx = 0;

    await for (final reply in chat) {
      print('6. SupportChat [${reply.sender}]: ${reply.text}');
      if (outIdx < outgoing.length) {
        await chat.write(
          ChatMessage(sender: 'alice', text: outgoing[outIdx++]),
        );
      } else {
        await chat.end();
      }
    }
  } finally {
    await client.close();
  }
}

Future<void> main() async {
  await runStreamingClientDemo();
}
