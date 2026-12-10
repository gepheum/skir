/**
 * Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`build.skir:skir-client`),
 * which uses the standard JDK `HttpClient` with zero extra dependencies.
 *
 * As an HTTP/1.1 SkirRPC client, `SimpleRpcClient` is compatible with BOTH:
 *   - Embedded HTTP/1.1 services (`StartService.kt`)
 *   - Standalone HTTP/2 `RpcServer` (`StandaloneServer.kt` from `build.skir:skir-rpc`)
 *
 * For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing
 * headers, and typed `RpcException` details, see `StreamingClient.kt`.
 *
 * Run with:
 *   ./gradlew run -PmainClass=examples.rpc.SimpleClientKt
 */

package examples.rpc

import build.skir.service.Headers
import build.skir.service.SimpleRpcClient
import kotlinx.coroutines.runBlocking
import skirout.service.AddUser
import skirout.service.AddUserRequest
import skirout.service.GetUser
import skirout.service.GetUserRequest
import skirout.user.TARZAN
import skirout.user.User
import java.time.Duration

suspend fun runSimpleClientDemo(serviceUrl: String = "http://localhost:8787/myapi") {
    SimpleRpcClient(
        serviceUrl = serviceUrl,
        defaultHeaders = Headers.of("x-client-name" to "simple-client"),
        defaultTimeout = Duration.ofSeconds(10),
    ).use { client ->
        println("Adding 2 users: John Doe and Tarzan")

        client.invokeRemote(
            AddUser,
            AddUserRequest(
                user =
                    User.partial(
                        userId = 42,
                        name = "John Doe",
                    ),
            ),
        )

        client.invokeRemote(
            AddUser,
            AddUserRequest(user = TARZAN),
        )

        println("Done")

        val foundUser =
            client.invokeRemote(
                GetUser,
                GetUserRequest(userId = 123),
            )

        println("Found user: ${foundUser.user}")
    }
}

fun main() =
    runBlocking {
        runSimpleClientDemo()
    }
