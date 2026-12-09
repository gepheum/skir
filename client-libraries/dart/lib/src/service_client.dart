part of "../skir_client.dart";

/// Lightweight HTTP/1.1 unary SkirRPC client built on `dart:io` [HttpClient].
///
/// Compatible with **both** HTTP/1.1 SkirRPC services ([Service]) and
/// standalone HTTP/2 SkirRPC servers (`RpcServer` in `skir_rpc`).
///
/// Always sends HTTP `POST` requests with compact dense JSON bodies and decodes
/// structured SkirRPC error headers (`skir-status`, `skir-message`,
/// `skir-status-details-bin`) when present.
///
/// For streaming RPCs (response-streaming, request-streaming, bidirectional),
/// HTTP/2 multiplexing, message compression, client interceptors, trailing
/// headers, connection pooling, `dns:///` load balancing, and typed `RpcError`
/// details over HTTP/2, use `StreamingRpcClient` from
/// `package:skir_rpc/skir_rpc.dart`.
class SimpleRpcClient {
  final Uri _serviceUri;
  final Headers _defaultHeaders;
  final Duration? _defaultTimeout;
  final bool _keepUnrecognizedValues;
  final HttpClient _httpClient;
  final bool _ownsHttpClient;

  /// Creates a new [SimpleRpcClient] targeting [serviceUrl].
  ///
  /// [serviceUrl] must be a valid `http://` or `https://` URL without a query
  /// string or fragment.
  ///
  /// [defaultHeaders] are sent with every request (per-call `headers` override
  /// matching header names).
  ///
  /// [defaultTimeout] specifies a default timeout for requests when neither
  /// `timeout` nor `deadline` is provided per call.
  ///
  /// [keepUnrecognizedValues] controls whether to keep unrecognized values when
  /// deserializing responses. Defaults to `true`.
  SimpleRpcClient(
    String serviceUrl, {
    Headers? defaultHeaders,
    Duration? defaultTimeout,
    bool keepUnrecognizedValues = true,
    HttpClient? httpClient,
  })  : _serviceUri = _validateServiceUrl(serviceUrl),
        _defaultHeaders = defaultHeaders ?? Headers.empty,
        _defaultTimeout = defaultTimeout,
        _keepUnrecognizedValues = keepUnrecognizedValues,
        _httpClient = httpClient ?? HttpClient(),
        _ownsHttpClient = httpClient == null;

  static Uri _validateServiceUrl(String serviceUrl) {
    final uri = Uri.tryParse(serviceUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw ArgumentError(
        'Service URL must be a valid http:// or https:// URL: $serviceUrl',
      );
    }
    if (uri.hasQuery) {
      throw ArgumentError('Service URL must not contain a query string');
    }
    if (uri.hasFragment) {
      throw ArgumentError('Service URL must not contain a fragment');
    }
    return uri;
  }

