package build.skir.rpc

import build.skir.Serializers
import build.skir.service.BidiStreamingMethod
import build.skir.service.Method
import build.skir.service.RequestStreamingMethod
import build.skir.service.ResponseStreamingMethod
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import build.skir.service.SimpleRpcClient
import com.google.common.truth.Truth.assertThat
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Assumptions.assumeTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.io.File
import java.nio.file.Path
import java.time.Duration

class CrossLanguageInteropTest {
    private val repoRoot: Path = Path.of("").toAbsolutePath().parent.parent
    private val tsClientJs: File =
        repoRoot.resolve("client-libraries/typescript/dist/esm/skir-client.js").toFile()
    private val tsRpcJs: File =
        repoRoot.resolve("client-libraries/typescript-rpc/dist/esm/index.js").toFile()
    private val tsRpcWebJs: File =
        repoRoot.resolve("client-libraries/typescript-rpc/dist/esm/web-client.js").toFile()
    private val pyVenvBin: File =
        repoRoot.resolve("client-libraries/python-rpc/.venv/bin/python").toFile()

    private val echoMethod =
        Method("Echo", 500L, Serializers.string, Serializers.string, "Echo")
    private val rangeMethod =
        ResponseStreamingMethod("Range", 501L, Serializers.int32, Serializers.int32, "Range")
    private val sumMethod =
        RequestStreamingMethod("Sum", 502L, Serializers.int32, Serializers.int32, "Sum")
    private val upperMethod =
        BidiStreamingMethod("Upper", 503L, Serializers.string, Serializers.string, "Upper")

    private fun hasNodeAndBuiltTs(): Boolean {
        if (!tsClientJs.exists() || !tsRpcJs.exists() || !tsRpcWebJs.exists()) return false
        return try {
            ProcessBuilder("node", "--version").start().waitFor() == 0
        } catch (_: Exception) {
            false
        }
    }

    @Test
    fun `TypeScript Streaming, WebStreaming, and Simple RPC clients interoperate with Kotlin RpcServer`() =
        runBlocking {
            assumeTrue(hasNodeAndBuiltTs(), "Node.js + built TypeScript RPC packages required")

            val server =
                RpcServer<String>(
                    basePath = "/interop",
                    responseCompression = "gzip",
                    minCompressionBytes = 16,
                    authExtractor = { hdrs, _ -> hdrs.get("x-client") ?: "anon" },
                )
                    .addMethod(echoMethod) { req, ctx ->
                        if (req == "fail") {
                            throw RpcException(RpcErrorCode.INVALID_ARGUMENT, "kotlin rejected")
                                .withDetail(Serializers.string, "detail:from-kotlin")
                        }
                        ctx.responseHeaders.set("x-srv", "kotlin")
                        ctx.responseTrailers.set("x-trl", "ok")
                        "${ctx.auth}:$req"
                    }
                    .addMethod(rangeMethod) { n, _ ->
                        flow {
                            for (i in 1..n) emit(i)
                        }
                    }
                    .addMethod(sumMethod) { reqs, _ ->
                        var total = 0
                        reqs.collect { total += it }
                        total
                    }
                    .addMethod(upperMethod) { reqs, _ ->
                        flow {
                            reqs.collect { emit(it.uppercase()) }
                        }
                    }

            val addr = server.listen(port = 0)
            try {
                val script =
                    """
                    import assert from "node:assert/strict";
                    import { primitiveSerializer, SimpleRpcClient } from ${jsUrlLiteral(tsClientJs)};
                    import { RpcError, StreamingRpcClient } from ${jsUrlLiteral(tsRpcJs)};
                    import { WebStreamingRpcClient } from ${jsUrlLiteral(tsRpcWebJs)};

                    const strSer = primitiveSerializer("string");
                    const i32Ser = primitiveSerializer("int32");
                    const Echo = { name: "Echo", number: 500, requestSerializer: strSer, responseSerializer: strSer, doc: "" };
                    const Range = { name: "Range", number: 501, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" };
                    const Sum = { name: "Sum", number: 502, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" };
                    const Upper = { name: "Upper", number: 503, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" };

                    const url = ${"\"${addr.url}\""};
                    const simple = new SimpleRpcClient(url, { headers: { "x-client": "ts-simple" } });
                    assert.equal(await simple.invokeRemote(Echo, "hi-post"), "ts-simple:hi-post");
                    assert.equal(await simple.invokeRemote(Echo, "hi-get", { httpMethod: "GET" }), "ts-simple:hi-get");

                    const web = new WebStreamingRpcClient(url, { headers: { "x-client": "ts-web" }, requestCompression: "gzip" });
                    assert.equal(await web.invokeRemote(Echo, "from-fetch"), "ts-web:from-fetch");
                    const webNums = [];
                    for await (const x of web.invokeRemote(Range, 4)) webNums.push(x);
                    assert.deepEqual(webNums, [1, 2, 3, 4]);

                    const h2 = new StreamingRpcClient(url, { headers: { "x-client": "ts-h2" }, requestCompression: "gzip", minCompressionBytes: 16 });
                    try {
                      let hdr = "", trl = "";
                      const big = "hello-".repeat(20);
                      const out = await h2.invokeRemote(Echo, big, {
                        onHeaders: (h) => { hdr = h.get("x-srv") ?? ""; },
                        onTrailers: (t) => { trl = t.get("x-trl") ?? ""; },
                      });
                      assert.equal(out, "ts-h2:" + big);
                      assert.equal(hdr, "kotlin");
                      assert.equal(trl, "ok");

                      await assert.rejects(
                        () => h2.invokeRemote(Echo, "fail"),
                        (err) => {
                          assert(err instanceof RpcError);
                          assert.equal(err.code, "invalid_argument");
                          assert.equal(err.getDetail(strSer), "detail:from-kotlin");
                          return true;
                        },
                      );

                      assert.equal(await h2.invokeRemote(Sum, [10, 15, 17]), 42);

                      const replies = [];
                      for await (const r of h2.invokeRemote(Upper, ["kotlin", "netty"])) replies.push(r);
                      assert.deepEqual(replies, ["KOTLIN", "NETTY"]);
                    } finally {
                      await h2.close();
                    }
                    """.trimIndent()

                val proc =
                    ProcessBuilder("node", "--input-type=module", "-e", script)
                        .redirectErrorStream(true)
                        .start()
                val output = proc.inputStream.bufferedReader().readText()
                val exit = proc.waitFor()
                assertThat(output).isEqualTo("")
                assertThat(exit).isEqualTo(0)
            } finally {
                server.shutdown(Duration.ofMillis(200))
            }
        }

