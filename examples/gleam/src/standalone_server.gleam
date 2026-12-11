// Standalone HTTP/2 SkirRPC server (`RpcServer` from `skir_gleam_rpc`).
//
// Serves unary and all 3 streaming RPC modes on http://127.0.0.1:8787/myapi,
// while remaining backward-compatible with HTTP/1.1 `SimpleRpcClient`,
// interactive Skir Studio (`?studio`), and `GET /myapi/healthz?service=users`.
//
// Run with:
//   gleam run -m standalone_server

import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import skir_client/rpc_error
import skir_client/serializer
import skir_client/timestamp
import skir_rpc
import skir_rpc/health
import skir_rpc/server
import skir_rpc/stream
import skirout/service
import skirout/user

type StoreMessage {
  GetUser(user_id: Int, reply: process.Subject(option.Option(user.User)))
  PutUser(u: user.User, reply: process.Subject(Int))
  ListUsers(reply: process.Subject(List(user.User)))
  Subscribe(subscriber: process.Subject(service.UserAddedEvent))
  Unsubscribe(subscriber: process.Subject(service.UserAddedEvent))
}

type StoreState {
  StoreState(
    users: Dict(Int, user.User),
    subscribers: List(process.Subject(service.UserAddedEvent)),
  )
}

fn start_store() -> process.Subject(StoreMessage) {
  let reply_subject = process.new_subject()
  let _ =
    process.spawn(fn() {
      let store_subject = process.new_subject()
      process.send(reply_subject, store_subject)
      store_loop(store_subject, StoreState(users: dict.new(), subscribers: []))
    })
  process.receive_forever(reply_subject)
}

fn store_loop(subject: process.Subject(StoreMessage), state: StoreState) -> Nil {
  let next_state = case process.receive_forever(subject) {
    GetUser(user_id, reply) -> {
      let found = case dict.get(state.users, user_id) {
        Ok(u) -> Some(u)
        Error(_) -> None
      }
      process.send(reply, found)
      state
    }
    PutUser(u, reply) -> {
      let updated = dict.insert(state.users, u.user_id, u)
      let event =
        service.user_added_event_new(
          user: u,
          added_at: timestamp.Timestamp(unix_millis: 1_744_974_198_000),
        )
      list.each(state.subscribers, fn(sub) { process.send(sub, event) })
      process.send(reply, dict.size(updated))
      StoreState(..state, users: updated)
    }
    ListUsers(reply) -> {
      process.send(reply, dict.values(state.users))
      state
    }
    Subscribe(sub) ->
      StoreState(..state, subscribers: [sub, ..state.subscribers])
    Unsubscribe(sub) ->
      StoreState(
        ..state,
        subscribers: list.filter(state.subscribers, fn(s) { s != sub }),
      )
  }
  store_loop(subject, next_state)
}

