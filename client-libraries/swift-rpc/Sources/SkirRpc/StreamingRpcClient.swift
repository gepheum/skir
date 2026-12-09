import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import NIOSSL
import SkirClient

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

// =============================================================================
// Endpoint Representation
// =============================================================================

struct ResolvedEndpoint: Hashable, Sendable {
  let scheme: String  // "http" or "https"
  let connectHost: String
  let port: Int
  let authority: String  // Host header / SNI
  let basePath: String

  var key: String { "\(scheme)://\(connectHost):\(port)" }
}

private enum TargetSpec: Sendable {
  case staticEndpoints([ResolvedEndpoint])
  case dns(scheme: String, host: String, port: Int, basePath: String)
}

// =============================================================================
// StreamingRpcClient
// =============================================================================

/// Full-duplex multiplexed HTTP/2 SkirRPC client supporting all four RPC modes
/// (unary, response-streaming, request-streaming, bidirectional streaming).
///
/// Supports HTTP/2 connection pooling (scaling up to `maxSessionsPerEndpoint` per endpoint),
/// static multi-endpoint and `dns:///` / `dns+https:///` load balancing (`roundRobin` /
/// `pickFirst`), `waitForReady`, `PING` keepalives, opt-in unary retries (`RetryPolicy`),
/// per-message compression (`gzip`, `deflate`, custom codecs), TLS/mTLS, client interceptors,
/// built-in health checking (`checkHealth` / `watchHealth`), and cascading deadlines and
/// cancellation via `CallOptions.parentContext`.
public final class StreamingRpcClient: @unchecked Sendable {
  private let targetSpec: TargetSpec
  private let defaultHeaders: Headers
  private let requestCompression: String
  private let minCompressionBytes: Int
  private let maxReceiveMessageBytes: Int
  private let maxSendMessageBytes: Int
  private let compressionRegistry: CompressionRegistry
  private let keepUnrecognizedValues: Bool
  private let defaultTimeout: TimeInterval?
  private let waitForReady: Bool
  private let loadBalancingPolicy: LoadBalancingPolicy
  private let maxSessionsPerEndpoint: Int
  private let keepaliveInterval: TimeInterval?
  private let keepaliveTimeout: TimeInterval
  private let dnsRefreshInterval: TimeInterval
  private let dnsResolver: @Sendable (String) async throws -> [String]
  private let retryPolicy: RetryPolicy?
  private let tls: TlsClientOptions?
  private let interceptors: [ClientInterceptor]

  private let eventLoopGroup: MultiThreadedEventLoopGroup
  private let lock = NSLock()
  private var endpoints: [ResolvedEndpoint] = []
  private var sessionsByEndpoint: [String: [H2ClientSession]] = [:]
  private var rrIndex: Int = 0
  private var dnsRefreshTask: Task<Void, Never>?
  private var closed = false

  // MARK: - Initializers

  /// Creates a `StreamingRpcClient` targeting a single URL or DNS URI
  /// (`http://...`, `https://...`, `dns:///host:port/path`, or `dns+https:///host:port/path`).
  ///
  /// - Parameters:
  ///   - target: Server URL or `dns:///` / `dns+https:///` target URI.
  ///   - defaultHeaders: Static headers sent with every invocation. Per-call `options.headers`
  ///     override matching keys.
  ///   - requestCompression: Default outbound request compression (`"identity"`, `"gzip"`,
  ///     `"deflate"`, or a custom codec name). Defaults to `"identity"`.
  ///   - minCompressionBytes: Minimum payload bytes before compression is applied. Defaults to `256`.
  ///   - maxReceiveMessageBytes: Maximum uncompressed inbound message size. Defaults to `4 MiB`.
  ///   - maxSendMessageBytes: Maximum uncompressed outbound message size. Defaults to `4 MiB`.
  ///   - compressionCodecs: Additional custom ``CompressionCodec`` implementations.
  ///   - keepUnrecognizedValues: Whether to keep unrecognized values when deserializing responses.
  ///     Defaults to `true`.
  ///   - defaultTimeout: Optional default per-call timeout in seconds.
  ///   - waitForReady: When `true`, retries initial connection establishment with exponential
  ///     backoff until connected, deadline expiry, or cancellation. Defaults to `false`.
  ///   - loadBalancingPolicy: Endpoint selection policy (`roundRobin` or `pickFirst`).
  ///   - maxSessionsPerEndpoint: Maximum HTTP/2 TCP connections per resolved endpoint. Defaults to `4`.
  ///   - keepaliveInterval: Optional interval in seconds between HTTP/2 `PING` keepalives.
  ///   - keepaliveTimeout: Timeout in seconds awaiting a `PING ACK` before closing a dead session.
  ///     Defaults to `5.0`.
  ///   - dnsRefreshInterval: Interval in seconds for periodic background DNS re-resolution.
  ///     Defaults to `30.0`.
  ///   - dnsResolver: Custom async DNS resolver `(host) -> [ipAddress]`. Defaults to system `getaddrinfo`.
  ///   - retryPolicy: Optional opt-in ``RetryPolicy`` for unary RPCs.
  ///   - tls: Optional TLS / mTLS client configuration.
  ///   - interceptors: Client interceptors executed in order around every call.
  public convenience init(
    target: String,
    defaultHeaders: Headers = .empty,
    requestCompression: String = "identity",
    minCompressionBytes: Int = defaultMinCompressionBytes,
    maxReceiveMessageBytes: Int = defaultMaxMessageBytes,
    maxSendMessageBytes: Int = defaultMaxMessageBytes,
    compressionCodecs: [any CompressionCodec] = [],
    keepUnrecognizedValues: Bool = true,
    defaultTimeout: TimeInterval? = nil,
    waitForReady: Bool = false,
    loadBalancingPolicy: LoadBalancingPolicy = .roundRobin,
    maxSessionsPerEndpoint: Int = 4,
    keepaliveInterval: TimeInterval? = nil,
    keepaliveTimeout: TimeInterval = 5.0,
    dnsRefreshInterval: TimeInterval = 30.0,
    dnsResolver: (@Sendable (String) async throws -> [String])? = nil,
    retryPolicy: RetryPolicy? = nil,
    tls: TlsClientOptions? = nil,
    interceptors: [ClientInterceptor] = []
  ) throws {
    try self.init(
      targets: [target],
      defaultHeaders: defaultHeaders,
      requestCompression: requestCompression,
      minCompressionBytes: minCompressionBytes,
      maxReceiveMessageBytes: maxReceiveMessageBytes,
      maxSendMessageBytes: maxSendMessageBytes,
      compressionCodecs: compressionCodecs,
      keepUnrecognizedValues: keepUnrecognizedValues,
      defaultTimeout: defaultTimeout,
      waitForReady: waitForReady,
      loadBalancingPolicy: loadBalancingPolicy,
      maxSessionsPerEndpoint: maxSessionsPerEndpoint,
      keepaliveInterval: keepaliveInterval,
      keepaliveTimeout: keepaliveTimeout,
      dnsRefreshInterval: dnsRefreshInterval,
      dnsResolver: dnsResolver,
      retryPolicy: retryPolicy,
      tls: tls,
      interceptors: interceptors
    )
  }

