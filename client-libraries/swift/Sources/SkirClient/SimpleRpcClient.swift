import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Per-call options for ``SimpleRpcClient/invokeRemote(_:request:options:)``.
public struct SimpleCallOptions: Sendable {
  /// Extra headers merged on top of the client's `defaultHeaders` for this call.
  public var headers: Headers
  /// Per-call timeout duration in seconds. Takes the minimum with `deadline` if both are set.
  public var timeout: TimeInterval?
  /// Absolute deadline for this call.
  public var deadline: Date?
  /// Callback invoked with the server's HTTP response headers when received.
  public var onHeaders: (@Sendable (Headers) -> Void)?

  public init(
    headers: Headers = .empty,
    timeout: TimeInterval? = nil,
    deadline: Date? = nil,
    onHeaders: (@Sendable (Headers) -> Void)? = nil
  ) {
    self.headers = headers
    self.timeout = timeout
    self.deadline = deadline
    self.onHeaders = onHeaders
  }
}

/// Simple HTTP/1.1 SkirRPC unary client built on `Foundation.URLSession` with zero
/// third-party dependencies.
///
/// Compatible with **both** HTTP/1.1 (`Service`) and HTTP/2 (`RpcServer`) SkirRPC services.
/// Always sends HTTP/1.1 `POST` requests with dense JSON payloads.
///
/// For streaming RPCs (response-streaming, request-streaming, bidirectional streaming),
/// HTTP/2 multiplexing, per-message compression, interceptors, trailing headers, and
/// load balancing, use `StreamingRpcClient` in the `SkirRpc` package.
public final class SimpleRpcClient: @unchecked Sendable {
  private let url: URL
  private let defaultHeaders: Headers
  private let keepUnrecognizedValues: Bool
  private let defaultTimeout: TimeInterval?
  private let urlSession: URLSession
  private let ownsSession: Bool

  /// Creates a `SimpleRpcClient` pointing at `serviceUrl`.
  ///
  /// - Parameters:
  ///   - serviceUrl: Must be a valid `http://` or `https://` URL with no query string
  ///     or fragment.
  ///   - defaultHeaders: Static headers sent with every invocation. Per-call `options.headers`
  ///     override matching keys.
  ///   - keepUnrecognizedValues: Whether to keep unrecognized values when deserializing
  ///     responses. Defaults to `true`.
  ///   - defaultTimeout: Optional default timeout in seconds applied when a call does not
  ///     specify its own `timeout` or `deadline`.
  ///   - urlSession: Optional `URLSession` to use. Defaults to `URLSession.shared`.
  public init(
    serviceUrl: String,
    defaultHeaders: Headers = .empty,
    keepUnrecognizedValues: Bool = true,
    defaultTimeout: TimeInterval? = nil,
    urlSession: URLSession? = nil
  ) throws {
    guard let parsed = URL(string: serviceUrl),
      let scheme = parsed.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      parsed.host != nil
    else {
      throw RpcError(.invalidArgument, "Invalid service URL: \(serviceUrl)")
    }
    if parsed.query != nil || serviceUrl.contains("?") {
      throw RpcError(.invalidArgument, "Service URL must not contain a query string")
    }
    if parsed.fragment != nil || serviceUrl.contains("#") {
      throw RpcError(.invalidArgument, "Service URL must not contain a fragment")
    }
    self.url = parsed
    self.defaultHeaders = defaultHeaders
    self.keepUnrecognizedValues = keepUnrecognizedValues
    self.defaultTimeout = defaultTimeout
    if let urlSession {
      self.urlSession = urlSession
      self.ownsSession = false
    } else {
      self.urlSession = .shared
      self.ownsSession = false
    }
  }

