/// Common protocol implemented by all four SkirRPC method descriptor types:
/// - ``Method`` (unary: single request -> single response)
/// - ``ResponseStreamingMethod`` (server-streaming: single request -> stream of responses)
/// - ``RequestStreamingMethod`` (client-streaming: stream of requests -> single response)
/// - ``BidiStreamingMethod`` (bidirectional streaming: stream of requests -> stream of responses)
public protocol AnyMethod<Request, Response>: Sendable {
  associatedtype Request
  associatedtype Response

  /// The name of the method as declared in the `.skir` schema.
  var name: String { get }
  /// The unique stable number identifying this method within a service.
  var number: Int64 { get }
  /// Serializes and deserializes the request type.
  var requestSerializer: Serializer<Request> { get }
  /// Serializes and deserializes the response type.
  var responseSerializer: Serializer<Response> { get }
  /// The documentation comment attached to this method in the `.skir` schema.
  var doc: String { get }
  /// Whether the client sends a stream of requests.
  var requestStream: Bool { get }
  /// Whether the server sends a stream of responses.
  var responseStream: Bool { get }
}

/// Identifies a **unary** method in a SkirRPC service (single request -> single response).
///
/// Unary methods can be registered on both ``Service`` (embedded HTTP/1.1) and
/// `RpcServer` (standalone HTTP/2 + HTTP/1.1 in `SkirRpc`), and invoked via
/// ``SimpleRpcClient`` or `StreamingRpcClient`.
///
/// - `Request` is the type of the request parameter.
/// - `Response` is the type of the response returned by this method.
public struct Method<Request, Response>: AnyMethod, @unchecked Sendable {
  /// The name of the method.
  public let name: String
  /// The unique stable number identifying this method within the service.
  public let number: Int64
  /// Serializes and deserializes the request type.
  public let requestSerializer: Serializer<Request>
  /// Serializes and deserializes the response type.
  public let responseSerializer: Serializer<Response>
  /// The documentation string for this method.
  public let doc: String

  public var requestStream: Bool { false }
  public var responseStream: Bool { false }

  public init(
    name: String,
    number: Int64,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String = ""
  ) {
    self.name = name
    self.number = number
    self.requestSerializer = requestSerializer
    self.responseSerializer = responseSerializer
    self.doc = doc
  }
}

/// Identifies a **response-streaming** (server-streaming) method in a SkirRPC service
/// (single request -> stream of responses).
///
/// Register on `RpcServer` and invoke via `StreamingRpcClient` (both in `SkirRpc`).
public struct ResponseStreamingMethod<Request, Response>: AnyMethod, @unchecked Sendable {
  /// The name of the method.
  public let name: String
  /// The unique stable number identifying this method within the service.
  public let number: Int64
  /// Serializes and deserializes the request type.
  public let requestSerializer: Serializer<Request>
  /// Serializes and deserializes each streamed response item.
  public let responseSerializer: Serializer<Response>
  /// The documentation string for this method.
  public let doc: String

  public var requestStream: Bool { false }
  public var responseStream: Bool { true }

  public init(
    name: String,
    number: Int64,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String = ""
  ) {
    self.name = name
    self.number = number
    self.requestSerializer = requestSerializer
    self.responseSerializer = responseSerializer
    self.doc = doc
  }
}

/// Identifies a **request-streaming** (client-streaming) method in a SkirRPC service
/// (stream of requests -> single response).
///
/// Register on `RpcServer` and invoke via `StreamingRpcClient` (both in `SkirRpc`).
public struct RequestStreamingMethod<Request, Response>: AnyMethod, @unchecked Sendable {
  /// The name of the method.
  public let name: String
  /// The unique stable number identifying this method within the service.
  public let number: Int64
  /// Serializes and deserializes each streamed request item.
  public let requestSerializer: Serializer<Request>
  /// Serializes and deserializes the response type.
  public let responseSerializer: Serializer<Response>
  /// The documentation string for this method.
  public let doc: String

  public var requestStream: Bool { true }
  public var responseStream: Bool { false }

  public init(
    name: String,
    number: Int64,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String = ""
  ) {
    self.name = name
    self.number = number
    self.requestSerializer = requestSerializer
    self.responseSerializer = responseSerializer
    self.doc = doc
  }
}

/// Identifies a **bidirectional-streaming** method in a SkirRPC service
/// (stream of requests -> stream of responses).
///
/// Register on `RpcServer` and invoke via `StreamingRpcClient` (both in `SkirRpc`).
public struct BidiStreamingMethod<Request, Response>: AnyMethod, @unchecked Sendable {
  /// The name of the method.
  public let name: String
  /// The unique stable number identifying this method within the service.
  public let number: Int64
  /// Serializes and deserializes each streamed request item.
  public let requestSerializer: Serializer<Request>
  /// Serializes and deserializes each streamed response item.
  public let responseSerializer: Serializer<Response>
  /// The documentation string for this method.
  public let doc: String

  public var requestStream: Bool { true }
  public var responseStream: Bool { true }

  public init(
    name: String,
    number: Int64,
    requestSerializer: Serializer<Request>,
    responseSerializer: Serializer<Response>,
    doc: String = ""
  ) {
    self.name = name
    self.number = number
    self.requestSerializer = requestSerializer
    self.responseSerializer = responseSerializer
    self.doc = doc
  }
}
