///|
async test "RpcServer and StreamingRpcClient full E2E: all 4 modes, compression, headers, trailers, errors, interceptors, health, HTTP/1.1" {
  let unary_m : @client.Method[String, String] = {
    name: "Echo",
    number: 1001,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Echoes a string",
  }
  let resp_stream_m : @client.ResponseStreamingMethod[Int32, String] = {
    name: "CountUp",
    number: 1002,
    request_serializer: @client.int32_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Streams N items",
  }
  let req_stream_m : @client.RequestStreamingMethod[Int32, Int32] = {
    name: "Sum",
    number: 1003,
    request_serializer: @client.int32_serializer(),
    response_serializer: @client.int32_serializer(),
    doc: "Sums streamed ints",
  }
  let bidi_m : @client.BidiStreamingMethod[String, String] = {
    name: "Chat",
    number: 1004,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Bidirectional echo",
  }
  let fail_m : @client.Method[String, String] = {
    name: "FailWithDetail",
    number: 1005,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Raises RpcError with typed detail",
  }
  let mid_stream_fail_m : @client.ResponseStreamingMethod[String, String] = {
    name: "MidStreamFail",
    number: 1006,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Yields one item then fails",
  }
  let slow_stream_m : @client.ResponseStreamingMethod[String, String] = {
    name: "SlowStream",
    number: 1007,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Streams until cancelled",
  }

  let mut server_saw_cancel = false
  let mut server_interceptor_count = 0

  let server = RpcServer::new(
    base_path="/api",
    response_compression="gzip",
    min_compression_bytes=32,
    enable_cors=true,
    auth_extractor=headers => {
      match headers.get_first("authorization") {
        Some(v) => v
        None => "guest"
      }
    },
    interceptors=[
      {
        intercept: (call, next) => {
          server_interceptor_count = server_interceptor_count + 1
          call.ctx.response_headers.set("x-intercepted", "yes")
          next()
        },
      },
    ],
  )

  server.add_method(unary_m, (req, ctx) => {
    ctx.response_headers.set("x-auth", ctx.auth)
    ctx.response_trailers.set("x-trailer", "done")
    "echo:" + req
  })

  server.add_response_streaming_method(
    resp_stream_m,
    using_stream_writer((count, writer, ctx) => {
      ctx.response_headers.set("x-stream", "count")
      ctx.flush_response_headers()
      for i in 0..<count {
        writer.write("item-" + i.to_string())
      }
      ctx.response_trailers.set("x-count", count.to_string())
    }),
  )

  server.add_request_streaming_method(req_stream_m, (reader, _ctx) => {
    let mut total : Int32 = 0
    while true {
      match reader.next() {
        Some(n) => total = total + n
        None => break
      }
    }
    total
  })

  server.add_bidi_streaming_method(bidi_m, (reader, writer, _ctx) => {
    while true {
      match reader.next() {
        Some(msg) => writer.write("reply:" + msg)
        None => break
      }
    }
  })

  server.add_method(fail_m, (req, _ctx) => {
    raise @client.RpcError::new(
      @client.RpcErrorCode::ResourceExhausted,
      "quota hit for " + req,
      headers=@client.Headers::of([("x-retry-after", "500")]),
    ).with_detail(@client.string_serializer(), "detail:" + req)
  })

  server.add_response_streaming_method(mid_stream_fail_m, (req, writer, _ctx) => {
    writer.write("first:" + req)
    raise @client.RpcError::new(
      @client.RpcErrorCode::Aborted,
      "stream aborted mid-way",
    ).with_detail(@client.int32_serializer(), 42)
  })

  server.add_response_streaming_method(slow_stream_m, (_req, writer, ctx) => {
    ctx.on_cancel(() => server_saw_cancel = true)
    ctx.flush_response_headers()
    let mut i = 0
    while !ctx.is_cancelled() && i < 100 {
      writer.write("tick-" + i.to_string()) catch {
        _ => break
      }
      i = i + 1
      @async.sleep(30)
    }
  })

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let mut client_interceptor_count = 0
    let client = StreamingRpcClient::new(
      addr.url,
      default_headers=@client.Headers::of([("authorization", "Bearer tok1")]),
      request_compression="gzip",
      min_compression_bytes=32,
      interceptors=[
        {
          intercept: (call, next) => {
            client_interceptor_count = client_interceptor_count + 1
            next(call.with_header("x-client-tag", "mbt"))
          },
        },
      ],
    )
    client.connect(group)

    // 1. Unary + compression (>32 bytes) + headers + trailers
    let long_msg = "hello-moonbit-skir-rpc-compressed-payload-1234567890"
    let mut got_hdr : String? = None
    let mut got_trl : String? = None
    let unary_resp = client.invoke_remote(
      group,
      unary_m,
      long_msg,
      options=CallOptions::new(on_headers=h => got_hdr = h.get("x-auth"), on_trailers=t => {
        got_trl = t.get("x-trailer")
      }),
    )
    assert_eq(unary_resp, "echo:" + long_msg)
    assert_eq(got_hdr, Some("Bearer tok1"))
    assert_eq(got_trl, Some("done"))
    assert_true(server_interceptor_count >= 1)
    assert_true(client_interceptor_count >= 1)

    // 2. Response streaming
    let rs = client.invoke_response_stream(group, resp_stream_m, 4)
    let items = rs.collect()
    assert_eq(items, ["item-0", "item-1", "item-2", "item-3"])
    assert_eq(rs.headers().get("x-stream"), Some("count"))
    assert_eq(rs.trailers().get("x-count"), Some("4"))

    // 3. Request streaming (array + push open_client_stream)
    let sum1 = client.invoke_request_stream(group, req_stream_m, [10, 20, 30])
    assert_eq(sum1, 60)
    let wcall = client.open_client_stream(group, req_stream_m)
    wcall.write(5)
    wcall.write(7)
    wcall.end()
    assert_eq(wcall.response(), 12)

    // 4. Bidirectional streaming
    let bidi = client.open_bidi_stream(group, bidi_m)
    bidi.write("ping")
    assert_eq(bidi.next(), Some("reply:ping"))
    bidi.write("pong")
    assert_eq(bidi.next(), Some("reply:pong"))
    bidi.end()
    assert_eq(bidi.next(), None)

    // 5. Typed RpcError details (unary)
    let mut unary_err : @client.RpcError? = None
    let _ : String? = Some(client.invoke_remote(group, fail_m, "u99")) catch {
      e => {
        unary_err = Some(e)
        None
      }
    }
    match unary_err {
      Some(e) => {
        assert_eq(e.code(), @client.RpcErrorCode::ResourceExhausted)
        assert_eq(e.message(), "quota hit for u99")
        assert_eq(e.headers().get("x-retry-after"), Some("500"))
        assert_eq(e.get_detail(@client.string_serializer()), Some("detail:u99"))
      }
      None => fail("expected RpcError")
    }

    // 6. Mid-stream 0x02 error
    let ms = client.invoke_response_stream(group, mid_stream_fail_m, "x")
    assert_eq(ms.next(), Some("first:x"))
    let mut mid_err : @client.RpcError? = None
    let _ = ms.next() catch {
      e => {
        mid_err = Some(e)
        None
      }
    }
    match mid_err {
      Some(e) => {
        assert_eq(e.code(), @client.RpcErrorCode::Aborted)
        assert_eq(e.get_detail(@client.int32_serializer()), Some(42))
      }
      None => fail("expected mid-stream RpcError")
    }

    // 7. Client stream cancellation -> server ctx.is_cancelled()
    let slow = client.invoke_response_stream(group, slow_stream_m, "go")
    assert_eq(slow.next(), Some("tick-0"))
    slow.cancel()
    @async.sleep(60)
    assert_eq(server_saw_cancel, true)

    // 8. Built-in health Check, Watch, and HTTP/1.1 GET /healthz
    assert_eq(client.check_health(group), ServingStatus::Serving)
    server.set_health_status("payments", ServingStatus::Serving)
    assert_eq(
      client.check_health(group, service_name="payments"),
      ServingStatus::Serving,
    )
    let watch = client.watch_health(group, service_name="payments")
    assert_eq(watch.next(), Some(ServingStatus::Serving))
    server.set_health_status("payments", ServingStatus::NotServing)
    assert_eq(watch.next(), Some(ServingStatus::NotServing))
    watch.cancel()

    let (hz_resp, hz_body) = @http.get(addr.url + "/healthz")
    assert_eq(hz_resp.code, 200)
    assert_eq(hz_body.text(), "SERVING")

    // 9. HTTP/1.1 ?list, ?studio, GET unary, and POST unary
    let (list_resp, list_body) = @http.get(addr.url + "?list")
    assert_eq(list_resp.code, 200)
    assert_true(list_body.text().contains("\"Echo\""))
    assert_true(list_body.text().contains("\"requestStream\""))

    let (studio_resp, studio_body) = @http.get(addr.url + "?studio")
    assert_eq(studio_resp.code, 200)
    assert_true(studio_body.text().contains("<skir-studio-app>"))

    let (empty_resp, empty_body) = @http.get(addr.url)
    assert_eq(empty_resp.code, 200)
    assert_true(empty_body.text().contains("<skir-studio-app>"))

    let (post_resp, post_body) = @http.post(addr.url, "Echo:1001::\"hi-http1\"")
    assert_eq(post_resp.code, 200)
    assert_eq(post_body.text(), "\"echo:hi-http1\"")

    client.close()
    server.shutdown(grace_period_ms=500)
  })
}

