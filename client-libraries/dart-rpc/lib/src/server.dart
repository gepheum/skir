import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http2/transport.dart';
import 'package:skir_client/skir_client.dart';

import 'compression.dart';
import 'context.dart';
import 'health.dart';
import 'http1.dart';
import 'options.dart';
import 'protocol.dart';

/// Auth extractor callback invoked before executing each RPC method.
typedef AuthExtractor<AuthMeta> =
    FutureOr<AuthMeta> Function(
      Headers requestHeaders,
      X509Certificate? tlsPeerCertificate,
    );

/// Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server.
///
/// Supports all four SkirRPC cardinalities:
/// - Unary ([addMethod])
/// - Response-streaming ([addResponseStreamingMethod])
/// - Request-streaming ([addRequestStreamingMethod])
/// - Bidirectional-streaming ([addBidiStreamingMethod])
///
/// On a single TCP port, [RpcServer] transparently demultiplexes:
/// - **TLS (`tls` configured):** ALPN `h2` (HTTP/2) and `http/1.1` (plus
///   optional mutual TLS client certificate verification).
/// - **Cleartext (no `tls`):** peeks the first 4 bytes (`"PRI "`) to route
///   prior-knowledge `h2c` connections to HTTP/2 and all other connections to
///   HTTP/1.1.
///
/// [RpcServer] is an unconditional wire superset of `Service` from
/// `skir_client`: it handles framed `application/skir` streams (HTTP/2 and
/// HTTP/1.1 chunked for browser `WebStreamingRpcClient`), simple HTTP/1.1
/// unary `POST` and `GET` RPCs (`SimpleRpcClient`), `?list` reflection,
/// `?studio` interactive UI, `GET /healthz`, `OPTIONS` CORS preflight, and
/// built-in health RPCs (`skir.health.Check` and `skir.health.Watch`).
class RpcServer<AuthMeta> {
  final String _basePath;
  final AuthExtractor<AuthMeta>? _authExtractor;
  final TlsServerOptions? _tls;
  final String _responseCompression;
  final int _minCompressionBytes;
  final CodecRegistry _codecs;
  final int _maxReceiveMessageBytes;
  final int _maxSendMessageBytes;
  final bool _keepUnrecognizedValues;
  final int _maxNestingDepth;
  final bool _enableCors;
  final bool _enableHealthService;
  final bool Function(ServerErrorInfo<AuthMeta>) _canSendUnknownErrorMessage;
  final void Function(ServerErrorInfo<AuthMeta>) _errorLogger;
  final String _studioAppJsUrl;
  final bool _exposeSchema;
  final int _maxConcurrentStreams;

  final Map<int, _RegisteredMethod<AuthMeta>> _methods =
      <int, _RegisteredMethod<AuthMeta>>{};
  final List<ServerInterceptor<AuthMeta>> _interceptors =
      <ServerInterceptor<AuthMeta>>[];
  final HealthRegistry _health = HealthRegistry();

  ServerSocket? _tcpServer;
  SecureServerSocket? _tlsServer;
  final Set<Socket> _activeSockets = <Socket>{};
  final Set<ServerTransportConnection> _activeH2Connections =
      <ServerTransportConnection>{};
  int _inFlightCalls = 0;
  Completer<void>? _drainCompleter;
  bool _shuttingDown = false;
  ServerAddress? _address;

  /// Creates a new [RpcServer].
  ///
  /// [basePath] is an optional URL path prefix (e.g. `'/myapi'`). Defaults to
  /// `''`.
  ///
  /// [responseCompression] sets the preferred outbound compression codec for
  /// framed responses (e.g. `'gzip'`, `'deflate'`). Defaults to `'identity'`
  /// (explicit opt-in).
  ///
  /// [minCompressionBytes] sets the minimum uncompressed payload size before
  /// applying compression. Defaults to `256`.
  ///
  /// [keepUnrecognizedValues] controls whether to keep unrecognized values when
  /// deserializing incoming requests. Defaults to `false`.
  ///
  /// **WARNING:** Only enable this for data from trusted sources. Malicious
  /// actors could inject fields with IDs not yet defined in your schema. If you
  /// preserve this data and later define those IDs in a future schema version,
  /// the injected data could be deserialized as valid fields, leading to
  /// security vulnerabilities or data corruption.
  ///
  /// [maxNestingDepth] sets the maximum allowed container nesting depth when
  /// deserializing incoming request payloads (both Skir binary and JSON).
  /// Setting a non-negative limit protects the server from denial-of-service
  /// attacks (such as stack overflow) caused by maliciously crafted, deeply
  /// nested payloads. Requests exceeding this limit are rejected with
  /// [RpcErrorCode.invalidArgument] (framed) or HTTP 400 (HTTP/1.1 unary)
  /// before recursive parsing occurs. Negative values disable the check.
  /// Defaults to `128`.
  ///
  /// [studioAppJsUrl] overrides the JavaScript URL for the Skir Studio web UI.
  /// Only used when [exposeSchema] is `true` (the default).
  ///
  /// [exposeSchema] controls whether to expose the service's method signatures
  /// and schema via the `?list` reflection endpoint and the `?studio` (or empty
  /// query) Skir Studio web UI. Set to `false` in production if you do not want
  /// clients to inspect your service's schema or access Skir Studio. When
  /// `false`, requests to `?list`, `?studio`, or an empty query return HTTP
  /// 404. Defaults to `true`.
  RpcServer({
    String basePath = '',
    AuthExtractor<AuthMeta>? authExtractor,
    TlsServerOptions? tls,
    String responseCompression = 'identity',
    int minCompressionBytes = defaultMinCompressionBytes,
    Iterable<CompressionCodec>? compressionCodecs,
    int maxReceiveMessageBytes = defaultMaxMessageBytes,
    int maxSendMessageBytes = defaultMaxMessageBytes,
    bool keepUnrecognizedValues = false,
    int maxNestingDepth = 128,
    bool enableCors = true,
    bool enableHealthService = true,
    bool Function(ServerErrorInfo<AuthMeta>)? canSendUnknownErrorMessage,
    void Function(ServerErrorInfo<AuthMeta>)? errorLogger,
    String studioAppJsUrl =
        'https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js',
    bool exposeSchema = true,
    int maxConcurrentStreams = defaultMaxConcurrentStreams,
  }) : _basePath = _normalizeBasePath(basePath),
       _authExtractor = authExtractor,
       _tls = tls,
       _responseCompression = responseCompression,
       _minCompressionBytes = minCompressionBytes,
       _codecs = CodecRegistry(compressionCodecs),
       _maxReceiveMessageBytes = maxReceiveMessageBytes,
       _maxSendMessageBytes = maxSendMessageBytes,
       _keepUnrecognizedValues = keepUnrecognizedValues,
       _maxNestingDepth = maxNestingDepth,
       _enableCors = enableCors,
       _enableHealthService = enableHealthService,
       _canSendUnknownErrorMessage =
           canSendUnknownErrorMessage ?? ((_) => false),
       _errorLogger = errorLogger ?? _defaultErrorLogger<AuthMeta>,
       _studioAppJsUrl = studioAppJsUrl,
       _exposeSchema = exposeSchema,
       _maxConcurrentStreams = maxConcurrentStreams {
    if (_enableHealthService) {
      _registerBuiltInHealthMethods();
    }
  }

