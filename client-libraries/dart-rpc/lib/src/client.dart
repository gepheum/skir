import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http2/transport.dart';
import 'package:skir_client/skir_client.dart';

import 'compression.dart';
import 'context.dart';
import 'health.dart';
import 'options.dart';
import 'protocol.dart';

/// Handle for a response-streaming RPC call.
///
/// Implements [Stream<Res>] so you can iterate with `await for`, `.toList()`,
/// `.take(n)`, `.first`, etc. Breaking out of the loop or cancelling the
/// subscription automatically sends an HTTP/2 `RST_STREAM(CANCEL)` to the
/// server.
class ServerStreamingCall<Res> extends StreamView<Res> {
  /// Completes with the initial response headers from the server.
  final Future<Headers> headers;

  /// Completes with the trailing headers from the terminal `0x02` envelope.
  final Future<Headers> trailers;

  final void Function([String? reason]) _cancelFn;

  ServerStreamingCall._({
    required Stream<Res> stream,
    required this.headers,
    required this.trailers,
    required void Function([String? reason]) cancelFn,
  }) : _cancelFn = cancelFn,
       super(stream);

  /// Cancels the stream and sends HTTP/2 `RST_STREAM(CANCEL)` to the server.
  void cancel([String? reason]) => _cancelFn(reason);
}

/// Handle for an imperative push-based request-streaming RPC call returned by
/// [StreamingRpcClient.openRequestStream].
class ClientWritableCall<Req, Res> {
  final Future<void> Function(Req message) _writeFn;
  final Future<void> Function() _endFn;
  final void Function([String? reason]) _cancelFn;

  /// Completes with the server's single response after [end] is called.
  final Future<Res> response;

  /// Completes with the initial response headers from the server.
  final Future<Headers> headers;

  /// Completes with the trailing headers from the terminal `0x02` envelope.
  final Future<Headers> trailers;

  ClientWritableCall._({
    required Future<void> Function(Req message) writeFn,
    required Future<void> Function() endFn,
    required void Function([String? reason]) cancelFn,
    required this.response,
    required this.headers,
    required this.trailers,
  }) : _writeFn = writeFn,
       _endFn = endFn,
       _cancelFn = cancelFn;

  /// Writes a request message to the stream.
  Future<void> write(Req message) => _writeFn(message);

  /// Signals half-close (no more request messages will be sent).
  Future<void> end() => _endFn();

  /// Cancels the call and sends HTTP/2 `RST_STREAM(CANCEL)` to the server.
  void cancel([String? reason]) => _cancelFn(reason);
}

/// Handle for a full-duplex bidirectional-streaming RPC call returned by
/// [StreamingRpcClient.openStream] / [StreamingRpcClient.openBidiStream].
///
/// Implements [Stream<Res>] for receiving server messages while exposing
/// [write] and [end] for sending client messages concurrently.
class BidiDuplexCall<Req, Res> extends StreamView<Res> {
  final Future<void> Function(Req message) _writeFn;
  final Future<void> Function() _endFn;
  final void Function([String? reason]) _cancelFn;

  /// Completes with the initial response headers from the server.
  final Future<Headers> headers;

  /// Completes with the trailing headers from the terminal `0x02` envelope.
  final Future<Headers> trailers;

  BidiDuplexCall._({
    required Stream<Res> stream,
    required Future<void> Function(Req message) writeFn,
    required Future<void> Function() endFn,
    required void Function([String? reason]) cancelFn,
    required this.headers,
    required this.trailers,
  }) : _writeFn = writeFn,
       _endFn = endFn,
       _cancelFn = cancelFn,
       super(stream);

  /// Writes a request message to the stream.
  Future<void> write(Req message) => _writeFn(message);

  /// Signals half-close (no more request messages will be sent).
  Future<void> end() => _endFn();

  /// Cancels the stream and sends HTTP/2 `RST_STREAM(CANCEL)` to the server.
  void cancel([String? reason]) => _cancelFn(reason);
}

/// Full-duplex multiplexed HTTP/2 SkirRPC client (`h2` TLS & cleartext `h2c`).
///
/// Supports all four SkirRPC cardinalities:
/// - Unary: [invokeRemote]
/// - Response-streaming: [invokeResponseStreaming]
/// - Request-streaming: [invokeRequestStreaming] and [openRequestStream]
/// - Bidirectional-streaming: [openStream] / [openBidiStream]
///
/// Features HTTP/2 connection pooling with `SETTINGS_MAX_CONCURRENT_STREAMS`
/// session scaling, static multi-endpoint pools and dynamic `dns:///` /
/// `dns+https:///` service discovery, `roundRobin` & `pickFirst` load
/// balancing, `waitForReady`, `PING` keepalives, opt-in unary [RetryPolicy],
/// per-message compression (`gzip`, `deflate`, custom codecs), TLS/mTLS,
/// client interceptors, and cascading `parentContext` deadlines & cancellation.
class StreamingRpcClient {
  final _TargetConfig _targetConfig;
  final Headers _defaultHeaders;
  final Duration? _defaultTimeout;
  final String _requestCompression;
  final int _minCompressionBytes;
  final CodecRegistry _codecs;
  final int _maxReceiveMessageBytes;
  final int _maxSendMessageBytes;
  final bool _keepUnrecognizedValues;
  final LoadBalancingPolicy _loadBalancingPolicy;
  final int _maxSessionsPerEndpoint;
  final bool _waitForReady;
  final Duration? _keepaliveInterval;
  final Duration _keepaliveTimeout;
  final RetryPolicy? _retryPolicy;
  final TlsClientOptions? _tls;
  final DnsResolver _dnsResolver;
  final Duration _dnsRefreshInterval;

  final List<ClientInterceptor> _interceptors = <ClientInterceptor>[];
  final Map<String, _EndpointPool> _endpointPools = <String, _EndpointPool>{};
  List<String> _activeEndpointKeys = <String>[];
  int _roundRobinIndex = 0;
  Timer? _dnsTimer;
  Future<void>? _initialDnsFuture;
  bool _closed = false;
  final Random _random = Random();

