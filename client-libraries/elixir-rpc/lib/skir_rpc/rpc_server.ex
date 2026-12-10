defmodule SkirRpc.RpcServer do
  @moduledoc """
  Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server.

  `SkirRpc.RpcServer` is an unconditional wire superset of `Skir.RPC.Service`:
  - **Single-port HTTP/2 & HTTP/1.1 demultiplexing:**
    - With `:tls`, configures ALPN `["h2", "http/1.1"]` (plus optional mutual TLS via `require_client_cert: true`).
    - In cleartext mode, peeks the first 4 bytes of each TCP connection (`"PRI "` -> HTTP/2 `h2c` prior knowledge; otherwise HTTP/1.1).
  - **All 4 RPC modes:** Unary (`Skir.Method`), response-streaming (`Skir.ResponseStreamingMethod`),
    request-streaming (`Skir.RequestStreamingMethod`), and bidirectional streaming (`Skir.BidiStreamingMethod`).
  - **HTTP/1.1 compatibility:** Supports `Skir.SimpleRpcClient`, `Skir.RPC.ServiceClient`,
    browser `WebStreamingRpcClient` (chunked `application/skir`), `GET` query-string RPCs,
    `?list`, `?studio`, `GET /healthz`, and `OPTIONS` CORS preflight.
  - **Built-in health checking:** Pre-registers `skir.health.Check` (`-1`), `skir.health.Watch` (`-2`),
    and `GET {base_path}/healthz?service=...` when `enable_health_service: true` (default).
  - **Graceful `GOAWAY` shutdown:** `shutdown/2` stops accepting new connections, flips `""` health
    to `"NOT_SERVING"`, sends HTTP/2 `GOAWAY(NO_ERROR)`, and waits up to `:grace_period_ms` for
    in-flight RPCs to complete.

  ## Push-Writer Alternative (`using_stream_writer/1`)

  Response-streaming and bidirectional handlers can return any Elixir `Enumerable` (such as a `Stream`
  or list), OR wrap an imperative callback with `using_stream_writer/1`:

      server =
        SkirRpc.RpcServer.new()
        |> SkirRpc.RpcServer.add_method(
          WatchEvents,
          SkirRpc.RpcServer.using_stream_writer(fn req, writer, ctx ->
            SkirRpc.ServerCallContext.flush_response_headers(ctx)
            SkirRpc.StreamWriter.write(writer, first_event(req))
            SkirRpc.StreamWriter.write(writer, second_event(req))
          end)
        )
  """

  use GenServer

  alias Skir.{
    AnyMethod,
    BidiStreamingMethod,
    Headers,
    JsonWriter,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError,
    RpcErrorCode
  }

  alias Skir.RPC.{Service, ServiceError, TypeDescriptor}

  alias SkirRpc.{
    Compression,
    Framing,
    Health,
    HTTP2,
    HTTP2Connection,
    ServerCallContext,
    ServerErrorInfo,
    ServerInterceptCall,
    StreamWriter,
    Timeout
  }

  @default_studio_url "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js"

  defstruct base_path: "",
            auth_extractor: nil,
            interceptors: [],
            response_compression: "identity",
            min_compression_bytes: 256,
            codecs: %{},
            keep_unrecognized_values: false,
            max_nesting_depth: 128,
            max_receive_message_bytes: 4_194_304,
            max_send_message_bytes: 4_194_304,
            max_concurrent_streams: 256,
            max_rapid_resets: nil,
            rapid_reset_window_ms: 10_000,
            header_read_timeout_ms: 30_000,
            idle_timeout_ms: 60_000,
            max_header_bytes: 65_536,
            enable_cors: true,
            enable_health_service: true,
            tls: nil,
            studio_app_js_url: @default_studio_url,
            expose_schema: true,
            can_send_unknown_error_message: nil,
            error_logger: nil,
            methods: %{},
            # Runtime fields when listening:
            server_pid: nil

  @type t :: %__MODULE__{}

  @type address :: %{
          host: String.t(),
          port: pos_integer(),
          url: String.t(),
          scheme: String.t()
        }

  @doc """
  Creates a new `SkirRpc.RpcServer` configuration struct.

  ## Options
  - `:base_path` — URL path prefix (e.g. `"/myapi"`). Defaults to `""`.
  - `:auth_extractor` — optional function `(Headers.t() -> {:ok, auth} | auth | {:error, RpcError.t()})`
    or `(Headers.t(), peer_cert -> ...)`. Raising `Skir.RpcError` rejects the call immediately.
  - `:interceptors` — list of server interceptors `fn call, next -> ... end`.
  - `:response_compression` — preferred outbound compression codec (`"identity"`, `"gzip"`, `"deflate"`, or custom). Defaults to `"identity"`.
  - `:min_compression_bytes` — minimum uncompressed payload size before compressing (default `256`).
  - `:codecs` — list or map of custom `%SkirRpc.CompressionCodec{}` codecs.
  - `:keep_unrecognized_values` — whether to keep unrecognized fields when deserializing requests. Defaults to `false`.

    **WARNING:** Only enable this for data from trusted sources. Malicious actors could inject
    fields with IDs not yet defined in your schema. If you preserve this data and later define
    those IDs in a future schema version, the injected data could be deserialized as valid fields,
    leading to security vulnerabilities or data corruption.
  - `:max_nesting_depth` — Maximum allowed container nesting depth when deserializing incoming
    request payloads (both Skir binary and JSON). Setting a non-negative limit protects the server
    from denial-of-service attacks caused by maliciously crafted, deeply nested payloads. Requests
    exceeding this limit are rejected with `:invalid_argument` (framed) or HTTP 400 (HTTP/1.1 unary)
    before recursive parsing occurs. Negative values disable the check. Defaults to `128`.
  - `:max_receive_message_bytes` — maximum inbound message size (default `4_194_304`).
  - `:max_send_message_bytes` — maximum outbound message size (default `4_194_304`).
  - `:max_concurrent_streams` — HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` limit per connection (default `256`).
  - `:max_rapid_resets` — maximum client `RST_STREAM` frames allowed per `rapid_reset_window_ms` before sending `GOAWAY(ENHANCE_YOUR_CALM)` and closing (default `max(max_concurrent_streams * 2, 100)`).
  - `:rapid_reset_window_ms` — window duration in milliseconds for rapid-reset tracking (default `10_000`).
  - `:header_read_timeout_ms` — timeout in milliseconds for reading the HTTP/1.1 request head or HTTP/2 connection preface (default `30_000`).
  - `:idle_timeout_ms` — timeout in milliseconds before closing an idle HTTP/2 connection with no active streams (default `60_000`).
  - `:max_header_bytes` — maximum HTTP/1.1 request header block size in bytes before returning HTTP 431 (default `65_536`).
  - `:enable_cors` — enable CORS headers and `OPTIONS` preflight (default `true`).
  - `:enable_health_service` — enable built-in health `Check`, `Watch`, and `/healthz` (default `true`).
  - `:tls` — optional TLS/mTLS map/keyword (`:certfile`, `:keyfile`, `:cert`, `:key`, `:cacertfile`, `:cacerts`, `:require_client_cert`).
  - `:studio_app_js_url` — Skir Studio JS bundle URL. Only used when `:expose_schema` is `true` (the default).
  - `:expose_schema` — Whether to expose the service's method signatures and schema via the `?list`
    reflection endpoint and the `?studio` (or empty query) Skir Studio web UI. Set to `false` in
    production if you do not want clients to inspect your service's schema or access Skir Studio.
    When `false`, requests to `?list`, `?studio`, or an empty query return HTTP 404. Defaults to `true`.
  - `:can_send_unknown_error_message` — boolean or predicate `(ServerErrorInfo.t() -> boolean())` (default `false`).
  - `:error_logger` — callback `(ServerErrorInfo.t() -> term())`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) when is_list(opts) do
    codecs = Compression.build_registry(Keyword.get(opts, :codecs, []))
    base_path = normalize_base_path(Keyword.get(opts, :base_path, ""))
    response_compression = Keyword.get(opts, :response_compression, "identity")

    can_send =
      case Keyword.get(opts, :can_send_unknown_error_message, false) do
        bool when is_boolean(bool) -> fn _ -> bool end
        fun when is_function(fun, 1) -> fun
        other -> raise ArgumentError, "invalid can_send_unknown_error_message: #{inspect(other)}"
      end

    %__MODULE__{
      base_path: base_path,
      auth_extractor: Keyword.get(opts, :auth_extractor),
      interceptors: Keyword.get(opts, :interceptors, []),
      response_compression: response_compression,
      min_compression_bytes: Keyword.get(opts, :min_compression_bytes, 256),
      codecs: codecs,
      keep_unrecognized_values: Keyword.get(opts, :keep_unrecognized_values, false),
      max_nesting_depth: Keyword.get(opts, :max_nesting_depth, 128),
      max_receive_message_bytes: Keyword.get(opts, :max_receive_message_bytes, 4_194_304),
      max_send_message_bytes: Keyword.get(opts, :max_send_message_bytes, 4_194_304),
      max_concurrent_streams: Keyword.get(opts, :max_concurrent_streams, 256),
      max_rapid_resets: Keyword.get(opts, :max_rapid_resets),
      rapid_reset_window_ms: Keyword.get(opts, :rapid_reset_window_ms, 10_000),
      header_read_timeout_ms: Keyword.get(opts, :header_read_timeout_ms, 30_000),
      idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, 60_000),
      max_header_bytes: Keyword.get(opts, :max_header_bytes, 65_536),
      enable_cors: Keyword.get(opts, :enable_cors, true),
      enable_health_service: Keyword.get(opts, :enable_health_service, true),
      tls: Keyword.get(opts, :tls),
      studio_app_js_url: Keyword.get(opts, :studio_app_js_url, @default_studio_url),
      expose_schema: Keyword.get(opts, :expose_schema, true),
      can_send_unknown_error_message: can_send,
      error_logger: Keyword.get(opts, :error_logger, fn _ -> :ok end)
    }
  end

  @doc """
  Wraps an imperative push-based streaming handler `fn req_or_reqs, writer, ctx -> ... end`
  so it can be passed directly to `add_method/3` for `Skir.ResponseStreamingMethod` or
  `Skir.BidiStreamingMethod`.
  """
  @spec using_stream_writer((term(), StreamWriter.t(), ServerCallContext.t() -> term())) ::
          {:__skir_stream_writer__, (term(), StreamWriter.t(), ServerCallContext.t() -> term())}
  def using_stream_writer(fun) when is_function(fun, 3) do
    {:__skir_stream_writer__, fun}
  end

  @doc """
  Registers a handler for any of the 4 SkirRPC method descriptor structs:
  - `%Skir.Method{}`: `fn req, ctx -> response | {:ok, response} | {:error, RpcError.t()} end`
  - `%Skir.ResponseStreamingMethod{}`: `fn req, ctx -> enumerable end` or `using_stream_writer(...)`
  - `%Skir.RequestStreamingMethod{}`: `fn req_stream, ctx -> response | {:ok, response} | {:error, RpcError.t()} end`
  - `%Skir.BidiStreamingMethod{}`: `fn req_stream, ctx -> enumerable end` or `using_stream_writer(...)`
  """
  @spec add_method(t(), AnyMethod.t(), function() | {:__skir_stream_writer__, function()}) :: t()
  def add_method(%__MODULE__{} = server, method, handler) do
    unless AnyMethod.method?(method) do
      raise ArgumentError, "expected a SkirRPC method descriptor, got: #{inspect(method)}"
    end

    case method do
      %Method{} ->
        unless is_function(handler, 2) do
          raise ArgumentError, "unary method handler must be a 2-arity function"
        end

      %RequestStreamingMethod{} ->
        unless is_function(handler, 2) do
          raise ArgumentError, "request-streaming method handler must be a 2-arity function"
        end

      %ResponseStreamingMethod{} ->
        unless is_function(handler, 2) or
                 match?({:__skir_stream_writer__, f} when is_function(f, 3), handler) do
          raise ArgumentError,
                "response-streaming method handler must be a 2-arity function or using_stream_writer/1"
        end

      %BidiStreamingMethod{} ->
        unless is_function(handler, 2) or
                 match?({:__skir_stream_writer__, f} when is_function(f, 3), handler) do
          raise ArgumentError,
                "bidi-streaming method handler must be a 2-arity function or using_stream_writer/1"
        end
    end

    if Map.has_key?(server.methods, method.number) do
      raise ArgumentError, "duplicate SkirRPC method number: #{method.number}"
    end

    %{
      server
      | methods: Map.put(server.methods, method.number, %{method: method, handler: handler})
    }
  end

  @doc """
  Starts listening on `host` (default `"127.0.0.1"`) and `port` (default `0`, ephemeral port).
  Returns `{:ok, updated_server, address}` where `address` contains `:host`, `:port`, `:scheme`, and `:url`.
  """
  @spec listen(t(), keyword()) :: {:ok, t(), address()} | {:error, term()}
  def listen(%__MODULE__{} = server, opts \\ []) when is_list(opts) do
    host = Keyword.get(opts, :host, "127.0.0.1")
    port = Keyword.get(opts, :port, 0)

    case GenServer.start(__MODULE__, {server, host, port}) do
      {:ok, pid} ->
        address = GenServer.call(pid, :address, 5_000)
        {:ok, %{server | server_pid: pid}, address}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Updates the serving status of `service_name` (`\"\"` for overall server health) and notifies active `Watch` streams."
  @spec set_health_status(t(), String.t(), String.t()) :: :ok
  def set_health_status(%__MODULE__{server_pid: pid}, service_name, status)
      when is_pid(pid) and is_binary(service_name) and is_binary(status) do
    GenServer.call(pid, {:set_health_status, service_name, status}, 5_000)
  end

  @doc """
  Gracefully shuts down the server: stops accepting new connections, sets `""` health
  to `"NOT_SERVING"`, sends HTTP/2 `GOAWAY(NO_ERROR)` on all active sessions, waits up to
  `:grace_period_ms` (default `5_000`) for in-flight RPCs to complete, and closes remaining sockets.
  """
  @spec shutdown(t(), keyword()) :: :ok
  def shutdown(server, opts \\ [])
  def shutdown(%__MODULE__{server_pid: nil}, _opts), do: :ok

  def shutdown(%__MODULE__{server_pid: pid}, opts) when is_pid(pid) do
    grace_ms = Keyword.get(opts, :grace_period_ms, 5_000)

    if Process.alive?(pid) do
      GenServer.call(pid, {:shutdown, grace_ms}, grace_ms + 5_000)
    else
      :ok
    end
  catch
    :exit, _ -> :ok
  end

  # --- GenServer Implementation ---

  @impl GenServer
  def init({config, host, port}) do
    {:ok, _} = Application.ensure_all_started(:ssl)
    {:ok, ip} = parse_host(host)

    {transport, listen_result} =
      if config.tls do
        ssl_opts = build_server_ssl_opts(config.tls, ip)
        {:ssl, :ssl.listen(port, ssl_opts)}
      else
        tcp_opts = [
          :binary,
          {:ip, ip},
          packet: :raw,
          active: false,
          reuseaddr: true,
          nodelay: true
        ]

        {:gen_tcp, :gen_tcp.listen(port, tcp_opts)}
      end

    case listen_result do
      {:ok, listen_socket} ->
        {:ok, actual_port} = socket_port(transport, listen_socket)
        scheme = if transport == :ssl, do: "https", else: "http"
        display_host = if String.contains?(host, ":"), do: "[#{host}]", else: host
        url = "#{scheme}://#{display_host}:#{actual_port}#{config.base_path}"

        address = %{host: host, port: actual_port, scheme: scheme, url: url}

        health_table = %{"" => Health.serving()}

        state = %{
          config: config,
          transport: transport,
          listen_socket: listen_socket,
          address: address,
          health: health_table,
          health_watchers: %{},
          h2_conns: MapSet.new(),
          in_flight: MapSet.new(),
          shutting_down: false,
          shutdown_waiters: []
        }

        parent = self()
        acceptor = spawn_link(fn -> accept_loop(parent, transport, listen_socket) end)
        {:ok, Map.put(state, :acceptor, acceptor)}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call(:address, _from, state) do
    {:reply, state.address, state}
  end

  def handle_call({:set_health_status, service_name, status}, _from, state) do
    old = Map.get(state.health, service_name)
    state = %{state | health: Map.put(state.health, service_name, status)}

    if old != status do
      watchers = Map.get(state.health_watchers, service_name, [])
      Enum.each(watchers, fn pid -> send(pid, {:health_update, service_name, status}) end)
    end

    {:reply, :ok, state}
  end

  def handle_call({:get_health_status, service_name}, _from, state) do
    {:reply, Map.fetch(state.health, service_name), state}
  end

  def handle_call({:watch_health, service_name, watcher_pid}, _from, state) do
    Process.monitor(watcher_pid)
    current = Map.get(state.health, service_name, Health.service_unknown())

    watchers =
      Map.update(state.health_watchers, service_name, [watcher_pid], fn list ->
        [watcher_pid | list]
      end)

    {:reply, current, %{state | health_watchers: watchers}}
  end

  def handle_call({:shutdown, grace_ms}, from, state) do
    state = %{state | shutting_down: true}

    # Stop listening
    close_listen_socket(state.transport, state.listen_socket)

    # Set "" health to NOT_SERVING and notify watchers
    state = %{state | health: Map.put(state.health, "", Health.not_serving())}

    state.health_watchers
    |> Map.get("", [])
    |> Enum.each(fn pid -> send(pid, {:health_update, "", Health.not_serving()}) end)

    # Send GOAWAY on all active HTTP/2 connections
    Enum.each(state.h2_conns, fn conn_pid ->
      HTTP2Connection.send_goaway(conn_pid, HTTP2.error_no_error())
    end)

    if MapSet.size(state.in_flight) == 0 do
      Enum.each(state.h2_conns, &HTTP2Connection.close/1)
      {:stop, :normal, :ok, state}
    else
      Process.send_after(self(), :force_shutdown, grace_ms)
      {:noreply, %{state | shutdown_waiters: [from | state.shutdown_waiters]}}
    end
  end

  @impl GenServer
  def handle_cast({:accepted, socket}, %{shutting_down: true} = state) do
    close_client_socket(state.transport, socket)
    {:noreply, state}
  end

  def handle_cast({:accepted, socket}, state) do
    server_pid = self()
    config = state.config
    transport = state.transport

    handler_pid =
      spawn(fn ->
        receive do
          :socket_transferred ->
            handle_accepted_socket(server_pid, config, transport, socket)
        after
          5_000 ->
            close_client_socket(transport, socket)
        end
      end)

    case controlling_process(transport, socket, handler_pid) do
      :ok -> send(handler_pid, :socket_transferred)
      {:error, _} -> close_client_socket(transport, socket)
    end

    {:noreply, state}
  end

  def handle_cast({:register_h2_conn, conn_pid}, state) do
    Process.monitor(conn_pid)
    {:noreply, %{state | h2_conns: MapSet.put(state.h2_conns, conn_pid)}}
  end

  def handle_cast({:call_started, call_pid}, state) do
    Process.monitor(call_pid)
    {:noreply, %{state | in_flight: MapSet.put(state.in_flight, call_pid)}}
  end

  def handle_cast({:call_finished, call_pid}, state) do
    state = %{state | in_flight: MapSet.delete(state.in_flight, call_pid)}
    maybe_finish_shutdown(state)
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    watchers =
      Map.new(state.health_watchers, fn {svc, list} ->
        {svc, List.delete(list, pid)}
      end)

    state = %{
      state
      | h2_conns: MapSet.delete(state.h2_conns, pid),
        in_flight: MapSet.delete(state.in_flight, pid),
        health_watchers: watchers
    }

    maybe_finish_shutdown(state)
  end

  def handle_info(:force_shutdown, state) do
    Enum.each(state.h2_conns, &HTTP2Connection.close/1)
    Enum.each(state.shutdown_waiters, &GenServer.reply(&1, :ok))
    {:stop, :normal, %{state | shutdown_waiters: []}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp maybe_finish_shutdown(%{shutting_down: true} = state) do
    if MapSet.size(state.in_flight) == 0 do
      Enum.each(state.h2_conns, &HTTP2Connection.close/1)
      Enum.each(state.shutdown_waiters, &GenServer.reply(&1, :ok))
      {:stop, :normal, %{state | shutdown_waiters: []}}
    else
      {:noreply, state}
    end
  end

  defp maybe_finish_shutdown(state), do: {:noreply, state}

  # --- Connection Accept & Protocol Demultiplexing ---

  defp accept_loop(server_pid, :gen_tcp, listen_socket) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        :ok = :gen_tcp.controlling_process(socket, server_pid)
        GenServer.cast(server_pid, {:accepted, socket})
        accept_loop(server_pid, :gen_tcp, listen_socket)

      {:error, _} ->
        :ok
    end
  end

  defp accept_loop(server_pid, :ssl, listen_socket) do
    case :ssl.transport_accept(listen_socket) do
      {:ok, socket} ->
        :ok = :ssl.controlling_process(socket, server_pid)
        GenServer.cast(server_pid, {:accepted, socket})
        accept_loop(server_pid, :ssl, listen_socket)

      {:error, _} ->
        :ok
    end
  end

  defp handle_accepted_socket(server_pid, config, :ssl, socket) do
    case :ssl.handshake(socket, config.header_read_timeout_ms) do
      {:ok, ssl_socket} ->
        peer_cert =
          case :ssl.peercert(ssl_socket) do
            {:ok, der} -> der
            _ -> nil
          end

        case :ssl.negotiated_protocol(ssl_socket) do
          {:ok, "h2"} ->
            start_h2_session(server_pid, config, :ssl, ssl_socket, <<>>, peer_cert)

          _ ->
            deadline_ms = System.monotonic_time(:millisecond) + config.header_read_timeout_ms
            handle_http1_loop(server_pid, config, :ssl, ssl_socket, <<>>, peer_cert, deadline_ms)
        end

      {:error, _} ->
        :ssl.close(socket)
    end
  end

  defp handle_accepted_socket(server_pid, config, :gen_tcp, socket) do
    deadline_ms = System.monotonic_time(:millisecond) + config.header_read_timeout_ms

    # Peek first 4 bytes to detect HTTP/2 cleartext prior knowledge ("PRI ")
    case :gen_tcp.recv(socket, 4, config.header_read_timeout_ms) do
      {:ok, "PRI "} ->
        start_h2_session(server_pid, config, :gen_tcp, socket, "PRI ", nil)

      {:ok, first4} ->
        handle_http1_loop(server_pid, config, :gen_tcp, socket, first4, nil, deadline_ms)

      {:error, _} ->
        :gen_tcp.close(socket)
    end
  end

  defp start_h2_session(server_pid, config, transport, socket, initial_buf, peer_cert) do
    on_stream = fn conn_pid, stream_id, raw_headers, end_stream ->
      handler_pid =
        spawn(fn ->
          GenServer.cast(server_pid, {:call_started, self()})

          try do
            handle_h2_stream(
              server_pid,
              config,
              conn_pid,
              stream_id,
              raw_headers,
              end_stream,
              peer_cert
            )
          after
            GenServer.cast(server_pid, {:call_finished, self()})
          end
        end)

      {:ok, handler_pid}
    end

    case HTTP2Connection.start_server(socket, transport,
           initial_buffer: initial_buf,
           on_stream: on_stream,
           max_concurrent_streams: config.max_concurrent_streams,
           max_rapid_resets: config.max_rapid_resets,
           rapid_reset_window_ms: config.rapid_reset_window_ms,
           header_read_timeout_ms: config.header_read_timeout_ms,
           idle_timeout_ms: config.idle_timeout_ms
         ) do
      {:ok, conn_pid} ->
        case controlling_process(transport, socket, conn_pid) do
          :ok ->
            HTTP2Connection.activate(conn_pid)
            GenServer.cast(server_pid, {:register_h2_conn, conn_pid})

          {:error, _} ->
            HTTP2Connection.close(conn_pid)
        end

      {:error, _} ->
        close_client_socket(transport, socket)
    end
  end

  # --- HTTP/2 Stream Dispatch ---

  defp handle_h2_stream(
         server_pid,
         config,
         conn_pid,
         stream_id,
         raw_headers,
         end_stream,
         peer_cert
       ) do
    {pseudo, req_headers} = split_h2_headers(raw_headers)
    http_method = Map.get(pseudo, ":method", "")
    raw_path = Map.get(pseudo, ":path", "/")
    {path, query} = split_path_query(raw_path)
    content_type = Headers.get_first(req_headers, "content-type") || ""

    send_h2_simple = fn status, ct, body, extra_headers ->
      hdrs =
        [{":status", Integer.to_string(status)}, {"content-type", ct}] ++
          cors_headers(config) ++ extra_headers

      if byte_size(body) == 0 do
        HTTP2Connection.send_headers(conn_pid, stream_id, hdrs, true)
      else
        HTTP2Connection.send_headers(conn_pid, stream_id, hdrs, false)
        HTTP2Connection.send_data(conn_pid, stream_id, body, true)
      end
    end

    cond do
      http_method == "OPTIONS" and config.enable_cors ->
        send_h2_simple.(204, "text/plain; charset=utf-8", <<>>, [])

      http_method == "GET" and config.enable_health_service and
          path == healthz_path(config.base_path) ->
        {status, body} = handle_healthz(server_pid, query)
        send_h2_simple.(status, "text/plain; charset=utf-8", body, [])

      http_method == "POST" and
          String.starts_with?(String.downcase(content_type), "application/skir") ->
        handle_framed_rpc(
          server_pid,
          config,
          :h2,
          %{conn_pid: conn_pid, stream_id: stream_id, end_stream: end_stream},
          path,
          req_headers,
          peer_cert
        )

      http_method in ["GET", "POST"] and matches_base_path?(path, config.base_path) ->
        body =
          if http_method == "GET" do
            URI.decode(query)
          else
            case check_content_length(req_headers, config.max_receive_message_bytes) do
              :ok ->
                read_all_h2_body(stream_id, end_stream, config.max_receive_message_bytes)

              {:error, reason} ->
                {:error, reason}
            end
          end

        case body do
          {:error, :too_large} ->
            send_h2_simple.(413, "text/plain; charset=utf-8", "request body too large", [])

          {:error, :invalid_content_length} ->
            send_h2_simple.(400, "text/plain; charset=utf-8", "invalid content-length", [])

          bin when is_binary(bin) ->
            raw = dispatch_simple_unary(server_pid, config, bin, req_headers, peer_cert)
            send_h2_simple.(raw.status_code, raw.content_type, raw.data, raw.headers)
        end

      true ->
        send_h2_simple.(404, "text/plain; charset=utf-8", "not found", [])
    end
  end

  # --- HTTP/1.1 Handler ---

  defp handle_http1_loop(
         server_pid,
         config,
         transport,
         socket,
         initial_buf,
         peer_cert,
         header_deadline_ms
       ) do
    case read_http1_request(
           transport,
           socket,
           initial_buf,
           config.max_receive_message_bytes,
           config.max_header_bytes,
           header_deadline_ms
         ) do
      {:ok, req} ->
        GenServer.cast(server_pid, {:call_started, self()})

        try do
          handle_http1_request(server_pid, config, transport, socket, req, peer_cert)
        after
          GenServer.cast(server_pid, {:call_finished, self()})
        end

        close_client_socket(transport, socket)

      {:error, :too_large} ->
        send_http1_response(
          transport,
          socket,
          413,
          "text/plain; charset=utf-8",
          "request body too large",
          cors_headers(config)
        )

        close_client_socket(transport, socket)

      {:error, :headers_too_large} ->
        send_http1_response(
          transport,
          socket,
          431,
          "text/plain; charset=utf-8",
          "request header fields too large",
          cors_headers(config)
        )

        close_client_socket(transport, socket)

      {:error, reason}
      when reason in [
             :invalid_request_line,
             :invalid_request,
             :invalid_content_length,
             :invalid_chunk
           ] ->
        send_http1_response(
          transport,
          socket,
          400,
          "text/plain; charset=utf-8",
          "bad request",
          cors_headers(config)
        )

        close_client_socket(transport, socket)

      {:error, _} ->
        close_client_socket(transport, socket)
    end
  end

  defp handle_http1_request(server_pid, config, transport, socket, req, peer_cert) do
    {path, query} = split_path_query(req.target)
    content_type = Headers.get_first(req.headers, "content-type") || ""

    cond do
      req.method == "OPTIONS" and config.enable_cors ->
        send_http1_response(
          transport,
          socket,
          204,
          "text/plain; charset=utf-8",
          <<>>,
          cors_headers(config)
        )

      req.method == "GET" and config.enable_health_service and
          path == healthz_path(config.base_path) ->
        {status, body} = handle_healthz(server_pid, query)

        send_http1_response(
          transport,
          socket,
          status,
          "text/plain; charset=utf-8",
          body,
          cors_headers(config)
        )

      req.method == "POST" and
          String.starts_with?(String.downcase(content_type), "application/skir") ->
        handle_framed_rpc(
          server_pid,
          config,
          :http1,
          %{transport: transport, socket: socket, body: req.body},
          path,
          req.headers,
          peer_cert
        )

      req.method in ["GET", "POST"] and matches_base_path?(path, config.base_path) ->
        body = if req.method == "GET", do: URI.decode(query), else: req.body
        raw = dispatch_simple_unary(server_pid, config, body, req.headers, peer_cert)

        send_http1_response(
          transport,
          socket,
          raw.status_code,
          raw.content_type,
          raw.data,
          cors_headers(config) ++ raw.headers
        )

      true ->
        send_http1_response(
          transport,
          socket,
          404,
          "text/plain; charset=utf-8",
          "not found",
          cors_headers(config)
        )
    end
  end

  # --- Framed application/skir RPC Execution (HTTP/2 & HTTP/1.1 Chunked) ---

  defp handle_framed_rpc(server_pid, config, proto, wire, path, req_headers, peer_cert) do
    with {:ok, entry} <- resolve_framed_method(server_pid, config, path),
         {:ok, req_codec} <-
           Compression.fetch_codec(config.codecs, Headers.get_first(req_headers, "skir-encoding")) do
      method = entry.method

      resp_codec =
        Compression.negotiate(
          config.response_compression,
          Headers.get_first(req_headers, "skir-accept-encoding"),
          config.codecs
        )

      deadline_ms =
        case Timeout.parse_ms(Headers.get_first(req_headers, "skir-timeout")) do
          {:ok, ms} -> System.system_time(:millisecond) + ms
          :error -> nil
        end

      # Prepare header flushing function
      flush_fn = fn staged_headers ->
        resp_hdrs = build_framed_response_headers(config, resp_codec, staged_headers)
        send_framed_headers(proto, wire, resp_hdrs)
      end

      ctx =
        ServerCallContext.new(
          method: method,
          request_headers: req_headers,
          peer_cert: peer_cert,
          deadline_epoch_ms: deadline_ms,
          flush_fn: flush_fn
        )

      # Start deadline timer if skir-timeout was provided
      deadline_timer =
        if deadline_ms do
          remaining = max(deadline_ms - System.system_time(:millisecond), 0)
          Process.send_after(self(), :skir_rpc_deadline_exceeded, remaining)
        else
          nil
        end

      # Run auth_extractor
      auth_result = run_auth_extractor(config.auth_extractor, req_headers, peer_cert)

      try do
        case auth_result do
          {:error, %RpcError{} = err} ->
            log_server_error(config, :controlled, err, method, req_headers, nil, nil)
            finish_framed_error(proto, wire, ctx, resp_codec, config, err)

          {:ok, auth} ->
            ctx = %{ctx | auth: auth}

            execute_framed_method(
              server_pid,
              config,
              proto,
              wire,
              entry,
              req_codec,
              resp_codec,
              ctx
            )
        end
      after
        if deadline_timer, do: Process.cancel_timer(deadline_timer)
        ServerCallContext.stop(ctx)
      end
    else
      {:error, %RpcError{} = err} ->
        send_pre_stream_error(proto, wire, config, err)
    end
  end

  defp execute_framed_method(
         server_pid,
         config,
         proto,
         wire,
         %{method: method, handler: handler},
         req_codec,
         resp_codec,
         ctx
       ) do
    # Spawn a lightweight watcher to turn incoming RST_STREAM / deadline into ctx cancellation
    caller = self()

    cancel_check = fn ->
      if ServerCallContext.cancelled?(ctx) do
        reason = ServerCallContext.cancel_reason(ctx)
        code = if reason == :deadline_exceeded, do: :deadline_exceeded, else: :cancelled
        raise RpcError, code: code, message: "RPC #{code}"
      end
    end

    # Check if deadline already expired before starting
    if ctx.deadline_epoch_ms && System.system_time(:millisecond) >= ctx.deadline_epoch_ms do
      ServerCallContext.trigger_cancel(ctx, :deadline_exceeded)

      finish_framed_error(
        proto,
        wire,
        ctx,
        resp_codec,
        config,
        RpcError.new(:deadline_exceeded, "Deadline exceeded")
      )
    else
      do_execute_framed(
        server_pid,
        config,
        proto,
        wire,
        method,
        handler,
        req_codec,
        resp_codec,
        ctx,
        caller,
        cancel_check
      )
    end
  end

  defp do_execute_framed(
         server_pid,
         config,
         proto,
         wire,
         method,
         handler,
         req_codec,
         resp_codec,
         ctx,
         _caller,
         cancel_check
       ) do
    unknown_policy = if config.keep_unrecognized_values, do: :preserve, else: :discard

    try do
      case AnyMethod.cardinality(method) do
        :unary ->
          with {:ok, req_val} <-
                 read_single_framed_request(
                   proto,
                   wire,
                   method,
                   req_codec,
                   config,
                   unknown_policy,
                   ctx
                 ) do
            call = %ServerInterceptCall{method: method, context: ctx, request: req_val}

            result =
              run_interceptors(config.interceptors, call, fn c ->
                normalize_unary_result(handler.(c.request, c.context))
              end)

            cancel_check.()

            case result do
              {:ok, resp_val} ->
                ServerCallContext.flush_response_headers(ctx)
                send_framed_message!(proto, wire, method.response, resp_val, resp_codec, config)
                finish_framed_ok(proto, wire, ctx, resp_codec, config)

              {:error, %RpcError{} = err} ->
                log_server_error(
                  config,
                  :controlled,
                  err,
                  method,
                  ctx.request_headers,
                  ctx.auth,
                  nil
                )

                finish_framed_error(proto, wire, ctx, resp_codec, config, err)
            end
          else
            {:error, %RpcError{} = err} ->
              finish_framed_error(proto, wire, ctx, resp_codec, config, err)
          end

        :response_streaming ->
          with {:ok, req_val} <-
                 read_single_framed_request(
                   proto,
                   wire,
                   method,
                   req_codec,
                   config,
                   unknown_policy,
                   ctx
                 ) do
            # For HTTP/2, monitor incoming RST_STREAM / deadline in a background cancel listener
            # while the streaming handler runs in a task so cancellation works cooperatively!
            run_streaming_response(
              server_pid,
              config,
              proto,
              wire,
              method,
              handler,
              req_val,
              resp_codec,
              ctx
            )
          else
            {:error, %RpcError{} = err} ->
              finish_framed_error(proto, wire, ctx, resp_codec, config, err)
          end

        :request_streaming ->
          req_stream =
            build_inbound_request_stream(
              proto,
              wire,
              method,
              req_codec,
              config,
              unknown_policy,
              ctx
            )

          call = %ServerInterceptCall{method: method, context: ctx, request: req_stream}

          result =
            run_interceptors(config.interceptors, call, fn c ->
              normalize_unary_result(handler.(c.request, c.context))
            end)

          cancel_check.()

          case result do
            {:ok, resp_val} ->
              ServerCallContext.flush_response_headers(ctx)
              send_framed_message!(proto, wire, method.response, resp_val, resp_codec, config)
              finish_framed_ok(proto, wire, ctx, resp_codec, config)

            {:error, %RpcError{} = err} ->
              log_server_error(
                config,
                :controlled,
                err,
                method,
                ctx.request_headers,
                ctx.auth,
                nil
              )

              finish_framed_error(proto, wire, ctx, resp_codec, config, err)
          end

        :bidi_streaming ->
          req_stream =
            build_inbound_request_stream(
              proto,
              wire,
              method,
              req_codec,
              config,
              unknown_policy,
              ctx
            )

          run_streaming_response(
            server_pid,
            config,
            proto,
            wire,
            method,
            handler,
            req_stream,
            resp_codec,
            ctx
          )
      end
    rescue
      err in RpcError ->
        log_server_error(config, :controlled, err, method, ctx.request_headers, ctx.auth, nil)
        finish_framed_error(proto, wire, ctx, resp_codec, config, err)

      err in ServiceError ->
        rpc_err = RpcError.new(RpcErrorCode.from_http_status(err.status_code), err.message)
        log_server_error(config, :controlled, rpc_err, method, ctx.request_headers, ctx.auth, nil)
        finish_framed_error(proto, wire, ctx, resp_codec, config, rpc_err)

      err ->
        msg = Exception.message(err)

        info =
          log_server_error(
            config,
            :unknown,
            err,
            method,
            ctx.request_headers,
            ctx.auth,
            __STACKTRACE__
          )

        exposed = safe_can_expose?(config, info)
        client_msg = if exposed, do: "server error: " <> msg, else: "Internal server error"

        finish_framed_error(
          proto,
          wire,
          ctx,
          resp_codec,
          config,
          RpcError.new(:internal, client_msg)
        )
    end
  end

  defp run_streaming_response(
         _server_pid,
         config,
         proto,
         wire,
         method,
         handler,
         req_or_stream,
         resp_codec,
         ctx
       ) do
    # Watch for RST_STREAM / deadline on this process while handler runs in a linked worker
    parent = self()

    worker =
      spawn_link(fn ->
        try do
          writer = %StreamWriter{
            write_fn: fn item ->
              if ServerCallContext.cancelled?(ctx) do
                {:error, :cancelled}
              else
                ServerCallContext.flush_response_headers(ctx)
                send_framed_message!(proto, wire, method.response, item, resp_codec, config)
                :ok
              end
            end
          }

          call = %ServerInterceptCall{method: method, context: ctx, request: req_or_stream}

          result =
            run_interceptors(config.interceptors, call, fn c ->
              case handler do
                {:__skir_stream_writer__, fun} ->
                  fun.(c.request, writer, c.context)
                  :ok

                fun when is_function(fun, 2) ->
                  enumerable = fun.(c.request, c.context)

                  Enum.each(enumerable, fn item ->
                    if not ServerCallContext.cancelled?(ctx) do
                      ServerCallContext.flush_response_headers(ctx)
                      send_framed_message!(proto, wire, method.response, item, resp_codec, config)
                    end
                  end)

                  :ok
              end
            end)

          send(parent, {:stream_worker_done, result})
        rescue
          err in RpcError ->
            send(parent, {:stream_worker_rpc_error, err})

          err in ServiceError ->
            rpc_err = RpcError.new(RpcErrorCode.from_http_status(err.status_code), err.message)
            send(parent, {:stream_worker_rpc_error, rpc_err})

          err ->
            send(parent, {:stream_worker_crash, err, __STACKTRACE__})
        end
      end)

    Process.flag(:trap_exit, true)
    await_stream_worker(worker, proto, wire, method, resp_codec, config, ctx)
  end

  defp await_stream_worker(worker, proto, wire, method, resp_codec, config, ctx) do
    stream_id = if proto == :h2, do: wire.stream_id, else: nil

    receive do
      {:h2_data, ^stream_id, data, es} ->
        send(worker, {:h2_data, stream_id, data, es})
        await_stream_worker(worker, proto, wire, method, resp_codec, config, ctx)

      {:h2_rst_stream, ^stream_id, code} ->
        ServerCallContext.trigger_cancel(ctx, :cancelled)
        send(worker, {:h2_rst_stream, stream_id, code})
        await_stream_worker(worker, proto, wire, method, resp_codec, config, ctx)

      {:h2_closed, ^stream_id, reason} ->
        ServerCallContext.trigger_cancel(ctx, :cancelled)
        send(worker, {:h2_closed, stream_id, reason})
        await_stream_worker(worker, proto, wire, method, resp_codec, config, ctx)

      :skir_rpc_deadline_exceeded ->
        ServerCallContext.trigger_cancel(ctx, :deadline_exceeded)
        Process.exit(worker, :kill)

        finish_framed_error(
          proto,
          wire,
          ctx,
          resp_codec,
          config,
          RpcError.new(:deadline_exceeded, "Deadline exceeded")
        )

      {:stream_worker_done, {:error, %RpcError{} = err}} ->
        log_server_error(config, :controlled, err, method, ctx.request_headers, ctx.auth, nil)
        finish_framed_error(proto, wire, ctx, resp_codec, config, err)

      {:stream_worker_done, _ok} ->
        if ServerCallContext.cancelled?(ctx) and
             ServerCallContext.cancel_reason(ctx) == :deadline_exceeded do
          finish_framed_error(
            proto,
            wire,
            ctx,
            resp_codec,
            config,
            RpcError.new(:deadline_exceeded, "Deadline exceeded")
          )
        else
          ServerCallContext.flush_response_headers(ctx)
          finish_framed_ok(proto, wire, ctx, resp_codec, config)
        end

      {:stream_worker_rpc_error, %RpcError{} = err} ->
        log_server_error(config, :controlled, err, method, ctx.request_headers, ctx.auth, nil)
        finish_framed_error(proto, wire, ctx, resp_codec, config, err)

      {:stream_worker_crash, err, stack} ->
        msg = Exception.message(err)

        info =
          log_server_error(config, :unknown, err, method, ctx.request_headers, ctx.auth, stack)

        exposed = safe_can_expose?(config, info)
        client_msg = if exposed, do: "server error: " <> msg, else: "Internal server error"

        finish_framed_error(
          proto,
          wire,
          ctx,
          resp_codec,
          config,
          RpcError.new(:internal, client_msg)
        )

      {:EXIT, ^worker, :normal} ->
        await_stream_worker(worker, proto, wire, method, resp_codec, config, ctx)

      {:EXIT, ^worker, reason} ->
        finish_framed_error(
          proto,
          wire,
          ctx,
          resp_codec,
          config,
          RpcError.new(:internal, "Handler exited: #{inspect(reason)}")
        )
    end
  end

  # --- Reading Framed Requests ---

  defp read_single_framed_request(
         :http1,
         %{body: body},
         method,
         req_codec,
         config,
         unknown_policy,
         _ctx
       ) do
    decoder = Framing.Decoder.new(max_receive_message_bytes: config.max_receive_message_bytes)

    with {:ok, frames, decoder} <- Framing.Decoder.feed(decoder, body),
         :ok <- Framing.Decoder.finish(decoder) do
      case frames do
        [frame | _] ->
          decode_request_frame(frame, method, req_codec, config, unknown_policy)

        [] ->
          {:error, RpcError.new(:invalid_argument, "Missing request message frame")}
      end
    end
  end

  defp read_single_framed_request(
         :h2,
         %{stream_id: stream_id, end_stream: end_stream},
         method,
         req_codec,
         config,
         unknown_policy,
         ctx
       ) do
    decoder = Framing.Decoder.new(max_receive_message_bytes: config.max_receive_message_bytes)

    read_h2_single_loop(
      stream_id,
      end_stream,
      decoder,
      method,
      req_codec,
      config,
      unknown_policy,
      ctx
    )
  end

  defp read_h2_single_loop(
         _stream_id,
         true,
         decoder,
         _method,
         _req_codec,
         _config,
         _unknown_policy,
         _ctx
       ) do
    case Framing.Decoder.finish(decoder) do
      :ok -> {:error, RpcError.new(:invalid_argument, "Missing request message frame")}
      {:error, _} = err -> err
    end
  end

  defp read_h2_single_loop(
         stream_id,
         false,
         decoder,
         method,
         req_codec,
         config,
         unknown_policy,
         ctx
       ) do
    receive do
      {:h2_data, ^stream_id, data, end_stream} ->
        case Framing.Decoder.feed(decoder, data) do
          {:ok, [frame | _], _dec} ->
            decode_request_frame(frame, method, req_codec, config, unknown_policy)

          {:ok, [], next_dec} ->
            read_h2_single_loop(
              stream_id,
              end_stream,
              next_dec,
              method,
              req_codec,
              config,
              unknown_policy,
              ctx
            )

          {:error, _} = err ->
            err
        end

      {:h2_rst_stream, ^stream_id, _code} ->
        ServerCallContext.trigger_cancel(ctx, :cancelled)
        {:error, RpcError.new(:cancelled, "Client cancelled request")}

      {:h2_closed, ^stream_id, _reason} ->
        ServerCallContext.trigger_cancel(ctx, :cancelled)
        {:error, RpcError.new(:cancelled, "Connection closed")}

      :skir_rpc_deadline_exceeded ->
        ServerCallContext.trigger_cancel(ctx, :deadline_exceeded)
        {:error, RpcError.new(:deadline_exceeded, "Deadline exceeded")}
    end
  end

  defp build_inbound_request_stream(
         :http1,
         %{body: body},
         method,
         req_codec,
         config,
         unknown_policy,
         _ctx
       ) do
    decoder = Framing.Decoder.new(max_receive_message_bytes: config.max_receive_message_bytes)

    Stream.resource(
      fn ->
        case Framing.Decoder.feed(decoder, body) do
          {:ok, frames, dec} ->
            case Framing.Decoder.finish(dec) do
              :ok -> frames
              {:error, err} -> raise err
            end

          {:error, err} ->
            raise err
        end
      end,
      fn
        [] ->
          {:halt, []}

        [frame | rest] ->
          case decode_request_frame(frame, method, req_codec, config, unknown_policy) do
            {:ok, val} -> {[val], rest}
            {:error, err} -> raise err
          end
      end,
      fn _ -> :ok end
    )
  end

  defp build_inbound_request_stream(
         :h2,
         %{stream_id: stream_id, end_stream: end_stream},
         method,
         req_codec,
         config,
         unknown_policy,
         ctx
       ) do
    # The HTTP/2 connection delivers {:h2_data, stream_id, ...} to the stream handler process (self()).
    # For bidi streaming where the handler runs in a child worker, we spawn a small forwarder or
    # read from a dedicated inbox. Using a stream reader process that receives from the handler
    # works cleanly for both request-streaming (same process) and bidi-streaming (child process).
    owner = self()

    Stream.resource(
      fn ->
        %{
          decoder:
            Framing.Decoder.new(max_receive_message_bytes: config.max_receive_message_bytes),
          ended: end_stream,
          queued: [],
          owner: owner
        }
      end,
      fn state ->
        cond do
          state.queued != [] ->
            [frame | rest] = state.queued

            case decode_request_frame(frame, method, req_codec, config, unknown_policy) do
              {:ok, val} -> {[val], %{state | queued: rest}}
              {:error, err} -> raise err
            end

          state.ended ->
            case Framing.Decoder.finish(state.decoder) do
              :ok -> {:halt, state}
              {:error, err} -> raise err
            end

          true ->
            receive do
              {:h2_data, ^stream_id, data, es} ->
                case Framing.Decoder.feed(state.decoder, data) do
                  {:ok, frames, next_dec} ->
                    case frames do
                      [first | rest] ->
                        case decode_request_frame(
                               first,
                               method,
                               req_codec,
                               config,
                               unknown_policy
                             ) do
                          {:ok, val} ->
                            {[val], %{state | decoder: next_dec, ended: es, queued: rest}}

                          {:error, err} ->
                            raise err
                        end

                      [] ->
                        {[], %{state | decoder: next_dec, ended: es}}
                    end

                  {:error, err} ->
                    raise err
                end

              {:h2_rst_stream, ^stream_id, _code} ->
                ServerCallContext.trigger_cancel(ctx, :cancelled)
                raise RpcError, code: :cancelled, message: "Client cancelled stream"

              {:h2_closed, ^stream_id, _reason} ->
                ServerCallContext.trigger_cancel(ctx, :cancelled)
                raise RpcError, code: :cancelled, message: "Connection closed"

              :skir_rpc_deadline_exceeded ->
                ServerCallContext.trigger_cancel(ctx, :deadline_exceeded)
                raise RpcError, code: :deadline_exceeded, message: "Deadline exceeded"
            end
        end
      end,
      fn _ -> :ok end
    )
  end

  defp decode_request_frame(frame, method, req_codec, config, unknown_policy) do
    with {:ok, raw} <-
           Framing.decompress_frame(frame, req_codec, config.max_receive_message_bytes) do
      case Skir.decode(method.request, raw,
             unknown_fields: unknown_policy,
             max_bytes: config.max_receive_message_bytes,
             max_nesting_depth: config.max_nesting_depth
           ) do
        {:ok, value} ->
          {:ok, value}

        {:error, err} ->
          {:error,
           RpcError.new(:invalid_argument, "Failed to decode request: " <> Exception.message(err))}
      end
    end
  end

  # --- Writing Framed Responses ---

  defp build_framed_response_headers(config, resp_codec, staged_headers) do
    base =
      Headers.empty()
      |> Headers.set("content-type", "application/skir")
      |> Headers.set("skir-encoding", resp_codec.name)
      |> Headers.set("skir-accept-encoding", Compression.accept_encoding_header(config.codecs))
      |> Headers.overridden_with(staged_headers)

    cors_headers(config) ++ Headers.entries(base)
  end

  defp send_framed_headers(:h2, %{conn_pid: conn_pid, stream_id: stream_id}, headers) do
    HTTP2Connection.send_headers(conn_pid, stream_id, [{":status", "200"} | headers], false)
  end

  defp send_framed_headers(:http1, %{transport: transport, socket: socket}, headers) do
    header_lines =
      Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    head =
      "HTTP/1.1 200 OK\r\n" <>
        "transfer-encoding: chunked\r\n" <>
        "connection: close\r\n" <>
        header_lines <>
        "\r\n"

    raw_socket_send(transport, socket, head)
  end

  defp send_framed_data(:h2, %{conn_pid: conn_pid, stream_id: stream_id}, bin, end_stream) do
    HTTP2Connection.send_data(conn_pid, stream_id, bin, end_stream)
  end

  defp send_framed_data(:http1, %{transport: transport, socket: socket}, bin, end_stream) do
    if byte_size(bin) > 0 do
      hex = Integer.to_string(byte_size(bin), 16)
      raw_socket_send(transport, socket, [hex, "\r\n", bin, "\r\n"])
    end

    if end_stream do
      raw_socket_send(transport, socket, "0\r\n\r\n")
    end
  end

  defp send_framed_message!(proto, wire, skir_type, value, resp_codec, config) do
    case Skir.encode(skir_type, value) do
      {:ok, bytes} ->
        case Framing.encode_message_frame(bytes, resp_codec,
               max_send_message_bytes: config.max_send_message_bytes,
               min_compression_bytes: config.min_compression_bytes
             ) do
          {:ok, frame} ->
            send_framed_data(proto, wire, frame, false)

          {:error, err} ->
            raise err
        end

      {:error, err} ->
        raise RpcError,
          code: :internal,
          message: "Failed to encode response: " <> Exception.message(err)
    end
  end

  defp finish_framed_ok(proto, wire, ctx, resp_codec, config) do
    trailers = ServerCallContext.response_trailers(ctx)

    {:ok, eos} =
      Framing.encode_eos_frame(:ok, nil, [], trailers, resp_codec,
        min_compression_bytes: config.min_compression_bytes
      )

    send_framed_data(proto, wire, eos, true)
  end

  defp finish_framed_error(proto, wire, ctx, resp_codec, config, %RpcError{} = err) do
    ServerCallContext.flush_response_headers(ctx)
    trailers = Headers.overridden_with(ServerCallContext.response_trailers(ctx), err.trailers)

    {:ok, eos} =
      Framing.encode_eos_frame(err.code, err.message, err.details, trailers, resp_codec,
        min_compression_bytes: config.min_compression_bytes
      )

    send_framed_data(proto, wire, eos, true)
  end

  defp send_pre_stream_error(proto, wire, config, %RpcError{} = err) do
    http_status = RpcErrorCode.to_http_status(err.code)

    hdrs =
      [
        {"skir-status", Integer.to_string(RpcErrorCode.to_wire_number(err.code))},
        {"skir-message", URI.encode(err.message)}
      ] ++
        if(err.details != [],
          do: [{"skir-status-details-bin", RpcError.encode_details_base64(err.details)}],
          else: []
        )

    case proto do
      :h2 ->
        all =
          [
            {":status", Integer.to_string(http_status)},
            {"content-type", "text/plain; charset=utf-8"}
          ] ++
            cors_headers(config) ++ hdrs

        HTTP2Connection.send_headers(wire.conn_pid, wire.stream_id, all, false)
        HTTP2Connection.send_data(wire.conn_pid, wire.stream_id, err.message, true)

      :http1 ->
        send_http1_response(
          wire.transport,
          wire.socket,
          http_status,
          "text/plain; charset=utf-8",
          err.message,
          cors_headers(config) ++ hdrs
        )
    end
  end

  # --- Built-in Health Service & Method Resolution ---

  defp resolve_framed_method(server_pid, config, path) do
    suffix = strip_base_path(path, config.base_path)

    case String.split(suffix, ":", parts: 2) do
      [_name, num_str] ->
        case Integer.parse(num_str) do
          {num, ""} ->
            lookup_framed_method_by_number(server_pid, config, num)

          _ ->
            {:error, RpcError.new(:invalid_argument, "Invalid method number in path: #{path}")}
        end

      _ ->
        {:error, RpcError.new(:unimplemented, "Unknown SkirRPC path: #{path}")}
    end
  end

  defp lookup_framed_method_by_number(server_pid, config, -1) when config.enable_health_service do
    method = Health.health_check_method()

    handler = fn service_name, _ctx ->
      case GenServer.call(server_pid, {:get_health_status, service_name}, 5_000) do
        {:ok, status} -> {:ok, status}
        :error -> {:error, RpcError.new(:not_found, "Unknown service: #{service_name}")}
      end
    end

    {:ok, %{method: method, handler: handler}}
  end

  defp lookup_framed_method_by_number(server_pid, config, -2) when config.enable_health_service do
    method = Health.health_watch_method()

    handler =
      using_stream_writer(fn service_name, writer, ctx ->
        ServerCallContext.flush_response_headers(ctx)
        watcher = self()

        ServerCallContext.on_cancel(ctx, fn ->
          send(watcher, :health_watch_cancelled)
        end)

        initial = GenServer.call(server_pid, {:watch_health, service_name, watcher}, 5_000)
        StreamWriter.write(writer, initial)
        health_watch_loop(service_name, initial, writer, ctx)
      end)

    {:ok, %{method: method, handler: handler}}
  end

  defp lookup_framed_method_by_number(_server_pid, config, num) do
    case Map.fetch(config.methods, num) do
      {:ok, entry} ->
        {:ok, entry}

      :error ->
        {:error, RpcError.new(:unimplemented, "Method number #{num} is not registered")}
    end
  end

  defp health_watch_loop(service_name, last_status, writer, ctx) do
    if ServerCallContext.cancelled?(ctx) do
      :ok
    else
      receive do
        {:health_update, ^service_name, new_status} when new_status != last_status ->
          case StreamWriter.write(writer, new_status) do
            :ok -> health_watch_loop(service_name, new_status, writer, ctx)
            {:error, _} -> :ok
          end

        {:health_update, ^service_name, _same} ->
          health_watch_loop(service_name, last_status, writer, ctx)

        :health_watch_cancelled ->
          :ok
      after
        500 ->
          health_watch_loop(service_name, last_status, writer, ctx)
      end
    end
  end

  defp handle_healthz(server_pid, query) do
    params = URI.decode_query(query || "")
    svc = Map.get(params, "service", "")

    case GenServer.call(server_pid, {:get_health_status, svc}, 5_000) do
      {:ok, "SERVING"} -> {200, "SERVING"}
      {:ok, other} -> {503, other}
      :error -> {404, "SERVICE_UNKNOWN"}
    end
  end

  # --- Simple HTTP/1.1 Unary Dispatch (?list, ?studio, POST colon/JSON, GET query) ---

  defp dispatch_simple_unary(_server_pid, config, "list", _req_headers, _peer_cert) do
    if not config.expose_schema do
      %Skir.RPC.RawResponse{
        status_code: 404,
        content_type: "text/plain; charset=utf-8",
        data: "not found"
      }
    else
      methods =
        config.methods
        |> Map.values()
        |> Enum.map(& &1.method)
        |> Enum.reject(fn m -> m.number < 0 end)
        |> Enum.sort_by(& &1.number)
        |> Enum.map(fn method ->
          pairs = [
            {"method", method.name},
            {"number", method.number},
            {"request", TypeDescriptor.ordered_from_type(method.request)},
            {"response", TypeDescriptor.ordered_from_type(method.response)},
            {"requestStream", AnyMethod.request_stream?(method)},
            {"responseStream", AnyMethod.response_stream?(method)}
          ]

          pairs =
            case method.doc do
              doc when is_binary(doc) and doc != "" -> pairs ++ [{"doc", doc}]
              _ -> pairs
            end

          {:__skir_object__, pairs}
        end)

      %Skir.RPC.RawResponse{
        status_code: 200,
        content_type: "application/json",
        data: JsonWriter.encode({:__skir_object__, [{"methods", methods}]}, :readable)
      }
    end
  end

  defp dispatch_simple_unary(_server_pid, config, body, req_headers, peer_cert) do
    # Build a temporary Skir.RPC.Service for all registered unary methods, delegating auth & interceptors
    svc =
      Service.new(
        keep_unrecognized_values: config.keep_unrecognized_values,
        max_nesting_depth: config.max_nesting_depth,
        studio_app_js_url: config.studio_app_js_url,
        expose_schema: config.expose_schema,
        max_request_bytes: config.max_receive_message_bytes,
        can_send_unknown_error_message: fn info ->
          server_info = %ServerErrorInfo{
            kind: info.kind,
            error: info.error,
            message: info.message,
            method: nil,
            request_headers: req_headers,
            auth: nil,
            stacktrace: info.stacktrace
          }

          safe_can_expose?(config, server_info)
        end,
        error_logger: fn info ->
          server_info = %ServerErrorInfo{
            kind: info.kind,
            error: info.error,
            message: info.message,
            method: nil,
            request_headers: req_headers,
            auth: nil,
            stacktrace: info.stacktrace
          }

          safe_log_error(config, server_info)
        end
      )

    svc =
      Enum.reduce(config.methods, svc, fn
        {_num, %{method: %Method{} = method, handler: handler}}, acc ->
          Service.add_method(acc, method, fn req, _meta ->
            case run_auth_extractor(config.auth_extractor, req_headers, peer_cert) do
              {:error, %RpcError{} = err} ->
                {:error, err}

              {:ok, auth} ->
                ctx =
                  ServerCallContext.new(
                    method: method,
                    request_headers: req_headers,
                    auth: auth,
                    peer_cert: peer_cert
                  )

                try do
                  call = %ServerInterceptCall{method: method, context: ctx, request: req}

                  run_interceptors(config.interceptors, call, fn c ->
                    normalize_unary_result(handler.(c.request, c.context))
                  end)
                after
                  ServerCallContext.stop(ctx)
                end
            end
          end)

        _, acc ->
          acc
      end)

    Service.handle_request(svc, body, req_headers)
  end

  # --- Helpers ---

  defp run_auth_extractor(nil, _headers, _peer_cert), do: {:ok, nil}

  defp run_auth_extractor(fun, headers, peer_cert) do
    result =
      cond do
        is_function(fun, 2) -> fun.(headers, peer_cert)
        is_function(fun, 1) -> fun.(headers)
        true -> raise ArgumentError, "auth_extractor must be arity 1 or 2"
      end

    case result do
      {:ok, auth} -> {:ok, auth}
      {:error, %RpcError{} = err} -> {:error, err}
      {:error, msg} when is_binary(msg) -> {:error, RpcError.new(:unauthenticated, msg)}
      other -> {:ok, other}
    end
  rescue
    err in RpcError -> {:error, err}
    err -> {:error, RpcError.new(:unauthenticated, Exception.message(err))}
  end

  defp run_interceptors([], call, terminal), do: terminal.(call)

  defp run_interceptors([interceptor | rest], call, terminal) do
    interceptor.(call, fn next_call ->
      run_interceptors(rest, next_call, terminal)
    end)
  end

  defp normalize_unary_result({:ok, val}), do: {:ok, val}
  defp normalize_unary_result({:error, %RpcError{} = err}), do: {:error, err}

  defp normalize_unary_result({:error, %ServiceError{} = err}),
    do: {:error, RpcError.new(RpcErrorCode.from_http_status(err.status_code), err.message)}

  defp normalize_unary_result(val), do: {:ok, val}

  defp check_content_length(headers, max_bytes) do
    case Headers.get_first(headers, "content-length") do
      nil ->
        :ok

      cl ->
        case Integer.parse(String.trim(cl)) do
          {len, ""} when len >= 0 and len <= max_bytes -> :ok
          {len, ""} when len > max_bytes -> {:error, :too_large}
          _ -> {:error, :invalid_content_length}
        end
    end
  end

  defp read_all_h2_body(_stream_id, true, _limit), do: <<>>

  defp read_all_h2_body(stream_id, false, limit) do
    do_read_h2_body(stream_id, limit, [], 0)
  end

  defp do_read_h2_body(stream_id, limit, acc, total) do
    receive do
      {:h2_data, ^stream_id, chunk, end_stream} ->
        new_total = total + byte_size(chunk)

        if new_total > limit do
          {:error, :too_large}
        else
          next = [chunk | acc]

          if end_stream do
            next |> Enum.reverse() |> IO.iodata_to_binary()
          else
            do_read_h2_body(stream_id, limit, next, new_total)
          end
        end

      {:h2_rst_stream, ^stream_id, _} ->
        acc |> Enum.reverse() |> IO.iodata_to_binary()

      {:h2_closed, ^stream_id, _} ->
        acc |> Enum.reverse() |> IO.iodata_to_binary()
    after
      30_000 -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp read_http1_request(
         transport,
         socket,
         initial_buf,
         max_bytes,
         max_header_bytes,
         header_deadline_ms
       ) do
    with {:ok, head_bin, rest_buf} <-
           read_until_crlf2(transport, socket, initial_buf, max_header_bytes, header_deadline_ms),
         {:ok, method, target, headers} <- parse_http1_head(head_bin) do
      transfer_encoding = Headers.get_first(headers, "transfer-encoding") || ""
      chunked? = String.contains?(String.downcase(transfer_encoding), "chunked")

      cond do
        chunked? ->
          with {:ok, body} <- read_http1_chunked_body(transport, socket, rest_buf, max_bytes) do
            {:ok, %{method: method, target: target, headers: headers, body: body}}
          end

        cl = Headers.get_first(headers, "content-length") ->
          case Integer.parse(String.trim(cl)) do
            {len, ""} when len >= 0 and len <= max_bytes ->
              with {:ok, body} <- read_exact(transport, socket, rest_buf, len) do
                {:ok, %{method: method, target: target, headers: headers, body: body}}
              end

            {len, ""} when len > max_bytes ->
              {:error, :too_large}

            _ ->
              {:error, :invalid_content_length}
          end

        true ->
          {:ok, %{method: method, target: target, headers: headers, body: <<>>}}
      end
    end
  end

  defp read_until_crlf2(transport, socket, buf, max_head, deadline_ms) do
    case :binary.match(buf, "\r\n\r\n") do
      {pos, 4} ->
        if pos > max_head do
          {:error, :headers_too_large}
        else
          <<head::binary-size(^pos), "\r\n\r\n", rest::binary>> = buf
          {:ok, head, rest}
        end

      :nomatch ->
        if byte_size(buf) > max_head do
          {:error, :headers_too_large}
        else
          remaining = deadline_ms - System.monotonic_time(:millisecond)

          if remaining <= 0 do
            {:error, :timeout}
          else
            case raw_socket_recv(transport, socket, 0, remaining) do
              {:ok, chunk} ->
                read_until_crlf2(transport, socket, buf <> chunk, max_head, deadline_ms)

              {:error, reason} ->
                {:error, reason}
            end
          end
        end
    end
  end

  defp parse_http1_head(head_bin) do
    case String.split(head_bin, "\r\n") do
      [request_line | header_lines] ->
        case String.split(request_line, " ") do
          [method, target, _ver] ->
            headers =
              Enum.reduce(header_lines, Headers.empty(), fn line, acc ->
                case String.split(line, ":", parts: 2) do
                  [k, v] -> Headers.append(acc, k, String.trim(v))
                  _ -> acc
                end
              end)

            {:ok, method, target, headers}

          _ ->
            {:error, :invalid_request_line}
        end

      _ ->
        {:error, :invalid_request}
    end
  end

  defp read_exact(_transport, _socket, buf, len) when byte_size(buf) >= len do
    <<data::binary-size(^len), _rest::binary>> = buf
    {:ok, data}
  end

  defp read_exact(transport, socket, buf, len) do
    needed = len - byte_size(buf)

    case raw_socket_recv(transport, socket, needed, 30_000) do
      {:ok, chunk} -> {:ok, buf <> chunk}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_http1_chunked_body(transport, socket, buf, max_bytes, acc \\ [], total \\ 0) do
    with {:ok, line, rest} <- read_line(transport, socket, buf, 4_096) do
      size_hex = line |> String.split(";", parts: 2) |> hd() |> String.trim()

      case Integer.parse(size_hex, 16) do
        {0, ""} ->
          {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

        {size, ""} when size > 0 ->
          if total + size > max_bytes do
            {:error, :too_large}
          else
            with {:ok, chunk_and_crlf} <- read_exact(transport, socket, rest, size + 2) do
              case chunk_and_crlf do
                <<chunk::binary-size(^size), "\r\n">> ->
                  next_buf =
                    if byte_size(rest) > size + 2,
                      do: binary_part(rest, size + 2, byte_size(rest) - size - 2),
                      else: <<>>

                  read_http1_chunked_body(
                    transport,
                    socket,
                    next_buf,
                    max_bytes,
                    [chunk | acc],
                    total + size
                  )

                _ ->
                  {:error, :invalid_chunk}
              end
            end
          end

        _ ->
          {:error, :invalid_chunk}
      end
    end
  end

  defp read_line(transport, socket, buf, max_line_bytes) do
    case :binary.match(buf, "\r\n") do
      {pos, 2} ->
        if pos > max_line_bytes do
          {:error, :invalid_chunk}
        else
          <<line::binary-size(^pos), "\r\n", rest::binary>> = buf
          {:ok, line, rest}
        end

      :nomatch ->
        if byte_size(buf) > max_line_bytes do
          {:error, :invalid_chunk}
        else
          case raw_socket_recv(transport, socket, 0, 10_000) do
            {:ok, chunk} -> read_line(transport, socket, buf <> chunk, max_line_bytes)
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  defp send_http1_response(transport, socket, status, content_type, body, extra_headers) do
    extra = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    resp =
      "HTTP/1.1 #{status} #{http_reason(status)}\r\n" <>
        "content-type: #{content_type}\r\n" <>
        "content-length: #{byte_size(body)}\r\n" <>
        "connection: close\r\n" <>
        extra <>
        "\r\n" <>
        body

    raw_socket_send(transport, socket, resp)
  end

  defp cors_headers(%{enable_cors: false}), do: []

  defp cors_headers(%{enable_cors: true}) do
    [
      {"access-control-allow-origin", "*"},
      {"access-control-allow-methods", "GET, POST, OPTIONS"},
      {"access-control-allow-headers",
       "content-type, skir-encoding, skir-accept-encoding, skir-timeout, authorization, *"},
      {"access-control-expose-headers",
       "content-type, skir-encoding, skir-accept-encoding, skir-timeout, skir-status, skir-message, skir-status-details-bin, *"}
    ]
  end

  defp split_h2_headers(raw_headers) do
    Enum.reduce(raw_headers, {%{}, Headers.empty()}, fn {k, v}, {pseudo, hdrs} ->
      if String.starts_with?(k, ":") do
        {Map.put(pseudo, k, v), hdrs}
      else
        {pseudo, Headers.append(hdrs, k, v)}
      end
    end)
  end

  defp split_path_query(raw_path) do
    case String.split(raw_path, "?", parts: 2) do
      [p, q] -> {p, q}
      [p] -> {p, ""}
    end
  end

  defp normalize_base_path(""), do: ""
  defp normalize_base_path("/"), do: ""

  defp normalize_base_path(path) when is_binary(path) do
    p = String.trim_trailing(path, "/")
    if String.starts_with?(p, "/"), do: p, else: "/" <> p
  end

  defp healthz_path(""), do: "/healthz"
  defp healthz_path(base), do: base <> "/healthz"

  defp matches_base_path?(path, ""), do: path in ["", "/"]
  defp matches_base_path?(path, base), do: path == base or path == base <> "/"

  defp strip_base_path(path, ""), do: String.trim_leading(path, "/")

  defp strip_base_path(path, base) do
    if String.starts_with?(path, base <> "/") do
      String.replace_prefix(path, base <> "/", "")
    else
      String.trim_leading(path, "/")
    end
  end

  defp log_server_error(config, kind, error, method, req_headers, auth, stacktrace) do
    msg =
      cond do
        is_exception(error) -> Exception.message(error)
        is_binary(error) -> error
        true -> inspect(error)
      end

    info = %ServerErrorInfo{
      kind: kind,
      error: error,
      message: msg,
      method: method,
      request_headers: req_headers,
      auth: auth,
      stacktrace: stacktrace
    }

    safe_log_error(config, info)
    info
  end

  defp safe_log_error(config, info) do
    if is_function(config.error_logger, 1), do: config.error_logger.(info)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_can_expose?(config, info) do
    config.can_send_unknown_error_message.(info) == true
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp build_server_ssl_opts(tls, ip) do
    tls_kw = if is_map(tls), do: Map.to_list(tls), else: tls
    require_client_cert = Keyword.get(tls_kw, :require_client_cert, false)

    base = [
      :binary,
      {:ip, ip},
      packet: :raw,
      active: false,
      reuseaddr: true,
      nodelay: true,
      alpn_preferred_protocols: ["h2", "http/1.1"]
    ]

    cert_opts =
      []
      |> maybe_put_opt(:certfile, Keyword.get(tls_kw, :certfile))
      |> maybe_put_opt(:keyfile, Keyword.get(tls_kw, :keyfile))
      |> maybe_put_opt(:cert, Keyword.get(tls_kw, :cert))
      |> maybe_put_opt(:key, Keyword.get(tls_kw, :key))
      |> maybe_put_opt(:cacertfile, Keyword.get(tls_kw, :cacertfile))
      |> maybe_put_opt(:cacerts, Keyword.get(tls_kw, :cacerts))

    mtls_opts =
      if require_client_cert do
        [verify: :verify_peer, fail_if_no_peer_cert: true]
      else
        [verify: :verify_none]
      end

    base ++ cert_opts ++ mtls_opts
  end

  defp maybe_put_opt(opts, _key, nil), do: opts

  defp maybe_put_opt(opts, key, val)
       when is_binary(val) and key in [:certfile, :keyfile, :cacertfile],
       do: [{key, String.to_charlist(val)} | opts]

  defp maybe_put_opt(opts, key, val), do: [{key, val} | opts]

  defp parse_host("localhost"), do: {:ok, {127, 0, 0, 1}}
  defp parse_host(host) when is_binary(host), do: :inet.parse_address(String.to_charlist(host))

  defp socket_port(:gen_tcp, sock), do: :inet.port(sock)

  defp socket_port(:ssl, sock) do
    case :ssl.sockname(sock) do
      {:ok, {_ip, port}} -> {:ok, port}
      other -> other
    end
  end

  defp controlling_process(:gen_tcp, sock, pid), do: :gen_tcp.controlling_process(sock, pid)
  defp controlling_process(:ssl, sock, pid), do: :ssl.controlling_process(sock, pid)

  defp raw_socket_recv(:gen_tcp, sock, len, timeout), do: :gen_tcp.recv(sock, len, timeout)
  defp raw_socket_recv(:ssl, sock, len, timeout), do: :ssl.recv(sock, len, timeout)

  defp raw_socket_send(:gen_tcp, sock, data), do: :gen_tcp.send(sock, data)
  defp raw_socket_send(:ssl, sock, data), do: :ssl.send(sock, data)

  defp close_listen_socket(:gen_tcp, sock), do: :gen_tcp.close(sock)
  defp close_listen_socket(:ssl, sock), do: :ssl.close(sock)

  defp close_client_socket(:gen_tcp, sock), do: :gen_tcp.close(sock)
  defp close_client_socket(:ssl, sock), do: :ssl.close(sock)

  defp http_reason(200), do: "OK"
  defp http_reason(204), do: "No Content"
  defp http_reason(400), do: "Bad Request"
  defp http_reason(401), do: "Unauthorized"
  defp http_reason(403), do: "Forbidden"
  defp http_reason(404), do: "Not Found"
  defp http_reason(409), do: "Conflict"
  defp http_reason(413), do: "Payload Too Large"
  defp http_reason(429), do: "Too Many Requests"
  defp http_reason(431), do: "Request Header Fields Too Large"
  defp http_reason(500), do: "Internal Server Error"
  defp http_reason(501), do: "Not Implemented"
  defp http_reason(503), do: "Service Unavailable"
  defp http_reason(504), do: "Gateway Timeout"
  defp http_reason(_), do: "Error"
end
