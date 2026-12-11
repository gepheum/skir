package examples;

import build.skir.UnrecognizedValuesPolicy;
import build.skir.rpc.BidiDuplexCall;
import build.skir.rpc.CallOptions;
import build.skir.rpc.ClientWritableCall;
import build.skir.rpc.LoadBalancingPolicy;
import build.skir.rpc.ServerStreamingCall;
import build.skir.rpc.ServingStatus;
import build.skir.rpc.StreamingRpcClient;
import build.skir.service.Headers;
import build.skir.service.RpcErrorCode;
import build.skir.service.RpcException;
import java.time.Duration;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import java.util.stream.Collectors;
import kotlin.Unit;
import kotlin.coroutines.EmptyCoroutineContext;
import kotlinx.coroutines.BuildersKt;
import kotlinx.coroutines.flow.FlowKt;
import skirout.service.AddUserRequest;
import skirout.service.BatchAddUsersSummary;
import skirout.service.ChatMessage;
import skirout.service.GetUserRequest;
import skirout.service.GetUserResponse;
import skirout.service.InvalidUserDetail;
import skirout.service.Methods;
import skirout.service.UserAddedEvent;
import skirout.service.WatchUsersRequest;
import skirout.user.Constants;
import skirout.user.User;

/**
 * Java HTTP/2 SkirRPC client ({@link StreamingRpcClient} from {@code build.skir:skir-rpc}).
 *
 * <p>Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection using generated descriptors
 * from {@link Methods}:
 *
 * <ol>
 *   <li>Built-in health check ({@code checkHealth})
 *   <li>Unary RPCs ({@code AddUser}, {@code GetUser}) with headers, timeouts, and {@code
 *       onHeaders}/{@code onTrailers} callbacks
 *   <li>Structured {@link RpcException} handling + typed {@link InvalidUserDetail} decoding
 *   <li>Request-streaming RPC ({@code BatchAddUsers}) via both {@code invokeRemote} and {@code
 *       openStream}
 *   <li>Real-time response-streaming RPC ({@code WatchUsers}) with automatic cancellation
 *   <li>Full-duplex bidirectional-streaming RPC ({@code SupportChat}) via {@code openStream}
 * </ol>
 *
 * <p>Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal: {@code
 * ./gradlew run -PmainClass=examples.StandaloneServer}
 *
 * <p>Then run: {@code ./gradlew run -PmainClass=examples.StreamingClient}
 */
public final class StreamingClient {
  private StreamingClient() {}

  public static void runStreamingClientDemo(String serviceUrl) throws Exception {
    try (StreamingRpcClient client =
        new StreamingRpcClient(
            serviceUrl,
            Headers.of("x-client-name", "java-h2-client"),
            List.of(),
            "gzip",
            256,
            List.of(),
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
            4)) {
      // 1. Built-in health check
      ServingStatus health =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE,
              (scope, cont) -> client.checkHealth("users", CallOptions.DEFAULT, cont));
      System.out.println("1. Health status of 'users': " + health);

      // 2. Unary RPCs with response headers & trailers
      AtomicReference<String> totalUsersTrailer = new AtomicReference<>("?");
      CallOptions addOptions =
          new CallOptions(
              null,
              null,
              null,
              null,
              null,
              null,
              null,
              false,
              headers -> {
                String handledBy = headers.get("x-handled-by");
                System.out.println(
                    "2. AddUser handled by: " + (handledBy != null ? handledBy : "?"));
                return Unit.INSTANCE;
              },
              trailers -> {
                String total = trailers.get("x-total-users");
                totalUsersTrailer.set(total != null ? total : "?");
                return Unit.INSTANCE;
              });

      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (scope, cont) ->
              client.invokeRemote(
                  Methods.ADD_USER,
                  AddUserRequest.builder().setUser(Constants.TARZAN).build(),
                  addOptions,
                  cont));

