import Foundation

/// Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an existing
/// HTTP/1.1 server, router, or serverless handler (such as Vapor, Hummingbird, or AWS Lambda).
///
/// For a standalone HTTP/2 + HTTP/1.1 server with streaming RPCs, compression, interceptors,
/// health checking, and graceful `GOAWAY` draining, see `RpcServer` in the `SkirRpc` package.
///
/// ## Handling Request Metadata
///
/// `Meta` carries per-request context (such as HTTP headers or an authenticated user identity)
/// from your HTTP handler into each method implementation. Use `Void` if you do not need
/// per-request metadata.
///
/// **Approach 1 — Pass your framework's request or headers directly:**
/// ```swift
/// let service = try Service<Headers>(methods: [
///   .init(MySvc_skir.getUser) { req, headers in
///     guard let token = headers.get("authorization") else {
///       throw RpcError(.unauthenticated, "Missing authorization header")
///     }
///     return try await fetchUser(req.userId, token: token)
///   },
/// ])
/// ```
///
/// **Approach 2 — Use a simplified custom metadata type decoupled from the HTTP framework
/// (recommended for easy unit testing):**
/// ```swift
/// struct RequestMeta: Sendable { let userId: String }
///
/// let service = try Service<RequestMeta>(methods: [
///   .init(MySvc_skir.getUser) { req, meta in
///     guard !meta.userId.isEmpty else {
///       throw RpcError(.unauthenticated, "Unauthenticated")
///     }
///     return try await fetchUser(req.userId, caller: meta.userId)
///   },
/// ])
/// ```
///
/// ## Embedded `Service` (`SkirClient`) vs Standalone `RpcServer` (`SkirRpc`)
///
/// - **Use `Service` (`SkirClient`)** when you already have an HTTP/1.1 web server or serverless
///   runtime, only need unary RPCs, and want zero third-party networking dependencies.
/// - **Use `RpcServer` (`SkirRpc`)** when you want a standalone HTTP/2 + HTTP/1.1 server
///   supporting all four RPC modes (unary, response-streaming, request-streaming, bidirectional
///   streaming), per-message compression, trailing headers, typed `RpcError` details,
///   interceptors, health checking, and graceful shutdown. `RpcServer` is an unconditional wire
///   superset of `Service` and automatically serves HTTP/1.1 `SimpleRpcClient`, `?list`, and
///   `?studio` requests on the same port.
public final class Service<Meta>: @unchecked Sendable {
  /// Creates a `Service` ready to handle HTTP/1.1 unary requests.
  ///
  /// - Parameters:
  ///   - methods: The unary method implementations to register. Throws if two
  ///     methods share the same number.
  ///   - keepUnrecognizedValues: Whether to keep unrecognized fields when
  ///     deserializing requests. Defaults to `false`.
  ///
  ///     **WARNING:** Only enable this for data from trusted sources. Malicious actors
  ///     could inject fields with IDs not yet defined in your schema. If you preserve
  ///     this data and later define those IDs in a future schema version, the injected
  ///     data could be deserialized as valid fields, leading to security vulnerabilities
  ///     or data corruption.
  ///   - maxNestingDepth: Maximum allowed container nesting depth when deserializing
  ///     incoming request payloads. Setting a non-negative limit protects the server from
  ///     denial-of-service attacks (such as stack overflow) caused by maliciously crafted,
  ///     deeply nested JSON payloads. Requests exceeding this limit are rejected with HTTP
  ///     400 before recursive parsing occurs. Negative values disable the check.
  ///     Defaults to `128`.
  ///   - canSendUnknownErrorMessage: Predicate for whether the message of an unknown
  ///     (non-``RpcError`` / non-``ServiceError``) error may be sent to the client.
  ///     Defaults to always returning `false` to avoid leaking internals.
  ///   - errorLogger: Callback invoked on every method error. Defaults to
  ///     printing the method name and error to stderr.
  ///   - studioAppJsUrl: URL to the Skir Studio JavaScript bundle served
  ///     when the request body is `""` or `"studio"`. Only used when
  ///     `exposeSchema` is `true` (the default). Defaults to the CDN-hosted version.
  ///   - exposeSchema: Whether to expose the service's method signatures and schema
  ///     via the `?list` endpoint and the `?studio` (or empty query) Skir Studio web UI.
  ///     Set to `false` in production if you do not want clients to inspect your
  ///     service's schema or access Skir Studio. When `false`, requests to `?list`,
  ///     `?studio`, or an empty query return HTTP 404. Defaults to `true`.
  public init(
    methods: [MethodImpl],
    keepUnrecognizedValues: Bool = false,
    maxNestingDepth: Int = 128,
    canSendUnknownErrorMessage: @escaping (MethodErrorInfo) -> Bool = { _ in false },
    errorLogger: @escaping (MethodErrorInfo) -> Void = { info in
      fputs("skir: error in method \(String(reflecting: info.methodName)): \(info.error)\n", stderr)
    },
    studioAppJsUrl: String =
      "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
    exposeSchema: Bool = true
  ) throws {
    self.keepUnrecognizedValues = keepUnrecognizedValues
    self.maxNestingDepth = maxNestingDepth
    self.canSendUnknownErrorMessage = canSendUnknownErrorMessage
    self.errorLogger = errorLogger
    self.studioAppJsUrl = studioAppJsUrl
    self.exposeSchema = exposeSchema

    var byNum: [Int64: MethodEntry] = [:]
    var byName: [String: [Int64]] = [:]
    for m in methods {
      let entry = m.entry
      guard byNum[entry.number] == nil else {
        throw RpcError(
          .alreadyExists,
          "skir: method number \(entry.number) already registered"
        )
      }
      byNum[entry.number] = entry
      byName[entry.name, default: []].append(entry.number)
    }
    self.byNum = byNum
    self.byName = byName
  }

