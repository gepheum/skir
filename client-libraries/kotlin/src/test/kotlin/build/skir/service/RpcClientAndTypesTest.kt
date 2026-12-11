package build.skir.service

import build.skir.Serializers
import com.google.common.truth.Truth.assertThat
import com.sun.net.httpserver.HttpServer
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets
import java.time.Duration
import java.time.Instant

class RpcClientAndTypesTest {
    private val echoMethod =
        Method(
            name = "Echo",
            number = 100L,
            requestSerializer = Serializers.string,
            responseSerializer = Serializers.string,
            doc = "Unary echo",
        )

    private val failMethod =
        Method(
            name = "Fail",
            number = 101L,
            requestSerializer = Serializers.string,
            responseSerializer = Serializers.string,
            doc = "Throws RpcException",
        )

    @Test
    fun `streaming method descriptors expose exact requestStream and responseStream flags`() {
        val watch = ResponseStreamingMethod("Watch", 201L, Serializers.string, Serializers.int32, "watch doc")
        val upload = RequestStreamingMethod("Upload", 202L, Serializers.bytes, Serializers.int64, "upload doc")
        val chat = BidiStreamingMethod("Chat", 203L, Serializers.string, Serializers.string, "chat doc")

        val all: List<AnyMethod<*, *>> = listOf(echoMethod, watch, upload, chat)
        assertThat(all.map { it.requestStream to it.responseStream })
            .containsExactly(
                false to false,
                false to true,
                true to false,
                true to true,
            )
            .inOrder()
    }

    @Test
    fun `Headers is an immutable data class with builder, static factories, merge, and override`() {
        val h =
            Headers.builder()
                .append("X-Trace", "abc")
                .append("x-trace", "def")
                .set("Authorization", "Bearer t1")
                .build()

        assertThat(h.has("X-TRACE")).isTrue()
        assertThat("authorization" in h).isTrue()
        assertThat(h["x-trace"]).isEqualTo("abc, def")
        assertThat(h.getAll("X-Trace")).containsExactly("abc", "def").inOrder()
        assertThat(h).isEqualTo(
            Headers.of("x-trace" to "abc", "X-TRACE" to "def")
                .withSet("authorization", "Bearer t1"),
        )

        val overridden = h.overriddenWith(Headers.of("x-trace" to "xyz", "x-extra" to "1"))
        assertThat(overridden.getAll("x-trace")).containsExactly("xyz")
        assertThat(overridden["authorization"]).isEqualTo("Bearer t1")
        assertThat(overridden["x-extra"]).isEqualTo("1")
        // Original untouched
        assertThat(h.getAll("x-trace")).containsExactly("abc", "def").inOrder()

        val merged = h.mergedWith(Headers.of("x-trace" to "ghi"))
        assertThat(merged.getAll("x-trace")).containsExactly("abc", "def", "ghi").inOrder()

        val deleted = merged.without("X-TRACE")
        assertThat(deleted.has("x-trace")).isFalse()
        assertThat(merged.has("x-trace")).isTrue()
    }

