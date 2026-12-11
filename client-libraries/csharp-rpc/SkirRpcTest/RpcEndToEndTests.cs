using System.Collections.Immutable;
using System.Net;
using System.Text;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json.Nodes;
using SkirClient;
using SkirRpc;

namespace SkirRpcTest;

public class RpcEndToEndTests
{
    private static readonly Method<string, string> EchoMethod =
        new("Echo", 100, "Echoes a string", Serializers.String, Serializers.String);

    private static readonly ResponseStreamingMethod<int, int> CountUpMethod =
        new("CountUp", 101, "Counts from 0 to N-1", Serializers.Int32, Serializers.Int32);

    private static readonly RequestStreamingMethod<int, int> SumMethod =
        new("Sum", 102, "Sums incoming ints", Serializers.Int32, Serializers.Int32);

    private static readonly BidiStreamingMethod<string, string> ChatMethod =
        new("Chat", 103, "Echoes chat messages", Serializers.String, Serializers.String);

    private static readonly ResponseStreamingMethod<int, int> SlowStreamMethod =
        new("SlowStream", 104, "Emits ticks until cancelled", Serializers.Int32, Serializers.Int32);

    private static readonly Method<string, string> FailMethod =
        new("Fail", 105, "Throws structured errors", Serializers.String, Serializers.String);

    [Fact]
    public async Task AllFourModesHeadersTrailersAndUsingStreamWriter()
    {
        await using var server = new RpcServer(new RpcServerOptions<object?>
        {
            BasePath = "/rpc",
            ResponseCompression = "gzip",
        });

        server
            .AddMethod(EchoMethod, (req, ctx) =>
            {
                ctx.ResponseHeaders.Set("x-echo-req-id", ctx.RequestHeaders.Get("x-req-id") ?? "none");
                ctx.ResponseTrailers.Append("x-trail", "a").Append("x-trail", "b");
                return Task.FromResult($"echo:{req}");
            })
            .AddMethod(CountUpMethod, StreamWriters.UsingStreamWriter<int, int, object?>(
                async (count, writer, ctx) =>
                {
                    ctx.ResponseHeaders.Set("x-count", count.ToString());
                    await ctx.FlushResponseHeadersAsync();
                    for (int i = 0; i < count; i++)
                    {
                        await writer.WriteAsync(i, ctx.CancellationToken);
                    }
                    ctx.ResponseTrailers.Set("x-done", "yes");
                }))
            .AddMethod(SumMethod, async (reqs, ctx) =>
            {
                int sum = 0;
                await foreach (int n in reqs.WithCancellation(ctx.CancellationToken))
                    sum += n;
                ctx.ResponseTrailers.Set("x-sum-done", "true");
                return sum;
            })
            .AddMethod(ChatMethod, (reqs, ctx) => EchoChatAsync(reqs, ctx.CancellationToken));

        var addr = await server.ListenAsync();
        await using var client = new StreamingRpcClient(
            addr.Url,
            new StreamingRpcClientOptions { RequestCompression = "gzip" });

        // 1. Unary + headers + trailers + gzip (large payload > 256 bytes)
        Headers? respHeaders = null;
        Headers? respTrailers = null;
        string big = new('x', 1000);
        string echoed = await client.InvokeRemoteAsync(
            EchoMethod,
            big,
            new CallOptions
            {
                Headers = Headers.Of(("x-req-id", "req-42")),
                OnHeaders = h => respHeaders = h,
                OnTrailers = t => respTrailers = t,
            });
        Assert.Equal($"echo:{big}", echoed);
        Assert.Equal("req-42", respHeaders?.Get("x-echo-req-id"));
        Assert.Equal(["a", "b"], respTrailers?.GetAll("x-trail"));

        // 2. Response streaming (via UsingStreamWriter)
        await using var streamCall = client.InvokeRemoteAsync(CountUpMethod, 5);
        var nums = new List<int>();
        await foreach (int n in streamCall)
            nums.Add(n);
        Assert.Equal([0, 1, 2, 3, 4], nums);
        Assert.Equal("5", (await streamCall.HeadersAsync).Get("x-count"));
        Assert.Equal("yes", (await streamCall.TrailersAsync).Get("x-done"));

        // 3. Request streaming (IEnumerable + OpenStreamAsync)
        int sum1 = await client.InvokeRemoteAsync(SumMethod, [10, 20, 30]);
        Assert.Equal(60, sum1);

        await using var writable = client.OpenStreamAsync(SumMethod);
        await writable.WriteAsync(1);
        await writable.WriteAsync(2);
        await writable.WriteAsync(3);
        writable.End();
        Assert.Equal(6, await writable.ResponseAsync);
        Assert.Equal("true", (await writable.TrailersAsync).Get("x-sum-done"));

        // 4. Full-duplex bidirectional streaming
        await using var duplex = client.OpenStreamAsync(ChatMethod);
        await duplex.WriteAsync("hi");
        await using var e = duplex.GetAsyncEnumerator();
        Assert.True(await e.MoveNextAsync());
        Assert.Equal("reply:hi", e.Current);

        await duplex.WriteAsync("bye");
        Assert.True(await e.MoveNextAsync());
        Assert.Equal("reply:bye", e.Current);

        duplex.End();
        Assert.False(await e.MoveNextAsync());
    }