    @Test
    fun `Kotlin StreamingRpcClient and SimpleRpcClient interoperate with TypeScript RpcServer`() =
        runBlocking {
            assumeTrue(hasNodeAndBuiltTs(), "Node.js + built TypeScript RPC packages required")

            val script =
                """
                import { primitiveSerializer, RpcError } from ${jsUrlLiteral(tsClientJs)};
                import { RpcServer } from ${jsUrlLiteral(tsRpcJs)};

                const strSer = primitiveSerializer("string");
                const i32Ser = primitiveSerializer("int32");
                const Echo = { name: "Echo", number: 500, requestSerializer: strSer, responseSerializer: strSer, doc: "" };
                const Range = { name: "Range", number: 501, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" };
                const Sum = { name: "Sum", number: 502, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" };
                const Upper = { name: "Upper", number: 503, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" };

                const server = new RpcServer({ basePath: "/ts", responseCompression: "gzip", minCompressionBytes: 16 });
                server.addMethod(Echo, async (req, ctx) => {
                  if (req === "fail") {
                    throw new RpcError("permission_denied", "ts denied").withDetail(strSer, "detail:from-ts");
                  }
                  ctx.responseHeaders.set("x-srv", "ts-node");
                  ctx.responseTrailers.set("x-trl", "ts-done");
                  return "ts:" + req;
                });
                server.addMethod(Range, async function* (n) {
                  for (let i = 1; i <= n; i++) yield i;
                });
                server.addMethod(Sum, async (reqs) => {
                  let s = 0;
                  for await (const v of reqs) s += v;
                  return s;
                });
                server.addMethod(Upper, async function* (reqs) {
                  for await (const s of reqs) yield s.toUpperCase();
                });

                const addr = await server.listen({ port: 0, host: "127.0.0.1" });
                process.stdout.write(addr.url + "\n");
                process.stdin.resume();
                process.stdin.on("end", async () => {
                  await server.shutdown({ gracePeriodMs: 100 });
                  process.exit(0);
                });
                """.trimIndent()

            val proc = ProcessBuilder("node", "--input-type=module", "-e", script).start()
            try {
                val url = proc.inputStream.bufferedReader().readLine()?.trim()
                check(!url.isNullOrEmpty()) {
                    "TS server failed to print URL: ${proc.errorStream.bufferedReader().readText()}"
                }

                val simple = SimpleRpcClient(url)
                assertThat(simple.invokeRemote(echoMethod, "simple")).isEqualTo("ts:simple")

                val client =
                    StreamingRpcClient(
                        url = url,
                        requestCompression = "deflate",
                        minCompressionBytes = 16,
                    )
                try {
                    var hdr = ""
                    var trl = ""
                    val big = "kotlin-".repeat(20)
                    val res =
                        client.invokeRemote(
                            echoMethod,
                            big,
                            CallOptions(
                                onHeaders = { hdr = it.get("x-srv") ?: "" },
                                onTrailers = { trl = it.get("x-trl") ?: "" },
                            ),
                        )
                    assertThat(res).isEqualTo("ts:$big")
                    assertThat(hdr).isEqualTo("ts-node")
                    assertThat(trl).isEqualTo("ts-done")

                    val err = assertThrows<RpcException> { client.invokeRemote(echoMethod, "fail") }
                    assertThat(err.code).isEqualTo(RpcErrorCode.PERMISSION_DENIED)
                    assertThat(err.getDetail(Serializers.string)).isEqualTo("detail:from-ts")

                    assertThat(client.invokeRemote(rangeMethod, 5).take(3).toList())
                        .containsExactly(1, 2, 3)
                        .inOrder()
                    assertThat(client.invokeRemote(sumMethod, listOf(7, 8, 9))).isEqualTo(24)
                    assertThat(client.invokeRemote(upperMethod, listOf("hello", "world")).toList())
                        .containsExactly("HELLO", "WORLD")
                        .inOrder()
                } finally {
                    client.close()
                }
            } finally {
                proc.outputStream.close()
                proc.waitFor()
            }
        }