  /// Creates a [StreamingRpcClient] targeting a single URL or DNS URI:
  /// - `'http://host:port/basePath'` (cleartext `h2c`)
  /// - `'https://host:port/basePath'` (TLS `h2`)
  /// - `'dns:///host:port/basePath'` (cleartext `h2c` with DNS LB)
  /// - `'dns+https:///host:port/basePath'` or `'dnss:///host:port/basePath'`
  ///   (TLS `h2` with DNS LB)
  ///
  /// [keepUnrecognizedValues] controls whether to keep unrecognized values when
  /// deserializing responses. Defaults to `true`.
  StreamingRpcClient(
    String target, {
    Headers? defaultHeaders,
    Duration? defaultTimeout,
    String requestCompression = 'identity',
    int minCompressionBytes = defaultMinCompressionBytes,
    Iterable<CompressionCodec>? compressionCodecs,
    int maxReceiveMessageBytes = defaultMaxMessageBytes,
    int maxSendMessageBytes = defaultMaxMessageBytes,
    bool keepUnrecognizedValues = true,
    LoadBalancingPolicy loadBalancingPolicy = LoadBalancingPolicy.roundRobin,
    int maxSessionsPerEndpoint = 4,
    bool waitForReady = false,
    Duration? keepaliveInterval,
    Duration keepaliveTimeout = const Duration(seconds: 5),
    RetryPolicy? retryPolicy,
    TlsClientOptions? tls,
    DnsResolver? dnsResolver,
    Duration dnsRefreshInterval = const Duration(seconds: 30),
  }) : this._internal(
         _parseTargetConfig(<String>[target]),
         defaultHeaders: defaultHeaders,
         defaultTimeout: defaultTimeout,
         requestCompression: requestCompression,
         minCompressionBytes: minCompressionBytes,
         compressionCodecs: compressionCodecs,
         maxReceiveMessageBytes: maxReceiveMessageBytes,
         maxSendMessageBytes: maxSendMessageBytes,
         keepUnrecognizedValues: keepUnrecognizedValues,
         loadBalancingPolicy: loadBalancingPolicy,
         maxSessionsPerEndpoint: maxSessionsPerEndpoint,
         waitForReady: waitForReady,
         keepaliveInterval: keepaliveInterval,
         keepaliveTimeout: keepaliveTimeout,
         retryPolicy: retryPolicy,
         tls: tls,
         dnsResolver: dnsResolver,
         dnsRefreshInterval: dnsRefreshInterval,
       );

  /// Creates a [StreamingRpcClient] load-balancing across a static list of
  /// endpoint URLs.
  StreamingRpcClient.multi(
    List<String> targets, {
    Headers? defaultHeaders,
    Duration? defaultTimeout,
    String requestCompression = 'identity',
    int minCompressionBytes = defaultMinCompressionBytes,
    Iterable<CompressionCodec>? compressionCodecs,
    int maxReceiveMessageBytes = defaultMaxMessageBytes,
    int maxSendMessageBytes = defaultMaxMessageBytes,
    bool keepUnrecognizedValues = true,
    LoadBalancingPolicy loadBalancingPolicy = LoadBalancingPolicy.roundRobin,
    int maxSessionsPerEndpoint = 4,
    bool waitForReady = false,
    Duration? keepaliveInterval,
    Duration keepaliveTimeout = const Duration(seconds: 5),
    RetryPolicy? retryPolicy,
    TlsClientOptions? tls,
    DnsResolver? dnsResolver,
    Duration dnsRefreshInterval = const Duration(seconds: 30),
  }) : this._internal(
         _parseTargetConfig(targets),
         defaultHeaders: defaultHeaders,
         defaultTimeout: defaultTimeout,
         requestCompression: requestCompression,
         minCompressionBytes: minCompressionBytes,
         compressionCodecs: compressionCodecs,
         maxReceiveMessageBytes: maxReceiveMessageBytes,
         maxSendMessageBytes: maxSendMessageBytes,
         keepUnrecognizedValues: keepUnrecognizedValues,
         loadBalancingPolicy: loadBalancingPolicy,
         maxSessionsPerEndpoint: maxSessionsPerEndpoint,
         waitForReady: waitForReady,
         keepaliveInterval: keepaliveInterval,
         keepaliveTimeout: keepaliveTimeout,
         retryPolicy: retryPolicy,
         tls: tls,
         dnsResolver: dnsResolver,
         dnsRefreshInterval: dnsRefreshInterval,
       );

  StreamingRpcClient._internal(
    this._targetConfig, {
    Headers? defaultHeaders,
    Duration? defaultTimeout,
    required String requestCompression,
    required int minCompressionBytes,
    Iterable<CompressionCodec>? compressionCodecs,
    required int maxReceiveMessageBytes,
    required int maxSendMessageBytes,
    required bool keepUnrecognizedValues,
    required LoadBalancingPolicy loadBalancingPolicy,
    required int maxSessionsPerEndpoint,
    required bool waitForReady,
    Duration? keepaliveInterval,
    required Duration keepaliveTimeout,
    RetryPolicy? retryPolicy,
    TlsClientOptions? tls,
    DnsResolver? dnsResolver,
    required Duration dnsRefreshInterval,
  }) : _defaultHeaders = defaultHeaders ?? Headers.empty,
       _defaultTimeout = defaultTimeout,
       _requestCompression = requestCompression,
       _minCompressionBytes = minCompressionBytes,
       _codecs = CodecRegistry(compressionCodecs),
       _maxReceiveMessageBytes = maxReceiveMessageBytes,
       _maxSendMessageBytes = maxSendMessageBytes,
       _keepUnrecognizedValues = keepUnrecognizedValues,
       _loadBalancingPolicy = loadBalancingPolicy,
       _maxSessionsPerEndpoint =
           maxSessionsPerEndpoint < 1 ? 1 : maxSessionsPerEndpoint,
       _waitForReady = waitForReady,
       _keepaliveInterval = keepaliveInterval,
       _keepaliveTimeout = keepaliveTimeout,
       _retryPolicy = retryPolicy,
       _tls = tls,
       _dnsResolver = dnsResolver ?? InternetAddress.lookup,
       _dnsRefreshInterval = dnsRefreshInterval {
    if (_targetConfig.isDns) {
      _startDnsRefresh();
    } else {
      for (final ep in _targetConfig.staticEndpoints) {
        _endpointPools[ep.key] = _EndpointPool(ep);
        _activeEndpointKeys.add(ep.key);
      }
    }
  }

  /// Registers a client-side interceptor applied in registration order.
  StreamingRpcClient use(ClientInterceptor interceptor) {
    _interceptors.add(interceptor);
    return this;
  }

