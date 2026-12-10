using System.Text.Json;
using System.Text.Json.Nodes;
using SkirClient.Internal;

namespace SkirClient;

/// <summary>
/// HTTP-style response returned by <see cref="Service{TMeta}.HandleRequest(string, TMeta)"/>.
/// </summary>
public sealed class RawResponse
{
    /// <summary>Response body to send to the caller.</summary>
    public required string Data { get; init; }

    /// <summary>HTTP status code to send to the caller.</summary>
    public required ushort StatusCode { get; init; }

    /// <summary>HTTP content type for <see cref="Data"/>.</summary>
    public required string ContentType { get; init; }

    /// <summary>
    /// Optional structured HTTP headers (for example <c>skir-status</c>, <c>skir-message</c>,
    /// and <c>skir-error-details-bin</c> on <see cref="RpcException"/> errors).
    /// </summary>
    public Headers Headers { get; init; } = Headers.Empty;

    internal static RawResponse OkJson(string data) => new()
    {
        Data = data,
        StatusCode = 200,
        ContentType = "application/json",
    };

    internal static RawResponse OkHtml(string data) => new()
    {
        Data = data,
        StatusCode = 200,
        ContentType = "text/html; charset=utf-8",
    };

    internal static RawResponse BadRequest(string msg) => new()
    {
        Data = msg,
        StatusCode = 400,
        ContentType = "text/plain; charset=utf-8",
    };

    internal static RawResponse NotFound(string msg) => new()
    {
        Data = msg,
        StatusCode = 404,
        ContentType = "text/plain; charset=utf-8",
    };

    internal static RawResponse ServerError(string msg, ushort statusCode, Headers? headers = null) => new()
    {
        Data = msg,
        StatusCode = statusCode,
        ContentType = "text/plain; charset=utf-8",
        Headers = headers ?? Headers.Empty,
    };
}

/// <summary>
/// HTTP error status values allowed in <see cref="ServiceError"/>.
/// </summary>
public enum HttpErrorCode : ushort
{
    _400_BadRequest = 400,
    _401_Unauthorized = 401,
    _402_PaymentRequired = 402,
    _403_Forbidden = 403,
    _404_NotFound = 404,
    _405_MethodNotAllowed = 405,
    _406_NotAcceptable = 406,
    _407_ProxyAuthenticationRequired = 407,
    _408_RequestTimeout = 408,
    _409_Conflict = 409,
    _410_Gone = 410,
    _411_LengthRequired = 411,
    _412_PreconditionFailed = 412,
    _413_ContentTooLarge = 413,
    _414_UriTooLong = 414,
    _415_UnsupportedMediaType = 415,
    _416_RangeNotSatisfiable = 416,
    _417_ExpectationFailed = 417,
    _418_ImATeapot = 418,
    _421_MisdirectedRequest = 421,
    _422_UnprocessableContent = 422,
    _423_Locked = 423,
    _424_FailedDependency = 424,
    _425_TooEarly = 425,
    _426_UpgradeRequired = 426,
    _428_PreconditionRequired = 428,
    _429_TooManyRequests = 429,
    _431_RequestHeaderFieldsTooLarge = 431,
    _451_UnavailableForLegalReasons = 451,
    _500_InternalServerError = 500,
    _501_NotImplemented = 501,
    _502_BadGateway = 502,
    _503_ServiceUnavailable = 503,
    _504_GatewayTimeout = 504,
    _505_HttpVersionNotSupported = 505,
    _506_VariantAlsoNegotiates = 506,
    _507_InsufficientStorage = 507,
    _508_LoopDetected = 508,
    _510_NotExtended = 510,
    _511_NetworkAuthenticationRequired = 511,
}

/// <summary>
/// Legacy exception thrown by service method implementations to return a specific
/// HTTP error to the caller. Prefer <see cref="RpcException"/> for new code.
/// </summary>
[Obsolete("Use RpcException instead.")]
public sealed class ServiceError : Exception
{
    /// <summary>The HTTP status code returned by the service.</summary>
    public HttpErrorCode StatusCode { get; }

