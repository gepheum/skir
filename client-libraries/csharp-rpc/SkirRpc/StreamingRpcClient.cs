using System.Net;
using System.Net.Http.Headers;
using System.Net.Security;
using System.Runtime.CompilerServices;
using System.Security.Cryptography.X509Certificates;
using System.Threading.Channels;
using SkirClient;

namespace SkirRpc;

/// <summary>Configuration options for <see cref="StreamingRpcClient"/>.</summary>
public sealed class StreamingRpcClientOptions
{
    /// <summary>Default HTTP headers sent on every outgoing RPC.</summary>
    public Headers DefaultHeaders { get; init; } = Headers.Empty;

    /// <summary>Default per-call timeout if not overridden in <see cref="CallOptions"/>.</summary>
    public TimeSpan? DefaultTimeout { get; init; }

    /// <summary>
    /// Outbound message compression codec (<c>"identity"</c>, <c>"gzip"</c>, <c>"deflate"</c>,
    /// <c>"br"</c>, or a registered custom codec). Defaults to <c>"identity"</c>.
    /// </summary>
    public string RequestCompression { get; init; } = "identity";

    /// <summary>Minimum uncompressed payload size in bytes before applying compression. Defaults to 256.</summary>
    public int MinCompressionBytes { get; init; } = WireProtocol.DefaultMinCompressionBytes;

    /// <summary>Maximum inbound uncompressed message size in bytes. Defaults to 4 MiB.</summary>
    public int MaxReceiveMessageBytes { get; init; } = WireProtocol.DefaultMaxMessageBytes;

    /// <summary>Maximum outbound uncompressed message size in bytes. Defaults to 4 MiB.</summary>
    public int MaxSendMessageBytes { get; init; } = WireProtocol.DefaultMaxMessageBytes;

    /// <summary>Optional custom compression codecs to register alongside <c>gzip</c>, <c>deflate</c>, and <c>br</c>.</summary>
    public IReadOnlyList<ICompressionCodec>? CompressionCodecs { get; init; }

    /// <summary>Whether to keep unrecognized values when deserializing responses. Defaults to <see langword="true"/>.</summary>
    public bool KeepUnrecognizedValues { get; init; } = true;

    /// <summary>Client-side load balancing policy across multiple endpoints. Defaults to <see cref="LoadBalancingPolicy.RoundRobin"/>.</summary>
    public LoadBalancingPolicy LoadBalancingPolicy { get; init; } = LoadBalancingPolicy.RoundRobin;

    /// <summary>Optional custom DNS resolver for <c>dns:///</c> and <c>dns+https:///</c> targets.</summary>
    public DnsResolver? DnsResolver { get; init; }

    /// <summary>Periodic background DNS re-resolution interval. Defaults to 30 seconds.</summary>
    public TimeSpan DnsRefreshInterval { get; init; } = TimeSpan.FromSeconds(30);

    /// <summary>
    /// When <see langword="true"/>, waits with exponential backoff if the target is temporarily
    /// unreachable until it connects, the call deadline expires, or cancellation is requested.
    /// </summary>
    public bool WaitForReady { get; init; }

    /// <summary>Optional HTTP/2 <c>PING</c> keepalive interval (disabled when <see langword="null"/>).</summary>
    public TimeSpan? KeepaliveInterval { get; init; }

    /// <summary>HTTP/2 <c>PING</c> keepalive timeout. Defaults to 5 seconds.</summary>
    public TimeSpan KeepaliveTimeout { get; init; } = TimeSpan.FromSeconds(5);

    /// <summary>Optional opt-in retry policy for unary RPCs. Defaults to <see langword="null"/> (no retries).</summary>
    public RetryPolicy? RetryPolicy { get; init; }

    /// <summary>Optional TLS / mutual TLS client configuration.</summary>
    public TlsClientOptions? Tls { get; init; }
}

/// <summary>
/// Full-duplex multiplexed HTTP/2 (<c>h2</c> TLS &amp; cleartext <c>h2c</c>) SkirRPC client.
/// <para>
/// Supports all 4 RPC modes (unary, response-streaming, request-streaming, bidirectional-streaming),
/// HTTP/2 connection pooling &amp; session scaling, <c>dns:///</c> &amp; <c>dns+https:///</c> dynamic
/// load balancing (<see cref="LoadBalancingPolicy.RoundRobin"/> and <see cref="LoadBalancingPolicy.PickFirst"/>),
/// <c>WaitForReady</c>, HTTP/2 <c>PING</c> keepalives, unary retries, per-message compression
/// (<c>gzip</c>, <c>deflate</c>, <c>br</c>, custom codecs), TLS/mTLS, interceptors, cascading
/// <see cref="CallOptions.ParentContext"/> deadlines/cancellation, and built-in health checking.
/// </para>
/// </summary>
public sealed class StreamingRpcClient : IDisposable, IAsyncDisposable
{
    private readonly StreamingRpcClientOptions _options;
    private readonly CompressionRegistry _compressionRegistry;
    private readonly List<ClientInterceptor> _interceptors = [];
    private readonly Lock _poolLock = new();
    private readonly Dictionary<string, EndpointSession> _sessions = new(StringComparer.Ordinal);
    private List<EndpointSession> _activeEndpoints = [];
    private int _roundRobinIndex;

    private readonly DnsTarget? _dnsTarget;
    private readonly CancellationTokenSource _disposeCts = new();
    private readonly Task? _dnsRefreshTask;
    private volatile bool _disposed;

