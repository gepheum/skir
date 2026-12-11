package examples;

import build.skir.UnrecognizedValuesPolicy;
import build.skir.rpc.BoundServerAddress;
import build.skir.rpc.RpcServer;
import build.skir.rpc.ServerStreamWriter;
import build.skir.rpc.ServingStatus;
import build.skir.rpc.TypesKt;
import build.skir.service.RpcErrorCode;
import build.skir.service.RpcException;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArraySet;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.function.Consumer;
import kotlin.Unit;
import kotlin.coroutines.EmptyCoroutineContext;
import kotlinx.coroutines.BuildersKt;
import kotlinx.coroutines.flow.FlowKt;
import kotlinx.coroutines.future.FutureKt;
import skirout.service.AddUserResponse;
import skirout.service.BatchAddUsersSummary;
import skirout.service.ChatMessage;
import skirout.service.GetUserResponse;
import skirout.service.InvalidUserDetail;
import skirout.service.Methods;
import skirout.service.UserAddedEvent;
import skirout.user.User;

/**
 * Standalone HTTP/2 SkirRPC server ({@link RpcServer} from {@code build.skir:skir-rpc}),
 * backward-compatible with HTTP/1.1 clients ({@code SimpleRpcClient} / {@code ServiceClient}).
 *
 * <p>All unary and streaming method descriptors ({@code Methods.ADD_USER}, {@code
 * Methods.GET_USER}, {@code Methods.WATCH_USERS}, {@code Methods.BATCH_ADD_USERS}, {@code
 * Methods.SUPPORT_CHAT}) are generated directly from {@code skir-src/service.skir} by {@code npx
 * skir gen}.
 *
 * <p>Run with: {@code ./gradlew run -PmainClass=examples.StandaloneServer}
 *
 * <p>Then in another terminal try either:
 *
 * <ul>
 *   <li>{@code ./gradlew run -PmainClass=examples.StreamingClient}
 *   <li>{@code ./gradlew run -PmainClass=examples.SimpleClient}
 * </ul>
 */
public final class StandaloneServer {
  private StandaloneServer() {}

  /** Per-call auth context populated from request headers by {@code authExtractor}. */
  public record AuthContext(String callerName) {}

