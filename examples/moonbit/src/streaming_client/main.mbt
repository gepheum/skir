///|
/// Demonstrates `StreamingRpcClient` (`gepheum/skir-rpc`) against the standalone
/// HTTP/2 `RpcServer` across all 4 RPC modes, typed error details, and health checks.
///
/// Start the server first in another terminal:
///   moon run src/standalone_server --target native
///
/// Then run this client:
///   moon run src/streaming_client --target native
async fn main {
  let client = @skir_rpc.StreamingRpcClient::new(
    "http://127.0.0.1:8787/myapi",
    request_compression="gzip",
    default_timeout_ms=5000,
  )

  @async.with_task_group(group => {
    // 1. Built-in health check
    let status = client.check_health(group, service_name="users")
    println("Health status for 'users': " + status.to_string())

    // 2. Unary AddUser + GetUser
    let tarzan = @skirout_user.tarzan_const
    let _ = client.invoke_remote(
      group,
      @skirout_service.add_user_method,
      @skirout_service.AddUserRequest::new(user=tarzan),
    )
    let got = client.invoke_remote(
      group,
      @skirout_service.get_user_method,
      @skirout_service.GetUserRequest::new(user_id=tarzan.user_id),
      options=@skir_rpc.CallOptions::new(on_headers=h => {
        println("Served by: " + h.get_first("x-served-by").unwrap_or("unknown"))
      }),
    )
    println(
      "Unary GetUser: " + got.user.map(fn(u) { u.name }).unwrap_or("none"),
    )

    // 3. Catching RpcError and decoding InvalidUserDetail JSON from detail
    let invalid_user = @skirout_user.User::new(
      user_id=0,
      name="Invalid",
      quote="",
      pets=@client.ImmutVector::from_array([]),
      subscription_status=@skirout_user.SubscriptionStatus::free(),
    )
    let _ = client.invoke_remote(
      group,
      @skirout_service.add_user_method,
      @skirout_service.AddUserRequest::new(user=invalid_user),
    ) catch {
      @client.RpcError(..) as err => {
        println("Caught expected RpcError: " + err.message())
        if err.detail() != "" {
          match
            @skirout_service.InvalidUserDetail::serializer().from_json_code(
              err.detail(),
            ) {
            Ok(detail) =>
              println(
                "  Detail -> field=" +
                detail.field +
                ", reason=" +
                detail.reason,
              )
            Err(_) => println("  (invalid detail)")
          }
        }
        @skirout_service.AddUserResponse::new()
      }
    }

    // 4. Request-streaming: BatchAddUsers
    let batch = [
      @skirout_user.User::new(
        user_id=201,
        name="Alice",
        quote="Ship it.",
        pets=@client.ImmutVector::from_array([]),
        subscription_status=@skirout_user.SubscriptionStatus::premium(),
      ),
      @skirout_user.User::new(
        user_id=202,
        name="Bob",
        quote="Hello Skir!",
        pets=@client.ImmutVector::from_array([]),
        subscription_status=@skirout_user.SubscriptionStatus::free(),
      ),
    ]
    let summary = client.invoke_request_stream(
      group, @skirout_service.batch_add_users_method, batch,
    )
    println(
      "BatchAddUsers: added " + summary.added_count.to_string() + " users",
    )

    // 5. Response-streaming: WatchUsers (read existing users, then cancel)
    let watch_stream = client.invoke_response_stream(
      group,
      @skirout_service.watch_users_method,
      @skirout_service.WatchUsersRequest::new(include_existing=true),
    )
    let mut seen = 0
    while watch_stream.next() is Some(event) {
      println("WatchUsers event: " + event.user.name)
      seen = seen + 1
      if seen >= 3 {
        watch_stream.cancel()
        break
      }
    }

    // 6. Bidirectional-streaming: SupportChat
    let chat = client.open_bidi_stream(
      group, @skirout_service.support_chat_method,
    )
    chat.write(
      @skirout_service.ChatMessage::new(sender="alice", text="Hello support!"),
    )
    if chat.next() is Some(reply) {
      println("SupportChat reply: [" + reply.sender + "] " + reply.text)
    }
    chat.write(
      @skirout_service.ChatMessage::new(sender="alice", text="Thanks!"),
    )
    if chat.next() is Some(reply) {
      println("SupportChat reply: [" + reply.sender + "] " + reply.text)
    }
    chat.end()

    client.close()
  })
}
