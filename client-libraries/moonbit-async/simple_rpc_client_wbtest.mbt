///|
async test "Service and SimpleRpcClient round-trip with structured RpcError details" {
  let echo_method : @client.Method[String, String] = {
    name: "Echo",
    number: 101,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Echoes a string",
  }
  let fail_method : @client.Method[String, String] = {
    name: "Fail",
    number: 102,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Returns structured RpcError",
  }
  let slow_method : @client.Method[String, String] = {
    name: "Slow",
    number: 103,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Sleeps",
  }

  let echo_entry = MethodEntry::rpc(echo_method, (req, meta : String) => {
    meta + ":" + req
  })
  let fail_entry = MethodEntry::rpc(fail_method, (req, _meta : String) => {
    raise @client.RpcError::new(
      @client.RpcErrorCode::ResourceExhausted,
      "quota exceeded: " + req,
      headers=@client.Headers::of([("x-retry-after", "42")]),
    ).with_detail(@client.string_serializer(), "detail:" + req)
  })
  let slow_entry = MethodEntry::rpc(slow_method, (req, _meta : String) => {
    @async.sleep(500)
    req
  })

  let service = match
    Service::new([echo_entry, fail_entry, slow_entry], error_logger=_ => ()) {
    Ok(s) => s
    Err(e) => fail("Service::new failed: " + e)
  }

  @async.with_task_group(group => {
    let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    let port = server.addr.port()
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((request, body, conn) => {
        let body_text = match request.meth {
          Get => get_percent_decoded_query_from_url(request.path)
          _ => body.read_all().text()
        }
        let caller = match
          request.headers.get(@http.CaseInsensitiveString("x-caller")) {
          Some(v) => v
          None => "anon"
        }
        let resp = service.handle_request(body_text, caller)
        let extra : Array[(@http.CaseInsensitiveString, String)] = [
          (@http.CaseInsensitiveString("Content-Type"), resp.content_type),
          (@http.CaseInsensitiveString("X-Server"), "moonbit-service"),
        ]
        for pair in resp.headers.entries() {
          let (k, v) = pair
          extra.push((@http.CaseInsensitiveString(k), v))
        }
        conn.send_response(
          resp.status_code,
          resp.status_text,
          extra_headers=Map(extra),
        )
        conn.write_string(resp.data)
      })
    })

    let url = "http://127.0.0.1:" + port.to_string() + "/rpc"
    let client = SimpleRpcClient::new(
      url,
      default_headers=@client.Headers::of([("x-caller", "alice")]),
    )

    // 1. Unary success + on_headers
    let mut saw_server_header : String? = None
    let res = client.invoke_remote(echo_method, "hello", on_headers=fn(h) {
      saw_server_header = h.get("x-server")
    })
    assert_eq(res, "alice:hello")
    assert_eq(saw_server_header, Some("moonbit-service"))

    // 2. Per-call header override
    let res2 = client.invoke_remote(
      echo_method,
      "world",
      headers=@client.Headers::of([("x-caller", "bob")]),
    )
    assert_eq(res2, "bob:world")

    // 3. Structured RpcError + typed detail + custom header
    let mut got_err : @client.RpcError? = None
    let _ : String? = Some(client.invoke_remote(fail_method, "u42")) catch {
      err => {
        got_err = Some(err)
        None
      }
    }
    match got_err {
      Some(err) => {
        assert_eq(err.code(), @client.RpcErrorCode::ResourceExhausted)
        assert_eq(err.message(), "quota exceeded: u42")
        assert_eq(err.headers().get("x-retry-after"), Some("42"))
        assert_eq(
          err.get_detail(@client.string_serializer()),
          Some("detail:u42"),
        )
      }
      None => fail("expected RpcError")
    }

    // 4. Timeout
    let mut timeout_err : @client.RpcError? = None
    let _ : String? = Some(
      client.invoke_remote(slow_method, "x", timeout_ms=50),
    ) catch {
      err => {
        timeout_err = Some(err)
        None
      }
    }
    match timeout_err {
      Some(err) => assert_eq(err.code(), @client.RpcErrorCode::DeadlineExceeded)
      None => fail("expected DeadlineExceeded")
    }

    // 5. Close rejects further calls
    client.close()
    let mut closed_err : @client.RpcError? = None
    let _ : String? = Some(client.invoke_remote(echo_method, "after")) catch {
      err => {
        closed_err = Some(err)
        None
      }
    }
    match closed_err {
      Some(err) => assert_eq(err.code(), @client.RpcErrorCode::Cancelled)
      None => fail("expected Cancelled after close")
    }

    server.close()
  })
}

