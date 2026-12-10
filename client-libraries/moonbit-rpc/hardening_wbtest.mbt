///|
async fn read_raw_http1_response(tcp : @socket.Tcp) -> String {
  let out : Array[Byte] = []
  while true {
    match
      (@async.with_timeout_opt(2000, () => tcp.read_some(max_len=4096)) catch {
        _ => None
      }) {
      Some(Some(chunk)) =>
        if chunk.length() > 0 {
          for i in 0..<chunk.length() {
            out.push(chunk[i])
          }
        } else {
          break
        }
      _ => break
    }
  }
  @utf8.decode(Bytes::from_array(out)[:]) catch {
    _ => ""
  }
}

///|
async fn h2_client_handshake(tcp : @socket.Tcp) -> Int32? {
  // Send HTTP/2 client preface + empty SETTINGS
  let preface_and_settings = concat_bytes(
    h2_client_preface,
    encode_h2_frame(h2_frame_settings, b'\x00', 0, b""),
  )
  tcp.write(preface_and_settings)
  // Read server initial SETTINGS frame and extract SETTINGS_MAX_CONCURRENT_STREAMS (id = 3)
  let mut advertised_max_streams : Int32? = None
  for _ in 0..<4 {
    let f = match
      (@async.with_timeout_opt(2000, () => read_h2_frame(tcp)) catch {
        _ => None
      }) {
      Some(Some(frame)) => frame
      _ => break
    }
    if f.frame_type == h2_frame_settings &&
      (f.flags.to_int() & h2_flag_ack.to_int()) == 0 {
      let mut i = 0
      while i + 6 <= f.payload.length() {
        let id = (f.payload[i].to_int() << 8) | f.payload[i + 1].to_int()
        let val = read_be_u32(f.payload, i + 2)
        if id == 3 {
          advertised_max_streams = Some(val)
        }
        i = i + 6
      }
      // Send SETTINGS ACK
      tcp.write(encode_h2_frame(h2_frame_settings, h2_flag_ack, 0, b""))
      break
    }
  }
  advertised_max_streams
}

///|
async test "HTTP/1.1 body size cap (Content-Length & chunked) and header size cap" {
  let echo_m : @client.Method[String, String] = {
    name: "Echo",
    number: 4001,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let server = RpcServer::new_unauthenticated(max_receive_message_bytes=64)
  server.add_method(echo_m, (req, _ctx) => "echo:" + req)

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let sock_addr = @socket.Addr::parse(addr.host + ":" + addr.port.to_string())

    // 1. Valid HTTP/1.1 POST within max_receive_message_bytes -> 200
    let (ok_resp, ok_body) = @http.post(addr.url, "Echo:4001::\"hi\"")
    assert_eq(ok_resp.code, 200)
    assert_eq(ok_body.text(), "\"echo:hi\"")

    // 2. Oversized Content-Length rejected upfront with 413 without sending body
    let tcp1 = @socket.Tcp::connect(sock_addr)
    tcp1.write(
      @utf8.encode(
        "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 9999999999\r\n\r\n",
      ),
    )
    let resp1 = read_raw_http1_response(tcp1)
    tcp1.close()
    assert_true(resp1.has_prefix("HTTP/1.1 413 Payload Too Large\r\n"))
    assert_true(resp1.contains("Content-Type: text/plain; charset=utf-8\r\n"))
    assert_true(resp1.contains("Connection: close\r\n"))

    // 3. Oversized chunked POST (single huge chunk size header, no body sent) -> 413
    let tcp2 = @socket.Tcp::connect(sock_addr)
    tcp2.write(
      @utf8.encode(
        "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n100000\r\n",
      ),
    )
    let resp2 = read_raw_http1_response(tcp2)
    tcp2.close()
    assert_true(resp2.has_prefix("HTTP/1.1 413 Payload Too Large\r\n"))
    assert_true(resp2.contains("Connection: close\r\n"))

    // 4. Oversized chunked POST (cumulative chunks exceeding 64 bytes) -> 413
    let tcp3 = @socket.Tcp::connect(sock_addr)
    let chunk40 = "0123456789012345678901234567890123456789"
    tcp3.write(
      @utf8.encode(
        "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n28\r\n" +
        chunk40 +
        "\r\n28\r\n",
      ),
    )
    let resp3 = read_raw_http1_response(tcp3)
    tcp3.close()
    assert_true(resp3.has_prefix("HTTP/1.1 413 Payload Too Large\r\n"))
    assert_true(resp3.contains("Connection: close\r\n"))

    // 5. Valid chunked POST within 64 bytes -> 200
    let tcp4 = @socket.Tcp::connect(sock_addr)
    let valid_payload = "Echo:4001::\"chk\""
    tcp4.write(
      @utf8.encode(
        "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" +
        int_to_hex(valid_payload.length()) +
        "\r\n" +
        valid_payload +
        "\r\n0\r\n\r\n",
      ),
    )
    let resp4 = read_raw_http1_response(tcp4)
    tcp4.close()
    assert_true(resp4.has_prefix("HTTP/1.1 200 OK\r\n"))
    assert_true(resp4.contains("\"echo:chk\""))

    // 6. Oversized HTTP/1.1 header block (> 64 KiB without \r\n\r\n) -> 431
    let tcp5 = @socket.Tcp::connect(sock_addr)
    tcp5.write(@utf8.encode("GET / HTTP/1.1\r\nHost: localhost\r\nX-Big: "))
    let pad = Bytes::make(4096, b'a')
    for _ in 0..<18 {
      tcp5.write(pad) catch {
        _ => break
      }
    }
    let resp5 = read_raw_http1_response(tcp5)
    tcp5.close()
    assert_true(
      resp5.has_prefix("HTTP/1.1 431 Request Header Fields Too Large\r\n"),
    )

    server.shutdown(grace_period_ms=500)
  })
}

