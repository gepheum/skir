import Foundation
import SkirClient

// =============================================================================
// Cancellation Token (shared between ServerCallContext and CallOptions.parentContext)
// =============================================================================

/// Thread-safe cooperative cancellation token for an in-flight RPC call.
public final class RpcCancellationToken: @unchecked Sendable {
  private let lock = NSLock()
  private var _isCancelled = false
  private var _reason: String?
  private var listeners: [@Sendable () -> Void] = []

  public init() {}

  public var isCancelled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return _isCancelled
  }

  public var reason: String? {
    lock.lock()
    defer { lock.unlock() }
    return _reason
  }

  public func cancel(reason: String? = nil) {
    let callbacks: [@Sendable () -> Void]
    lock.lock()
    if _isCancelled {
      lock.unlock()
      return
    }
    _isCancelled = true
    _reason = reason
    callbacks = listeners
    listeners.removeAll()
    lock.unlock()
    for cb in callbacks {
      cb()
    }
  }

  public func onCancel(_ handler: @escaping @Sendable () -> Void) {
    lock.lock()
    if _isCancelled {
      lock.unlock()
      handler()
      return
    }
    listeners.append(handler)
    lock.unlock()
  }
}

/// Protocol erased representation of a parent server call context for cascading
/// deadlines and cooperative cancellation to downstream `StreamingRpcClient` calls.
public protocol ParentCallContext: Sendable {
  /// Absolute deadline timestamp in milliseconds since Unix epoch, if set.
  var deadlineEpochMs: Int64? { get }
  /// Cooperative cancellation token triggered on client disconnect, `RST_STREAM`, or deadline expiry.
  var cancellationToken: RpcCancellationToken { get }
}

// =============================================================================
// ServerCallContext
// =============================================================================

/// Per-call context passed to every `RpcServer` handler and server interceptor.
///
/// Pass `ctx` as `CallOptions(parentContext: ctx)` when calling downstream services via
/// ``StreamingRpcClient`` to automatically propagate both the remaining deadline budget
/// and cooperative cancellation.
public final class ServerCallContext<AuthMeta: Sendable>: ParentCallContext, @unchecked Sendable {
  private let lock = NSLock()

  /// Authenticated caller metadata returned by `authExtractor` (or `Void` when unconfigured).
  public let auth: AuthMeta
  /// Incoming request headers from the client (immutable value).
  public let requestHeaders: Headers
  /// Absolute deadline timestamp in milliseconds since Unix epoch, if the client sent `skir-timeout`.
  public let deadlineEpochMs: Int64?
  /// Peer IP address / socket address string, if available.
  public let peerAddress: String?
  /// Verified client TLS certificate when mTLS is enabled.
  public let peerCertificate: PeerCertificateInfo?
  /// Cooperative cancellation token triggered when the client cancels, disconnects, or the deadline expires.
  public let cancellationToken: RpcCancellationToken

  private var _responseHeaders = Headers()
  private var _responseTrailers = Headers()
  private let _flushHeaders: @Sendable () -> Void

  public init(
    auth: AuthMeta,
    requestHeaders: Headers,
    deadlineEpochMs: Int64? = nil,
    peerAddress: String? = nil,
    peerCertificate: PeerCertificateInfo? = nil,
    cancellationToken: RpcCancellationToken = RpcCancellationToken(),
    flushHeaders: @escaping @Sendable () -> Void = {}
  ) {
    self.auth = auth
    self.requestHeaders = requestHeaders
    self.deadlineEpochMs = deadlineEpochMs
    self.peerAddress = peerAddress
    self.peerCertificate = peerCertificate
    self.cancellationToken = cancellationToken
    self._flushHeaders = flushHeaders
  }

  /// Whether this call has been cancelled or its deadline has expired.
  public var isCancelled: Bool {
    cancellationToken.isCancelled
  }

  /// Absolute deadline as a `Date`, if set.
  public var deadline: Date? {
    deadlineEpochMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
  }

