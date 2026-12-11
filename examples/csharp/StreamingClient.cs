// C# HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir_rpc`).
//
// Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection using
// generated descriptors from `Skirout_Service.Methods`:
//   1. Built-in health check (`CheckHealthAsync`)
//   2. Unary RPCs (`AddUser`, `GetUser`) with headers, timeouts, and
//      `OnHeaders` / `OnTrailers` callbacks
//   3. Structured `RpcException` handling + typed `InvalidUserDetail` decoding
//   4. Request-streaming RPC (`BatchAddUsers`) via both `InvokeRemoteAsync` and `OpenStreamAsync`
//   5. Real-time response-streaming RPC (`WatchUsers`) with cooperative cancellation
//   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `OpenStreamAsync`
//
// Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
//   dotnet run -- standalone-server
//
// Then run:
//   dotnet run -- streaming-client

using SkirClient;
using SkirRpc;
using Skirout_Service;
using Skirout_User;

static class StreamingClient
{
    public static async Task RunAsync(string serviceUrl = "http://127.0.0.1:8787/myapi")
    {
        await using var client = new StreamingRpcClient(
            serviceUrl,
            new StreamingRpcClientOptions
            {
                DefaultHeaders = Headers.Of(("x-client-name", "csharp-h2-client")),
                RequestCompression = "gzip",
                DefaultTimeout = TimeSpan.FromSeconds(5),
            });

        // 1. Built-in health check
        ServingStatus health = await client.CheckHealthAsync("users");
        Console.WriteLine($"1. Health status of 'users': {health}");

        // 2. Unary RPCs with response headers & trailers
        string totalUsersTrailer = "?";
        await client.InvokeRemoteAsync(
            Methods.AddUser,
            new AddUserRequest { User = Consts.Tarzan },
            new CallOptions
            {
                OnHeaders = h => Console.WriteLine($"2. AddUser handled by: {h.GetFirst("x-handled-by") ?? "?"}"),
                OnTrailers = t => totalUsersTrailer = t.GetFirst("x-total-users") ?? "?",
            });

        GetUserResponse fetched = await client.InvokeRemoteAsync(
            Methods.GetUser,
            new GetUserRequest { UserId = Consts.Tarzan.UserId });
        Console.WriteLine(
            $"   Retrieved user: {fetched.User?.Name} (total users trailer: {totalUsersTrailer})");

        // 3. Structured `RpcException` with JSON detail payload
        try
        {
            await client.InvokeRemoteAsync(
                Methods.AddUser,
                new AddUserRequest
                {
                    User = new User
                    {
                        UserId = 1,
                        Name = "",
                        Quote = "",
                        Pets = [],
                        SubscriptionStatus = SubscriptionStatus.Free,
                    },
                });
        }
        catch (RpcException ex) when (ex.Code == RpcErrorCode.InvalidArgument)
        {
            InvalidUserDetail? detail = !string.IsNullOrEmpty(ex.Detail)
                ? InvalidUserDetail.Serializer.FromJson(ex.Detail)
                : null;
            Console.WriteLine(
                $"3. Caught expected {ex.Code}: \"{ex.Message}\" -> " +
                $"detail: field='{detail?.Field}', reason='{detail?.Reason}'");
        }

        // 4. Request-streaming RPC (`BatchAddUsers`)
        // Option A: pass an IEnumerable directly to `InvokeRemoteAsync`
        BatchAddUsersSummary summary1 = await client.InvokeRemoteAsync(
            Methods.BatchAddUsers,
            [
                NewUser(10, "Jane Porter"),
                NewUser(11, "Professor Porter"),
            ]);
        Console.WriteLine(
            $"4a. BatchAddUsers (enumerable): added {summary1.AddedCount} users ({string.Join(", ", summary1.UserIds)})");

        // Option B: push messages imperatively with `OpenStreamAsync`
        await using var upload = client.OpenStreamAsync(Methods.BatchAddUsers);
        await upload.WriteAsync(NewUser(12, "Kala"));
        await upload.WriteAsync(NewUser(13, "Terk"));
        upload.End();
        BatchAddUsersSummary summary2 = await upload.ResponseAsync;
        Console.WriteLine(
            $"4b. BatchAddUsers (OpenStreamAsync): added {summary2.AddedCount} users ({string.Join(", ", summary2.UserIds)})");

        // 5. Response-streaming RPC (`WatchUsers`)
        // Include existing users first, then add a live user once the stream is active.
        await using var watchCall = client.InvokeRemoteAsync(
            Methods.WatchUsers,
            new WatchUsersRequest { IncludeExisting = true });

        Task? insertTask = null;
        await foreach (var ev in watchCall)
        {
            if (insertTask is null)
            {
                insertTask = client.InvokeRemoteAsync(
                    Methods.AddUser,
                    new AddUserRequest { User = NewUser(99, "Tantor") });
            }

            if (ev.User.UserId == 99)
            {
                Console.WriteLine(
                    $"5. WatchUsers live event: user #{ev.User.UserId} ({ev.User.Name}) added at {ev.AddedAt:O}");
                watchCall.Cancel();
                break;
            }
        }

        if (insertTask is not null)
        {
            await insertTask;
        }

        // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
        await using var chat = client.OpenStreamAsync(Methods.SupportChat);
        await chat.WriteAsync(new ChatMessage { Sender = "alice", Text = "Hi there!" });

        bool sentFollowUp = false;
        await foreach (var reply in chat)
        {
            Console.WriteLine($"6. SupportChat [{reply.Sender}]: {reply.Text}");
            if (reply.Text.Contains("Hi there!") && !sentFollowUp)
            {
                sentFollowUp = true;
                await chat.WriteAsync(new ChatMessage
                {
                    Sender = "alice",
                    Text = "Are my users saved?",
                });
            }
            else if (reply.Text.Contains("Are my users saved?"))
            {
                chat.End();
            }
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
}
