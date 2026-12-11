/**
 * Standalone HTTP/2 SkirRPC server (`RpcServer` from `build.skir:skir-rpc`),
 * backward-compatible with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
 *
 * All unary and streaming method descriptors (`AddUser`, `GetUser`,
 * `WatchUsers`, `BatchAddUsers`, `SupportChat`) are generated directly from
 * `skir-src/service.skir` by `npx skir gen`.
 *
 * Demonstrates:
 *   1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
 *      structured `RpcException` validation details (`InvalidUserDetail`)
 *   2. Response-streaming RPC (`WatchUsers`) via `usingStreamWriter` pushing
 *      live user-creation events until the client cancels (`ctx.awaitCancellation()`)
 *   3. Request-streaming RPC (`BatchAddUsers`) consuming `Flow<User>`
 *   4. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `flow { ... }`
 *   5. Auth header extraction (`authExtractor`), server interceptors, gzip
 *      compression, health status (`/myapi/healthz?service=users`), Skir Studio
 *      (`/myapi?studio`), and HTTP/1.1 client compatibility on the same port.
 *
 * Run with:
 *   ./gradlew run -PmainClass=examples.rpc.StandaloneServerKt
 *
 * Then in another terminal try either:
 *   ./gradlew run -PmainClass=examples.rpc.StreamingClientKt
 *   ./gradlew run -PmainClass=examples.rpc.SimpleClientKt
 */

package examples.rpc

import build.skir.rpc.RpcServer
import build.skir.rpc.ServingStatus
import build.skir.rpc.usingStreamWriter
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.onCompletion
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import skirout.service.AddUser
import skirout.service.AddUserResponse
import skirout.service.BatchAddUsers
import skirout.service.BatchAddUsersSummary
import skirout.service.ChatMessage
import skirout.service.GetUser
import skirout.service.GetUserResponse
import skirout.service.InvalidUserDetail
import skirout.service.SupportChat
import skirout.service.UserAddedEvent
import skirout.service.WatchUsers
import skirout.user.User
import java.time.Instant
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet

/** Per-call auth context populated from request headers by `authExtractor`. */
data class AuthContext(
    val callerName: String,
)

/** Builds a configured SkirRPC `RpcServer` with unary and streaming handlers. */
fun createUserRpcServer(quiet: Boolean = false): RpcServer<AuthContext> {
    val users = ConcurrentHashMap<Int, User>()
    val watchers = CopyOnWriteArraySet<(UserAddedEvent) -> Unit>()
    val pushScope = CoroutineScope(Dispatchers.Default + SupervisorJob())

    fun storeUser(user: User) {
        if (user.userId <= 0) {
            throw RpcException(
                code = RpcErrorCode.INVALID_ARGUMENT,
                message = "Invalid user_id: ${user.userId}",
                detail =
                    InvalidUserDetail.serializer.toJsonCode(
                        InvalidUserDetail(
                            field = "user_id",
                            reason = "user_id must be a positive integer",
                        ),
                    ),
            )
        }
        users[user.userId] = user
        val event =
            UserAddedEvent(
                user = user,
                addedAt = Instant.now(),
            )
        for (notify in watchers) {
            notify(event)
        }
    }

    val server =
        RpcServer<AuthContext>(
            basePath = "/myapi",
            responseCompression = "gzip",
            authExtractor = { headers, _ ->
                AuthContext(callerName = headers["x-client-name"] ?: "anonymous")
            },
        )

    // Unified interceptor wrapping both unary and streaming RPCs.
    if (!quiet) {
        server.use { call, next ->
            val startNanos = System.nanoTime()
            next(call.requests).onCompletion {
                val elapsedMs = (System.nanoTime() - startNanos) / 1_000_000.0
                val auth = call.context.auth as? AuthContext
                val caller = auth?.callerName ?: "anonymous"
                println(
                    "[${call.context.protocol.wireName}] ${call.context.method.name} " +
                        "from '$caller' finished in ${"%.1f".format(elapsedMs)}ms",
                )
            }
        }
    }

    // Report service-specific health (`checkHealth("users")`, `watchHealth("users")`, `/myapi/healthz?service=users`).
    server.setHealthStatus("users", ServingStatus.SERVING)

    // 1. Unary: AddUser
    server.addMethod(AddUser) { req, ctx ->
        storeUser(req.user)
        ctx.responseHeaders.set("x-handled-by", "rpc-server")
        ctx.responseTrailers.set("x-total-users", users.size.toString())
        AddUserResponse.partial()
    }

    // 2. Unary: GetUser
    server.addMethod(GetUser) { req, ctx ->
        ctx.responseHeaders.set("x-handled-by", "rpc-server")
        GetUserResponse(user = users[req.userId])
    }

    // 3. Response-streaming (push-writer style): WatchUsers
    // Uses `usingStreamWriter` because live events are pushed from a callback.
    server.addMethod(
        WatchUsers,
        usingStreamWriter { req, writer, ctx ->
            ctx.responseHeaders.set("x-stream-mode", "live")
            ctx.flushResponseHeaders()

            if (req.includeExisting) {
                for (existing in users.values) {
                    writer.write(
                        UserAddedEvent(
                            user = existing,
                            addedAt = Instant.now(),
                        ),
                    )
                }
            }

            val onUserAdded: (UserAddedEvent) -> Unit = { event ->
                pushScope.launch {
                    try {
                        writer.write(event)
                    } catch (_: Throwable) {
                        // Stream closed or cancelled.
                    }
                }
            }

            watchers.add(onUserAdded)
            try {
                // Keep the stream open until the client cancels or disconnects.
                ctx.awaitCancellation()
            } finally {
                watchers.remove(onUserAdded)
            }
        },
    )

    // 4. Request-streaming: BatchAddUsers
    server.addMethod(BatchAddUsers) { requests, ctx ->
        val addedIds = mutableListOf<Int>()
        requests.collect { user ->
            storeUser(user)
            addedIds.add(user.userId)
        }
        ctx.responseTrailers.set("x-total-users", users.size.toString())
        BatchAddUsersSummary(
            addedCount = addedIds.size,
            userIds = addedIds,
        )
    }

    // 5. Full-duplex bidirectional streaming (`flow` builder style): SupportChat
    server.addMethod(SupportChat) { messages, ctx ->
        flow {
            emit(
                ChatMessage(
                    sender = "bot",
                    text = "Welcome ${ctx.auth.callerName}! How can I help?",
                ),
            )
            messages.collect { incoming ->
                val knownUsers = users.size
                emit(
                    ChatMessage(
                        sender = "bot",
                        text =
                            "Echo to ${incoming.sender}: \"${incoming.text}\" " +
                                "(currently $knownUsers users stored)",
                    ),
                )
            }
        }
    }

    return server
}

fun main() =
    runBlocking {
        val server = createUserRpcServer()
        val addr = server.listen(port = 8787, host = "127.0.0.1")
        println("SkirRPC standalone server listening at ${addr.url}")
        println("  - Skir Studio:  ${addr.url}?studio")
        println("  - Method list:  ${addr.url}?list")
        println("  - Health probe: ${addr.url}/healthz?service=users")

        val stopSignal = CompletableDeferred<Unit>()
        Runtime.getRuntime().addShutdownHook(
            Thread {
                stopSignal.complete(Unit)
            },
        )

        stopSignal.await()
        println("\nDraining active RPCs and shutting down...")
        server.shutdown()
    }
