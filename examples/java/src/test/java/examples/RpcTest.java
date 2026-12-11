package examples;

import static com.google.common.truth.Truth.assertThat;
import static org.junit.jupiter.api.Assertions.assertThrows;

import build.skir.UnrecognizedValuesPolicy;
import build.skir.rpc.BidiDuplexCall;
import build.skir.rpc.BoundServerAddress;
import build.skir.rpc.CallOptions;
import build.skir.rpc.LoadBalancingPolicy;
import build.skir.rpc.RpcServer;
import build.skir.rpc.ServerStreamingCall;
import build.skir.rpc.ServingStatus;
import build.skir.rpc.StreamingRpcClient;
import build.skir.service.Headers;
import build.skir.service.RpcErrorCode;
import build.skir.service.RpcException;
import build.skir.service.Service;
import build.skir.service.SimpleRpcClient;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;
import kotlin.Unit;
import kotlin.coroutines.EmptyCoroutineContext;
import kotlinx.coroutines.BuildersKt;
import kotlinx.coroutines.flow.FlowKt;
import org.junit.jupiter.api.Test;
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

class RpcTest {
  @Test
  void embeddedServiceDispatch() throws Exception {
    Service<StartService.RequestMetadata> skirService = new StartService().skirService();

    String addBody =
        String.join(
            ":",
            Methods.ADD_USER.name(),
            String.valueOf(Methods.ADD_USER.number()),
            "",
            Methods.ADD_USER
                .requestSerializer()
                .toJsonCode(AddUserRequest.builder().setUser(Constants.TARZAN).build()));
    Service.RawResponse addRaw =
        BuildersKt.runBlocking(
            EmptyCoroutineContext.INSTANCE,
            (scope, cont) ->
                skirService.handleRequest(addBody, new StartService.RequestMetadata(), cont));
    assertThat(addRaw.statusCode()).isEqualTo(200);

    String getBody =
        String.join(
            ":",
            Methods.GET_USER.name(),
            String.valueOf(Methods.GET_USER.number()),
            "",
            Methods.GET_USER
                .requestSerializer()
                .toJsonCode(GetUserRequest.builder().setUserId(Constants.TARZAN.userId()).build()));
    Service.RawResponse getRaw =
        BuildersKt.runBlocking(
            EmptyCoroutineContext.INSTANCE,
            (scope, cont) ->
                skirService.handleRequest(getBody, new StartService.RequestMetadata(), cont));
    assertThat(getRaw.statusCode()).isEqualTo(200);

    GetUserResponse decoded = Methods.GET_USER.responseSerializer().fromJsonCode(getRaw.data());
    assertThat(decoded.user().isPresent()).isTrue();
    assertThat(decoded.user().get().name()).isEqualTo("Tarzan");
  }

  @Test
  void streamingAndSimpleClientsAgainstStandaloneServer() throws Exception {
    RpcServer<StandaloneServer.AuthContext> server = StandaloneServer.createUserRpcServer(true);
    BoundServerAddress addr = server.listenBlocking(0, "127.0.0.1");
    StreamingRpcClient streamingClient =
        new StreamingRpcClient(
            addr.getUrl(),
            Headers.of("x-client-name", "junit-h2"),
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
            4);
    SimpleRpcClient simpleClient =
        new SimpleRpcClient(addr.getUrl(), Headers.of("x-client-name", "junit-simple"));

    try {
      // 1. Health check
      ServingStatus health =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE,
              (scope, cont) -> streamingClient.checkHealth("users", CallOptions.DEFAULT, cont));
      assertThat(health).isEqualTo(ServingStatus.SERVING);

      // 2. Unary + onHeaders / onTrailers
      AtomicReference<String> handledBy = new AtomicReference<>("");
      AtomicReference<String> totalUsers = new AtomicReference<>("");
      CallOptions opts =
          new CallOptions(
              null,
              null,
              null,
              null,
              null,
              null,
              null,
              false,
              h -> {
                String v = h.get("x-handled-by");
                handledBy.set(v != null ? v : "");
                return Unit.INSTANCE;
              },
              t -> {
                String v = t.get("x-total-users");
                totalUsers.set(v != null ? v : "");
                return Unit.INSTANCE;
              });
      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (scope, cont) ->
              streamingClient.invokeRemote(
                  Methods.ADD_USER,
                  AddUserRequest.builder().setUser(Constants.TARZAN).build(),
                  opts,
                  cont));
      assertThat(handledBy.get()).isEqualTo("rpc-server");
      assertThat(totalUsers.get()).isEqualTo("1");

