package build.skir.rpc

import build.skir.UnrecognizedValuesPolicy
import build.skir.service.AnyMethod
import build.skir.service.BidiStreamingMethod
import build.skir.service.Headers
import build.skir.service.Method
import build.skir.service.RequestStreamingMethod
import build.skir.service.ResponseStreamingMethod
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import io.netty.bootstrap.Bootstrap
import io.netty.buffer.Unpooled
import io.netty.channel.Channel
import io.netty.channel.ChannelFutureListener
import io.netty.channel.ChannelHandlerContext
import io.netty.channel.ChannelInboundHandlerAdapter
import io.netty.channel.ChannelInitializer
import io.netty.channel.ChannelOption
import io.netty.channel.SimpleChannelInboundHandler
import io.netty.channel.nio.NioEventLoopGroup
import io.netty.channel.socket.SocketChannel
import io.netty.channel.socket.nio.NioSocketChannel
import io.netty.handler.codec.http2.DefaultHttp2DataFrame
import io.netty.handler.codec.http2.DefaultHttp2GoAwayFrame
import io.netty.handler.codec.http2.DefaultHttp2Headers
import io.netty.handler.codec.http2.DefaultHttp2HeadersFrame
import io.netty.handler.codec.http2.DefaultHttp2PingFrame
import io.netty.handler.codec.http2.DefaultHttp2ResetFrame
import io.netty.handler.codec.http2.Http2DataFrame
import io.netty.handler.codec.http2.Http2Error
import io.netty.handler.codec.http2.Http2FrameCodecBuilder
import io.netty.handler.codec.http2.Http2GoAwayFrame
import io.netty.handler.codec.http2.Http2Headers
import io.netty.handler.codec.http2.Http2HeadersFrame
import io.netty.handler.codec.http2.Http2MultiplexHandler
import io.netty.handler.codec.http2.Http2PingFrame
import io.netty.handler.codec.http2.Http2ResetFrame
import io.netty.handler.codec.http2.Http2Settings
import io.netty.handler.codec.http2.Http2SettingsFrame
import io.netty.handler.codec.http2.Http2StreamChannel
import io.netty.handler.codec.http2.Http2StreamChannelBootstrap
import io.netty.handler.codec.http2.Http2StreamFrame
import io.netty.handler.ssl.ApplicationProtocolNames
import io.netty.handler.ssl.ApplicationProtocolNegotiationHandler
import io.netty.handler.ssl.SslContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.asFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.security.SecureRandom
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ThreadFactory
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.coroutines.suspendCoroutine
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.random.Random

private const val DEFAULT_INITIAL_MAX_CONCURRENT_STREAMS = 100
private const val DEFAULT_INBOUND_HIGH_WATER_MARK = 16

internal data class ParsedEndpoint(
    val origin: String,
    val isSecure: Boolean,
    val hostname: String,
    val port: Int,
    val authority: String,
    val basePath: String,
)

/**
 * Multiplexed HTTP/2 SkirRPC client built on Netty and `kotlinx.coroutines`,
 * supporting all 4 RPC modes (unary, response-streaming, request-streaming,
 * and full-duplex bidirectional streaming), connection pooling, `dns:///` &
 * `dnss:///` client-side load balancing, `waitForReady`, HTTP/2 `PING`
 * keepalives, deadlines, unary retries, `gzip`/`deflate` compression,
 * TLS/mTLS, and interceptors.
 *
 * Compatible with HTTP/2 SkirRPC services ([RpcServer]).
 *
 * @param targets Static list of `http://` or `https://` endpoint URLs, or a
 *     single-element list containing a `dns:///host:port/path` (cleartext
 *     `h2c`) or `dnss:///host:port/path` (TLS `h2`) dynamic discovery URI.
 * @param defaultHeaders Default HTTP headers sent on every outgoing RPC.
 * @param headerProvider Optional suspending header provider (e.g. OAuth bearer
 *     token refresh) evaluated per outgoing RPC.
 * @param interceptors Client interceptors executed in registration order around
 *     every RPC.
 * @param requestCompression Request payload compression (`"gzip"`,
 *     `"deflate"`, `"identity"`, or `null`). Defaults to `"identity"`.
 * @param minCompressionBytes Minimum uncompressed payload size in bytes before
 *     compressing a request message. Defaults to `256`.
 * @param compressionCodecs Custom [CompressionCodec] implementations to
 *     register alongside built-in `gzip` and `deflate`.
 * @param defaultTimeout Default per-call timeout if not overridden in
 *     [CallOptions].
 * @param defaultWaitForReady When `true`, RPC calls made while the server is
 *     temporarily unreachable wait and retry connection establishment with
 *     backoff until connected, the call deadline expires, or the coroutine is
 *     cancelled. Defaults to `false` (fail fast with
 *     [RpcErrorCode.UNAVAILABLE]).
 * @param defaultRetryPolicy Default unary retry policy. Disabled unless
 *     configured.
 * @param loadBalancingPolicy Load-balancing policy when multiple endpoints (or
 *     `dns:///`) are configured. Defaults to [LoadBalancingPolicy.ROUND_ROBIN].
 * @param dnsRefreshInterval Periodic background re-resolution interval for
 *     `dns:///` and `dnss:///` targets. Defaults to 30 seconds
 *     (`Duration.ZERO` disables periodic refresh).
 * @param dnsResolver Optional custom DNS / service-discovery resolver function
 *     for `dns:///` and `dnss:///` targets.
 * @param keepaliveInterval Interval between HTTP/2 `PING` keepalive frames on
 *     idle/active sessions. Disabled when `null`.
 * @param keepaliveTimeout Timeout waiting for an HTTP/2 `PING` ACK before
 *     closing a dead session. Defaults to 10 seconds.
 * @param tls TLS / mTLS options when connecting to `https://` or `dnss:///`
 *     endpoints.
 * @param unrecognizedValues Whether to retain unrecognized schema
 *     fields/variants in responses. Defaults to
 *     [UnrecognizedValuesPolicy.KEEP].
 * @param maxReceiveMessageBytes Maximum inbound uncompressed response message
 *     size in bytes. Defaults to 4 MiB.
 * @param maxSendMessageBytes Maximum outbound uncompressed request message size
 *     in bytes. Defaults to 4 MiB.
 * @param maxConnectionsPerEndpoint Maximum HTTP/2 sessions opened to a single
 *     endpoint when active streams reach the server's
 *     `SETTINGS_MAX_CONCURRENT_STREAMS` limit. Defaults to `4`.
 */
