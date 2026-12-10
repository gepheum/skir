// Zero-dependency HTTP/1.1 unary client (`SimpleRpcClient` from
// `skir_client/simple_rpc_client`).
//
// Compatible with BOTH the embedded HTTP/1.1 `Service` (`gleam run -m start_service`)
// and the standalone HTTP/2 `RpcServer` (`gleam run -m standalone_server`).
//
// Run with:
//   gleam run -m simple_client

import gleam/int
import gleam/io
import gleam/list
import gleam/option
import skir_client
import skir_client/headers
import skir_client/simple_rpc_client
import skirout/service
import skirout/user

pub fn main() {
  let opts =
    simple_rpc_client.SimpleRpcClientOptions(
      ..simple_rpc_client.default_options(),
      default_headers: headers.of([#("x-client", "gleam-simple")]),
    )
  let assert Ok(client) =
    simple_rpc_client.new_with_options("http://127.0.0.1:8787/myapi", opts)

  let users_to_add = [
    user.user_new(
      name: "John Doe",
      pets: [],
      quote: "Coffee is just a socially acceptable form of rage.",
      subscription_status: user.SubscriptionStatusFree,
      user_id: 42,
    ),
    user.tarzan_const,
  ]

  users_to_add
  |> list.each(fn(u) {
    let assert Ok(_) =
      simple_rpc_client.invoke_remote(
        client,
        service.add_user_method(),
        service.add_user_request_new(user: u),
      )
    io.println(
      "Added user \"" <> u.name <> "\" (id=" <> int.to_string(u.user_id) <> ")",
    )
  })

  let tarzan = user.tarzan_const
  let assert Ok(get_resp) =
    simple_rpc_client.invoke_remote(
      client,
      service.get_user_method(),
      service.get_user_request_new(user_id: tarzan.user_id),
    )

  case get_resp.user {
    option.Some(found_user) ->
      io.println(
        "Got user: "
        <> skir_client.to_readable_json_code(user.user_serializer(), found_user),
      )
    option.None -> io.println("User not found")
  }
}
