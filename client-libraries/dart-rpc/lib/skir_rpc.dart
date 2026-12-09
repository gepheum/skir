/// Full HTTP/2 and streaming SkirRPC server and client for Dart.
///
/// Provides [RpcServer], [StreamingRpcClient], [usingStreamWriter],
/// compression codecs, built-in health checking, TLS/mTLS, interceptors,
/// and `dns:///` load balancing, and re-exports core SkirRPC types from
/// `skir_client`.
library;

export 'package:skir_client/skir_client.dart'
    show
        AnyMethod,
        BidiStreamingMethod,
        Headers,
        HeadersBuilder,
        Method,
        MethodErrorInfo,
        RawResponse,
        RequestHandler,
        RequestStreamingMethod,
        ResponseStreamingMethod,
        RpcError,
        RpcErrorCode,
        RpcErrorDetail,
        Service,
        ServiceOptions,
        SimpleRpcClient,
        decodeErrorDetails,
        decodeErrorDetailsBase64,
        encodeErrorDetails,
        encodeErrorDetailsBase64,
        getSerializerTypeId;

export 'src/client.dart'
    show
        BidiDuplexCall,
        ClientWritableCall,
        ServerStreamingCall,
        StreamingRpcClient;
export 'src/compression.dart'
    show
        CodecRegistry,
        CompressionCodec,
        DeflateCompressionCodec,
        GzipCompressionCodec,
        IdentityCompressionCodec,
        deflateCodec,
        gzipCodec,
        identityCodec;
export 'src/context.dart'
    show
        CancellationSource,
        CancellationToken,
        ServerCallContext,
        StreamWriter,
        usingBidiStreamWriter,
        usingStreamWriter;
export 'src/health.dart'
    show ServingStatus, healthCheckMethod, healthWatchMethod;
export 'src/options.dart'
    show
        CallOptions,
        ClientInterceptCall,
        ClientInterceptor,
        DnsResolver,
        LoadBalancingPolicy,
        RetryPolicy,
        ServerAddress,
        ServerErrorInfo,
        ServerInterceptCall,
        ServerInterceptor,
        TlsClientOptions,
        TlsServerOptions;
export 'src/protocol.dart'
    show
        EndOfStreamEnvelope,
        FrameDecoder,
        SkirFrame,
        contentTypeSkir,
        defaultMaxMessageBytes,
        defaultMinCompressionBytes,
        encodeFrame,
        formatSkirTimeout,
        frameFlagCompressed,
        frameFlagEndStream,
        headerSkirAcceptEncoding,
        headerSkirEncoding,
        headerSkirMessage,
        headerSkirStatus,
        headerSkirStatusDetailsBin,
        headerSkirTimeout,
        parseSkirTimeout;
export 'src/server.dart' show AuthExtractor, RpcServer;
