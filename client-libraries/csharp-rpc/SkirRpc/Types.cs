using System.Net.Security;
using System.Runtime.CompilerServices;
using System.Security.Cryptography.X509Certificates;
using System.Threading.Channels;
using SkirClient;

namespace SkirRpc;

/// <summary>TLS / mutual TLS configuration for <see cref="RpcServer{TAuthMeta}"/>.</summary>
public sealed class TlsServerOptions
{
    /// <summary>Server X.509 certificate with private key.</summary>
    public X509Certificate2? ServerCertificate { get; init; }

    /// <summary>PEM-encoded server certificate (used if <see cref="ServerCertificate"/> is null).</summary>
    public string? CertPem { get; init; }

    /// <summary>PEM-encoded server private key (used with <see cref="CertPem"/>).</summary>
    public string? KeyPem { get; init; }

    /// <summary>Optional client CA certificates for verifying mutual TLS client certificates.</summary>
    public X509Certificate2Collection? ClientCaCertificates { get; init; }

    /// <summary>Optional PEM-encoded client CA certificate(s) for mTLS verification.</summary>
    public string? CaPem { get; init; }

    /// <summary>When <see langword="true"/>, requires and validates a client certificate (mTLS).</summary>
    public bool RequireClientCert { get; init; }

    /// <summary>Optional custom client certificate validation callback.</summary>
    public Func<X509Certificate2?, X509Chain?, SslPolicyErrors, bool>? CustomClientCertificateValidation { get; init; }

    internal X509Certificate2 ResolveServerCertificate()
    {
        if (ServerCertificate is not null)
            return ServerCertificate;
        if (!string.IsNullOrWhiteSpace(CertPem) && !string.IsNullOrWhiteSpace(KeyPem))
        {
            using var ephemeral = X509Certificate2.CreateFromPem(CertPem, KeyPem);
            return X509CertificateLoader.LoadPkcs12(ephemeral.Export(X509ContentType.Pkcs12), null);
        }
        throw new InvalidOperationException("TlsServerOptions requires either ServerCertificate or both CertPem and KeyPem.");
    }

    internal X509Certificate2Collection? ResolveClientCaCertificates()
    {
        if (ClientCaCertificates is not null && ClientCaCertificates.Count > 0)
            return ClientCaCertificates;
        if (!string.IsNullOrWhiteSpace(CaPem))
        {
            var col = new X509Certificate2Collection();
            col.ImportFromPem(CaPem);
            return col;
        }
        return null;
    }
}

/// <summary>TLS / mutual TLS configuration for <see cref="StreamingRpcClient"/>.</summary>
public sealed class TlsClientOptions
{
    /// <summary>Optional custom trusted CA certificates for server verification.</summary>
    public X509Certificate2Collection? CaCertificates { get; init; }

    /// <summary>Optional PEM-encoded CA certificate(s) for server verification.</summary>
    public string? CaPem { get; init; }

    /// <summary>Optional client certificate for mutual TLS (mTLS).</summary>
    public X509Certificate2? ClientCertificate { get; init; }

    /// <summary>Optional PEM-encoded client certificate (used with <see cref="KeyPem"/>).</summary>
    public string? CertPem { get; init; }

    /// <summary>Optional PEM-encoded client private key (used with <see cref="CertPem"/>).</summary>
    public string? KeyPem { get; init; }

    /// <summary>Optional TLS SNI server name override.</summary>
    public string? ServerNameOverride { get; init; }

    /// <summary>When <see langword="true"/>, skips server certificate validation (testing only).</summary>
    public bool InsecureSkipVerify { get; init; }

    internal X509Certificate2? ResolveClientCertificate()
    {
        if (ClientCertificate is not null)
            return ClientCertificate;
        if (!string.IsNullOrWhiteSpace(CertPem) && !string.IsNullOrWhiteSpace(KeyPem))
        {
            using var ephemeral = X509Certificate2.CreateFromPem(CertPem, KeyPem);
            return X509CertificateLoader.LoadPkcs12(ephemeral.Export(X509ContentType.Pkcs12), null);
        }
        return null;
    }

    internal X509Certificate2Collection? ResolveCaCertificates()
    {
        if (CaCertificates is not null && CaCertificates.Count > 0)
            return CaCertificates;
        if (!string.IsNullOrWhiteSpace(CaPem))
        {
            var col = new X509Certificate2Collection();
            col.ImportFromPem(CaPem);
            return col;
        }
        return null;
    }
}

