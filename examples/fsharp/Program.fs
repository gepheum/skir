// Entry point — run with no arguments for Snippets, or specify a command:
//
//   dotnet run                      # code snippets (default)
//   dotnet run -- standalone-server # starts the standalone HTTP/2 RpcServer
//   dotnet run -- streaming-client  # calls RpcServer via StreamingRpcClient (HTTP/2)
//   dotnet run -- simple-client     # calls RpcServer or Service via SimpleRpcClient (HTTP/1.1)
//   dotnet run -- start-service     # starts the embedded HTTP/1.1 Service
//   dotnet run -- call-service      # calls the embedded Service
//   dotnet run -- test-rpc          # runs automated end-to-end RPC tests

[<EntryPoint>]
let main args =
    match args |> Array.tryHead with
    | Some "standalone-server" ->
        (StandaloneServer.runAsync ()).GetAwaiter().GetResult()
    | Some "streaming-client" ->
        (StreamingClient.runAsync "http://127.0.0.1:8787/myapi").GetAwaiter().GetResult()
    | Some "simple-client" ->
        (SimpleClient.runAsync "http://127.0.0.1:8787/myapi").GetAwaiter().GetResult()
    | Some "start-service" ->
        (StartService.runAsync args.[1..]).GetAwaiter().GetResult()
    | Some "call-service" ->
        (CallService.runAsync ()).GetAwaiter().GetResult()
    | Some "test-rpc" ->
        (RpcTests.runAllAsync ()).GetAwaiter().GetResult()
    | _ ->
        Snippets.run ()
    0
