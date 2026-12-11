import gleam/dict
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should
import skir_client/headers
import skir_client/rpc_error
import skir_client/serializer
import skir_client/service as service_
import skir_client/simple_rpc_client
import skir_rpc/client
import skir_rpc/health
import skir_rpc/server
import skir_rpc/stream
import skirout/service
import skirout/user
import standalone_server

fn make_user(id: Int, name: String) -> user.User {
  user.user_new(
    user_id: id,
    name: name,
    quote: "Quote from " <> name,
    pets: [],
    subscription_status: user.SubscriptionStatusFree,
  )
}

pub fn embedded_service_test() {
  let svc =
    service_.new(empty_message: Nil)
    |> service_.add_method(service.get_user_method(), fn(req, req_meta, store) {
      let found = case dict.get(store, req.user_id) {
        Ok(u) -> Some(u)
        Error(_) -> None
      }
      #(Ok(service.get_user_response_new(user: found)), req_meta, Nil)
    })

  let store = dict.from_list([#(user.tarzan_const.user_id, user.tarzan_const)])
  let #(raw, _) =
    service_.handle_request(svc, "GetUser:12345::[123]", Nil, store)
  raw.status_code |> should.equal(200)
  raw.content_type |> should.equal("application/json")
}

pub fn standalone_rpc_server_end_to_end_test() {
  let srv = standalone_server.build_server()
  let assert Ok(running) = server.listen_on(srv, "127.0.0.1", 0)
  let base_url = server.url(running)

  let seeded = make_user(101, "Tarzan")

  // 1. Backward-compatible HTTP/1.1 SimpleRpcClient against RpcServer
  let assert Ok(simple) = simple_rpc_client.new(base_url)
  let assert Ok(_) =
    simple_rpc_client.invoke_remote(
      simple,
      service.add_user_method(),
      service.add_user_request_new(user: seeded),
    )
  let assert Ok(simple_got) =
    simple_rpc_client.invoke_remote(
      simple,
      service.get_user_method(),
      service.get_user_request_new(user_id: seeded.user_id),
    )
  simple_got.user |> should.equal(Some(seeded))

  // 2. Full HTTP/2 StreamingRpcClient
  let opts =
    client.StreamingRpcClientOptions(
      ..client.default_options(),
      request_compression: "gzip",
      default_timeout_ms: Some(5000),
    )
  let assert Ok(c) = client.new_with_options(base_url, opts)

  // 2a. Built-in health check
  let assert Ok(status) = client.check_health(c, "users")
  status |> should.equal(health.Serving)

  // 2b. Unary + response headers
  let header_subject = process.new_subject()
  let call_opts =
    client.CallOptions(
      ..client.default_call_options(),
      on_headers: Some(fn(h) {
        process.send(header_subject, headers.get_first(h, "x-served-by"))
      }),
    )
  let assert Ok(got) =
    client.invoke_remote_with_options(
      c,
      service.get_user_method(),
      service.get_user_request_new(user_id: seeded.user_id),
      call_opts,
    )
  got.user |> should.equal(Some(seeded))
  process.receive(header_subject, 1000)
  |> should.equal(Ok(Ok("gleam-rpc-server")))

  // 2c. Structured error detail (InvalidUserDetail JSON in RpcError.detail)
  let assert Error(err) =
    client.invoke_remote(
      c,
      service.add_user_method(),
      service.add_user_request_new(user: make_user(0, "Zero")),
    )
  err.code |> should.equal(rpc_error.InvalidArgument)
  serializer.from_json_code(
    service.invalid_user_detail_serializer(),
    err.detail,
  )
  |> should.equal(
    Ok(service.invalid_user_detail_new(
      field: "user_id",
      reason: "must be greater than 0",
    )),
  )

  // 2d. Request-streaming: BatchAddUsers
  let assert Ok(summary) =
    client.invoke_request_stream(c, service.batch_add_users_method(), [
      make_user(201, "Alice"),
      make_user(202, "Bob"),
    ])
  summary.added_count |> should.equal(2)
  summary.user_ids |> should.equal([201, 202])

  // 2e. Response-streaming: WatchUsers (existing users + live update)
  let assert Ok(watch_call) =
    client.invoke_response_stream(
      c,
      service.watch_users_method(),
      service.watch_users_request_new(include_existing: True),
    )
  let existing_ids = collect_n_watch_ids(watch_call, 3, [])
  list.length(existing_ids) |> should.equal(3)

  let assert Ok(_) =
    client.invoke_remote(
      c,
      service.add_user_method(),
      service.add_user_request_new(user: make_user(203, "Carol")),
    )
  let assert Ok(Some(live_ev)) = stream.next_response(watch_call)
  live_ev.user.user_id |> should.equal(203)
  stream.cancel_server_stream(watch_call)

  // 2f. Bidirectional-streaming: SupportChat
  let assert Ok(chat) =
    client.open_bidi_stream(c, service.support_chat_method())
  let assert Ok(Nil) =
    stream.bidi_write(
      chat,
      service.chat_message_new(sender: "alice", text: "hi"),
    )
  let assert Ok(Some(reply1)) = stream.bidi_next(chat)
  reply1
  |> should.equal(service.chat_message_new(
    sender: "support-bot",
    text: "Echo to alice: hi",
  ))
  let assert Ok(Nil) =
    stream.bidi_write(
      chat,
      service.chat_message_new(sender: "alice", text: "bye"),
    )
  let assert Ok(Some(reply2)) = stream.bidi_next(chat)
  reply2
  |> should.equal(service.chat_message_new(
    sender: "support-bot",
    text: "Echo to alice: bye",
  ))
  let assert Ok(Nil) = stream.bidi_end(chat)

  client.close(c)
  server.shutdown(running, 500)
}

fn collect_n_watch_ids(
  call: stream.ServerStreamingCall(service.UserAddedEvent),
  remaining: Int,
  acc: List(Int),
) -> List(Int) {
  case remaining <= 0 {
    True -> list.reverse(acc)
    False -> {
      let assert Ok(Some(ev)) = stream.next_response(call)
      collect_n_watch_ids(call, remaining - 1, [ev.user.user_id, ..acc])
    }
  }
}
