// Automated end-to-end RPC tests covering `RpcServer`, `StreamingRpcClient`,
// `SimpleRpcClient`, all 5 RPC methods, typed error details, and health checks.
//
// Run with:
//   dotnet run -- test-rpc

using SkirClient;
using SkirRpc;
using Skirout_Service;
using Skirout_User;

static class RpcTests
{
    public static async Task RunAllAsync()
    {
        Console.WriteLine("Running SkirRPC end-to-end tests...");

        var server = StandaloneServer.CreateServer(quiet: true);
        ServerAddress addr = await server.ListenAsync(port: 0, host: "127.0.0.1");

        await using var streamingClient = new StreamingRpcClient(
            addr.Url,
            new StreamingRpcClientOptions
            {
                DefaultHeaders = Headers.Of(("x-client-name", "csharp-test-h2")),
                RequestCompression = "gzip",
                DefaultTimeout = TimeSpan.FromSeconds(5),
            });

        using var simpleClient = new SimpleRpcClient(
            addr.Url,
            new SimpleRpcClientOptions
            {
                DefaultHeaders = Headers.Of(("x-client-name", "csharp-test-simple")),
                DefaultTimeout = TimeSpan.FromSeconds(5),
            });

        try
        {
            // 1. Health check
            ServingStatus health = await streamingClient.CheckHealthAsync("users");
            Assert(health == ServingStatus.Serving, $"Expected Serving, got {health}");

            // 2. Unary RPCs + response headers & trailers via StreamingRpcClient
            string? handledBy = null;
            string? totalUsers = null;
            await streamingClient.InvokeRemoteAsync(
                Methods.AddUser,
                new AddUserRequest { User = Consts.Tarzan },
                new CallOptions
                {
                    OnHeaders = h => handledBy = h.GetFirst("x-handled-by"),
                    OnTrailers = t => totalUsers = t.GetFirst("x-total-users"),
                });
            Assert(handledBy == "rpc-server", $"Expected x-handled-by=rpc-server, got {handledBy}");
            Assert(totalUsers == "1", $"Expected x-total-users=1, got {totalUsers}");

            GetUserResponse fetched = await streamingClient.InvokeRemoteAsync(
                Methods.GetUser,
                new GetUserRequest { UserId = Consts.Tarzan.UserId });
            Assert(fetched.User?.Name == "Tarzan", $"Expected Tarzan, got {fetched.User?.Name}");

            // 3. SimpleRpcClient calling the same RpcServer over HTTP/1.1
            await simpleClient.InvokeRemoteAsync(
                Methods.AddUser,
                new AddUserRequest { User = NewUser(7, "Jane") });
            GetUserResponse fromSimple = await simpleClient.InvokeRemoteAsync(
                Methods.GetUser,
                new GetUserRequest { UserId = 7 });
            Assert(fromSimple.User?.Name == "Jane", $"Expected Jane, got {fromSimple.User?.Name}");

            // 4. Typed RpcException detail on empty user name
            bool caughtInvalid = false;
            try
            {
                await streamingClient.InvokeRemoteAsync(
                    Methods.AddUser,
                    new AddUserRequest { User = NewUser(9, "") });
            }
            catch (RpcException ex)
            {
                caughtInvalid = true;
                Assert(ex.Code == RpcErrorCode.InvalidArgument, $"Expected InvalidArgument, got {ex.Code}");
                Assert(!string.IsNullOrEmpty(ex.Detail), "Expected InvalidUserDetail JSON in RpcException.Detail");
                InvalidUserDetail detail = InvalidUserDetail.Serializer.FromJson(ex.Detail);
                Assert(detail.Field == "name", $"Expected field='name', got '{detail.Field}'");
            }
            Assert(caughtInvalid, "Expected RpcException for empty user name");

            // 5. Request-streaming RPC (BatchAddUsers)
            BatchAddUsersSummary batchSummary = await streamingClient.InvokeRemoteAsync(
                Methods.BatchAddUsers,
                [NewUser(20, "Kala"), NewUser(21, "Terk")]);
            Assert(batchSummary.AddedCount == 2, $"Expected 2 added, got {batchSummary.AddedCount}");
            Assert(
                batchSummary.UserIds.SequenceEqual([20, 21]),
                $"Unexpected user IDs: {string.Join(", ", batchSummary.UserIds)}");

            // 6. Response-streaming RPC (WatchUsers)
            await using var watchCall = streamingClient.InvokeRemoteAsync(
                Methods.WatchUsers,
                new WatchUsersRequest { IncludeExisting = true });

            Task? addLiveTask = null;
            string? streamedName = null;
            await foreach (var ev in watchCall)
            {
                if (addLiveTask is null)
                {
                    addLiveTask = streamingClient.InvokeRemoteAsync(
                        Methods.AddUser,
                        new AddUserRequest { User = NewUser(88, "Tantor") });
                }

                if (ev.User.UserId == 88)
                {
                    streamedName = ev.User.Name;
                    watchCall.Cancel();
                    break;
                }
            }
            if (addLiveTask is not null)
            {
                await addLiveTask;
            }
            Assert(streamedName == "Tantor", $"Expected Tantor, got {streamedName}");

            // 7. Full-duplex bidirectional streaming RPC (SupportChat)
            await using var chat = streamingClient.OpenStreamAsync(Methods.SupportChat);
            await chat.WriteAsync(new ChatMessage { Sender = "tester", Text = "ping" });

            var replies = new List<string>();
            await foreach (var msg in chat)
            {
                replies.Add(msg.Text);
                if (replies.Count >= 2)
                {
                    chat.End();
                }
            }
            Assert(replies.Count == 2, $"Expected 2 chat replies, got {replies.Count}");
            Assert(replies[0].Contains("Welcome csharp-test-h2!"), $"Unexpected welcome: {replies[0]}");
            Assert(replies[1].Contains("Echo to tester: \"ping\""), $"Unexpected echo: {replies[1]}");

            // 8. Run demo entrypoints against ephemeral server
            await StreamingClient.RunAsync(addr.Url);
            await SimpleClient.RunAsync(addr.Url);

            Console.WriteLine("All SkirRPC end-to-end tests passed!");
        }
        finally
        {
            await server.ShutdownAsync(gracePeriod: TimeSpan.FromMilliseconds(200));
        }
    }

    private static User NewUser(int userId, string name) => new()
    {
        UserId = userId,
        Name = name,
        Quote = "",
        Pets = [],
        SubscriptionStatus = SubscriptionStatus.Free,
    };

    private static void Assert(bool condition, string message)
    {
        if (!condition)
            throw new Exception($"Assertion failed: {message}");
    }
}
