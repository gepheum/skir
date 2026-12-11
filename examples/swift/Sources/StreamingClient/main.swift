// Full-featured HTTP/2 SkirRPC client (`SkirRpc.StreamingRpcClient`).
// Demonstrates unary RPCs, structured error details, request-streaming,
// response-streaming, bidirectional streaming, and health checking.
//
// Run with:
//   1) Terminal 1: swift run StandaloneServer
//   2) Terminal 2: swift run StreamingClient

import Foundation
import MyLib
import SkirRpc

@main
struct StreamingClient {
  static func main() async throws {
    let client = try StreamingRpcClient(
      target: "http://127.0.0.1:8787/myapi",
      requestCompression: "gzip",
      defaultTimeout: 5.0
    )
    defer {
      Task { await client.close() }
    }

    // 1. Health check
    print("=== 1. Health check ===")
    let status = try await client.checkHealth(service: "users")
    print("Health(users): \(status)")

    // 2. Unary AddUser + GetUser
    print("\n=== 2. Unary AddUser & GetUser ===")
    _ = try await client.invokeRemote(
      Skir.AddUser,
      request: Skir.AddUserRequest(user: Skir.tarzan)
    )
    let fetched = try await client.invokeRemote(
      Skir.GetUser,
      request: Skir.GetUserRequest(userId: Skir.tarzan.userId)
    )
    if let user = fetched.user {
      print("Fetched user: \(user.name) (id=\(user.userId))")
    }

    // 3. Structured error detail (InvalidUserDetail JSON in RpcError.detail)
    print("\n=== 3. Structured error detail ===")
    do {
      _ = try await client.invokeRemote(
        Skir.AddUser,
        request: Skir.AddUserRequest(
          user: Skir.User.partial(userId: 0, name: "Invalid")
        )
      )
    } catch let err as RpcError {
      print("Caught RpcError (\(err.code)): \(err.message)")
      if !err.detail.isEmpty,
        let detail = try? Skir.InvalidUserDetail.serializer.fromJson(err.detail)
      {
        print("  InvalidUserDetail: field=\(detail.field), reason=\(detail.reason)")
      }
    }

    // 4. Request-streaming BatchAddUsers
    print("\n=== 4. Request-streaming BatchAddUsers ===")
    let batch: [Skir.User] = [
      Skir.User.partial(
        userId: 1001,
        name: "Ada Lovelace",
        quote: "Imagination is the Discovering Faculty.",
        subscriptionStatus: .premium
      ),
      Skir.User.partial(
        userId: 1002,
        name: "Grace Hopper",
        quote: "It is easier to ask forgiveness than permission.",
        subscriptionStatus: .free
      ),
    ]
    let summary = try await client.invokeRemote(Skir.BatchAddUsers, requests: batch)
    print("Batch added \(summary.addedCount) users: \(summary.userIds)")

    // 5. Response-streaming WatchUsers
    print("\n=== 5. Response-streaming WatchUsers ===")
    let watchStream = client.invokeRemote(
      Skir.WatchUsers,
      request: Skir.WatchUsersRequest(includeExisting: true),
      options: CallOptions(timeout: 5.0)
    )
    var seen = 0
    for try await event in watchStream {
      print("  Watched user: \(event.user.name) (id=\(event.user.userId))")
      seen += 1
      if seen >= 3 {
        break
      }
    }

    // 6. Bidirectional-streaming SupportChat
    print("\n=== 6. Bidirectional-streaming SupportChat ===")
    let duplex = client.openStream(Skir.SupportChat)
    try await duplex.write(Skir.ChatMessage(sender: "Alice", text: "Hello support!"))
    try await duplex.write(Skir.ChatMessage(sender: "Alice", text: "How do I upgrade my plan?"))
    await duplex.end()

    for try await reply in duplex {
      print("  [\(reply.sender)]: \(reply.text)")
    }

    await client.close()
  }
}
