// Automated end-to-end RPC tests covering `RpcServer`, `StreamingRpcClient`,
// `SimpleRpcClient`, all 5 RPC methods, typed error details, and health checks.
//
// Run with:
//   dotnet run --project FsharpExample.fsproj -- test-rpc

module RpcTests

open System
open System.Linq
open System.Threading.Tasks
open SkirClient
open SkirRpc
open Skirout_Service
open Skirout_User

let private check (condition: bool) (message: string) =
    if not condition then
        failwithf "Assertion failed: %s" message

let private newUser (userId: int) (name: string) : User =
    User.Create(userId = userId, name = name, subscriptionStatus = SubscriptionStatus.Free)

let runAllAsync () : Task =
    task {
        printfn "Running F# SkirRPC end-to-end tests..."

        let server = StandaloneServer.createServer true
        let! addr = server.ListenAsync(port = 0, host = "127.0.0.1")

        let streamingClient =
            new StreamingRpcClient(
                addr.Url,
                StreamingRpcClientOptions(
                    DefaultHeaders = Headers.Of(struct ("x-client-name", "fsharp-test-h2")),
                    RequestCompression = "gzip",
                    DefaultTimeout = Nullable(TimeSpan.FromSeconds(5.0))
                )
            )

        use simpleClient =
            new SimpleRpcClient(
                addr.Url,
                SimpleRpcClientOptions(
                    DefaultHeaders = Headers.Of(struct ("x-client-name", "fsharp-test-simple")),
                    DefaultTimeout = Nullable(TimeSpan.FromSeconds(5.0))
                )
            )

        try
            // 1. Health check
            let! health = streamingClient.CheckHealthAsync("users")
            check (health = ServingStatus.Serving) (sprintf "Expected Serving, got %O" health)

            // 2. Unary RPCs + response headers & trailers via StreamingRpcClient
            let mutable handledBy = ""
            let mutable totalUsers = ""

            let! _ =
                streamingClient.InvokeRemoteAsync(
                    Methods.AddUser,
                    AddUserRequest.Create(user = Consts.Tarzan),
                    CallOptions(
                        OnHeaders = Action<Headers>(fun h -> handledBy <- h.GetFirst("x-handled-by") |> Option.ofObj |> Option.defaultValue ""),
                        OnTrailers = Action<Headers>(fun t -> totalUsers <- t.GetFirst("x-total-users") |> Option.ofObj |> Option.defaultValue "")
                    )
                )

            check (handledBy = "rpc-server") (sprintf "Expected rpc-server, got '%s'" handledBy)
            check (totalUsers = "1") (sprintf "Expected 1, got '%s'" totalUsers)

            let! fetched =
                streamingClient.InvokeRemoteAsync(
                    Methods.GetUser,
                    GetUserRequest.Create(userId = Consts.Tarzan.UserId)
                )

            check (fetched.User |> Option.map (fun u -> u.Name) = Some "Tarzan") "Expected Tarzan"

            // 3. SimpleRpcClient calling the same RpcServer over HTTP/1.1
            let! _ =
                simpleClient.InvokeRemoteAsync(
                    Methods.AddUser,
                    AddUserRequest.Create(user = newUser 7 "Jane")
                )

            let! fromSimple =
                simpleClient.InvokeRemoteAsync(
                    Methods.GetUser,
                    GetUserRequest.Create(userId = 7)
                )

            check (fromSimple.User |> Option.map (fun u -> u.Name) = Some "Jane") "Expected Jane"

            // 4. Structured RpcException detail on empty user name
            let mutable caughtInvalid = false

            try
                let! _ =
                    streamingClient.InvokeRemoteAsync(
                        Methods.AddUser,
                        AddUserRequest.Create(user = newUser 9 "")
                    )

                ()
            with :? RpcException as ex ->
                caughtInvalid <- true
                check (ex.Code = RpcErrorCode.InvalidArgument) (sprintf "Expected InvalidArgument, got %O" ex.Code)
                check (not (String.IsNullOrEmpty(ex.Detail))) "Expected InvalidUserDetail JSON in RpcException.Detail"
                let detail = InvalidUserDetail.Serializer.FromJson(ex.Detail)
                check (detail.Field = "name") (sprintf "Expected field='name', got '%s'" detail.Field)

            check caughtInvalid "Expected RpcException for empty user name"

            // 5. Request-streaming RPC (BatchAddUsers)
            let! batchSummary =
                streamingClient.InvokeRemoteAsync(
                    Methods.BatchAddUsers,
                    [| newUser 20 "Kala"; newUser 21 "Terk" |]
                )

            check (batchSummary.AddedCount = 2) (sprintf "Expected 2, got %d" batchSummary.AddedCount)
            check (batchSummary.UserIds.SequenceEqual([| 20; 21 |])) "Unexpected batch user IDs"

            // 6. Response-streaming RPC (WatchUsers)
            let watchCall =
                streamingClient.InvokeRemoteAsync(
                    Methods.WatchUsers,
                    WatchUsersRequest.Create(includeExisting = true)
                )

            let mutable streamedName = ""

            try
                let mutable addLiveTask: Task<AddUserResponse> option = None
                let enumerator = watchCall.GetAsyncEnumerator()

                try
                    let mutable keepReading = true

                    while keepReading do
                        let! moved = enumerator.MoveNextAsync()

                        if moved then
                            let ev = enumerator.Current

                            if addLiveTask.IsNone then
                                addLiveTask <-
                                    Some(
                                        streamingClient.InvokeRemoteAsync(
                                            Methods.AddUser,
                                            AddUserRequest.Create(user = newUser 88 "Tantor")
                                        )
                                    )

                            if ev.User.UserId = 88 then
                                streamedName <- ev.User.Name
                                watchCall.Cancel()
                                keepReading <- false
                        else
                            keepReading <- false
                finally
                    enumerator.DisposeAsync().AsTask().GetAwaiter().GetResult()

                match addLiveTask with
                | Some t ->
                    let! _ = t
                    ()
                | None -> ()
            finally
                watchCall.DisposeAsync().AsTask().GetAwaiter().GetResult()

            check (streamedName = "Tantor") (sprintf "Expected Tantor, got '%s'" streamedName)

            // 7. Full-duplex bidirectional streaming RPC (SupportChat)
            let chat = streamingClient.OpenStreamAsync(Methods.SupportChat)
            let replies = ResizeArray<string>()

            try
                do! chat.WriteAsync(ChatMessage.Create(sender = "tester", text = "ping"))
                let enumerator = chat.GetAsyncEnumerator()

                try
                    let mutable hasNext = true

                    while hasNext do
                        let! moved = enumerator.MoveNextAsync()

                        if moved then
                            replies.Add(enumerator.Current.Text)

                            if replies.Count >= 2 then
                                chat.End()
                        else
                            hasNext <- false
                finally
                    enumerator.DisposeAsync().AsTask().GetAwaiter().GetResult()
            finally
                chat.DisposeAsync().AsTask().GetAwaiter().GetResult()

            check (replies.Count = 2) (sprintf "Expected 2 replies, got %d" replies.Count)
            check (replies.[0].Contains("Welcome fsharp-test-h2!")) (sprintf "Unexpected welcome: %s" replies.[0])
            check (replies.[1].Contains("Echo to tester: \"ping\"")) (sprintf "Unexpected echo: %s" replies.[1])

            // 8. Run demo entrypoints against ephemeral server
            do! StreamingClient.runAsync addr.Url
            do! SimpleClient.runAsync addr.Url

            printfn "All F# SkirRPC end-to-end tests passed!"
        finally
            streamingClient.DisposeAsync().AsTask().GetAwaiter().GetResult()
            server.ShutdownAsync(gracePeriod = Nullable(TimeSpan.FromMilliseconds(200.0))).GetAwaiter().GetResult()
    }