    /// <summary>
    /// Creates a service error that will be returned by
    /// <see cref="Service{TMeta}.HandleRequest(string, TMeta)"/>.
    /// </summary>
    public ServiceError(HttpErrorCode statusCode, string message, Exception? source = null)
        : base(message, source)
    {
        StatusCode = statusCode;
    }
}

/// <summary>
/// Context passed to the service error logger and error visibility policy.
/// </summary>
public sealed class MethodErrorInfo<TMeta>
{
    /// <summary>The exception thrown while executing the method.</summary>
    public required Exception Error { get; init; }

    /// <summary>The method name as declared in generated <c>Methods</c>.</summary>
    public required string MethodName { get; init; }

    /// <summary>The raw JSON request payload for the method invocation.</summary>
    public required string RawRequest { get; init; }

    /// <summary>The metadata object passed to <see cref="Service{TMeta}.HandleRequest(string, TMeta)"/>.</summary>
    public required TMeta RequestMeta { get; init; }
}

/// <summary>
/// Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an existing
/// HTTP/1.1 server, router, or serverless handler (ASP.NET Core, Azure Functions, AWS Lambda, etc.).
/// For a standalone HTTP/2 + streaming server, see <c>RpcServer</c> in <c>SkirRpc</c>.
/// <para>
/// <b>Handling Request Metadata</b>
/// </para>
/// <para>
/// <typeparamref name="TMeta"/> carries per-request metadata (such as authentication context or
/// request headers) from your HTTP framework into every method handler. Two common patterns:
/// </para>
/// <list type="number">
/// <item>
/// <description>
/// <b>Approach 1 (Framework request/headers directly):</b> Use <c>HttpRequest</c> or
/// <see cref="Headers"/> directly as <typeparamref name="TMeta"/> for quick prototyping.
/// </description>
/// </item>
/// <item>
/// <description>
/// <b>Approach 2 (Custom metadata record):</b> Define a small domain record (e.g.
/// <c>record RequestMeta(string UserId, bool IsAdmin)</c>) extracted once in your HTTP adapter.
/// This decouples method implementations from the web framework for easy unit testing; handlers
/// can throw <see cref="RpcException"/> for structured client errors.
/// </description>
/// </item>
/// </list>
/// <para>
/// <b>Embedded <see cref="Service{TMeta}"/> (<c>SkirClient</c>) vs Standalone <c>RpcServer</c> (<c>SkirRpc</c>)</b>
/// </para>
/// <para>
/// Use <see cref="Service{TMeta}"/> when you already have an HTTP/1.1 router or serverless handler
/// and only need unary RPCs with zero extra dependencies. Use <c>RpcServer</c> in <c>SkirRpc</c>
/// when you want a standalone single-port HTTP/2 + HTTP/1.1 server with all 4 streaming modes,
/// message compression, interceptors, trailing headers, typed error details, and built-in health checking.
/// </para>
/// </summary>
public sealed class Service<TMeta>
{
    private readonly bool _keepUnrecognizedValues;
    private readonly int _maxNestingDepth;
    private readonly Func<MethodErrorInfo<TMeta>, bool> _canSendUnknownErrorMessage;
    private readonly Action<MethodErrorInfo<TMeta>> _errorLogger;
    private readonly string _studioAppJsUrl;
    private readonly bool _exposeSchema;
    private readonly Dictionary<long, MethodEntry<TMeta>> _byNum;
    private readonly Dictionary<string, long> _byName;

    internal Service(
        bool keepUnrecognizedValues,
        int maxNestingDepth,
        Func<MethodErrorInfo<TMeta>, bool> canSendUnknownErrorMessage,
        Action<MethodErrorInfo<TMeta>> errorLogger,
        string studioAppJsUrl,
        bool exposeSchema,
        Dictionary<long, MethodEntry<TMeta>> byNum,
        Dictionary<string, long> byName)
    {
        _keepUnrecognizedValues = keepUnrecognizedValues;
        _maxNestingDepth = maxNestingDepth;
        _canSendUnknownErrorMessage = canSendUnknownErrorMessage;
        _errorLogger = errorLogger;
        _studioAppJsUrl = studioAppJsUrl;
        _exposeSchema = exposeSchema;
        _byNum = byNum;
        _byName = byName;
    }

