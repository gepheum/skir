// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir_client`).
//
// As an HTTP/1.1 SkirRPC client, `SimpleRpcClient` is compatible with BOTH:
//   - Embedded HTTP/1.1 services (`StartService`)
//   - Standalone HTTP/2 `RpcServer` (`StandaloneServer` from `skir_rpc`)
//
// For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
// headers, and structured `RpcException` details over streams, see `StreamingClient.cs`.
//
// Run with:
//   dotnet run -- simple-client

using SkirClient;
using Skirout_Service;
using Skirout_User;

static class SimpleClient
{
    public static async Task RunAsync(string serviceUrl = "http://127.0.0.1:8787/myapi")
    {
        using var client = new SimpleRpcClient(
            serviceUrl,
            new SimpleRpcClientOptions
            {
                DefaultHeaders = Headers.Of(("x-client-name", "csharp-simple-client")),
                DefaultTimeout = TimeSpan.FromSeconds(5),
            });

        Console.WriteLine("Adding 2 users: John Doe and Tarzan");

        await client.InvokeRemoteAsync(
            Methods.AddUser,
            new AddUserRequest
            {
                User = new User
                {
                    UserId = 42,
                    Name = "John Doe",
                    Quote = "Coffee is just a socially acceptable form of rage.",
                    Pets = [],
                    SubscriptionStatus = SubscriptionStatus.Free,
                },
            });

        await client.InvokeRemoteAsync(
            Methods.AddUser,
            new AddUserRequest { User = Consts.Tarzan });

        Console.WriteLine("Done");

        GetUserResponse foundUser = await client.InvokeRemoteAsync(
            Methods.GetUser,
            new GetUserRequest { UserId = Consts.Tarzan.UserId });

        Console.WriteLine($"Found user: {foundUser.User}");
    }
}