  /// Convenience factory creating an [RpcServer] with no custom auth metadata
  /// (`RpcServer<void>`).
  static RpcServer<void> create({
    String basePath = '',
    TlsServerOptions? tls,
    String responseCompression = 'identity',
    int minCompressionBytes = defaultMinCompressionBytes,
    Iterable<CompressionCodec>? compressionCodecs,
    int maxReceiveMessageBytes = defaultMaxMessageBytes,
    int maxSendMessageBytes = defaultMaxMessageBytes,
    bool keepUnrecognizedValues = false,
    int maxNestingDepth = 128,
    bool enableCors = true,
    bool enableHealthService = true,
    bool Function(ServerErrorInfo<void>)? canSendUnknownErrorMessage,
    void Function(ServerErrorInfo<void>)? errorLogger,
    String studioAppJsUrl =
        'https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js',
    bool exposeSchema = true,
    int maxConcurrentStreams = defaultMaxConcurrentStreams,
  }) {
    return RpcServer<void>(
      basePath: basePath,
      tls: tls,
      responseCompression: responseCompression,
      minCompressionBytes: minCompressionBytes,
      compressionCodecs: compressionCodecs,
      maxReceiveMessageBytes: maxReceiveMessageBytes,
      maxSendMessageBytes: maxSendMessageBytes,
      keepUnrecognizedValues: keepUnrecognizedValues,
      maxNestingDepth: maxNestingDepth,
      enableCors: enableCors,
      enableHealthService: enableHealthService,
      canSendUnknownErrorMessage: canSendUnknownErrorMessage,
      errorLogger: errorLogger,
      studioAppJsUrl: studioAppJsUrl,
      exposeSchema: exposeSchema,
      maxConcurrentStreams: maxConcurrentStreams,
    );
  }

