package examples

import build.skir.service.Headers
import build.skir.service.SimpleRpcClient
import skirout.service.AddUser
import skirout.service.AddUserRequest
import skirout.service.GetUser
import skirout.service.GetUserRequest
import skirout.user.TARZAN
import skirout.user.User
import java.time.Duration

/**
 * Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`build.skir:skir-client`),
 * which uses the standard JDK `HttpClient` with zero extra dependencies.
 *
 * As an HTTP/1.1 SkirRPC client, `SimpleRpcClient` is compatible with BOTH:
 *   - Embedded HTTP/1.1 services (`StartService.scala`)
 *   - Standalone HTTP/2 `RpcServer` (`StandaloneServer.scala` from `build.skir:skir-rpc`)
 *
 * For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
 * headers, and typed `RpcException` details, see `StreamingClient.scala`.
 *
 * Run with:
 *   ./gradlew run -PmainClass=examples.SimpleClient
 */
object SimpleClient:
  def runSimpleClientDemo(serviceUrl: String = "http://localhost:8787/myapi"): Unit =
    val client = new SimpleRpcClient(
      serviceUrl,
      Headers.of("x-client-name", "simple-client"),
      Duration.ofSeconds(10),
    )
    try
      println("Adding 2 users: John Doe and Tarzan")

      client.invokeRemoteBlocking(
        AddUser,
        AddUserRequest(
          user = User.partial(userId = 42, name = "John Doe"),
        ),
      )

      client.invokeRemoteBlocking(
        AddUser,
        AddUserRequest(user = TARZAN),
      )

      println("Done")

      val foundUser = client.invokeRemoteBlocking(
        GetUser,
        GetUserRequest(userId = 123),
      )

      println(s"Found user: ${foundUser.user}")
    finally client.close()

  def main(args: Array[String]): Unit =
    runSimpleClientDemo()