///|
async test "HTTP/2 simple unary POST body size cap (upfront Content-Length and running DATA cap)" {
  let echo_m : @client.Method[String, String] = {
    name: "Echo",
    number: 4002,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let server = RpcServer::new_unauthenticated(max_receive_message_bytes=64)
  server.add_method(echo_m, (req, _ctx) => "echo:" + req)

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let sock_addr = @socket.Addr::parse(addr.host + ":" + addr.port.to_string())
    let tcp = @socket.Tcp::connect(sock_addr)
    let _ = h2_client_handshake(tcp)
    let decoder = HpackDecoder::new()

    // Helper to wait for response :status on a given stream_id
    let await_status = async fn(target_sid : Int32) -> String {
      for _ in 0..<20 {
        let f = match
          (@async.with_timeout_opt(2000, () => read_h2_frame(tcp)) catch {
            _ => None
          }) {
          Some(Some(frame)) => frame
          _ => break
        }
        if f.frame_type == h2_frame_headers && f.stream_id == target_sid {
          let hdrs = decoder.decode(f.payload) catch { _ => [] }
          for pair in hdrs {
            if pair.0 == ":status" {
              return pair.1
            }
          }
        }
      }
      ""
    }

    // 1. Upfront Content-Length > 64 -> 413 immediately without sending body
    let h1 = encode_hpack_headers([
      (":method", "POST"),
      (":path", "/"),
      (":scheme", "http"),
      (":authority", "localhost"),
      ("content-length", "1000"),
    ])
    tcp.write(encode_h2_frame(h2_frame_headers, h2_flag_end_headers, 1, h1))
    assert_eq(await_status(1), "413")

    // 2. Running DATA cap (no content-length, two 40-byte chunks > 64) -> 413
    let h3 = encode_hpack_headers([
      (":method", "POST"),
      (":path", "/"),
      (":scheme", "http"),
      (":authority", "localhost"),
    ])
    tcp.write(encode_h2_frame(h2_frame_headers, h2_flag_end_headers, 3, h3))
    let d40 = Bytes::make(40, b'x')
    tcp.write(encode_h2_frame(h2_frame_data, b'\x00', 3, d40))
    tcp.write(encode_h2_frame(h2_frame_data, h2_flag_end_stream, 3, d40))
    assert_eq(await_status(3), "413")

    // 3. Valid simple unary POST over HTTP/2 within 64 bytes -> 200
    let h5 = encode_hpack_headers([
      (":method", "POST"),
      (":path", "/"),
      (":scheme", "http"),
      (":authority", "localhost"),
    ])
    tcp.write(encode_h2_frame(h2_frame_headers, h2_flag_end_headers, 5, h5))
    tcp.write(
      encode_h2_frame(
        h2_frame_data,
        h2_flag_end_stream,
        5,
        @utf8.encode("Echo:4002::\"ok\""),
      ),
    )
    assert_eq(await_status(5), "200")

    tcp.close()
    server.shutdown(grace_period_ms=500)
  })
}