class StreamingRpcClient(
    targets: List<String>,
    private val defaultHeaders: Headers = Headers(),
    private val headerProvider: (suspend (AnyMethod<*, *>) -> Headers)? = null,
    interceptors: List<ClientInterceptor> = emptyList(),
    private val requestCompression: String? = null,
    private val minCompressionBytes: Int = DEFAULT_MIN_COMPRESSION_BYTES,
    compressionCodecs: List<CompressionCodec> = emptyList(),
    private val defaultTimeout: Duration? = null,
    private val defaultWaitForReady: Boolean = false,
    private val defaultRetryPolicy: RetryPolicy? = null,
    private val loadBalancingPolicy: LoadBalancingPolicy = LoadBalancingPolicy.ROUND_ROBIN,
    private val dnsRefreshInterval: Duration = Duration.ofSeconds(30),
    private val dnsResolver: (suspend (String) -> List<DnsRecord>)? = null,
    private val keepaliveInterval: Duration? = null,
    private val keepaliveTimeout: Duration = Duration.ofSeconds(10),
    private val tls: TlsClientOptions? = null,
    private val unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.KEEP,
    private val maxReceiveMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
    private val maxSendMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
    private val maxConnectionsPerEndpoint: Int = 4,
) {
    /** Single-endpoint convenience constructor for [StreamingRpcClient]. */
    constructor(
        url: String,
        defaultHeaders: Headers = Headers(),
        headerProvider: (suspend (AnyMethod<*, *>) -> Headers)? = null,
        interceptors: List<ClientInterceptor> = emptyList(),
        requestCompression: String? = null,
        minCompressionBytes: Int = DEFAULT_MIN_COMPRESSION_BYTES,
        compressionCodecs: List<CompressionCodec> = emptyList(),
        defaultTimeout: Duration? = null,
        defaultWaitForReady: Boolean = false,
        defaultRetryPolicy: RetryPolicy? = null,
        loadBalancingPolicy: LoadBalancingPolicy = LoadBalancingPolicy.ROUND_ROBIN,
        dnsRefreshInterval: Duration = Duration.ofSeconds(30),
        dnsResolver: (suspend (String) -> List<DnsRecord>)? = null,
        keepaliveInterval: Duration? = null,
        keepaliveTimeout: Duration = Duration.ofSeconds(10),
        tls: TlsClientOptions? = null,
        unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.KEEP,
        maxReceiveMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
        maxSendMessageBytes: Int = DEFAULT_MAX_MESSAGE_BYTES,
        maxConnectionsPerEndpoint: Int = 4,
    ) : this(
        targets = listOf(url),
        defaultHeaders = defaultHeaders,
        headerProvider = headerProvider,
        interceptors = interceptors,
        requestCompression = requestCompression,
        minCompressionBytes = minCompressionBytes,
        compressionCodecs = compressionCodecs,
        defaultTimeout = defaultTimeout,
        defaultWaitForReady = defaultWaitForReady,
        defaultRetryPolicy = defaultRetryPolicy,
        loadBalancingPolicy = loadBalancingPolicy,
        dnsRefreshInterval = dnsRefreshInterval,
        dnsResolver = dnsResolver,
        keepaliveInterval = keepaliveInterval,
        keepaliveTimeout = keepaliveTimeout,
        tls = tls,
        unrecognizedValues = unrecognizedValues,
        maxReceiveMessageBytes = maxReceiveMessageBytes,
        maxSendMessageBytes = maxSendMessageBytes,
        maxConnectionsPerEndpoint = maxConnectionsPerEndpoint,
    )

    private class EndpointSubchannel(val endpoint: ParsedEndpoint) {
        val lock = Any()
        val connections = ArrayList<H2ClientSession>()
        val pendingDials = ArrayList<CompletableDeferred<H2ClientSession>>()
        val slotWaiters = ArrayList<CompletableDeferred<Unit>>()

        @Volatile
        var knownMaxStreams: Int = DEFAULT_INITIAL_MAX_CONCURRENT_STREAMS

        @Volatile
        var evicted: Boolean = false
    }

    private data class AcquiredStreamSlot(
        val session: H2ClientSession,
        val endpoint: ParsedEndpoint,
        val release: () -> Unit,
    )

    private val interceptorList = CopyOnWriteArrayList<ClientInterceptor>(interceptors)
    internal val compressionRegistry = CompressionRegistry(compressionCodecs)
    private val sslContext: SslContext? by lazy { tls?.buildSslContext() }
    private val defaultSslContext: SslContext by lazy { TlsClientOptions().buildSslContext() }

    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())
    private val eventLoopGroup: NioEventLoopGroup =
        NioEventLoopGroup(
            0,
            object : ThreadFactory {
                private val counter = AtomicInteger(0)

                override fun newThread(r: Runnable): Thread =
                    Thread(r, "skir-rpc-client-${counter.incrementAndGet()}").apply { isDaemon = true }
            },
        )

    private val closed = AtomicBoolean(false)
    private val isDnsTarget: Boolean
    private val dnsTemplate: Pair<ParsedEndpoint, Boolean>?
    private val subchannelsByOrigin = ConcurrentHashMap<String, EndpointSubchannel>()

    @Volatile
    private var subchannels: List<EndpointSubchannel> = emptyList()
    private val dnsMutex = Mutex()
    private var dnsRefreshJob: Job? = null
    private val dnsDebounceScheduled = AtomicBoolean(false)
    private val rrCursor = AtomicInteger(0)

    init {
        require(targets.isNotEmpty()) { "StreamingRpcClient requires at least one endpoint URL" }
        if (targets.size == 1 && (targets[0].startsWith("dns://") || targets[0].startsWith("dnss://"))) {
            isDnsTarget = true
            dnsTemplate = parseDnsTarget(targets[0])
        } else {
            isDnsTarget = false
            dnsTemplate = null
            val list = ArrayList<EndpointSubchannel>()
            for (t in targets) {
                require(!t.startsWith("dns://") && !t.startsWith("dnss://")) {
                    "dns:// scheme cannot be mixed with static URL list"
                }
                val ep = parseEndpointUrl(t)
                val sc = subchannelsByOrigin.computeIfAbsent(ep.origin) { EndpointSubchannel(ep) }
                if (sc !in list) list.add(sc)
            }
            subchannels = list
        }
    }

    /** Number of currently open and healthy HTTP/2 sessions across all endpoints. */
    val activeSessionCount: Int
        get() =
            subchannelsByOrigin.values.sumOf { sc ->
                synchronized(sc.lock) { sc.connections.count { it.isHealthy } }
            }

    /** Appends a [ClientInterceptor] to this client. */
    fun use(interceptor: ClientInterceptor): StreamingRpcClient {
        interceptorList.add(interceptor)
        return this
    }

    /** Pre-establishes HTTP/2 session(s) to the configured endpoint(s). */
    suspend fun connect() {
        val entries = ensureSubchannels()
        if (entries.isEmpty()) return
        if (loadBalancingPolicy == LoadBalancingPolicy.PICK_FIRST) {
            acquireSlotOnSubchannel(entries[0], null).release()
        } else {
            for (sc in entries) {
                acquireSlotOnSubchannel(sc, null).release()
            }
        }
    }

    /** Triggers an immediate DNS re-resolution when configured with a `dns://` or `dnss://` target. */
    suspend fun refreshDns() {
        if (!isDnsTarget || closed.get()) return
        performDnsRefresh()
    }

    /** Closes all pooled HTTP/2 sessions, stops background DNS/keepalive tasks, and releases Netty threads. */
    suspend fun close() {
        if (!closed.compareAndSet(false, true)) return
        dnsRefreshJob?.cancel()
        dnsRefreshJob = null

        val allScs = ArrayList(subchannelsByOrigin.values)
        subchannelsByOrigin.clear()
        subchannels = emptyList()
        for (sc in allScs) {
            closeSubchannel(sc, destroyImmediately = true)
        }
        scope.cancel()
        eventLoopGroup.shutdownGracefully(0, 200, TimeUnit.MILLISECONDS)
    }

    /** Blocking convenience wrapper around [close]. */
    fun closeBlocking() = runBlocking { close() }

    /** Executes [block] with this client and guarantees [close] is called afterwards. */
    suspend fun <R> useAsync(block: suspend (StreamingRpcClient) -> R): R {
        return try {
            block(this)
        } finally {
            close()
        }
    }

    // =========================================================================
    // Built-in Health Helpers
    // =========================================================================

    /**
     * Invokes the built-in `skir.health.Check` unary RPC for [service]
     * (or `""` for the overall server).
     */
    suspend fun checkHealth(
        service: String = "",
        options: CallOptions = CallOptions.DEFAULT,
    ): ServingStatus {
        val raw = invokeRemote(HealthCheckMethod, service, options)
        return ServingStatus.fromWireName(raw)
    }

    /**
     * Subscribes to real-time health status changes for [service] (or `""` for
     * the overall server) via the built-in `skir.health.Watch` streaming RPC.
     */
    fun watchHealth(
        service: String = "",
        options: CallOptions = CallOptions.DEFAULT,
    ): ServerStreamingCall<ServingStatus> {
        val rawCall = invokeRemote(HealthWatchMethod, service, options)
        return ServerStreamingCall {
            val inner =
                rawCall.let { call ->
                    val hdrDef = CompletableDeferred<Headers>()
                    val trlDef = CompletableDeferred<Headers>()
                    scope.launch {
                        try {
                            hdrDef.complete(call.headers())
                        } catch (e: Throwable) {
                            hdrDef.completeExceptionally(e)
                        }
                    }
                    scope.launch {
                        try {
                            trlDef.complete(call.trailers())
                        } catch (e: Throwable) {
                            trlDef.completeExceptionally(e)
                        }
                    }
                    InterceptedClientStream(
                        responses = call.map { ServingStatus.fromWireName(it) },
                        headersDeferred = hdrDef,
                        trailersDeferred = trlDef,
                        cancelFn = { reason -> call.cancel(reason) },
                    )
                }
            inner
        }
    }

    // =========================================================================
    // RPC Invocation (`invokeRemote` & `openStream`)
    // =========================================================================

    /** Invokes a unary RPC (`Method<Req, Res>`). */
    suspend fun <Req, Res> invokeRemote(
        method: Method<Req, Res>,
        request: Req,
        options: CallOptions = CallOptions.DEFAULT,
    ): Res {
        return invokeUnaryWithRetry(method, request, options)
    }

    /** Invokes a response-streaming RPC (`ResponseStreamingMethod<Req, Res>`), returning a [ServerStreamingCall] [Flow]. */
    fun <Req, Res> invokeRemote(
        method: ResponseStreamingMethod<Req, Res>,
        request: Req,
        options: CallOptions = CallOptions.DEFAULT,
    ): ServerStreamingCall<Res> {
        return ServerStreamingCall {
            @Suppress("UNCHECKED_CAST")
            startPipeline(method as AnyMethod<Any?, Any?>, flowOf(request), options) as InterceptedClientStream<Res>
        }
    }

    /** Invokes a request-streaming RPC (`RequestStreamingMethod<Req, Res>`) from a [Flow] of requests. */
    suspend fun <Req, Res> invokeRemote(
        method: RequestStreamingMethod<Req, Res>,
        requests: Flow<Req>,
        options: CallOptions = CallOptions.DEFAULT,
    ): Res {
        @Suppress("UNCHECKED_CAST")
        val stream = startPipeline(method as AnyMethod<Any?, Any?>, requests, options) as InterceptedClientStream<Res>
        return collectSingleResponse(stream.responses, method.name)
    }

    /** Invokes a request-streaming RPC (`RequestStreamingMethod<Req, Res>`) from an [Iterable] of requests. */
    suspend fun <Req, Res> invokeRemote(
        method: RequestStreamingMethod<Req, Res>,
        requests: Iterable<Req>,
        options: CallOptions = CallOptions.DEFAULT,
    ): Res = invokeRemote(method, requests.asFlow(), options)

    /** Invokes a full-duplex bidirectional-streaming RPC (`BidiStreamingMethod<Req, Res>`) from a [Flow] of requests. */
    fun <Req, Res> invokeRemote(
        method: BidiStreamingMethod<Req, Res>,
        requests: Flow<Req>,
        options: CallOptions = CallOptions.DEFAULT,
    ): ServerStreamingCall<Res> {
        return ServerStreamingCall {
            @Suppress("UNCHECKED_CAST")
            startPipeline(method as AnyMethod<Any?, Any?>, requests, options) as InterceptedClientStream<Res>
        }
    }

    /** Invokes a full-duplex bidirectional-streaming RPC (`BidiStreamingMethod<Req, Res>`) from an [Iterable] of requests. */
    fun <Req, Res> invokeRemote(
        method: BidiStreamingMethod<Req, Res>,
        requests: Iterable<Req>,
        options: CallOptions = CallOptions.DEFAULT,
    ): ServerStreamingCall<Res> = invokeRemote(method, requests.asFlow(), options)

    /** Opens a push-based [ClientWritableCall] (`write(msg)`, `end()`, `response()`) for a request-streaming RPC. */
    fun <Req, Res> openStream(
        method: RequestStreamingMethod<Req, Res>,
        options: CallOptions = CallOptions.DEFAULT,
    ): ClientWritableCall<Req, Res> {
        val outboundQueue = AsyncPushQueue<Req>(highWaterMark = DEFAULT_INBOUND_HIGH_WATER_MARK)
        val localCancelJob = Job()

        @Suppress("UNCHECKED_CAST")
        val started =
            startPipeline(
                method as AnyMethod<Any?, Any?>,
                outboundQueue.asFlow(),
                options,
                externalCancelJob = localCancelJob,
            ) as InterceptedClientStream<Res>

        val headersDef = CompletableDeferred<Headers>()
        val trailersDef = CompletableDeferred<Headers>()
        val responseDef = CompletableDeferred<Res>()

        scope.launch {
            try {
                headersDef.complete(started.headers())
            } catch (e: Throwable) {
                headersDef.completeExceptionally(e)
            }
        }
        scope.launch {
            try {
                trailersDef.complete(started.trailers())
            } catch (e: Throwable) {
                trailersDef.completeExceptionally(e)
            }
        }
        scope.launch {
            try {
                val res = collectSingleResponse(started.responses, method.name)
                responseDef.complete(res)
            } catch (e: Throwable) {
                outboundQueue.abort(e)
                responseDef.completeExceptionally(e)
            }
        }

        return ClientWritableCall(
            writeFn = { msg -> outboundQueue.pushSuspending(msg, localCancelJob) },
            endFn = { outboundQueue.close() },
            responseDeferred = responseDef,
            headersDeferred = headersDef,
            trailersDeferred = trailersDef,
            cancelFn = { reason ->
                localCancelJob.complete()
                outboundQueue.abort(RpcException(RpcErrorCode.CANCELLED, reason ?: "Call cancelled"))
                started.cancel(reason)
            },
        )
    }

    /** Opens a push-based full-duplex [BidiDuplexCall] (`write(msg)`, `end()`, and `Flow` collection) for a bidi-streaming RPC. */
    fun <Req, Res> openStream(
        method: BidiStreamingMethod<Req, Res>,
        options: CallOptions = CallOptions.DEFAULT,
    ): BidiDuplexCall<Req, Res> {
        val outboundQueue = AsyncPushQueue<Req>(highWaterMark = DEFAULT_INBOUND_HIGH_WATER_MARK)
        val localCancelJob = Job()
        var startedStream: InterceptedClientStream<Res>? = null

        return BidiDuplexCall(
            writeFn = { msg -> outboundQueue.pushSuspending(msg, localCancelJob) },
            endFn = { outboundQueue.close() },
            startFn = {
                if (startedStream == null) {
                    @Suppress("UNCHECKED_CAST")
                    val raw =
                        startPipeline(
                            method as AnyMethod<Any?, Any?>,
                            outboundQueue.asFlow(),
                            options,
                            externalCancelJob = localCancelJob,
                        ) as InterceptedClientStream<Res>
                    val hdrDef = CompletableDeferred<Headers>()
                    val trlDef = CompletableDeferred<Headers>()
                    scope.launch {
                        try {
                            hdrDef.complete(raw.headers())
                        } catch (e: Throwable) {
                            hdrDef.completeExceptionally(e)
                        }
                    }
                    scope.launch {
                        try {
                            trlDef.complete(raw.trailers())
                        } catch (e: Throwable) {
                            trlDef.completeExceptionally(e)
                        }
                    }
                    startedStream =
                        InterceptedClientStream(
                            responses = raw.responses,
                            headersDeferred = hdrDef,
                            trailersDeferred = trlDef,
                            cancelFn = { reason ->
                                localCancelJob.complete()
                                outboundQueue.abort(RpcException(RpcErrorCode.CANCELLED, reason ?: "Call cancelled"))
                                raw.cancel(reason)
                            },
                        )
                }
                startedStream!!
            },
        )
    }

    private suspend fun <Req, Res> invokeUnaryWithRetry(
        method: Method<Req, Res>,
        request: Req,
        options: CallOptions,
    ): Res {
        val policy = if (options.disableRetry) null else (options.retry ?: defaultRetryPolicy)
        val maxAttempts = max(1, policy?.maxAttempts ?: 1)

        val fixedDeadlineEpochMs =
            resolveEffectiveDeadlineEpochMs(
                timeout = options.timeout,
                deadline = options.deadline,
                parentDeadlineEpochMs = options.parentContext?.deadlineEpochMs,
                defaultTimeout = defaultTimeout,
            )

        var attempt = 0
        while (true) {
            attempt++
            val attemptOpts =
                if (fixedDeadlineEpochMs != null) {
                    options.copy(
                        timeout = null,
                        deadline = java.time.Instant.ofEpochMilli(fixedDeadlineEpochMs),
                    )
                } else {
                    options
                }
            try {
                @Suppress("UNCHECKED_CAST")
                val stream =
                    startPipeline(
                        method as AnyMethod<Any?, Any?>,
                        flowOf(request),
                        attemptOpts,
                    ) as InterceptedClientStream<Res>
                return collectSingleResponse(stream.responses, method.name)
            } catch (err: Throwable) {
                val rpcErr =
                    err as? RpcException
                        ?: RpcException(RpcErrorCode.UNKNOWN, err.message ?: "unknown", cause = err)
                if (policy == null || attempt >= maxAttempts || rpcErr.code !in policy.retryableCodes) {
                    throw rpcErr
                }
                val initBackoff = policy.initialBackoff.toMillis().toDouble()
                val mult = policy.backoffMultiplier.pow((attempt - 1).toDouble())
                val baseMs = min(policy.maxBackoff.toMillis().toDouble(), initBackoff * mult)
                val jitterFactor = 1.0 + ((Random.nextDouble() * 2.0 - 1.0) * policy.jitterRatio)
                val sleepMs = max(1L, (baseMs * jitterFactor).toLong())
                if (fixedDeadlineEpochMs != null && System.currentTimeMillis() + sleepMs >= fixedDeadlineEpochMs) {
                    throw RpcException(
                        RpcErrorCode.DEADLINE_EXCEEDED,
                        "Deadline exceeded while retrying '${method.name}'",
                        cause = rpcErr,
                    )
                }
                delay(sleepMs)
            }
        }
    }

    // =========================================================================
    // Client Interceptor Pipeline & Transport Execution
    // =========================================================================

    private fun startPipeline(
        method: AnyMethod<Any?, Any?>,
        requests: Flow<Any?>,
        options: CallOptions,
        externalCancelJob: Job? = null,
    ): InterceptedClientStream<Any?> {
        if (closed.get()) {
            throw RpcException(RpcErrorCode.FAILED_PRECONDITION, "StreamingRpcClient is closed")
        }

        val deadlineEpochMs =
            resolveEffectiveDeadlineEpochMs(
                timeout = options.timeout,
                deadline = options.deadline,
                parentDeadlineEpochMs = options.parentContext?.deadlineEpochMs,
                defaultTimeout = defaultTimeout,
            )

        if (headerProvider == null) {
            val mergedHeaders = defaultHeaders.overriddenWith(options.headers)
            val initialCall =
                ClientInterceptCall(
                    method = method,
                    headers = mergedHeaders,
                    deadlineEpochMs = deadlineEpochMs,
                    options = options,
                )
            return executeClientCallPipeline(initialCall, requests, interceptorList) { call, reqs ->
                transportExecute(call, reqs, externalCancelJob)
            }
        }

        val headersDef = CompletableDeferred<Headers>()
        val trailersDef = CompletableDeferred<Headers>()
        val cancelFlag = AtomicBoolean(false)
        var cancelReason: String? = null
        val resolvedInner = AtomicReference<InterceptedClientStream<Any?>?>(null)

        val responses =
            flow {
                val dynHeaders = headerProvider.invoke(method)
                val mergedHeaders = defaultHeaders.overriddenWith(dynHeaders).overriddenWith(options.headers)
                val initialCall =
                    ClientInterceptCall(
                        method = method,
                        headers = mergedHeaders,
                        deadlineEpochMs = deadlineEpochMs,
                        options = options,
                    )
                val inner =
                    executeClientCallPipeline(initialCall, requests, interceptorList) { call, reqs ->
                        transportExecute(call, reqs, externalCancelJob)
                    }
                resolvedInner.set(inner)
                if (cancelFlag.get()) {
                    inner.cancel(cancelReason)
                }
                scope.launch {
                    try {
                        headersDef.complete(inner.headers())
                    } catch (e: Throwable) {
                        headersDef.completeExceptionally(e)
                    }
                }
                scope.launch {
                    try {
                        trailersDef.complete(inner.trailers())
                    } catch (e: Throwable) {
                        trailersDef.completeExceptionally(e)
                    }
                }
                inner.responses.collect { emit(it) }
            }

        return InterceptedClientStream(
            responses = responses,
            headersDeferred = headersDef,
            trailersDeferred = trailersDef,
            cancelFn = { reason ->
                cancelReason = reason
                if (cancelFlag.compareAndSet(false, true)) {
                    resolvedInner.get()?.cancel(reason)
                }
            },
        )
    }

    private fun transportExecute(
        call: ClientInterceptCall,
        requests: Flow<Any?>,
        externalCancelJob: Job?,
    ): InterceptedClientStream<Any?> {
        val headersDef = CompletableDeferred<Headers>()
        val trailersDef = CompletableDeferred<Headers>()
        val headersNotified = AtomicBoolean(false)
        val trailersNotified = AtomicBoolean(false)
        val localCancelJob = Job(externalCancelJob)
        val abortReasonRef = AtomicReference<RpcException?>(null)
        val activeStreamHandlerRef = AtomicReference<H2ClientStreamHandler?>(null)

        val responseQueue =
            AsyncPushQueue<Any?>(
                highWaterMark = DEFAULT_INBOUND_HIGH_WATER_MARK,
                onPause = { activeStreamHandlerRef.get()?.pauseReading() },
                onResume = { activeStreamHandlerRef.get()?.resumeReading() },
            )

        fun settleHeaders(h: Headers) {
            if (headersNotified.compareAndSet(false, true)) {
                headersDef.complete(h)
                try {
                    call.options.onHeaders?.invoke(h)
                } catch (_: Throwable) {
                }
            }
        }

        fun settleTrailers(t: Headers) {
            if (trailersNotified.compareAndSet(false, true)) {
                trailersDef.complete(t)
                try {
                    call.options.onTrailers?.invoke(t)
                } catch (_: Throwable) {
                }
            }
        }

        fun settleFailure(err: Throwable) {
            val rpcErr =
                err as? RpcException
                    ?: RpcException(RpcErrorCode.UNKNOWN, err.message ?: "unknown", cause = err)
            if (!headersDef.isCompleted) {
                headersDef.complete(Headers())
            }
            if (!trailersDef.isCompleted) {
                trailersDef.complete(rpcErr.headers)
            }
            responseQueue.abort(rpcErr)
        }

        fun triggerCancel(reasonErr: RpcException) {
            abortReasonRef.compareAndSet(null, reasonErr)
            localCancelJob.complete()
            activeStreamHandlerRef.get()?.resetStream()
            settleFailure(abortReasonRef.get()!!)
        }

        call.options.parentContext?.let { parentCtx ->
            if (parentCtx.isCancelled) {
                triggerCancel(RpcException(RpcErrorCode.CANCELLED, "Parent RPC context cancelled"))
                return InterceptedClientStream(
                    responses = responseQueue.asFlow(),
                    headersDeferred = headersDef,
                    trailersDeferred = trailersDef,
                    cancelFn = {},
                )
            }
            parentCtx.addCancelCallback {
                triggerCancel(RpcException(RpcErrorCode.CANCELLED, "Parent RPC context cancelled"))
            }
        }

        val deadlineEpochMs = call.deadlineEpochMs
        var deadlineJob: Job? = null
        if (deadlineEpochMs != null) {
            val remMs = deadlineEpochMs - System.currentTimeMillis()
            if (remMs <= 0L) {
                val dlErr =
                    RpcException(
                        RpcErrorCode.DEADLINE_EXCEEDED,
                        "Deadline expired before invoking '${call.method.name}'",
                    )
                settleFailure(dlErr)
                return InterceptedClientStream(
                    responses = responseQueue.asFlow(),
                    headersDeferred = headersDef,
                    trailersDeferred = trailersDef,
                    cancelFn = {},
                )
            }
            deadlineJob =
                scope.launch {
                    delay(remMs)
                    triggerCancel(
                        RpcException(
                            RpcErrorCode.DEADLINE_EXCEEDED,
                            "Deadline exceeded invoking '${call.method.name}' (${remMs}ms)",
                        ),
                    )
                }
        }

        val chosenCompression = call.options.requestCompression ?: requestCompression
        val outboundCodec = compressionRegistry.get(chosenCompression)
        if (outboundCodec == null) {
            deadlineJob?.cancel()
            settleFailure(
                RpcException(
                    RpcErrorCode.INVALID_ARGUMENT,
                    "Unknown compression codec '$chosenCompression'",
                ),
            )
            return InterceptedClientStream(
                responses = responseQueue.asFlow(),
                headersDeferred = headersDef,
                trailersDeferred = trailersDef,
                cancelFn = {},
            )
        }

        scope.launch {
            val waitForReady = call.options.waitForReady ?: defaultWaitForReady
            val acquired =
                try {
                    acquireStreamSlot(
                        waitForReady = waitForReady,
                        deadlineEpochMs = deadlineEpochMs,
                        cancelJob = localCancelJob,
                        abortReasonGetter = { abortReasonRef.get() },
                    )
                } catch (e: Throwable) {
                    deadlineJob?.cancel()
                    val fallbackErr =
                        RpcException(
                            RpcErrorCode.UNAVAILABLE,
                            "Failed to connect HTTP/2 session: ${e.message}",
                            cause = e,
                        )
                    settleFailure(e as? RpcException ?: fallbackErr)
                    return@launch
                }

            if (localCancelJob.isCompleted) {
                acquired.release()
                deadlineJob?.cancel()
                return@launch
            }

            val endpoint = acquired.endpoint
            val prefix = if (endpoint.basePath == "/") "" else endpoint.basePath
            val encodedName = URLEncoder.encode(call.method.name, StandardCharsets.UTF_8).replace("+", "%20")
            val reqPath = "$prefix/$encodedName:${call.method.number}"
            val scheme = if (endpoint.isSecure) "https" else "http"

            val h2Headers =
                DefaultHttp2Headers()
                    .method("POST")
                    .scheme(scheme)
                    .authority(endpoint.authority)
                    .path(reqPath)
                    .set("content-type", CONTENT_TYPE_SKIR)
                    .set("te", "trailers")
                    .set("skir-accept-encoding", compressionRegistry.acceptEncodingHeaderValue())

            if (outboundCodec.name != "identity") {
                h2Headers.set("skir-encoding", outboundCodec.name)
            }
            if (deadlineEpochMs != null) {
                val rem = max(1L, deadlineEpochMs - System.currentTimeMillis())
                h2Headers.set("skir-timeout", formatTimeoutHeader(rem))
            }
            for ((k, v) in headersToOutgoingPairs(call.headers)) {
                h2Headers.add(k, v)
            }

            @Suppress("UNCHECKED_CAST")
            val erasedMethod = call.method as AnyMethod<Any?, Any?>

            val streamHandler =
                H2ClientStreamHandler(
                    method = erasedMethod,
                    compressionRegistry = compressionRegistry,
                    maxReceiveMessageBytes = maxReceiveMessageBytes,
                    unrecognizedValues = unrecognizedValues,
                    responseQueue = responseQueue,
                    settleHeaders = ::settleHeaders,
                    settleTrailers = ::settleTrailers,
                    settleFailure = ::settleFailure,
                    onStreamClosed = {
                        deadlineJob?.cancel()
                        acquired.release()
                    },
                )

            val streamChannel =
                try {
                    acquired.session.openStreamChannel(streamHandler)
                } catch (e: Throwable) {
                    acquired.release()
                    deadlineJob?.cancel()
                    val fallbackErr =
                        RpcException(
                            RpcErrorCode.UNAVAILABLE,
                            "Failed to open HTTP/2 stream: ${e.message}",
                            cause = e,
                        )
                    settleFailure(e as? RpcException ?: fallbackErr)
                    return@launch
                }

            activeStreamHandlerRef.set(streamHandler)
            if (localCancelJob.isCompleted) {
                streamHandler.resetStream()
                return@launch
            }

            // Send initial HEADERS frame (endStream = false)
            streamHandler.sendInitialHeaders(streamChannel, h2Headers)

            // Pump outbound request frames
            try {
                requests.collect { reqMsg ->
                    if (localCancelJob.isCompleted || streamHandler.isStreamClosed || trailersDef.isCompleted) {
                        throw CancellationException("Outbound stream stopped")
                    }
                    val rawBytes = serializeMessage(erasedMethod.requestSerializer, reqMsg)
                    val frame =
                        encodeEnvelopeFrame(
                            uncompressedPayload = rawBytes,
                            codec = outboundCodec,
                            minCompressionBytes = minCompressionBytes,
                            maxSendMessageBytes = maxSendMessageBytes,
                        )
                    streamHandler.sendDataFrame(frame, endStream = false)
                }
                if (!localCancelJob.isCompleted && !streamHandler.isStreamClosed) {
                    streamHandler.sendDataFrame(ByteArray(0), endStream = true)
                }
            } catch (_: CancellationException) {
            } catch (sendErr: Throwable) {
                if (!trailersDef.isCompleted && !localCancelJob.isCompleted) {
                    streamHandler.resetStream()
                    settleFailure(sendErr)
                }
            }
        }

        return InterceptedClientStream(
            responses =
                responseQueue.asFlow(onCollectorExit = {
                    if (!localCancelJob.isCompleted) {
                        triggerCancel(RpcException(RpcErrorCode.CANCELLED, "Consumer cancelled stream"))
                    }
                }),
            headersDeferred = headersDef,
            trailersDeferred = trailersDef,
            cancelFn = { reason ->
                triggerCancel(RpcException(RpcErrorCode.CANCELLED, reason ?: "Call cancelled"))
            },
        )
    }

    // =========================================================================
    // Subchannel Pool, DNS Resolution & Wait-For-Ready
    // =========================================================================

    private suspend fun ensureSubchannels(): List<EndpointSubchannel> {
        val current = subchannels
        if (current.isNotEmpty()) return current
        return performDnsRefresh()
    }

    private suspend fun performDnsRefresh(): List<EndpointSubchannel> {
        val tmplPair = dnsTemplate ?: return subchannels
        return dnsMutex.withLock {
            val (template, isHttps) = tmplPair
            val records =
                if (dnsResolver != null) {
                    dnsResolver.invoke(template.hostname)
                } else {
                    defaultDnsLookup(template.hostname, template.port)
                }

            if (records.isEmpty()) {
                if (subchannels.isNotEmpty()) return@withLock subchannels
                throw RpcException(
                    RpcErrorCode.UNAVAILABLE,
                    "DNS lookup returned no addresses for '${template.hostname}'",
                )
            }

            val scheme = if (isHttps) "https" else "http"
            val pathSuffix = if (template.basePath == "/") "" else template.basePath
            val nextOrigins = HashSet<String>()
            val nextList = ArrayList<EndpointSubchannel>()

            for (rec in records) {
                val hostLit = if (rec.isIpv6 && !rec.address.startsWith("[")) "[${rec.address}]" else rec.address
                val port = rec.port ?: template.port
                val ep = parseEndpointUrl("$scheme://$hostLit:$port$pathSuffix")
                if (!nextOrigins.add(ep.origin)) continue
                val sc = subchannelsByOrigin.computeIfAbsent(ep.origin) { EndpointSubchannel(ep) }
                nextList.add(sc)
            }

            for (origin in ArrayList(subchannelsByOrigin.keys)) {
                if (origin !in nextOrigins) {
                    subchannelsByOrigin.remove(origin)?.let { evicted ->
                        closeSubchannel(evicted, destroyImmediately = false)
                    }
                }
            }

            subchannels = nextList
            startDnsRefreshLoopIfNeeded()
            nextList
        }
    }

    private fun startDnsRefreshLoopIfNeeded() {
        if (!isDnsTarget || dnsRefreshJob != null || closed.get() || dnsRefreshInterval.toMillis() <= 0) return
        dnsRefreshJob =
            scope.launch {
                while (!closed.get()) {
                    delay(dnsRefreshInterval.toMillis())
                    if (!closed.get()) {
                        try {
                            performDnsRefresh()
                        } catch (_: Throwable) {
                        }
                    }
                }
            }
    }

    private fun scheduleDebouncedDnsRefresh() {
        if (!isDnsTarget || closed.get()) return
        if (!dnsDebounceScheduled.compareAndSet(false, true)) return
        scope.launch {
            delay(200)
            dnsDebounceScheduled.set(false)
            if (!closed.get()) {
                try {
                    performDnsRefresh()
                } catch (_: Throwable) {
                }
            }
        }
    }

    private suspend fun closeSubchannel(
        sc: EndpointSubchannel,
        destroyImmediately: Boolean,
    ) {
        val sessions: List<H2ClientSession>
        val waiters: List<CompletableDeferred<Unit>>
        synchronized(sc.lock) {
            sc.evicted = true
            sessions = ArrayList(sc.connections)
            sc.connections.clear()
            waiters = ArrayList(sc.slotWaiters)
            sc.slotWaiters.clear()
        }
        for (w in waiters) w.complete(Unit)
        for (s in sessions) {
            if (destroyImmediately) {
                s.close(force = true)
            } else {
                s.markDraining()
            }
        }
    }

    private suspend fun acquireStreamSlot(
        waitForReady: Boolean,
        deadlineEpochMs: Long?,
        cancelJob: Job,
        abortReasonGetter: () -> RpcException?,
    ): AcquiredStreamSlot {
        var backoffMs = 25L
        val maxBackoffMs = 250L

        while (true) {
            if (closed.get()) {
                throw RpcException(RpcErrorCode.FAILED_PRECONDITION, "StreamingRpcClient is closed")
            }
            if (cancelJob.isCompleted) {
                throw abortReasonGetter() ?: RpcException(RpcErrorCode.CANCELLED, "Call cancelled")
            }

            try {
                return pickSlotAcrossSubchannels(cancelJob)
            } catch (err: Throwable) {
                if (!waitForReady || closed.get() || cancelJob.isCompleted) {
                    throw err
                }
                val nowMs = System.currentTimeMillis()
                if (deadlineEpochMs != null && nowMs >= deadlineEpochMs) {
                    throw RpcException(
                        RpcErrorCode.DEADLINE_EXCEEDED,
                        "Deadline exceeded while waiting for channel to become ready",
                        cause = err,
                    )
                }
                val sleepMs =
                    if (deadlineEpochMs != null) {
                        min(backoffMs, max(1L, deadlineEpochMs - nowMs))
                    } else {
                        backoffMs
                    }
                val sleepJob = scope.launch { delay(sleepMs) }
                select<Unit> {
                    sleepJob.onJoin { }
                    cancelJob.onJoin {
                        sleepJob.cancel()
                        throw abortReasonGetter() ?: RpcException(RpcErrorCode.CANCELLED, "Call cancelled")
                    }
                }
                backoffMs = min(maxBackoffMs, (backoffMs * 1.6).toLong())
                if (isDnsTarget) {
                    try {
                        performDnsRefresh()
                    } catch (_: Throwable) {
                    }
                }
            }
        }
    }

    private suspend fun pickSlotAcrossSubchannels(cancelJob: Job?): AcquiredStreamSlot {
        val entries = ensureSubchannels()
        val n = entries.size
        if (n == 0) throw RpcException(RpcErrorCode.UNAVAILABLE, "No endpoints available")
        if (n == 1) return acquireSlotOnSubchannel(entries[0], cancelJob)

        val startIdx =
            if (loadBalancingPolicy == LoadBalancingPolicy.ROUND_ROBIN) {
                (rrCursor.getAndIncrement() and Int.MAX_VALUE) % n
            } else {
                0
            }

        var lastErr: Throwable? = null
        for (offset in 0 until n) {
            val entry = entries[(startIdx + offset) % n]
            try {
                return acquireSlotOnSubchannel(entry, cancelJob)
            } catch (e: Throwable) {
                lastErr = e
            }
        }
        if (lastErr is RpcException) throw lastErr
        throw RpcException(
            RpcErrorCode.UNAVAILABLE,
            "All $n configured endpoints failed to connect: ${lastErr?.message}",
            cause = lastErr,
        )
    }

    private suspend fun acquireSlotOnSubchannel(
        sc: EndpointSubchannel,
        cancelJob: Job?,
    ): AcquiredStreamSlot {
        while (true) {
            if (closed.get() || sc.evicted) {
                throw RpcException(RpcErrorCode.UNAVAILABLE, "Endpoint '${sc.endpoint.origin}' is closed")
            }
            if (cancelJob != null && cancelJob.isCompleted) {
                throw RpcException(RpcErrorCode.CANCELLED, "Call cancelled")
            }

            var chosen: H2ClientSession? = null
            var dialToAwait: CompletableDeferred<H2ClientSession>? = null
            var shouldStartDial = false
            var slotWaiter: CompletableDeferred<Unit>? = null

            synchronized(sc.lock) {
                sc.connections.removeAll { !it.isHealthy }
                val candidate =
                    sc.connections
                        .filter { it.isHealthy && it.inFlightStreams < it.remoteMaxStreams }
                        .minByOrNull { it.inFlightStreams }

                if (candidate != null) {
                    candidate.inFlightStreams++
                    chosen = candidate
                } else {
                    val totalPotential =
                        sc.connections.sumOf { max(0, it.remoteMaxStreams - it.inFlightStreams) } +
                            (sc.pendingDials.size * sc.knownMaxStreams)
                    if (totalPotential > 0 && sc.pendingDials.isNotEmpty()) {
                        dialToAwait = sc.pendingDials.first()
                    } else if (sc.connections.size + sc.pendingDials.size < maxConnectionsPerEndpoint) {
                        val newDial = CompletableDeferred<H2ClientSession>()
                        sc.pendingDials.add(newDial)
                        dialToAwait = newDial
                        shouldStartDial = true
                    } else {
                        val w = CompletableDeferred<Unit>()
                        sc.slotWaiters.add(w)
                        slotWaiter = w
                    }
                }
            }

            if (chosen != null) {
                val session = chosen!!
                val released = AtomicBoolean(false)
                return AcquiredStreamSlot(
                    session = session,
                    endpoint = sc.endpoint,
                    release = {
                        if (released.compareAndSet(false, true)) {
                            val waiters: List<CompletableDeferred<Unit>>
                            synchronized(sc.lock) {
                                session.inFlightStreams = max(0, session.inFlightStreams - 1)
                                waiters = ArrayList(sc.slotWaiters)
                                sc.slotWaiters.clear()
                            }
                            for (w in waiters) w.complete(Unit)
                        }
                    },
                )
            }

            if (shouldStartDial) {
                dialSessionOnSubchannel(sc, dialToAwait!!)
                continue
            }

            if (dialToAwait != null) {
                if (cancelJob == null) {
                    dialToAwait!!.await()
                } else {
                    select<Unit> {
                        dialToAwait!!.onAwait { }
                        cancelJob.onJoin { throw RpcException(RpcErrorCode.CANCELLED, "Call cancelled") }
                    }
                }
                continue
            }

            if (slotWaiter != null) {
                if (cancelJob == null) {
                    slotWaiter!!.await()
                } else {
                    select<Unit> {
                        slotWaiter!!.onAwait { }
                        cancelJob.onJoin { throw RpcException(RpcErrorCode.CANCELLED, "Call cancelled") }
                    }
                }
            }
        }
    }

    private suspend fun dialSessionOnSubchannel(
        sc: EndpointSubchannel,
        dialDeferred: CompletableDeferred<H2ClientSession>,
    ) {
        val onDead: () -> Unit = {
            val waiters: List<CompletableDeferred<Unit>>
            synchronized(sc.lock) {
                sc.connections.removeAll { !it.isHealthy }
                waiters = ArrayList(sc.slotWaiters)
                sc.slotWaiters.clear()
            }
            for (w in waiters) w.complete(Unit)
            if (!sc.evicted) {
                scheduleDebouncedDnsRefresh()
            }
        }

        try {
            val ctxForTls =
                if (sc.endpoint.isSecure) {
                    sslContext ?: defaultSslContext
                } else {
                    null
                }
            val sniHost =
                if (sc.endpoint.isSecure) {
                    tls?.serverNameOverride ?: sc.endpoint.hostname
                } else {
                    null
                }

            val session =
                H2ClientSession(
                    endpoint = sc.endpoint,
                    eventLoopGroup = eventLoopGroup,
                    scope = scope,
                    sslContext = ctxForTls,
                    sniHostname = sniHost,
                    initialMaxStreams = sc.knownMaxStreams,
                    keepaliveInterval = keepaliveInterval,
                    keepaliveTimeout = keepaliveTimeout,
                    onDead = onDead,
                )
            session.connect()

            val waiters: List<CompletableDeferred<Unit>>
            val rejected: Boolean
            synchronized(sc.lock) {
                sc.pendingDials.remove(dialDeferred)
                if (closed.get() || sc.evicted) {
                    rejected = true
                } else {
                    rejected = false
                    sc.knownMaxStreams = session.remoteMaxStreams
                    sc.connections.add(session)
                }
                waiters = ArrayList(sc.slotWaiters)
                sc.slotWaiters.clear()
            }
            for (w in waiters) w.complete(Unit)

            if (rejected) {
                session.close(force = true)
                val err = RpcException(RpcErrorCode.CANCELLED, "Subchannel closed while dialing")
                dialDeferred.completeExceptionally(err)
                throw err
            }
            dialDeferred.complete(session)
        } catch (e: Throwable) {
            val waiters: List<CompletableDeferred<Unit>>
            synchronized(sc.lock) {
                sc.pendingDials.remove(dialDeferred)
                waiters = ArrayList(sc.slotWaiters)
                sc.slotWaiters.clear()
            }
            for (w in waiters) w.complete(Unit)

            val rpcErr =
                e as? RpcException
                    ?: RpcException(
                        RpcErrorCode.UNAVAILABLE,
                        "HTTP/2 connection error (${sc.endpoint.origin}): ${e.message}",
                        cause = e,
                    )
            if (!dialDeferred.isCompleted) {
                dialDeferred.completeExceptionally(rpcErr)
            }
            throw rpcErr
        }
    }

    companion object {
        private val secureRandom = SecureRandom()

        internal fun nextPingPayload(): Long = secureRandom.nextLong()

        private fun parseEndpointUrl(raw: String): ParsedEndpoint {
            val uri = URI(raw.trim())
            val scheme = uri.scheme?.lowercase()
            require(scheme == "http" || scheme == "https") {
                "Unsupported endpoint URL scheme '$scheme' in '$raw' (expected http:// or https://)"
            }
            require(uri.rawQuery == null && uri.rawFragment == null) {
                "Endpoint URL must not include query or fragment: '$raw'"
            }
            val host = uri.host ?: throw IllegalArgumentException("Endpoint URL missing host: '$raw'")
            val isSecure = scheme == "https"
            val port =
                if (uri.port > 0) {
                    uri.port
                } else if (isSecure) {
                    443
                } else {
                    80
                }
            val defaultPort = if (isSecure) 443 else 80
            val authority = if (port == defaultPort) host else "$host:$port"
            val rawPath = uri.rawPath?.ifEmpty { "/" } ?: "/"
            val basePath = if (rawPath == "/") "/" else rawPath.trimEnd('/').ifEmpty { "/" }
            val origin = "$scheme://$host:$port"
            return ParsedEndpoint(
                origin = origin,
                isSecure = isSecure,
                hostname = host.removeSurrounding("[", "]"),
                port = port,
                authority = authority,
                basePath = basePath,
            )
        }

        private fun parseDnsTarget(raw: String): Pair<ParsedEndpoint, Boolean> {
            val isHttps = raw.startsWith("dnss://")
            val stripped =
                if (isHttps) {
                    raw.removePrefix("dnss://")
                } else {
                    raw.removePrefix("dns://")
                }
            val slashIdx = stripped.indexOf('/')
            require(slashIdx >= 0 && slashIdx + 1 < stripped.length) {
                "Invalid dns:// target '$raw' (expected dns://[authority]/host[:port][/basePath])"
            }
            val targetRemainder = stripped.substring(slashIdx + 1)
            val syntheticUrl = (if (isHttps) "https://" else "http://") + targetRemainder
            return parseEndpointUrl(syntheticUrl) to isHttps
        }

        private suspend fun defaultDnsLookup(
            hostname: String,
            port: Int,
        ): List<DnsRecord> =
            withContext(Dispatchers.IO) {
                InetAddress.getAllByName(hostname).map { addr ->
                    DnsRecord(
                        address = addr.hostAddress,
                        port = port,
                        isIpv6 = addr is Inet6Address,
                    )
                }
            }
    }
}

