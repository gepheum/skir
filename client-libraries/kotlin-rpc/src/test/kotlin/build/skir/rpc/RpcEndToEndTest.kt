package build.skir.rpc

import build.skir.Serializers
import build.skir.service.BidiStreamingMethod
import build.skir.service.Headers
import build.skir.service.Method
import build.skir.service.RequestStreamingMethod
import build.skir.service.ResponseStreamingMethod
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import build.skir.service.SimpleRpcClient
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.asFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.net.ServerSocket
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.time.Duration
import java.util.concurrent.atomic.AtomicInteger

class RpcEndToEndTest {
    private val echoMethod =
        Method("Echo", 100L, Serializers.string, Serializers.string, "Unary echo")
    private val countdownMethod =
        ResponseStreamingMethod("Countdown", 101L, Serializers.int32, Serializers.int32, "Server stream")
    private val sumStreamMethod =
        RequestStreamingMethod("SumStream", 102L, Serializers.int32, Serializers.int32, "Client stream")
    private val chatMethod =
        BidiStreamingMethod("Chat", 103L, Serializers.string, Serializers.string, "Bidi chat")
    private val slowMethod =
        Method("Slow", 104L, Serializers.int32, Serializers.string, "Slow unary")

    @Test
    fun `supports all 4 RPC modes, SimpleRpcClient, headers, trailers, error details, Studio, and health`() =
        runBlocking {
            val serverCancelled = CompletableDeferred<Boolean>()
            val interceptedMethods = ArrayList<String>()

            val server =
                RpcServer<String>(
                    basePath = "/api",
                    responseCompression = "gzip",
                    minCompressionBytes = 16,
                    authExtractor = { hdrs, _ -> hdrs.get("x-user") ?: "guest" },
                )
                    .use { call, next ->
                        synchronized(interceptedMethods) {
                            interceptedMethods.add("${call.context.protocol.wireName}:${call.context.method.name}")
                        }
                        next(call.requests)
                    }
                    .addMethod(echoMethod) { req, ctx ->
                        if (req == "bad") {
                            throw RpcException(
                                RpcErrorCode.INVALID_ARGUMENT,
                                "bad echo input",
                                headers = Headers.of("x-err-meta" to "invalid-echo"),
                                detail = "{\"field\":\"req\",\"code\":400,\"note\":\"100% bad 🚀\"}",
                            )
                        }
                        ctx.responseHeaders.set("x-handled-by", "kotlin-netty")
                        ctx.responseTrailers.set("x-caller", ctx.auth)
                        "${ctx.auth}:$req"
                    }
                    .addMethod(
                        countdownMethod,
                        usingStreamWriter(highWaterMark = 4) { count, writer, ctx ->
                            ctx.responseHeaders.set("x-stream", "countdown")
                            ctx.flushResponseHeaders()
                            try {
                                for (i in count downTo 1) {
                                    writer.write(i)
                                    if (i <= count - 2) {
                                        delay(200)
                                    }
                                }
                            } finally {
                                if (ctx.isCancelled && !serverCancelled.isCompleted) {
                                    serverCancelled.complete(true)
                                }
                            }
                        },
                    )
                    .addMethod(sumStreamMethod) { reqs, ctx ->
                        var sum = 0
                        reqs.collect { sum += it }
                        ctx.responseTrailers.set("x-sum", sum.toString())
                        sum
                    }
                    .addMethod(chatMethod) { messages, ctx ->
                        flow {
                            emit("hello ${ctx.auth}")
                            messages.collect { msg ->
                                emit("ack:${msg.uppercase()}")
                            }
                        }
                    }

            server.setHealthStatus("echo", ServingStatus.SERVING)
            val addr = server.listen(port = 0)
            val client =
                StreamingRpcClient(
                    url = addr.url,
                    defaultHeaders = Headers.of("x-user" to "alice"),
                    requestCompression = "gzip",
                    minCompressionBytes = 16,
                )
            val simpleClient =
                SimpleRpcClient(
                    serviceUrl = addr.url,
                    defaultHeaders = Headers.of("x-user" to "simple-bob"),
                )

            try {
                // 1. Health check RPC + HTTP /healthz + ?list + ?studio
                assertThat(client.checkHealth("echo")).isEqualTo(ServingStatus.SERVING)
                val jdkHttp = HttpClient.newHttpClient()
                val healthHttp =
                    jdkHttp.send(
                        HttpRequest.newBuilder(URI("${addr.url}/healthz?service=echo")).GET().build(),
                        HttpResponse.BodyHandlers.ofString(),
                    )
                assertThat(healthHttp.statusCode()).isEqualTo(200)
                assertThat(healthHttp.body()).isEqualTo("SERVING")

                val listHttp =
                    jdkHttp.send(
                        HttpRequest.newBuilder(URI("${addr.url}?list")).GET().build(),
                        HttpResponse.BodyHandlers.ofString(),
                    )
                assertThat(listHttp.statusCode()).isEqualTo(200)
                assertThat(listHttp.body()).contains("\"requestStream\": true")
                assertThat(listHttp.body()).contains("\"responseStream\": true")

                val studioHttp =
                    jdkHttp.send(
                        HttpRequest.newBuilder(URI("${addr.url}?studio")).GET().build(),
                        HttpResponse.BodyHandlers.ofString(),
                    )
                assertThat(studioHttp.statusCode()).isEqualTo(200)
                assertThat(studioHttp.body()).contains("<skir-studio-app>")

                // 2. Unary with headers, trailers & gzip payload
                var seenHeader: String? = null
                var seenTrailer: String? = null
                val bigText = "payload-".repeat(40)
                val unaryRes =
                    client.invokeRemote(
                        echoMethod,
                        bigText,
                        CallOptions(
                            onHeaders = { seenHeader = it.get("x-handled-by") },
                            onTrailers = { seenTrailer = it.get("x-caller") },
                        ),
                    )
                assertThat(unaryRes).isEqualTo("alice:$bigText")
                assertThat(seenHeader).isEqualTo("kotlin-netty")
                assertThat(seenTrailer).isEqualTo("alice")

                // 3. SimpleRpcClient POST against the same RpcServer
                assertThat(simpleClient.invokeRemote(echoMethod, "via-post")).isEqualTo("simple-bob:via-post")
                assertThat(
                    simpleClient.invokeRemote(
                        echoMethod,
                        "via-override",
                        headers = Headers.of("x-user" to "simple-carol"),
                    ),
                ).isEqualTo("simple-carol:via-override")

                // 4. Structured RpcException + error detail + error trailers + HTTP/1.1 skir-detail
                val rpcErr =
                    assertThrows<RpcException> {
                        client.invokeRemote(echoMethod, "bad")
                    }
                assertThat(rpcErr.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
                assertThat(rpcErr.message).isEqualTo("bad echo input")
                assertThat(rpcErr.headers.get("x-err-meta")).isEqualTo("invalid-echo")
                assertThat(rpcErr.detail).isEqualTo("{\"field\":\"req\",\"code\":400,\"note\":\"100% bad 🚀\"}")

                val simpleErr =
                    assertThrows<RpcException> {
                        simpleClient.invokeRemote(echoMethod, "bad")
                    }
                assertThat(simpleErr.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
                assertThat(simpleErr.detail).isEqualTo("{\"field\":\"req\",\"code\":400,\"note\":\"100% bad 🚀\"}")

                // 5. Response-streaming with early break -> automatic HTTP/2 stream reset
                val streamCall = client.invokeRemote(countdownMethod, 10)
                assertThat(streamCall.headers().get("x-stream")).isEqualTo("countdown")
                val firstTwo = streamCall.take(2).toList()
                assertThat(firstTwo).containsExactly(10, 9).inOrder()
                assertThat(serverCancelled.await()).isTrue()

                // 6. Request-streaming via Iterable AND openStream
                assertThat(client.invokeRemote(sumStreamMethod, listOf(10, 20, 12))).isEqualTo(42)

                val writable = client.openStream(sumStreamMethod)
                writable.write(5)
                writable.write(15)
                writable.write(25)
                writable.end()
                assertThat(writable.response()).isEqualTo(45)
                assertThat(writable.trailers().get("x-sum")).isEqualTo("45")

                // 7. Full-duplex bidirectional streaming via openStream AND Flow
                val duplex = client.openStream(chatMethod)
                val replies = ArrayList<String>()
                var sentCount = 0
                duplex.collect { reply ->
                    replies.add(reply)
                    if (sentCount == 0) {
                        sentCount++
                        duplex.write("first")
                    } else if (sentCount == 1) {
                        sentCount++
                        duplex.write("second")
                    } else {
                        duplex.end()
                    }
                }
                assertThat(replies).containsExactly("hello alice", "ack:FIRST", "ack:SECOND").inOrder()

                val flowReplies = client.invokeRemote(chatMethod, listOf("one", "two").asFlow()).toList()
                assertThat(flowReplies).containsExactly("hello alice", "ack:ONE", "ack:TWO").inOrder()
            } finally {
                client.close()
                server.shutdown(Duration.ofMillis(200))
            }
        }

    @Test
    fun `supports deadlines, unary retries, DNS round-robin LB, waitForReady, PING keepalive, and GOAWAY draining`() =
        runBlocking {
            // 1. waitForReady when server binds AFTER client starts RPC
            val freePort = ServerSocket(0).use { it.localPort }
            val wfrServer =
                RpcServer.create()
                    .addMethod(echoMethod) { req, _ -> "ready:$req" }

            val wfrClient =
                StreamingRpcClient(
                    url = "http://127.0.0.1:$freePort",
                    defaultWaitForReady = true,
                    keepaliveInterval = Duration.ofMillis(50),
                    keepaliveTimeout = Duration.ofSeconds(2),
                )
            try {
                val pendingCall = async { wfrClient.invokeRemote(echoMethod, "delayed") }
                delay(80)
                wfrServer.listen(port = freePort)
                assertThat(pendingCall.await()).isEqualTo("ready:delayed")
                // Verify PING keepalive keeps session healthy across multiple intervals
                delay(130)
                assertThat(wfrClient.invokeRemote(echoMethod, "after-ping")).isEqualTo("ready:after-ping")
            } finally {
                wfrClient.close()
                wfrServer.shutdown(Duration.ofMillis(100))
            }

            // 2. Deadlines, unary RetryPolicy, DNS ROUND_ROBIN load balancing, and GOAWAY draining
            val flakyAttempts = AtomicInteger(0)
            val s1 =
                RpcServer.create()
                    .addMethod(echoMethod) { req, _ ->
                        if (req == "flaky" && flakyAttempts.incrementAndGet() < 3) {
                            throw RpcException(RpcErrorCode.UNAVAILABLE, "transient failure")
                        }
                        "s1:$req"
                    }
                    .addMethod(slowMethod) { ms, ctx ->
                        delay(ms.toLong())
                        if (ctx.isCancelled) throw RpcException(RpcErrorCode.CANCELLED, "cancelled")
                        "done"
                    }
            val s2 =
                RpcServer.create()
                    .addMethod(echoMethod) { req, _ -> "s2:$req" }

            val a1 = s1.listen(port = 0)
            val a2 = s2.listen(port = 0)
            val lbClient =
                StreamingRpcClient(
                    url = "dns:///my-cluster:80",
                    loadBalancingPolicy = LoadBalancingPolicy.ROUND_ROBIN,
                    dnsResolver = {
                        listOf(
                            DnsRecord("127.0.0.1", port = a1.port),
                            DnsRecord("127.0.0.1", port = a2.port),
                        )
                    },
                    defaultRetryPolicy =
                        RetryPolicy(
                            maxAttempts = 3,
                            initialBackoff = Duration.ofMillis(15),
                            maxBackoff = Duration.ofMillis(50),
                        ),
                )

            try {
                val backends = (1..4).map { lbClient.invokeRemote(echoMethod, "ping").substringBefore(":") }.toSet()
                assertThat(backends).containsExactly("s1", "s2")

                // RetryPolicy recovers from 2 transient UNAVAILABLE responses
                val retried = lbClient.invokeRemote(echoMethod, "flaky")
                assertThat(retried).endsWith(":flaky")

                // Deadline enforcement
                val directClient = StreamingRpcClient(a1.url)
                try {
                    val dlErr =
                        assertThrows<RpcException> {
                            directClient.invokeRemote(
                                slowMethod,
                                500,
                                CallOptions(timeout = Duration.ofMillis(60)),
                            )
                        }
                    assertThat(dlErr.code).isEqualTo(RpcErrorCode.DEADLINE_EXCEEDED)

                    // In-flight call drains cleanly across graceful GOAWAY shutdown
                    val inFlight = async { directClient.invokeRemote(slowMethod, 120) }
                    delay(30)
                    val shutdownJob = launch { s1.shutdown(Duration.ofSeconds(2)) }
                    assertThat(inFlight.await()).isEqualTo("done")
                    shutdownJob.join()
                } finally {
                    directClient.close()
                }
            } finally {
                lbClient.close()
                s1.shutdown(Duration.ofMillis(100))
                s2.shutdown(Duration.ofMillis(100))
            }
        }

    @Test
    fun `supports TLS and mutual TLS (mTLS) with ALPN h2 and peer certificate inspection`() =
        runBlocking {
            val opensslCheck =
                try {
                    ProcessBuilder("openssl", "version").start().waitFor() == 0
                } catch (_: Exception) {
                    false
                }
            if (!opensslCheck) return@runBlocking

            val dir = Files.createTempDirectory("skir-kt-mtls-")
            try {
                fun runCmd(vararg cmd: String) {
                    val proc =
                        ProcessBuilder(*cmd)
                            .directory(dir.toFile())
                            .redirectErrorStream(true)
                            .start()
                    val out = proc.inputStream.bufferedReader().readText()
                    check(proc.waitFor() == 0) { "Command failed (${cmd.joinToString(" ")}): $out" }
                }

                Files.writeString(
                    dir.resolve("ext.cnf"),
                    """
                    [ca]
                    basicConstraints=critical,CA:TRUE
                    subjectKeyIdentifier=hash
                    authorityKeyIdentifier=keyid:always,issuer
                    keyUsage=critical,keyCertSign,cRLSign
                    [srv]
                    basicConstraints=CA:FALSE
                    subjectKeyIdentifier=hash
                    authorityKeyIdentifier=keyid,issuer
                    subjectAltName=DNS:localhost,IP:127.0.0.1
                    extendedKeyUsage=serverAuth
                    [cli]
                    basicConstraints=CA:FALSE
                    subjectKeyIdentifier=hash
                    authorityKeyIdentifier=keyid,issuer
                    extendedKeyUsage=clientAuth
                    """.trimIndent(),
                )

                runCmd(
                    "openssl",
                    "req",
                    "-x509",
                    "-newkey",
                    "rsa:2048",
                    "-nodes",
                    "-keyout",
                    "ca.key",
                    "-out",
                    "ca.crt",
                    "-days",
                    "1",
                    "-subj",
                    "/CN=SkirTestCA",
                    "-config",
                    "ext.cnf",
                    "-extensions",
                    "ca",
                )
                runCmd(
                    "openssl",
                    "req",
                    "-newkey",
                    "rsa:2048",
                    "-nodes",
                    "-keyout",
                    "srv.key",
                    "-out",
                    "srv.csr",
                    "-subj",
                    "/CN=localhost",
                )
                runCmd(
                    "openssl",
                    "x509",
                    "-req",
                    "-in",
                    "srv.csr",
                    "-CA",
                    "ca.crt",
                    "-CAkey",
                    "ca.key",
                    "-CAcreateserial",
                    "-out",
                    "srv.crt",
                    "-days",
                    "1",
                    "-extfile",
                    "ext.cnf",
                    "-extensions",
                    "srv",
                )
                runCmd(
                    "openssl",
                    "req",
                    "-newkey",
                    "rsa:2048",
                    "-nodes",
                    "-keyout",
                    "cli.key",
                    "-out",
                    "cli.csr",
                    "-subj",
                    "/CN=skir-mtls-client",
                )
                runCmd(
                    "openssl",
                    "x509",
                    "-req",
                    "-in",
                    "cli.csr",
                    "-CA",
                    "ca.crt",
                    "-CAkey",
                    "ca.key",
                    "-CAcreateserial",
                    "-out",
                    "cli.crt",
                    "-days",
                    "1",
                    "-extfile",
                    "ext.cnf",
                    "-extensions",
                    "cli",
                )

                val server =
                    RpcServer.create(
                        tls =
                            TlsServerOptions.fromFiles(
                                certChainPath = dir.resolve("srv.crt"),
                                privateKeyPath = dir.resolve("srv.key"),
                                clientCaCertPath = dir.resolve("ca.crt"),
                                requireClientCert = true,
                            ),
                    ).addMethod(echoMethod) { req, ctx ->
                        val certCount = ctx.tlsPeerCertificates?.size ?: 0
                        "certs=$certCount:$req"
                    }

                val addr = server.listen(port = 0, host = "127.0.0.1")
                val client =
                    StreamingRpcClient(
                        url = addr.url,
                        tls =
                            TlsClientOptions.fromFiles(
                                caCertPath = dir.resolve("ca.crt"),
                                clientCertPath = dir.resolve("cli.crt"),
                                clientKeyPath = dir.resolve("cli.key"),
                                serverNameOverride = "localhost",
                            ),
                    )
                try {
                    assertThat(addr.protocol).isEqualTo(ServerProtocol.HTTPS)
                    assertThat(client.invokeRemote(echoMethod, "secure")).isEqualTo("certs=1:secure")
                } finally {
                    client.close()
                    server.shutdown(Duration.ofMillis(100))
                }
            } finally {
                dir.toFile().deleteRecursively()
            }
        }

    @Test
    fun `StreamingRpcClient implements AutoCloseable and supports use`() =
        runBlocking {
            val server =
                RpcServer.create()
                    .addMethod(echoMethod) { req, _ -> "echo:$req" }
            val addr = server.listen(port = 0, host = "127.0.0.1")
            try {
                var capturedClient: StreamingRpcClient? = null
                val reply =
                    StreamingRpcClient(addr.url).use { client ->
                        capturedClient = client
                        assertThat(client).isInstanceOf(AutoCloseable::class.java)
                        client.invokeRemote(echoMethod, "via-use")
                    }
                assertThat(reply).isEqualTo("echo:via-use")
                val err =
                    assertThrows<RpcException> {
                        capturedClient!!.invokeRemote(echoMethod, "after-use")
                    }
                assertThat(err.code).isEqualTo(RpcErrorCode.FAILED_PRECONDITION)
            } finally {
                server.shutdown(Duration.ofMillis(100))
            }
        }

    @Test
    fun `framed binary wire format, JSON frame acceptance, and maxNestingDepth`() =
        runBlocking {
            val nestedSer = Serializers.list(Serializers.list(Serializers.int32))
            val deepSer = Serializers.list(nestedSer)
            val nestedMethod = Method("Nested", 71001L, nestedSer, Serializers.string, "")
            val deepMethod = Method("Deep", 71002L, deepSer, Serializers.string, "")

            val server =
                RpcServer(maxNestingDepth = 2)
                    .addMethod(nestedMethod) { req, _ -> "n=${req.size}" }
                    .addMethod(deepMethod) { req, _ -> "d=${req.size}" }
            val addr = server.listen(port = 0, host = "127.0.0.1")
            try {
                StreamingRpcClient(addr.url).use { client ->
                    assertThat(client.invokeRemote(nestedMethod, listOf(listOf(1, 2)))).isEqualTo("n=1")
                    val err =
                        assertThrows<RpcException> {
                            client.invokeRemote(deepMethod, listOf(listOf(listOf(1))))
                        }
                    assertThat(err.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
                }

                // Raw HTTP/1.1 framed POST with JSON payload: accepted transparently, response is Skir binary
                val httpClient = HttpClient.newBuilder().version(HttpClient.Version.HTTP_1_1).build()
                val jsonFrame = encodeEnvelopeFrame("[[1,2]]".toByteArray(StandardCharsets.UTF_8))
                val framedReq =
                    HttpRequest.newBuilder(URI.create("${addr.url}/Nested:71001"))
                        .header("content-type", "application/skir")
                        .POST(HttpRequest.BodyPublishers.ofByteArray(jsonFrame))
                        .build()
                val framedResp = httpClient.send(framedReq, HttpResponse.BodyHandlers.ofByteArray())
                assertThat(framedResp.statusCode()).isEqualTo(200)
                val dec = FrameDecoder()
                val frames = dec.push(framedResp.body())
                dec.finish()
                val msgFrames = frames.filterIsInstance<DecodedFrame.Message>()
                assertThat(msgFrames).hasSize(1)
                assertThat(String(msgFrames[0].payload.copyOfRange(0, 4), StandardCharsets.US_ASCII))
                    .isEqualTo("skir")
                assertThat(Serializers.string.fromBytes(msgFrames[0].payload)).isEqualTo("n=1")

                // HTTP/1.1 unary fallback enforces maxNestingDepth
                fun postSimple(body: String): Int {
                    val req =
                        HttpRequest.newBuilder(URI.create(addr.url))
                            .header("content-type", "text/plain; charset=utf-8")
                            .POST(HttpRequest.BodyPublishers.ofString(body))
                            .build()
                    return httpClient.send(req, HttpResponse.BodyHandlers.ofString()).statusCode()
                }

                assertThat(postSimple("Nested:71001:dense:[[1,2]]")).isEqualTo(200)
                assertThat(postSimple("""{"method":"Nested","request":[[1,2]]}""")).isEqualTo(200)
                assertThat(postSimple("Deep:71002:dense:[[[1]]]")).isEqualTo(400)
                assertThat(postSimple("""{"method":"Deep","request":[[[1]]]}""")).isEqualTo(400)
            } finally {
                server.shutdown(Duration.ofMillis(100))
            }
        }

    @Test
    fun `http1 unary POST enforces maxReceiveMessageBytes with 413`() =
        runBlocking {
            val echoMethod = Method("Echo", 71010L, Serializers.string, Serializers.string, "")
            val server =
                RpcServer(maxReceiveMessageBytes = 64)
                    .addMethod(echoMethod) { req, _ -> "echo:$req" }
            val addr = server.listen(port = 0, host = "127.0.0.1")
            try {
                val httpClient = HttpClient.newBuilder().version(HttpClient.Version.HTTP_1_1).build()

                // Payload within limit succeeds with 200
                val okReq =
                    HttpRequest.newBuilder(URI.create(addr.url))
                        .header("content-type", "text/plain; charset=utf-8")
                        .POST(HttpRequest.BodyPublishers.ofString("""Echo:71010::"hi""""))
                        .build()
                val okResp = httpClient.send(okReq, HttpResponse.BodyHandlers.ofString())
                assertThat(okResp.statusCode()).isEqualTo(200)
                assertThat(okResp.body()).isEqualTo(""""echo:hi"""")

                // Payload exceeding limit with Content-Length returns 413
                val bigBody = """Echo:71010::"${"a".repeat(200)}""""
                val bigReq =
                    HttpRequest.newBuilder(URI.create(addr.url))
                        .header("content-type", "text/plain; charset=utf-8")
                        .POST(HttpRequest.BodyPublishers.ofString(bigBody))
                        .build()
                val bigResp = httpClient.send(bigReq, HttpResponse.BodyHandlers.ofString())
                assertThat(bigResp.statusCode()).isEqualTo(413)

                // Chunked POST exceeding limit returns 413
                java.net.Socket("127.0.0.1", addr.port).use { sock ->
                    sock.soTimeout = 5000
                    val out = sock.getOutputStream()
                    val chunk1 = ("""Echo:71010::"""" + "b".repeat(40)).toByteArray(StandardCharsets.UTF_8)
                    val chunk2 = ("b".repeat(40) + """"""").toByteArray(StandardCharsets.UTF_8)
                    val reqStr =
                        "POST / HTTP/1.1\r\n" +
                            "Host: 127.0.0.1:${addr.port}\r\n" +
                            "Transfer-Encoding: chunked\r\n" +
                            "Content-Type: text/plain; charset=utf-8\r\n\r\n" +
                            "${chunk1.size.toString(16)}\r\n${String(chunk1, StandardCharsets.UTF_8)}\r\n" +
                            "${chunk2.size.toString(16)}\r\n${String(chunk2, StandardCharsets.UTF_8)}\r\n" +
                            "0\r\n\r\n"
                    out.write(reqStr.toByteArray(StandardCharsets.UTF_8))
                    out.flush()
                    val statusLine = sock.getInputStream().bufferedReader().readLine()
                    assertThat(statusLine).contains("413")
                }
            } finally {
                server.shutdown(Duration.ofMillis(100))
            }
        }

    @Test
    fun `exposeSchema option controls list and studio endpoints`() =
        runBlocking {
            val echoMethod = Method("Echo", 71020L, Serializers.string, Serializers.string, "Echoes string")
            val httpClient = HttpClient.newBuilder().version(HttpClient.Version.HTTP_1_1).build()

            // Default (exposeSchema = true): ?list, ?studio, and empty query return 200
            val defaultServer =
                RpcServer<Unit>(basePath = "/api")
                    .addMethod(echoMethod) { req, _ -> req }
            val defaultAddr = defaultServer.listen(port = 0, host = "127.0.0.1")
            try {
                for (suffix in listOf("?list", "?studio", "")) {
                    val req = HttpRequest.newBuilder(URI.create("${defaultAddr.url}$suffix")).GET().build()
                    val resp = httpClient.send(req, HttpResponse.BodyHandlers.ofString())
                    assertThat(resp.statusCode()).isEqualTo(200)
                }
            } finally {
                defaultServer.shutdown(Duration.ofMillis(100))
            }

            // Disabled (exposeSchema = false): ?list, ?studio, and empty query return 404
            val privateServer =
                RpcServer<Unit>(basePath = "/api", exposeSchema = false)
                    .addMethod(echoMethod) { req, _ -> req }
            val privateAddr = privateServer.listen(port = 0, host = "127.0.0.1")
            try {
                for (suffix in listOf("?list", "?studio", "")) {
                    val req = HttpRequest.newBuilder(URI.create("${privateAddr.url}$suffix")).GET().build()
                    val resp = httpClient.send(req, HttpResponse.BodyHandlers.ofString())
                    assertThat(resp.statusCode()).isEqualTo(404)
                    assertThat(
                        resp.headers().firstValue("content-type").orElse(""),
                    ).isEqualTo("text/plain; charset=utf-8")
                    assertThat(resp.body()).isEqualTo("not found")
                }

                // Normal RPC calls still succeed (HTTP/1.1 unary and HTTP/2 streaming client)
                val simpleClient = SimpleRpcClient(privateAddr.url)
                assertThat(simpleClient.invokeRemote(echoMethod, "hello")).isEqualTo("hello")

                StreamingRpcClient(privateAddr.url).use { client ->
                    assertThat(client.invokeRemote(echoMethod, "world")).isEqualTo("world")
                }
            } finally {
                privateServer.shutdown(Duration.ofMillis(100))
            }
        }
}
