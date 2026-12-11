// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir-rpc`),
// backward-compatible with HTTP/1.1 clients (`SimpleRpcClient` / `ServiceClient`).
//
// All unary and streaming method descriptors (`AddUser`, `GetUser`,
// `WatchUsers`, `BatchAddUsers`, `SupportChat`) are generated directly from
// `skir-src/service.skir` by `skir gen`.
//
// Demonstrates:
//   1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
//      typed `RpcError` validation details (`InvalidUserDetail`)
//   2. Response-streaming RPC (`WatchUsers`) via `usingStreamWriter` pushing
//      live user-creation events until the client cancels (`ctx.signal`)
//   3. Request-streaming RPC (`BatchAddUsers`) consuming `AsyncIterable<User>`
//   4. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `async function*`
//   5. Auth header extraction (`authExtractor`), server interceptors, gzip
//      compression, health status (`/healthz`), Skir Studio (`/myapi?studio`),
//      and HTTP/1.1 client compatibility on the same port.
//
// Run with:
//   npm run standalone-server
//
// Then in another terminal try any of:
//   npm run streaming-client      # `StreamingRpcClient` (HTTP/2, all 4 modes)
//   npm run web-streaming-client  # `WebStreamingRpcClient` (Web `fetch()` streaming)
//   npm run simple-client         # `SimpleRpcClient` (HTTP/1.1 client)
import { RpcError, Timestamp } from "skir-client";
import { RpcServer, usingStreamWriter } from "skir-rpc";
import {
  AddUser,
  AddUserResponse,
  BatchAddUsers,
  BatchAddUsersSummary,
  ChatMessage,
  GetUser,
  GetUserResponse,
  InvalidUserDetail,
  SupportChat,
  UserAddedEvent,
  WatchUsers,
} from "../skirout/service";
import { User } from "../skirout/user";

/** Per-call auth context populated from request headers by `authExtractor`. */
export interface AuthContext {
  readonly callerName: string;
}

/**
 * Builds a configured SkirRPC {@link RpcServer} with unary,
 * response-streaming, request-streaming, and bidirectional-streaming handlers.
 */
export function createUserRpcServer(options?: {
  readonly quiet?: boolean;
}): RpcServer<AuthContext> {
  const users = new Map<number, User>();
  const watchers = new Set<(event: UserAddedEvent) => void>();

  const storeUser = (user: User): void => {
    if (user.userId <= 0) {
      throw new RpcError(
        "invalid_argument",
        `Invalid user_id: ${user.userId}`,
        {
          detail: InvalidUserDetail.serializer.toJsonCode(
            InvalidUserDetail.create({
              field: "user_id",
              reason: "user_id must be a positive integer",
            }),
          ),
        },
      );
    }
    users.set(user.userId, user);
    const event = UserAddedEvent.create({
      user,
      addedAt: Timestamp.now(),
    });
    for (const notify of watchers) {
      notify(event);
    }
  };

  const server = new RpcServer<AuthContext>({
    basePath: "/myapi",
    responseCompression: "gzip",
    authExtractor: (headers) => ({
      callerName: headers.get("x-client-name") ?? "anonymous",
    }),
  });

  // Unified interceptor wrapping both unary and streaming RPCs.
  if (!options?.quiet) {
    server.use(async function* (call, next) {
      const start = performance.now();
      try {
        yield* next(call.requests);
      } finally {
        const elapsedMs = (performance.now() - start).toFixed(1);
        console.log(
          `[${call.context.protocol}] ${call.context.method.name} from '${call.context.auth.callerName}' finished in ${elapsedMs}ms`,
        );
      }
    });
  }

  // Report service-specific health (`checkHealth("users")`, `watchHealth("users")`, `/myapi/healthz?service=users`).
  server.setHealthStatus("users", "SERVING");

  // 1. Unary: AddUser
  server.addMethod(AddUser, async (req, ctx) => {
    storeUser(req.user);
    ctx.responseHeaders.set("x-handled-by", "rpc-server");
    ctx.responseTrailers.set("x-total-users", String(users.size));
    return AddUserResponse.DEFAULT;
  });

  // 2. Unary: GetUser
  server.addMethod(GetUser, async (req, ctx) => {
    ctx.responseHeaders.set("x-handled-by", "rpc-server");
    const found = users.get(req.userId) ?? null;
    return GetUserResponse.create({ user: found });
  });

  // 3. Response-streaming (push-writer style): WatchUsers
  // Uses `usingStreamWriter` because live events are pushed from a callback.
  server.addMethod(
    WatchUsers,
    usingStreamWriter(async (req, writer, ctx) => {
      ctx.responseHeaders.set("x-stream-mode", "live");
      ctx.flushResponseHeaders();

      if (req.includeExisting) {
        for (const existing of users.values()) {
          await writer.write(
            UserAddedEvent.create({
              user: existing,
              addedAt: Timestamp.now(),
            }),
          );
        }
      }

      const onUserAdded = (event: UserAddedEvent): void => {
        void writer.write(event).catch(() => {});
      };
      watchers.add(onUserAdded);

      try {
        // Keep the stream open until the client cancels or disconnects.
        await waitForAbort(ctx.signal);
      } finally {
        watchers.delete(onUserAdded);
      }
    }),
  );

  // 4. Request-streaming: BatchAddUsers
  server.addMethod(BatchAddUsers, async (requests, ctx) => {
    const addedIds: number[] = [];
    for await (const user of requests) {
      storeUser(user);
      addedIds.push(user.userId);
    }
    ctx.responseTrailers.set("x-total-users", String(users.size));
    return BatchAddUsersSummary.create({
      addedCount: addedIds.length,
      userIds: addedIds,
    });
  });

  // 5. Full-duplex bidirectional streaming (`async function*` style): SupportChat
  server.addMethod(SupportChat, async function* (messages, ctx) {
    yield ChatMessage.create({
      sender: "bot",
      text: `Welcome ${ctx.auth.callerName}! How can I help?`,
    });
    for await (const incoming of messages) {
      const knownUsers = users.size;
      yield ChatMessage.create({
        sender: "bot",
        text: `Echo to ${incoming.sender}: "${incoming.text}" (currently ${knownUsers} users stored)`,
      });
    }
  });

  return server;
}

function waitForAbort(signal: AbortSignal): Promise<void> {
  if (signal.aborted) {
    return Promise.resolve();
  }
  return new Promise<void>((resolve) => {
    signal.addEventListener("abort", () => resolve(), { once: true });
  });
}

async function main(): Promise<void> {
  const server = createUserRpcServer();
  const addr = await server.listen({ port: 8787, host: "127.0.0.1" });
  console.log(`SkirRPC standalone server listening at ${addr.url}`);
  console.log(`  - Skir Studio:  ${addr.url}?studio`);
  console.log(`  - Method list:  ${addr.url}?list`);
  console.log(`  - Health probe: ${addr.url}/healthz?service=users`);

  const onSignal = (): void => {
    console.log("\nDraining active RPCs and shutting down...");
    void server.shutdown().then(() => process.exit(0));
  };
  process.once("SIGINT", onSignal);
  process.once("SIGTERM", onSignal);
}

if (require.main === module) {
  void main();
}