    @Test
    fun `RpcException stores plain string detail and supports withDetail copy`() {
        val base = RpcException(RpcErrorCode.INVALID_ARGUMENT, "bad input")
        assertThat(base.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
        assertThat(base.code.code).isEqualTo("invalid_argument")
        assertThat(base.code.wireNumber).isEqualTo(3)
        assertThat(base.detail).isEqualTo("")

        val err = base.withDetail("{\"field\":\"user_id\"}")
        assertThat(err.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
        assertThat(err.message).isEqualTo("bad input")
        assertThat(err.detail).isEqualTo("{\"field\":\"user_id\"}")
        assertThat(base.detail).isEqualTo("")
    }

    @Test
    fun `Service maps RpcException to corresponding HTTP status without masking message`() =
        runBlocking {
            val svc =
                Service.Builder<Headers>()
                    .addMethod(echoMethod) { req, hdrs -> "${hdrs.get("x-caller") ?: "anon"}:$req" }
                    .addMethod(failMethod) { codeStr, _ ->
                        val code = RpcErrorCode.fromCode(codeStr) ?: RpcErrorCode.INTERNAL
                        throw RpcException(code, "failed with ${code.code}")
                    }
                    .build()

            val notFoundResp = svc.handleRequest("Fail:101::\"not_found\"", Headers())
            assertThat(notFoundResp.statusCode).isEqualTo(404)
            assertThat(notFoundResp.data).isEqualTo("failed with not_found")

            val unauthResp = svc.handleRequest("Fail:101::\"unauthenticated\"", Headers())
            assertThat(unauthResp.statusCode).isEqualTo(401)
            assertThat(unauthResp.data).isEqualTo("failed with unauthenticated")
        }

    @Test
    @Suppress("DEPRECATION")
    fun `SimpleRpcClient and ServiceClient support POST, headers, and RpcException over HTTP 1_1`() =
        runBlocking {
            val svc =
                Service.Builder<Headers>()
                    .addMethod(echoMethod) { req, hdrs ->
                        val caller = hdrs["x-caller"] ?: "anon"
                        val token = hdrs["x-token"] ?: "none"
                        "$caller/$token:$req"
                    }
                    .addMethod(failMethod) { _, _ ->
                        throw RpcException(RpcErrorCode.PERMISSION_DENIED, "no access")
                    }
                    .build()

            val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
            server.createContext("/myapi") { exchange ->
                val body = exchange.requestBody.use { String(it.readAllBytes(), StandardCharsets.UTF_8) }
                if (body.endsWith("\"DETAIL_HDR\"")) {
                    val bytes = "rate limited".toByteArray(StandardCharsets.UTF_8)
                    exchange.responseHeaders.set("Content-Type", "text/plain; charset=utf-8")
                    exchange.responseHeaders.set("skir-detail", "quota%20100%25%20%F0%9F%9A%80")
                    exchange.sendResponseHeaders(429, bytes.size.toLong())
                    exchange.responseBody.use { it.write(bytes) }
                    return@createContext
                }
                val reqHeaders = Headers.fromMultiMap(exchange.requestHeaders)
                val raw = runBlocking { svc.handleRequest(body, reqHeaders) }
                val bytes = raw.data.toByteArray(StandardCharsets.UTF_8)
                exchange.responseHeaders.set("Content-Type", raw.contentType)
                exchange.responseHeaders.set("X-Server-Tag", "jdk-http")
                exchange.sendResponseHeaders(raw.statusCode, bytes.size.toLong())
                exchange.responseBody.use { it.write(bytes) }
            }
            server.start()

            try {
                val url = "http://127.0.0.1:${server.address.port}/myapi"
                val client =
                    SimpleRpcClient(
                        serviceUrl = url,
                        defaultHeaders = Headers.of("x-caller" to "simple", "x-token" to "def"),
                    )

                var seenServerTag: String? = null
                val postRes =
                    client.invokeRemote(
                        echoMethod,
                        "hello post",
                        onHeaders = { seenServerTag = it["x-server-tag"] },
                    )
                assertThat(postRes).isEqualTo("simple/def:hello post")
                assertThat(seenServerTag).isEqualTo("jdk-http")

                val overrideRes =
                    client.invokeRemote(
                        echoMethod,
                        "hello + world?",
                        headers = Headers.of("x-caller" to "override"),
                    )
                assertThat(overrideRes).isEqualTo("override/def:hello + world?")

                val rpcErr =
                    assertThrows<RpcException> {
                        client.invokeRemote(failMethod, "boom")
                    }
                assertThat(rpcErr.code).isEqualTo(RpcErrorCode.PERMISSION_DENIED)
                assertThat(rpcErr.message).isEqualTo("no access")
                assertThat(rpcErr.detail).isEqualTo("")

                val detailErr =
                    assertThrows<RpcException> {
                        client.invokeRemote(echoMethod, "DETAIL_HDR")
                    }
                assertThat(detailErr.code).isEqualTo(RpcErrorCode.RESOURCE_EXHAUSTED)
                assertThat(detailErr.detail).isEqualTo("quota 100% 🚀")

                val expiredErr =
                    assertThrows<RpcException> {
                        client.invokeRemote(
                            echoMethod,
                            "late",
                            deadline = Instant.now().minusSeconds(1),
                        )
                    }
                assertThat(expiredErr.code).isEqualTo(RpcErrorCode.DEADLINE_EXCEEDED)

                // Backwards-compatible ServiceClient
                val legacy = ServiceClient(url, mapOf("x-caller" to listOf("legacy")))
                assertThat(legacy.invokeRemoteBlocking(echoMethod, "from-legacy"))
                    .isEqualTo("legacy/none:from-legacy")
                assertThat(
                    legacy.invokeRemoteBlocking(
                        echoMethod,
                        "from-legacy-map",
                        mapOf("x-caller" to listOf("map-override")),
                        Duration.ofSeconds(5),
                    ),
                ).isEqualTo("map-override/none:from-legacy-map")
            } finally {
                server.stop(0)
            }
        }

    @Test
    fun `SimpleRpcClient implements AutoCloseable and supports use`() {
        val result =
            SimpleRpcClient("http://127.0.0.1:1/api").use { client ->
                assertThat(client).isInstanceOf(AutoCloseable::class.java)
                "closed-ok"
            }
        assertThat(result).isEqualTo("closed-ok")
    }
}
