import Foundation
import MyLib
import SkirClient
import SkirRpc
import UserRpcServer
import XCTest

final class RpcTests: XCTestCase {
  func testEmbeddedServiceUnary() async throws {
    let store = UserStore()
    let service = try SkirClient.Service<Void>(methods: [
      .init(Skir.GetUser) { req, _ in
        let user = await store.get(req.userId)
        return Skir.GetUserResponse(user: user)
      },
      .init(Skir.AddUser) { req, _ in
        _ = await store.put(req.user)
        return Skir.AddUserResponse()
      },
    ])

    let addJson = Skir.AddUserRequest.serializer.toJson(Skir.AddUserRequest(user: Skir.tarzan))
    let addResp = await service.handleRequest("AddUser:23456::\(addJson)", meta: ())
    XCTAssertEqual(addResp.statusCode, 200)

    let getJson = Skir.GetUserRequest.serializer.toJson(Skir.GetUserRequest(userId: 123))
    let getResp = await service.handleRequest("GetUser:12345::\(getJson)", meta: ())
    XCTAssertEqual(getResp.statusCode, 200)

    let decoded = try Skir.GetUserResponse.serializer.fromJson(getResp.data)
    XCTAssertEqual(decoded.user?.name, "Tarzan")
  }

  func testRpcServerEndToEnd() async throws {
    let store = UserStore()
    let server = makeUserRpcServer(store: store)
    let address = try await server.listen(port: 0, host: "127.0.0.1")

    // 1. SimpleRpcClient (HTTP/1.1) against standalone RpcServer
    let simple = try SimpleRpcClient(serviceUrl: address.url)
    _ = try await simple.invokeRemote(
      Skir.AddUser,
      request: Skir.AddUserRequest(user: Skir.tarzan)
    )
    let simpleGet = try await simple.invokeRemote(
      Skir.GetUser,
      request: Skir.GetUserRequest(userId: 123)
    )
    XCTAssertEqual(simpleGet.user?.name, "Tarzan")

    // 2. StreamingRpcClient (HTTP/2)
    let client = try StreamingRpcClient(
      target: address.url,
      requestCompression: "gzip",
      defaultTimeout: 5.0
    )

    // Health check
    let healthStatus = try await client.checkHealth(service: "users")
    XCTAssertEqual(healthStatus, .serving)

    // Structured error detail on invalid user
    do {
      _ = try await client.invokeRemote(
        Skir.AddUser,
        request: Skir.AddUserRequest(user: Skir.User.partial(userId: 0, name: "Bad"))
      )
      XCTFail("Expected RpcError(.invalidArgument)")
    } catch let err as RpcError {
      XCTAssertEqual(err.code, .invalidArgument)
      XCTAssertFalse(err.detail.isEmpty)
      let detail = try Skir.InvalidUserDetail.serializer.fromJson(err.detail)
      XCTAssertEqual(detail.field, "user_id")
    }

    // Request-streaming BatchAddUsers
    let summary = try await client.invokeRemote(
      Skir.BatchAddUsers,
      requests: [
        Skir.User.partial(userId: 1001, name: "Ada", subscriptionStatus: .premium),
        Skir.User.partial(userId: 1002, name: "Grace", subscriptionStatus: .free),
      ]
    )
    XCTAssertEqual(summary.addedCount, 2)
    XCTAssertEqual(summary.userIds, [1001, 1002])

    // Response-streaming WatchUsers (existing + live event)
    let watchStream = client.invokeRemote(
      Skir.WatchUsers,
      request: Skir.WatchUsersRequest(includeExisting: true),
      options: CallOptions(timeout: 5.0)
    )
    let adderTask = Task {
      try await Task.sleep(nanoseconds: 100_000_000)
      _ = try await client.invokeRemote(
        Skir.AddUser,
        request: Skir.AddUserRequest(
          user: Skir.User.partial(userId: 1003, name: "Alan", subscriptionStatus: .free)
        )
      )
    }

    var watchedIds: Set<Int32> = []
    for try await event in watchStream {
      watchedIds.insert(event.user.userId)
      if watchedIds.contains(1003) && watchedIds.count >= 4 {
        break
      }
    }
    try await adderTask.value
    XCTAssertTrue(watchedIds.contains(123))
    XCTAssertTrue(watchedIds.contains(1001))
    XCTAssertTrue(watchedIds.contains(1002))
    XCTAssertTrue(watchedIds.contains(1003))

    // Bidirectional-streaming SupportChat
    let duplex = client.openStream(Skir.SupportChat)
    try await duplex.write(Skir.ChatMessage(sender: "Alice", text: "hi"))
    try await duplex.write(Skir.ChatMessage(sender: "Alice", text: "bye"))
    await duplex.end()

    var replies: [Skir.ChatMessage] = []
    for try await reply in duplex {
      replies.append(reply)
    }
    XCTAssertEqual(replies.count, 2)
    XCTAssertEqual(replies[0].sender, "support-bot")
    XCTAssertTrue(replies[0].text.contains("hi"))
    XCTAssertTrue(replies[1].text.contains("bye"))

    await client.close()
    await server.shutdown(gracePeriod: 2.0)
  }
}
