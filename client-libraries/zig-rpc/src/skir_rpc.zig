/// Batteries-included HTTP/2 server and multiplexed streaming client for SkirRPC in Zig.
///
/// Re-exports core SkirRPC types from `skir_client` alongside `RpcServer`,
/// `usingStreamWriter`, `StreamingRpcClient`, compression codecs, health service
/// descriptors, and TLS/mTLS options.
pub const skir_client = @import("skir_client");

pub const client = @import("client.zig");
pub const compression = @import("compression.zig");
pub const framing = @import("framing.zig");
pub const h2 = @import("h2.zig");
pub const health = @import("health.zig");
pub const hpack = @import("hpack.zig");
pub const server = @import("server.zig");
pub const tls = @import("tls.zig");

// Server API
pub const AuthExtractor = server.AuthExtractor;
pub const AuthResult = server.AuthResult;
pub const CallProtocol = server.CallProtocol;
pub const CorsConfig = server.CorsConfig;
pub const HandlerResult = server.HandlerResult;
pub const RequestStreamReader = server.RequestStreamReader;
pub const ResponseStreamWriter = server.ResponseStreamWriter;
pub const RpcServer = server.RpcServer;
pub const RpcServerOptions = server.RpcServerOptions;
pub const ServerCallContext = server.ServerCallContext;
pub const ServerErrorInfo = server.ServerErrorInfo;
pub const ServerInterceptor = server.ServerInterceptor;
pub const ServerNext = server.ServerNext;
pub const usingStreamWriter = server.usingStreamWriter;

// Client API
pub const BidiDuplexCall = client.BidiDuplexCall;
pub const CallOptions = client.CallOptions;
pub const ClientCallInfo = client.ClientCallInfo;
pub const ClientInterceptor = client.ClientInterceptor;
pub const ClientNext = client.ClientNext;
pub const ClientWritableCall = client.ClientWritableCall;
pub const DnsResolver = client.DnsResolver;
pub const LoadBalancingPolicy = client.LoadBalancingPolicy;
pub const ParentContext = client.ParentContext;
pub const ResolvedAddress = client.ResolvedAddress;
pub const RetryPolicy = client.RetryPolicy;
pub const ServerStreamingCall = client.ServerStreamingCall;
pub const StreamingRpcClient = client.StreamingRpcClient;
pub const StreamingRpcClientOptions = client.StreamingRpcClient.Options;

// Compression, TLS, and Health
pub const CompressionCodec = compression.CompressionCodec;
pub const CompressionRegistry = compression.CompressionRegistry;
pub const deflate_codec = compression.deflate_codec;
pub const gzip_codec = compression.gzip_codec;
pub const identity_codec = compression.identity_codec;

pub const TlsClientOptions = tls.TlsClientOptions;
pub const TlsServerOptions = tls.TlsServerOptions;

pub const HealthCheckMethod = health.HealthCheckMethod;
pub const HealthWatchMethod = health.HealthWatchMethod;
pub const ServingStatus = health.ServingStatus;
pub const healthCheckMethod = health.healthCheckMethod;
pub const healthWatchMethod = health.healthWatchMethod;

// Convenience re-exports from `skir_client`
pub const AnyMethod = skir_client.AnyMethod;
pub const BidiStreamingMethod = skir_client.BidiStreamingMethod;
pub const CancelToken = skir_client.CancelToken;
pub const Headers = skir_client.Headers;
pub const Method = skir_client.Method;
pub const OnHeadersCallback = skir_client.OnHeadersCallback;
pub const PackedErrorDetail = skir_client.PackedErrorDetail;
pub const RequestStreamingMethod = skir_client.RequestStreamingMethod;
pub const ResponseStreamingMethod = skir_client.ResponseStreamingMethod;
pub const RpcError = skir_client.RpcError;
pub const RpcErrorCode = skir_client.RpcErrorCode;
pub const RpcResult = skir_client.RpcResult;
pub const ServiceClient = skir_client.ServiceClient;
pub const SimpleRpcClient = skir_client.SimpleRpcClient;
pub const SimpleRpcClientOptions = skir_client.SimpleRpcClient.Options;

test {
    _ = client;
    _ = compression;
    _ = framing;
    _ = h2;
    _ = health;
    _ = hpack;
    _ = server;
    _ = tls;
    _ = @import("rpc_test.zig");
    _ = @import("interop_test.zig");
}
