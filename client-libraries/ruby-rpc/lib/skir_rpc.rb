# typed: strict
# frozen_string_literal: true

require "skir"
require_relative "skir_rpc/version"
require_relative "skir_rpc/status"
require_relative "skir_rpc/timeout"
require_relative "skir_rpc/compression"
require_relative "skir_rpc/framing"
require_relative "skir_rpc/tls"
require_relative "skir_rpc/types"
require_relative "skir_rpc/health"
require_relative "skir_rpc/h2_connection_driver"
require_relative "skir_rpc/server"
require_relative "skir_rpc/client"

# Official Ruby HTTP/2 server and streaming client library for SkirRPC.
#
# Re-exports core `Skir` RPC types (`SimpleRpcClient`, `ServiceClient`,
# `RpcError`, `Headers`, and method descriptors) alongside `RpcServer` and
# `StreamingRpcClient` for single-require convenience.
module SkirRpc
  SimpleRpcClient = Skir::SimpleRpcClient
  ServiceClient = Skir::ServiceClient
  RpcError = Skir::RpcError
  RpcErrorCode = T.type_alias { Skir::RpcErrorCode }
  VALID_RPC_ERROR_CODES = Skir::VALID_RPC_ERROR_CODES
  PackedErrorDetail = Skir::PackedErrorDetail
  Headers = Skir::Headers
  HeadersInit = T.type_alias { Skir::HeadersInit }
  AnyMethod = T.type_alias { Skir::AnyMethod }
  Method = Skir::Method
  ResponseStreamingMethod = Skir::ResponseStreamingMethod
  RequestStreamingMethod = Skir::RequestStreamingMethod
  BidiStreamingMethod = Skir::BidiStreamingMethod
end
