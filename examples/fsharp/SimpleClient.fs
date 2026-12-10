// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir_client`).
//
// As an HTTP/1.1 SkirRPC client, `SimpleRpcClient` is compatible with BOTH:
//   - Embedded HTTP/1.1 services (`StartService`)
//   - Standalone HTTP/2 `RpcServer` (`StandaloneServer` from `skir_rpc`)
//
// Run with:
//   dotnet run --project FsharpExample.fsproj -- simple-client

module SimpleClient

open System
open System.Threading.Tasks
open SkirClient
open Skirout_Service
open Skirout_User

let runAsync (serviceUrl: string) : Task =
    task {
        use client =
            new SimpleRpcClient(
                serviceUrl,
                SimpleRpcClientOptions(
                    DefaultHeaders = Headers.Of(struct ("x-client-name", "fsharp-simple-client")),
                    DefaultTimeout = Nullable(TimeSpan.FromSeconds(5.0))
                )
            )

        printfn "Adding 2 users: John Doe and Tarzan"

        let! _ =
            client.InvokeRemoteAsync(
                Methods.AddUser,
                AddUserRequest.Create(
                    user =
                        User.Create(
                            userId = 42,
                            name = "John Doe",
                            quote = "Coffee is just a socially acceptable form of rage.",
                            subscriptionStatus = SubscriptionStatus.Free
                        )
                )
            )

        let! _ =
            client.InvokeRemoteAsync(
                Methods.AddUser,
                AddUserRequest.Create(user = Consts.Tarzan)
            )

        printfn "Done"

        let! foundUser =
            client.InvokeRemoteAsync(
                Methods.GetUser,
                GetUserRequest.Create(userId = Consts.Tarzan.UserId)
            )

        match foundUser.User with
        | Some user -> printfn "Found user: %O" user
        | None -> printfn "User not found"
    }