    [Fact]
    public async Task DeflateAndBrotliCompressionRoundTrip()
    {
        foreach (string codec in new[] { "deflate", "br" })
        {
            await using var server = new RpcServer(new RpcServerOptions<object?>
            {
                ResponseCompression = codec,
            });
            server.AddMethod(EchoMethod, (req, _) => Task.FromResult(req));
            var addr = await server.ListenAsync();

            await using var client = new StreamingRpcClient(
                addr.Url,
                new StreamingRpcClientOptions { RequestCompression = codec });
            string payload = new('K', 2000);
            string res = await client.InvokeRemoteAsync(EchoMethod, payload);
            Assert.Equal(payload, res);
        }
    }

    [Fact]
    public async Task ErrorDetailsMidStreamErrorsAndCancellation()
    {
        var serverCancelledTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        await using var server = new RpcServer();
        server
            .AddMethod(FailMethod, (req, _) =>
            {
                throw new RpcException(
                    RpcErrorCode.ResourceExhausted,
                    $"quota:{req}",
                    headers: Headers.Of(("x-retry-after", "500")),
                    detail: "{\"reason\":\"quota-detail 100% 🚀\",\"code\":100}");
            })
            .AddMethod(SlowStreamMethod, (delayMs, ctx) => EmitUntilCancelledAsync(delayMs, ctx, serverCancelledTcs));

        var addr = await server.ListenAsync();
        await using var client = new StreamingRpcClient(addr.Url);
        using var simpleClient = new SimpleRpcClient(addr.Url);

        // Structured error detail (HTTP/2 StreamingRpcClient + HTTP/1.1 SimpleRpcClient)
        var err = await Assert.ThrowsAsync<RpcException>(() => client.InvokeRemoteAsync(FailMethod, "u1"));
        Assert.Equal(RpcErrorCode.ResourceExhausted, err.Code);
        Assert.Equal("quota:u1", err.Message);
        Assert.Equal("500", err.Headers.Get("x-retry-after"));
        Assert.Equal("{\"reason\":\"quota-detail 100% 🚀\",\"code\":100}", err.Detail);

        var simpleErr = await Assert.ThrowsAsync<RpcException>(() => simpleClient.InvokeRemoteAsync(FailMethod, "u1"));
        Assert.Equal(RpcErrorCode.ResourceExhausted, simpleErr.Code);
        Assert.Equal("{\"reason\":\"quota-detail 100% 🚀\",\"code\":100}", simpleErr.Detail);

        // Client early break -> RST_STREAM -> cancels server handler
        await using (var call = client.InvokeRemoteAsync(SlowStreamMethod, 20))
        {
            await foreach (int tick in call)
            {
                if (tick >= 1)
                {
                    call.Cancel();
                    break;
                }
            }
        }
        await serverCancelledTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
    }