  // =========================================================================
  // Request handling
  // =========================================================================

  /// Parses `body` and dispatches to the appropriate registered method.
  ///
  /// For GET requests in a standard HTTP stack, pass the decoded query
  /// string as `body`. For POST requests, pass the raw request body.
  public func handleRequest(_ body: String, meta: Meta) async -> ServiceRawResponse {
    switch body {
    case "", "studio":
      if !exposeSchema {
        return ServiceRawResponse.notFound("not found")
      }
      return serveStudio(studioAppJsUrl)
    case "list":
      if !exposeSchema {
        return ServiceRawResponse.notFound("not found")
      }
      return serveList()
    default:
      break
    }
    let first = body.unicodeScalars.first.map { Character($0) } ?? " "
    if first == "{" || first.isWhitespace {
      return await handleJsonRequest(body, meta: meta)
    } else {
      return await handleColonRequest(body, meta: meta)
    }
  }

  // =========================================================================
  // MethodErrorInfo
  // =========================================================================

  /// Context passed to the error logger when a method returns an error.
  public struct MethodErrorInfo {
    /// The error returned by the method. Cast to ``RpcError`` (or deprecated ``ServiceError``)
    /// to distinguish explicit RPC errors from unexpected internal errors.
    public let error: Error
    /// The name of the method that failed.
    public let methodName: String
    /// The raw JSON of the request that caused the error.
    public let rawRequest: String
    /// The per-request metadata supplied by the HTTP handler.
    public let requestMeta: Meta
  }

  // =========================================================================
  // MethodImpl
  // =========================================================================

  /// Pairs a unary method descriptor with its server-side implementation.
  ///
  /// Pass an array of these to `Service.init(methods:)`.
  public struct MethodImpl {
    let entry: MethodEntry

    /// Creates a unary method implementation.
    ///
    /// - Parameters:
    ///   - method: The unary method descriptor (name, number, serializers).
    ///   - impl: The handler closure. It receives the deserialized request
    ///     and the per-request metadata. Throw ``RpcError`` to send a
    ///     specific canonical error code and HTTP status; any other error produces a 500.
    public init<Request, Response>(
      _ method: SkirClient.Method<Request, Response>,
      impl: @escaping (Request, Meta) async throws -> Response
    ) {
      let reqSerializer = method.requestSerializer
      let respSerializer = method.responseSerializer
      entry = MethodEntry(
        name: method.name,
        number: method.number,
        doc: method.doc,
        requestTypeDescriptorJson: reqSerializer.typeDescriptor.asJson(),
        responseTypeDescriptorJson: respSerializer.typeDescriptor.asJson(),
        invoke: { requestJson, keepUnrecognized, maxNestingDepth, readable, meta in
          let req: Request
          do {
            req = try reqSerializer.fromJson(
              requestJson, keepUnrecognized: keepUnrecognized, maxNestingDepth: maxNestingDepth)
          } catch {
            throw RpcError(
              .invalidArgument,
              "bad request: can't parse JSON: \(error)"
            )
          }
          let resp = try await impl(req, meta)
          return respSerializer.toJson(resp, readable: readable)
        }
      )
    }
  }

