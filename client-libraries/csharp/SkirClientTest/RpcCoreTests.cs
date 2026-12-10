using System.Collections.Immutable;
using System.Net;
using System.Text;
using SkirClient;

namespace SkirClientTest;

public class RpcCoreTests
{
    [Fact]
    public void MethodDescriptorsExposeStreamingFlags()
    {
        var unary = new Method<string, int>("Unary", 1, "doc", Serializers.String, Serializers.Int32);
        var respStream = new ResponseStreamingMethod<string, int>("RespStream", 2, "", Serializers.String, Serializers.Int32);
        var reqStream = new RequestStreamingMethod<string, int>("ReqStream", 3, "", Serializers.String, Serializers.Int32);
        var bidi = new BidiStreamingMethod<string, int>("Bidi", 4, "", Serializers.String, Serializers.Int32);

        IAnyMethod[] all = [unary, respStream, reqStream, bidi];
        Assert.Equal([false, false, true, true], all.Select(m => m.RequestStream).ToArray());
        Assert.Equal([false, true, false, true], all.Select(m => m.ResponseStream).ToArray());
        Assert.Equal([1, 2, 3, 4], all.Select(m => m.Number).ToArray());
    }

    [Fact]
    public void HeadersImmutabilityCaseInsensitivityAndOperations()
    {
        var h1 = Headers.Of(("X-Test", "a"), ("x-test", "b"), ("Authorization", "Bearer tok"));
        Assert.Equal("a, b", h1.Get("X-TEST"));
        Assert.Equal("a", h1.GetFirst("x-test"));
        Assert.Equal(["a", "b"], h1.GetAll("x-test"));
        Assert.True(h1.Has("authorization"));
        Assert.False(h1.IsEmpty);
        Assert.Equal(2, h1.Count);

        var h2 = h1.WithSet("x-test", "only");
        Assert.Equal(["a", "b"], h1.GetAll("x-test"));
        Assert.Equal(["only"], h2.GetAll("x-test"));

        var h3 = h2.WithAppended("X-Test", "second").Without("Authorization");
        Assert.Equal(["only", "second"], h3.GetAll("x-test"));
        Assert.False(h3.Has("authorization"));

        var overrides = Headers.Of(("x-test", "override-1"), ("x-test", "override-2"), ("x-new", "v"));
        var overridden = h1.OverriddenWith(overrides);
        Assert.Equal(["override-1", "override-2"], overridden.GetAll("x-test"));
        Assert.Equal("Bearer tok", overridden.Get("authorization"));
        Assert.Equal("v", overridden.Get("x-new"));

        var merged = Headers.Of(("x-k", "1")).MergedWith(Headers.Of(("X-K", "2")));
        Assert.Equal(["1", "2"], merged.GetAll("x-k"));

        var built = Headers.CreateBuilder()
            .Set("X-A", "1")
            .Append("x-a", "2")
            .Add("X-B", "3")
            .Delete("x-b")
            .Build();
        Assert.Equal(["1", "2"], built.GetAll("x-a"));
        Assert.False(built.Has("x-b"));
        Assert.Equal(Headers.Of(("x-a", "1"), ("x-a", "2")), built);
    }