  /// Creates a `StreamingRpcClient` targeting one or more static URLs (or a single `dns:///` URI).
  public init(
    targets: [String],
    defaultHeaders: Headers = .empty,
    requestCompression: String = "identity",
    minCompressionBytes: Int = defaultMinCompressionBytes,
    maxReceiveMessageBytes: Int = defaultMaxMessageBytes,
    maxSendMessageBytes: Int = defaultMaxMessageBytes,
    compressionCodecs: [any CompressionCodec] = [],
    keepUnrecognizedValues: Bool = true,
    defaultTimeout: TimeInterval? = nil,
    waitForReady: Bool = false,
    loadBalancingPolicy: LoadBalancingPolicy = .roundRobin,
    maxSessionsPerEndpoint: Int = 4,
    keepaliveInterval: TimeInterval? = nil,
    keepaliveTimeout: TimeInterval = 5.0,
    dnsRefreshInterval: TimeInterval = 30.0,
    dnsResolver: (@Sendable (String) async throws -> [String])? = nil,
    retryPolicy: RetryPolicy? = nil,
    tls: TlsClientOptions? = nil,
    interceptors: [ClientInterceptor] = []
  ) throws {
    guard !targets.isEmpty else {
      throw RpcError(.invalidArgument, "StreamingRpcClient requires at least one target URL")
    }
    let spec = try parseTargets(targets)
    self.targetSpec = spec
    self.defaultHeaders = defaultHeaders
    self.requestCompression = requestCompression
    self.minCompressionBytes = minCompressionBytes
    self.maxReceiveMessageBytes = maxReceiveMessageBytes
    self.maxSendMessageBytes = maxSendMessageBytes
    self.compressionRegistry = CompressionRegistry(customCodecs: compressionCodecs)
    self.keepUnrecognizedValues = keepUnrecognizedValues
    self.defaultTimeout = defaultTimeout
    self.waitForReady = waitForReady
    self.loadBalancingPolicy = loadBalancingPolicy
    self.maxSessionsPerEndpoint = max(1, maxSessionsPerEndpoint)
    self.keepaliveInterval = keepaliveInterval
    self.keepaliveTimeout = keepaliveTimeout
    self.dnsRefreshInterval = max(0.1, dnsRefreshInterval)
    self.dnsResolver = dnsResolver ?? defaultSystemDnsResolver
    self.retryPolicy = retryPolicy
    self.tls = tls
    self.interceptors = interceptors
    self.eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: max(2, System.coreCount))

