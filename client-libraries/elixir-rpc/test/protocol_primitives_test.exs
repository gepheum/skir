defmodule SkirRpc.ProtocolPrimitivesTest do
  use ExUnit.Case, async: true

  alias Skir.{Headers, RpcError}
  alias SkirRpc.{Compression, CompressionCodec, Framing, HPACK, HTTP2, Timeout}

  describe "Framing" do
    test "round-trips uncompressed and compressed frames across chunk boundaries" do
      codecs = Compression.builtin_codecs()
      gzip = codecs["gzip"]
      payload = String.duplicate("hello world ", 60)

      {:ok, f1} = Framing.encode_message_frame(payload, codecs["identity"])
      {:ok, f2} = Framing.encode_message_frame(payload, gzip, min_compression_bytes: 16)

      trailers = Headers.empty() |> Headers.append("x-tag", "a") |> Headers.append("x-tag", "b")

      err =
        RpcError.new(:not_found, "missing item")
        |> RpcError.with_detail("id-99")

      {:ok, f3} = Framing.encode_eos_frame(err.code, err.message, err.detail, trailers, gzip)

      combined = f1 <> f2 <> f3
      # Feed 3 bytes at a time to stress incremental decoding
      chunks = for <<c::binary-size(3) <- combined>>, do: c
      rem_len = rem(byte_size(combined), 3)

      chunks =
        if rem_len > 0 do
          chunks ++ [binary_part(combined, byte_size(combined) - rem_len, rem_len)]
        else
          chunks
        end

      {frames, dec} =
        Enum.reduce(chunks, {[], Framing.Decoder.new()}, fn chunk, {acc, d} ->
          {:ok, fs, next_d} = Framing.Decoder.feed(d, chunk)
          {acc ++ fs, next_d}
        end)

      assert :ok == Framing.Decoder.finish(dec)
      assert [df1, df2, df3] = frames

      refute df1.compressed
      refute df1.end_stream
      assert {:ok, ^payload} = Framing.decompress_frame(df1, codecs["identity"], 100_000)

      assert df2.compressed
      refute df2.end_stream
      assert {:ok, ^payload} = Framing.decompress_frame(df2, gzip, 100_000)

      assert df3.end_stream
      {:ok, eos_raw} = Framing.decompress_frame(df3, gzip, 100_000)
      {:ok, eos} = Framing.decode_eos_payload(eos_raw)
      assert eos.code == :not_found
      assert eos.message == "missing item"
      assert Headers.get_all(eos.trailers, "x-tag") == ["a", "b"]
      restored = RpcError.new(eos.code, eos.message, detail: eos.detail)
      assert restored.detail == "id-99"

      {:ok, empty_eos} = Framing.encode_eos_frame(:invalid_argument, "bad", "")
      refute String.contains?(binary_part(empty_eos, 5, byte_size(empty_eos) - 5), ~s("detail"))
    end

    test "rejects unknown flag bits with :internal, oversized frames with :resource_exhausted, and truncated EOF with :data_loss" do
      dec = Framing.Decoder.new(max_receive_message_bytes: 16)

      # Unknown flag bit 0x04
      assert {:error, %RpcError{code: :internal}} = Framing.Decoder.feed(dec, <<0x04, 0::32>>)

      # Frame exceeding max_receive_message_bytes
      assert {:error, %RpcError{code: :resource_exhausted}} =
               Framing.Decoder.feed(dec, <<0x00, 100::32-big, 0::800>>)

      # Truncated frame at EOF
      {:ok, [], dec2} = Framing.Decoder.feed(dec, <<0x00, 10::32-big, "abc">>)
      assert {:error, %RpcError{code: :data_loss}} = Framing.Decoder.finish(dec2)
    end
  end

  describe "Compression" do
    test "gzip, deflate, zip-bomb protection, and custom codec" do
      codecs = Compression.builtin_codecs()
      data = String.duplicate("SkirRPC-compression-test-", 200)

      for name <- ["gzip", "deflate"] do
        codec = codecs[name]
        {:ok, compressed} = Compression.compress(codec, data)
        assert byte_size(compressed) < byte_size(data)
        assert {:ok, ^data} = Compression.decompress(codec, compressed, byte_size(data))

        # Zip-bomb protection: decompressing into a smaller limit must return :resource_exhausted
        assert {:error, %RpcError{code: :resource_exhausted}} =
                 Compression.decompress(codec, compressed, 100)
      end

      rev_codec = %CompressionCodec{
        name: "x-rev",
        compress: fn b ->
          {:ok, b |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()}
        end,
        decompress: fn b, _max ->
          {:ok, b |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()}
        end
      }

      reg = Compression.build_registry([rev_codec])
      assert {:ok, c} = Compression.fetch_codec(reg, "x-rev")
      {:ok, comp} = Compression.compress(c, "abcdef")
      assert comp == "fedcba"
      assert {:ok, "abcdef"} = Compression.decompress(c, comp, 100)
    end
  end

  describe "Timeout" do
    test "formats and parses skir-timeout values" do
      assert Timeout.format_ms(500) == "500m"
      assert Timeout.parse_ms("500m") == {:ok, 500}
      assert Timeout.parse_ms("2S") == {:ok, 2_000}
      assert Timeout.parse_ms("3M") == {:ok, 180_000}
      assert Timeout.parse_ms("1H") == {:ok, 3_600_000}
      assert Timeout.parse_ms("5000u") == {:ok, 5}
      assert Timeout.parse_ms("5000000n") == {:ok, 5}
      assert Timeout.parse_ms("invalid") == :error
      assert Timeout.parse_ms("123456789m") == :error
    end
  end

  describe "HPACK & HTTP2 frames" do
    test "encodes and decodes headers including RFC 7541 Huffman strings" do
      headers = [
        {":method", "POST"},
        {":scheme", "http"},
        {":path", "/api/Echo:1"},
        {":authority", "127.0.0.1:8787"},
        {"content-type", "application/skir"},
        {"x-custom", "hello-world"}
      ]

      block = HPACK.encode(headers)
      assert {:ok, decoded, _table} = HPACK.decode(block, HPACK.new())
      assert decoded == headers

      # Test RFC 7541 Appendix C.4.1 Huffman-encoded request header block:
      # 82 86 84 41 8c f1 e3 c2 e5 f2 3a 6b a0 ab 90 f4 ff -> :authority = www.example.com
      huffman_block =
        <<0x82, 0x86, 0x84, 0x41, 0x8C, 0xF1, 0xE3, 0xC2, 0xE5, 0xF2, 0x3A, 0x6B, 0xA0, 0xAB,
          0x90, 0xF4, 0xFF>>

      assert {:ok, h_decoded, _table} = HPACK.decode(huffman_block, HPACK.new())

      assert h_decoded == [
               {":method", "GET"},
               {":scheme", "http"},
               {":path", "/"},
               {":authority", "www.example.com"}
             ]
    end

    test "HTTP/2 frame round-trip" do
      f1 = HTTP2.encode_settings([{HTTP2.settings_max_concurrent_streams(), 128}])
      f2 = HTTP2.encode_data(1, "hello", true)
      {frames, <<>>} = HTTP2.decode_frames(f1 <> f2)
      assert length(frames) == 2
      assert Enum.at(frames, 0).type == HTTP2.frame_settings()
      assert Enum.at(frames, 1).type == HTTP2.frame_data()
      assert Enum.at(frames, 1).payload == "hello"
    end
  end
end
