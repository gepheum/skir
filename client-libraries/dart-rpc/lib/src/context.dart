import 'dart:async';
import 'dart:io';

import 'package:skir_client/skir_client.dart';

/// A cooperative cancellation token that can be observed by RPC handlers and
/// outgoing client calls.
class CancellationToken {
  final Completer<void> _completer = Completer<void>();
  final List<void Function()> _listeners = <void Function()>[];
  bool _cancelled = false;
  String? _reason;

  /// Whether cancellation has been triggered.
  bool get isCancelled => _cancelled;

  /// Optional human-readable cancellation reason.
  String? get reason => _reason;

  /// A [Future] that completes when this token is cancelled.
  Future<void> get onCancel => _completer.future;

  /// Registers [listener] to be invoked when cancellation occurs.
  ///
  /// If already cancelled, [listener] is invoked immediately.
  /// Returns an unsubscribe callback.
  void Function() addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void _trigger([String? reason]) {
    if (_cancelled) return;
    _cancelled = true;
    _reason = reason;
    if (!_completer.isCompleted) {
      _completer.complete();
    }
    final snapshot = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in snapshot) {
      try {
        listener();
      } catch (_) {
        // Ignore listener errors during cancellation fan-out.
      }
    }
  }
}

/// Controller that owns and triggers a [CancellationToken].
class CancellationSource {
  final CancellationToken token = CancellationToken();

  /// Whether [cancel] has been called.
  bool get isCancelled => token.isCancelled;

  /// Triggers cancellation with an optional [reason].
  void cancel([String? reason]) {
    token._trigger(reason);
  }
}

/// Per-call context passed to `RpcServer` method handlers and interceptors.
///
/// Pass this context as `CallOptions(parentContext: ctx)` when making
/// downstream RPC calls with `StreamingRpcClient` to automatically propagate
/// both the remaining deadline budget and cooperative cancellation.
class ServerCallContext<AuthMeta> {
  /// The method descriptor being invoked.
  final AnyMethod<dynamic, dynamic> method;

  /// Authentication metadata returned by the server's `authExtractor`.
  final AuthMeta auth;

  /// Immutable incoming request headers.
  final Headers requestHeaders;

  /// Mutable response headers sent when the response starts (or immediately
  /// when [flushResponseHeaders] is called).
  final HeadersBuilder responseHeaders;

  /// Mutable trailing headers delivered in the terminal `0x02` End-Of-Stream
  /// envelope when the call completes.
  final HeadersBuilder responseTrailers;

  /// Optional deadline for this call (derived from `skir-timeout`).
  final DateTime? deadline;

  /// Verified peer TLS certificate when mTLS is enabled, or `null`.
  final X509Certificate? tlsPeerCertificate;

  /// Remote peer IP address, if available.
  final String? remoteAddress;

  /// Cooperative cancellation token triggered on client disconnect, HTTP/2
  /// `RST_STREAM`, or deadline expiry.
  final CancellationToken cancellationToken;

  final void Function() _flushHeadersCallback;

  ServerCallContext({
    required this.method,
    required this.auth,
    required this.requestHeaders,
    required this.cancellationToken,
    required void Function() flushHeadersCallback,
    HeadersBuilder? responseHeaders,
    HeadersBuilder? responseTrailers,
    this.deadline,
    this.tlsPeerCertificate,
    this.remoteAddress,
  }) : responseHeaders = responseHeaders ?? HeadersBuilder(),
       responseTrailers = responseTrailers ?? HeadersBuilder(),
       _flushHeadersCallback = flushHeadersCallback;

  /// Deadline as milliseconds since Unix epoch, or `null` if unset.
  int? get deadlineEpochMs => deadline?.millisecondsSinceEpoch;

  /// Remaining time before [deadline], or `null` if no deadline is set.
  Duration? get remainingTime {
    final dl = deadline;
    if (dl == null) return null;
    final diff = dl.difference(DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }

  /// Whether this call has been cancelled (by client disconnect, `RST_STREAM`,
  /// or deadline expiry).
  bool get isCancelled => cancellationToken.isCancelled;

  /// A [Future] that completes when this call is cancelled.
  Future<void> get onCancel => cancellationToken.onCancel;

  /// Flushes [responseHeaders] immediately to the client before the first
  /// response message is written.
  void flushResponseHeaders() => _flushHeadersCallback();
}

/// Imperative push-based writer for streaming RPC responses, used with
/// [usingStreamWriter].
class StreamWriter<T> {
  final StreamController<T> _controller;

  StreamWriter._(this._controller);

  /// Whether the underlying stream has been closed or cancelled.
  bool get isClosed => _controller.isClosed;

  /// Writes [message] to the response stream.
  Future<void> write(T message) async {
    if (_controller.isClosed) {
      throw RpcError(RpcErrorCode.cancelled, 'Response stream is closed');
    }
    _controller.add(message);
  }
}

/// Adapts an imperative push-based response-streaming handler
/// `(Req, StreamWriter<Res>, ServerCallContext<AuthMeta>) -> Future<void>`
/// into a `Stream<Res> Function(Req, ServerCallContext<AuthMeta>)` suitable
/// for `RpcServer.addResponseStreamingMethod`.
///
/// Example:
/// ```dart
/// server.addResponseStreamingMethod(
///   watchUsersMethod,
///   usingStreamWriter((req, writer, ctx) async {
///     await writer.write(event1);
///     await writer.write(event2);
///   }),
/// );
/// ```
Stream<Res> Function(Req request, ServerCallContext<AuthMeta> ctx)
usingStreamWriter<Req, Res, AuthMeta>(
  Future<void> Function(
    Req request,
    StreamWriter<Res> writer,
    ServerCallContext<AuthMeta> ctx,
  )
  handler,
) {
  return (Req request, ServerCallContext<AuthMeta> ctx) {
    final controller = StreamController<Res>();
    final writer = StreamWriter<Res>._(controller);

    Future<void>(() async {
      try {
        await handler(request, writer, ctx);
      } catch (e, st) {
        if (!controller.isClosed) {
          controller.addError(e, st);
        }
      } finally {
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    });

    return controller.stream;
  };
}

/// Adapts an imperative push-based bidirectional-streaming handler
/// `(Stream<Req>, StreamWriter<Res>, ServerCallContext<AuthMeta>) -> Future<void>`
/// into a `Stream<Res> Function(Stream<Req>, ServerCallContext<AuthMeta>)`
/// suitable for `RpcServer.addBidiStreamingMethod`.
Stream<Res> Function(Stream<Req> requests, ServerCallContext<AuthMeta> ctx)
usingBidiStreamWriter<Req, Res, AuthMeta>(
  Future<void> Function(
    Stream<Req> requests,
    StreamWriter<Res> writer,
    ServerCallContext<AuthMeta> ctx,
  )
  handler,
) {
  return (Stream<Req> requests, ServerCallContext<AuthMeta> ctx) {
    final controller = StreamController<Res>();
    final writer = StreamWriter<Res>._(controller);

    Future<void>(() async {
      try {
        await handler(requests, writer, ctx);
      } catch (e, st) {
        if (!controller.isClosed) {
          controller.addError(e, st);
        }
      } finally {
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    });

    return controller.stream;
  };
}
