package build.skir.rpc

import build.skir.JsonFlavor
import build.skir.UnrecognizedValuesPolicy
import build.skir.service.AnyMethod
import build.skir.service.BidiStreamingMethod
import build.skir.service.Headers
import build.skir.service.Method
import build.skir.service.RequestStreamingMethod
import build.skir.service.ResponseStreamingMethod
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import build.skir.service.ServiceException
import io.netty.bootstrap.ServerBootstrap
import io.netty.buffer.ByteBuf
import io.netty.buffer.Unpooled
import io.netty.channel.Channel
import io.netty.channel.ChannelFutureListener
import io.netty.channel.ChannelHandlerContext
import io.netty.channel.ChannelInboundHandlerAdapter
import io.netty.channel.ChannelInitializer
import io.netty.channel.ChannelOption
import io.netty.channel.ChannelPipeline
import io.netty.channel.SimpleChannelInboundHandler
import io.netty.channel.group.DefaultChannelGroup
import io.netty.channel.nio.NioEventLoopGroup
import io.netty.channel.socket.SocketChannel
import io.netty.channel.socket.nio.NioServerSocketChannel
import io.netty.handler.codec.ByteToMessageDecoder
import io.netty.handler.codec.http.DefaultFullHttpResponse
import io.netty.handler.codec.http.DefaultHttpContent
import io.netty.handler.codec.http.DefaultHttpResponse
import io.netty.handler.codec.http.HttpContent
import io.netty.handler.codec.http.HttpHeaderNames
import io.netty.handler.codec.http.HttpHeaderValues
import io.netty.handler.codec.http.HttpMethod
import io.netty.handler.codec.http.HttpRequest
import io.netty.handler.codec.http.HttpResponseStatus
import io.netty.handler.codec.http.HttpServerCodec
import io.netty.handler.codec.http.HttpUtil
import io.netty.handler.codec.http.HttpVersion
import io.netty.handler.codec.http.LastHttpContent
import io.netty.handler.codec.http2.DefaultHttp2DataFrame
import io.netty.handler.codec.http2.DefaultHttp2GoAwayFrame
import io.netty.handler.codec.http2.DefaultHttp2Headers
import io.netty.handler.codec.http2.DefaultHttp2HeadersFrame
import io.netty.handler.codec.http2.Http2DataFrame
import io.netty.handler.codec.http2.Http2Error
import io.netty.handler.codec.http2.Http2FrameCodecBuilder
import io.netty.handler.codec.http2.Http2HeadersFrame
import io.netty.handler.codec.http2.Http2MultiplexHandler
import io.netty.handler.codec.http2.Http2ResetFrame
import io.netty.handler.codec.http2.Http2Settings
import io.netty.handler.codec.http2.Http2StreamChannel
import io.netty.handler.codec.http2.Http2StreamFrame
import io.netty.handler.ssl.ApplicationProtocolNames
import io.netty.handler.ssl.ApplicationProtocolNegotiationHandler
import io.netty.handler.ssl.SslContext
import io.netty.handler.ssl.SslHandler
import io.netty.handler.timeout.IdleStateEvent
import io.netty.handler.timeout.IdleStateHandler
import io.netty.util.concurrent.GlobalEventExecutor
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.ByteArrayOutputStream
import java.net.InetSocketAddress
import java.net.URI
import java.net.URLDecoder
import java.nio.charset.StandardCharsets
import java.security.cert.Certificate
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ThreadFactory
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLPeerUnverifiedException
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.coroutines.suspendCoroutine
import kotlin.math.max

private val H2_CONNECTION_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".toByteArray(StandardCharsets.US_ASCII)
private const val DEFAULT_STUDIO_JS_URL = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js"
private const val DEFAULT_INBOUND_HIGH_WATER_MARK = 16

/**
 * Standalone HTTP/2 SkirRPC server built on Netty, with full single-port
 * backward compatibility for HTTP/1.1 SkirRPC clients (`SimpleRpcClient` /
 * `ServiceClient`).
 *
 * Supports:
 * - HTTP/2 (`h2` with TLS/mTLS ALPN and cleartext `h2c` prior knowledge)
 * - Browser / Edge `fetch()` streaming over HTTP/1.1 & HTTP/2 via `0x02`
 *   End-Of-Stream frames
 * - Unary, response-streaming, request-streaming, and bidirectional-streaming
 *   RPCs
 * - HTTP/1.1 unary client compatibility (`POST` & `GET`) on the same port
 * - Built-in Health Checking (`skir.health.Check`, `skir.health.Watch`,
 *   `GET /healthz`), Server Reflection (`?list`), interactive Skir Studio
 *   (`?studio`), message compression (`gzip`, `deflate`), deadlines,
 *   cooperative cancellation, interceptors, and graceful `GOAWAY` drain.
 *
 * @param AuthMeta Custom authentication/application context type produced by
 *     [authExtractor] and exposed as `ctx.auth` on [ServerCallContext].
 * @param basePath URL path prefix where RPC endpoints are mounted (e.g.
 *     `"/myapi"` or `"/"`). Defaults to `"/"`.
 * @param authExtractor Extracts typed [AuthMeta] from incoming request headers
 *     and call context before invoking method handlers. May throw an
 *     [RpcException] (e.g. [RpcErrorCode.UNAUTHENTICATED] or
 *     [RpcErrorCode.PERMISSION_DENIED]).
 * @param interceptors Server-side interceptors executed in registration order
 *     around every RPC.
 * @param responseCompression Default server response compression when accepted
 *     by the client (`"gzip"`, `"deflate"`, `"identity"`, or `null`).
 * @param minCompressionBytes Minimum uncompressed payload size in bytes before
 *     compressing a response message. Defaults to `256`.
 * @param compressionCodecs Custom [CompressionCodec] implementations to
 *     register alongside built-in `gzip` and `deflate`.
 * @param unrecognizedValues Policy controlling whether unrecognized schema
 *     fields/variants are kept or dropped when deserializing requests.
 *     **WARNING:** Only enable [UnrecognizedValuesPolicy.KEEP] for data from
 *     trusted sources. Malicious actors could inject fields with IDs not yet
 *     defined in your schema. If you preserve this data and later define those
 *     IDs in a future schema version, the injected data could be deserialized
 *     as valid fields, leading to security vulnerabilities or data corruption.
 *     Defaults to [UnrecognizedValuesPolicy.DROP].
 * @param maxNestingDepth Maximum allowed container nesting depth when
 *     deserializing incoming request payloads (both Skir binary and JSON).
 *     Setting a non-negative limit protects the server from denial-of-service
 *     attacks (such as `StackOverflowError`) caused by maliciously crafted,
 *     deeply nested payloads. Requests exceeding this limit are rejected with
 *     [RpcErrorCode.INVALID_ARGUMENT] (framed) or HTTP 400 (HTTP/1.1 unary)
 *     before recursive parsing occurs. Negative values disable the check.
 *     Defaults to `128`.
 * @param canSendUnknownErrorMessage Predicate determining whether unexpected
 *     (non-[RpcException], non-[ServiceException]) error messages may be
 *     exposed to clients. Defaults to `{ false }` (masks as
 *     `"internal server error"`).
 * @param errorLogger Callback invoked whenever an unexpected error is thrown in
 *     a method handler.
 * @param tls Optional TLS / mutual-TLS (mTLS) configuration. When `null`, runs
 *     cleartext `h2c` + HTTP/1.1 on a single port.
 * @param maxReceiveMessageBytes Maximum inbound uncompressed message size in
 *     bytes. Defaults to 4 MiB.
 * @param maxSendMessageBytes Maximum outbound uncompressed message size in
 *     bytes. Defaults to 4 MiB.
 * @param maxConcurrentStreams HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` per
 *     connection. Defaults to `256`.
 * @param enableHealthService Enables built-in Health Check
 *     (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`). Defaults to
 *     `true`.
 * @param enableCors Enables permissive CORS headers for browser /
 *     `WebStreamingRpcClient` / Skir Studio clients. Defaults to `true`.
 * @param studioAppJsUrl Custom URL for the Skir Studio standalone JS bundle.
 *     Only used when [exposeSchema] is `true` (the default).
 * @param exposeSchema Whether to expose the service's method signatures and
 *     schema via the `?list` reflection endpoint and the `?studio` (or empty
 *     query) Skir Studio web UI. Set to `false` in production if you do not
 *     want clients to inspect your service's schema or access Skir Studio.
 *     When `false`, requests to `?list`, `?studio`, or an empty query return
 *     HTTP 404. Defaults to `true`.
 */
