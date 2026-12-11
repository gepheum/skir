// End-to-end Mocha tests covering embedded `Service`, standalone `RpcServer`,
// `SimpleRpcClient`, `WebStreamingRpcClient`, and `StreamingRpcClient`.
import { describe, it } from "mocha";
import assert from "node:assert/strict";
import { RpcError, Service, SimpleRpcClient } from "skir-client";
import { StreamingRpcClient } from "skir-rpc";
import { WebStreamingRpcClient } from "skir-rpc/web";
import {
  AddUser,
  AddUserRequest,
  AddUserResponse,
  BatchAddUsers,
  ChatMessage,
  GetUser,
  GetUserRequest,
  GetUserResponse,
  InvalidUserDetail,
  SupportChat,
  WatchUsers,
  WatchUsersRequest,
} from "../skirout/service";
import { TARZAN, User } from "../skirout/user";
import { createUserRpcServer } from "./standalone-server";

describe("SkirRPC examples (Service, RpcServer & RPC clients)", () => {
  it("dispatches unary calls in-process via embedded Service", async () => {
    const users = new Map<number, User>();
    const service = new Service<undefined>()
      .addMethod(AddUser, async (req) => {
        users.set(req.user.userId, req.user);
        return AddUserResponse.DEFAULT;
      })
      .addMethod(GetUser, async (req) =>
        GetUserResponse.create({ user: users.get(req.userId) ?? null }),
      );

    const addBody = [
      AddUser.name,
      AddUser.number,
      "",
      AddUser.requestSerializer.toJsonCode(
        AddUserRequest.create({ user: TARZAN }),
      ),
    ].join(":");
    const addRaw = await service.handleRequest(addBody, undefined);
    assert.equal(addRaw.statusCode, 200);

    const getBody = [
      GetUser.name,
      GetUser.number,
      "",
      GetUser.requestSerializer.toJsonCode(
        GetUserRequest.create({ userId: TARZAN.userId }),
      ),
    ].join(":");
    const getRaw = await service.handleRequest(getBody, undefined);
    assert.equal(getRaw.statusCode, 200);
    const decoded = GetUser.responseSerializer.fromJsonCode(getRaw.data);
    assert.equal(decoded.user?.name, "Tarzan");
  });

  it("supports StreamingRpcClient, WebStreamingRpcClient, and SimpleRpcClient on the same RpcServer", async () => {
    const server = createUserRpcServer({ quiet: true });
    const addr = await server.listen({ port: 0, host: "127.0.0.1" });
    const streamingClient = new StreamingRpcClient(addr.url, {
      headers: { "x-client-name": "mocha-h2" },
      requestCompression: "gzip",
    });
    const webStreamingClient = new WebStreamingRpcClient(addr.url, {
      headers: { "x-client-name": "mocha-web" },
      requestCompression: "gzip",
    });
    const simpleClient = new SimpleRpcClient(addr.url, {
      headers: { "x-client-name": "mocha-simple" },
    });

    try {
      // 1. Health check
      assert.equal(await streamingClient.checkHealth("users"), "SERVING");
      assert.equal(await webStreamingClient.checkHealth("users"), "SERVING");

      // 2. Unary + onHeaders / onTrailers
      let handledBy = "";
      let totalUsers = "";
      await streamingClient.invokeRemote(
        AddUser,
        AddUserRequest.create({ user: TARZAN }),
        {
          onHeaders: (h) => {
            handledBy = h.get("x-handled-by") ?? "";
          },
          onTrailers: (t) => {
            totalUsers = t.get("x-total-users") ?? "";
          },
        },
      );
      assert.equal(handledBy, "rpc-server");
      assert.equal(totalUsers, "1");

      // 3. `SimpleRpcClient` calling the same `RpcServer` (POST & GET)
      await simpleClient.invokeRemote(
        AddUser,
        AddUserRequest.create({
          user: User.create<"partial">({ userId: 7, name: "Jane" }),
        }),
      );
      const fromSimpleGet = await simpleClient.invokeRemote(
        GetUser,
        GetUserRequest.create({ userId: 7 }),
        { httpMethod: "GET" },
      );
      assert.equal(fromSimpleGet.user?.name, "Jane");

      // 4. Structured `RpcError` detail
      await assert.rejects(
        () =>
          streamingClient.invokeRemote(
            AddUser,
            AddUserRequest.create({
              user: User.create<"partial">({ userId: 0, name: "Invalid" }),
            }),
          ),
        (err: unknown) => {
          if (!(err instanceof RpcError)) return false;
          assert.equal(err.code, "invalid_argument");
          assert.ok(err.detail);
          const detail = InvalidUserDetail.serializer.fromJsonCode(err.detail);
          assert.equal(detail.field, "user_id");
          return true;
        },
      );

      // 5. Request-streaming (`BatchAddUsers`)
      const batchSummary = await streamingClient.invokeRemote(BatchAddUsers, [
        User.create<"partial">({ userId: 20, name: "Kala" }),
        User.create<"partial">({ userId: 21, name: "Terk" }),
      ]);
      assert.equal(batchSummary.addedCount, 2);
      assert.deepEqual([...batchSummary.userIds], [20, 21]);

      // 6. Response-streaming (`WatchUsers`) via `WebStreamingRpcClient` over `fetch()`
      const liveStream = webStreamingClient.invokeRemote(
        WatchUsers,
        WatchUsersRequest.create({ includeExisting: false }),
      );
      await liveStream.headers;

      void streamingClient.invokeRemote(
        AddUser,
        AddUserRequest.create({
          user: User.create<"partial">({ userId: 88, name: "Tantor" }),
        }),
      );

      let streamedName = "";
      for await (const ev of liveStream) {
        streamedName = ev.user.name;
        break;
      }
      assert.equal(streamedName, "Tantor");

      // 7. Full-duplex bidirectional streaming (`SupportChat`)
      const chat = streamingClient.openStream(SupportChat);
      const replies: string[] = [];
      let sent = false;
      for await (const msg of chat) {
        replies.push(msg.text);
        if (!sent) {
          sent = true;
          await chat.write(
            ChatMessage.create({ sender: "tester", text: "ping" }),
          );
        } else {
          chat.end();
        }
      }
      assert.equal(replies.length, 2);
      assert.match(replies[0]!, /Welcome mocha-h2!/);
      assert.match(replies[1]!, /Echo to tester: "ping"/);
    } finally {
      await streamingClient.close();
      await server.shutdown({ gracePeriodMs: 200 });
    }
  });
});