    [Fact]
    public async Task DeadlinesAndParentContextCascading()
    {
        var downstreamCancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        await using var downstream = new RpcServer();
        downstream.AddMethod(EchoMethod, async (req, ctx) =>
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(10), ctx.CancellationToken);
                return req;
            }
            catch (OperationCanceledException)
            {
                downstreamCancelled.TrySetResult();
                throw;
            }
        });
        var downAddr = await downstream.ListenAsync();
        await using var downClient = new StreamingRpcClient(downAddr.Url);

        await using var frontend = new RpcServer();
        frontend.AddMethod(EchoMethod, (req, ctx) =>
            downClient.InvokeRemoteAsync(EchoMethod, req, new CallOptions { ParentContext = ctx }));
        var frontAddr = await frontend.ListenAsync();
        await using var frontClient = new StreamingRpcClient(frontAddr.Url);

        var ex = await Assert.ThrowsAsync<RpcException>(() =>
            frontClient.InvokeRemoteAsync(EchoMethod, "slow", new CallOptions { Timeout = TimeSpan.FromMilliseconds(150) }));
        Assert.Equal(RpcErrorCode.DeadlineExceeded, ex.Code);
        await downstreamCancelled.Task.WaitAsync(TimeSpan.FromSeconds(5));
    }

    [Fact]
    public async Task ServerAndClientInterceptorsAndUnaryRetries()
    {
        int attempts = 0;
        await using var server = new RpcServer();
        server
            .Use((call, next) =>
            {
                call.Context.ResponseHeaders.Set("x-server-ic", "yes");
                return next(call.Requests);
            })
            .AddMethod(EchoMethod, (req, ctx) =>
            {
                int n = Interlocked.Increment(ref attempts);
                if (req == "flaky" && n < 3)
                    throw new RpcException(RpcErrorCode.Unavailable, "try again");
                return Task.FromResult($"{req}:{ctx.RequestHeaders.Get("x-client-ic")}");
            });

        var addr = await server.ListenAsync();
        await using var client = new StreamingRpcClient(
            addr.Url,
            new StreamingRpcClientOptions
            {
                RetryPolicy = new RetryPolicy
                {
                    MaxAttempts = 3,
                    InitialBackoff = TimeSpan.FromMilliseconds(10),
                },
            });
        client.Use((call, reqs, next) => next(call.WithHeader("x-client-ic", "injected"), reqs));

        Headers? hdrs = null;
        string res = await client.InvokeRemoteAsync(EchoMethod, "flaky", new CallOptions { OnHeaders = h => hdrs = h });
        Assert.Equal("flaky:injected", res);
        Assert.Equal(3, attempts);
        Assert.Equal("yes", hdrs?.Get("x-server-ic"));
    }

    [Fact]
    public async Task DnsLoadBalancingAndWaitForReady()
    {
        await using var s1 = new RpcServer();
        s1.AddMethod(EchoMethod, (req, _) => Task.FromResult("s1"));
        var a1 = await s1.ListenAsync();

        await using var s2 = new RpcServer();
        s2.AddMethod(EchoMethod, (req, _) => Task.FromResult("s2"));
        var a2 = await s2.ListenAsync();

        // Static multi-endpoint RoundRobin
        await using var rrClient = new StreamingRpcClient(
            [a1.Url, a2.Url],
            new StreamingRpcClientOptions { LoadBalancingPolicy = LoadBalancingPolicy.RoundRobin });

        var seen = new HashSet<string>();
        for (int i = 0; i < 6; i++)
            seen.Add(await rrClient.InvokeRemoteAsync(EchoMethod, "ping"));
        Assert.Equal(2, seen.Count);

        // dns:/// with custom DnsResolver + ConnectAsync
        await using var dnsClient = new StreamingRpcClient(
            $"dns:///my-svc.local:{a1.Port}",
            new StreamingRpcClientOptions
            {
                DnsResolver = (_, _) => Task.FromResult<IReadOnlyList<string>>(["127.0.0.1"]),
                DnsRefreshInterval = TimeSpan.FromSeconds(60),
            });
        await dnsClient.ConnectAsync();
        Assert.Equal("s1", await dnsClient.InvokeRemoteAsync(EchoMethod, "ping"));

        // WaitForReady waits for server to start on an initially-closed port
        int waitPort;
        using (var tmp = new System.Net.Sockets.TcpListener(IPAddress.Loopback, 0))
        {
            tmp.Start();
            waitPort = ((IPEndPoint)tmp.LocalEndpoint).Port;
        }
        await using var delayedServer = new RpcServer();
        delayedServer.AddMethod(EchoMethod, (req, _) => Task.FromResult($"ready:{req}"));

        await using var wfrClient = new StreamingRpcClient(
            $"http://127.0.0.1:{waitPort}",
            new StreamingRpcClientOptions { WaitForReady = true });

        Task<string> pendingCall = wfrClient.InvokeRemoteAsync(
            EchoMethod,
            "hello",
            new CallOptions { Timeout = TimeSpan.FromSeconds(5) });

        await Task.Delay(150);
        await delayedServer.ListenAsync(port: waitPort);
        Assert.Equal("ready:hello", await pendingCall);
    }

    [Fact]
    public async Task HealthCheckWatchHealthzListStudioCorsAndSimpleRpcClient()
    {
        await using var server = new RpcServer(new RpcServerOptions<object?>
        {
            BasePath = "/api",
            EnableCors = true,
        });
        server
            .AddMethod(EchoMethod, (req, _) => Task.FromResult($"hi:{req}"))
            .AddMethod(CountUpMethod, (n, _) => CountAsync(n))
            .SetHealthStatus("orders", ServingStatus.Serving);

        var addr = await server.ListenAsync();
        await using var client = new StreamingRpcClient(addr.Url);

        // Health Check
        Assert.Equal(ServingStatus.Serving, await client.CheckHealthAsync(""));
        Assert.Equal(ServingStatus.Serving, await client.CheckHealthAsync("orders"));
        var nf = await Assert.ThrowsAsync<RpcException>(() => client.CheckHealthAsync("missing"));
        Assert.Equal(RpcErrorCode.NotFound, nf.Code);

        // Health Watch
        using var watchCts = new CancellationTokenSource(TimeSpan.FromSeconds(5));
        var watched = new List<ServingStatus>();
        var watchTask = Task.Run(async () =>
        {
            await foreach (var st in client.WatchHealthAsync("orders", cancellationToken: watchCts.Token))
            {
                watched.Add(st);
                if (watched.Count == 2)
                {
                    watchCts.Cancel();
                    break;
                }
            }
        });
        await Task.Delay(100);
        server.SetHealthStatus("orders", ServingStatus.NotServing);
        await watchTask;
        Assert.Equal([ServingStatus.Serving, ServingStatus.NotServing], watched);

        // HTTP/1.1 SimpleRpcClient against RpcServer
        using var simple = new SimpleRpcClient(addr.Url);
        Assert.Equal("hi:simple", await simple.InvokeRemoteAsync(EchoMethod, "simple"));

        // Plain HTTP/1.1 probes: /healthz, ?list, ?studio, GET query-string RPC, OPTIONS CORS
        using var http = new HttpClient();
        var healthzOk = await http.GetAsync($"{addr.Url}/healthz");
        Assert.Equal(HttpStatusCode.OK, healthzOk.StatusCode);
        Assert.Equal("SERVING", await healthzOk.Content.ReadAsStringAsync());

        var healthzOrders = await http.GetAsync($"{addr.Url}/healthz?service=orders");
        Assert.Equal(HttpStatusCode.ServiceUnavailable, healthzOrders.StatusCode);
        Assert.Equal("NOT_SERVING", await healthzOrders.Content.ReadAsStringAsync());

        var listResp = await http.GetStringAsync($"{addr.Url}?list");
        var listJson = JsonNode.Parse(listResp)!.AsObject();
        var methodsArr = listJson["methods"]!.AsArray();
        Assert.Equal(2, methodsArr.Count); // excludes -1 and -2

        var studioResp = await http.GetStringAsync($"{addr.Url}?studio");
        Assert.Contains("skir-studio-app", studioResp);

        var getRpc = await http.GetStringAsync($"{addr.Url}?{Uri.EscapeDataString("Echo:100::\"from-get\"")}");
        Assert.Equal("\"hi:from-get\"", getRpc);

        using var optReq = new HttpRequestMessage(HttpMethod.Options, addr.Url);
        var optResp = await http.SendAsync(optReq);
        Assert.Equal(HttpStatusCode.NoContent, optResp.StatusCode);
        Assert.True(optResp.Headers.Contains("Access-Control-Allow-Origin"));
    }

    [Fact]
    public async Task TlsAndMutualTlsWithClientCertificateInspection()
    {
        using var caKey = RSA.Create(2048);
        var caReq = new CertificateRequest("CN=SkirTestCA", caKey, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        caReq.CertificateExtensions.Add(new X509BasicConstraintsExtension(true, false, 0, true));
        caReq.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.KeyCertSign | X509KeyUsageFlags.CrlSign, true));
        using var caCert = caReq.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(30));

        using var serverKey = RSA.Create(2048);
        var srvReq = new CertificateRequest("CN=localhost", serverKey, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        var san = new SubjectAlternativeNameBuilder();
        san.AddIpAddress(IPAddress.Loopback);
        san.AddDnsName("localhost");
        srvReq.CertificateExtensions.Add(san.Build());
        using var serverCertRaw = srvReq.Create(caCert, DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(10), BitConverter.GetBytes(1L));
        using var serverCert = X509CertificateLoader.LoadPkcs12(serverCertRaw.CopyWithPrivateKey(serverKey).Export(X509ContentType.Pkcs12), null);

        using var clientKey = RSA.Create(2048);
        var cliReq = new CertificateRequest("CN=skir-client-1", clientKey, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        using var clientCertRaw = cliReq.Create(caCert, DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(10), BitConverter.GetBytes(2L));
        using var clientCert = X509CertificateLoader.LoadPkcs12(clientCertRaw.CopyWithPrivateKey(clientKey).Export(X509ContentType.Pkcs12), null);

        string caPem = caCert.ExportCertificatePem();

        await using var server = new RpcServer(new RpcServerOptions<object?>
        {
            Tls = new TlsServerOptions
            {
                ServerCertificate = serverCert,
                CaPem = caPem,
                RequireClientCert = true,
            },
        });
        server.AddMethod(EchoMethod, (req, ctx) =>
            Task.FromResult($"{req}|peer={ctx.TlsPeerCertificate?.Subject}"));

        var addr = await server.ListenAsync();
        Assert.StartsWith("https://", addr.Url);

        await using var client = new StreamingRpcClient(
            addr.Url,
            new StreamingRpcClientOptions
            {
                Tls = new TlsClientOptions
                {
                    CaPem = caPem,
                    ClientCertificate = clientCert,
                },
            });

        string res = await client.InvokeRemoteAsync(EchoMethod, "secure");
        Assert.Contains("secure|peer=CN=skir-client-1", res);
    }

    private static async IAsyncEnumerable<string> EchoChatAsync(
        IAsyncEnumerable<string> reqs,
        [EnumeratorCancellation] CancellationToken ct)
    {
        await foreach (string msg in reqs.WithCancellation(ct))
        {
            yield return $"reply:{msg}";
        }
    }

    private static async IAsyncEnumerable<int> CountAsync(int n)
    {
        for (int i = 0; i < n; i++)
            yield return i;
        await Task.CompletedTask;
    }

    private static async IAsyncEnumerable<int> EmitUntilCancelledAsync(
        int delayMs,
        ServerCallContext<object?> ctx,
        TaskCompletionSource cancelledTcs)
    {
        try
        {
            await ctx.FlushResponseHeadersAsync();
            for (int i = 0; i < 1000; i++)
            {
                yield return i;
                await Task.Delay(delayMs, ctx.CancellationToken);
            }
        }
        finally
        {
            if (ctx.CancellationToken.IsCancellationRequested)
                cancelledTcs.TrySetResult();
        }
    }

    [Fact]
    public async Task FramedBinaryWireFormatJsonFrameAcceptanceAndMaxNestingDepth()
    {
        var nestedSer = Serializers.Array(Serializers.Array(Serializers.Int32));
        var deepSer = Serializers.Array(nestedSer);
        var nestedMethod = new Method<ImmutableArray<ImmutableArray<int>>, string>(
            "Nested", 71001, "", nestedSer, Serializers.String);
        var deepMethod = new Method<ImmutableArray<ImmutableArray<ImmutableArray<int>>>, string>(
            "Deep", 71002, "", deepSer, Serializers.String);

        await using var server = new RpcServer(new RpcServerOptions<object?>
        {
            MaxNestingDepth = 2,
        });
        server.AddMethod(nestedMethod, (req, _) => Task.FromResult($"n={req.Length}"));
        server.AddMethod(deepMethod, (req, _) => Task.FromResult($"d={req.Length}"));
        var addr = await server.ListenAsync();

        await using (var client = new StreamingRpcClient(addr.Url))
        {
            string ok = await client.InvokeRemoteAsync(
                nestedMethod,
                ImmutableArray.Create(ImmutableArray.Create(1, 2)));
            Assert.Equal("n=1", ok);

            var ex = await Assert.ThrowsAsync<RpcException>(() =>
                client.InvokeRemoteAsync(
                    deepMethod,
                    ImmutableArray.Create(ImmutableArray.Create(ImmutableArray.Create(1)))));
            Assert.Equal(RpcErrorCode.InvalidArgument, ex.Code);
        }

        // Raw HTTP/1.1 framed POST with JSON payload: accepted transparently, response is Skir binary
        using var httpClient = new HttpClient();
        byte[] jsonFrame = WireProtocol.EncodeEnvelopeFrame(Encoding.UTF8.GetBytes("[[1,2]]"));
        using var framedContent = new ByteArrayContent(jsonFrame);
        framedContent.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/skir");
        using var framedResp = await httpClient.PostAsync($"{addr.Url}/Nested:71001", framedContent);
        Assert.Equal(System.Net.HttpStatusCode.OK, framedResp.StatusCode);
        byte[] respBytes = await framedResp.Content.ReadAsByteArrayAsync();
        var dec = new FrameDecoder();
        var frames = dec.Push(respBytes);
        dec.Finish();
        var msgFrames = frames.Where(f => !f.IsEndStream).ToList();
        Assert.Single(msgFrames);
        Assert.Equal("skir", Encoding.ASCII.GetString(msgFrames[0].MessagePayload!, 0, 4));
        Assert.Equal("n=1", Serializers.String.FromBytes(msgFrames[0].MessagePayload!));

        // HTTP/1.1 unary fallback enforces MaxNestingDepth
        async Task<int> PostSimpleAsync(string body)
        {
            using var content = new StringContent(body, Encoding.UTF8, "text/plain");
            using var r = await httpClient.PostAsync(addr.Url, content);
            return (int)r.StatusCode;
        }

        Assert.Equal(200, await PostSimpleAsync("Nested:71001:dense:[[1,2]]"));
        Assert.Equal(200, await PostSimpleAsync("{\"method\":\"Nested\",\"request\":[[1,2]]}"));
        Assert.Equal(400, await PostSimpleAsync("Deep:71002:dense:[[[1]]]"));
        Assert.Equal(400, await PostSimpleAsync("{\"method\":\"Deep\",\"request\":[[[1]]]}"));
    }

    [Fact]
    public async Task Http1UnaryPostEnforcesMaxReceiveMessageBytesWith413()
    {
        var echoMethod = new Method<string, string>(
            "Echo", 71010, "", Serializers.String, Serializers.String);

        await using var server = new RpcServer(new RpcServerOptions<object?>
        {
            MaxReceiveMessageBytes = 64,
        });
        server.AddMethod(echoMethod, (req, _) => Task.FromResult($"echo:{req}"));
        var addr = await server.ListenAsync();

        using var httpClient = new HttpClient();

        // Payload within limit succeeds with 200
        using (var okContent = new StringContent("Echo:71010::\"hi\"", Encoding.UTF8, "text/plain"))
        using (var okResp = await httpClient.PostAsync(addr.Url, okContent))
        {
            Assert.Equal(System.Net.HttpStatusCode.OK, okResp.StatusCode);
            Assert.Equal("\"echo:hi\"", await okResp.Content.ReadAsStringAsync());
        }

        // Payload exceeding limit with Content-Length returns 413
        string bigBody = $"Echo:71010::\"{new string('a', 200)}\"";
        using (var bigContent = new StringContent(bigBody, Encoding.UTF8, "text/plain"))
        using (var bigResp = await httpClient.PostAsync(addr.Url, bigContent))
        {
            Assert.Equal(System.Net.HttpStatusCode.RequestEntityTooLarge, bigResp.StatusCode);
        }

        // Chunked POST exceeding limit (no Content-Length) returns 413
        using var tcp = new System.Net.Sockets.TcpClient();
        await tcp.ConnectAsync("127.0.0.1", addr.Port);
        await using var stream = tcp.GetStream();
        string chunk1 = "Echo:71010::\"" + new string('b', 40);
        string chunk2 = new string('b', 40) + "\"";
        string rawReq =
            $"POST / HTTP/1.1\r\n" +
            $"Host: 127.0.0.1:{addr.Port}\r\n" +
            $"Transfer-Encoding: chunked\r\n" +
            $"Content-Type: text/plain; charset=utf-8\r\n\r\n" +
            $"{chunk1.Length:x}\r\n{chunk1}\r\n" +
            $"{chunk2.Length:x}\r\n{chunk2}\r\n" +
            $"0\r\n\r\n";
        byte[] reqBytes = Encoding.UTF8.GetBytes(rawReq);
        await stream.WriteAsync(reqBytes);
        await stream.FlushAsync();

        using var reader = new StreamReader(stream, Encoding.ASCII);
        string? statusLine = await reader.ReadLineAsync();
        Assert.NotNull(statusLine);
        Assert.Contains("413", statusLine);
    }

    [Fact]
    public async Task ExposeSchemaOptionControlsListAndStudioEndpoints()
    {
        var echoMethod = new Method<string, string>(
            "Echo", 71020, "Echoes string", Serializers.String, Serializers.String);
        using var httpClient = new HttpClient();

        // Default (ExposeSchema = true): ?list, ?studio, and empty query return 200
        await using (var defaultServer = new RpcServer(new RpcServerOptions<object?> { BasePath = "/api" }))
        {
            defaultServer.AddMethod(echoMethod, (req, _) => Task.FromResult(req));
            var addr = await defaultServer.ListenAsync();

            foreach (string suffix in new[] { "?list", "?studio", "" })
            {
                using var resp = await httpClient.GetAsync($"{addr.Url}{suffix}");
                Assert.Equal(System.Net.HttpStatusCode.OK, resp.StatusCode);
            }
        }

        // Disabled (ExposeSchema = false): ?list, ?studio, and empty query return 404
        await using (var privateServer = new RpcServer(new RpcServerOptions<object?>
        {
            BasePath = "/api",
            ExposeSchema = false,
        }))
        {
            privateServer.AddMethod(echoMethod, (req, _) => Task.FromResult(req));
            var addr = await privateServer.ListenAsync();

            foreach (string suffix in new[] { "?list", "?studio", "" })
            {
                using var resp = await httpClient.GetAsync($"{addr.Url}{suffix}");
                Assert.Equal(System.Net.HttpStatusCode.NotFound, resp.StatusCode);
                Assert.Equal("text/plain; charset=utf-8", resp.Content.Headers.ContentType?.ToString());
                Assert.Equal("not found", await resp.Content.ReadAsStringAsync());
            }

            // Normal RPC calls still succeed (HTTP/1.1 simple and HTTP/2 streaming client)
            using var simpleClient = new SimpleRpcClient(addr.Url);
            Assert.Equal("hello", await simpleClient.InvokeRemoteAsync(echoMethod, "hello"));

            using var streamingClient = new StreamingRpcClient(addr.Url);
            Assert.Equal("world", await streamingClient.InvokeRemoteAsync(echoMethod, "world"));
        }
    }
}
