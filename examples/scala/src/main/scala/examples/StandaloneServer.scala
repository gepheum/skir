package examples

import build.skir.UnrecognizedValuesPolicy
import build.skir.rpc.RpcServer
import build.skir.rpc.ServerCallContext
import build.skir.rpc.ServerStreamWriter
import build.skir.rpc.ServingStatus
import build.skir.rpc.TypesKt
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlin.Unit as KUnit
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlinx.coroutines.BuildersKt
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.FlowKt
import kotlinx.coroutines.future.FutureKt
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
import skirout.service.WatchUsersRequest
import skirout.user.User
import java.time.Duration
import java.time.Instant
import java.util.Collections
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import scala.collection.mutable.ListBuffer
import scala.jdk.CollectionConverters.*

/**
 * Standalone HTTP/2 SkirRPC server (`RpcServer` from `build.skir:skir-rpc`),
 * backward-compatible with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
 *
 * All unary and streaming method descriptors (`AddUser`, `GetUser`,
 * `WatchUsers`, `BatchAddUsers`, `SupportChat`) are generated directly from
 * `skir-src/service.skir` by `npx skir gen`.
 *
 * Run with:
 *   ./gradlew run -PmainClass=examples.StandaloneServer
 *
 * Then in another terminal try either:
 *   ./gradlew run -PmainClass=examples.StreamingClient
 *   ./gradlew run -PmainClass=examples.SimpleClient
 */
