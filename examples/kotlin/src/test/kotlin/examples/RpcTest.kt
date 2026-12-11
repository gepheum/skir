package examples

import build.skir.rpc.CallOptions
import build.skir.rpc.ServingStatus
import build.skir.rpc.StreamingRpcClient
import build.skir.service.Headers
import build.skir.service.RpcErrorCode
import build.skir.service.RpcException
import build.skir.service.Service
import build.skir.service.SimpleRpcClient
import com.google.common.truth.Truth.assertThat
import examples.rpc.createUserRpcServer
import examples.rpc.runSimpleClientDemo
import examples.rpc.runStreamingClientDemo
import examples.startservice.RequestMetadata
import examples.startservice.ServiceImpl
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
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

class RpcTest {
    @Test
    fun embeddedServiceDispatch() =
        runBlocking {
            val serviceImpl = ServiceImpl()
            val skirService =
                Service.Builder<RequestMetadata>()
                    .addMethod(AddUser) { req, meta -> serviceImpl.addUser(req, meta) }
                    .addMethod(GetUser) { req, _ -> serviceImpl.getUser(req) }
                    .build()

            val addBody =
                listOf(
                    AddUser.name,
                    AddUser.number.toString(),
                    "",
                    AddUser.requestSerializer.toJsonCode(AddUserRequest(user = TARZAN)),
                ).joinToString(":")
            val addRaw = skirService.handleRequest(addBody, RequestMetadata(isAdmin = false))
            assertThat(addRaw.statusCode).isEqualTo(200)

            val getBody =
                listOf(
                    GetUser.name,
                    GetUser.number.toString(),
                    "",
                    GetUser.requestSerializer.toJsonCode(GetUserRequest(userId = TARZAN.userId)),
                ).joinToString(":")
            val getRaw = skirService.handleRequest(getBody, RequestMetadata(isAdmin = false))
            assertThat(getRaw.statusCode).isEqualTo(200)

            val decoded = GetUser.responseSerializer.fromJsonCode(getRaw.data)
            assertThat(decoded.user).isNotNull()
            assertThat(decoded.user!!.name).isEqualTo("Tarzan")
        }

    @Test
    fun streamingAndSimpleClientsAgainstStandaloneServer() =
        runBlocking {
            val server = createUserRpcServer(quiet = true)
            val addr = server.listen(port = 0, host = "127.0.0.1")
            val streamingClient =
                StreamingRpcClient(
                    url = addr.url,
                    defaultHeaders = Headers.of("x-client-name" to "junit-h2"),
                    requestCompression = "gzip",
                )
            val simpleClient =
                SimpleRpcClient(
                    serviceUrl = addr.url,
                    defaultHeaders = Headers.of("x-client-name" to "junit-simple"),
                )

            try {
                // 1. Health check
                assertThat(streamingClient.checkHealth("users")).isEqualTo(ServingStatus.SERVING)

                // 2. Unary + onHeaders / onTrailers
                var handledBy = ""
                var totalUsers = ""
                streamingClient.invokeRemote(
                    AddUser,
                    AddUserRequest(user = TARZAN),
                    CallOptions(
                        onHeaders = { h -> handledBy = h["x-handled-by"] ?: "" },
                        onTrailers = { t -> totalUsers = t["x-total-users"] ?: "" },
                    ),
                )
                assertThat(handledBy).isEqualTo("rpc-server")
                assertThat(totalUsers).isEqualTo("1")

                // 3. SimpleRpcClient calling the same RpcServer over HTTP/1.1
                simpleClient.invokeRemote(
                    AddUser,
                    AddUserRequest(user = User.partial(userId = 7, name = "Jane")),
                )
                val fromSimple =
                    simpleClient.invokeRemote(
                        GetUser,
                        GetUserRequest(userId = 7),
                    )
                assertThat(fromSimple.user).isNotNull()
                assertThat(fromSimple.user!!.name).isEqualTo("Jane")

                // 4. Structured RpcException detail
                val err =
                    assertThrows<RpcException> {
                        streamingClient.invokeRemote(
                            AddUser,
                            AddUserRequest(user = User.partial(userId = 0, name = "Invalid")),
                        )
                    }
                assertThat(err.code).isEqualTo(RpcErrorCode.INVALID_ARGUMENT)
                assertThat(err.detail).isNotEmpty()
                val detail = InvalidUserDetail.serializer.fromJsonCode(err.detail)
                assertThat(detail.field).isEqualTo("user_id")

                // 5. Request-streaming (BatchAddUsers)
                val batchSummary =
                    streamingClient.invokeRemote(
                        BatchAddUsers,
                        listOf(
                            User.partial(userId = 20, name = "Kala"),
                            User.partial(userId = 21, name = "Terk"),
                        ),
                    )
                assertThat(batchSummary.addedCount).isEqualTo(2)
                assertThat(batchSummary.userIds).containsExactly(20, 21).inOrder()

                // 6. Response-streaming (WatchUsers)
                coroutineScope {
                    val liveStream =
                        streamingClient.invokeRemote(
                            WatchUsers,
                            WatchUsersRequest(includeExisting = false),
                        )
                    liveStream.headers()

                    val addTask =
                        async {
                            streamingClient.invokeRemote(
                                AddUser,
                                AddUserRequest(user = User.partial(userId = 88, name = "Tantor")),
                            )
                        }

                    val event = liveStream.first()
                    addTask.await()
                    assertThat(event.user.name).isEqualTo("Tantor")
                }

                // 7. Full-duplex bidirectional streaming (SupportChat)
                val chat = streamingClient.openStream(SupportChat)
                val replies = mutableListOf<String>()
                var sent = false
                chat.collect { msg ->
                    replies.add(msg.text)
                    if (!sent) {
                        sent = true
                        chat.write(ChatMessage(sender = "tester", text = "ping"))
                    } else {
                        chat.end()
                    }
                }
                assertThat(replies).hasSize(2)
                assertThat(replies[0]).contains("Welcome junit-h2!")
                assertThat(replies[1]).contains("Echo to tester: \"ping\"")
            } finally {
                streamingClient.close()
                simpleClient.close()
                server.shutdown(Duration.ofMillis(200))
            }
        }

    @Test
    fun demoEntrypointsRunEndToEnd() =
        runBlocking {
            val server = createUserRpcServer(quiet = true)
            val addr = server.listen(port = 0, host = "127.0.0.1")
            try {
                runStreamingClientDemo(addr.url)
                runSimpleClientDemo(addr.url)
            } finally {
                server.shutdown(Duration.ofMillis(200))
            }
        }
}
