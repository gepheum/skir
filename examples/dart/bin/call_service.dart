// Sends RPCs to a SkirRPC service.
// See start_service.dart for how to start one.
//
// Run:
//   dart run bin/call_service.dart

import 'package:skir_client/skir_client.dart' as skir;
import 'package:skir_dart_example/skirout/service.dart';
import 'package:skir_dart_example/skirout/user.dart';

void main() async {
  // Create a client pointing to the service's base URL.
  final client = skir.SimpleRpcClient('http://localhost:8787/myapi');

  print('');
  print('About to add 2 users: John Doe and Tarzan');

  // Call the 'addUserMethod' RPC.
  await client.invokeRemote(
    addUserMethod,
    AddUserRequest(
      user: User(
        userId: 42,
        name: 'John Doe',
        quote: '',
        pets: [],
        subscriptionStatus: SubscriptionStatus.unknown,
      ),
    ),
  );

  await client.invokeRemote(
    addUserMethod,
    AddUserRequest(user: tarzan),
    headers: skir.Headers.of({'X-Foo': 'hi'}),
  );

  print('Done');

  final foundUser = await client.invokeRemote(
    getUserMethod,
    GetUserRequest(userId: 123),
  );

  print('Found user: $foundUser');

  client.close();
}