/// <summary>
/// Non-generic server call context interface, allowing <see cref="CallOptions.ParentContext"/>
/// to cascade deadlines and cooperative cancellation across any <see cref="RpcServer{TAuthMeta}"/>.
/// </summary>
public interface IServerCallContext
{
    /// <summary>The invoked SkirRPC method descriptor.</summary>
    IAnyMethod Method { get; }

    /// <summary>Immutable incoming request headers (excluding reserved protocol headers).</summary>
    Headers RequestHeaders { get; }

    /// <summary>Mutable builder for staging outgoing initial response headers.</summary>
    Headers.Builder ResponseHeaders { get; }

    /// <summary>Mutable builder for staging outgoing response trailers.</summary>
    Headers.Builder ResponseTrailers { get; }

    /// <summary>Resolved UTC deadline for this call, or <see langword="null"/> if none was set.</summary>
    DateTimeOffset? Deadline { get; }

    /// <summary>
    /// Cooperative cancellation token triggered when the client cancels, disconnects,
    /// or the call's deadline expires.
    /// </summary>
    CancellationToken CancellationToken { get; }

    /// <summary>Returns <see langword="true"/> if this call has been cancelled or timed out.</summary>
    bool IsCancelled { get; }

    /// <summary>Remote peer IP/port string if available.</summary>
    string? PeerAddress { get; }

    /// <summary>Verified client TLS certificate when mTLS is enabled, or <see langword="null"/>.</summary>
    X509Certificate2? TlsPeerCertificate { get; }

    /// <summary>
    /// Immediately flushes initial HTTP response headers to the client before the first
    /// response message is written.
    /// </summary>
    ValueTask FlushResponseHeadersAsync();
}

/// <summary>
/// Per-call context passed to every <see cref="RpcServer{TAuthMeta}"/> method handler and interceptor.
/// </summary>
public sealed class ServerCallContext<TAuthMeta> : IServerCallContext
{
    private readonly Func<ValueTask> _flushHeaders;

    /// <inheritdoc />
    public IAnyMethod Method { get; }

    /// <summary>Authentication metadata produced by <see cref="RpcServerOptions{TAuthMeta}.AuthExtractor"/>.</summary>
    public TAuthMeta Auth { get; }

    /// <inheritdoc />
    public Headers RequestHeaders { get; }

    /// <inheritdoc />
    public Headers.Builder ResponseHeaders { get; } = new();

    /// <inheritdoc />
    public Headers.Builder ResponseTrailers { get; } = new();

    /// <inheritdoc />
    public DateTimeOffset? Deadline { get; }

    /// <inheritdoc />
    public CancellationToken CancellationToken { get; }

    /// <inheritdoc />
    public bool IsCancelled => CancellationToken.IsCancellationRequested;

    /// <inheritdoc />
    public string? PeerAddress { get; }

    /// <inheritdoc />
    public X509Certificate2? TlsPeerCertificate { get; }

    internal ServerCallContext(
        IAnyMethod method,
        TAuthMeta auth,
        Headers requestHeaders,
        DateTimeOffset? deadline,
        CancellationToken cancellationToken,
        string? peerAddress,
        X509Certificate2? tlsPeerCertificate,
        Func<ValueTask> flushHeaders)
    {
        Method = method;
        Auth = auth;
        RequestHeaders = requestHeaders;
        Deadline = deadline;
        CancellationToken = cancellationToken;
        PeerAddress = peerAddress;
        TlsPeerCertificate = tlsPeerCertificate;
        _flushHeaders = flushHeaders;
    }

    /// <inheritdoc />
    public ValueTask FlushResponseHeadersAsync() => _flushHeaders();
}

/// <summary>Information passed to server error logger and error visibility callbacks.</summary>
public sealed class ServerErrorInfo<TAuthMeta>
{
    /// <summary>The exception thrown during RPC execution.</summary>
    public required Exception Error { get; init; }

    /// <summary>The invoked method descriptor.</summary>
    public required IAnyMethod Method { get; init; }

    /// <summary>The server call context.</summary>
    public required ServerCallContext<TAuthMeta> Context { get; init; }
}

