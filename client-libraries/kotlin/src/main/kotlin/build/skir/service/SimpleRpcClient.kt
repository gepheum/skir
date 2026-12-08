package build.skir.service

import build.skir.UnrecognizedValuesPolicy
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import java.net.URI
import java.net.URLEncoder
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.net.http.HttpTimeoutException
import java.nio.charset.StandardCharsets
import java.time.Duration
import java.time.Instant
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min

/**
 * Simple HTTP/1.1 SkirRPC unary client built on the standard JDK [HttpClient].
 *
 * Compatible with both HTTP/1.1 ([Service]) and HTTP/2 (`RpcServer` in
 * `build.skir:skir-rpc`) SkirRPC services. For streaming RPCs, HTTP/2
 * multiplexing, `dns:///` load balancing, message compression, interceptors,
 * trailing headers, and typed [RpcException] details, use `StreamingRpcClient`
 * (in `build.skir:skir-rpc`).
 *
 * @param serviceUrl Base HTTP/HTTPS URL of the SkirRPC service endpoint (must
 *     not contain a query string or fragment).
 * @param defaultHeaders Default HTTP headers sent on every outgoing RPC.
 * @param headerProvider Optional suspending provider (e.g. OAuth bearer token
 *     refresh) evaluated per outgoing RPC; overrides matching keys in
 *     [defaultHeaders].
 * @param defaultTimeout Default per-call timeout if neither `timeout` nor
 *     `deadline` is passed to [invokeRemote].
 * @param unrecognizedValues Whether to retain unrecognized schema
 *     fields/variants in responses. Defaults to [UnrecognizedValuesPolicy.KEEP].
 * @param httpClient Custom JDK [HttpClient] instance to execute HTTP requests.
 */
