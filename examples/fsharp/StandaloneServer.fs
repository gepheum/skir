// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir_rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient`).
//
// All unary and streaming method descriptors (`AddUser`, `GetUser`,
// `WatchUsers`, `BatchAddUsers`, `SupportChat`) are generated directly from
// `skir-src/service.skir` by `npx skir gen`.
//
// Run with:
//   dotnet run --project FsharpExample.fsproj -- standalone-server
//
// Then in another terminal try either:
//   dotnet run --project FsharpExample.fsproj -- streaming-client
//   dotnet run --project FsharpExample.fsproj -- simple-client

module StandaloneServer

open System
open System.Collections.Concurrent
open System.Collections.Generic
open System.Collections.Immutable
open System.Diagnostics
open System.Threading.Tasks
open SkirClient
open SkirRpc
open Skirout_Service
open Skirout_User

type AuthContext = { CallerName: string }

let createServer (quiet: bool) : RpcServer<AuthContext> =
    let users = ConcurrentDictionary<int, User>()
    let watchers = ConcurrentDictionary<Guid, UserAddedEvent -> ValueTask>()

    let storeUser (user: User) =
        if String.IsNullOrWhiteSpace(user.Name) then
            raise (
                RpcException(RpcErrorCode.InvalidArgument, "User name must not be empty")
                    .WithDetail(
                        InvalidUserDetail.Serializer.ToJson(
                            InvalidUserDetail.Create(field = "name", reason = "name must not be empty")
                        )
                    )
            )

        if user.UserId <= 0 then
            raise (
                RpcException(RpcErrorCode.InvalidArgument, sprintf "Invalid user_id: %d" user.UserId)
                    .WithDetail(
                        InvalidUserDetail.Serializer.ToJson(
                            InvalidUserDetail.Create(field = "user_id", reason = "user_id must be a positive integer")
                        )
                    )
            )

        users.[user.UserId] <- user

        let ev = UserAddedEvent.Create(user = user, addedAt = DateTimeOffset.UtcNow)

        for notify in watchers.Values do
            Task.Run<unit>(fun () ->
                task {
                    try
                        do! notify ev
                    with _ ->
                        ()
                })
            |> ignore

    let options =
        RpcServerOptions<AuthContext>(
            BasePath = "/myapi",
            ResponseCompression = "gzip",
            AuthExtractor =
                Func<Headers, Task<AuthContext>>(fun headers ->
                    let name =
                        match headers.GetFirst("x-client-name") with
                        | null -> "anonymous"
                        | value -> value

                    Task.FromResult({ CallerName = name }))
        )

    let server = new RpcServer<AuthContext>(options)

    if not quiet then
        server.Use(
            ServerInterceptor<AuthContext>(fun call next ->
                let sw = Stopwatch.StartNew()
                let result = next.Invoke(call.Requests)
                printfn "%s from '%s' dispatched in %.1fms" call.Context.Method.Name call.Context.Auth.CallerName sw.Elapsed.TotalMilliseconds
                result)
        )
        |> ignore

    // Report service-specific health (`CheckHealthAsync("users")`, `/myapi/healthz?service=users`).
    server.SetHealthStatus("users", ServingStatus.Serving) |> ignore

    // 1. Unary: AddUser
    server.AddMethod(
        Methods.AddUser,
        Func<AddUserRequest, ServerCallContext<AuthContext>, Task<AddUserResponse>>(fun req ctx ->
            storeUser req.User
            ctx.ResponseHeaders.Set("x-handled-by", "rpc-server") |> ignore
            ctx.ResponseTrailers.Set("x-total-users", string users.Count) |> ignore
            Task.FromResult(AddUserResponse.Default))
    )
    |> ignore

    // 2. Unary: GetUser
    server.AddMethod(
        Methods.GetUser,
        Func<GetUserRequest, ServerCallContext<AuthContext>, Task<GetUserResponse>>(fun req ctx ->
            ctx.ResponseHeaders.Set("x-handled-by", "rpc-server") |> ignore
            let mutable user = User.Default

            let found =
                if users.TryGetValue(req.UserId, &user) then
                    Some user
                else
                    None

            Task.FromResult(GetUserResponse.Create(user = found)))
    )
    |> ignore

    // 3. Response-streaming (push-writer style): WatchUsers
    server.AddMethod(
        Methods.WatchUsers,
        StreamWriters.UsingStreamWriter<WatchUsersRequest, UserAddedEvent, AuthContext>(
            Func<WatchUsersRequest, StreamWriter<UserAddedEvent>, ServerCallContext<AuthContext>, Task>(fun req writer ctx ->
                task {
                    ctx.ResponseHeaders.Set("x-stream-mode", "live") |> ignore
                    do! ctx.FlushResponseHeadersAsync()

                    let watcherId = Guid.NewGuid()
                    watchers.[watcherId] <- fun ev -> writer.WriteAsync(ev, ctx.CancellationToken)

                    try
                        if req.IncludeExisting then
                            for existing in users.Values do
                                do!
                                    writer.WriteAsync(
                                        UserAddedEvent.Create(user = existing, addedAt = DateTimeOffset.UtcNow),
                                        ctx.CancellationToken
                                    )

                        let cancelledTcs = TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)
                        use _reg = ctx.CancellationToken.Register(fun () -> cancelledTcs.TrySetResult() |> ignore)
                        do! cancelledTcs.Task
                    finally
                        watchers.TryRemove(watcherId) |> ignore
                })
        )
    )
    |> ignore

    // 4. Request-streaming: BatchAddUsers
    server.AddMethod(
        Methods.BatchAddUsers,
        Func<IAsyncEnumerable<User>, ServerCallContext<AuthContext>, Task<BatchAddUsersSummary>>(fun requests ctx ->
            task {
                let addedIds = ResizeArray<int>()
                let enumerator = requests.GetAsyncEnumerator(ctx.CancellationToken)

                try
                    let mutable hasNext = true

                    while hasNext do
                        let! moved = enumerator.MoveNextAsync()

                        if moved then
                            let user = enumerator.Current
                            storeUser user
                            addedIds.Add(user.UserId)
                        else
                            hasNext <- false
                finally
                    enumerator.DisposeAsync().AsTask().GetAwaiter().GetResult()

                ctx.ResponseTrailers.Set("x-total-users", string users.Count) |> ignore

                return
                    BatchAddUsersSummary.Create(
                        addedCount = addedIds.Count,
                        userIds = ImmutableArray.CreateRange(addedIds)
                    )
            })
    )
    |> ignore

    // 5. Full-duplex bidirectional streaming: SupportChat
    server.AddMethod(
        Methods.SupportChat,
        StreamWriters.UsingStreamWriter<ChatMessage, ChatMessage, AuthContext>(
            Func<IAsyncEnumerable<ChatMessage>, StreamWriter<ChatMessage>, ServerCallContext<AuthContext>, Task>(fun messages writer ctx ->
                task {
                    do!
                        writer.WriteAsync(
                            ChatMessage.Create(
                                sender = "bot",
                                text = sprintf "Welcome %s! How can I help?" ctx.Auth.CallerName
                            ),
                            ctx.CancellationToken
                        )

                    let enumerator = messages.GetAsyncEnumerator(ctx.CancellationToken)

                    try
                        let mutable hasNext = true

                        while hasNext do
                            let! moved = enumerator.MoveNextAsync()

                            if moved then
                                let incoming = enumerator.Current
                                let knownUsers = users.Count

                                do!
                                    writer.WriteAsync(
                                        ChatMessage.Create(
                                            sender = "bot",
                                            text =
                                                sprintf
                                                    "Echo to %s: \"%s\" (currently %d users stored)"
                                                    incoming.Sender
                                                    incoming.Text
                                                    knownUsers
                                        ),
                                        ctx.CancellationToken
                                    )
                            else
                                hasNext <- false
                    finally
                        enumerator.DisposeAsync().AsTask().GetAwaiter().GetResult()
                })
        )
    )
    |> ignore

    server

let runAsync () : Task =
    task {
        let server = createServer false
        let! address = server.ListenAsync(port = 8787, host = "127.0.0.1")
        printfn "SkirRPC standalone server listening at %s" address.Url
        printfn "  - Skir Studio:  %s?studio" address.Url
        printfn "  - Method list:  %s?list" address.Url
        printfn "  - Health probe: %s/healthz?service=users" address.Url

        let stopTcs = TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously)

        Console.CancelKeyPress.Add(fun e ->
            e.Cancel <- true
            stopTcs.TrySetResult() |> ignore)

        do! stopTcs.Task
        printfn "\nDraining active RPCs and shutting down..."
        do! server.ShutdownAsync()
    }