/// <summary>Call descriptor passed into a <see cref="ServerInterceptor{TAuthMeta}"/>.</summary>
public sealed class ServerInterceptCall<TAuthMeta>
{
    /// <summary>The invoked method descriptor.</summary>
    public IAnyMethod Method => Context.Method;

    /// <summary>The server call context.</summary>
    public ServerCallContext<TAuthMeta> Context { get; }

    /// <summary>Incoming request message stream (1 item for unary/response-streaming).</summary>
    public IAsyncEnumerable<object?> Requests { get; }

    internal ServerInterceptCall(ServerCallContext<TAuthMeta> context, IAsyncEnumerable<object?> requests)
    {
        Context = context;
        Requests = requests;
    }
}

/// <summary>
/// Unified server-side interceptor wrapping both unary and streaming RPC handlers.
/// </summary>
public delegate IAsyncEnumerable<object?> ServerInterceptor<TAuthMeta>(
    ServerInterceptCall<TAuthMeta> call,
    Func<IAsyncEnumerable<object?>, IAsyncEnumerable<object?>> next);

/// <summary>
/// Imperative push writer used with <see cref="StreamWriters.UsingStreamWriter{TRequest, TResponse, TAuthMeta}(Func{TRequest, StreamWriter{TResponse}, ServerCallContext{TAuthMeta}, Task})"/>.
/// </summary>
public sealed class StreamWriter<T>
{
    private readonly ChannelWriter<T> _writer;

    internal StreamWriter(ChannelWriter<T> writer)
    {
        _writer = writer;
    }

    /// <summary>Writes one response message to the outgoing stream.</summary>
    public ValueTask WriteAsync(T message, CancellationToken cancellationToken = default) =>
        _writer.WriteAsync(message, cancellationToken);
}

/// <summary>
/// Push-writer adapters turning imperative <see cref="StreamWriter{T}"/> handlers into
/// <see cref="IAsyncEnumerable{T}"/> handlers for <see cref="RpcServer{TAuthMeta}.AddMethod{TRequest, TResponse}(ResponseStreamingMethod{TRequest, TResponse}, Func{TRequest, ServerCallContext{TAuthMeta}, IAsyncEnumerable{TResponse}})"/>.
/// </summary>
public static class StreamWriters
{
    /// <summary>
    /// Adapts a response-streaming push handler <c>(req, writer, ctx) =&gt; Task</c> into a streaming handler.
    /// </summary>
    public static Func<TRequest, ServerCallContext<TAuthMeta>, IAsyncEnumerable<TResponse>> UsingStreamWriter<TRequest, TResponse, TAuthMeta>(
        Func<TRequest, StreamWriter<TResponse>, ServerCallContext<TAuthMeta>, Task> handler)
    {
        ArgumentNullException.ThrowIfNull(handler);
        return (req, ctx) => RunWriterAsync<TResponse>(
            (writer, ct) => handler(req, writer, ctx),
            ctx.CancellationToken);
    }

    /// <summary>
    /// Adapts a bidirectional-streaming push handler <c>(requests, writer, ctx) =&gt; Task</c> into a streaming handler.
    /// </summary>
    public static Func<IAsyncEnumerable<TRequest>, ServerCallContext<TAuthMeta>, IAsyncEnumerable<TResponse>> UsingStreamWriter<TRequest, TResponse, TAuthMeta>(
        Func<IAsyncEnumerable<TRequest>, StreamWriter<TResponse>, ServerCallContext<TAuthMeta>, Task> handler)
    {
        ArgumentNullException.ThrowIfNull(handler);
        return (reqs, ctx) => RunWriterAsync<TResponse>(
            (writer, ct) => handler(reqs, writer, ctx),
            ctx.CancellationToken);
    }

