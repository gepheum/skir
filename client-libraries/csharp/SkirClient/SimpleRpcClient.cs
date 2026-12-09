using System.Net.Http.Headers;

namespace SkirClient;

/// <summary>
/// Configuration options for <see cref="SimpleRpcClient"/>.
/// </summary>
public sealed class SimpleRpcClientOptions
{
    /// <summary>Default HTTP headers sent on every outgoing RPC.</summary>
    public Headers DefaultHeaders { get; init; } = Headers.Empty;

    /// <summary>
    /// Default per-call timeout if neither <see cref="SimpleCallOptions.Timeout"/>
    /// nor <see cref="SimpleCallOptions.Deadline"/> is specified on the call.
    /// </summary>
    public TimeSpan? DefaultTimeout { get; init; }

    /// <summary>
    /// Whether to keep unrecognized values when deserializing responses. Defaults to <see langword="true"/>.
    /// </summary>
    public bool KeepUnrecognizedValues { get; init; } = true;

    /// <summary>
    /// Optional custom <see cref="HttpClient"/> instance. When provided, the caller retains ownership
    /// and <see cref="SimpleRpcClient.Dispose"/> will not dispose it.
    /// </summary>
    public HttpClient? HttpClient { get; init; }
}

/// <summary>
/// Per-call options for <see cref="SimpleRpcClient.InvokeRemoteAsync{TRequest, TResponse}"/>.
/// </summary>
public sealed class SimpleCallOptions
{
    /// <summary>
    /// Additional per-call HTTP headers overriding matching keys from
    /// <see cref="SimpleRpcClientOptions.DefaultHeaders"/>.
    /// </summary>
    public Headers? Headers { get; init; }

    /// <summary>Relative timeout for this call.</summary>
    public TimeSpan? Timeout { get; init; }

    /// <summary>Absolute UTC deadline for this call.</summary>
    public DateTimeOffset? Deadline { get; init; }

    /// <summary>Optional callback invoked once HTTP response headers arrive.</summary>
    public Action<Headers>? OnHeaders { get; init; }

    /// <summary>Cancellation token for this call.</summary>
    public CancellationToken CancellationToken { get; init; }
}

/// <summary>
/// Simple HTTP/1.1 SkirRPC unary client built on <see cref="System.Net.Http.HttpClient"/>.
/// <para>
/// Compatible with both HTTP/1.1 (<see cref="Service{TMeta}"/>) and HTTP/2 (<c>RpcServer</c> in
/// <c>SkirRpc</c>) SkirRPC services. For streaming RPCs, HTTP/2 multiplexing, message compression,
/// interceptors, trailing headers, and typed <see cref="RpcException"/> details over streaming
/// calls, use <c>StreamingRpcClient</c> in <c>SkirRpc</c>.
/// </para>
/// </summary>
public sealed class SimpleRpcClient : IDisposable
{
    private readonly Uri _serviceUri;
    private readonly Headers _defaultHeaders;
    private readonly TimeSpan? _defaultTimeout;
    private readonly bool _keepUnrecognizedValues;
    private readonly HttpClient _httpClient;
    private readonly bool _ownsHttpClient;
    private bool _disposed;

    /// <summary>
    /// Creates a new <see cref="SimpleRpcClient"/> targeting <paramref name="serviceUrl"/>.
    /// </summary>
    /// <param name="serviceUrl">
    /// Base <c>http://</c> or <c>https://</c> URL of the SkirRPC service endpoint (must not contain
    /// a query string or fragment).
    /// </param>
    /// <param name="options">Optional client configuration.</param>
    public SimpleRpcClient(string serviceUrl, SimpleRpcClientOptions? options = null)
    {
        if (string.IsNullOrWhiteSpace(serviceUrl))
            throw new ArgumentException("Service URL must not be empty.", nameof(serviceUrl));

        if (!Uri.TryCreate(serviceUrl, UriKind.Absolute, out Uri? uri))
            throw new ArgumentException($"Invalid service URL: '{serviceUrl}'.", nameof(serviceUrl));

        string scheme = uri.Scheme.ToLowerInvariant();
        if (scheme != "http" && scheme != "https")
            throw new ArgumentException("Service URL must start with http:// or https://.", nameof(serviceUrl));

        if (string.IsNullOrEmpty(uri.Host))
            throw new ArgumentException("Service URL must include a hostname.", nameof(serviceUrl));

        if (!string.IsNullOrEmpty(uri.Query) || !string.IsNullOrEmpty(uri.Fragment))
            throw new ArgumentException("Service URL must not contain a query string or fragment.", nameof(serviceUrl));

        _serviceUri = uri;
        options ??= new SimpleRpcClientOptions();
        _defaultHeaders = options.DefaultHeaders ?? Headers.Empty;
        _defaultTimeout = options.DefaultTimeout;
        _keepUnrecognizedValues = options.KeepUnrecognizedValues;

        if (options.HttpClient is not null)
        {
            _httpClient = options.HttpClient;
            _ownsHttpClient = false;
        }
        else
        {
            _httpClient = new HttpClient { Timeout = Timeout.InfiniteTimeSpan };
            _ownsHttpClient = true;
        }
    }