    /// <summary>
    /// Creates a new <see cref="StreamingRpcClient"/> targeting a single URL or DNS target
    /// (<c>http://...</c>, <c>https://...</c>, <c>dns:///host:port/path</c>, or <c>dns+https:///host:port/path</c>).
    /// </summary>
    public StreamingRpcClient(string target, StreamingRpcClientOptions? options = null)
        : this([target], options)
    {
    }

    /// <summary>
    /// Creates a new <see cref="StreamingRpcClient"/> load-balancing across one or more static endpoints
    /// (or a single <c>dns:///</c> / <c>dns+https:///</c> target).
    /// </summary>
    public StreamingRpcClient(IReadOnlyList<string> targets, StreamingRpcClientOptions? options = null)
    {
        ArgumentNullException.ThrowIfNull(targets);
        if (targets.Count == 0)
            throw new ArgumentException("At least one target URL is required.", nameof(targets));

        _options = options ?? new StreamingRpcClientOptions();
        _compressionRegistry = new CompressionRegistry(_options.CompressionCodecs);

        if (targets.Count == 1 && TryParseDnsTarget(targets[0], out DnsTarget? dns))
        {
            _dnsTarget = dns;
            if (_options.DnsRefreshInterval > TimeSpan.Zero)
            {
                _dnsRefreshTask = Task.Run(DnsRefreshLoopAsync, CancellationToken.None);
            }
        }
        else
        {
            var initial = new List<EndpointSession>(targets.Count);
            foreach (string raw in targets)
            {
                EndpointSession session = CreateStaticEndpointSession(raw);
                _sessions[session.Key] = session;
                initial.Add(session);
            }
            _activeEndpoints = initial;
        }
    }

    /// <summary>Appends a client-side interceptor invoked around every outgoing RPC.</summary>
    public StreamingRpcClient Use(ClientInterceptor interceptor)
    {
        ArgumentNullException.ThrowIfNull(interceptor);
        _interceptors.Add(interceptor);
        return this;
    }

    /// <summary>
    /// Pre-warms DNS resolution (if using <c>dns:///</c>) and verifies connectivity to at least one endpoint.
    /// </summary>
    public async Task ConnectAsync(CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (_dnsTarget is not null)
        {
            await RefreshDnsAsync(cancellationToken).ConfigureAwait(false);
        }
        EndpointSession? endpoint = PickEndpoint();
        if (endpoint is null)
            throw new RpcException(RpcErrorCode.Unavailable, "No endpoints resolved for target.");
    }

    /// <summary>Invokes a unary RPC method (with optional <see cref="RetryPolicy"/> support).</summary>
    public async Task<TResponse> InvokeRemoteAsync<TRequest, TResponse>(
        Method<TRequest, TResponse> method,
        TRequest request,
        CallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(method);
        options ??= new CallOptions();

        RetryPolicy? policy = options.RetryPolicy ?? _options.RetryPolicy;
        int maxAttempts = policy is not null ? Math.Max(1, policy.MaxAttempts) : 1;

        DateTimeOffset? overallDeadline = ResolveDeadline(options);
        TimeSpan currentBackoff = policy?.InitialBackoff ?? TimeSpan.FromMilliseconds(100);

        for (int attempt = 1; attempt <= maxAttempts; attempt++)
        {
            try
            {
                var (responses, _, _, cancel) = StartCallInternal(
                    method,
                    SingleObjectAsync(request),
                    options,
                    overallDeadline,
                    cancellationToken);
                try
                {
                    await using var e = responses.GetAsyncEnumerator(cancellationToken);
                    if (!await e.MoveNextAsync().ConfigureAwait(false))
                    {
                        throw new RpcException(
                            RpcErrorCode.Internal,
                            $"Server closed stream without sending a response for unary method '{method.Name}'");
                    }
                    TResponse result = (TResponse)e.Current!;
                    // Drain EOS frame so trailers/errors are observed.
                    while (await e.MoveNextAsync().ConfigureAwait(false)) { }
                    return result;
                }
                catch
                {
                    cancel();
                    throw;
                }
            }
            catch (RpcException ex) when (
                attempt < maxAttempts &&
                policy is not null &&
                policy.RetryableCodes.Contains(ex.Code) &&
                !cancellationToken.IsCancellationRequested &&
                !(options.ParentContext?.IsCancelled ?? false))
            {
                TimeSpan delay = ApplyJitter(currentBackoff, policy.Jitter);
                if (overallDeadline.HasValue)
                {
                    TimeSpan remaining = overallDeadline.Value - DateTimeOffset.UtcNow;
                    if (remaining <= TimeSpan.Zero)
                        throw new RpcException(RpcErrorCode.DeadlineExceeded, $"Deadline exceeded retrying '{method.Name}'", innerException: ex);
                    if (delay > remaining)
                        delay = remaining;
                }
                await Task.Delay(delay, cancellationToken).ConfigureAwait(false);
                double nextMs = Math.Min(policy.MaxBackoff.TotalMilliseconds, currentBackoff.TotalMilliseconds * policy.BackoffMultiplier);
                currentBackoff = TimeSpan.FromMilliseconds(nextMs);
            }
        }

        throw new RpcException(RpcErrorCode.Internal, $"Unexpected retry termination for '{method.Name}'");
    }

