// Entry point — run with no arguments for Snippets, or specify a command:
//
//   dotnet run                      # code snippets (default)
//   dotnet run -- standalone-server # starts the standalone HTTP/2 RpcServer
//   dotnet run -- streaming-client  # calls RpcServer via StreamingRpcClient (HTTP/2)
//   dotnet run -- simple-client     # calls RpcServer or Service via SimpleRpcClient (HTTP/1.1)
//   dotnet run -- start-service     # starts the embedded HTTP/1.1 Service
//   dotnet run -- call-service      # calls the embedded Service via ServiceClient
//   dotnet run -- test-rpc          # runs automated end-to-end RPC tests

switch (args.FirstOrDefault())
{
    case "standalone-server":
        await StandaloneServer.RunAsync();
        break;
    case "streaming-client":
        await StreamingClient.RunAsync();
        break;
    case "simple-client":
        await SimpleClient.RunAsync();
        break;
    case "start-service":
        await StartService.RunAsync(args[1..]);
        break;
    case "call-service":
        await CallService.RunAsync();
        break;
    case "test-rpc":
        await RpcTests.RunAllAsync();
        break;
    default:
        Snippets.Run();
        break;
}