///|
async test "RetryPolicy and DNS RoundRobin load balancing" {
  let ping_m : @client.Method[String, String] = {
    name: "Ping",
    number: 2001,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let mut attempts = 0
  let s1 = RpcServer::new_unauthenticated(base_path="/svc")
  s1.add_method(ping_m, (req, _ctx) => {
    attempts = attempts + 1
    if attempts < 3 {
      raise @client.RpcError::new(
        @client.RpcErrorCode::Unavailable,
        "transient failure",
      )
    }
    "ok:" + req
  })

  @async.with_task_group(group => {
    let addr = s1.listen(group)
    let client = StreamingRpcClient::new(
      "dns:///my-service:" + addr.port.to_string() + "/svc",
      load_balancing_policy=LoadBalancingPolicy::RoundRobin,
      dns_resolver=_ => ["127.0.0.1"],
      retry_policy=RetryPolicy::new(
        max_attempts=3,
        initial_backoff_ms=10,
        max_backoff_ms=50,
      ),
    )
    let res = client.invoke_remote(group, ping_m, "world")
    assert_eq(res, "ok:world")
    assert_eq(attempts, 3)

    client.close()
    s1.shutdown(grace_period_ms=500)
  })
}

///|
async test "Framed Skir binary serialization, JSON compat, and RpcServer max_nesting_depth" {
  let echo_m : @client.Method[String, String] = {
    name: "Echo",
    number: 3001,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let nested_ser = @client.vector_serializer(
    @client.vector_serializer(@client.int32_serializer()),
  )
  let deep_ser = @client.vector_serializer(nested_ser)
  let nested_m : @client.Method[_, _] = {
    name: "Nested",
    number: 3002,
    request_serializer: nested_ser,
    response_serializer: nested_ser,
    doc: "",
  }

  let server = RpcServer::new_unauthenticated(max_nesting_depth=2)
  server.add_method(echo_m, (req, _ctx) => "echo:" + req)
  server.add_method(nested_m, (req, _ctx) => req)

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let client = StreamingRpcClient::new(addr.url)

    // 1. Incoming JSON frame accepted transparently; server replies in Skir binary ("skir" prefix)
    let json_frame = encode_message_frame(
      @utf8.encode("\"from-json\""),
      identity_codec(),
      256,
      4194304,
    )
    let (resp1, body1) = @http.post(addr.url + "/Echo:3001", json_frame, headers={
      "content-type": "application/skir",
    })
    assert_eq(resp1.code, 200)
    let dec1 = FrameDecoder::new()
    let frames1 = dec1.push(body1.binary())
    assert_eq(frames1.length(), 2)
    assert_true(!frames1[0].is_end_stream())
    let payload = frames1[0].payload
    assert_true(payload.length() >= 4)
    assert_eq(payload[0], b's')
    assert_eq(payload[1], b'k')
    assert_eq(payload[2], b'i')
    assert_eq(payload[3], b'r')
    assert_eq(
      @client.string_serializer().from_bytes(payload),
      Ok("echo:from-json"),
    )

    // 2. Framed max_nesting_depth: depth 2 accepted via StreamingRpcClient
    let v2 = nested_ser.from_json_code("[[1,2]]").unwrap()
    let ok_nested = client.invoke_remote(group, nested_m, v2)
    assert_eq(nested_ser.to_dense_json_code(ok_nested), "[[1,2]]")

    // 3. Framed max_nesting_depth: depth 3 Skir binary rejected with InvalidArgument (code 3)
    let v3 = deep_ser.from_json_code("[[[1]]]").unwrap()
    let deep_bin = deep_ser.to_bytes(v3)
    let deep_frame = encode_message_frame(
      deep_bin,
      identity_codec(),
      256,
      4194304,
    )
    let (resp_bin, body_bin) = @http.post(
      addr.url + "/Nested:3002",
      deep_frame,
      headers={ "content-type": "application/skir" },
    )
    assert_eq(resp_bin.code, 200)
    let dec_bin = FrameDecoder::new()
    let frames_bin = dec_bin.push(body_bin.binary())
    assert_eq(frames_bin.length(), 1)
    assert_true(frames_bin[0].is_end_stream())
    let env = decode_end_stream_envelope(frames_bin[0].payload)
    assert_eq(env.code, 3)

    // 4. HTTP/1.1 unary fallback: colon & JSON object depth limits
    let (r_ok_c, _) = @http.post(addr.url, "Nested:3002::[[1,2]]")
    assert_eq(r_ok_c.code, 200)
    let (r_err_c, _) = @http.post(addr.url, "Nested:3002::[[[1]]]")
    assert_eq(r_err_c.code, 400)
    let (r_ok_j, _) = @http.post(
      addr.url,
      "{\"method\":\"Nested\",\"request\":[[1,2]]}",
    )
    assert_eq(r_ok_j.code, 200)
    let (r_err_j, _) = @http.post(
      addr.url,
      "{\"method\":\"Nested\",\"request\":[[[1]]]}",
    )
    assert_eq(r_err_j.code, 400)

    client.close()
    server.shutdown(grace_period_ms=500)
  })
}