  static String _normalizeBasePath(String path) {
    var trimmed = path.trim();
    if (trimmed.isEmpty || trimmed == '/') return '';
    if (!trimmed.startsWith('/')) trimmed = '/$trimmed';
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  static void _defaultErrorLogger<T>(ServerErrorInfo<T> info) {
    final name = info.method?.name ?? '<unknown>';
    stderr.writeln('Error in SkirRPC method $name: ${info.error}');
  }

  void _registerBuiltInHealthMethods() {
    _methods[healthCheckMethod.number] = _RegisteredMethod<AuthMeta>(
      method: healthCheckMethod,
      isInternal: true,
      invokeInternal: (
        Stream<dynamic> reqs,
        CancellationToken cancelToken,
      ) async* {
        final service = await _readSingleRequest<String>(reqs);
        final status = _health.getStatus(service);
        if (status == null) {
          throw RpcError(RpcErrorCode.notFound, 'Unknown service: "$service"');
        }
        yield status.wireValue;
      },
    );

    _methods[healthWatchMethod.number] = _RegisteredMethod<AuthMeta>(
      method: healthWatchMethod,
      isInternal: true,
      invokeInternal: (
        Stream<dynamic> reqs,
        CancellationToken cancelToken,
      ) async* {
        final service = await _readSingleRequest<String>(reqs);
        final watchStream = _health.watch(service);
        final controller = StreamController<String>();
        late final StreamSubscription<ServingStatus> sub;
        sub = watchStream.listen(
          (status) {
            if (!controller.isClosed) {
              controller.add(status.wireValue);
            }
          },
          onError: (Object e, StackTrace st) {
            if (!controller.isClosed) {
              controller.addError(e, st);
            }
          },
          onDone: () {
            if (!controller.isClosed) {
              controller.close();
            }
          },
        );
        final removeCancel = cancelToken.addListener(() {
          sub.cancel();
          if (!controller.isClosed) {
            controller.close();
          }
        });
        try {
          await for (final status in controller.stream) {
            if (cancelToken.isCancelled) break;
            yield status;
          }
        } finally {
          removeCancel();
          await sub.cancel();
        }
      },
    );
  }

  /// Registers a unary RPC method implementation.
  RpcServer<AuthMeta> addMethod<Req, Res>(
    Method<Req, Res> method,
    Future<Res> Function(Req request, ServerCallContext<AuthMeta> ctx) handler,
  ) {
    _checkDuplicateMethod(method.number);
    _methods[method.number] = _RegisteredMethod<AuthMeta>(
      method: method,
      invoke: (Stream<dynamic> reqs, ServerCallContext<AuthMeta> ctx) async* {
        final req = await _readSingleRequest<Req>(reqs);
        final res = await handler(req, ctx);
        yield res;
      },
    );
    return this;
  }

  /// Registers a response-streaming (server-streaming) RPC method
  /// implementation.
  ///
  /// For push-based handlers using `StreamWriter`, wrap your handler with
  /// [usingStreamWriter].
  RpcServer<AuthMeta> addResponseStreamingMethod<Req, Res>(
    ResponseStreamingMethod<Req, Res> method,
    Stream<Res> Function(Req request, ServerCallContext<AuthMeta> ctx) handler,
  ) {
    _checkDuplicateMethod(method.number);
    _methods[method.number] = _RegisteredMethod<AuthMeta>(
      method: method,
      invoke: (Stream<dynamic> reqs, ServerCallContext<AuthMeta> ctx) async* {
        final req = await _readSingleRequest<Req>(reqs);
        await for (final res in handler(req, ctx)) {
          if (ctx.isCancelled) break;
          yield res;
        }
      },
    );
    return this;
  }

  /// Registers a request-streaming (client-streaming) RPC method
  /// implementation.
  RpcServer<AuthMeta> addRequestStreamingMethod<Req, Res>(
    RequestStreamingMethod<Req, Res> method,
    Future<Res> Function(Stream<Req> requests, ServerCallContext<AuthMeta> ctx)
    handler,
  ) {
    _checkDuplicateMethod(method.number);
    _methods[method.number] = _RegisteredMethod<AuthMeta>(
      method: method,
      invoke: (Stream<dynamic> reqs, ServerCallContext<AuthMeta> ctx) async* {
        final typedStream = reqs.cast<Req>();
        final res = await handler(typedStream, ctx);
        yield res;
      },
    );
    return this;
  }

  /// Registers a bidirectional-streaming RPC method implementation.
  RpcServer<AuthMeta> addBidiStreamingMethod<Req, Res>(
    BidiStreamingMethod<Req, Res> method,
    Stream<Res> Function(Stream<Req> requests, ServerCallContext<AuthMeta> ctx)
    handler,
  ) {
    _checkDuplicateMethod(method.number);
    _methods[method.number] = _RegisteredMethod<AuthMeta>(
      method: method,
      invoke: (Stream<dynamic> reqs, ServerCallContext<AuthMeta> ctx) async* {
        final typedStream = reqs.cast<Req>();
        await for (final res in handler(typedStream, ctx)) {
          if (ctx.isCancelled) break;
          yield res;
        }
      },
    );
    return this;
  }

  /// Registers a server-side interceptor applied in registration order.
  RpcServer<AuthMeta> use(ServerInterceptor<AuthMeta> interceptor) {
    _interceptors.add(interceptor);
    return this;
  }

  /// Updates the health status for [service] (`''` for overall server health)
  /// and returns `this` for fluent chaining.
  RpcServer<AuthMeta> setHealthStatus(String service, ServingStatus status) {
    _health.setStatus(service, status);
    return this;
  }

  /// The currently bound [ServerAddress], or `null` if not listening.
  ServerAddress? get address => _address;

  /// Starts listening for HTTP/2 and HTTP/1.1 connections on [host]:[port].
  ///
  /// Defaults to `port: 0` (OS-assigned ephemeral port) and
  /// `host: '127.0.0.1'`.
  Future<ServerAddress> listen({
    int port = 0,
    String host = '127.0.0.1',
  }) async {
    if (_tcpServer != null || _tlsServer != null) {
      throw StateError('RpcServer is already listening');
    }
    _shuttingDown = false;

    final tls = _tls;
    if (tls != null) {
      try {
        tls.securityContext.setAlpnProtocols(const <String>[
          'h2',
          'http/1.1',
        ], true);
      } catch (_) {}
      final server = await SecureServerSocket.bind(
        host,
        port,
        tls.securityContext,
        requestClientCertificate:
            tls.requestClientCertificate || tls.requireClientCert,
        requireClientCertificate: tls.requireClientCert,
        supportedProtocols: const <String>['h2', 'http/1.1'],
      );
      _tlsServer = server;
      _address = ServerAddress(
        host: server.address.address,
        port: server.port,
        basePath: _basePath,
        tls: true,
      );
      server.listen(_handleTlsSocket, onError: (_) {});
      return _address!;
    } else {
      final server = await ServerSocket.bind(host, port);
      _tcpServer = server;
      _address = ServerAddress(
        host: server.address.address,
        port: server.port,
        basePath: _basePath,
        tls: false,
      );
      server.listen(_handleCleartextSocket, onError: (_) {});
      return _address!;
    }
  }

  /// Gracefully shuts down the server:
  /// 1. Stops accepting new TCP connections.
  /// 2. Marks overall server health (`""`) as [ServingStatus.notServing].
  /// 3. Sends HTTP/2 `GOAWAY(NO_ERROR)` on all active sessions.
  /// 4. Waits up to [gracePeriod] for in-flight RPCs to complete.
  /// 5. Closes any remaining sockets.
  Future<void> shutdown({
    Duration gracePeriod = const Duration(seconds: 10),
  }) async {
    if (_shuttingDown) return;
    _shuttingDown = true;

    _health.setStatus('', ServingStatus.notServing);

    try {
      await _tcpServer?.close();
    } catch (_) {}
    _tcpServer = null;

    try {
      await _tlsServer?.close();
    } catch (_) {}
    _tlsServer = null;

    // Send GOAWAY(NO_ERROR) on all active HTTP/2 connections.
    final h2Conns = List<ServerTransportConnection>.of(_activeH2Connections);
    for (final conn in h2Conns) {
      unawaited(conn.finish().catchError((_) {}));
    }

    if (_inFlightCalls > 0) {
      _drainCompleter = Completer<void>();
      await _drainCompleter!.future.timeout(gracePeriod, onTimeout: () {});
      _drainCompleter = null;
    }

    _health.closeAll();

    for (final conn in List<ServerTransportConnection>.of(
      _activeH2Connections,
    )) {
      unawaited(conn.terminate().catchError((_) {}));
    }
    _activeH2Connections.clear();

    for (final socket in List<Socket>.of(_activeSockets)) {
      try {
        socket.destroy();
      } catch (_) {}
    }
    _activeSockets.clear();
    _address = null;
  }

  void _checkDuplicateMethod(int number) {
    if (_methods.containsKey(number)) {
      throw ArgumentError(
        'Method with the same number already registered ($number)',
      );
    }
  }

  void _handleTlsSocket(SecureSocket socket) {
    if (_shuttingDown) {
      socket.destroy();
      return;
    }
    final tls = _tls!;
    final peerCert = socket.peerCertificate;
    if (tls.requireClientCert && peerCert == null) {
      socket.destroy();
      return;
    }
    _activeSockets.add(socket);
    final remoteAddr = _safeRemoteAddress(socket);
    final protocol = socket.selectedProtocol;

    if (protocol == 'h2') {
      _attachHttp2(
        incoming: socket,
        socket: socket,
        peerCertificate: peerCert,
        remoteAddress: remoteAddr,
      );
    } else {
      final controller = StreamController<Uint8List>();
      socket.listen(
        (data) {
          if (!controller.isClosed) controller.add(data);
        },
        onError: (Object e, StackTrace st) {
          if (!controller.isClosed) controller.addError(e, st);
        },
        onDone: () {
          if (!controller.isClosed) controller.close();
          _activeSockets.remove(socket);
        },
      );
      unawaited(
        serveHttp1Connection(
          socket: socket,
          incoming: controller.stream,
          onRequest:
              (req, resp, onDisconnect) => _dispatchHttp1Request(
                req,
                resp,
                onDisconnect,
                peerCertificate: peerCert,
                remoteAddress: remoteAddr,
              ),
        ).whenComplete(() => _activeSockets.remove(socket)),
      );
    }
  }

  void _handleCleartextSocket(Socket socket) {
    if (_shuttingDown) {
      socket.destroy();
      return;
    }
    _activeSockets.add(socket);
    final remoteAddr = _safeRemoteAddress(socket);

    // Peek the first 4 bytes to detect HTTP/2 prior-knowledge ("PRI ").
    final peekBuffer = <int>[];
    StreamController<Uint8List>? forwardController;
    var decided = false;

    void decideProtocol() {
      if (decided) return;
      decided = true;
      final isH2c =
          peekBuffer.length >= 4 &&
          peekBuffer[0] == 0x50 && // 'P'
          peekBuffer[1] == 0x52 && // 'R'
          peekBuffer[2] == 0x49 && // 'I'
          peekBuffer[3] == 0x20; // ' '

      forwardController = StreamController<Uint8List>();
      if (peekBuffer.isNotEmpty) {
        forwardController!.add(Uint8List.fromList(peekBuffer));
        peekBuffer.clear();
      }

      if (isH2c) {
        _attachHttp2(
          incoming: forwardController!.stream,
          socket: socket,
          peerCertificate: null,
          remoteAddress: remoteAddr,
        );
      } else {
        unawaited(
          serveHttp1Connection(
            socket: socket,
            incoming: forwardController!.stream,
            onRequest:
                (req, resp, onDisconnect) => _dispatchHttp1Request(
                  req,
                  resp,
                  onDisconnect,
                  peerCertificate: null,
                  remoteAddress: remoteAddr,
                ),
          ).whenComplete(() => _activeSockets.remove(socket)),
        );
      }
    }

    socket.listen(
      (Uint8List chunk) {
        if (!decided) {
          peekBuffer.addAll(chunk);
          if (peekBuffer.length >= 4) {
            decideProtocol();
          }
        } else {
          final c = forwardController;
          if (c != null && !c.isClosed) {
            c.add(chunk);
          }
        }
      },
      onError: (Object e, StackTrace st) {
        if (decided) {
          final c = forwardController;
          if (c != null && !c.isClosed) {
            c.addError(e, st);
          }
        } else {
          _activeSockets.remove(socket);
          try {
            socket.destroy();
          } catch (_) {}
        }
      },
      onDone: () {
        if (!decided && peekBuffer.isNotEmpty) {
          decideProtocol();
        }
        final c = forwardController;
        if (c != null && !c.isClosed) {
          c.close();
        }
        _activeSockets.remove(socket);
      },
    );
  }

  void _attachHttp2({
    required Stream<List<int>> incoming,
    required Socket socket,
    required X509Certificate? peerCertificate,
    required String? remoteAddress,
  }) {
    final connection = ServerTransportConnection.viaStreams(
      incoming,
      socket,
      settings: ServerSettings(concurrentStreamLimit: _maxConcurrentStreams),
    );
    _activeH2Connections.add(connection);

    connection.incomingStreams.listen(
      (ServerTransportStream stream) {
        unawaited(
          _handleHttp2Stream(
            stream,
            peerCertificate: peerCertificate,
            remoteAddress: remoteAddress,
          ),
        );
      },
      onError: (_) {},
      onDone: () {
        _activeH2Connections.remove(connection);
        _activeSockets.remove(socket);
      },
    );
  }

  Future<void> _handleHttp2Stream(
    ServerTransportStream stream, {
    required X509Certificate? peerCertificate,
    required String? remoteAddress,
  }) async {
    final cancelSource = CancellationSource();
    stream.onTerminated = (_) {
      cancelSource.cancel('Client reset stream');
    };

    // Attach incomingMessages listener synchronously BEFORE any await so no
    // DATA or END_STREAM frame can ever be missed or reordered while
    // authExtractor or header parsing runs!
    final headersCompleter = Completer<Headers>();
    final dataController = StreamController<Uint8List>();
    String httpMethod = '';
    String rawPath = '';

    stream.incomingMessages.listen(
      (StreamMessage msg) {
        if (msg is HeadersStreamMessage) {
          if (!headersCompleter.isCompleted) {
            final hb = HeadersBuilder();
            for (final h in msg.headers) {
              final name = utf8.decode(h.name).toLowerCase();
              final value = utf8.decode(h.value);
              if (name == ':method') {
                httpMethod = value.toUpperCase();
              } else if (name == ':path') {
                rawPath = value;
              } else if (!name.startsWith(':')) {
                hb.append(name, value);
              }
            }
            headersCompleter.complete(hb.build());
          }
          if (msg.endStream && !dataController.isClosed) {
            dataController.close();
          }
        } else if (msg is DataStreamMessage) {
          if (msg.bytes.isNotEmpty && !dataController.isClosed) {
            dataController.add(Uint8List.fromList(msg.bytes));
          }
          if (msg.endStream && !dataController.isClosed) {
            dataController.close();
          }
        }
      },
      onError: (Object e, StackTrace st) {
        cancelSource.cancel('Stream transport error');
        if (!headersCompleter.isCompleted) {
          headersCompleter.completeError(e, st);
        }
        if (!dataController.isClosed) {
          dataController.addError(e, st);
          dataController.close();
        }
      },
      onDone: () {
        if (!headersCompleter.isCompleted) {
          headersCompleter.complete(Headers.empty);
        }
        if (!dataController.isClosed) {
          dataController.close();
        }
      },
    );

    final Headers requestHeaders;
    try {
      requestHeaders = await headersCompleter.future;
    } catch (_) {
      return;
    }

    final qIndex = rawPath.indexOf('?');
    final path = qIndex >= 0 ? rawPath.substring(0, qIndex) : rawPath;
    final rawQuery = qIndex >= 0 ? rawPath.substring(qIndex + 1) : '';

    void sendH2Complete(int statusCode, Headers headers, Uint8List body) {
      final h2Headers = _toH2ResponseHeaders(
        statusCode,
        headers,
        requestHeaders,
      );
      try {
        if (body.isEmpty) {
          stream.sendHeaders(h2Headers, endStream: true);
        } else {
          stream.sendHeaders(h2Headers, endStream: false);
          stream.sendData(body, endStream: true);
        }
      } catch (_) {}
    }

    // 1. CORS preflight
    if (httpMethod == 'OPTIONS' && _enableCors) {
      sendH2Complete(204, _corsPreflightHeaders(requestHeaders), Uint8List(0));
      return;
    }

    // 2. Healthz HTTP probe
    if (httpMethod == 'GET' &&
        _enableHealthService &&
        path == '$_basePath/healthz') {
      final resp = _handleHealthz(rawQuery);
      sendH2Complete(resp.statusCode, resp.headers, resp.body);
      return;
    }

    // 3. Framed SkirRPC stream (POST {basePath}/{Method}:{Number} with application/skir)
    final contentType =
        requestHeaders.getFirst('content-type')?.toLowerCase() ?? '';
    if (httpMethod == 'POST' && contentType.startsWith(contentTypeSkir)) {
      await _handleFramedStream(
        path: path,
        requestHeaders: requestHeaders,
        requestChunks: dataController.stream,
        cancelSource: cancelSource,
        peerCertificate: peerCertificate,
        remoteAddress: remoteAddress,
        sendHeaders: (statusCode, headers) {
          try {
            stream.sendHeaders(
              _toH2ResponseHeaders(statusCode, headers, requestHeaders),
              endStream: false,
            );
          } catch (_) {}
        },
        sendChunk: (bytes) {
          try {
            stream.sendData(bytes, endStream: false);
          } catch (_) {}
        },
        endResponse: () {
          try {
            stream.sendData(const <int>[], endStream: true);
          } catch (_) {}
        },
        sendImmediateError: (statusCode, headers, body) {
          sendH2Complete(statusCode, headers, body);
        },
      );
      return;
    }

    // 4. Simple HTTP/1.1 Unary Protocol over HTTP/2
    if (_matchesBasePath(path) &&
        (httpMethod == 'GET' || httpMethod == 'POST')) {
      final Uint8List bodyBytes;
      if (httpMethod == 'POST') {
        final contentLengthStr = requestHeaders.getFirst('content-length');
        final declaredLength =
            contentLengthStr != null
                ? int.tryParse(contentLengthStr.trim())
                : null;
        if (declaredLength != null &&
            declaredLength > _maxReceiveMessageBytes) {
          sendH2Complete(
            413,
            Headers.of({'content-type': 'text/plain; charset=utf-8'}),
            Uint8List.fromList(utf8.encode('Payload Too Large')),
          );
          return;
        }
        try {
          bodyBytes = await _collectBytes(
            dataController.stream,
            maxBytes: _maxReceiveMessageBytes,
          );
        } on _PayloadTooLargeException {
          sendH2Complete(
            413,
            Headers.of({'content-type': 'text/plain; charset=utf-8'}),
            Uint8List.fromList(utf8.encode('Payload Too Large')),
          );
          return;
        }
      } else {
        bodyBytes = Uint8List(0);
      }
      final resp = await _handleSimpleUnary(
        httpMethod: httpMethod,
        rawQuery: rawQuery,
        bodyBytes: bodyBytes,
        requestHeaders: requestHeaders,
        cancelSource: cancelSource,
        peerCertificate: peerCertificate,
        remoteAddress: remoteAddress,
      );
      sendH2Complete(resp.statusCode, resp.headers, resp.body);
      return;
    }

    sendH2Complete(
      404,
      Headers.of({'content-type': 'text/plain; charset=utf-8'}),
      Uint8List.fromList(utf8.encode('Not Found')),
    );
  }

  Future<void> _dispatchHttp1Request(
    Http1Request req,
    Http1ResponseWriter resp,
    Future<void> onDisconnect, {
    required X509Certificate? peerCertificate,
    required String? remoteAddress,
  }) async {
    final cancelSource = CancellationSource();
    unawaited(
      onDisconnect.then((_) => cancelSource.cancel('Client disconnected')),
    );

    Future<void> sendCompleteWithCors(
      int statusCode,
      Headers headers,
      Uint8List body, {
      bool closeConnection = false,
    }) {
      final merged =
          _enableCors ? _applyCorsHeaders(headers, req.headers) : headers;
      return resp.sendComplete(
        statusCode,
        merged,
        body,
        closeConnection: closeConnection,
      );
    }

    // 1. CORS preflight
    if (req.method == 'OPTIONS' && _enableCors) {
      await resp.sendComplete(
        204,
        _corsPreflightHeaders(req.headers),
        Uint8List(0),
      );
      return;
    }

    // 2. GET /healthz
    if (req.method == 'GET' &&
        _enableHealthService &&
        req.path == '$_basePath/healthz') {
      final healthResp = _handleHealthz(req.rawQuery);
      await sendCompleteWithCors(
        healthResp.statusCode,
        healthResp.headers,
        healthResp.body,
      );
      return;
    }

    // 3. Framed SkirRPC over HTTP/1.1 chunked (for WebStreamingRpcClient)
    final contentType =
        req.headers.getFirst('content-type')?.toLowerCase() ?? '';
    if (req.method == 'POST' && contentType.startsWith(contentTypeSkir)) {
      await _handleFramedStream(
        path: req.path,
        requestHeaders: req.headers,
        requestChunks: req.bodyStream,
        cancelSource: cancelSource,
        peerCertificate: peerCertificate,
        remoteAddress: remoteAddress,
        sendHeaders: (statusCode, headers) {
          final merged =
              _enableCors ? _applyCorsHeaders(headers, req.headers) : headers;
          resp.startChunked(statusCode, merged);
        },
        sendChunk: (bytes) {
          resp.writeChunk(bytes);
        },
        endResponse: () async {
          await resp.endChunked();
        },
        sendImmediateError: (statusCode, headers, body) async {
          await sendCompleteWithCors(statusCode, headers, body);
        },
      );
      return;
    }

    // 4. Simple HTTP/1.1 Unary Protocol
    if (_matchesBasePath(req.path) &&
        (req.method == 'GET' || req.method == 'POST')) {
      final Uint8List bodyBytes;
      if (req.method == 'POST') {
        final contentLengthStr = req.headers.getFirst('content-length');
        final declaredLength =
            contentLengthStr != null
                ? int.tryParse(contentLengthStr.trim())
                : null;
        if (declaredLength != null &&
            declaredLength > _maxReceiveMessageBytes) {
          await sendCompleteWithCors(
            413,
            Headers.of({'content-type': 'text/plain; charset=utf-8'}),
            Uint8List.fromList(utf8.encode('Payload Too Large')),
            closeConnection: true,
          );
          return;
        }
        try {
          bodyBytes = await _collectBytes(
            req.bodyStream,
            maxBytes: _maxReceiveMessageBytes,
          );
        } on _PayloadTooLargeException {
          await sendCompleteWithCors(
            413,
            Headers.of({'content-type': 'text/plain; charset=utf-8'}),
            Uint8List.fromList(utf8.encode('Payload Too Large')),
            closeConnection: true,
          );
          return;
        }
      } else {
        bodyBytes = Uint8List(0);
      }
      final unaryResp = await _handleSimpleUnary(
        httpMethod: req.method,
        rawQuery: req.rawQuery,
        bodyBytes: bodyBytes,
        requestHeaders: req.headers,
        cancelSource: cancelSource,
        peerCertificate: peerCertificate,
        remoteAddress: remoteAddress,
      );
      await sendCompleteWithCors(
        unaryResp.statusCode,
        unaryResp.headers,
        unaryResp.body,
      );
      return;
    }

    await sendCompleteWithCors(
      404,
      Headers.of({'content-type': 'text/plain; charset=utf-8'}),
      Uint8List.fromList(utf8.encode('Not Found')),
    );
  }

  Future<void> _handleFramedStream({
    required String path,
    required Headers requestHeaders,
    required Stream<Uint8List> requestChunks,
    required CancellationSource cancelSource,
    required X509Certificate? peerCertificate,
    required String? remoteAddress,
    required void Function(int statusCode, Headers headers) sendHeaders,
    required void Function(Uint8List bytes) sendChunk,
    required FutureOr<void> Function() endResponse,
    required FutureOr<void> Function(
      int statusCode,
      Headers headers,
      Uint8List body,
    )
    sendImmediateError,
  }) async {
    _inFlightCalls++;
    Timer? deadlineTimer;
    try {
      final methodNumber = _parseFramedMethodNumber(path);
      if (methodNumber == null) {
        await sendImmediateError(
          404,
          _errorHeaders(
            RpcErrorCode.unimplemented,
            'Invalid method path: $path',
          ),
          Uint8List.fromList(utf8.encode('Invalid method path: $path')),
        );
        return;
      }

      final registered = _methods[methodNumber];
      if (registered == null) {
        final msg = 'Method not found: number $methodNumber';
        await sendImmediateError(
          501,
          _errorHeaders(RpcErrorCode.unimplemented, msg),
          Uint8List.fromList(utf8.encode(msg)),
        );
        return;
      }

      // Parse incoming skir-encoding
      final reqEncodingName =
          requestHeaders.getFirst(headerSkirEncoding)?.trim().toLowerCase() ??
          'identity';
      final reqCodec = _codecs.get(reqEncodingName);
      if (reqCodec == null) {
        final msg = 'Unsupported skir-encoding: $reqEncodingName';
        await sendImmediateError(
          501,
          _errorHeaders(RpcErrorCode.unimplemented, msg),
          Uint8List.fromList(utf8.encode(msg)),
        );
        return;
      }

      // Negotiate response compression
      final resCodec = _codecs.negotiate(
        _responseCompression,
        requestHeaders.get(headerSkirAcceptEncoding),
      );

      // Parse deadline from skir-timeout
      DateTime? deadline;
      final timeoutHeader = requestHeaders.getFirst(headerSkirTimeout);
      if (timeoutHeader != null && timeoutHeader.isNotEmpty) {
        final parsed = parseSkirTimeout(timeoutHeader);
        if (parsed != null) {
          deadline = DateTime.now().add(parsed);
          if (parsed <= Duration.zero) {
            cancelSource.cancel('Deadline exceeded');
          } else {
            deadlineTimer = Timer(parsed, () {
              cancelSource.cancel('Deadline exceeded');
            });
          }
        }
      }

      var headersFlushed = false;
      final responseHeadersBuilder = HeadersBuilder();
      final responseTrailersBuilder = HeadersBuilder();

      void flushHeaders() {
        if (headersFlushed) return;
        headersFlushed = true;
        final outHeaders =
            HeadersBuilder()..set('content-type', contentTypeSkir);
        if (resCodec.name != 'identity') {
          outHeaders.set(headerSkirEncoding, resCodec.name);
        }
        final acceptEnc = _codecs.acceptEncodingHeader;
        if (acceptEnc.isNotEmpty) {
          outHeaders.set(headerSkirAcceptEncoding, acceptEnc);
        }
        for (final entry in responseHeadersBuilder.entries) {
          outHeaders.append(entry.key, entry.value);
        }
        sendHeaders(200, outHeaders.build());
      }

      // Decode incoming framed messages
      final decodedRequests = _decodeIncomingFrames(
        chunks: requestChunks,
        reqCodec: reqCodec,
        serializer: registered.method.requestSerializer,
      );

      ServerCallContext<AuthMeta>? ctx;
      Stream<dynamic> responseStream;

      if (registered.isInternal) {
        responseStream = registered.invokeInternal!(
          decodedRequests,
          cancelSource.token,
        );
      } else {
        // Authenticate
        late final AuthMeta auth;
        if (_authExtractor == null) {
          auth = null as AuthMeta;
        } else {
          try {
            auth = await _authExtractor(requestHeaders, peerCertificate);
          } catch (e, st) {
            final rpcErr = _normalizeError(e, st, registered.method, null);
            flushHeaders();
            _writeEosFrame(
              sendChunk,
              resCodec,
              EndOfStreamEnvelope(
                code: rpcErr.code.wireNumber,
                message: rpcErr.message,
                details: rpcErr.rawDetails,
                trailers: responseTrailersBuilder.build().mergedWith(
                  rpcErr.headers,
                ),
              ),
            );
            await endResponse();
            return;
          }
        }

        ctx = ServerCallContext<AuthMeta>(
          method: registered.method,
          auth: auth,
          requestHeaders: requestHeaders,
          responseHeaders: responseHeadersBuilder,
          responseTrailers: responseTrailersBuilder,
          deadline: deadline,
          tlsPeerCertificate: peerCertificate,
          remoteAddress: remoteAddress,
          cancellationToken: cancelSource.token,
          flushHeadersCallback: flushHeaders,
        );

        // Build interceptor chain
        Stream<dynamic> Function(Stream<dynamic>) pipeline =
            (Stream<dynamic> reqs) => registered.invoke!(reqs, ctx!);
        for (var i = _interceptors.length - 1; i >= 0; i--) {
          final interceptor = _interceptors[i];
          final next = pipeline;
          pipeline =
              (Stream<dynamic> reqs) => interceptor(
                ServerInterceptCall<AuthMeta>(context: ctx!, requests: reqs),
                next,
              );
        }
        responseStream = pipeline(decodedRequests);
      }

      try {
        await for (final responseMsg in responseStream) {
          if (cancelSource.isCancelled) {
            throw RpcError(
              deadline != null && !DateTime.now().isBefore(deadline)
                  ? RpcErrorCode.deadlineExceeded
                  : RpcErrorCode.cancelled,
              cancelSource.token.reason ?? 'Call cancelled',
            );
          }
          flushHeaders();
          final payloadBytes = registered.method.responseSerializer.toBytes(
            responseMsg,
          );
          if (payloadBytes.length > _maxSendMessageBytes) {
            throw RpcError(
              RpcErrorCode.resourceExhausted,
              'Response message of ${payloadBytes.length} bytes exceeds '
              'maxSendMessageBytes ($_maxSendMessageBytes)',
            );
          }
          var flags = 0;
          var wireBytes = payloadBytes;
          if (resCodec.name != 'identity' &&
              payloadBytes.length >= _minCompressionBytes) {
            wireBytes = resCodec.compress(payloadBytes);
            flags |= frameFlagCompressed;
          }
          sendChunk(encodeFrame(flags, wireBytes));
        }

        if (cancelSource.isCancelled) {
          throw RpcError(
            deadline != null && !DateTime.now().isBefore(deadline)
                ? RpcErrorCode.deadlineExceeded
                : RpcErrorCode.cancelled,
            cancelSource.token.reason ?? 'Call cancelled',
          );
        }

        flushHeaders();
        _writeEosFrame(
          sendChunk,
          resCodec,
          EndOfStreamEnvelope(
            code: 0,
            trailers: responseTrailersBuilder.build(),
          ),
        );
        await endResponse();
      } catch (e, st) {
        final rpcErr = _normalizeError(e, st, registered.method, ctx);
        flushHeaders();
        _writeEosFrame(
          sendChunk,
          resCodec,
          EndOfStreamEnvelope(
            code: rpcErr.code.wireNumber,
            message: rpcErr.message,
            details: rpcErr.rawDetails,
            trailers: responseTrailersBuilder.build().mergedWith(
              rpcErr.headers,
            ),
          ),
        );
        await endResponse();
      }
    } finally {
      deadlineTimer?.cancel();
      _inFlightCalls--;
      if (_inFlightCalls == 0 &&
          _drainCompleter != null &&
          !_drainCompleter!.isCompleted) {
        _drainCompleter!.complete();
      }
    }
  }

  Stream<dynamic> _decodeIncomingFrames({
    required Stream<Uint8List> chunks,
    required CompressionCodec reqCodec,
    required Serializer<dynamic> serializer,
  }) async* {
    final decoder = FrameDecoder(
      maxReceiveMessageBytes: _maxReceiveMessageBytes,
    );
    await for (final chunk in chunks) {
      final frames = decoder.addChunk(chunk);
      for (final frame in frames) {
        if (frame.isEndStream) {
          continue;
        }
        final Uint8List payload;
        if (frame.isCompressed) {
          if (reqCodec.name == 'identity') {
            throw RpcError(
              RpcErrorCode.internal,
              'Received compressed frame without skir-encoding header',
            );
          }
          payload = reqCodec.decompress(frame.payload, _maxReceiveMessageBytes);
        } else {
          payload = frame.payload;
        }
        try {
          yield serializer.fromBytes(
            payload,
            keepUnrecognizedValues: _keepUnrecognizedValues,
            maxNestingDepth: _maxNestingDepth,
          );
        } catch (e) {
          throw RpcError(
            RpcErrorCode.invalidArgument,
            'Failed to deserialize request message: $e',
            cause: e,
          );
        }
      }
    }
    decoder.verifyEndOfStream();
  }

  void _writeEosFrame(
    void Function(Uint8List) sendChunk,
    CompressionCodec resCodec,
    EndOfStreamEnvelope envelope,
  ) {
    final payload = envelope.toUtf8Bytes();
    sendChunk(encodeFrame(frameFlagEndStream, payload));
  }

  Future<_SimpleResponse> _handleSimpleUnary({
    required String httpMethod,
    required String rawQuery,
    required Uint8List bodyBytes,
    required Headers requestHeaders,
    required CancellationSource cancelSource,
    required X509Certificate? peerCertificate,
    required String? remoteAddress,
  }) async {
    final String requestBody;
    if (httpMethod == 'GET') {
      try {
        requestBody = Uri.decodeComponent(rawQuery);
      } catch (_) {
        return _SimpleResponse.plain(400, 'bad request: invalid query string');
      }
    } else {
      requestBody = utf8.decode(bodyBytes, allowMalformed: true);
    }

    if (requestBody.isEmpty || requestBody == 'studio') {
      if (!_exposeSchema) {
        return _SimpleResponse.plain(404, 'not found');
      }
      return _SimpleResponse(
        statusCode: 200,
        headers: Headers.of({'content-type': 'text/html; charset=utf-8'}),
        body: Uint8List.fromList(
          utf8.encode(_buildStudioHtml(_studioAppJsUrl)),
        ),
      );
    }

    if (requestBody == 'list') {
      if (!_exposeSchema) {
        return _SimpleResponse.plain(404, 'not found');
      }
      final methodsList = <Map<String, dynamic>>[];
      for (final reg in _methods.values) {
        if (reg.isInternal) continue;
        final m = reg.method;
        final entry = <String, dynamic>{
          'method': m.name,
          'number': m.number,
          'request': m.requestSerializer.typeDescriptor.asJson,
          'response': m.responseSerializer.typeDescriptor.asJson,
          'requestStream': m.requestStream,
          'responseStream': m.responseStream,
        };
        if (m.doc.isNotEmpty) {
          entry['doc'] = m.doc;
        }
        methodsList.add(entry);
      }
      const encoder = JsonEncoder.withIndent('  ');
      final jsonText = encoder.convert({'methods': methodsList});
      return _SimpleResponse(
        statusCode: 200,
        headers: Headers.of({'content-type': 'application/json'}),
        body: Uint8List.fromList(utf8.encode(jsonText)),
      );
    }

    // Parse simple unary invocation (JSON object or colon-separated)
    final String methodName;
    final int? methodNumber;
    final String format;
    final dynamic requestData;
    final bool requestDataIsJson;

    final firstChar = requestBody[0];
    if (firstChar == '{' || firstChar.trim().isEmpty) {
      if (_maxNestingDepth >= 0) {
        try {
          internal__expectJsonDepthWithinLimit(
            requestBody,
            _maxNestingDepth + 1,
          );
        } catch (e) {
          return _SimpleResponse.plain(400, 'bad request: $e');
        }
      }
      final dynamic decoded;
      try {
        decoded = jsonDecode(requestBody);
      } catch (_) {
        return _SimpleResponse.plain(400, 'bad request: invalid JSON');
      }
      if (decoded is! Map) {
        return _SimpleResponse.plain(400, 'bad request: expected JSON object');
      }
      final methodField = decoded['method'];
      if (methodField == null) {
        return _SimpleResponse.plain(
          400,
          'bad request: missing \'method\' field in JSON',
        );
      }
      if (methodField is String) {
        methodName = methodField;
        methodNumber = null;
      } else if (methodField is int) {
        methodName = '?';
        methodNumber = methodField;
      } else {
        return _SimpleResponse.plain(
          400,
          'bad request: \'method\' field must be a string or an integer',
        );
      }
      if (!decoded.containsKey('request')) {
        return _SimpleResponse.plain(
          400,
          'bad request: missing \'request\' field in JSON',
        );
      }
      format = 'readable';
      requestData = decoded['request'];
      requestDataIsJson = true;
    } else {
      final match = RegExp(
        r'^([^:]*):([^:]*):([^:]*):([\s\S]*?)$',
      ).firstMatch(requestBody);
      if (match == null) {
        return _SimpleResponse.plain(
          400,
          'bad request: invalid request format',
        );
      }
      methodName = match.group(1)!;
      final methodNumberStr = match.group(2)!;
      format = match.group(3)!;
      requestData = match.group(4)!;
      requestDataIsJson = false;

      if (methodNumberStr.isNotEmpty) {
        if (!RegExp(r'^-?[0-9]+$').hasMatch(methodNumberStr)) {
          return _SimpleResponse.plain(
            400,
            'bad request: can\'t parse method number',
          );
        }
        methodNumber = int.parse(methodNumberStr);
      } else {
        methodNumber = null;
      }
    }

    // Resolve method
    final _RegisteredMethod<AuthMeta>? registered;
    if (methodNumber != null) {
      registered = _methods[methodNumber];
    } else {
      final matches =
          _methods.values
              .where((m) => !m.isInternal && m.method.name == methodName)
              .toList();
      if (matches.isEmpty) {
        return _SimpleResponse.plain(
          400,
          'bad request: method not found: $methodName',
        );
      }
      if (matches.length > 1) {
        return _SimpleResponse.plain(
          400,
          'bad request: method name \'$methodName\' is ambiguous; '
          'use method number instead',
        );
      }
      registered = matches.first;
    }

    if (registered == null) {
      return _SimpleResponse.plain(
        400,
        'bad request: method not found: $methodName; number: $methodNumber',
      );
    }

    if (registered.method.requestStream || registered.method.responseStream) {
      return _SimpleResponse.plain(
        400,
        'bad request: method ${registered.method.name} is a streaming method; '
        'use StreamingRpcClient',
      );
    }

    final dynamic decodedRequest;
    try {
      if (requestDataIsJson) {
        decodedRequest = registered.method.requestSerializer.fromJson(
          requestData,
          keepUnrecognizedValues: _keepUnrecognizedValues,
        );
      } else {
        decodedRequest = registered.method.requestSerializer.fromJsonCode(
          requestData as String,
          keepUnrecognizedValues: _keepUnrecognizedValues,
          maxNestingDepth: _maxNestingDepth,
        );
      }
    } catch (e) {
      return _SimpleResponse.plain(400, 'bad request: can\'t parse JSON: $e');
    }

    _inFlightCalls++;
    Timer? deadlineTimer;
    try {
      DateTime? deadline;
      final timeoutHeader = requestHeaders.getFirst(headerSkirTimeout);
      if (timeoutHeader != null && timeoutHeader.isNotEmpty) {
        final parsed = parseSkirTimeout(timeoutHeader);
        if (parsed != null) {
          deadline = DateTime.now().add(parsed);
          if (parsed <= Duration.zero) {
            cancelSource.cancel('Deadline exceeded');
          } else {
            deadlineTimer = Timer(parsed, () {
              cancelSource.cancel('Deadline exceeded');
            });
          }
        }
      }

      late final AuthMeta auth;
      if (registered.isInternal || _authExtractor == null) {
        auth = null as AuthMeta;
      } else {
        try {
          auth = await _authExtractor(requestHeaders, peerCertificate);
        } catch (e, st) {
          final rpcErr = _normalizeError(e, st, registered.method, null);
          return _SimpleResponse.fromRpcError(rpcErr);
        }
      }

      final responseHeadersBuilder = HeadersBuilder();
      final responseTrailersBuilder = HeadersBuilder();
      final ctx = ServerCallContext<AuthMeta>(
        method: registered.method,
        auth: auth,
        requestHeaders: requestHeaders,
        responseHeaders: responseHeadersBuilder,
        responseTrailers: responseTrailersBuilder,
        deadline: deadline,
        tlsPeerCertificate: peerCertificate,
        remoteAddress: remoteAddress,
        cancellationToken: cancelSource.token,
        flushHeadersCallback: () {},
      );

      Stream<dynamic> Function(Stream<dynamic>) pipeline =
          (Stream<dynamic> reqs) => registered!.invoke!(reqs, ctx);
      for (var i = _interceptors.length - 1; i >= 0; i--) {
        final interceptor = _interceptors[i];
        final next = pipeline;
        pipeline =
            (Stream<dynamic> reqs) => interceptor(
              ServerInterceptCall<AuthMeta>(context: ctx, requests: reqs),
              next,
            );
      }

      try {
        final responseList =
            await pipeline(Stream<dynamic>.value(decodedRequest)).toList();
        if (responseList.isEmpty) {
          throw RpcError(RpcErrorCode.internal, 'Handler returned no response');
        }
        final readable = format == 'readable';
        final jsonCode = registered.method.responseSerializer.toJsonCode(
          responseList.first,
          readableFlavor: readable,
        );
        final outHeaders = responseHeadersBuilder.build().withSet(
          'content-type',
          'application/json',
        );
        return _SimpleResponse(
          statusCode: 200,
          headers: outHeaders,
          body: Uint8List.fromList(utf8.encode(jsonCode)),
        );
      } catch (e, st) {
        final rpcErr = _normalizeError(e, st, registered.method, ctx);
        return _SimpleResponse.fromRpcError(
          rpcErr,
          extraHeaders: responseHeadersBuilder.build(),
        );
      }
    } finally {
      deadlineTimer?.cancel();
      _inFlightCalls--;
      if (_inFlightCalls == 0 &&
          _drainCompleter != null &&
          !_drainCompleter!.isCompleted) {
        _drainCompleter!.complete();
      }
    }
  }

  _SimpleResponse _handleHealthz(String rawQuery) {
    var service = '';
    if (rawQuery.isNotEmpty) {
      final params = Uri.splitQueryString(rawQuery);
      service = params['service'] ?? '';
    }
    final status = _health.getStatus(service);
    if (status == null) {
      return _SimpleResponse.plain(404, ServingStatus.serviceUnknown.wireValue);
    }
    if (status == ServingStatus.serving) {
      return _SimpleResponse.plain(200, status.wireValue);
    }
    return _SimpleResponse.plain(503, status.wireValue);
  }

  RpcError _normalizeError(
    Object error,
    StackTrace stackTrace,
    AnyMethod<dynamic, dynamic>? method,
    ServerCallContext<AuthMeta>? context,
  ) {
    final info = ServerErrorInfo<AuthMeta>(
      error: error,
      stackTrace: stackTrace,
      method: method,
      context: context,
    );
    _errorLogger(info);

    if (error is RpcError) {
      return error;
    }
    // ignore: deprecated_member_use
    if (error is ServiceError) {
      return RpcError(
        RpcErrorCode.fromHttpStatus(error.statusCode.code),
        error.message ?? error.toString(),
      );
    }
    final expose = _canSendUnknownErrorMessage(info);
    return RpcError(
      RpcErrorCode.internal,
      expose ? 'server error: $error' : 'server error',
      cause: error,
    );
  }

  bool _matchesBasePath(String path) {
    if (_basePath.isEmpty) {
      return path == '/' || path.isEmpty;
    }
    return path == _basePath || path == '$_basePath/';
  }

  int? _parseFramedMethodNumber(String path) {
    String remainder;
    if (_basePath.isEmpty) {
      if (!path.startsWith('/')) return null;
      remainder = path.substring(1);
    } else {
      final prefix = '$_basePath/';
      if (!path.startsWith(prefix)) return null;
      remainder = path.substring(prefix.length);
    }
    if (remainder.isEmpty || remainder.contains('/')) return null;
    final colon = remainder.lastIndexOf(':');
    if (colon < 0 || colon == remainder.length - 1) return null;
    return int.tryParse(remainder.substring(colon + 1));
  }

  Headers _corsPreflightHeaders(Headers reqHeaders) {
    final origin = reqHeaders.getFirst('origin') ?? '*';
    return Headers.of({
      'access-control-allow-origin': origin,
      'access-control-allow-methods': 'GET, POST, OPTIONS',
      'access-control-allow-headers':
          '*, content-type, skir-encoding, skir-accept-encoding, skir-timeout, '
          'skir-status, skir-message, skir-status-details-bin',
      'access-control-expose-headers':
          'content-type, skir-encoding, skir-accept-encoding, skir-timeout, '
          'skir-status, skir-message, skir-status-details-bin',
      'access-control-max-age': '86400',
    });
  }

  Headers _applyCorsHeaders(Headers headers, Headers reqHeaders) {
    final origin = reqHeaders.getFirst('origin') ?? '*';
    return headers
        .withSet('access-control-allow-origin', origin)
        .withSet(
          'access-control-expose-headers',
          'content-type, skir-encoding, skir-accept-encoding, skir-timeout, '
              'skir-status, skir-message, skir-status-details-bin',
        );
  }

  List<Header> _toH2ResponseHeaders(
    int statusCode,
    Headers headers,
    Headers reqHeaders,
  ) {
    final effective =
        _enableCors ? _applyCorsHeaders(headers, reqHeaders) : headers;
    final list = <Header>[Header.ascii(':status', statusCode.toString())];
    for (final entry in effective.entries) {
      if (entry.key == 'connection' ||
          entry.key == 'transfer-encoding' ||
          entry.key == 'keep-alive') {
        continue;
      }
      list.add(Header(utf8.encode(entry.key), utf8.encode(entry.value)));
    }
    return list;
  }

  static Headers _errorHeaders(RpcErrorCode code, String message) {
    return Headers.of({
      'content-type': 'text/plain; charset=utf-8',
      headerSkirStatus: code.code,
      headerSkirMessage: Uri.encodeComponent(message),
    });
  }

  static Future<T> _readSingleRequest<T>(Stream<dynamic> reqs) async {
    final list = await reqs.toList();
    if (list.isEmpty) {
      throw RpcError(
        RpcErrorCode.invalidArgument,
        'Expected 1 request message, received 0',
      );
    }
    return list.first as T;
  }

  static Future<Uint8List> _collectBytes(
    Stream<Uint8List> stream, {
    int? maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in stream) {
      total += chunk.length;
      if (maxBytes != null && total > maxBytes) {
        throw const _PayloadTooLargeException();
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static String? _safeRemoteAddress(Socket socket) {
    try {
      return socket.remoteAddress.address;
    } catch (_) {
      return null;
    }
  }
}

final class _PayloadTooLargeException implements Exception {
  const _PayloadTooLargeException();
}

final class _RegisteredMethod<AuthMeta> {
  final AnyMethod<dynamic, dynamic> method;
  final bool isInternal;
  final Stream<dynamic> Function(
    Stream<dynamic> requests,
    ServerCallContext<AuthMeta> ctx,
  )?
  invoke;
  final Stream<dynamic> Function(
    Stream<dynamic> requests,
    CancellationToken cancelToken,
  )?
  invokeInternal;

  const _RegisteredMethod({
    required this.method,
    this.invoke,
    this.invokeInternal,
    this.isInternal = false,
  });
}

final class _SimpleResponse {
  final int statusCode;
  final Headers headers;
  final Uint8List body;

  const _SimpleResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });

  factory _SimpleResponse.plain(int statusCode, String text) {
    return _SimpleResponse(
      statusCode: statusCode,
      headers: Headers.of({'content-type': 'text/plain; charset=utf-8'}),
      body: Uint8List.fromList(utf8.encode(text)),
    );
  }

  factory _SimpleResponse.fromRpcError(RpcError err, {Headers? extraHeaders}) {
    final hb =
        (extraHeaders ?? Headers.empty).toBuilder()
          ..set('content-type', 'text/plain; charset=utf-8')
          ..set(headerSkirStatus, err.code.code)
          ..set(headerSkirMessage, Uri.encodeComponent(err.message));
    if (err.rawDetails.isNotEmpty) {
      hb.set(
        headerSkirStatusDetailsBin,
        encodeErrorDetailsBase64(err.rawDetails),
      );
    }
    for (final entry in err.headers.entries) {
      hb.append(entry.key, entry.value);
    }
    return _SimpleResponse(
      statusCode: err.code.httpStatus,
      headers: hb.build(),
      body: Uint8List.fromList(utf8.encode(err.message)),
    );
  }
}

String _buildStudioHtml(String studioAppJsUrl) {
  final escapedUrl = const HtmlEscape().convert(studioAppJsUrl);
  return '''<!DOCTYPE html>

<html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>">
    <script src="$escapedUrl"></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>
''';
}
