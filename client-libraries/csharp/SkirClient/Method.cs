namespace SkirClient;

/// <summary>
/// Non-generic common interface implemented by all 4 SkirRPC method descriptor types:
/// <see cref="Method{TRequest, TResponse}"/>,
/// <see cref="ResponseStreamingMethod{TRequest, TResponse}"/>,
/// <see cref="RequestStreamingMethod{TRequest, TResponse}"/>, and
/// <see cref="BidiStreamingMethod{TRequest, TResponse}"/>.
/// </summary>
public interface IAnyMethod
{
    /// <summary>Method name as declared in the <c>.skir</c> schema.</summary>
    string Name { get; }

    /// <summary>
    /// Stable numeric identifier for this method, used for rename-proof routing.
    /// </summary>
    int Number { get; }

    /// <summary>Documentation comment from the <c>.skir</c> schema, or empty string.</summary>
    string Doc { get; }

    /// <summary>Whether the client sends a stream of request messages.</summary>
    bool RequestStream { get; }

    /// <summary>Whether the server sends a stream of response messages.</summary>
    bool ResponseStream { get; }
}

/// <summary>
/// Generic common interface implemented by all 4 SkirRPC method descriptor types.
/// </summary>
/// <typeparam name="TRequest">Generated request payload type.</typeparam>
/// <typeparam name="TResponse">Generated response payload type.</typeparam>
public interface IAnyMethod<TRequest, TResponse> : IAnyMethod
{
    /// <summary>Serializer used for request values.</summary>
    Serializer<TRequest> RequestSerializer { get; }

    /// <summary>Serializer used for response values.</summary>
    Serializer<TResponse> ResponseSerializer { get; }
}

/// <summary>
/// Represents a unary RPC method (single request -&gt; single response) declared with the
/// <c>method</c> keyword in a <c>.skir</c> file.
/// </summary>
/// <typeparam name="TRequest">Generated request payload type.</typeparam>
/// <typeparam name="TResponse">Generated response payload type.</typeparam>
/// <param name="Name">Method name in the schema.</param>
/// <param name="Number">Stable numeric method identifier.</param>
/// <param name="Doc">Method documentation from the schema.</param>
/// <param name="RequestSerializer">Serializer used for request values.</param>
/// <param name="ResponseSerializer">Serializer used for response values.</param>
public sealed record Method<TRequest, TResponse>(
    string Name,
    int Number,
    string Doc,
    Serializer<TRequest> RequestSerializer,
    Serializer<TResponse> ResponseSerializer) : IAnyMethod<TRequest, TResponse>
{
    /// <inheritdoc />
    public bool RequestStream => false;

    /// <inheritdoc />
    public bool ResponseStream => false;
}

/// <summary>
/// Represents a server-streaming RPC method (single request -&gt; stream of responses)
/// declared with <c>method Foo(Req): stream Res</c> in a <c>.skir</c> file.
/// </summary>
/// <typeparam name="TRequest">Generated request payload type.</typeparam>
/// <typeparam name="TResponse">Generated response payload type.</typeparam>
/// <param name="Name">Method name in the schema.</param>
/// <param name="Number">Stable numeric method identifier.</param>
/// <param name="Doc">Method documentation from the schema.</param>
/// <param name="RequestSerializer">Serializer used for request values.</param>
/// <param name="ResponseSerializer">Serializer used for response values.</param>
public sealed record ResponseStreamingMethod<TRequest, TResponse>(
    string Name,
    int Number,
    string Doc,
    Serializer<TRequest> RequestSerializer,
    Serializer<TResponse> ResponseSerializer) : IAnyMethod<TRequest, TResponse>
{
    /// <inheritdoc />
    public bool RequestStream => false;

    /// <inheritdoc />
    public bool ResponseStream => true;
}

/// <summary>
/// Represents a client-streaming RPC method (stream of requests -&gt; single response)
/// declared with <c>method Foo(stream Req): Res</c> in a <c>.skir</c> file.
/// </summary>
/// <typeparam name="TRequest">Generated request payload type.</typeparam>
/// <typeparam name="TResponse">Generated response payload type.</typeparam>
/// <param name="Name">Method name in the schema.</param>
/// <param name="Number">Stable numeric method identifier.</param>
/// <param name="Doc">Method documentation from the schema.</param>
/// <param name="RequestSerializer">Serializer used for request values.</param>
/// <param name="ResponseSerializer">Serializer used for response values.</param>
public sealed record RequestStreamingMethod<TRequest, TResponse>(
    string Name,
    int Number,
    string Doc,
    Serializer<TRequest> RequestSerializer,
    Serializer<TResponse> ResponseSerializer) : IAnyMethod<TRequest, TResponse>
{
    /// <inheritdoc />
    public bool RequestStream => true;

    /// <inheritdoc />
    public bool ResponseStream => false;
}

/// <summary>
/// Represents a bidirectional-streaming RPC method (stream of requests -&gt; stream of responses)
/// declared with <c>method Foo(stream Req): stream Res</c> in a <c>.skir</c> file.
/// </summary>
/// <typeparam name="TRequest">Generated request payload type.</typeparam>
/// <typeparam name="TResponse">Generated response payload type.</typeparam>
/// <param name="Name">Method name in the schema.</param>
/// <param name="Number">Stable numeric method identifier.</param>
/// <param name="Doc">Method documentation from the schema.</param>
/// <param name="RequestSerializer">Serializer used for request values.</param>
/// <param name="ResponseSerializer">Serializer used for response values.</param>
public sealed record BidiStreamingMethod<TRequest, TResponse>(
    string Name,
    int Number,
    string Doc,
    Serializer<TRequest> RequestSerializer,
    Serializer<TResponse> ResponseSerializer) : IAnyMethod<TRequest, TResponse>
{
    /// <inheritdoc />
    public bool RequestStream => true;

    /// <inheritdoc />
    public bool ResponseStream => true;
}
