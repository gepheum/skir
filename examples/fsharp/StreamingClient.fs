// F# HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir_rpc`).
//
// Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection:
//   1. Built-in health check (`CheckHealthAsync`)
//   2. Unary RPCs (`AddUser`, `GetUser`) with headers & trailers callbacks
//   3. Structured `RpcException` handling + typed `InvalidUserDetail` decoding
//   4. Request-streaming RPC (`BatchAddUsers`) via both `InvokeRemoteAsync` and `OpenStreamAsync`
//   5. Real-time response-streaming RPC (`WatchUsers`) with cooperative cancellation
//   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `OpenStreamAsync`
//
// Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
//   dotnet run --project FsharpExample.fsproj -- standalone-server
//
// Then run:
//   dotnet run --project FsharpExample.fsproj -- streaming-client

module StreamingClient

open System
open System.Threading.Tasks
open SkirClient
open SkirRpc
open Skirout_Service
open Skirout_User

let private newUser (userId: int) (name: string) : User =
    User.Create(userId = userId, name = name, subscriptionStatus = SubscriptionStatus.Free)

let runAsync (serviceUrl: string) : Task =
    task {
        let client =
            new StreamingRpcClient(
                serviceUrl,
                StreamingRpcClientOptions(
                    DefaultHeaders = Headers.Of(struct ("x-client-name", "fsharp-h2-client")),
                    RequestCompression = "gzip",
                    DefaultTimeout = Nullable(TimeSpan.FromSeconds(5.0))
                )
            )

        try
            // 1. Built-in health check
            let! health = client.CheckHealthAsync("users")
            printfn "1. Health status of 'users': %O" health

            // 2. Unary RPCs with response headers & trailers
            let mutable totalUsersTrailer = "?"

            let! _ =
                client.InvokeRemoteAsync(
                    Methods.AddUser,
                    AddUserRequest.Create(user = Consts.Tarzan),
                    CallOptions(
                        OnHeaders =
                            Action<Headers>(fun h ->
                                let handledBy =
                                    match h.GetFirst("x-handled-by") with
                                    | null -> "?"
                                    | v -> v

                                printfn "2. AddUser handled by: %s" handledBy),
                        OnTrailers =
                            Action<Headers>(fun t ->
                                totalUsersTrailer <-
                                    match t.GetFirst("x-total-users") with
                                    | null -> "?"
                                    | v -> v)
                    )
                )

            let! fetched =
                client.InvokeRemoteAsync(
                    Methods.GetUser,
                    GetUserRequest.Create(userId = Consts.Tarzan.UserId)
                )

            let fetchedName =
                match fetched.User with
                | Some u -> u.Name
                | None -> "<none>"

            printfn "   Retrieved user: %s (total users trailer: %s)" fetchedName totalUsersTrailer

            // 3. Structured `RpcException` with JSON detail payload
            try
                let! _ =
                    client.InvokeRemoteAsync(
                        Methods.AddUser,
                        AddUserRequest.Create(user = newUser 1 "")
                    )

                ()
            with :? RpcException as ex when ex.Code = RpcErrorCode.InvalidArgument ->
                let detail =
                    if String.IsNullOrEmpty(ex.Detail) then
                        InvalidUserDetail.Default
                    else
                        InvalidUserDetail.Serializer.FromJson(ex.Detail)
                printfn "3. Caught expected %O: \"%s\" -> detail: field='%s', reason='%s'" ex.Code ex.Message detail.Field detail.Reason

            // 4. Request-streaming RPC (`BatchAddUsers`)
            // Option A: pass an IEnumerable directly to `InvokeRemoteAsync`
            let! summary1 =
                client.InvokeRemoteAsync(
                    Methods.BatchAddUsers,
                    [| newUser 10 "Jane Porter"; newUser 11 "Professor Porter" |]
                )

            printfn
                "4a. BatchAddUsers (enumerable): added %d users (%s)"
                summary1.AddedCount
                (String.Join(", ", summary1.UserIds))

            // Option B: push messages imperatively with `OpenStreamAsync`
            let upload = client.OpenStreamAsync(Methods.BatchAddUsers)

            try
                do! upload.WriteAsync(newUser 12 "Kala")
                do! upload.WriteAsync(newUser 13 "Terk")
                upload.End()
                let! summary2 = upload.ResponseAsync

                printfn
                    "4b. BatchAddUsers (OpenStreamAsync): added %d users (%s)"
                    summary2.AddedCount
                    (String.Join(", ", summary2.UserIds))
            finally
                upload.DisposeAsync().AsTask().GetAwaiter().GetResult()

            // 5. Response-streaming RPC (`WatchUsers`)
            let watchCall =
                client.InvokeRemoteAsync(
                    Methods.WatchUsers,
                    WatchUsersRequest.Create(includeExisting = true)
                )

            try
                let mutable insertTask: Task<AddUserResponse> option = None
                let enumerator = watchCall.GetAsyncEnumerator()

                try
                    let mutable keepReading = true

                    while keepReading do
                        let! moved = enumerator.MoveNextAsync()

                        if moved then
                            let ev = enumerator.Current

                            if insertTask.IsNone then
                                insertTask <-
                                    Some(
                                        client.InvokeRemoteAsync(
                                            Methods.AddUser,
                                            AddUserRequest.Create(user = newUser 99 "Tantor")
                                        )
                                    )

                            if ev.User.UserId = 99 then
                                printfn
                                    "5. WatchUsers live event: user #%d (%s) added at %s"
                                    ev.User.UserId
                                    ev.User.Name
                                    (ev.AddedAt.ToString("O"))

                                watchCall.Cancel()
                                keepReading <- false
                        else
                            keepReading <- false
                finally
                    enumerator.DisposeAsync().AsTask().GetAwaiter().GetResult()

                match insertTask with
                | Some t ->
                    let! _ = t
                    ()
                | None -> ()
            finally
                watchCall.DisposeAsync().AsTask().GetAwaiter().GetResult()

            // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
            let chat = client.OpenStreamAsync(Methods.SupportChat)

            try
                do! chat.WriteAsync(ChatMessage.Create(sender = "alice", text = "Hi there!"))
                let mutable sentFollowUp = false
                let enumerator = chat.GetAsyncEnumerator()

                try
                    let mutable hasNext = true

                    while hasNext do
                        let! moved = enumerator.MoveNextAsync()

                        if moved then
                            let reply = enumerator.Current
                            printfn "6. SupportChat [%s]: %s" reply.Sender reply.Text

                            if reply.Text.Contains("Hi there!") && not sentFollowUp then
                                sentFollowUp <- true
                                do! chat.WriteAsync(ChatMessage.Create(sender = "alice", text = "Are my users saved?"))
                            elif reply.Text.Contains("Are my users saved?") then
                                chat.End()
                        else
                            hasNext <- false
                finally
                    enumerator.DisposeAsync().AsTask().GetAwaiter().GetResult()
            finally
                chat.DisposeAsync().AsTask().GetAwaiter().GetResult()
        finally
            client.DisposeAsync().AsTask().GetAwaiter().GetResult()
    }