    /// <summary>
    /// Invokes <paramref name="method"/> on the remote service over HTTP/1.1 <c>POST</c>.
    /// </summary>
    public async Task<TResponse> InvokeRemoteAsync<TRequest, TResponse>(
        Method<TRequest, TResponse> method,
        TRequest request,
        SimpleCallOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(method);

        CancellationToken userCt = cancellationToken;
        if (options is not null && options.CancellationToken.CanBeCanceled)
        {
            if (userCt.CanBeCanceled)
            {
                using var linkedUser = CancellationTokenSource.CreateLinkedTokenSource(userCt, options.CancellationToken);
                return await InvokeCoreAsync(method, request, options, linkedUser.Token).ConfigureAwait(false);
            }
            userCt = options.CancellationToken;
        }

        return await InvokeCoreAsync(method, request, options, userCt).ConfigureAwait(false);
    }

    private async Task<TResponse> InvokeCoreAsync<TRequest, TResponse>(
        Method<TRequest, TResponse> method,
        TRequest request,
        SimpleCallOptions? options,
        CancellationToken userCt)
    {
        if (userCt.IsCancellationRequested)
            throw new RpcException(RpcErrorCode.Cancelled, $"Call to '{method.Name}' cancelled before start");

        TimeSpan? effectiveTimeout = ResolveTimeout(method.Name, options?.Timeout, options?.Deadline, _defaultTimeout);
        Headers mergedHeaders = _defaultHeaders.OverriddenWith(options?.Headers);

        string requestJson = method.RequestSerializer.ToJson(request, readable: false);
        string wireBody = $"{method.Name}:{method.Number}::{requestJson}";

        using var requestMessage = new HttpRequestMessage(HttpMethod.Post, _serviceUri)
        {
            Content = new StringContent(wireBody)
        };
        requestMessage.Content.Headers.ContentType = new MediaTypeHeaderValue("text/plain")
        {
            CharSet = "utf-8",
        };

        foreach (var kv in mergedHeaders.Entries)
        {
            if (string.Equals(kv.Key, "content-type", StringComparison.OrdinalIgnoreCase))
                continue;
            requestMessage.Headers.TryAddWithoutValidation(kv.Key, kv.Value);
        }

        CancellationTokenSource? timeoutCts = null;
        CancellationTokenSource? linkedCts = null;
        CancellationToken effectiveCt = userCt;

        if (effectiveTimeout.HasValue)
        {
            long timeoutMs = Math.Max(1L, (long)Math.Ceiling(effectiveTimeout.Value.TotalMilliseconds));
            requestMessage.Headers.Remove("skir-timeout");
            requestMessage.Headers.TryAddWithoutValidation("skir-timeout", FormatTimeoutHeader(timeoutMs));

            timeoutCts = new CancellationTokenSource(effectiveTimeout.Value);
            linkedCts = userCt.CanBeCanceled
                ? CancellationTokenSource.CreateLinkedTokenSource(userCt, timeoutCts.Token)
                : timeoutCts;
            effectiveCt = linkedCts.Token;
        }

        try
        {
            HttpResponseMessage response;
            try
            {
                response = await _httpClient.SendAsync(requestMessage, effectiveCt).ConfigureAwait(false);
            }
            catch (OperationCanceledException ex)
            {
                if (timeoutCts is not null && timeoutCts.IsCancellationRequested && !userCt.IsCancellationRequested)
                {
                    throw new RpcException(
                        RpcErrorCode.DeadlineExceeded,
                        $"Deadline exceeded calling '{method.Name}'",
                        innerException: ex);
                }
                throw new RpcException(
                    RpcErrorCode.Cancelled,
                    $"Call to '{method.Name}' cancelled",
                    innerException: ex);
            }
            catch (HttpRequestException ex)
            {
                throw new RpcException(
                    RpcErrorCode.Unavailable,
                    $"Network error invoking '{method.Name}': {ex.Message}",
                    innerException: ex);
            }

            using (response)
            {
                Headers responseHeaders = ExtractResponseHeaders(response);
                options?.OnHeaders?.Invoke(responseHeaders);

                string responseBody;
                try
                {
                    responseBody = await response.Content.ReadAsStringAsync(effectiveCt).ConfigureAwait(false);
                }
                catch (OperationCanceledException ex)
                {
                    if (timeoutCts is not null && timeoutCts.IsCancellationRequested && !userCt.IsCancellationRequested)
                    {
                        throw new RpcException(
                            RpcErrorCode.DeadlineExceeded,
                            $"Deadline exceeded reading response for '{method.Name}'",
                            headers: responseHeaders,
                            innerException: ex);
                    }
                    throw new RpcException(
                        RpcErrorCode.Cancelled,
                        $"Call to '{method.Name}' cancelled while reading response",
                        headers: responseHeaders,
                        innerException: ex);
                }
                catch (Exception ex)
                {
                    throw new RpcException(
                        RpcErrorCode.Unavailable,
                        $"Network error reading response for '{method.Name}': {ex.Message}",
                        headers: responseHeaders,
                        innerException: ex);
                }

                if (response.IsSuccessStatusCode)
                {
                    try
                    {
                        return method.ResponseSerializer.FromJson(
                            responseBody,
                            keepUnrecognizedValues: _keepUnrecognizedValues);
                    }
                    catch (Exception ex)
                    {
                        throw new RpcException(
                            RpcErrorCode.Internal,
                            $"Failed to decode response for '{method.Name}': {ex.Message}",
                            headers: responseHeaders,
                            innerException: ex);
                    }
                }

                throw DecodeHttpError(response, responseHeaders, responseBody);
            }
        }
        finally
        {
            if (linkedCts is not null && !ReferenceEquals(linkedCts, timeoutCts))
                linkedCts.Dispose();
            timeoutCts?.Dispose();
        }
    }

