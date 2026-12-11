package examples

import build.skir.UnrecognizedValuesPolicy
import build.skir.rpc.CallOptions
import build.skir.rpc.LoadBalancingPolicy
import build.skir.rpc.ServingStatus
import build.skir.rpc.StreamingRpcClient
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import kotlin.Unit as KUnit
import kotlin.coroutines.EmptyCoroutineContext
import kotlinx.coroutines.BuildersKt
import kotlinx.coroutines.flow.FlowKt
import skirout.service.AddUser
import skirout.service.AddUserRequest
import skirout.service.BatchAddUsers
import skirout.service.BatchAddUsersSummary
import skirout.service.ChatMessage
import skirout.service.GetUser
import skirout.service.GetUserRequest
import skirout.service.GetUserResponse
import skirout.service.InvalidUserDetail
import skirout.service.SupportChat
import skirout.service.UserAddedEvent
import skirout.service.WatchUsers
import skirout.service.WatchUsersRequest
import skirout.user.TARZAN
import skirout.user.User
import java.time.Duration
import java.util.Collections
import java.util.List as JList
import java.util.concurrent.CompletableFuture
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/**
 * Scala HTTP/2 SkirRPC client (`StreamingRpcClient` from `build.skir:skir-rpc`).
 *
 * Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection using
 * generated descriptors from `skirout.service`:
 *   1. Built-in health check (`checkHealth`)
 *   2. Unary RPCs (`AddUser`, `GetUser`) with headers, timeouts, and
 *      `onHeaders` / `onTrailers` callbacks
 *   3. Structured `RpcException` handling + typed `InvalidUserDetail` decoding
 *   4. Request-streaming RPC (`BatchAddUsers`) via both `invokeRemote` and `openStream`
 *   5. Real-time response-streaming RPC (`WatchUsers`) with automatic cancellation
 *   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `openStream`
 *
 * Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
 *   ./gradlew run -PmainClass=examples.StandaloneServer
 *
 * Then run:
 *   ./gradlew run -PmainClass=examples.StreamingClient
 */
