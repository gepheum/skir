using System.Net;
using System.Net.Security;
using System.Runtime.CompilerServices;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Connections;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Server.Kestrel.Core;
using Microsoft.AspNetCore.Server.Kestrel.Https;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using SkirClient;

namespace SkirRpc;

/// <summary>Bound address returned by <see cref="RpcServer{TAuthMeta}.ListenAsync"/>.</summary>
public sealed record ServerAddress(string Host, int Port, string Url);

/// <summary>Configuration options for <see cref="RpcServer{TAuthMeta}"/>.</summary>
public sealed class RpcServerOptions<TAuthMeta>
{
    /// <summary>Optional URL base path prefix (e.g. <c>"/myapi"</c>). Defaults to <c>""</c>.</summary>
    public string BasePath { get; init; } = string.Empty;

    /// <summary>Optional TLS / mutual TLS server configuration.</summary>
    public TlsServerOptions? Tls { get; init; }

    /// <summary>
    /// Optional async authentication extractor invoked on each incoming call before handlers run.
    /// Throw <see cref="RpcException"/> (e.g. <see cref="RpcErrorCode.Unauthenticated"/>) to reject.
    /// </summary>
    public Func<Headers, Task<TAuthMeta>>? AuthExtractor { get; init; }

    /// <summary>
    /// Preferred outbound message compression codec (<c>"identity"</c>, <c>"gzip"</c>, <c>"deflate"</c>,
    /// <c>"br"</c>, or a registered custom codec). Explicit opt-in; defaults to <c>"identity"</c>.
    /// </summary>
    public string ResponseCompression { get; init; } = "identity";

    /// <summary>Minimum uncompressed payload size in bytes before applying compression. Defaults to 256.</summary>
    public int MinCompressionBytes { get; init; } = WireProtocol.DefaultMinCompressionBytes;

    /// <summary>Maximum inbound uncompressed message size in bytes. Defaults to 4 MiB.</summary>
    public int MaxReceiveMessageBytes { get; init; } = WireProtocol.DefaultMaxMessageBytes;

    /// <summary>Maximum outbound uncompressed message size in bytes. Defaults to 4 MiB.</summary>
    public int MaxSendMessageBytes { get; init; } = WireProtocol.DefaultMaxMessageBytes;

    /// <summary>HTTP/2 <c>SETTINGS_MAX_CONCURRENT_STREAMS</c> per connection. Defaults to 256.</summary>
    public int MaxConcurrentStreams { get; init; } = 256;

    /// <summary>Optional custom compression codecs to register alongside <c>gzip</c>, <c>deflate</c>, and <c>br</c>.</summary>
    public IReadOnlyList<ICompressionCodec>? CompressionCodecs { get; init; }

    /// <summary>
    /// Whether to keep unrecognized fields/variants when deserializing incoming requests.
    /// Defaults to <see langword="false"/>.
    /// <para>
    /// **WARNING:** Only enable this for data from trusted sources. Malicious actors could inject
    /// fields with IDs not yet defined in your schema. If you preserve this data and later define
    /// those IDs in a future schema version, the injected data could be deserialized as valid fields,
    /// leading to security vulnerabilities or data corruption.
    /// </para>
    /// </summary>
    public bool KeepUnrecognizedValues { get; init; }

    /// <summary>
    /// Maximum allowed container nesting depth when deserializing incoming request
    /// payloads (both Skir binary and JSON).
    /// <para>
    /// Setting a non-negative limit protects the server from denial-of-service
    /// attacks (such as stack overflow) caused by maliciously crafted, deeply nested
    /// payloads. Requests exceeding this limit are rejected with
    /// <see cref="RpcErrorCode.InvalidArgument"/> (framed) or HTTP 400 (HTTP/1.1 unary)
    /// before recursive parsing occurs.
    /// </para>
    /// <para>
    /// Negative values disable the check. Defaults to <c>128</c>.
    /// </para>
    /// </summary>
    public int MaxNestingDepth { get; init; } = 128;

    /// <summary>Whether to expose built-in health checking (<c>Check</c>, <c>Watch</c>, and <c>GET /healthz</c>). Defaults to <see langword="true"/>.</summary>
    public bool EnableHealthService { get; init; } = true;

    /// <summary>Whether to respond to CORS <c>OPTIONS</c> preflight requests and emit CORS headers. Defaults to <see langword="false"/>.</summary>
    public bool EnableCors { get; init; }

    /// <summary>Value for <c>Access-Control-Allow-Origin</c> when <see cref="EnableCors"/> is enabled. Defaults to <c>"*"</c>.</summary>
    public string CorsAllowOrigin { get; init; } = "*";

    /// <summary>
    /// URL for the standalone Skir Studio JS bundle served at <c>?studio</c>.
    /// Only used when <see cref="ExposeSchema"/> is <see langword="true"/> (the default).
    /// </summary>
    public string StudioAppJsUrl { get; init; } =
        "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

    /// <summary>
    /// Whether to expose the service's method signatures and schema via the
    /// <c>?list</c> reflection endpoint and the <c>?studio</c> (or empty query)
    /// Skir Studio web UI.
    /// <para>
    /// Set to <see langword="false"/> in production if you do not want clients to inspect
    /// your service's schema or access Skir Studio. When <see langword="false"/>, requests
    /// to <c>?list</c>, <c>?studio</c>, or an empty query return HTTP 404.
    /// </para>
    /// <para>
    /// Defaults to <see langword="true"/>.
    /// </para>
    /// </summary>
    public bool ExposeSchema { get; init; } = true;

    /// <summary>
    /// Optional predicate controlling whether unexpected (non-<see cref="RpcException"/>) exception
    /// messages may be returned to clients. Defaults to <see langword="false"/>.
    /// </summary>
    public Func<ServerErrorInfo<TAuthMeta>, bool>? CanSendUnknownErrorMessage { get; init; }

    /// <summary>Optional callback invoked whenever a handler or interceptor throws an error.</summary>
    public Action<ServerErrorInfo<TAuthMeta>>? ErrorLogger { get; init; }
}

/// <summary>
/// Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server built on ASP.NET Core Kestrel.
/// <para>
/// Supports all 4 RPC modes (unary, response-streaming, request-streaming, bidirectional-streaming),
/// TLS/mTLS ALPN (<c>h2</c> + <c>http/1.1</c>), cleartext prior-knowledge <c>h2c</c> + <c>http/1.1</c>
/// on a single port, message compression (<c>gzip</c>, <c>deflate</c>, <c>br</c>, custom codecs),
/// interceptors, deadlines, cooperative cancellation, typed <see cref="RpcException"/> error details,
/// built-in health checking (<c>Check</c>, <c>Watch</c>, <c>GET /healthz</c>), <c>?list</c> reflection,
/// <c>?studio</c> UI, and full HTTP/1.1 unary compatibility with <see cref="SimpleRpcClient"/>.
/// </para>
/// </summary>
public class RpcServer<TAuthMeta> : IAsyncDisposable
{
    private readonly RpcServerOptions<TAuthMeta> _options;
    private readonly string _basePath;
    private readonly CompressionRegistry _compressionRegistry;
    private readonly HealthRegistry _healthRegistry = new();
    private readonly Dictionary<int, RegisteredMethod> _byNum = [];
    private readonly Dictionary<string, List<RegisteredMethod>> _byName = new(StringComparer.Ordinal);
    private readonly List<ServerInterceptor<TAuthMeta>> _interceptors = [];