    /// <summary>Invokes a server-streaming (response-streaming) RPC method.</summary>
    public ServerStreamingCall<TResponse> InvokeRemoteAsync<TRequest, TResponse>(
        ResponseStreamingMethod<TRequest, TResponse> method,
        TRequest request,
        CallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(method);
        options ??= new CallOptions();

        var (responses, headersTask, trailersTask, cancel) = StartCallInternal(
            method,
            SingleObjectAsync(request),
            options,
            ResolveDeadline(options),
            cancellationToken);

        return new ServerStreamingCall<TResponse>(CastAsync<TResponse>(responses), headersTask, trailersTask, cancel);
    }

    /// <summary>Invokes a client-streaming (request-streaming) RPC method from an <see cref="IEnumerable{T}"/>.</summary>
    public Task<TResponse> InvokeRemoteAsync<TRequest, TResponse>(
        RequestStreamingMethod<TRequest, TResponse> method,
        IEnumerable<TRequest> requests,
        CallOptions? options = null,
        CancellationToken cancellationToken = default) =>
        InvokeRemoteAsync(method, ToAsyncEnumerable(requests), options, cancellationToken);

    /// <summary>Invokes a client-streaming (request-streaming) RPC method from an <see cref="IAsyncEnumerable{T}"/>.</summary>
    public async Task<TResponse> InvokeRemoteAsync<TRequest, TResponse>(
        RequestStreamingMethod<TRequest, TResponse> method,
        IAsyncEnumerable<TRequest> requests,
        CallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(method);
        ArgumentNullException.ThrowIfNull(requests);
        options ??= new CallOptions();

        var (responses, _, _, cancel) = StartCallInternal(
            method,
            BoxAsync(requests),
            options,
            ResolveDeadline(options),
            cancellationToken);

        try
        {
            await using var e = responses.GetAsyncEnumerator(cancellationToken);
            if (!await e.MoveNextAsync().ConfigureAwait(false))
            {
                throw new RpcException(
                    RpcErrorCode.Internal,
                    $"Server closed stream without sending a response for '{method.Name}'");
            }
            TResponse result = (TResponse)e.Current!;
            while (await e.MoveNextAsync().ConfigureAwait(false)) { }
            return result;
        }
        catch
        {
            cancel();
            throw;
        }
    }

    /// <summary>Invokes a bidirectional-streaming RPC method from an <see cref="IAsyncEnumerable{T}"/>.</summary>
    public ServerStreamingCall<TResponse> InvokeRemoteAsync<TRequest, TResponse>(
        BidiStreamingMethod<TRequest, TResponse> method,
        IAsyncEnumerable<TRequest> requests,
        CallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(method);
        ArgumentNullException.ThrowIfNull(requests);
        options ??= new CallOptions();

        var (responses, headersTask, trailersTask, cancel) = StartCallInternal(
            method,
            BoxAsync(requests),
            options,
            ResolveDeadline(options),
            cancellationToken);

        return new ServerStreamingCall<TResponse>(CastAsync<TResponse>(responses), headersTask, trailersTask, cancel);
    }

    /// <summary>Opens an imperative push-based client-streaming call.</summary>
    public ClientWritableCall<TRequest, TResponse> OpenStreamAsync<TRequest, TResponse>(
        RequestStreamingMethod<TRequest, TResponse> method,
        CallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(method);
        options ??= new CallOptions();

        var channel = Channel.CreateUnbounded<TRequest>(new UnboundedChannelOptions { SingleReader = true });
        var (responses, headersTask, trailersTask, cancel) = StartCallInternal(
            method,
            BoxAsync(channel.Reader.ReadAllAsync(CancellationToken.None)),
            options,
            ResolveDeadline(options),
            cancellationToken);

        Task<TResponse> responseTask = Task.Run(async () =>
        {
            await using var e = responses.GetAsyncEnumerator(cancellationToken);
            if (!await e.MoveNextAsync().ConfigureAwait(false))
                throw new RpcException(RpcErrorCode.Internal, $"Missing response for '{method.Name}'");
            TResponse res = (TResponse)e.Current!;
            while (await e.MoveNextAsync().ConfigureAwait(false)) { }
            return res;
        }, CancellationToken.None);

        return new ClientWritableCall<TRequest, TResponse>(channel.Writer, responseTask, headersTask, trailersTask, cancel);
    }

    /// <summary>Opens an imperative full-duplex bidirectional-streaming call.</summary>
    public BidiDuplexCall<TRequest, TResponse> OpenStreamAsync<TRequest, TResponse>(
        BidiStreamingMethod<TRequest, TResponse> method,
        CallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(method);
        options ??= new CallOptions();

        var channel = Channel.CreateUnbounded<TRequest>(new UnboundedChannelOptions { SingleReader = true });
        var (responses, headersTask, trailersTask, cancel) = StartCallInternal(
            method,
            BoxAsync(channel.Reader.ReadAllAsync(CancellationToken.None)),
            options,
            ResolveDeadline(options),
            cancellationToken);

        return new BidiDuplexCall<TRequest, TResponse>(
            channel.Writer,
            CastAsync<TResponse>(responses),
            headersTask,
            trailersTask,
            cancel);
    }

    /// <summary>Checks the serving health status of <paramref name="service"/> (or <c>""</c> for overall server health).</summary>
    public async Task<ServingStatus> CheckHealthAsync(
        string service = "",
        CallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        string raw = await InvokeRemoteAsync(HealthMethods.HealthCheckMethod, service, options, cancellationToken).ConfigureAwait(false);
        return ServingStatusExtensions.Parse(raw);
    }