  /// Pre-warms DNS resolution and opens an HTTP/2 connection to each endpoint.
  Future<void> connect() async {
    _ensureOpen();
    if (_targetConfig.isDns) {
      await _refreshDns();
    }
    final keys = List<String>.of(_activeEndpointKeys);
    if (keys.isEmpty) {
      throw RpcError(RpcErrorCode.unavailable, 'No endpoints available');
    }
    await Future.wait(
      keys.map((key) async {
        final pool = _endpointPools[key];
        if (pool != null) {
          await _acquireSessionForPool(pool);
        }
      }),
    );
  }

  /// Invokes a unary RPC method.
  Future<Res> invokeRemote<Req, Res>(
    Method<Req, Res> method,
    Req request, {
    CallOptions? options,
  }) async {
    _ensureOpen();
    final opts = options ?? const CallOptions();
    final policy = opts.retryPolicy ?? _retryPolicy;
    final maxAttempts =
        (policy != null && policy.maxAttempts > 1) ? policy.maxAttempts : 1;

    final deadline = _computeEffectiveDeadline(opts);
    final cancelSource = _linkCancellation(opts);

    var attempt = 0;
    while (true) {
      attempt++;
      if (cancelSource.isCancelled) {
        throw RpcError(
          RpcErrorCode.cancelled,
          cancelSource.token.reason ?? 'Call cancelled',
        );
      }
      if (deadline != null && !DateTime.now().isBefore(deadline)) {
        throw RpcError(RpcErrorCode.deadlineExceeded, 'Deadline exceeded');
      }

      try {
        final stream = _executeWithInterceptors(
          method: method,
          requests: Stream<dynamic>.value(request),
          options: opts,
          deadline: deadline,
          cancelSource: cancelSource,
        );
        final results = await stream.toList();
        if (results.isEmpty) {
          throw RpcError(
            RpcErrorCode.internal,
            'Server closed stream without returning a response',
          );
        }
        return results.first as Res;
      } on RpcError catch (e) {
        final canRetry =
            policy != null &&
            attempt < maxAttempts &&
            policy.retryableCodes.contains(e.code) &&
            !cancelSource.isCancelled;
        if (!canRetry) rethrow;

        final delay = _computeBackoff(policy, attempt);
        if (deadline != null && DateTime.now().add(delay).isAfter(deadline)) {
          rethrow;
        }
        await _sleepOrCancel(delay, cancelSource.token);
      }
    }
  }

  /// Invokes a response-streaming (server-streaming) RPC method.
  ServerStreamingCall<Res> invokeResponseStreaming<Req, Res>(
    ResponseStreamingMethod<Req, Res> method,
    Req request, {
    CallOptions? options,
  }) {
    _ensureOpen();
    final opts = options ?? const CallOptions();
    final deadline = _computeEffectiveDeadline(opts);
    final cancelSource = _linkCancellation(opts);
    final headersCompleter = Completer<Headers>();
    final trailersCompleter = Completer<Headers>();

    final wrappedOpts = opts.copyWith(
      onHeaders: (h) {
        if (!headersCompleter.isCompleted) headersCompleter.complete(h);
        opts.onHeaders?.call(h);
      },
      onTrailers: (t) {
        if (!trailersCompleter.isCompleted) trailersCompleter.complete(t);
        opts.onTrailers?.call(t);
      },
    );

    final rawStream = _executeWithInterceptors(
      method: method,
      requests: Stream<dynamic>.value(request),
      options: wrappedOpts,
      deadline: deadline,
      cancelSource: cancelSource,
    );

    final outController = StreamController<Res>(
      onCancel: () {
        cancelSource.cancel('Consumer cancelled response stream');
      },
    );

    rawStream.listen(
      (dynamic item) {
        if (!outController.isClosed) {
          outController.add(item as Res);
        }
      },
      onError: (Object err, StackTrace st) {
        if (!headersCompleter.isCompleted) {
          headersCompleter.complete(Headers.empty);
        }
        if (!trailersCompleter.isCompleted) {
          trailersCompleter.complete(
            err is RpcError ? err.headers : Headers.empty,
          );
        }
        if (!outController.isClosed) {
          outController.addError(err, st);
          outController.close();
        }
      },
      onDone: () {
        if (!headersCompleter.isCompleted) {
          headersCompleter.complete(Headers.empty);
        }
        if (!trailersCompleter.isCompleted) {
          trailersCompleter.complete(Headers.empty);
        }
        if (!outController.isClosed) {
          outController.close();
        }
      },
    );

    return ServerStreamingCall<Res>._(
      stream: outController.stream,
      headers: headersCompleter.future,
      trailers: trailersCompleter.future,
      cancelFn: ([String? reason]) {
        cancelSource.cancel(reason ?? 'Cancelled by caller');
        if (!outController.isClosed) {
          outController.close();
        }
      },
    );
  }

  /// Invokes a request-streaming (client-streaming) RPC method from a
  /// [Stream] of requests.
  Future<Res> invokeRequestStreaming<Req, Res>(
    RequestStreamingMethod<Req, Res> method,
    Stream<Req> requests, {
    CallOptions? options,
  }) async {
    _ensureOpen();
    final opts = options ?? const CallOptions();
    final deadline = _computeEffectiveDeadline(opts);
    final cancelSource = _linkCancellation(opts);

    final stream = _executeWithInterceptors(
      method: method,
      requests: requests.cast<dynamic>(),
      options: opts,
      deadline: deadline,
      cancelSource: cancelSource,
    );
    final results = await stream.toList();
    if (results.isEmpty) {
      throw RpcError(
        RpcErrorCode.internal,
        'Server closed stream without returning a response',
      );
    }
    return results.first as Res;
  }

