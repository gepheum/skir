import skir_client/serializer.{type Serializer}

/// Metadata for a unary SkirRPC method (`request -> response`).
pub type Method(request, response) {
  Method(
    /// The method name as declared in the .skir file.
    name: String,
    /// The stable numeric identifier of the method.
    number: Int,
    /// The documentation comment from the .skir file.
    doc: String,
    /// Serializer for request values.
    request_serializer: Serializer(request),
    /// Serializer for response values.
    response_serializer: Serializer(response),
  )
}

/// Metadata for a response-streaming SkirRPC method
/// (`request -> stream(response)`).
pub type ResponseStreamingMethod(request, response) {
  ResponseStreamingMethod(
    /// The method name as declared in the .skir file.
    name: String,
    /// The stable numeric identifier of the method.
    number: Int,
    /// The documentation comment from the .skir file.
    doc: String,
    /// Serializer for request values.
    request_serializer: Serializer(request),
    /// Serializer for response values.
    response_serializer: Serializer(response),
  )
}

/// Metadata for a request-streaming SkirRPC method
/// (`stream(request) -> response`).
pub type RequestStreamingMethod(request, response) {
  RequestStreamingMethod(
    /// The method name as declared in the .skir file.
    name: String,
    /// The stable numeric identifier of the method.
    number: Int,
    /// The documentation comment from the .skir file.
    doc: String,
    /// Serializer for request values.
    request_serializer: Serializer(request),
    /// Serializer for response values.
    response_serializer: Serializer(response),
  )
}

/// Metadata for a bidirectional-streaming SkirRPC method
/// (`stream(request) -> stream(response)`).
pub type BidiStreamingMethod(request, response) {
  BidiStreamingMethod(
    /// The method name as declared in the .skir file.
    name: String,
    /// The stable numeric identifier of the method.
    number: Int,
    /// The documentation comment from the .skir file.
    doc: String,
    /// Serializer for request values.
    request_serializer: Serializer(request),
    /// Serializer for response values.
    response_serializer: Serializer(response),
  )
}

/// Union of all 4 SkirRPC method descriptor types.
pub type AnyMethod(request, response) {
  UnaryMethod(Method(request, response))
  ResponseStreamMethod(ResponseStreamingMethod(request, response))
  RequestStreamMethod(RequestStreamingMethod(request, response))
  BidiStreamMethod(BidiStreamingMethod(request, response))
}

/// Type-erased metadata for any SkirRPC method, used by interceptors,
/// logging hooks, and error reporting.
pub type MethodMetadata {
  MethodMetadata(
    /// The method name as declared in the .skir file.
    name: String,
    /// The stable numeric identifier of the method.
    number: Int,
    /// The documentation comment from the .skir file.
    doc: String,
    /// Whether the method accepts a stream of request messages.
    request_stream: Bool,
    /// Whether the method produces a stream of response messages.
    response_stream: Bool,
  )
}

/// Extracts type-erased metadata from a unary `Method`.
pub fn unary_metadata(method: Method(req, res)) -> MethodMetadata {
  MethodMetadata(
    name: method.name,
    number: method.number,
    doc: method.doc,
    request_stream: False,
    response_stream: False,
  )
}

/// Extracts type-erased metadata from a `ResponseStreamingMethod`.
pub fn response_streaming_metadata(
  method: ResponseStreamingMethod(req, res),
) -> MethodMetadata {
  MethodMetadata(
    name: method.name,
    number: method.number,
    doc: method.doc,
    request_stream: False,
    response_stream: True,
  )
}

/// Extracts type-erased metadata from a `RequestStreamingMethod`.
pub fn request_streaming_metadata(
  method: RequestStreamingMethod(req, res),
) -> MethodMetadata {
  MethodMetadata(
    name: method.name,
    number: method.number,
    doc: method.doc,
    request_stream: True,
    response_stream: False,
  )
}

/// Extracts type-erased metadata from a `BidiStreamingMethod`.
pub fn bidi_streaming_metadata(
  method: BidiStreamingMethod(req, res),
) -> MethodMetadata {
  MethodMetadata(
    name: method.name,
    number: method.number,
    doc: method.doc,
    request_stream: True,
    response_stream: True,
  )
}

/// Extracts type-erased metadata from an `AnyMethod`.
pub fn any_metadata(method: AnyMethod(req, res)) -> MethodMetadata {
  case method {
    UnaryMethod(m) -> unary_metadata(m)
    ResponseStreamMethod(m) -> response_streaming_metadata(m)
    RequestStreamMethod(m) -> request_streaming_metadata(m)
    BidiStreamMethod(m) -> bidi_streaming_metadata(m)
  }
}

/// Returns the method name from an `AnyMethod`.
pub fn any_name(method: AnyMethod(req, res)) -> String {
  any_metadata(method).name
}

/// Returns the stable numeric identifier from an `AnyMethod`.
pub fn any_number(method: AnyMethod(req, res)) -> Int {
  any_metadata(method).number
}

/// Returns the documentation string from an `AnyMethod`.
pub fn any_doc(method: AnyMethod(req, res)) -> String {
  any_metadata(method).doc
}

/// Returns whether an `AnyMethod` accepts a request stream.
pub fn any_request_stream(method: AnyMethod(req, res)) -> Bool {
  any_metadata(method).request_stream
}

/// Returns whether an `AnyMethod` produces a response stream.
pub fn any_response_stream(method: AnyMethod(req, res)) -> Bool {
  any_metadata(method).response_stream
}

/// Returns the request serializer from an `AnyMethod`.
pub fn any_request_serializer(method: AnyMethod(req, res)) -> Serializer(req) {
  case method {
    UnaryMethod(m) -> m.request_serializer
    ResponseStreamMethod(m) -> m.request_serializer
    RequestStreamMethod(m) -> m.request_serializer
    BidiStreamMethod(m) -> m.request_serializer
  }
}

/// Returns the response serializer from an `AnyMethod`.
pub fn any_response_serializer(method: AnyMethod(req, res)) -> Serializer(res) {
  case method {
    UnaryMethod(m) -> m.response_serializer
    ResponseStreamMethod(m) -> m.response_serializer
    RequestStreamMethod(m) -> m.response_serializer
    BidiStreamMethod(m) -> m.response_serializer
  }
}
