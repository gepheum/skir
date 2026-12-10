import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP1
import NIOHTTP2
import NIOPosix
import NIOSSL
import NIOTLS
import SkirClient

// =============================================================================
// ServerAddress
// =============================================================================

/// Bound listening address returned by ``RpcServer/listen(port:host:)``.
public struct ServerAddress: Sendable {
  public let host: String
  public let port: Int
  public let url: String

  public init(host: String, port: Int, url: String) {
    self.host = host
    self.port = port
    self.url = url
  }
}

// =============================================================================
// RpcServer
// =============================================================================

/// Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server.
///
/// `RpcServer` is an unconditional wire superset of ``Service`` (in `SkirClient`):
/// - Serves HTTP/2 (`h2` via TLS ALPN or cleartext `h2c` prior knowledge) for all four RPC
///   modes (unary, response-streaming, request-streaming, bidirectional streaming).
/// - Simultaneously serves HTTP/1.1 on the **same port** for ``SimpleRpcClient`` (`POST` and
///   `GET` query-string unary RPCs), `WebStreamingRpcClient` (chunked `application/skir`),
///   `?list` reflection, interactive `?studio` UI, `GET /healthz`, and `OPTIONS` CORS preflight.
/// - Supports per-message `gzip` / `deflate` / custom compression, deadlines (`skir-timeout`),
///   cooperative cancellation (`RST_STREAM`), typed ``RpcError`` details, interceptors,
///   TLS/mTLS, built-in health checking (`skir.health.Check` / `skir.health.Watch`), and
///   graceful `GOAWAY` shutdown.
public final class RpcServer<AuthMeta: Sendable>: @unchecked Sendable {
  // MARK: - Internal handler types

  enum MethodKind {
    case unary(@Sendable (Data, ServerCallContext<AuthMeta>, Bool, Int) async throws -> Data)
    case responseStream(
      @Sendable (Data, ServerCallContext<AuthMeta>, Bool, Int)
        -> AsyncThrowingStream<Data, Error>
    )
    case requestStream(
      @Sendable (AsyncThrowingStream<Data, Error>, ServerCallContext<AuthMeta>, Bool, Int)
        async throws -> Data
    )
    case bidiStream(
      @Sendable (AsyncThrowingStream<Data, Error>, ServerCallContext<AuthMeta>, Bool, Int)
        -> AsyncThrowingStream<Data, Error>
    )
  }

  struct RegisteredMethod: Sendable {
    let name: String
    let number: Int64
    let doc: String
    let requestStream: Bool
    let responseStream: Bool
    let requestTypeDescriptorJson: String
    let responseTypeDescriptorJson: String
    let kind: MethodKind
    let invokeSimpleJson:
      (@Sendable (String, Bool, Int, Bool, ServerCallContext<AuthMeta>) async throws -> String)?
  }

  // MARK: - Configuration & State

  let basePath: String
  let authExtractor: @Sendable (Headers) async throws -> AuthMeta
  let responseCompression: String
  let minCompressionBytes: Int
  let maxReceiveMessageBytes: Int
  let maxSendMessageBytes: Int
  let maxConcurrentStreams: Int
  let compressionRegistry: CompressionRegistry
  let keepUnrecognizedValues: Bool
  let maxNestingDepth: Int
  let enableCors: Bool
  let enableHealthService: Bool
  let canSendUnknownErrorMessage: @Sendable (ServerErrorInfo) -> Bool
  let errorLogger: @Sendable (ServerErrorInfo) -> Void
  let studioAppJsUrl: String
  let exposeSchema: Bool
  let tls: TlsServerOptions?

  private let stateLock = NSLock()
  private var methodsByNumber: [Int64: RegisteredMethod] = [:]
  private var methodsByName: [String: [Int64]] = [:]
  private var interceptors: [ServerInterceptor<AuthMeta>] = []

  // Health state
  private var healthStatuses: [String: ServingStatus] = ["": .serving]
  private var healthWatchers: [String: [UUID: AsyncThrowingStream<String, Error>.Continuation]] =
    [:]

  // Server runtime state
  private var eventLoopGroup: MultiThreadedEventLoopGroup?
  private var serverChannel: Channel?
  private var activeH2Channels: [ObjectIdentifier: Channel] = [:]
  private var inFlightCalls: Int = 0
  private var drainContinuations: [CheckedContinuation<Void, Never>] = []
  private var isShuttingDown = false

  // MARK: - Initializers

  /// Creates an `RpcServer` with custom authentication metadata extracted from request headers.
  ///
  /// - Parameters:
  ///   - basePath: URL path prefix for this service (e.g. `"/myapi"` or `"/"`). Defaults to `"/"`.
  ///   - authExtractor: Async callback invoked on every RPC to authenticate the caller from
  ///     request headers. Throw ``RpcError(.unauthenticated, ...)`` to reject unauthenticated calls.
  ///   - responseCompression: Preferred outbound compression encoding (`"identity"`, `"gzip"`,
  ///     `"deflate"`, or a custom codec name). Defaults to `"identity"`.
  ///   - minCompressionBytes: Minimum frame payload size in bytes before outbound compression
  ///     is applied. Defaults to `256`.
  ///   - maxReceiveMessageBytes: Maximum uncompressed inbound message size in bytes (also
  ///     bounds streaming decompression against zip bombs). Defaults to `4 MiB`.
  ///   - maxSendMessageBytes: Maximum uncompressed outbound message size in bytes. Defaults to `4 MiB`.
  ///   - compressionCodecs: Additional custom ``CompressionCodec`` implementations.
  ///   - keepUnrecognizedValues: Whether to keep unrecognized fields when deserializing
  ///     requests. Defaults to `false`.
  ///
  ///     **WARNING:** Only enable this for data from trusted sources. Malicious actors
  ///     could inject fields with IDs not yet defined in your schema. If you preserve
  ///     this data and later define those IDs in a future schema version, the injected
  ///     data could be deserialized as valid fields, leading to security vulnerabilities
  ///     or data corruption.
  ///   - maxNestingDepth: Maximum allowed container nesting depth when deserializing
  ///     incoming request payloads (both Skir binary and JSON). Setting a non-negative limit
  ///     protects the server from denial-of-service attacks (such as stack overflow) caused
  ///     by maliciously crafted, deeply nested payloads. Requests exceeding this limit are
  ///     rejected with `invalidArgument` (framed) or HTTP 400 (HTTP/1.1 unary) before
  ///     recursive parsing occurs. Negative values disable the check. Defaults to `128`.
  ///   - enableCors: Whether to respond to `OPTIONS` preflight requests and attach CORS headers.
  ///     Defaults to `false`.
  ///   - enableHealthService: Whether to register built-in `skir.health.Check` (`-1`),
  ///     `skir.health.Watch` (`-2`), and `GET {basePath}/healthz`. Defaults to `true`.
  ///   - canSendUnknownErrorMessage: Predicate controlling whether messages from unexpected
  ///     non-``RpcError`` errors are forwarded to clients. Defaults to always `false`.
  ///   - errorLogger: Callback invoked when a handler or interceptor throws an error.
  ///   - studioAppJsUrl: URL to the Skir Studio standalone JS bundle served on `?studio`.
  ///     Only used when `exposeSchema` is `true` (the default).
  ///   - exposeSchema: Whether to expose the service's method signatures and schema via the
  ///     `?list` reflection endpoint and the `?studio` (or empty query) Skir Studio web UI.
  ///     Set to `false` in production if you do not want clients to inspect your service's
  ///     schema or access Skir Studio. When `false`, requests to `?list`, `?studio`, or an
  ///     empty query return HTTP 404. Defaults to `true`.
  ///   - tls: Optional TLS / mTLS server configuration. When `nil`, serves cleartext `h2c` + HTTP/1.1.
  ///   - interceptors: Initial list of ``ServerInterceptor``s.
  public init(
    basePath: String = "/",
    authExtractor: @escaping @Sendable (Headers) async throws -> AuthMeta,
    responseCompression: String = "identity",
    minCompressionBytes: Int = defaultMinCompressionBytes,
    maxReceiveMessageBytes: Int = defaultMaxMessageBytes,
    maxSendMessageBytes: Int = defaultMaxMessageBytes,
    maxConcurrentStreams: Int = 256,
    compressionCodecs: [any CompressionCodec] = [],
    keepUnrecognizedValues: Bool = false,
    maxNestingDepth: Int = 128,
    enableCors: Bool = false,
    enableHealthService: Bool = true,
    canSendUnknownErrorMessage: @escaping @Sendable (ServerErrorInfo) -> Bool = { _ in false },
    errorLogger: @escaping @Sendable (ServerErrorInfo) -> Void = { info in
      fputs(
        "skir-rpc: error in method \(String(reflecting: info.methodName)): \(info.error)\n", stderr)
    },
    studioAppJsUrl: String =
      "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
    exposeSchema: Bool = true,
    tls: TlsServerOptions? = nil,
    interceptors: [ServerInterceptor<AuthMeta>] = []
  ) {
    self.basePath = normalizeBasePath(basePath)
    self.authExtractor = authExtractor
    self.responseCompression = responseCompression
    self.minCompressionBytes = minCompressionBytes
    self.maxReceiveMessageBytes = maxReceiveMessageBytes
    self.maxSendMessageBytes = maxSendMessageBytes
    self.maxConcurrentStreams = max(1, maxConcurrentStreams)
    self.compressionRegistry = CompressionRegistry(customCodecs: compressionCodecs)
    self.keepUnrecognizedValues = keepUnrecognizedValues
    self.maxNestingDepth = maxNestingDepth
    self.enableCors = enableCors
    self.enableHealthService = enableHealthService
    self.canSendUnknownErrorMessage = canSendUnknownErrorMessage
    self.errorLogger = errorLogger
    self.studioAppJsUrl = studioAppJsUrl
    self.exposeSchema = exposeSchema
    self.tls = tls
    self.interceptors = interceptors

    if enableHealthService {
      registerBuiltInHealthMethods()
    }
  }

