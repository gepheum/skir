// Zero-dependency HTTP/1.1 unary client (`SkirClient.SimpleRpcClient`).
// Compatible with both the embedded Vapor `Service` (`swift run StartService`)
// and the standalone HTTP/2 `RpcServer` (`swift run StandaloneServer`).
//
// Run with:
//   swift run SimpleClient

import Foundation
import MyLib
import SkirClient

@main
struct SimpleClient {
  static func main() async throws {
    let client = try SkirClient.SimpleRpcClient(serviceUrl: "http://127.0.0.1:8787/myapi")

    let usersToAdd: [Skir.User] = [
      Skir.User.partial(
        userId: 42,
        name: "John Doe",
        quote: "Coffee is just a socially acceptable form of rage.",
        subscriptionStatus: .free
      ),
      Skir.tarzan,
    ]

    for user in usersToAdd {
      _ = try await client.invokeRemote(
        Skir.AddUser,
        request: Skir.AddUserRequest.partial(user: user)
      )
      print("Added user \"\(user.name)\" (id=\(user.userId))")
    }

    let resp = try await client.invokeRemote(
      Skir.GetUser,
      request: Skir.GetUserRequest.partial(userId: Skir.tarzan.userId)
    )

    if let user = resp.user {
      print("Got user: \(Skir.User.serializer.toJson(user, readable: true))")
    } else {
      print("User not found")
    }
  }
}