    private WebApplication? _app;
    private CleartextProtocolMultiplexer? _cleartextMux;
    private int _inFlightCalls;
    private readonly TaskCompletionSource _drainTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private volatile bool _shuttingDown;

    /// <summary>Creates a new <see cref="RpcServer{TAuthMeta}"/>.</summary>
    public RpcServer(RpcServerOptions<TAuthMeta>? options = null)
    {
        _options = options ?? new RpcServerOptions<TAuthMeta>();
        _basePath = NormalizeBasePath(_options.BasePath);
        _compressionRegistry = new CompressionRegistry(_options.CompressionCodecs);

        if (_options.EnableHealthService)
        {
            RegisterHealthMethods();
        }
    }

    /// <summary>Registers a unary RPC method handler.</summary>
    public RpcServer<TAuthMeta> AddMethod<TRequest, TResponse>(
        Method<TRequest, TResponse> method,
        Func<TRequest, ServerCallContext<TAuthMeta>, Task<TResponse>> handler)
    {
        ArgumentNullException.ThrowIfNull(method);
        ArgumentNullException.ThrowIfNull(handler);
        RegisterMethod(
            method,
            async (reqs, ctx) =>
            {
                TRequest req = await ReadSingleRequestAsync(reqs, method.Name).ConfigureAwait(false);
                TResponse res = await handler(req, ctx).ConfigureAwait(false);
                return SingleItemAsync(res);
            },
            unaryJsonHandler: async (reqJson, keepUnrecognized, maxNestingDepth, readable, ctx) =>
            {
                TRequest req;
                try
                {
                    req = method.RequestSerializer.FromJson(
                        reqJson,
                        keepUnrecognizedValues: keepUnrecognized,
                        maxNestingDepth: maxNestingDepth);
                }
                catch (Exception ex)
                {
                    throw new RpcException(RpcErrorCode.InvalidArgument, $"bad request: can't parse JSON: {ex.Message}", innerException: ex);
                }
                var outStream = ExecuteThroughInterceptors(
                    ctx,
                    SingleObjectAsync(req),
                    async (input, c) =>
                    {
                        TRequest r = await ReadSingleObjectAsync<TRequest>(input, method.Name).ConfigureAwait(false);
                        TResponse resp = await handler(r, c).ConfigureAwait(false);
                        return SingleObjectAsync(resp);
                    });
                TResponse finalResp = await ReadSingleObjectAsync<TResponse>(outStream, method.Name).ConfigureAwait(false);
                return method.ResponseSerializer.ToJson(finalResp, readable: readable);
            });
        return this;
    }

    /// <summary>Registers a server-streaming (response-streaming) RPC method handler.</summary>
    public RpcServer<TAuthMeta> AddMethod<TRequest, TResponse>(
        ResponseStreamingMethod<TRequest, TResponse> method,
        Func<TRequest, ServerCallContext<TAuthMeta>, IAsyncEnumerable<TResponse>> handler)
    {
        ArgumentNullException.ThrowIfNull(method);
        ArgumentNullException.ThrowIfNull(handler);
        RegisterMethod(
            method,
            async (reqs, ctx) =>
            {
                TRequest req = await ReadSingleRequestAsync(reqs, method.Name).ConfigureAwait(false);
                return handler(req, ctx);
            },
            unaryJsonHandler: null);
        return this;
    }

    /// <summary>Registers a client-streaming (request-streaming) RPC method handler.</summary>
    public RpcServer<TAuthMeta> AddMethod<TRequest, TResponse>(
        RequestStreamingMethod<TRequest, TResponse> method,
        Func<IAsyncEnumerable<TRequest>, ServerCallContext<TAuthMeta>, Task<TResponse>> handler)
    {
        ArgumentNullException.ThrowIfNull(method);
        ArgumentNullException.ThrowIfNull(handler);
        RegisterMethod(
            method,
            async (reqs, ctx) =>
            {
                TResponse res = await handler(reqs, ctx).ConfigureAwait(false);
                return SingleItemAsync(res);
            },
            unaryJsonHandler: null);
        return this;
    }

    /// <summary>Registers a bidirectional-streaming RPC method handler.</summary>
    public RpcServer<TAuthMeta> AddMethod<TRequest, TResponse>(
        BidiStreamingMethod<TRequest, TResponse> method,
        Func<IAsyncEnumerable<TRequest>, ServerCallContext<TAuthMeta>, IAsyncEnumerable<TResponse>> handler)
    {
        ArgumentNullException.ThrowIfNull(method);
        ArgumentNullException.ThrowIfNull(handler);
        RegisterMethod(
            method,
            (reqs, ctx) => Task.FromResult(handler(reqs, ctx)),
            unaryJsonHandler: null);
        return this;
    }

    /// <summary>Appends a server-side interceptor invoked around every RPC handler.</summary>
    public RpcServer<TAuthMeta> Use(ServerInterceptor<TAuthMeta> interceptor)
    {
        ArgumentNullException.ThrowIfNull(interceptor);
        _interceptors.Add(interceptor);
        return this;
    }

    /// <summary>Sets the serving health status for <paramref name="service"/> (or <c>""</c> for overall server health).</summary>
    public RpcServer<TAuthMeta> SetHealthStatus(string service, ServingStatus status)
    {
        _healthRegistry.SetStatus(service ?? string.Empty, status);
        return this;
    }

    /// <summary>Sets the overall (<c>""</c>) serving health status.</summary>
    public RpcServer<TAuthMeta> SetHealthStatus(ServingStatus status) => SetHealthStatus(string.Empty, status);