  /// Convenience initializer for servers that do not require custom `AuthMeta` (`AuthMeta == Void`).
  public convenience init(
    basePath: String = "/",
    responseCompression: String = "identity",
    minCompressionBytes: Int = defaultMinCompressionBytes,
    maxReceiveMessageBytes: Int = defaultMaxMessageBytes,
    maxSendMessageBytes: Int = defaultMaxMessageBytes,
    maxConcurrentStreams: Int = 256,
    compressionCodecs: [any CompressionCodec] = [],
    keepUnrecognizedValues: Bool = false,
    maxNestingDepth: Int = 128,
    enableCors: Bool = false,
    enableHealthService: Bool = true,
    canSendUnknownErrorMessage: @escaping @Sendable (ServerErrorInfo) -> Bool = { _ in false },
    errorLogger: @escaping @Sendable (ServerErrorInfo) -> Void = { info in
      fputs(
        "skir-rpc: error in method \(String(reflecting: info.methodName)): \(info.error)\n", stderr)
    },
    studioAppJsUrl: String =
      "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
    exposeSchema: Bool = true,
    tls: TlsServerOptions? = nil,
    interceptors: [ServerInterceptor<AuthMeta>] = []
  ) where AuthMeta == Void {
    self.init(
      basePath: basePath,
      authExtractor: { _ in () },
      responseCompression: responseCompression,
      minCompressionBytes: minCompressionBytes,
      maxReceiveMessageBytes: maxReceiveMessageBytes,
      maxSendMessageBytes: maxSendMessageBytes,
      maxConcurrentStreams: maxConcurrentStreams,
      compressionCodecs: compressionCodecs,
      keepUnrecognizedValues: keepUnrecognizedValues,
      maxNestingDepth: maxNestingDepth,
      enableCors: enableCors,
      enableHealthService: enableHealthService,
      canSendUnknownErrorMessage: canSendUnknownErrorMessage,
      errorLogger: errorLogger,
      studioAppJsUrl: studioAppJsUrl,
      exposeSchema: exposeSchema,
      tls: tls,
      interceptors: interceptors
    )
  }

  // MARK: - Method Registration

  /// Registers a **unary** method handler.
  @discardableResult
  public func addMethod<Req: Sendable, Res: Sendable>(
    _ method: SkirClient.Method<Req, Res>,
    handler: @escaping @Sendable (Req, ServerCallContext<AuthMeta>) async throws -> Res
  ) -> Self {
    let reqSer = method.requestSerializer
    let resSer = method.responseSerializer
    let entry = RegisteredMethod(
      name: method.name,
      number: method.number,
      doc: method.doc,
      requestStream: false,
      responseStream: false,
      requestTypeDescriptorJson: reqSer.typeDescriptor.asJson(),
      responseTypeDescriptorJson: resSer.typeDescriptor.asJson(),
      kind: .unary { rawReq, ctx, keepUnrecognized, maxNestingDepth in
        let req: Req
        do {
          req = try reqSer.fromBytes(
            Array(rawReq), keepUnrecognized: keepUnrecognized, maxNestingDepth: maxNestingDepth)
        } catch {
          throw RpcError(.invalidArgument, "Failed to decode request: \(error)")
        }
        let res = try await handler(req, ctx)
        return Data(resSer.toBytes(res))
      },
      invokeSimpleJson: { reqJson, keepUnrecognized, maxNestingDepth, readable, ctx in
        let req: Req
        do {
          req = try reqSer.fromJson(
            reqJson, keepUnrecognized: keepUnrecognized, maxNestingDepth: maxNestingDepth)
        } catch {
          throw RpcError(.invalidArgument, "bad request: can't parse JSON: \(error)")
        }
        let res = try await handler(req, ctx)
        return resSer.toJson(res, readable: readable)
      }
    )
    registerMethod(entry)
    return self
  }

  /// Registers a **response-streaming** (server-streaming) method handler.
  @discardableResult
  public func addMethod<Req: Sendable, Res: Sendable>(
    _ method: ResponseStreamingMethod<Req, Res>,
    handler:
      @escaping @Sendable (Req, ServerCallContext<AuthMeta>)
      -> AsyncThrowingStream<Res, Error>
  ) -> Self {
    let reqSer = method.requestSerializer
    let resSer = method.responseSerializer
    let entry = RegisteredMethod(
      name: method.name,
      number: method.number,
      doc: method.doc,
      requestStream: false,
      responseStream: true,
      requestTypeDescriptorJson: reqSer.typeDescriptor.asJson(),
      responseTypeDescriptorJson: resSer.typeDescriptor.asJson(),
      kind: .responseStream { rawReq, ctx, keepUnrecognized, maxNestingDepth in
        AsyncThrowingStream { continuation in
          let task = Task {
            let req: Req
            do {
              req = try reqSer.fromBytes(
                Array(rawReq), keepUnrecognized: keepUnrecognized, maxNestingDepth: maxNestingDepth)
            } catch {
              continuation.finish(
                throwing: RpcError(.invalidArgument, "Failed to decode request: \(error)"))
              return
            }
            let stream = handler(req, ctx)
            do {
              for try await item in stream {
                continuation.yield(Data(resSer.toBytes(item)))
              }
              continuation.finish()
            } catch {
              continuation.finish(throwing: error)
            }
          }
          ctx.cancellationToken.onCancel { task.cancel() }
          continuation.onTermination = { _ in task.cancel() }
        }
      },
      invokeSimpleJson: nil
    )
    registerMethod(entry)
    return self
  }

  /// Registers a **request-streaming** (client-streaming) method handler.
  @discardableResult
  public func addMethod<Req: Sendable, Res: Sendable>(
    _ method: RequestStreamingMethod<Req, Res>,
    handler:
      @escaping @Sendable (
        AsyncThrowingStream<Req, Error>, ServerCallContext<AuthMeta>
      ) async throws -> Res
  ) -> Self {
    let reqSer = method.requestSerializer
    let resSer = method.responseSerializer
    let entry = RegisteredMethod(
      name: method.name,
      number: method.number,
      doc: method.doc,
      requestStream: true,
      responseStream: false,
      requestTypeDescriptorJson: reqSer.typeDescriptor.asJson(),
      responseTypeDescriptorJson: resSer.typeDescriptor.asJson(),
      kind: .requestStream { rawReqStream, ctx, keepUnrecognized, maxNestingDepth in
        let decodedStream = AsyncThrowingStream<Req, Error> { continuation in
          let task = Task {
            do {
              for try await raw in rawReqStream {
                let req: Req
                do {
                  req = try reqSer.fromBytes(
                    Array(raw), keepUnrecognized: keepUnrecognized,
                    maxNestingDepth: maxNestingDepth)
                } catch {
                  throw RpcError(.invalidArgument, "Failed to decode request item: \(error)")
                }
                continuation.yield(req)
              }
              continuation.finish()
            } catch {
              continuation.finish(throwing: error)
            }
          }
          ctx.cancellationToken.onCancel { task.cancel() }
          continuation.onTermination = { _ in task.cancel() }
        }
        let res = try await handler(decodedStream, ctx)
        return Data(resSer.toBytes(res))
      },
      invokeSimpleJson: nil
    )
    registerMethod(entry)
    return self
  }

  /// Registers a **bidirectional-streaming** method handler.
  @discardableResult
  public func addMethod<Req: Sendable, Res: Sendable>(
    _ method: BidiStreamingMethod<Req, Res>,
    handler:
      @escaping @Sendable (
        AsyncThrowingStream<Req, Error>, ServerCallContext<AuthMeta>
      ) -> AsyncThrowingStream<Res, Error>
  ) -> Self {
    let reqSer = method.requestSerializer
    let resSer = method.responseSerializer
    let entry = RegisteredMethod(
      name: method.name,
      number: method.number,
      doc: method.doc,
      requestStream: true,
      responseStream: true,
      requestTypeDescriptorJson: reqSer.typeDescriptor.asJson(),
      responseTypeDescriptorJson: resSer.typeDescriptor.asJson(),
      kind: .bidiStream { rawReqStream, ctx, keepUnrecognized, maxNestingDepth in
        let decodedStream = AsyncThrowingStream<Req, Error> { continuation in
          let task = Task {
            do {
              for try await raw in rawReqStream {
                let req: Req
                do {
                  req = try reqSer.fromBytes(
                    Array(raw), keepUnrecognized: keepUnrecognized,
                    maxNestingDepth: maxNestingDepth)
                } catch {
                  throw RpcError(.invalidArgument, "Failed to decode request item: \(error)")
                }
                continuation.yield(req)
              }
              continuation.finish()
            } catch {
              continuation.finish(throwing: error)
            }
          }
          ctx.cancellationToken.onCancel { task.cancel() }
          continuation.onTermination = { _ in task.cancel() }
        }
        return AsyncThrowingStream<Data, Error> { continuation in
          let task = Task {
            let outStream = handler(decodedStream, ctx)
            do {
              for try await item in outStream {
                continuation.yield(Data(resSer.toBytes(item)))
              }
              continuation.finish()
            } catch {
              continuation.finish(throwing: error)
            }
          }
          ctx.cancellationToken.onCancel { task.cancel() }
          continuation.onTermination = { _ in task.cancel() }
        }
      },
      invokeSimpleJson: nil
    )
    registerMethod(entry)
    return self
  }

