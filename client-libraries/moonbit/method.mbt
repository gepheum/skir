///|
/// Descriptor for a unary SkirRPC method (`Request -> Response`).
///
/// Generated from a `.skir` `method` declaration without `stream` modifiers.
/// Compatible with both HTTP/1.1 (`Service` / `SimpleRpcClient`) and HTTP/2
/// (`RpcServer` / `StreamingRpcClient`).
pub(all) struct Method[T, U] {
  /// Procedure name as declared in the `.skir` file (in `UpperCamel` case).
  name : String
  /// Stable 32-bit method identifier used for rename-proof wire routing.
  number : Int32
  /// Serializer for the request payload type `T`.
  request_serializer : Serializer[T]
  /// Serializer for the response payload type `U`.
  response_serializer : Serializer[U]
  /// Documentation comment extracted from the `.skir` definition.
  doc : String
}

///|
/// Descriptor for a server-streaming (response-streaming) SkirRPC method
/// (`Request -> Stream<Response>`).
///
/// Generated from a `.skir` `method` declaration with `-> stream Response`.
/// Supported by `RpcServer` and `StreamingRpcClient` in `gepheum/skir-rpc`.
pub(all) struct ResponseStreamingMethod[T, U] {
  /// Procedure name as declared in the `.skir` file (in `UpperCamel` case).
  name : String
  /// Stable 32-bit method identifier used for rename-proof wire routing.
  number : Int32
  /// Serializer for the single request payload type `T`.
  request_serializer : Serializer[T]
  /// Serializer for each streamed response message of type `U`.
  response_serializer : Serializer[U]
  /// Documentation comment extracted from the `.skir` definition.
  doc : String
}

///|
/// Descriptor for a client-streaming (request-streaming) SkirRPC method
/// (`Stream<Request> -> Response`).
///
/// Generated from a `.skir` `method` declaration with `(stream Request) -> Response`.
/// Supported by `RpcServer` and `StreamingRpcClient` in `gepheum/skir-rpc`.
pub(all) struct RequestStreamingMethod[T, U] {
  /// Procedure name as declared in the `.skir` file (in `UpperCamel` case).
  name : String
  /// Stable 32-bit method identifier used for rename-proof wire routing.
  number : Int32
  /// Serializer for each streamed request message of type `T`.
  request_serializer : Serializer[T]
  /// Serializer for the single response payload type `U`.
  response_serializer : Serializer[U]
  /// Documentation comment extracted from the `.skir` definition.
  doc : String
}

///|
/// Descriptor for a full-duplex bidirectional streaming SkirRPC method
/// (`Stream<Request> -> Stream<Response>`).
///
/// Generated from a `.skir` `method` declaration with
/// `(stream Request) -> stream Response`.
/// Supported by `RpcServer` and `StreamingRpcClient` in `gepheum/skir-rpc`.
pub(all) struct BidiStreamingMethod[T, U] {
  /// Procedure name as declared in the `.skir` file (in `UpperCamel` case).
  name : String
  /// Stable 32-bit method identifier used for rename-proof wire routing.
  number : Int32
  /// Serializer for each streamed request message of type `T`.
  request_serializer : Serializer[T]
  /// Serializer for each streamed response message of type `U`.
  response_serializer : Serializer[U]
  /// Documentation comment extracted from the `.skir` definition.
  doc : String
}

///|
/// Type-erased metadata shared by all 4 SkirRPC method descriptor kinds.
///
/// Passed to interceptors, error loggers, and reflection helpers.
#derive(Eq, Debug)
pub(all) struct MethodMetadata {
  /// Procedure name as declared in the `.skir` file.
  name : String
  /// Stable 32-bit method identifier used on the wire.
  number : Int32
  /// Documentation comment from the `.skir` definition.
  doc : String
  /// `true` for request-streaming and bidirectional streaming methods.
  request_stream : Bool
  /// `true` for response-streaming and bidirectional streaming methods.
  response_stream : Bool
}

///|
/// Unified enum wrapping any of the 4 SkirRPC method descriptor structs.
pub(all) enum AnyMethod[T, U] {
  Unary(Method[T, U])
  ResponseStreaming(ResponseStreamingMethod[T, U])
  RequestStreaming(RequestStreamingMethod[T, U])
  BidiStreaming(BidiStreamingMethod[T, U])
}

///|
/// Returns the `MethodMetadata` for a unary `Method`.
pub fn[T, U] Method::metadata(self : Method[T, U]) -> MethodMetadata {
  {
    name: self.name,
    number: self.number,
    doc: self.doc,
    request_stream: false,
    response_stream: false,
  }
}

///|
/// Returns the `MethodMetadata` for a `ResponseStreamingMethod`.
pub fn[T, U] ResponseStreamingMethod::metadata(
  self : ResponseStreamingMethod[T, U],
) -> MethodMetadata {
  {
    name: self.name,
    number: self.number,
    doc: self.doc,
    request_stream: false,
    response_stream: true,
  }
}

///|
/// Returns the `MethodMetadata` for a `RequestStreamingMethod`.
pub fn[T, U] RequestStreamingMethod::metadata(
  self : RequestStreamingMethod[T, U],
) -> MethodMetadata {
  {
    name: self.name,
    number: self.number,
    doc: self.doc,
    request_stream: true,
    response_stream: false,
  }
}

///|
/// Returns the `MethodMetadata` for a `BidiStreamingMethod`.
pub fn[T, U] BidiStreamingMethod::metadata(
  self : BidiStreamingMethod[T, U],
) -> MethodMetadata {
  {
    name: self.name,
    number: self.number,
    doc: self.doc,
    request_stream: true,
    response_stream: true,
  }
}

///|
/// Returns the `MethodMetadata` for any method descriptor variant.
pub fn[T, U] AnyMethod::metadata(self : AnyMethod[T, U]) -> MethodMetadata {
  match self {
    Unary(m) => m.metadata()
    ResponseStreaming(m) => m.metadata()
    RequestStreaming(m) => m.metadata()
    BidiStreaming(m) => m.metadata()
  }
}

///|
/// Returns the request serializer of any method descriptor variant.
pub fn[T, U] AnyMethod::request_serializer(
  self : AnyMethod[T, U],
) -> Serializer[T] {
  match self {
    Unary(m) => m.request_serializer
    ResponseStreaming(m) => m.request_serializer
    RequestStreaming(m) => m.request_serializer
    BidiStreaming(m) => m.request_serializer
  }
}

///|
/// Returns the response serializer of any method descriptor variant.
pub fn[T, U] AnyMethod::response_serializer(
  self : AnyMethod[T, U],
) -> Serializer[U] {
  match self {
    Unary(m) => m.response_serializer
    ResponseStreaming(m) => m.response_serializer
    RequestStreaming(m) => m.response_serializer
    BidiStreaming(m) => m.response_serializer
  }
}
