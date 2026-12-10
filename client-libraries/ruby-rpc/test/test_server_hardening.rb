# typed: false
# frozen_string_literal: true

require "http/2"
require "minitest/autorun"
require "skir_rpc"
require "socket"

class ServerHardeningTest < Minitest::Test
  STR_SER = Skir.primitive_serializer("string")

  EchoMethod = Skir::Method.new(
    name: "Echo",
    number: 801,
    request_serializer: STR_SER,
    response_serializer: STR_SER,
    doc: ""
  )

  SlowMethod = Skir::Method.new(
    name: "Slow",
    number: 802,
    request_serializer: STR_SER,
    response_serializer: STR_SER,
    doc: ""
  )

  H2_CLIENT_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".b

  def build_h2_frame(type, flags, stream_id, payload)
    b = payload.b
    len = b.bytesize
    [
      (len >> 16) & 0xff,
      (len >> 8) & 0xff,
      len & 0xff,
      type & 0xff,
      flags & 0xff,
      stream_id & 0x7fffffff
    ].pack("CCCCCN") + b
  end

  def read_exact_timeout(sock, len, timeout_secs = 2.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_secs
    buf = +"".b
    while buf.bytesize < len
      rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return nil if rem <= 0.0
      return nil if IO.select([sock], nil, nil, rem).nil?

      chunk = sock.read_nonblock(len - buf.bytesize, exception: false)
      case chunk
      when String
        return nil if chunk.empty?

        buf << chunk
      when :wait_readable
        next
      when nil
        return nil
      end
    end
    buf
  rescue IOError, SystemCallError
    nil
  end

  def read_h2_frame(sock, timeout_secs = 2.0)
    hdr = read_exact_timeout(sock, 9, timeout_secs)
    return nil if hdr.nil?

    b0, b1, b2, type, flags, sid = hdr.unpack("CCCCCN")
    len = (b0 << 16) | (b1 << 8) | b2
    payload = len.positive? ? read_exact_timeout(sock, len, timeout_secs) : "".b
    return nil if payload.nil?

    { type: type, flags: flags, stream_id: sid & 0x7fffffff, payload: payload }
  end

  def raw_http1_exchange(host, port, raw_req)
    sock = TCPSocket.new(host, port)
    begin
      sock.write(raw_req)
      sock.flush
    rescue Errno::EPIPE, Errno::ECONNRESET
      nil
    end
    resp = +"".b
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2.0
    loop do
      rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      break if rem <= 0.0
      break if IO.select([sock], nil, nil, rem).nil?

      begin
        chunk = sock.read_nonblock(8192, exception: false)
      rescue Errno::ECONNRESET, IOError
        break
      end
      case chunk
      when String
        break if chunk.empty?

        resp << chunk
      when :wait_readable
        next
      when nil
        break
      end
    end
    resp
  ensure
    sock&.close
  end

  def start_server(**opts)
    srv = SkirRpc::RpcServer.new(**opts)
    srv.add_method(EchoMethod) { |req| "ok:#{req}" }
    srv.add_method(SlowMethod) do |req, ctx|
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5.0
      while !ctx.cancelled? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        sleep(0.02)
      end
      "slow:#{req}"
    end
    addr = srv.listen(port: 0, host: "127.0.0.1")
    [srv, addr]
  end

  def test_http1_unary_body_size_cap_and_header_limit
    srv, addr = start_server(max_receive_message_bytes: 128)
    begin
      # 1. Within limit -> 200
      body_ok = 'Echo:801:dense:"hi"'
      req_ok = "POST / HTTP/1.1\r\n" \
               "Host: localhost\r\n" \
               "Content-Type: text/plain\r\n" \
               "Content-Length: #{body_ok.bytesize}\r\n" \
               "Connection: close\r\n\r\n" + body_ok
      resp_ok = raw_http1_exchange(addr.host, addr.port, req_ok)
      assert_match(/\AHTTP\/1\.1 200 /, resp_ok)
      assert_includes(resp_ok, '"ok:hi"')

      # 2. Oversized Content-Length -> immediate 413 without sending body bytes
      req_cl = "POST / HTTP/1.1\r\n" \
               "Host: localhost\r\n" \
               "Content-Type: text/plain\r\n" \
               "Content-Length: 999999\r\n" \
               "Connection: keep-alive\r\n\r\n"
      resp_cl = raw_http1_exchange(addr.host, addr.port, req_cl)
      assert_match(/\AHTTP\/1\.1 413 Payload Too Large/, resp_cl)
      assert_includes(resp_cl.downcase, "connection: close\r\n")

      # 3. Oversized chunked POST (declared chunk > 128) -> immediate 413
      req_chunk = "POST / HTTP/1.1\r\n" \
                  "Host: localhost\r\n" \
                  "Content-Type: text/plain\r\n" \
                  "Transfer-Encoding: chunked\r\n" \
                  "Connection: keep-alive\r\n\r\n" \
                  "100\r\n"
      resp_chunk = raw_http1_exchange(addr.host, addr.port, req_chunk)
      assert_match(/\AHTTP\/1\.1 413 Payload Too Large/, resp_chunk)
      assert_includes(resp_chunk.downcase, "connection: close\r\n")

      # 4. Multi-chunk cumulative overflow -> 413
      c1 = "a" * 80
      c2 = "b" * 80
      req_multi = "POST / HTTP/1.1\r\n" \
                  "Host: localhost\r\n" \
                  "Content-Type: text/plain\r\n" \
                  "Transfer-Encoding: chunked\r\n" \
                  "Connection: close\r\n\r\n" \
                  "#{c1.bytesize.to_s(16)}\r\n#{c1}\r\n" \
                  "#{c2.bytesize.to_s(16)}\r\n#{c2}\r\n0\r\n\r\n"
      resp_multi = raw_http1_exchange(addr.host, addr.port, req_multi)
      assert_match(/\AHTTP\/1\.1 413 Payload Too Large/, resp_multi)

      # 5. Oversized HTTP/1.1 header block (> 64 KiB) -> 431
      req_431 = "GET / HTTP/1.1\r\nHost: localhost\r\nX-Pad: #{'A' * 70_000}\r\n\r\n"
      resp_431 = raw_http1_exchange(addr.host, addr.port, req_431)
      assert_match(/\AHTTP\/1\.1 431 /, resp_431)
    ensure
      srv.shutdown(grace_period_secs: 0.5)
    end
  end

  def test_http2_simple_unary_post_body_size_cap
    srv, addr = start_server(max_receive_message_bytes: 64)
    begin
      sock = TCPSocket.new(addr.host, addr.port)
      compressor = HTTP2.const_get(:Header)::Compressor.new
      decompressor = HTTP2.const_get(:Header)::Decompressor.new

      sock.write(H2_CLIENT_PREFACE + build_h2_frame(0x04, 0, 0, ""))

      # Stream 1: Content-Length > 64 -> immediate 413
      h1 = compressor.encode([
        [":method", "POST"],
        [":path", "/"],
        [":scheme", "http"],
        [":authority", "localhost"],
        ["content-type", "text/plain"],
        ["content-length", "9999"]
      ])
      sock.write(build_h2_frame(0x01, 0x04, 1, h1))

      # Stream 3: No Content-Length, DATA > 64 -> 413
      h3 = compressor.encode([
        [":method", "POST"],
        [":path", "/"],
        [":scheme", "http"],
        [":authority", "localhost"],
        ["content-type", "text/plain"]
      ])
      sock.write(build_h2_frame(0x01, 0x04, 3, h3))
      sock.write(build_h2_frame(0x00, 0x01, 3, "x" * 100))
      sock.flush

      statuses = {}
      while statuses.size < 2
        frame = read_h2_frame(sock, 2.0)
        refute_nil(frame, "Expected HTTP/2 HEADERS responses")
        next unless frame[:type] == 0x01

        hdrs = decompressor.decode(frame[:payload].dup)
        status_pair = hdrs.find { |k, _v| k == ":status" }
        statuses[frame[:stream_id]] = status_pair[1] if status_pair
      end

      assert_equal("413", statuses[1])
      assert_equal("413", statuses[3])
      sock.close
    ensure
      srv.shutdown(grace_period_secs: 0.5)
    end
  end

  def test_http2_max_concurrent_streams_and_rapid_reset
    srv, addr = start_server(max_concurrent_streams: 2, max_rapid_resets: 5)
    begin
      # --- Part A: MAX_CONCURRENT_STREAMS = 2 ---
      sock = TCPSocket.new(addr.host, addr.port)
      compressor = HTTP2.const_get(:Header)::Compressor.new
      sock.write(H2_CLIENT_PREFACE + build_h2_frame(0x04, 0, 0, ""))

      [1, 3, 5].each do |sid|
        hdr = compressor.encode([
          [":method", "POST"],
          [":path", "/Slow:802"],
          [":scheme", "http"],
          [":authority", "localhost"],
          ["content-type", "application/skir"]
        ])
        sock.write(build_h2_frame(0x01, 0x04, sid, hdr))
      end
      sock.flush

      refused_code = nil
      10.times do
        frame = read_h2_frame(sock, 2.0)
        break if frame.nil?

        if frame[:type] == 0x03 && frame[:stream_id] == 5
          refused_code = frame[:payload].unpack1("N")
          break
        end
      end
      assert_equal(0x07, refused_code, "Expected RST_STREAM(REFUSED_STREAM = 0x07) on stream 5")
      sock.close

      # --- Part B: Rapid Reset (6 RST_STREAM frames > threshold 5 -> GOAWAY(ENHANCE_YOUR_CALM = 0x0B)) ---
      sock2 = TCPSocket.new(addr.host, addr.port)
      compressor2 = HTTP2.const_get(:Header)::Compressor.new
      sock2.write(H2_CLIENT_PREFACE + build_h2_frame(0x04, 0, 0, ""))

      6.times do |i|
        sid = 1 + (i * 2)
        hdr = compressor2.encode([
          [":method", "POST"],
          [":path", "/Slow:802"],
          [":scheme", "http"],
          [":authority", "localhost"],
          ["content-type", "application/skir"]
        ])
        sock2.write(build_h2_frame(0x01, 0x04, sid, hdr))
        sock2.write(build_h2_frame(0x03, 0, sid, [0x08].pack("N")))
      end
      sock2.flush

      goaway_code = nil
      20.times do
        frame = read_h2_frame(sock2, 2.0)
        break if frame.nil?

        if frame[:type] == 0x07
          _last_id, goaway_code = frame[:payload].unpack("NN")
          break
        end
      end
      assert_equal(0x0B, goaway_code, "Expected GOAWAY(ENHANCE_YOUR_CALM = 0x0B)")
      # Connection must be closed after GOAWAY
      assert_nil(read_h2_frame(sock2, 1.0))
      sock2.close
    ensure
      srv.shutdown(grace_period_secs: 0.5)
    end
  end

  def test_slowloris_header_timeout_and_h2_idle_timeout
    srv, addr = start_server(header_read_timeout_ms: 150, idle_timeout_ms: 150)
    begin
      # 1. Slowloris partial HTTP/1.1 headers -> server closes cleanly
      sock1 = TCPSocket.new(addr.host, addr.port)
      sock1.write("POST / HTTP/1.1\r\nHost: localhost\r\n")
      sock1.flush

      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      ready = IO.select([sock1], nil, nil, 1.0)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      refute_nil(ready, "Expected server to close slowloris connection before 1s")
      assert_nil(sock1.read_nonblock(1024, exception: false), "Expected EOF from slowloris close")
      assert_operator(elapsed, :<, 0.9)
      sock1.close

      # 2. Idle HTTP/2 connection (0 active streams) -> GOAWAY(NO_ERROR) + close
      sock2 = TCPSocket.new(addr.host, addr.port)
      sock2.write(H2_CLIENT_PREFACE + build_h2_frame(0x04, 0, 0, ""))
      sock2.flush

      goaway_code = nil
      10.times do
        frame = read_h2_frame(sock2, 1.0)
        break if frame.nil?

        if frame[:type] == 0x07
          _last_id, goaway_code = frame[:payload].unpack("NN")
          break
        end
      end
      assert_equal(0x00, goaway_code, "Expected GOAWAY(NO_ERROR) on idle HTTP/2 connection")
      sock2.close
    ensure
      srv.shutdown(grace_period_secs: 0.5)
    end
  end
end