    /// <summary>Streams real-time health status updates for <paramref name="service"/> (or <c>""</c> for overall server health).</summary>
    public async IAsyncEnumerable<ServingStatus> WatchHealthAsync(
        string service = "",
        CallOptions? options = null,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        await using var call = InvokeRemoteAsync(HealthMethods.HealthWatchMethod, service, options, cancellationToken);
        await foreach (string raw in call.WithCancellation(cancellationToken).ConfigureAwait(false))
        {
            yield return ServingStatusExtensions.Parse(raw);
        }
    }

    /// <summary>Closes all pooled HTTP/2 connections and stops background DNS refresh.</summary>
    public async Task CloseAsync()
    {
        if (_disposed)
            return;
        _disposed = true;

        try { _disposeCts.Cancel(); } catch { /* ignore */ }
        if (_dnsRefreshTask is not null)
        {
            try { await _dnsRefreshTask.ConfigureAwait(false); } catch { /* ignore */ }
        }

        List<EndpointSession> toDispose;
        lock (_poolLock)
        {
            toDispose = [.. _sessions.Values];
            _sessions.Clear();
            _activeEndpoints = [];
        }

        foreach (var session in toDispose)
            session.Dispose();

        _disposeCts.Dispose();
    }

    /// <inheritdoc />
    public void Dispose()
    {
        CloseAsync().GetAwaiter().GetResult();
    }

    /// <inheritdoc />
    public async ValueTask DisposeAsync()
    {
        await CloseAsync().ConfigureAwait(false);
    }

    private (
        IAsyncEnumerable<object?> Responses,
        Task<Headers> HeadersTask,
        Task<Headers> TrailersTask,
        Action Cancel) StartCallInternal<TRequest, TResponse>(
        IAnyMethod<TRequest, TResponse> method,
        IAsyncEnumerable<object?> requests,
        CallOptions options,
        DateTimeOffset? deadline,
        CancellationToken externalCt)
    {
        var headersTcs = new TaskCompletionSource<Headers>(TaskCreationOptions.RunContinuationsAsynchronously);
        var trailersTcs = new TaskCompletionSource<Headers>(TaskCreationOptions.RunContinuationsAsynchronously);

        var callCts = new CancellationTokenSource();
        var registrations = new List<CancellationTokenRegistration>();

        if (externalCt.CanBeCanceled)
            registrations.Add(externalCt.Register(() => callCts.Cancel()));
        if (options.CancellationToken.CanBeCanceled)
            registrations.Add(options.CancellationToken.Register(() => callCts.Cancel()));
        if (options.ParentContext is not null && options.ParentContext.CancellationToken.CanBeCanceled)
            registrations.Add(options.ParentContext.CancellationToken.Register(() => callCts.Cancel()));

        CancellationTokenSource? deadlineCts = null;
        bool deadlineExpired = false;
        if (deadline.HasValue)
        {
            TimeSpan remaining = deadline.Value - DateTimeOffset.UtcNow;
            if (remaining <= TimeSpan.Zero)
            {
                deadlineExpired = true;
                callCts.Cancel();
            }
            else
            {
                deadlineCts = new CancellationTokenSource(remaining);
                registrations.Add(deadlineCts.Token.Register(() =>
                {
                    deadlineExpired = true;
                    callCts.Cancel();
                }));
            }
        }

        void CancelCall()
        {
            try { callCts.Cancel(); } catch { /* ignore */ }
        }

        Headers initialHeaders = _options.DefaultHeaders.OverriddenWith(options.Headers);
        var interceptCall = new ClientInterceptCall(method, initialHeaders, options);

        Func<ClientInterceptCall, IAsyncEnumerable<object?>, IAsyncEnumerable<object?>> pipeline =
            (finalCall, finalReqs) => ExecuteTransportAsync(
                method,
                finalCall,
                finalReqs,
                deadline,
                callCts,
                () => deadlineExpired,
                headersTcs,
                trailersTcs,
                registrations,
                deadlineCts);

        for (int i = _interceptors.Count - 1; i >= 0; i--)
        {
            var interceptor = _interceptors[i];
            var next = pipeline;
            pipeline = (c, reqs) => interceptor(c, reqs, next);
        }

        IAsyncEnumerable<object?> stream = pipeline(interceptCall, requests);
        return (stream, headersTcs.Task, trailersTcs.Task, CancelCall);
    }