// =============================================================================
// Netty HTTP/2 Client Session & Per-Stream Handler
// =============================================================================

private class H2ClientSession(
    private val endpoint: ParsedEndpoint,
    private val eventLoopGroup: NioEventLoopGroup,
    private val scope: CoroutineScope,
    private val sslContext: SslContext?,
    private val sniHostname: String?,
    initialMaxStreams: Int,
    private val keepaliveInterval: Duration?,
    private val keepaliveTimeout: Duration,
    private val onDead: () -> Unit,
) {
    @Volatile
    var remoteMaxStreams: Int = initialMaxStreams
    var inFlightStreams: Int = 0

    private var parentChannel: Channel? = null
    private val activeStreams = ConcurrentHashMap.newKeySet<H2ClientStreamHandler>()
    private val pingWaiters = ConcurrentHashMap<Long, CompletableDeferred<Unit>>()
    private var keepaliveJob: Job? = null
    private val healthy = AtomicBoolean(false)
    private val draining = AtomicBoolean(false)
    private val closed = AtomicBoolean(false)

    val isHealthy: Boolean
        get() = healthy.get() && !draining.get() && !closed.get() && (parentChannel?.isActive == true)

    fun markDraining() {
        if (draining.compareAndSet(false, true)) {
            healthy.set(false)
            onDead()
            if (activeStreams.isEmpty()) {
                close(force = false)
            }
        }
    }

    suspend fun connect() {
        val handshakeReady = CompletableDeferred<Unit>()

        val bootstrap =
            Bootstrap()
                .group(eventLoopGroup)
                .channel(NioSocketChannel::class.java)
                .option(ChannelOption.TCP_NODELAY, true)
                .option(ChannelOption.SO_KEEPALIVE, true)
                .option(ChannelOption.CONNECT_TIMEOUT_MILLIS, 10_000)
                .handler(
                    object : ChannelInitializer<SocketChannel>() {
                        override fun initChannel(ch: SocketChannel) {
                            val p = ch.pipeline()
                            if (sslContext != null) {
                                val sslHandler =
                                    sslContext.newHandler(
                                        ch.alloc(),
                                        sniHostname ?: endpoint.hostname,
                                        endpoint.port,
                                    )
                                p.addLast("ssl", sslHandler)
                                p.addLast(
                                    "alpn",
                                    object : ApplicationProtocolNegotiationHandler("") {
                                        override fun configurePipeline(
                                            ctx: ChannelHandlerContext,
                                            protocol: String,
                                        ) {
                                            if (protocol.isNotEmpty() && protocol != ApplicationProtocolNames.HTTP_2) {
                                                handshakeReady.completeExceptionally(
                                                    RpcException(
                                                        RpcErrorCode.UNAVAILABLE,
                                                        "Server negotiated ALPN '$protocol' instead of HTTP/2 ('h2')",
                                                    ),
                                                )
                                                ctx.close()
                                                return
                                            }
                                            installClientH2Pipeline(ctx.pipeline())
                                            handshakeReady.complete(Unit)
                                        }

                                        override fun handshakeFailure(
                                            ctx: ChannelHandlerContext,
                                            cause: Throwable,
                                        ) {
                                            handshakeReady.completeExceptionally(
                                                RpcException(
                                                    RpcErrorCode.UNAVAILABLE,
                                                    "TLS handshake failed (${endpoint.origin}): ${cause.message}",
                                                    cause = cause,
                                                ),
                                            )
                                            ctx.close()
                                        }
                                    },
                                )
                            } else {
                                installClientH2Pipeline(p)
                            }
                        }
                    },
                )

        val ch =
            suspendCoroutine<Channel> { cont ->
                bootstrap.connect(InetSocketAddress(endpoint.hostname, endpoint.port)).addListener(
                    ChannelFutureListener { fut ->
                        if (fut.isSuccess) {
                            cont.resume(fut.channel())
                        } else {
                            cont.resumeWithException(fut.cause())
                        }
                    },
                )
            }

        parentChannel = ch
        if (sslContext != null) {
            try {
                handshakeReady.await()
            } catch (e: Throwable) {
                ch.close()
                throw e
            }
        }

        healthy.set(true)
        if (keepaliveInterval != null && keepaliveInterval.toMillis() > 0) {
            startKeepaliveLoop()
        }
    }

    private fun installClientH2Pipeline(pipeline: io.netty.channel.ChannelPipeline) {
        val frameCodec =
            Http2FrameCodecBuilder
                .forClient()
                .initialSettings(Http2Settings().initialWindowSize(1024 * 1024))
                .autoAckPingFrame(true)
                .autoAckSettingsFrame(true)
                .build()

        pipeline.addLast("h2FrameCodec", frameCodec)
        pipeline.addLast(
            "h2Multiplex",
            Http2MultiplexHandler(
                object : ChannelInboundHandlerAdapter() {
                    override fun channelActive(ctx: ChannelHandlerContext) {
                        // Server push is unused in SkirRPC; close any unsolicited server-pushed streams.
                        ctx.close()
                    }
                },
            ),
        )
        pipeline.addLast(
            "h2ConnectionEvents",
            object : ChannelInboundHandlerAdapter() {
                override fun channelRead(
                    ctx: ChannelHandlerContext,
                    msg: Any,
                ) {
                    when (msg) {
                        is Http2SettingsFrame -> {
                            val maxSt = msg.settings().maxConcurrentStreams()
                            if (maxSt != null && maxSt in 1L..0x7FFFFFFFL) {
                                remoteMaxStreams = maxSt.toInt()
                            }
                        }
                        is Http2PingFrame -> {
                            if (msg.ack()) {
                                pingWaiters.remove(msg.content())?.complete(Unit)
                            }
                        }
                        is Http2GoAwayFrame -> {
                            val lastStreamId = msg.lastStreamId()
                            msg.release()
                            markDraining()
                            for (st in ArrayList(activeStreams)) {
                                val sid = st.streamId
                                if (sid > 0 && sid > lastStreamId) {
                                    st.abortFromConnection(
                                        RpcException(
                                            RpcErrorCode.UNAVAILABLE,
                                            "HTTP/2 stream refused by server GOAWAY",
                                        ),
                                    )
                                }
                            }
                            return
                        }
                    }
                    super.channelRead(ctx, msg)
                }

                override fun userEventTriggered(
                    ctx: ChannelHandlerContext,
                    evt: Any,
                ) {
                    if (evt is Http2GoAwayFrame) {
                        val lastStreamId = evt.lastStreamId()
                        markDraining()
                        for (st in ArrayList(activeStreams)) {
                            val sid = st.streamId
                            if (sid > 0 && sid > lastStreamId) {
                                st.abortFromConnection(
                                    RpcException(
                                        RpcErrorCode.UNAVAILABLE,
                                        "HTTP/2 stream refused by server GOAWAY",
                                    ),
                                )
                            }
                        }
                    }
                    super.userEventTriggered(ctx, evt)
                }

                override fun channelInactive(ctx: ChannelHandlerContext) {
                    val wasHealthy = healthy.getAndSet(false)
                    closed.set(true)
                    keepaliveJob?.cancel()
                    if (wasHealthy) {
                        onDead()
                    }
                    for ((_, waiter) in pingWaiters) {
                        waiter.completeExceptionally(RpcException(RpcErrorCode.UNAVAILABLE, "Connection closed"))
                    }
                    pingWaiters.clear()
                    val closeErr =
                        RpcException(
                            RpcErrorCode.UNAVAILABLE,
                            "HTTP/2 connection closed by peer (${endpoint.origin})",
                        )
                    for (st in ArrayList(activeStreams)) {
                        st.abortFromConnection(closeErr)
                    }
                    super.channelInactive(ctx)
                }

                override fun exceptionCaught(
                    ctx: ChannelHandlerContext,
                    cause: Throwable,
                ) {
                    val err =
                        RpcException(
                            RpcErrorCode.UNAVAILABLE,
                            "HTTP/2 transport error (${endpoint.origin}): ${cause.message}",
                            cause = cause,
                        )
                    for (st in ArrayList(activeStreams)) {
                        st.abortFromConnection(err)
                    }
                    ctx.close()
                }
            },
        )
    }

    private fun startKeepaliveLoop() {
        val intervalMs = keepaliveInterval!!.toMillis()
        val timeoutMs = max(1L, keepaliveTimeout.toMillis())
        keepaliveJob =
            scope.launch {
                while (isHealthy) {
                    delay(intervalMs)
                    val ch = parentChannel
                    if (!isHealthy || ch == null || !ch.isActive) return@launch
                    val payload = StreamingRpcClient.nextPingPayload()
                    val ackDef = CompletableDeferred<Unit>()
                    pingWaiters[payload] = ackDef
                    try {
                        ch.eventLoop().execute {
                            if (ch.isActive) {
                                ch.writeAndFlush(DefaultHttp2PingFrame(payload, false))
                            }
                        }
                        withTimeout(timeoutMs) {
                            ackDef.await()
                        }
                    } catch (_: Throwable) {
                        pingWaiters.remove(payload)
                        healthy.set(false)
                        onDead()
                        close(force = true)
                        return@launch
                    }
                }
            }
    }

    suspend fun openStreamChannel(handler: H2ClientStreamHandler): Http2StreamChannel {
        val ch =
            parentChannel
                ?: throw RpcException(RpcErrorCode.UNAVAILABLE, "HTTP/2 session is not connected")
        if (!ch.isActive || closed.get()) {
            throw RpcException(RpcErrorCode.UNAVAILABLE, "HTTP/2 session is closed")
        }
        activeStreams.add(handler)
        handler.attachOnTerminate {
            activeStreams.remove(handler)
            if (draining.get() && activeStreams.isEmpty()) {
                close(force = false)
            }
        }
        return try {
            val streamCh =
                suspendCoroutine<Http2StreamChannel> { cont ->
                    Http2StreamChannelBootstrap(ch)
                        .handler(handler)
                        .open()
                        .addListener { fut ->
                            if (fut.isSuccess) {
                                cont.resume(fut.now as Http2StreamChannel)
                            } else {
                                cont.resumeWithException(fut.cause())
                            }
                        }
                }
            handler.bindChannel(streamCh)
            streamCh
        } catch (e: Throwable) {
            activeStreams.remove(handler)
            throw e
        }
    }

    fun close(force: Boolean) {
        if (!closed.compareAndSet(false, true)) return
        healthy.set(false)
        keepaliveJob?.cancel()
        keepaliveJob = null
        for ((_, waiter) in pingWaiters) {
            waiter.completeExceptionally(RpcException(RpcErrorCode.UNAVAILABLE, "Session closed"))
        }
        pingWaiters.clear()

        val ch = parentChannel ?: return
        if (force) {
            for (st in ArrayList(activeStreams)) {
                st.abortFromConnection(RpcException(RpcErrorCode.CANCELLED, "HTTP/2 session closed"))
            }
            ch.close()
        } else {
            ch.eventLoop().execute {
                if (ch.isActive) {
                    ch.writeAndFlush(DefaultHttp2GoAwayFrame(Http2Error.NO_ERROR))
                        .addListener(ChannelFutureListener.CLOSE)
                }
            }
        }
    }
}