    if case .staticEndpoints(let eps) = spec {
      self.endpoints = eps
    } else {
      startDnsRefreshLoop()
    }
  }

  // MARK: - Connection Pre-Warming & Lifecycle

  /// Pre-warms DNS resolution (if using `dns:///`) and establishes an initial HTTP/2 session.
  public func connect() async throws {
    try await ensureEndpointsResolved()
    _ = try await acquireSession(waitForReady: waitForReady, deadlineEpochMs: nil)
  }

  /// Closes all pooled HTTP/2 sessions, stops DNS refresh tasks, and shuts down the event loop group.
  public func close() async {
    let result: (sessions: [H2ClientSession], refreshTask: Task<Void, Never>?)? = lock.withLock {
      if closed {
        return nil
      }
      closed = true
      let rt = dnsRefreshTask
      dnsRefreshTask = nil
      let s = sessionsByEndpoint.values.flatMap { $0 }
      sessionsByEndpoint.removeAll()
      return (s, rt)
    }
    guard let (sessions, refreshTask) = result else {
      return
    }

    refreshTask?.cancel()
    for s in sessions {
      await s.close()
    }
    try? await eventLoopGroup.shutdownGracefully()
  }

  // MARK: - 1. Unary RPC

  /// Invokes a **unary** RPC method (with optional automatic retries via `retryPolicy`).
  public func invokeRemote<Req: Sendable, Res: Sendable>(
    _ method: SkirClient.Method<Req, Res>,
    request: Req,
    options: CallOptions = CallOptions()
  ) async throws -> Res {
    let effectiveRetry = options.retryPolicy ?? retryPolicy
    let maxAttempts = effectiveRetry?.maxAttempts ?? 1
    let deadlineEpochMs = resolveDeadlineEpochMs(options: options)

    var lastError: Error?
    for attempt in 1...maxAttempts {
      if Task.isCancelled || (options.parentContext?.cancellationToken.isCancelled ?? false) {
        throw RpcError(.cancelled, "Call cancelled")
      }
      if let deadlineEpochMs, nowEpochMs() >= deadlineEpochMs {
        throw RpcError(.deadlineExceeded, "Deadline exceeded calling \(method.name)")
      }
      do {
        return try await invokeUnaryOnce(
          method: method,
          request: request,
          options: options,
          deadlineEpochMs: deadlineEpochMs
        )
      } catch let err as RpcError {
        lastError = err
        guard let policy = effectiveRetry,
          attempt < maxAttempts,
          policy.retryableCodes.contains(err.code)
        else {
          throw err
        }
        let delay = computeRetryBackoff(policy: policy, attempt: attempt)
        if let deadlineEpochMs {
          let remainingSecs = Double(deadlineEpochMs - nowEpochMs()) / 1000.0
          if remainingSecs <= 0 || delay >= remainingSecs {
            throw RpcError(.deadlineExceeded, "Deadline exceeded during retry of \(method.name)")
          }
        }
        let ns = UInt64(max(1, delay * 1_000_000_000))
        try? await Task.sleep(nanoseconds: ns)
      } catch {
        throw error
      }
    }
    throw lastError ?? RpcError(.unknown, "Unary call failed")
  }

  private func invokeUnaryOnce<Req: Sendable, Res: Sendable>(
    method: SkirClient.Method<Req, Res>,
    request: Req,
    options: CallOptions,
    deadlineEpochMs: Int64?
  ) async throws -> Res {
    let resultBox = ClientResultBox<Res>()
    let mergedHeaders = defaultHeaders.overridden(with: options.headers)
    let call = ClientInterceptCall(
      methodName: method.name,
      methodNumber: method.number,
      requestStream: false,
      responseStream: false,
      headers: mergedHeaders,
      timeout: options.timeout,
      deadline: deadlineEpochMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
    )

    try await runClientInterceptors(call: call) { finalCall in
      let streamHandle = try await self.openLowLevelStream(
        methodName: method.name,
        methodNumber: method.number,
        headers: finalCall.headers,
        options: options,
        deadlineEpochMs: deadlineEpochMs
      )

      let reqBytes = Array(method.requestSerializer.toJson(request, readable: false).utf8)
      try await streamHandle.sendMessage(reqBytes, endStream: true)

      let cancelParent = options.parentContext?.cancellationToken
      let response: Res = try await withTaskCancellationHandler {
        cancelParent?.onCancel { streamHandle.cancel(reason: "parent_cancelled") }
        var firstMsg: [UInt8]? = nil
        for try await msg in streamHandle.inboundMessages {
          if firstMsg == nil {
            firstMsg = msg
          }
        }
        guard let payload = firstMsg else {
          throw RpcError(.dataLoss, "Server closed unary RPC \(method.name) without a response")
        }
        do {
          return try method.responseSerializer.fromBytes(
            payload, keepUnrecognized: self.keepUnrecognizedValues)
        } catch {
          throw RpcError(.dataLoss, "Failed to decode response for \(method.name): \(error)")
        }
      } onCancel: {
        streamHandle.cancel(reason: "task_cancelled")
      }
      resultBox.value = response
    }

    guard let value = resultBox.value else {
      throw RpcError(.internal, "Missing unary response")
    }
    return value
  }

  // MARK: - 2. Response-Streaming RPC

  /// Invokes a **response-streaming** (server-streaming) RPC method.
  ///
  /// Exiting the `for try await` loop early automatically sends HTTP/2 `RST_STREAM(CANCEL)`
  /// to the server.
  public func invokeRemote<Req: Sendable, Res: Sendable>(
    _ method: ResponseStreamingMethod<Req, Res>,
    request: Req,
    options: CallOptions = CallOptions()
  ) -> ServerStreamingCall<Res> {
    let deadlineEpochMs = resolveDeadlineEpochMs(options: options)
    let cancelRef = CancelRef()
    let headersPromise = AsyncValuePromise<Headers>()
    let trailersPromise = AsyncValuePromise<Headers>()

    var wrappedOptions = options
    let origOnHeaders = options.onHeaders
    let origOnTrailers = options.onTrailers
    wrappedOptions.onHeaders = { h in
      headersPromise.resolve(h)
      origOnHeaders?(h)
    }
    wrappedOptions.onTrailers = { t in
      trailersPromise.resolve(t)
      origOnTrailers?(t)
    }

    let finalOptions = wrappedOptions
    let stream = AsyncThrowingStream<Res, Error> { continuation in
      let task = Task {
        let mergedHeaders = self.defaultHeaders.overridden(with: finalOptions.headers)
        let call = ClientInterceptCall(
          methodName: method.name,
          methodNumber: method.number,
          requestStream: false,
          responseStream: true,
          headers: mergedHeaders,
          timeout: finalOptions.timeout,
          deadline: deadlineEpochMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        )

        do {
          try await self.runClientInterceptors(call: call) { finalCall in
            let handle = try await self.openLowLevelStream(
              methodName: method.name,
              methodNumber: method.number,
              headers: finalCall.headers,
              options: finalOptions,
              deadlineEpochMs: deadlineEpochMs
            )
            cancelRef.set { reason in
              handle.cancel(reason: reason)
            }
            finalOptions.parentContext?.cancellationToken.onCancel {
              handle.cancel(reason: "parent_cancelled")
            }

            let reqBytes = Array(method.requestSerializer.toJson(request, readable: false).utf8)
            try await handle.sendMessage(reqBytes, endStream: true)

            for try await payload in handle.inboundMessages {
              let item: Res
              do {
                item = try method.responseSerializer.fromBytes(
                  payload, keepUnrecognized: self.keepUnrecognizedValues)
              } catch {
                throw RpcError(
                  .dataLoss, "Failed to decode response item for \(method.name): \(error)")
              }
              continuation.yield(item)
            }
          }
          headersPromise.resolveIfUnset(.empty)
          trailersPromise.resolveIfUnset(.empty)
          continuation.finish()
        } catch {
          headersPromise.resolveIfUnset(.empty)
          trailersPromise.resolveIfUnset(.empty)
          continuation.finish(throwing: error)
        }
      }

      continuation.onTermination = { _ in
        cancelRef.cancel(reason: "consumer_terminated")
        task.cancel()
      }
    }

    return ServerStreamingCall(
      stream: stream,
      cancelHandler: { reason in
        cancelRef.cancel(reason: reason)
      },
      headersFuture: { await headersPromise.value },
      trailersFuture: { await trailersPromise.value }
    )
  }

  // MARK: - 3. Request-Streaming RPC

  /// Invokes a **request-streaming** (client-streaming) RPC with an array of requests.
  public func invokeRemote<Req: Sendable, Res: Sendable>(
    _ method: RequestStreamingMethod<Req, Res>,
    requests: [Req],
    options: CallOptions = CallOptions()
  ) async throws -> Res {
    let writable = openStream(method, options: options)
    for req in requests {
      try await writable.write(req)
    }
    await writable.end()
    return try await writable.response
  }

  /// Invokes a **request-streaming** (client-streaming) RPC with an `AsyncSequence` of requests.
  public func invokeRemote<Req: Sendable, Res: Sendable, S: AsyncSequence>(
    _ method: RequestStreamingMethod<Req, Res>,
    requests: S,
    options: CallOptions = CallOptions()
  ) async throws -> Res where S.Element == Req {
    let writable = openStream(method, options: options)
    for try await req in requests {
      try await writable.write(req)
    }
    await writable.end()
    return try await writable.response
  }

  /// Opens an imperative push-based **request-streaming** call (`ClientWritableCall`).
  public func openStream<Req: Sendable, Res: Sendable>(
    _ method: RequestStreamingMethod<Req, Res>,
    options: CallOptions = CallOptions()
  ) -> ClientWritableCall<Req, Res> {
    let deadlineEpochMs = resolveDeadlineEpochMs(options: options)
    let headersPromise = AsyncValuePromise<Headers>()
    let trailersPromise = AsyncValuePromise<Headers>()

    var wrappedOptions = options
    let origOnHeaders = options.onHeaders
    let origOnTrailers = options.onTrailers
    wrappedOptions.onHeaders = { h in
      headersPromise.resolve(h)
      origOnHeaders?(h)
    }
    wrappedOptions.onTrailers = { t in
      trailersPromise.resolve(t)
      origOnTrailers?(t)
    }
    let finalOptions = wrappedOptions

    let handleTask = Task<LowLevelH2Stream, Error> {
      let mergedHeaders = self.defaultHeaders.overridden(with: finalOptions.headers)
      let handle = try await self.openLowLevelStream(
        methodName: method.name,
        methodNumber: method.number,
        headers: mergedHeaders,
        options: finalOptions,
        deadlineEpochMs: deadlineEpochMs
      )
      finalOptions.parentContext?.cancellationToken.onCancel {
        handle.cancel(reason: "parent_cancelled")
      }
      return handle
    }

    return ClientWritableCall(
      writeHandler: { req in
        let handle = try await handleTask.value
        let bytes = Array(method.requestSerializer.toJson(req, readable: false).utf8)
        try await handle.sendMessage(bytes, endStream: false)
      },
      endHandler: {
        if let handle = try? await handleTask.value {
          await handle.endSend()
        }
      },
      cancelHandler: { reason in
        Task {
          if let handle = try? await handleTask.value {
            handle.cancel(reason: reason)
          }
        }
      },
      responseFuture: {
        let handle = try await handleTask.value
        var firstMsg: [UInt8]? = nil
        do {
          for try await payload in handle.inboundMessages {
            if firstMsg == nil {
              firstMsg = payload
            }
          }
          headersPromise.resolveIfUnset(.empty)
          trailersPromise.resolveIfUnset(.empty)
        } catch {
          headersPromise.resolveIfUnset(.empty)
          trailersPromise.resolveIfUnset(.empty)
          throw error
        }
        guard let payload = firstMsg else {
          throw RpcError(
            .dataLoss, "Server closed request-streaming RPC \(method.name) without a response")
        }
        do {
          return try method.responseSerializer.fromBytes(
            payload, keepUnrecognized: self.keepUnrecognizedValues)
        } catch {
          throw RpcError(.dataLoss, "Failed to decode response for \(method.name): \(error)")
        }
      },
      headersFuture: { await headersPromise.value },
      trailersFuture: { await trailersPromise.value }
    )
  }

  // MARK: - 4. Bidirectional-Streaming RPC

  /// Opens a full-duplex **bidirectional-streaming** call (`BidiDuplexCall`).
  public func openStream<Req: Sendable, Res: Sendable>(
    _ method: BidiStreamingMethod<Req, Res>,
    options: CallOptions = CallOptions()
  ) -> BidiDuplexCall<Req, Res> {
    let deadlineEpochMs = resolveDeadlineEpochMs(options: options)
    let headersPromise = AsyncValuePromise<Headers>()
    let trailersPromise = AsyncValuePromise<Headers>()

    var wrappedOptions = options
    let origOnHeaders = options.onHeaders
    let origOnTrailers = options.onTrailers
    wrappedOptions.onHeaders = { h in
      headersPromise.resolve(h)
      origOnHeaders?(h)
    }
    wrappedOptions.onTrailers = { t in
      trailersPromise.resolve(t)
      origOnTrailers?(t)
    }
    let finalOptions = wrappedOptions

    let handleTask = Task<LowLevelH2Stream, Error> {
      let mergedHeaders = self.defaultHeaders.overridden(with: finalOptions.headers)
      let handle = try await self.openLowLevelStream(
        methodName: method.name,
        methodNumber: method.number,
        headers: mergedHeaders,
        options: finalOptions,
        deadlineEpochMs: deadlineEpochMs
      )
      finalOptions.parentContext?.cancellationToken.onCancel {
        handle.cancel(reason: "parent_cancelled")
      }
      return handle
    }

    let responseStream = AsyncThrowingStream<Res, Error> { continuation in
      let readerTask = Task {
        do {
          let handle = try await handleTask.value
          for try await payload in handle.inboundMessages {
            let item: Res
            do {
              item = try method.responseSerializer.fromBytes(
                payload, keepUnrecognized: self.keepUnrecognizedValues)
            } catch {
              throw RpcError(
                .dataLoss, "Failed to decode bidi response item for \(method.name): \(error)")
            }
            continuation.yield(item)
          }
          headersPromise.resolveIfUnset(.empty)
          trailersPromise.resolveIfUnset(.empty)
          continuation.finish()
        } catch {
          headersPromise.resolveIfUnset(.empty)
          trailersPromise.resolveIfUnset(.empty)
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in
        readerTask.cancel()
        Task {
          if let handle = try? await handleTask.value {
            handle.cancel(reason: "bidi_consumer_terminated")
          }
        }
      }
    }

    return BidiDuplexCall(
      stream: responseStream,
      writeHandler: { req in
        let handle = try await handleTask.value
        let bytes = Array(method.requestSerializer.toJson(req, readable: false).utf8)
        try await handle.sendMessage(bytes, endStream: false)
      },
      endHandler: {
        if let handle = try? await handleTask.value {
          await handle.endSend()
        }
      },
      cancelHandler: { reason in
        Task {
          if let handle = try? await handleTask.value {
            handle.cancel(reason: reason)
          }
        }
      },
      headersFuture: { await headersPromise.value },
      trailersFuture: { await trailersPromise.value }
    )
  }

  // MARK: - Built-in Health Checking

  /// Invokes the built-in unary `skir.health.Check` (`-1`) health check method.
  public func checkHealth(
    service: String = "",
    options: CallOptions = CallOptions()
  ) async throws -> ServingStatus {
    let raw = try await invokeRemote(healthCheckMethod, request: service, options: options)
    return ServingStatus.parse(raw)
  }

  /// Invokes the built-in response-streaming `skir.health.Watch` (`-2`) health watch method.
  public func watchHealth(
    service: String = "",
    options: CallOptions = CallOptions()
  ) -> ServerStreamingCall<ServingStatus> {
    let rawStream = invokeRemote(healthWatchMethod, request: service, options: options)
    let mapped = AsyncThrowingStream<ServingStatus, Error> { continuation in
      let task = Task {
        do {
          for try await s in rawStream {
            continuation.yield(ServingStatus.parse(s))
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in
        rawStream.cancel(reason: "watch_terminated")
        task.cancel()
      }
    }
    return ServerStreamingCall(
      stream: mapped,
      cancelHandler: { reason in rawStream.cancel(reason: reason) },
      headersFuture: { await rawStream.headers },
      trailersFuture: { await rawStream.trailers }
    )
  }

  // MARK: - Low-Level Stream Creation & Interceptors

  private func runClientInterceptors(
    call: ClientInterceptCall,
    core: @escaping @Sendable (ClientInterceptCall) async throws -> Void
  ) async throws {
    var runner = core
    for interceptor in interceptors.reversed() {
      let next = runner
      runner = { c in
        try await interceptor(c, next)
      }
    }
    try await runner(call)
  }

  private func openLowLevelStream(
    methodName: String,
    methodNumber: Int64,
    headers: Headers,
    options: CallOptions,
    deadlineEpochMs: Int64?
  ) async throws -> LowLevelH2Stream {
    let wfr = options.waitForReady ?? waitForReady
    if let deadlineEpochMs, nowEpochMs() >= deadlineEpochMs {
      throw RpcError(.deadlineExceeded, "Deadline exceeded before opening stream for \(methodName)")
    }

    let reqEncodingName = options.requestCompression ?? requestCompression
    guard let requestCodec = compressionRegistry.codec(named: reqEncodingName) else {
      throw RpcError(.invalidArgument, "Unknown requestCompression codec: \(reqEncodingName)")
    }

    try await ensureEndpointsResolved()
    let (session, endpoint) = try await acquireSession(
      waitForReady: wfr, deadlineEpochMs: deadlineEpochMs)

    let encodedName =
      methodName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? methodName
    let prefix = endpoint.basePath == "/" ? "" : endpoint.basePath
    let fullPath = "\(prefix)/\(encodedName):\(methodNumber)"

    var hpack = HPACKHeaders()
    hpack.add(name: ":method", value: "POST")
    hpack.add(name: ":scheme", value: endpoint.scheme)
    hpack.add(name: ":authority", value: endpoint.authority)
    hpack.add(name: ":path", value: fullPath)
    hpack.add(name: "content-type", value: "application/skir")
    if requestCodec.name != "identity" {
      hpack.add(name: "skir-encoding", value: requestCodec.name)
    }
    let acceptEnc = compressionRegistry.acceptEncodingHeader
    if !acceptEnc.isEmpty {
      hpack.add(name: "skir-accept-encoding", value: acceptEnc)
    }
    if let deadlineEpochMs {
      let remainingSecs = max(0.001, Double(deadlineEpochMs - nowEpochMs()) / 1000.0)
      hpack.add(name: "skir-timeout", value: encodeSkirTimeout(remainingSecs))
    }
    for (k, v) in headers {
      let lower = k.lowercased()
      if lower != "content-type" && lower != "skir-encoding" && lower != "skir-accept-encoding"
        && lower != "skir-timeout" && !lower.hasPrefix(":")
      {
        hpack.add(name: lower, value: v)
      }
    }

    return try await session.openStream(
      requestHeaders: hpack,
      requestCodec: requestCodec,
      compressionRegistry: compressionRegistry,
      minCompressionBytes: minCompressionBytes,
      maxSendMessageBytes: maxSendMessageBytes,
      maxReceiveMessageBytes: maxReceiveMessageBytes,
      deadlineEpochMs: deadlineEpochMs,
      onHeaders: options.onHeaders,
      onTrailers: options.onTrailers
    )
  }

  // MARK: - Endpoint Pool & DNS Refresh

  private func ensureEndpointsResolved() async throws {
    let current = lock.withLock { endpoints }
    if !current.isEmpty {
      return
    }
    if case .dns(let scheme, let host, let port, let basePath) = targetSpec {
      let ips = try await dnsResolver(host)
      guard !ips.isEmpty else {
        throw RpcError(.unavailable, "DNS resolution returned no addresses for \(host)")
      }
      let resolved = ips.map { ip in
        ResolvedEndpoint(
          scheme: scheme,
          connectHost: ip,
          port: port,
          authority: "\(host):\(port)",
          basePath: basePath
        )
      }
      lock.withLock {
        endpoints = resolved
      }
    }
  }

  private func startDnsRefreshLoop() {
    guard case .dns(let scheme, let host, let port, let basePath) = targetSpec else {
      return
    }
    let interval = dnsRefreshInterval
    let resolver = dnsResolver
    let task = Task { [weak self] in
      while !Task.isCancelled {
        let ns = UInt64(max(1, interval * 1_000_000_000))
        try? await Task.sleep(nanoseconds: ns)
        guard let self, !Task.isCancelled else { break }
        if let ips = try? await resolver(host), !ips.isEmpty {
          let newEndpoints = ips.map { ip in
            ResolvedEndpoint(
              scheme: scheme,
              connectHost: ip,
              port: port,
              authority: "\(host):\(port)",
              basePath: basePath
            )
          }
          let newKeys = Set(newEndpoints.map(\.key))
          let removedSessions: [H2ClientSession] = self.lock.withLock {
            var removed: [H2ClientSession] = []
            self.endpoints = newEndpoints
            for (key, list) in self.sessionsByEndpoint where !newKeys.contains(key) {
              removed.append(contentsOf: list)
              self.sessionsByEndpoint.removeValue(forKey: key)
            }
            return removed
          }
          for s in removedSessions {
            s.markDraining()
          }
        }
      }
    }
    lock.lock()
    dnsRefreshTask = task
    lock.unlock()
  }

  private func acquireSession(
    waitForReady: Bool,
    deadlineEpochMs: Int64?
  ) async throws -> (H2ClientSession, ResolvedEndpoint) {
    var backoffSecs: TimeInterval = 0.05
    while true {
      if Task.isCancelled {
        throw RpcError(.cancelled, "Call cancelled while connecting")
      }
      if let deadlineEpochMs, nowEpochMs() >= deadlineEpochMs {
        throw RpcError(.deadlineExceeded, "Deadline exceeded while connecting")
      }

      let endpoint = try pickEndpoint()
      do {
        let session = try await getOrCreateSession(for: endpoint)
        return (session, endpoint)
      } catch {
        if !waitForReady {
          if let rpcErr = error as? RpcError {
            throw rpcErr
          }
          throw RpcError(.unavailable, "Failed to connect to \(endpoint.key): \(error)")
        }
        let sleepSecs: TimeInterval
        if let deadlineEpochMs {
          let rem = Double(deadlineEpochMs - nowEpochMs()) / 1000.0
          if rem <= 0 {
            throw RpcError(.deadlineExceeded, "Deadline exceeded waiting for server to be ready")
          }
          sleepSecs = min(backoffSecs, rem)
        } else {
          sleepSecs = backoffSecs
        }
        try? await Task.sleep(nanoseconds: UInt64(max(1, sleepSecs * 1_000_000_000)))
        backoffSecs = min(2.0, backoffSecs * 2.0)
      }
    }
  }

  private func pickEndpoint() throws -> ResolvedEndpoint {
    lock.lock()
    defer { lock.unlock() }
    if closed {
      throw RpcError(.cancelled, "StreamingRpcClient is closed")
    }
    guard !endpoints.isEmpty else {
      throw RpcError(.unavailable, "No resolved endpoints available")
    }
    switch loadBalancingPolicy {
    case .pickFirst:
      return endpoints[0]
    case .roundRobin:
      let ep = endpoints[rrIndex % endpoints.count]
      rrIndex = (rrIndex &+ 1) % max(1, endpoints.count)
      return ep
    }
  }

  private func getOrCreateSession(for endpoint: ResolvedEndpoint) async throws -> H2ClientSession {
    let existing: H2ClientSession? = lock.withLock {
      let list = (sessionsByEndpoint[endpoint.key] ?? []).filter { $0.isUsable }
      sessionsByEndpoint[endpoint.key] = list
      if let best = list.min(by: { $0.activeStreamCount < $1.activeStreamCount }),
        best.hasStreamHeadroom || list.count >= maxSessionsPerEndpoint
      {
        return best
      }
      return nil
    }
    if let existing {
      return existing
    }

    // Create a new HTTP/2 session to this endpoint.
    let session = try await H2ClientSession.connect(
      endpoint: endpoint,
      eventLoopGroup: eventLoopGroup,
      tls: endpoint.scheme == "https" ? (tls ?? TlsClientOptions()) : nil,
      keepaliveInterval: keepaliveInterval,
      keepaliveTimeout: keepaliveTimeout
    )
    let isClosed: Bool = lock.withLock {
      if closed {
        return true
      }
      var updated = (sessionsByEndpoint[endpoint.key] ?? []).filter { $0.isUsable }
      updated.append(session)
      sessionsByEndpoint[endpoint.key] = updated
      return false
    }
    if isClosed {
      await session.close()
      throw RpcError(.cancelled, "StreamingRpcClient is closed")
    }
    return session
  }

  private func resolveDeadlineEpochMs(options: CallOptions) -> Int64? {
    var result: Int64? = nil
    let now = nowEpochMs()
    if let t = options.timeout ?? defaultTimeout {
      result = now + Int64((t * 1000.0).rounded())
    }
    if let d = options.deadline {
      let ms = Int64((d.timeIntervalSince1970 * 1000.0).rounded())
      result = result.map { min($0, ms) } ?? ms
    }
    if let parentMs = options.parentContext?.deadlineEpochMs {
      result = result.map { min($0, parentMs) } ?? parentMs
    }
    return result
  }
}

// =============================================================================
// H2ClientSession (Pooled HTTP/2 Connection + PING Keepalives + GOAWAY Handling)
// =============================================================================

private final class H2ClientSession: @unchecked Sendable {
  private let channel: Channel
  private let multiplexer: HTTP2StreamMultiplexer
  private let lock = NSLock()
  private var _draining = false
  private var _closed = false
  private var _activeStreams = 0
  private var _maxConcurrentStreams = 100
  private var keepaliveTask: Task<Void, Never>?
  private var pendingPingContinuations: [HTTP2PingData: CheckedContinuation<Bool, Never>] = [:]

  private init(
    channel: Channel,
    multiplexer: HTTP2StreamMultiplexer,
    keepaliveInterval: TimeInterval?,
    keepaliveTimeout: TimeInterval
  ) {
    self.channel = channel
    self.multiplexer = multiplexer
    channel.closeFuture.whenComplete { [weak self] _ in
      self?.markClosed()
    }
    if let interval = keepaliveInterval, interval > 0 {
      startKeepaliveLoop(interval: interval, timeout: keepaliveTimeout)
    }
  }

  var isUsable: Bool {
    lock.lock()
    defer { lock.unlock() }
    return !_draining && !_closed && channel.isActive
  }

  var activeStreamCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return _activeStreams
  }

  var hasStreamHeadroom: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _activeStreams < _maxConcurrentStreams
  }

  func markDraining() {
    lock.lock()
    _draining = true
    lock.unlock()
  }

  func markClosed() {
    lock.lock()
    _closed = true
    _draining = true
    let task = keepaliveTask
    keepaliveTask = nil
    let pings = pendingPingContinuations
    pendingPingContinuations.removeAll()
    lock.unlock()
    task?.cancel()
    for (_, cont) in pings {
      cont.resume(returning: false)
    }
  }

  func handleSettings(_ settings: HTTP2Settings) {
    for s in settings where s.parameter == .maxConcurrentStreams {
      lock.lock()
      _maxConcurrentStreams = max(1, s.value)
      lock.unlock()
    }
  }

  func handlePingAck(_ data: HTTP2PingData) {
    lock.lock()
    let cont = pendingPingContinuations.removeValue(forKey: data)
    lock.unlock()
    cont?.resume(returning: true)
  }

  func close() async {
    markClosed()
    try? await channel.close().get()
  }

  private func startKeepaliveLoop(interval: TimeInterval, timeout: TimeInterval) {
    let task = Task { [weak self] in
      var counter: UInt64 = 1
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: UInt64(max(1, interval * 1_000_000_000)))
        guard let self, !Task.isCancelled, self.isUsable else { break }
        let pingData = HTTP2PingData(withInteger: counter)
        counter &+= 1
        let acked = await self.sendPingAndWait(data: pingData, timeout: timeout)
        if !acked {
          await self.close()
          break
        }
      }
    }
    lock.lock()
    keepaliveTask = task
    lock.unlock()
  }

  private func sendPingAndWait(data: HTTP2PingData, timeout: TimeInterval) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
          self.lock.lock()
          if self._closed || !self.channel.isActive {
            self.lock.unlock()
            cont.resume(returning: false)
            return
          }
          self.pendingPingContinuations[data] = cont
          self.lock.unlock()

          let frame = HTTP2Frame(streamID: .rootStream, payload: .ping(data, ack: false))
          self.channel.eventLoop.execute {
            self.channel.writeAndFlush(frame, promise: nil)
          }
        }
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: UInt64(max(1, timeout * 1_000_000_000)))
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      if !first {
        let leftover = self.lock.withLock {
          self.pendingPingContinuations.removeValue(forKey: data)
        }
        leftover?.resume(returning: false)
      }
      return first
    }
  }

  static func connect(
    endpoint: ResolvedEndpoint,
    eventLoopGroup: EventLoopGroup,
    tls: TlsClientOptions?,
    keepaliveInterval: TimeInterval?,
    keepaliveTimeout: TimeInterval
  ) async throws -> H2ClientSession {
    let sslContext: NIOSSLContext? = try tls?.makeNIOSSLContext()
    let sniHost = tls?.serverNameOverride ?? stripPort(endpoint.authority)
    let muxBox = MuxBox()
    let sessionRef = SessionRef()

    let bootstrap = ClientBootstrap(group: eventLoopGroup)
      .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
      .channelInitializer { channel in
        let setupH2: () -> EventLoopFuture<Void> = {
          channel.configureHTTP2Pipeline(mode: .client, inboundStreamInitializer: nil).flatMap {
            mux in
            muxBox.mux = mux
            let connHandler = H2ClientConnectionEventHandler(sessionRef: sessionRef)
            return channel.pipeline.addHandler(connHandler)
          }
        }
        if let sslContext {
          do {
            let sslHandler = try NIOSSLClientHandler(
              context: sslContext,
              serverHostname: isIPAddress(sniHost) ? nil : sniHost
            )
            try channel.pipeline.syncOperations.addHandler(sslHandler)
            return setupH2()
          } catch {
            return channel.eventLoop.makeFailedFuture(error)
          }
        } else {
          return setupH2()
        }
      }

    let channel = try await bootstrap.connect(host: endpoint.connectHost, port: endpoint.port).get()
    guard let mux = muxBox.mux else {
      try? await channel.close().get()
      throw RpcError(.internal, "Failed to initialize HTTP/2 multiplexer")
    }
    let session = H2ClientSession(
      channel: channel,
      multiplexer: mux,
      keepaliveInterval: keepaliveInterval,
      keepaliveTimeout: keepaliveTimeout
    )
    sessionRef.session = session
    return session
  }

  func openStream(
    requestHeaders: HPACKHeaders,
    requestCodec: any CompressionCodec,
    compressionRegistry: CompressionRegistry,
    minCompressionBytes: Int,
    maxSendMessageBytes: Int,
    maxReceiveMessageBytes: Int,
    deadlineEpochMs: Int64?,
    onHeaders: (@Sendable (Headers) -> Void)?,
    onTrailers: (@Sendable (Headers) -> Void)?
  ) async throws -> LowLevelH2Stream {
    lock.withLock { _activeStreams += 1 }

    let inboundBuffer = LowLevelClientMessageStream()
    let streamHandler = H2ClientStreamHandler(
      inbound: inboundBuffer,
      compressionRegistry: compressionRegistry,
      maxReceiveMessageBytes: maxReceiveMessageBytes,
      onHeaders: onHeaders,
      onTrailers: onTrailers
    )

    let promise = channel.eventLoop.makePromise(of: Channel.self)
    multiplexer.createStreamChannel(promise: promise) { streamChannel in
      streamChannel.pipeline.addHandler(streamHandler)
    }

    let streamChannel: Channel
    do {
      streamChannel = try await promise.futureResult.get()
    } catch {
      decrementActive()
      throw RpcError(.unavailable, "Failed to open HTTP/2 stream: \(error)")
    }

    streamChannel.closeFuture.whenComplete { [weak self] _ in
      self?.decrementActive()
    }

    // Send initial HEADERS frame (endStream = false; body frames follow).
    let headerFrame = HTTP2Frame.FramePayload.headers(
      .init(headers: requestHeaders, endStream: false))
    try await streamChannel.writeAndFlush(headerFrame).get()

    return LowLevelH2Stream(
      streamChannel: streamChannel,
      inbound: inboundBuffer,
      requestCodec: requestCodec,
      minCompressionBytes: minCompressionBytes,
      maxSendMessageBytes: maxSendMessageBytes,
      deadlineEpochMs: deadlineEpochMs
    )
  }

  private func decrementActive() {
    lock.lock()
    _activeStreams = max(0, _activeStreams - 1)
    lock.unlock()
  }
}

