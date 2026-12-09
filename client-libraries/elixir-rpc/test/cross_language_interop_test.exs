defmodule SkirRpc.CrossLanguageInteropTest do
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
    RpcServer,
    ServerCallContext,
    StreamingRpcClient,
    StreamWriter
  }

  @m_echo %Method{name: "Echo", number: 1, request: :string, response: :string}
  @m_fail %Method{name: "Fail", number: 2, request: :string, response: :string}
  @m_count %ResponseStreamingMethod{name: "Count", number: 3, request: :int32, response: :int32}
  @m_sum %RequestStreamingMethod{name: "Sum", number: 4, request: :int32, response: :int32}
  @m_chat %BidiStreamingMethod{name: "Chat", number: 5, request: :string, response: :string}
  @m_mid_err %ResponseStreamingMethod{
    name: "MidErr",
    number: 6,
    request: :string,
    response: :string
  }
  @m_infinite %ResponseStreamingMethod{
    name: "Infinite",
    number: 7,
    request: :string,
    response: :int32
  }

  defp ts_paths do
    root = Path.expand("../../..", __DIR__)
    ts_rpc = Path.join(root, "client-libraries/typescript-rpc/dist/esm/index.js")
    ts_client = Path.join(root, "client-libraries/typescript/dist/esm/skir-client.js")
    {ts_rpc, ts_client}
  end

  test "Direction 1: Elixir StreamingRpcClient & SimpleRpcClient -> TypeScript RpcServer" do
    {ts_rpc, ts_client} = ts_paths()
    assert File.exists?(ts_rpc), "TypeScript skir-rpc must be built at #{ts_rpc}"

    script = """
    import { RpcServer, RpcError } from #{inspect("file://" <> ts_rpc)};
    import { primitiveSerializer } from #{inspect("file://" <> ts_client)};

    const strSer = primitiveSerializer("string");
    const intSer = primitiveSerializer("int32");

    const Echo = { name: "Echo", number: 1, requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: false };
    const Fail = { name: "Fail", number: 2, requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: false };
    const Count = { name: "Count", number: 3, requestSerializer: intSer, responseSerializer: intSer, requestStream: false, responseStream: true };
    const Sum = { name: "Sum", number: 4, requestSerializer: intSer, responseSerializer: intSer, requestStream: true, responseStream: false };
    const Chat = { name: "Chat", number: 5, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true };
    const MidErr = { name: "MidErr", number: 6, requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: true };
    const Infinite = { name: "Infinite", number: 7, requestSerializer: strSer, responseSerializer: intSer, requestStream: false, responseStream: true };

    const server = new RpcServer({
      basePath: "/interop",
      responseCompression: "gzip",
      minCompressionBytes: 32,
    });

    server.addMethod(Echo, async (req, ctx) => {
      ctx.responseHeaders.set("x-from-ts", "yes");
      ctx.responseTrailers.append("x-ts-trailer", "a");
      ctx.responseTrailers.append("x-ts-trailer", "b");
      const caller = ctx.requestHeaders.get("x-caller") ?? "none";
      return `${req}|ts|${caller}`;
    });

    server.addMethod(Fail, async (req, ctx) => {
      ctx.responseTrailers.set("x-err-origin", "ts");
      throw new RpcError("permission_denied", `denied:${req}`)
        .withDetail(strSer, "ts-detail-str")
        .withDetail(intSer, 777);
    });

    server.addMethod(Count, async function* (n, ctx) {
      ctx.flushResponseHeaders();
      for (let i = 1; i <= n; i++) {
        yield i;
      }
    });

    server.addMethod(Sum, async (reqs) => {
      let total = 0;
      for await (const n of reqs) {
        total += n;
      }
      return total;
    });

    server.addMethod(Chat, async function* (reqs) {
      for await (const msg of reqs) {
        yield `ts-echo:${msg}`;
      }
    });

    server.addMethod(MidErr, async function* () {
      yield "one";
      yield "two";
      throw new RpcError("aborted", "ts-mid-err").withDetail(strSer, "mid-info");
    });

    server.addMethod(Infinite, async function* (_req, ctx) {
      ctx.flushResponseHeaders();
      let i = 1;
      while (!ctx.signal.aborted) {
        yield i++;
        await new Promise((r) => setTimeout(r, 10));
      }
    });

    const addr = await server.listen({ port: 0, host: "127.0.0.1" });
    process.stdout.write(`READY ${addr.url}\\n`);

    process.stdin.resume();
    process.stdin.on("end", async () => {
      await server.shutdown({ gracePeriodMs: 500 });
      process.exit(0);
    });
    """

    tmp_script =
      Path.join(System.tmp_dir!(), "skir_ts_server_#{System.unique_integer([:positive])}.mjs")

    File.write!(tmp_script, script)
    on_exit(fn -> File.rm(tmp_script) end)

    node = System.find_executable("node")
    assert node, "node executable must be available for cross-language interop tests"

    port =
      Port.open({:spawn_executable, node}, [
        :binary,
        :exit_status,
        {:args, [tmp_script]},
        {:line, 4096}
      ])

    on_exit(fn ->
      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end)

    url =
      receive do
        {^port, {:data, {:eol, "READY " <> u}}} -> String.trim(u)
      after
        10_000 -> flunk("Timed out waiting for TypeScript RpcServer to start")
      end

    client =
      StreamingRpcClient.new!(url,
        default_headers: %{"x-caller" => "elixir-client"},
        request_compression: "gzip",
        min_compression_bytes: 32
      )

    on_exit(fn -> StreamingRpcClient.close(client) end)

    # 1. Unary + gzip + headers + trailers
    parent = self()
    big = String.duplicate("interop-elixir-to-ts-", 10)

    assert {:ok, resp} =
             StreamingRpcClient.invoke_remote(client, @m_echo, big,
               on_headers: fn h -> send(parent, {:ts_hdrs, h}) end,
               on_trailers: fn t -> send(parent, {:ts_trailers, t}) end
             )

    assert resp == "#{big}|ts|elixir-client"
    assert_receive {:ts_hdrs, ts_hdrs}
    assert Headers.get_first(ts_hdrs, "x-from-ts") == "yes"
    assert Headers.get_first(ts_hdrs, "skir-encoding") == "gzip"
    assert_receive {:ts_trailers, ts_trailers}
    assert Headers.get(ts_trailers, "x-ts-trailer") == "a, b"

    # 2. Typed RpcError details cross-language
    assert {:error, %RpcError{} = err} =
             StreamingRpcClient.invoke_remote(client, @m_fail, "alice")

    assert err.code == :permission_denied
    assert err.message == "denied:alice"
    assert RpcError.get_detail(err, :string) == "ts-detail-str"
    assert RpcError.get_detail(err, :int32) == 777
    assert Headers.get_first(err.trailers, "x-err-origin") == "ts"

    # 3. Response-streaming
    {:ok, count_stream} = StreamingRpcClient.invoke_remote(client, @m_count, 5)
    assert Enum.to_list(count_stream) == [1, 2, 3, 4, 5]

    # 4. Request-streaming
    assert {:ok, 15} = StreamingRpcClient.invoke_remote(client, @m_sum, [1, 2, 3, 4, 5])

    # 5. Full-duplex bidi-streaming
    {:ok, duplex} = StreamingRpcClient.open_stream(client, @m_chat)
    assert :ok == BidiDuplexCall.write(duplex, "hello")
    assert {:ok, "ts-echo:hello"} = BidiDuplexCall.recv(duplex)
    assert :ok == BidiDuplexCall.write(duplex, "world")
    assert {:ok, "ts-echo:world"} = BidiDuplexCall.recv(duplex)
    assert :ok == BidiDuplexCall.end_stream(duplex)
    assert :eof == BidiDuplexCall.recv(duplex)

    # 6. Mid-stream 0x02 error
    {:ok, mid_stream} = StreamingRpcClient.invoke_remote(client, @m_mid_err, "go")

    caught =
      try do
        Enum.to_list(mid_stream)
        nil
      rescue
        e in RpcError -> e
      end

    assert %RpcError{code: :aborted, message: "ts-mid-err"} = caught
    assert RpcError.get_detail(caught, :string) == "mid-info"

    # 7. Early cancellation on infinite stream
    {:ok, inf_stream} = StreamingRpcClient.invoke_remote(client, @m_infinite, "go")
    assert Enum.take(inf_stream, 2) == [1, 2]

    # 8. Built-in health Check
    assert {:ok, "SERVING"} = StreamingRpcClient.check_health(client, "")

    # 9. SimpleRpcClient (HTTP/1.1 POST) -> TypeScript RpcServer
    simple = SimpleRpcClient.new!(url, default_headers: %{"x-caller" => "simple-ex"})
    assert {:ok, "hi|ts|simple-ex"} = SimpleRpcClient.invoke_remote(simple, @m_echo, "hi")
  end

  test "Direction 2: TypeScript StreamingRpcClient, WebStreamingRpcClient & SimpleRpcClient -> Elixir RpcServer" do
    {ts_rpc, ts_client} = ts_paths()
    assert File.exists?(ts_rpc), "TypeScript skir-rpc must be built at #{ts_rpc}"

    server =
      RpcServer.new(
        base_path: "/interop",
        response_compression: "gzip",
        min_compression_bytes: 32
      )
      |> RpcServer.add_method(@m_echo, fn req, ctx ->
        ServerCallContext.set_response_header(ctx, "x-from-elixir", "yes")
        ServerCallContext.append_response_trailer(ctx, "x-ex-trailer", "x")
        ServerCallContext.append_response_trailer(ctx, "x-ex-trailer", "y")
        caller = Headers.get_first(ctx.request_headers, "x-caller") || "none"
        {:ok, "#{req}|ex|#{caller}"}
      end)
      |> RpcServer.add_method(@m_fail, fn req, ctx ->
        ServerCallContext.set_response_trailer(ctx, "x-err-origin", "elixir")

        err =
          RpcError.new(:not_found, "missing:#{req}")
          |> RpcError.with_detail(:string, "ex-detail-str")
          |> RpcError.with_detail(:int32, 999)

        {:error, err}
      end)
      |> RpcServer.add_method(@m_count, fn n, ctx ->
        ServerCallContext.flush_response_headers(ctx)
        1..n
      end)
      |> RpcServer.add_method(@m_sum, fn req_stream, _ctx ->
        {:ok, Enum.sum(req_stream)}
      end)
      |> RpcServer.add_method(@m_chat, fn req_stream, _ctx ->
        Stream.map(req_stream, fn msg -> "ex-echo:" <> msg end)
      end)
      |> RpcServer.add_method(
        @m_mid_err,
        RpcServer.using_stream_writer(fn _req, writer, _ctx ->
          StreamWriter.write(writer, "one")
          StreamWriter.write(writer, "two")

          raise RpcError.new(:aborted, "ex-mid-err")
                |> RpcError.with_detail(:string, "ex-mid-info")
        end)
      )
      |> RpcServer.add_method(
        @m_infinite,
        RpcServer.using_stream_writer(fn _req, writer, ctx ->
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

    client_script = """
    import assert from "node:assert/strict";
    import { StreamingRpcClient, WebStreamingRpcClient, SimpleRpcClient, RpcError } from #{inspect("file://" <> ts_rpc)};
    import { primitiveSerializer } from #{inspect("file://" <> ts_client)};

    const url = #{inspect(addr.url)};
    const strSer = primitiveSerializer("string");
    const intSer = primitiveSerializer("int32");

    const Echo = { name: "Echo", number: 1, requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: false };
    const Fail = { name: "Fail", number: 2, requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: false };
    const Count = { name: "Count", number: 3, requestSerializer: intSer, responseSerializer: intSer, requestStream: false, responseStream: true };
    const Sum = { name: "Sum", number: 4, requestSerializer: intSer, responseSerializer: intSer, requestStream: true, responseStream: false };
    const Chat = { name: "Chat", number: 5, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true };
    const MidErr = { name: "MidErr", number: 6, requestSerializer: strSer, responseSerializer: strSer, requestStream: false, responseStream: true };
    const Infinite = { name: "Infinite", number: 7, requestSerializer: strSer, responseSerializer: intSer, requestStream: false, responseStream: true };

    const client = new StreamingRpcClient(url, {
      headers: { "x-caller": "ts-streaming" },
      requestCompression: "gzip",
      minCompressionBytes: 32,
    });

    // 1. Unary + gzip + headers + trailers
    let gotHeaders, gotTrailers;
    const big = "interop-ts-to-elixir-".repeat(10);
    const echoRes = await client.invokeRemote(Echo, big, {
      onHeaders: (h) => { gotHeaders = h; },
      onTrailers: (t) => { gotTrailers = t; },
    });
    assert.equal(echoRes, `${big}|ex|ts-streaming`);
    assert.equal(gotHeaders.get("x-from-elixir"), "yes");
    assert.equal(gotTrailers.get("x-ex-trailer"), "x, y");

    // 2. Typed RpcError details cross-language
    let caughtErr, errTrailers;
    try {
      await client.invokeRemote(Fail, "bob", {
        onTrailers: (t) => { errTrailers = t; },
      });
    } catch (e) {
      caughtErr = e;
    }
    assert.ok(caughtErr instanceof RpcError);
    assert.equal(caughtErr.code, "not_found");
    assert.equal(caughtErr.message, "missing:bob");
    assert.equal(caughtErr.getDetail(strSer), "ex-detail-str");
    assert.equal(caughtErr.getDetail(intSer), 999);
    assert.equal(errTrailers.get("x-err-origin"), "elixir");

    // 3. Response-streaming
    const countItems = [];
    for await (const item of client.invokeRemote(Count, 4)) {
      countItems.push(item);
    }
    assert.deepEqual(countItems, [1, 2, 3, 4]);

    // 4. Request-streaming
    async function* genNums() { yield 10; yield 20; yield 30; }
    const sumRes = await client.invokeRemote(Sum, genNums());
    assert.equal(sumRes, 60);

    // 5. Full-duplex bidi-streaming
    const duplex = client.openStream(Chat);
    await duplex.write("alpha");
    await duplex.write("beta");
    await duplex.end();
    const chatOut = [];
    for await (const msg of duplex) {
      chatOut.push(msg);
    }
    assert.deepEqual(chatOut, ["ex-echo:alpha", "ex-echo:beta"]);

    // 6. Mid-stream 0x02 error
    const midItems = [];
    let midErr;
    try {
      for await (const item of client.invokeRemote(MidErr, "go")) {
        midItems.push(item);
      }
    } catch (e) {
      midErr = e;
    }
    assert.deepEqual(midItems, ["one", "two"]);
    assert.ok(midErr instanceof RpcError);
    assert.equal(midErr.code, "aborted");
    assert.equal(midErr.getDetail(strSer), "ex-mid-info");

    // 7. Early cancellation on infinite stream
    const infItems = [];
    for await (const item of client.invokeRemote(Infinite, "go")) {
      infItems.push(item);
      if (infItems.length === 2) break;
    }
    assert.deepEqual(infItems, [1, 2]);

    // 8. Built-in health check
    const health = await client.checkHealth("");
    assert.equal(health, "SERVING");

    await client.close();

    // 9. WebStreamingRpcClient (HTTP/1.1 chunked application/skir) -> Elixir RpcServer
    const webClient = new WebStreamingRpcClient(url, { headers: { "x-caller": "ts-web" } });
    assert.equal(await webClient.invokeRemote(Echo, "web-hi"), "web-hi|ex|ts-web");
    const webCount = [];
    for await (const item of webClient.invokeRemote(Count, 3)) {
      webCount.push(item);
    }
    assert.deepEqual(webCount, [1, 2, 3]);

    // 10. SimpleRpcClient (HTTP/1.1 POST & GET) -> Elixir RpcServer
    const simpleClient = new SimpleRpcClient(url, { headers: { "x-caller": "ts-simple" } });
    assert.equal(await simpleClient.invokeRemote(Echo, "post-hi"), "post-hi|ex|ts-simple");
    assert.equal(await simpleClient.invokeRemote(Echo, "get-hi", { httpMethod: "GET" }), "get-hi|ex|ts-simple");

    // 11. ?list, ?studio, /healthz
    const listResp = await fetch(`${url}?list`);
    assert.equal(listResp.status, 200);
    const listJson = await listResp.json();
    assert.equal(listJson.methods.length, 7);

    const healthzResp = await fetch(`${url}/healthz`);
    assert.equal(healthzResp.status, 200);
    assert.equal(await healthzResp.text(), "SERVING");

    console.log("ALL_TS_TO_ELIXIR_INTEROP_PASSED");
    """

    tmp_script =
      Path.join(System.tmp_dir!(), "skir_ts_client_#{System.unique_integer([:positive])}.mjs")

    File.write!(tmp_script, client_script)
    on_exit(fn -> File.rm(tmp_script) end)

    node = System.find_executable("node")
    assert node, "node executable must be available for cross-language interop tests"

    {output, status} = System.cmd(node, [tmp_script], stderr_to_stdout: true)
    assert status == 0, "TypeScript client interop failed (exit #{status}):\n#{output}"
    assert String.contains?(output, "ALL_TS_TO_ELIXIR_INTEROP_PASSED")
  end
end