      GetUserResponse fetched =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE,
              (scope, cont) ->
                  client.invokeRemote(
                      Methods.GET_USER,
                      GetUserRequest.builder().setUserId(Constants.TARZAN.userId()).build(),
                      CallOptions.DEFAULT,
                      cont));
      String fetchedName = fetched.user().map(User::name).orElse(null);
      System.out.println(
          "   Retrieved user: "
              + fetchedName
              + " (total users trailer: "
              + totalUsersTrailer.get()
              + ")");

      // 3. Structured `RpcException` with JSON detail payload
      try {
        BuildersKt.runBlocking(
            EmptyCoroutineContext.INSTANCE,
            (scope, cont) ->
                client.invokeRemote(
                    Methods.ADD_USER,
                    AddUserRequest.builder()
                        .setUser(User.partialBuilder().setUserId(0).setName("Invalid").build())
                        .build(),
                    CallOptions.DEFAULT,
                    cont));
      } catch (RpcException err) {
        if (err.code() == RpcErrorCode.INVALID_ARGUMENT) {
          InvalidUserDetail detail =
              !err.detail().isEmpty()
                  ? InvalidUserDetail.SERIALIZER.fromJsonCode(err.detail())
                  : null;
          System.out.println(
              "3. Caught expected "
                  + err.code().code()
                  + ": \""
                  + err.getMessage()
                  + "\" -> detail: field='"
                  + (detail != null ? detail.field() : null)
                  + "', reason='"
                  + (detail != null ? detail.reason() : null)
                  + "'");
        } else {
          throw err;
        }
      }

      // 4. Request-streaming RPC (`BatchAddUsers`)
      // Option A: pass an Iterable directly to `client.invokeRemote`
      BatchAddUsersSummary summary1 =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE,
              (scope, cont) ->
                  client.invokeRemote(
                      Methods.BATCH_ADD_USERS,
                      List.of(
                          User.partialBuilder().setUserId(10).setName("Jane Porter").build(),
                          User.partialBuilder().setUserId(11).setName("Professor Porter").build()),
                      CallOptions.DEFAULT,
                      cont));
      String ids1 =
          summary1.userIds().stream().map(String::valueOf).collect(Collectors.joining(", "));
      System.out.println(
          "4a. BatchAddUsers (iterable): added " + summary1.addedCount() + " users (" + ids1 + ")");

      // Option B: push messages imperatively with `client.openStream`
      ClientWritableCall<User, BatchAddUsersSummary> upload =
          client.openStream(Methods.BATCH_ADD_USERS, CallOptions.DEFAULT);
      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (scope, cont) ->
              upload.write(User.partialBuilder().setUserId(12).setName("Kala").build(), cont));
      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (scope, cont) ->
              upload.write(User.partialBuilder().setUserId(13).setName("Terk").build(), cont));
      upload.end();
      BatchAddUsersSummary summary2 =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE, (scope, cont) -> upload.response(cont));
      String ids2 =
          summary2.userIds().stream().map(String::valueOf).collect(Collectors.joining(", "));
      System.out.println(
          "4b. BatchAddUsers (openStream): added "
              + summary2.addedCount()
              + " users ("
              + ids2
              + ")");

      // 5. Response-streaming RPC (`WatchUsers`)
      ServerStreamingCall<UserAddedEvent> watchCall =
          client.invokeRemote(
              Methods.WATCH_USERS,
              WatchUsersRequest.builder().setIncludeExisting(false).build(),
              CallOptions.DEFAULT);
      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE, (scope, cont) -> watchCall.headers(cont));

      CompletableFuture<Void> insertTask =
          CompletableFuture.runAsync(
              () -> {
                try {
                  BuildersKt.runBlocking(
                      EmptyCoroutineContext.INSTANCE,
                      (scope, cont) ->
                          client.invokeRemote(
                              Methods.ADD_USER,
                              AddUserRequest.builder()
                                  .setUser(
                                      User.partialBuilder().setUserId(99).setName("Tantor").build())
                                  .build(),
                              CallOptions.DEFAULT,
                              cont));
                } catch (InterruptedException e) {
                  Thread.currentThread().interrupt();
                }
              });

      // Collecting with `FlowKt.first` automatically cancels the HTTP/2 stream!
      UserAddedEvent event =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE, (scope, cont) -> FlowKt.first(watchCall, cont));
      System.out.println(
          "5. WatchUsers live event: user #"
              + event.user().userId()
              + " ("
              + event.user().name()
              + ") added at "
              + event.addedAt());
      insertTask.join();

      // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
      BidiDuplexCall<ChatMessage, ChatMessage> chat =
          client.openStream(Methods.SUPPORT_CHAT, CallOptions.DEFAULT);
      List<String> outgoingMessages = List.of("Hi there!", "Are my users saved?");
      AtomicInteger outIdx = new AtomicInteger(0);

      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (scope, cont) ->
              chat.collect(
                  (reply, collectCont) -> {
                    System.out.println("6. SupportChat [" + reply.sender() + "]: " + reply.text());
                    int idx = outIdx.getAndIncrement();
                    if (idx < outgoingMessages.size()) {
                      return chat.write(
                          ChatMessage.builder()
                              .setSender("alice")
                              .setText(outgoingMessages.get(idx))
                              .build(),
                          collectCont);
                    } else {
                      chat.end();
                      return Unit.INSTANCE;
                    }
                  },
                  cont));
    }
  }

  public static void main(String[] args) throws Exception {
    runStreamingClientDemo("http://127.0.0.1:8787/myapi");
  }
}
