import Foundation
import MyLib
import SkirRpc

/// Thread-safe in-memory user store with live watch subscribers.
public actor UserStore {
  private var users: [Int32: Skir.User] = [:]
  private var subscribers: [UUID: AsyncStream<Skir.UserAddedEvent>.Continuation] = [:]

  public init() {}

  public func get(_ id: Int32) -> Skir.User? {
    users[id]
  }

  public func put(_ user: Skir.User) -> Skir.UserAddedEvent {
    users[user.userId] = user
    let event = Skir.UserAddedEvent(user: user, addedAt: Date())
    for continuation in subscribers.values {
      continuation.yield(event)
    }
    return event
  }

  public func subscribe(includeExisting: Bool) -> (
    UUID, [Skir.UserAddedEvent], AsyncStream<Skir.UserAddedEvent>
  ) {
    let id = UUID()
    let existing: [Skir.UserAddedEvent] =
      includeExisting
      ? users.values.map { Skir.UserAddedEvent(user: $0, addedAt: Date()) }
      : []
    let (stream, continuation) = AsyncStream<Skir.UserAddedEvent>.makeStream()
    subscribers[id] = continuation
    return (id, existing, stream)
  }

  public func unsubscribe(_ id: UUID) {
    if let continuation = subscribers.removeValue(forKey: id) {
      continuation.finish()
    }
  }
}

private func validateUser(_ user: Skir.User) throws {
  if user.userId <= 0 {
    let detailJson = Skir.InvalidUserDetail.serializer.toJson(
      Skir.InvalidUserDetail(field: "user_id", reason: "must be greater than 0")
    )
    throw RpcError(.invalidArgument, "user_id must be positive")
      .withDetail(detailJson)
  }
  if user.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
    let detailJson = Skir.InvalidUserDetail.serializer.toJson(
      Skir.InvalidUserDetail(field: "name", reason: "must not be blank")
    )
    throw RpcError(.invalidArgument, "name must not be empty")
      .withDetail(detailJson)
  }
}

/// Builds a configured standalone `RpcServer<Void>` implementing all 5 methods in `service.skir`.
public func makeUserRpcServer(store: UserStore) -> RpcServer<Void> {
  let server = RpcServer<Void>(
    basePath: "/myapi",
    responseCompression: "gzip"
  )

  // 1. Unary: GetUser
  server.addMethod(Skir.GetUser) { req, _ in
    let found = await store.get(req.userId)
    return Skir.GetUserResponse(user: found)
  }

  // 2. Unary: AddUser (with InvalidUserDetail JSON in RpcError.detail)
  server.addMethod(Skir.AddUser) { req, _ in
    try validateUser(req.user)
    _ = await store.put(req.user)
    return Skir.AddUserResponse()
  }

  // 3. Response-streaming: WatchUsers
  server.addMethod(
    Skir.WatchUsers,
    handler: usingStreamWriter { req, writer, ctx in
      ctx.flushResponseHeaders()
      let (subId, existing, stream) = await store.subscribe(
        includeExisting: req.includeExisting
      )
      defer {
        Task { await store.unsubscribe(subId) }
      }

      for event in existing {
        if ctx.isCancelled { return }
        writer.write(event)
      }

      for await event in stream {
        if ctx.isCancelled { return }
        writer.write(event)
      }
    }
  )

  // 4. Request-streaming: BatchAddUsers
  server.addMethod(Skir.BatchAddUsers) { requests, _ in
    var ids: [Int32] = []
    for try await user in requests {
      try validateUser(user)
      _ = await store.put(user)
      ids.append(user.userId)
    }
    return Skir.BatchAddUsersSummary(
      addedCount: Int32(ids.count),
      userIds: ids
    )
  }

  // 5. Bidirectional-streaming: SupportChat
  server.addMethod(
    Skir.SupportChat,
    handler: usingStreamWriter { requests, writer, _ in
      for try await msg in requests {
        writer.write(
          Skir.ChatMessage(
            sender: "support-bot",
            text: "Thanks \(msg.sender), we received: \(msg.text)"
          )
        )
      }
    }
  )

  _ = server.setHealthStatus(.serving, for: "users")
  return server
}
