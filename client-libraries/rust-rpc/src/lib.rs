//! Full-featured HTTP/2 and HTTP/1.1 streaming SkirRPC server and client for Rust.
//!
//! - [`RpcServer`]: standalone single-port HTTP/2 (`h2` TLS/mTLS & cleartext `h2c`) +
//!   HTTP/1.1 server supporting all 4 RPC modes, `using_stream_writer`, compression,
//!   deadlines, cooperative cancellation, interceptors, built-in health checking,
//!   `?list` reflection, `?studio` Skir Studio UI, and graceful `GOAWAY` draining.
//! - [`StreamingRpcClient`]: multiplexed HTTP/2 client supporting all 4 RPC modes,
//!   session pooling with `SETTINGS_MAX_CONCURRENT_STREAMS` scaling, `dns:///`
//!   service discovery & load balancing, `wait_for_ready`, `PING` keepalives,
//!   cascading `parent_context` deadlines/cancellation, unary retries, compression,
//!   TLS/mTLS, and interceptors.

#![allow(clippy::type_complexity)]

pub mod client;
pub mod compression;
pub mod framing;
pub mod health;
pub mod server;
pub mod status;
pub mod timeout;
pub mod tls;

// Re-export core `skir-client` RPC types for ergonomic single-crate imports.
#[allow(deprecated)]
pub use skir_client::{
    AnyMethod, BidiStreamingMethod, Headers, Method, PackedErrorDetail, RequestStreamingMethod,
    ResponseStreamingMethod, RpcError, RpcErrorCode, ServiceClient, SimpleCallOptions,
    SimpleRpcClient, SimpleRpcClientOptions,
};

// Re-export `skir-rpc` types at crate root.
pub use client::{
    BidiDuplexCall, BoxClientRequestStream, BoxClientResponseStream, CallOptions,
    ClientInterceptCall, ClientInterceptor, ClientInterceptorNext, ClientWritableCall, DnsResolver,
    InterceptedClientStream, IntoRequestStream, InvokeRpcMethod, LoadBalancingPolicy,
    OpenStreamMethod, ResolvedDnsRecord, RetryPolicy, RpcCancellationToken, RpcTarget,
    ServerStreamingCall, StreamingRpcClient, StreamingRpcClientOptions, UnaryCallFuture,
};
pub use compression::{
    BrotliCodec, CompressionCodec, CompressionRegistry, DeflateCodec, GzipCodec, IdentityCodec,
};
pub use framing::{
    DecodedFrame, EndStreamEnvelope, FrameDecoder, CONTENT_TYPE_SKIR, DEFAULT_MAX_MESSAGE_BYTES,
    DEFAULT_MIN_COMPRESSION_BYTES, FRAME_FLAG_COMPRESSED, FRAME_FLAG_END_STREAM,
};
pub use health::{health_check_method, health_watch_method, ServingStatus};
pub use server::{
    using_stream_writer, using_stream_writer_with_options, AuthExtractor, BoundServerAddress,
    BoxMessage, BoxServerStream, HandlerFailure, RegisterRpcMethod, RequestStream, RpcServer,
    RpcServerOptions, ServerCallContext, ServerErrorInfo, ServerInterceptor, ServerInterceptorNext,
    ServerStreamWriter, StreamWriterHandler, WriterResponseStream,
};
pub use status::RpcStatus;
pub use tls::{TlsClientOptions, TlsServerOptions};