    /// <summary>
    /// Handles one HTTP/1.1 unary RPC request and returns an HTTP-style response.
    /// <para>
    /// For GET routes, pass the decoded query string as <paramref name="body"/>.
    /// For POST routes, pass the request body text.
    /// </para>
    /// <para>
    /// The special bodies <c>""</c>, <c>"studio"</c>, and <c>"list"</c> are reserved
    /// for built-in debug and discovery pages.
    /// </para>
    /// </summary>
    public async Task<RawResponse> HandleRequest(string body, TMeta meta)
    {
        switch (body)
        {
            case "":
            case "studio":
                return _exposeSchema ? ServeStudio(_studioAppJsUrl) : RawResponse.NotFound("not found");
            case "list":
                return _exposeSchema ? ServeList() : RawResponse.NotFound("not found");
        }

        char first = body.Length == 0 ? ' ' : body[0];
        if (first == '{' || char.IsWhiteSpace(first))
            return await HandleJsonRequest(body, meta).ConfigureAwait(false);

        return await HandleColonRequest(body, meta).ConfigureAwait(false);
    }

    private RawResponse ServeList()
    {
        var entries = new List<MethodEntry<TMeta>>(_byNum.Values);
        entries.Sort((a, b) => a.Number.CompareTo(b.Number));

        var methods = new JsonArray();
        foreach (var entry in entries)
        {
            var obj = new JsonObject
            {
                ["method"] = entry.Name,
                ["number"] = entry.Number,
                ["request"] = ParseJsonOrNull(entry.RequestTypeDescriptorJson),
                ["response"] = ParseJsonOrNull(entry.ResponseTypeDescriptorJson),
            };
            if (!string.IsNullOrEmpty(entry.Doc))
                obj["doc"] = entry.Doc;
            methods.Add(obj);
        }

        var result = new JsonObject { ["methods"] = methods };
        string payload;
        try
        {
            payload = result.ToJsonString(new JsonSerializerOptions { WriteIndented = true });
        }
        catch
        {
            payload = "{}";
        }

        return RawResponse.OkJson(payload);
    }

    private async Task<RawResponse> HandleJsonRequest(string body, TMeta meta)
    {
        if (_maxNestingDepth >= 0)
        {
            int outerLimit = _maxNestingDepth == int.MaxValue ? int.MaxValue : _maxNestingDepth + 1;
            try
            {
                DepthUtils.ExpectDepthWithinLimit(body, outerLimit);
            }
            catch (Exception ex)
            {
                return RawResponse.BadRequest($"bad request: {ex.Message}");
            }
        }

        JsonNode? root;
        try
        {
            root = JsonNode.Parse(body);
        }
        catch
        {
            return RawResponse.BadRequest("bad request: invalid JSON");
        }

        if (root is not JsonObject obj)
            return RawResponse.BadRequest("bad request: expected JSON object");

        if (!obj.TryGetPropertyValue("method", out JsonNode? methodNode) || methodNode == null)
            return RawResponse.BadRequest("bad request: missing 'method' field in JSON");

        MethodEntry<TMeta>? entry;
        switch (methodNode)
        {
            case JsonValue value when value.TryGetValue<long>(out long number):
                if (!_byNum.TryGetValue(number, out entry))
                    return RawResponse.BadRequest($"bad request: method not found: {number}");
                break;

            case JsonValue value when value.TryGetValue<string>(out string? name):
                if (name == null || !_byName.TryGetValue(name, out long numberByName))
                    return RawResponse.BadRequest($"bad request: method not found: {name}");
                entry = _byNum[numberByName];
                break;

            default:
                return RawResponse.BadRequest("bad request: 'method' field must be a string or integer");
        }

        if (!obj.TryGetPropertyValue("request", out JsonNode? requestNode))
            return RawResponse.BadRequest("bad request: missing 'request' field in JSON");

        string requestJson = requestNode?.ToJsonString() ?? "null";
        return await InvokeEntry(entry!, requestJson, _keepUnrecognizedValues, readable: true, meta).ConfigureAwait(false);
    }

