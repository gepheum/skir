import 'dart:io';

import 'package:skir_client/skir_client.dart';

import 'context.dart';

/// Client-side load balancing policy for multi-endpoint and `dns:///` targets.
enum LoadBalancingPolicy {
  /// Distributes RPCs across healthy resolved endpoints in round-robin order.
  roundRobin,

  /// Routes all RPCs to the first healthy endpoint, failing over to the next
  /// endpoint if it becomes unavailable.
  pickFirst,
}

/// Custom DNS resolver function used by `StreamingRpcClient` for `dns:///`
/// targets. Defaults to [InternetAddress.lookup].
typedef DnsResolver = Future<List<InternetAddress>> Function(String host);

/// Opt-in automatic retry policy for unary RPCs on `StreamingRpcClient`.
final class RetryPolicy {
  /// Maximum total attempts including the initial attempt. Defaults to `3`.
  final int maxAttempts;

  /// Initial backoff delay before the first retry. Defaults to `100ms`.
  final Duration initialBackoff;

  /// Maximum backoff delay between retries. Defaults to `5s`.
  final Duration maxBackoff;

  /// Exponential multiplier applied after each failed attempt. Defaults to `2.0`.
  final double backoffMultiplier;

  /// Random jitter fraction applied to backoff (`0.2` means `+/-20%`).
  /// Defaults to `0.2`.
  final double jitter;

  /// Set of [RpcErrorCode]s eligible for automatic retry.
  /// Defaults to `{RpcErrorCode.unavailable}`.
  final Set<RpcErrorCode> retryableCodes;

  const RetryPolicy({
    this.maxAttempts = 3,
    this.initialBackoff = const Duration(milliseconds: 100),
    this.maxBackoff = const Duration(seconds: 5),
    this.backoffMultiplier = 2.0,
    this.jitter = 0.2,
    this.retryableCodes = const {RpcErrorCode.unavailable},
  });
}

/// Per-call options for `StreamingRpcClient`.
final class CallOptions {
  /// Per-call headers merged over the client's `defaultHeaders`.
  final Headers? headers;

  /// Relative timeout for this call.
  final Duration? timeout;

  /// Absolute deadline for this call.
  final DateTime? deadline;

  /// Optional parent server context. When set, propagates the earliest of
  /// `parentContext.deadline` and this call's deadline, and automatically
  /// cancels this downstream call if `parentContext` is cancelled.
  final ServerCallContext<dynamic>? parentContext;

  /// Optional external cancellation token.
  final CancellationToken? cancellationToken;

  /// Outbound message compression codec name (e.g. `'gzip'`, `'deflate'`,
  /// `'identity'`). Overrides the client's `requestCompression`.
  final String? requestCompression;

  /// Minimum uncompressed payload bytes before compressing a frame.
  /// Overrides the client's `minCompressionBytes`.
  final int? minCompressionBytes;

  /// Per-call retry policy override (unary RPCs only).
  final RetryPolicy? retryPolicy;

  /// Overrides the client's `waitForReady` setting for this call.
  final bool? waitForReady;

  /// Callback invoked when initial response headers are received.
  final void Function(Headers headers)? onHeaders;

  /// Callback invoked when trailing response headers are received.
  final void Function(Headers trailers)? onTrailers;

  const CallOptions({
    this.headers,
    this.timeout,
    this.deadline,
    this.parentContext,
    this.cancellationToken,
    this.requestCompression,
    this.minCompressionBytes,
    this.retryPolicy,
    this.waitForReady,
    this.onHeaders,
    this.onTrailers,
  });

  /// Returns a copy of this [CallOptions] with modified fields.
  CallOptions copyWith({
    Headers? headers,
    Duration? timeout,
    DateTime? deadline,
    ServerCallContext<dynamic>? parentContext,
    CancellationToken? cancellationToken,
    String? requestCompression,
    int? minCompressionBytes,
    RetryPolicy? retryPolicy,
    bool? waitForReady,
    void Function(Headers headers)? onHeaders,
    void Function(Headers trailers)? onTrailers,
  }) {
    return CallOptions(
      headers: headers ?? this.headers,
      timeout: timeout ?? this.timeout,
      deadline: deadline ?? this.deadline,
      parentContext: parentContext ?? this.parentContext,
      cancellationToken: cancellationToken ?? this.cancellationToken,
      requestCompression: requestCompression ?? this.requestCompression,
      minCompressionBytes: minCompressionBytes ?? this.minCompressionBytes,
      retryPolicy: retryPolicy ?? this.retryPolicy,
      waitForReady: waitForReady ?? this.waitForReady,
      onHeaders: onHeaders ?? this.onHeaders,
      onTrailers: onTrailers ?? this.onTrailers,
    );
  }
}

