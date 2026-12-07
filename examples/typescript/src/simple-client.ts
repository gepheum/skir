// Sends unary RPCs over HTTP/1.1 using `SimpleRpcClient` (`skir-client`) from
// either the browser or Node.js.
//
// As an HTTP/1.1 SkirRPC client, `SimpleRpcClient` is compatible with BOTH:
//   - `npm run embedded-service`  (HTTP/1.1 `Service` embedded in Express)
//   - `npm run standalone-server` (standalone HTTP/2 `RpcServer` from `skir-rpc`)
//
// For streaming RPCs, compression, interceptors, trailing headers, and typed
// `RpcError` details, see:
//   - `src/streaming-client.ts`     (`StreamingRpcClient` over Node.js HTTP/2)
//   - `src/web-streaming-client.ts` (`WebStreamingRpcClient` over Web `fetch()`)
//
// To run from Node.js:
//   npm run simple-client
//
// To run from the browser:
//   npm run embedded-service
// then open http://localhost:8787/
import { SimpleRpcClient } from "skir-client";
import {
  AddUser,
  AddUserRequest,
  GetUser,
  GetUserRequest,
} from "../skirout/service";
import { TARZAN, User } from "../skirout/user";

export async function runSimpleClientDemo(
  serviceUrl = "http://localhost:8787/myapi",
): Promise<void> {
  const client = new SimpleRpcClient(serviceUrl, {
    headers: { "x-client-name": "simple-client" },
  });

  console.log("Adding 2 users: John Doe and Tarzan");

  await client.invokeRemote(
    AddUser,
    AddUserRequest.create({
      user: User.create<"partial">({
        userId: 42,
        name: "John Doe",
      }),
    }),
  );

  await client.invokeRemote(
    AddUser,
    AddUserRequest.create({
      user: TARZAN,
    }),
  );

  console.log("Done");

  const foundUser = await client.invokeRemote(
    GetUser,
    GetUserRequest.create({
      userId: 123,
    }),
    { httpMethod: "GET" },
    // ^ defaults to "POST"; `{ httpMethod: "GET" }` sends a cacheable GET query
  );

  // Log the retrieved user (Tarzan)
  console.log(`Found user: ${foundUser.user}`);
}

if ("window" in globalThis || require.main === module) {
  void runSimpleClientDemo();
}
