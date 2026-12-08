package build.skir.rpc

import build.skir.service.AnyMethod
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.FlowCollector
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import java.security.cert.Certificate
import java.time.Duration
import java.time.Instant
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max

/**
 * Policy controlling automatic client retries on transient unary RPC failures.
 *
 * @property maxAttempts Maximum total attempts (including the initial attempt).
 *     Defaults to `3`.
 * @property initialBackoff Initial backoff delay before attempt #2. Defaults to
 *     `100ms`.
 * @property maxBackoff Maximum backoff cap between attempts. Defaults to `5s`.
 * @property backoffMultiplier Exponential backoff multiplier. Defaults to `2.0`.
 * @property jitterRatio Symmetric random jitter ratio applied to backoff
 *     delays (`0.2` adds +/-20% jitter). Defaults to `0.2`.
 * @property retryableCodes Error status codes eligible for automatic retry.
 *     Defaults to `setOf(RpcErrorCode.UNAVAILABLE)`.
 */
data class RetryPolicy(
    val maxAttempts: Int = 3,
    val initialBackoff: Duration = Duration.ofMillis(100),
    val maxBackoff: Duration = Duration.ofSeconds(5),
    val backoffMultiplier: Double = 2.0,
    val jitterRatio: Double = 0.2,
    val retryableCodes: Set<RpcErrorCode> = setOf(RpcErrorCode.UNAVAILABLE),
)

/** Client-side load-balancing policy across multiple endpoints or `dns:///` records. */
enum class LoadBalancingPolicy {
    /** Uses the first healthy endpoint and fails over on disconnect. */
    PICK_FIRST,

    /** Distributes RPCs across all resolved endpoints in round-robin order. */
    ROUND_ROBIN,
}

/**
 * Resolved endpoint record returned by a custom `dnsResolver` on
 * [StreamingRpcClient].
 *
 * @property address Resolved IPv4/IPv6 literal or hostname.
 * @property port Optional per-record port override (e.g. from SRV records).
 * @property isIpv6 Whether [address] is an IPv6 literal.
 */
data class DnsRecord(
    val address: String,
    val port: Int? = null,
    val isIpv6: Boolean = address.contains(":"),
)

/** Transport scheme for a bound [RpcServer] address. */
enum class ServerProtocol(val scheme: String) {
    /** Cleartext HTTP/2 (`h2c`) + HTTP/1.1. */
    HTTP("http"),

    /** TLS/mTLS HTTP/2 (`h2` ALPN) + HTTP/1.1. */
    HTTPS("https"),
}

/** Wire protocol over which an incoming RPC arrived at [RpcServer]. */
enum class CallProtocol(val wireName: String) {
    /** Framed SkirRPC (`application/skir`) over HTTP/2 or streaming HTTP/1.1. */
    FRAMED("framed"),

    /** Simple HTTP/1.1 unary SkirRPC (`POST`/`GET` JSON). */
    SIMPLE("simple"),
}

/**
 * Bound server address returned by [RpcServer.listen].
 *
 * @property host Bound IP address or hostname.
 * @property port Bound TCP port.
 * @property basePath Normalized URL path prefix where RPCs are mounted.
 * @property protocol Transport scheme ([ServerProtocol.HTTP] or [ServerProtocol.HTTPS]).
 * @property url Full base URL suitable for passing directly to
 *     `StreamingRpcClient(address.url)` or `SimpleRpcClient(address.url)`.
 */
data class BoundServerAddress(
    val host: String,
    val port: Int,
    val basePath: String,
    val protocol: ServerProtocol,
    val url: String,
)

/**
 * Server-side per-call context passed to every method handler and
 * [ServerInterceptor].
 *
 * @property method The RPC method descriptor being invoked.
 * @property requestHeaders Incoming HTTP request headers.
 * @property responseHeaders Mutable initial response headers. Populate before
 *     emitting/returning the first response message (or call
 *     [flushResponseHeaders] to send them immediately on streaming RPCs).
 * @property responseTrailers Mutable trailing response headers sent in the
 *     terminal End-Of-Stream envelope when the call finishes (both on success
 *     and when throwing an [RpcException]).
 * @property deadlineEpochMs Absolute deadline in Unix epoch milliseconds, or
 *     `null` if no timeout was set.
 * @property peer Remote peer address (`ip:port`).
 * @property authority Target `:authority` / `Host` header.
 * @property protocol Wire protocol over which this call arrived ([CallProtocol.FRAMED] or
 *     [CallProtocol.SIMPLE]).
 * @property tlsPeerCertificates Verified peer TLS certificate chain when
 *     running with TLS/mTLS, or `null`.
 */
