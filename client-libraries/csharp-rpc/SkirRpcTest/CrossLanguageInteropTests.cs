using System.Diagnostics;
using System.Runtime.CompilerServices;
using SkirClient;
using SkirRpc;

namespace SkirRpcTest;

/// <summary>
/// Bidirectional cross-language interoperability tests between .NET (<c>SkirRpc</c> / <c>SkirClient</c>)
/// and TypeScript (<c>client-libraries/typescript-rpc</c>).
/// </summary>
public class CrossLanguageInteropTests
{
    private static readonly Method<string, string> EchoMethod =
        new("Echo", 1001, "", Serializers.String, Serializers.String);

    private static readonly ResponseStreamingMethod<int, int> CountMethod =
        new("Count", 1002, "", Serializers.Int32, Serializers.Int32);

    private static readonly RequestStreamingMethod<int, int> SumMethod =
        new("Sum", 1003, "", Serializers.Int32, Serializers.Int32);

    private static readonly BidiStreamingMethod<string, string> ChatMethod =
        new("Chat", 1004, "", Serializers.String, Serializers.String);

    private static readonly Method<string, string> FailMethod =
        new("Fail", 1005, "", Serializers.String, Serializers.String);

    private static readonly ResponseStreamingMethod<int, int> MidStreamFailMethod =
        new("MidStreamFail", 1006, "", Serializers.Int32, Serializers.Int32);

    private static readonly object TsBuildLock = new();

    private static string FindRepoRoot([CallerFilePath] string callerFilePath = "")
    {
        string?[] startDirs =
        [
            Path.GetDirectoryName(callerFilePath),
            Directory.GetCurrentDirectory(),
            AppContext.BaseDirectory,
        ];

        string? repoRoot = null;
        foreach (string? startDir in startDirs)
        {
            string? dir = startDir;
            while (!string.IsNullOrEmpty(dir))
            {
                if (File.Exists(Path.Combine(dir, "client-libraries", "typescript-rpc", "package.json")))
                {
                    repoRoot = dir;
                    break;
                }
                dir = Directory.GetParent(dir)?.FullName;
            }
            if (repoRoot is not null)
                break;
        }

        if (repoRoot is null)
        {
            throw new InvalidOperationException(
                $"Could not locate monorepo root containing client-libraries/typescript-rpc/package.json. Searched from: {string.Join(", ", startDirs.Where(static d => !string.IsNullOrEmpty(d)))}");
        }

        string tsRpcDist = Path.Combine(repoRoot, "client-libraries", "typescript-rpc", "dist", "cjs", "index.js");
        string tsClientDist = Path.Combine(repoRoot, "client-libraries", "typescript", "dist", "cjs", "skir-client.js");

        if (!File.Exists(tsRpcDist) || !File.Exists(tsClientDist))
        {
            lock (TsBuildLock)
            {
                if (!File.Exists(tsRpcDist) || !File.Exists(tsClientDist))
                {
                    using var buildProc = new Process
                    {
                        StartInfo = new ProcessStartInfo
                        {
                            FileName = "npm",
                            Arguments = "run build --workspace=skir-client --workspace=skir-rpc",
                            WorkingDirectory = repoRoot,
                            RedirectStandardOutput = true,
                            RedirectStandardError = true,
                            UseShellExecute = false,
                        },
                    };
                    buildProc.Start();
                    string stdout = buildProc.StandardOutput.ReadToEnd();
                    string stderr = buildProc.StandardError.ReadToEnd();
                    buildProc.WaitForExit();
                    if (buildProc.ExitCode != 0 || !File.Exists(tsRpcDist) || !File.Exists(tsClientDist))
                    {
                        throw new InvalidOperationException(
                            $"Failed to build client-libraries/typescript and client-libraries/typescript-rpc in {repoRoot} (exit {buildProc.ExitCode}):\n{stdout}\n{stderr}");
                    }
                }
            }
        }

        return repoRoot;
    }

