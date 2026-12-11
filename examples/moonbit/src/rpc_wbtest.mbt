///|
/// Self-contained end-to-end RPC tests covering:
/// 1. Embedded HTTP/1.1 `Service` + `SimpleRpcClient`
/// 2. Standalone HTTP/2 `RpcServer` + `SimpleRpcClient` (backward compatibility)
/// 3. Standalone HTTP/2 `RpcServer` + `StreamingRpcClient` (unary, typed error
///    details, request-streaming, response-streaming, bidi-streaming, health).
fn make_user(id : Int32, name : String) -> @skirout_user.User {
  @skirout_user.User::new(
    user_id=id,
    name~,
    quote="Quote from " + name,
    pets=@client.ImmutVector::from_array([]),
    subscription_status=@skirout_user.SubscriptionStatus::free(),
  )
}

///|
fn build_test_rpc_server() -> @skir_rpc.RpcServer[Unit] {
  let users : @hashmap.HashMap[Int32, @skirout_user.User] = @hashmap.HashMap([])
  let watchers : Array[@async.Queue[@skirout_service.UserAddedEvent]] = []

  let server = @skir_rpc.RpcServer::new_unauthenticated(
    base_path="/myapi",
    response_compression="gzip",
  )
  server.set_health_status("users", @skir_rpc.ServingStatus::Serving)

  server.add_method(@skirout_service.get_user_method, (req, ctx) => {
    ctx.response_headers.set("x-served-by", "moonbit-test")
    @skirout_service.GetUserResponse::new(user=users.get(req.user_id))
  })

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
    users.set(req.user.user_id, req.user)
    let ev = @skirout_service.UserAddedEvent::new(
      user=req.user,
      added_at=@client.Timestamp::from_unix_millis(@async.now()),
    )
    for q in watchers {
      q.put(ev)
    }
    ctx.response_trailers.set("x-user-count", users.length().to_string())
    @skirout_service.AddUserResponse::new()
  })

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

  server.add_request_streaming_method(@skirout_service.batch_add_users_method, (
    reader,
    ctx,
  ) => {
    let user_ids : Array[Int32] = []
    while reader.next() is Some(u) {
      users.set(u.user_id, u)
      user_ids.push(u.user_id)
      let ev = @skirout_service.UserAddedEvent::new(
        user=u,
        added_at=@client.Timestamp::from_unix_millis(@async.now()),
      )
      for q in watchers {
        q.put(ev)
      }
    }
    ctx.response_trailers.set("x-batch-size", user_ids.length().to_string())
    @skirout_service.BatchAddUsersSummary::new(
      added_count=user_ids.length(),
      user_ids=@client.ImmutVector::from_array(user_ids),
    )
  })

  server.add_bidi_streaming_method(@skirout_service.support_chat_method, (
    reader,
    writer,
    _ctx,
  ) => {
    while reader.next() is Some(msg) {
      writer.write(
        @skirout_service.ChatMessage::new(
          sender="support-bot",
          text="Echo: " + msg.text,
        ),
      )
    }
  })

  server
}

///|
async test "embedded Service with SimpleRpcClient" {
  let users : @hashmap.HashMap[Int32, @skirout_user.User] = @hashmap.HashMap([])
  let get_user = @client_async.MethodEntry::rpc(
    @skirout_service.get_user_method,
    (req, _meta) => {
      @skirout_service.GetUserResponse::new(user=users.get(req.user_id))
    },
  )
  let add_user = @client_async.MethodEntry::rpc(
    @skirout_service.add_user_method,
    (req, _meta) => {
      if req.user.user_id <= 0 {
        raise @client.RpcError::new(
          @client.RpcErrorCode::InvalidArgument,
          "user_id must be positive",
        )
      }
      users.set(req.user.user_id, req.user)
      @skirout_service.AddUserResponse::new()
    },
  )
  let service = match @client_async.Service::new([get_user, add_user]) {
    Ok(s) => s
    Err(e) => fail("Service::new failed: " + e)
  }

  @async.with_task_group(group => {
    let http_server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    let port = http_server.addr.port()
    group.spawn_bg(no_wait=true, () => {
      http_server.run_forever() <| ((request, body, conn) => {
        let body_text = match request.meth {
          Get => @client_async.get_percent_decoded_query_from_url(request.path)
          _ => body.read_all().text()
        }
        let response = service.handle_request(body_text, ())
        conn.send_response(response.status_code, response.status_text, extra_headers={
          "Content-Type": response.content_type,
        })
        conn.write_string(response.data)
      })
    })

    let client = @client_async.SimpleRpcClient::new(
      "http://127.0.0.1:" + port.to_string() + "/myapi",
    )
    let _ = client.invoke_remote(
      @skirout_service.add_user_method,
      @skirout_service.AddUserRequest::new(user=@skirout_user.tarzan_const),
    )
    let got = client.invoke_remote(
      @skirout_service.get_user_method,
      @skirout_service.GetUserRequest::new(
        user_id=@skirout_user.tarzan_const.user_id,
      ),
    )
    assert_eq(got.user, Some(@skirout_user.tarzan_const))
    client.close()
  })
}