private class H2ClientStreamHandler(
    private val method: AnyMethod<Any?, Any?>,
    private val compressionRegistry: CompressionRegistry,
    private val maxReceiveMessageBytes: Int,
    private val unrecognizedValues: UnrecognizedValuesPolicy,
    private val responseQueue: AsyncPushQueue<Any?>,
    private val settleHeaders: (Headers) -> Unit,
    private val settleTrailers: (Headers) -> Unit,
    private val settleFailure: (Throwable) -> Unit,
    private val onStreamClosed: () -> Unit,
) : SimpleChannelInboundHandler<Http2StreamFrame>() {
    @Volatile
    private var streamChannel: Http2StreamChannel? = null
    private val streamClosed = AtomicBoolean(false)
    private val closeNotified = AtomicBoolean(false)
    private var onTerminateSessionHook: (() -> Unit)? = null

    private val writableLock = Any()
    private var writableWaiter: CompletableDeferred<Unit>? = null

    private var receivedInitialHeaders = false
    private var httpStatus = 200
    private var initialPairs: List<Pair<String, String>> = emptyList()
    private var initialLookup: Map<String, String> = emptyMap()
    private var trailingPairs: List<Pair<String, String>>? = null
    private var trailingLookup: Map<String, String>? = null
    private var endEnvelope: EndStreamEnvelope? = null
    private var decoder = FrameDecoder(maxReceiveMessageBytes, IdentityCodec)

    val isStreamClosed: Boolean
        get() = streamClosed.get()

    val streamId: Int
        get() = streamChannel?.stream()?.id() ?: -1

    fun attachOnTerminate(hook: () -> Unit) {
        onTerminateSessionHook = hook
    }

    fun bindChannel(ch: Http2StreamChannel) {
        streamChannel = ch
    }

    private fun notifyClosedOnce() {
        streamClosed.set(true)
        releaseWritableWaiter()
        if (closeNotified.compareAndSet(false, true)) {
            try {
                onTerminateSessionHook?.invoke()
            } catch (_: Throwable) {
            }
            try {
                onStreamClosed()
            } catch (_: Throwable) {
            }
        }
    }

    fun sendInitialHeaders(
        ch: Http2StreamChannel,
        headers: Http2Headers,
    ) {
        ch.eventLoop().execute {
            if (!streamClosed.get() && ch.isActive) {
                ch.writeAndFlush(DefaultHttp2HeadersFrame(headers, false))
            }
        }
    }

    suspend fun sendDataFrame(
        payload: ByteArray,
        endStream: Boolean,
    ) {
        val ch = streamChannel ?: return
        if (streamClosed.get() || !ch.isActive) return
        if (payload.isNotEmpty()) {
            awaitWritable(ch)
        }
        if (streamClosed.get() || !ch.isActive) return
        suspendCoroutine<Unit> { cont ->
            ch.eventLoop().execute {
                if (streamClosed.get() || !ch.isActive) {
                    cont.resume(Unit)
                } else {
                    val buf = if (payload.isEmpty()) Unpooled.EMPTY_BUFFER else Unpooled.wrappedBuffer(payload)
                    ch.writeAndFlush(DefaultHttp2DataFrame(buf, endStream)).addListener { fut ->
                        if (fut.isSuccess || streamClosed.get()) {
                            cont.resume(Unit)
                        } else {
                            cont.resumeWithException(fut.cause())
                        }
                    }
                }
            }
        }
    }

    fun resetStream(error: Http2Error = Http2Error.CANCEL) {
        if (streamClosed.getAndSet(true)) return
        val ch = streamChannel
        if (ch != null && ch.isActive) {
            ch.eventLoop().execute {
                if (ch.isActive) {
                    ch.writeAndFlush(DefaultHttp2ResetFrame(error))
                }
            }
        }
        notifyClosedOnce()
    }

    fun abortFromConnection(err: RpcException) {
        if (!streamClosed.getAndSet(true)) {
            settleFailure(err)
            notifyClosedOnce()
        }
    }

    fun pauseReading() {
        streamChannel?.let { ch ->
            ch.eventLoop().execute {
                ch.config().isAutoRead = false
            }
        }
    }

    fun resumeReading() {
        streamChannel?.let { ch ->
            ch.eventLoop().execute {
                if (!ch.config().isAutoRead) {
                    ch.config().isAutoRead = true
                    ch.read()
                }
            }
        }
    }

    override fun channelRead0(
        ctx: ChannelHandlerContext,
        msg: Http2StreamFrame,
    ) {
        if (streamClosed.get()) return
        try {
            when (msg) {
                is Http2HeadersFrame -> handleHeaders(msg)
                is Http2DataFrame -> handleData(msg)
                is Http2ResetFrame -> handleReset(msg)
            }
        } catch (e: Throwable) {
            resetStream(Http2Error.INTERNAL_ERROR)
            settleFailure(e)
        }
    }

    private fun handleHeaders(frame: Http2HeadersFrame) {
        val pairs = ArrayList<Pair<String, String>>()
        val lookup = LinkedHashMap<String, String>()
        for (entry in frame.headers()) {
            val k = entry.key.toString().lowercase()
            val v = entry.value.toString()
            pairs.add(k to v)
            if (!k.startsWith(":") && lookup.containsKey(k)) {
                lookup[k] = "${lookup[k]}, $v"
            } else {
                lookup[k] = v
            }
        }

        if (!receivedInitialHeaders) {
            receivedInitialHeaders = true
            initialPairs = pairs
            initialLookup = lookup
            httpStatus = lookup[":status"]?.toIntOrNull() ?: 200

            val respEnc = lookup["skir-encoding"]
            val inCodec = compressionRegistry.get(respEnc)
            if (inCodec == null) {
                resetStream(Http2Error.INTERNAL_ERROR)
                settleFailure(
                    RpcException(
                        RpcErrorCode.INTERNAL,
                        "Server responded with unsupported compression '$respEnc'",
                    ),
                )
                return
            }
            decoder = FrameDecoder(maxReceiveMessageBytes, inCodec)
            if ("skir-status" !in lookup && httpStatus == 200) {
                settleHeaders(headersFromIncomingPairs(initialPairs))
            }
        } else {
            trailingPairs = pairs
            trailingLookup = lookup
        }

        if (frame.isEndStream) {
            handleEndOfInbound()
        }
    }

    private fun handleData(frame: Http2DataFrame) {
        val buf = frame.content()
        val bytes = ByteArray(buf.readableBytes())
        buf.readBytes(bytes)

        if (httpStatus == 200 && bytes.isNotEmpty()) {
            val frames = decoder.push(bytes)
            for (f in frames) {
                when (f) {
                    is DecodedFrame.Message -> {
                        val decoded = deserializeMessage(method.responseSerializer, f.payload, unrecognizedValues)
                        responseQueue.push(decoded)
                    }
                    is DecodedFrame.EndStream -> {
                        endEnvelope = f.envelope
                        val errCode = f.envelope.errorCode
                        if (errCode != null) {
                            settleHeaders(headersFromIncomingPairs(initialPairs))
                            settleTrailers(f.envelope.trailers)
                            settleFailure(
                                RpcException(
                                    code = errCode,
                                    message = f.envelope.message ?: errCode.code,
                                    headers = f.envelope.trailers,
                                ).withPackedDetails(f.envelope.details),
                            )
                            notifyClosedOnce()
                            return
                        }
                    }
                }
            }
        }

        if (frame.isEndStream) {
            handleEndOfInbound()
        }
    }

    private fun handleEndOfInbound() {
        if (streamClosed.get()) return
        if (httpStatus == 200) {
            decoder.finish()
        }

        val env = endEnvelope
        if (env != null) {
            val finalTrailers =
                if (trailingPairs != null) {
                    headersFromIncomingPairs(trailingPairs!!).mergedWith(env.trailers)
                } else {
                    env.trailers
                }
            settleHeaders(headersFromIncomingPairs(initialPairs))
            settleTrailers(finalTrailers)
            val errCode = env.errorCode
            if (errCode != null) {
                settleFailure(
                    RpcException(
                        code = errCode,
                        message = env.message ?: errCode.code,
                        headers = finalTrailers,
                    ).withPackedDetails(env.details),
                )
            } else {
                responseQueue.close()
            }
            notifyClosedOnce()
            return
        }

        // Fallback for HTTP/2 Trailers-Only responses or proxy HTTP errors.
        val statusLookup = trailingLookup ?: initialLookup
        val statusPairs = trailingPairs ?: initialPairs
        val rawStatus = statusLookup["skir-status"]
        val parsedHdrs = headersFromIncomingPairs(statusPairs)

        settleHeaders(if (trailingPairs != null) headersFromIncomingPairs(initialPairs) else Headers())
        settleTrailers(parsedHdrs)

        if (rawStatus == null) {
            if (httpStatus != 200) {
                settleFailure(
                    RpcException(
                        RpcErrorCode.fromHttpStatus(httpStatus),
                        "HTTP status $httpStatus",
                        headers = parsedHdrs,
                    ),
                )
            } else {
                settleFailure(
                    RpcException(
                        RpcErrorCode.UNAVAILABLE,
                        "Stream closed before receiving SkirRPC end-of-stream frame",
                        headers = parsedHdrs,
                    ),
                )
            }
            notifyClosedOnce()
            return
        }

        val errCode = parseHeaderStatusErrorCode(rawStatus)
        if (errCode != null) {
            val rawMsg = statusLookup["skir-message"]
            val msg = if (!rawMsg.isNullOrEmpty()) decodeStatusMessage(rawMsg) else errCode.code
            val rawDetails = statusLookup["skir-error-details-bin"]
            val details = if (!rawDetails.isNullOrEmpty()) decodeErrorDetailsBase64(rawDetails) else emptyList()
            settleFailure(
                RpcException(
                    code = errCode,
                    message = msg,
                    headers = parsedHdrs,
                ).withPackedDetails(details),
            )
        } else {
            responseQueue.close()
        }
        notifyClosedOnce()
    }

    private fun handleReset(frame: Http2ResetFrame) {
        if (streamClosed.get()) return
        val code =
            when (frame.errorCode()) {
                Http2Error.CANCEL.code() -> RpcErrorCode.CANCELLED
                Http2Error.REFUSED_STREAM.code(), Http2Error.ENHANCE_YOUR_CALM.code() -> RpcErrorCode.UNAVAILABLE
                else -> RpcErrorCode.INTERNAL
            }
        settleFailure(RpcException(code, "Server reset HTTP/2 stream (error=${frame.errorCode()})"))
        notifyClosedOnce()
    }

    override fun channelWritabilityChanged(ctx: ChannelHandlerContext) {
        if (ctx.channel().isWritable) {
            releaseWritableWaiter()
        }
        super.channelWritabilityChanged(ctx)
    }

    override fun channelInactive(ctx: ChannelHandlerContext) {
        if (!streamClosed.get()) {
            settleFailure(RpcException(RpcErrorCode.UNAVAILABLE, "HTTP/2 stream closed unexpectedly"))
            notifyClosedOnce()
        }
        super.channelInactive(ctx)
    }

    override fun exceptionCaught(
        ctx: ChannelHandlerContext,
        cause: Throwable,
    ) {
        if (!streamClosed.get()) {
            settleFailure(
                RpcException(
                    RpcErrorCode.UNAVAILABLE,
                    "HTTP/2 stream exception: ${cause.message}",
                    cause = cause,
                ),
            )
            notifyClosedOnce()
        }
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
        while (!streamClosed.get() && ch.isActive && !ch.isWritable) {
            val waiter =
                synchronized(writableLock) {
                    if (streamClosed.get() || !ch.isActive || ch.isWritable) {
                        null
                    } else {
                        writableWaiter ?: CompletableDeferred<Unit>().also { writableWaiter = it }
                    }
                } ?: return
            waiter.await()
        }
    }
}