    [Fact]
    public async Task DotNetClientsToTypeScriptRpcServer()
    {
        string root = FindRepoRoot();
        string tsRpcPath = Path.Combine(root, "client-libraries", "typescript-rpc", "dist", "cjs", "index.js");
        string tsClientPath = Path.Combine(root, "client-libraries", "typescript", "dist", "cjs", "skir-client.js");

        string script = $$"""
            const { RpcServer, RpcError } = require({{ToJsString(tsRpcPath)}});
            const { primitiveSerializer } = require({{ToJsString(tsClientPath)}});

            const Echo = { name: "Echo", number: 1001, requestSerializer: primitiveSerializer("string"), responseSerializer: primitiveSerializer("string"), doc: "" };
            const Count = { name: "Count", number: 1002, requestSerializer: primitiveSerializer("int32"), responseSerializer: primitiveSerializer("int32"), responseStream: true, doc: "" };
            const Sum = { name: "Sum", number: 1003, requestSerializer: primitiveSerializer("int32"), responseSerializer: primitiveSerializer("int32"), requestStream: true, doc: "" };
            const Chat = { name: "Chat", number: 1004, requestSerializer: primitiveSerializer("string"), responseSerializer: primitiveSerializer("string"), requestStream: true, responseStream: true, doc: "" };
            const Fail = { name: "Fail", number: 1005, requestSerializer: primitiveSerializer("string"), responseSerializer: primitiveSerializer("string"), doc: "" };
            const MidStreamFail = { name: "MidStreamFail", number: 1006, requestSerializer: primitiveSerializer("int32"), responseSerializer: primitiveSerializer("int32"), responseStream: true, doc: "" };

            (async () => {
              const server = new RpcServer({ basePath: "/interop", responseCompression: "gzip" });
              server.addMethod(Echo, async (req, ctx) => {
                ctx.responseHeaders.set("x-ts-hdr", ctx.requestHeaders.get("x-cs-hdr") || "none");
                ctx.responseTrailers.set("x-ts-trailer", "ts-ok");
                return "ts:" + req;
              });
              server.addMethod(Count, async function* (n) {
                for (let i = 0; i < n; i++) yield i * 10;
              });
              server.addMethod(Sum, async (reqs) => {
                let s = 0;
                for await (const x of reqs) s += x;
                return s;
              });
              server.addMethod(Chat, async function* (reqs) {
                for await (const m of reqs) yield "ts-chat:" + m;
              });
              server.addMethod(Fail, async (req) => {
                throw new RpcError("permission_denied", "ts-denied:" + req, {
                  headers: { "x-ts-err": "yes" },
                }).withDetail(primitiveSerializer("string"), "ts-detail-str")
                  .withDetail(primitiveSerializer("int32"), 777);
              });
              server.addMethod(MidStreamFail, async function* (n) {
                yield 1;
                yield 2;
                throw new RpcError("aborted", "mid-boom:" + n);
              });

              const addr = await server.listen({ port: 0, host: "127.0.0.1" });
              console.log("READY:" + addr.url);
              process.stdin.resume();
              process.stdin.on("end", async () => {
                await server.shutdown({ gracePeriodMs: 1000 });
                process.exit(0);
              });
            })().catch(err => { console.error(err); process.exit(1); });
            """;

        using var proc = StartNodeProcess(script);
        try
        {
            string? readyLine = await proc.StandardOutput.ReadLineAsync().WaitAsync(TimeSpan.FromSeconds(10));
            Assert.NotNull(readyLine);
            Assert.StartsWith("READY:", readyLine);
            string url = readyLine["READY:".Length..].Trim();

            // 1. StreamingRpcClient -> TS RpcServer (all 4 modes + gzip + headers/trailers + details + mid-stream error)
            await using var client = new StreamingRpcClient(
                url,
                new StreamingRpcClientOptions { RequestCompression = "gzip" });

            Headers? seenHdrs = null;
            Headers? seenTrailers = null;
            string big = new('T', 600);
            string echoed = await client.InvokeRemoteAsync(
                EchoMethod,
                big,
                new CallOptions
                {
                    Headers = Headers.Of(("x-cs-hdr", "from-dotnet")),
                    OnHeaders = h => seenHdrs = h,
                    OnTrailers = t => seenTrailers = t,
                });
            Assert.Equal("ts:" + big, echoed);
            Assert.Equal("from-dotnet", seenHdrs?.Get("x-ts-hdr"));
            Assert.Equal("ts-ok", seenTrailers?.Get("x-ts-trailer"));

            // Response streaming
            await using var countStream = client.InvokeRemoteAsync(CountMethod, 4);
            var counts = new List<int>();
            await foreach (int v in countStream)
                counts.Add(v);
            Assert.Equal([0, 10, 20, 30], counts);

            // Request streaming
            int sum = await client.InvokeRemoteAsync(SumMethod, [5, 10, 15]);
            Assert.Equal(30, sum);

            // Bidi streaming
            await using var bidi = client.OpenStreamAsync(ChatMethod);
            await bidi.WriteAsync("one");
            await using var e = bidi.GetAsyncEnumerator();
            Assert.True(await e.MoveNextAsync());
            Assert.Equal("ts-chat:one", e.Current);
            await bidi.WriteAsync("two");
            Assert.True(await e.MoveNextAsync());
            Assert.Equal("ts-chat:two", e.Current);
            bidi.End();
            Assert.False(await e.MoveNextAsync());

            // Typed error details across TS -> C#
            var err = await Assert.ThrowsAsync<RpcException>(() => client.InvokeRemoteAsync(FailMethod, "x"));
            Assert.Equal(RpcErrorCode.PermissionDenied, err.Code);
            Assert.Equal("ts-denied:x", err.Message);
            Assert.Equal("yes", err.Headers.Get("x-ts-err"));
            Assert.Equal("ts-detail-str", err.GetDetail(Serializers.String));
            Assert.Equal(777, err.GetDetail(Serializers.Int32));

            // Mid-stream 0x02 error
            var received = new List<int>();
            var midErr = await Assert.ThrowsAsync<RpcException>(async () =>
            {
                await using var ms = client.InvokeRemoteAsync(MidStreamFailMethod, 9);
                await foreach (int v in ms)
                    received.Add(v);
            });
            Assert.Equal([1, 2], received);
            Assert.Equal(RpcErrorCode.Aborted, midErr.Code);
            Assert.Equal("mid-boom:9", midErr.Message);

            // 2. SimpleRpcClient -> TS RpcServer
            using var simple = new SimpleRpcClient(url);
            Assert.Equal("ts:simple-interop", await simple.InvokeRemoteAsync(EchoMethod, "simple-interop"));
        }
        finally
        {
            try { proc.StandardInput.Close(); } catch { /* ignore */ }
            if (!proc.WaitForExit(3000))
                proc.Kill(entireProcessTree: true);
        }
    }

