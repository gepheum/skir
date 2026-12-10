// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir_rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient`).
//
// Run with:
//   dart run bin/standalone_server.dart
//
// Then in another terminal try either:
//   dart run bin/streaming_client.dart  # `StreamingRpcClient` (HTTP/2, all 4 modes)
//   dart run bin/simple_client.dart     # `SimpleRpcClient` (HTTP/1.1 client)

import 'dart:async';
import 'dart:io';

import 'package:skir_dart_example/standalone_server.dart';

Future<void> main() async {
  final server = createUserRpcServer();
  final address = await server.listen(port: 8787, host: '127.0.0.1');
  print('SkirRPC standalone server listening at ${address.url}');
  print('  - Skir Studio:  ${address.url}?studio');
  print('  - Method list:  ${address.url}?list');
  print('  - Health probe: ${address.url}/healthz?service=users');

  final stop = Completer<void>();
  void onSignal(ProcessSignal _) {
    if (!stop.isCompleted) {
      stop.complete();
    }
  }

  final sigIntSub = ProcessSignal.sigint.watch().listen(onSignal);
  StreamSubscription<ProcessSignal>? sigTermSub;
  if (!Platform.isWindows) {
    sigTermSub = ProcessSignal.sigterm.watch().listen(onSignal);
  }

  await stop.future;
  await sigIntSub.cancel();
  await sigTermSub?.cancel();

  print('\nDraining active RPCs and shutting down...');
  await server.shutdown();
}