  // =========================================================================
  // MethodEntry (internal implementation detail)
  // =========================================================================

  struct MethodEntry {
    let name: String
    let number: Int64
    let doc: String
    let requestTypeDescriptorJson: String
    let responseTypeDescriptorJson: String
    /// (requestJson, keepUnrecognized, maxNestingDepth, readable, meta) -> responseJson
    let invoke: (String, Bool, Int, Bool, Meta) async throws -> String
  }

  // =========================================================================
  // Service state
  // =========================================================================

  private let keepUnrecognizedValues: Bool
  private let maxNestingDepth: Int
  private let canSendUnknownErrorMessage: (MethodErrorInfo) -> Bool
  private let errorLogger: (MethodErrorInfo) -> Void
  private let studioAppJsUrl: String
  private let exposeSchema: Bool
  private let byNum: [Int64: MethodEntry]
  private let byName: [String: [Int64]]

  // =========================================================================
  // Request handling implementation
  // =========================================================================

  private enum MethodLookupResult {
    case found(MethodEntry)
    case error(ServiceRawResponse)
  }

  private func resolveByName(_ name: String) -> MethodLookupResult {
    guard let numbers = byName[name], !numbers.isEmpty else {
      return .error(ServiceRawResponse.badRequest("bad request: method not found: \(name)"))
    }
    if numbers.count > 1 {
      return .error(
        ServiceRawResponse.badRequest(
          "bad request: method name '\(name)' is ambiguous; specify method number"))
    }
    guard let entry = byNum[numbers[0]] else {
      return .error(ServiceRawResponse.badRequest("bad request: method not found: \(name)"))
    }
    return .found(entry)
  }

