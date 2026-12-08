"""Full-featured HTTP/2 + HTTP/1.1 SkirRPC runtime for Python (`RpcServer` & `StreamingRpcClient`)."""

from skir import (
    AnyMethod,
    BidiStreamingMethod,
    Headers,
    HeadersBuilder,
    HeadersInit,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
    RpcErrorCode,
    ServiceClient,
    SimpleRpcClient,
)

from skir_rpc._client import DnsRecord, StreamingRpcClient
from skir_rpc._compression import CompressionCodec
from skir_rpc._health import HealthCheckMethod, HealthWatchMethod, ServingStatus
from skir_rpc._server import RpcServer, using_stream_writer
from skir_rpc._timeout import DeadlineInput
from skir_rpc._tls import TlsClientOptions, TlsServerOptions
from skir_rpc._types import (
    BidiDuplexCall,
    BoundServerAddress,
    CallOptions,
    ClientInterceptCall,
    ClientInterceptor,
    ClientWritableCall,
    InterceptedClientStream,
    RetryPolicy,
    RpcServerErrorInfo,
    ServerCallContext,
    ServerInterceptCall,
    ServerInterceptor,
    ServerStreamingCall,
    ServerStreamWriter,
)

__all__ = [
    "AnyMethod",
    "BidiDuplexCall",
    "BidiStreamingMethod",
    "BoundServerAddress",
    "CallOptions",
    "ClientInterceptCall",
    "ClientInterceptor",
    "ClientWritableCall",
    "CompressionCodec",
    "DeadlineInput",
    "DnsRecord",
    "Headers",
    "HeadersBuilder",
    "HeadersInit",
    "HealthCheckMethod",
    "HealthWatchMethod",
    "InterceptedClientStream",
    "Method",
    "RequestStreamingMethod",
    "ResponseStreamingMethod",
    "RetryPolicy",
    "RpcError",
    "RpcErrorCode",
    "RpcServer",
    "RpcServerErrorInfo",
    "ServerCallContext",
    "ServerInterceptCall",
    "ServerInterceptor",
    "ServerStreamWriter",
    "ServerStreamingCall",
    "ServiceClient",
    "ServingStatus",
    "SimpleRpcClient",
    "StreamingRpcClient",
    "TlsClientOptions",
    "TlsServerOptions",
    "using_stream_writer",
]