open class SimpleRpcClient
    @JvmOverloads
    constructor(
        serviceUrl: String,
        private val defaultHeaders: Headers = Headers(),
        private val headerProvider: (suspend (Method<*, *>) -> Headers)? = null,
        private val defaultTimeout: Duration? = null,
        private val unrecognizedValues: UnrecognizedValuesPolicy = UnrecognizedValuesPolicy.KEEP,
        private val httpClient: HttpClient = HttpClient.newBuilder().build(),
    ) {
        /** HTTP request verb used by [SimpleRpcClient] (`POST` by default, or `GET` for cacheable query requests). */
        enum class HttpMethod {
            POST,
            GET,
        }

        private val serviceUri: URI = URI(serviceUrl)

        init {
            if (serviceUri.query != null || serviceUri.rawFragment != null) {
                throw IllegalArgumentException("Service URL must not contain a query string or fragment")
            }
            val scheme = serviceUri.scheme?.lowercase()
            if (scheme != "http" && scheme != "https") {
                throw IllegalArgumentException("Service URL must start with http:// or https://")
            }
            if (serviceUri.host.isNullOrEmpty()) {
                throw IllegalArgumentException("Service URL must include a hostname")
            }
        }

        /**
         * Asynchronously invokes [method] on the remote server over HTTP/1.1
         * ([HttpMethod.POST] by default, or [HttpMethod.GET] for cacheable
         * query-string requests).
         *
         * @param method Generated unary [Method] descriptor.
         * @param request Request payload to serialize and send.
         * @param headers Additional per-call HTTP headers overriding matching
         *     client default header keys.
         * @param httpMethod HTTP method ([HttpMethod.POST] by default).
         * @param timeout Relative timeout for this call.
         * @param deadline Absolute deadline ([Instant]) for this call.
         * @param onHeaders Optional callback invoked once HTTP response headers
         *     arrive.
         */
        @JvmOverloads
        suspend fun <Request, Response> invokeRemote(
            method: Method<Request, Response>,
            request: Request,
            headers: Headers? = null,
            httpMethod: HttpMethod = HttpMethod.POST,
            timeout: Duration? = null,
            deadline: Instant? = null,
            onHeaders: ((Headers) -> Unit)? = null,
        ): Response {
            val effectiveTimeout = resolveTimeout(method.name, timeout, deadline, defaultTimeout)
            val provided = headerProvider?.invoke(method)
            val mergedHeaders = defaultHeaders.overriddenWith(provided).overriddenWith(headers)

            val requestJson = method.requestSerializer.toJsonCode(request)
            val requestBody = "${method.name}:${method.number}::$requestJson"

            return withContext(Dispatchers.IO) {
                val reqBuilder = HttpRequest.newBuilder()

                for ((name, value) in mergedHeaders.entries()) {
                    if (!DISALLOWED_JDK_HEADERS.contains(name)) {
                        reqBuilder.header(name, value)
                    }
                }

                if (effectiveTimeout != null) {
                    reqBuilder.timeout(effectiveTimeout)
                    reqBuilder.header("skir-timeout", formatTimeoutHeader(effectiveTimeout.toMillis()))
                }

                when (httpMethod) {
                    HttpMethod.GET -> {
                        val encoded =
                            URLEncoder.encode(requestBody, StandardCharsets.UTF_8)
                                .replace("+", "%20")
                        val base = serviceUri.toString()
                        reqBuilder.uri(URI("$base?$encoded")).GET()
                    }
                    HttpMethod.POST -> {
                        reqBuilder
                            .uri(serviceUri)
                            .header("Content-Type", "text/plain; charset=utf-8")
                            .POST(HttpRequest.BodyPublishers.ofString(requestBody, StandardCharsets.UTF_8))
                    }
                }

                val httpResponse =
                    try {
                        httpClient.send(reqBuilder.build(), HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
                    } catch (e: HttpTimeoutException) {
                        throw RpcException(
                            RpcErrorCode.DEADLINE_EXCEEDED,
                            "RPC '${method.name}' timed out",
                            cause = e,
                        )
                    } catch (e: InterruptedException) {
                        Thread.currentThread().interrupt()
                        throw RpcException(
                            RpcErrorCode.CANCELLED,
                            "RPC '${method.name}' interrupted",
                            cause = e,
                        )
                    } catch (e: Exception) {
                        throw RpcException(
                            RpcErrorCode.UNAVAILABLE,
                            "Network error invoking '${method.name}': ${e.message}",
                            cause = e,
                        )
                    }

                val responseHeaders = Headers.fromMultiMap(httpResponse.headers().map())
                onHeaders?.invoke(responseHeaders)

                val status = httpResponse.statusCode()
                if (status in 200..299) {
                    try {
                        method.responseSerializer.fromJsonCode(httpResponse.body(), unrecognizedValues)
                    } catch (e: Exception) {
                        throw RpcException(
                            RpcErrorCode.INTERNAL,
                            "Failed to decode response for '${method.name}': ${e.message}",
                            headers = responseHeaders,
                            cause = e,
                        )
                    }
                } else {
                    val code = RpcErrorCode.fromHttpStatus(status)
                    val bodyText = httpResponse.body().trim()
                    val msg = bodyText.ifEmpty { "HTTP status $status" }
                    throw RpcException(code, msg, headers = responseHeaders)
                }
            }
        }

        /**
         * Blocking overload of [invokeRemote], suitable for calling from
         * non-coroutine code (e.g. Java).
         */
        @JvmOverloads
        fun <Request, Response> invokeRemoteBlocking(
            method: Method<Request, Response>,
            request: Request,
            headers: Headers? = null,
            httpMethod: HttpMethod = HttpMethod.POST,
            timeout: Duration? = null,
            deadline: Instant? = null,
            onHeaders: ((Headers) -> Unit)? = null,
        ): Response =
            runBlocking {
                invokeRemote(
                    method = method,
                    request = request,
                    headers = headers,
                    httpMethod = httpMethod,
                    timeout = timeout,
                    deadline = deadline,
                    onHeaders = onHeaders,
                )
            }

        companion object {
            private val DISALLOWED_JDK_HEADERS =
                setOf(
                    "connection",
                    "content-length",
                    "expect",
                    "host",
                    "upgrade",
                )

            private fun resolveTimeout(
                methodName: String,
                timeout: Duration?,
                deadline: Instant?,
                defaultTimeout: Duration?,
            ): Duration? {
                var minMillis: Long? = null
                if (deadline != null) {
                    val rem = Duration.between(Instant.now(), deadline).toMillis()
                    if (rem <= 0L) {
                        throw RpcException(
                            RpcErrorCode.DEADLINE_EXCEEDED,
                            "Deadline already expired before invoking '$methodName'",
                        )
                    }
                    minMillis = rem
                }
                val chosenTimeout = if (timeout == null && deadline == null) defaultTimeout else timeout
                if (chosenTimeout != null) {
                    val ms = chosenTimeout.toMillis()
                    if (ms <= 0L) {
                        throw RpcException(
                            RpcErrorCode.DEADLINE_EXCEEDED,
                            "Timeout already expired before invoking '$methodName'",
                        )
                    }
                    minMillis = if (minMillis == null) ms else min(minMillis, ms)
                }
                return minMillis?.let { Duration.ofMillis(max(1L, it)) }
            }

            internal fun formatTimeoutHeader(timeoutMs: Long): String {
                val clampedMs = max(1L, timeoutMs)
                if (clampedMs < 100_000_000L) {
                    return "${clampedMs}m"
                }
                val seconds = ceil(clampedMs / 1000.0).toLong()
                if (seconds < 100_000_000L) {
                    return "${seconds}S"
                }
                val minutes = ceil(seconds / 60.0).toLong()
                if (minutes < 100_000_000L) {
                    return "${minutes}M"
                }
                val hours = min(99_999_999L, ceil(minutes / 60.0).toLong())
                return "${hours}H"
            }
        }
    }
