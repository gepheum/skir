// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir_rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
//
// All unary and streaming method descriptors (`AddUser`, `GetUser`,
// `WatchUsers`, `BatchAddUsers`, `SupportChat`) are generated directly from
// `skir-src/service.skir` by `npx skir gen`.
//
// Demonstrates:
//   1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
//      typed `RpcException` validation details (`InvalidUserDetail`)
//   2. Response-streaming RPC (`WatchUsers`) via `StreamWriters.UsingStreamWriter`
//      pushing live user-creation events until the client cancels
//   3. Request-streaming RPC (`BatchAddUsers`) consuming `IAsyncEnumerable<User>`
//   4. Full-duplex bidirectional-streaming RPC (`SupportChat`)
//   5. Auth header extraction (`AuthExtractor`), server interceptors, gzip
//      compression, health status (`/healthz`), Skir Studio (`/myapi?studio`),
//      and HTTP/1.1 client compatibility on the same port.
//
// Run with:
//   dotnet run -- standalone-server
//
// Then in another terminal try either:
//   dotnet run -- streaming-client  # `StreamingRpcClient` (HTTP/2, all 4 modes)
//   dotnet run -- simple-client     # `SimpleRpcClient` (HTTP/1.1 client)

using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using SkirClient;
using SkirRpc;
using Skirout_Service;
using Skirout_User;

sealed record AuthContext(string CallerName);

static class StandaloneServer
{
    public static RpcServer<AuthContext> CreateServer(bool quiet = false)
    {
        var users = new ConcurrentDictionary<int, User>();
        var watchers = new ConcurrentDictionary<Guid, Func<UserAddedEvent, ValueTask>>();

        void StoreUser(User user)
        {
            if (string.IsNullOrWhiteSpace(user.Name))
            {
                throw new RpcException(
                    RpcErrorCode.InvalidArgument,
                    "User name must not be empty")
                    .WithDetail(
                        InvalidUserDetail.Serializer,
                        new InvalidUserDetail
                        {
                            Field = "name",
                            Reason = "name must not be empty",
                        });
            }

            if (user.UserId <= 0)
            {
                throw new RpcException(
                    RpcErrorCode.InvalidArgument,
                    $"Invalid user_id: {user.UserId}")
                    .WithDetail(
                        InvalidUserDetail.Serializer,
                        new InvalidUserDetail
                        {
                            Field = "user_id",
                            Reason = "user_id must be a positive integer",
                        });
            }

            users[user.UserId] = user;
            var ev = new UserAddedEvent
            {
                User = user,
                AddedAt = DateTimeOffset.UtcNow,
            };

            foreach (var notify in watchers.Values)
            {
                _ = Task.Run(async () =>
                {
                    try
                    {
                        await notify(ev);
                    }
                    catch
                    {
                        // Ignore closed/cancelled watcher streams.
                    }
                });
            }
        }

        var server = new RpcServer<AuthContext>(new RpcServerOptions<AuthContext>
        {
            BasePath = "/myapi",
            ResponseCompression = "gzip",
            AuthExtractor = headers =>
                Task.FromResult(new AuthContext(headers.GetFirst("x-client-name") ?? "anonymous")),
        });

        // Unified interceptor wrapping both unary and streaming RPCs.
        if (!quiet)
        {
            server.Use((call, next) => LogCallAsync(call, next));
        }

        // Report service-specific health (`CheckHealthAsync("users")`, `/myapi/healthz?service=users`).
        server.SetHealthStatus("users", ServingStatus.Serving);

        // 1. Unary: AddUser
        server.AddMethod(Methods.AddUser, (req, ctx) =>
        {
            StoreUser(req.User);
            ctx.ResponseHeaders.Set("x-handled-by", "rpc-server");
            ctx.ResponseTrailers.Set("x-total-users", users.Count.ToString());
            return Task.FromResult(AddUserResponse.Default);
        });

        // 2. Unary: GetUser
        server.AddMethod(Methods.GetUser, (req, ctx) =>
        {
            ctx.ResponseHeaders.Set("x-handled-by", "rpc-server");
            User? found = users.TryGetValue(req.UserId, out var user) ? user : null;
            return Task.FromResult(new GetUserResponse { User = found });
        });

        // 3. Response-streaming (push-writer style): WatchUsers
        server.AddMethod(
            Methods.WatchUsers,
            StreamWriters.UsingStreamWriter<WatchUsersRequest, UserAddedEvent, AuthContext>(
                async (req, writer, ctx) =>
                {
                    ctx.ResponseHeaders.Set("x-stream-mode", "live");
                    await ctx.FlushResponseHeadersAsync();

                    var watcherId = Guid.NewGuid();
                    watchers[watcherId] = ev => writer.WriteAsync(ev, ctx.CancellationToken);
                    try
                    {
                        if (req.IncludeExisting)
                        {
                            foreach (var existing in users.Values)
                            {
                                await writer.WriteAsync(
                                    new UserAddedEvent
                                    {
                                        User = existing,
                                        AddedAt = DateTimeOffset.UtcNow,
                                    },
                                    ctx.CancellationToken);
                            }
                        }

                        var cancelledTcs = new TaskCompletionSource(
                            TaskCreationOptions.RunContinuationsAsynchronously);
                        using var reg = ctx.CancellationToken.Register(
                            () => cancelledTcs.TrySetResult());
                        await cancelledTcs.Task;
                    }
                    finally
                    {
                        watchers.TryRemove(watcherId, out _);
                    }
                }));

        // 4. Request-streaming: BatchAddUsers
        server.AddMethod(Methods.BatchAddUsers, async (requests, ctx) =>
        {
            var addedIds = new List<int>();
            await foreach (var user in requests.WithCancellation(ctx.CancellationToken))
            {
                StoreUser(user);
                addedIds.Add(user.UserId);
            }

            ctx.ResponseTrailers.Set("x-total-users", users.Count.ToString());
            return new BatchAddUsersSummary
            {
                AddedCount = addedIds.Count,
                UserIds = [.. addedIds],
            };
        });

        // 5. Full-duplex bidirectional streaming: SupportChat
        server.AddMethod(Methods.SupportChat, (requests, ctx) => SupportChatAsync(requests, ctx, users));

        return server;
    }

