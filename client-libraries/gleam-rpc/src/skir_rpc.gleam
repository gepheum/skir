import skir_client/headers
import skir_client/method
import skir_client/rpc_error
import skir_client/simple_rpc_client
import skir_rpc/client
import skir_rpc/compression
import skir_rpc/health
import skir_rpc/server
import skir_rpc/stream
import skir_rpc/tls

// =============================================================================
// Re-exported Core Types from skir_client
// =============================================================================

pub type Method(req, res) =
  method.Method(req, res)

pub type ResponseStreamingMethod(req, res) =
  method.ResponseStreamingMethod(req, res)

pub type RequestStreamingMethod(req, res) =
  method.RequestStreamingMethod(req, res)

pub type BidiStreamingMethod(req, res) =
  method.BidiStreamingMethod(req, res)

pub type AnyMethod(req, res) =
  method.AnyMethod(req, res)

pub type MethodMetadata =
  method.MethodMetadata

pub type Headers =
  headers.Headers

pub type RpcError =
  rpc_error.RpcError

pub type RpcErrorCode =
  rpc_error.RpcErrorCode

pub type SimpleRpcClient =
  simple_rpc_client.SimpleRpcClient

// =============================================================================
// Re-exported Server & Client Types
// =============================================================================

pub type RpcServer(auth_meta) =
  server.RpcServer(auth_meta)

pub type RpcServerOptions(auth_meta) =
  server.RpcServerOptions(auth_meta)

pub type RunningServer(auth_meta) =
  server.RunningServer(auth_meta)

pub type ServerCallContext(auth_meta) =
  server.ServerCallContext(auth_meta)

pub type ServerErrorInfo(auth_meta) =
  server.ServerErrorInfo(auth_meta)

pub type ServerInterceptCall(auth_meta) =
  server.ServerInterceptCall(auth_meta)

pub type ServerInterceptor(auth_meta) =
  server.ServerInterceptor(auth_meta)

pub type StreamingRpcClient =
  client.StreamingRpcClient

pub type StreamingRpcClientOptions =
  client.StreamingRpcClientOptions

pub type CallOptions =
  client.CallOptions

pub type RetryPolicy =
  client.RetryPolicy

pub type LoadBalancingPolicy =
  client.LoadBalancingPolicy

pub type ClientInterceptCall =
  client.ClientInterceptCall

pub type ClientInterceptor =
  client.ClientInterceptor

pub type StreamReader(a) =
  stream.StreamReader(a)

pub type StreamWriter(a) =
  stream.StreamWriter(a)

pub type ServerStreamingCall(res) =
  stream.ServerStreamingCall(res)

pub type ClientWritableCall(req, res) =
  stream.ClientWritableCall(req, res)

pub type BidiDuplexCall(req, res) =
  stream.BidiDuplexCall(req, res)

pub type CompressionCodec =
  compression.CompressionCodec

pub type ServingStatus =
  health.ServingStatus

pub type TlsServerOptions =
  tls.TlsServerOptions

pub type TlsClientOptions =
  tls.TlsClientOptions

// =============================================================================
// Top-Level Helper Functions
// =============================================================================

/// Push-writer adapter for streaming server handlers.
pub fn using_stream_writer(
  handler: fn(req_or_reqs, StreamWriter(res), ServerCallContext(auth_meta)) ->
    Result(Nil, RpcError),
) -> fn(req_or_reqs, StreamWriter(res), ServerCallContext(auth_meta)) ->
  Result(Nil, RpcError) {
  server.using_stream_writer(handler)
}

/// Returns the built-in `skir.health.Check` method descriptor (`number = -1`).
pub fn health_check_method() -> Method(String, String) {
  health.health_check_method()
}

/// Returns the built-in `skir.health.Watch` method descriptor (`number = -2`).
pub fn health_watch_method() -> ResponseStreamingMethod(String, String) {
  health.health_watch_method()
}

/// Built-in `"gzip"` compression codec.
pub fn gzip_codec() -> CompressionCodec {
  compression.gzip_codec()
}

/// Built-in `"deflate"` compression codec.
pub fn deflate_codec() -> CompressionCodec {
  compression.deflate_codec()
}

/// Built-in `"identity"` compression codec.
pub fn identity_codec() -> CompressionCodec {
  compression.identity_codec()
}
