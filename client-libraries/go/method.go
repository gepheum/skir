package skir_client

// AnyMethod is the sealed interface implemented by all four SkirRPC method
// descriptor types:
//   - [Method] (unary: single request -> single response)
//   - [ResponseStreamingMethod] (server streaming: single request -> stream of responses)
//   - [RequestStreamingMethod] (client streaming: stream of requests -> single response)
//   - [BidiStreamingMethod] (bidirectional streaming: stream of requests -> stream of responses)
type AnyMethod interface {
	sealMethod()

	// Name returns the name of the method as declared in the .skir file.
	Name() string
	// Number returns the unique number identifying this method within the service.
	Number() int64
	// Doc returns the documentation string for this method.
	Doc() string
	// RequestStream reports whether the client sends a stream of requests.
	RequestStream() bool
	// ResponseStream reports whether the server sends a stream of responses.
	ResponseStream() bool
	// RequestTypeDescriptor returns the schema descriptor for the request type.
	RequestTypeDescriptor() TypeDescriptor
	// ResponseTypeDescriptor returns the schema descriptor for the response type.
	ResponseTypeDescriptor() TypeDescriptor
}

// ─────────────────────────────────────────────────────────────────────────────
// Method (Unary: Request -> Response)
// ─────────────────────────────────────────────────────────────────────────────

// Method identifies a unary method in a SkirRPC service, both on the server
// side and the client side.
//
//   - Request is the type of the request parameter.
//   - Response is the type of the response returned by this method.
type Method[Request, Response any] struct {
	name               string
	number             int64
	requestSerializer  Serializer[Request]
	responseSerializer Serializer[Response]
	doc                string
}

// NewMethod creates an immutable unary [Method] descriptor.
func NewMethod[Request, Response any](
	name string,
	number int64,
	requestSerializer Serializer[Request],
	responseSerializer Serializer[Response],
	doc string,
) Method[Request, Response] {
	return Method[Request, Response]{
		name:               name,
		number:             number,
		requestSerializer:  requestSerializer,
		responseSerializer: responseSerializer,
		doc:                doc,
	}
}

func (Method[Request, Response]) sealMethod() {}

// Name returns the name of the method.
func (m Method[Request, Response]) Name() string { return m.name }

// Number returns the unique number identifying this method within the service.
func (m Method[Request, Response]) Number() int64 { return m.number }

// RequestSerializer returns the serializer for the request type.
func (m Method[Request, Response]) RequestSerializer() Serializer[Request] {
	return m.requestSerializer
}

// ResponseSerializer returns the serializer for the response type.
func (m Method[Request, Response]) ResponseSerializer() Serializer[Response] {
	return m.responseSerializer
}

// Doc returns the documentation string for this method.
func (m Method[Request, Response]) Doc() string { return m.doc }

// RequestStream returns false for unary methods.
func (m Method[Request, Response]) RequestStream() bool { return false }

// ResponseStream returns false for unary methods.
func (m Method[Request, Response]) ResponseStream() bool { return false }

// RequestTypeDescriptor returns the schema descriptor for the request type.
func (m Method[Request, Response]) RequestTypeDescriptor() TypeDescriptor {
	return m.requestSerializer.TypeDescriptor()
}

// ResponseTypeDescriptor returns the schema descriptor for the response type.
func (m Method[Request, Response]) ResponseTypeDescriptor() TypeDescriptor {
	return m.responseSerializer.TypeDescriptor()
}

// ─────────────────────────────────────────────────────────────────────────────
// ResponseStreamingMethod (Request -> stream Response)
// ─────────────────────────────────────────────────────────────────────────────

// ResponseStreamingMethod identifies a response-streaming (server-streaming)
// method in a SkirRPC service: the client sends a single Request and receives
// a stream of Response messages.
type ResponseStreamingMethod[Request, Response any] struct {
	name               string
	number             int64
	requestSerializer  Serializer[Request]
	responseSerializer Serializer[Response]
	doc                string
}

// NewResponseStreamingMethod creates an immutable [ResponseStreamingMethod] descriptor.
func NewResponseStreamingMethod[Request, Response any](
	name string,
	number int64,
	requestSerializer Serializer[Request],
	responseSerializer Serializer[Response],
	doc string,
) ResponseStreamingMethod[Request, Response] {
	return ResponseStreamingMethod[Request, Response]{
		name:               name,
		number:             number,
		requestSerializer:  requestSerializer,
		responseSerializer: responseSerializer,
		doc:                doc,
	}
}

func (ResponseStreamingMethod[Request, Response]) sealMethod() {}

// Name returns the name of the method.
func (m ResponseStreamingMethod[Request, Response]) Name() string { return m.name }

// Number returns the unique number identifying this method within the service.
func (m ResponseStreamingMethod[Request, Response]) Number() int64 { return m.number }

// RequestSerializer returns the serializer for the request type.
func (m ResponseStreamingMethod[Request, Response]) RequestSerializer() Serializer[Request] {
	return m.requestSerializer
}

// ResponseSerializer returns the serializer for the response type.
func (m ResponseStreamingMethod[Request, Response]) ResponseSerializer() Serializer[Response] {
	return m.responseSerializer
}

// Doc returns the documentation string for this method.
func (m ResponseStreamingMethod[Request, Response]) Doc() string { return m.doc }

// RequestStream returns false for response-streaming methods.
func (m ResponseStreamingMethod[Request, Response]) RequestStream() bool { return false }

// ResponseStream returns true for response-streaming methods.
func (m ResponseStreamingMethod[Request, Response]) ResponseStream() bool { return true }