private final class MuxBox: @unchecked Sendable {
  var mux: HTTP2StreamMultiplexer?
}

private final class SessionRef: @unchecked Sendable {
  weak var session: H2ClientSession?
}

private final class H2ClientConnectionEventHandler: ChannelInboundHandler, @unchecked Sendable {
  typealias InboundIn = HTTP2Frame

  private let sessionRef: SessionRef
  init(sessionRef: SessionRef) {
    self.sessionRef = sessionRef
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let frame = unwrapInboundIn(data)
    switch frame.payload {
    case .goAway:
      sessionRef.session?.markDraining()
    case .settings(.settings(let settings)):
      sessionRef.session?.handleSettings(settings)
    case .ping(let pingData, ack: true):
      sessionRef.session?.handlePingAck(pingData)
    default:
      break
    }
    context.fireChannelRead(data)
  }
}

// =============================================================================
// LowLevelH2Stream & Client Stream Handler
// =============================================================================

private final class LowLevelH2Stream: @unchecked Sendable {
  private let streamChannel: Channel
  private let inbound: LowLevelClientMessageStream
  private let requestCodec: any CompressionCodec
  private let minCompressionBytes: Int
  private let maxSendMessageBytes: Int
  private let lock = NSLock()
  private var sendEnded = false
  private var cancelled = false
  private var deadlineTask: Task<Void, Never>?