  private func serveList() -> ServiceRawResponse {
    let entries = byNum.values.sorted { $0.number < $1.number }
    var methods: [[String: Any]] = []
    for e in entries {
      var obj: [String: Any] = [
        "method": e.name,
        "number": e.number,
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
      return ServiceRawResponse.okJson("{}")
    }
    return ServiceRawResponse.okJson(json)
  }

  private func handleJsonRequest(_ body: String, meta: Meta) async -> ServiceRawResponse {
    if maxNestingDepth >= 0 {
      do {
        try expectDepthWithinLimit(body, maxNestingDepth: maxNestingDepth + 1)
      } catch {
        return ServiceRawResponse.badRequest("bad request: \(error)")
      }
    }
    guard let data = body.data(using: .utf8),
      let jsonValue = try? JSONSerialization.jsonObject(with: data)
    else {
      return ServiceRawResponse.badRequest("bad request: invalid JSON")
    }
    guard let obj = jsonValue as? [String: Any] else {
      return ServiceRawResponse.badRequest("bad request: expected JSON object")
    }
    guard let methodVal = obj["method"] else {
      return ServiceRawResponse.badRequest("bad request: missing 'method' field in JSON")
    }
    let entry: MethodEntry
    if let number = methodVal as? Int {
      guard let e = byNum[Int64(number)] else {
        return ServiceRawResponse.badRequest("bad request: method not found: \(number)")
      }
      entry = e
    } else if let number = methodVal as? Double, number == number.rounded() {
      guard let e = byNum[Int64(number)] else {
        return ServiceRawResponse.badRequest("bad request: method not found: \(Int64(number))")
      }
      entry = e
    } else if let name = methodVal as? String {
      switch resolveByName(name) {
      case .found(let e): entry = e
      case .error(let resp): return resp
      }
    } else {
      return ServiceRawResponse.badRequest(
        "bad request: 'method' field must be a string or integer")
    }
    guard obj.keys.contains("request"), let requestVal = obj["request"] else {
      return ServiceRawResponse.badRequest("bad request: missing 'request' field in JSON")
    }
    let requestJson: String
    if requestVal is NSNull {
      requestJson = "null"
    } else if let requestData = try? JSONSerialization.data(
      withJSONObject: requestVal, options: .fragmentsAllowed),
      let serialized = String(data: requestData, encoding: .utf8)
    {
      requestJson = serialized
    } else {
      return ServiceRawResponse.badRequest("bad request: cannot re-serialize 'request' field")
    }
    return await invokeEntry(
      entry,
      requestJson: requestJson,
      keepUnrecognized: keepUnrecognizedValues,
      readable: true,
      meta: meta
    )
  }

  private func handleColonRequest(_ body: String, meta: Meta) async -> ServiceRawResponse {
    // Format: "name:number:format:requestJson"
    // number may be empty (lookup by name); format may be empty (dense).
    let parts = body.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count == 4 else {
      return ServiceRawResponse.badRequest("bad request: invalid request format")
    }
    let nameStr = String(parts[0])
    let numberStr = String(parts[1])
    let format = String(parts[2])
    let requestJson = parts[3].isEmpty ? "{}" : String(parts[3])

    let entry: MethodEntry
    if numberStr.isEmpty {
      switch resolveByName(nameStr) {
      case .found(let e): entry = e
      case .error(let resp): return resp
      }
    } else {
      guard let number = Int64(numberStr) else {
        return ServiceRawResponse.badRequest("bad request: can't parse method number")
      }
      guard let e = byNum[number] else {
        return ServiceRawResponse.badRequest(
          "bad request: method not found: \(nameStr); number: \(number)")
      }
      entry = e
    }
    let readable = format == "readable"
    return await invokeEntry(
      entry,
      requestJson: requestJson,
      keepUnrecognized: keepUnrecognizedValues,
      readable: readable,
      meta: meta
    )
  }

  private func invokeEntry(
    _ entry: MethodEntry,
    requestJson: String,
    keepUnrecognized: Bool,
    readable: Bool,
    meta: Meta
  ) async -> ServiceRawResponse {
    do {
      let responseJson = try await entry.invoke(
        requestJson, keepUnrecognized, maxNestingDepth, readable, meta)
      return ServiceRawResponse.okJson(responseJson)
    } catch {
      let info = MethodErrorInfo(
        error: error,
        methodName: entry.name,
        rawRequest: requestJson,
        requestMeta: meta
      )
      errorLogger(info)
      if let rpcErr = error as? RpcError {
        let httpStatus = rpcErr.code.httpStatus
        let msg = rpcErr.message.isEmpty ? httpStatusText(httpStatus) : rpcErr.message
        var headers = rpcErr.headers
        headers.set("skir-status", String(rpcErr.code.wireNumber))
        if !rpcErr.message.isEmpty {
          headers.set("skir-message", encodeSkirStatusMessage(rpcErr.message))
        }
        if !rpcErr.rawDetails.isEmpty {
          headers.set("skir-status-details-bin", encodeRpcErrorDetailsBase64(rpcErr.rawDetails))
        }
        return ServiceRawResponse.serverError(msg, statusCode: httpStatus, headers: headers)
      } else if let svcErr = error as? _LegacyServiceError {
        let msg =
          svcErr.legacyMessage.isEmpty
          ? httpStatusText(svcErr.legacyStatusCode)
          : svcErr.legacyMessage
        return ServiceRawResponse.serverError(msg, statusCode: svcErr.legacyStatusCode)
      } else {
        let msg =
          canSendUnknownErrorMessage(info)
          ? "server error: \(error)"
          : "server error"
        return ServiceRawResponse.serverError(msg, statusCode: 500)
      }
    }
  }

  private func serveStudio(_ jsUrl: String) -> ServiceRawResponse {
    ServiceRawResponse.okHtml(studioHtml(jsUrl))
  }
}

// =========================================================================
// Helpers
// =========================================================================

private func studioHtml(_ jsUrl: String) -> String {
  let safe = htmlEscapeAttr(jsUrl)
  // Copied from https://github.com/gepheum/skir/blob/main/packages/studio/index.jsdeliver.html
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

private func htmlEscapeAttr(_ s: String) -> String {
  s.replacingOccurrences(of: "&", with: "&amp;")
    .replacingOccurrences(of: "\"", with: "&#34;")
    .replacingOccurrences(of: "<", with: "&lt;")
    .replacingOccurrences(of: ">", with: "&gt;")
}

private func httpStatusText(_ code: Int) -> String {
  switch code {
  case 200: return "OK"
  case 400: return "Bad Request"
  case 401: return "Unauthorized"
  case 403: return "Forbidden"
  case 404: return "Not Found"
  case 409: return "Conflict"
  case 422: return "Unprocessable Entity"
  case 429: return "Too Many Requests"
  case 499: return "Client Closed Request"
  case 500: return "Internal Server Error"
  case 501: return "Not Implemented"
  case 502: return "Bad Gateway"
  case 503: return "Service Unavailable"
  case 504: return "Gateway Timeout"
  default: return "Error"
  }
}

// =========================================================================
// ServiceRawResponse
// =========================================================================

/// The raw HTTP response to return from a service handler.
///
/// Pass these fields directly to your HTTP framework's response writer.
public struct ServiceRawResponse: Sendable {
  /// The response body.
  public let data: String
  /// The HTTP status code (e.g. 200, 400, 500).
  public let statusCode: Int
  /// The value for the `Content-Type` response header.
  public let contentType: String
  /// Additional HTTP response headers (e.g. structured `skir-status` / `skir-message` /
  /// `skir-status-details-bin` headers on ``RpcError`` responses).
  public let headers: Headers

  public init(
    data: String,
    statusCode: Int,
    contentType: String,
    headers: Headers = .empty
  ) {
    self.data = data
    self.statusCode = statusCode
    self.contentType = contentType
    self.headers = headers
  }

  static func okJson(_ data: String) -> ServiceRawResponse {
    ServiceRawResponse(data: data, statusCode: 200, contentType: "application/json")
  }

  static func okHtml(_ data: String) -> ServiceRawResponse {
    ServiceRawResponse(data: data, statusCode: 200, contentType: "text/html; charset=utf-8")
  }

  static func badRequest(_ msg: String) -> ServiceRawResponse {
    ServiceRawResponse(data: msg, statusCode: 400, contentType: "text/plain; charset=utf-8")
  }

  static func notFound(_ msg: String) -> ServiceRawResponse {
    ServiceRawResponse(data: msg, statusCode: 404, contentType: "text/plain; charset=utf-8")
  }

  static func serverError(_ msg: String, statusCode: Int, headers: Headers = .empty)
    -> ServiceRawResponse
  {
    ServiceRawResponse(
      data: msg,
      statusCode: statusCode,
      contentType: "text/plain; charset=utf-8",
      headers: headers
    )
  }
}

// =========================================================================
// HttpErrorCode
// =========================================================================

/// An HTTP error status code (4xx or 5xx).
public enum HttpErrorCode: Int, Sendable {
  case _400_BadRequest = 400
  case _401_Unauthorized = 401
  case _402_PaymentRequired = 402
  case _403_Forbidden = 403
  case _404_NotFound = 404
  case _405_MethodNotAllowed = 405
  case _406_NotAcceptable = 406
  case _407_ProxyAuthenticationRequired = 407
  case _408_RequestTimeout = 408
  case _409_Conflict = 409
  case _410_Gone = 410
  case _411_LengthRequired = 411
  case _412_PreconditionFailed = 412
  case _413_ContentTooLarge = 413
  case _414_UriTooLong = 414
  case _415_UnsupportedMediaType = 415
  case _416_RangeNotSatisfiable = 416
  case _417_ExpectationFailed = 417
  case _418_ImATeapot = 418
  case _421_MisdirectedRequest = 421
  case _422_UnprocessableContent = 422
  case _423_Locked = 423
  case _424_FailedDependency = 424
  case _425_TooEarly = 425
  case _426_UpgradeRequired = 426
  case _428_PreconditionRequired = 428
  case _429_TooManyRequests = 429
  case _431_RequestHeaderFieldsTooLarge = 431
  case _451_UnavailableForLegalReasons = 451
  case _500_InternalServerError = 500
  case _501_NotImplemented = 501
  case _502_BadGateway = 502
  case _503_ServiceUnavailable = 503
  case _504_GatewayTimeout = 504
  case _505_HttpVersionNotSupported = 505
  case _506_VariantAlsoNegotiates = 506
  case _507_InsufficientStorage = 507
  case _508_LoopDetected = 508
  case _510_NotExtended = 510
  case _511_NetworkAuthenticationRequired = 511

  /// The numeric HTTP status code.
  public var asInt: Int { rawValue }
}

// =========================================================================
// ServiceError (Deprecated)
// =========================================================================

/// Internal protocol so `Service` and `RpcServer` can recognize deprecated `ServiceError`
/// without triggering compiler deprecation warnings.
public protocol _LegacyServiceError: Error {
  var legacyStatusCode: Int { get }
  var legacyMessage: String { get }
}

/// Legacy HTTP status error. Prefer throwing ``RpcError`` in new code.
@available(*, deprecated, message: "Use RpcError instead.")
public struct ServiceError: _LegacyServiceError, Sendable {
  /// The HTTP status code to send (e.g. 400, 403, 404, 500).
  public let statusCode: HttpErrorCode
  /// The message to send to the client.
  public let message: String

  public var legacyStatusCode: Int { statusCode.asInt }
  public var legacyMessage: String { message }

  public init(statusCode: HttpErrorCode, message: String) {
    self.statusCode = statusCode
    self.message = message
  }
}