    [Fact]
    public async Task TypeScriptClientsToDotNetRpcServer()
    {
        string root = FindRepoRoot();
        string tsRpcPath = Path.Combine(root, "client-libraries", "typescript-rpc", "dist", "cjs", "index.js");
        string tsClientPath = Path.Combine(root, "client-libraries", "typescript", "dist", "cjs", "skir-client.js");

        await using var server = new RpcServer(new RpcServerOptions<object?>
        {
            BasePath = "/interop",
            ResponseCompression = "gzip",
        });

        server
            .AddMethod(EchoMethod, (req, ctx) =>
            {
                ctx.ResponseHeaders.Set("x-cs-hdr", ctx.RequestHeaders.Get("x-ts-hdr") ?? "none");
                ctx.ResponseTrailers.Set("x-cs-trailer", "cs-ok");
                return Task.FromResult("cs:" + req);
            })
            .AddMethod(CountMethod, (n, _) => CountTensAsync(n))
            .AddMethod(SumMethod, async (reqs, ctx) =>
            {
                int total = 0;
                await foreach (int v in reqs.WithCancellation(ctx.CancellationToken))
                    total += v;
                return total;
            })
            .AddMethod(ChatMethod, (reqs, ctx) => EchoChatAsync(reqs, ctx.CancellationToken))
            .AddMethod(FailMethod, (req, _) =>
            {
                throw new RpcException(
                    RpcErrorCode.NotFound,
                    $"cs-missing:{req}",
                    headers: Headers.Of(("x-cs-err", "yes")))
                    .WithDetail(Serializers.String, "cs-detail-str")
                    .WithDetail(Serializers.Int32, 321);
            })
            .AddMethod(MidStreamFailMethod, (n, _) => MidFailAsync(n));

        var addr = await server.ListenAsync();

        string script = $$"""
            const assert = require("node:assert/strict");
            const { StreamingRpcClient, WebStreamingRpcClient, SimpleRpcClient, RpcError } = require({{ToJsString(tsRpcPath)}});
            const { primitiveSerializer } = require({{ToJsString(tsClientPath)}});

            const Echo = { name: "Echo", number: 1001, requestSerializer: primitiveSerializer("string"), responseSerializer: primitiveSerializer("string"), doc: "" };
            const Count = { name: "Count", number: 1002, requestSerializer: primitiveSerializer("int32"), responseSerializer: primitiveSerializer("int32"), responseStream: true, doc: "" };
            const Sum = { name: "Sum", number: 1003, requestSerializer: primitiveSerializer("int32"), responseSerializer: primitiveSerializer("int32"), requestStream: true, doc: "" };
            const Chat = { name: "Chat", number: 1004, requestSerializer: primitiveSerializer("string"), responseSerializer: primitiveSerializer("string"), requestStream: true, responseStream: true, doc: "" };
            const Fail = { name: "Fail", number: 1005, requestSerializer: primitiveSerializer("string"), responseSerializer: primitiveSerializer("string"), doc: "" };
            const MidStreamFail = { name: "MidStreamFail", number: 1006, requestSerializer: primitiveSerializer("int32"), responseSerializer: primitiveSerializer("int32"), responseStream: true, doc: "" };

            (async () => {
              const url = {{ToJsString(addr.Url)}};

              // 1. StreamingRpcClient (HTTP/2 h2c)
              const client = new StreamingRpcClient(url, { requestCompression: "gzip" });
              let seenHdr, seenTrl;
              const big = "C".repeat(600);
              const res = await client.invokeRemote(Echo, big, {
                headers: { "x-ts-hdr": "from-ts" },
                onHeaders: (h) => { seenHdr = h.get("x-cs-hdr"); },
                onTrailers: (t) => { seenTrl = t.get("x-cs-trailer"); },
              });
              assert.equal(res, "cs:" + big);
              assert.equal(seenHdr, "from-ts");
              assert.equal(seenTrl, "cs-ok");

              // Response streaming
              const counts = [];
              for await (const x of client.invokeRemote(Count, 4)) counts.push(x);
              assert.deepEqual(counts, [0, 10, 20, 30]);

              // Request streaming
              assert.equal(await client.invokeRemote(Sum, [1, 2, 3, 4]), 10);

              // Bidi streaming
              const duplex = client.openStream(Chat);
              await duplex.write("alpha");
              const it = duplex[Symbol.asyncIterator]();
              assert.equal((await it.next()).value, "cs-chat:alpha");
              await duplex.write("beta");
              assert.equal((await it.next()).value, "cs-chat:beta");
              duplex.end();
              assert.equal((await it.next()).done, true);

              // Typed error details C# -> TS
              await assert.rejects(
                () => client.invokeRemote(Fail, "item-1"),
                (err) => {
                  assert.ok(err instanceof RpcError);
                  assert.equal(err.code, "not_found");
                  assert.equal(err.message, "cs-missing:item-1");
                  assert.equal(err.headers.get("x-cs-err"), "yes");
                  assert.equal(err.getDetail(primitiveSerializer("string")), "cs-detail-str");
                  assert.equal(err.getDetail(primitiveSerializer("int32")), 321);
                  return true;
                }
              );

              // Mid-stream 0x02 error
              const midVals = [];
              await assert.rejects(
                async () => {
                  for await (const v of client.invokeRemote(MidStreamFail, 5)) midVals.push(v);
                },
                (err) => err instanceof RpcError && err.code === "failed_precondition" && err.message === "cs-mid:5"
              );
              assert.deepEqual(midVals, [1, 2]);

              // Health Check
              assert.equal(await client.checkHealth(""), "SERVING");
              await client.close();

              // 2. WebStreamingRpcClient (HTTP/1.1 chunked application/skir)
              const webClient = new WebStreamingRpcClient(url, { requestCompression: "gzip" });
              assert.equal(await webClient.invokeRemote(Echo, "web-hi"), "cs:web-hi");
              const webCounts = [];
              for await (const x of webClient.invokeRemote(Count, 3)) webCounts.push(x);
              assert.deepEqual(webCounts, [0, 10, 20]);

              // 3. SimpleRpcClient (HTTP/1.1 POST + GET)
              const simple = new SimpleRpcClient(url);
              assert.equal(await simple.invokeRemote(Echo, "post-hi"), "cs:post-hi");
              assert.equal(await simple.invokeRemote(Echo, "get-hi", { httpMethod: "GET" }), "cs:get-hi");

              console.log("ALL_TS_INTEROP_PASSED");
            })().catch(err => { console.error(err); process.exit(1); });
            """;

        using var proc = StartNodeProcess(script);
        string stdout = await proc.StandardOutput.ReadToEndAsync().WaitAsync(TimeSpan.FromSeconds(15));
        string stderr = await proc.StandardError.ReadToEndAsync().WaitAsync(TimeSpan.FromSeconds(15));
        await proc.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(proc.ExitCode == 0, $"TS interop client failed (exit {proc.ExitCode}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
        Assert.Contains("ALL_TS_INTEROP_PASSED", stdout);
    }

    private static Process StartNodeProcess(string script)
    {
        var psi = new ProcessStartInfo("node")
        {
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
        };
        psi.ArgumentList.Add("-e");
        psi.ArgumentList.Add(script);
        return Process.Start(psi) ?? throw new InvalidOperationException("Failed to start node process.");
    }

    private static string ToJsString(string value) =>
        System.Text.Json.JsonSerializer.Serialize(value);

    private static async IAsyncEnumerable<int> CountTensAsync(int n)
    {
        for (int i = 0; i < n; i++)
            yield return i * 10;
        await Task.CompletedTask;
    }

    private static async IAsyncEnumerable<string> EchoChatAsync(
        IAsyncEnumerable<string> reqs,
        [EnumeratorCancellation] CancellationToken ct)
    {
        await foreach (string msg in reqs.WithCancellation(ct))
            yield return "cs-chat:" + msg;
    }

    private static async IAsyncEnumerable<int> MidFailAsync(int n)
    {
        yield return 1;
        yield return 2;
        await Task.CompletedTask;
        throw new RpcException(RpcErrorCode.FailedPrecondition, $"cs-mid:{n}");
    }
}