    private async IAsyncEnumerable<object?> ExecuteTransportAsync<TRequest, TResponse>(
        IAnyMethod<TRequest, TResponse> method,
        ClientInterceptCall call,
        IAsyncEnumerable<object?> requests,
        DateTimeOffset? deadline,
        CancellationTokenSource callCts,
        Func<bool> isDeadlineExpired,
        TaskCompletionSource<Headers> headersTcs,
        TaskCompletionSource<Headers> trailersTcs,
        List<CancellationTokenRegistration> registrations,
        CancellationTokenSource? deadlineCts,
        [EnumeratorCancellation] CancellationToken enumCt = default)
    {
        using var enumReg = enumCt.CanBeCanceled ? enumCt.Register(() => callCts.Cancel()) : default;

        try
        {
            if (callCts.IsCancellationRequested)
            {
                if (isDeadlineExpired())
                    throw new RpcException(RpcErrorCode.DeadlineExceeded, $"Deadline exceeded before calling '{method.Name}'");
                throw new RpcException(RpcErrorCode.Cancelled, $"Call to '{method.Name}' cancelled before start");
            }

            string reqCodecName = call.Options.RequestCompression ?? _options.RequestCompression;
            ICompressionCodec reqCodec = _compressionRegistry.Get(reqCodecName)
                ?? throw new RpcException(RpcErrorCode.InvalidArgument, $"Unknown request compression codec: '{reqCodecName}'");

            bool waitForReady = call.Options.WaitForReady ?? _options.WaitForReady;
            HttpResponseMessage httpResponse = await SendWithWaitForReadyAsync(
                method,
                call,
                requests,
                reqCodec,
                deadline,
                waitForReady,
                callCts.Token,
                isDeadlineExpired).ConfigureAwait(false);

            using (httpResponse)
            {
                Headers responseHeaders = ExtractResponseHeaders(httpResponse);
                headersTcs.TrySetResult(responseHeaders);
                call.Options.OnHeaders?.Invoke(responseHeaders);

                int statusCode = (int)httpResponse.StatusCode;
                string? contentType = httpResponse.Content.Headers.ContentType?.ToString();

                if (statusCode != 200 || !WireProtocol.IsFramedContentType(contentType))
                {
                    string bodyText = string.Empty;
                    try { bodyText = await httpResponse.Content.ReadAsStringAsync(callCts.Token).ConfigureAwait(false); }
                    catch { /* ignore */ }
                    trailersTcs.TrySetResult(Headers.Empty);
                    throw DecodeNonFramedError(httpResponse, responseHeaders, bodyText);
                }

                string? respEncoding = GetHeaderFirst(httpResponse, "skir-encoding");
                ICompressionCodec respCodec = _compressionRegistry.Get(respEncoding)
                    ?? throw new RpcException(RpcErrorCode.Internal, $"Unsupported response skir-encoding: '{respEncoding}'", headers: responseHeaders);

                var decoder = new FrameDecoder(_options.MaxReceiveMessageBytes, respCodec);
                await using Stream respStream = await httpResponse.Content.ReadAsStreamAsync(callCts.Token).ConfigureAwait(false);
                byte[] buf = new byte[16384];
                EndStreamEnvelope? eos = null;

                while (true)
                {
                    int read;
                    try
                    {
                        read = await respStream.ReadAsync(buf, callCts.Token).ConfigureAwait(false);
                    }
                    catch (OperationCanceledException ex)
                    {
                        if (isDeadlineExpired())
                            throw new RpcException(RpcErrorCode.DeadlineExceeded, $"Deadline exceeded calling '{method.Name}'", headers: responseHeaders, innerException: ex);
                        throw new RpcException(RpcErrorCode.Cancelled, $"Call to '{method.Name}' cancelled", headers: responseHeaders, innerException: ex);
                    }
                    catch (Exception ex) when (ex is not RpcException)
                    {
                        throw new RpcException(RpcErrorCode.Unavailable, $"Stream error reading response for '{method.Name}': {ex.Message}", headers: responseHeaders, innerException: ex);
                    }

                    if (read == 0)
                        break;

                    var frames = decoder.Push(buf.AsSpan(0, read));
                    foreach (var frame in frames)
                    {
                        if (frame.IsEndStream)
                        {
                            eos = frame.EndStream;
                        }
                        else
                        {
                            TResponse decoded = WireProtocol.DeserializeMessage(
                                method.ResponseSerializer,
                                frame.MessagePayload!,
                                _options.KeepUnrecognizedValues);
                            yield return decoded;
                        }
                    }
                }

                decoder.Finish();

                if (eos is null)
                {
                    trailersTcs.TrySetResult(Headers.Empty);
                    throw new RpcException(
                        RpcErrorCode.Internal,
                        $"Server closed stream without sending SkirRPC end-of-stream frame for '{method.Name}'",
                        headers: responseHeaders);
                }

                trailersTcs.TrySetResult(eos.Trailers);
                call.Options.OnTrailers?.Invoke(eos.Trailers);

                if (!eos.IsOk)
                {
                    throw new RpcException(
                        eos.Code!.Value,
                        eos.Message ?? eos.Code.Value.ToCanonicalName(),
                        headers: eos.Trailers,
                        details: eos.Details);
                }
            }
        }
        finally
        {
            headersTcs.TrySetResult(Headers.Empty);
            trailersTcs.TrySetResult(Headers.Empty);
            foreach (var reg in registrations)
                reg.Dispose();
            deadlineCts?.Dispose();
            callCts.Dispose();
        }
    }