    [Fact]
    public void RpcErrorCodeMappingsAreComplete()
    {
        var allCodes = Enum.GetValues<RpcErrorCode>();
        Assert.Equal(16, allCodes.Length);

        foreach (var code in allCodes)
        {
            int wire = code.ToWireNumber();
            Assert.InRange(wire, 1, 16);
            Assert.Equal(code, RpcErrorCodeExtensions.FromWireNumber(wire));

            string canonical = code.ToCanonicalName();
            Assert.True(RpcErrorCodeExtensions.TryParse(canonical, out var parsedByName));
            Assert.Equal(code, parsedByName);

            Assert.True(RpcErrorCodeExtensions.TryParse(wire.ToString(), out var parsedByNum));
            Assert.Equal(code, parsedByNum);

            Assert.InRange(code.ToHttpStatus(), 400, 599);
        }

        Assert.Equal(RpcErrorCode.InvalidArgument, RpcErrorCodeExtensions.FromHttpStatus(400));
        Assert.Equal(RpcErrorCode.InvalidArgument, RpcErrorCodeExtensions.FromHttpStatus(422));
        Assert.Equal(RpcErrorCode.Unauthenticated, RpcErrorCodeExtensions.FromHttpStatus(401));
        Assert.Equal(RpcErrorCode.PermissionDenied, RpcErrorCodeExtensions.FromHttpStatus(403));
        Assert.Equal(RpcErrorCode.NotFound, RpcErrorCodeExtensions.FromHttpStatus(404));
        Assert.Equal(RpcErrorCode.DeadlineExceeded, RpcErrorCodeExtensions.FromHttpStatus(408));
        Assert.Equal(RpcErrorCode.DeadlineExceeded, RpcErrorCodeExtensions.FromHttpStatus(504));
        Assert.Equal(RpcErrorCode.AlreadyExists, RpcErrorCodeExtensions.FromHttpStatus(409));
        Assert.Equal(RpcErrorCode.FailedPrecondition, RpcErrorCodeExtensions.FromHttpStatus(412));
        Assert.Equal(RpcErrorCode.OutOfRange, RpcErrorCodeExtensions.FromHttpStatus(416));
        Assert.Equal(RpcErrorCode.ResourceExhausted, RpcErrorCodeExtensions.FromHttpStatus(429));
        Assert.Equal(RpcErrorCode.Cancelled, RpcErrorCodeExtensions.FromHttpStatus(499));
        Assert.Equal(RpcErrorCode.Unimplemented, RpcErrorCodeExtensions.FromHttpStatus(501));
        Assert.Equal(RpcErrorCode.Unavailable, RpcErrorCodeExtensions.FromHttpStatus(502));
        Assert.Equal(RpcErrorCode.Unavailable, RpcErrorCodeExtensions.FromHttpStatus(503));
        Assert.Equal(RpcErrorCode.Internal, RpcErrorCodeExtensions.FromHttpStatus(500));
    }

    [Fact]
    public void RpcExceptionTypedDetailsAndWireRoundTrip()
    {
        Assert.Equal("primitive:string", RpcException.GetSerializerTypeId(Serializers.String));
        Assert.Equal("primitive:int32", RpcException.GetSerializerTypeId(Serializers.Int32));

        var ex = new RpcException(RpcErrorCode.ResourceExhausted, "quota exceeded")
            .WithDetail(Serializers.String, "retry-soon")
            .WithDetail(Serializers.Int32, 42)
            .WithDetail(Serializers.String, "second-hint");

        Assert.Equal("retry-soon", ex.GetDetail(Serializers.String));
        Assert.True(ex.TryGetDetail(Serializers.Int32, out int n));
        Assert.Equal(42, n);
        Assert.Equal(["retry-soon", "second-hint"], ex.GetDetails(Serializers.String));
        Assert.False(ex.TryGetDetail(Serializers.Bool, out _));

        string b64 = RpcException.EncodeErrorDetailsBase64(ex.RawDetails);
        var decoded = RpcException.DecodeErrorDetailsBase64(b64);
        var restored = new RpcException(ex.Code, ex.Message, details: decoded);
        Assert.Equal(["retry-soon", "second-hint"], restored.GetDetails(Serializers.String));
        Assert.Equal(42, restored.GetDetail(Serializers.Int32));

        string msg = "hello % world — résumé\nline2";
        string enc = RpcException.EncodeStatusMessage(msg);
        Assert.Equal(msg, RpcException.DecodeStatusMessage(enc));
    }