    private async Task<RawResponse> HandleColonRequest(string body, TMeta meta)
    {
        // Format: "name:number:format:requestJson"
        string[] parts = body.Split(':', 4);
        if (parts.Length != 4)
            return RawResponse.BadRequest("bad request: invalid request format");

        string nameStr = parts[0];
        string numberStr = parts[1];
        string format = parts[2];
        string requestJson = string.IsNullOrEmpty(parts[3]) ? "{}" : parts[3];

        MethodEntry<TMeta>? entry;
        if (string.IsNullOrEmpty(numberStr))
        {
            if (!_byName.TryGetValue(nameStr, out long numberFromName))
                return RawResponse.BadRequest($"bad request: method not found: {nameStr}");
            entry = _byNum[numberFromName];
        }
        else
        {
            if (!long.TryParse(numberStr, out long number))
                return RawResponse.BadRequest("bad request: can't parse method number");
            if (!_byNum.TryGetValue(number, out entry))
                return RawResponse.BadRequest($"bad request: method not found: {nameStr}; number: {number}");
        }

        bool readable = format == "readable";
        return await InvokeEntry(entry!, requestJson, _keepUnrecognizedValues, readable, meta).ConfigureAwait(false);
    }

    private async Task<RawResponse> InvokeEntry(
        MethodEntry<TMeta> entry,
        string requestJson,
        bool keepUnrecognized,
        bool readable,
        TMeta meta)
    {
        string rawRequest = requestJson;
        try
        {
            string responseJson = await entry.Invoke(requestJson, keepUnrecognized, _maxNestingDepth, readable, meta).ConfigureAwait(false);
            return RawResponse.OkJson(responseJson);
        }
        catch (Exception ex)
        {
            var info = new MethodErrorInfo<TMeta>
            {
                Error = ex,
                MethodName = entry.Name,
                RawRequest = rawRequest,
                RequestMeta = meta,
            };

            _errorLogger(info);

            if (ex is RpcException rpcEx)
            {
                ushort httpStatus = (ushort)rpcEx.Code.ToHttpStatus();
                string msg = string.IsNullOrEmpty(rpcEx.Message)
                    ? HttpStatusText(httpStatus)
                    : rpcEx.Message;
                var hdrs = rpcEx.Headers.ToBuilder()
                    .Set("skir-status", rpcEx.Code.ToWireNumber().ToString())
                    .Set("skir-message", RpcException.EncodeStatusMessage(msg));
                if (rpcEx.RawDetails.Count > 0)
                {
                    hdrs.Set("skir-error-details-bin", RpcException.EncodeErrorDetailsBase64(rpcEx.RawDetails));
                }
                return RawResponse.ServerError(msg, httpStatus, hdrs.Build());
            }

#pragma warning disable CS0618
            if (ex is ServiceError svc)
            {
                string msg = string.IsNullOrEmpty(svc.Message)
                    ? HttpStatusText((ushort)svc.StatusCode)
                    : svc.Message;
                return RawResponse.ServerError(msg, (ushort)svc.StatusCode);
            }
#pragma warning restore CS0618

            string unknownMessage = _canSendUnknownErrorMessage(info)
                ? $"server error: {ex.Message}"
                : "server error";
            return RawResponse.ServerError(unknownMessage, 500);
        }
    }

    private static JsonNode? ParseJsonOrNull(string json)
    {
        try
        {
            return JsonNode.Parse(json);
        }
        catch
        {
            return null;
        }
    }

    private static RawResponse ServeStudio(string jsUrl) => RawResponse.OkHtml(StudioHtml(jsUrl));

    internal static string StudioHtml(string jsUrl)
    {
        string safe = HtmlEscapeAttr(jsUrl);
        return $"<!DOCTYPE html><html>\n  <head>\n    <meta charset=\"utf-8\" />\n    <title>RPC Studio</title>\n    <link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>%F0%9F%90%99</text></svg>\">\n    <script src=\"{safe}\"></script>\n  </head>\n  <body style=\"margin: 0; padding: 0;\">\n    <skir-studio-app></skir-studio-app>\n  </body>\n</html>";
    }