  /// Opens an imperative push-based request-streaming call.
  ClientWritableCall<Req, Res> openRequestStream<Req, Res>(
    RequestStreamingMethod<Req, Res> method, {
    CallOptions? options,
  }) {
    _ensureOpen();
    final opts = options ?? const CallOptions();
    final deadline = _computeEffectiveDeadline(opts);
    final cancelSource = _linkCancellation(opts);
    final reqController = StreamController<dynamic>();
    final headersCompleter = Completer<Headers>();
    final trailersCompleter = Completer<Headers>();

    final wrappedOpts = opts.copyWith(
      onHeaders: (h) {
        if (!headersCompleter.isCompleted) headersCompleter.complete(h);
        opts.onHeaders?.call(h);
      },
      onTrailers: (t) {
        if (!trailersCompleter.isCompleted) trailersCompleter.complete(t);
        opts.onTrailers?.call(t);
      },
    );

    final resStream = _executeWithInterceptors(
      method: method,
      requests: reqController.stream,
      options: wrappedOpts,
      deadline: deadline,
      cancelSource: cancelSource,
    );

    final responseFuture = resStream.toList().then<Res>(
      (items) {
        if (!headersCompleter.isCompleted) {
          headersCompleter.complete(Headers.empty);
        }
        if (!trailersCompleter.isCompleted) {
          trailersCompleter.complete(Headers.empty);
        }
        if (items.isEmpty) {
          throw RpcError(
            RpcErrorCode.internal,
            'Server closed stream without returning a response',
          );
        }
        return items.first as Res;
      },
      onError: (Object err, StackTrace st) {
        if (!headersCompleter.isCompleted) {
          headersCompleter.complete(Headers.empty);
        }
        if (!trailersCompleter.isCompleted) {
          trailersCompleter.complete(
            err is RpcError ? err.headers : Headers.empty,
          );
        }
        Error.throwWithStackTrace(err, st);
      },
    );

    return ClientWritableCall<Req, Res>._(
      writeFn: (Req msg) async {
        if (reqController.isClosed) {
          throw RpcError(
            RpcErrorCode.failedPrecondition,
            'Stream already ended',
          );
        }
        reqController.add(msg);
      },
      endFn: () async {
        if (!reqController.isClosed) {
          await reqController.close();
        }
      },
      cancelFn: ([String? reason]) {
        cancelSource.cancel(reason ?? 'Cancelled by caller');
        if (!reqController.isClosed) {
          reqController.close();
        }
      },
      response: responseFuture,
      headers: headersCompleter.future,
      trailers: trailersCompleter.future,
    );
  }

  /// Opens a full-duplex bidirectional-streaming RPC call.
  BidiDuplexCall<Req, Res> openStream<Req, Res>(
    BidiStreamingMethod<Req, Res> method, {
    CallOptions? options,
  }) {
    _ensureOpen();
    final opts = options ?? const CallOptions();
    final deadline = _computeEffectiveDeadline(opts);
    final cancelSource = _linkCancellation(opts);
    final reqController = StreamController<dynamic>();
    final headersCompleter = Completer<Headers>();
    final trailersCompleter = Completer<Headers>();

    final wrappedOpts = opts.copyWith(
      onHeaders: (h) {
        if (!headersCompleter.isCompleted) headersCompleter.complete(h);
        opts.onHeaders?.call(h);
      },
      onTrailers: (t) {
        if (!trailersCompleter.isCompleted) trailersCompleter.complete(t);
        opts.onTrailers?.call(t);
      },
    );

    final rawStream = _executeWithInterceptors(
      method: method,
      requests: reqController.stream,
      options: wrappedOpts,
      deadline: deadline,
      cancelSource: cancelSource,
    );

    final outController = StreamController<Res>(
      onCancel: () {
        cancelSource.cancel('Consumer cancelled bidi stream');
        if (!reqController.isClosed) {
          reqController.close();
        }
      },
    );

    rawStream.listen(
      (dynamic item) {
        if (!outController.isClosed) {
          outController.add(item as Res);
        }
      },
      onError: (Object err, StackTrace st) {
        if (!headersCompleter.isCompleted) {
          headersCompleter.complete(Headers.empty);
        }
        if (!trailersCompleter.isCompleted) {
          trailersCompleter.complete(
            err is RpcError ? err.headers : Headers.empty,
          );
        }
        if (!outController.isClosed) {
          outController.addError(err, st);
          outController.close();
        }
      },
      onDone: () {
        if (!headersCompleter.isCompleted) {
          headersCompleter.complete(Headers.empty);
        }
        if (!trailersCompleter.isCompleted) {
          trailersCompleter.complete(Headers.empty);
        }
        if (!outController.isClosed) {
          outController.close();
        }
      },
    );

    return BidiDuplexCall<Req, Res>._(
      stream: outController.stream,
      writeFn: (Req msg) async {
        if (reqController.isClosed) {
          throw RpcError(
            RpcErrorCode.failedPrecondition,
            'Stream already ended',
          );
        }
        reqController.add(msg);
      },
      endFn: () async {
        if (!reqController.isClosed) {
          await reqController.close();
        }
      },
      cancelFn: ([String? reason]) {
        cancelSource.cancel(reason ?? 'Cancelled by caller');
        if (!reqController.isClosed) {
          reqController.close();
        }
        if (!outController.isClosed) {
          outController.close();
        }
      },
      headers: headersCompleter.future,
      trailers: trailersCompleter.future,
    );
  }

  /// Alias for [openStream].
  BidiDuplexCall<Req, Res> openBidiStream<Req, Res>(
    BidiStreamingMethod<Req, Res> method, {
    CallOptions? options,
  }) => openStream(method, options: options);

  /// Queries the server's built-in unary health check (`skir.health.Check`).
  Future<ServingStatus> checkHealth([
    String service = '',
    CallOptions? options,
  ]) async {
    final wire = await invokeRemote(
      healthCheckMethod,
      service,
      options: options,
    );
    return ServingStatus.fromWireValue(wire);
  }

  /// Subscribes to the server's built-in streaming health watch
  /// (`skir.health.Watch`).
  ServerStreamingCall<ServingStatus> watchHealth([
    String service = '',
    CallOptions? options,
  ]) {
    final raw = invokeResponseStreaming(
      healthWatchMethod,
      service,
      options: options,
    );
    return ServerStreamingCall<ServingStatus>._(
      stream: raw.map(ServingStatus.fromWireValue),
      headers: raw.headers,
      trailers: raw.trailers,
      cancelFn: raw.cancel,
    );
  }