class ServerCallContext<AuthMeta>(
    val method: AnyMethod<*, *>,
    val requestHeaders: Headers,
    val responseHeaders: Headers.Builder = Headers.builder(),
    val responseTrailers: Headers.Builder = Headers.builder(),
    val deadlineEpochMs: Long?,
    val peer: String,
    val authority: String,
    val protocol: CallProtocol,
    val tlsPeerCertificates: List<Certificate>? = null,
    authInitial: AuthMeta,
    private val flushHeadersFn: () -> Unit = {},
) {
    /** Custom authentication/application context produced by `authExtractor`. */
    var auth: AuthMeta = authInitial
        internal set

    internal val cancelJob = Job()
    private val cancelledFlag = AtomicBoolean(false)
    private val cancelCallbacks = CopyOnWriteArrayList<() -> Unit>()

    /** `true` once the client cancels/disconnects or the call deadline expires. */
    val isCancelled: Boolean
        get() = cancelledFlag.get()

    /** Explicitly flushes initial HTTP response headers before the first response message. */
    fun flushResponseHeaders() {
        flushHeadersFn()
    }

    /** Suspends until the client cancels/disconnects or the call deadline expires. */
    suspend fun awaitCancellation() {
        cancelJob.join()
    }

    /** Registers a callback invoked immediately if already cancelled, or when cancelled. */
    fun addCancelCallback(callback: () -> Unit) {
        if (cancelledFlag.get()) {
            callback()
        } else {
            cancelCallbacks.add(callback)
            if (cancelledFlag.get() && cancelCallbacks.remove(callback)) {
                callback()
            }
        }
    }

    internal fun triggerCancel() {
        if (cancelledFlag.compareAndSet(false, true)) {
            cancelJob.complete()
            val listeners = ArrayList(cancelCallbacks)
            cancelCallbacks.clear()
            for (cb in listeners) {
                try {
                    cb()
                } catch (_: Throwable) {
                }
            }
        }
    }

    /** Remaining duration before [deadlineEpochMs], or `null` if the call has no deadline. */
    fun remainingTime(): Duration? {
        val dl = deadlineEpochMs ?: return null
        return Duration.ofMillis(max(0L, dl - System.currentTimeMillis()))
    }
}

/**
 * Error context passed to [RpcServer]'s `errorLogger` and `canSendUnknownErrorMessage` callbacks.
 */
data class ServerErrorInfo<AuthMeta>(
    val error: Throwable,
    val method: AnyMethod<*, *>,
    val context: ServerCallContext<AuthMeta>,
)

/** Call descriptor passed into [ServerInterceptor]s. */
data class ServerInterceptCall<AuthMeta>(
    val context: ServerCallContext<AuthMeta>,
    val requests: Flow<Any?>,
)

/**
 * Unified server-side interceptor supporting all 4 RPC cardinalities (unary,
 * response-streaming, request-streaming, and bidirectional-streaming).
 */
fun interface ServerInterceptor {
    fun intercept(
        call: ServerInterceptCall<*>,
        next: (Flow<Any?>) -> Flow<Any?>,
    ): Flow<Any?>
}

/**
 * Push-based stream writer passed to [usingStreamWriter] callbacks.
 */
interface ServerStreamWriter<in Res> {
    /** Writes a response message to the outbound stream, suspending on backpressure. */
    suspend fun write(message: Res)

    /** Closes the outbound response stream early. */
    fun close()
}

/**
 * Adapts an imperative push-based callback (`writer.write(msg)`) into a
 * [Flow]-returning handler compatible with [RpcServer.addMethod] for
 * response-streaming and bidirectional-streaming methods.
 *
 * Useful when pushing messages from event-listener callbacks instead of a
 * `flow { emit(...) }` builder. When [handler] returns normally,
 * `writer.close()` is called automatically; if it throws, the stream aborts
 * with that error.
 *
 * ```kotlin
 * server.addMethod(
 *     WatchUsers,
 *     usingStreamWriter { req, writer, ctx ->
 *         writer.write(event)
 *     },
 * )
 * ```
 *
 * @param highWaterMark Outbound message buffer high-water mark before
 *     [ServerStreamWriter.write] applies backpressure. Defaults to `16`.
 * @param handler Suspending callback receiving `(input, writer, context)`.
 */