    @Test
    fun `Kotlin and Python SkirRPC interoperate bidirectionally`() =
        runBlocking {
            assumeTrue(pyVenvBin.exists(), "Python RPC virtualenv required")

            // Start Kotlin RpcServer and exercise it from Python StreamingRpcClient + SimpleRpcClient
            val server =
                RpcServer.create(basePath = "/kt", responseCompression = "gzip", minCompressionBytes = 16)
                    .addMethod(echoMethod) { req, _ ->
                        if (req == "fail") {
                            throw RpcException(RpcErrorCode.NOT_FOUND, "missing")
                                .withDetail(Serializers.string, "detail:kt-to-py")
                        }
                        "kt:$req"
                    }
                    .addMethod(rangeMethod) { n, _ ->
                        flow { for (i in 1..n) emit(i) }
                    }
                    .addMethod(sumMethod) { reqs, _ ->
                        var s = 0
                        reqs.collect { s += it }
                        s
                    }
                    .addMethod(upperMethod) { reqs, _ ->
                        flow { reqs.collect { emit(it.uppercase()) } }
                    }

            val addr = server.listen(port = 0)
            try {
                val pyScript =
                    """
                    import asyncio
                    import skir
                    import skir_rpc

                    str_ser = skir.primitive_serializer("string")
                    i32_ser = skir.primitive_serializer("int32")
                    Echo = skir.Method("Echo", 500, str_ser, str_ser, "")
                    Range = skir.ResponseStreamingMethod("Range", 501, i32_ser, i32_ser, "")
                    Sum = skir.RequestStreamingMethod("Sum", 502, i32_ser, i32_ser, "")
                    Upper = skir.BidiStreamingMethod("Upper", 503, str_ser, str_ser, "")

                    async def main():
                        url = ${"\"${addr.url}\""}
                        simple = skir.SimpleRpcClient(url)
                        assert await simple.invoke_remote_async(Echo, "py-simple") == "kt:py-simple"

                        async with skir_rpc.StreamingRpcClient(url, request_compression="gzip", min_compression_bytes=16) as c:
                            assert await c.invoke_remote(Echo, "py-h2-" * 10) == "kt:" + ("py-h2-" * 10)
                            try:
                                await c.invoke_remote(Echo, "fail")
                                raise AssertionError("expected RpcError")
                            except skir.RpcError as e:
                                assert e.code == "not_found"
                                assert e.get_detail(str_ser) == "detail:kt-to-py"

                            nums = [x async for x in c.invoke_remote(Range, 4)]
                            assert nums == [1, 2, 3, 4], nums
                            assert await c.invoke_remote(Sum, [11, 13, 18]) == 42
                            up = [s async for s in c.invoke_remote(Upper, ["py", "kt"])]
                            assert up == ["PY", "KT"], up

                    asyncio.run(main())
                    """.trimIndent()

                val pb = ProcessBuilder(pyVenvBin.absolutePath, "-c", pyScript)
                pb.environment()["PYTHONPATH"] =
                    listOf(
                        repoRoot.resolve("client-libraries/python").toString(),
                        repoRoot.resolve("client-libraries/python-rpc/src").toString(),
                    ).joinToString(File.pathSeparator)
                val proc = pb.redirectErrorStream(true).start()
                val out = proc.inputStream.bufferedReader().readText()
                val exit = proc.waitFor()
                assertThat(out).isEqualTo("")
                assertThat(exit).isEqualTo(0)
            } finally {
                server.shutdown(Duration.ofMillis(200))
            }
        }

    private fun jsUrlLiteral(file: File): String = "\"${file.toURI()}\""
}