  /// Appends a ``ServerInterceptor`` to the server's interceptor chain.
  @discardableResult
  public func addInterceptor(_ interceptor: @escaping ServerInterceptor<AuthMeta>) -> Self {
    stateLock.lock()
    interceptors.append(interceptor)
    stateLock.unlock()
    return self
  }

  /// Sets the health status for `service` (default `""` for overall server health) and
  /// notifies any active `skir.health.Watch` streams if the status changed.
  @discardableResult
  public func setHealthStatus(_ status: ServingStatus, for service: String = "") -> Self {
    stateLock.lock()
    let previous = healthStatuses[service]
    healthStatuses[service] = status
    let watchers = healthWatchers[service]?.values.map { $0 } ?? []
    stateLock.unlock()

    if previous != status {
      for watcher in watchers {
        watcher.yield(status.rawValue)
      }
    }
    return self
  }

  // MARK: - Lifecycle (`listen` & `shutdown`)

  /// Starts listening for incoming HTTP/2 and HTTP/1.1 connections on `host:port`.
  ///
  /// Defaults to `port: 0` (OS-assigned ephemeral port) and `host: "127.0.0.1"`.
  public func listen(port: Int = 0, host: String = "127.0.0.1") async throws -> ServerAddress {
    let sslContext: NIOSSLContext? = try tls?.makeNIOSSLContext()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: max(2, System.coreCount))

    let bootstrap = ServerBootstrap(group: group)
      .serverChannelOption(ChannelOptions.backlog, value: 256)
      .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
      .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
      .childChannelInitializer { [weak self] channel in
        guard let self else {
          return channel.eventLoop.makeSucceededVoidFuture()
        }
        if let sslContext {
          let alpnHandler = ApplicationProtocolNegotiationHandler { [weak self] result in
            guard let self else {
              return channel.eventLoop.makeSucceededVoidFuture()
            }
            switch result {
            case .negotiated("h2"):
              return self.configureHttp2ChildChannel(channel, sslHandler: nil)
            default:
              return self.configureHttp1ChildChannel(channel, sslHandler: nil)
            }
          }
          do {
            try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
            try channel.pipeline.syncOperations.addHandler(alpnHandler)
            return channel.eventLoop.makeSucceededVoidFuture()
          } catch {
            return channel.eventLoop.makeFailedFuture(error)
          }
        } else {
          let detector = CleartextProtocolDetectorHandler { [weak self] isHttp2, ch in
            guard let self else {
              return ch.eventLoop.makeSucceededVoidFuture()
            }
            if isHttp2 {
              return self.configureHttp2ChildChannel(ch, sslHandler: nil)
            } else {
              return self.configureHttp1ChildChannel(ch, sslHandler: nil)
            }
          }
          return channel.pipeline.addHandler(detector)
        }
      }

    let channel = try await bootstrap.bind(host: host, port: port).get()
    let boundPort = channel.localAddress?.port ?? port
    let scheme = tls != nil ? "https" : "http"
    let urlHost = host.contains(":") ? "[\(host)]" : host
    let urlPath = basePath == "/" ? "" : basePath
    let url = "\(scheme)://\(urlHost):\(boundPort)\(urlPath)"

    stateLock.withLock {
      self.eventLoopGroup = group
      self.serverChannel = channel
      self.isShuttingDown = false
    }