    private static async IAsyncEnumerable<object?> LogCallAsync(
        ServerInterceptCall<AuthContext> call,
        Func<IAsyncEnumerable<object?>, IAsyncEnumerable<object?>> next)
    {
        var sw = Stopwatch.StartNew();
        try
        {
            await foreach (var item in next(call.Requests))
            {
                yield return item;
            }
        }
        finally
        {
            Console.WriteLine(
                $"{call.Context.Method.Name} " +
                $"from '{call.Context.Auth.CallerName}' finished in {sw.Elapsed.TotalMilliseconds:F1}ms");
        }
    }

    private static async IAsyncEnumerable<ChatMessage> SupportChatAsync(
        IAsyncEnumerable<ChatMessage> messages,
        ServerCallContext<AuthContext> ctx,
        ConcurrentDictionary<int, User> users)
    {
        yield return new ChatMessage
        {
            Sender = "bot",
            Text = $"Welcome {ctx.Auth.CallerName}! How can I help?",
        };

        await foreach (var incoming in messages.WithCancellation(ctx.CancellationToken))
        {
            int knownUsers = users.Count;
            yield return new ChatMessage
            {
                Sender = "bot",
                Text = $"Echo to {incoming.Sender}: \"{incoming.Text}\" (currently {knownUsers} users stored)",
            };
        }
    }

    public static async Task RunAsync()
    {
        var server = CreateServer();
        ServerAddress address = await server.ListenAsync(port: 8787, host: "127.0.0.1");
        Console.WriteLine($"SkirRPC standalone server listening at {address.Url}");
        Console.WriteLine($"  - Skir Studio:  {address.Url}?studio");
        Console.WriteLine($"  - Method list:  {address.Url}?list");
        Console.WriteLine($"  - Health probe: {address.Url}/healthz?service=users");

        var stopTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Console.CancelKeyPress += (_, e) =>
        {
            e.Cancel = true;
            stopTcs.TrySetResult();
        };

        await stopTcs.Task;
        Console.WriteLine("\nDraining active RPCs and shutting down...");
        await server.ShutdownAsync();
    }
}