    /// <summary>Starts listening on <paramref name="host"/>:<paramref name="port"/> (defaults to <c>127.0.0.1:0</c>).</summary>
    public async Task<ServerAddress> ListenAsync(
        int port = 0,
        string host = "127.0.0.1",
        CancellationToken cancellationToken = default)
    {
        if (_app is not null)
            throw new InvalidOperationException("RpcServer is already listening.");

        IPAddress ip = ResolveBindAddress(host);
        var builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();

        if (_options.Tls is not null)
        {
            X509Certificate2 serverCert = _options.Tls.ResolveServerCertificate();
            X509Certificate2Collection? clientCas = _options.Tls.ResolveClientCaCertificates();
            bool requireClientCert = _options.Tls.RequireClientCert;
            var customValidation = _options.Tls.CustomClientCertificateValidation;

            builder.WebHost.ConfigureKestrel(kestrel =>
            {
                kestrel.Limits.MaxRequestBodySize = null;
                kestrel.Limits.Http2.MaxStreamsPerConnection = Math.Max(1, _options.MaxConcurrentStreams);
                kestrel.Listen(ip, port, listen =>
                {
                    listen.Protocols = HttpProtocols.Http1AndHttp2;
                    listen.UseHttps(https =>
                    {
                        https.ServerCertificate = serverCert;
                        if (requireClientCert)
                        {
                            https.ClientCertificateMode = ClientCertificateMode.RequireCertificate;
                            https.ClientCertificateValidation = (cert, chain, errors) =>
                            {
                                if (customValidation is not null)
                                    return customValidation(cert, chain, errors);
                                if (cert is null)
                                    return false;
                                if (clientCas is not null && clientCas.Count > 0)
                                    return ValidateCertAgainstCas(cert, clientCas);
                                return errors == SslPolicyErrors.None;
                            };
                        }
                        else
                        {
                            https.ClientCertificateMode = ClientCertificateMode.NoCertificate;
                        }
                    });
                });
            });
        }
        else
        {
            _cleartextMux = new CleartextProtocolMultiplexer(ip, port);
            builder.Services.AddSingleton<IConnectionListenerFactory>(_cleartextMux);
            builder.WebHost.ConfigureKestrel(kestrel =>
            {
                kestrel.Limits.MaxRequestBodySize = null;
                kestrel.Limits.Http2.MaxStreamsPerConnection = Math.Max(1, _options.MaxConcurrentStreams);
                kestrel.Listen(new MultiplexerEndPoint(isHttp2: false), listen =>
                {
                    listen.Protocols = HttpProtocols.Http1;
                });
                kestrel.Listen(new MultiplexerEndPoint(isHttp2: true), listen =>
                {
                    listen.Protocols = HttpProtocols.Http2;
                });
            });
        }

        _app = builder.Build();
        _app.Run(HandleHttpContextAsync);
        await _app.StartAsync(cancellationToken).ConfigureAwait(false);

        int boundPort;
        if (_cleartextMux is not null)
        {
            boundPort = _cleartextMux.BoundEndPoint.Port;
        }
        else
        {
            string? firstAddr = _app.Urls.FirstOrDefault();
            boundPort = firstAddr is not null ? new Uri(firstAddr).Port : port;
        }

        string scheme = _options.Tls is not null ? "https" : "http";
        string urlHost = host.Contains(':') && !host.StartsWith('[') ? $"[{host}]" : host;
        string url = $"{scheme}://{urlHost}:{boundPort}{_basePath}";
        return new ServerAddress(host, boundPort, url);
    }

    /// <summary>
    /// Gracefully shuts down the server: stops accepting new connections, marks overall health
    /// <see cref="ServingStatus.NotServing"/>, waits up to <paramref name="gracePeriod"/> (default 10s)
    /// for in-flight calls to complete, then closes remaining connections.
    /// </summary>
    public async Task ShutdownAsync(TimeSpan? gracePeriod = null)
    {
        if (_shuttingDown)
            return;
        _shuttingDown = true;

        _healthRegistry.SetStatus(string.Empty, ServingStatus.NotServing);
        _cleartextMux?.StopAccepting();

        TimeSpan grace = gracePeriod ?? TimeSpan.FromSeconds(10);
        if (Volatile.Read(ref _inFlightCalls) > 0 && grace > TimeSpan.Zero)
        {
            await Task.WhenAny(_drainTcs.Task, Task.Delay(grace)).ConfigureAwait(false);
        }

        if (_app is not null)
        {
            try
            {
                using var stopCts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                await _app.StopAsync(stopCts.Token).ConfigureAwait(false);
                await _app.DisposeAsync().ConfigureAwait(false);
            }
            catch
            {
                // Ignore shutdown errors.
            }
            _app = null;
        }

        if (_cleartextMux is not null)
        {
            await _cleartextMux.DisposeAsync().ConfigureAwait(false);
            _cleartextMux = null;
        }
    }

