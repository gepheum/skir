package examples

import build.skir.UnrecognizedValuesPolicy
import build.skir.rpc.CallOptions
import build.skir.rpc.LoadBalancingPolicy
import build.skir.rpc.ServingStatus
import build.skir.rpc.StreamingRpcClient
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import build.skir.service.Service
import build.skir.service.SimpleRpcClient
import com.google.common.truth.Truth.assertThat
import kotlin.Unit as KUnit
import kotlin.coroutines.EmptyCoroutineContext
import kotlinx.coroutines.BuildersKt
import kotlinx.coroutines.flow.FlowKt
import org.junit.jupiter.api.Assertions.assertThrows
import org.junit.jupiter.api.Test
import skirout.service.AddUser
import skirout.service.AddUserRequest
import skirout.service.BatchAddUsers
import skirout.service.BatchAddUsersSummary
import skirout.service.ChatMessage
import skirout.service.GetUser
import skirout.service.GetUserRequest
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
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import scala.collection.mutable.ListBuffer

class RpcTest:
  @Test
  def embeddedServiceDispatch(): Unit =
    val serviceImpl = new StartService.ServiceImpl()
    val skirService = new Service.Builder[StartService.RequestMetadata]()
      .addMethod(
        AddUser,
        (req, meta, continuation) => serviceImpl.addUser(req, meta, continuation),
      )
      .addMethod(
        GetUser,
        (req, meta, _) => serviceImpl.getUser(req, meta),
      )
      .build()

    val addBody = Seq(
      AddUser.name(),
      AddUser.number().toString,
      "",
      AddUser.requestSerializer().toJsonCode(AddUserRequest(user = TARZAN)),
    ).mkString(":")
    val addRaw = BuildersKt.runBlocking[Service.RawResponse](
      EmptyCoroutineContext.INSTANCE,
      (_, cont) => skirService.handleRequest(addBody, StartService.RequestMetadata(), cont),
    )
    assertThat(addRaw.statusCode()).isEqualTo(200)

    val getBody = Seq(
      GetUser.name(),
      GetUser.number().toString,
      "",
      GetUser.requestSerializer().toJsonCode(GetUserRequest(userId = TARZAN.userId)),
    ).mkString(":")
    val getRaw = BuildersKt.runBlocking[Service.RawResponse](
      EmptyCoroutineContext.INSTANCE,
      (_, cont) => skirService.handleRequest(getBody, StartService.RequestMetadata(), cont),
    )
    assertThat(getRaw.statusCode()).isEqualTo(200)

    val decoded = GetUser.responseSerializer().fromJsonCode(getRaw.data())
    assertThat(decoded.user.isDefined).isEqualTo(true)
    assertThat(decoded.user.get.name).isEqualTo("Tarzan")

  @Test
  def streamingAndSimpleClientsAgainstStandaloneServer(): Unit =
    val server = StandaloneServer.createUserRpcServer(quiet = true)
    val addr = server.listenBlocking(0, "127.0.0.1")
    val streamingClient = new StreamingRpcClient(
      addr.getUrl,
      Headers.of("x-client-name", "junit-h2"),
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
    val simpleClient = new SimpleRpcClient(
      addr.getUrl,
      Headers.of("x-client-name", "junit-simple"),
    )

    try
      // 1. Health check
      val health = BuildersKt.runBlocking[ServingStatus](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => streamingClient.checkHealth("users", CallOptions.DEFAULT, cont),
      )
      assertThat(health).isEqualTo(ServingStatus.SERVING)

      // 2. Unary + onHeaders / onTrailers
      val handledBy = new AtomicReference("")
      val totalUsers = new AtomicReference("")
      val opts = new CallOptions(
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        false,
        h => {
          handledBy.set(Option(h.get("x-handled-by")).getOrElse(""))
          KUnit.INSTANCE
        },
        t => {
          totalUsers.set(Option(t.get("x-total-users")).getOrElse(""))
          KUnit.INSTANCE
        },
      )
      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) =>
          streamingClient.invokeRemote(AddUser, AddUserRequest(user = TARZAN), opts, cont),
      )
      assertThat(handledBy.get).isEqualTo("rpc-server")
      assertThat(totalUsers.get).isEqualTo("1")

      // 3. SimpleRpcClient calling the same RpcServer over HTTP/1.1
      simpleClient.invokeRemoteBlocking(
        AddUser,
        AddUserRequest(user = User.partial(userId = 7, name = "Jane")),
      )
      val fromSimple = simpleClient.invokeRemoteBlocking(
        GetUser,
        GetUserRequest(userId = 7),
      )
      assertThat(fromSimple.user.isDefined).isEqualTo(true)
      assertThat(fromSimple.user.get.name).isEqualTo("Jane")

      // 4. Structured RpcException detail
      val err = assertThrows(
        classOf[RpcException],
        () =>
          BuildersKt.runBlocking(
            EmptyCoroutineContext.INSTANCE,
            (_, cont) =>
              streamingClient.invokeRemote(
                AddUser,
                AddUserRequest(user = User.partial(userId = 0, name = "Invalid")),
                CallOptions.DEFAULT,
                cont,
              ),
          ),
      )
      assertThat(err.code()).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
      assertThat(err.detail()).isNotEmpty()
      val detail = InvalidUserDetail.serializer.fromJsonCode(err.detail())
      assertThat(detail.field).isEqualTo("user_id")

      // 5. Request-streaming (BatchAddUsers)
      val batchSummary = BuildersKt.runBlocking[BatchAddUsersSummary](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) =>
          streamingClient.invokeRemote(
            BatchAddUsers,
            JList.of(
              User.partial(userId = 20, name = "Kala"),
              User.partial(userId = 21, name = "Terk"),
            ),
            CallOptions.DEFAULT,
            cont,
          ),
      )
      assertThat(batchSummary.addedCount).isEqualTo(2)
      assertThat(batchSummary.userIds).isEqualTo(Seq(20, 21))

      // 6. Response-streaming (WatchUsers)
      val liveStream = streamingClient.invokeRemote(
        WatchUsers,
        WatchUsersRequest(includeExisting = false),
        CallOptions.DEFAULT,
      )
      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => liveStream.headers(cont),
      )

      val addTask = CompletableFuture.runAsync(() => {
        BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (_, cont) =>
            streamingClient.invokeRemote(
              AddUser,
              AddUserRequest(user = User.partial(userId = 88, name = "Tantor")),
              CallOptions.DEFAULT,
              cont,
            ),
        )
      })

      val event = BuildersKt.runBlocking[UserAddedEvent](
        EmptyCoroutineContext.INSTANCE,
        (_, cont) => FlowKt.first(liveStream, cont),
      )
      addTask.join()
      assertThat(event.user.name).isEqualTo("Tantor")

      // 7. Full-duplex bidirectional streaming (SupportChat)
      val chat = streamingClient.openStream(SupportChat, CallOptions.DEFAULT)
      val replies = ListBuffer.empty[String]
      val sent = new AtomicBoolean(false)
      BuildersKt.runBlocking(
        EmptyCoroutineContext.INSTANCE,
        (_, cont) =>
          chat.collect(
            (msg, collectCont) => {
              replies += msg.text
              if sent.compareAndSet(false, true) then
                chat.write(ChatMessage(sender = "tester", text = "ping"), collectCont)
              else
                chat.end()
                KUnit.INSTANCE
            },
            cont,
          ),
      )
      assertThat(replies.size).isEqualTo(2)
      assertThat(replies(0)).contains("Welcome junit-h2!")
      assertThat(replies(1)).contains("""Echo to tester: "ping"""")
    finally
      streamingClient.close()
      simpleClient.close()
      server.shutdownBlocking(Duration.ofMillis(200))

  @Test
  def demoEntrypointsRunEndToEnd(): Unit =
    val server = StandaloneServer.createUserRpcServer(quiet = true)
    val addr = server.listenBlocking(0, "127.0.0.1")
    try
      StreamingClient.runStreamingClientDemo(addr.getUrl)
      SimpleClient.runSimpleClientDemo(addr.getUrl)
    finally server.shutdownBlocking(Duration.ofMillis(200))