  var inboundMessages: AsyncThrowingStream<[UInt8], Error> {
    inbound.makeStream()
  }

  init(
    streamChannel: Channel,
    inbound: LowLevelClientMessageStream,
    requestCodec: any CompressionCodec,
    minCompressionBytes: Int,
    maxSendMessageBytes: Int,
    deadlineEpochMs: Int64?
  ) {
    self.streamChannel = streamChannel
    self.inbound = inbound
    self.requestCodec = requestCodec
    self.minCompressionBytes = minCompressionBytes
    self.maxSendMessageBytes = maxSendMessageBytes

    if let deadlineEpochMs {
      let remSecs = Double(deadlineEpochMs - nowEpochMs()) / 1000.0
      self.deadlineTask = Task { [weak self] in
        if remSecs > 0 {
          try? await Task.sleep(nanoseconds: UInt64(max(1, remSecs * 1_000_000_000)))
        }
        guard let self, !Task.isCancelled else { return }
        self.cancelWithError(RpcError(.deadlineExceeded, "Deadline exceeded"))
      }
      streamChannel.closeFuture.whenComplete { [weak self] _ in
        self?.deadlineTask?.cancel()
      }
    }
  }

  func sendMessage(_ payload: [UInt8], endStream: Bool) async throws {
    let framed = try encodeSkirFrame(
      payload: payload,
      isEndOfStream: false,
      codec: requestCodec,
      minCompressionBytes: minCompressionBytes,
      maxSendMessageBytes: maxSendMessageBytes
    )
    let canSend: Bool = lock.withLock {
      if cancelled || sendEnded {
        return false
      }
      if endStream {
        sendEnded = true
      }
      return true
    }
    guard canSend else {
      throw RpcError(.cancelled, "Stream is already closed for sending")
    }

    var bb = streamChannel.allocator.buffer(capacity: framed.count)
    bb.writeBytes(framed)
    let frame = HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(bb), endStream: endStream))
    try await streamChannel.writeAndFlush(frame).get()
  }

  func endSend() async {
    let shouldEnd: Bool = lock.withLock {
      if sendEnded || cancelled {
        return false
      }
      sendEnded = true
      return true
    }
    guard shouldEnd else { return }

    let empty = streamChannel.allocator.buffer(capacity: 0)
    let frame = HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(empty), endStream: true))
    try? await streamChannel.writeAndFlush(frame).get()
  }

  func cancel(reason: String? = nil) {
    cancelWithError(RpcError(.cancelled, reason ?? "Call cancelled"))
  }

  private func cancelWithError(_ err: RpcError) {
    lock.lock()
    if cancelled {
      lock.unlock()
      return
    }
    cancelled = true
    let dt = deadlineTask
    deadlineTask = nil
    lock.unlock()

    dt?.cancel()
    inbound.finish(throwing: err)
    streamChannel.eventLoop.execute {
      let rst = HTTP2Frame.FramePayload.rstStream(.cancel)
      self.streamChannel.writeAndFlush(rst, promise: nil)
      self.streamChannel.close(promise: nil)
    }
  }
}

