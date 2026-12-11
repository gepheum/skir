// Demonstrates `StreamingRpcClient` (`skir_rpc/client`) against the standalone
// HTTP/2 `RpcServer` across all 4 RPC modes, typed error details, and health checks.
//
// Start the server first in another terminal:
//   gleam run -m standalone_server
//
// Then run this client:
//   gleam run -m streaming_client

import gleam/int
import gleam/io
import gleam/option.{None, Some}
import skir_client/headers
import skir_client/serializer
import skir_rpc/client
import skir_rpc/health
import skir_rpc/stream
import skirout/service
import skirout/user

pub fn main() {
  let opts =
    client.StreamingRpcClientOptions(
      ..client.default_options(),
      request_compression: "gzip",
      default_timeout_ms: Some(5000),
    )

  let assert Ok(c) =
    client.new_with_options("http://127.0.0.1:8787/myapi", opts)

  // 1. Built-in health check
  let assert Ok(status) = client.check_health(c, "users")
  io.println("Health status for 'users': " <> health_status_text(status))

  // 2. Unary AddUser + GetUser
  let tarzan = user.tarzan_const
  let assert Ok(_) =
    client.invoke_remote(
      c,
      service.add_user_method(),
      service.add_user_request_new(user: tarzan),
    )

  let call_opts =
    client.CallOptions(
      ..client.default_call_options(),
      on_headers: Some(fn(h) {
        case headers.get_first(h, "x-served-by") {
          Ok(v) -> io.println("Served by: " <> v)
          Error(_) -> Nil
        }
      }),
    )
  let assert Ok(got) =
    client.invoke_remote_with_options(
      c,
      service.get_user_method(),
      service.get_user_request_new(user_id: tarzan.user_id),
      call_opts,
    )
  case got.user {
    Some(u) -> io.println("Unary GetUser: " <> u.name)
    None -> io.println("Unary GetUser: not found")
  }

  // 3. Catching RpcError and decoding InvalidUserDetail JSON from detail
  let invalid_user =
    user.user_new(
      user_id: 0,
      name: "Invalid",
      quote: "",
      pets: [],
      subscription_status: user.SubscriptionStatusFree,
    )
  case
    client.invoke_remote(
      c,
      service.add_user_method(),
      service.add_user_request_new(user: invalid_user),
    )
  {
    Ok(_) -> io.println("Unexpected success for invalid user")
    Error(err) -> {
      io.println("Caught expected RpcError: " <> err.message)
      case
        serializer.from_json_code(
          service.invalid_user_detail_serializer(),
          err.detail,
        )
      {
        Ok(detail) ->
          io.println(
            "  Detail -> field=" <> detail.field <> ", reason=" <> detail.reason,
          )
        Error(_) -> io.println("  (no detail)")
      }
    }
  }

  // 4. Request-streaming: BatchAddUsers
  let batch = [
    user.user_new(
      user_id: 201,
      name: "Alice",
      quote: "Ship it.",
      pets: [],
      subscription_status: user.SubscriptionStatusPremium,
    ),
    user.user_new(
      user_id: 202,
      name: "Bob",
      quote: "Hello Skir!",
      pets: [],
      subscription_status: user.SubscriptionStatusFree,
    ),
  ]
  let assert Ok(summary) =
    client.invoke_request_stream(c, service.batch_add_users_method(), batch)
  io.println(
    "BatchAddUsers: added " <> int.to_string(summary.added_count) <> " users",
  )

  // 5. Response-streaming: WatchUsers (read existing users, then cancel)
  let assert Ok(watch_call) =
    client.invoke_response_stream(
      c,
      service.watch_users_method(),
      service.watch_users_request_new(include_existing: True),
    )
  read_watch_events(watch_call, 3)
  stream.cancel_server_stream(watch_call)

  // 6. Bidirectional-streaming: SupportChat
  let assert Ok(chat) =
    client.open_bidi_stream(c, service.support_chat_method())
  let assert Ok(Nil) =
    stream.bidi_write(
      chat,
      service.chat_message_new(sender: "alice", text: "Hello support!"),
    )
  let assert Ok(Some(reply1)) = stream.bidi_next(chat)
  io.println("SupportChat reply: [" <> reply1.sender <> "] " <> reply1.text)
  let assert Ok(Nil) =
    stream.bidi_write(
      chat,
      service.chat_message_new(sender: "alice", text: "Thanks!"),
    )
  let assert Ok(Some(reply2)) = stream.bidi_next(chat)
  io.println("SupportChat reply: [" <> reply2.sender <> "] " <> reply2.text)
  let assert Ok(Nil) = stream.bidi_end(chat)

  client.close(c)
}

fn read_watch_events(
  call: stream.ServerStreamingCall(service.UserAddedEvent),
  remaining: Int,
) -> Nil {
  case remaining <= 0 {
    True -> Nil
    False ->
      case stream.next_response(call) {
        Ok(Some(event)) -> {
          io.println("WatchUsers event: " <> event.user.name)
          read_watch_events(call, remaining - 1)
        }
        _ -> Nil
      }
  }
}

fn health_status_text(status: health.ServingStatus) -> String {
  case status {
    health.Serving -> "SERVING"
    health.NotServing -> "NOT_SERVING"
    health.Unknown -> "UNKNOWN"
    health.ServiceUnknown -> "SERVICE_UNKNOWN"
  }
}