    private static async IAsyncEnumerable<TResponse> RunWriterAsync<TResponse>(
        Func<StreamWriter<TResponse>, CancellationToken, Task> run,
        [EnumeratorCancellation] CancellationToken cancellationToken)
    {
        var channel = Channel.CreateBounded<TResponse>(new BoundedChannelOptions(64)
        {
            SingleReader = true,
            SingleWriter = false,
            FullMode = BoundedChannelFullMode.Wait,
        });
        var writer = new StreamWriter<TResponse>(channel.Writer);

        Task producer = Task.Run(async () =>
        {
            try
            {
                await run(writer, cancellationToken).ConfigureAwait(false);
                channel.Writer.TryComplete();
            }
            catch (Exception ex)
            {
                channel.Writer.TryComplete(ex);
            }
        }, CancellationToken.None);

        try
        {
            await foreach (var item in channel.Reader.ReadAllAsync(cancellationToken).ConfigureAwait(false))
            {
                yield return item;
            }
            await producer.ConfigureAwait(false);
        }
        finally
        {
            channel.Writer.TryComplete();
        }
    }
}

/// <summary>Client-side load-balancing policy for multi-endpoint or <c>dns:///</c> targets.</summary>
public enum LoadBalancingPolicy
{
    /// <summary>Distributes RPCs across healthy endpoints in round-robin order (default).</summary>
    RoundRobin,

    /// <summary>Routes RPCs to the first healthy endpoint, failing over when it becomes unavailable.</summary>
    PickFirst,
}

/// <summary>Custom DNS resolver delegate returning IP address strings for a hostname.</summary>
public delegate Task<IReadOnlyList<string>> DnsResolver(string host, CancellationToken cancellationToken);

/// <summary>
/// Opt-in unary retry policy for <see cref="StreamingRpcClient"/>.
/// Defaults: <see cref="MaxAttempts"/> = 3, <see cref="InitialBackoff"/> = 100ms,
/// <see cref="MaxBackoff"/> = 5s, <see cref="BackoffMultiplier"/> = 2.0,
/// <see cref="Jitter"/> = 0.2, <see cref="RetryableCodes"/> = <c>[RpcErrorCode.Unavailable]</c>.
/// </summary>
public sealed class RetryPolicy
{
    /// <summary>Maximum total attempts (including the initial attempt). Defaults to 3.</summary>
    public int MaxAttempts { get; init; } = 3;

    /// <summary>Initial backoff delay before the first retry. Defaults to 100ms.</summary>
    public TimeSpan InitialBackoff { get; init; } = TimeSpan.FromMilliseconds(100);

    /// <summary>Maximum backoff delay between retries. Defaults to 5s.</summary>
    public TimeSpan MaxBackoff { get; init; } = TimeSpan.FromSeconds(5);

    /// <summary>Exponential backoff multiplier. Defaults to 2.0.</summary>
    public double BackoffMultiplier { get; init; } = 2.0;

    /// <summary>Random jitter fraction (+/-). Defaults to 0.2 (+/-20%).</summary>
    public double Jitter { get; init; } = 0.2;

    /// <summary>Error codes eligible for retry. Defaults to <c>[RpcErrorCode.Unavailable]</c>.</summary>
    public IReadOnlySet<RpcErrorCode> RetryableCodes { get; init; } =
        new HashSet<RpcErrorCode> { RpcErrorCode.Unavailable };
}

/// <summary>Per-call options for <see cref="StreamingRpcClient"/>.</summary>
public sealed class CallOptions
{
    /// <summary>Per-call HTTP headers overriding matching keys from <see cref="StreamingRpcClientOptions.DefaultHeaders"/>.</summary>
    public Headers? Headers { get; init; }

    /// <summary>Relative timeout for this call.</summary>
    public TimeSpan? Timeout { get; init; }

    /// <summary>Absolute UTC deadline for this call.</summary>
    public DateTimeOffset? Deadline { get; init; }

    /// <summary>
    /// Optional parent server call context. Automatically propagates
    /// <c>min(callDeadline, parentContext.Deadline)</c> and links <c>parentContext.CancellationToken</c>
    /// so downstream RPCs cancel immediately when the upstream call cancels or times out.
    /// </summary>
    public IServerCallContext? ParentContext { get; init; }

    /// <summary>
    /// Outbound message compression codec override for this call (<c>"identity"</c>, <c>"gzip"</c>,
    /// <c>"deflate"</c>, <c>"br"</c>, or a registered custom codec).
    /// </summary>
    public string? RequestCompression { get; init; }

    /// <summary>
    /// When <see langword="true"/>, waits with exponential backoff if the target is temporarily
    /// unreachable until it connects, the call deadline expires, or cancellation is requested.
    /// </summary>
    public bool? WaitForReady { get; init; }