    [Fact]
    public async Task ServiceHandlesRpcExceptionAndNullOptionalRequest()
    {
        var echoOpt = new Method<string?, string>(
            "EchoOpt",
            10,
            "Echo optional",
            Serializers.Optional(Serializers.String),
            Serializers.String);
        var failMethod = new Method<string, string>(
            "Fail",
            11,
            "",
            Serializers.String,
            Serializers.String);

        var service = Service<string>.Builder()
            .AddMethod(echoOpt, (req, meta) => Task.FromResult(req ?? $"null:{meta}"))
            .AddMethod(failMethod, (req, _) =>
            {
                if (req == "rpc")
                {
                    throw new RpcException(RpcErrorCode.NotFound, "missing item", Headers.Of(("x-err", "1")))
                        .WithDetail(Serializers.String, "detail-val");
                }
                throw new InvalidOperationException("secret-boom");
            })
            .Build();

        var nullResp = await service.HandleRequest("{\"method\":\"EchoOpt\",\"request\":null}", "m1");
        Assert.Equal(200, nullResp.StatusCode);
        Assert.Equal("\"null:m1\"", nullResp.Data);

        var rpcErrResp = await service.HandleRequest("Fail:11::\"rpc\"", "m1");
        Assert.Equal(404, rpcErrResp.StatusCode);
        Assert.Equal("missing item", rpcErrResp.Data);
        Assert.Equal("5", rpcErrResp.Headers.Get("skir-status"));
        Assert.True(rpcErrResp.Headers.Has("skir-error-details-bin"));
        Assert.Equal("1", rpcErrResp.Headers.Get("x-err"));

        var maskedResp = await service.HandleRequest("Fail:11::\"boom\"", "m1");
        Assert.Equal(500, maskedResp.StatusCode);
        Assert.Equal("server error", maskedResp.Data);
    }

    [Fact]
    public async Task SimpleRpcClientDecodesResponsesAndStructuredErrors()
    {
        var echo = new Method<string, string>("Echo", 1, "", Serializers.String, Serializers.String);

        var handler = new StubHttpMessageHandler(async (req, ct) =>
        {
            Assert.Equal(HttpMethod.Post, req.Method);
            string body = await req.Content!.ReadAsStringAsync(ct);
            if (body == "Echo:1::\"ok\"")
            {
                Assert.Equal("default-v", req.Headers.GetValues("x-default").Single());
                Assert.Equal("override-v", req.Headers.GetValues("x-override").Single());
                var resp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("\"hello\"", Encoding.UTF8, "application/json")
                };
                resp.Headers.Add("x-resp-id", "abc");
                return resp;
            }
            else
            {
                var err = new RpcException(RpcErrorCode.PermissionDenied, "denied: café")
                    .WithDetail(Serializers.Int32, 99);
                var resp = new HttpResponseMessage(HttpStatusCode.Forbidden)
                {
                    Content = new StringContent("fallback", Encoding.UTF8, "text/plain")
                };
                resp.Headers.Add("skir-status", err.Code.ToWireNumber().ToString());
                resp.Headers.Add("skir-message", RpcException.EncodeStatusMessage(err.Message));
                resp.Headers.Add("skir-error-details-bin", RpcException.EncodeErrorDetailsBase64(err.RawDetails));
                return resp;
            }
        });

        using var httpClient = new HttpClient(handler);
        using var client = new SimpleRpcClient(
            "http://localhost:8080/api",
            new SimpleRpcClientOptions
            {
                DefaultHeaders = Headers.Of(("x-default", "default-v"), ("x-override", "old")),
                HttpClient = httpClient,
            });

        Headers? seenHeaders = null;
        string res = await client.InvokeRemoteAsync(
            echo,
            "ok",
            new SimpleCallOptions
            {
                Headers = Headers.Of(("x-override", "override-v")),
                OnHeaders = h => seenHeaders = h,
            });
        Assert.Equal("hello", res);
        Assert.Equal("abc", seenHeaders?.Get("x-resp-id"));