  /** Builds a configured SkirRPC {@link RpcServer} with unary and streaming handlers. */
  public static RpcServer<AuthContext> createUserRpcServer(boolean quiet) {
    final Map<Integer, User> users = new ConcurrentHashMap<>();
    final Set<Consumer<UserAddedEvent>> watchers = new CopyOnWriteArraySet<>();
    final ExecutorService pushExecutor =
        Executors.newCachedThreadPool(
            r -> {
              Thread t = new Thread(r, "watch-users-push");
              t.setDaemon(true);
              return t;
            });

    final Consumer<User> storeUser =
        user -> {
          if (user.userId() <= 0) {
            throw new RpcException(
                    RpcErrorCode.INVALID_ARGUMENT, "Invalid user_id: " + user.userId())
                .withDetail(
                    InvalidUserDetail.SERIALIZER.toJsonCode(
                        InvalidUserDetail.builder()
                            .setField("user_id")
                            .setReason("user_id must be a positive integer")
                            .build()));
          }
          users.put(user.userId(), user);
          UserAddedEvent event =
              UserAddedEvent.builder().setAddedAt(Instant.now()).setUser(user).build();
          for (Consumer<UserAddedEvent> notify : watchers) {
            notify.accept(event);
          }
        };

    final RpcServer<AuthContext> server =
        new RpcServer<>(
            "/myapi",
            (headers, ctx, cont) -> {
              String caller = headers.get("x-client-name");
              return new AuthContext(caller != null ? caller : "anonymous");
            },
            List.of(),
            "gzip",
            256,
            List.of(),
            UnrecognizedValuesPolicy.DROP,
            128,
            info -> false,
            null,
            null,
            4 * 1024 * 1024,
            4 * 1024 * 1024,
            256,
            true,
            true,
            "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js",
            true);

    // Unified interceptor wrapping both unary and streaming RPCs.
    if (!quiet) {
      server.use(
          (call, next) -> {
            long startNanos = System.nanoTime();
            return FlowKt.onCompletion(
                next.invoke(call.getRequests()),
                (collector, cause, cont) -> {
                  double elapsedMs = (System.nanoTime() - startNanos) / 1_000_000.0;
                  AuthContext auth =
                      call.getContext().getAuth() instanceof AuthContext a ? a : null;
                  String caller = auth != null ? auth.callerName() : "anonymous";
                  System.out.printf(
                      "[%s] %s from '%s' finished in %.1fms%n",
                      call.getContext().getProtocol().getWireName(),
                      call.getContext().getMethod().name(),
                      caller,
                      elapsedMs);
                  return Unit.INSTANCE;
                });
          });
    }

    // Report service-specific health (`checkHealth("users")`, `/myapi/healthz?service=users`).
    server.setHealthStatus("users", ServingStatus.SERVING);

    // 1. Unary: AddUser
    server.addMethod(
        Methods.ADD_USER,
        (req, ctx, cont) -> {
          storeUser.accept(req.user());
          ctx.getResponseHeaders().set("x-handled-by", "rpc-server");
          ctx.getResponseTrailers().set("x-total-users", String.valueOf(users.size()));
          return AddUserResponse.DEFAULT;
        });

    // 2. Unary: GetUser
    server.addMethod(
        Methods.GET_USER,
        (req, ctx, cont) -> {
          ctx.getResponseHeaders().set("x-handled-by", "rpc-server");
          return GetUserResponse.partialBuilder()
              .setUser(Optional.ofNullable(users.get(req.userId())))
              .build();
        });

    // 3. Response-streaming (push-writer style): WatchUsers
    server.addMethod(
        Methods.WATCH_USERS,
        TypesKt.usingStreamWriter(
            16,
            (req, writer, ctx, cont) -> {
              CompletableFuture<Unit> done =
                  CompletableFuture.supplyAsync(
                      () -> {
                        ctx.getResponseHeaders().set("x-stream-mode", "live");
                        ctx.flushResponseHeaders();

                        if (req.includeExisting()) {
                          for (User existing : users.values()) {
                            writeBlocking(
                                writer,
                                UserAddedEvent.builder()
                                    .setAddedAt(Instant.now())
                                    .setUser(existing)
                                    .build());
                          }
                        }

                        Consumer<UserAddedEvent> onUserAdded =
                            event ->
                                pushExecutor.execute(
                                    () -> {
                                      try {
                                        writeBlocking(writer, event);
                                      } catch (Throwable ignored) {
                                        // Stream closed or cancelled.
                                      }
                                    });

                        watchers.add(onUserAdded);
                        try {
                          // Keep the stream open until the client cancels or disconnects.
                          BuildersKt.runBlocking(
                              EmptyCoroutineContext.INSTANCE,
                              (scope, c) -> ctx.awaitCancellation(c));
                        } catch (InterruptedException e) {
                          Thread.currentThread().interrupt();
                        } finally {
                          watchers.remove(onUserAdded);
                        }
                        return Unit.INSTANCE;
                      },
                      pushExecutor);
              return FutureKt.await(done, cont);
            }));

    // 4. Request-streaming: BatchAddUsers
    server.addMethod(
        Methods.BATCH_ADD_USERS,
        (requests, ctx, cont) -> {
          CompletableFuture<BatchAddUsersSummary> future =
              CompletableFuture.supplyAsync(
                  () -> {
                    List<Integer> addedIds = new ArrayList<>();
                    try {
                      BuildersKt.runBlocking(
                          EmptyCoroutineContext.INSTANCE,
                          (scope, c) ->
                              requests.collect(
                                  (user, collectCont) -> {
                                    storeUser.accept(user);
                                    addedIds.add(user.userId());
                                    return Unit.INSTANCE;
                                  },
                                  c));
                    } catch (InterruptedException e) {
                      Thread.currentThread().interrupt();
                      throw new RpcException(RpcErrorCode.CANCELLED, "BatchAddUsers interrupted");
                    }
                    ctx.getResponseTrailers().set("x-total-users", String.valueOf(users.size()));
                    return BatchAddUsersSummary.builder()
                        .setAddedCount(addedIds.size())
                        .setUserIds(addedIds)
                        .build();
                  },
                  pushExecutor);
          return FutureKt.await(future, cont);
        });

    // 5. Full-duplex bidirectional streaming: SupportChat
    server.addMethod(
        Methods.SUPPORT_CHAT,
        TypesKt.usingStreamWriter(
            16,
            (messages, writer, ctx, cont) -> {
              CompletableFuture<Unit> done =
                  CompletableFuture.supplyAsync(
                      () -> {
                        writeBlocking(
                            writer,
                            ChatMessage.builder()
                                .setSender("bot")
                                .setText(
                                    "Welcome " + ctx.getAuth().callerName() + "! How can I help?")
                                .build());
                        try {
                          BuildersKt.runBlocking(
                              EmptyCoroutineContext.INSTANCE,
                              (scope, c) ->
                                  messages.collect(
                                      (incoming, collectCont) -> {
                                        int knownUsers = users.size();
                                        ChatMessage reply =
                                            ChatMessage.builder()
                                                .setSender("bot")
                                                .setText(
                                                    "Echo to "
                                                        + incoming.sender()
                                                        + ": \""
                                                        + incoming.text()
                                                        + "\" (currently "
                                                        + knownUsers
                                                        + " users stored)")
                                                .build();
                                        return writer.write(reply, collectCont);
                                      },
                                      c));
                        } catch (InterruptedException e) {
                          Thread.currentThread().interrupt();
                        }
                        return Unit.INSTANCE;
                      },
                      pushExecutor);
              return FutureKt.await(done, cont);
            }));

    return server;
  }

  private static <T> void writeBlocking(ServerStreamWriter<? super T> writer, T message) {
    try {
      BuildersKt.runBlocking(
          EmptyCoroutineContext.INSTANCE, (scope, c) -> writer.write(message, c));
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
    }
  }

  public static void main(String[] args) throws Exception {
    RpcServer<AuthContext> server = createUserRpcServer(false);
    BoundServerAddress addr = server.listenBlocking(8787, "127.0.0.1");
    System.out.println("SkirRPC standalone server listening at " + addr.getUrl());
    System.out.println("  - Skir Studio:  " + addr.getUrl() + "?studio");
    System.out.println("  - Method list:  " + addr.getUrl() + "?list");
    System.out.println("  - Health probe: " + addr.getUrl() + "/healthz?service=users");

    CountDownLatch stopLatch = new CountDownLatch(1);
    Runtime.getRuntime().addShutdownHook(new Thread(stopLatch::countDown));
    stopLatch.await();

    System.out.println("\nDraining active RPCs and shutting down...");
    server.shutdownBlocking(Duration.ofSeconds(5));
  }
}