    private static RpcException DecodeHttpError(
        HttpResponseMessage response,
        Headers responseHeaders,
        string responseBody)
    {
        int httpStatus = (int)response.StatusCode;
        string? rawStatus = responseHeaders.GetFirst("skir-status");
        RpcErrorCode code = RpcErrorCodeExtensions.TryParse(rawStatus, out var parsed)
            ? parsed
            : RpcErrorCodeExtensions.FromHttpStatus(httpStatus);

        string? rawMessage = responseHeaders.GetFirst("skir-message");
        string message;
        if (!string.IsNullOrEmpty(rawMessage))
        {
            message = RpcException.DecodeStatusMessage(rawMessage);
        }
        else
        {
            string trimmed = responseBody.Trim();
            message = trimmed.Length > 0 ? trimmed : $"HTTP status {httpStatus}";
        }

        IReadOnlyList<PackedErrorDetail>? details = null;
        string? detailsB64 = responseHeaders.GetFirst("skir-error-details-bin")
            ?? responseHeaders.GetFirst("skir-status-details-bin");
        if (!string.IsNullOrEmpty(detailsB64))
        {
            try
            {
                details = RpcException.DecodeErrorDetailsBase64(detailsB64);
            }
            catch
            {
                // Ignore malformed error details header.
            }
        }

        return new RpcException(code, message, headers: responseHeaders, details: details);
    }

    private static Headers ExtractResponseHeaders(HttpResponseMessage response)
    {
        var builder = new Headers.Builder();
        foreach (var h in response.Headers)
        {
            foreach (string v in h.Value)
                builder.Append(h.Key, v);
        }
        foreach (var h in response.Content.Headers)
        {
            foreach (string v in h.Value)
                builder.Append(h.Key, v);
        }
        return builder.Build();
    }

    private static TimeSpan? ResolveTimeout(
        string methodName,
        TimeSpan? callTimeout,
        DateTimeOffset? callDeadline,
        TimeSpan? defaultTimeout)
    {
        DateTimeOffset now = DateTimeOffset.UtcNow;
        DateTimeOffset? effectiveDeadline = null;

        if (callDeadline.HasValue)
            effectiveDeadline = callDeadline.Value;

        if (callTimeout.HasValue)
        {
            DateTimeOffset candidate = now + callTimeout.Value;
            effectiveDeadline = effectiveDeadline.HasValue && effectiveDeadline.Value < candidate
                ? effectiveDeadline.Value
                : candidate;
        }
        else if (!effectiveDeadline.HasValue && defaultTimeout.HasValue)
        {
            effectiveDeadline = now + defaultTimeout.Value;
        }

        if (!effectiveDeadline.HasValue)
            return null;

        TimeSpan remaining = effectiveDeadline.Value - now;
        if (remaining <= TimeSpan.Zero)
        {
            throw new RpcException(
                RpcErrorCode.DeadlineExceeded,
                $"Deadline exceeded before calling '{methodName}'");
        }

        return remaining;
    }

    private static string FormatTimeoutHeader(long timeoutMs)
    {
        long clampedMs = Math.Max(1L, timeoutMs);
        if (clampedMs < 100_000_000L)
            return $"{clampedMs}m";
        long seconds = (clampedMs + 999L) / 1000L;
        if (seconds < 100_000_000L)
            return $"{seconds}S";
        long minutes = (seconds + 59L) / 60L;
        if (minutes < 100_000_000L)
            return $"{minutes}M";
        long hours = Math.Min(99_999_999L, (minutes + 59L) / 60L);
        return $"{hours}H";
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
            return;
        if (_ownsHttpClient)
            _httpClient.Dispose();
        _disposed = true;
    }
}