    /// <inheritdoc />
    public async ValueTask DisposeAsync()
    {
        await ShutdownAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false);
        GC.SuppressFinalize(this);
    }

    private void RegisterHealthMethods()
    {
        AddMethod(HealthMethods.HealthCheckMethod, (service, _) =>
            Task.FromResult(_healthRegistry.HandleCheck(service)));
        AddMethod(HealthMethods.HealthWatchMethod, (service, ctx) =>
            _healthRegistry.HandleWatchAsync(service, ctx.CancellationToken));
    }

    private void RegisterMethod<TRequest, TResponse>(
        IAnyMethod<TRequest, TResponse> method,
        Func<IAsyncEnumerable<TRequest>, ServerCallContext<TAuthMeta>, Task<IAsyncEnumerable<TResponse>>> handler,
        Func<string, bool, int, bool, ServerCallContext<TAuthMeta>, Task<string>>? unaryJsonHandler)
    {
        if (_byNum.ContainsKey(method.Number))
            throw new InvalidOperationException($"skir: method number {method.Number} already registered");

        var entry = new RegisteredMethod(
            method,
            method.RequestSerializer.TypeDescriptor.AsJson(),
            method.ResponseSerializer.TypeDescriptor.AsJson(),
            DeserializeRequest: (bytes, keep, maxDepth) => WireProtocol.DeserializeMessage(method.RequestSerializer, bytes, keep, maxDepth),
            SerializeResponse: obj => WireProtocol.SerializeMessage(method.ResponseSerializer, (TResponse)obj!),
            InvokeFramed: async (rawReqs, ctx) =>
            {
                IAsyncEnumerable<TRequest> typedReqs = CastAsync<TRequest>(rawReqs);
                IAsyncEnumerable<TResponse> typedRes = await handler(typedReqs, ctx).ConfigureAwait(false);
                return BoxAsync(typedRes);
            },
            InvokeUnaryJson: unaryJsonHandler);

        _byNum[method.Number] = entry;
        if (!_byName.TryGetValue(method.Name, out var list))
        {
            list = [];
            _byName[method.Name] = list;
        }
        list.Add(entry);
    }

    private async Task HandleHttpContextAsync(HttpContext http)
    {
        Interlocked.Increment(ref _inFlightCalls);
        try
        {
            if (_options.EnableCors)
            {
                ApplyCorsHeaders(http.Response);
                if (HttpMethods.IsOptions(http.Request.Method))
                {
                    http.Response.StatusCode = StatusCodes.Status204NoContent;
                    return;
                }
            }

            string path = http.Request.Path.Value ?? "/";
            string? relPath = StripBasePath(path, _basePath);
            if (relPath is null)
            {
                http.Response.StatusCode = StatusCodes.Status404NotFound;
                await http.Response.WriteAsync("Not Found").ConfigureAwait(false);
                return;
            }

            // 1. Plain HTTP health probe: GET {basePath}/healthz?service=<name>
            if (_options.EnableHealthService &&
                HttpMethods.IsGet(http.Request.Method) &&
                string.Equals(relPath, "/healthz", StringComparison.Ordinal))
            {
                string serviceName = http.Request.Query["service"].FirstOrDefault() ?? string.Empty;
                ServingStatus? status = _healthRegistry.GetStatus(serviceName);
                if (!status.HasValue)
                {
                    http.Response.StatusCode = StatusCodes.Status404NotFound;
                    http.Response.ContentType = "text/plain; charset=utf-8";
                    await http.Response.WriteAsync("SERVICE_UNKNOWN").ConfigureAwait(false);
                    return;
                }
                http.Response.StatusCode = status.Value == ServingStatus.Serving
                    ? StatusCodes.Status200OK
                    : StatusCodes.Status503ServiceUnavailable;
                http.Response.ContentType = "text/plain; charset=utf-8";
                await http.Response.WriteAsync(status.Value.ToWireString()).ConfigureAwait(false);
                return;
            }

            // 2. Framed SkirRPC stream: POST {basePath}/{methodName}:{methodNumber} with content-type: application/skir
            if (HttpMethods.IsPost(http.Request.Method) &&
                WireProtocol.IsFramedContentType(http.Request.ContentType))
            {
                await HandleFramedRpcAsync(http, relPath).ConfigureAwait(false);
                return;
            }

            // 3. Simple HTTP/1.1 Unary Protocol (?studio, ?list, GET query, POST colon/JSON)
            if ((relPath == "" || relPath == "/") &&
                (HttpMethods.IsGet(http.Request.Method) || HttpMethods.IsPost(http.Request.Method)))
            {
                await HandleSimpleUnaryHttpAsync(http).ConfigureAwait(false);
                return;
            }

            http.Response.StatusCode = StatusCodes.Status404NotFound;
            await http.Response.WriteAsync("Not Found").ConfigureAwait(false);
        }
        finally
        {
            if (Interlocked.Decrement(ref _inFlightCalls) == 0 && _shuttingDown)
            {
                _drainTcs.TrySetResult();
            }
        }
    }

    private async Task HandleFramedRpcAsync(HttpContext http, string relPath)
    {
        // Parse /{urlEncodedMethodName}:{methodNumber}
        string segment = relPath.TrimStart('/');
        int colonIdx = segment.LastIndexOf(':');
        RegisteredMethod? method = null;
        if (colonIdx >= 0 && int.TryParse(segment[(colonIdx + 1)..], out int methodNum))
        {
            _byNum.TryGetValue(methodNum, out method);
        }
        else if (!string.IsNullOrEmpty(segment))
        {
            string decodedName = Uri.UnescapeDataString(segment);
            if (_byName.TryGetValue(decodedName, out var candidates) && candidates.Count == 1)
                method = candidates[0];
        }

        string? reqEncoding = http.Request.Headers["skir-encoding"].FirstOrDefault();
        ICompressionCodec? reqCodec = _compressionRegistry.Get(reqEncoding);
        string? acceptEnc = http.Request.Headers["skir-accept-encoding"].FirstOrDefault();
        ICompressionCodec respCodec = _compressionRegistry.Negotiate(_options.ResponseCompression, acceptEnc);

        Headers requestHeaders = ExtractIncomingHeaders(http.Request.Headers);

        // Prepare response headers helper
        bool headersFlushed = false;
        void WriteBaseResponseHeaders(Headers.Builder? extraHeaders)
        {
            if (headersFlushed)
                return;
            http.Response.StatusCode = StatusCodes.Status200OK;
            http.Response.ContentType = WireProtocol.ContentTypeSkir;
            http.Response.Headers["skir-accept-encoding"] = _compressionRegistry.AcceptEncodingHeader;
            if (!string.Equals(respCodec.Name, "identity", StringComparison.OrdinalIgnoreCase))
                http.Response.Headers["skir-encoding"] = respCodec.Name;

            if (extraHeaders is not null)
            {
                foreach (var kv in extraHeaders.Build().ToMultiMap())
                {
                    if (WireProtocol.ReservedProtocolHeaders.Contains(kv.Key))
                        continue;
                    http.Response.Headers[kv.Key] = kv.Value.ToArray();
                }
            }
        }

        async ValueTask FlushHeadersAsync(Headers.Builder? extraHeaders)
        {
            if (headersFlushed)
                return;
            WriteBaseResponseHeaders(extraHeaders);
            headersFlushed = true;
            await http.Response.StartAsync(http.RequestAborted).ConfigureAwait(false);
        }

        if (method is null)
        {
            await WriteEndStreamOnlyAsync(
                http,
                respCodec,
                new EndStreamEnvelope(RpcErrorCode.Unimplemented, $"Method not found: '{segment}'", Array.Empty<PackedErrorDetail>(), Headers.Empty),
                FlushHeadersAsync).ConfigureAwait(false);
            return;
        }

        if (reqCodec is null)
        {
            await WriteEndStreamOnlyAsync(
                http,
                respCodec,
                new EndStreamEnvelope(RpcErrorCode.Unimplemented, $"Unsupported skir-encoding: '{reqEncoding}'", Array.Empty<PackedErrorDetail>(), Headers.Empty),
                FlushHeadersAsync).ConfigureAwait(false);
            return;
        }

        // Resolve deadline from skir-timeout header
        TimeSpan? timeout = WireProtocol.ParseTimeoutHeader(
            http.Request.Headers["skir-timeout"].FirstOrDefault()
            ?? http.Request.Headers["grpc-timeout"].FirstOrDefault());
        DateTimeOffset? deadline = timeout.HasValue ? DateTimeOffset.UtcNow + timeout.Value : null;

        using var deadlineCts = timeout.HasValue ? new CancellationTokenSource(timeout.Value) : null;
        using var callCts = deadlineCts is not null
            ? CancellationTokenSource.CreateLinkedTokenSource(http.RequestAborted, deadlineCts.Token)
            : CancellationTokenSource.CreateLinkedTokenSource(http.RequestAborted);

        string? peerAddr = http.Connection.RemoteIpAddress is not null
            ? $"{http.Connection.RemoteIpAddress}:{http.Connection.RemotePort}"
            : null;
        X509Certificate2? peerCert = http.Connection.ClientCertificate;

        TAuthMeta auth;
        try
        {
            auth = _options.AuthExtractor is not null
                ? await _options.AuthExtractor(requestHeaders).ConfigureAwait(false)
                : default!;
        }
        catch (Exception ex)
        {
            var errEnv = BuildErrorEnvelope(ex, method, null, deadlineCts, http.RequestAborted);
            await WriteEndStreamOnlyAsync(http, respCodec, errEnv, FlushHeadersAsync).ConfigureAwait(false);
            return;
        }

        ServerCallContext<TAuthMeta>? ctx = null;
        ctx = new ServerCallContext<TAuthMeta>(
            method.Descriptor,
            auth,
            requestHeaders,
            deadline,
            callCts.Token,
            peerAddr,
            peerCert,
            () => FlushHeadersAsync(ctx!.ResponseHeaders));

        IAsyncEnumerable<object?> incomingRequests = ReadIncomingFramesAsync(
            http.Request.Body,
            reqCodec,
            method,
            _options.MaxReceiveMessageBytes,
            _options.KeepUnrecognizedValues,
            _options.MaxNestingDepth,
            callCts.Token);

        EndStreamEnvelope endEnvelope;
        try
        {
            IAsyncEnumerable<object?> responseStream = ExecuteThroughInterceptors(
                ctx,
                incomingRequests,
                (reqs, c) => method.InvokeFramed(reqs, c));

            await foreach (object? msg in responseStream.WithCancellation(callCts.Token).ConfigureAwait(false))
            {
                if (!headersFlushed)
                    await FlushHeadersAsync(ctx.ResponseHeaders).ConfigureAwait(false);

                byte[] payload = method.SerializeResponse(msg);
                byte[] frame = WireProtocol.EncodeEnvelopeFrame(
                    payload,
                    respCodec,
                    _options.MinCompressionBytes,
                    _options.MaxSendMessageBytes);
                await http.Response.Body.WriteAsync(frame, callCts.Token).ConfigureAwait(false);
                await http.Response.Body.FlushAsync(callCts.Token).ConfigureAwait(false);
            }

            endEnvelope = new EndStreamEnvelope(
                Code: null,
                Message: null,
                Details: Array.Empty<PackedErrorDetail>(),
                Trailers: ctx.ResponseTrailers.Build());
        }
        catch (Exception ex)
        {
            endEnvelope = BuildErrorEnvelope(ex, method, ctx, deadlineCts, http.RequestAborted);
        }

        if (!http.RequestAborted.IsCancellationRequested)
        {
            try
            {
                if (!headersFlushed)
                    await FlushHeadersAsync(ctx.ResponseHeaders).ConfigureAwait(false);

                byte[] endFrame = WireProtocol.EncodeEndStreamFrame(
                    endEnvelope,
                    respCodec,
                    _options.MinCompressionBytes,
                    _options.MaxSendMessageBytes);
                await http.Response.Body.WriteAsync(endFrame, CancellationToken.None).ConfigureAwait(false);
                await http.Response.Body.FlushAsync(CancellationToken.None).ConfigureAwait(false);
            }
            catch
            {
                // Client disconnected before reading EOS frame.
            }
        }
    }

    private async Task WriteEndStreamOnlyAsync(
        HttpContext http,
        ICompressionCodec respCodec,
        EndStreamEnvelope envelope,
        Func<Headers.Builder?, ValueTask> flushHeaders)
    {
        if (http.RequestAborted.IsCancellationRequested)
            return;
        try
        {
            await flushHeaders(null).ConfigureAwait(false);
            byte[] endFrame = WireProtocol.EncodeEndStreamFrame(
                envelope,
                respCodec,
                _options.MinCompressionBytes,
                _options.MaxSendMessageBytes);
            await http.Response.Body.WriteAsync(endFrame, CancellationToken.None).ConfigureAwait(false);
            await http.Response.Body.FlushAsync(CancellationToken.None).ConfigureAwait(false);
        }
        catch
        {
            // Ignore write failures on disconnected clients.
        }
    }

    private EndStreamEnvelope BuildErrorEnvelope(
        Exception ex,
        RegisteredMethod method,
        ServerCallContext<TAuthMeta>? ctx,
        CancellationTokenSource? deadlineCts,
        CancellationToken requestAborted)
    {
        if (ctx is not null)
        {
            _options.ErrorLogger?.Invoke(new ServerErrorInfo<TAuthMeta>
            {
                Error = ex,
                Method = method.Descriptor,
                Context = ctx,
            });
        }

        Headers baseTrailers = ctx is not null ? ctx.ResponseTrailers.Build() : Headers.Empty;

        if (ex is RpcException rpcEx)
        {
            return new EndStreamEnvelope(
                rpcEx.Code,
                rpcEx.Message,
                rpcEx.RawDetails,
                baseTrailers.OverriddenWith(rpcEx.Headers));
        }

#pragma warning disable CS0618
        if (ex is ServiceError svcErr)
        {
            return new EndStreamEnvelope(
                RpcErrorCodeExtensions.FromHttpStatus((int)svcErr.StatusCode),
                svcErr.Message,
                Array.Empty<PackedErrorDetail>(),
                baseTrailers);
        }
#pragma warning restore CS0618

        if (ex is OperationCanceledException)
        {
            if (deadlineCts is not null && deadlineCts.IsCancellationRequested && !requestAborted.IsCancellationRequested)
            {
                return new EndStreamEnvelope(
                    RpcErrorCode.DeadlineExceeded,
                    $"Deadline exceeded for '{method.Descriptor.Name}'",
                    Array.Empty<PackedErrorDetail>(),
                    baseTrailers);
            }
            return new EndStreamEnvelope(
                RpcErrorCode.Cancelled,
                $"Call '{method.Descriptor.Name}' cancelled",
                Array.Empty<PackedErrorDetail>(),
                baseTrailers);
        }

        bool expose = ctx is not null &&
            (_options.CanSendUnknownErrorMessage?.Invoke(new ServerErrorInfo<TAuthMeta>
            {
                Error = ex,
                Method = method.Descriptor,
                Context = ctx,
            }) ?? false);

        return new EndStreamEnvelope(
            RpcErrorCode.Internal,
            expose ? $"server error: {ex.Message}" : "server error",
            Array.Empty<PackedErrorDetail>(),
            baseTrailers);
    }

    private async Task HandleSimpleUnaryHttpAsync(HttpContext http)
    {
        string body;
        if (HttpMethods.IsGet(http.Request.Method))
        {
            string rawQuery = http.Request.QueryString.HasValue
                ? http.Request.QueryString.Value![1..]
                : string.Empty;
            try { body = Uri.UnescapeDataString(rawQuery); }
            catch { body = rawQuery; }
        }
        else
        {
            int maxBytes = _options.MaxReceiveMessageBytes;
            if (http.Request.ContentLength.HasValue && http.Request.ContentLength.Value > maxBytes)
            {
                await WritePlainErrorAsync(http, StatusCodes.Status413PayloadTooLarge, "Payload Too Large").ConfigureAwait(false);
                return;
            }
            using var ms = new MemoryStream();
            byte[] buffer = new byte[Math.Min(16384, Math.Max(1, maxBytes + 1))];
            long total = 0;
            while (true)
            {
                int read = await http.Request.Body.ReadAsync(buffer, http.RequestAborted).ConfigureAwait(false);
                if (read == 0)
                    break;
                total += read;
                if (total > maxBytes)
                {
                    await WritePlainErrorAsync(http, StatusCodes.Status413PayloadTooLarge, "Payload Too Large").ConfigureAwait(false);
                    return;
                }
                ms.Write(buffer, 0, read);
            }
            body = Encoding.UTF8.GetString(ms.GetBuffer(), 0, (int)ms.Length);
        }

        if (body == "" || body == "studio")
        {
            if (!_options.ExposeSchema)
            {
                await WritePlainErrorAsync(http, StatusCodes.Status404NotFound, "not found").ConfigureAwait(false);
                return;
            }
            http.Response.StatusCode = StatusCodes.Status200OK;
            http.Response.ContentType = "text/html; charset=utf-8";
            await http.Response.WriteAsync(BuildStudioHtml(_options.StudioAppJsUrl)).ConfigureAwait(false);
            return;
        }

        if (body == "list")
        {
            if (!_options.ExposeSchema)
            {
                await WritePlainErrorAsync(http, StatusCodes.Status404NotFound, "not found").ConfigureAwait(false);
                return;
            }
            http.Response.StatusCode = StatusCodes.Status200OK;
            http.Response.ContentType = "application/json";
            await http.Response.WriteAsync(BuildListJson()).ConfigureAwait(false);
            return;
        }

        // Parse JSON object or colon format
        RegisteredMethod? method;
        string requestJson;
        bool readable;

        char first = body.Length == 0 ? ' ' : body[0];
        if (first == '{' || char.IsWhiteSpace(first))
        {
            if (_options.MaxNestingDepth >= 0)
            {
                int outerLimit = _options.MaxNestingDepth == int.MaxValue ? int.MaxValue : _options.MaxNestingDepth + 1;
                try
                {
                    WireProtocol.ExpectJsonDepthWithinLimit(body, outerLimit);
                }
                catch (Exception ex)
                {
                    await WritePlainErrorAsync(http, 400, $"bad request: {ex.Message}").ConfigureAwait(false);
                    return;
                }
            }

            JsonNode? root;
            try { root = JsonNode.Parse(body); }
            catch
            {
                await WritePlainErrorAsync(http, 400, "bad request: invalid JSON").ConfigureAwait(false);
                return;
            }
            if (root is not JsonObject obj)
            {
                await WritePlainErrorAsync(http, 400, "bad request: expected JSON object").ConfigureAwait(false);
                return;
            }
            if (!obj.TryGetPropertyValue("method", out JsonNode? methodNode) || methodNode is null)
            {
                await WritePlainErrorAsync(http, 400, "bad request: missing 'method' field in JSON").ConfigureAwait(false);
                return;
            }
            if (!TryResolveMethodNode(methodNode, out method, out string? errMsg))
            {
                await WritePlainErrorAsync(http, 400, errMsg!).ConfigureAwait(false);
                return;
            }
            if (!obj.TryGetPropertyValue("request", out JsonNode? requestNode))
            {
                await WritePlainErrorAsync(http, 400, "bad request: missing 'request' field in JSON").ConfigureAwait(false);
                return;
            }
            requestJson = requestNode?.ToJsonString() ?? "null";
            readable = true;
        }
        else
        {
            string[] parts = body.Split(':', 4);
            if (parts.Length != 4)
            {
                await WritePlainErrorAsync(http, 400, "bad request: invalid request format").ConfigureAwait(false);
                return;
            }
            string nameStr = parts[0];
            string numberStr = parts[1];
            string format = parts[2];
            requestJson = string.IsNullOrEmpty(parts[3]) ? "{}" : parts[3];
            readable = format == "readable";

            if (string.IsNullOrEmpty(numberStr))
            {
                if (!_byName.TryGetValue(nameStr, out var list) || list.Count == 0)
                {
                    await WritePlainErrorAsync(http, 400, $"bad request: method not found: {nameStr}").ConfigureAwait(false);
                    return;
                }
                if (list.Count > 1)
                {
                    await WritePlainErrorAsync(http, 400, $"bad request: ambiguous method name: {nameStr}").ConfigureAwait(false);
                    return;
                }
                method = list[0];
            }
            else
            {
                if (!int.TryParse(numberStr, out int num))
                {
                    await WritePlainErrorAsync(http, 400, "bad request: can't parse method number").ConfigureAwait(false);
                    return;
                }
                if (!_byNum.TryGetValue(num, out method))
                {
                    await WritePlainErrorAsync(http, 400, $"bad request: method not found: {nameStr}; number: {num}").ConfigureAwait(false);
                    return;
                }
            }
        }

        if (method!.InvokeUnaryJson is null)
        {
            await WritePlainErrorAsync(http, 400, $"bad request: '{method.Descriptor.Name}' is a streaming method and requires application/skir").ConfigureAwait(false);
            return;
        }

        Headers requestHeaders = ExtractIncomingHeaders(http.Request.Headers);
        TimeSpan? timeout = WireProtocol.ParseTimeoutHeader(
            http.Request.Headers["skir-timeout"].FirstOrDefault());
        DateTimeOffset? deadline = timeout.HasValue ? DateTimeOffset.UtcNow + timeout.Value : null;

        using var deadlineCts = timeout.HasValue ? new CancellationTokenSource(timeout.Value) : null;
        using var callCts = deadlineCts is not null
            ? CancellationTokenSource.CreateLinkedTokenSource(http.RequestAborted, deadlineCts.Token)
            : CancellationTokenSource.CreateLinkedTokenSource(http.RequestAborted);

        TAuthMeta auth;
        try
        {
            auth = _options.AuthExtractor is not null
                ? await _options.AuthExtractor(requestHeaders).ConfigureAwait(false)
                : default!;
        }
        catch (RpcException rpcEx)
        {
            await WriteRpcExceptionHttpAsync(http, rpcEx).ConfigureAwait(false);
            return;
        }
        catch (Exception)
        {
            await WritePlainErrorAsync(http, 500, "server error").ConfigureAwait(false);
            return;
        }

        var ctx = new ServerCallContext<TAuthMeta>(
            method.Descriptor,
            auth,
            requestHeaders,
            deadline,
            callCts.Token,
            http.Connection.RemoteIpAddress is not null ? $"{http.Connection.RemoteIpAddress}:{http.Connection.RemotePort}" : null,
            http.Connection.ClientCertificate,
            () => ValueTask.CompletedTask);

        try
        {
            string respJson = await method.InvokeUnaryJson(
                requestJson,
                _options.KeepUnrecognizedValues,
                _options.MaxNestingDepth,
                readable,
                ctx).ConfigureAwait(false);

            http.Response.StatusCode = StatusCodes.Status200OK;
            http.Response.ContentType = "application/json";
            foreach (var kv in ctx.ResponseHeaders.Build().ToMultiMap())
            {
                if (!WireProtocol.ReservedProtocolHeaders.Contains(kv.Key))
                    http.Response.Headers[kv.Key] = kv.Value.ToArray();
            }
            await http.Response.WriteAsync(respJson, callCts.Token).ConfigureAwait(false);
        }
        catch (RpcException rpcEx)
        {
            _options.ErrorLogger?.Invoke(new ServerErrorInfo<TAuthMeta>
            {
                Error = rpcEx,
                Method = method.Descriptor,
                Context = ctx,
            });
            await WriteRpcExceptionHttpAsync(http, rpcEx).ConfigureAwait(false);
        }
#pragma warning disable CS0618
        catch (ServiceError svcErr)
        {
            _options.ErrorLogger?.Invoke(new ServerErrorInfo<TAuthMeta>
            {
                Error = svcErr,
                Method = method.Descriptor,
                Context = ctx,
            });
            await WritePlainErrorAsync(http, (int)svcErr.StatusCode, svcErr.Message).ConfigureAwait(false);
        }
#pragma warning restore CS0618
        catch (OperationCanceledException)
        {
            if (deadlineCts is not null && deadlineCts.IsCancellationRequested && !http.RequestAborted.IsCancellationRequested)
                await WritePlainErrorAsync(http, 504, $"Deadline exceeded for '{method.Descriptor.Name}'").ConfigureAwait(false);
            else
                await WritePlainErrorAsync(http, 499, "Call cancelled").ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            var errInfo = new ServerErrorInfo<TAuthMeta>
            {
                Error = ex,
                Method = method.Descriptor,
                Context = ctx,
            };
            _options.ErrorLogger?.Invoke(errInfo);
            bool expose = _options.CanSendUnknownErrorMessage?.Invoke(errInfo) ?? false;
            await WritePlainErrorAsync(http, 500, expose ? $"server error: {ex.Message}" : "server error").ConfigureAwait(false);
        }
    }

    private bool TryResolveMethodNode(JsonNode methodNode, out RegisteredMethod? method, out string? error)
    {
        method = null;
        error = null;
        if (methodNode is JsonValue val)
        {
            if (val.TryGetValue<int>(out int num))
            {
                if (_byNum.TryGetValue(num, out method))
                    return true;
                error = $"bad request: method not found: {num}";
                return false;
            }
            if (val.TryGetValue<string>(out string? name) && name is not null)
            {
                if (_byName.TryGetValue(name, out var list) && list.Count == 1)
                {
                    method = list[0];
                    return true;
                }
                error = list is { Count: > 1 }
                    ? $"bad request: ambiguous method name: {name}"
                    : $"bad request: method not found: {name}";
                return false;
            }
        }
        error = "bad request: 'method' field must be a string or integer";
        return false;
    }

    private string BuildListJson()
    {
        var entries = _byNum.Values
            .Where(m => m.Descriptor.Number != -1 && m.Descriptor.Number != -2)
            .OrderBy(m => m.Descriptor.Number)
            .ToList();

        var methods = new JsonArray();
        foreach (var entry in entries)
        {
            var obj = new JsonObject
            {
                ["method"] = entry.Descriptor.Name,
                ["number"] = entry.Descriptor.Number,
                ["request"] = JsonNode.Parse(entry.RequestTypeDescriptorJson),
                ["response"] = JsonNode.Parse(entry.ResponseTypeDescriptorJson),
                ["requestStream"] = entry.Descriptor.RequestStream,
                ["responseStream"] = entry.Descriptor.ResponseStream,
            };
            if (!string.IsNullOrEmpty(entry.Descriptor.Doc))
                obj["doc"] = entry.Descriptor.Doc;
            methods.Add(obj);
        }

        var root = new JsonObject { ["methods"] = methods };
        return root.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
    }

    private IAsyncEnumerable<object?> ExecuteThroughInterceptors(
        ServerCallContext<TAuthMeta> ctx,
        IAsyncEnumerable<object?> requests,
        Func<IAsyncEnumerable<object?>, ServerCallContext<TAuthMeta>, Task<IAsyncEnumerable<object?>>> terminal)
    {
        Func<IAsyncEnumerable<object?>, IAsyncEnumerable<object?>> pipeline =
            reqs => UnwrapAsync(terminal(reqs, ctx));

        for (int i = _interceptors.Count - 1; i >= 0; i--)
        {
            var interceptor = _interceptors[i];
            var next = pipeline;
            pipeline = reqs => interceptor(new ServerInterceptCall<TAuthMeta>(ctx, reqs), next);
        }

        return pipeline(requests);
    }

    private static async IAsyncEnumerable<object?> UnwrapAsync(
        Task<IAsyncEnumerable<object?>> streamTask,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        IAsyncEnumerable<object?> stream = await streamTask.ConfigureAwait(false);
        await foreach (var item in stream.WithCancellation(cancellationToken).ConfigureAwait(false))
        {
            yield return item;
        }
    }

    private static async IAsyncEnumerable<object?> ReadIncomingFramesAsync(
        Stream bodyStream,
        ICompressionCodec codec,
        RegisteredMethod method,
        int maxReceiveMessageBytes,
        bool keepUnrecognizedValues,
        int maxNestingDepth,
        [EnumeratorCancellation] CancellationToken cancellationToken)
    {
        var decoder = new FrameDecoder(maxReceiveMessageBytes, codec);
        byte[] buf = new byte[16384];
        while (true)
        {
            int read = await bodyStream.ReadAsync(buf, cancellationToken).ConfigureAwait(false);
            if (read == 0)
                break;

            var frames = decoder.Push(buf.AsSpan(0, read));
            foreach (var frame in frames)
            {
                if (frame.IsEndStream)
                    continue;
                yield return method.DeserializeRequest(frame.MessagePayload!, keepUnrecognizedValues, maxNestingDepth);
            }
        }
        decoder.Finish();
    }

    private static async Task<TRequest> ReadSingleRequestAsync<TRequest>(
        IAsyncEnumerable<TRequest> reqs,
        string methodName)
    {
        await using var e = reqs.GetAsyncEnumerator();
        if (!await e.MoveNextAsync().ConfigureAwait(false))
            throw new RpcException(RpcErrorCode.InvalidArgument, $"Missing request message for '{methodName}'");
        return e.Current;
    }

    private static async Task<T> ReadSingleObjectAsync<T>(
        IAsyncEnumerable<object?> items,
        string methodName)
    {
        await using var e = items.GetAsyncEnumerator();
        if (!await e.MoveNextAsync().ConfigureAwait(false))
            throw new RpcException(RpcErrorCode.Internal, $"Missing message for '{methodName}'");
        return (T)e.Current!;
    }

    private static async IAsyncEnumerable<T> SingleItemAsync<T>(T item)
    {
        yield return item;
        await Task.CompletedTask;
    }

    private static async IAsyncEnumerable<object?> SingleObjectAsync(object? item)
    {
        yield return item;
        await Task.CompletedTask;
    }

    private static async IAsyncEnumerable<T> CastAsync<T>(
        IAsyncEnumerable<object?> source,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        await foreach (var item in source.WithCancellation(cancellationToken).ConfigureAwait(false))
        {
            yield return (T)item!;
        }
    }

    private static async IAsyncEnumerable<object?> BoxAsync<T>(
        IAsyncEnumerable<T> source,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        await foreach (var item in source.WithCancellation(cancellationToken).ConfigureAwait(false))
        {
            yield return item;
        }
    }

    private static Headers ExtractIncomingHeaders(IHeaderDictionary raw)
    {
        var list = new List<KeyValuePair<string, IEnumerable<string>>>(raw.Count);
        foreach (var kv in raw)
        {
            var vals = new List<string>(kv.Value.Count);
            foreach (string? v in kv.Value)
            {
                if (v is not null)
                    vals.Add(v);
            }
            list.Add(new KeyValuePair<string, IEnumerable<string>>(kv.Key, vals));
        }
        return WireProtocol.FilterIncomingHeaders(list);
    }

    private void ApplyCorsHeaders(HttpResponse response)
    {
        response.Headers["Access-Control-Allow-Origin"] = _options.CorsAllowOrigin;
        response.Headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS";
        response.Headers["Access-Control-Allow-Headers"] =
            "content-type, skir-encoding, skir-accept-encoding, skir-timeout, authorization, *";
        response.Headers["Access-Control-Expose-Headers"] =
            "content-type, skir-encoding, skir-accept-encoding, skir-status, skir-message, skir-error-details-bin, skir-status-details-bin";
    }

    private static async Task WriteRpcExceptionHttpAsync(HttpContext http, RpcException rpcEx)
    {
        http.Response.StatusCode = rpcEx.Code.ToHttpStatus();
        http.Response.ContentType = "text/plain; charset=utf-8";
        http.Response.Headers["skir-status"] = rpcEx.Code.ToWireNumber().ToString();
        http.Response.Headers["skir-message"] = RpcException.EncodeStatusMessage(rpcEx.Message);
        if (rpcEx.RawDetails.Count > 0)
            http.Response.Headers["skir-error-details-bin"] = RpcException.EncodeErrorDetailsBase64(rpcEx.RawDetails);
        foreach (var kv in rpcEx.Headers.ToMultiMap())
        {
            if (!WireProtocol.ReservedProtocolHeaders.Contains(kv.Key))
                http.Response.Headers[kv.Key] = kv.Value.ToArray();
        }
        await http.Response.WriteAsync(rpcEx.Message).ConfigureAwait(false);
    }

    private static async Task WritePlainErrorAsync(HttpContext http, int statusCode, string message)
    {
        http.Response.StatusCode = statusCode;
        http.Response.ContentType = "text/plain; charset=utf-8";
        await http.Response.WriteAsync(message).ConfigureAwait(false);
    }

    private static string NormalizeBasePath(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw) || raw == "/")
            return string.Empty;
        string trimmed = raw.Trim().TrimEnd('/');
        return trimmed.StartsWith('/') ? trimmed : "/" + trimmed;
    }

    private static string? StripBasePath(string requestPath, string basePath)
    {
        if (string.IsNullOrEmpty(basePath))
            return requestPath;
        if (string.Equals(requestPath, basePath, StringComparison.Ordinal))
            return string.Empty;
        if (requestPath.StartsWith(basePath + "/", StringComparison.Ordinal))
            return requestPath[basePath.Length..];
        return null;
    }

    private static IPAddress ResolveBindAddress(string host)
    {
        if (string.IsNullOrWhiteSpace(host) || host == "127.0.0.1" || host == "localhost")
            return IPAddress.Loopback;
        if (host == "::1")
            return IPAddress.IPv6Loopback;
        if (host == "0.0.0.0")
            return IPAddress.Any;
        if (host == "::")
            return IPAddress.IPv6Any;
        return IPAddress.Parse(host);
    }

    private static bool ValidateCertAgainstCas(X509Certificate2 cert, X509Certificate2Collection cas)
    {
        using var chain = new X509Chain();
        chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
        chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
        chain.ChainPolicy.CustomTrustStore.AddRange(cas);
        return chain.Build(cert);
    }

    private static string BuildStudioHtml(string jsUrl)
    {
        string safe = jsUrl
            .Replace("&", "&amp;", StringComparison.Ordinal)
            .Replace("\"", "&#34;", StringComparison.Ordinal)
            .Replace("<", "&lt;", StringComparison.Ordinal)
            .Replace(">", "&gt;", StringComparison.Ordinal);
        return $"<!DOCTYPE html><html>\n  <head>\n    <meta charset=\"utf-8\" />\n    <title>RPC Studio</title>\n    <link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>%F0%9F%90%99</text></svg>\">\n    <script src=\"{safe}\"></script>\n  </head>\n  <body style=\"margin: 0; padding: 0;\">\n    <skir-studio-app></skir-studio-app>\n  </body>\n</html>";
    }

    private sealed record RegisteredMethod(
        IAnyMethod Descriptor,
        string RequestTypeDescriptorJson,
        string ResponseTypeDescriptorJson,
        Func<byte[], bool, int, object?> DeserializeRequest,
        Func<object?, byte[]> SerializeResponse,
        Func<IAsyncEnumerable<object?>, ServerCallContext<TAuthMeta>, Task<IAsyncEnumerable<object?>>> InvokeFramed,
        Func<string, bool, int, bool, ServerCallContext<TAuthMeta>, Task<string>>? InvokeUnaryJson);
}

/// <summary>
/// Non-generic <see cref="RpcServer{TAuthMeta}"/> convenience subclass for servers that do not
/// require custom authentication metadata.
/// </summary>
public sealed class RpcServer : RpcServer<object?>
{
    /// <summary>Creates a new <see cref="RpcServer"/> with no custom auth metadata.</summary>
    public RpcServer(RpcServerOptions<object?>? options = null)
        : base(options)
    {
    }
}
