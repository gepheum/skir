package build.skir.service

import kotlinx.coroutines.runBlocking
import java.net.http.HttpClient
import java.time.Duration

/**
 * Backwards-compatible subclass of [SimpleRpcClient], retained for existing
 * callers using `Map<String, List<String>>` header maps.
 *
 * Compatible with both HTTP/1.1 ([Service]) and HTTP/2 (`RpcServer` in
 * `build.skir:skir-rpc`) SkirRPC services.
 *
 * @deprecated Use [SimpleRpcClient] (or `StreamingRpcClient` in
 *     `build.skir:skir-rpc`) instead.
 */
@Deprecated("Use SimpleRpcClient instead.", ReplaceWith("SimpleRpcClient"))
class ServiceClient
    @JvmOverloads
    constructor(
        serviceUrl: String,
        defaultRequestHeaders: Map<String, List<String>> = emptyMap(),
        httpClient: HttpClient = HttpClient.newBuilder().build(),
    ) : SimpleRpcClient(
            serviceUrl = serviceUrl,
            defaultHeaders = Headers.fromMultiMap(defaultRequestHeaders),
            httpClient = httpClient,
        ) {
        /** Invokes the given method on the remote server with `Map<String, List<String>>` headers. */
        @JvmOverloads
        suspend fun <Request, Response> invokeRemote(
            method: Method<Request, Response>,
            request: Request,
            requestHeaders: Map<String, List<String>>,
            timeout: Duration = MAX_DURATION,
        ): Response =
            super.invokeRemote(
                method = method,
                request = request,
                headers = Headers.fromMultiMap(requestHeaders),
                httpMethod = HttpMethod.POST,
                timeout = if (timeout == MAX_DURATION) null else timeout,
                deadline = null,
                onHeaders = null,
            )

        /**
         * Blocking overload accepting `Map<String, List<String>>` headers, suitable for calling from Java.
         */
        @JvmOverloads
        fun <Request, Response> invokeRemoteBlocking(
            method: Method<Request, Response>,
            request: Request,
            requestHeaders: Map<String, List<String>>,
            timeout: Duration = MAX_DURATION,
        ): Response =
            runBlocking {
                invokeRemote(method, request, requestHeaders, timeout)
            }

        companion object {
            private val MAX_DURATION: Duration = Duration.ofNanos(Long.MAX_VALUE)
        }
    }
