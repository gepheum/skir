defmodule SkirRpc.ServerHardeningTest do
  use ExUnit.Case, async: false

  alias Skir.Method
  alias SkirRpc.{HPACK, HTTP2, RpcServer}

  @m_echo %Method{
    name: "Echo",
    number: 1,
    request: :string,
    response: :string
  }

  defp start_server(opts, handler \\ nil) do
    echo_handler = handler || fn req, _ctx -> {:ok, "echo:#{req}"} end

    server =
      RpcServer.new(Keyword.merge([base_path: "/api"], opts))
      |> RpcServer.add_method(@m_echo, echo_handler)

    {:ok, server, addr} = RpcServer.listen(server)
    on_exit(fn -> RpcServer.shutdown(server, grace_period_ms: 500) end)
    {server, addr}
  end

  defp recv_all(sock, timeout \\ 2_000, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, chunk} -> recv_all(sock, timeout, acc <> chunk)
      {:error, :closed} -> acc
      {:error, :timeout} -> acc
    end
  end

  defp connect_h2_raw(port) do
    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :raw, active: false], 2_000)

    client_settings = HTTP2.encode_settings([{HTTP2.settings_enable_push(), 0}])
    :ok = :gen_tcp.send(sock, [HTTP2.preface(), client_settings])
    sock
  end

  defp read_h2_frames_until(sock, pred, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_read_h2_frames_until(sock, pred, <<>>, [], deadline)
  end

  defp do_read_h2_frames_until(sock, pred, buf, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:timeout, acc}
    else
      case :gen_tcp.recv(sock, 0, remaining) do
        {:ok, chunk} ->
          {frames, rest} = HTTP2.decode_frames(buf <> chunk)
          all = acc ++ frames

          if pred.(all) do
            {:ok, all}
          else
            do_read_h2_frames_until(sock, pred, rest, all, deadline)
          end

        {:error, :closed} ->
          {:closed, acc}

        {:error, reason} ->
          {:error, reason, acc}
      end
    end
  end

  describe "HTTP/1.1 unary body size cap (max_receive_message_bytes)" do
    test "allows POST within limit, rejects oversized Content-Length upfront with 413, and rejects oversized chunked POST with 413" do
      {_server, addr} = start_server(max_receive_message_bytes: 64)

      # 1. Valid POST within 64-byte limit -> 200 OK
      ok_body = ~s(Echo:1::"hi")

      {:ok, sock1} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      :ok =
        :gen_tcp.send(
          sock1,
          "POST /api HTTP/1.1\r\n" <>
            "Host: 127.0.0.1\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(ok_body)}\r\n" <>
            "\r\n" <>
            ok_body
        )

      resp1 = recv_all(sock1)
      :gen_tcp.close(sock1)
      assert resp1 =~ "HTTP/1.1 200 OK\r\n"
      assert resp1 =~ ~s("echo:hi")

      # 2. Oversized Content-Length (10 MiB declared, NO body sent) -> immediate 413 without buffering
      {:ok, sock2} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      :ok =
        :gen_tcp.send(
          sock2,
          "POST /api HTTP/1.1\r\n" <>
            "Host: 127.0.0.1\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: 10485760\r\n" <>
            "\r\n"
        )

      resp2 = recv_all(sock2)
      :gen_tcp.close(sock2)
      assert resp2 =~ "HTTP/1.1 413 Payload Too Large\r\n"
      assert String.downcase(resp2) =~ "content-type: text/plain; charset=utf-8\r\n"
      assert String.downcase(resp2) =~ "connection: close\r\n"

      # 3. Valid chunked POST within limit -> 200 OK
      {:ok, sock3} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      chunk_hex = Integer.to_string(byte_size(ok_body), 16)

      :ok =
        :gen_tcp.send(
          sock3,
          "POST /api HTTP/1.1\r\n" <>
            "Host: 127.0.0.1\r\n" <>
            "Transfer-Encoding: chunked\r\n" <>
            "\r\n" <>
            "#{chunk_hex}\r\n#{ok_body}\r\n0\r\n\r\n"
        )

      resp3 = recv_all(sock3)
      :gen_tcp.close(sock3)
      assert resp3 =~ "HTTP/1.1 200 OK\r\n"
      assert resp3 =~ ~s("echo:hi")

      # 4. Oversized chunked POST: huge chunk size declared upfront without sending chunk data -> immediate 413
      {:ok, sock4} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      :ok =
        :gen_tcp.send(
          sock4,
          "POST /api HTTP/1.1\r\n" <>
            "Host: 127.0.0.1\r\n" <>
            "Transfer-Encoding: chunked\r\n" <>
            "\r\n" <>
            "1000000\r\n"
        )

      resp4 = recv_all(sock4)
      :gen_tcp.close(sock4)
      assert resp4 =~ "HTTP/1.1 413 Payload Too Large\r\n"
      assert String.downcase(resp4) =~ "connection: close\r\n"

      # 5. Oversized multi-chunk POST exceeding limit on second chunk -> 413
      {:ok, sock5} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      part = String.duplicate("a", 40)
      part_hex = Integer.to_string(byte_size(part), 16)

      :ok =
        :gen_tcp.send(
          sock5,
          "POST /api HTTP/1.1\r\n" <>
            "Host: 127.0.0.1\r\n" <>
            "Transfer-Encoding: chunked\r\n" <>
            "\r\n" <>
            "#{part_hex}\r\n#{part}\r\n" <>
            "#{part_hex}\r\n"
        )

      resp5 = recv_all(sock5)
      :gen_tcp.close(sock5)
      assert resp5 =~ "HTTP/1.1 413 Payload Too Large\r\n"
    end

    test "enforces upfront Content-Length and running body cap on HTTP/2 simple unary POSTs" do
      {_server, addr} = start_server(max_receive_message_bytes: 64)
      sock = connect_h2_raw(addr.port)
      on_exit(fn -> :gen_tcp.close(sock) end)

      # 1. Oversized Content-Length on stream 1 (without sending DATA) -> 413
      h1 =
        HPACK.encode([
          {":method", "POST"},
          {":scheme", "http"},
          {":path", "/api"},
          {":authority", "127.0.0.1"},
          {"content-type", "text/plain"},
          {"content-length", "1048576"}
        ])

      :ok = :gen_tcp.send(sock, HTTP2.encode_headers(1, h1, false))

      {:ok, frames1} =
        read_h2_frames_until(sock, fn fs ->
          Enum.any?(fs, fn f -> f.type == HTTP2.frame_headers() and f.stream_id == 1 end)
        end)

      hdr_frame1 =
        Enum.find(frames1, fn f -> f.type == HTTP2.frame_headers() and f.stream_id == 1 end)

      {:ok, block1} = HTTP2.extract_header_block(hdr_frame1.flags, hdr_frame1.payload)
      {:ok, decoded1, _} = HPACK.decode(block1, HPACK.new())
      assert List.keyfind(decoded1, ":status", 0) == {":status", "413"}

      # 2. Oversized streamed DATA without Content-Length on stream 3 -> 413
      h3 =
        HPACK.encode([
          {":method", "POST"},
          {":scheme", "http"},
          {":path", "/api"},
          {":authority", "127.0.0.1"},
          {"content-type", "text/plain"}
        ])

      :ok =
        :gen_tcp.send(sock, [
          HTTP2.encode_headers(3, h3, false),
          HTTP2.encode_data(3, String.duplicate("x", 40), false),
          HTTP2.encode_data(3, String.duplicate("y", 40), true)
        ])

      {:ok, frames3} =
        read_h2_frames_until(sock, fn fs ->
          Enum.any?(fs, fn f -> f.type == HTTP2.frame_headers() and f.stream_id == 3 end)
        end)

      hdr_frame3 =
        Enum.find(frames3, fn f -> f.type == HTTP2.frame_headers() and f.stream_id == 3 end)

      {:ok, block3} = HTTP2.extract_header_block(hdr_frame3.flags, hdr_frame3.payload)
      {:ok, decoded3, _} = HPACK.decode(block3, HPACK.new())
      assert List.keyfind(decoded3, ":status", 0) == {":status", "413"}
    end
  end

  describe "HTTP/2 MAX_CONCURRENT_STREAMS enforcement" do
    test "advertises SETTINGS_MAX_CONCURRENT_STREAMS and refuses excess streams with RST_STREAM(REFUSED_STREAM)" do
      test_pid = self()

      handler = fn req, _ctx ->
        send(test_pid, {:handler_started, req, self()})

        receive do
          :release -> {:ok, "done:#{req}"}
        after
          5_000 -> {:ok, "timeout"}
        end
      end

      {_server, addr} = start_server([max_concurrent_streams: 2], handler)
      sock = connect_h2_raw(addr.port)
      on_exit(fn -> :gen_tcp.close(sock) end)

      # Verify initial SETTINGS frame advertises SETTINGS_MAX_CONCURRENT_STREAMS = 2
      {:ok, init_frames} =
        read_h2_frames_until(sock, fn fs ->
          Enum.any?(fs, fn f ->
            f.type == HTTP2.frame_settings() and Bitwise.band(f.flags, HTTP2.flag_ack()) == 0
          end)
        end)

      settings_frame =
        Enum.find(init_frames, fn f ->
          f.type == HTTP2.frame_settings() and Bitwise.band(f.flags, HTTP2.flag_ack()) == 0
        end)

      {:ok, settings_list} = HTTP2.parse_settings(settings_frame.payload)
      assert List.keyfind(settings_list, HTTP2.settings_max_concurrent_streams(), 0) == {3, 2}

      # Open 2 streams that block in the handler
      for {sid, label} <- [{1, "s1"}, {3, "s2"}] do
        hdrs =
          HPACK.encode([
            {":method", "POST"},
            {":scheme", "http"},
            {":path", "/api"},
            {":authority", "127.0.0.1"},
            {"content-type", "text/plain"}
          ])

        body = ~s(Echo:1::"#{label}")

        :ok =
          :gen_tcp.send(sock, [
            HTTP2.encode_headers(sid, hdrs, false),
            HTTP2.encode_data(sid, body, true)
          ])
      end

      assert_receive {:handler_started, "s1", pid1}, 2_000
      assert_receive {:handler_started, "s2", pid2}, 2_000

      # Open a 3rd stream (stream 5) while 2 streams are active -> must receive RST_STREAM(5, REFUSED_STREAM=0x07)
      hdrs5 =
        HPACK.encode([
          {":method", "POST"},
          {":scheme", "http"},
          {":path", "/api"},
          {":authority", "127.0.0.1"},
          {"content-type", "text/plain"}
        ])

      :ok =
        :gen_tcp.send(sock, [
          HTTP2.encode_headers(5, hdrs5, false),
          HTTP2.encode_data(5, ~s(Echo:1::"s3"), true)
        ])

      {:ok, rst_frames} =
        read_h2_frames_until(sock, fn fs ->
          Enum.any?(fs, fn f -> f.type == HTTP2.frame_rst_stream() and f.stream_id == 5 end)
        end)

      rst =
        Enum.find(rst_frames, fn f -> f.type == HTTP2.frame_rst_stream() and f.stream_id == 5 end)

      assert rst.payload == <<HTTP2.error_refused_stream()::32-big>>
      refute_receive {:handler_started, "s3", _}, 100

      # Release the 2 active streams so they finish cleanly
      send(pid1, :release)
      send(pid2, :release)
    end
  end

  describe "HTTP/2 Rapid Reset (RST_STREAM flood) guard" do
    test "sends GOAWAY(ENHANCE_YOUR_CALM) and closes connection when client floods RST_STREAM" do
      {_server, addr} = start_server(max_rapid_resets: 5, rapid_reset_window_ms: 10_000)
      sock = connect_h2_raw(addr.port)
      on_exit(fn -> :gen_tcp.close(sock) end)

      hdrs =
        HPACK.encode([
          {":method", "POST"},
          {":scheme", "http"},
          {":path", "/api"},
          {":authority", "127.0.0.1"},
          {"content-type", "text/plain"}
        ])

      # Send 6 rapid HEADERS + RST_STREAM pairs (exceeds max_rapid_resets: 5)
      frames_iodata =
        for i <- 0..5 do
          sid = 1 + i * 2

          [
            HTTP2.encode_headers(sid, hdrs, false),
            HTTP2.encode_rst_stream(sid, HTTP2.error_cancel())
          ]
        end

      :ok = :gen_tcp.send(sock, frames_iodata)

      # Read until socket closes, verifying GOAWAY(ENHANCE_YOUR_CALM = 0x0B) was sent
      {result, frames} =
        read_h2_frames_until(
          sock,
          fn _fs -> false end,
          2_000
        )

      assert result == :closed

      goaway = Enum.find(frames, fn f -> f.type == HTTP2.frame_goaway() end)
      assert goaway != nil
      <<_r::1, _last_sid::31-big, error_code::32-big, _rest::binary>> = goaway.payload
      assert error_code == HTTP2.error_enhance_your_calm()
    end
  end

  describe "Slowloris protection (header-read timeout, header size cap, and idle timeout)" do
    test "closes stalled HTTP/1.1 header-read peer after header_read_timeout_ms" do
      {_server, addr} = start_server(header_read_timeout_ms: 150)

      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      on_exit(fn -> :gen_tcp.close(sock) end)

      # Send incomplete HTTP/1.1 headers (no \r\n\r\n) and stall
      :ok = :gen_tcp.send(sock, "POST /api HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Slow: ")

      assert {:error, :closed} = :gen_tcp.recv(sock, 0, 1_000)
    end

    test "returns 431 and closes when HTTP/1.1 header block exceeds max_header_bytes" do
      {_server, addr} = start_server(max_header_bytes: 256)

      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      on_exit(fn -> :gen_tcp.close(sock) end)

      huge_header = "POST /api HTTP/1.1\r\nX-Big: " <> String.duplicate("A", 512)
      :ok = :gen_tcp.send(sock, huge_header)

      resp = recv_all(sock, 1_000)
      assert resp =~ "HTTP/1.1 431 Request Header Fields Too Large\r\n"
      assert String.downcase(resp) =~ "connection: close\r\n"
    end

    test "closes stalled HTTP/2 preface peer after header_read_timeout_ms" do
      {_server, addr} = start_server(header_read_timeout_ms: 150)

      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, addr.port, [:binary, packet: :raw, active: false])

      on_exit(fn -> :gen_tcp.close(sock) end)

      # Send only the first 4 bytes of HTTP/2 preface and stall
      :ok = :gen_tcp.send(sock, "PRI ")

      # Drain initial server SETTINGS and wait for clean close
      result =
        read_h2_frames_until(sock, fn _ -> false end, 1_000)

      assert {:closed, _frames} = result
    end

    test "sends GOAWAY(NO_ERROR) and closes idle HTTP/2 connection after idle_timeout_ms" do
      {_server, addr} = start_server(idle_timeout_ms: 150)
      sock = connect_h2_raw(addr.port)
      on_exit(fn -> :gen_tcp.close(sock) end)

      # Complete preface + SETTINGS and then sit idle with 0 active streams
      {result, frames} = read_h2_frames_until(sock, fn _ -> false end, 1_500)
      assert result == :closed

      goaway = Enum.find(frames, fn f -> f.type == HTTP2.frame_goaway() end)
      assert goaway != nil
      <<_r::1, _last_sid::31-big, error_code::32-big, _rest::binary>> = goaway.payload
      assert error_code == HTTP2.error_no_error()
    end
  end
end