pub fn build_server() -> server.RpcServer(Nil) {
  let store = start_store()

  let opts =
    server.RpcServerOptions(
      ..server.default_options(),
      base_path: "/myapi",
      response_compression: "gzip",
    )

  server.new_with_options(opts)
  |> server.set_health_status("users", health.Serving)
  // 1. Unary RPC: GetUser
  |> server.add_method(service.get_user_method(), fn(req, ctx) {
    server.set_response_header(ctx, "x-served-by", "gleam-rpc-server")
    let found = process.call_forever(store, GetUser(req.user_id, _))
    Ok(service.get_user_response_new(user: found))
  })
  // 2. Unary RPC: AddUser (with InvalidUserDetail JSON in RpcError.detail)
  |> server.add_method(service.add_user_method(), fn(req, ctx) {
    case req.user.user_id <= 0, req.user.name == "" {
      True, _ ->
        Error(
          rpc_error.new(rpc_error.InvalidArgument, "user_id must be positive")
          |> rpc_error.with_detail(serializer.to_dense_json_code(
            service.invalid_user_detail_serializer(),
            service.invalid_user_detail_new(
              field: "user_id",
              reason: "must be greater than 0",
            ),
          )),
        )
      False, True ->
        Error(
          rpc_error.new(rpc_error.InvalidArgument, "name must not be empty")
          |> rpc_error.with_detail(serializer.to_dense_json_code(
            service.invalid_user_detail_serializer(),
            service.invalid_user_detail_new(
              field: "name",
              reason: "must not be empty",
            ),
          )),
        )
      False, False -> {
        let count = process.call_forever(store, PutUser(req.user, _))
        server.set_response_trailer(ctx, "x-user-count", int.to_string(count))
        Ok(service.add_user_response_new())
      }
    }
  })
  // 3. Response-Streaming RPC: WatchUsers
  |> server.add_response_streaming_method(
    service.watch_users_method(),
    skir_rpc.using_stream_writer(
      fn(req: service.WatchUsersRequest, writer, ctx) {
        server.flush_response_headers(ctx)
        let sub = process.new_subject()
        process.send(store, Subscribe(sub))
        server.on_cancel(ctx, fn() { process.send(store, Unsubscribe(sub)) })

        let existing_result = case req.include_existing {
          True -> {
            let existing = process.call_forever(store, ListUsers)
            let ts = timestamp.Timestamp(unix_millis: 1_744_974_198_000)
            list.try_each(existing, fn(u) {
              stream.write(
                writer,
                service.user_added_event_new(user: u, added_at: ts),
              )
            })
          }
          False -> Ok(Nil)
        }

        use _ <- result.try(existing_result)
        watch_loop(sub, writer, ctx)
      },
    ),
  )
  // 4. Request-Streaming RPC: BatchAddUsers
  |> server.add_request_streaming_method(
    service.batch_add_users_method(),
    fn(reader, ctx) {
      use users <- result.try(stream.to_list(reader))
      use ids <- result.try(
        list.try_map(users, fn(u) {
          case u.user_id <= 0 {
            True ->
              Error(
                rpc_error.new(
                  rpc_error.InvalidArgument,
                  "user_id must be positive",
                )
                |> rpc_error.with_detail(serializer.to_dense_json_code(
                  service.invalid_user_detail_serializer(),
                  service.invalid_user_detail_new(
                    field: "user_id",
                    reason: "must be greater than 0",
                  ),
                )),
              )
            False -> {
              let _ = process.call_forever(store, PutUser(u, _))
              Ok(u.user_id)
            }
          }
        }),
      )
      server.set_response_trailer(
        ctx,
        "x-batch-size",
        int.to_string(list.length(ids)),
      )
      Ok(service.batch_add_users_summary_new(
        added_count: list.length(ids),
        user_ids: ids,
      ))
    },
  )
  // 5. Bidirectional-Streaming RPC: SupportChat
  |> server.add_bidi_streaming_method(
    service.support_chat_method(),
    fn(reader, writer, _ctx) { chat_loop(reader, writer) },
  )
}

fn watch_loop(
  sub: process.Subject(service.UserAddedEvent),
  writer: stream.StreamWriter(service.UserAddedEvent),
  ctx: server.ServerCallContext(Nil),
) -> Result(Nil, rpc_error.RpcError) {
  case server.is_cancelled(ctx) {
    True -> Ok(Nil)
    False ->
      case process.receive(sub, 50) {
        Ok(event) -> {
          use _ <- result.try(stream.write(writer, event))
          watch_loop(sub, writer, ctx)
        }
        Error(Nil) -> watch_loop(sub, writer, ctx)
      }
  }
}

fn chat_loop(
  reader: stream.StreamReader(service.ChatMessage),
  writer: stream.StreamWriter(service.ChatMessage),
) -> Result(Nil, rpc_error.RpcError) {
  use next_msg <- result.try(stream.next(reader))
  case next_msg {
    None -> Ok(Nil)
    Some(msg) -> {
      use _ <- result.try(stream.write(
        writer,
        service.chat_message_new(
          sender: "support-bot",
          text: "Echo to " <> msg.sender <> ": " <> msg.text,
        ),
      ))
      chat_loop(reader, writer)
    }
  }
}

pub fn main() {
  let srv = build_server()
  let assert Ok(running) = server.listen_on(srv, "127.0.0.1", 8787)
  io.println("Standalone HTTP/2 RpcServer listening on " <> server.url(running))
  io.println("  Skir Studio:  " <> server.url(running) <> "?studio")
  io.println(
    "  Health check: " <> server.url(running) <> "/healthz?service=users",
  )
  process.sleep_forever()
}
