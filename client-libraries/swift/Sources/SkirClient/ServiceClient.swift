import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// Sends unary RPCs to a SkirRPC service.
///
/// - Note: Deprecated in favor of ``SimpleRpcClient`` (or `StreamingRpcClient` in `SkirRpc`).
@available(*, deprecated, renamed: "SimpleRpcClient", message: "Use SimpleRpcClient instead.")
public final class ServiceClient {
  private let serviceUrl: String
  private var defaultHeaders: [(String, String)]
  private let urlSession: URLSession

  /// Creates a `ServiceClient` pointing at `serviceUrl`.
  ///
  /// Throws if `serviceUrl` contains a query string.
  public init(serviceUrl: String, urlSession: URLSession = .shared) throws {
    if serviceUrl.contains("?") {
      throw RpcError(
        .invalidArgument,
        "service URL must not contain a query string"
      )
    }
    self.serviceUrl = serviceUrl
    self.defaultHeaders = []
    self.urlSession = urlSession
  }

  /// Adds a default HTTP header sent with every invocation.
  ///
  /// Can be chained: `client.withDefaultHeader("Authorization", "Bearer …")`.
  @discardableResult
  public func withDefaultHeader(_ key: String, _ value: String) -> Self {
    defaultHeaders.append((key, value))
    return self
  }

  /// Invokes `method` on the remote service with the given `request`.
  public func invokeRemote<Req, Resp>(
    _ method: Method<Req, Resp>,
    request: Req,
    extraHeaders: [(String, String)] = []
  ) async throws -> Resp {
    var hdrs = Headers()
    for (k, v) in defaultHeaders {
      hdrs.set(k, v)
    }
    let simple = try SimpleRpcClient(
      serviceUrl: serviceUrl,
      defaultHeaders: hdrs,
      keepUnrecognizedValues: true,
      urlSession: urlSession
    )
    var callHdrs = Headers()
    for (k, v) in extraHeaders {
      callHdrs.set(k, v)
    }
    return try await simple.invokeRemote(
      method,
      request: request,
      options: SimpleCallOptions(headers: callHdrs)
    )
  }
}