class RpcServer<AuthMeta>(
    basePath: String = "/",
    private val authExtractor: (suspend (Headers, ServerCallContext<AuthMeta?>) -> AuthMeta)? = null,
    interceptors: List<ServerInterceptor> = emptyList(),
    private val responseCompression: String? = null,
    private val minCompressionBytes: Int = DEFAULT_MIN_COMPRESSION_BYTES,
    compressionCodecs: List<CompressionCodec> = emptyList(),
    private val unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.DROP,
    private val maxNestingDepth: Int = 128,
    private val canSendUnknownErrorMessage: (ServerErrorInfo<AuthMeta>) -> Boolean = { false },
    private val errorLogger: ((ServerErrorInfo<AuthMeta>) -> Unit)? = null,
    private val tls: TlsServerOptions? = null,
    private val maxReceiveMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
    private val maxSendMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
    private val maxConcurrentStreams: Int = 256,
    private val enableHealthService: Boolean = true,
    private val enableCors: Boolean = true,
    studioAppJsUrl: String = DEFAULT_STUDIO_JS_URL,
    private val exposeSchema: Boolean = true,
) {
    private data class RegisteredMethod<AuthMeta>(
        val method: AnyMethod<Any?, Any?>,
        val isBuiltin: Boolean,
        val invokeStream: (Flow<Any?>, ServerCallContext<AuthMeta>) -> Flow<Any?>,
    )

    internal val normalizedBasePath: String = normalizeBasePath(basePath)
    private val validatedStudioJsUrl: String = URI(studioAppJsUrl).toString()
    private val interceptorList = CopyOnWriteArrayList<ServerInterceptor>(interceptors)
    internal val compressionRegistry = CompressionRegistry(compressionCodecs)
    private val methodsByNumber = ConcurrentHashMap<Long, RegisteredMethod<AuthMeta>>()
    internal val healthRegistry = HealthRegistry()

    internal val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    private var bossGroup: NioEventLoopGroup? = null
    private var workerGroup: NioEventLoopGroup? = null
    private var serverChannel: Channel? = null
    private val h2ParentChannels = DefaultChannelGroup(GlobalEventExecutor.INSTANCE)
    private val allClientChannels = DefaultChannelGroup(GlobalEventExecutor.INSTANCE)

    @Volatile
    private var boundAddress: BoundServerAddress? = null
    private val shuttingDown = AtomicBoolean(false)
    private val inFlightCalls = AtomicInteger(0)
    private val drainLock = Any()
    private var drainWaiter: CompletableDeferred<Unit>? = null

    init {
        if (enableHealthService) {
            registerInternalMethod(
                method = HealthCheckMethod,
                isBuiltin = true,
            ) { requests, _ ->
                flow {
                    val svc = takeSingleRequest(requests, HealthCheckMethod.name) as String
                    emit(healthRegistry.handleCheck(svc))
                }
            }
            registerInternalMethod(
                method = HealthWatchMethod,
                isBuiltin = true,
            ) { requests, ctx ->
                flow {
                    val svc = takeSingleRequest(requests, HealthWatchMethod.name) as String
                    healthRegistry.handleWatch(svc, ctx.cancelJob).collect { emit(it) }
                }
            }
        }
    }

    /** Bound server address once [listen] succeeds, or `null` before binding. */
    val address: BoundServerAddress?
        get() = boundAddress

    /** Appends a [ServerInterceptor] wrapping all unary and streaming calls. */
    fun use(interceptor: ServerInterceptor): RpcServer<AuthMeta> {
        interceptorList.add(interceptor)
        return this
    }

    /** Updates health status for [service] (`""` for overall server) and notifies watchers. */
    fun setHealthStatus(
        service: String,
        status: ServingStatus,
    ): RpcServer<AuthMeta> {
        healthRegistry.setStatus(service, status)
        return this
    }

    /** Registers a unary method handler. */
    fun <Req, Res> addMethod(
        method: Method<Req, Res>,
        handler: suspend (Req, ServerCallContext<AuthMeta>) -> Res,
    ): RpcServer<AuthMeta> {
        return registerInternalMethod(method, isBuiltin = false) { requests, ctx ->
            flow {
                @Suppress("UNCHECKED_CAST")
                val req = takeSingleRequest(requests, method.name) as Req
                emit(handler(req, ctx))
            }
        }
    }

    /** Registers a response-streaming method handler returning a [Flow]. */
    fun <Req, Res> addMethod(
        method: ResponseStreamingMethod<Req, Res>,
        handler: (Req, ServerCallContext<AuthMeta>) -> Flow<Res>,
    ): RpcServer<AuthMeta> {
        return registerInternalMethod(method, isBuiltin = false) { requests, ctx ->
            flow {
                @Suppress("UNCHECKED_CAST")
                val req = takeSingleRequest(requests, method.name) as Req
                handler(req, ctx).collect { emit(it) }
            }
        }
    }

    /** Registers a request-streaming method handler consuming a [Flow]. */
    fun <Req, Res> addMethod(
        method: RequestStreamingMethod<Req, Res>,
        handler: suspend (Flow<Req>, ServerCallContext<AuthMeta>) -> Res,
    ): RpcServer<AuthMeta> {
        return registerInternalMethod(method, isBuiltin = false) { requests, ctx ->
            flow {
                @Suppress("UNCHECKED_CAST")
                val typedRequests = requests as Flow<Req>
                emit(handler(typedRequests, ctx))
            }
        }
    }

    /** Registers a full-duplex bidirectional-streaming method handler. */
    fun <Req, Res> addMethod(
        method: BidiStreamingMethod<Req, Res>,
        handler: (Flow<Req>, ServerCallContext<AuthMeta>) -> Flow<Res>,
    ): RpcServer<AuthMeta> {
        return registerInternalMethod(method, isBuiltin = false) { requests, ctx ->
            @Suppress("UNCHECKED_CAST")
            handler(requests as Flow<Req>, ctx) as Flow<Any?>
        }
    }

    private fun registerInternalMethod(
        method: AnyMethod<*, *>,
        isBuiltin: Boolean,
        invokeStream: (Flow<Any?>, ServerCallContext<AuthMeta>) -> Flow<Any?>,
    ): RpcServer<AuthMeta> {
        @Suppress("UNCHECKED_CAST")
        val erased = method as AnyMethod<Any?, Any?>
        val prev =
            methodsByNumber.putIfAbsent(
                method.number,
                RegisteredMethod(erased, isBuiltin, invokeStream),
            )
        if (prev != null) {
            throw IllegalArgumentException(
                "Method with number ${method.number} ('${method.name}') is already registered",
            )
        }
        return this
    }

    /** Starts listening on [host]:[port] (`port = 0` picks an ephemeral OS port). */
    suspend fun listen(
        port: Int = 0,
        host: String = "127.0.0.1",
    ): BoundServerAddress {
        check(serverChannel == null) { "RpcServer is already listening" }
        val sslContext: SslContext? = tls?.buildSslContext()

        val daemonFactory =
            object : ThreadFactory {
                private val counter = AtomicInteger(0)

                override fun newThread(r: Runnable): Thread =
                    Thread(r, "skir-rpc-server-${counter.incrementAndGet()}").apply { isDaemon = true }
            }
        val boss = NioEventLoopGroup(1, daemonFactory)
        val worker = NioEventLoopGroup(0, daemonFactory)
        bossGroup = boss
        workerGroup = worker

        val bootstrap =
            ServerBootstrap()
                .group(boss, worker)
                .channel(NioServerSocketChannel::class.java)
                .childOption(ChannelOption.TCP_NODELAY, true)
                .childOption(ChannelOption.SO_KEEPALIVE, true)
                .childHandler(
                    object : ChannelInitializer<SocketChannel>() {
                        override fun initChannel(ch: SocketChannel) {
                            if (shuttingDown.get()) {
                                ch.close()
                                return
                            }
                            allClientChannels.add(ch)
                            val p = ch.pipeline()
                            if (sslContext != null) {
                                p.addLast("ssl", sslContext.newHandler(ch.alloc()))
                                p.addLast(
                                    "alpn",
                                    object : ApplicationProtocolNegotiationHandler(ApplicationProtocolNames.HTTP_1_1) {
                                        override fun configurePipeline(
                                            ctx: ChannelHandlerContext,
                                            protocol: String,
                                        ) {
                                            if (ApplicationProtocolNames.HTTP_2 == protocol) {
                                                configureHttp2Pipeline(ctx.pipeline())
                                            } else {
                                                configureHttp1Pipeline(ctx.pipeline())
                                            }
                                        }
                                    },
                                )
                            } else {
                                p.addLast("prefaceDetector", CleartextProtocolDetector())
                            }
                        }
                    },
                )

        val ch =
            try {
                suspendCoroutine<Channel> { cont ->
                    bootstrap.bind(InetSocketAddress(host, port)).addListener(
                        ChannelFutureListener { fut ->
                            if (fut.isSuccess) {
                                cont.resume(fut.channel())
                            } else {
                                cont.resumeWithException(fut.cause())
                            }
                        },
                    )
                }
            } catch (e: Throwable) {
                boss.shutdownGracefully(0, 100, TimeUnit.MILLISECONDS)
                worker.shutdownGracefully(0, 100, TimeUnit.MILLISECONDS)
                throw e
            }

        serverChannel = ch
        val local = ch.localAddress() as InetSocketAddress
        val resolvedHost = if (host == "0.0.0.0" || host == "::") "127.0.0.1" else local.hostString
        val hostLiteral =
            if (resolvedHost.contains(":") && !resolvedHost.startsWith("[")) {
                "[$resolvedHost]"
            } else {
                resolvedHost
            }
        val protocol = if (tls != null) ServerProtocol.HTTPS else ServerProtocol.HTTP
        val pathSuffix = if (normalizedBasePath == "/") "" else normalizedBasePath
        val bound =
            BoundServerAddress(
                host = resolvedHost,
                port = local.port,
                basePath = normalizedBasePath,
                protocol = protocol,
                url = "${protocol.scheme}://$hostLiteral:${local.port}$pathSuffix",
            )
        boundAddress = bound
        return bound
    }

    /** Blocking convenience wrapper around [listen]. */
    @JvmOverloads
    fun listenBlocking(
        port: Int = 0,
        host: String = "127.0.0.1",
    ): BoundServerAddress = runBlocking { listen(port, host) }

    /**
     * Gracefully drains active RPCs (sending HTTP/2 `GOAWAY(NO_ERROR)`) up to [gracePeriod],
     * then closes remaining connections and stops Netty event loops.
     */
    suspend fun shutdown(gracePeriod: Duration = Duration.ofSeconds(5)) {
        if (!shuttingDown.compareAndSet(false, true)) return

        serverChannel?.let { ch ->
            suspendCoroutine<Unit> { cont ->
                ch.close().addListener { cont.resume(Unit) }
            }
        }
        serverChannel = null

        // Send HTTP/2 GOAWAY(NO_ERROR) on all open HTTP/2 parent channels.
        for (ch in h2ParentChannels) {
            if (ch.isActive) {
                ch.eventLoop().execute {
                    if (ch.isActive) {
                        ch.writeAndFlush(DefaultHttp2GoAwayFrame(Http2Error.NO_ERROR))
                    }
                }
            }
        }

        val waiter =
            synchronized(drainLock) {
                if (inFlightCalls.get() <= 0) {
                    null
                } else {
                    CompletableDeferred<Unit>().also { drainWaiter = it }
                }
            }

        if (waiter != null && gracePeriod.toMillis() > 0) {
            withTimeoutOrNull(gracePeriod.toMillis()) {
                waiter.await()
            }
        }

        allClientChannels.close()
        scope.cancel()
        bossGroup?.shutdownGracefully(0, 200, TimeUnit.MILLISECONDS)
        workerGroup?.shutdownGracefully(0, 200, TimeUnit.MILLISECONDS)
        bossGroup = null
        workerGroup = null
    }

    /** Blocking convenience wrapper around [shutdown]. */
    @JvmOverloads
    fun shutdownBlocking(gracePeriod: Duration = Duration.ofSeconds(5)) = runBlocking { shutdown(gracePeriod) }

    private fun onCallStart() {
        inFlightCalls.incrementAndGet()
    }

    private fun onCallEnd() {
        if (inFlightCalls.decrementAndGet() <= 0) {
            val w =
                synchronized(drainLock) {
                    if (inFlightCalls.get() <= 0) {
                        drainWaiter.also { drainWaiter = null }
                    } else {
                        null
                    }
                }
            w?.complete(Unit)
        }
    }

    private inner class CleartextProtocolDetector : ByteToMessageDecoder() {
        override fun decode(
            ctx: ChannelHandlerContext,
            inBuf: ByteBuf,
            out: MutableList<Any>,
        ) {
            val readable = inBuf.readableBytes()
            if (readable == 0) return

            val checkLen = minOf(readable, H2_CONNECTION_PREFACE.size)
            val startIdx = inBuf.readerIndex()
            for (i in 0 until checkLen) {
                if (inBuf.getByte(startIdx + i) != H2_CONNECTION_PREFACE[i]) {
                    configureHttp1Pipeline(ctx.pipeline())
                    ctx.pipeline().remove(this)
                    return
                }
            }
            if (readable >= H2_CONNECTION_PREFACE.size) {
                configureHttp2Pipeline(ctx.pipeline())
                ctx.pipeline().remove(this)
            }
        }
    }

    private fun configureHttp2Pipeline(pipeline: ChannelPipeline) {
        val codec =
            Http2FrameCodecBuilder
                .forServer()
                .initialSettings(
                    Http2Settings()
                        .maxConcurrentStreams(max(1, maxConcurrentStreams).toLong())
                        .initialWindowSize(1024 * 1024),
                )
                .autoAckPingFrame(true)
                .autoAckSettingsFrame(true)
                .build()

        pipeline.addLast("h2FrameCodec", codec)
        pipeline.addLast(
            "h2ConnectionTracker",
            object : ChannelInboundHandlerAdapter() {
                override fun channelActive(ctx: ChannelHandlerContext) {
                    h2ParentChannels.add(ctx.channel())
                    super.channelActive(ctx)
                }

                override fun handlerAdded(ctx: ChannelHandlerContext) {
                    if (ctx.channel().isActive) {
                        h2ParentChannels.add(ctx.channel())
                    }
                }
            },
        )
        pipeline.addLast(
            "h2Multiplex",
            Http2MultiplexHandler(
                object : ChannelInitializer<Http2StreamChannel>() {
                    override fun initChannel(ch: Http2StreamChannel) {
                        ch.pipeline().addLast(H2ServerStreamHandler())
                    }
                },
            ),
        )
    }

    private fun configureHttp1Pipeline(pipeline: ChannelPipeline) {
        pipeline.addLast("h1IdleTimeout", IdleStateHandler(60, 0, 0, TimeUnit.SECONDS))
        pipeline.addLast("h1Codec", HttpServerCodec(8192, 32768, 65536))
        pipeline.addLast("h1Handler", H1ServerHandler())
    }

    // =========================================================================
    // Routing, Reflection, Auth, Interceptor Pipeline & Error Normalization
    // =========================================================================

    internal fun corsHeaderPairs(): List<Pair<String, String>> {
        if (!enableCors) return emptyList()
        return listOf(
            "access-control-allow-origin" to "*",
            "access-control-allow-methods" to "GET, POST, OPTIONS",
            "access-control-allow-headers" to "*",
            "access-control-expose-headers" to "*",
        )
    }

    internal fun isHealthHttpPath(pathname: String): Boolean {
        if (pathname == "/healthz") return true
        return normalizedBasePath != "/" && pathname == "$normalizedBasePath/healthz"
    }

    internal fun matchesBasePath(pathname: String): Boolean {
        if (normalizedBasePath == "/") return pathname == "/"
        return pathname == normalizedBasePath || pathname == "$normalizedBasePath/"
    }

    internal fun parseFramedSubpath(pathname: String): Pair<String?, Long?>? {
        val suffix =
            if (normalizedBasePath == "/") {
                if (!pathname.startsWith("/") || pathname.length <= 1) return null
                pathname.substring(1)
            } else {
                val prefix = "$normalizedBasePath/"
                if (!pathname.startsWith(prefix) || pathname.length <= prefix.length) return null
                pathname.substring(prefix.length)
            }
        if (suffix.contains("/")) return null
        val decoded = URLDecoder.decode(suffix.replace("+", "%2B"), StandardCharsets.UTF_8)
        return parseMethodIdentifier(decoded, pathname)
    }

    internal fun parseMethodIdentifier(
        identifier: String,
        sourceDesc: String,
    ): Pair<String?, Long?> {
        val colonIdx = identifier.lastIndexOf(':')
        if (colonIdx >= 0) {
            val namePart = identifier.substring(0, colonIdx).ifEmpty { null }
            val numPart = identifier.substring(colonIdx + 1)
            if (!SIGNED_INT_REGEX.matches(numPart)) {
                throw RpcException(
                    RpcErrorCode.INVALID_ARGUMENT,
                    "Invalid method number in '$sourceDesc'",
                )
            }
            return namePart to numPart.toLong()
        }
        if (SIGNED_INT_REGEX.matches(identifier)) {
            return null to identifier.toLong()
        }
        return identifier to null
    }

    private fun resolveMethod(
        methodNumber: Long?,
        methodName: String?,
    ): RegisteredMethod<AuthMeta> {
        if (methodNumber != null) {
            return methodsByNumber[methodNumber]
                ?: throw RpcException(
                    RpcErrorCode.UNIMPLEMENTED,
                    "Method not found: ${methodName ?: "?"} (number: $methodNumber)",
                )
        }
        if (methodName.isNullOrEmpty()) {
            throw RpcException(RpcErrorCode.INVALID_ARGUMENT, "Missing method identifier")
        }
        val matches = methodsByNumber.values.filter { it.method.name == methodName }
        if (matches.isEmpty()) {
            throw RpcException(RpcErrorCode.UNIMPLEMENTED, "Method not found: $methodName")
        }
        if (matches.size > 1) {
            throw RpcException(
                RpcErrorCode.INVALID_ARGUMENT,
                "Method name '$methodName' is ambiguous; specify method number",
            )
        }
        return matches[0]
    }

    internal fun resolveHttpHealth(rawQuery: String): Pair<Int, String> {
        var service = ""
        if (rawQuery.isNotEmpty()) {
            for (part in rawQuery.split("&")) {
                val eq = part.indexOf('=')
                val k = if (eq >= 0) part.substring(0, eq) else part
                val v = if (eq >= 0) part.substring(eq + 1) else ""
                if (URLDecoder.decode(k, StandardCharsets.UTF_8) == "service") {
                    service = URLDecoder.decode(v, StandardCharsets.UTF_8)
                }
            }
        }
        val status = healthRegistry.getStatus(service)
        return when (status) {
            ServingStatus.SERVING -> 200 to status.wireName
            null -> 404 to ServingStatus.SERVICE_UNKNOWN.wireName
            else -> 503 to status.wireName
        }
    }

    private fun getReflectedMethodsJson(): String {
        val methodsList =
            methodsByNumber.values
                .filter { !it.isBuiltin }
                .map { entry ->
                    val m = entry.method
                    val map = LinkedHashMap<String, JsonElement>()
                    map["method"] = JsonPrimitive(m.name)
                    map["number"] = JsonPrimitive(m.number)
                    map["requestStream"] = JsonPrimitive(m.requestStream)
                    map["responseStream"] = JsonPrimitive(m.responseStream)
                    map["request"] = m.requestSerializer.typeDescriptor.asJson()
                    map["response"] = m.responseSerializer.typeDescriptor.asJson()
                    if (m.doc.isNotEmpty()) {
                        map["doc"] = JsonPrimitive(m.doc)
                    }
                    JsonObject(map)
                }
        val root = JsonObject(mapOf("methods" to JsonArray(methodsList)))
        val pretty = Json { prettyPrint = true }
        return pretty.encodeToString(JsonObject.serializer(), root)
    }

    private fun getStudioHtml(): String =
        """<!DOCTYPE html>

<html>
  <head>
    <meta charset="utf-8" />
    <title>RPC Studio</title>
    <link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>">
    <script src="$validatedStudioJsUrl"></script>
  </head>
  <body style="margin: 0; padding: 0;">
    <skir-studio-app></skir-studio-app>
  </body>
</html>
"""

    private fun buildInterceptorChain(
        registered: RegisteredMethod<AuthMeta>,
        ctx: ServerCallContext<AuthMeta>,
    ): (Flow<Any?>) -> Flow<Any?> {
        var nextFn: (Flow<Any?>) -> Flow<Any?> = { reqs -> registered.invokeStream(reqs, ctx) }
        for (interceptor in interceptorList.asReversed()) {
            val downstream = nextFn
            nextFn = { reqs ->
                interceptor.intercept(ServerInterceptCall(ctx, reqs), downstream)
            }
        }
        return nextFn
    }

    private fun normalizeUnknownError(
        err: Throwable,
        method: AnyMethod<*, *>,
        ctx: ServerCallContext<AuthMeta>,
        abortReason: RpcException? = null,
    ): RpcException {
        if (err is RpcException) return err
        @Suppress("DEPRECATION")
        if (err is ServiceException) {
            return RpcException(
                RpcErrorCode.fromHttpStatus(err.statusCode.statusCode),
                err.message,
                cause = err,
            )
        }
        if (ctx.isCancelled && abortReason != null) {
            return abortReason
        }
        if (err is CancellationException && ctx.isCancelled) {
            return abortReason ?: RpcException(RpcErrorCode.CANCELLED, "Call cancelled", cause = err)
        }

        val info = ServerErrorInfo(err, method, ctx)
        if (errorLogger != null) {
            try {
                errorLogger.invoke(info)
            } catch (_: Throwable) {
            }
        } else {
            System.err.println("Error in method ${method.name}: $err")
        }

        val allow =
            try {
                canSendUnknownErrorMessage(info)
            } catch (_: Throwable) {
                false
            }
        val msg = if (allow) "server error: ${err.message}" else "internal server error"
        return RpcException(RpcErrorCode.INTERNAL, msg, cause = err)
    }

    // =========================================================================
    // Transport-Agnostic Framed & Simple Execution
    // =========================================================================

    private interface FramedTransportAdapter {
        fun isClosed(): Boolean

        suspend fun sendInitialHeaders(pairs: List<Pair<String, String>>)

        suspend fun writeFrame(frame: ByteArray)

        suspend fun end()

        fun pauseReading()

        fun resumeReading()

        fun setInboundCallbacks(
            onData: (ByteArray) -> Unit,
            onEnd: () -> Unit,
            onError: (Throwable) -> Unit,
        )

        fun onPeerCancel(callback: () -> Unit): () -> Unit
    }

    private suspend fun executeFramedCall(
        adapter: FramedTransportAdapter,
        rawHeaders: List<Pair<String, String>>,
        headerLookup: Map<String, String>,
        pathname: String,
        peer: String,
        authority: String,
        tlsCerts: List<Certificate>?,
    ) {
        if (shuttingDown.get()) {
            sendEarlyFramedError(adapter, RpcException(RpcErrorCode.UNAVAILABLE, "Server is shutting down"))
            return
        }

        val registered: RegisteredMethod<AuthMeta> =
            try {
                val subpathId = parseFramedSubpath(pathname)
                if (subpathId != null) {
                    resolveMethod(subpathId.second, subpathId.first)
                } else if (matchesBasePath(pathname)) {
                    val hdrMethod =
                        headerLookup["skir-method"]
                            ?: throw RpcException(
                                RpcErrorCode.INVALID_ARGUMENT,
                                "Missing skir-method header or subpath",
                            )
                    val parsed = parseMethodIdentifier(hdrMethod.trim(), "skir-method")
                    resolveMethod(parsed.second, parsed.first)
                } else {
                    throw RpcException(RpcErrorCode.NOT_FOUND, "Not Found: $pathname")
                }
            } catch (e: RpcException) {
                sendEarlyFramedError(adapter, e)
                return
            }

        val reqEnc = headerLookup["skir-encoding"]
        val inboundCodec = compressionRegistry.get(reqEnc)
        if (inboundCodec == null) {
            sendEarlyFramedError(
                adapter,
                RpcException(RpcErrorCode.UNIMPLEMENTED, "Unsupported request compression '$reqEnc'"),
            )
            return
        }

        val outboundCodec =
            compressionRegistry.negotiateResponseCodec(
                responseCompression,
                headerLookup["skir-accept-encoding"],
            )

        val timeoutMs = parseTimeoutHeader(headerLookup["skir-timeout"])
        val deadlineEpochMs = timeoutMs?.let { System.currentTimeMillis() + it }

        onCallStart()
        val headersSent = AtomicBoolean(false)
        val responseHeaders = Headers.builder()
        val responseTrailers = Headers.builder()

        suspend fun sendInitialHeadersIfNeeded() {
            if (headersSent.compareAndSet(false, true)) {
                val pairs = ArrayList<Pair<String, String>>()
                pairs.add("content-type" to CONTENT_TYPE_SKIR)
                pairs.add("skir-accept-encoding" to compressionRegistry.acceptEncodingHeaderValue())
                if (outboundCodec.name != "identity") {
                    pairs.add("skir-encoding" to outboundCodec.name)
                }
                pairs.addAll(corsHeaderPairs())
                pairs.addAll(headersToOutgoingPairs(responseHeaders.build()))
                adapter.sendInitialHeaders(pairs)
            }
        }

        var flushScheduledJob: kotlinx.coroutines.Job? = null

        @Suppress("UNCHECKED_CAST")
        val ctx =
            ServerCallContext<AuthMeta>(
                method = registered.method,
                requestHeaders = headersFromIncomingPairs(rawHeaders),
                responseHeaders = responseHeaders,
                responseTrailers = responseTrailers,
                deadlineEpochMs = deadlineEpochMs,
                peer = peer,
                authority = authority,
                protocol = CallProtocol.FRAMED,
                tlsPeerCertificates = tlsCerts,
                authInitial = Unit as AuthMeta,
                flushHeadersFn = {
                    if (!headersSent.get()) {
                        flushScheduledJob = scope.launch { sendInitialHeadersIfNeeded() }
                    }
                },
            )

        val abortReasonRef = AtomicReference<RpcException?>(null)

        fun triggerAbort(reason: RpcException) {
            abortReasonRef.compareAndSet(null, reason)
            ctx.triggerCancel()
        }

        val deadlineJob =
            if (timeoutMs != null) {
                scope.launch {
                    delay(max(1L, timeoutMs))
                    triggerAbort(RpcException(RpcErrorCode.DEADLINE_EXCEEDED, "Deadline exceeded (${timeoutMs}ms)"))
                }
            } else {
                null
            }

        val responseCompleted = AtomicBoolean(false)
        val removePeerCancel =
            adapter.onPeerCancel {
                if (!responseCompleted.get()) {
                    triggerAbort(RpcException(RpcErrorCode.CANCELLED, "Client cancelled stream"))
                }
            }

        try {
            if (authExtractor != null) {
                try {
                    @Suppress("UNCHECKED_CAST")
                    ctx.auth = authExtractor.invoke(ctx.requestHeaders, ctx as ServerCallContext<AuthMeta?>)
                } catch (authErr: Throwable) {
                    val rpcErr = normalizeUnknownError(authErr, registered.method, ctx, abortReasonRef.get())
                    sendInitialHeadersIfNeeded()
                    writeTerminalStatusFrame(
                        adapter = adapter,
                        codec = outboundCodec,
                        errorCode = rpcErr.code,
                        message = rpcErr.message,
                        detail = rpcErr.detail,
                        trailers = responseTrailers.build().mergedWith(rpcErr.headers),
                    )
                    return
                }
            }

            val unrecognizedPolicy = unrecognizedValues

            val requestQueue =
                AsyncPushQueue<Any?>(
                    highWaterMark = DEFAULT_INBOUND_HIGH_WATER_MARK,
                    onPause = { adapter.pauseReading() },
                    onResume = { adapter.resumeReading() },
                )
            val decoder = FrameDecoder(maxReceiveMessageBytes, inboundCodec)

            ctx.addCancelCallback {
                requestQueue.abort(abortReasonRef.get() ?: RpcException(RpcErrorCode.CANCELLED, "Call cancelled"))
            }

            adapter.setInboundCallbacks(
                onData = { chunk ->
                    try {
                        val frames = decoder.push(chunk)
                        for (frame in frames) {
                            if (frame is DecodedFrame.Message) {
                                val msg =
                                    deserializeMessage(
                                        registered.method.requestSerializer,
                                        frame.payload,
                                        unrecognizedPolicy,
                                        maxNestingDepth,
                                    )
                                requestQueue.push(msg)
                            }
                        }
                    } catch (e: Throwable) {
                        requestQueue.abort(e)
                    }
                },
                onEnd = {
                    try {
                        decoder.finish()
                        requestQueue.close()
                    } catch (e: Throwable) {
                        requestQueue.abort(e)
                    }
                },
                onError = { exc ->
                    val rpcExc =
                        if (exc is RpcException) {
                            exc
                        } else {
                            RpcException(RpcErrorCode.UNAVAILABLE, "Inbound stream error: ${exc.message}", cause = exc)
                        }
                    requestQueue.abort(rpcExc)
                },
            )

            val pipeline = buildInterceptorChain(registered, ctx)
            try {
                val responses = pipeline(requestQueue.asFlow())
                responses.collect { resMsg ->
                    if (ctx.isCancelled) {
                        throw abortReasonRef.get() ?: RpcException(RpcErrorCode.CANCELLED, "Call cancelled")
                    }
                    val rawBytes = serializeMessage(registered.method.responseSerializer, resMsg)
                    val frame =
                        encodeEnvelopeFrame(
                            uncompressedPayload = rawBytes,
                            codec = outboundCodec,
                            minCompressionBytes = minCompressionBytes,
                            maxSendMessageBytes = maxSendMessageBytes,
                        )
                    flushScheduledJob?.join()
                    sendInitialHeadersIfNeeded()
                    adapter.writeFrame(frame)
                }
                if (ctx.isCancelled) {
                    throw abortReasonRef.get() ?: RpcException(RpcErrorCode.CANCELLED, "Call cancelled")
                }

                responseCompleted.set(true)
                flushScheduledJob?.join()
                sendInitialHeadersIfNeeded()
                writeTerminalStatusFrame(
                    adapter = adapter,
                    codec = outboundCodec,
                    errorCode = null,
                    message = null,
                    detail = "",
                    trailers = responseTrailers.build(),
                )
            } catch (err: Throwable) {
                responseCompleted.set(true)
                val rpcErr = normalizeUnknownError(err, registered.method, ctx, abortReasonRef.get())
                flushScheduledJob?.join()
                sendInitialHeadersIfNeeded()
                writeTerminalStatusFrame(
                    adapter = adapter,
                    codec = outboundCodec,
                    errorCode = rpcErr.code,
                    message = rpcErr.message,
                    detail = rpcErr.detail,
                    trailers = responseTrailers.build().mergedWith(rpcErr.headers),
                )
            }
        } finally {
            removePeerCancel()
            deadlineJob?.cancel()
            onCallEnd()
        }
    }

    private suspend fun sendEarlyFramedError(
        adapter: FramedTransportAdapter,
        err: RpcException,
    ) {
        if (adapter.isClosed()) return
        val pairs =
            listOf(
                "content-type" to CONTENT_TYPE_SKIR,
                "skir-accept-encoding" to compressionRegistry.acceptEncodingHeaderValue(),
            ) + corsHeaderPairs()
        adapter.sendInitialHeaders(pairs)
        writeTerminalStatusFrame(
            adapter = adapter,
            codec = IdentityCodec,
            errorCode = err.code,
            message = err.message,
            detail = err.detail,
            trailers = err.headers,
        )
    }

    private suspend fun writeTerminalStatusFrame(
        adapter: FramedTransportAdapter,
        codec: CompressionCodec,
        errorCode: RpcErrorCode?,
        message: String?,
        detail: String,
        trailers: Headers,
    ) {
        if (adapter.isClosed()) return
        try {
            val endFrame =
                encodeEndStreamFrame(
                    envelope =
                        EndStreamEnvelope(
                            errorCode = errorCode,
                            trailers = trailers,
                            message = message,
                            detail = detail,
                        ),
                    codec = codec,
                    minCompressionBytes = minCompressionBytes,
                    maxSendMessageBytes = maxSendMessageBytes,
                )
            adapter.writeFrame(endFrame)
        } catch (_: Throwable) {
        } finally {
            try {
                adapter.end()
            } catch (_: Throwable) {
            }
        }
    }

    private data class SimpleHttpResult(
        val statusCode: Int,
        val contentType: String,
        val body: String,
        val extraHeaders: List<Pair<String, String>> = emptyList(),
    )

    private suspend fun executeSimpleRequest(
        reqBody: String,
        rawHeaders: List<Pair<String, String>>,
        headerLookup: Map<String, String>,
        peer: String,
        authority: String,
        tlsCerts: List<Certificate>?,
    ): SimpleHttpResult {
        if (reqBody == "list") {
            if (!exposeSchema) {
                return SimpleHttpResult(404, "text/plain; charset=utf-8", "not found")
            }
            return SimpleHttpResult(200, "application/json", getReflectedMethodsJson())
        }
        if (reqBody.isEmpty() || reqBody == "studio") {
            if (!exposeSchema) {
                return SimpleHttpResult(404, "text/plain; charset=utf-8", "not found")
            }
            return SimpleHttpResult(200, "text/html; charset=utf-8", getStudioHtml())
        }

        var methodName: String? = null
        var methodNumber: Long? = null
        val readableFormat: Boolean
        var reqJsonElement: JsonElement? = null
        var reqJsonCode: String? = null

        val firstChar = reqBody[0]
        if (firstChar.isWhitespace() || firstChar == '{') {
            if (maxNestingDepth >= 0) {
                val outerLimit = if (maxNestingDepth == Int.MAX_VALUE) Int.MAX_VALUE else maxNestingDepth + 1
                try {
                    expectJsonDepthWithinLimit(reqBody, outerLimit)
                } catch (e: Exception) {
                    return SimpleHttpResult(400, "text/plain; charset=utf-8", "bad request: ${e.message}")
                }
            }
            val parsed =
                try {
                    Json.Default.parseToJsonElement(reqBody)
                } catch (_: Exception) {
                    return SimpleHttpResult(400, "text/plain; charset=utf-8", "bad request: invalid JSON")
                }
            if (parsed !is JsonObject) {
                return SimpleHttpResult(400, "text/plain; charset=utf-8", "bad request: expected JSON object")
            }
            val methodField =
                parsed["method"]
                    ?: return SimpleHttpResult(
                        400,
                        "text/plain; charset=utf-8",
                        "bad request: missing 'method' field in JSON",
                    )
            if (methodField is JsonPrimitive) {
                if (methodField.isString) {
                    methodName = methodField.content
                } else {
                    methodNumber = methodField.content.toLongOrNull()
                        ?: return SimpleHttpResult(
                            400,
                            "text/plain; charset=utf-8",
                            "bad request: 'method' field must be a string or a number",
                        )
                }
            } else {
                return SimpleHttpResult(
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: 'method' field must be a string or a number",
                )
            }
            reqJsonElement =
                parsed["request"]
                    ?: return SimpleHttpResult(
                        400,
                        "text/plain; charset=utf-8",
                        "bad request: missing 'request' field in JSON",
                    )
            readableFormat = true
        } else {
            val parts = reqBody.split(":", limit = 4)
            if (parts.size != 4) {
                return SimpleHttpResult(400, "text/plain; charset=utf-8", "bad request: invalid request format")
            }
            methodName = parts[0].ifEmpty { null }
            if (parts[1].isNotEmpty()) {
                if (!SIGNED_INT_REGEX.matches(parts[1])) {
                    return SimpleHttpResult(400, "text/plain; charset=utf-8", "bad request: can't parse method number")
                }
                methodNumber = parts[1].toLong()
            }
            readableFormat = parts[2] == "readable"
            reqJsonCode = parts[3]
        }

        val registered =
            try {
                resolveMethod(methodNumber, methodName)
            } catch (e: RpcException) {
                val status = if (e.code == RpcErrorCode.UNIMPLEMENTED) 400 else e.code.httpStatus
                return SimpleHttpResult(status, "text/plain; charset=utf-8", "bad request: ${e.message}")
            }

        if (registered.method.requestStream || registered.method.responseStream) {
            val msg =
                "bad request: streaming method '${registered.method.name}' " +
                    "requires framed SkirRPC ('application/skir')"
            return SimpleHttpResult(400, "text/plain; charset=utf-8", msg)
        }

        val policy = unrecognizedValues
        val decodedReq: Any? =
            try {
                if (reqJsonCode != null) {
                    registered.method.requestSerializer.fromJsonCode(reqJsonCode, policy, maxNestingDepth)
                } else {
                    registered.method.requestSerializer.fromJson(reqJsonElement!!, policy)
                }
            } catch (e: Exception) {
                return SimpleHttpResult(
                    400,
                    "text/plain; charset=utf-8",
                    "bad request: can't parse JSON: ${e.message}",
                )
            }

        val timeoutMs = parseTimeoutHeader(headerLookup["skir-timeout"])
        val deadlineEpochMs = timeoutMs?.let { System.currentTimeMillis() + it }

        @Suppress("UNCHECKED_CAST")
        val ctx =
            ServerCallContext<AuthMeta>(
                method = registered.method,
                requestHeaders = headersFromIncomingPairs(rawHeaders),
                deadlineEpochMs = deadlineEpochMs,
                peer = peer,
                authority = authority,
                protocol = CallProtocol.SIMPLE,
                tlsPeerCertificates = tlsCerts,
                authInitial = Unit as AuthMeta,
            )

        onCallStart()
        val deadlineJob =
            if (timeoutMs != null) {
                scope.launch {
                    delay(max(1L, timeoutMs))
                    ctx.triggerCancel()
                }
            } else {
                null
            }

        try {
            if (authExtractor != null) {
                @Suppress("UNCHECKED_CAST")
                ctx.auth = authExtractor.invoke(ctx.requestHeaders, ctx as ServerCallContext<AuthMeta?>)
            }
            val pipeline = buildInterceptorChain(registered, ctx)
            val responses = pipeline(flowOf(decodedReq))
            val respVal = collectSingleResponse(responses, registered.method.name)
            val flavor = if (readableFormat) JsonFlavor.READABLE else JsonFlavor.DENSE
            val jsonCode = registered.method.responseSerializer.toJsonCode(respVal, flavor)
            return SimpleHttpResult(
                statusCode = 200,
                contentType = "application/json",
                body = jsonCode,
                extraHeaders = headersToOutgoingPairs(ctx.responseHeaders.build()),
            )
        } catch (err: Throwable) {
            @Suppress("DEPRECATION")
            if (err is ServiceException) {
                val raw = err.toRawResponse()
                return SimpleHttpResult(raw.statusCode, raw.contentType, raw.data)
            }
            val abort =
                if (ctx.isCancelled && timeoutMs != null) {
                    RpcException(RpcErrorCode.DEADLINE_EXCEEDED, "Deadline exceeded (${timeoutMs}ms)")
                } else {
                    null
                }
            val rpcErr = normalizeUnknownError(err, registered.method, ctx, abort)
            val extraHeaders =
                if (rpcErr.detail.isNotEmpty()) {
                    listOf("skir-detail" to encodeStatusMessage(rpcErr.detail))
                } else {
                    emptyList()
                }
            return SimpleHttpResult(
                statusCode = rpcErr.code.httpStatus,
                contentType = "text/plain; charset=utf-8",
                body = rpcErr.message,
                extraHeaders = extraHeaders,
            )
        } finally {
            deadlineJob?.cancel()
            onCallEnd()
        }
    }

    // =========================================================================
    // Netty HTTP/2 Per-Stream Handler
    // =========================================================================

    private inner class H2ServerStreamHandler : SimpleChannelInboundHandler<Http2StreamFrame>() {
        private val closed = AtomicBoolean(false)
        private val pendingChunks = ArrayList<ByteArray>()
        private var inboundEnded = false
        private var onDataCb: ((ByteArray) -> Unit)? = null
        private var onEndCb: (() -> Unit)? = null
        private var onErrCb: ((Throwable) -> Unit)? = null
        private val peerCancelListeners = ArrayList<() -> Unit>()
        private val writableLock = Any()
        private var writableWaiter: CompletableDeferred<Unit>? = null

        private var simpleMode = false
        private val simpleBodyBuf = ByteArrayOutputStream()
        private var simpleMethod = "POST"
        private var simplePathname = "/"
        private var simpleRawQuery = ""
        private var simpleRawHeaders: List<Pair<String, String>> = emptyList()
        private var simpleHeaderLookup: Map<String, String> = emptyMap()
        private var simplePeer = ""
        private var simpleAuthority = ""
        private var simpleTlsCerts: List<Certificate>? = null

        override fun channelRead0(
            ctx: ChannelHandlerContext,
            msg: Http2StreamFrame,
        ) {
            when (msg) {
                is Http2HeadersFrame -> onHeadersFrame(ctx, msg)
                is Http2DataFrame -> onDataFrame(ctx, msg)
                is Http2ResetFrame -> onResetFrame()
            }
        }

        private fun onHeadersFrame(
            ctx: ChannelHandlerContext,
            frame: Http2HeadersFrame,
        ) {
            val h2Headers = frame.headers()
            val method = h2Headers.method()?.toString()?.uppercase() ?: "POST"
            val rawTarget = h2Headers.path()?.toString() ?: "/"
            val authority = h2Headers.authority()?.toString() ?: ""
            val qIdx = rawTarget.indexOf('?')
            val pathname = if (qIdx >= 0) rawTarget.substring(0, qIdx) else rawTarget
            val rawQuery = if (qIdx >= 0) rawTarget.substring(qIdx + 1) else ""

            val rawPairs = ArrayList<Pair<String, String>>()
            val lookup = LinkedHashMap<String, String>()
            for (entry in h2Headers) {
                val k = entry.key.toString().lowercase()
                val v = entry.value.toString()
                rawPairs.add(k to v)
                if (!k.startsWith(":") && lookup.containsKey(k)) {
                    lookup[k] = "${lookup[k]}, $v"
                } else {
                    lookup[k] = v
                }
            }

            val parent = ctx.channel().parent()
            val peer = parent?.remoteAddress()?.toString() ?: ctx.channel().remoteAddress()?.toString() ?: ""
            val tlsCerts = extractPeerCerts(parent)

            if (method == "OPTIONS" && enableCors) {
                sendH2SimpleResponse(ctx, 204, "text/plain; charset=utf-8", ByteArray(0), corsHeaderPairs())
                return
            }

            if (method == "GET" && enableHealthService && isHealthHttpPath(pathname)) {
                val (code, text) = resolveHttpHealth(rawQuery)
                sendH2SimpleResponse(
                    ctx,
                    code,
                    "text/plain; charset=utf-8",
                    text.toByteArray(StandardCharsets.UTF_8),
                    corsHeaderPairs(),
                )
                return
            }

            val contentType = lookup["content-type"]
            if (method == "POST" && isFramedContentType(contentType)) {
                if (frame.isEndStream) {
                    inboundEnded = true
                }
                val streamChannel = ctx.channel() as Http2StreamChannel
                val adapter = createH2Adapter(streamChannel)
                scope.launch {
                    executeFramedCall(
                        adapter = adapter,
                        rawHeaders = rawPairs,
                        headerLookup = lookup,
                        pathname = pathname,
                        peer = peer,
                        authority = authority,
                        tlsCerts = tlsCerts,
                    )
                }
                return
            }

            // Simple protocol over HTTP/2
            simpleMode = true
            simpleMethod = method
            simplePathname = pathname
            simpleRawQuery = rawQuery
            simpleRawHeaders = rawPairs
            simpleHeaderLookup = lookup
            simplePeer = peer
            simpleAuthority = authority
            simpleTlsCerts = tlsCerts
            if (method == "POST") {
                val declaredLength = lookup["content-length"]?.trim()?.toLongOrNull()
                if (declaredLength != null && declaredLength > maxReceiveMessageBytes) {
                    sendH2SimpleResponse(
                        ctx,
                        413,
                        "text/plain; charset=utf-8",
                        "Payload Too Large".toByteArray(StandardCharsets.UTF_8),
                        corsHeaderPairs(),
                    )
                    closed.set(true)
                    return
                }
            }
            if (frame.isEndStream) {
                finishSimpleOnH2(ctx)
            }
        }

        private fun onDataFrame(
            ctx: ChannelHandlerContext,
            frame: Http2DataFrame,
        ) {
            val content = frame.content()
            val bytes = ByteArray(content.readableBytes())
            content.readBytes(bytes)

            if (simpleMode) {
                if (closed.get()) return
                if (simpleBodyBuf.size() + bytes.size > maxReceiveMessageBytes) {
                    sendH2SimpleResponse(
                        ctx,
                        413,
                        "text/plain; charset=utf-8",
                        "Payload Too Large".toByteArray(StandardCharsets.UTF_8),
                        corsHeaderPairs(),
                    )
                    closed.set(true)
                    return
                }
                if (bytes.isNotEmpty()) {
                    simpleBodyBuf.write(bytes)
                }
                if (frame.isEndStream) {
                    finishSimpleOnH2(ctx)
                }
                return
            }

            synchronized(this) {
                val cb = onDataCb
                if (bytes.isNotEmpty()) {
                    if (cb != null) {
                        cb(bytes)
                    } else {
                        pendingChunks.add(bytes)
                    }
                }
                if (frame.isEndStream && !inboundEnded) {
                    inboundEnded = true
                    onEndCb?.invoke()
                }
            }
        }

        private fun finishSimpleOnH2(ctx: ChannelHandlerContext) {
            if (!matchesBasePath(simplePathname)) {
                sendH2SimpleResponse(
                    ctx,
                    404,
                    "text/plain; charset=utf-8",
                    "Not Found".toByteArray(StandardCharsets.UTF_8),
                    corsHeaderPairs(),
                )
                return
            }
            val bodyStr =
                if (simpleMethod == "GET") {
                    try {
                        URLDecoder.decode(simpleRawQuery.replace("+", "%2B"), StandardCharsets.UTF_8)
                    } catch (_: Exception) {
                        sendH2SimpleResponse(
                            ctx,
                            400,
                            "text/plain; charset=utf-8",
                            "bad request: invalid query encoding".toByteArray(StandardCharsets.UTF_8),
                            corsHeaderPairs(),
                        )
                        return
                    }
                } else if (simpleMethod == "POST") {
                    String(simpleBodyBuf.toByteArray(), StandardCharsets.UTF_8)
                } else {
                    sendH2SimpleResponse(
                        ctx,
                        405,
                        "text/plain; charset=utf-8",
                        "Method Not Allowed".toByteArray(StandardCharsets.UTF_8),
                        corsHeaderPairs(),
                    )
                    return
                }

            scope.launch {
                val res =
                    executeSimpleRequest(
                        reqBody = bodyStr,
                        rawHeaders = simpleRawHeaders,
                        headerLookup = simpleHeaderLookup,
                        peer = simplePeer,
                        authority = simpleAuthority,
                        tlsCerts = simpleTlsCerts,
                    )
                ctx.channel().eventLoop().execute {
                    sendH2SimpleResponse(
                        ctx,
                        res.statusCode,
                        res.contentType,
                        res.body.toByteArray(StandardCharsets.UTF_8),
                        res.extraHeaders + corsHeaderPairs(),
                    )
                }
            }
        }

        private fun sendH2SimpleResponse(
            ctx: ChannelHandlerContext,
            statusCode: Int,
            contentType: String,
            body: ByteArray,
            extraHeaders: List<Pair<String, String>>,
        ) {
            if (!ctx.channel().isActive) return
            val h2Headers =
                DefaultHttp2Headers()
                    .status(statusCode.toString())
                    .set("content-type", contentType)
                    .set("content-length", body.size.toString())
            for ((k, v) in extraHeaders) {
                h2Headers.add(k.lowercase(), v)
            }
            if (body.isEmpty()) {
                ctx.writeAndFlush(DefaultHttp2HeadersFrame(h2Headers, true))
            } else {
                ctx.write(DefaultHttp2HeadersFrame(h2Headers, false))
                ctx.writeAndFlush(DefaultHttp2DataFrame(Unpooled.wrappedBuffer(body), true))
            }
        }

        private fun onResetFrame() {
            closed.set(true)
            releaseWritableWaiter()
            val listeners: List<() -> Unit>
            var errCb: ((Throwable) -> Unit)?
            synchronized(this) {
                listeners = ArrayList(peerCancelListeners)
                errCb = onErrCb
            }
            errCb?.invoke(RpcException(RpcErrorCode.CANCELLED, "Client reset HTTP/2 stream"))
            for (l in listeners) l()
        }

        override fun channelWritabilityChanged(ctx: ChannelHandlerContext) {
            if (ctx.channel().isWritable) {
                releaseWritableWaiter()
            }
            super.channelWritabilityChanged(ctx)
        }

        override fun channelInactive(ctx: ChannelHandlerContext) {
            closed.set(true)
            releaseWritableWaiter()
            val listeners: List<() -> Unit>
            synchronized(this) {
                listeners = ArrayList(peerCancelListeners)
            }
            for (l in listeners) l()
            super.channelInactive(ctx)
        }

        override fun exceptionCaught(
            ctx: ChannelHandlerContext,
            cause: Throwable,
        ) {
            closed.set(true)
            releaseWritableWaiter()
            synchronized(this) { onErrCb }?.invoke(cause)
            ctx.close()
        }

        private fun releaseWritableWaiter() {
            val w =
                synchronized(writableLock) {
                    writableWaiter.also { writableWaiter = null }
                }
            w?.complete(Unit)
        }

        private suspend fun awaitWritable(ch: Http2StreamChannel) {
            while (!closed.get() && ch.isActive && !ch.isWritable) {
                val waiter =
                    synchronized(writableLock) {
                        if (closed.get() || !ch.isActive || ch.isWritable) {
                            null
                        } else {
                            writableWaiter ?: CompletableDeferred<Unit>().also { writableWaiter = it }
                        }
                    } ?: return
                waiter.await()
            }
        }

        private fun createH2Adapter(streamChannel: Http2StreamChannel): FramedTransportAdapter =
            object : FramedTransportAdapter {
                override fun isClosed(): Boolean = closed.get() || !streamChannel.isActive

                override suspend fun sendInitialHeaders(pairs: List<Pair<String, String>>) {
                    if (isClosed()) return
                    val h2Headers = DefaultHttp2Headers().status("200")
                    for ((k, v) in pairs) {
                        h2Headers.add(k.lowercase(), v)
                    }
                    suspendCoroutine<Unit> { cont ->
                        streamChannel.eventLoop().execute {
                            if (isClosed()) {
                                cont.resume(Unit)
                            } else {
                                streamChannel.writeAndFlush(DefaultHttp2HeadersFrame(h2Headers, false))
                                    .addListener { cont.resume(Unit) }
                            }
                        }
                    }
                }

                override suspend fun writeFrame(frame: ByteArray) {
                    if (isClosed()) return
                    awaitWritable(streamChannel)
                    if (isClosed()) return
                    suspendCoroutine<Unit> { cont ->
                        streamChannel.eventLoop().execute {
                            if (isClosed()) {
                                cont.resume(Unit)
                            } else {
                                streamChannel
                                    .writeAndFlush(DefaultHttp2DataFrame(Unpooled.wrappedBuffer(frame), false))
                                    .addListener { cont.resume(Unit) }
                            }
                        }
                    }
                }

                override suspend fun end() {
                    if (closed.getAndSet(true)) return
                    if (!streamChannel.isActive) return
                    suspendCoroutine<Unit> { cont ->
                        streamChannel.eventLoop().execute {
                            if (!streamChannel.isActive) {
                                cont.resume(Unit)
                            } else {
                                streamChannel
                                    .writeAndFlush(DefaultHttp2DataFrame(Unpooled.EMPTY_BUFFER, true))
                                    .addListener { cont.resume(Unit) }
                            }
                        }
                    }
                }

                override fun pauseReading() {
                    streamChannel.eventLoop().execute {
                        streamChannel.config().isAutoRead = false
                    }
                }

                override fun resumeReading() {
                    streamChannel.eventLoop().execute {
                        if (!streamChannel.config().isAutoRead) {
                            streamChannel.config().isAutoRead = true
                            streamChannel.read()
                        }
                    }
                }

                override fun setInboundCallbacks(
                    onData: (ByteArray) -> Unit,
                    onEnd: () -> Unit,
                    onError: (Throwable) -> Unit,
                ) {
                    synchronized(this@H2ServerStreamHandler) {
                        for (chunk in pendingChunks) {
                            onData(chunk)
                        }
                        pendingChunks.clear()
                        if (inboundEnded) {
                            onEnd()
                        }
                        onDataCb = onData
                        onEndCb = onEnd
                        onErrCb = onError
                    }
                }

                override fun onPeerCancel(callback: () -> Unit): () -> Unit {
                    synchronized(this@H2ServerStreamHandler) {
                        peerCancelListeners.add(callback)
                    }
                    if (closed.get()) {
                        callback()
                    }
                    return {
                        synchronized(this@H2ServerStreamHandler) {
                            peerCancelListeners.remove(callback)
                        }
                    }
                }
            }
    }

    // =========================================================================
    // Netty HTTP/1.1 Handler (Chunked Framed Streaming + Simple Unary + Studio)
    // =========================================================================

    private inner class H1ServerHandler : SimpleChannelInboundHandler<Any>() {
        private var currentRequest: HttpRequest? = null
        private var keepAlive = true
        private var framedActive = false
        private val simpleBodyBuf = ByteArrayOutputStream()
        private var ignoreRemainingContent = false

        private val pendingChunks = ArrayList<ByteArray>()
        private var inboundEnded = false
        private var onDataCb: ((ByteArray) -> Unit)? = null
        private var onEndCb: (() -> Unit)? = null
        private var onErrCb: ((Throwable) -> Unit)? = null
        private val peerCancelListeners = ArrayList<() -> Unit>()
        private val h1FramedClosed = AtomicBoolean(false)

        override fun channelRead0(
            ctx: ChannelHandlerContext,
            msg: Any,
        ) {
            if (msg is HttpRequest) {
                resetPerRequestState()
                currentRequest = msg
                keepAlive = HttpUtil.isKeepAlive(msg) && !shuttingDown.get()

                val contentType = msg.headers().get(HttpHeaderNames.CONTENT_TYPE)
                if (msg.method() == HttpMethod.POST && !isFramedContentType(contentType)) {
                    val declaredLength = HttpUtil.getContentLength(msg, -1L)
                    if (declaredLength > maxReceiveMessageBytes) {
                        ignoreRemainingContent = true
                        keepAlive = false
                        writeH1SimpleResponse(
                            ctx,
                            413,
                            "text/plain; charset=utf-8",
                            "Payload Too Large".toByteArray(StandardCharsets.UTF_8),
                            corsHeaderPairs(),
                        )
                        return
                    }
                }

                if (HttpUtil.is100ContinueExpected(msg)) {
                    ctx.writeAndFlush(DefaultFullHttpResponse(HttpVersion.HTTP_1_1, HttpResponseStatus.CONTINUE))
                }

                val rawTarget = msg.uri() ?: "/"
                val qIdx = rawTarget.indexOf('?')
                val pathname = if (qIdx >= 0) rawTarget.substring(0, qIdx) else rawTarget
                val rawQuery = if (qIdx >= 0) rawTarget.substring(qIdx + 1) else ""

                val rawPairs = ArrayList<Pair<String, String>>()
                val lookup = LinkedHashMap<String, String>()
                val hdrIter = msg.headers().iteratorCharSequence()
                while (hdrIter.hasNext()) {
                    val entry = hdrIter.next()
                    val k = entry.key.toString().lowercase()
                    val v = entry.value.toString()
                    rawPairs.add(k to v)
                    lookup[k] = if (lookup.containsKey(k)) "${lookup[k]}, $v" else v
                }

                if (msg.method() == HttpMethod.OPTIONS && enableCors) {
                    ignoreRemainingContent = true
                    writeH1SimpleResponse(ctx, 204, "text/plain; charset=utf-8", ByteArray(0), corsHeaderPairs())
                    return
                }

                if (msg.method() == HttpMethod.GET && enableHealthService && isHealthHttpPath(pathname)) {
                    ignoreRemainingContent = true
                    val (code, text) = resolveHttpHealth(rawQuery)
                    writeH1SimpleResponse(
                        ctx,
                        code,
                        "text/plain; charset=utf-8",
                        text.toByteArray(StandardCharsets.UTF_8),
                        corsHeaderPairs(),
                    )
                    return
                }

                val framedContentType = lookup["content-type"]
                if (msg.method() == HttpMethod.POST && isFramedContentType(framedContentType)) {
                    framedActive = true
                    val peer = ctx.channel().remoteAddress()?.toString() ?: ""
                    val authority = lookup["host"] ?: ""
                    val tlsCerts = extractPeerCerts(ctx.channel())
                    val adapter = createH1FramedAdapter(ctx)
                    scope.launch {
                        executeFramedCall(
                            adapter = adapter,
                            rawHeaders = rawPairs,
                            headerLookup = lookup,
                            pathname = pathname,
                            peer = peer,
                            authority = authority,
                            tlsCerts = tlsCerts,
                        )
                    }
                }
            }

            if (msg is HttpContent) {
                if (ignoreRemainingContent) {
                    if (msg is LastHttpContent) {
                        ignoreRemainingContent = false
                    }
                    return
                }

                val buf = msg.content()
                val bytes = ByteArray(buf.readableBytes())
                buf.readBytes(bytes)

                if (framedActive) {
                    synchronized(this) {
                        if (bytes.isNotEmpty()) {
                            val cb = onDataCb
                            if (cb != null) cb(bytes) else pendingChunks.add(bytes)
                        }
                        if (msg is LastHttpContent && !inboundEnded) {
                            inboundEnded = true
                            onEndCb?.invoke()
                        }
                    }
                    return
                }

                if (simpleBodyBuf.size() + bytes.size > maxReceiveMessageBytes) {
                    ignoreRemainingContent = msg !is LastHttpContent
                    keepAlive = false
                    writeH1SimpleResponse(
                        ctx,
                        413,
                        "text/plain; charset=utf-8",
                        "Request entity too large".toByteArray(StandardCharsets.UTF_8),
                        corsHeaderPairs(),
                    )
                    return
                }
                if (bytes.isNotEmpty()) {
                    simpleBodyBuf.write(bytes)
                }

                if (msg is LastHttpContent) {
                    val req = currentRequest ?: return
                    finishH1SimpleRequest(ctx, req)
                }
            }
        }

        private fun resetPerRequestState() {
            currentRequest = null
            framedActive = false
            simpleBodyBuf.reset()
            ignoreRemainingContent = false
            synchronized(this) {
                pendingChunks.clear()
                inboundEnded = false
                onDataCb = null
                onEndCb = null
                onErrCb = null
                peerCancelListeners.clear()
            }
            h1FramedClosed.set(false)
        }

        private fun finishH1SimpleRequest(
            ctx: ChannelHandlerContext,
            req: HttpRequest,
        ) {
            val rawTarget = req.uri() ?: "/"
            val qIdx = rawTarget.indexOf('?')
            val pathname = if (qIdx >= 0) rawTarget.substring(0, qIdx) else rawTarget
            val rawQuery = if (qIdx >= 0) rawTarget.substring(qIdx + 1) else ""

            if (!matchesBasePath(pathname)) {
                writeH1SimpleResponse(
                    ctx,
                    404,
                    "text/plain; charset=utf-8",
                    "Not Found".toByteArray(StandardCharsets.UTF_8),
                    corsHeaderPairs(),
                )
                return
            }

            val reqBody =
                when (req.method()) {
                    HttpMethod.GET -> {
                        try {
                            URLDecoder.decode(rawQuery.replace("+", "%2B"), StandardCharsets.UTF_8)
                        } catch (_: Exception) {
                            writeH1SimpleResponse(
                                ctx,
                                400,
                                "text/plain; charset=utf-8",
                                "bad request: invalid query encoding".toByteArray(StandardCharsets.UTF_8),
                                corsHeaderPairs(),
                            )
                            return
                        }
                    }
                    HttpMethod.POST -> String(simpleBodyBuf.toByteArray(), StandardCharsets.UTF_8)
                    else -> {
                        writeH1SimpleResponse(
                            ctx,
                            405,
                            "text/plain; charset=utf-8",
                            "Method Not Allowed".toByteArray(StandardCharsets.UTF_8),
                            corsHeaderPairs(),
                        )
                        return
                    }
                }

            val rawPairs = ArrayList<Pair<String, String>>()
            val lookup = LinkedHashMap<String, String>()
            val hdrIter = req.headers().iteratorCharSequence()
            while (hdrIter.hasNext()) {
                val entry = hdrIter.next()
                val k = entry.key.toString().lowercase()
                val v = entry.value.toString()
                rawPairs.add(k to v)
                lookup[k] = if (lookup.containsKey(k)) "${lookup[k]}, $v" else v
            }
            val peer = ctx.channel().remoteAddress()?.toString() ?: ""
            val authority = lookup["host"] ?: ""
            val tlsCerts = extractPeerCerts(ctx.channel())
            val reqKeepAlive = keepAlive

            scope.launch {
                val res =
                    executeSimpleRequest(
                        reqBody = reqBody,
                        rawHeaders = rawPairs,
                        headerLookup = lookup,
                        peer = peer,
                        authority = authority,
                        tlsCerts = tlsCerts,
                    )
                ctx.channel().eventLoop().execute {
                    keepAlive = reqKeepAlive && !shuttingDown.get()
                    writeH1SimpleResponse(
                        ctx,
                        res.statusCode,
                        res.contentType,
                        res.body.toByteArray(StandardCharsets.UTF_8),
                        res.extraHeaders + corsHeaderPairs(),
                    )
                }
            }
        }

        private fun writeH1SimpleResponse(
            ctx: ChannelHandlerContext,
            statusCode: Int,
            contentType: String,
            body: ByteArray,
            extraHeaders: List<Pair<String, String>>,
        ) {
            if (!ctx.channel().isActive) return
            val response =
                DefaultFullHttpResponse(
                    HttpVersion.HTTP_1_1,
                    HttpResponseStatus.valueOf(statusCode),
                    Unpooled.wrappedBuffer(body),
                )
            response.headers().set(HttpHeaderNames.CONTENT_TYPE, contentType)
            response.headers().setInt(HttpHeaderNames.CONTENT_LENGTH, body.size)
            response.headers().set(
                HttpHeaderNames.CONNECTION,
                if (keepAlive) HttpHeaderValues.KEEP_ALIVE else HttpHeaderValues.CLOSE,
            )
            for ((k, v) in extraHeaders) {
                response.headers().add(k, v)
            }
            val fut = ctx.writeAndFlush(response)
            if (!keepAlive) {
                fut.addListener(ChannelFutureListener.CLOSE)
            }
        }

        private fun createH1FramedAdapter(ctx: ChannelHandlerContext): FramedTransportAdapter =
            object : FramedTransportAdapter {
                override fun isClosed(): Boolean = h1FramedClosed.get() || !ctx.channel().isActive

                override suspend fun sendInitialHeaders(pairs: List<Pair<String, String>>) {
                    if (isClosed()) return
                    val resp = DefaultHttpResponse(HttpVersion.HTTP_1_1, HttpResponseStatus.OK)
                    resp.headers().set(HttpHeaderNames.TRANSFER_ENCODING, HttpHeaderValues.CHUNKED)
                    resp.headers().set(HttpHeaderNames.CACHE_CONTROL, HttpHeaderValues.NO_STORE)
                    resp.headers().set("x-content-type-options", "nosniff")
                    resp.headers().set(
                        HttpHeaderNames.CONNECTION,
                        if (keepAlive && !shuttingDown.get()) HttpHeaderValues.KEEP_ALIVE else HttpHeaderValues.CLOSE,
                    )
                    for ((k, v) in pairs) {
                        resp.headers().add(k, v)
                    }
                    suspendCoroutine<Unit> { cont ->
                        ctx.channel().eventLoop().execute {
                            if (isClosed()) {
                                cont.resume(Unit)
                            } else {
                                ctx.writeAndFlush(resp).addListener { cont.resume(Unit) }
                            }
                        }
                    }
                }

                override suspend fun writeFrame(frame: ByteArray) {
                    if (isClosed()) return
                    suspendCoroutine<Unit> { cont ->
                        ctx.channel().eventLoop().execute {
                            if (isClosed()) {
                                cont.resume(Unit)
                            } else {
                                ctx.writeAndFlush(DefaultHttpContent(Unpooled.wrappedBuffer(frame)))
                                    .addListener { cont.resume(Unit) }
                            }
                        }
                    }
                }

                override suspend fun end() {
                    if (h1FramedClosed.getAndSet(true)) return
                    if (!ctx.channel().isActive) return
                    val shouldKeepAlive = keepAlive && !shuttingDown.get()
                    suspendCoroutine<Unit> { cont ->
                        ctx.channel().eventLoop().execute {
                            if (!ctx.channel().isActive) {
                                cont.resume(Unit)
                            } else {
                                val fut = ctx.writeAndFlush(LastHttpContent.EMPTY_LAST_CONTENT)
                                if (!shouldKeepAlive) {
                                    fut.addListener(ChannelFutureListener.CLOSE)
                                }
                                fut.addListener { cont.resume(Unit) }
                            }
                        }
                    }
                }

                override fun pauseReading() {
                    ctx.channel().eventLoop().execute {
                        ctx.channel().config().isAutoRead = false
                    }
                }

                override fun resumeReading() {
                    ctx.channel().eventLoop().execute {
                        if (!ctx.channel().config().isAutoRead) {
                            ctx.channel().config().isAutoRead = true
                            ctx.channel().read()
                        }
                    }
                }

                override fun setInboundCallbacks(
                    onData: (ByteArray) -> Unit,
                    onEnd: () -> Unit,
                    onError: (Throwable) -> Unit,
                ) {
                    synchronized(this@H1ServerHandler) {
                        for (chunk in pendingChunks) {
                            onData(chunk)
                        }
                        pendingChunks.clear()
                        if (inboundEnded) {
                            onEnd()
                        }
                        onDataCb = onData
                        onEndCb = onEnd
                        onErrCb = onError
                    }
                }

                override fun onPeerCancel(callback: () -> Unit): () -> Unit {
                    synchronized(this@H1ServerHandler) {
                        peerCancelListeners.add(callback)
                    }
                    if (!ctx.channel().isActive) {
                        callback()
                    }
                    return {
                        synchronized(this@H1ServerHandler) {
                            peerCancelListeners.remove(callback)
                        }
                    }
                }
            }

        override fun userEventTriggered(
            ctx: ChannelHandlerContext,
            evt: Any,
        ) {
            if (evt is IdleStateEvent && !framedActive) {
                ctx.close()
                return
            }
            super.userEventTriggered(ctx, evt)
        }

        override fun channelInactive(ctx: ChannelHandlerContext) {
            h1FramedClosed.set(true)
            val listeners: List<() -> Unit>
            synchronized(this) {
                listeners = ArrayList(peerCancelListeners)
            }
            for (l in listeners) l()
            super.channelInactive(ctx)
        }

        override fun exceptionCaught(
            ctx: ChannelHandlerContext,
            cause: Throwable,
        ) {
            h1FramedClosed.set(true)
            synchronized(this) { onErrCb }?.invoke(cause)
            ctx.close()
        }
    }

    companion object {
        /** Convenience factory for an [RpcServer] without custom auth context (`RpcServer<Unit>`). */
        @JvmStatic
        fun create(
            basePath: String = "/",
            interceptors: List<ServerInterceptor> = emptyList(),
            responseCompression: String? = null,
            minCompressionBytes: Int = DEFAULT_MIN_COMPRESSION_BYTES,
            compressionCodecs: List<CompressionCodec> = emptyList(),
            unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.DROP,
            maxNestingDepth: Int = 128,
            canSendUnknownErrorMessage: (ServerErrorInfo<Unit>) -> Boolean = { false },
            errorLogger: ((ServerErrorInfo<Unit>) -> Unit)? = null,
            tls: TlsServerOptions? = null,
            maxReceiveMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
            maxSendMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
            maxConcurrentStreams: Int = 256,
            enableHealthService: Boolean = true,
            enableCors: Boolean = true,
            studioAppJsUrl: String = DEFAULT_STUDIO_JS_URL,
        ): RpcServer<Unit> =
            RpcServer(
                basePath = basePath,
                authExtractor = null,
                interceptors = interceptors,
                responseCompression = responseCompression,
                minCompressionBytes = minCompressionBytes,
                compressionCodecs = compressionCodecs,
                unrecognizedValues = unrecognizedValues,
                maxNestingDepth = maxNestingDepth,
                canSendUnknownErrorMessage = canSendUnknownErrorMessage,
                errorLogger = errorLogger,
                tls = tls,
                maxReceiveMessageBytes = maxReceiveMessageBytes,
                maxSendMessageBytes = maxSendMessageBytes,
                maxConcurrentStreams = maxConcurrentStreams,
                enableHealthService = enableHealthService,
                enableCors = enableCors,
                studioAppJsUrl = studioAppJsUrl,
            )

        private fun normalizeBasePath(raw: String): String {
            val trimmed = raw.trim()
            if (trimmed.isEmpty() || trimmed == "/") return "/"
            val withLeading = if (trimmed.startsWith("/")) trimmed else "/$trimmed"
            return withLeading.trimEnd('/').ifEmpty { "/" }
        }

        private suspend fun takeSingleRequest(
            requests: Flow<Any?>,
            methodName: String,
        ): Any? {
            var seen = false
            var result: Any? = null
            requests.collect { item ->
                if (!seen) {
                    seen = true
                    result = item
                }
            }
            if (!seen) {
                throw RpcException(
                    RpcErrorCode.INVALID_ARGUMENT,
                    "Unary/response-streaming call '$methodName' received no request message",
                )
            }
            return result
        }

        private fun extractPeerCerts(channel: Channel?): List<Certificate>? {
            val sslHandler = channel?.pipeline()?.get(SslHandler::class.java) ?: return null
            return try {
                sslHandler.engine().session.peerCertificates.toList()
            } catch (_: SSLPeerUnverifiedException) {
                null
            } catch (_: Exception) {
                null
            }
        }
    }
}

