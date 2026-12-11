# typed: strict
# frozen_string_literal: true

require "minitest/autorun"
require "skir_rpc"
require "sorbet-runtime"
require "zlib"

class ProtocolPrimitivesTest < Minitest::Test
  extend T::Sig

  sig { void }
  def test_framing_chunk_splits_compression_and_error_bounds
    str_ser = Skir.primitive_serializer("string")
    msg1 = SkirRpc::Framing.serialize_message(str_ser, "alpha")
    assert msg1.start_with?("skir".b), "serialize_message must emit Skir binary format"
    msg2 = SkirRpc::Framing.serialize_message(str_ser, "beta-" * 100)
    assert msg2.start_with?("skir".b), "serialize_message must emit Skir binary format"
    # deserialize_message still accepts UTF-8 JSON payloads transparently
    assert_equal "alpha", SkirRpc::Framing.deserialize_message(str_ser, '"alpha"'.b, true)
    assert msg1.start_with?("skir".b), "serialize_message must produce Skir binary starting with 'skir'"
    assert msg2.start_with?("skir".b), "serialize_message must produce Skir binary starting with 'skir'"
    # deserialize_message still accepts UTF-8 JSON transparently
    assert_equal "alpha", SkirRpc::Framing.deserialize_message(str_ser, '"alpha"'.b, true)

    f1 = SkirRpc::Framing.encode_envelope_frame(
      msg1,
      codec: SkirRpc::Compression::GZIP_CODEC,
      min_compression_bytes: 64
    )
    # msg1 is < 64 bytes -> uncompressed (flag 0x00)
    assert_equal 0x00, f1.getbyte(0)

    f2 = SkirRpc::Framing.encode_envelope_frame(
      msg2,
      codec: SkirRpc::Compression::GZIP_CODEC,
      min_compression_bytes: 64
    )
    # msg2 is >= 64 bytes -> compressed (flag 0x01)
    assert_equal 0x01, f2.getbyte(0)

    trailers = Skir::Headers.new({ "x-trl" => %w[v1 v2] })
    eos = SkirRpc::Framing.encode_end_stream_frame(
      SkirRpc::EndStreamEnvelope.new(
        code: "ok",
        trailers: trailers
      ),
      codec: SkirRpc::Compression::GZIP_CODEC,
      min_compression_bytes: 10
    )
    assert_equal 0x03, eos.getbyte(0)

    combined = f1 + f2 + eos
    decoder = SkirRpc::FrameDecoder.new(codec: SkirRpc::Compression::GZIP_CODEC)
    decoded = T.let([], T::Array[SkirRpc::DecodedFrame])
    # Push 1 byte at a time to test arbitrary TCP chunk boundaries
    combined.each_byte do |b|
      decoded.concat(decoder.push(b.chr(Encoding::BINARY)))
    end
    decoder.finish
    assert decoder.received_end_stream?
    assert_equal 3, decoded.length

    df0 = decoded[0]
    df1 = decoded[1]
    df2 = decoded[2]
    assert_instance_of SkirRpc::MessageFrame, df0
    assert_instance_of SkirRpc::MessageFrame, df1
    assert_instance_of SkirRpc::EndStreamFrame, df2
    assert_equal "alpha", SkirRpc::Framing.deserialize_message(str_ser, T.cast(df0, SkirRpc::MessageFrame).payload, true)
    assert_equal "beta-" * 100, SkirRpc::Framing.deserialize_message(str_ser, T.cast(df1, SkirRpc::MessageFrame).payload, true)
    env = T.cast(df2, SkirRpc::EndStreamFrame).envelope
    assert_equal "ok", env.code
    assert_equal %w[v1 v2], env.trailers.get_list("x-trl")
  end

  sig { void }
  def test_truncated_trailing_bytes_raises_data_loss
    decoder = SkirRpc::FrameDecoder.new
    assert_empty decoder.push("\x00\x00\x00\x00\x0ahello".b)
    err = T.let(nil, T.nilable(Skir::RpcError))
    begin
      decoder.finish
    rescue Skir::RpcError => e
      err = e
    end
    refute_nil err
    assert_equal "data_loss", T.must(err).code
  end

  sig { void }
  def test_zip_bomb_and_max_message_limits
    # 1. Outbound message exceeding max_send_message_bytes
    send_err = T.let(nil, T.nilable(Skir::RpcError))
    begin
      SkirRpc::Framing.encode_envelope_frame("x" * 200, max_send_message_bytes: 100)
    rescue Skir::RpcError => e
      send_err = e
    end
    assert_equal "resource_exhausted", T.must(send_err).code

    # 2. Gzip bomb (~2 MB of zeros compresses to ~2 KB, limit is 4096 bytes)
    bomb_compressed = Zlib.gzip("0" * 2_000_000)
    assert_operator bomb_compressed.bytesize, :<, 5_000
    bomb_frame = [SkirRpc::FRAME_FLAG_COMPRESSED, bomb_compressed.bytesize].pack("CN") + bomb_compressed

    gzip_dec = SkirRpc::FrameDecoder.new(
      max_receive_message_bytes: 4096,
      codec: SkirRpc::Compression::GZIP_CODEC
    )
    bomb_err = T.let(nil, T.nilable(Skir::RpcError))
    begin
      gzip_dec.push(bomb_frame)
    rescue Skir::RpcError => e
      bomb_err = e
    end
    assert_equal "resource_exhausted", T.must(bomb_err).code

    # 3. Deflate bomb (both zlib-wrapped and raw deflate)
    raw_deflate = Zlib::Deflate.new(Zlib::DEFAULT_COMPRESSION, -15)
    raw_compressed = raw_deflate.deflate("1" * 500_000, Zlib::FINISH)
    raw_deflate.close
    deflate_codec = SkirRpc::Compression::DEFLATE_CODEC

    deflate_err = T.let(nil, T.nilable(Skir::RpcError))
    begin
      deflate_codec.decompress(raw_compressed, 1024)
    rescue Skir::RpcError => e
      deflate_err = e
    end
    assert_equal "resource_exhausted", T.must(deflate_err).code
    assert_equal "hello raw deflate", deflate_codec.decompress(
      begin
        d = Zlib::Deflate.new(Zlib::DEFAULT_COMPRESSION, -15)
        b = d.deflate("hello raw deflate", Zlib::FINISH)
        d.close
        b
      end,
      1024
    )
  end

  sig { void }
  def test_error_detail_eos_and_status_encoding_and_timeout_grammar
    env_with_detail = SkirRpc::EndStreamEnvelope.new(
      code: "already_exists",
      message: "duplicate",
      detail: '{"id":99}',
      trailers: Skir::Headers.new({ "x-t" => "1" })
    )
    frame = SkirRpc::Framing.encode_end_stream_frame(env_with_detail)
    decoder = SkirRpc::FrameDecoder.new
    decoded = decoder.push(frame)
    decoder.finish
    assert_equal 1, decoded.length
    decoded_env = T.cast(decoded[0], SkirRpc::EndStreamFrame).envelope
    assert_equal "already_exists", decoded_env.code
    assert_equal "duplicate", decoded_env.message
    assert_equal '{"id":99}', decoded_env.detail
    assert_equal "1", decoded_env.trailers.get("x-t")

    env_empty_detail = SkirRpc::EndStreamEnvelope.new(
      code: "already_exists",
      message: "duplicate",
      detail: "",
      trailers: Skir::Headers.empty
    )
    raw_frame = SkirRpc::Framing.encode_end_stream_frame(env_empty_detail)
    raw_json = T.must(raw_frame.byteslice(5, raw_frame.bytesize - 5)).force_encoding(Encoding::UTF_8)
    refute raw_json.include?('"detail"')

    tricky = "hello 世界\n100%!"
    enc = SkirRpc::Status.encode_status_message(tricky)
    assert_equal tricky, SkirRpc::Status.decode_status_message(enc)

    assert_equal "250m", SkirRpc::WireTimeout.format_timeout_header(250)
    assert_equal 250.0, SkirRpc::WireTimeout.parse_timeout_header("250m")
    assert_equal 5_000.0, SkirRpc::WireTimeout.parse_timeout_header("5S")
    assert_equal 120_000.0, SkirRpc::WireTimeout.parse_timeout_header("2M")
    assert_equal 3_600_000.0, SkirRpc::WireTimeout.parse_timeout_header("1H")
    assert_equal 2.0, SkirRpc::WireTimeout.parse_timeout_header("1500u")
    assert_equal 1.0, SkirRpc::WireTimeout.parse_timeout_header("500n")
    assert_nil SkirRpc::WireTimeout.parse_timeout_header("invalid")
  end

  sig { void }
  def test_streaming_client_load_balancing_policy_validation_and_symbols
    c1 = SkirRpc::StreamingRpcClient.new("http://127.0.0.1:1", load_balancing_policy: :round_robin)
    c2 = SkirRpc::StreamingRpcClient.new("http://127.0.0.1:1", load_balancing_policy: :pick_first)
    c3 = SkirRpc::StreamingRpcClient.new("http://127.0.0.1:1", load_balancing_policy: "round_robin")
    c4 = SkirRpc::StreamingRpcClient.new("http://127.0.0.1:1", load_balancing_policy: "pick_first")
    [c1, c2, c3, c4].each(&:close)

    assert_raises(ArgumentError) do
      SkirRpc::StreamingRpcClient.new("http://127.0.0.1:1", load_balancing_policy: "random")
    end
    assert_raises(ArgumentError) do
      SkirRpc::StreamingRpcClient.new("http://127.0.0.1:1", load_balancing_policy: :weighted)
    end
  end
end