  /// Closes all pooled HTTP/2 connections and stops background timers.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _dnsTimer?.cancel();
    _dnsTimer = null;
    for (final pool in _endpointPools.values) {
      await pool.closeAll();
    }
    _endpointPools.clear();
    _activeEndpointKeys.clear();
  }

  Stream<dynamic> _executeWithInterceptors({
    required AnyMethod<dynamic, dynamic> method,
    required Stream<dynamic> requests,
    required CallOptions options,
    required DateTime? deadline,
    required CancellationSource cancelSource,
  }) {
    final initialHeaders =
        options.headers != null
            ? _defaultHeaders.overriddenWith(options.headers!)
            : _defaultHeaders;
    final initialCall = ClientInterceptCall(
      method: method,
      headers: initialHeaders,
      options: options,
    );

    Stream<dynamic> Function(ClientInterceptCall, Stream<dynamic>) chain =
        (ClientInterceptCall call, Stream<dynamic> reqs) => _executeTransport(
          call: call,
          requests: reqs,
          deadline: deadline,
          cancelSource: cancelSource,
        );

    for (var i = _interceptors.length - 1; i >= 0; i--) {
      final interceptor = _interceptors[i];
      final next = chain;
      chain =
          (ClientInterceptCall call, Stream<dynamic> reqs) =>
              interceptor(call, reqs, next);
    }

    return chain(initialCall, requests);
  }

  Stream<dynamic> _executeTransport({
    required ClientInterceptCall call,
    required Stream<dynamic> requests,
    required DateTime? deadline,
    required CancellationSource cancelSource,
  }) {
    final controller = StreamController<dynamic>();

    Future<void>(() async {
      Timer? deadlineTimer;
      void Function()? removeCancelListener;
      ClientTransportStream? h2Stream;
      _PooledSession? session;

      try {
        if (cancelSource.isCancelled) {
          throw RpcError(
            RpcErrorCode.cancelled,
            cancelSource.token.reason ?? 'Call cancelled',
          );
        }
        if (deadline != null) {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) {
            throw RpcError(RpcErrorCode.deadlineExceeded, 'Deadline exceeded');
          }
          deadlineTimer = Timer(remaining, () {
            cancelSource.cancel('Deadline exceeded');
          });
        }

        final reqCompressionName =
            call.options.requestCompression ?? _requestCompression;
        final reqCodec = _codecs.get(reqCompressionName);
        if (reqCodec == null) {
          throw RpcError(
            RpcErrorCode.invalidArgument,
            'Unknown requestCompression codec: $reqCompressionName',
          );
        }
        final minCompBytes =
            call.options.minCompressionBytes ?? _minCompressionBytes;
        final waitForReady = call.options.waitForReady ?? _waitForReady;

        session = await _pickSession(
          waitForReady: waitForReady,
          deadline: deadline,
          cancelToken: cancelSource.token,
        );

        if (cancelSource.isCancelled) {
          throw RpcError(
            deadline != null && !DateTime.now().isBefore(deadline)
                ? RpcErrorCode.deadlineExceeded
                : RpcErrorCode.cancelled,
            cancelSource.token.reason ?? 'Call cancelled',
          );
        }

        final ep = session.endpoint;
        final encodedName = Uri.encodeComponent(call.method.name);
        final path = '${ep.basePath}/$encodedName:${call.method.number}';

        final h2Headers = <Header>[
          Header.ascii(':method', 'POST'),
          Header.ascii(':scheme', ep.tls ? 'https' : 'http'),
          Header.ascii(':authority', ep.authority),
          Header.ascii(':path', path),
          Header.ascii('content-type', contentTypeSkir),
        ];

        final acceptEnc = _codecs.acceptEncodingHeader;
        if (acceptEnc.isNotEmpty) {
          h2Headers.add(Header.ascii(headerSkirAcceptEncoding, acceptEnc));
        }
        if (reqCodec.name != 'identity') {
          h2Headers.add(Header.ascii(headerSkirEncoding, reqCodec.name));
        }
        if (deadline != null) {
          final remaining = deadline.difference(DateTime.now());
          if (remaining <= Duration.zero) {
            throw RpcError(RpcErrorCode.deadlineExceeded, 'Deadline exceeded');
          }
          h2Headers.add(
            Header.ascii(headerSkirTimeout, formatSkirTimeout(remaining)),
          );
        }

        for (final entry in call.headers.entries) {
          final k = entry.key;
          if (k.startsWith(':') ||
              k == 'content-type' ||
              k == 'content-length' ||
              k == 'host' ||
              k == 'connection' ||
              k == 'transfer-encoding' ||
              k == headerSkirEncoding ||
              k == headerSkirAcceptEncoding ||
              k == headerSkirTimeout) {
            continue;
          }
          h2Headers.add(Header(utf8.encode(k), utf8.encode(entry.value)));
        }

        session.activeStreams++;
        h2Stream = session.connection.makeRequest(h2Headers, endStream: false);

        removeCancelListener = cancelSource.token.addListener(() {
          try {
            h2Stream?.terminate();
          } catch (_) {}
        });

        // Start sending request frames concurrently with receiving response frames
        // so full-duplex bidirectional streaming works without deadlocks.
        final sendFuture = Future<void>(() async {
          try {
            await for (final dynamic reqMsg in requests) {
              if (cancelSource.isCancelled) break;
              final jsonBytes = Uint8List.fromList(
                utf8.encode(call.method.requestSerializer.toJsonCode(reqMsg)),
              );
              if (jsonBytes.length > _maxSendMessageBytes) {
                throw RpcError(
                  RpcErrorCode.resourceExhausted,
                  'Request message of ${jsonBytes.length} bytes exceeds '
                  'maxSendMessageBytes ($_maxSendMessageBytes)',
                );
              }
              var flags = 0;
              var wireBytes = jsonBytes;
              if (reqCodec.name != 'identity' &&
                  jsonBytes.length >= minCompBytes) {
                wireBytes = reqCodec.compress(jsonBytes);
                flags |= frameFlagCompressed;
              }
              h2Stream!.sendData(
                encodeFrame(flags, wireBytes),
                endStream: false,
              );
            }
            if (!cancelSource.isCancelled) {
              h2Stream!.sendData(const <int>[], endStream: true);
            }
          } on RpcError {
            try {
              h2Stream?.terminate();
            } catch (_) {}
            rethrow;
          } catch (_) {
            // Stream may have been closed or reset by server.
          }
        });

        // Read response headers and frames
        var statusCode = 200;
        Headers responseHeaders = Headers.empty;
        CompressionCodec resCodec = identityCodec;
        var receivedHeaders = false;
        var receivedEos = false;
        final decoder = FrameDecoder(
          maxReceiveMessageBytes: _maxReceiveMessageBytes,
        );

        await for (final msg in h2Stream.incomingMessages) {
          if (msg is HeadersStreamMessage) {
            if (!receivedHeaders) {
              receivedHeaders = true;
              final hb = HeadersBuilder();
              for (final h in msg.headers) {
                final name = utf8.decode(h.name).toLowerCase();
                final value = utf8.decode(h.value);
                if (name == ':status') {
                  statusCode = int.tryParse(value) ?? 500;
                } else if (!name.startsWith(':')) {
                  hb.append(name, value);
                }
              }
              responseHeaders = hb.build();
              call.options.onHeaders?.call(responseHeaders);

              final encName =
                  responseHeaders
                      .getFirst(headerSkirEncoding)
                      ?.trim()
                      .toLowerCase();
              if (encName != null && encName.isNotEmpty) {
                final found = _codecs.get(encName);
                if (found == null) {
                  throw RpcError(
                    RpcErrorCode.unimplemented,
                    'Unsupported response skir-encoding: $encName',
                    headers: responseHeaders,
                  );
                }
                resCodec = found;
              }

              if (statusCode != 200) {
                throw _errorFromResponseHeaders(statusCode, responseHeaders);
              }
            }
          } else if (msg is DataStreamMessage) {
            if (msg.bytes.isNotEmpty) {
              final frames = decoder.addChunk(msg.bytes);
              for (final frame in frames) {
                final Uint8List payload;
                if (frame.isCompressed) {
                  if (resCodec.name == 'identity') {
                    throw RpcError(
                      RpcErrorCode.internal,
                      'Received compressed response frame without skir-encoding',
                      headers: responseHeaders,
                    );
                  }
                  payload = resCodec.decompress(
                    frame.payload,
                    _maxReceiveMessageBytes,
                  );
                } else {
                  payload = frame.payload;
                }

                if (frame.isEndStream) {
                  receivedEos = true;
                  final eos = EndOfStreamEnvelope.fromUtf8Bytes(payload);
                  call.options.onTrailers?.call(eos.trailers);
                  if (eos.code != 0) {
                    final errCode =
                        RpcErrorCode.fromWireNumber(eos.code) ??
                        RpcErrorCode.unknown;
                    throw RpcError(
                      errCode,
                      eos.message ?? errCode.code,
                      headers: eos.trailers,
                      details: eos.details,
                    );
                  }
                } else {
                  final dynamic decoded;
                  try {
                    decoded = call.method.responseSerializer.fromBytes(
                      payload,
                      keepUnrecognizedValues: _keepUnrecognizedValues,
                    );
                  } catch (e) {
                    throw RpcError(
                      RpcErrorCode.dataLoss,
                      'Failed to deserialize response message: $e',
                      headers: responseHeaders,
                      cause: e,
                    );
                  }
                  if (!controller.isClosed) {
                    controller.add(decoded);
                  }
                }
              }
            }
          }
        }

        // Await any send-side error (e.g. maxSendMessageBytes exceeded).
        await sendFuture;

        decoder.verifyEndOfStream();

        if (!receivedEos) {
          if (cancelSource.isCancelled) {
            throw RpcError(
              deadline != null && !DateTime.now().isBefore(deadline)
                  ? RpcErrorCode.deadlineExceeded
                  : RpcErrorCode.cancelled,
              cancelSource.token.reason ?? 'Call cancelled',
            );
          }
          if (statusCode != 200) {
            throw _errorFromResponseHeaders(statusCode, responseHeaders);
          }
          throw RpcError(
            RpcErrorCode.dataLoss,
            'Stream ended without End-Of-Stream status frame',
            headers: responseHeaders,
          );
        }
      } catch (e, st) {
        final RpcError rpcErr;
        if (e is RpcError) {
          rpcErr = e;
        } else if (cancelSource.isCancelled) {
          final isDeadline =
              deadline != null && !DateTime.now().isBefore(deadline);
          rpcErr = RpcError(
            isDeadline ? RpcErrorCode.deadlineExceeded : RpcErrorCode.cancelled,
            cancelSource.token.reason ??
                (isDeadline ? 'Deadline exceeded' : 'Call cancelled'),
            cause: e,
          );
        } else {
          rpcErr = RpcError(
            RpcErrorCode.unavailable,
            'Transport error: $e',
            cause: e,
          );
        }
        if (!controller.isClosed) {
          controller.addError(rpcErr, st);
        }
      } finally {
        deadlineTimer?.cancel();
        removeCancelListener?.call();
        if (session != null) {
          session.activeStreams--;
          if (session.activeStreams <= 0 && !session.isUsable) {
            session.close();
          }
        }
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    });

    return controller.stream;
  }

  Future<_PooledSession> _pickSession({
    required bool waitForReady,
    required DateTime? deadline,
    required CancellationToken cancelToken,
  }) async {
    var backoff = const Duration(milliseconds: 50);
    while (true) {
      if (cancelToken.isCancelled) {
        throw RpcError(
          RpcErrorCode.cancelled,
          cancelToken.reason ?? 'Call cancelled',
        );
      }
      if (deadline != null && !DateTime.now().isBefore(deadline)) {
        throw RpcError(RpcErrorCode.deadlineExceeded, 'Deadline exceeded');
      }

      if (_targetConfig.isDns && _activeEndpointKeys.isEmpty) {
        try {
          await (_initialDnsFuture ?? _refreshDns());
        } catch (e) {
          if (!waitForReady) {
            throw RpcError(
              RpcErrorCode.unavailable,
              'DNS resolution failed: $e',
              cause: e,
            );
          }
        }
      }

      final keys = List<String>.of(_activeEndpointKeys);
      if (keys.isNotEmpty) {
        final orderedKeys = _orderedEndpointKeys(keys);
        Object? lastError;
        for (final key in orderedKeys) {
          final pool = _endpointPools[key];
          if (pool == null) continue;
          try {
            return await _acquireSessionForPool(pool);
          } catch (e) {
            lastError = e;
          }
        }
        if (!waitForReady) {
          throw RpcError(
            RpcErrorCode.unavailable,
            'Failed to connect to any endpoint: $lastError',
            cause: lastError,
          );
        }
      } else if (!waitForReady) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'No endpoints resolved for target',
        );
      }

      // waitForReady backoff
      if (deadline != null && DateTime.now().add(backoff).isAfter(deadline)) {
        final rem = deadline.difference(DateTime.now());
        if (rem <= Duration.zero) {
          throw RpcError(RpcErrorCode.deadlineExceeded, 'Deadline exceeded');
        }
        await _sleepOrCancel(rem, cancelToken);
      } else {
        await _sleepOrCancel(backoff, cancelToken);
      }
      final nextMs = (backoff.inMilliseconds * 2).clamp(50, 1000);
      backoff = Duration(milliseconds: nextMs);
    }
  }

  List<String> _orderedEndpointKeys(List<String> keys) {
    if (keys.length <= 1) return keys;
    if (_loadBalancingPolicy == LoadBalancingPolicy.pickFirst) {
      return keys;
    }
    final start = _roundRobinIndex % keys.length;
    _roundRobinIndex = (_roundRobinIndex + 1) & 0x7FFFFFFF;
    return <String>[...keys.sublist(start), ...keys.sublist(0, start)];
  }

  Future<_PooledSession> _acquireSessionForPool(_EndpointPool pool) async {
    // Prune closed/dead sessions
    pool.sessions.removeWhere((s) => !s.isUsable && s.activeStreams <= 0);

    // Pick an existing usable session with available stream capacity
    _PooledSession? best;
    for (final s in pool.sessions) {
      if (!s.isUsable) continue;
      final limit = s.connection.peerMaxConcurrentStreams ?? 100;
      if (s.activeStreams < limit) {
        if (best == null || s.activeStreams < best.activeStreams) {
          best = s;
        }
      }
    }
    if (best != null) return best;

    // Scale up to maxSessionsPerEndpoint if permitted
    if (pool.sessions.length < _maxSessionsPerEndpoint) {
      final session = await _openSession(pool.endpoint);
      pool.sessions.add(session);
      return session;
    }

    // All sessions at capacity; pick the least loaded usable session
    final usable = pool.sessions.where((s) => s.isUsable).toList();
    if (usable.isNotEmpty) {
      usable.sort((a, b) => a.activeStreams.compareTo(b.activeStreams));
      return usable.first;
    }

    final session = await _openSession(pool.endpoint);
    pool.sessions.add(session);
    return session;
  }

  Future<_PooledSession> _openSession(_Endpoint ep) async {
    final Socket socket;
    if (ep.tls) {
      final ctx = _tls?.securityContext;
      if (ctx != null) {
        try {
          ctx.setAlpnProtocols(const <String>['h2'], false);
        } catch (_) {}
      }
      final rawSocket = await Socket.connect(ep.connectHost, ep.port);
      socket = await SecureSocket.secure(
        rawSocket,
        host: ep.sniHost,
        context: ctx,
        onBadCertificate: _tls?.onBadCertificate,
        supportedProtocols: const <String>['h2'],
      );
    } else {
      socket = await Socket.connect(ep.connectHost, ep.port);
    }

    final conn = ClientTransportConnection.viaSocket(
      socket,
      settings: const ClientSettings(allowServerPushes: false),
    );
    final session = _PooledSession(
      endpoint: ep,
      socket: socket,
      connection: conn,
    );

    final interval = _keepaliveInterval;
    if (interval != null && interval > Duration.zero) {
      session.startKeepalive(interval, _keepaliveTimeout);
    }
    return session;
  }

  void _startDnsRefresh() {
    _initialDnsFuture = _refreshDns().catchError((_) {});
    if (_dnsRefreshInterval > Duration.zero) {
      _dnsTimer = Timer.periodic(_dnsRefreshInterval, (_) {
        if (!_closed) {
          unawaited(_refreshDns().catchError((_) {}));
        }
      });
    }
  }

  Future<void> _refreshDns() async {
    final host = _targetConfig.dnsHost!;
    final port = _targetConfig.dnsPort!;
    final tls = _targetConfig.dnsTls;
    final basePath = _targetConfig.basePath;

    final addresses = await _dnsResolver(host);
    final newKeys = <String>[];
    final newKeySet = <String>{};

    for (final addr in addresses) {
      final ip = addr.address;
      final ep = _Endpoint(
        connectHost: ip,
        sniHost: host,
        port: port,
        tls: tls,
        basePath: basePath,
        authority: '$host:$port',
      );
      if (newKeySet.add(ep.key)) {
        newKeys.add(ep.key);
        _endpointPools.putIfAbsent(ep.key, () => _EndpointPool(ep));
      }
    }

    // Diff: only update active list and close removed endpoints (keep healthy sessions!)
    final removedKeys =
        _endpointPools.keys.where((k) => !newKeySet.contains(k)).toList();
    _activeEndpointKeys = newKeys;
    for (final removed in removedKeys) {
      final pool = _endpointPools.remove(removed);
      if (pool != null) {
        unawaited(pool.drainAndClose());
      }
    }
  }

  DateTime? _computeEffectiveDeadline(CallOptions opts) {
    DateTime? dl = opts.deadline;
    if (opts.timeout != null) {
      final fromTimeout = DateTime.now().add(opts.timeout!);
      if (dl == null || fromTimeout.isBefore(dl)) {
        dl = fromTimeout;
      }
    }
    final parentDl = opts.parentContext?.deadline;
    if (parentDl != null) {
      if (dl == null || parentDl.isBefore(dl)) {
        dl = parentDl;
      }
    }
    if (dl == null && _defaultTimeout != null) {
      dl = DateTime.now().add(_defaultTimeout);
    }
    return dl;
  }

  CancellationSource _linkCancellation(CallOptions opts) {
    final source = CancellationSource();
    final parent = opts.parentContext;
    if (parent != null) {
      parent.cancellationToken.addListener(() {
        source.cancel(
          parent.cancellationToken.reason ?? 'Parent context cancelled',
        );
      });
    }
    final token = opts.cancellationToken;
    if (token != null) {
      token.addListener(() {
        source.cancel(token.reason ?? 'Call cancelled');
      });
    }
    return source;
  }

  Duration _computeBackoff(RetryPolicy policy, int attempt) {
    final exponent = attempt - 1;
    final rawMs =
        policy.initialBackoff.inMilliseconds *
        pow(policy.backoffMultiplier, exponent);
    final cappedMs = min(rawMs, policy.maxBackoff.inMilliseconds.toDouble());
    final jitterFactor =
        1.0 + ((_random.nextDouble() * 2.0) - 1.0) * policy.jitter;
    final finalMs = max(1, (cappedMs * jitterFactor).round());
    return Duration(milliseconds: finalMs);
  }

  Future<void> _sleepOrCancel(Duration delay, CancellationToken token) async {
    if (token.isCancelled) {
      throw RpcError(RpcErrorCode.cancelled, token.reason ?? 'Call cancelled');
    }
    final completer = Completer<void>();
    final timer = Timer(delay, () {
      if (!completer.isCompleted) completer.complete();
    });
    final remove = token.addListener(() {
      timer.cancel();
      if (!completer.isCompleted) {
        completer.completeError(
          RpcError(RpcErrorCode.cancelled, token.reason ?? 'Call cancelled'),
        );
      }
    });
    try {
      await completer.future;
    } finally {
      timer.cancel();
      remove();
    }
  }

  void _ensureOpen() {
    if (_closed) {
      throw StateError('StreamingRpcClient has been closed');
    }
  }

  static RpcError _errorFromResponseHeaders(int statusCode, Headers headers) {
    RpcErrorCode? code;
    final skirStatus = headers.getFirst(headerSkirStatus);
    if (skirStatus != null && skirStatus.isNotEmpty) {
      final asInt = int.tryParse(skirStatus.trim());
      code =
          asInt != null
              ? RpcErrorCode.fromWireNumber(asInt)
              : RpcErrorCode.fromCode(skirStatus.trim());
    }
    code ??= RpcErrorCode.fromHttpStatus(statusCode);

    String message;
    final skirMessage = headers.getFirst(headerSkirMessage);
    if (skirMessage != null && skirMessage.isNotEmpty) {
      try {
        message = Uri.decodeComponent(skirMessage);
      } catch (_) {
        message = skirMessage;
      }
    } else {
      message = 'HTTP status $statusCode';
    }

    List<RpcErrorDetail>? details;
    final rawDetails =
        headers.getFirst(headerSkirStatusDetailsBin) ??
        headers.getFirst('skir-error-details-bin');
    if (rawDetails != null && rawDetails.isNotEmpty) {
      try {
        details = decodeErrorDetailsBase64(rawDetails);
      } catch (_) {}
    }

    return RpcError(code, message, headers: headers, details: details);
  }
}