///|
async test "HTTP/2 MAX_CONCURRENT_STREAMS advertisement and REFUSED_STREAM enforcement" {
  let hold_m : @client.ResponseStreamingMethod[String, String] = {
    name: "Hold",
    number: 4003,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let mut handler_invocations = 0
  let server = RpcServer::new_unauthenticated(max_concurrent_streams=2)
  server.add_response_streaming_method(hold_m, (_req, _writer, ctx) => {
    handler_invocations = handler_invocations + 1
    while !ctx.is_cancelled() {
      @async.sleep(20)
    }
  })

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let sock_addr = @socket.Addr::parse(addr.host + ":" + addr.port.to_string())
    let tcp = @socket.Tcp::connect(sock_addr)

    // Verify server advertises SETTINGS_MAX_CONCURRENT_STREAMS = 2
    let advertised = h2_client_handshake(tcp)
    assert_eq(advertised, Some(2))

    let req_hdrs = encode_hpack_headers([
      (":method", "POST"),
      (":path", "/Hold:4003"),
      (":scheme", "http"),
      (":authority", "localhost"),
      ("content-type", skir_content_type),
    ])
    let msg_frame = encode_message_frame(
      @client.string_serializer().to_bytes("go"),
      identity_codec(),
      256,
      4_194_304,
    )

    // Open stream 1 and stream 3 (both stay open)
    tcp.write(
      encode_h2_frame(h2_frame_headers, h2_flag_end_headers, 1, req_hdrs),
    )
    tcp.write(encode_h2_frame(h2_frame_data, b'\x00', 1, msg_frame))
    tcp.write(
      encode_h2_frame(h2_frame_headers, h2_flag_end_headers, 3, req_hdrs),
    )
    tcp.write(encode_h2_frame(h2_frame_data, b'\x00', 3, msg_frame))
    @async.sleep(40)
    assert_eq(handler_invocations, 2)

    // Send 3rd concurrent stream (stream 5) -> MUST receive RST_STREAM(REFUSED_STREAM = 0x07)
    let end_flags = (h2_flag_end_headers.to_int() | h2_flag_end_stream.to_int()).to_byte()
    tcp.write(encode_h2_frame(h2_frame_headers, end_flags, 5, req_hdrs))

    let mut refused_code : Int32? = None
    for _ in 0..<20 {
      let f = match
        (@async.with_timeout_opt(2000, () => read_h2_frame(tcp)) catch {
          _ => None
        }) {
        Some(Some(frame)) => frame
        _ => break
      }
      if f.frame_type == h2_frame_rst_stream && f.stream_id == 5 {
        refused_code = Some(read_be_u32(f.payload, 0))
        break
      }
    }
    assert_eq(refused_code, Some(7))
    assert_eq(handler_invocations, 2)

    // Cancel streams 1 & 3 and close
    tcp.write(encode_h2_frame(h2_frame_rst_stream, b'\x00', 1, write_be_u32(8)))
    tcp.write(encode_h2_frame(h2_frame_rst_stream, b'\x00', 3, write_be_u32(8)))
    tcp.close()
    server.shutdown(grace_period_ms=500)
  })
}