/// TLS / mTLS configuration for `RpcServer`.
final class TlsServerOptions {
  /// Pre-configured Dart [SecurityContext] with server certificate chain and
  /// private key (and trusted CA certificates for mTLS).
  final SecurityContext securityContext;

  /// Whether to request a client certificate during the TLS handshake.
  final bool requestClientCertificate;

  /// Whether to reject connections that do not present a valid client
  /// certificate (mutual TLS). Implies [requestClientCertificate].
  final bool requireClientCert;

  const TlsServerOptions({
    required this.securityContext,
    this.requestClientCertificate = false,
    this.requireClientCert = false,
  });
}

/// TLS / mTLS configuration for `StreamingRpcClient`.
final class TlsClientOptions {
  /// Optional [SecurityContext] with trusted CA certificates and/or client
  /// certificate + private key for mutual TLS.
  final SecurityContext? securityContext;

  /// Optional callback to accept or reject bad/self-signed server certificates.
  final bool Function(X509Certificate certificate)? onBadCertificate;

  const TlsClientOptions({this.securityContext, this.onBadCertificate});
}

/// Bound listening address returned by `RpcServer.listen`.
final class ServerAddress {
  /// Bound host string.
  final String host;

  /// Bound TCP port.
  final int port;

  /// Base path configured on the server (e.g. `''` or `'/myapi'`).
  final String basePath;

  /// Whether TLS is enabled.
  final bool tls;

  const ServerAddress({
    required this.host,
    required this.port,
    required this.basePath,
    required this.tls,
  });

  /// Full base URL for connecting to this server.
  String get url {
    final scheme = tls ? 'https' : 'http';
    final formattedHost = host.contains(':') ? '[$host]' : host;
    return '$scheme://$formattedHost:$port$basePath';
  }

  @override
  String toString() => url;
}

/// Error metadata passed to `RpcServer`'s `errorLogger` and
/// `canSendUnknownErrorMessage`.
final class ServerErrorInfo<AuthMeta> {
  /// The error or exception that was thrown.
  final Object error;

  /// The stack trace, if available.
  final StackTrace? stackTrace;

  /// The method being executed, or `null` if the error occurred before method
  /// dispatch.
  final AnyMethod<dynamic, dynamic>? method;

  /// The server call context, if available.
  final ServerCallContext<AuthMeta>? context;

  const ServerErrorInfo({
    required this.error,
    this.stackTrace,
    this.method,
    this.context,
  });
}

/// Invocation descriptor passed to a [ServerInterceptor].
final class ServerInterceptCall<AuthMeta> {
  /// The per-call context.
  final ServerCallContext<AuthMeta> context;

  /// Incoming decoded request stream (1 element for unary/response-streaming,
  /// 0..N elements for request/bidi-streaming).
  final Stream<dynamic> requests;

  const ServerInterceptCall({required this.context, required this.requests});
}

/// Unified server-side interceptor wrapping both unary and streaming RPCs.
typedef ServerInterceptor<AuthMeta> =
    Stream<dynamic> Function(
      ServerInterceptCall<AuthMeta> call,
      Stream<dynamic> Function(Stream<dynamic> requests) next,
    );

/// Invocation descriptor passed to a [ClientInterceptor].
///
/// [headers] is immutable; use [withHeader] or [withHeaders] to return a
/// modified [ClientInterceptCall] to pass to `next`.
final class ClientInterceptCall {
  /// The method being invoked.
  final AnyMethod<dynamic, dynamic> method;

  /// Immutable outgoing request headers.
  final Headers headers;

  /// Per-call options.
  final CallOptions options;

  const ClientInterceptCall({
    required this.method,
    required this.headers,
    required this.options,
  });

  /// Returns a copy with header [name] set to [value].
  ClientInterceptCall withHeader(String name, String value) {
    return ClientInterceptCall(
      method: method,
      headers: headers.withSet(name, value),
      options: options,
    );
  }

  /// Returns a copy with [headers] replaced.
  ClientInterceptCall withHeaders(Headers headers) {
    return ClientInterceptCall(
      method: method,
      headers: headers,
      options: options,
    );
  }
}

/// Unified client-side interceptor wrapping both unary and streaming RPCs.
typedef ClientInterceptor =
    Stream<dynamic> Function(
      ClientInterceptCall call,
      Stream<dynamic> requests,
      Stream<dynamic> Function(
        ClientInterceptCall call,
        Stream<dynamic> requests,
      )
      next,
    );