final class _Endpoint {
  final String connectHost;
  final String sniHost;
  final int port;
  final bool tls;
  final String basePath;
  final String authority;

  const _Endpoint({
    required this.connectHost,
    required this.sniHost,
    required this.port,
    required this.tls,
    required this.basePath,
    required this.authority,
  });

  String get key => '${tls ? 'https' : 'http'}://$connectHost:$port$basePath';
}

final class _TargetConfig {
  final bool isDns;
  final String? dnsHost;
  final int? dnsPort;
  final bool dnsTls;
  final String basePath;
  final List<_Endpoint> staticEndpoints;

  const _TargetConfig({
    required this.isDns,
    this.dnsHost,
    this.dnsPort,
    this.dnsTls = false,
    this.basePath = '',
    this.staticEndpoints = const <_Endpoint>[],
  });
}

_TargetConfig _parseTargetConfig(List<String> targets) {
  if (targets.isEmpty) {
    throw ArgumentError('At least one target URL is required');
  }
  if (targets.length == 1) {
    final t = targets.first.trim();
    if (t.startsWith('dns:///') ||
        t.startsWith('dns+https:///') ||
        t.startsWith('dnss:///')) {
      final tls = t.startsWith('dns+https:///') || t.startsWith('dnss:///');
      final prefixLen = t.indexOf('///') + 3;
      final rest = t.substring(prefixLen);
      final slashIdx = rest.indexOf('/');
      final hostPort = slashIdx >= 0 ? rest.substring(0, slashIdx) : rest;
      final rawPath = slashIdx >= 0 ? rest.substring(slashIdx) : '';
      final parsed = _parseHostPort(hostPort, defaultPort: tls ? 443 : 80);
      return _TargetConfig(
        isDns: true,
        dnsHost: parsed.$1,
        dnsPort: parsed.$2,
        dnsTls: tls,
        basePath: _normalizePath(rawPath),
      );
    }
  }

  final endpoints = <_Endpoint>[];
  for (final raw in targets) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw ArgumentError('Invalid target URL: $raw');
    }
    if (uri.hasQuery || uri.hasFragment) {
      throw ArgumentError(
        'Target URL must not contain query or fragment: $raw',
      );
    }
    final tls = uri.scheme == 'https';
    final port = uri.hasPort ? uri.port : (tls ? 443 : 80);
    final basePath = _normalizePath(uri.path);
    final authority = uri.hasPort ? '${uri.host}:$port' : uri.host;
    endpoints.add(
      _Endpoint(
        connectHost: uri.host,
        sniHost: uri.host,
        port: port,
        tls: tls,
        basePath: basePath,
        authority: authority,
      ),
    );
  }
  return _TargetConfig(isDns: false, staticEndpoints: endpoints);
}

