defmodule SkirRpc.RpcE2ETest do
  use ExUnit.Case, async: false

  alias Skir.{
    BidiStreamingMethod,
    Headers,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
    SimpleRpcClient
  }

  alias SkirRpc.{
    BidiDuplexCall,
    ClientInterceptCall,
    ClientWritableCall,
    CompressionCodec,
    Health,
    RetryPolicy,
    RpcServer,
    ServerCallContext,
    ServerInterceptCall,
    ServerStreamingCall,
    StreamingRpcClient,
    StreamWriter
  }

  @m_echo %Method{
    name: "Echo",
    number: 1,
    doc: "Echoes a string",
    request: :string,
    response: :string
  }
  @m_fail %Method{name: "Fail", number: 2, request: :string, response: :string}
  @m_slow %Method{name: "Slow", number: 3, request: :int32, response: :string}
  @m_count %ResponseStreamingMethod{name: "Count", number: 4, request: :int32, response: :int32}
  @m_push %ResponseStreamingMethod{name: "Push", number: 5, request: :int32, response: :string}
  @m_sum %RequestStreamingMethod{name: "Sum", number: 6, request: :int32, response: :int32}
  @m_chat %BidiStreamingMethod{name: "Chat", number: 7, request: :string, response: :string}
  @m_mid_err %ResponseStreamingMethod{
    name: "MidErr",
    number: 8,
    request: :string,
    response: :string
  }
  @m_infinite %ResponseStreamingMethod{
    name: "Infinite",
    number: 9,
    request: :string,
    response: :int32
  }

  defp start_test_server(opts \\ []) do
    cancel_notify = Keyword.get(opts, :cancel_notify)
    server_opts = Keyword.delete(opts, :cancel_notify)

    server =
      RpcServer.new(Keyword.merge([base_path: "/api"], server_opts))
      |> RpcServer.add_method(@m_echo, fn req, ctx ->
        ServerCallContext.set_response_header(ctx, "x-server", "elixir")
        ServerCallContext.append_response_trailer(ctx, "x-trailer", "t1")
        ServerCallContext.append_response_trailer(ctx, "x-trailer", "t2")
        caller = Headers.get_first(ctx.request_headers, "x-caller") || "anon"
        {:ok, "#{req}:#{caller}"}
      end)
      |> RpcServer.add_method(@m_fail, fn req, ctx ->
        ServerCallContext.set_response_trailer(ctx, "x-err-trailer", "yes")

        err =
          RpcError.new(:resource_exhausted, "quota hit for #{req}")
          |> RpcError.with_detail("detail-a 世界\n100%")

        {:error, err}
      end)
      |> RpcServer.add_method(@m_slow, fn ms, ctx ->
        Process.sleep(ms)

        if ServerCallContext.cancelled?(ctx) do
          {:error, RpcError.new(:cancelled, "cancelled")}
        else
          {:ok, "done-#{ms}"}
        end
      end)
      |> RpcServer.add_method(@m_count, fn n, ctx ->
        ServerCallContext.set_response_header(ctx, "x-count", Integer.to_string(n))
        ServerCallContext.flush_response_headers(ctx)
        ServerCallContext.set_response_trailer(ctx, "x-total", Integer.to_string(n))
        1..n
      end)
      |> RpcServer.add_method(
        @m_push,
        RpcServer.using_stream_writer(fn n, writer, ctx ->
          ServerCallContext.flush_response_headers(ctx)

          for i <- 1..n do
            StreamWriter.write(writer, "item-#{i}")
          end
        end)
      )
      |> RpcServer.add_method(@m_sum, fn req_stream, _ctx ->
        {:ok, Enum.sum(req_stream)}
      end)
      |> RpcServer.add_method(@m_chat, fn req_stream, _ctx ->
        Stream.map(req_stream, fn msg -> "echo:" <> msg end)
      end)
      |> RpcServer.add_method(
        @m_mid_err,
        RpcServer.using_stream_writer(fn _req, writer, _ctx ->
          StreamWriter.write(writer, "first")
          StreamWriter.write(writer, "second")

          raise RpcError.new(:aborted, "mid-stream boom")
                |> RpcError.with_detail("boom-detail")
        end)
      )
      |> RpcServer.add_method(
        @m_infinite,
        RpcServer.using_stream_writer(fn _req, writer, ctx ->
          if cancel_notify do
            ServerCallContext.on_cancel(ctx, fn -> send(cancel_notify, :server_cancelled) end)
          end

          ServerCallContext.flush_response_headers(ctx)

          Stream.iterate(1, &(&1 + 1))
          |> Enum.reduce_while(:ok, fn i, _acc ->
            if ServerCallContext.cancelled?(ctx) do
              {:halt, :ok}
            else
              case StreamWriter.write(writer, i) do
                :ok ->
                  Process.sleep(10)
                  {:cont, :ok}

                {:error, _} ->
                  {:halt, :ok}
              end
            end
          end)
        end)
      )

    {:ok, server, addr} = RpcServer.listen(server)
    on_exit(fn -> RpcServer.shutdown(server, grace_period_ms: 500) end)
    {server, addr}
  end

  test "all 4 RPC modes, using_stream_writer, headers, trailers, and error details" do
    {_server, addr} = start_test_server()

    client =
      StreamingRpcClient.new!(addr.url,
        default_headers: %{"x-caller" => "default-caller"}
      )

    on_exit(fn -> StreamingRpcClient.close(client) end)

    # 1. Unary + on_headers + on_trailers + per-call header override
    parent = self()

    assert {:ok, "hi:override"} =
             StreamingRpcClient.invoke_remote(client, @m_echo, "hi",
               headers: %{"x-caller" => "override"},
               on_headers: fn h -> send(parent, {:hdrs, h}) end,
               on_trailers: fn t -> send(parent, {:trailers, t}) end
             )

    assert_receive {:hdrs, hdrs}
    assert Headers.get_first(hdrs, "x-server") == "elixir"
    assert_receive {:trailers, trailers}
    assert Headers.get_all(trailers, "x-trailer") == ["t1", "t2"]

    # 2. Error detail + trailers on error
    assert {:error, %RpcError{} = err} = StreamingRpcClient.invoke_remote(client, @m_fail, "bob")
    assert err.code == :resource_exhausted
    assert err.message == "quota hit for bob"
    assert err.detail == "detail-a 世界\n100%"
    assert Headers.get_first(err.trailers, "x-err-trailer") == "yes"

    # 3. Response-streaming (Enumerable) + headers + trailers
    {:ok, stream} = StreamingRpcClient.invoke_remote(client, @m_count, 4)
    assert {:ok, count_hdrs} = ServerStreamingCall.headers(stream)
    assert Headers.get_first(count_hdrs, "x-count") == "4"
    assert Enum.to_list(stream) == [1, 2, 3, 4]
    assert {:ok, count_trailers} = ServerStreamingCall.trailers(stream)
    assert Headers.get_first(count_trailers, "x-total") == "4"

    # 4. Response-streaming via using_stream_writer
    {:ok, push_stream} = StreamingRpcClient.invoke_remote(client, @m_push, 3)
    assert Enum.to_list(push_stream) == ["item-1", "item-2", "item-3"]

    # 5. Request-streaming (enumerable + imperative open_stream)
    assert {:ok, 15} = StreamingRpcClient.invoke_remote(client, @m_sum, [1, 2, 3, 4, 5])

    {:ok, writable} = StreamingRpcClient.open_stream(client, @m_sum)
    assert :ok == ClientWritableCall.write(writable, 10)
    assert :ok == ClientWritableCall.write(writable, 20)
    assert :ok == ClientWritableCall.end_stream(writable)
    assert {:ok, 30} = ClientWritableCall.response(writable)

    # 6. Bidi-streaming (enumerable + full-duplex open_stream)
    {:ok, bidi_stream} = StreamingRpcClient.invoke_remote(client, @m_chat, ["a", "b"])
    assert Enum.to_list(bidi_stream) == ["echo:a", "echo:b"]

    {:ok, duplex} = StreamingRpcClient.open_stream(client, @m_chat)
    assert :ok == BidiDuplexCall.write(duplex, "ping")
    assert {:ok, "echo:ping"} = BidiDuplexCall.recv(duplex)
    assert :ok == BidiDuplexCall.write(duplex, "pong")
    assert {:ok, "echo:pong"} = BidiDuplexCall.recv(duplex)
    assert :ok == BidiDuplexCall.end_stream(duplex)
    assert :eof == BidiDuplexCall.recv(duplex)

    # 7. Mid-stream 0x02 error
    {:ok, err_stream} = StreamingRpcClient.invoke_remote(client, @m_mid_err, "go")

    {collected, caught} =
      try do
        items =
          Enum.reduce(err_stream, [], fn item, acc ->
            [item | acc]
          end)

        {Enum.reverse(items), nil}
      rescue
        e in RpcError -> {[], e}
      end

    assert collected == []
    assert %RpcError{code: :aborted, message: "mid-stream boom"} = caught
    assert caught.detail == "boom-detail"
  end

  test "gzip, deflate, and custom compression codecs" do
    big = String.duplicate("compressible-payload-", 40)

    for codec_name <- ["gzip", "deflate"] do
      {_server, addr} =
        start_test_server(response_compression: codec_name, min_compression_bytes: 32)

      client =
        StreamingRpcClient.new!(addr.url,
          request_compression: codec_name,
          min_compression_bytes: 32
        )

      parent = self()

      assert {:ok, resp} =
               StreamingRpcClient.invoke_remote(client, @m_echo, big,
                 on_headers: fn h ->
                   send(parent, {:enc, Headers.get_first(h, "skir-encoding")})
                 end
               )

      assert resp == "#{big}:anon"
      assert_receive {:enc, ^codec_name}
      StreamingRpcClient.close(client)
    end

    custom = %CompressionCodec{
      name: "x-xor",
      compress: fn bin -> {:ok, for(<<b <- bin>>, into: <<>>, do: <<Bitwise.bxor(b, 0x5A)>>)} end,
      decompress: fn bin, _max ->
        {:ok, for(<<b <- bin>>, into: <<>>, do: <<Bitwise.bxor(b, 0x5A)>>)}
      end
    }

    {_server, addr} =
      start_test_server(codecs: [custom], response_compression: "x-xor", min_compression_bytes: 8)

    client =
      StreamingRpcClient.new!(addr.url,
        codecs: [custom],
        request_compression: "x-xor",
        min_compression_bytes: 8
      )

    assert {:ok, resp} = StreamingRpcClient.invoke_remote(client, @m_echo, big)
    assert resp == "#{big}:anon"
    StreamingRpcClient.close(client)
  end

  test "deadlines, early stream cancellation, and parent_context cascading" do
    parent = self()
    {_server, addr} = start_test_server(cancel_notify: parent)
    client = StreamingRpcClient.new!(addr.url)
    on_exit(fn -> StreamingRpcClient.close(client) end)

    # Deadline exceeded
    assert {:error, %RpcError{code: :deadline_exceeded}} =
             StreamingRpcClient.invoke_remote(client, @m_slow, 500, timeout_ms: 60)

    # Early stream exit sends RST_STREAM(CANCEL) to server
    {:ok, inf_stream} = StreamingRpcClient.invoke_remote(client, @m_infinite, "go")
    assert Enum.take(inf_stream, 2) == [1, 2]
    assert_receive :server_cancelled, 2_000

    # parent_context cascading deadline
    m_proxy = %Method{name: "Proxy", number: 20, request: :int32, response: :string}

    upstream =
      RpcServer.new(base_path: "/up")
      |> RpcServer.add_method(m_proxy, fn ms, ctx ->
        StreamingRpcClient.invoke_remote(client, @m_slow, ms, parent_context: ctx)
      end)

    {:ok, upstream, up_addr} = RpcServer.listen(upstream)
    on_exit(fn -> RpcServer.shutdown(upstream, grace_period_ms: 500) end)

    up_client = StreamingRpcClient.new!(up_addr.url)
    on_exit(fn -> StreamingRpcClient.close(up_client) end)

    assert {:error, %RpcError{code: :deadline_exceeded}} =
             StreamingRpcClient.invoke_remote(up_client, m_proxy, 500, timeout_ms: 80)
  end

  test "interceptors, auth_extractor, and unary RetryPolicy" do
    auth_extractor = fn headers ->
      case Headers.get_first(headers, "authorization") do
        "Bearer " <> user -> {:ok, %{user: user}}
        _ -> {:error, RpcError.new(:unauthenticated, "no token")}
      end
    end

    server_interceptor = fn %ServerInterceptCall{} = call, next ->
      ServerCallContext.set_response_header(call.context, "x-srv-int", "ok")
      next.(call)
    end

    attempts_agent = start_supervised!({Agent, fn -> 0 end})
    m_flaky = %Method{name: "Flaky", number: 30, request: :string, response: :string}

    server =
      RpcServer.new(
        base_path: "/api",
        auth_extractor: auth_extractor,
        interceptors: [server_interceptor]
      )
      |> RpcServer.add_method(m_flaky, fn req, ctx ->
        n = Agent.get_and_update(attempts_agent, fn c -> {c + 1, c + 1} end)

        if n < 3 do
          {:error, RpcError.new(:unavailable, "try again")}
        else
          {:ok, "#{req}:#{ctx.auth.user}:attempt-#{n}"}
        end
      end)

    {:ok, server, addr} = RpcServer.listen(server)
    on_exit(fn -> RpcServer.shutdown(server, grace_period_ms: 500) end)

    # Without auth -> :unauthenticated
    unauth_client = StreamingRpcClient.new!(addr.url)
    on_exit(fn -> StreamingRpcClient.close(unauth_client) end)

    assert {:error, %RpcError{code: :unauthenticated}} =
             StreamingRpcClient.invoke_remote(unauth_client, m_flaky, "hi")

    # With client interceptor adding auth + RetryPolicy
    client_interceptor = fn %ClientInterceptCall{} = call, next ->
      next.(ClientInterceptCall.with_header(call, "authorization", "Bearer alice"))
    end

    client =
      StreamingRpcClient.new!(addr.url,
        interceptors: [client_interceptor],
        retry_policy: %RetryPolicy{max_attempts: 3, initial_backoff_ms: 10, max_backoff_ms: 50}
      )

    on_exit(fn -> StreamingRpcClient.close(client) end)

    parent = self()

    assert {:ok, "hi:alice:attempt-3"} =
             StreamingRpcClient.invoke_remote(client, m_flaky, "hi",
               on_headers: fn h -> send(parent, {:srv_int, Headers.get_first(h, "x-srv-int")}) end
             )

    assert_receive {:srv_int, "ok"}
  end

  test "DNS load balancing, wait_for_ready, health Check/Watch/healthz, ?list, ?studio, and SimpleRpcClient" do
    m_id = %Method{name: "Who", number: 1, request: :string, response: :string}

    s1 =
      RpcServer.new(base_path: "/api") |> RpcServer.add_method(m_id, fn _, _ -> {:ok, "s1"} end)

    s2 =
      RpcServer.new(base_path: "/api") |> RpcServer.add_method(m_id, fn _, _ -> {:ok, "s2"} end)

    {:ok, s1, a1} = RpcServer.listen(s1)
    {:ok, s2, a2} = RpcServer.listen(s2)
    on_exit(fn -> RpcServer.shutdown(s1, grace_period_ms: 500) end)
    on_exit(fn -> RpcServer.shutdown(s2, grace_period_ms: 500) end)

    # DNS round_robin using custom dns_resolver returning ip:port entries
    dns_client =
      StreamingRpcClient.new!("dns:///backends.local:80/api",
        load_balancing_policy: :round_robin,
        dns_resolver: fn "backends.local" ->
          {:ok, ["127.0.0.1:#{a1.port}", "127.0.0.1:#{a2.port}"]}
        end
      )

    on_exit(fn -> StreamingRpcClient.close(dns_client) end)

    results = for _ <- 1..4, do: elem(StreamingRpcClient.invoke_remote(dns_client, m_id, ""), 1)
    assert Enum.sort(results) == ["s1", "s1", "s2", "s2"]

    # connect/1 pre-warm
    assert :ok == StreamingRpcClient.connect(dns_client)

    # wait_for_ready against closed port fails with deadline_exceeded when timeout expires
    {:ok, tmp_sock} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
    {:ok, dead_port} = :inet.port(tmp_sock)
    :gen_tcp.close(tmp_sock)

    wfr_client =
      StreamingRpcClient.new!("http://127.0.0.1:#{dead_port}/api", wait_for_ready: true)

    on_exit(fn -> StreamingRpcClient.close(wfr_client) end)

    assert {:error, %RpcError{code: :deadline_exceeded}} =
             StreamingRpcClient.invoke_remote(wfr_client, m_id, "", timeout_ms: 120)

    # Health Check, Watch, set_health_status, and GET /healthz
    c1 = StreamingRpcClient.new!(a1.url)
    on_exit(fn -> StreamingRpcClient.close(c1) end)

    assert {:ok, "SERVING"} = StreamingRpcClient.check_health(c1, "")
    assert {:error, %RpcError{code: :not_found}} = StreamingRpcClient.check_health(c1, "missing")

    {:ok, watch_stream} = StreamingRpcClient.watch_health(c1, "svc.A")

    spawn(fn ->
      Process.sleep(50)
      RpcServer.set_health_status(s1, "svc.A", Health.serving())
      Process.sleep(50)
      RpcServer.set_health_status(s1, "svc.A", Health.not_serving())
    end)

    assert Enum.take(watch_stream, 3) == ["SERVICE_UNKNOWN", "SERVING", "NOT_SERVING"]

    # HTTP/1.1 endpoints: SimpleRpcClient, GET /healthz, ?list, ?studio
    simple = SimpleRpcClient.new!(a1.url)
    assert {:ok, "s1"} = SimpleRpcClient.invoke_remote(simple, m_id, "x")

    # SimpleRpcClient also decodes skir-detail from RpcServer HTTP/1.1 error responses
    {_err_srv, err_addr} = start_test_server()
    simple_err_client = SimpleRpcClient.new!(err_addr.url)

    assert {:error, %RpcError{} = simple_err} =
             SimpleRpcClient.invoke_remote(simple_err_client, @m_fail, "http1")

    assert simple_err.code == :resource_exhausted
    assert simple_err.detail == "detail-a 世界\n100%"

    {:ok, _} = Application.ensure_all_started(:inets)

    {:ok, {{_, 200, _}, _, healthz_body}} =
      :httpc.request(:get, {String.to_charlist("#{a1.url}/healthz"), []}, [],
        body_format: :binary
      )

    assert healthz_body == "SERVING"

    {:ok, {{_, 200, _}, _, list_body}} =
      :httpc.request(:get, {String.to_charlist("#{a1.url}?list"), []}, [], body_format: :binary)

    {:ok, %{"methods" => [listed]}} = JSON.decode(list_body)
    assert listed["method"] == "Who"
    assert listed["requestStream"] == false
    assert listed["responseStream"] == false

    {:ok, {{_, 200, _}, _, studio_body}} =
      :httpc.request(:get, {String.to_charlist("#{a1.url}?studio"), []}, [], body_format: :binary)

    assert String.contains?(studio_body, "<skir-studio-app>")
  end

  test "TLS and mutual TLS (mTLS) over HTTP/2 ALPN h2" do
    tmp_dir = Path.join(System.tmp_dir!(), "skir_rpc_tls_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    ca_key = Path.join(tmp_dir, "ca.key")
    ca_crt = Path.join(tmp_dir, "ca.crt")
    srv_key = Path.join(tmp_dir, "server.key")
    srv_csr = Path.join(tmp_dir, "server.csr")
    srv_crt = Path.join(tmp_dir, "server.crt")
    srv_ext = Path.join(tmp_dir, "server.ext")
    cli_key = Path.join(tmp_dir, "client.key")
    cli_csr = Path.join(tmp_dir, "client.csr")
    cli_crt = Path.join(tmp_dir, "client.crt")

    File.write!(srv_ext, "subjectAltName=IP:127.0.0.1,DNS:localhost\n")

    run_openssl!([
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-keyout",
      ca_key,
      "-out",
      ca_crt,
      "-days",
      "1",
      "-subj",
      "/CN=SkirTestCA"
    ])

    run_openssl!([
      "req",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-keyout",
      srv_key,
      "-out",
      srv_csr,
      "-subj",
      "/CN=localhost"
    ])

    run_openssl!([
      "x509",
      "-req",
      "-in",
      srv_csr,
      "-CA",
      ca_crt,
      "-CAkey",
      ca_key,
      "-CAcreateserial",
      "-out",
      srv_crt,
      "-days",
      "1",
      "-extfile",
      srv_ext
    ])

    run_openssl!([
      "req",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-keyout",
      cli_key,
      "-out",
      cli_csr,
      "-subj",
      "/CN=SkirClient"
    ])

    run_openssl!([
      "x509",
      "-req",
      "-in",
      cli_csr,
      "-CA",
      ca_crt,
      "-CAkey",
      ca_key,
      "-CAcreateserial",
      "-out",
      cli_crt,
      "-days",
      "1"
    ])

    server =
      RpcServer.new(
        base_path: "/tls",
        tls: [
          certfile: srv_crt,
          keyfile: srv_key,
          cacertfile: ca_crt,
          require_client_cert: true
        ]
      )
      |> RpcServer.add_method(@m_echo, fn req, ctx ->
        has_cert = is_binary(ctx.peer_cert) and byte_size(ctx.peer_cert) > 0
        {:ok, "#{req}:mtls=#{has_cert}"}
      end)

    {:ok, server, addr} = RpcServer.listen(server)
    on_exit(fn -> RpcServer.shutdown(server, grace_period_ms: 500) end)
    assert addr.scheme == "https"

    client =
      StreamingRpcClient.new!(addr.url,
        tls: [
          cacertfile: ca_crt,
          certfile: cli_crt,
          keyfile: cli_key
        ]
      )

    on_exit(fn -> StreamingRpcClient.close(client) end)

    assert {:ok, "secure:mtls=true"} = StreamingRpcClient.invoke_remote(client, @m_echo, "secure")
  end

  test "framed application/skir uses Skir binary, accepts JSON fallback, and enforces max_nesting_depth" do
    nested_type = {:array, {:array, :int32}}
    deep_type = {:array, nested_type}

    m_nested = %Skir.Method{
      name: "EchoNested",
      number: 9901,
      request: nested_type,
      response: nested_type
    }

    server =
      RpcServer.new(max_nesting_depth: 2)
      |> RpcServer.add_method(@m_echo, fn req, _ctx -> {:ok, "echo:" <> req} end)
      |> RpcServer.add_method(m_nested, fn req, _ctx -> {:ok, req} end)

    {:ok, server, addr} = RpcServer.listen(server)
    on_exit(fn -> RpcServer.shutdown(server, grace_period_ms: 500) end)

    # 1. Raw HTTP/1.1 framed request with JSON payload: server accepts JSON transparently
    #    and responds in Skir binary ("skir" prefix).
    json_frame = SkirRpc.Framing.encode_frame(0x00, ~s("from-json"))

    {:ok, {{_, 200, _}, _hdrs, resp_body}} =
      :httpc.request(
        :post,
        {String.to_charlist("#{addr.url}/Echo:#{@m_echo.number}"), [], ~c"application/skir",
         json_frame},
        [],
        body_format: :binary
      )

    {:ok, frames, decoder} =
      SkirRpc.Framing.Decoder.feed(SkirRpc.Framing.Decoder.new(), resp_body)

    assert :ok == SkirRpc.Framing.Decoder.finish(decoder)
    assert [%{end_stream: false, payload: payload} | _] = frames
    assert <<"skir", _::binary>> = payload
    assert {:ok, "echo:from-json"} = Skir.decode(:string, payload)

    # 2. Framed call at depth 2 succeeds
    client = StreamingRpcClient.new!(addr.url)
    on_exit(fn -> StreamingRpcClient.close(client) end)
    assert {:ok, [[1, 2]]} = StreamingRpcClient.invoke_remote(client, m_nested, [[1, 2]])

    # 3. Framed call exceeding depth 2 (binary depth 3) fails with :invalid_argument
    deep_bytes = Skir.encode!(deep_type, [[[1]]])
    deep_frame = SkirRpc.Framing.encode_frame(0x00, deep_bytes)

    {:ok, {{_, 200, _}, _hdrs, deep_resp_body}} =
      :httpc.request(
        :post,
        {String.to_charlist("#{addr.url}/EchoNested:9901"), [], ~c"application/skir", deep_frame},
        [],
        body_format: :binary
      )

    {:ok, deep_frames, _} =
      SkirRpc.Framing.Decoder.feed(SkirRpc.Framing.Decoder.new(), deep_resp_body)

    eos_frame = Enum.find(deep_frames, & &1.end_stream)
    assert eos_frame != nil

    assert {:ok, %{code: :invalid_argument}} =
             SkirRpc.Framing.decode_eos_payload(eos_frame.payload)

    # 4. HTTP/1.1 unary colon-separated and JSON object depth enforcement
    {:ok, {{_, 200, _}, _, _}} =
      :httpc.request(
        :post,
        {String.to_charlist(addr.url), [], ~c"text/plain", "EchoNested:9901::[[1,2]]"},
        [],
        body_format: :binary
      )

    {:ok, {{_, 400, _}, _, _}} =
      :httpc.request(
        :post,
        {String.to_charlist(addr.url), [], ~c"text/plain", "EchoNested:9901::[[[1]]]"},
        [],
        body_format: :binary
      )

    {:ok, {{_, 200, _}, _, _}} =
      :httpc.request(
        :post,
        {String.to_charlist(addr.url), [], ~c"application/json",
         ~s({"method":"EchoNested","request":[[1,2]]})},
        [],
        body_format: :binary
      )

    {:ok, {{_, 400, _}, _, _}} =
      :httpc.request(
        :post,
        {String.to_charlist(addr.url), [], ~c"application/json",
         ~s({"method":"EchoNested","request":[[[1]]]})},
        [],
        body_format: :binary
      )
  end

  test "expose_schema defaults to true and returns 404 for list, studio, and empty query when false" do
    # Default (expose_schema: true)
    default_srv =
      RpcServer.new(base_path: "/rpc")
      |> RpcServer.add_method(@m_echo, fn req, _ctx -> {:ok, "echo:" <> req} end)

    {:ok, default_srv, default_addr} = RpcServer.listen(default_srv)
    on_exit(fn -> RpcServer.shutdown(default_srv, grace_period_ms: 500) end)

    for suffix <- ["?list", "?studio", ""] do
      {:ok, {{_, 200, _}, _, _}} =
        :httpc.request(
          :get,
          {String.to_charlist("#{default_addr.url}#{suffix}"), []},
          [],
          body_format: :binary
        )
    end

    # expose_schema: false
    hidden_srv =
      RpcServer.new(base_path: "/rpc", expose_schema: false)
      |> RpcServer.add_method(@m_echo, fn req, _ctx -> {:ok, "echo:" <> req} end)

    {:ok, hidden_srv, hidden_addr} = RpcServer.listen(hidden_srv)
    on_exit(fn -> RpcServer.shutdown(hidden_srv, grace_period_ms: 500) end)

    for suffix <- ["?list", "?studio", ""] do
      {:ok, {{_, 404, _}, resp_headers, resp_body}} =
        :httpc.request(
          :get,
          {String.to_charlist("#{hidden_addr.url}#{suffix}"), []},
          [],
          body_format: :binary
        )

      content_type =
        Enum.find_value(resp_headers, fn {k, v} ->
          if String.downcase(to_string(k)) == "content-type", do: to_string(v)
        end)

      assert content_type == "text/plain; charset=utf-8"
      assert resp_body == "not found"
    end

    # Normal RPC still succeeds
    simple = Skir.SimpleRpcClient.new!(hidden_addr.url)
    assert {:ok, "echo:hello"} = Skir.SimpleRpcClient.invoke_remote(simple, @m_echo, "hello")
  end

  defp run_openssl!(args) do
    {_, 0} = System.cmd("openssl", args, stderr_to_stdout: true)
    :ok
  end
end