private final class LowLevelClientMessageStream: @unchecked Sendable {
  private let lock = NSLock()
  private var pending: [[UInt8]] = []
  private var ended = false
  private var failure: Error?
  private var continuation: AsyncThrowingStream<[UInt8], Error>.Continuation?

  func push(_ message: [UInt8]) {
    lock.lock()
    if let cont = continuation {
      lock.unlock()
      cont.yield(message)
      return
    }
    if !ended {
      pending.append(message)
    }
    lock.unlock()
  }

  func finish(throwing error: Error? = nil) {
    lock.lock()
    if ended {
      lock.unlock()
      return
    }
    ended = true
    failure = error
    let cont = continuation
    continuation = nil
    lock.unlock()
    if let cont {
      if let error {
        cont.finish(throwing: error)
      } else {
        cont.finish()
      }
    }
  }

  func makeStream() -> AsyncThrowingStream<[UInt8], Error> {
    AsyncThrowingStream { cont in
      lock.lock()
      let buffered = pending
      pending.removeAll()
      let alreadyEnded = ended
      let err = failure
      if !alreadyEnded {
        self.continuation = cont
      }
      lock.unlock()
      for msg in buffered {
        cont.yield(msg)
      }
      if alreadyEnded {
        if let err {
          cont.finish(throwing: err)
        } else {
          cont.finish()
        }
      }
    }
  }
}