fun <TInput, Res, AuthMeta> usingStreamWriter(
    highWaterMark: Int = 16,
    handler: suspend (TInput, ServerStreamWriter<Res>, ServerCallContext<AuthMeta>) -> Unit,
): (TInput, ServerCallContext<AuthMeta>) -> Flow<Res> {
    val hwm = max(1, highWaterMark)
    return { input, ctx ->
        flow {
            val queue = AsyncPushQueue<Res>(highWaterMark = hwm)
            val writer =
                object : ServerStreamWriter<Res> {
                    override suspend fun write(message: Res) {
                        queue.pushSuspending(message, ctx.cancelJob)
                    }

                    override fun close() {
                        queue.close()
                    }
                }
            coroutineScope {
                val driverJob =
                    launch {
                        try {
                            handler(input, writer, ctx)
                            queue.close()
                        } catch (e: Throwable) {
                            queue.abort(e)
                        }
                    }
                try {
                    emitAll(queue.asFlow())
                } finally {
                    if (driverJob.isActive) {
                        driverJob.cancelAndJoin()
                    }
                }
            }
        }
    }
}

/**
 * Per-call options accepted by [StreamingRpcClient] invocations.
 *
 * @property headers Additional per-call HTTP headers overriding matching client
 *     default header keys.
 * @property timeout Relative timeout for this call.
 * @property deadline Absolute deadline ([Instant]) for this call.
 * @property parentContext Propagates remaining deadline budget and cooperative
 *     cancellation from an incoming server handler's [ServerCallContext] to a
 *     downstream outgoing RPC.
 * @property requestCompression Per-call request compression override
 *     (`"identity"`, `"gzip"`, `"deflate"`, etc.).
 * @property waitForReady Per-call `waitForReady` override.
 * @property retryPolicy Per-call unary [RetryPolicy] override.
 * @property disableRetry When `true`, disables unary retries for this call even
 *     if the client has a default retry policy.
 * @property onHeaders Callback invoked once initial response headers arrive.
 * @property onTrailers Callback invoked once trailing headers arrive at the end
 *     of the call.
 */
data class CallOptions(
    val headers: Headers? = null,
    val timeout: Duration? = null,
    val deadline: Instant? = null,
    val parentContext: ServerCallContext<*>? = null,
    val requestCompression: String? = null,
    val waitForReady: Boolean? = null,
    val retryPolicy: RetryPolicy? = null,
    val disableRetry: Boolean = false,
    val onHeaders: ((Headers) -> Unit)? = null,
    val onTrailers: ((Headers) -> Unit)? = null,
) {
    companion object {
        @JvmField
        val DEFAULT = CallOptions()
    }
}

/** Call descriptor passed into [ClientInterceptor]s. */
data class ClientInterceptCall(
    val method: AnyMethod<*, *>,
    val headers: Headers,
    val deadlineEpochMs: Long?,
    val options: CallOptions,
) {
    /** Returns a copy of this call with [name] set to [value] in [headers]. */
    fun withHeader(
        name: String,
        value: String,
    ): ClientInterceptCall = copy(headers = headers.withSet(name, value))

    /** Returns a copy of this call with [headers] replaced by [newHeaders]. */
    fun withHeaders(newHeaders: Headers): ClientInterceptCall = copy(headers = newHeaders)
}

/** Low-level duplex stream abstraction returned through the [ClientInterceptor] chain. */
class InterceptedClientStream<Res>(
    val responses: Flow<Res>,
    private val headersDeferred: CompletableDeferred<Headers>,
    private val trailersDeferred: CompletableDeferred<Headers>,
    private val cancelFn: (String?) -> Unit,
) {
    /** Awaits initial HTTP response headers from the server. */
    suspend fun headers(): Headers = headersDeferred.await()

    /** Awaits trailing metadata received at stream completion. */
    suspend fun trailers(): Headers = trailersDeferred.await()

    /** Cancels the in-flight RPC stream immediately. */
    fun cancel(reason: String? = null) = cancelFn(reason)
}

/**
 * Unified client-side interceptor wrapping unary, response-streaming,
 * request-streaming, and bidirectional-streaming RPCs.
 */
fun interface ClientInterceptor {
    fun intercept(
        call: ClientInterceptCall,
        requests: Flow<Any?>,
        next: (ClientInterceptCall, Flow<Any?>) -> InterceptedClientStream<Any?>,
    ): InterceptedClientStream<Any?>
}

/**
 * Async [Flow] handle returned by response-streaming and bidirectional-streaming RPCs.
 *
 * Exposes initial [headers], final [trailers], and explicit [cancel]. Exiting or cancelling
 * flow collection early (e.g. `take(1)`, `first()`, or coroutine cancellation) automatically
 * resets the underlying HTTP/2 stream!
 */
