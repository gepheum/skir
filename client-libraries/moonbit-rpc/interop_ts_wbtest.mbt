///|
async test "interop: MoonBit StreamingRpcClient -> TypeScript RpcServer" {
  let echo_m : @client.Method[String, String] = {
    name: "Echo",
    number: 1001,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let count_up_m : @client.ResponseStreamingMethod[Int32, String] = {
    name: "CountUp",
    number: 1002,
    request_serializer: @client.int32_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let sum_m : @client.RequestStreamingMethod[Int32, Int32] = {
    name: "Sum",
    number: 1003,
    request_serializer: @client.int32_serializer(),
    response_serializer: @client.int32_serializer(),
    doc: "",
  }
  let chat_m : @client.BidiStreamingMethod[String, String] = {
    name: "Chat",
    number: 1004,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let fail_m : @client.Method[String, String] = {
    name: "FailWithDetail",
    number: 1005,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let mid_fail_m : @client.ResponseStreamingMethod[String, String] = {
    name: "MidStreamFail",
    number: 1006,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }

  @async.with_task_group(group => {
    let (stdout_reader, stdout_out) = @process.read_from_process()
    let (stdin_in, stdin_writer) = @process.write_to_process()
    let proc = @process.spawn(
      group,
      "node",
      ["tests/ts_interop_helper.mjs", "server"],
      stdin=stdin_in,
      stdout=stdout_out,
      no_wait=true,
    )
    let ready_line = match stdout_reader.read_until("\n") {
      Some(line) => line.trim().to_owned()
      None => fail("TS server exited before READY")
    }
    if !ready_line.has_prefix("READY ") {
      fail("unexpected TS server output: " + ready_line)
    }
    let url = ready_line[6:].to_owned()

    let client = StreamingRpcClient::new(
      url,
      default_headers=@client.Headers::of([("x-caller", "mbt-client")]),
      request_compression="gzip",
      min_compression_bytes=32,
    )

    // 1. Unary + gzip + headers + trailers
    let long_payload = "hello-from-moonbit-to-typescript-compressed-payload-1234567890"
    let mut served_by : String? = None
    let mut trailer_caller : String? = None
    let res = client.invoke_remote(
      group,
      echo_m,
      long_payload,
      options=CallOptions::new(
        on_headers=h => served_by = h.get("x-served-by"),
        on_trailers=t => trailer_caller = t.get("x-trailer-caller"),
      ),
    )
    assert_eq(res, "ts:mbt-client:" + long_payload)
    assert_eq(served_by, Some("ts-rpc-server"))
    assert_eq(trailer_caller, Some("mbt-client"))

    // 2. Response streaming
    let rs = client.invoke_response_stream(group, count_up_m, 3)
    assert_eq(rs.collect(), ["ts-item-0", "ts-item-1", "ts-item-2"])
    assert_eq(rs.headers().get("x-stream-from"), Some("ts"))
    assert_eq(rs.trailers().get("x-stream-total"), Some("3"))

    // 3. Request streaming
    assert_eq(client.invoke_request_stream(group, sum_m, [5, 10, 15]), 30)

    // 4. Bidi streaming
    let bidi = client.open_bidi_stream(group, chat_m)
    bidi.write("one")
    assert_eq(bidi.next(), Some("ts-reply:one"))
    bidi.write("two")
    assert_eq(bidi.next(), Some("ts-reply:two"))
    bidi.end()
    assert_eq(bidi.next(), None)

    // 5. Typed RpcError details
    let mut err_opt : @client.RpcError? = None
    let _ : String? = Some(client.invoke_remote(group, fail_m, "u42")) catch {
      e => {
        err_opt = Some(e)
        None
      }
    }
    match err_opt {
      Some(e) => {
        assert_eq(e.code(), @client.RpcErrorCode::ResourceExhausted)
        assert_eq(e.message(), "ts quota: u42")
        assert_eq(e.headers().get("x-retry-after"), Some("777"))
        assert_eq(
          e.get_detail(@client.string_serializer()),
          Some("ts-detail:u42"),
        )
      }
      None => fail("expected RpcError from TS server")
    }

    // 6. Mid-stream 0x02 error
    let ms = client.invoke_response_stream(group, mid_fail_m, "z")
    assert_eq(ms.next(), Some("ts-first:z"))
    let mut ms_err : @client.RpcError? = None
    let _ = ms.next() catch {
      e => {
        ms_err = Some(e)
        None
      }
    }
    match ms_err {
      Some(e) => {
        assert_eq(e.code(), @client.RpcErrorCode::Aborted)
        assert_eq(e.get_detail(@client.int32_serializer()), Some(99))
      }
      None => fail("expected mid-stream RpcError from TS server")
    }

    client.close()
    stdin_writer.close()
    stdout_reader.close()
    proc.cancel()
  })
}

///|
async test "interop: TypeScript StreamingRpcClient + WebStreamingRpcClient + SimpleRpcClient -> MoonBit RpcServer" {
  let echo_m : @client.Method[String, String] = {
    name: "Echo",
    number: 1001,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let count_up_m : @client.ResponseStreamingMethod[Int32, String] = {
    name: "CountUp",
    number: 1002,
    request_serializer: @client.int32_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let sum_m : @client.RequestStreamingMethod[Int32, Int32] = {
    name: "Sum",
    number: 1003,
    request_serializer: @client.int32_serializer(),
    response_serializer: @client.int32_serializer(),
    doc: "",
  }
  let chat_m : @client.BidiStreamingMethod[String, String] = {
    name: "Chat",
    number: 1004,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let fail_m : @client.Method[String, String] = {
    name: "FailWithDetail",
    number: 1005,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let mid_fail_m : @client.ResponseStreamingMethod[String, String] = {
    name: "MidStreamFail",
    number: 1006,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }

  let server = RpcServer::new_unauthenticated(
    base_path="/interop",
    response_compression="gzip",
    min_compression_bytes=32,
    enable_cors=true,
  )
  server.add_method(echo_m, (req, ctx) => {
    let caller = match ctx.request_headers.get_first("x-caller") {
      Some(v) => v
      None => "anon"
    }
    ctx.response_headers.set("x-served-by", "moonbit-rpc-server")
    ctx.response_trailers.set("x-trailer-caller", caller)
    "mbt:" + caller + ":" + req
  })
  server.add_response_streaming_method(count_up_m, (count, writer, ctx) => {
    ctx.flush_response_headers()
    for i in 0..<count {
      writer.write("mbt-item-" + i.to_string())
    }
  })
  server.add_request_streaming_method(sum_m, (reader, _ctx) => {
    let mut total : Int32 = 0
    while true {
      match reader.next() {
        Some(n) => total = total + n
        None => break
      }
    }
    total
  })
  server.add_bidi_streaming_method(chat_m, (reader, writer, _ctx) => {
    while true {
      match reader.next() {
        Some(msg) => writer.write("mbt-reply:" + msg)
        None => break
      }
    }
  })
  server.add_method(fail_m, (req, _ctx) => {
    raise @client.RpcError::new(
      @client.RpcErrorCode::ResourceExhausted,
      "mbt quota: " + req,
      headers=@client.Headers::of([("x-retry-after", "888")]),
    ).with_detail(@client.string_serializer(), "mbt-detail:" + req)
  })
  server.add_response_streaming_method(mid_fail_m, (req, writer, _ctx) => {
    writer.write("mbt-first:" + req)
    raise @client.RpcError::new(
      @client.RpcErrorCode::Aborted,
      "mbt mid-stream abort",
    ).with_detail(@client.int32_serializer(), 55)
  })

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let (exit_code, stdout_data, stderr_data) = @process.collect_output(
      "node",
      ["tests/ts_interop_helper.mjs", "client", addr.url],
    )
    let out = stdout_data.text()
    let err = stderr_data.text()
    if exit_code != 0 {
      fail("TS interop client failed (" + exit_code.to_string() + "): " + err)
    }
    assert_true(out.contains("INTEROP_OK"))
    server.shutdown(grace_period_ms=500)
  })
}
