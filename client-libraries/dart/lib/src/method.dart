part of "../skir_client.dart";

/// Common sealed base class for all four SkirRPC method descriptor types:
/// - [Method] (unary: single request -> single response)
/// - [ResponseStreamingMethod] (server streaming: single request -> stream of responses)
/// - [RequestStreamingMethod] (client streaming: stream of requests -> single response)
/// - [BidiStreamingMethod] (bidirectional streaming: stream of requests -> stream of responses)
sealed class AnyMethod<Request, Response> {
  /// The human-readable name of the method.
  final String name;

  /// The unique numeric identifier for this method.
  final int number;

  /// Serializer for the request type.
  final Serializer<Request> requestSerializer;

  /// Serializer for the response type.
  final Serializer<Response> responseSerializer;

  /// Documentation for this method.
  final String doc;

  /// Whether the client sends a stream of requests.
  bool get requestStream;

  /// Whether the server returns a stream of responses.
  bool get responseStream;

  const AnyMethod(
    this.name,
    this.number,
    this.requestSerializer,
    this.responseSerializer, [
    this.doc = '',
  ]);
}

/// Represents a unary remote procedure call (RPC) method definition
/// (single request -> single response).
///
/// A method defines the contract for a specific RPC operation, including
/// its name, unique identifier number, and serializers for both request
/// and response data types.
final class Method<Request, Response> extends AnyMethod<Request, Response> {
  @override
  bool get requestStream => false;

  @override
  bool get responseStream => false;

  const Method(
    super.name,
    super.number,
    super.requestSerializer,
    super.responseSerializer, [
    super.doc = '',
  ]);
}

/// Represents a response-streaming (server-streaming) RPC method definition
/// (single request -> stream of responses).
final class ResponseStreamingMethod<Request, Response>
    extends AnyMethod<Request, Response> {
  @override
  bool get requestStream => false;

  @override
  bool get responseStream => true;

  const ResponseStreamingMethod(
    super.name,
    super.number,
    super.requestSerializer,
    super.responseSerializer, [
    super.doc = '',
  ]);
}

/// Represents a request-streaming (client-streaming) RPC method definition
/// (stream of requests -> single response).
final class RequestStreamingMethod<Request, Response>
    extends AnyMethod<Request, Response> {
  @override
  bool get requestStream => true;

  @override
  bool get responseStream => false;

  const RequestStreamingMethod(
    super.name,
    super.number,
    super.requestSerializer,
    super.responseSerializer, [
    super.doc = '',
  ]);
}

/// Represents a bidirectional-streaming RPC method definition
/// (stream of requests -> stream of responses).
final class BidiStreamingMethod<Request, Response>
    extends AnyMethod<Request, Response> {
  @override
  bool get requestStream => true;

  @override
  bool get responseStream => true;

  const BidiStreamingMethod(
    super.name,
    super.number,
    super.requestSerializer,
    super.responseSerializer, [
    super.doc = '',
  ]);
}