// RequestTypeDescriptor returns the schema descriptor for the request type.
func (m ResponseStreamingMethod[Request, Response]) RequestTypeDescriptor() TypeDescriptor {
	return m.requestSerializer.TypeDescriptor()
}

// ResponseTypeDescriptor returns the schema descriptor for the response type.
func (m ResponseStreamingMethod[Request, Response]) ResponseTypeDescriptor() TypeDescriptor {
	return m.responseSerializer.TypeDescriptor()
}

// ─────────────────────────────────────────────────────────────────────────────
// RequestStreamingMethod (stream Request -> Response)
// ─────────────────────────────────────────────────────────────────────────────

// RequestStreamingMethod identifies a request-streaming (client-streaming)
// method in a SkirRPC service: the client sends a stream of Request messages
// and receives a single Response.
type RequestStreamingMethod[Request, Response any] struct {
	name               string
	number             int64
	requestSerializer  Serializer[Request]
	responseSerializer Serializer[Response]
	doc                string
}

// NewRequestStreamingMethod creates an immutable [RequestStreamingMethod] descriptor.
func NewRequestStreamingMethod[Request, Response any](
	name string,
	number int64,
	requestSerializer Serializer[Request],
	responseSerializer Serializer[Response],
	doc string,
) RequestStreamingMethod[Request, Response] {
	return RequestStreamingMethod[Request, Response]{
		name:               name,
		number:             number,
		requestSerializer:  requestSerializer,
		responseSerializer: responseSerializer,
		doc:                doc,
	}
}

func (RequestStreamingMethod[Request, Response]) sealMethod() {}

// Name returns the name of the method.
func (m RequestStreamingMethod[Request, Response]) Name() string { return m.name }

// Number returns the unique number identifying this method within the service.
func (m RequestStreamingMethod[Request, Response]) Number() int64 { return m.number }

// RequestSerializer returns the serializer for the request type.
func (m RequestStreamingMethod[Request, Response]) RequestSerializer() Serializer[Request] {
	return m.requestSerializer
}

// ResponseSerializer returns the serializer for the response type.
func (m RequestStreamingMethod[Request, Response]) ResponseSerializer() Serializer[Response] {
	return m.responseSerializer
}

// Doc returns the documentation string for this method.
func (m RequestStreamingMethod[Request, Response]) Doc() string { return m.doc }

// RequestStream returns true for request-streaming methods.
func (m RequestStreamingMethod[Request, Response]) RequestStream() bool { return true }

// ResponseStream returns false for request-streaming methods.
func (m RequestStreamingMethod[Request, Response]) ResponseStream() bool { return false }

// RequestTypeDescriptor returns the schema descriptor for the request type.
func (m RequestStreamingMethod[Request, Response]) RequestTypeDescriptor() TypeDescriptor {
	return m.requestSerializer.TypeDescriptor()
}

// ResponseTypeDescriptor returns the schema descriptor for the response type.
func (m RequestStreamingMethod[Request, Response]) ResponseTypeDescriptor() TypeDescriptor {
	return m.responseSerializer.TypeDescriptor()
}

// ─────────────────────────────────────────────────────────────────────────────
// BidiStreamingMethod (stream Request -> stream Response)
// ─────────────────────────────────────────────────────────────────────────────

// BidiStreamingMethod identifies a bidirectional-streaming method in a SkirRPC
// service: both the client and server send independent streams of messages.
type BidiStreamingMethod[Request, Response any] struct {
	name               string
	number             int64
	requestSerializer  Serializer[Request]
	responseSerializer Serializer[Response]
	doc                string
}

// NewBidiStreamingMethod creates an immutable [BidiStreamingMethod] descriptor.
func NewBidiStreamingMethod[Request, Response any](
	name string,
	number int64,
	requestSerializer Serializer[Request],
	responseSerializer Serializer[Response],
	doc string,
) BidiStreamingMethod[Request, Response] {
	return BidiStreamingMethod[Request, Response]{
		name:               name,
		number:             number,
		requestSerializer:  requestSerializer,
		responseSerializer: responseSerializer,
		doc:                doc,
	}
}

func (BidiStreamingMethod[Request, Response]) sealMethod() {}

// Name returns the name of the method.
func (m BidiStreamingMethod[Request, Response]) Name() string { return m.name }

// Number returns the unique number identifying this method within the service.
func (m BidiStreamingMethod[Request, Response]) Number() int64 { return m.number }

// RequestSerializer returns the serializer for the request type.
func (m BidiStreamingMethod[Request, Response]) RequestSerializer() Serializer[Request] {
	return m.requestSerializer
}

// ResponseSerializer returns the serializer for the response type.
func (m BidiStreamingMethod[Request, Response]) ResponseSerializer() Serializer[Response] {
	return m.responseSerializer
}

// Doc returns the documentation string for this method.
func (m BidiStreamingMethod[Request, Response]) Doc() string { return m.doc }

// RequestStream returns true for bidirectional-streaming methods.
func (m BidiStreamingMethod[Request, Response]) RequestStream() bool { return true }

// ResponseStream returns true for bidirectional-streaming methods.
func (m BidiStreamingMethod[Request, Response]) ResponseStream() bool { return true }

// RequestTypeDescriptor returns the schema descriptor for the request type.
func (m BidiStreamingMethod[Request, Response]) RequestTypeDescriptor() TypeDescriptor {
	return m.requestSerializer.TypeDescriptor()
}

// ResponseTypeDescriptor returns the schema descriptor for the response type.
func (m BidiStreamingMethod[Request, Response]) ResponseTypeDescriptor() TypeDescriptor {
	return m.responseSerializer.TypeDescriptor()
}
