package examples;

import build.skir.service.Headers;
import build.skir.service.SimpleRpcClient;
import java.time.Duration;
import skirout.service.AddUserRequest;
import skirout.service.GetUserRequest;
import skirout.service.GetUserResponse;
import skirout.service.Methods;
import skirout.user.Constants;
import skirout.user.User;

/**
 * Sends unary RPCs over HTTP/1.1 using {@link SimpleRpcClient} ({@code build.skir:skir-client}),
 * which uses the standard JDK {@code HttpClient} with zero extra dependencies.
 *
 * <p>As an HTTP/1.1 SkirRPC client, {@link SimpleRpcClient} is compatible with BOTH:
 *
 * <ul>
 *   <li>Embedded HTTP/1.1 services ({@link StartService})
 *   <li>Standalone HTTP/2 {@code RpcServer} ({@link StandaloneServer} from {@code
 *       build.skir:skir-rpc})
 * </ul>
 *
 * <p>For streaming RPCs, HTTP/2 multiplexing, compression, interceptors, trailing headers, and
 * typed {@code RpcException} details, see {@link StreamingClient}.
 *
 * <p>Run with: {@code ./gradlew run -PmainClass=examples.SimpleClient}
 */
public final class SimpleClient {
  private SimpleClient() {}

  public static void runSimpleClientDemo(String serviceUrl) {
    try (SimpleRpcClient client =
        new SimpleRpcClient(
            serviceUrl, Headers.of("x-client-name", "simple-client"), Duration.ofSeconds(10))) {
      System.out.println("Adding 2 users: John Doe and Tarzan");

      client.invokeRemoteBlocking(
          Methods.ADD_USER,
          AddUserRequest.builder()
              .setUser(User.partialBuilder().setUserId(42).setName("John Doe").build())
              .build());

      client.invokeRemoteBlocking(
          Methods.ADD_USER, AddUserRequest.builder().setUser(Constants.TARZAN).build());

      System.out.println("Done");

      GetUserResponse foundUser =
          client.invokeRemoteBlocking(
              Methods.GET_USER, GetUserRequest.builder().setUserId(123).build());

      System.out.println("Found user: " + foundUser.user());
    }
  }

  public static void main(String[] args) {
    runSimpleClientDemo("http://localhost:8787/myapi");
  }
}