    return ServerAddress(host: host, port: boundPort, url: url)
  }

  /// Gracefully shuts down the server:
  /// 1. Stops accepting new connections.
  /// 2. Marks overall health (`""`) as ``ServingStatus/notServing``.
  /// 3. Sends HTTP/2 `GOAWAY(NO_ERROR)` on all active sessions.
  /// 4. Waits up to `gracePeriod` seconds for in-flight RPCs to complete.
  /// 5. Closes remaining connections and shuts down the event loop group.
  public func shutdown(gracePeriod: TimeInterval = 5.0) async {
    setHealthStatus(.notServing, for: "")

    let (srvChannel, h2Channels, group): (Channel?, [Channel], MultiThreadedEventLoopGroup?) =
      stateLock.withLock {
        isShuttingDown = true
        let s = serverChannel
        serverChannel = nil
        let h2 = Array(activeH2Channels.values)
        let g = eventLoopGroup
        eventLoopGroup = nil
        return (s, h2, g)
      }

    if let srvChannel {
      try? await srvChannel.close().get()
    }

    // Send HTTP/2 GOAWAY(NO_ERROR) on all active HTTP/2 parent channels.
    for ch in h2Channels {
      let frame = HTTP2Frame(
        streamID: .rootStream,
        payload: .goAway(lastStreamID: .maxID, errorCode: .noError, opaqueData: nil)
      )
      ch.eventLoop.execute {
        ch.writeAndFlush(frame, promise: nil)
      }
    }

    // Wait for in-flight calls to drain up to gracePeriod.
    if gracePeriod > 0 {
      await waitForInFlightDrain(timeout: gracePeriod)
    }

    // Force-close remaining channels.
    for ch in h2Channels {
      try? await ch.close().get()
    }

    // Close all health watchers cleanly.
    let allWatchers: [AsyncThrowingStream<String, Error>.Continuation] = stateLock.withLock {
      let w = healthWatchers.values.flatMap { $0.values }
      healthWatchers.removeAll()
      return w
    }
    for w in allWatchers {
      w.finish()
    }

    if let group {
      try? await group.shutdownGracefully()
    }
  }

  // MARK: - Internal helpers

  private func registerMethod(_ entry: RegisteredMethod) {
    stateLock.lock()
    defer { stateLock.unlock() }
    methodsByNumber[entry.number] = entry
    methodsByName[entry.name, default: []].append(entry.number)
  }

  private func registerBuiltInHealthMethods() {
    let checkEntry = RegisteredMethod(
      name: healthCheckMethod.name,
      number: healthCheckMethod.number,
      doc: healthCheckMethod.doc,
      requestStream: false,
      responseStream: false,
      requestTypeDescriptorJson: Serializers.string.typeDescriptor.asJson(),
      responseTypeDescriptorJson: Serializers.string.typeDescriptor.asJson(),
      kind: .unary { [weak self] rawReq, _, keepUnrecognized, maxNestingDepth in
        guard let self else {
          throw RpcError(.unavailable, "Server shut down")
        }
        let serviceName =
          (try? Serializers.string.fromBytes(
            Array(rawReq), keepUnrecognized: keepUnrecognized, maxNestingDepth: maxNestingDepth))
          ?? ""
        let status = self.stateLock.withLock { self.healthStatuses[serviceName] }
        guard let status else {
          throw RpcError(.notFound, "Unknown health service: \(serviceName)")
        }
        return Data(Serializers.string.toBytes(status.rawValue))
      },
      invokeSimpleJson: { [weak self] reqJson, keepUnrecognized, maxNestingDepth, readable, _ in
        guard let self else {
          throw RpcError(.unavailable, "Server shut down")
        }
        let serviceName =
          (try? Serializers.string.fromJson(
            reqJson, keepUnrecognized: keepUnrecognized, maxNestingDepth: maxNestingDepth)) ?? ""
        let status = self.stateLock.withLock { self.healthStatuses[serviceName] }
        guard let status else {
          throw RpcError(.notFound, "Unknown health service: \(serviceName)")
        }
        return Serializers.string.toJson(status.rawValue, readable: readable)
      }
    )

    let watchEntry = RegisteredMethod(
      name: healthWatchMethod.name,
      number: healthWatchMethod.number,
      doc: healthWatchMethod.doc,
      requestStream: false,
      responseStream: true,
      requestTypeDescriptorJson: Serializers.string.typeDescriptor.asJson(),
      responseTypeDescriptorJson: Serializers.string.typeDescriptor.asJson(),
      kind: .responseStream { [weak self] rawReq, ctx, keepUnrecognized, maxNestingDepth in
        AsyncThrowingStream { continuation in
          guard let self else {
            continuation.finish()
            return
          }
          let serviceName =
            (try? Serializers.string.fromBytes(
              Array(rawReq), keepUnrecognized: keepUnrecognized, maxNestingDepth: maxNestingDepth))
            ?? ""
          let id = UUID()

          let innerStream = AsyncThrowingStream<String, Error> { innerCont in
            self.stateLock.lock()
            let initial = self.healthStatuses[serviceName] ?? .serviceUnknown
            self.healthWatchers[serviceName, default: [:]][id] = innerCont
            self.stateLock.unlock()
            innerCont.yield(initial.rawValue)
          }

          let task = Task {
            ctx.flushResponseHeaders()
            do {
              for try await statusStr in innerStream {
                continuation.yield(Data(Serializers.string.toBytes(statusStr)))
              }
              continuation.finish()
            } catch {
              continuation.finish(throwing: error)
            }
          }

          let cleanup: @Sendable () -> Void = { [weak self] in
            task.cancel()
            guard let self else { return }
            self.stateLock.lock()
            let cont = self.healthWatchers[serviceName]?.removeValue(forKey: id)
            self.stateLock.unlock()
            cont?.finish()
          }

          ctx.cancellationToken.onCancel {
            cleanup()
            continuation.finish()
          }
          continuation.onTermination = { _ in
            cleanup()
          }
        }
      },
      invokeSimpleJson: nil
    )

    registerMethod(checkEntry)
    registerMethod(watchEntry)
  }

  private func incrementInFlight() {
    stateLock.lock()
    inFlightCalls += 1
    stateLock.unlock()
  }

  private func decrementInFlight() {
    stateLock.lock()
    inFlightCalls = max(0, inFlightCalls - 1)
    let toResume = inFlightCalls == 0 ? drainContinuations : []
    if inFlightCalls == 0 {
      drainContinuations.removeAll()
    }
    stateLock.unlock()
    for cont in toResume {
      cont.resume()
    }
  }

  private func waitForInFlightDrain(timeout: TimeInterval) async {
    let emptyNow = stateLock.withLock { inFlightCalls == 0 }
    if emptyNow {
      return
    }

    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
          let done = self.stateLock.withLock { () -> Bool in
            if self.inFlightCalls == 0 {
              return true
            }
            self.drainContinuations.append(cont)
            return false
          }
          if done {
            cont.resume()
          }
        }
      }
      group.addTask {
        let ns = UInt64(max(1, timeout * 1_000_000_000))
        try? await Task.sleep(nanoseconds: ns)
      }
      await group.next()
      group.cancelAll()
      // Resume any pending drain continuations so we don't leak them.
      let remaining = self.stateLock.withLock { () -> [CheckedContinuation<Void, Never>] in
        let r = self.drainContinuations
        self.drainContinuations.removeAll()
        return r
      }
      for c in remaining {
        c.resume()
      }
    }
  }

  private func configureHttp2ChildChannel(
    _ channel: Channel,
    sslHandler: NIOSSLServerHandler?
  ) -> EventLoopFuture<Void> {
    let chId = ObjectIdentifier(channel)
    stateLock.lock()
    activeH2Channels[chId] = channel
    stateLock.unlock()
    channel.closeFuture.whenComplete { [weak self] _ in
      guard let self else { return }
      self.stateLock.lock()
      self.activeH2Channels.removeValue(forKey: chId)
      self.stateLock.unlock()
    }

    let peerAddr = channel.remoteAddress?.description
    let peerCert = extractPeerCertificate(from: sslHandler)

    var localSettings = nioDefaultSettings.filter { $0.parameter != .maxConcurrentStreams }
    localSettings.append(
      HTTP2Setting(parameter: .maxConcurrentStreams, value: self.maxConcurrentStreams)
    )

    return channel.configureHTTP2Pipeline(
      mode: .server,
      initialLocalSettings: localSettings,
      inboundStreamInitializer: { [weak self] streamChannel in
        guard let self else {
          return streamChannel.eventLoop.makeSucceededVoidFuture()
        }
        let handler = SkirHttp2ServerStreamHandler(
          server: self,
          peerAddress: peerAddr,
          peerCertificate: peerCert
        )
        return streamChannel.pipeline.addHandler(handler)
      }
    ).map { _ in () }
  }

  private func configureHttp1ChildChannel(
    _ channel: Channel,
    sslHandler: NIOSSLServerHandler?
  ) -> EventLoopFuture<Void> {
    let peerAddr = channel.remoteAddress?.description
    let peerCert = extractPeerCertificate(from: sslHandler)
    return channel.pipeline.configureHTTPServerPipeline(withErrorHandling: true).flatMapThrowing {
      try channel.pipeline.syncOperations.addHandler(IdleStateHandler(readTimeout: .seconds(60)))
      let handler = SkirHttp1ServerHandler(
        server: self,
        peerAddress: peerAddr,
        peerCertificate: peerCert
      )
      try channel.pipeline.syncOperations.addHandler(handler)
    }
  }

  private func extractPeerCertificate(from sslHandler: NIOSSLServerHandler?) -> PeerCertificateInfo?
  {
    // NIOSSLServerHandler exposes channel peer cert via channel.pipeline.syncOperations if needed;
    // keep safe non-throwing extraction.
    _ = sslHandler
    return nil
  }

  // MARK: - Routing & Dispatch

  func resolveMethod(number: Int64?, name: String?) -> RegisteredMethod? {
    stateLock.lock()
    defer { stateLock.unlock() }
    if let number, let m = methodsByNumber[number] {
      return m
    }
    if let name, let nums = methodsByName[name], nums.count == 1, let m = methodsByNumber[nums[0]] {
      return m
    }
    return nil
  }

  func currentInterceptors() -> [ServerInterceptor<AuthMeta>] {
    stateLock.lock()
    defer { stateLock.unlock() }
    return interceptors
  }

  func healthStatus(for service: String) -> ServingStatus? {
    stateLock.lock()
    defer { stateLock.unlock() }
    return healthStatuses[service]
  }

  func corsHeaders() -> Headers {
    Headers.of(
      ("access-control-allow-origin", "*"),
      ("access-control-allow-methods", "GET, POST, OPTIONS"),
      (
        "access-control-allow-headers",
        "content-type, skir-encoding, skir-accept-encoding, skir-timeout, authorization, *"
      ),
      (
        "access-control-expose-headers",
        "content-type, skir-encoding, skir-accept-encoding, skir-timeout, skir-status, skir-message, skir-status-details-bin"
      )
    )
  }

  func buildListJson() -> String {
    stateLock.lock()
    let entries = methodsByNumber.values
      .filter { $0.number != healthCheckMethod.number && $0.number != healthWatchMethod.number }
      .sorted { $0.number < $1.number }
    stateLock.unlock()

    var methods: [[String: Any]] = []
    for e in entries {
      var obj: [String: Any] = [
        "method": e.name,
        "number": e.number,
        "requestStream": e.requestStream,
        "responseStream": e.responseStream,
      ]
      if let reqDesc = try? JSONSerialization.jsonObject(
        with: Data(e.requestTypeDescriptorJson.utf8))
      {
        obj["request"] = reqDesc
      }
      if let respDesc = try? JSONSerialization.jsonObject(
        with: Data(e.responseTypeDescriptorJson.utf8))
      {
        obj["response"] = respDesc
      }
      if !e.doc.isEmpty {
        obj["doc"] = e.doc
      }
      methods.append(obj)
    }
    let result: [String: Any] = ["methods": methods]
    guard let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted),
      let json = String(data: data, encoding: .utf8)
    else {
      return "{\"methods\":[]}"
    }
    return json
  }

  func buildStudioHtml() -> String {
    let safe =
      studioAppJsUrl
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "\"", with: "&#34;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
    return """
      <!DOCTYPE html><html>
        <head>
          <meta charset="utf-8" />
          <title>RPC Studio</title>
          <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>\u{26A1}</text></svg>">
          <script src="\(safe)"></script>
        </head>
        <body style="margin: 0; padding: 0;">
          <skir-studio-app></skir-studio-app>
        </body>
      </html>
      """
  }

  /// Dispatches a framed `application/skir` RPC over either HTTP/2 or HTTP/1.1 chunked transport.
  func handleFramedRpc(
    path: String,
    requestHeaders: Headers,
    inboundBuffer: SkirInboundBuffer,
    peerAddress: String?,
    peerCertificate: PeerCertificateInfo?,
    cancellationToken: RpcCancellationToken,
    sendHeaders: @escaping @Sendable (Int, Headers) -> Void,
    sendData: @escaping @Sendable ([UInt8], Bool) -> Void
  ) async {
    incrementInFlight()
    defer { decrementInFlight() }

    // Parse method path: `{basePath}/{urlEncodedMethodName}:{methodNumber}`
    let routeSuffix = stripBasePath(path, basePath: basePath)
    let cleaned = routeSuffix.hasPrefix("/") ? String(routeSuffix.dropFirst()) : routeSuffix
    let parts = cleaned.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let methodName = parts.first.map { String($0).removingPercentEncoding ?? String($0) }
    let methodNumber: Int64? = parts.count == 2 ? Int64(parts[1]) : nil

    // Negotiate response compression
    let responseCodec = compressionRegistry.negotiateResponseCodec(
      preferred: responseCompression,
      clientAcceptEncoding: requestHeaders.getFirst("skir-accept-encoding")
    )
    let acceptEncodingOut = compressionRegistry.acceptEncodingHeader

    let headersSentFlag = OnceFlag()

    let ensureHeadersSent: @Sendable (Headers) -> Void = { extraHeaders in
      guard headersSentFlag.tryMark() else {
        return
      }

      var hdrs = extraHeaders
      hdrs.set("content-type", "application/skir")
      if responseCodec.name != "identity" {
        hdrs.set("skir-encoding", responseCodec.name)
      }
      if !acceptEncodingOut.isEmpty {
        hdrs.set("skir-accept-encoding", acceptEncodingOut)
      }
      if self.enableCors {
        hdrs = hdrs.overridden(with: self.corsHeaders())
      }
      sendHeaders(200, hdrs)
    }

    let finishWithEos: @Sendable (EndOfStreamPayload, Headers) -> Void = { eos, respHeaders in
      ensureHeadersSent(respHeaders)
      let frameBytes =
        (try? encodeSkirFrame(
          payload: eos.encodeJson(),
          isEndOfStream: true,
          codec: responseCodec,
          minCompressionBytes: self.minCompressionBytes,
          maxSendMessageBytes: self.maxSendMessageBytes
        )) ?? []
      sendData(frameBytes, true)
    }

    // Validate inbound encoding
    let reqEncodingName = requestHeaders.getFirst("skir-encoding") ?? "identity"
    guard let requestCodec = compressionRegistry.codec(named: reqEncodingName) else {
      finishWithEos(
        EndOfStreamPayload(
          code: RpcErrorCode.unimplemented.wireNumber,
          message: "Unsupported skir-encoding: \(reqEncodingName)"
        ),
        .empty
      )
      return
    }

    guard let method = resolveMethod(number: methodNumber, name: methodName) else {
      finishWithEos(
        EndOfStreamPayload(
          code: RpcErrorCode.unimplemented.wireNumber,
          message: "Method not found: \(cleaned)"
        ),
        .empty
      )
      return
    }

    // Parse deadline from `skir-timeout`
    var deadlineEpochMs: Int64? = nil
    var deadlineTask: Task<Void, Never>? = nil
    if let rawTimeout = requestHeaders.getFirst("skir-timeout"),
      let timeoutSecs = parseSkirTimeout(rawTimeout)
    {
      let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
      deadlineEpochMs = nowMs + Int64((timeoutSecs * 1000.0).rounded())
      if timeoutSecs <= 0 {
        cancellationToken.cancel(reason: "deadline_exceeded")
        finishWithEos(
          EndOfStreamPayload(
            code: RpcErrorCode.deadlineExceeded.wireNumber,
            message: "Deadline exceeded"
          ),
          .empty
        )
        return
      }
      deadlineTask = Task {
        let ns = UInt64(max(1, timeoutSecs * 1_000_000_000))
        try? await Task.sleep(nanoseconds: ns)
        if !Task.isCancelled {
          cancellationToken.cancel(reason: "deadline_exceeded")
        }
      }
    }
    defer { deadlineTask?.cancel() }

    // Authenticate caller
    let authMeta: AuthMeta
    do {
      authMeta = try await authExtractor(requestHeaders)
    } catch {
      let rpcErr = convertToRpcError(
        error, methodName: method.name, methodNumber: method.number, requestHeaders: requestHeaders)
      finishWithEos(
        EndOfStreamPayload(
          code: rpcErr.code.wireNumber,
          message: rpcErr.message,
          details: rpcErr.rawDetails.isEmpty
            ? nil : encodeRpcErrorDetailsBase64(rpcErr.rawDetails),
          trailers: rpcErr.headers
        ),
        .empty
      )
      return
    }

    // Build ServerCallContext
    let ctxBox = ServerCallContextBox<AuthMeta>()
    let ctx = ServerCallContext<AuthMeta>(
      auth: authMeta,
      requestHeaders: requestHeaders,
      deadlineEpochMs: deadlineEpochMs,
      peerAddress: peerAddress,
      peerCertificate: peerCertificate,
      cancellationToken: cancellationToken,
      flushHeaders: {
        if let c = ctxBox.context {
          ensureHeadersSent(c.responseHeaders)
        }
      }
    )
    ctxBox.context = ctx

    // Build framed inbound message stream (atomically draining buffered chunks!)
    let rawChunkStream = inboundBuffer.makeStream()
    let messageStream = AsyncThrowingStream<Data, Error> { continuation in
      let task = Task {
        var decoder = FrameDecoder(
          codec: requestCodec,
          maxReceiveMessageBytes: self.maxReceiveMessageBytes
        )
        do {
          for try await chunk in rawChunkStream {
            let frames = try decoder.push(chunk)
            for f in frames {
              if !f.isEndOfStream {
                continuation.yield(Data(f.payload))
              }
            }
          }
          try decoder.finish()
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      cancellationToken.onCancel { task.cancel() }
      continuation.onTermination = { _ in task.cancel() }
    }

    let sendMessage: @Sendable (Data) throws -> Void = { payloadData in
      ensureHeadersSent(ctx.responseHeaders)
      let frameBytes = try encodeSkirFrame(
        payload: Array(payloadData),
        isEndOfStream: false,
        codec: responseCodec,
        minCompressionBytes: self.minCompressionBytes,
        maxSendMessageBytes: self.maxSendMessageBytes
      )
      sendData(frameBytes, false)
    }

    let invokeCore: @Sendable () async throws -> Void = {
      switch method.kind {
      case .unary(let handler):
        var firstReq: Data? = nil
        for try await msg in messageStream {
          firstReq = msg
          break
        }
        guard let reqData = firstReq else {
          throw RpcError(.invalidArgument, "Missing request message for unary RPC \(method.name)")
        }
        let resData = try await handler(
          reqData, ctx, self.keepUnrecognizedValues, self.maxNestingDepth)
        try sendMessage(resData)

      case .responseStream(let handler):
        var firstReq: Data? = nil
        for try await msg in messageStream {
          firstReq = msg
          break
        }
        guard let reqData = firstReq else {
          throw RpcError(
            .invalidArgument, "Missing request message for response-streaming RPC \(method.name)")
        }
        let resStream = handler(reqData, ctx, self.keepUnrecognizedValues, self.maxNestingDepth)
        for try await resData in resStream {
          if cancellationToken.isCancelled {
            break
          }
          try sendMessage(resData)
        }

      case .requestStream(let handler):
        let resData = try await handler(
          messageStream, ctx, self.keepUnrecognizedValues, self.maxNestingDepth)
        try sendMessage(resData)

      case .bidiStream(let handler):
        let resStream = handler(
          messageStream, ctx, self.keepUnrecognizedValues, self.maxNestingDepth)
        for try await resData in resStream {
          if cancellationToken.isCancelled {
            break
          }
          try sendMessage(resData)
        }
      }
    }

    // Run interceptor chain around core invocation
    let chain = currentInterceptors()
    let interceptCall = ServerInterceptCall(
      methodName: method.name,
      methodNumber: method.number,
      requestStream: method.requestStream,
      responseStream: method.responseStream,
      context: ctx
    )

    var runner: @Sendable () async throws -> Void = invokeCore
    for interceptor in chain.reversed() {
      let next = runner
      runner = {
        try await interceptor(interceptCall, next)
      }
    }

    do {
      try await runner()
      if cancellationToken.isCancelled {
        let code: RpcErrorCode =
          cancellationToken.reason == "deadline_exceeded" ? .deadlineExceeded : .cancelled
        finishWithEos(
          EndOfStreamPayload(
            code: code.wireNumber,
            message: code == .deadlineExceeded ? "Deadline exceeded" : "Call cancelled",
            trailers: ctx.responseTrailers
          ),
          ctx.responseHeaders
        )
      } else {
        finishWithEos(
          EndOfStreamPayload(code: 0, trailers: ctx.responseTrailers),
          ctx.responseHeaders
        )
      }
    } catch {
      if cancellationToken.isCancelled && cancellationToken.reason == "deadline_exceeded" {
        finishWithEos(
          EndOfStreamPayload(
            code: RpcErrorCode.deadlineExceeded.wireNumber,
            message: "Deadline exceeded",
            trailers: ctx.responseTrailers
          ),
          ctx.responseHeaders
        )
        return
      }
      let rpcErr = convertToRpcError(
        error,
        methodName: method.name,
        methodNumber: method.number,
        requestHeaders: requestHeaders
      )
      let trailers = ctx.responseTrailers.overridden(with: rpcErr.headers)
      finishWithEos(
        EndOfStreamPayload(
          code: rpcErr.code.wireNumber,
          message: rpcErr.message,
          details: rpcErr.rawDetails.isEmpty
            ? nil : encodeRpcErrorDetailsBase64(rpcErr.rawDetails),
          trailers: trailers
        ),
        ctx.responseHeaders
      )
    }
  }

  /// Dispatches an HTTP/1.1 simple unary request (`POST` body or `GET` query string),
  /// `?studio`, `?list`, or `GET /healthz`.
  func handleSimpleHttpRequest(
    httpMethod: String,
    uri: String,
    requestHeaders: Headers,
    bodyBytes: [UInt8],
    peerAddress: String?,
    peerCertificate: PeerCertificateInfo?,
    cancellationToken: RpcCancellationToken
  ) async -> (status: Int, contentType: String, headers: Headers, body: [UInt8]) {
    incrementInFlight()
    defer { decrementInFlight() }

    let (pathOnly, rawQuery) = splitUriPathAndQuery(uri)
    let cors = enableCors ? corsHeaders() : .empty

    if httpMethod == "OPTIONS" && enableCors {
      return (204, "text/plain; charset=utf-8", cors, [])
    }

    // Health check endpoint: GET {basePath}/healthz?service=...
    let healthPath = basePath == "/" ? "/healthz" : "\(basePath)/healthz"
    if enableHealthService && httpMethod == "GET" && pathOnly == healthPath {
      let serviceName = parseQueryParam(rawQuery, name: "service") ?? ""
      guard let status = healthStatus(for: serviceName) else {
        return (404, "text/plain; charset=utf-8", cors, Array("NOT_FOUND".utf8))
      }
      let httpCode = status == .serving ? 200 : 503
      return (httpCode, "text/plain; charset=utf-8", cors, Array(status.rawValue.utf8))
    }

    // Simple unary body: GET uses decoded query string; POST uses raw body.
    let bodyStr: String
    if httpMethod == "GET" {
      bodyStr = rawQuery?.removingPercentEncoding ?? rawQuery ?? ""
    } else {
      bodyStr = String(decoding: bodyBytes, as: UTF8.self)
    }

    switch bodyStr {
    case "", "studio":
      if !exposeSchema {
        return (404, "text/plain; charset=utf-8", cors, Array("not found".utf8))
      }
      return (200, "text/html; charset=utf-8", cors, Array(buildStudioHtml().utf8))
    case "list":
      if !exposeSchema {
        return (404, "text/plain; charset=utf-8", cors, Array("not found".utf8))
      }
      return (200, "application/json", cors, Array(buildListJson().utf8))
    default:
      break
    }

    // Parse either JSON object or colon-separated request
    let method: RegisteredMethod
    let reqJson: String
    let readable: Bool

    let first = bodyStr.unicodeScalars.first.map { Character($0) } ?? " "
    if first == "{" || first.isWhitespace {
      if maxNestingDepth >= 0 {
        if let depthErr = checkJsonNestingDepth(bodyStr, maxNestingDepth: maxNestingDepth + 1) {
          return (400, "text/plain; charset=utf-8", cors, Array("bad request: \(depthErr)".utf8))
        }
      }
      guard let data = bodyStr.data(using: .utf8),
        let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      else {
        return (400, "text/plain; charset=utf-8", cors, Array("bad request: invalid JSON".utf8))
      }
      guard let methodVal = parsed["method"] else {
        return (
          400, "text/plain; charset=utf-8", cors,
          Array("bad request: missing 'method' field in JSON".utf8)
        )
      }
      let resolved: RegisteredMethod?
      if let num = methodVal as? Int {
        resolved = resolveMethod(number: Int64(num), name: nil)
      } else if let num = methodVal as? Double, num == num.rounded() {
        resolved = resolveMethod(number: Int64(num), name: nil)
      } else if let name = methodVal as? String {
        resolved = resolveMethod(number: nil, name: name)
      } else {
        resolved = nil
      }
      guard let found = resolved, !found.requestStream, !found.responseStream else {
        return (
          400, "text/plain; charset=utf-8", cors,
          Array("bad request: unary method not found".utf8)
        )
      }
      guard parsed.keys.contains("request"), let reqVal = parsed["request"] else {
        return (
          400, "text/plain; charset=utf-8", cors,
          Array("bad request: missing 'request' field in JSON".utf8)
        )
      }
      if reqVal is NSNull {
        reqJson = "null"
      } else if let d = try? JSONSerialization.data(
        withJSONObject: reqVal, options: .fragmentsAllowed),
        let s = String(data: d, encoding: .utf8)
      {
        reqJson = s
      } else {
        return (
          400, "text/plain; charset=utf-8", cors, Array("bad request: invalid 'request' field".utf8)
        )
      }
      method = found
      readable = true
    } else {
      let parts = bodyStr.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
      guard parts.count == 4 else {
        return (
          400, "text/plain; charset=utf-8", cors, Array("bad request: invalid request format".utf8)
        )
      }
      let nameStr = String(parts[0])
      let numStr = String(parts[1])
      let formatStr = String(parts[2])
      let resolved: RegisteredMethod?
      if numStr.isEmpty {
        resolved = resolveMethod(number: nil, name: nameStr)
      } else if let num = Int64(numStr) {
        resolved = resolveMethod(number: num, name: nil)
      } else {
        return (
          400, "text/plain; charset=utf-8", cors,
          Array("bad request: can't parse method number".utf8)
        )
      }
      guard let found = resolved, !found.requestStream, !found.responseStream else {
        return (
          400, "text/plain; charset=utf-8", cors,
          Array("bad request: method not found: \(nameStr)".utf8)
        )
      }
      method = found
      reqJson = parts[3].isEmpty ? "{}" : String(parts[3])
      readable = formatStr == "readable"
    }

    // Parse deadline
    var deadlineEpochMs: Int64? = nil
    if let rawTimeout = requestHeaders.getFirst("skir-timeout"),
      let timeoutSecs = parseSkirTimeout(rawTimeout)
    {
      let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
      deadlineEpochMs = nowMs + Int64((timeoutSecs * 1000.0).rounded())
    }

    // Auth
    let authMeta: AuthMeta
    do {
      authMeta = try await authExtractor(requestHeaders)
    } catch {
      let rpcErr = convertToRpcError(
        error, methodName: method.name, methodNumber: method.number, requestHeaders: requestHeaders)
      return makeSimpleErrorResponse(rpcErr, baseHeaders: cors)
    }

    let ctx = ServerCallContext<AuthMeta>(
      auth: authMeta,
      requestHeaders: requestHeaders,
      deadlineEpochMs: deadlineEpochMs,
      peerAddress: peerAddress,
      peerCertificate: peerCertificate,
      cancellationToken: cancellationToken
    )

    guard let invokeSimple = method.invokeSimpleJson else {
      return (
        400, "text/plain; charset=utf-8", cors, Array("bad request: method is streaming".utf8)
      )
    }

    let resultBox = ResultBox<String>()
    let interceptCall = ServerInterceptCall(
      methodName: method.name,
      methodNumber: method.number,
      requestStream: false,
      responseStream: false,
      context: ctx
    )
    var runner: @Sendable () async throws -> Void = {
      let out = try await invokeSimple(
        reqJson, self.keepUnrecognizedValues, self.maxNestingDepth, readable, ctx)
      resultBox.value = out
    }
    for interceptor in currentInterceptors().reversed() {
      let next = runner
      runner = { try await interceptor(interceptCall, next) }
    }

    do {
      try await runner()
      let respHeaders = cors.overridden(with: ctx.responseHeaders)
      return (200, "application/json", respHeaders, Array((resultBox.value ?? "").utf8))
    } catch {
      let rpcErr = convertToRpcError(
        error, methodName: method.name, methodNumber: method.number, requestHeaders: requestHeaders)
      let merged = cors.overridden(with: ctx.responseHeaders).overridden(with: rpcErr.headers)
      return makeSimpleErrorResponse(rpcErr, baseHeaders: merged)
    }
  }

  private func makeSimpleErrorResponse(
    _ rpcErr: RpcError,
    baseHeaders: Headers
  ) -> (status: Int, contentType: String, headers: Headers, body: [UInt8]) {
    var hdrs = baseHeaders
    hdrs.set("skir-status", String(rpcErr.code.wireNumber))
    if !rpcErr.message.isEmpty {
      hdrs.set("skir-message", encodeSkirStatusMessage(rpcErr.message))
    }
    if !rpcErr.rawDetails.isEmpty {
      hdrs.set("skir-status-details-bin", encodeRpcErrorDetailsBase64(rpcErr.rawDetails))
    }
    let body = rpcErr.message.isEmpty ? rpcErr.code.rawValue : rpcErr.message
    return (rpcErr.code.httpStatus, "text/plain; charset=utf-8", hdrs, Array(body.utf8))
  }

  private func convertToRpcError(
    _ error: Error,
    methodName: String,
    methodNumber: Int64,
    requestHeaders: Headers
  ) -> RpcError {
    let info = ServerErrorInfo(
      error: error,
      methodName: methodName,
      methodNumber: methodNumber,
      requestHeaders: requestHeaders
    )
    errorLogger(info)
    if let rpcErr = error as? RpcError {
      return rpcErr
    }
    if let legacyErr = error as? _LegacyServiceError {
      return RpcError(
        RpcErrorCode.fromHttpStatus(legacyErr.legacyStatusCode),
        legacyErr.legacyMessage
      )
    }
    if error is CancellationError {
      return RpcError(.cancelled, "Call cancelled")
    }
    let msg = canSendUnknownErrorMessage(info) ? "server error: \(error)" : "server error"
    return RpcError(.internal, msg)
  }
}

// =============================================================================
// Thread-Safe Boxes & Inbound Buffer (Eliminates Event-Loop Race Bug #12)
// =============================================================================

private final class ServerCallContextBox<AuthMeta: Sendable>: @unchecked Sendable {
  var context: ServerCallContext<AuthMeta>?
}

private final class ResultBox<T>: @unchecked Sendable {
  var value: T?
}

private final class OnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var marked = false

  func tryMark() -> Bool {
    lock.withLock {
      if marked { return false }
      marked = true
      return true
    }
  }
}