        var rpcEx = await Assert.ThrowsAsync<RpcException>(() => client.InvokeRemoteAsync(echo, "fail"));
        Assert.Equal(RpcErrorCode.PermissionDenied, rpcEx.Code);
        Assert.Equal("denied: café", rpcEx.Message);
        Assert.Equal(99, rpcEx.GetDetail(Serializers.Int32));

        Assert.Throws<ArgumentException>(() => new SimpleRpcClient("http://localhost:8080/api?foo=bar"));
        Assert.Throws<ArgumentException>(() => new SimpleRpcClient("ftp://localhost:8080/api"));
    }

    [Fact]
    public async Task ServiceEnforcesMaxNestingDepth()
    {
        var nestedSer = Serializers.Array(Serializers.Array(Serializers.Int32));
        var deepSer = Serializers.Array(nestedSer);
        var nestedMethod = new Method<ImmutableArray<ImmutableArray<int>>, int>(
            "Nested", 70001, "", nestedSer, Serializers.Int32);
        var deepMethod = new Method<ImmutableArray<ImmutableArray<ImmutableArray<int>>>, int>(
            "Deep", 70002, "", deepSer, Serializers.Int32);

        var service = Service<object?>.Builder()
            .SetMaxNestingDepth(2)
            .AddMethod(nestedMethod, (req, _) => Task.FromResult(req.Length))
            .AddMethod(deepMethod, (req, _) => Task.FromResult(req.Length))
            .Build();

        // At limit (depth 2)
        var okColon = await service.HandleRequest("Nested:70001:dense:[[1,2]]", null);
        Assert.Equal(200, okColon.StatusCode);
        Assert.Equal("1", okColon.Data);

        var okJson = await service.HandleRequest("{\"method\":\"Nested\",\"request\":[[1,2]]}", null);
        Assert.Equal(200, okJson.StatusCode);
        Assert.Equal("1", okJson.Data);

        // Above limit (depth 3)
        var badColon = await service.HandleRequest("Deep:70002:dense:[[[1]]]", null);
        Assert.Equal(400, badColon.StatusCode);

        var badJson = await service.HandleRequest("{\"method\":\"Deep\",\"request\":[[[1]]]}", null);
        Assert.Equal(400, badJson.StatusCode);
    }

    [Fact]
    public async Task ServiceExposeSchemaOptionControlsListAndStudio()
    {
        var echoMethod = new Method<string, string>(
            "Echo", 70101, "Echoes string", Serializers.String, Serializers.String);

        // Default (ExposeSchema = true): list, studio, and empty query return 200
        var defaultService = Service<object?>.Builder()
            .AddMethod(echoMethod, (req, _) => Task.FromResult(req))
            .Build();
        Assert.Equal(200, (await defaultService.HandleRequest("list", null)).StatusCode);
        Assert.Equal(200, (await defaultService.HandleRequest("studio", null)).StatusCode);
        Assert.Equal(200, (await defaultService.HandleRequest("", null)).StatusCode);

        // Disabled (ExposeSchema = false): list, studio, and empty query return 404
        var privateService = Service<object?>.Builder()
            .AddMethod(echoMethod, (req, _) => Task.FromResult(req))
            .SetExposeSchema(false)
            .Build();

        foreach (string query in new[] { "list", "studio", "" })
        {
            var resp = await privateService.HandleRequest(query, null);
            Assert.Equal(404, resp.StatusCode);
            Assert.Equal("text/plain; charset=utf-8", resp.ContentType);
            Assert.Equal("not found", resp.Data);
        }

        // Normal RPC call still succeeds
        var rpcResp = await privateService.HandleRequest("Echo:70101:dense:\"hi\"", null);
        Assert.Equal(200, rpcResp.StatusCode);
        Assert.Equal("\"hi\"", rpcResp.Data);
    }

    private sealed class StubHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }
}
