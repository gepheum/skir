import 'dart:async';

import 'package:skir_rpc/skir_rpc.dart';
import 'package:skir_dart_example/skirout/service.dart';
import 'package:skir_dart_example/skirout/user.dart';

/// Per-call auth context populated from request headers by `authExtractor`.
class AuthContext {
  final String callerName;
  const AuthContext(this.callerName);
}

/// Builds a configured SkirRPC [RpcServer] with unary and streaming handlers.
RpcServer<AuthContext> createUserRpcServer({bool quiet = false}) {
  final users = <int, User>{};
  final watchers = <void Function(UserAddedEvent)>{};

  void storeUser(User user) {
    if (user.name.trim().isEmpty) {
      throw RpcError(
        RpcErrorCode.invalidArgument,
        'User name must not be empty',
      ).withDetail(
        InvalidUserDetail.serializer,
        InvalidUserDetail(
          field: 'name',
          reason: 'name must not be empty',
        ),
      );
    }
    if (user.userId <= 0) {
      throw RpcError(
        RpcErrorCode.invalidArgument,
        'Invalid user_id: ${user.userId}',
      ).withDetail(
        InvalidUserDetail.serializer,
        InvalidUserDetail(
          field: 'user_id',
          reason: 'user_id must be a positive integer',
        ),
      );
    }

    users[user.userId] = user;
    final event = UserAddedEvent(
      user: user,
      addedAt: DateTime.now().toUtc(),
    );
    for (final notify in List.of(watchers)) {
      notify(event);
    }
  }

  final server = RpcServer<AuthContext>(
    basePath: '/myapi',
    responseCompression: 'gzip',
    authExtractor: (headers, _) {
      return AuthContext(headers.getFirst('x-client-name') ?? 'anonymous');
    },
  );

  // Unified interceptor wrapping both unary and streaming RPCs.
  if (!quiet) {
    server.use((call, next) async* {
      final sw = Stopwatch()..start();
      try {
        yield* next(call.requests);
      } finally {
        print(
          '${call.context.method.name} '
          "from '${call.context.auth.callerName}' "
          'finished in ${sw.elapsedMilliseconds}ms',
        );
      }
    });
  }

  // Report service-specific health (`checkHealth('users')`, `/myapi/healthz?service=users`).
  server.setHealthStatus('users', ServingStatus.serving);

  // 1. Unary: AddUser
  server.addMethod(addUserMethod, (req, ctx) async {
    storeUser(req.user);
    ctx.responseHeaders.set('x-handled-by', 'rpc-server');
    ctx.responseTrailers.set('x-total-users', '${users.length}');
    return AddUserResponse();
  });

  // 2. Unary: GetUser
  server.addMethod(getUserMethod, (req, ctx) async {
    ctx.responseHeaders.set('x-handled-by', 'rpc-server');
    return GetUserResponse(user: users[req.userId]);
  });

  // 3. Response-streaming (push-writer style): WatchUsers
  server.addResponseStreamingMethod(
    watchUsersMethod,
    usingStreamWriter<WatchUsersRequest, UserAddedEvent, AuthContext>((
      req,
      writer,
      ctx,
    ) async {
      ctx.responseHeaders.set('x-stream-mode', 'live');
      ctx.flushResponseHeaders();

      void onUserAdded(UserAddedEvent event) {
        if (!ctx.isCancelled) {
          unawaited(
            writer.write(event).catchError((_) {}),
          );
        }
      }

      watchers.add(onUserAdded);
      try {
        if (req.includeExisting) {
          for (final existing in List.of(users.values)) {
            await writer.write(
              UserAddedEvent(
                user: existing,
                addedAt: DateTime.now().toUtc(),
              ),
            );
          }
        }

        // Keep the stream open until the client cancels or disconnects.
        await ctx.cancellationToken.onCancel;
      } finally {
        watchers.remove(onUserAdded);
      }
    }),
  );

  // 4. Request-streaming: BatchAddUsers
  server.addRequestStreamingMethod(batchAddUsersMethod, (requests, ctx) async {
    final addedIds = <int>[];
    await for (final user in requests) {
      storeUser(user);
      addedIds.add(user.userId);
    }
    ctx.responseTrailers.set('x-total-users', '${users.length}');
    return BatchAddUsersSummary(
      addedCount: addedIds.length,
      userIds: addedIds,
    );
  });

  // 5. Full-duplex bidirectional streaming: SupportChat
  server.addBidiStreamingMethod(supportChatMethod, (messages, ctx) async* {
    yield ChatMessage(
      sender: 'bot',
      text: 'Welcome ${ctx.auth.callerName}! How can I help?',
    );
    await for (final incoming in messages) {
      final knownUsers = users.length;
      yield ChatMessage(
        sender: 'bot',
        text:
            'Echo to ${incoming.sender}: "${incoming.text}" '
            '(currently $knownUsers users stored)',
      );
    }
  });

  return server;
}