      // 3. SimpleRpcClient calling the same RpcServer over HTTP/1.1
      simpleClient.invokeRemoteBlocking(
          Methods.ADD_USER,
          AddUserRequest.builder()
              .setUser(User.partialBuilder().setUserId(7).setName("Jane").build())
              .build());
      GetUserResponse fromSimple =
          simpleClient.invokeRemoteBlocking(
              Methods.GET_USER, GetUserRequest.builder().setUserId(7).build());
      assertThat(fromSimple.user().isPresent()).isTrue();
      assertThat(fromSimple.user().get().name()).isEqualTo("Jane");

      // 4. Structured RpcException detail
      RpcException err =
          assertThrows(
              RpcException.class,
              () ->
                  BuildersKt.runBlocking(
                      EmptyCoroutineContext.INSTANCE,
                      (scope, cont) ->
                          streamingClient.invokeRemote(
                              Methods.ADD_USER,
                              AddUserRequest.builder()
                                  .setUser(
                                      User.partialBuilder().setUserId(0).setName("Invalid").build())
                                  .build(),
                              CallOptions.DEFAULT,
                              cont)));
      assertThat(err.code()).isEqualTo(RpcErrorCode.INVALID_ARGUMENT);
      assertThat(err.detail()).isNotEmpty();
      InvalidUserDetail detail = InvalidUserDetail.SERIALIZER.fromJsonCode(err.detail());
      assertThat(detail.field()).isEqualTo("user_id");

      // 5. Request-streaming (BatchAddUsers)
      BatchAddUsersSummary batchSummary =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE,
              (scope, cont) ->
                  streamingClient.invokeRemote(
                      Methods.BATCH_ADD_USERS,
                      List.of(
                          User.partialBuilder().setUserId(20).setName("Kala").build(),
                          User.partialBuilder().setUserId(21).setName("Terk").build()),
                      CallOptions.DEFAULT,
                      cont));
      assertThat(batchSummary.addedCount()).isEqualTo(2);
      assertThat(batchSummary.userIds()).containsExactly(20, 21).inOrder();

      // 6. Response-streaming (WatchUsers)
      ServerStreamingCall<UserAddedEvent> liveStream =
          streamingClient.invokeRemote(
              Methods.WATCH_USERS,
              WatchUsersRequest.builder().setIncludeExisting(false).build(),
              CallOptions.DEFAULT);
      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE, (scope, cont) -> liveStream.headers(cont));

      CompletableFuture<Void> addTask =
          CompletableFuture.runAsync(
              () -> {
                try {
                  BuildersKt.runBlocking(
                      EmptyCoroutineContext.INSTANCE,
                      (scope, cont) ->
                          streamingClient.invokeRemote(
                              Methods.ADD_USER,
                              AddUserRequest.builder()
                                  .setUser(
                                      User.partialBuilder().setUserId(88).setName("Tantor").build())
                                  .build(),
                              CallOptions.DEFAULT,
                              cont));
                } catch (InterruptedException e) {
                  Thread.currentThread().interrupt();
                }
              });

      UserAddedEvent event =
          BuildersKt.runBlocking(
              EmptyCoroutineContext.INSTANCE, (scope, cont) -> FlowKt.first(liveStream, cont));
      addTask.join();
      assertThat(event.user().name()).isEqualTo("Tantor");

      // 7. Full-duplex bidirectional streaming (SupportChat)
      BidiDuplexCall<ChatMessage, ChatMessage> chat =
          streamingClient.openStream(Methods.SUPPORT_CHAT, CallOptions.DEFAULT);
      List<String> replies = new ArrayList<>();
      AtomicBoolean sent = new AtomicBoolean(false);
      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE,
          (scope, cont) ->
              chat.collect(
                  (msg, collectCont) -> {
                    replies.add(msg.text());
                    if (sent.compareAndSet(false, true)) {
                      return chat.write(
                          ChatMessage.builder().setSender("tester").setText("ping").build(),
                          collectCont);
                    } else {
                      chat.end();
                      return Unit.INSTANCE;
                    }
                  },
                  cont));
      assertThat(replies).hasSize(2);
      assertThat(replies.get(0)).contains("Welcome junit-h2!");
      assertThat(replies.get(1)).contains("Echo to tester: \"ping\"");
    } finally {
      streamingClient.close();
      simpleClient.close();
      server.shutdownBlocking(Duration.ofMillis(200));
    }
  }

  @Test
  void demoEntrypointsRunEndToEnd() throws Exception {
    RpcServer<StandaloneServer.AuthContext> server = StandaloneServer.createUserRpcServer(true);
    BoundServerAddress addr = server.listenBlocking(0, "127.0.0.1");
    try {
      StreamingClient.runStreamingClientDemo(addr.getUrl());
      SimpleClient.runSimpleClientDemo(addr.getUrl());
    } finally {
      server.shutdownBlocking(Duration.ofMillis(200));
    }
  }
}
