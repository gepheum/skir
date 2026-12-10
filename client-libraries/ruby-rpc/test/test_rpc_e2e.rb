# typed: false
# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "net/http"
require "openssl"
require "skir_rpc"
require "socket"
require "uri"

class RpcE2ETest < Minitest::Test
  STR_SER = Skir.primitive_serializer("string")
  INT_SER = Skir.primitive_serializer("int32")
  STR_ARR_SER = Skir.array_serializer(STR_SER)

  TEST_MOD = {}
  Skir::Internal.init_module(
    records: [
      Skir::Spec::Struct.new(
        id: "e2e/user.skir:User",
        doc: "User record.",
        fields: [
          Skir::Spec::Field.new(name: "user_id", number: 0, type: Skir::Spec::PrimitiveType::INT32),
          Skir::Spec::Field.new(name: "name", number: 1, type: Skir::Spec::PrimitiveType::STRING)
        ]
      )
    ],
    methods: [],
    constants: [],
    target: TEST_MOD,
    record_id_to_adapter: {}
  )
  User = TEST_MOD.fetch("User")

  EchoMethod = Skir::Method.new(
    name: "Echo",
    number: 101,
    request_serializer: STR_SER,
    response_serializer: STR_SER,
    doc: "Echoes a string"
  )
  GetUserMethod = Skir::Method.new(
    name: "GetUser",
    number: 102,
    request_serializer: INT_SER,
    response_serializer: User.serializer
  )
  CountStreamMethod = Skir::ResponseStreamingMethod.new(
    name: "CountStream",
    number: 103,
    request_serializer: INT_SER,
    response_serializer: INT_SER,
    doc: "Streams 0..n-1"
  )
  WriterStreamMethod = Skir::ResponseStreamingMethod.new(
    name: "WriterStream",
    number: 104,
    request_serializer: INT_SER,
    response_serializer: STR_SER
  )
  SumStreamMethod = Skir::RequestStreamingMethod.new(
    name: "SumStream",
    number: 105,
    request_serializer: INT_SER,
    response_serializer: INT_SER
  )
  ChatBidiMethod = Skir::BidiStreamingMethod.new(
    name: "ChatBidi",
    number: 106,
    request_serializer: STR_SER,
    response_serializer: STR_SER
  )
  FailMethod = Skir::Method.new(
    name: "Fail",
    number: 107,
    request_serializer: STR_SER,
    response_serializer: STR_SER
  )
  InfiniteStreamMethod = Skir::ResponseStreamingMethod.new(
    name: "InfiniteStream",
    number: 108,
    request_serializer: INT_SER,
    response_serializer: INT_SER
  )
  SlowMethod = Skir::Method.new(
    name: "Slow",
    number: 109,
    request_serializer: INT_SER,
    response_serializer: STR_SER
  )

  def test_all_four_modes_headers_errors_compression_and_http1_superset
    xor_codec = SkirRpc::CustomCompressionCodec.new(
      name: "xor42",
      compress: ->(bytes) { bytes.bytes.map { |b| b ^ 0x2A }.pack("C*") },
      decompress: ->(bytes, _max) { bytes.bytes.map { |b| b ^ 0x2A }.pack("C*") }
    )

    cancel_observed = Queue.new

    server = SkirRpc::RpcServer.new(
      base_path: "/rpc",
      min_compression_bytes: 16,
      compression_codecs: [xor_codec],
      error_logger: ->(_info) {},
      auth_extractor: lambda do |headers|
        tok = headers["authorization"]
        if tok == "Bearer reject"
          raise Skir::RpcError.new(:unauthenticated, "Bad bearer token")
        end
        tok || "anon"
      end
    )
    server.set_health_status("users", "SERVING")

    server.add_method(EchoMethod) do |req, ctx|
      ctx.response_headers.set("x-server-hdr", "echo-hdr")
      ctx.response_headers.append("x-multi", "one")
      ctx.response_headers.append("x-multi", "two")
      ctx.response_trailers.set("x-auth", ctx.auth)
      "#{req}|auth=#{ctx.auth}|tag=#{ctx.request_headers['x-tag']}"
    end

    server.add_method(GetUserMethod) do |uid|
      User.new(user_id: uid, name: "User-#{uid}")
    end

    server.add_method(CountStreamMethod) do |n, ctx|
      Enumerator.new do |y|
        ctx.response_headers.set("x-count-hdr", "started")
        ctx.flush_response_headers
        n.times { |i| y << (i * 10) }
        ctx.response_trailers.set("x-count-trl", "done-#{n}")
      end
    end

    server.add_method(
      WriterStreamMethod,
      SkirRpc.using_stream_writer(high_water_mark: 4) do |n, writer, ctx|
        n.times do |i|
          break if ctx.cancelled?

          writer.write("item-#{i}")
        end
      end
    )

    server.add_method(SumStreamMethod) do |reqs, _ctx|
      total = 0
      reqs.each { |v| total += v }
      total
    end

    server.add_method(ChatBidiMethod) do |reqs, _ctx|
      Enumerator.new do |y|
        reqs.each do |msg|
          y << "reply:#{msg.upcase}"
        end
      end
    end

    server.add_method(FailMethod) do |mode, ctx|
      ctx.response_trailers.set("x-fail-trl", "trl-val")
      case mode
      when "detailed"
        raise Skir::RpcError.new(:resource_exhausted, "Quota 100% full", headers: { "x-err-hdr" => "eh" })
          .with_detail(STR_SER, "quota:api")
          .with_detail(STR_ARR_SER, %w[read write])
          .with_detail(User.serializer, User.new(user_id: 7, name: "Ada"))
      when "service_error"
        raise Skir::ServiceError.new("403: Forbidden", "Legacy forbidden")
      else
        raise "Unexpected secret DB error"
      end
    end

    server.add_method(InfiniteStreamMethod) do |start, ctx|
      ctx.add_cancel_callback { cancel_observed << true }
      Enumerator.new do |y|
        i = start
        until ctx.cancelled?
          y << i
          i += 1
          sleep(0.02)
        end
      end
    end

    addr = server.listen
    begin
      %w[identity gzip deflate xor42].each do |codec_name|
        SkirRpc::StreamingRpcClient.open(
          addr.url,
          request_compression: codec_name == "identity" ? nil : codec_name,
          min_compression_bytes: 16,
          compression_codecs: [xor_codec],
          headers: ->(m) { { "authorization" => "Bearer tok-#{m.name}", "x-tag" => codec_name } }
        ) do |client|
          # 1. Unary + initial/trailing headers + struct round-trip
          got_hdrs = nil
          got_trls = nil
          big_msg = "hello-#{codec_name}-" * 12
          reply = client.invoke_remote(
            EchoMethod,
            big_msg,
            on_headers: ->(h) { got_hdrs = h },
            on_trailers: ->(t) { got_trls = t }
          )
          assert_equal "#{big_msg}|auth=Bearer tok-Echo|tag=#{codec_name}", reply
          assert_equal "echo-hdr", got_hdrs["x-server-hdr"]
          assert_equal %w[one two], got_hdrs.get_list("x-multi")
          assert_equal "Bearer tok-Echo", got_trls["x-auth"]

          user = client.invoke_remote(GetUserMethod, 42)
          assert_equal User.new(user_id: 42, name: "User-42"), user

          # 2. Response streaming + using_stream_writer
          count_call = client.invoke_remote(CountStreamMethod, 4)
          assert_equal [0, 10, 20, 30], count_call.to_a
          assert_equal "started", count_call.headers["x-count-hdr"]
          assert_equal "done-4", count_call.trailers["x-count-trl"]

          writer_call = client.invoke_remote(WriterStreamMethod, 3)
          assert_equal %w[item-0 item-1 item-2], writer_call.to_a

          # 3. Request streaming via Enumerable AND via open_stream (ClientWritableCall)
          assert_equal 100, client.invoke_remote(SumStreamMethod, [10, 20, 30, 40])

          writable = client.open_stream(SumStreamMethod)
          writable.write(7)
          writable.write(8)
          writable.write(9)
          writable.end_stream
          assert_equal 24, writable.response

          # Verify `close_send` alias on ClientWritableCall
          w2 = client.open_stream(SumStreamMethod)
          w2.write(5)
          w2.close_send
          assert_equal 5, w2.response

          # Verify calling `response` without manually calling `end_stream` auto-closes the write side
          w3 = client.open_stream(SumStreamMethod)
          w3.write(11)
          w3.write(12)
          assert_equal 23, w3.response

          # 4. Bidirectional streaming (Enumerable AND interactive full-duplex BidiDuplexCall)
          bidi_enum = client.invoke_remote(ChatBidiMethod, %w[one two])
          assert_equal %w[reply:ONE reply:TWO], bidi_enum.to_a

          duplex = client.open_stream(ChatBidiMethod)
          assert_kind_of Enumerable, duplex
          duplex.write("ping")
          received_duplex = []
          duplex.each do |msg|
            received_duplex << msg
            if received_duplex.length == 1
              duplex.write("pong")
              duplex.end_stream
            end
          end
          assert_equal %w[reply:PING reply:PONG], received_duplex

          # 5. Typed RpcError details, ServiceError translation, unknown error masking, and auth error
          err = assert_raises(Skir::RpcError) { client.invoke_remote(FailMethod, "detailed") }
          assert_equal "resource_exhausted", err.code
          assert_equal "Quota 100% full", err.message
          assert_equal "quota:api", err.get_detail(STR_SER)
          assert_equal %w[read write], err.get_detail(STR_ARR_SER)
          assert_equal User.new(user_id: 7, name: "Ada"), err.get_detail(User.serializer)
          assert_equal "trl-val", err.headers["x-fail-trl"]
          assert_equal "eh", err.headers["x-err-hdr"]

          svc_err = assert_raises(Skir::RpcError) { client.invoke_remote(FailMethod, "service_error") }
          assert_equal "permission_denied", svc_err.code
          assert_equal "Legacy forbidden", svc_err.message

          masked_err = assert_raises(Skir::RpcError) { client.invoke_remote(FailMethod, "crash") }
          assert_equal "internal", masked_err.code
          assert_equal "internal server error", masked_err.message

          auth_err = assert_raises(Skir::RpcError) do
            client.invoke_remote(EchoMethod, "hi", headers: { "authorization" => "Bearer reject" })
          end
          assert_equal "unauthenticated", auth_err.code
        end
      end

      # 6. Early break out of `call.each` immediately sends RST_STREAM(CANCEL) -> sets ctx.cancelled?
      SkirRpc::StreamingRpcClient.open(addr.url) do |client|
        taken = []
        client.invoke_remote(InfiniteStreamMethod, 100).each do |v|
          taken << v
          break if taken.length == 2
        end
        assert_equal [100, 101], taken
        assert_equal true, Timeout.timeout(2.0) { cancel_observed.pop }

        # 7. Built-in health check & streaming watch_health
        assert_equal "SERVING", client.check_health
        assert_equal "SERVING", client.check_health("users")
        assert_raises(Skir::RpcError) { client.check_health("nonexistent") }

        watched = Queue.new
        watch_call = client.watch_health("users")
        watch_thr = Thread.new do
          watch_call.each do |st|
            watched << st
            break if st == "NOT_SERVING"
          end
        end
        assert_equal "SERVING", Timeout.timeout(2.0) { watched.pop }
        server.set_health_status("users", "NOT_SERVING")
        assert_equal "NOT_SERVING", Timeout.timeout(2.0) { watched.pop }
        watch_thr.join(2.0)
      end

      # 8. Single-port HTTP/1.1 compatibility: SimpleRpcClient POST, /healthz, ?list, ?studio, OPTIONS CORS, and HTTP/1.1 chunked application/skir
      simple = Skir::SimpleRpcClient.new(addr.url, headers: { "authorization" => "Bearer simple-tok", "x-tag" => "h1" })
      assert_equal "post-msg|auth=Bearer simple-tok|tag=h1", simple.invoke_remote(EchoMethod, "post-msg")
      assert_equal "post msg + 1|auth=Bearer simple-tok|tag=override", simple.invoke_remote(EchoMethod, "post msg + 1", { "x-tag" => "override" })

      uri = URI.parse(addr.url)
      # GET /rpc/healthz?service=users -> 503 NOT_SERVING
      healthz_res = Net::HTTP.get_response(URI.parse("#{addr.url}/healthz?service=users"))
      assert_equal 503, healthz_res.code.to_i
      assert_equal "NOT_SERVING", healthz_res.body

      # GET /rpc?list -> includes requestStream & responseStream, excludes built-in health (-1/-2)
      list_res = Net::HTTP.get_response(URI.parse("#{addr.url}?list"))
      assert_equal 200, list_res.code.to_i
      list_json = JSON.parse(list_res.body)
      method_names = list_json["methods"].map { |m| m["method"] }
      assert_includes method_names, "Echo"
      assert_includes method_names, "CountStream"
      refute_includes method_names, "skir.health.Check"
      count_meta = list_json["methods"].find { |m| m["method"] == "CountStream" }
      assert_equal false, count_meta["requestStream"]
      assert_equal true, count_meta["responseStream"]

      # GET /rpc?studio -> HTML
      studio_res = Net::HTTP.get_response(URI.parse("#{addr.url}?studio"))
      assert_equal 200, studio_res.code.to_i
      assert_includes studio_res.body, "<skir-studio-app>"

      # OPTIONS CORS preflight
      Net::HTTP.start(uri.host, uri.port) do |http|
        opt_res = http.options(uri.path)
        assert_equal 204, opt_res.code.to_i
        assert_equal "*", opt_res["access-control-allow-origin"]

        # HTTP/1.1 chunked `application/skir` framed response (browser WebStreamingRpcClient compatibility)
        req_frame = SkirRpc::Framing.encode_envelope_frame("3")
        framed_req = Net::HTTP::Post.new("#{uri.path}/CountStream:103")
        framed_req["Content-Type"] = "application/skir"
        framed_req.body = req_frame
        framed_res = http.request(framed_req)
        assert_equal 200, framed_res.code.to_i
        assert_equal "application/skir", framed_res["content-type"]
        dec = SkirRpc::FrameDecoder.new
        frames = dec.push(framed_res.body)
        dec.finish
        assert_equal 4, frames.length # 3 MessageFrames + 1 EndStreamFrame
        vals = frames[0..2].map { |f| SkirRpc::Framing.deserialize_message(INT_SER, f.payload, true) }
        assert_equal [0, 10, 20], vals
        assert_equal "ok", frames[3].envelope.code
      end
    ensure
      server.shutdown(grace_period_secs: 2.0)
    end
  end

  def test_interceptors_deadlines_and_cascading_parent_context
    leaf_cancelled = Queue.new
    leaf_seen_timeout = Queue.new

    leaf_server = SkirRpc::RpcServer.new(error_logger: ->(_) {})
    leaf_server.add_method(SlowMethod) do |sleep_ms, ctx|
      leaf_seen_timeout << ctx.remaining_time_ms
      ctx.add_cancel_callback { leaf_cancelled << true }
      slept = 0
      while slept < sleep_ms && !ctx.cancelled?
        sleep(0.02)
        slept += 20
      end
      raise(ctx.cancel_token.reason || Skir::RpcError.new(:cancelled, "leaf cancelled")) if ctx.cancelled?

      "slept-#{sleep_ms}"
    end
    leaf_addr = leaf_server.listen

    leaf_client = SkirRpc::StreamingRpcClient.new(leaf_addr.url)
    intermediary = SkirRpc::RpcServer.new(error_logger: ->(_) {})
    server_trace = []
    intermediary.use do |call, next_fn|
      Enumerator.new do |y|
        server_trace << "srv-before:#{call.context.method.name}:#{call.context.request_headers['x-client-int']}"
        next_fn.call(call.requests).each { |item| y << item }
        server_trace << "srv-after:#{call.context.method.name}"
      end
    end
    intermediary.add_method(SlowMethod) do |sleep_ms, ctx|
      leaf_client.invoke_remote(SlowMethod, sleep_ms, parent_context: ctx)
    end
    mid_addr = intermediary.listen

    begin
      SkirRpc::StreamingRpcClient.open(mid_addr.url) do |client|
        client.use do |call, reqs, next_fn|
          next_fn.call(call.with_header("x-client-int", "injected"), reqs)
        end

        # 1. Successful call within deadline propagates remaining budget via parent_context
        ok_res = client.invoke_remote(SlowMethod, 20, timeout_secs: 2.0)
        assert_equal "slept-20", ok_res
        rem_ms = Timeout.timeout(1.0) { leaf_seen_timeout.pop }
        refute_nil rem_ms
        assert_operator rem_ms, :>, 100.0
        assert_operator rem_ms, :<=, 2100.0
        assert_includes server_trace, "srv-before:Slow:injected"

        # 2. Tight deadline expires and cascades to leaf
        dl_err = assert_raises(Skir::RpcError) do
          client.invoke_remote(SlowMethod, 1000, timeout_secs: 0.08)
        end
        assert_equal "deadline_exceeded", dl_err.code
        assert_equal true, Timeout.timeout(2.0) { leaf_cancelled.pop }

        # 3. External CancelToken cascades through intermediary parent_context to leaf
        tok = SkirRpc::CancelToken.new
        Thread.new do
          sleep(0.06)
          tok.cancel("user aborted")
        end
        cancel_err = assert_raises(Skir::RpcError) do
          client.invoke_remote(SlowMethod, 2000, cancel_token: tok)
        end
        assert_equal "cancelled", cancel_err.code
        assert_equal true, Timeout.timeout(2.0) { leaf_cancelled.pop }
      end
    ensure
      leaf_client.close
      intermediary.shutdown(grace_period_secs: 1.0)
      leaf_server.shutdown(grace_period_secs: 1.0)
    end
  end

  def test_mtls_alpn_h2_and_http1_same_port
    ca_key, ca_cert = generate_ca_cert("Test Skir Root CA")
    srv_key, srv_cert = generate_signed_cert("127.0.0.1", ca_key, ca_cert, is_server: true)
    cli_key, cli_cert = generate_signed_cert("alice-client", ca_key, ca_cert, is_server: false)

    server = SkirRpc::RpcServer.new(
      tls: SkirRpc::TlsServerOptions.new(
        cert: srv_cert.to_pem,
        key: srv_key.to_pem,
        ca: ca_cert.to_pem,
        require_client_cert: true
      )
    )
    server.add_method(EchoMethod) do |req, ctx|
      cn = ctx.tls_peer_certificate&.subject&.to_a&.find { |entry| entry[0] == "CN" }&.[](1)
      "mtls:#{req}:cn=#{cn}:proto=#{ctx.protocol}"
    end

    addr = server.listen
    assert_equal "https", addr.protocol

    begin
      # 1. StreamingRpcClient over TLS ALPN "h2" with client certificate
      SkirRpc::StreamingRpcClient.open(
        addr.url,
        tls: SkirRpc::TlsClientOptions.new(
          ca: ca_cert.to_pem,
          cert: cli_cert.to_pem,
          key: cli_key.to_pem
        )
      ) do |client|
        res = client.invoke_remote(EchoMethod, "secure")
        assert_equal "mtls:secure:cn=alice-client:proto=framed", res
      end

      # 2. SimpleRpcClient over TLS ALPN "http/1.1" on the SAME port with custom SSLContext
      h1_ssl = OpenSSL::SSL::SSLContext.new
      store = OpenSSL::X509::Store.new
      store.add_cert(ca_cert)
      h1_ssl.cert_store = store
      h1_ssl.cert = cli_cert
      h1_ssl.key = cli_key
      h1_ssl.verify_mode = OpenSSL::SSL::VERIFY_PEER

      simple = Skir::SimpleRpcClient.new(addr.url, ssl_context: h1_ssl)
      assert_equal "mtls:h1-secure:cn=alice-client:proto=simple", simple.invoke_remote(EchoMethod, "h1-secure")

      # 3. Client WITHOUT client certificate is rejected by mTLS server
      SkirRpc::StreamingRpcClient.open(
        addr.url,
        tls: SkirRpc::TlsClientOptions.new(ca: ca_cert.to_pem)
      ) do |unauth_client|
        err = assert_raises(Skir::RpcError) do
          unauth_client.invoke_remote(EchoMethod, "nope", timeout_secs: 2.0)
        end
        assert_includes %w[unavailable deadline_exceeded], err.code
      end
    ensure
      server.shutdown(grace_period_secs: 1.0)
    end
  end

  def test_dns_load_balancing_wait_for_ready_retries_session_scaling_and_graceful_goaway
    # 1. Dynamic `dns:///` round_robin across two servers + live refresh
    srv1 = SkirRpc::RpcServer.new
    srv1.add_method(EchoMethod) { |r| "s1:#{r}" }
    a1 = srv1.listen

    srv2 = SkirRpc::RpcServer.new
    srv2.add_method(EchoMethod) { |r| "s2:#{r}" }
    a2 = srv2.listen

    active_ports = [a1.port, a2.port]
    ports_mutex = Mutex.new

    begin
      SkirRpc::StreamingRpcClient.open(
        "dns:///svc.internal:80/",
        load_balancing_policy: "round_robin",
        dns_refresh_interval_secs: 0,
        keepalive_interval_secs: 0.15,
        dns_resolver: lambda do |_host|
          ports_mutex.synchronize do
            active_ports.map { |p| SkirRpc::DnsRecord.new(address: "127.0.0.1", family: 4, port: p) }
          end
        end
      ) do |client|
        results = 4.times.map { |i| client.invoke_remote(EchoMethod, i.to_s) }
        assert_includes results, "s1:0"
        assert_includes results, "s2:1"

        # Evict srv1 from DNS and refresh
        ports_mutex.synchronize { active_ports.replace([a2.port]) }
        client.refresh_dns
        after = 3.times.map { |i| client.invoke_remote(EchoMethod, "only-#{i}") }
        assert(after.all? { |x| x.start_with?("s2:") })
      end
    ensure
      srv1.shutdown(grace_period_secs: 1.0)
      srv2.shutdown(grace_period_secs: 1.0)
    end

    # 2. `wait_for_ready`: pick a free port, start RPC call BEFORE server listens!
    probe = TCPServer.new("127.0.0.1", 0)
    delayed_port = probe.addr[1]
    probe.close

    delayed_srv = SkirRpc::RpcServer.new
    flaky_count = 0
    delayed_srv.add_method(EchoMethod) do |r|
      flaky_count += 1
      raise Skir::RpcError.new(:unavailable, "warming up") if r == "retry-me" && flaky_count < 3

      "ready:#{r}:#{flaky_count}"
    end

    Thread.new do
      sleep(0.12)
      delayed_srv.listen(port: delayed_port, host: "127.0.0.1")
    end

    begin
      SkirRpc::StreamingRpcClient.open(
        "http://127.0.0.1:#{delayed_port}",
        wait_for_ready: true,
        retry_policy: SkirRpc::RetryPolicy.new(max_attempts: 4, initial_backoff_secs: 0.02)
      ) do |client|
        res = client.invoke_remote(EchoMethod, "retry-me", timeout_secs: 3.0)
        assert_equal "ready:retry-me:3", res
      end
    ensure
      delayed_srv.shutdown(grace_period_secs: 1.0)
    end

    # 3. `SETTINGS_MAX_CONCURRENT_STREAMS` session scaling + graceful `GOAWAY` shutdown
    scaling_srv = SkirRpc::RpcServer.new(max_concurrent_streams: 2)
    entered = Queue.new
    release_gate = Queue.new

    scaling_srv.add_method(EchoMethod) do |req|
      entered << req
      release_gate.pop
      "done:#{req}"
    end

    scale_addr = scaling_srv.listen
    begin
      SkirRpc::StreamingRpcClient.open(scale_addr.url, max_sessions_per_endpoint: 3) do |client|
        client.connect
        assert_equal 1, client.active_session_count

        # Launch 5 concurrent calls (with max_concurrent_streams=2, client must scale up to 3 HTTP/2 sessions!)
        workers = 5.times.map do |idx|
          Thread.new { client.invoke_remote(EchoMethod, "c#{idx}") }
        end

        5.times { Timeout.timeout(3.0) { entered.pop } }
        assert_equal 3, client.active_session_count

        # Trigger graceful GOAWAY shutdown WHILE those 5 calls are still in flight!
        shutdown_thr = Thread.new { scaling_srv.shutdown(grace_period_secs: 3.0) }
        sleep(0.05)
        5.times { release_gate << true }

        outputs = workers.map { |w| Timeout.timeout(3.0) { w.value } }
        assert_equal %w[done:c0 done:c1 done:c2 done:c3 done:c4], outputs.sort
        Timeout.timeout(3.0) { shutdown_thr.join }
      end
    ensure
      scaling_srv.shutdown(grace_period_secs: 0.5)
    end
  end

  def test_framed_binary_serialization_and_json_fallback
    srv = SkirRpc::RpcServer.new
    srv.add_method(EchoMethod) { |req| "echo:#{req}" }
    addr = srv.listen
    begin
      # Send a raw HTTP/1.1 framed application/skir request with JSON payload
      uri = URI("#{addr.url}/Echo:#{EchoMethod.number}")
      json_frame = SkirRpc::Framing.encode_envelope_frame('"from-json"'.b)
      http = Net::HTTP.new(uri.host, uri.port)
      req = Net::HTTP::Post.new(uri.request_uri)
      req["Content-Type"] = "application/skir"
      req.body = json_frame
      resp = http.request(req)
      assert_equal "200", resp.code

      dec = SkirRpc::FrameDecoder.new
      frames = dec.push(resp.body.b)
      dec.finish
      assert_operator frames.length, :>=, 2
      assert_instance_of SkirRpc::MessageFrame, frames[0]
      assert frames[0].payload.start_with?("skir".b), "Server framed response must be Skir binary"
      assert_equal "echo:from-json", EchoMethod.response_serializer.from_bytes(frames[0].payload)
    ensure
      srv.shutdown(grace_period_secs: 0.5)
    end
  end

  def test_rpc_server_max_nesting_depth
    nested_ser = Skir.array_serializer(Skir.array_serializer(Skir.primitive_serializer("int32")))
    deep_ser = Skir.array_serializer(nested_ser)
    nested_method = Skir::Method.new(
      name: "EchoNested",
      number: 9901,
      request_serializer: nested_ser,
      response_serializer: nested_ser
    )

    srv = SkirRpc::RpcServer.new(max_nesting_depth: 2)
    srv.add_method(nested_method) { |req| req }
    addr = srv.listen
    begin
      # 1. Framed call at limit succeeds
      SkirRpc::StreamingRpcClient.open(addr.url) do |client|
        assert_equal [[1, 2]], client.invoke_remote(nested_method, [[1, 2]])
      end

      # 2. Framed call exceeding limit (binary depth 3) fails with invalid_argument
      uri_framed = URI("#{addr.url}/EchoNested:9901")
      deep_frame = SkirRpc::Framing.encode_envelope_frame(deep_ser.to_bytes([[[1]]]))
      http = Net::HTTP.new(uri_framed.host, uri_framed.port)
      req = Net::HTTP::Post.new(uri_framed.request_uri)
      req["Content-Type"] = "application/skir"
      req.body = deep_frame
      resp = http.request(req)
      dec = SkirRpc::FrameDecoder.new
      frames = dec.push(resp.body.b)
      eos = frames.find { |f| f.is_a?(SkirRpc::EndStreamFrame) }
      refute_nil eos
      assert_equal "invalid_argument", eos.envelope.code

      # 3. HTTP/1.1 unary colon-separated
      uri_root = URI(addr.url)
      req_ok = Net::HTTP::Post.new(uri_root.request_uri)
      req_ok["Content-Type"] = "text/plain"
      req_ok.body = "EchoNested:9901::[[1,2]]"
      assert_equal "200", http.request(req_ok).code

      req_deep = Net::HTTP::Post.new(uri_root.request_uri)
      req_deep["Content-Type"] = "text/plain"
      req_deep.body = "EchoNested:9901::[[[1]]]"
      assert_equal "400", http.request(req_deep).code

      # 4. HTTP/1.1 unary JSON object
      req_json_ok = Net::HTTP::Post.new(uri_root.request_uri)
      req_json_ok["Content-Type"] = "application/json"
      req_json_ok.body = '{"method":"EchoNested","request":[[1,2]]}'
      assert_equal "200", http.request(req_json_ok).code

      req_json_deep = Net::HTTP::Post.new(uri_root.request_uri)
      req_json_deep["Content-Type"] = "application/json"
      req_json_deep.body = '{"method":"EchoNested","request":[[[1]]]}'
      assert_equal "400", http.request(req_json_deep).code
    ensure
      srv.shutdown(grace_period_secs: 0.5)
    end
  end

  def test_expose_schema
    # Default (expose_schema: true)
    default_srv = SkirRpc::RpcServer.new(base_path: "/rpc", error_logger: ->(_info) {})
    default_srv.add_method(EchoMethod) { |req, _ctx| "echo:#{req}" }
    default_addr = default_srv.listen(port: 0, host: "127.0.0.1")
    begin
      ["?list", "?studio", ""].each do |suffix|
        res = Net::HTTP.get_response(URI.parse("#{default_addr.url}#{suffix}"))
        assert_equal 200, res.code.to_i
      end
    ensure
      default_srv.shutdown(grace_period_secs: 0.5)
    end

    # expose_schema: false
    hidden_srv = SkirRpc::RpcServer.new(
      base_path: "/rpc",
      expose_schema: false,
      error_logger: ->(_info) {}
    )
    hidden_srv.add_method(EchoMethod) { |req, _ctx| "echo:#{req}" }
    hidden_addr = hidden_srv.listen(port: 0, host: "127.0.0.1")
    begin
      ["?list", "?studio", ""].each do |suffix|
        res = Net::HTTP.get_response(URI.parse("#{hidden_addr.url}#{suffix}"))
        assert_equal 404, res.code.to_i
        assert_equal "text/plain; charset=utf-8", res["content-type"]
        assert_equal "not found", res.body
      end

      # Normal RPC still succeeds
      simple = Skir::SimpleRpcClient.new(hidden_addr.url)
      assert_equal "echo:hello", simple.invoke_remote(EchoMethod, "hello")
    ensure
      hidden_srv.shutdown(grace_period_secs: 0.5)
    end
  end

  private

  def generate_ca_cert(cn)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = OpenSSL::X509::Name.parse("/CN=#{cn}")
    cert.issuer = cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = cert
    cert.add_extension(ef.create_extension("basicConstraints", "CA:TRUE", true))
    cert.add_extension(ef.create_extension("keyUsage", "keyCertSign,cRLSign", true))
    cert.add_extension(ef.create_extension("subjectKeyIdentifier", "hash", false))
    cert.sign(key, OpenSSL::Digest.new("SHA256"))
    [key, cert]
  end

  def generate_signed_cert(cn, ca_key, ca_cert, is_server:)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(2..1_000_000)
    cert.subject = OpenSSL::X509::Name.parse("/CN=#{cn}")
    cert.issuer = ca_cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = ca_cert
    cert.add_extension(ef.create_extension("basicConstraints", "CA:FALSE", true))
    cert.add_extension(ef.create_extension("keyUsage", "digitalSignature,keyEncipherment", true))
    if is_server
      cert.add_extension(ef.create_extension("extendedKeyUsage", "serverAuth", false))
      cert.add_extension(ef.create_extension("subjectAltName", "IP:127.0.0.1,DNS:localhost", false))
    else
      cert.add_extension(ef.create_extension("extendedKeyUsage", "clientAuth", false))
    end
    cert.sign(ca_key, OpenSSL::Digest.new("SHA256"))
    [key, cert]
  end
end