///|
test "SimpleRpcClient validates URL" {
  let bad1 : Result[SimpleRpcClient, @client.RpcError] = Ok(
    SimpleRpcClient::new("ftp://example.com/rpc"),
  ) catch {
    e => Err(e)
  }
  match bad1 {
    Err(e) => assert_eq(e.code(), @client.RpcErrorCode::InvalidArgument)
    Ok(_) => fail("expected InvalidArgument")
  }

  let bad2 : Result[SimpleRpcClient, @client.RpcError] = Ok(
    SimpleRpcClient::new("http://example.com/rpc?foo=bar"),
  ) catch {
    e => Err(e)
  }
  match bad2 {
    Err(e) => assert_eq(e.code(), @client.RpcErrorCode::InvalidArgument)
    Ok(_) => fail("expected InvalidArgument for query")
  }
}

///|
async test "Service enforces max_nesting_depth" {
  let nested_ser = @client.vector_serializer(
    @client.vector_serializer(@client.int32_serializer()),
  )
  let nested_method : @client.Method[_, _] = {
    name: "Nested",
    number: 111,
    request_serializer: nested_ser,
    response_serializer: nested_ser,
    doc: "",
  }
  let entry = MethodEntry::rpc(nested_method, (req, _meta : Unit) => req)
  let svc = match
    Service::new([entry], max_nesting_depth=2, error_logger=_ => ()) {
    Ok(s) => s
    Err(e) => fail("Service::new failed: " + e)
  }

  let r_ok_colon = svc.handle_request("Nested:111::[[1,2]]", ())
  assert_eq(r_ok_colon.status_code, 200)
  let r_err_colon = svc.handle_request("Nested:111::[[[1]]]", ())
  assert_eq(r_err_colon.status_code, 400)

  let r_ok_json = svc.handle_request(
    "{\"method\":\"Nested\",\"request\":[[1,2]]}",
    (),
  )
  assert_eq(r_ok_json.status_code, 200)
  let r_err_json = svc.handle_request(
    "{\"method\":\"Nested\",\"request\":[[[1]]]}",
    (),
  )
  assert_eq(r_err_json.status_code, 400)
}

///|
async test "Service expose_schema option" {
  let echo_method : @client.Method[String, String] = {
    name: "Echo",
    number: 112,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Echoes a string",
  }
  let entry = MethodEntry::rpc(echo_method, (req, _meta : Unit) => "echo:" + req)

  // Default (expose_schema = true) serves list, studio, and empty query
  let default_svc = match Service::new([entry], error_logger=_ => ()) {
    Ok(s) => s
    Err(e) => fail("Service::new failed: " + e)
  }
  assert_eq(default_svc.handle_request("list", ()).status_code, 200)
  assert_eq(default_svc.handle_request("studio", ()).status_code, 200)
  assert_eq(default_svc.handle_request("", ()).status_code, 200)

  // expose_schema = false returns 404 for list, studio, and empty query
  let hidden_svc = match
    Service::new([entry], expose_schema=false, error_logger=_ => ()) {
    Ok(s) => s
    Err(e) => fail("Service::new failed: " + e)
  }
  let list_404 = hidden_svc.handle_request("list", ())
  assert_eq(list_404.status_code, 404)
  assert_eq(list_404.content_type, "text/plain; charset=utf-8")
  assert_eq(list_404.data, "not found")

  let studio_404 = hidden_svc.handle_request("studio", ())
  assert_eq(studio_404.status_code, 404)
  assert_eq(studio_404.content_type, "text/plain; charset=utf-8")
  assert_eq(studio_404.data, "not found")

  let empty_404 = hidden_svc.handle_request("", ())
  assert_eq(empty_404.status_code, 404)
  assert_eq(empty_404.content_type, "text/plain; charset=utf-8")
  assert_eq(empty_404.data, "not found")

  // Normal RPC calls still succeed
  let rpc_ok = hidden_svc.handle_request("Echo:112::\"hello\"", ())
  assert_eq(rpc_ok.status_code, 200)
  assert_eq(rpc_ok.data, "\"echo:hello\"")
}