private final class H2ClientStreamHandler: ChannelInboundHandler, @unchecked Sendable {
  typealias InboundIn = HTTP2Frame.FramePayload

  private let inbound: LowLevelClientMessageStream
  private let compressionRegistry: CompressionRegistry
  private let maxReceiveMessageBytes: Int
  private let onHeaders: (@Sendable (Headers) -> Void)?
  private let onTrailers: (@Sendable (Headers) -> Void)?

  private var httpStatus: Int = 200
  private var responseHeaders = Headers()
  private var receivedInitialHeaders = false
  private var decoder: FrameDecoder?
  private var sawEndOfStreamFrame = false

  init(
    inbound: LowLevelClientMessageStream,
    compressionRegistry: CompressionRegistry,
    maxReceiveMessageBytes: Int,
    onHeaders: (@Sendable (Headers) -> Void)?,
    onTrailers: (@Sendable (Headers) -> Void)?
  ) {
    self.inbound = inbound
    self.compressionRegistry = compressionRegistry
    self.maxReceiveMessageBytes = maxReceiveMessageBytes
    self.onHeaders = onHeaders
    self.onTrailers = onTrailers
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let payload = unwrapInboundIn(data)
    switch payload {
    case .headers(let headersPayload):
      var hdrs = Headers()
      var status = 200
      for (name, value, _) in headersPayload.headers {
        let lower = name.lowercased()
        if lower == ":status", let parsed = Int(value) {
          status = parsed
        } else if !lower.hasPrefix(":") {
          hdrs.append(lower, value)
        }
      }

      if !receivedInitialHeaders {
        receivedInitialHeaders = true
        httpStatus = status
        responseHeaders = hdrs
        onHeaders?(hdrs)

        let encodingName = hdrs.getFirst("skir-encoding") ?? "identity"
        if let codec = compressionRegistry.codec(named: encodingName) {
          decoder = FrameDecoder(codec: codec, maxReceiveMessageBytes: maxReceiveMessageBytes)
        } else {
          inbound.finish(
            throwing: RpcError(
              .unimplemented, "Unsupported response skir-encoding: \(encodingName)")
          )
          return
        }

        if headersPayload.endStream {
          handleHeaderOnlyEnd(headers: hdrs, httpStatus: status)
        }
      } else {
        // Trailing HTTP/2 HEADERS fallback
        onTrailers?(hdrs)
        if headersPayload.endStream && !sawEndOfStreamFrame {
          handleHeaderOnlyEnd(headers: hdrs, httpStatus: httpStatus)
        }
      }

    case .data(let dataPayload):
      var bytes: [UInt8] = []
      if case .byteBuffer(var bb) = dataPayload.data {
        bytes = bb.readBytes(length: bb.readableBytes) ?? []
      }
      if httpStatus != 200 {
        if dataPayload.endStream {
          let bodyMsg = String(decoding: bytes, as: UTF8.self)
          handleHeaderOnlyEnd(headers: responseHeaders, httpStatus: httpStatus, bodyText: bodyMsg)
        }
        return
      }
      guard var dec = decoder else {
        inbound.finish(throwing: RpcError(.internal, "Received DATA before response HEADERS"))
        return
      }
      do {
        let frames = try dec.push(bytes)
        decoder = dec
        for f in frames {
          if f.isEndOfStream {
            sawEndOfStreamFrame = true
            let eos = try EndOfStreamPayload.decodeJson(f.payload)
            onTrailers?(eos.trailers)
            if eos.code == 0 {
              inbound.finish()
            } else {
              let code = RpcErrorCode.fromWireNumber(eos.code) ?? .unknown
              let details = eos.details.map { decodeRpcErrorDetailsBase64($0) } ?? []
              inbound.finish(
                throwing: RpcError(
                  code,
                  eos.message ?? code.rawValue,
                  headers: eos.trailers,
                  details: details
                )
              )
            }
          } else {
            inbound.push(f.payload)
          }
        }
        if dataPayload.endStream && !sawEndOfStreamFrame {
          try dec.finish()
          inbound.finish()
        }
      } catch {
        inbound.finish(throwing: error)
      }

    case .rstStream(let errCode):
      let code: RpcErrorCode = errCode == .cancel ? .cancelled : .unavailable
      inbound.finish(throwing: RpcError(code, "HTTP/2 stream reset: \(errCode)"))

    default:
      break
    }
  }

