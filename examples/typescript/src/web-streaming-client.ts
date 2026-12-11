// Browser & Edge SkirRPC client (`WebStreamingRpcClient` from `skir-rpc/web`).
//
// Built exclusively on standard Web `fetch()`, `ReadableStream`,
// `AbortController`, and `CompressionStream` (zero `node:*` imports, and no
// Envoy / `grpc-web` proxy required).
//
// Compatible with HTTP/2 SkirRPC services (`RpcServer`). Supports unary RPCs,
// real-time response-streaming RPCs, gzip/deflate compression, deadlines,
// retries, interceptors, headers/trailers, and typed `RpcError` details.
//
// Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
//   npm run standalone-server
//
// Run from Node.js / Edge:
//   npm run web-streaming-client
//
// Or bundle for the browser (`npm run bundle`) and open `static/web-streaming.html`!
import { RpcError, WebStreamingRpcClient } from "skir-rpc/web";
import {
  AddUser,
  AddUserRequest,
  GetUser,
  GetUserRequest,
  InvalidUserDetail,
  WatchUsers,
  WatchUsersRequest,
} from "../skirout/service";
import { TARZAN, User } from "../skirout/user";

export async function runWebStreamingClientDemo(
  serviceUrl = "http://127.0.0.1:8787/myapi",
): Promise<void> {
  const client = new WebStreamingRpcClient(serviceUrl, {
    headers: { "x-client-name": "browser-web-client" },
    requestCompression: "gzip",
    defaultTimeoutMs: 5_000,
  });

  // 1. Unary RPCs with response headers & trailers (`0x02` End-Of-Stream frame)
  await client.invokeRemote(
    AddUser,
    AddUserRequest.create({
      user: User.create<"partial">({ userId: 42, name: "John Doe" }),
    }),
  );
  await client.invokeRemote(AddUser, AddUserRequest.create({ user: TARZAN }), {
    onTrailers: (trailers) => {
      console.log(
        `WebStreamingRpcClient AddUser trailer x-total-users=${trailers.get("x-total-users")}`,
      );
    },
  });

  const res = await client.invokeRemote(
    GetUser,
    GetUserRequest.create({ userId: TARZAN.userId }),
  );
  console.log(`WebStreamingRpcClient found user: ${res.user?.name}`);

  // 2. Structured `RpcError` detail over `fetch()`
  try {
    await client.invokeRemote(
      AddUser,
      AddUserRequest.create({
        user: User.create<"partial">({ userId: -1, name: "Bad ID" }),
      }),
    );
  } catch (err) {
    if (err instanceof RpcError && err.code === "invalid_argument") {
      const detail = err.detail
        ? InvalidUserDetail.serializer.fromJsonCode(err.detail)
        : undefined;
      console.log(
        `WebStreamingRpcClient caught ${err.code}: ${detail?.field} (${detail?.reason})`,
      );
    } else {
      throw err;
    }
  }

  // 3. Real-time response-streaming over `fetch()` + `ReadableStream`
  const stream = client.invokeRemote(
    WatchUsers,
    WatchUsersRequest.create({ includeExisting: true }),
  );
  let seenCount = 0;
  for await (const event of stream) {
    seenCount++;
    console.log(
      `WebStreamingRpcClient streamed user #${event.user.userId}: ${event.user.name}`,
    );
    if (seenCount >= 2) {
      // Early `break` cancels the underlying `fetch()` stream automatically.
      break;
    }
  }
}

if ("window" in globalThis || require.main === module) {
  void runWebStreamingClientDemo();
}
