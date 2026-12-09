defmodule SkirRpc do
  @moduledoc """
  Full HTTP/2 and streaming SkirRPC server (`SkirRpc.RpcServer`) and client
  (`SkirRpc.StreamingRpcClient`) for Elixir, built on pure-Elixir RFC 7541 HPACK
  and RFC 9113 HTTP/2 over Erlang/OTP `:gen_tcp`, `:ssl`, and `:zlib` with zero
  third-party runtime dependencies.

  ## Key Modules
  - `SkirRpc.RpcServer` — standalone single-port HTTP/2 + HTTP/1.1 server
  - `SkirRpc.StreamingRpcClient` — multiplexed HTTP/2 client for all 4 RPC modes
  - `SkirRpc.ServerCallContext`, `SkirRpc.ServerErrorInfo`, `SkirRpc.ServerInterceptCall`, `SkirRpc.StreamWriter`
  - `SkirRpc.RetryPolicy`, `SkirRpc.ClientInterceptCall`, `SkirRpc.ServerStreamingCall`, `SkirRpc.ClientWritableCall`, `SkirRpc.BidiDuplexCall`
  - `SkirRpc.Compression`, `SkirRpc.CompressionCodec`, `SkirRpc.Framing`, `SkirRpc.Timeout`, `SkirRpc.Health`
  - Core types from `skir_elixir`: `Skir.Method`, `Skir.ResponseStreamingMethod`, `Skir.RequestStreamingMethod`, `Skir.BidiStreamingMethod`, `Skir.Headers`, `Skir.RpcError`, `Skir.RpcErrorCode`, `Skir.SimpleRpcClient`, `Skir.Service`
  """

  defdelegate using_stream_writer(fun), to: SkirRpc.RpcServer
  defdelegate health_check_method(), to: SkirRpc.Health
  defdelegate health_watch_method(), to: SkirRpc.Health
end