  func channelInactive(context: ChannelHandlerContext) {
    if !sawEndOfStreamFrame {
      inbound.finish(throwing: RpcError(.unavailable, "Connection closed before stream completed"))
    }
  }

  func errorCaught(context: ChannelHandlerContext, error: Error) {
    inbound.finish(throwing: RpcError(.unavailable, "Transport error: \(error)"))
    context.close(promise: nil)
  }

  private func handleHeaderOnlyEnd(headers: Headers, httpStatus: Int, bodyText: String = "") {
    if let rawStatus = headers.getFirst("skir-status") {
      if rawStatus == "0" || rawStatus.lowercased() == "ok" {
        inbound.finish()
        return
      }
      let code = RpcErrorCode.fromCode(rawStatus) ?? RpcErrorCode.fromHttpStatus(httpStatus)
      let msg =
        headers.getFirst("skir-message").map { decodeSkirStatusMessage($0) }
        ?? (bodyText.isEmpty ? "HTTP \(httpStatus)" : bodyText)
      let details =
        (headers.getFirst("skir-status-details-bin")
        ?? headers.getFirst("skir-error-details-bin"))
        .map { decodeRpcErrorDetailsBase64($0) } ?? []
      inbound.finish(throwing: RpcError(code, msg, headers: headers, details: details))
      return
    }
    if httpStatus != 200 {
      let code = RpcErrorCode.fromHttpStatus(httpStatus)
      let msg = bodyText.isEmpty ? "HTTP \(httpStatus)" : bodyText
      inbound.finish(throwing: RpcError(code, msg, headers: headers))
      return
    }
    inbound.finish()
  }
}

// =============================================================================
// Helpers (URL/DNS Parsing, Backoff, Concurrency Primitives)
// =============================================================================

private func parseTargets(_ targets: [String]) throws -> TargetSpec {
  if targets.count == 1 {
    let t = targets[0]
    if t.hasPrefix("dns:///") || t.hasPrefix("dns+https:///") || t.hasPrefix("dnss:///") {
      let scheme: String
      let rest: String
      if t.hasPrefix("dns:///") {
        scheme = "http"
        rest = String(t.dropFirst("dns:///".count))
      } else if t.hasPrefix("dns+https:///") {
        scheme = "https"
        rest = String(t.dropFirst("dns+https:///".count))
      } else {
        scheme = "https"
        rest = String(t.dropFirst("dnss:///".count))
      }
      guard let url = URL(string: "\(scheme)://\(rest)"),
        let host = url.host
      else {
        throw RpcError(.invalidArgument, "Invalid DNS target URI: \(t)")
      }
      let port = url.port ?? (scheme == "https" ? 443 : 80)
      let path = normalizeClientBasePath(url.path)
      return .dns(scheme: scheme, host: host, port: port, basePath: path)
    }
  }

  var endpoints: [ResolvedEndpoint] = []
  for t in targets {
    guard let url = URL(string: t),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host
    else {
      throw RpcError(.invalidArgument, "Invalid target URL: \(t)")
    }
    if url.query != nil || t.contains("?") || url.fragment != nil || t.contains("#") {
      throw RpcError(.invalidArgument, "Target URL must not contain query string or fragment: \(t)")
    }
    let port = url.port ?? (scheme == "https" ? 443 : 80)
    let path = normalizeClientBasePath(url.path)
    let authority = (url.port != nil) ? "\(host):\(port)" : host
    endpoints.append(
      ResolvedEndpoint(
        scheme: scheme,
        connectHost: host,
        port: port,
        authority: authority,
        basePath: path
      )
    )
  }
  return .staticEndpoints(endpoints)
}

private func normalizeClientBasePath(_ raw: String) -> String {
  if raw.isEmpty || raw == "/" { return "/" }
  var p = raw.hasPrefix("/") ? raw : "/" + raw
  while p.count > 1 && p.hasSuffix("/") {
    p.removeLast()
  }
  return p
}

private func stripPort(_ authority: String) -> String {
  if authority.hasPrefix("[") {
    if let close = authority.firstIndex(of: "]") {
      return String(authority[authority.index(after: authority.startIndex)..<close])
    }
    return authority
  }
  if let colon = authority.lastIndex(of: ":") {
    return String(authority[..<colon])
  }
  return authority
}

private func isIPAddress(_ host: String) -> Bool {
  var sin = in_addr()
  var sin6 = in6_addr()
  return host.withCString { cstr in
    inet_pton(AF_INET, cstr, &sin) == 1 || inet_pton(AF_INET6, cstr, &sin6) == 1
  }
}

private let defaultSystemDnsResolver: @Sendable (String) async throws -> [String] = { host in
  try await Task.detached {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    #if canImport(Darwin)
      hints.ai_socktype = SOCK_STREAM
    #else
      hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
    #endif
    var res: UnsafeMutablePointer<addrinfo>?
    let status = getaddrinfo(host, nil, &hints, &res)
    guard status == 0, let first = res else {
      throw RpcError(.unavailable, "DNS lookup failed for \(host)")
    }
    defer { freeaddrinfo(first) }
    var addresses: [String] = []
    var seen = Set<String>()
    var ptr: UnsafeMutablePointer<addrinfo>? = first
    while let cur = ptr {
      var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(
        cur.pointee.ai_addr,
        cur.pointee.ai_addrlen,
        &hostBuf,
        socklen_t(hostBuf.count),
        nil,
        0,
        NI_NUMERICHOST
      ) == 0 {
        let ip = String(cString: hostBuf)
        if seen.insert(ip).inserted {
          addresses.append(ip)
        }
      }
      ptr = cur.pointee.ai_next
    }
    return addresses
  }.value
}

private func computeRetryBackoff(policy: RetryPolicy, attempt: Int) -> TimeInterval {
  let raw = policy.initialBackoff * pow(policy.backoffMultiplier, Double(attempt - 1))
  let capped = min(policy.maxBackoff, raw)
  if policy.jitter <= 0 { return capped }
  let factor = 1.0 + Double.random(in: -policy.jitter...policy.jitter)
  return max(0, capped * factor)
}

private func nowEpochMs() -> Int64 {
  Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
}

private final class ClientResultBox<T>: @unchecked Sendable {
  var value: T?
}

private final class CancelRef: @unchecked Sendable {
  private let lock = NSLock()
  private var handler: (@Sendable (String?) -> Void)?
  private var pendingReason: String??

  func set(_ fn: @escaping @Sendable (String?) -> Void) {
    lock.lock()
    if let reason = pendingReason {
      lock.unlock()
      fn(reason)
      return
    }
    handler = fn
    lock.unlock()
  }

  func cancel(reason: String?) {
    lock.lock()
    if let fn = handler {
      lock.unlock()
      fn(reason)
      return
    }
    pendingReason = .some(reason)
    lock.unlock()
  }
}

private final class AsyncValuePromise<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var resolved: T?
  private var waiters: [CheckedContinuation<T, Never>] = []

  func resolve(_ val: T) {
    lock.lock()
    if resolved != nil {
      lock.unlock()
      return
    }
    resolved = val
    let list = waiters
    waiters.removeAll()
    lock.unlock()
    for w in list {
      w.resume(returning: val)
    }
  }

  func resolveIfUnset(_ val: T) {
    resolve(val)
  }

  var value: T {
    get async {
      await withCheckedContinuation { (cont: CheckedContinuation<T, Never>) in
        let val: T? = lock.withLock {
          if let v = resolved {
            return v
          }
          waiters.append(cont)
          return nil
        }
        if let val {
          cont.resume(returning: val)
        }
      }
    }
  }
}