///|
async test "standalone RpcServer with SimpleRpcClient and StreamingRpcClient" {
  let server = build_test_rpc_server()

  @async.with_task_group(group => {
    let addr = server.listen(group, host="127.0.0.1", port=0)

    // 1. Backward-compatible HTTP/1.1 SimpleRpcClient against RpcServer
    let simple = @client_async.SimpleRpcClient::new(addr.url)
    let _ = simple.invoke_remote(
      @skirout_service.add_user_method,
      @skirout_service.AddUserRequest::new(user=@skirout_user.tarzan_const),
    )
    let simple_got = simple.invoke_remote(
      @skirout_service.get_user_method,
      @skirout_service.GetUserRequest::new(
        user_id=@skirout_user.tarzan_const.user_id,
      ),
    )
    assert_eq(simple_got.user, Some(@skirout_user.tarzan_const))
    simple.close()

    // 2. Full HTTP/2 StreamingRpcClient
    let client = @skir_rpc.StreamingRpcClient::new(
      addr.url,
      request_compression="gzip",
      default_timeout_ms=5000,
    )

    // 2a. Health check
    let status = client.check_health(group, service_name="users")
    assert_eq(status, @skir_rpc.ServingStatus::Serving)

    // 2b. Unary + response header verification
    let mut served_by : String? = None
    let got = client.invoke_remote(
      group,
      @skirout_service.get_user_method,
      @skirout_service.GetUserRequest::new(
        user_id=@skirout_user.tarzan_const.user_id,
      ),
      options=@skir_rpc.CallOptions::new(on_headers=h => {
        served_by = h.get_first("x-served-by")
      }),
    )
    assert_eq(got.user, Some(@skirout_user.tarzan_const))
    assert_eq(served_by, Some("moonbit-test"))

    // 2c. Structured error detail (InvalidUserDetail JSON in RpcError.detail)
    let mut got_invalid_detail : @skirout_service.InvalidUserDetail? = None
    let _ = client.invoke_remote(
      group,
      @skirout_service.add_user_method,
      @skirout_service.AddUserRequest::new(user=make_user(0, "Zero")),
    ) catch {
      @client.RpcError(..) as err => {
        assert_eq(err.code(), @client.RpcErrorCode::InvalidArgument)
        if err.detail() != "" {
          match
            @skirout_service.InvalidUserDetail::serializer().from_json_code(
              err.detail(),
            ) {
            Ok(d) => got_invalid_detail = Some(d)
            Err(_) => ()
          }
        }
        @skirout_service.AddUserResponse::new()
      }
    }
    assert_eq(
      got_invalid_detail,
      Some(
        @skirout_service.InvalidUserDetail::new(
          field="user_id",
          reason="must be greater than 0",
        ),
      ),
    )

    // 2d. Request-streaming: BatchAddUsers
    let summary = client.invoke_request_stream(
      group,
      @skirout_service.batch_add_users_method,
      [make_user(201, "Alice"), make_user(202, "Bob")],
    )
    assert_eq(summary.added_count, 2)
    assert_eq(summary.user_ids, @client.ImmutVector::from_array([201, 202]))

    // 2e. Response-streaming: WatchUsers (existing users + live update)
    let watch = client.invoke_response_stream(
      group,
      @skirout_service.watch_users_method,
      @skirout_service.WatchUsersRequest::new(include_existing=true),
    )
    let seen_ids : Array[Int32] = []
    for _ in 0..<3 {
      match watch.next() {
        Some(ev) => seen_ids.push(ev.user.user_id)
        None => fail("Expected 3 existing users from WatchUsers")
      }
    }
    let _ = client.invoke_remote(
      group,
      @skirout_service.add_user_method,
      @skirout_service.AddUserRequest::new(user=make_user(203, "Carol")),
    )
    match watch.next() {
      Some(ev) => assert_eq(ev.user.user_id, 203)
      None => fail("Expected live UserAddedEvent for Carol")
    }
    watch.cancel()

    // 2f. Bidirectional-streaming: SupportChat
    let chat = client.open_bidi_stream(
      group, @skirout_service.support_chat_method,
    )
    chat.write(@skirout_service.ChatMessage::new(sender="alice", text="hi"))
    let r1 = chat.next()
    assert_eq(
      r1,
      Some(
        @skirout_service.ChatMessage::new(sender="support-bot", text="Echo: hi"),
      ),
    )
    chat.write(@skirout_service.ChatMessage::new(sender="alice", text="bye"))
    let r2 = chat.next()
    assert_eq(
      r2,
      Some(
        @skirout_service.ChatMessage::new(
          sender="support-bot",
          text="Echo: bye",
        ),
      ),
    )
    chat.end()

    client.close()
    server.shutdown(grace_period_ms=500)
  })
}