    /// <summary>Per-call unary retry policy override.</summary>
    public RetryPolicy? RetryPolicy { get; init; }

    /// <summary>Optional callback invoked when initial response headers arrive.</summary>
    public Action<Headers>? OnHeaders { get; init; }

    /// <summary>Optional callback invoked when trailing response headers arrive.</summary>
    public Action<Headers>? OnTrailers { get; init; }

    /// <summary>Cancellation token for this call.</summary>
    public CancellationToken CancellationToken { get; init; }
}

/// <summary>Immutable call metadata passed into a <see cref="ClientInterceptor"/>.</summary>
public sealed class ClientInterceptCall
{
    /// <summary>The invoked method descriptor.</summary>
    public IAnyMethod Method { get; }

    /// <summary>Immutable outgoing request headers.</summary>
    public Headers Headers { get; }

    /// <summary>Effective call options.</summary>
    public CallOptions Options { get; }

    internal ClientInterceptCall(IAnyMethod method, Headers headers, CallOptions options)
    {
        Method = method;
        Headers = headers;
        Options = options;
    }

    /// <summary>Returns a new <see cref="ClientInterceptCall"/> with header <paramref name="name"/> set to <paramref name="value"/>.</summary>
    public ClientInterceptCall WithHeader(string name, string value) =>
        new(Method, Headers.WithSet(name, value), Options);

    /// <summary>Returns a new <see cref="ClientInterceptCall"/> with headers replaced by <paramref name="headers"/>.</summary>
    public ClientInterceptCall WithHeaders(Headers headers) =>
        new(Method, headers ?? Headers.Empty, Options);
}

/// <summary>Unified client-side interceptor wrapping both unary and streaming RPCs.</summary>
public delegate IAsyncEnumerable<object?> ClientInterceptor(
    ClientInterceptCall call,
    IAsyncEnumerable<object?> requests,
    Func<ClientInterceptCall, IAsyncEnumerable<object?>, IAsyncEnumerable<object?>> next);

/// <summary>
/// Handle returned by <see cref="StreamingRpcClient.InvokeRemoteAsync{TRequest, TResponse}(ResponseStreamingMethod{TRequest, TResponse}, TRequest, CallOptions?, CancellationToken)"/>
/// for consuming server-streaming responses with access to headers, trailers, and explicit cancellation.
/// </summary>
public sealed class ServerStreamingCall<TResponse> : IAsyncEnumerable<TResponse>, IAsyncDisposable, IDisposable
{
    private readonly IAsyncEnumerable<TResponse> _responses;
    private readonly Action _cancel;

    /// <summary>Task that completes with initial response headers once received.</summary>
    public Task<Headers> HeadersAsync { get; }

    /// <summary>Task that completes with trailing headers when the stream finishes.</summary>
    public Task<Headers> TrailersAsync { get; }

    internal ServerStreamingCall(
        IAsyncEnumerable<TResponse> responses,
        Task<Headers> headersTask,
        Task<Headers> trailersTask,
        Action cancel)
    {
        _responses = responses;
        HeadersAsync = headersTask;
        TrailersAsync = trailersTask;
        _cancel = cancel;
    }

    /// <summary>Cancels the underlying HTTP/2 stream (<c>RST_STREAM(CANCEL)</c>).</summary>
    public void Cancel() => _cancel();

    /// <inheritdoc />
    public async IAsyncEnumerator<TResponse> GetAsyncEnumerator(CancellationToken cancellationToken = default)
    {
        await using var enumerator = _responses.GetAsyncEnumerator(cancellationToken);
        bool completedNormally = false;
        try
        {
            while (await enumerator.MoveNextAsync().ConfigureAwait(false))
            {
                yield return enumerator.Current;
            }
            completedNormally = true;
        }
        finally
        {
            if (!completedNormally)
                _cancel();
        }
    }

    /// <inheritdoc />
    public void Dispose() => _cancel();

    /// <inheritdoc />
    public ValueTask DisposeAsync()
    {
        _cancel();
        return ValueTask.CompletedTask;
    }
}

/// <summary>
/// Imperative push handle returned by
/// <see cref="StreamingRpcClient.OpenStreamAsync{TRequest, TResponse}(RequestStreamingMethod{TRequest, TResponse}, CallOptions?, CancellationToken)"/>.
/// </summary>
public sealed class ClientWritableCall<TRequest, TResponse> : IAsyncDisposable, IDisposable
{
    private readonly ChannelWriter<TRequest> _writer;
    private readonly Action _cancel;