object StreamingClient:
  def runStreamingClientDemo(serviceUrl: String = "http://127.0.0.1:8787/myapi"): Unit =
    val client = new StreamingRpcClient(
      serviceUrl,
      Headers.of("x-client-name", "scala-h2-client"),
      Collections.emptyList(),
      "gzip",
      256,
      Collections.emptyList(),
      Duration.ofSeconds(5),
      false,
      null,
      LoadBalancingPolicy.ROUND_ROBIN,
      Duration.ofSeconds(30),
      null,
      null,
      Duration.ofSeconds(5),
      null,
      UnrecognizedValuesPolicy.KEEP,
      4 * 1024 * 1024,
      4 * 1024 * 1024,
      4,
    )

    try
      // 1. Built-in health check
      val health = BuildersKt.runBlocking[ServingStatus](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => client.checkHealth("users", CallOptions.DEFAULT, cont),
      )
      println(s"1. Health status of 'users': $health")

      // 2. Unary RPCs with response headers & trailers
      val totalUsersTrailer = new AtomicReference("?")
      val addOptions = new CallOptions(
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        false,
        headers => {
          val handledBy = Option(headers.get("x-handled-by")).getOrElse("?")
          println(s"2. AddUser handled by: $handledBy")
          KUnit.INSTANCE
        },
        trailers => {
          totalUsersTrailer.set(Option(trailers.get("x-total-users")).getOrElse("?"))
          KUnit.INSTANCE
        },
      )

      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) =>
          client.invokeRemote(AddUser, AddUserRequest(user = TARZAN), addOptions, cont),
      )

      val fetched = BuildersKt.runBlocking[GetUserResponse](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) =>
          client.invokeRemote(
            GetUser,
            GetUserRequest(userId = TARZAN.userId),
            CallOptions.DEFAULT,
            cont,
          ),
      )
      println(
        s"   Retrieved user: ${fetched.user.map(_.name).orNull} " +
          s"(total users trailer: ${totalUsersTrailer.get})",
      )

      // 3. Structured `RpcException` with JSON detail payload
      try
        BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (_, cont) =>
            client.invokeRemote(
              AddUser,
              AddUserRequest(user = User.partial(userId = 0, name = "Invalid")),
              CallOptions.DEFAULT,
              cont,
            ),
        )
      catch
        case err: RpcException if err.code() == RpcErrorCode.INVALID_ARGUMENT =>
          val detail =
            if err.detail().nonEmpty then
              Some(InvalidUserDetail.serializer.fromJsonCode(err.detail()))
            else None
          println(
            s"""3. Caught expected ${err.code().code()}: "${err.getMessage}" -> """ +
              s"detail: field='${detail.map(_.field).orNull}', reason='${detail.map(_.reason).orNull}'",
          )

      // 4. Request-streaming RPC (`BatchAddUsers`)
      // Option A: pass an Iterable directly to `client.invokeRemote`
      val summary1 = BuildersKt.runBlocking[BatchAddUsersSummary](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) =>
          client.invokeRemote(
            BatchAddUsers,
            JList.of(
              User.partial(userId = 10, name = "Jane Porter"),
              User.partial(userId = 11, name = "Professor Porter"),
            ),
            CallOptions.DEFAULT,
            cont,
          ),
      )
      println(
        s"4a. BatchAddUsers (iterable): added ${summary1.addedCount} users " +
          s"(${summary1.userIds.mkString(", ")})",
      )

      // Option B: push messages imperatively with `client.openStream`
      val upload = client.openStream(BatchAddUsers, CallOptions.DEFAULT)
      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => upload.write(User.partial(userId = 12, name = "Kala"), cont),
      )
      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => upload.write(User.partial(userId = 13, name = "Terk"), cont),
      )
      upload.end()
      val summary2 = BuildersKt.runBlocking[BatchAddUsersSummary](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => upload.response(cont),
      )
      println(
        s"4b. BatchAddUsers (openStream): added ${summary2.addedCount} users " +
          s"(${summary2.userIds.mkString(", ")})",
      )

      // 5. Response-streaming RPC (`WatchUsers`)
      val watchCall = client.invokeRemote(
        WatchUsers,
        WatchUsersRequest(includeExisting = false),
        CallOptions.DEFAULT,
      )
      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => watchCall.headers(cont),
      )

      val insertTask = CompletableFuture.runAsync(() => {
        BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (_, cont) =>
            client.invokeRemote(
              AddUser,
              AddUserRequest(user = User.partial(userId = 99, name = "Tantor")),
              CallOptions.DEFAULT,
              cont,
            ),
        )
      })

      // Collecting with `FlowKt.first` automatically cancels the HTTP/2 stream!
      val event = BuildersKt.runBlocking[UserAddedEvent](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => FlowKt.first(watchCall, cont),
      )
      println(
        s"5. WatchUsers live event: user #${event.user.userId} " +
          s"(${event.user.name}) added at ${event.addedAt}",
      )
      insertTask.join()

      // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
      val chat = client.openStream(SupportChat, CallOptions.DEFAULT)
      val outgoingMessages = Seq("Hi there!", "Are my users saved?")
      val outIdx = new AtomicInteger(0)

      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) =>
          chat.collect(
            (reply, collectCont) => {
              println(s"6. SupportChat [${reply.sender}]: ${reply.text}")
              val idx = outIdx.getAndIncrement()
              if idx < outgoingMessages.length then
                chat.write(
                  ChatMessage(sender = "alice", text = outgoingMessages(idx)),
                  collectCont,
                )
              else
                chat.end()
                KUnit.INSTANCE
            },
            cont,
          ),
      )
    finally client.close()

  def main(args: Array[String]): Unit =
    runStreamingClientDemo()
