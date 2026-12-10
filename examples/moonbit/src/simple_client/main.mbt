///|
/// Lightweight HTTP/1.1 unary client (`SimpleRpcClient` from
/// `gepheum/skir-client-async`). Works against BOTH the embedded HTTP/1.1
/// `Service` (`moon run src --target native`) and the standalone HTTP/2
/// `RpcServer` (`moon run src/standalone_server --target native`).
///
/// Run with:
///   moon run src/simple_client --target native
async fn main {
  let client = @client_async.SimpleRpcClient::new(
    "http://127.0.0.1:8787/myapi",
    default_headers=@client.Headers::of([("x-client", "moonbit-simple")]),
  )

  let tarzan = @skirout_user.tarzan_const
  let _ = client.invoke_remote(
    @skirout_service.add_user_method,
    @skirout_service.AddUserRequest::new(user=tarzan),
  )
  println("Added user Tarzan")

  let response = client.invoke_remote(
    @skirout_service.get_user_method,
    @skirout_service.GetUserRequest::new(user_id=tarzan.user_id),
  )

  match response.user {
    Some(user) => {
      let json = @skirout_user.User::serializer().to_readable_json(user)
      println("Got user: " + json.stringify())
    }
    None => println("User not found")
  }

  client.close()
}
