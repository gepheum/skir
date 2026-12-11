// Node.js HTTP/2 SkirRPC client (`StreamingRpcClient` from `skir-rpc`).
//
// Demonstrates all 4 RPC modes over a multiplexed HTTP/2 connection using
// generated descriptors from `../skirout/service`:
//   1. Built-in health check (`checkHealth`)
//   2. Unary RPCs (`AddUser`, `GetUser`) with headers, deadlines, and
//      `onHeaders` / `onTrailers` callbacks
//   3. Structured `RpcError` handling + typed `InvalidUserDetail` decoding
//   4. Request-streaming RPC (`BatchAddUsers`) via both `invokeRemote` and `openStream`
//   5. Real-time response-streaming RPC (`WatchUsers`) with automatic
//      cancellation when breaking out of `for await`
//   6. Full-duplex bidirectional-streaming RPC (`SupportChat`) via `openStream`
//
// Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
//   npm run standalone-server
//
// Then run:
//   npm run streaming-client
import { RpcError, StreamingRpcClient } from "skir-rpc";
import {
  AddUser,
  AddUserRequest,
  BatchAddUsers,
  ChatMessage,
  GetUser,
  GetUserRequest,
  InvalidUserDetail,
  SupportChat,
  WatchUsers,
  WatchUsersRequest,
} from "../skirout/service";
import { TARZAN, User } from "../skirout/user";

export async function runStreamingClientDemo(
  serviceUrl = "http://127.0.0.1:8787/myapi",
): Promise<void> {
  const client = new StreamingRpcClient(serviceUrl, {
    headers: { "x-client-name": "node-h2-client" },
    requestCompression: "gzip",
    defaultTimeoutMs: 5_000,
  });

  try {
    // 1. Built-in health check
    const health = await client.checkHealth("users");
    console.log(`1. Health status of 'users': ${health}`);

    // 2. Unary RPCs with response headers & trailers
    let totalUsersTrailer = "";
    await client.invokeRemote(
      AddUser,
      AddUserRequest.create({ user: TARZAN }),
      {
        onHeaders: (headers) => {
          console.log(
            `2. AddUser handled by: ${headers.get("x-handled-by") ?? "?"}`,
          );
        },
        onTrailers: (trailers) => {
          totalUsersTrailer = trailers.get("x-total-users") ?? "?";
        },
      },
    );
    const fetched = await client.invokeRemote(
      GetUser,
      GetUserRequest.create({ userId: TARZAN.userId }),
    );
    console.log(
      `   Retrieved user: ${fetched.user?.name} (total users trailer: ${totalUsersTrailer})`,
    );

    // 3. Structured `RpcError` with JSON detail payload
    try {
      await client.invokeRemote(
        AddUser,
        AddUserRequest.create({
          user: User.create<"partial">({ userId: 0, name: "Invalid" }),
        }),
      );
    } catch (err) {
      if (err instanceof RpcError && err.code === "invalid_argument") {
        const detail = err.detail
          ? InvalidUserDetail.serializer.fromJsonCode(err.detail)
          : undefined;
        console.log(
          `3. Caught expected ${err.code}: "${err.message}" -> detail: field='${detail?.field}', reason='${detail?.reason}'`,
        );
      } else {
        throw err;
      }
    }

    // 4. Request-streaming RPC (`BatchAddUsers`)
    // Option A: pass an Array or AsyncIterable directly to `client.invokeRemote`
    const summary1 = await client.invokeRemote(BatchAddUsers, [
      User.create<"partial">({ userId: 10, name: "Jane Porter" }),
      User.create<"partial">({ userId: 11, name: "Professor Porter" }),
    ]);
    console.log(
      `4a. BatchAddUsers (iterable): added ${summary1.addedCount} users (${summary1.userIds.join(", ")})`,
    );

    // Option B: push messages imperatively with `client.openStream`
    const upload = client.openStream(BatchAddUsers);
    await upload.write(User.create<"partial">({ userId: 12, name: "Kala" }));
    await upload.write(User.create<"partial">({ userId: 13, name: "Terk" }));
    upload.end();
    const summary2 = await upload.response;
    console.log(
      `4b. BatchAddUsers (openStream): added ${summary2.addedCount} users (${summary2.userIds.join(", ")})`,
    );

    // 5. Response-streaming RPC (`WatchUsers`)
    // Subscribe to live updates (excluding existing users), then add a new user
    // once the stream is ready (`await watchCall.headers`).
    const watchCall = client.invokeRemote(
      WatchUsers,
      WatchUsersRequest.create({ includeExisting: false }),
    );
    await watchCall.headers;

    // Trigger a live user insertion concurrently
    void client.invokeRemote(
      AddUser,
      AddUserRequest.create({
        user: User.create<"partial">({ userId: 99, name: "Tantor" }),
      }),
    );

    for await (const event of watchCall) {
      console.log(
        `5. WatchUsers live event: user #${event.user.userId} (${event.user.name}) added at ${event.addedAt.toDate().toISOString()}`,
      );
      // Breaking out of `for await` automatically cancels the HTTP/2 stream!
      break;
    }

    // 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
    const chat = client.openStream(SupportChat);
    const outgoingMessages = ["Hi there!", "Are my users saved?"];
    let outIdx = 0;

    for await (const reply of chat) {
      console.log(`6. SupportChat [${reply.sender}]: ${reply.text}`);
      if (outIdx < outgoingMessages.length) {
        const text = outgoingMessages[outIdx++]!;
        await chat.write(ChatMessage.create({ sender: "alice", text }));
      } else {
        chat.end();
      }
    }
  } finally {
    await client.close();
  }
}

if (require.main === module) {
  void runStreamingClientDemo();
}