(String, int) _parseHostPort(String hostPort, {required int defaultPort}) {
  if (hostPort.startsWith('[')) {
    final endBracket = hostPort.indexOf(']');
    if (endBracket < 0) {
      throw ArgumentError('Invalid IPv6 host: $hostPort');
    }
    final host = hostPort.substring(1, endBracket);
    final rest = hostPort.substring(endBracket + 1);
    if (rest.startsWith(':')) {
      return (host, int.parse(rest.substring(1)));
    }
    return (host, defaultPort);
  }
  final colon = hostPort.lastIndexOf(':');
  if (colon > 0) {
    final host = hostPort.substring(0, colon);
    final port = int.parse(hostPort.substring(colon + 1));
    return (host, port);
  }
  if (hostPort.isEmpty) {
    throw ArgumentError('Missing host in DNS target');
  }
  return (hostPort, defaultPort);
}

String _normalizePath(String path) {
  var trimmed = path.trim();
  if (trimmed.isEmpty || trimmed == '/') return '';
  if (!trimmed.startsWith('/')) trimmed = '/$trimmed';
  while (trimmed.endsWith('/')) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  return trimmed;
}

final class _EndpointPool {
  final _Endpoint endpoint;
  final List<_PooledSession> sessions = <_PooledSession>[];