    private async Task<HttpResponseMessage> SendWithWaitForReadyAsync<TRequest, TResponse>(
        IAnyMethod<TRequest, TResponse> method,
        ClientInterceptCall call,
        IAsyncEnumerable<object?> requests,
        ICompressionCodec reqCodec,
        DateTimeOffset? deadline,
        bool waitForReady,
        CancellationToken callCt,
        Func<bool> isDeadlineExpired)
    {
        TimeSpan backoff = TimeSpan.FromMilliseconds(50);

        while (true)
        {
            if (_dnsTarget is not null && _activeEndpoints.Count == 0)
            {
                try { await RefreshDnsAsync(callCt).ConfigureAwait(false); }
                catch when (waitForReady) { /* retry below */ }
            }

            EndpointSession? endpoint = PickEndpoint();
            if (endpoint is null)
            {
                if (!waitForReady)
                    throw new RpcException(RpcErrorCode.Unavailable, $"No endpoints available for '{method.Name}'");
                await DelayWaitForReadyAsync(backoff, deadline, callCt, isDeadlineExpired, method.Name).ConfigureAwait(false);
                backoff = TimeSpan.FromMilliseconds(Math.Min(1000, backoff.TotalMilliseconds * 2));
                continue;
            }

            string path = $"{endpoint.BasePath}/{Uri.EscapeDataString(method.Name)}:{method.Number}";
            var uriBuilder = new UriBuilder(endpoint.BaseUri) { Path = path };

            var content = new StreamingRequestContent(
                requests,
                obj => WireProtocol.SerializeMessage(method.RequestSerializer, (TRequest)obj!),
                reqCodec,
                _options.MinCompressionBytes,
                _options.MaxSendMessageBytes);

            var requestMsg = new HttpRequestMessage(HttpMethod.Post, uriBuilder.Uri)
            {
                Version = HttpVersion.Version20,
                VersionPolicy = HttpVersionPolicy.RequestVersionExact,
                Content = content,
            };
            requestMsg.Content.Headers.ContentType = new MediaTypeHeaderValue(WireProtocol.ContentTypeSkir);
            requestMsg.Headers.TryAddWithoutValidation("skir-accept-encoding", _compressionRegistry.AcceptEncodingHeader);
            if (!string.Equals(reqCodec.Name, "identity", StringComparison.OrdinalIgnoreCase))
                requestMsg.Headers.TryAddWithoutValidation("skir-encoding", reqCodec.Name);

            if (deadline.HasValue)
            {
                long remMs = Math.Max(1L, (long)Math.Ceiling((deadline.Value - DateTimeOffset.UtcNow).TotalMilliseconds));
                requestMsg.Headers.TryAddWithoutValidation("skir-timeout", WireProtocol.FormatTimeoutHeader(remMs));
            }

            foreach (var kv in call.Headers.Entries)
            {
                if (!WireProtocol.ReservedProtocolHeaders.Contains(kv.Key))
                    requestMsg.Headers.TryAddWithoutValidation(kv.Key, kv.Value);
            }

            try
            {
                return await endpoint.HttpClient.SendAsync(
                    requestMsg,
                    HttpCompletionOption.ResponseHeadersRead,
                    callCt).ConfigureAwait(false);
            }
            catch (OperationCanceledException ex)
            {
                requestMsg.Dispose();
                if (isDeadlineExpired())
                    throw new RpcException(RpcErrorCode.DeadlineExceeded, $"Deadline exceeded calling '{method.Name}'", innerException: ex);
                throw new RpcException(RpcErrorCode.Cancelled, $"Call to '{method.Name}' cancelled", innerException: ex);
            }
            catch (RpcException)
            {
                requestMsg.Dispose();
                throw;
            }
            catch (HttpRequestException ex)
            {
                requestMsg.Dispose();
                if (!waitForReady)
                    throw new RpcException(RpcErrorCode.Unavailable, $"Transport error calling '{method.Name}': {ex.Message}", innerException: ex);
                await DelayWaitForReadyAsync(backoff, deadline, callCt, isDeadlineExpired, method.Name).ConfigureAwait(false);
                backoff = TimeSpan.FromMilliseconds(Math.Min(1000, backoff.TotalMilliseconds * 2));
            }
        }
    }

    private static async Task DelayWaitForReadyAsync(
        TimeSpan backoff,
        DateTimeOffset? deadline,
        CancellationToken callCt,
        Func<bool> isDeadlineExpired,
        string methodName)
    {
        if (deadline.HasValue)
        {
            TimeSpan remaining = deadline.Value - DateTimeOffset.UtcNow;
            if (remaining <= TimeSpan.Zero)
                throw new RpcException(RpcErrorCode.DeadlineExceeded, $"Deadline exceeded waiting for ready on '{methodName}'");
            if (backoff > remaining)
                backoff = remaining;
        }
        try
        {
            await Task.Delay(backoff, callCt).ConfigureAwait(false);
        }
        catch (OperationCanceledException ex)
        {
            if (isDeadlineExpired())
                throw new RpcException(RpcErrorCode.DeadlineExceeded, $"Deadline exceeded waiting for ready on '{methodName}'", innerException: ex);
            throw new RpcException(RpcErrorCode.Cancelled, $"Call to '{methodName}' cancelled while waiting for ready", innerException: ex);
        }
    }

    private DateTimeOffset? ResolveDeadline(CallOptions options)
    {
        DateTimeOffset now = DateTimeOffset.UtcNow;
        DateTimeOffset? result = options.ParentContext?.Deadline;

        if (options.Deadline.HasValue)
            result = result.HasValue && result.Value < options.Deadline.Value ? result.Value : options.Deadline.Value;

        if (options.Timeout.HasValue)
        {
            DateTimeOffset cand = now + options.Timeout.Value;
            result = result.HasValue && result.Value < cand ? result.Value : cand;
        }
        else if (!result.HasValue && _options.DefaultTimeout.HasValue)
        {
            result = now + _options.DefaultTimeout.Value;
        }

        return result;
    }

    private EndpointSession? PickEndpoint()
    {
        var list = _activeEndpoints;
        if (list.Count == 0)
            return null;
        if (list.Count == 1 || _options.LoadBalancingPolicy == LoadBalancingPolicy.PickFirst)
            return list[0];
        int idx = (int)((uint)Interlocked.Increment(ref _roundRobinIndex) % (uint)list.Count);
        return list[idx];
    }

