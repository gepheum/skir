# typed: strict
# frozen_string_literal: true

require "minitest/autorun"
require "skir_rpc"
require "sorbet-runtime"

class StrictApiTest < Minitest::Test
  extend T::Sig

  STR_SER = T.let(Skir.primitive_serializer("string"), Skir::Serializer[String])
  INT_SER = T.let(Skir.primitive_serializer("int32"), Skir::Serializer[Integer])

  PING_METHOD = T.let(
    Skir::Method.new(
      name: "Ping",
      number: 901,
      request_serializer: STR_SER,
      response_serializer: STR_SER
    ),
    Skir::Method[String, String]
  )

  TICKS_METHOD = T.let(
    Skir::ResponseStreamingMethod.new(
      name: "Ticks",
      number: 902,
      request_serializer: INT_SER,
      response_serializer: INT_SER
    ),
    Skir::ResponseStreamingMethod[Integer, Integer]
  )

  ACCUM_METHOD = T.let(
    Skir::RequestStreamingMethod.new(
      name: "Accum",
      number: 903,
      request_serializer: INT_SER,
      response_serializer: INT_SER
    ),
    Skir::RequestStreamingMethod[Integer, Integer]
  )

  ECHO_BIDI_METHOD = T.let(
    Skir::BidiStreamingMethod.new(
      name: "EchoBidi",
      number: 904,
      request_serializer: STR_SER,
      response_serializer: STR_SER
    ),
    Skir::BidiStreamingMethod[String, String]
  )

  sig { void }
  def test_strict_sorbet_usage_end_to_end
    server = SkirRpc::RpcServer[String].new(
      base_path: "/strict",
      auth_extractor: ->(hdrs) { hdrs.get("x-user") || "guest" }
    )

    server.add_method(PING_METHOD) do |req, ctx|
      "#{req}:#{ctx.auth}"
    end

    server.add_method(
      TICKS_METHOD,
      SkirRpc.using_stream_writer do |count, writer, _ctx|
        T.cast(count, Integer).times { |i| writer.write(i + 1) }
      end
    )

    server.add_method(ACCUM_METHOD) do |reqs, _ctx|
      sum = 0
      T.cast(reqs, T::Enumerable[Integer]).each { |x| sum += x }
      sum
    end

    server.add_method(ECHO_BIDI_METHOD) do |reqs, _ctx|
      Enumerator.new do |y|
        T.cast(reqs, T::Enumerable[String]).each { |s| y << s.reverse }
      end
    end

    addr = server.listen
    begin
      SkirRpc::StreamingRpcClient.open(
        addr.url,
        headers: { "x-user" => "sorbet" },
        retry_policy: SkirRpc::RetryPolicy.new(max_attempts: 2)
      ) do |client|
        pong = T.cast(client.invoke_remote(PING_METHOD, "hello"), String)
        assert_equal "hello:sorbet", pong

        ticks_call = T.cast(client.invoke_remote(TICKS_METHOD, 3), SkirRpc::ServerStreamingCall[Integer])
        assert_equal [1, 2, 3], ticks_call.to_a

        writable = T.cast(client.open_stream(ACCUM_METHOD), SkirRpc::ClientWritableCall[Integer, Integer])
        writable.write(10)
        writable.write(15)
        writable.end_stream
        assert_equal 25, writable.response

        bidi = T.cast(client.open_stream(ECHO_BIDI_METHOD), SkirRpc::BidiDuplexCall[String, String])
        bidi.write("abc")
        bidi.write("xyz")
        bidi.end_stream
        assert_equal %w[cba zyx], bidi.to_a

        assert_equal "SERVING", client.check_health
      end
    ensure
      server.shutdown(grace_period_secs: 1.0)
    end
  end
end