  /// Mutable initial response headers sent before the first response message.
  public var responseHeaders: Headers {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _responseHeaders
    }
    set {
      lock.lock()
      _responseHeaders = newValue
      lock.unlock()
    }
  }

  /// Mutable trailing response headers sent in the terminal `0x02` End-Of-Stream frame.
  public var responseTrailers: Headers {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _responseTrailers
    }
    set {
      lock.lock()
      _responseTrailers = newValue
      lock.unlock()
    }
  }

  /// Immediately flushes initial HTTP `200` response headers to the client before sending
  /// the first response message (useful for long-lived response streams).
  public func flushResponseHeaders() {
    _flushHeaders()
  }
}

// =============================================================================
// Push-Writer Helper (`usingStreamWriter`)
// =============================================================================

/// Imperative push-based writer for response-streaming and bidi-streaming handlers.
public struct StreamWriter<Response: Sendable>: Sendable {
  private let continuation: AsyncThrowingStream<Response, Error>.Continuation

  init(continuation: AsyncThrowingStream<Response, Error>.Continuation) {
    self.continuation = continuation
  }

  /// Sends a response item to the client.
  public func write(_ value: Response) {
    continuation.yield(value)
  }
}

/// Adapts an imperative push-writer callback `(Request, StreamWriter<Response>, ServerCallContext<AuthMeta>) async throws -> Void`
/// into a response-streaming handler returning `AsyncThrowingStream<Response, Error>`.
///
/// ## Example
/// ```swift
/// server.addMethod(
///   WatchUsers,
///   usingStreamWriter { req, writer, ctx in
///     ctx.flushResponseHeaders()
///     writer.write(event1)
///     writer.write(event2)
///   }
/// )
/// ```
public func usingStreamWriter<Request: Sendable, Response: Sendable, AuthMeta: Sendable>(
  _ body:
    @escaping @Sendable (Request, StreamWriter<Response>, ServerCallContext<AuthMeta>)
    async throws -> Void
) -> @Sendable (Request, ServerCallContext<AuthMeta>) -> AsyncThrowingStream<Response, Error> {
  return { req, ctx in
    AsyncThrowingStream { continuation in
      let task = Task {
        let writer = StreamWriter(continuation: continuation)
        do {
          try await body(req, writer, ctx)
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      ctx.cancellationToken.onCancel {
        task.cancel()
      }
      continuation.onTermination = { _ in
        task.cancel()
      }
    }
  }
}

/// Adapts an imperative push-writer callback for bidirectional-streaming handlers.
public func usingStreamWriter<Request: Sendable, Response: Sendable, AuthMeta: Sendable>(
  _ body:
    @escaping @Sendable (
      AsyncThrowingStream<Request, Error>, StreamWriter<Response>, ServerCallContext<AuthMeta>
    ) async throws -> Void
)
  -> @Sendable (AsyncThrowingStream<Request, Error>, ServerCallContext<AuthMeta>)
  -> AsyncThrowingStream<Response, Error>
{
  return { requests, ctx in
    AsyncThrowingStream { continuation in
      let task = Task {
        let writer = StreamWriter(continuation: continuation)
        do {
          try await body(requests, writer, ctx)
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      ctx.cancellationToken.onCancel {
        task.cancel()
      }
      continuation.onTermination = { _ in
        task.cancel()
      }
    }
  }
}

// =============================================================================
// Server Error Info & Interceptors
// =============================================================================

/// Metadata passed to `RpcServer`'s `errorLogger` and `canSendUnknownErrorMessage` callbacks.
public struct ServerErrorInfo: Sendable {
  public let error: Error
  public let methodName: String
  public let methodNumber: Int64
  public let requestHeaders: Headers

  public init(
    error: Error,
    methodName: String,
    methodNumber: Int64,
    requestHeaders: Headers
  ) {
    self.error = error
    self.methodName = methodName
    self.methodNumber = methodNumber
    self.requestHeaders = requestHeaders
  }
}

/// Call metadata passed to ``ServerInterceptor``.
public struct ServerInterceptCall<AuthMeta: Sendable>: Sendable {
  public let methodName: String
  public let methodNumber: Int64
  public let requestStream: Bool
  public let responseStream: Bool
  public let context: ServerCallContext<AuthMeta>
}

/// Server-side interceptor wrapping every framed and unary RPC invocation on ``RpcServer``.
public typealias ServerInterceptor<AuthMeta: Sendable> =
  @Sendable (ServerInterceptCall<AuthMeta>, @escaping @Sendable () async throws -> Void)
  async throws -> Void

// =============================================================================
// Client Options, Retries, LB & Interceptors
// =============================================================================

/// Client-side load balancing policy for multi-endpoint or `dns:///` targets.
public enum LoadBalancingPolicy: String, Sendable {
  /// Round-robin across all healthy resolved endpoints (default).
  case roundRobin = "round_robin"
  /// Stick to the first healthy endpoint until it fails.
  case pickFirst = "pick_first"
}

/// Opt-in automatic retry policy for unary RPCs on ``StreamingRpcClient``.
public struct RetryPolicy: Sendable {
  /// Maximum number of total attempts including the initial attempt. Defaults to `3`.
  public var maxAttempts: Int
  /// Initial backoff delay in seconds before the first retry. Defaults to `0.1` (100 ms).
  public var initialBackoff: TimeInterval
  /// Maximum backoff delay in seconds. Defaults to `5.0` (5 s).
  public var maxBackoff: TimeInterval
  /// Exponential backoff multiplier. Defaults to `2.0`.
  public var backoffMultiplier: Double
  /// Random jitter factor (`0.2` = +/-20%). Defaults to `0.2`.
  public var jitter: Double
  /// Canonical error codes eligible for retry. Defaults to `[.unavailable]`.
  public var retryableCodes: Set<RpcErrorCode>

  public init(
    maxAttempts: Int = 3,
    initialBackoff: TimeInterval = 0.1,
    maxBackoff: TimeInterval = 5.0,
    backoffMultiplier: Double = 2.0,
    jitter: Double = 0.2,
    retryableCodes: Set<RpcErrorCode> = [.unavailable]
  ) {
    self.maxAttempts = max(1, maxAttempts)
    self.initialBackoff = max(0, initialBackoff)
    self.maxBackoff = max(initialBackoff, maxBackoff)
    self.backoffMultiplier = max(1.0, backoffMultiplier)
    self.jitter = max(0.0, min(1.0, jitter))
    self.retryableCodes = retryableCodes
  }
}

/// Per-call options for ``StreamingRpcClient/invokeRemote`` and ``StreamingRpcClient/openStream``.
public struct CallOptions: Sendable {
  /// Extra request headers overriding the client's `defaultHeaders` for this call.
  public var headers: Headers
  /// Per-call timeout duration in seconds.
  public var timeout: TimeInterval?
  /// Absolute deadline for this call.
  public var deadline: Date?
  /// Parent server call context for cascading deadlines and cooperative cancellation.
  public var parentContext: (any ParentCallContext)?
  /// Outbound request compression encoding override (e.g. `"gzip"`, `"deflate"`, `"identity"`).
  public var requestCompression: String?
  /// Per-call override for `waitForReady`.
  public var waitForReady: Bool?
  /// Per-call unary retry policy override.
  public var retryPolicy: RetryPolicy?
  /// Callback invoked with the server's initial response headers.
  public var onHeaders: (@Sendable (Headers) -> Void)?
  /// Callback invoked with the server's trailing response headers.
  public var onTrailers: (@Sendable (Headers) -> Void)?

  public init(
    headers: Headers = .empty,
    timeout: TimeInterval? = nil,
    deadline: Date? = nil,
    parentContext: (any ParentCallContext)? = nil,
    requestCompression: String? = nil,
    waitForReady: Bool? = nil,
    retryPolicy: RetryPolicy? = nil,
    onHeaders: (@Sendable (Headers) -> Void)? = nil,
    onTrailers: (@Sendable (Headers) -> Void)? = nil
  ) {
    self.headers = headers
    self.timeout = timeout
    self.deadline = deadline
    self.parentContext = parentContext
    self.requestCompression = requestCompression
    self.waitForReady = waitForReady
    self.retryPolicy = retryPolicy
    self.onHeaders = onHeaders
    self.onTrailers = onTrailers
  }
}

/// Call metadata passed to ``ClientInterceptor``.
public struct ClientInterceptCall: Sendable {
  public let methodName: String
  public let methodNumber: Int64
  public let requestStream: Bool
  public let responseStream: Bool
  public var headers: Headers
  public var timeout: TimeInterval?
  public var deadline: Date?

  public init(
    methodName: String,
    methodNumber: Int64,
    requestStream: Bool,
    responseStream: Bool,
    headers: Headers,
    timeout: TimeInterval? = nil,
    deadline: Date? = nil
  ) {
    self.methodName = methodName
    self.methodNumber = methodNumber
    self.requestStream = requestStream
    self.responseStream = responseStream
    self.headers = headers
    self.timeout = timeout
    self.deadline = deadline
  }

  /// Returns a copy with header `name` set to `value`.
  public func withHeader(_ name: String, _ value: String) -> ClientInterceptCall {
    var copy = self
    copy.headers.set(name, value)
    return copy
  }

  /// Returns a copy with headers overridden by `extra`.
  public func withHeaders(_ extra: Headers) -> ClientInterceptCall {
    var copy = self
    copy.headers = copy.headers.overridden(with: extra)
    return copy
  }
}

/// Client-side interceptor wrapping outgoing RPCs on ``StreamingRpcClient``.
///
/// The interceptor receives a mutable/copyable ``ClientInterceptCall`` and a `next` closure
/// that invokes the remaining chain (returning any response headers/trailers via `CallOptions`).
public typealias ClientInterceptor =
  @Sendable (
    ClientInterceptCall,
    @escaping @Sendable (ClientInterceptCall) async throws -> Void
  ) async throws -> Void

// =============================================================================
// Streaming Call Handles
// =============================================================================

/// Async iterator that triggers stream cancellation when released before reaching EOF.
public struct CancellingAsyncIterator<Element: Sendable>: AsyncIteratorProtocol {
  private final class CancelGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private let onCancel: @Sendable () -> Void

    init(onCancel: @escaping @Sendable () -> Void) {
      self.onCancel = onCancel
    }

    func markFinished() {
      lock.lock()
      finished = true
      lock.unlock()
    }

    deinit {
      lock.lock()
      let shouldCancel = !finished
      lock.unlock()
      if shouldCancel {
        onCancel()
      }
    }
  }

  private var base: AsyncThrowingStream<Element, Error>.Iterator
  private let cancelGuard: CancelGuard

  init(
    base: AsyncThrowingStream<Element, Error>.Iterator,
    onCancel: @escaping @Sendable () -> Void
  ) {
    self.base = base
    self.cancelGuard = CancelGuard(onCancel: onCancel)
  }

  public mutating func next() async throws -> Element? {
    do {
      let value = try await base.next()
      if value == nil {
        cancelGuard.markFinished()
      }
      return value
    } catch {
      cancelGuard.markFinished()
      throw error
    }
  }
}

/// Handle for a response-streaming RPC returned by ``StreamingRpcClient/invokeRemote(_:request:options:)``.
///
/// Conforms to `AsyncSequence`. Exiting a `for try await` loop early automatically sends
/// HTTP/2 `RST_STREAM(CANCEL)` to the server.
public final class ServerStreamingCall<Response: Sendable>: AsyncSequence, @unchecked Sendable {
  public typealias Element = Response

  private let stream: AsyncThrowingStream<Response, Error>
  private let cancelHandler: @Sendable (String?) -> Void
  private let headersFuture: @Sendable () async -> Headers
  private let trailersFuture: @Sendable () async -> Headers

  init(
    stream: AsyncThrowingStream<Response, Error>,
    cancelHandler: @escaping @Sendable (String?) -> Void,
    headersFuture: @escaping @Sendable () async -> Headers,
    trailersFuture: @escaping @Sendable () async -> Headers
  ) {
    self.stream = stream
    self.cancelHandler = cancelHandler
    self.headersFuture = headersFuture
    self.trailersFuture = trailersFuture
  }

  /// Cancels the stream and sends HTTP/2 `RST_STREAM(CANCEL)` to the server.
  public func cancel(reason: String? = nil) {
    cancelHandler(reason)
  }

  /// Awaits the server's initial response headers.
  public var headers: Headers {
    get async { await headersFuture() }
  }

  /// Awaits the server's trailing response headers.
  public var trailers: Headers {
    get async { await trailersFuture() }
  }

  public func makeAsyncIterator() -> CancellingAsyncIterator<Response> {
    CancellingAsyncIterator(
      base: stream.makeAsyncIterator(),
      onCancel: { [cancelHandler] in cancelHandler("consumer_terminated") }
    )
  }
}

/// Handle for an imperative push-based request-streaming RPC returned by
/// ``StreamingRpcClient/openStream(_:options:)``.
public final class ClientWritableCall<Request: Sendable, Response: Sendable>: @unchecked Sendable {
  private let writeHandler: @Sendable (Request) async throws -> Void
  private let endHandler: @Sendable () async -> Void
  private let cancelHandler: @Sendable (String?) -> Void
  private let responseFuture: @Sendable () async throws -> Response
  private let headersFuture: @Sendable () async -> Headers
  private let trailersFuture: @Sendable () async -> Headers

  init(
    writeHandler: @escaping @Sendable (Request) async throws -> Void,
    endHandler: @escaping @Sendable () async -> Void,
    cancelHandler: @escaping @Sendable (String?) -> Void,
    responseFuture: @escaping @Sendable () async throws -> Response,
    headersFuture: @escaping @Sendable () async -> Headers,
    trailersFuture: @escaping @Sendable () async -> Headers
  ) {
    self.writeHandler = writeHandler
    self.endHandler = endHandler
    self.cancelHandler = cancelHandler
    self.responseFuture = responseFuture
    self.headersFuture = headersFuture
    self.trailersFuture = trailersFuture
  }

  /// Sends a single request message to the server.
  public func write(_ request: Request) async throws {
    try await writeHandler(request)
  }

  /// Half-closes the client request stream (`END_STREAM`), signalling no more requests will be sent.
  public func end() async {
    await endHandler()
  }

  /// Cancels the call and sends `RST_STREAM(CANCEL)` to the server.
  public func cancel(reason: String? = nil) {
    cancelHandler(reason)
  }

  /// Awaits the server's single response.
  public var response: Response {
    get async throws { try await responseFuture() }
  }

  /// Awaits the server's initial response headers.
  public var headers: Headers {
    get async { await headersFuture() }
  }

  /// Awaits the server's trailing response headers.
  public var trailers: Headers {
    get async { await trailersFuture() }
  }
}

/// Handle for a full-duplex bidirectional-streaming RPC returned by
/// ``StreamingRpcClient/openStream(_:options:)``.
public final class BidiDuplexCall<Request: Sendable, Response: Sendable>: AsyncSequence,
  @unchecked Sendable
{
  public typealias Element = Response

  private let stream: AsyncThrowingStream<Response, Error>
  private let writeHandler: @Sendable (Request) async throws -> Void
  private let endHandler: @Sendable () async -> Void
  private let cancelHandler: @Sendable (String?) -> Void
  private let headersFuture: @Sendable () async -> Headers
  private let trailersFuture: @Sendable () async -> Headers

  init(
    stream: AsyncThrowingStream<Response, Error>,
    writeHandler: @escaping @Sendable (Request) async throws -> Void,
    endHandler: @escaping @Sendable () async -> Void,
    cancelHandler: @escaping @Sendable (String?) -> Void,
    headersFuture: @escaping @Sendable () async -> Headers,
    trailersFuture: @escaping @Sendable () async -> Headers
  ) {
    self.stream = stream
    self.writeHandler = writeHandler
    self.endHandler = endHandler
    self.cancelHandler = cancelHandler
    self.headersFuture = headersFuture
    self.trailersFuture = trailersFuture
  }

  /// Sends a single request message to the server.
  public func write(_ request: Request) async throws {
    try await writeHandler(request)
  }

  /// Half-closes the client request stream (`END_STREAM`).
  public func end() async {
    await endHandler()
  }

  /// Cancels the call and sends `RST_STREAM(CANCEL)` to the server.
  public func cancel(reason: String? = nil) {
    cancelHandler(reason)
  }

  /// Awaits the server's initial response headers.
  public var headers: Headers {
    get async { await headersFuture() }
  }

  /// Awaits the server's trailing response headers.
  public var trailers: Headers {
    get async { await trailersFuture() }
  }

  public func makeAsyncIterator() -> CancellingAsyncIterator<Response> {
    CancellingAsyncIterator(
      base: stream.makeAsyncIterator(),
      onCancel: { [cancelHandler] in cancelHandler("consumer_terminated") }
    )
  }
}
