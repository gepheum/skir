///|
/// Starts the embedded HTTP/1.1 SkirRPC service (`Service` from
/// `gepheum/skir-client-async`) on http://localhost:8787/myapi.
///
/// Run with:
///   moon run src --target native
async fn main {
  let users = @hashmap.HashMap([])

  let get_user = @client_async.MethodEntry::rpc(
    @skirout_service.get_user_method,
    (req, _meta) => {
      let user = users.get(req.user_id)
      @skirout_service.GetUserResponse::new(user~)
    },
  )

  let add_user = @client_async.MethodEntry::rpc(
    @skirout_service.add_user_method,
    (req, _meta) => {
      if req.user.user_id == 0 {
        raise @client.RpcError::new(
          @client.RpcErrorCode::InvalidArgument,
          "user_id must be non-zero",
        )
      }
      users.set(req.user.user_id, req.user)
      @skirout_service.AddUserResponse::new()
    },
  )

  let service = match
    @client_async.Service::new(
      [get_user, add_user],
      unrecognized_values=@client.UnrecognizedValues::Keep,
    ) {
    Ok(service) => service
    Err(_) => panic()
  }

  let server = @http.Server(@socket.Addr::parse("0.0.0.0:8787"))
  println("Listening on http://localhost:8787/myapi")
  server.run_forever() <| ((request, body, conn) => {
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
}