  /// Invokes a unary `method` on the remote SkirRPC service over HTTP/1.1 `POST`.
  public func invokeRemote<Req, Res>(
    _ method: Method<Req, Res>,
    request: Req,
    options: SimpleCallOptions = SimpleCallOptions()
  ) async throws -> Res {
    if Task.isCancelled {
      throw RpcError(.cancelled, "Call cancelled before start")
    }

    let remainingSeconds = resolveRemainingTimeout(
      callTimeout: options.timeout,
      callDeadline: options.deadline,
      defaultTimeout: defaultTimeout
    )
    if let remainingSeconds, remainingSeconds <= 0 {
      throw RpcError(.deadlineExceeded, "Deadline exceeded before calling \(method.name)")
    }

    let requestJson = method.requestSerializer.toJson(request, readable: false)
    let wireBody = "\(method.name):\(method.number)::\(requestJson)"

    var urlRequest = URLRequest(url: url)
    urlRequest.httpMethod = "POST"
    urlRequest.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
    if let remainingSeconds {
      urlRequest.timeoutInterval = max(0.001, remainingSeconds)
      let ms = max(1, Int64((remainingSeconds * 1000.0).rounded()))
      urlRequest.setValue("\(ms)m", forHTTPHeaderField: "skir-timeout")
    }

    let mergedHeaders = defaultHeaders.overridden(with: options.headers)
    for (name, value) in mergedHeaders {
      urlRequest.addValue(value, forHTTPHeaderField: name)
    }
    urlRequest.httpBody = Data(wireBody.utf8)

    let (data, response): (Data, URLResponse)
    do {
      (data, response) = try await performRequest(urlRequest)
    } catch let err as RpcError {
      throw err
    } catch let urlErr as URLError {
      switch urlErr.code {
      case .timedOut:
        throw RpcError(.deadlineExceeded, "Deadline exceeded calling \(method.name)")
      case .cancelled:
        throw RpcError(.cancelled, "Call cancelled")
      default:
        throw RpcError(.unavailable, urlErr.localizedDescription)
      }
    } catch is CancellationError {
      throw RpcError(.cancelled, "Call cancelled")
    } catch {
      throw RpcError(.unavailable, error.localizedDescription)
    }

    guard let httpResponse = response as? HTTPURLResponse else {
      throw RpcError(.internal, "Unexpected non-HTTP response")
    }

    var responseHeaders = Headers()
    for (rawKey, rawVal) in httpResponse.allHeaderFields {
      if let key = rawKey as? String {
        responseHeaders.append(key, String(describing: rawVal))
      }
    }
    options.onHeaders?(responseHeaders)

    let statusCode = httpResponse.statusCode
    if !(200..<300).contains(statusCode) {
      throw decodeHttpError(
        statusCode: statusCode,
        responseHeaders: responseHeaders,
        body: data
      )
    }

    guard let respBody = String(data: data, encoding: .utf8) else {
      throw RpcError(.dataLoss, "Failed to read response body: invalid UTF-8")
    }

    do {
      return try method.responseSerializer.fromJson(
        respBody, keepUnrecognized: keepUnrecognizedValues)
    } catch {
      throw RpcError(.dataLoss, "Failed to decode response: \(error)")
    }
  }

  /// Closes the client, releasing any owned `URLSession` resources.
  public func close() {
    if ownsSession {
      urlSession.finishTasksAndInvalidate()
    }
  }

  private func performRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
    #if canImport(FoundationNetworking)
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          let task = urlSession.dataTask(with: request) { data, response, error in
            if let error {
              continuation.resume(throwing: error)
            } else if let data, let response {
              continuation.resume(returning: (data, response))
            } else {
              continuation.resume(
                throwing: RpcError(.internal, "URLSession returned neither data nor error"))
            }
          }
          task.resume()
        }
      } onCancel: {
        // Cancellation is checked after continuation / by URLSession timeout.
      }
    #else
      return try await urlSession.data(for: request)
    #endif
  }

  private func resolveRemainingTimeout(
    callTimeout: TimeInterval?,
    callDeadline: Date?,
    defaultTimeout: TimeInterval?
  ) -> TimeInterval? {
    var result: TimeInterval? = nil
    if let t = callTimeout ?? defaultTimeout {
      result = t
    }
    if let d = callDeadline {
      let rem = d.timeIntervalSinceNow
      if let current = result {
        result = min(current, rem)
      } else {
        result = rem
      }
    }
    return result
  }

  private func decodeHttpError(
    statusCode: Int,
    responseHeaders: Headers,
    body: Data
  ) -> RpcError {
    let code: RpcErrorCode
    if let rawStatus = responseHeaders.getFirst("skir-status"),
      let parsed = RpcErrorCode.fromCode(rawStatus)
    {
      code = parsed
    } else {
      code = RpcErrorCode.fromHttpStatus(statusCode)
    }

    let message: String
    if let rawMsg = responseHeaders.getFirst("skir-message"), !rawMsg.isEmpty {
      message = decodeSkirStatusMessage(rawMsg)
    } else {
      let isTextPlain = (responseHeaders.getFirst("content-type") ?? "").lowercased()
        .contains("text/plain")
      if isTextPlain, let bodyStr = String(data: body, encoding: .utf8), !bodyStr.isEmpty {
        message = bodyStr
      } else {
        message = "HTTP \(statusCode)"
      }
    }

    var details: [RpcErrorDetail] = []
    if let detailsB64 = responseHeaders.getFirst("skir-status-details-bin")
      ?? responseHeaders.getFirst("skir-error-details-bin"),
      !detailsB64.isEmpty
    {
      details = decodeRpcErrorDetailsBase64(detailsB64)
    }

    return RpcError(code, message, headers: responseHeaders, details: details)
  }
}
