import 'package:skir_client/skir_client.dart' as skir;
import 'package:skir_dart_example/skirout/service.dart';
import 'package:skir_dart_example/skirout/user.dart';
import 'package:skir_dart_example/standalone_server.dart';
import 'package:skir_rpc/skir_rpc.dart';
import 'package:test/test.dart';

User _newUser(int userId, String name) => User(
  userId: userId,
  name: name,
  quote: '',
  pets: const [],
  subscriptionStatus: SubscriptionStatus.free,
);

void main() {
  test(
    'end-to-end RpcServer, StreamingRpcClient, and SimpleRpcClient',
    () async {
      final server = createUserRpcServer(quiet: true);
      final addr = await server.listen(port: 0, host: '127.0.0.1');

      final streamingClient = StreamingRpcClient(
        addr.url,
        defaultHeaders: Headers.of({'x-client-name': 'dart-test-h2'}),
        requestCompression: 'gzip',
        defaultTimeout: const Duration(seconds: 5),
      );

      final simpleClient = skir.SimpleRpcClient(
        addr.url,
        defaultHeaders: skir.Headers.of({'x-client-name': 'dart-test-simple'}),
        defaultTimeout: const Duration(seconds: 5),
      );

      try {
        // 1. Health check
        final health = await streamingClient.checkHealth('users');
        expect(health, equals(ServingStatus.serving));

        // 2. Unary RPCs + response headers & trailers via StreamingRpcClient
        String? handledBy;
        String? totalUsers;
        await streamingClient.invokeRemote(
          addUserMethod,
          AddUserRequest(user: tarzan),
          options: CallOptions(
            onHeaders: (h) => handledBy = h.getFirst('x-handled-by'),
            onTrailers: (t) => totalUsers = t.getFirst('x-total-users'),
          ),
        );
        expect(handledBy, equals('rpc-server'));
        expect(totalUsers, equals('1'));

        final fetched = await streamingClient.invokeRemote(
          getUserMethod,
          GetUserRequest(userId: tarzan.userId),
        );
        expect(fetched.user?.name, equals('Tarzan'));

        // 3. SimpleRpcClient calling the same RpcServer over HTTP/1.1
        await simpleClient.invokeRemote(
          addUserMethod,
          AddUserRequest(user: _newUser(7, 'Jane')),
        );
        final fromSimple = await simpleClient.invokeRemote(
          getUserMethod,
          GetUserRequest(userId: 7),
        );
        expect(fromSimple.user?.name, equals('Jane'));

        // 4. Structured RpcError detail on empty user name
        RpcError? caught;
        try {
          await streamingClient.invokeRemote(
            addUserMethod,
            AddUserRequest(user: _newUser(9, '')),
          );
        } on RpcError catch (err) {
          caught = err;
        }
        expect(caught, isNotNull);
        expect(caught!.code, equals(RpcErrorCode.invalidArgument));
        expect(caught.detail, isNotEmpty);
        final detail = InvalidUserDetail.serializer.fromJsonCode(caught.detail);
        expect(detail.field, equals('name'));

        // 5. Request-streaming RPC (BatchAddUsers)
        final summary1 = await streamingClient.invokeRequestStreaming(
          batchAddUsersMethod,
          Stream.fromIterable([_newUser(20, 'Kala'), _newUser(21, 'Terk')]),
        );
        expect(summary1.addedCount, equals(2));
        expect(summary1.userIds, equals([20, 21]));

        final upload = streamingClient.openRequestStream(batchAddUsersMethod);
        await upload.write(_newUser(22, 'Kerchak'));
        await upload.end();
        final summary2 = await upload.response;
        expect(summary2.addedCount, equals(1));
        expect(summary2.userIds, equals([22]));

        // 6. Response-streaming RPC (WatchUsers)
        final watchCall = streamingClient.invokeResponseStreaming(
          watchUsersMethod,
          WatchUsersRequest(includeExisting: false),
        );
        await watchCall.headers;

        final addLiveFuture = streamingClient.invokeRemote(
          addUserMethod,
          AddUserRequest(user: _newUser(88, 'Tantor')),
        );

        String? streamedName;
        await for (final ev in watchCall) {
          streamedName = ev.user.name;
          watchCall.cancel('done');
          break;
        }
        await addLiveFuture;
        expect(streamedName, equals('Tantor'));

        // 7. Full-duplex bidirectional streaming RPC (SupportChat)
        final chat = streamingClient.openStream(supportChatMethod);
        final replies = <String>[];
        var sent = false;
        await for (final msg in chat) {
          replies.add(msg.text);
          if (!sent) {
            sent = true;
            await chat.write(ChatMessage(sender: 'tester', text: 'ping'));
          } else {
            await chat.end();
          }
        }
        expect(replies, hasLength(2));
        expect(replies[0], contains('Welcome dart-test-h2!'));
        expect(replies[1], contains('Echo to tester: "ping"'));
      } finally {
        simpleClient.close();
        await streamingClient.close();
        await server.shutdown(gracePeriod: const Duration(milliseconds: 200));
      }
    },
  );
}
