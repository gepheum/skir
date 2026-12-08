# typed: strict
# frozen_string_literal: true

require "minitest/autorun"
require "sorbet-runtime"
require "skir"
require "socket"
require "uri"

class RpcCoreStrictTest < Minitest::Test
  extend T::Sig

  sig { void }
  def test_method_descriptors_and_module_initializer
    str_ser = Skir.primitive_serializer("string")
    int_ser = Skir.primitive_serializer("int32")

    unary = Skir::Method.new(
      name: "UnaryOp",
      number: 101,
      request_serializer: str_ser,
      response_serializer: int_ser,
      doc: "Unary doc"
    )
    refute unary.request_stream
    refute unary.response_stream
    assert_equal "UnaryOp", unary.name
    assert_equal 101, unary.number
    assert_equal "Unary doc", unary.doc

    res_stream = Skir::ResponseStreamingMethod.new(
      name: "WatchOp",
      number: 102,
      request_serializer: str_ser,
      response_serializer: int_ser
    )
    refute res_stream.request_stream
    assert res_stream.response_stream

    req_stream = Skir::RequestStreamingMethod.new(
      name: "UploadOp",
      number: 103,
      request_serializer: str_ser,
      response_serializer: int_ser
    )
    assert req_stream.request_stream
    refute req_stream.response_stream

    bidi_stream = Skir::BidiStreamingMethod.new(
      name: "ChatOp",
      number: 104,
      request_serializer: str_ser,
      response_serializer: int_ser
    )
    assert bidi_stream.request_stream
    assert bidi_stream.response_stream

    all_methods = T.let([unary, res_stream, req_stream, bidi_stream], T::Array[Skir::AnyMethod])
    assert_equal 4, all_methods.length

    target = T.let({}, T::Hash[String, T.untyped])
    Skir::Internal.init_module(
      records: [],
      methods: [
        Skir::Spec::Method.new(
          name: "M1",
          number: 1,
          request_type: Skir::Spec::PrimitiveType::STRING,
          response_type: Skir::Spec::PrimitiveType::INT32
        ),
        Skir::Spec::Method.new(
          name: "M2",
          number: 2,
          request_type: Skir::Spec::PrimitiveType::STRING,
          response_type: Skir::Spec::PrimitiveType::INT32,
          response_stream: true
        ),
        Skir::Spec::Method.new(
          name: "M3",
          number: 3,
          request_type: Skir::Spec::PrimitiveType::STRING,
          response_type: Skir::Spec::PrimitiveType::INT32,
          request_stream: true
        ),
        Skir::Spec::Method.new(
          name: "M4",
          number: 4,
          request_type: Skir::Spec::PrimitiveType::STRING,
          response_type: Skir::Spec::PrimitiveType::INT32,
          request_stream: true,
          response_stream: true
        )
      ],
      constants: [],
      target: target,
      record_id_to_adapter: {}
    )
    assert_instance_of Skir::Method, target["M1"]
    assert_instance_of Skir::ResponseStreamingMethod, target["M2"]
    assert_instance_of Skir::RequestStreamingMethod, target["M3"]
    assert_instance_of Skir::BidiStreamingMethod, target["M4"]
  end

  sig { void }
  def test_headers_operations
    h = Skir::Headers.new({ "Authorization" => "Bearer abc", "X-Tag" => %w[one two], "Ignored" => nil })
    assert_predicate h, :frozen?
    refute_predicate h, :empty?
    assert_equal 2, h.size
    assert_equal 2, h.length
    assert h.has?("authorization")
    assert h.key?(:AUTHORIZATION)
    assert h.include?("X-TAG")
    assert_equal "Bearer abc", h["AUTHORIZATION"]
    assert_equal "one, two", h.get("x-tag")
    assert_equal %w[one two], h.get_list("X-Tag")
    assert_equal %w[one two], h.get_all(:"X-TAG")
    assert_equal [], h.get_all("missing")

    h2 = h.to_builder.append("x-tag", "three").add("X-Extra", "val").build
    assert_equal "one, two, three", h2["x-tag"]
    assert_equal [%w[authorization Bearer\ abc], %w[x-tag one], %w[x-tag two], %w[x-tag three], %w[x-extra val]], h2.multi_items
    # Original unmodified
    assert_equal "one, two", h["x-tag"]

    overridden = h2.overridden_with({ "X-TAG" => "replaced", "X-New" => "n" })
    assert_equal "replaced", overridden["x-tag"]
    assert_equal "Bearer abc", overridden["authorization"]
    assert_equal "n", overridden["x-new"]
    assert_equal "one, two, three", h2["x-tag"]

    merged = h2.merged_with([%w[x-tag four]])
    assert_equal %w[one two three four], merged.get_list("x-tag")

    deleted = h2.without("X-Tag")
    refute deleted.has?("x-tag")
    assert h2.has?("x-tag")
    refute_equal h2, deleted
  end

  sig { void }
  def test_rpc_error_and_details
    str_ser = Skir.primitive_serializer("string")
    int_ser = Skir.primitive_serializer("int32")
    arr_ser = Skir.array_serializer(str_ser)

    err = Skir::RpcError.new(:resource_exhausted, "Quota exceeded", headers: { "x-retry" => "100" })
      .with_detail(str_ser, "first")
      .with_detail(int_ser, 42)
      .with_detail(str_ser, "second")
      .with_detail(arr_ser, %w[a b])

    assert_kind_of RuntimeError, err
    assert_equal "resource_exhausted", err.code
    assert_equal "Quota exceeded", err.message
    assert_equal "100", err.headers["X-Retry"]
    assert_equal "first", err.get_detail(str_ser)
    assert_equal %w[first second], err.get_details(str_ser)
    assert_equal 42, err.get_detail(int_ser)
    assert_equal %w[a b], err.get_detail(arr_ser)

    assert_equal "primitive:string", Skir::RpcError.get_serializer_type_id(str_ser)
    assert_equal 'array:{"item":{"kind":"primitive","value":"string"}}', Skir::RpcError.get_serializer_type_id(arr_ser)

    unknown_err = Skir::RpcError.new("not_a_valid_code")
    assert_equal "unknown", unknown_err.code
    assert_equal "unknown", unknown_err.message

    assert_equal 404, Skir::RpcError.rpc_error_code_to_http_status("not_found")
    assert_equal 429, Skir::RpcError.rpc_error_code_to_http_status(:resource_exhausted)
    assert_equal "not_found", Skir::RpcError.http_status_to_rpc_error_code(404)
    assert_equal "deadline_exceeded", Skir::RpcError.http_status_to_rpc_error_code(504)
    assert_equal "unavailable", Skir::RpcError.http_status_to_rpc_error_code(503)
  end

  sig { void }
  def test_service_rpc_error_and_streaming_rejection
    echo_method = Skir::Method.new(
      name: "Echo",
      number: 2001,
      request_serializer: Skir.primitive_serializer("string"),
      response_serializer: Skir.primitive_serializer("string"),
      doc: "Echo doc"
    )
    stream_method = Skir::ResponseStreamingMethod.new(
      name: "StreamEcho",
      number: 2002,
      request_serializer: Skir.primitive_serializer("string"),
      response_serializer: Skir.primitive_serializer("string")
    )

    service = Skir::Service[T.nilable(String)].new
    assert_raises(TypeError) do
      T.unsafe(service).add_method(stream_method) { |r| r }
    end

    logged = T.let([], T::Array[Skir::MethodErrorInfo[T.nilable(String)]])
    service.options.error_logger = ->(info) { logged << info }
    service.add_method(echo_method) do |req, _meta|
      raise Skir::RpcError.new(:not_found, "User #{req} missing") if req == "404"

      "ok:#{req}"
    end

    # Notice `can_send_unknown_error_message` defaults to false, yet RpcError is unmasked!
    raw_err = service.handle_request('Echo:2001::"404"', nil)
    assert_equal 404, raw_err.status_code
    assert_equal "User 404 missing", raw_err.data
    assert_equal 1, logged.length

    list_resp = service.handle_request("list", nil)
    parsed_list = JSON.parse(list_resp.data)
    assert_equal "Echo doc", parsed_list["methods"][0]["doc"]
  end

  sig { void }
  def test_simple_rpc_client_post_get_headers_timeout_and_errors
    echo_method = Skir::Method.new(
      name: "Echo",
      number: 3001,
      request_serializer: Skir.primitive_serializer("string"),
      response_serializer: Skir.primitive_serializer("string")
    )

    service = Skir::Service[T::Hash[String, String]].new
    service.options.error_logger = ->(_info) {}
    service.add_method(echo_method) do |req, hdrs|
      raise Skir::RpcError.new("permission_denied", "No access") if req == "deny"

      "#{req}|#{hdrs['x-client']}|#{hdrs['x-call']}"
    end

    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    running = T.let(true, T::Boolean)

    thread = Thread.new do
      while running
        begin
          sock = server.accept
        rescue IOError, Errno::EBADF
          break
        end
        req_line = sock.gets
        if req_line.nil?
          sock.close
          next
        end
        parts = req_line.strip.split(" ")
        http_verb = parts[0] || "POST"
        raw_target = parts[1] || "/"
        hdrs = T.let({}, T::Hash[String, String])
        content_len = T.let(0, Integer)
        while (raw_line = sock.gets)
          line = T.let(raw_line.to_s.chomp, String)
          break if line.empty?

          if line.include?(":")
            split_parts = line.split(":", 2)
            key = T.must(split_parts[0]).strip.downcase
            val = T.must(split_parts[1]).strip
            hdrs[key] = val
            content_len = val.to_i if key == "content-length"
          end
        end
        body =
          if http_verb == "GET"
            q_idx = raw_target.index("?")
            raw_q = q_idx ? (raw_target[(q_idx + 1)..] || "") : ""
            URI.decode_www_form_component(raw_q.gsub("+", "%2B"))
          else
            content_len.positive? ? (sock.read(content_len) || "") : ""
          end
        raw_res = service.handle_request(body, hdrs)
        sock.write("HTTP/1.1 #{raw_res.status_code} Status\r\n")
        sock.write("Content-Type: #{raw_res.content_type}\r\n")
        sock.write("X-Server-Reply: pong\r\n")
        sock.write("Content-Length: #{raw_res.data.bytesize}\r\n")
        sock.write("Connection: close\r\n\r\n")
        sock.write(raw_res.data)
        sock.close
      end
    end

    begin
      url = "http://127.0.0.1:#{port}/rpc"
      Skir::SimpleRpcClient.open(
        url,
        headers: ->(m) { { "X-Client" => "dyn-#{m.name}" } },
        default_timeout_secs: 5.0
      ) do |client|
        seen_headers = T.let(nil, T.nilable(Skir::Headers))

        # 1. POST with dynamic + per-call headers + on_headers
        res_post = client.invoke_remote(
          echo_method,
          "hello post",
          { "X-Call" => "c1" },
          on_headers: ->(h) { seen_headers = h }
        )
        assert_equal "hello post|dyn-Echo|c1", res_post
        assert_equal "pong", T.must(seen_headers)["x-server-reply"]

        # 2. POST with special characters and per-call header override
        res_override = client.invoke_remote(
          echo_method,
          "hello + world",
          { "X-Call" => "c2" }
        )
        assert_equal "hello + world|dyn-Echo|c2", res_override

        # 3. Non-2xx mapped to RpcError (which is also a RuntimeError)
        err = T.let(nil, T.nilable(Skir::RpcError))
        begin
          client.invoke_remote(echo_method, "deny")
        rescue Skir::RpcError => e
          err = e
        end
        refute_nil err
        assert_equal "permission_denied", T.must(err).code
        assert_includes T.must(err).message, "No access"
        assert_equal "pong", T.must(err).headers["x-server-reply"]

        # 4. Pre-expired deadline raises deadline_exceeded immediately
        dl_err = T.let(nil, T.nilable(Skir::RpcError))
        begin
          client.invoke_remote(echo_method, "late", deadline: Time.now - 10)
        rescue Skir::RpcError => e
          dl_err = e
        end
        refute_nil dl_err
        assert_equal "deadline_exceeded", T.must(dl_err).code
      end

      # 5. Legacy ServiceClient backward compatibility
      legacy = Skir::ServiceClient.new(url)
      legacy_res = legacy.invoke_remote(echo_method, "legacy", { "X-Client" => "old", "X-Call" => "call" }, timeout_secs: 5)
      assert_equal "legacy|old|call", legacy_res
    ensure
      running = false
      server.close
      thread.join(2)
    end
  end

  sig { void }
  def test_simple_rpc_client_decodes_structured_http1_error_headers
    echo_method = Skir::Method.new(
      name: "Echo",
      number: 3002,
      request_serializer: Skir.primitive_serializer("string"),
      response_serializer: Skir.primitive_serializer("string")
    )

    wire = +[2].pack("n")
    [
      ["primitive:string", '"field:state"'],
      ["primitive:int32", "42"]
    ].each do |type_id, payload|
      wire << [type_id.bytesize].pack("n") << type_id.b
      wire << [payload.bytesize].pack("N") << payload.b
    end
    details_b64 = Base64.strict_encode64(wire)

    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    thread = Thread.new do
      sock = server.accept
      while (line = sock.gets)
        break if line.chomp.empty?
      end
      body = "fallback body"
      sock.write("HTTP/1.1 400 Bad Request\r\n")
      sock.write("Content-Type: text/plain; charset=utf-8\r\n")
      sock.write("skir-status: failed_precondition\r\n")
      sock.write("skir-message: state%20conflict%20100%25%20%F0%9F%94%92\r\n")
      sock.write("skir-error-details-bin: #{details_b64}\r\n")
      sock.write("Content-Length: #{body.bytesize}\r\n")
      sock.write("Connection: close\r\n\r\n")
      sock.write(body)
      sock.close
    end

    begin
      client = Skir::SimpleRpcClient.new("http://127.0.0.1:#{port}/rpc")
      err = T.let(nil, T.nilable(Skir::RpcError))
      begin
        client.invoke_remote(echo_method, "check")
      rescue Skir::RpcError => e
        err = e
      end
      refute_nil err
      assert_equal "failed_precondition", T.must(err).code
      assert_equal "state conflict 100% 🔒", T.must(err).message
      assert_equal "field:state", T.must(err).get_detail(Skir.primitive_serializer("string"))
      assert_equal 42, T.must(err).get_detail(Skir.primitive_serializer("int32"))
    ensure
      server.close
      thread.join(2)
    end
  end

  sig { void }
  def test_rpc_error_immutability_http_status_and_with_headers
    str_ser = Skir.primitive_serializer("string")
    int_ser = Skir.primitive_serializer("int32")

    base = Skir::RpcError.new(:resource_exhausted, "rate limited", headers: { "x-a" => "1" })
    assert_equal 429, base.http_status
    assert base.packed_details.frozen?
    assert_equal [], base.packed_details

    with_h = base.with_headers({ "x-b" => "2" })
    refute_same base, with_h
    assert_nil base.headers.get("x-b")
    assert_equal "1", with_h.headers.get("x-a")
    assert_equal "2", with_h.headers.get("x-b")
    assert_equal 429, with_h.http_status

    with_d1 = with_h.with_detail(str_ser, "bucket")
    with_d2 = with_d1.with_detail(int_ser, 429)
    refute_same with_h, with_d1
    refute_same with_d1, with_d2
    assert_equal [], with_h.packed_details
    assert_equal 1, with_d1.packed_details.length
    assert_equal 2, with_d2.packed_details.length
    assert with_d2.packed_details.frozen?
    assert_equal "bucket", with_d2.get_detail(str_ser)
    assert_equal 429, with_d2.get_detail(int_ser)
    assert_equal "2", with_d2.headers.get("x-b")

    replaced = base.with_packed_details(with_d2.packed_details)
    refute_same base, replaced
    assert_equal [], base.packed_details
    assert_equal 2, replaced.packed_details.length
    assert replaced.packed_details.frozen?
  end

  sig { void }
  def test_service_add_method_relaxed_arity_check
    str_ser = Skir.primitive_serializer("string")
    m1 = Skir::Method.new(name: "M1", number: 4001, request_serializer: str_ser, response_serializer: str_ser)
    m2 = Skir::Method.new(name: "M2", number: 4002, request_serializer: str_ser, response_serializer: str_ser)
    m3 = Skir::Method.new(name: "M3", number: 4003, request_serializer: str_ser, response_serializer: str_ser)
    m4 = Skir::Method.new(name: "M4", number: 4004, request_serializer: str_ser, response_serializer: str_ser)
    m5 = Skir::Method.new(name: "M5", number: 4005, request_serializer: str_ser, response_serializer: str_ser)

    service = Skir::Service[String].new
    # arity -1 (splat)
    service.add_method(m1, T.unsafe(->(*args) { "#{args[0]}:#{args[1]}" }))
    # arity -2 (1 required + optional)
    service.add_method(m2, T.unsafe(->(req, meta = "def") { "#{req}:#{meta}" }))
    # arity -3 (2 required + splat)
    service.add_method(m3, T.unsafe(->(req, meta, *_rest) { "#{req}:#{meta}" }))

    r1 = service.handle_request('M1:4001::"hi"', "meta1")
    assert_equal 200, r1.status_code
    assert_equal '"hi:meta1"', r1.data

    r2 = service.handle_request('M2:4002::"hi"', "meta2")
    assert_equal 200, r2.status_code
    assert_equal '"hi:meta2"', r2.data

    r3 = service.handle_request('M3:4003::"hi"', "meta3")
    assert_equal 200, r3.status_code
    assert_equal '"hi:meta3"', r3.data

    # arity 0 and arity 3 are still rejected
    assert_raises(ArgumentError) { service.add_method(m4, T.unsafe(-> { "nope" })) }
    assert_raises(ArgumentError) { service.add_method(m5, T.unsafe(->(_a, _b, _c) { "nope" })) }
  end
end
