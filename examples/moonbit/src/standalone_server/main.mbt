///|
/// Standalone HTTP/2 SkirRPC server (`RpcServer` from `gepheum/skir-rpc`).
///
/// Serves unary and all 3 streaming RPC modes on http://127.0.0.1:8787/myapi,
/// while remaining backward-compatible with HTTP/1.1 `SimpleRpcClient`,
/// interactive Skir Studio (`?studio`), and `GET /myapi/healthz?service=users`.
///
/// Run with:
///   moon run src/standalone_server --target native
async fn main {
  let users : @hashmap.HashMap[Int32, @skirout_user.User] = @hashmap.HashMap([])
  let watchers : Array[@async.Queue[@skirout_service.UserAddedEvent]] = []

  let server = @skir_rpc.RpcServer::new_unauthenticated(
    base_path="/myapi",
    response_compression="gzip",
  )

  server.set_health_status("users", @skir_rpc.ServingStatus::Serving)

  // 1. Unary RPC: GetUser
  server.add_method(@skirout_service.get_user_method, (req, ctx) => {
    ctx.response_headers.set("x-served-by", "moonbit-rpc-server")
    let user = users.get(req.user_id)
    @skirout_service.GetUserResponse::new(user~)
  })

  // 2. Unary RPC: AddUser (with InvalidUserDetail JSON in RpcError.detail)
  server.add_method(@skirout_service.add_user_method, (req, ctx) => {
    if req.user.user_id <= 0 {
      raise @client.RpcError::new(
        @client.RpcErrorCode::InvalidArgument,
        "user_id must be positive",
      ).with_detail(
        @skirout_service.InvalidUserDetail::serializer().to_dense_json_code(
          @skirout_service.InvalidUserDetail::new(
            field="user_id",
            reason="must be greater than 0",
          ),
        ),
      )
    }
    if req.user.name.is_empty() {
      raise @client.RpcError::new(
        @client.RpcErrorCode::InvalidArgument,
        "name must not be empty",
      ).with_detail(
        @skirout_service.InvalidUserDetail::serializer().to_dense_json_code(
          @skirout_service.InvalidUserDetail::new(
            field="name",
            reason="must not be empty",
          ),
        ),
      )
    }
    users.set(req.user.user_id, req.user)
    let event = @skirout_service.UserAddedEvent::new(
      user=req.user,
      added_at=@client.Timestamp::from_unix_millis(@async.now()),
    )
    for q in watchers {
      q.put(event)
    }
    ctx.response_trailers.set("x-user-count", users.length().to_string())
    @skirout_service.AddUserResponse::new()
  })

  // 3. Response-Streaming RPC: WatchUsers
  server.add_response_streaming_method(
    @skirout_service.watch_users_method,
    @skir_rpc.using_stream_writer((req, writer, ctx) => {
      ctx.flush_response_headers()
      if req.include_existing {
        let now = @client.Timestamp::from_unix_millis(@async.now())
        for _, u in users {
          writer.write(
            @skirout_service.UserAddedEvent::new(user=u, added_at=now),
          )
        }
      }
      let queue : @async.Queue[@skirout_service.UserAddedEvent] = @async.Queue(
        kind=Unbounded,
      )
      watchers.push(queue)
      while !ctx.is_cancelled() {
        let ev = queue.get()
        if ctx.is_cancelled() {
          break
        }
        writer.write(ev)
      }
    }),
  )

  // 4. Request-Streaming RPC: BatchAddUsers
  server.add_request_streaming_method(@skirout_service.batch_add_users_method, (
    reader,
    ctx,
  ) => {
    let user_ids : Array[Int32] = []
    while reader.next() is Some(u) {
      if u.user_id <= 0 {
        raise @client.RpcError::new(
          @client.RpcErrorCode::InvalidArgument,
          "user_id must be positive",
        ).with_detail(
          @skirout_service.InvalidUserDetail::serializer().to_dense_json_code(
            @skirout_service.InvalidUserDetail::new(
              field="user_id",
              reason="must be greater than 0",
            ),
          ),
        )
      }
      users.set(u.user_id, u)
      user_ids.push(u.user_id)
      let event = @skirout_service.UserAddedEvent::new(
        user=u,
        added_at=@client.Timestamp::from_unix_millis(@async.now()),
      )
      for q in watchers {
        q.put(event)
      }
    }
    ctx.response_trailers.set("x-batch-size", user_ids.length().to_string())
    @skirout_service.BatchAddUsersSummary::new(
      added_count=user_ids.length(),
      user_ids=@client.ImmutVector::from_array(user_ids),
    )
  })

  // 5. Bidirectional-Streaming RPC: SupportChat
  server.add_bidi_streaming_method(@skirout_service.support_chat_method, (
    reader,
    writer,
    _ctx,
  ) => {
    while reader.next() is Some(msg) {
      writer.write(
        @skirout_service.ChatMessage::new(
          sender="support-bot",
          text="Echo to " + msg.sender + ": " + msg.text,
        ),
      )
    }
  })

  @async.with_task_group(group => {
    let addr = server.listen(group, host="127.0.0.1", port=8787)
    println("Standalone HTTP/2 RpcServer listening on " + addr.url)
    println("  Skir Studio:  " + addr.url + "?studio")
    println("  Health check: " + addr.url + "/healthz?service=users")
  })
}