    /// <summary>Task that completes with the server's single response once all requests are processed.</summary>
    public Task<TResponse> ResponseAsync { get; }

    /// <summary>Task that completes with initial response headers once received.</summary>
    public Task<Headers> HeadersAsync { get; }

    /// <summary>Task that completes with trailing headers when the call finishes.</summary>
    public Task<Headers> TrailersAsync { get; }

    internal ClientWritableCall(
        ChannelWriter<TRequest> writer,
        Task<TResponse> responseTask,
        Task<Headers> headersTask,
        Task<Headers> trailersTask,
        Action cancel)
    {
        _writer = writer;
        ResponseAsync = responseTask;
        HeadersAsync = headersTask;
        TrailersAsync = trailersTask;
        _cancel = cancel;
    }

    /// <summary>Writes one request message into the outgoing stream.</summary>
    public ValueTask WriteAsync(TRequest request, CancellationToken cancellationToken = default) =>
        _writer.WriteAsync(request, cancellationToken);

    /// <summary>Signals half-close of the outgoing request stream.</summary>
    public void End() => _writer.TryComplete();

    /// <summary>Cancels the underlying HTTP/2 stream (<c>RST_STREAM(CANCEL)</c>).</summary>
    public void Cancel()
    {
        _writer.TryComplete();
        _cancel();
    }

    /// <inheritdoc />
    public void Dispose() => _writer.TryComplete();

    /// <inheritdoc />
    public ValueTask DisposeAsync()
    {
        _writer.TryComplete();
        return ValueTask.CompletedTask;
    }
}

/// <summary>
/// Full-duplex handle returned by
/// <see cref="StreamingRpcClient.OpenStreamAsync{TRequest, TResponse}(BidiStreamingMethod{TRequest, TResponse}, CallOptions?, CancellationToken)"/>.
/// </summary>
public sealed class BidiDuplexCall<TRequest, TResponse> : IAsyncEnumerable<TResponse>, IAsyncDisposable, IDisposable
{
    private readonly ChannelWriter<TRequest> _writer;
    private readonly IAsyncEnumerable<TResponse> _responses;
    private readonly Action _cancel;

    /// <summary>Task that completes with initial response headers once received.</summary>
    public Task<Headers> HeadersAsync { get; }

    /// <summary>Task that completes with trailing headers when the stream finishes.</summary>
    public Task<Headers> TrailersAsync { get; }

    internal BidiDuplexCall(
        ChannelWriter<TRequest> writer,
        IAsyncEnumerable<TResponse> responses,
        Task<Headers> headersTask,
        Task<Headers> trailersTask,
        Action cancel)
    {
        _writer = writer;
        _responses = responses;
        HeadersAsync = headersTask;
        TrailersAsync = trailersTask;
        _cancel = cancel;
    }

    /// <summary>Writes one request message into the outgoing stream.</summary>
    public ValueTask WriteAsync(TRequest request, CancellationToken cancellationToken = default) =>
        _writer.WriteAsync(request, cancellationToken);

    /// <summary>Signals half-close of the outgoing request stream while continuing to read responses.</summary>
    public void End() => _writer.TryComplete();

    /// <summary>Cancels the underlying HTTP/2 stream (<c>RST_STREAM(CANCEL)</c>).</summary>
    public void Cancel()
    {
        _writer.TryComplete();
        _cancel();
    }

    /// <inheritdoc />
    public async IAsyncEnumerator<TResponse> GetAsyncEnumerator(CancellationToken cancellationToken = default)
    {
        await using var enumerator = _responses.GetAsyncEnumerator(cancellationToken);
        bool completedNormally = false;
        try
        {
            while (await enumerator.MoveNextAsync().ConfigureAwait(false))
            {
                yield return enumerator.Current;
            }
            completedNormally = true;
        }
        finally
        {
            if (!completedNormally)
                Cancel();
        }
    }

    /// <inheritdoc />
    public void Dispose() => Cancel();

    /// <inheritdoc />
    public ValueTask DisposeAsync()
    {
        Cancel();
        return ValueTask.CompletedTask;
    }
}
