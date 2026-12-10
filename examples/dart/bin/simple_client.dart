// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir_client`).
//
// As an HTTP/1.1 SkirRPC client, `SimpleRpcClient` is compatible with BOTH:
//   - Embedded HTTP/1.1 services (`bin/start_service.dart`)
//   - Standalone HTTP/2 `RpcServer` (`bin/standalone_server.dart` from `skir_rpc`)
//
// For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
// headers, and typed `RpcError` details over streams, see `bin/streaming_client.dart`.
//
// Run with:
//   dart run bin/simple_client.dart

import 'package:skir_client/skir_client.dart' as skir;
import 'package:skir_dart_example/skirout/service.dart';
import 'package:skir_dart_example/skirout/user.dart';

Future<void> runSimpleClientDemo([
  String serviceUrl = 'http://127.0.0.1:8787/myapi',
]) async {
  final client = skir.SimpleRpcClient(
    serviceUrl,
    defaultHeaders: skir.Headers.of({'x-client-name': 'dart-simple-client'}),
    defaultTimeout: const Duration(seconds: 5),
  );

  try {
    print('Adding 2 users: John Doe and Tarzan');

    await client.invokeRemote(
      addUserMethod,
      AddUserRequest(
        user: User(
          userId: 42,
          name: 'John Doe',
          quote: 'Coffee is just a socially acceptable form of rage.',
          pets: const [],
          subscriptionStatus: SubscriptionStatus.free,
        ),
      ),
    );

    await client.invokeRemote(
      addUserMethod,
      AddUserRequest(user: tarzan),
    );

    print('Done');

    final foundUser = await client.invokeRemote(
      getUserMethod,
      GetUserRequest(userId: tarzan.userId),
    );

    print('Found user: ${foundUser.user}');
  } finally {
    client.close();
  }
}

Future<void> main() async {
  await runSimpleClientDemo();
}
