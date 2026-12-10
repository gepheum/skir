defmodule Skir.CoreRpcTest do
  use ExUnit.Case, async: true

  alias Skir.{
    AnyMethod,
    BidiStreamingMethod,
    Headers,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
    RpcErrorCode,
    Service,
    SimpleRpcClient
  }

  describe "method descriptors" do
    test "all 4 method descriptor structs and AnyMethod helpers" do
      m_unary = %Method{name: "GetUser", number: 1, request: :string, response: :int32}

      m_resp = %ResponseStreamingMethod{
        name: "WatchUsers",
        number: 2,
        request: :string,
        response: :string
      }

      m_req = %RequestStreamingMethod{
        name: "Upload",
        number: 3,
        request: :string,
        response: :int32
      }

      m_bidi = %BidiStreamingMethod{
        name: "Chat",
        number: 4,
        request: :string,
        response: :string
      }

      assert AnyMethod.method?(m_unary)
      assert AnyMethod.method?(m_resp)
      assert AnyMethod.method?(m_req)
      assert AnyMethod.method?(m_bidi)
      refute AnyMethod.method?(%{})

      assert AnyMethod.cardinality(m_unary) == :unary
      assert AnyMethod.cardinality(m_resp) == :response_streaming
      assert AnyMethod.cardinality(m_req) == :request_streaming
      assert AnyMethod.cardinality(m_bidi) == :bidi_streaming

      refute AnyMethod.request_stream?(m_unary)
      refute AnyMethod.response_stream?(m_unary)
      refute AnyMethod.request_stream?(m_resp)
      assert AnyMethod.response_stream?(m_resp)
      assert AnyMethod.request_stream?(m_req)
      refute AnyMethod.response_stream?(m_req)
      assert AnyMethod.request_stream?(m_bidi)
      assert AnyMethod.response_stream?(m_bidi)
    end
  end

  describe "Skir.Headers" do
    test "immutable case-insensitive multi-value operations" do
      h0 = Headers.empty()
      assert Headers.empty?(h0)
      refute Headers.has?(h0, "x-foo")

      h1 = h0 |> Headers.set("X-Foo", "bar") |> Headers.append("x-foo", "baz")
      assert Headers.empty?(h0)
      refute Headers.empty?(h1)
      assert Headers.has?(h1, "X-FOO")
      assert Headers.get_first(h1, "x-foo") == "bar"
      assert Headers.get_all(h1, "X-Foo") == ["bar", "baz"]
      assert Headers.get(h1, "x-foo") == "bar, baz"
      assert Headers.to_multi_map(h1) == %{"x-foo" => ["bar", "baz"]}
      assert Headers.entries(h1) == [{"x-foo", "bar"}, {"x-foo", "baz"}]

      h2 = Headers.set(h1, "X-FOO", "replaced")
      assert Headers.get_all(h2, "x-foo") == ["replaced"]

      h3 = Headers.delete(h2, "x-foo")
      assert Headers.empty?(h3)
    end

    test "factories, overridden_with, merged_with, and no insert alias" do
      refute function_exported?(Headers, :insert, 3)

      a = Headers.of(%{"X-A" => "1", "X-B" => ["2", "3"]})
      b = Headers.from_multi_map(%{"x-b" => ["9"], "x-c" => ["4"]})

      overridden = Headers.overridden_with(a, b)
      assert Headers.get_all(overridden, "x-a") == ["1"]
      assert Headers.get_all(overridden, "x-b") == ["9"]
      assert Headers.get_all(overridden, "x-c") == ["4"]

      merged = Headers.merged_with(a, b)
      assert Headers.get_all(merged, "x-b") == ["2", "3", "9"]
      assert Headers.get_all(merged, "x-c") == ["4"]

      from_m = Headers.from_map(%{"Content-Type" => "application/json"})
      assert Headers.get_first(from_m, "content-type") == "application/json"
    end
  end

  describe "Skir.RpcErrorCode" do
    test "all 16 codes round-trip string, wire number, and HTTP status" do
      codes = RpcErrorCode.all()
      assert length(codes) == 16

      for {code, idx} <- Enum.with_index(codes, 1) do
        assert RpcErrorCode.valid?(code)
        assert RpcErrorCode.to_wire_number(code) == idx
        assert RpcErrorCode.from_wire_number(idx) == {:ok, code}
        str = RpcErrorCode.to_string(code)
        assert RpcErrorCode.from_string(str) == {:ok, code}
        assert RpcErrorCode.from_string(Integer.to_string(idx)) == {:ok, code}
        http = RpcErrorCode.to_http_status(code)
        assert http >= 400 and http < 600
      end

      assert RpcErrorCode.from_http_status(400) == :invalid_argument
      assert RpcErrorCode.from_http_status(401) == :unauthenticated
      assert RpcErrorCode.from_http_status(403) == :permission_denied
      assert RpcErrorCode.from_http_status(404) == :not_found
      assert RpcErrorCode.from_http_status(408) == :deadline_exceeded
      assert RpcErrorCode.from_http_status(409) == :already_exists
      assert RpcErrorCode.from_http_status(412) == :failed_precondition
      assert RpcErrorCode.from_http_status(416) == :out_of_range
      assert RpcErrorCode.from_http_status(422) == :invalid_argument
      assert RpcErrorCode.from_http_status(429) == :resource_exhausted
      assert RpcErrorCode.from_http_status(499) == :cancelled
      assert RpcErrorCode.from_http_status(501) == :unimplemented
      assert RpcErrorCode.from_http_status(502) == :unavailable
      assert RpcErrorCode.from_http_status(503) == :unavailable
      assert RpcErrorCode.from_http_status(504) == :deadline_exceeded
      assert RpcErrorCode.from_http_status(500) == :internal
    end
  end

  describe "Skir.RpcError and typed details" do
    test "with_detail, get_detail, get_details, and wire packing" do
      err =
        RpcError.new(:resource_exhausted, "quota exceeded")
        |> RpcError.with_detail(:string, "daily_limit")
        |> RpcError.with_detail(:int32, 42)
        |> RpcError.with_detail(:string, "hourly_limit")

      assert RpcError.type_id(:string) == "primitive:string"
      assert RpcError.type_id(:int32) == "primitive:int32"
      assert RpcError.get_detail(err, :string) == "daily_limit"
      assert RpcError.get_details(err, :string) == ["daily_limit", "hourly_limit"]
      assert RpcError.get_detail(err, :int32) == 42
      assert RpcError.get_detail(err, :bool) == nil

      b64 = RpcError.encode_details_base64(err.details)
      assert {:ok, unpacked} = RpcError.decode_details_base64(b64)
      restored = RpcError.new(:resource_exhausted, "quota exceeded", details: unpacked)
      assert RpcError.get_details(restored, :string) == ["daily_limit", "hourly_limit"]
      assert RpcError.get_detail(restored, :int32) == 42
    end
  end

  describe "Skir.Service with Skir.RpcError" do
    test "handles returned and raised Skir.RpcError with structured headers" do
      m_return = %Method{name: "ReturnErr", number: 10, request: :string, response: :string}
      m_raise = %Method{name: "RaiseErr", number: 11, request: :string, response: :string}

      service =
        Service.new()
        |> Service.add_method(m_return, fn _req, _meta ->
          err =
            RpcError.new(:not_found, "item missing")
            |> RpcError.with_detail(:string, "sku-123")

          {:error, err}
        end)
        |> Service.add_method(m_raise, fn _req, _meta ->
          raise RpcError, code: :permission_denied, message: "forbidden"
        end)

      r1 = Service.handle_request(service, ~s(ReturnErr:10::"x"))
      assert r1.status_code == 404
      assert r1.data == "item missing"
      headers_map = Map.new(r1.headers)
      assert headers_map["skir-status"] == "5"
      assert headers_map["skir-message"] == "item%20missing"
      assert is_binary(headers_map["skir-status-details-bin"])

      r2 = Service.handle_request(service, ~s(RaiseErr:11::"x"))
      assert r2.status_code == 403
      assert r2.data == "forbidden"
    end
  end

  describe "Skir.SimpleRpcClient" do
    test "validates URL and options, rejects streaming methods" do
      assert {:error, _} = SimpleRpcClient.new("http://localhost:8080/rpc?a=1")
      assert {:error, _} = SimpleRpcClient.new("http://localhost:8080/rpc#frag")
      assert {:error, _} = SimpleRpcClient.new("ftp://localhost/rpc")

      assert {:error, _} =
               SimpleRpcClient.new("http://localhost:8080/rpc", header_provider: fn -> %{} end)

      client = SimpleRpcClient.new!("http://localhost:8080/rpc")
      assert client.keep_unrecognized_values == true

      stream_method = %ResponseStreamingMethod{
        name: "Watch",
        number: 1,
        request: :string,
        response: :string
      }

      assert_raise ArgumentError, fn ->
        SimpleRpcClient.invoke_remote(client, stream_method, "hi")
      end
    end

    test "POST round-trip against HTTP/1.1 service including structured error details and on_headers" do
      m_echo = %Method{name: "Echo", number: 1, request: :string, response: :string}
      m_fail = %Method{name: "Fail", number: 2, request: :string, response: :string}

      service =
        Service.new()
        |> Service.add_method(m_echo, fn req, meta ->
          {:ok, "#{req}|#{meta["x-default"]}|#{meta["x-call"]}"}
        end)
        |> Service.add_method(m_fail, fn _req, _meta ->
          err =
            RpcError.new(:invalid_argument, "bad input")
            |> RpcError.with_detail(:string, "field_x")

          {:error, err}
        end)

      {:ok, listen_sock} =
        :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])

      {:ok, port} = :inet.port(listen_sock)

      server_pid =
        spawn_link(fn ->
          accept_loop(listen_sock, service)
        end)

      on_exit(fn ->
        Process.unlink(server_pid)
        Process.exit(server_pid, :kill)
        :gen_tcp.close(listen_sock)
      end)

      client =
        SimpleRpcClient.new!("http://127.0.0.1:#{port}/rpc",
          default_headers: %{"X-Default" => "def", "X-Call" => "overridden"}
        )

      parent = self()

      assert {:ok, "hello|def|per-call"} =
               SimpleRpcClient.invoke_remote(client, m_echo, "hello",
                 headers: %{"X-Call" => "per-call"},
                 on_headers: fn hdrs -> send(parent, {:headers, hdrs}) end
               )

      assert_receive {:headers, %Headers{} = resp_hdrs}
      assert Headers.get_first(resp_hdrs, "content-type") == "application/json"

      assert {:error, %RpcError{} = err} = SimpleRpcClient.invoke_remote(client, m_fail, "x")
      assert err.code == :invalid_argument
      assert err.message == "bad input"
      assert RpcError.get_detail(err, :string) == "field_x"

      assert {:error, %RpcError{code: :deadline_exceeded}} =
               SimpleRpcClient.invoke_remote(client, m_echo, "hi",
                 deadline_ms: System.system_time(:millisecond) - 10
               )

      assert :ok == SimpleRpcClient.close(client)
    end

    test "Service enforces max_nesting_depth on colon-separated and JSON object requests" do
      nested_type = {:array, {:array, :int32}}

      m_nested = %Method{
        name: "EchoNested",
        number: 2002,
        request: nested_type,
        response: nested_type
      }

      service =
        Service.new(max_nesting_depth: 2)
        |> Service.add_method(m_nested, fn req, _meta -> {:ok, req} end)

      # Colon-separated: depth 2 accepted
      ok_colon = Service.handle_request(service, "EchoNested:2002::[[1,2]]")
      assert ok_colon.status_code == 200
      assert ok_colon.data == "[[1,2]]"

      # Colon-separated: depth 3 rejected with 400
      deep_colon = Service.handle_request(service, "EchoNested:2002::[[[1]]]")
      assert deep_colon.status_code == 400
      assert deep_colon.data =~ "Maximum JSON nesting depth"

      # JSON object format: request depth 2 accepted
      ok_json =
        Service.handle_request(service, ~s({"method":"EchoNested","request":[[1,2]]}))

      assert ok_json.status_code == 200

      # JSON object format: request depth 3 rejected with 400
      deep_json =
        Service.handle_request(service, ~s({"method":"EchoNested","request":[[[1]]]}))

      assert deep_json.status_code == 400
      assert deep_json.data =~ "Maximum JSON nesting depth"
    end
  end

  defp accept_loop(listen_sock, service) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, sock} ->
        spawn(fn -> handle_http1_conn(sock, service) end)
        accept_loop(listen_sock, service)

      {:error, _} ->
        :ok
    end
  end

  defp handle_http1_conn(sock, service) do
    :inet.setopts(sock, packet: :http_bin)

    with {:ok, {:http_request, _method, _uri, _ver}} <- :gen_tcp.recv(sock, 0, 5_000),
         {:ok, headers} <- recv_http_headers(sock, %{}) do
      :inet.setopts(sock, packet: :raw)
      len = headers |> Map.get("content-length", "0") |> String.to_integer()
      body = if len > 0, do: elem(:gen_tcp.recv(sock, len, 5_000), 1), else: ""
      raw = Service.handle_request(service, body, headers)

      extra_headers =
        Enum.map_join(raw.headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

      resp =
        "HTTP/1.1 #{raw.status_code} OK\r\n" <>
          "content-type: #{raw.content_type}\r\n" <>
          "content-length: #{byte_size(raw.data)}\r\n" <>
          "connection: close\r\n" <>
          extra_headers <>
          "\r\n" <>
          raw.data

      :gen_tcp.send(sock, resp)
    end

    :gen_tcp.close(sock)
  end

  defp recv_http_headers(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, :http_eoh} ->
        {:ok, acc}

      {:ok, {:http_header, _, k, _, v}} ->
        recv_http_headers(sock, Map.put(acc, String.downcase(to_string(k)), to_string(v)))

      other ->
        other
    end
  end
end
