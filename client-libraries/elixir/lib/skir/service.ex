defmodule Skir.Service do
  @moduledoc """
  Convenience alias for `Skir.RPC.Service`.

  Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an
  existing HTTP/1.1 server, router, or serverless handler. For a standalone HTTP/2
  and streaming server, see `SkirRpc.RpcServer` in `skir_rpc`.
  """

  defdelegate new(opts \\ []), to: Skir.RPC.Service
  defdelegate add_method(service, method, handler), to: Skir.RPC.Service
  defdelegate set_keep_unrecognized_values(service, value), to: Skir.RPC.Service
  defdelegate set_max_nesting_depth(service, value), to: Skir.RPC.Service
  defdelegate set_can_send_unknown_error_message(service, value), to: Skir.RPC.Service
  defdelegate set_error_logger(service, fun), to: Skir.RPC.Service
  defdelegate set_studio_app_js_url(service, url), to: Skir.RPC.Service
  defdelegate set_expose_schema(service, value), to: Skir.RPC.Service
  defdelegate set_max_request_bytes(service, value), to: Skir.RPC.Service
  defdelegate handle_request(service, body, request_metadata \\ nil), to: Skir.RPC.Service
end