///|
async test "HTTP/2 Rapid Reset (RST_STREAM flood) sends GOAWAY(ENHANCE_YOUR_CALM) and closes" {
  let echo_m : @client.Method[String, String] = {
    name: "Echo",
    number: 4004,
    request_serializer: @client.string_serializer(),
    response_serializer: @client.string_serializer(),
    doc: "",
  }
  let server = RpcServer::new_unauthenticated(
    max_concurrent_streams=4,
    max_rapid_resets=5,
  )
  server.add_method(echo_m, (req, _ctx) => req)

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let sock_addr = @socket.Addr::parse(addr.host + ":" + addr.port.to_string())
    let tcp = @socket.Tcp::connect(sock_addr)
    let _ = h2_client_handshake(tcp)

    let req_hdrs = encode_hpack_headers([
      (":method", "POST"),
      (":path", "/Echo:4004"),
      (":scheme", "http"),
      (":authority", "localhost"),
      ("content-type", skir_content_type),
    ])

    // Send 6 rapid HEADERS + RST_STREAM pairs (exceeds max_rapid_resets=5)
    for i in 0..<6 {
      let sid = 1 + i * 2
      tcp.write(
        encode_h2_frame(h2_frame_headers, h2_flag_end_headers, sid, req_hdrs),
      ) catch {
        _ => break
      }
      tcp.write(
        encode_h2_frame(h2_frame_rst_stream, b'\x00', sid, write_be_u32(8)),
      ) catch {
        _ => break
      }
    }

    let mut goaway_code : Int32? = None
    let mut saw_eof = false
    for _ in 0..<20 {
      match
        (@async.with_timeout_opt(2000, () => read_h2_frame(tcp)) catch {
          _ => None
        }) {
        Some(Some(f)) =>
          if f.frame_type == h2_frame_goaway && f.payload.length() >= 8 {
            goaway_code = Some(read_be_u32(f.payload, 4))
          }
        Some(None) => {
          saw_eof = true
          break
        }
        None => break
      }
    }
    assert_eq(goaway_code, Some(0x0B))
    assert_eq(saw_eof, true)

    tcp.close()
    server.shutdown(grace_period_ms=500)
  })
}

///|
async test "Slowloris protection: header-read timeout and idle timeout close stalled peers cleanly" {
  let server = RpcServer::new_unauthenticated(
    header_read_timeout_ms=120,
    idle_timeout_ms=120,
  )

  @async.with_task_group(group => {
    let addr = server.listen(group)
    let sock_addr = @socket.Addr::parse(addr.host + ":" + addr.port.to_string())

    // 1. Slowloris HTTP/1.1 partial headers -> closed cleanly after header_read_timeout_ms
    let tcp1 = @socket.Tcp::connect(sock_addr)
    tcp1.write(@utf8.encode("POST / HTTP/1.1\r\nHost: slow"))
    let closed1 = match
      (@async.with_timeout_opt(1500, () => tcp1.read_some(max_len=1024)) catch {
        _ => Some(None)
      }) {
      Some(None) => true
      Some(Some(b)) => b.length() == 0
      None => false
    }
    assert_eq(closed1, true)
    tcp1.close()

    // 2. Slowloris HTTP/2 partial preface -> closed cleanly after header_read_timeout_ms
    let tcp2 = @socket.Tcp::connect(sock_addr)
    tcp2.write(b"PRI * HTTP/2")
    let closed2 = match
      (@async.with_timeout_opt(1500, () => {
        // Drain server initial SETTINGS + WINDOW_UPDATE until EOF
        while true {
          match read_h2_frame(tcp2) {
            Some(_) => ()
            None => return true
          }
        }
        false
      }) catch {
        _ => Some(true)
      }) {
      Some(v) => v
      None => false
    }
    assert_eq(closed2, true)
    tcp2.close()

    // 3. HTTP/2 idle connection (0 active streams) -> GOAWAY(NO_ERROR) and closed
    let tcp3 = @socket.Tcp::connect(sock_addr)
    let _ = h2_client_handshake(tcp3)
    let mut idle_goaway : Int32? = None
    let mut idle_closed = false
    for _ in 0..<10 {
      match
        (@async.with_timeout_opt(1500, () => read_h2_frame(tcp3)) catch {
          _ => Some(None)
        }) {
        Some(Some(f)) =>
          if f.frame_type == h2_frame_goaway && f.payload.length() >= 8 {
            idle_goaway = Some(read_be_u32(f.payload, 4))
          }
        Some(None) => {
          idle_closed = true
          break
        }
        None => break
      }
    }
    assert_eq(idle_goaway, Some(0))
    assert_eq(idle_closed, true)
    tcp3.close()

    server.shutdown(grace_period_ms=500)
  })
}