    private static string HtmlEscapeAttr(string s) =>
        s.Replace("&", "&amp;", StringComparison.Ordinal)
            .Replace("\"", "&#34;", StringComparison.Ordinal)
            .Replace("<", "&lt;", StringComparison.Ordinal)
            .Replace(">", "&gt;", StringComparison.Ordinal);

    private static string HttpStatusText(ushort code) =>
        code switch
        {
            200 => "OK",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            409 => "Conflict",
            422 => "Unprocessable Entity",
            429 => "Too Many Requests",
            499 => "Client Closed Request",
            500 => "Internal Server Error",
            501 => "Not Implemented",
            502 => "Bad Gateway",
            503 => "Service Unavailable",
            504 => "Gateway Timeout",
            _ => "Error",
        };

    private const string DefaultStudioAppJsUrl =
        "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

    /// <summary>Creates a fluent builder for registering generated methods.</summary>
    public static ServiceBuilder<TMeta> Builder() => new();

    internal static string DefaultStudioUrl => DefaultStudioAppJsUrl;
}

/// <summary>
/// Configures and builds a <see cref="Service{TMeta}"/>.
/// </summary>
public sealed class ServiceBuilder<TMeta>
{
    private bool _keepUnrecognizedValues;
    private int _maxNestingDepth = 128;
    private Func<MethodErrorInfo<TMeta>, bool> _canSendUnknownErrorMessage = _ => false;
    private Action<MethodErrorInfo<TMeta>> _errorLogger =
        info => Console.Error.WriteLine($"skir: error in method \"{info.MethodName}\": {info.Error.Message}");
    private string _studioAppJsUrl = Service<TMeta>.DefaultStudioUrl;
    private bool _exposeSchema = true;
    private readonly Dictionary<long, MethodEntry<TMeta>> _byNum = [];
    private readonly Dictionary<string, long> _byName = [];

    /// <summary>
    /// Registers one generated unary method implementation.
    /// Throw <see cref="RpcException"/> to return structured client-facing errors.
    /// </summary>
    public ServiceBuilder<TMeta> AddMethod<TRequest, TResponse>(
        Method<TRequest, TResponse> method,
        Func<TRequest, TMeta, Task<TResponse>> impl)
    {
        long number = method.Number;
        if (_byNum.ContainsKey(number))
            throw new InvalidOperationException($"skir: method number {number} already registered");

        var entry = new MethodEntry<TMeta>(
            method.Name,
            number,
            method.Doc,
            method.RequestSerializer.TypeDescriptor.AsJson(),
            method.ResponseSerializer.TypeDescriptor.AsJson(),
            async (requestJson, keepUnrecognized, maxNestingDepth, readable, meta) =>
            {
                TRequest req;
                try
                {
                    req = method.RequestSerializer.FromJson(
                        requestJson,
                        keepUnrecognizedValues: keepUnrecognized,
                        maxNestingDepth: maxNestingDepth);
                }
                catch (Exception ex)
                {
                    throw new RpcException(
                        RpcErrorCode.InvalidArgument,
                        $"bad request: can't parse JSON: {ex.Message}",
                        innerException: ex);
                }

                TResponse resp = await impl(req, meta).ConfigureAwait(false);
                return method.ResponseSerializer.ToJson(resp, readable: readable);
            });

        _byName[method.Name] = number;
        _byNum[number] = entry;
        return this;
    }

    /// <summary>
    /// Controls whether unrecognized fields/variants are preserved while decoding
    /// incoming requests. Defaults to <see langword="false"/>.
    /// <para>
    /// **WARNING:** Only enable this for data from trusted sources. Malicious actors could inject
    /// fields with IDs not yet defined in your schema. If you preserve this data and later define
    /// those IDs in a future schema version, the injected data could be deserialized as valid fields,
    /// leading to security vulnerabilities or data corruption.
    /// </para>
    /// </summary>
    /// <returns>The same builder for fluent chaining.</returns>
    public ServiceBuilder<TMeta> SetKeepUnrecognizedValues(bool keep)
    {
        _keepUnrecognizedValues = keep;
        return this;
    }