/**
 * Convenience top-level factory for an [RpcServer] without custom auth context
 * (`RpcServer<Unit>`), allowing callers to write `RpcServer(basePath = "/api")`
 * without specifying `<Unit>`.
 */
@Suppress("FunctionName")
fun RpcServer(
    basePath: String = "/",
    interceptors: List<ServerInterceptor> = emptyList(),
    responseCompression: String? = null,
    minCompressionBytes: Int = DEFAULT_MIN_COMPRESSION_BYTES,
    compressionCodecs: List<CompressionCodec> = emptyList(),
    unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.DROP,
    maxNestingDepth: Int = 128,
    canSendUnknownErrorMessage: (ServerErrorInfo<Unit>) -> Boolean = { false },
    errorLogger: ((ServerErrorInfo<Unit>) -> Unit)? = null,
    tls: TlsServerOptions? = null,
    maxReceiveMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
    maxSendMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
    maxConcurrentStreams: Int = 256,
    enableHealthService: Boolean = true,
    enableCors: Boolean = true,
    studioAppJsUrl: String = DEFAULT_STUDIO_JS_URL,
): RpcServer<Unit> =
    RpcServer.create(
        basePath = basePath,
        interceptors = interceptors,
        responseCompression = responseCompression,
        minCompressionBytes = minCompressionBytes,
        compressionCodecs = compressionCodecs,
        unrecognizedValues = unrecognizedValues,
        maxNestingDepth = maxNestingDepth,
        canSendUnknownErrorMessage = canSendUnknownErrorMessage,
        errorLogger = errorLogger,
        tls = tls,
        maxReceiveMessageBytes = maxReceiveMessageBytes,
        maxSendMessageBytes = maxSendMessageBytes,
        maxConcurrentStreams = maxConcurrentStreams,
        enableHealthService = enableHealthService,
        enableCors = enableCors,
        studioAppJsUrl = studioAppJsUrl,
    )