  _EndpointPool(this.endpoint);

  Future<void> drainAndClose() async {
    for (final s in List<_PooledSession>.of(sessions)) {
      s.draining = true;
      unawaited(s.connection.finish().catchError((_) {}));
      if (s.activeStreams <= 0) {
        s.close();
      }
    }
    sessions.clear();
  }

  Future<void> closeAll() async {
    for (final s in List<_PooledSession>.of(sessions)) {
      s.close();
    }
    sessions.clear();
  }
}

final class _PooledSession {
  final _Endpoint endpoint;
  final Socket socket;
  final ClientTransportConnection connection;
  int activeStreams = 0;
  bool draining = false;
  bool _closed = false;
  Timer? _keepaliveTimer;

  _PooledSession({
    required this.endpoint,
    required this.socket,
    required this.connection,
  });

  bool get isUsable => !_closed && !draining && connection.isOpen;

  void startKeepalive(Duration interval, Duration timeout) {
    _keepaliveTimer = Timer.periodic(interval, (_) async {
      if (!isUsable) {
        _keepaliveTimer?.cancel();
        return;
      }
      try {
        await connection.ping().timeout(timeout);
      } catch (_) {
        close();
      }
    });
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    unawaited(connection.terminate().catchError((_) {}));
    try {
      socket.destroy();
    } catch (_) {}
  }
}