    /// <summary>
    /// Sets the maximum allowed container nesting depth when deserializing incoming
    /// request payloads.
    /// <para>
    /// Setting a non-negative limit protects the server from denial-of-service
    /// attacks (such as stack overflow) caused by maliciously crafted, deeply nested
    /// JSON payloads. Requests exceeding this limit are rejected with HTTP 400
    /// before recursive parsing occurs.
    /// </para>
    /// <para>
    /// Negative values disable the check. Defaults to <c>128</c>.
    /// </para>
    /// </summary>
    /// <returns>The same builder for fluent chaining.</returns>
    public ServiceBuilder<TMeta> SetMaxNestingDepth(int maxNestingDepth)
    {
        _maxNestingDepth = maxNestingDepth;
        return this;
    }

    /// <summary>
    /// Sets a global policy for whether unexpected server exceptions may be
    /// returned to clients with details.
    /// </summary>
    /// <returns>The same builder for fluent chaining.</returns>
    public ServiceBuilder<TMeta> SetCanSendUnknownErrorMessage(bool can)
    {
        _canSendUnknownErrorMessage = _ => can;
        return this;
    }

    /// <summary>
    /// Sets a per-request policy for whether unexpected server exception
    /// details may be returned to clients.
    /// </summary>
    /// <returns>The same builder for fluent chaining.</returns>
    public ServiceBuilder<TMeta> SetCanSendUnknownErrorMessageFn(Func<MethodErrorInfo<TMeta>, bool> predicate)
    {
        _canSendUnknownErrorMessage = predicate;
        return this;
    }

    /// <summary>
    /// Sets the callback invoked whenever a method implementation throws.
    /// </summary>
    /// <returns>The same builder for fluent chaining.</returns>
    public ServiceBuilder<TMeta> SetErrorLogger(Action<MethodErrorInfo<TMeta>> logger)
    {
        _errorLogger = logger;
        return this;
    }

    /// <summary>
    /// Overrides the JavaScript URL used by the built-in <c>studio</c> page.
    /// Only used when <see cref="SetExposeSchema"/> is <see langword="true"/> (the default).
    /// </summary>
    /// <returns>The same builder for fluent chaining.</returns>
    public ServiceBuilder<TMeta> SetStudioAppJsUrl(string url)
    {
        _studioAppJsUrl = url;
        return this;
    }

    /// <summary>
    /// Controls whether to expose the service's method signatures and schema via the
    /// <c>?list</c> endpoint and the <c>?studio</c> (or empty query) Skir Studio web UI.
    /// <para>
    /// Set to <see langword="false"/> in production if you do not want clients to inspect
    /// your service's schema or access Skir Studio. When <see langword="false"/>, requests
    /// to <c>?list</c>, <c>?studio</c>, or an empty query return HTTP 404.
    /// </para>
    /// <para>
    /// Defaults to <see langword="true"/>.
    /// </para>
    /// </summary>
    /// <returns>The same builder for fluent chaining.</returns>
    public ServiceBuilder<TMeta> SetExposeSchema(bool exposeSchema)
    {
        _exposeSchema = exposeSchema;
        return this;
    }

    /// <summary>
    /// Builds an immutable service instance ready to receive requests.
    /// </summary>
    public Service<TMeta> Build() =>
        new(
            _keepUnrecognizedValues,
            _maxNestingDepth,
            _canSendUnknownErrorMessage,
            _errorLogger,
            _studioAppJsUrl,
            _exposeSchema,
            _byNum,
            _byName);
}

/// <summary>
/// Internal method registration entry used by <see cref="Service{TMeta}"/>.
/// </summary>
internal sealed record MethodEntry<TMeta>(
    string Name,
    long Number,
    string Doc,
    string RequestTypeDescriptorJson,
    string ResponseTypeDescriptorJson,
    Func<string, bool, int, bool, TMeta, Task<string>> Invoke);
