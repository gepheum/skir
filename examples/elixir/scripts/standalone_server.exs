# Standalone HTTP/2 + HTTP/1.1 SkirRPC server (`SkirRpc.RpcServer` from `skir_elixir_rpc`).
#
# Run with:
#   mix run --no-start scripts/standalone_server.exs
#
# Then in another terminal try either:
#   mix run --no-start scripts/streaming_client.exs  # HTTP/2 StreamingRpcClient (all 4 modes)
#   mix run --no-start scripts/simple_client.exs     # HTTP/1.1 SimpleRpcClient (unary)

port = String.to_integer(System.get_env("PORT", "8787"))
{:ok, handle} = SkirExample.StandaloneServer.start(host: "127.0.0.1", port: port)

IO.puts("SkirRPC standalone server listening at #{handle.address.url}")
IO.puts("  - Skir Studio:  #{handle.address.url}?studio")
IO.puts("  - Method list:  #{handle.address.url}?list")
IO.puts("  - Health probe: #{handle.address.url}/healthz?service=users")
IO.puts("Press Ctrl+C twice to stop.")

Process.sleep(:infinity)