  /// Invokes a unary remote [method] with [request] over HTTP/1.1 `POST`.
  ///
  /// Throws [RpcError] on transport failure, timeout, or non-2xx HTTP status.
  Future<Response> invokeRemote<Request, Response>(
    Method<Request, Response> method,
    Request request, {
    Headers? headers,
    Duration? timeout,
    DateTime? deadline,
    void Function(Headers headers)? onHeaders,
  }) async {
    final effectiveTimeout = _computeEffectiveTimeout(
      timeout: timeout,
      deadline: deadline,
      defaultTimeout: _defaultTimeout,
    );
    if (effectiveTimeout != null && effectiveTimeout <= Duration.zero) {
      throw RpcError(RpcErrorCode.deadlineExceeded, 'Deadline exceeded');
    }

    final requestJson = method.requestSerializer.toJsonCode(request);
    final requestBody = '${method.name}:${method.number}::$requestJson';
    final requestBodyBytes = utf8.encode(requestBody);

    var mergedHeaders = headers != null
        ? _defaultHeaders.overriddenWith(headers)
        : _defaultHeaders;
    if (effectiveTimeout != null && !mergedHeaders.has('skir-timeout')) {
      mergedHeaders = mergedHeaders.withSet(
        'skir-timeout',
        _formatSimpleSkirTimeout(effectiveTimeout),
      );
    }

    Future<Response> execute() async {
      final HttpClientRequest httpRequest;
      try {
        httpRequest = await _httpClient.postUrl(_serviceUri);
      } on SocketException catch (e) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'Connection failed: ${e.message}',
          cause: e,
        );
      } on HandshakeException catch (e) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'TLS handshake failed: ${e.message}',
          cause: e,
        );
      } on HttpException catch (e) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'HTTP request failed: ${e.message}',
          cause: e,
        );
      } catch (e) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'Request failed: $e',
          cause: e,
        );
      }

      httpRequest.headers.set(
        HttpHeaders.contentTypeHeader,
        'text/plain; charset=utf-8',
      );
      for (final entry in mergedHeaders.entries) {
        if (entry.key == 'content-length') continue;
        httpRequest.headers.add(entry.key, entry.value);
      }
      httpRequest.contentLength = requestBodyBytes.length;
      httpRequest.add(requestBodyBytes);

      final HttpClientResponse httpResponse;
      try {
        httpResponse = await httpRequest.close();
      } on SocketException catch (e) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'Connection error: ${e.message}',
          cause: e,
        );
      } on HttpException catch (e) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'HTTP error: ${e.message}',
          cause: e,
        );
      } catch (e) {
        throw RpcError(
          RpcErrorCode.unavailable,
          'Transport error: $e',
          cause: e,
        );
      }

      final respHeadersBuilder = HeadersBuilder();
      httpResponse.headers.forEach((name, values) {
        for (final value in values) {
          respHeadersBuilder.append(name, value);
        }
      });
      final responseHeaders = respHeadersBuilder.build();
      if (onHeaders != null) {
        onHeaders(responseHeaders);
      }

      final bodyBuilder = BytesBuilder(copy: false);
      await for (final chunk in httpResponse) {
        bodyBuilder.add(chunk);
      }
      final bodyBytes = bodyBuilder.takeBytes();

      if (httpResponse.statusCode >= 200 && httpResponse.statusCode <= 299) {
        try {
          return method.responseSerializer.fromBytes(
            bodyBytes,
            keepUnrecognizedValues: _keepUnrecognizedValues,
          );
        } catch (e) {
          throw RpcError(
            RpcErrorCode.dataLoss,
            'Failed to decode response: $e',
            headers: responseHeaders,
            cause: e,
          );
        }
      }

      throw _decodeHttpError(
        httpResponse.statusCode,
        responseHeaders,
        bodyBytes,
      );
    }

    if (effectiveTimeout != null) {
      try {
        return await execute().timeout(effectiveTimeout);
      } on TimeoutException catch (e) {
        throw RpcError(
          RpcErrorCode.deadlineExceeded,
          'Request timed out after ${effectiveTimeout.inMilliseconds}ms',
          cause: e,
        );
      }
    }
    return execute();
  }

  static Duration? _computeEffectiveTimeout({
    Duration? timeout,
    DateTime? deadline,
    Duration? defaultTimeout,
  }) {
    Duration? effective = timeout;
    if (deadline != null) {
      final remaining = deadline.difference(DateTime.now());
      if (effective == null || remaining < effective) {
        effective = remaining;
      }
    }
    if (effective == null && defaultTimeout != null) {
      effective = defaultTimeout;
    }
    return effective;
  }

  static String _formatSimpleSkirTimeout(Duration duration) {
    final ms = duration.inMilliseconds;
    if (ms <= 0) return '1m';
    if (ms <= 99999999) return '${ms}m';
    final seconds = (ms + 999) ~/ 1000;
    return '${seconds}S';
  }

  static RpcError _decodeHttpError(
    int statusCode,
    Headers responseHeaders,
    Uint8List bodyBytes,
  ) {
    // Check structured SkirRPC error headers first.
    RpcErrorCode? code;
    final skirStatus = responseHeaders.getFirst('skir-status');
    if (skirStatus != null && skirStatus.isNotEmpty) {
      final parsedInt = int.tryParse(skirStatus.trim());
      if (parsedInt != null) {
        code = RpcErrorCode.fromWireNumber(parsedInt);
      } else {
        code = RpcErrorCode.fromCode(skirStatus.trim());
      }
    }
    code ??= RpcErrorCode.fromHttpStatus(statusCode);

    String message;
    final skirMessage = responseHeaders.getFirst('skir-message');
    if (skirMessage != null && skirMessage.isNotEmpty) {
      try {
        message = Uri.decodeComponent(skirMessage);
      } catch (_) {
        message = skirMessage;
      }
    } else {
      final bodyText = utf8.decode(bodyBytes, allowMalformed: true).trim();
      message = bodyText.isNotEmpty ? bodyText : 'HTTP status $statusCode';
    }

    List<RpcErrorDetail>? details;
    final detailsHeader = responseHeaders.getFirst('skir-status-details-bin') ??
        responseHeaders.getFirst('skir-error-details-bin');
    if (detailsHeader != null && detailsHeader.isNotEmpty) {
      try {
        details = decodeErrorDetailsBase64(detailsHeader);
      } catch (_) {
        // Ignore malformed details header and preserve error code + message.
      }
    }

    return RpcError(
      code,
      message,
      headers: responseHeaders,
      details: details,
    );
  }

  /// Closes the underlying [HttpClient] if it was created by this client.
  void close({bool force = false}) {
    if (_ownsHttpClient) {
      _httpClient.close(force: force);
    }
  }
}