/// Lock-protected inbound byte-chunk buffer bridging NIO event-loop `DATA` frames
/// with Swift's `AsyncThrowingStream`, ensuring atomic drain + callback registration.
final class SkirInboundBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var pendingChunks: [[UInt8]] = []
  private var ended = false
  private var failure: Error?
  private var continuation: AsyncThrowingStream<[UInt8], Error>.Continuation?

  func push(_ chunk: [UInt8]) {
    lock.lock()
    if let continuation {
      lock.unlock()
      if !chunk.isEmpty {
        continuation.yield(chunk)
      }
      return
    }
    if !ended && !chunk.isEmpty {
      pendingChunks.append(chunk)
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
      let buffered = pendingChunks
      pendingChunks.removeAll()
      let alreadyEnded = ended
      let err = failure
      if !alreadyEnded {
        self.continuation = cont
      }
      lock.unlock()

      for chunk in buffered {
        cont.yield(chunk)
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

// =============================================================================
// Cleartext HTTP/2 (`h2c` "PRI ") vs HTTP/1.1 Protocol Detector
// =============================================================================

private final class CleartextProtocolDetectorHandler: ChannelInboundHandler,
  RemovableChannelHandler
{
  typealias InboundIn = ByteBuffer
  typealias InboundOut = ByteBuffer

  private let configure: (Bool, Channel) -> EventLoopFuture<Void>
  private var buffer = ByteBuffer()
  private var configuring = false
  private var configured = false

  init(configure: @escaping (Bool, Channel) -> EventLoopFuture<Void>) {
    self.configure = configure
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    var chunk = unwrapInboundIn(data)
    if configured {
      context.fireChannelRead(data)
      return
    }
    buffer.writeBuffer(&chunk)
    if configuring {
      return
    }
    guard buffer.readableBytes >= 4 else {
      return
    }
    configuring = true
    let bytes = buffer.getBytes(at: buffer.readerIndex, length: 4) ?? []
    let isHttp2 = bytes == [0x50, 0x52, 0x49, 0x20]  // "PRI "

    let channel = context.channel
    let loop = context.eventLoop
    let future = configure(isHttp2, channel)
    future.whenComplete { result in
      loop.execute {
        switch result {
        case .success:
          self.configured = true
          let buffered = self.buffer
          self.buffer = ByteBuffer()
          if buffered.readableBytes > 0 {
            context.fireChannelRead(self.wrapInboundOut(buffered))
            context.fireChannelReadComplete()
          }
          _ = channel.pipeline.removeHandler(self)
        case .failure:
          channel.close(promise: nil)
        }
      }
    }
  }
}

// =============================================================================
// HTTP/2 Stream Handler
// =============================================================================

private final class SkirHttp2ServerStreamHandler<AuthMeta: Sendable>: ChannelInboundHandler,
  @unchecked Sendable
{
  typealias InboundIn = HTTP2Frame.FramePayload
  typealias OutboundOut = HTTP2Frame.FramePayload

  private let server: RpcServer<AuthMeta>
  private let peerAddress: String?
  private let peerCertificate: PeerCertificateInfo?

  private let inboundBuffer = SkirInboundBuffer()
  private let cancellationToken = RpcCancellationToken()
  private var started = false
  private var isSimpleHttp = false
  private var simpleMethod = "POST"
  private var simpleUri = "/"
  private var simpleHeaders = Headers()
  private var simpleBody: [UInt8] = []
  private var simpleBodyTooLarge = false

  init(
    server: RpcServer<AuthMeta>,
    peerAddress: String?,
    peerCertificate: PeerCertificateInfo?
  ) {
    self.server = server
    self.peerAddress = peerAddress
    self.peerCertificate = peerCertificate
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let payload = unwrapInboundIn(data)
    switch payload {
    case .headers(let headersPayload):
      var headers = Headers()
      var method = "POST"
      var path = "/"
      for (name, value, _) in headersPayload.headers {
        let lower = name.lowercased()
        if lower == ":method" {
          method = value
        } else if lower == ":path" {
          path = value
        } else if !lower.hasPrefix(":") {
          headers.append(lower, value)
        }
      }

      let contentType = (headers.getFirst("content-type") ?? "").lowercased()
      if method == "POST" && contentType.hasPrefix("application/skir") {
        started = true
        let channel = context.channel
        let serverRef = self.server
        let buf = self.inboundBuffer
        let cancelTok = self.cancellationToken
        let peerAddr = self.peerAddress
        let peerCert = self.peerCertificate

        if headersPayload.endStream {
          buf.finish()
        }

        Task {
          await serverRef.handleFramedRpc(
            path: path,
            requestHeaders: headers,
            inboundBuffer: buf,
            peerAddress: peerAddr,
            peerCertificate: peerCert,
            cancellationToken: cancelTok,
            sendHeaders: { status, respHeaders in
              var hpack = HPACKHeaders()
              hpack.add(name: ":status", value: String(status))
              for (k, v) in respHeaders {
                hpack.add(name: k, value: v)
              }
              let frame = HTTP2Frame.FramePayload.headers(.init(headers: hpack, endStream: false))
              channel.eventLoop.execute {
                channel.writeAndFlush(frame, promise: nil)
              }
            },
            sendData: { bytes, endStream in
              channel.eventLoop.execute {
                var bb = channel.allocator.buffer(capacity: bytes.count)
                bb.writeBytes(bytes)
                let frame = HTTP2Frame.FramePayload.data(
                  .init(data: .byteBuffer(bb), endStream: endStream))
                channel.writeAndFlush(frame, promise: nil)
              }
            }
          )
        }
      } else {
        // Simple HTTP/1.1-style unary request arriving over HTTP/2
        isSimpleHttp = true
        simpleMethod = method
        simpleUri = path
        simpleHeaders = headers
        if method == "POST",
          let clStr = headers.getFirst("content-length"),
          let cl = Int(clStr.trimmingCharacters(in: .whitespaces)),
          cl > server.maxReceiveMessageBytes
        {
          simpleBodyTooLarge = true
          sendSimpleH2PayloadTooLarge(channel: context.channel)
          return
        }
        if headersPayload.endStream {
          dispatchSimpleHttp(channel: context.channel)
        }
      }

    case .data(let dataPayload):
      var bytes: [UInt8] = []
      if case .byteBuffer(var bb) = dataPayload.data {
        bytes = bb.readBytes(length: bb.readableBytes) ?? []
      }
      if isSimpleHttp {
        if simpleBodyTooLarge {
          return
        }
        if simpleBody.count + bytes.count > server.maxReceiveMessageBytes {
          simpleBodyTooLarge = true
          simpleBody = []
          sendSimpleH2PayloadTooLarge(channel: context.channel)
          return
        }
        simpleBody.append(contentsOf: bytes)
        if dataPayload.endStream {
          dispatchSimpleHttp(channel: context.channel)
        }
      } else {
        inboundBuffer.push(bytes)
        if dataPayload.endStream {
          inboundBuffer.finish()
        }
      }

    case .rstStream:
      cancellationToken.cancel(reason: "rst_stream")
      inboundBuffer.finish(throwing: RpcError(.cancelled, "Stream reset by client"))

    default:
      break
    }
  }

  func channelInactive(context: ChannelHandlerContext) {
    cancellationToken.cancel(reason: "channel_inactive")
    inboundBuffer.finish()
  }

  private func sendSimpleH2PayloadTooLarge(channel: Channel) {
    let body = Array("Payload Too Large".utf8)
    var hpack = HPACKHeaders()
    hpack.add(name: ":status", value: "413")
    hpack.add(name: "content-type", value: "text/plain; charset=utf-8")
    let headerFrame = HTTP2Frame.FramePayload.headers(.init(headers: hpack, endStream: false))
    channel.write(headerFrame, promise: nil)
    var bb = channel.allocator.buffer(capacity: body.count)
    bb.writeBytes(body)
    let dataFrame = HTTP2Frame.FramePayload.data(.init(data: .byteBuffer(bb), endStream: true))
    channel.writeAndFlush(dataFrame, promise: nil)
  }

  private func dispatchSimpleHttp(channel: Channel) {
    let serverRef = self.server
    let m = simpleMethod
    let uri = simpleUri
    let hdrs = simpleHeaders
    let body = simpleBody
    let peerAddr = peerAddress
    let peerCert = peerCertificate
    let cancelTok = cancellationToken

    Task {
      let res = await serverRef.handleSimpleHttpRequest(
        httpMethod: m,
        uri: uri,
        requestHeaders: hdrs,
        bodyBytes: body,
        peerAddress: peerAddr,
        peerCertificate: peerCert,
        cancellationToken: cancelTok
      )
      channel.eventLoop.execute {
        var hpack = HPACKHeaders()
        hpack.add(name: ":status", value: String(res.status))
        hpack.add(name: "content-type", value: res.contentType)
        for (k, v) in res.headers {
          hpack.add(name: k, value: v)
        }
        let headerFrame = HTTP2Frame.FramePayload.headers(
          .init(headers: hpack, endStream: res.body.isEmpty))
        channel.write(headerFrame, promise: nil)
        if !res.body.isEmpty {
          var bb = channel.allocator.buffer(capacity: res.body.count)
          bb.writeBytes(res.body)
          let dataFrame = HTTP2Frame.FramePayload.data(
            .init(data: .byteBuffer(bb), endStream: true))
          channel.write(dataFrame, promise: nil)
        }
        channel.flush()
      }
    }
  }
}

// =============================================================================
// HTTP/1.1 Server Handler (Supports Simple Unary + Chunked `application/skir`)
// =============================================================================

private final class SkirHttp1ServerHandler<AuthMeta: Sendable>: ChannelInboundHandler,
  @unchecked Sendable
{
  typealias InboundIn = HTTPServerRequestPart
  typealias OutboundOut = HTTPServerResponsePart

  private let server: RpcServer<AuthMeta>
  private let peerAddress: String?
  private let peerCertificate: PeerCertificateInfo?

  private var currentHead: HTTPRequestHead?
  private var isFramed = false
  private var framedInboundBuffer: SkirInboundBuffer?
  private var framedCancelToken: RpcCancellationToken?
  private var simpleBody: [UInt8] = []
  private var simpleBodyTooLarge = false

  init(
    server: RpcServer<AuthMeta>,
    peerAddress: String?,
    peerCertificate: PeerCertificateInfo?
  ) {
    self.server = server
    self.peerAddress = peerAddress
    self.peerCertificate = peerCertificate
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let part = unwrapInboundIn(data)
    switch part {
    case .head(let head):
      currentHead = head
      simpleBody = []
      simpleBodyTooLarge = false
      var headers = Headers()
      for (k, v) in head.headers {
        headers.append(k, v)
      }
      let contentType = (headers.getFirst("content-type") ?? "").lowercased()
      if head.method == .POST && contentType.hasPrefix("application/skir") {
        isFramed = true
        let buf = SkirInboundBuffer()
        let cancelTok = RpcCancellationToken()
        framedInboundBuffer = buf
        framedCancelToken = cancelTok
        let channel = context.channel
        let serverRef = self.server
        let version = head.version
        let uri = head.uri
        let peerAddr = peerAddress
        let peerCert = peerCertificate

        Task {
          await serverRef.handleFramedRpc(
            path: uri,
            requestHeaders: headers,
            inboundBuffer: buf,
            peerAddress: peerAddr,
            peerCertificate: peerCert,
            cancellationToken: cancelTok,
            sendHeaders: { status, respHeaders in
              channel.eventLoop.execute {
                var nioHeaders = HTTPHeaders()
                for (k, v) in respHeaders {
                  nioHeaders.add(name: k, value: v)
                }
                nioHeaders.replaceOrAdd(name: "transfer-encoding", value: "chunked")
                let respHead = HTTPResponseHead(
                  version: version,
                  status: HTTPResponseStatus(statusCode: status),
                  headers: nioHeaders
                )
                channel.writeAndFlush(HTTPServerResponsePart.head(respHead), promise: nil)
              }
            },
            sendData: { bytes, endStream in
              channel.eventLoop.execute {
                if !bytes.isEmpty {
                  var bb = channel.allocator.buffer(capacity: bytes.count)
                  bb.writeBytes(bytes)
                  channel.write(HTTPServerResponsePart.body(.byteBuffer(bb)), promise: nil)
                }
                if endStream {
                  channel.write(HTTPServerResponsePart.end(nil), promise: nil)
                }
                channel.flush()
              }
            }
          )
        }
      } else {
        isFramed = false
        if head.method == .POST,
          let clStr = head.headers["content-length"].first,
          let cl = Int(clStr.trimmingCharacters(in: .whitespaces)),
          cl > server.maxReceiveMessageBytes
        {
          simpleBodyTooLarge = true
          sendPayloadTooLarge(channel: context.channel, version: head.version)
          return
        }
      }

    case .body(var bb):
      let bytes = bb.readBytes(length: bb.readableBytes) ?? []
      if isFramed {
        framedInboundBuffer?.push(bytes)
      } else {
        if simpleBodyTooLarge {
          return
        }
        if simpleBody.count + bytes.count > server.maxReceiveMessageBytes {
          simpleBodyTooLarge = true
          simpleBody = []
          sendPayloadTooLarge(
            channel: context.channel, version: currentHead?.version ?? .http1_1)
          return
        }
        simpleBody.append(contentsOf: bytes)
      }

    case .end:
      if isFramed {
        framedInboundBuffer?.finish()
      } else if simpleBodyTooLarge {
        simpleBodyTooLarge = false
        simpleBody = []
      } else if let head = currentHead {
        var headers = Headers()
        for (k, v) in head.headers {
          headers.append(k, v)
        }
        let body = simpleBody
        simpleBody = []
        let channel = context.channel
        let serverRef = self.server
        let version = head.version
        let peerAddr = peerAddress
        let peerCert = peerCertificate
        let cancelTok = RpcCancellationToken()

        Task {
          let res = await serverRef.handleSimpleHttpRequest(
            httpMethod: head.method.rawValue,
            uri: head.uri,
            requestHeaders: headers,
            bodyBytes: body,
            peerAddress: peerAddr,
            peerCertificate: peerCert,
            cancellationToken: cancelTok
          )
          channel.eventLoop.execute {
            var nioHeaders = HTTPHeaders()
            nioHeaders.add(name: "content-type", value: res.contentType)
            nioHeaders.add(name: "content-length", value: String(res.body.count))
            for (k, v) in res.headers {
              nioHeaders.add(name: k, value: v)
            }
            let respHead = HTTPResponseHead(
              version: version,
              status: HTTPResponseStatus(statusCode: res.status),
              headers: nioHeaders
            )
            channel.write(HTTPServerResponsePart.head(respHead), promise: nil)
            if !res.body.isEmpty {
              var bb = channel.allocator.buffer(capacity: res.body.count)
              bb.writeBytes(res.body)
              channel.write(HTTPServerResponsePart.body(.byteBuffer(bb)), promise: nil)
            }
            channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
          }
        }
      }
    }
  }

  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if event is IdleStateHandler.IdleStateEvent {
      context.close(promise: nil)
      return
    }
    context.fireUserInboundEventTriggered(event)
  }

  private func sendPayloadTooLarge(channel: Channel, version: HTTPVersion) {
    let body = Array("Payload Too Large".utf8)
    var nioHeaders = HTTPHeaders()
    nioHeaders.add(name: "content-type", value: "text/plain; charset=utf-8")
    nioHeaders.add(name: "content-length", value: String(body.count))
    nioHeaders.add(name: "connection", value: "close")
    let respHead = HTTPResponseHead(
      version: version,
      status: .payloadTooLarge,
      headers: nioHeaders
    )
    channel.write(HTTPServerResponsePart.head(respHead), promise: nil)
    var bb = channel.allocator.buffer(capacity: body.count)
    bb.writeBytes(body)
    channel.write(HTTPServerResponsePart.body(.byteBuffer(bb)), promise: nil)
    channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
      channel.close(promise: nil)
    }
  }

  func channelInactive(context: ChannelHandlerContext) {
    framedCancelToken?.cancel(reason: "channel_inactive")
    framedInboundBuffer?.finish()
  }
}

// =============================================================================
// Path / Query Helpers
// =============================================================================

private func normalizeBasePath(_ raw: String) -> String {
  var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  if p.isEmpty || p == "/" {
    return "/"
  }
  if !p.hasPrefix("/") {
    p = "/" + p
  }
  while p.count > 1 && p.hasSuffix("/") {
    p.removeLast()
  }
  return p
}

private func stripBasePath(_ path: String, basePath: String) -> String {
  let (cleanPath, _) = splitUriPathAndQuery(path)
  if basePath == "/" {
    return cleanPath
  }
  if cleanPath.hasPrefix(basePath) {
    let rest = String(cleanPath.dropFirst(basePath.count))
    return rest.isEmpty ? "/" : rest
  }
  return cleanPath
}

private func splitUriPathAndQuery(_ uri: String) -> (String, String?) {
  if let qIdx = uri.firstIndex(of: "?") {
    return (String(uri[..<qIdx]), String(uri[uri.index(after: qIdx)...]))
  }
  return (uri, nil)
}

private func parseQueryParam(_ query: String?, name: String) -> String? {
  guard let query, !query.isEmpty else { return nil }
  for pair in query.split(separator: "&") {
    let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
    if let k = kv.first, (String(k).removingPercentEncoding ?? String(k)) == name {
      if kv.count == 2 {
        return String(kv[1]).removingPercentEncoding ?? String(kv[1])
      }
      return ""
    }
  }
  return nil
}

private func checkJsonNestingDepth(_ jsonCode: String, maxNestingDepth: Int) -> String? {
  var depth = 0
  var inString = false
  var escaped = false
  for byte in jsonCode.utf8 {
    if inString {
      if escaped {
        escaped = false
      } else if byte == 0x5c {  // '\'
        escaped = true
      } else if byte == 0x22 {  // '"'
        inString = false
      }
    } else {
      switch byte {
      case 0x22:  // '"'
        inString = true
      case 0x5b, 0x7b:  // '[', '{'
        depth += 1
        if depth > maxNestingDepth {
          return "Maximum JSON nesting depth \(maxNestingDepth) exceeded"
        }
      case 0x5d, 0x7d:  // ']', '}'
        depth -= 1
        if depth < 0 {
          return "Unmatched JSON closing delimiter"
        }
      default:
        break
      }
    }
  }
  if inString || depth != 0 {
    return "Unterminated JSON string or container"
  }
  return nil
}
