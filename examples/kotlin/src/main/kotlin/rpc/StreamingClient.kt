/**
 * Kotlin HTTP/2 SkirRPC client (`StreamingRpcClient` from `build.skir:skir-rpc`).
 *
 * Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection using
 * generated descriptors from `skirout.service`:
 *   1. Built-in health check (`checkHealth`)
 *   2. Unary RPCs (`AddUser`, `GetUser`) with headers, timeouts, and
 *      `onHeaders` / `onTrailers` callbacks
 *   3. Structured `RpcException` handling + typed `InvalidUserDetail` decoding
 *   4. Request-streaming RPC (`BatchAddUsers`) via both `invokeRemote` and `openStream`
 *   5. Real-time response-streaming RPC (`WatchUsers`) with automatic
 *      cancellation when exiting flow collection (`first()`)
 *   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `openStream`
 *
 * Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
 *   ./gradlew run -PmainClass=examples.rpc.StandaloneServerKt
 *
 * Then run:
 *   ./gradlew run -PmainClass=examples.rpc.StreamingClientKt
 */

package examples.rpc

import build.skir.rpc.CallOptions
import build.skir.rpc.StreamingRpcClient
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import skirout.service.AddUser
import skirout.service.AddUserRequest
import skirout.service.BatchAddUsers
import skirout.service.ChatMessage
import skirout.service.GetUser
import skirout.service.GetUserRequest
import skirout.service.InvalidUserDetail
import skirout.service.SupportChat
import skirout.service.WatchUsers
import skirout.service.WatchUsersRequest
import skirout.user.TARZAN
import skirout.user.User
import java.time.Duration

suspend fun runStreamingClientDemo(serviceUrl: String = "http://127.0.0.1:8787/myapi") {
    val client =
        StreamingRpcClient(
            url = serviceUrl,
            defaultHeaders = Headers.of("x-client-name" to "kotlin-h2-client"),
            requestCompression = "gzip",
            defaultTimeout = Duration.ofSeconds(5),
        )

    client.useAsync { rpc ->
        // 1. Built-in health check
        val health = rpc.checkHealth("users")
        println("1. Health status of 'users': $health")

        // 2. Unary RPCs with response headers & trailers
        var totalUsersTrailer = "?"

        rpc.invokeRemote(
            AddUser,
            AddUserRequest(user = TARZAN),
            CallOptions(
                onHeaders = { headers ->
                    val handledBy = headers["x-handled-by"] ?: "?"
                    println("2. AddUser handled by: $handledBy")
                },
                onTrailers = { trailers ->
                    totalUsersTrailer = trailers["x-total-users"] ?: "?"
                },
            ),
        )
        val fetched =
            rpc.invokeRemote(
                GetUser,
                GetUserRequest(userId = TARZAN.userId),
            )
        println(
            "   Retrieved user: ${fetched.user?.name} " +
                "(total users trailer: $totalUsersTrailer)",
        )

        // 3. Structured `RpcException` with JSON detail payload
        try {
            rpc.invokeRemote(
                AddUser,
                AddUserRequest(
                    user = User.partial(userId = 0, name = "Invalid"),
                ),
            )
        } catch (err: RpcException) {
            if (err.code == RpcErrorCode.INVALID_ARGUMENT) {
                val detail = if (err.detail.isNotEmpty()) InvalidUserDetail.serializer.fromJsonCode(err.detail) else null
                println(
                    "3. Caught expected ${err.code.code}: \"${err.message}\" -> " +
                        "detail: field='${detail?.field}', reason='${detail?.reason}'",
                )
            } else {
                throw err
            }
        }

        // 4. Request-streaming RPC (`BatchAddUsers`)
        // Option A: pass an Iterable or Flow directly to `rpc.invokeRemote`
        val summary1 =
            rpc.invokeRemote(
                BatchAddUsers,
                listOf(
                    User.partial(userId = 10, name = "Jane Porter"),
                    User.partial(userId = 11, name = "Professor Porter"),
                ),
            )
        println(
            "4a. BatchAddUsers (iterable): added ${summary1.addedCount} users " +
                "(${summary1.userIds.joinToString(", ")})",
        )

        // Option B: push messages imperatively with `rpc.openStream`
        val upload = rpc.openStream(BatchAddUsers)
        upload.write(User.partial(userId = 12, name = "Kala"))
        upload.write(User.partial(userId = 13, name = "Terk"))
        upload.end()
        val summary2 = upload.response()
        println(
            "4b. BatchAddUsers (openStream): added ${summary2.addedCount} users " +
                "(${summary2.userIds.joinToString(", ")})",
        )

        // 5. Response-streaming RPC (`WatchUsers`)
        // Subscribe to live updates (excluding existing users), then add a new user
        // once the stream is ready (`watchCall.headers()`).
        coroutineScope {
            val watchCall =
                rpc.invokeRemote(
                    WatchUsers,
                    WatchUsersRequest(includeExisting = false),
                )
            watchCall.headers()

            val insertTask =
                async {
                    rpc.invokeRemote(
                        AddUser,
                        AddUserRequest(
                            user = User.partial(userId = 99, name = "Tantor"),
                        ),
                    )
                }

            // Collecting with `first()` automatically cancels the HTTP/2 stream!
            val event = watchCall.first()
            println(
                "5. WatchUsers live event: user #${event.user.userId} " +
                    "(${event.user.name}) added at ${event.addedAt}",
            )
            insertTask.await()
        }

        // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
        val chat = rpc.openStream(SupportChat)
        val outgoingMessages = listOf("Hi there!", "Are my users saved?")
        var outIdx = 0

        chat.collect { reply ->
            println("6. SupportChat [${reply.sender}]: ${reply.text}")
            if (outIdx < outgoingMessages.size) {
                val text = outgoingMessages[outIdx++]
                chat.write(ChatMessage(sender = "alice", text = text))
            } else {
                chat.end()
            }
        }
    }
}

fun main() =
    runBlocking {
        runStreamingClientDemo()
    }