///|
async test "RpcServer expose_schema=false hides ?list, ?studio, and empty query" {
  let echo_m : @client.Method[String, String] = {
    name: "Echo",
    number: 3010,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "Echoes input",
  }
  let server = RpcServer::new_unauthenticated(
    base_path="/rpc",
    expose_schema=false,
  )
  server.add_method(echo_m, (req, _ctx) => "echo:" + req)

  @async.with_task_group(group => {
    let addr = server.listen(group)

    let (list_resp, list_body) = @http.get(addr.url + "?list")
    assert_eq(list_resp.code, 404)
    assert_eq(list_body.text(), "not found")

    let (studio_resp, studio_body) = @http.get(addr.url + "?studio")
    assert_eq(studio_resp.code, 404)
    assert_eq(studio_body.text(), "not found")

    let (empty_resp, empty_body) = @http.get(addr.url)
    assert_eq(empty_resp.code, 404)
    assert_eq(empty_body.text(), "not found")

    // Normal HTTP/1.1 unary RPC still succeeds
    let (post_resp, post_body) = @http.post(addr.url, "Echo:3010::\"hi\"")
    assert_eq(post_resp.code, 200)
    assert_eq(post_body.text(), "\"echo:hi\"")

    // Normal framed RPC call still succeeds
    let client = StreamingRpcClient::new(addr.url)
    let res = client.invoke_remote(group, echo_m, "world")
    assert_eq(res, "echo:world")

    client.close()
    server.shutdown(grace_period_ms=500)
  })
}
