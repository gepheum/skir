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