    private async Task DnsRefreshLoopAsync()
    {
        while (!_disposeCts.IsCancellationRequested)
        {
            try
            {
                await RefreshDnsAsync(_disposeCts.Token).ConfigureAwait(false);
            }
            catch
            {
                // Keep previous endpoints on transient DNS failure.
            }

            try
            {
                await Task.Delay(_options.DnsRefreshInterval, _disposeCts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private async Task RefreshDnsAsync(CancellationToken ct)
    {
        if (_dnsTarget is null)
            return;

        IReadOnlyList<string> ips;
        if (_options.DnsResolver is not null)
        {
            ips = await _options.DnsResolver(_dnsTarget.Host, ct).ConfigureAwait(false);
        }
        else
        {
            IPAddress[] addrs = await Dns.GetHostAddressesAsync(_dnsTarget.Host, ct).ConfigureAwait(false);
            ips = addrs.Select(a => a.ToString()).ToArray();
        }

        if (ips.Count == 0)
            return;

        string scheme = _dnsTarget.UseTls ? "https" : "http";
        var newKeys = new HashSet<string>(StringComparer.Ordinal);
        var nextList = new List<EndpointSession>(ips.Count);
        List<EndpointSession> removed = [];

        lock (_poolLock)
        {
            foreach (string rawIp in ips)
            {
                string hostFmt = rawIp.Contains(':') && !rawIp.StartsWith('[') ? $"[{rawIp}]" : rawIp;
                string key = $"{scheme}://{hostFmt}:{_dnsTarget.Port}{_dnsTarget.BasePath}";
                if (!newKeys.Add(key))
                    continue;
                if (!_sessions.TryGetValue(key, out var session))
                {
                    string sniHost = _options.Tls?.ServerNameOverride ?? _dnsTarget.Host;
                    session = CreateEndpointSession(new Uri(key), _dnsTarget.BasePath, sniHost);
                    _sessions[key] = session;
                }
                nextList.Add(session);
            }

            foreach (var kv in _sessions.ToArray())
            {
                if (!newKeys.Contains(kv.Key))
                {
                    _sessions.Remove(kv.Key);
                    removed.Add(kv.Value);
                }
            }

            _activeEndpoints = nextList;
        }

        foreach (var old in removed)
            old.Dispose();
    }

    private EndpointSession CreateStaticEndpointSession(string rawUrl)
    {
        if (!Uri.TryCreate(rawUrl, UriKind.Absolute, out Uri? uri))
            throw new ArgumentException($"Invalid endpoint URL: '{rawUrl}'.", nameof(rawUrl));
        string scheme = uri.Scheme.ToLowerInvariant();
        if (scheme != "http" && scheme != "https")
            throw new ArgumentException($"Endpoint URL must use http:// or https://: '{rawUrl}'.", nameof(rawUrl));
        if (!string.IsNullOrEmpty(uri.Query) || !string.IsNullOrEmpty(uri.Fragment))
            throw new ArgumentException($"Endpoint URL must not contain query or fragment: '{rawUrl}'.", nameof(rawUrl));

        string basePath = uri.AbsolutePath.TrimEnd('/');
        if (basePath == "/")
            basePath = string.Empty;

        return CreateEndpointSession(uri, basePath, _options.Tls?.ServerNameOverride);
    }

    private EndpointSession CreateEndpointSession(Uri baseUri, string basePath, string? targetHostOverride)
    {
        var handler = new SocketsHttpHandler
        {
            EnableMultipleHttp2Connections = true,
            AutomaticDecompression = DecompressionMethods.None,
            KeepAlivePingDelay = _options.KeepaliveInterval ?? Timeout.InfiniteTimeSpan,
            KeepAlivePingTimeout = _options.KeepaliveTimeout,
            KeepAlivePingPolicy = HttpKeepAlivePingPolicy.Always,
        };

        if (_options.Tls is not null || !string.IsNullOrEmpty(targetHostOverride))
        {
            var ssl = new SslClientAuthenticationOptions
            {
                ApplicationProtocols = [SslApplicationProtocol.Http2],
            };
            if (!string.IsNullOrEmpty(targetHostOverride))
                ssl.TargetHost = targetHostOverride;

            if (_options.Tls is not null)
            {
                X509Certificate2? clientCert = _options.Tls.ResolveClientCertificate();
                if (clientCert is not null)
                    ssl.ClientCertificates = [clientCert];

                X509Certificate2Collection? cas = _options.Tls.ResolveCaCertificates();
                bool skipVerify = _options.Tls.InsecureSkipVerify;

                if (skipVerify || (cas is not null && cas.Count > 0))
                {
                    ssl.RemoteCertificateValidationCallback = (_, cert, _, errors) =>
                    {
                        if (skipVerify)
                            return true;
                        if (cert is null)
                            return false;
                        using var x509 = cert as X509Certificate2 ?? new X509Certificate2(cert);
                        using var chain = new X509Chain();
                        chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
                        chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
                        chain.ChainPolicy.CustomTrustStore.AddRange(cas!);
                        return chain.Build(x509);
                    };
                }
            }

            handler.SslOptions = ssl;
        }

        var httpClient = new HttpClient(handler, disposeHandler: true)
        {
            Timeout = Timeout.InfiniteTimeSpan,
        };
        return new EndpointSession(baseUri.ToString(), baseUri, basePath, httpClient);
    }

    private static bool TryParseDnsTarget(string raw, out DnsTarget? target)
    {
        target = null;
        bool useTls;
        string rest;
        if (raw.StartsWith("dns:///", StringComparison.OrdinalIgnoreCase))
        {
            useTls = false;
            rest = raw["dns:///".Length..];
        }
        else if (raw.StartsWith("dns+https:///", StringComparison.OrdinalIgnoreCase))
        {
            useTls = true;
            rest = raw["dns+https:///".Length..];
        }
        else if (raw.StartsWith("dnss:///", StringComparison.OrdinalIgnoreCase))
        {
            useTls = true;
            rest = raw["dnss:///".Length..];
        }
        else
        {
            return false;
        }

        int slashIdx = rest.IndexOf('/');
        string authority = slashIdx >= 0 ? rest[..slashIdx] : rest;
        string basePath = slashIdx >= 0 ? rest[slashIdx..].TrimEnd('/') : string.Empty;
        if (basePath == "/")
            basePath = string.Empty;

        int colonIdx = authority.LastIndexOf(':');
        string host;
        int port;
        if (colonIdx > 0 && int.TryParse(authority[(colonIdx + 1)..], out int parsedPort))
        {
            host = authority[..colonIdx];
            port = parsedPort;
        }
        else
        {
            host = authority;
            port = useTls ? 443 : 80;
        }

        if (string.IsNullOrWhiteSpace(host))
            throw new ArgumentException($"Invalid DNS target: '{raw}'.");

        target = new DnsTarget(host, port, basePath, useTls);
        return true;
    }

    private static Headers ExtractResponseHeaders(HttpResponseMessage response)
    {
        var list = new List<KeyValuePair<string, IEnumerable<string>>>();
        foreach (var h in response.Headers)
            list.Add(h);
        foreach (var h in response.Content.Headers)
            list.Add(h);
        return WireProtocol.FilterIncomingHeaders(list);
    }

    private static string? GetHeaderFirst(HttpResponseMessage response, string name)
    {
        if (response.Headers.TryGetValues(name, out var vals))
            return vals.FirstOrDefault();
        if (response.Content.Headers.TryGetValues(name, out var cvals))
            return cvals.FirstOrDefault();
        return null;
    }

    private static RpcException DecodeNonFramedError(
        HttpResponseMessage response,
        Headers filteredHeaders,
        string bodyText)
    {
        int httpStatus = (int)response.StatusCode;
        string? rawStatus = GetHeaderFirst(response, "skir-status");
        RpcErrorCode code = RpcErrorCodeExtensions.TryParse(rawStatus, out var parsed)
            ? parsed
            : RpcErrorCodeExtensions.FromHttpStatus(httpStatus);

        string? rawMsg = GetHeaderFirst(response, "skir-message");
        string msg = !string.IsNullOrEmpty(rawMsg)
            ? RpcException.DecodeStatusMessage(rawMsg)
            : (string.IsNullOrWhiteSpace(bodyText) ? $"HTTP status {httpStatus}" : bodyText.Trim());

        IReadOnlyList<PackedErrorDetail>? details = null;
        string? detB64 = GetHeaderFirst(response, "skir-error-details-bin")
            ?? GetHeaderFirst(response, "skir-status-details-bin");
        if (!string.IsNullOrEmpty(detB64))
        {
            try { details = RpcException.DecodeErrorDetailsBase64(detB64); }
            catch { /* ignore */ }
        }

        return new RpcException(code, msg, headers: filteredHeaders, details: details);
    }

    private static TimeSpan ApplyJitter(TimeSpan backoff, double jitter)
    {
        if (jitter <= 0)
            return backoff;
        double factor = 1.0 + (Random.Shared.NextDouble() * 2.0 - 1.0) * jitter;
        return TimeSpan.FromMilliseconds(Math.Max(1.0, backoff.TotalMilliseconds * factor));
    }

    private static async IAsyncEnumerable<object?> SingleObjectAsync(object? item)
    {
        yield return item;
        await Task.CompletedTask;
    }

    private static async IAsyncEnumerable<T> ToAsyncEnumerable<T>(IEnumerable<T> items)
    {
        foreach (var item in items)
            yield return item;
        await Task.CompletedTask;
    }

    private static async IAsyncEnumerable<object?> BoxAsync<T>(
        IAsyncEnumerable<T> source,
        [EnumeratorCancellation] CancellationToken ct = default)
    {
        await foreach (var item in source.WithCancellation(ct).ConfigureAwait(false))
            yield return item;
    }

    private static async IAsyncEnumerable<T> CastAsync<T>(
        IAsyncEnumerable<object?> source,
        [EnumeratorCancellation] CancellationToken ct = default)
    {
        await foreach (var item in source.WithCancellation(ct).ConfigureAwait(false))
            yield return (T)item!;
    }

    private sealed record DnsTarget(string Host, int Port, string BasePath, bool UseTls);

    private sealed class EndpointSession(string key, Uri baseUri, string basePath, HttpClient httpClient) : IDisposable
    {
        public string Key { get; } = key;
        public Uri BaseUri { get; } = baseUri;
        public string BasePath { get; } = basePath;
        public HttpClient HttpClient { get; } = httpClient;
        public void Dispose() => HttpClient.Dispose();
    }

    private sealed class StreamingRequestContent(
        IAsyncEnumerable<object?> requests,
        Func<object?, byte[]> serialize,
        ICompressionCodec codec,
        int minCompressionBytes,
        int maxSendMessageBytes) : HttpContent
    {
        protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
            await SerializeToStreamAsync(stream, context, CancellationToken.None).ConfigureAwait(false);

        protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
        {
            await foreach (object? req in requests.WithCancellation(cancellationToken).ConfigureAwait(false))
            {
                byte[] payload = serialize(req);
                byte[] frame = WireProtocol.EncodeEnvelopeFrame(payload, codec, minCompressionBytes, maxSendMessageBytes);
                await stream.WriteAsync(frame, cancellationToken).ConfigureAwait(false);
                await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
            }
        }

        protected override bool TryComputeLength(out long length)
        {
            length = 0;
            return false;
        }
    }
}