/// Exception thrown when an RPC call made via deprecated [ServiceClient] fails.
///
/// This exception encapsulates both network-level errors and server-side
/// failures, providing access to the HTTP status code and error message.
@Deprecated('Use SimpleRpcClient and RpcError instead.')
class RpcException implements Exception {
  /// The HTTP status code associated with the error.
  final int statusCode;

  /// A descriptive error message.
  final String message;

  /// Creates a new RPC exception.
  ///
  /// [statusCode] The HTTP status code (0 for non-HTTP errors)
  /// [message] A descriptive error message
  const RpcException(this.statusCode, this.message);

  @override
  String toString() => 'RpcException($statusCode): $message';
}

/// Sends RPCs to a SkirRPC service.
///
/// Deprecated: use [SimpleRpcClient] (or `StreamingRpcClient` in `skir_rpc`).
@Deprecated('Use SimpleRpcClient instead.')
class ServiceClient {
  final Uri _serviceUri;
  final Map<String, String> _defaultHeaders;
  final http.Client _httpClient;

  /// Creates a new service client.
  ///
  /// [serviceUrl] The base URL of the service. Must not contain a query string.
  /// [defaultHeaders] Default headers to include with every request.
  /// [httpClient] The HTTP client to use. If not provided, a default client will be created.
  ServiceClient(
    String serviceUrl, {
    Map<String, String> defaultHeaders = const {},
    http.Client? httpClient,
  })  : _serviceUri = Uri.parse(serviceUrl),
        _defaultHeaders = {...defaultHeaders},
        _httpClient = httpClient ?? http.Client() {
    if (_serviceUri.hasQuery) {
      throw ArgumentError('Service URL must not contain a query string');
    }
  }

  /// Wraps a method descriptor to create a callable remote method.
  ///
  /// Example:
  /// ```dart
  /// final response = await client.wrap(getFooMethod).invoke(
  ///   GetFooRequest(data: 'example'),
  ///   headers: {'Authorization': 'Bearer token'},
  ///   timeout: Duration(seconds: 30),
  /// );
  /// ```
  // ignore: deprecated_member_use_from_same_package
  RemoteMethodWrapper<Request, Response> wrap<Request, Response>(
    Method<Request, Response> method,
  ) {
    // ignore: deprecated_member_use_from_same_package
    return RemoteMethodWrapper._(method, this);
  }

  Future<Response> _invokeImpl<Request, Response>(
    Method<Request, Response> method,
    Request request,
    Map<String, String> headers,
    Duration? timeout,
  ) async {
    final requestJson = method.requestSerializer.toJsonCode(request);
    final requestBody = [
      method.name,
      method.number.toString(),
      '',
      requestJson,
    ].join(':');

    // Merge headers
    final mergedHeaders = {..._defaultHeaders};

    // Add request-specific headers
    for (final entry in headers.entries) {
      mergedHeaders[entry.key] = entry.value;
    }

    late final http.Response httpResponse;

    try {
      final postRequest = http.Request('POST', _serviceUri)
        ..headers.addAll(mergedHeaders)
        ..body = requestBody;

      final streamedResponse = timeout != null
          ? await _httpClient.send(postRequest).timeout(timeout)
          : await _httpClient.send(postRequest);

      httpResponse = await http.Response.fromStream(streamedResponse);

      if (httpResponse.statusCode >= 200 && httpResponse.statusCode <= 299) {
        final jsonCode = httpResponse.body;
        return method.responseSerializer.fromJsonCode(
          jsonCode,
          keepUnrecognizedValues: true,
        );
      } else {
        var message = '';
        final contentType = httpResponse.headers['content-type'] ?? '';
        if (contentType.toLowerCase().contains('text/plain')) {
          message = ': ${httpResponse.body}';
        }
        // ignore: deprecated_member_use_from_same_package
        throw RpcException(
          httpResponse.statusCode,
          'HTTP status ${httpResponse.statusCode}$message',
        );
      }
    } catch (e) {
      // ignore: deprecated_member_use_from_same_package
      if (e is RpcException) {
        rethrow;
      }
      // Wrap other exceptions as RpcException
      // ignore: deprecated_member_use_from_same_package
      throw RpcException(0, 'Request failed: $e');
    }
  }

  /// Closes the underlying HTTP client.
  ///
  /// This should be called when the service client is no longer needed
  /// to free up resources.
  void close() {
    _httpClient.close();
  }
}

/// A wrapper around a remote service method that provides invocation.
@Deprecated('Use SimpleRpcClient.invokeRemote instead.')
class RemoteMethodWrapper<Request, Response> {
  final Method<Request, Response> _method;
  // ignore: deprecated_member_use_from_same_package
  final ServiceClient _client;

  RemoteMethodWrapper._(this._method, this._client);

  /// Invokes the remote method with the given request.
  Future<Response> invoke(
    Request request, {
    Map<String, String> headers = const {},
    Duration? timeout,
  }) {
    return _client._invokeImpl(_method, request, headers, timeout);
  }
}
