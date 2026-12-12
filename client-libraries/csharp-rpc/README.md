# SkirRPC for C#, F# & .NET (`skir_rpc`)

Batteries-included HTTP/2 server and streaming client for .NET (C# and F#) — built for [**Skir**](https://skir.build), an open-source schema language and RPC protocol designed as an alternative to Protocol Buffers and gRPC across **20 languages** (C#, F#, TypeScript, Python, Go, Rust, Java, Kotlin, Scala, Swift, Dart, C++, and 8 more).

With **zero third-party NuGet dependencies** (built on ASP.NET Core Kestrel and `System.Net.Http.SocketsHttpHandler`), `skir_rpc` lets you define your data models and RPC methods once in `.skir` files, generate idiomatic code with `npx skir gen`, and talk between .NET services, web browsers (over native `fetch()`, no Envoy or gRPC-Web proxy), plain `curl` requests, and backend services in any supported language—with built-in interactive **RPC Studio** (`?studio`).

> New to Skir? See the [C# guide](https://skir.build/docs/csharp), [F# guide](https://skir.build/docs/fsharp), [SkirRPC overview](https://skir.build/docs/skirrpc), or [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf).

## Features

- **All 4 RPC modes:** Unary, response-streaming, request-streaming, and full-duplex bidirectional streaming using native `IAsyncEnumerable<T>` and imperative `StreamWriter<T>` / `OpenStreamAsync` handles.
- **Consistent client ladder (`InvokeRemoteAsync` + immutable `Headers` everywhere):**
  - `SimpleRpcClient` (`skir_client`) — zero-extra-dependency HTTP/1.1 unary client (`POST`) compatible with both HTTP/1.1 services (`Service<TMeta>`) and HTTP/2 services (`RpcServer`).
  - `StreamingRpcClient` (`skir_rpc`) — full-duplex HTTP/2 (`h2` TLS & cleartext `h2c`) client for `RpcServer`, supporting all 4 RPC modes, connection pooling & session scaling, `dns:///` & `dns+https:///` load balancing, `WaitForReady`, HTTP/2 `PING` keepalives, unary retries, `gzip`/`deflate`/`br` compression, and TLS/mTLS.
- **Self-hosted single-port HTTP/2 + HTTP/1.1 server (`RpcServer` / `RpcServer<TAuthMeta>`):** Serves TLS/mTLS ALPN (`h2` + `http/1.1`) or cleartext prior-knowledge `h2c` + `http/1.1` on a single TCP port with graceful shutdown draining and full backward compatibility with HTTP/1.1 clients (`SimpleRpcClient`, browser `GET` query requests, `WebStreamingRpcClient`).
- **Compact Skir binary serialization + format-agnostic decoding:** Serializes framed `application/skir` payloads in compact Skir binary format (and uses JSON for HTTP/1.1 unary calls) while decoding via `Serializer<T>.FromBytes()` (accepting both Skir binary and UTF-8 JSON frames transparently).
- **Rename-proof routing:** Routes by stable Skir method number (`/{MethodName}:{MethodNumber}`), so renaming a method in `.skir` never breaks deployed clients.
- **Rich status & structured error detail:** All 16 canonical error codes (`RpcErrorCode.Cancelled` .. `RpcErrorCode.Unauthenticated`), immutable `Headers`, and optional string `err.Detail` (for passing serialized Skir JSON or plain text).
- **Compression:** Built-in `gzip`, `deflate` (RFC 1950 zlib), and `br` (Brotli) with streaming zip-bomb protection (`MaxReceiveMessageBytes`), plus pluggable custom `ICompressionCodec` implementations.
- **Built-in operational services:** Health checking (`CheckHealthAsync`, streaming `WatchHealthAsync`, HTTP `GET /healthz`), `?list` reflection, and interactive Skir Studio (`?studio`).

---

## Installation

```bash
dotnet add package skir_rpc
dotnet add package skir_client
```

Or add to your `.csproj` / `.fsproj`:

```xml
<ItemGroup>
  <PackageReference Include="skir_client" Version="0.1.13" />
  <PackageReference Include="skir_rpc" Version="0.1.2" />
</ItemGroup>
```

Requires **.NET 10+** (uses the built-in `Microsoft.AspNetCore.App` shared framework for `RpcServer`).

### Choosing an RPC client

| Capability | `SimpleRpcClient` (`skir_client`) | `StreamingRpcClient` (`skir_rpc`) |
|---|---|---|
| Underlying transport | `System.Net.Http.HttpClient` (HTTP/1.1 `POST`) | `SocketsHttpHandler` HTTP/2 (`h2` TLS & cleartext `h2c`) |
| Supported RPC modes | Unary (`Method<TReq, TRes>`) | Unary, Response, Request, Full-Duplex Bidi |
| Compatible services | HTTP/1.1 (`Service<TMeta>`) & HTTP/2 (`RpcServer`) | HTTP/2 (`RpcServer`) |
| Client-side LB & `dns:///` | Standard HTTP | `RoundRobin`, `PickFirst`, periodic DNS refresh, `WaitForReady`, `PING` |
| Built-in compression | Standard HTTP | `gzip`, `deflate`, `br` (Brotli), custom codecs |

---

## Quick start

### 1. Start an `RpcServer`

```csharp
using SkirClient;
using SkirRpc;

record AuthContext(string UserId);

var server = new RpcServer<AuthContext>(new RpcServerOptions<AuthContext>
{
    BasePath = "/myapi",
    ResponseCompression = "gzip",
    AuthExtractor = headers =>
    {
        string? token = headers.GetFirst("authorization");
        if (token is null || !token.StartsWith("Bearer ", StringComparison.Ordinal))
            throw new RpcException(RpcErrorCode.Unauthenticated, "Missing bearer token");
        return Task.FromResult(new AuthContext(token["Bearer ".Length..]));
    },
});

// 1. Unary RPC (Request -> Response)
server.AddMethod(Methods.GetUser, async (req, ctx) =>
{
    ctx.ResponseHeaders.Set("x-served-by", "dotnet-1");
    ctx.ResponseTrailers.Set("x-caller", ctx.Auth.UserId);
    return await FindUserAsync(req.UserId, ctx.CancellationToken);
});

// 2. Response-Streaming RPC (Request -> IAsyncEnumerable<Response>)
server.AddMethod(Methods.WatchUsers, async (req, ctx) =>
{
    await ctx.FlushResponseHeadersAsync();
    // Yield responses asynchronously until ctx.CancellationToken is triggered
    return WatchUserEventsAsync(req, ctx.CancellationToken);
});

// 3. Request-Streaming RPC (IAsyncEnumerable<Request> -> Response)
server.AddMethod(Methods.UploadLogs, async (requests, ctx) =>
{
    int count = 0;
    await foreach (var entry in requests.WithCancellation(ctx.CancellationToken))
    {
        await SaveLogAsync(entry, ctx.CancellationToken);
        count++;
    }
    return new UploadSummary { AcceptedCount = count };
});

// 4. Bidirectional-Streaming RPC (IAsyncEnumerable<Request> -> IAsyncEnumerable<Response>)
server.AddMethod(Methods.Chat, (requests, ctx) => EchoChatAsync(requests, ctx.CancellationToken));

ServerAddress address = await server.ListenAsync(port: 8787);
Console.WriteLine($"Listening on {address.Url}");
// Interactive Skir Studio UI is automatically served at http://127.0.0.1:8787/myapi?studio
```

> **Push-writer alternative:** Prefer imperative `await writer.WriteAsync(msg)` over `async IAsyncEnumerable<T>` iterators (for example when pushing from event callbacks)? Wrap your handler with `StreamWriters.UsingStreamWriter`:
> ```csharp
> server.AddMethod(Methods.WatchUsers, StreamWriters.UsingStreamWriter<WatchRequest, UserEvent, AuthContext>(
>     async (req, writer, ctx) =>
>     {
>         await writer.WriteAsync(firstEvent, ctx.CancellationToken);
>     }));
> ```
>
> **No auth metadata needed?** Use the non-generic `new RpcServer(...)` subclass instead of `RpcServer<TAuthMeta>`.

---

### 2. Call methods with `StreamingRpcClient`

```csharp
using SkirClient;
using SkirRpc;

await using var client = new StreamingRpcClient(
    "http://127.0.0.1:8787/myapi",
    new StreamingRpcClientOptions
    {
        DefaultHeaders = Headers.Of(("authorization", "Bearer my-token")),
        RequestCompression = "gzip",
        DefaultTimeout = TimeSpan.FromSeconds(5),
        WaitForReady = true,
        KeepaliveInterval = TimeSpan.FromSeconds(30),
        RetryPolicy = new RetryPolicy
        {
            MaxAttempts = 3,
            InitialBackoff = TimeSpan.FromMilliseconds(100),
            RetryableCodes = new HashSet<RpcErrorCode> { RpcErrorCode.Unavailable },
        },
    });

// 1. Unary call
var user = await client.InvokeRemoteAsync(
    Methods.GetUser,
    new GetUserRequest { UserId = 42 },
    new CallOptions
    {
        OnHeaders = h => Console.WriteLine($"Served by: {h.Get("x-served-by")}"),
        OnTrailers = t => Console.WriteLine($"Caller: {t.Get("x-caller")}"),
    });

// 2. Response-streaming call
await using var userStream = client.InvokeRemoteAsync(
    Methods.WatchUsers,
    watchReq,
    new CallOptions { Timeout = TimeSpan.FromSeconds(60) });
await foreach (var ev in userStream)
{
    Console.WriteLine(ev);
    if (ShouldStop(ev))
    {
        userStream.Cancel(); // Sends HTTP/2 RST_STREAM -> cancels ctx.CancellationToken on server
        break;
    }
}

// 3. Request-streaming call (IEnumerable / IAsyncEnumerable or imperative OpenStreamAsync)
var summary = await client.InvokeRemoteAsync(Methods.UploadLogs, [log1, log2, log3]);

await using var writable = client.OpenStreamAsync(Methods.UploadLogs);
await writable.WriteAsync(log1);
await writable.WriteAsync(log2);
writable.End();
var summary2 = await writable.ResponseAsync;

// 4. Full-duplex bidirectional streaming
await using var duplex = client.OpenStreamAsync(Methods.Chat);
await duplex.WriteAsync(new ChatMessage { Text = "hello" });
await foreach (var reply in duplex)
{
    Console.WriteLine(reply.Text);
    duplex.End();
}
```

---

## Errors & error details

Throw `RpcException` inside handlers or interceptors with any of the 16 canonical `RpcErrorCode` values, optional trailing `Headers`, and an optional string `detail` payload (e.g., JSON serialized from a Skir type):

```csharp
// Server side:
throw new RpcException(
    RpcErrorCode.ResourceExhausted,
    "API quota exceeded",
    headers: Headers.Of(("x-retry-after-ms", "1000")),
    detail: QuotaFailure.Serializer.ToJson(
        new QuotaFailure { Limit = 100, Subject = "user:42" }));

// Client side:
try
{
    await client.InvokeRemoteAsync(Methods.GetUser, req);
}
catch (RpcException ex) when (ex.Code == RpcErrorCode.ResourceExhausted)
{
    var quota = !string.IsNullOrEmpty(ex.Detail)
        ? QuotaFailure.Serializer.FromJson(ex.Detail)
        : null;
    Console.Error.WriteLine($"Quota limit={quota?.Limit}, retryAfter={ex.Headers.Get("x-retry-after-ms")}");
}
```

---

## Request headers & trailing headers

All clients and servers use immutable `Headers` (from `SkirClient`) for request headers, default headers, `OnHeaders`, `OnTrailers`, `RpcException.Headers`, and `ClientInterceptCall.Headers`, and mutable `Headers.Builder` for `ctx.ResponseHeaders` and `ctx.ResponseTrailers`:

```csharp
var headers = Headers.CreateBuilder()
    .Set("x-request-id", "req-123")
    .Append("x-tag", "blue")
    .Append("x-tag", "green")
    .Build();

await client.InvokeRemoteAsync(Methods.GetUser, req, new CallOptions { Headers = headers });
```

---

## Deadlines & cascading cancellation

Set `Timeout` or `Deadline` on `CallOptions`. When calling downstream services from inside a server handler, pass `ParentContext = ctx` to automatically propagate both the **remaining deadline budget** and **cooperative cancellation** (`ctx.CancellationToken`):

```csharp
server.AddMethod(Methods.GetOrderDashboard, async (req, ctx) =>
{
    var opts = new CallOptions { ParentContext = ctx };
    var userTask = userClient.InvokeRemoteAsync(Methods.GetUser, new GetUserRequest { UserId = req.UserId }, opts);
    var ordersTask = orderClient.InvokeRemoteAsync(Methods.ListOrders, new ListOrdersRequest { UserId = req.UserId }, opts);
    await Task.WhenAll(userTask, ordersTask);
    return BuildDashboard(userTask.Result, ordersTask.Result);
});
```

---

## Load balancing, dynamic DNS & session scaling

- **Static multi-endpoint pool:**
  ```csharp
  await using var client = new StreamingRpcClient(
      ["http://10.0.0.1:8787/myapi", "http://10.0.0.2:8787/myapi"],
      new StreamingRpcClientOptions { LoadBalancingPolicy = LoadBalancingPolicy.RoundRobin });
  ```
- **Headless Kubernetes / DNS service discovery (`dns:///` & `dns+https:///`):**
  ```csharp
  await using var client = new StreamingRpcClient(
      "dns:///user-svc.prod.svc.cluster.local:8787/myapi",
      new StreamingRpcClientOptions
      {
          LoadBalancingPolicy = LoadBalancingPolicy.RoundRobin,
          DnsRefreshInterval = TimeSpan.FromSeconds(30),
          WaitForReady = true,
      });
  ```

---

## TLS & mutual TLS (mTLS)

```csharp
var server = new RpcServer(new RpcServerOptions<object?>
{
    Tls = new TlsServerOptions
    {
        CertPem = File.ReadAllText("server-cert.pem"),
        KeyPem = File.ReadAllText("server-key.pem"),
        CaPem = File.ReadAllText("client-ca.pem"),
        RequireClientCert = true, // Inspect verified cert via ctx.TlsPeerCertificate
    },
});

await using var client = new StreamingRpcClient(
    "https://rpc.example.com:8443",
    new StreamingRpcClientOptions
    {
        Tls = new TlsClientOptions
        {
            CaPem = File.ReadAllText("server-ca.pem"),
            CertPem = File.ReadAllText("client-cert.pem"),
            KeyPem = File.ReadAllText("client-key.pem"),
        },
    });
```

---

## Interceptors

Both `ServerInterceptor<TAuthMeta>` and `ClientInterceptor` use a single unified streaming signature wrapping unary and streaming RPCs alike:

```csharp
// Server interceptor
server.Use((call, next) =>
{
    call.Context.ResponseHeaders.Set("x-intercepted", "true");
    return next(call.Requests);
});

// Client interceptor (immutable Headers via WithHeader / WithHeaders)
client.Use((call, requests, next) =>
    next(call.WithHeader("x-correlation-id", Guid.NewGuid().ToString("N")), requests));
```

---

## Built-in health checking & server reflection

```csharp
// Update overall ("") or per-service health on the server:
server.SetHealthStatus("orders", ServingStatus.Serving);

// 1. Unary RPC health check:
ServingStatus status = await client.CheckHealthAsync("orders");

// 2. Real-time streaming health watch:
await foreach (var nextStatus in client.WatchHealthAsync("orders"))
{
    Console.WriteLine($"Orders health: {nextStatus}");
}

// 3. Plain HTTP probe:
// GET http://127.0.0.1:8787/healthz?service=orders -> 200 "SERVING" or 503 "NOT_SERVING"

// 4. Schema discovery & interactive Skir Studio UI:
// GET http://127.0.0.1:8787/?list   -> JSON method list + Skir TypeDescriptors
// GET http://127.0.0.1:8787/?studio -> Interactive Skir Studio web UI
```

---

## Custom compression codecs

`gzip`, `deflate`, and `br` are built in. Implement `ICompressionCodec` (`Name`, `Compress`, `Decompress`) and pass it via `CompressionCodecs` on `RpcServerOptions<TAuthMeta>` and `StreamingRpcClientOptions`.

---

## See also

- [Skir for C# guide](https://skir.build/docs/csharp)
- [Skir for F# guide](https://skir.build/docs/fsharp)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- Example repositories: [C#](https://github.com/gepheum/skir-csharp-example) · [F#](https://github.com/gepheum/skir-fsharp-example)
- [Skir GitHub Repository](https://github.com/gepheum/skir)
- [`skir_client` on NuGet](https://www.nuget.org/packages/skir_client)