open class ServerStreamingCall<Res> internal constructor(
    private val startFn: () -> InterceptedClientStream<Res>,
) : Flow<Res> {
    private val lock = Any()
    private var started: InterceptedClientStream<Res>? = null
    private var cancelled = false
    private var cancelReason: String? = null

    protected fun ensureStarted(): InterceptedClientStream<Res> {
        var toCancelReason: String? = null
        val stream: InterceptedClientStream<Res>
        synchronized(lock) {
            if (started == null) {
                started = startFn()
                if (cancelled) {
                    toCancelReason = cancelReason
                }
            }
            stream = started!!
        }
        if (toCancelReason != null || (synchronized(lock) { cancelled })) {
            stream.cancel(synchronized(lock) { cancelReason })
        }
        return stream
    }

    /** Awaits initial HTTP response headers from the server. */
    suspend fun headers(): Headers = ensureStarted().headers()

    /** Awaits trailing metadata once the stream finishes. */
    suspend fun trailers(): Headers = ensureStarted().trailers()

    /** Cancels this streaming RPC (`RST_STREAM(CANCEL)`). */
    fun cancel(reason: String? = null) {
        val current =
            synchronized(lock) {
                cancelled = true
                cancelReason = reason
                started
            }
        current?.cancel(reason)
    }

    override suspend fun collect(collector: FlowCollector<Res>) {
        val inner = ensureStarted()
        var completedNormally = false
        try {
            inner.responses.collect(collector)
            completedNormally = true
        } finally {
            if (!completedNormally && synchronized(lock) { !cancelled }) {
                inner.cancel("Consumer exited flow collection early")
            }
        }
    }
}

/**
 * Returned by `client.openStream(requestStreamingMethod)` for imperative
 * push-based request streaming (`write` / `end` / `response()`).
 */
class ClientWritableCall<in Req, out Res> internal constructor(
    private val writeFn: suspend (Req) -> Unit,
    private val endFn: () -> Unit,
    private val responseDeferred: CompletableDeferred<Res>,
    private val headersDeferred: CompletableDeferred<Headers>,
    private val trailersDeferred: CompletableDeferred<Headers>,
    private val cancelFn: (String?) -> Unit,
) {
    /** Writes a request message to the outbound stream, suspending on backpressure. */
    suspend fun write(message: Req) = writeFn(message)

    /** Signals half-close (end of client requests) so the server can finish and respond. */
    fun end() = endFn()

    /** Awaits the server's unary response once the call completes. */
    suspend fun response(): Res = responseDeferred.await()

    /** Awaits initial HTTP response headers from the server. */
    suspend fun headers(): Headers = headersDeferred.await()

    /** Awaits response trailers received at stream completion. */
    suspend fun trailers(): Headers = trailersDeferred.await()

    /** Cancels the in-flight RPC stream immediately (`RST_STREAM(CANCEL)`). */
    fun cancel(reason: String? = null) = cancelFn(reason)
}

/**
 * Returned by `client.openStream(bidiStreamingMethod)` for full-duplex
 * bidirectional streaming: push requests via [write] / [end] while concurrently
 * reading responses by collecting this [Flow].
 */
class BidiDuplexCall<in Req, Res> internal constructor(
    private val writeFn: suspend (Req) -> Unit,
    private val endFn: () -> Unit,
    startFn: () -> InterceptedClientStream<Res>,
) : ServerStreamingCall<Res>(startFn) {
    /** Writes a request message to the outbound stream, suspending on backpressure. */
    suspend fun write(message: Req) {
        ensureStarted()
        writeFn(message)
    }

    /** Signals half-close (end of client requests) while continuing to read server responses. */
    fun end() {
        ensureStarted()
        endFn()
    }
}

internal fun executeClientCallPipeline(
    initialCall: ClientInterceptCall,
    requests: Flow<Any?>,
    interceptors: List<ClientInterceptor>,
    transport: (ClientInterceptCall, Flow<Any?>) -> InterceptedClientStream<Any?>,
): InterceptedClientStream<Any?> {
    fun dispatch(
        index: Int,
        call: ClientInterceptCall,
        reqs: Flow<Any?>,
    ): InterceptedClientStream<Any?> {
        if (index >= interceptors.size) {
            return transport(call, reqs)
        }
        return interceptors[index].intercept(call, reqs) { nextCall, nextReqs ->
            dispatch(index + 1, nextCall, nextReqs)
        }
    }
    return dispatch(0, initialCall, requests)
}

internal suspend fun <Res> collectSingleResponse(
    responses: Flow<Res>,
    methodName: String,
): Res {
    var gotValue = false
    var value: Any? = null
    responses.collect { item ->
        if (gotValue) {
            throw RpcException(
                RpcErrorCode.INTERNAL,
                "Unary/request-streaming call '$methodName' received more than one response message",
            )
        }
        value = item
        gotValue = true
    }
    if (!gotValue) {
        throw RpcException(
            RpcErrorCode.INTERNAL,
            "Unary/request-streaming call '$methodName' completed without a response message",
        )
    }
    @Suppress("UNCHECKED_CAST")
    return value as Res
}

internal fun newRpcScope(name: String): CoroutineScope = CoroutineScope(Dispatchers.Default + Job())