object StandaloneServer:
  /** Per-call auth context populated from request headers by `authExtractor`. */
  final case class AuthContext(callerName: String)

  /** Builds a configured SkirRPC `RpcServer` with unary and streaming handlers. */
  def createUserRpcServer(quiet: Boolean = false): RpcServer[AuthContext] =
    val users = new ConcurrentHashMap[Int, User]()
    val watchers = new CopyOnWriteArraySet[UserAddedEvent => Unit]()
    val pushExecutor = Executors.newCachedThreadPool { r =>
      val t = new Thread(r, "watch-users-push")
      t.setDaemon(true)
      t
    }

    def storeUser(user: User): Unit =
      if user.userId <= 0 then
        throw new RpcException(
          RpcErrorCode.INVALID_ARGUMENT,
          s"Invalid user_id: ${user.userId}",
        ).withDetail(
          InvalidUserDetail.serializer.toJsonCode(
            InvalidUserDetail(
              field = "user_id",
              reason = "user_id must be a positive integer",
            ),
          ),
        )
      users.put(user.userId, user)
      val event = UserAddedEvent(user = user, addedAt = Instant.now())
      watchers.asScala.foreach(notify => notify(event))

    val server = new RpcServer[AuthContext](
      "/myapi",
      (headers: Headers, _: ServerCallContext[AuthContext], _: Continuation[? >: AuthContext]) =>
        AuthContext(Option(headers.get("x-client-name")).getOrElse("anonymous")),
      Collections.emptyList(),
      "gzip",
      256,
      Collections.emptyList(),
      UnrecognizedValuesPolicy.DROP,
      128,
      _ => java.lang.Boolean.FALSE,
      null,
      null,
      4 * 1024 * 1024,
      4 * 1024 * 1024,
      256,
      true,
      true,
      "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
      true,
    )

    // Unified interceptor wrapping both unary and streaming RPCs.
    if !quiet then
      server.use { (call, next) =>
        val startNanos = System.nanoTime()
        FlowKt.onCompletion(
          next.invoke(call.getRequests),
          (_, _, _) => {
            val elapsedMs = (System.nanoTime() - startNanos) / 1_000_000.0
            val caller = call.getContext.getAuth match
              case auth: AuthContext => auth.callerName
              case _                 => "anonymous"
            println(
              f"[${call.getContext.getProtocol.getWireName}] ${call.getContext.getMethod.name()} " +
                f"from '$caller' finished in $elapsedMs%.1fms",
            )
            KUnit.INSTANCE
          },
        )
      }

    // Report service-specific health (`checkHealth("users")`, `/myapi/healthz?service=users`).
    server.setHealthStatus("users", ServingStatus.SERVING)

    // 1. Unary: AddUser
    server.addMethod(
      AddUser,
      (req, ctx, _) => {
        storeUser(req.user)
        ctx.getResponseHeaders.set("x-handled-by", "rpc-server")
        ctx.getResponseTrailers.set("x-total-users", users.size.toString)
        AddUserResponse.default
      },
    )

    // 2. Unary: GetUser
    server.addMethod(
      GetUser,
      (req, ctx, _) => {
        ctx.getResponseHeaders.set("x-handled-by", "rpc-server")
        GetUserResponse.partial(user = Option(users.get(req.userId)))
      },
    )

    // 3. Response-streaming (push-writer style): WatchUsers
    server.addMethod(
      WatchUsers,
      TypesKt.usingStreamWriter[WatchUsersRequest, UserAddedEvent, AuthContext](
        16,
        (req, writer, ctx, cont) => {
          val done = CompletableFuture.supplyAsync(
            () => {
              ctx.getResponseHeaders.set("x-stream-mode", "live")
              ctx.flushResponseHeaders()

              if req.includeExisting then
                users.values.asScala.foreach { existing =>
                  writeBlocking(writer, UserAddedEvent(user = existing, addedAt = Instant.now()))
                }

              val onUserAdded: UserAddedEvent => Unit = event =>
                pushExecutor.execute(() => {
                  try writeBlocking(writer, event)
                  catch case _: Throwable => () // Stream closed or cancelled.
                })

              watchers.add(onUserAdded)
              try
                // Keep the stream open until the client cancels or disconnects.
                BuildersKt.runBlocking(
                  EmptyCoroutineContext.INSTANCE,
                  (_, c) => ctx.awaitCancellation(c),
                )
              finally watchers.remove(onUserAdded)
              KUnit.INSTANCE
            },
            pushExecutor,
          )
          FutureKt.await(done, cont)
        },
      ),
    )

    // 4. Request-streaming: BatchAddUsers
    server.addMethod(
      BatchAddUsers,
      (requests, ctx, cont) => {
        val future = CompletableFuture.supplyAsync(
          () => {
            val addedIds = ListBuffer.empty[Int]
            BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE,
              (_, c) =>
                requests.collect(
                  (user, _) => {
                    storeUser(user)
                    addedIds += user.userId
                    KUnit.INSTANCE
                  },
                  c,
                ),
            )
            ctx.getResponseTrailers.set("x-total-users", users.size.toString)
            BatchAddUsersSummary(
              addedCount = addedIds.size,
              userIds = addedIds.toSeq,
            )
          },
          pushExecutor,
        )
        FutureKt.await(future, cont)
      },
    )

    // 5. Full-duplex bidirectional streaming: SupportChat
    server.addMethod(
      SupportChat,
      TypesKt.usingStreamWriter[Flow[? <: ChatMessage], ChatMessage, AuthContext](
        16,
        (messages, writer, ctx, cont) => {
          val done = CompletableFuture.supplyAsync(
            () => {
              writeBlocking(
                writer,
                ChatMessage(
                  sender = "bot",
                  text = s"Welcome ${ctx.getAuth.callerName}! How can I help?",
                ),
              )
              BuildersKt.runBlocking(
                EmptyCoroutineContext.INSTANCE,
                (_, c) =>
                  messages.collect(
                    (incoming, collectCont) => {
                      val knownUsers = users.size
                      val reply = ChatMessage(
                        sender = "bot",
                        text =
                          s"""Echo to ${incoming.sender}: "${incoming.text}" """ +
                            s"(currently $knownUsers users stored)",
                      )
                      writer.write(reply, collectCont)
                    },
                    c,
                  ),
              )
              KUnit.INSTANCE
            },
            pushExecutor,
          )
          FutureKt.await(done, cont)
        },
      ),
    )

    server

  private def writeBlocking[T](writer: ServerStreamWriter[? >: T], message: T): Unit =
    BuildersKt.runBlocking(
      EmptyCoroutineContext.INSTANCE,
      (_, c) => writer.write(message, c),
    )

  def main(args: Array[String]): Unit =
    val server = createUserRpcServer(quiet = false)
    val addr = server.listenBlocking(8787, "127.0.0.1")
    println(s"SkirRPC standalone server listening at ${addr.getUrl}")
    println(s"  - Skir Studio:  ${addr.getUrl}?studio")
    println(s"  - Method list:  ${addr.getUrl}?list")
    println(s"  - Health probe: ${addr.getUrl}/healthz?service=users")

    val stopLatch = new CountDownLatch(1)
    Runtime.getRuntime.addShutdownHook(new Thread(() => stopLatch.countDown()))
    stopLatch.await()

    println("\nDraining active RPCs and shutting down...")
    server.shutdownBlocking(Duration.ofSeconds(5))
