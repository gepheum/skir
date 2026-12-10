// Starts a standalone HTTP/2 + HTTP/1.1 SkirRPC server (`RpcServer`).
//
// Run with:
//   swift run StandaloneServer
//
// While running:
//   - Interactive Skir Studio UI: http://127.0.0.1:8787/myapi?studio
//   - Health check endpoint:      http://127.0.0.1:8787/myapi/healthz?service=users
//
// In another terminal, run either:
//   swift run StreamingClient
//   swift run SimpleClient

import Foundation
import SkirRpc
import UserRpcServer

@main
struct StandaloneServer {
  static func main() async throws {
    let store = UserStore()
    let server = makeUserRpcServer(store: store)
    let address = try await server.listen(port: 8787, host: "127.0.0.1")

    print("Standalone SkirRPC server listening on \(address.url)")
    print("  Skir Studio:  \(address.url)?studio")
    print("  Health check: \(address.url)/healthz?service=users")

    // Keep running until interrupted (Ctrl-C).
    try await Task.sleep(nanoseconds: UInt64.max)
  }
}
