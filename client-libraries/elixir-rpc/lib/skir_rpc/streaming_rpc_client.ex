defmodule SkirRpc.StreamingRpcClient do
  @moduledoc """
  Multiplexed HTTP/2 (`h2` TLS/mTLS & cleartext `h2c`) SkirRPC client supporting all 4 RPC modes:
  unary, response-streaming, request-streaming, and full-duplex bidirectional streaming.

  ## Features
  - **Connection pooling & multiplexing:** Pools HTTP/2 sessions per endpoint up to
    `:max_sessions_per_endpoint` (default `4`), respecting peer `SETTINGS_MAX_CONCURRENT_STREAMS`
    and draining sessions cleanly on `GOAWAY`.
  - **Load balancing & dynamic DNS discovery:** Accepts a single URL, a list of static URLs,
    or `dns:///host:port/path` (`h2c`) / `dns+https:///host:port/path` (`h2`) with
    `:round_robin` (default) or `:pick_first` load balancing and periodic DNS re-resolution.
  - **Resilience:** Optional `:wait_for_ready`, `PING` keepalives (`:keepalive_interval_ms`,
    `:keepalive_timeout_ms`), and opt-in unary `SkirRpc.RetryPolicy`.
  - **Cascading deadlines & cancellation:** Passing `parent_context: ctx` (a `SkirRpc.ServerCallContext`)
    in call options automatically propagates the tighter remaining deadline and links cancellation.
  - **Compression & TLS/mTLS:** Built-in `gzip`, `deflate`, custom codecs, and TLS/mTLS client certificates.
  """

  use GenServer

  alias Skir.{
    AnyMethod,
    BidiStreamingMethod,
    Headers,
    Method,
    RequestStreamingMethod,
    ResponseStreamingMethod,
    RpcError
  }

  alias SkirRpc.{
    BidiDuplexCall,
    ClientInterceptCall,
    ClientWritableCall,
    Compression,
    Framing,
    Health,
    HTTP2Connection,
    RetryPolicy,
    ServerCallContext,
    ServerStreamingCall,
    StreamReader,
    Timeout
  }

  @enforce_keys [:pool_pid, :config]
  defstruct [:pool_pid, :config]

  @type t :: %__MODULE__{pool_pid: pid(), config: map()}

  @doc """
  Creates and starts a new `SkirRpc.StreamingRpcClient` targeting `target`
  (a single URL string, a list of URL strings, or a `dns:///` / `dns+https:///` / `dnss:///` target).

  ## Options
  - `:default_headers` — static default headers (`Skir.Headers.t()`, map, or tuple list) sent on every call.
  - `:keep_unrecognized_values` — whether to keep unrecognized values when deserializing responses. Defaults to `true`.
  - `:request_compression` — default outbound request compression codec (`"identity"`, `"gzip"`, `"deflate"`, or custom). Defaults to `"identity"`.
  - `:min_compression_bytes` — minimum uncompressed payload size before compressing (default `256`).
  - `:codecs` — list or map of custom `%SkirRpc.CompressionCodec{}` codecs.
  - `:max_receive_message_bytes` — maximum inbound message size (default `4_194_304`).
  - `:max_send_message_bytes` — maximum outbound message size (default `4_194_304`).
  - `:max_sessions_per_endpoint` — maximum concurrent HTTP/2 TCP/TLS connections per endpoint (default `4`).
  - `:load_balancing_policy` — `:round_robin` (default) or `:pick_first`.
  - `:dns_resolver` — custom 1-arity resolver `fn host -> {:ok, [ip_strings]} | {:error, reason} end`.
  - `:dns_refresh_interval_ms` — periodic DNS re-resolution interval in ms (default `30_000`).
  - `:wait_for_ready` — default wait-for-ready behavior (default `false`).
  - `:keepalive_interval_ms` — optional HTTP/2 `PING` keepalive interval in ms (default `nil`).
  - `:keepalive_timeout_ms` — timeout waiting for `PING ACK` in ms (default `5_000`).
  - `:retry_policy` — optional `%SkirRpc.RetryPolicy{}` (or keyword/map) for unary retries (default `nil`).
  - `:interceptors` — list of client interceptors `fn call, next -> ... end`.
  - `:tls` — optional TLS/mTLS options (`:cacertfile`, `:cacerts`, `:certfile`, `:keyfile`, `:cert`, `:key`, `:verify`, `:server_name_indication`).
  """
  @spec new(String.t() | [String.t()], keyword()) :: {:ok, t()} | {:error, String.t()}
  def new(target, opts \\ []) when is_list(opts) do
    validate_client_opts!(opts)

    with {:ok, target_spec} <- parse_target(target) do
      codecs = Compression.build_registry(Keyword.get(opts, :codecs, []))

      retry_policy =
        case Keyword.get(opts, :retry_policy) do
          nil -> nil
          rp -> RetryPolicy.new(rp)
        end

      config = %{
        target_spec: target_spec,
        default_headers: Headers.new(Keyword.get(opts, :default_headers)),
        keep_unrecognized_values: Keyword.get(opts, :keep_unrecognized_values, true),
        request_compression: Keyword.get(opts, :request_compression, "identity"),
        min_compression_bytes: Keyword.get(opts, :min_compression_bytes, 256),
        codecs: codecs,
        max_receive_message_bytes: Keyword.get(opts, :max_receive_message_bytes, 4_194_304),
        max_send_message_bytes: Keyword.get(opts, :max_send_message_bytes, 4_194_304),
        max_sessions_per_endpoint: Keyword.get(opts, :max_sessions_per_endpoint, 4),
        load_balancing_policy: Keyword.get(opts, :load_balancing_policy, :round_robin),
        dns_resolver: Keyword.get(opts, :dns_resolver, &default_dns_resolver/1),
        dns_refresh_interval_ms: Keyword.get(opts, :dns_refresh_interval_ms, 30_000),
        wait_for_ready: Keyword.get(opts, :wait_for_ready, false),
        keepalive_interval_ms: Keyword.get(opts, :keepalive_interval_ms),
        keepalive_timeout_ms: Keyword.get(opts, :keepalive_timeout_ms, 5_000),
        retry_policy: retry_policy,
        interceptors: Keyword.get(opts, :interceptors, []),
        tls: Keyword.get(opts, :tls)
      }

      case GenServer.start(__MODULE__, config) do
        {:ok, pid} -> {:ok, %__MODULE__{pool_pid: pid, config: config}}
        {:error, reason} -> {:error, "failed to start StreamingRpcClient: #{inspect(reason)}"}
      end
    end
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  @doc "Like `new/2`, but raises `ArgumentError` on invalid target or options."
  @spec new!(String.t() | [String.t()], keyword()) :: t()
  def new!(target, opts \\ []) do
    case new(target, opts) do
      {:ok, client} -> client
      {:error, msg} -> raise ArgumentError, msg
    end
  end

  @doc "Pre-warms an HTTP/2 connection to the backend."
  @spec connect(t(), keyword()) :: :ok | {:error, RpcError.t()}
  def connect(%__MODULE__{pool_pid: pid}, opts \\ []) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 10_000)

    case GenServer.call(pid, {:acquire_session, timeout_ms}, timeout_ms + 5_000) do
      {:ok, _ep, _conn} ->
        :ok

      {:error, reason} ->
        {:error, RpcError.new(:unavailable, "Failed to connect: #{inspect(reason)}")}
    end
  catch
    :exit, _ -> {:error, RpcError.new(:unavailable, "Client closed")}
  end

  @doc "Closes all pooled HTTP/2 sessions and stops the client."
  @spec close(t()) :: :ok
  def close(%__MODULE__{pool_pid: pid}) do
    if Process.alive?(pid), do: GenServer.call(pid, :close, 5_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc """
  Invokes any of the 4 SkirRPC method types:
  - `%Skir.Method{}` -> `{:ok, response} | {:error, %Skir.RpcError{}}`
  - `%Skir.ResponseStreamingMethod{}` -> `{:ok, %SkirRpc.ServerStreamingCall{}} | {:error, %Skir.RpcError{}}`
  - `%Skir.RequestStreamingMethod{}` (pass an `Enumerable` of requests) -> `{:ok, response} | {:error, %Skir.RpcError{}}`
  - `%Skir.BidiStreamingMethod{}` (pass an `Enumerable` of requests) -> `{:ok, %SkirRpc.ServerStreamingCall{}} | {:error, %Skir.RpcError{}}`

  ## Call Options
  - `:headers` — per-call headers overriding `:default_headers`.
  - `:timeout_ms` — per-call timeout in milliseconds.
  - `:deadline_ms` — absolute Unix epoch deadline in milliseconds.
  - `:parent_context` — `%SkirRpc.ServerCallContext{}` for cascading deadline and cancellation propagation.
  - `:request_compression` — per-call outbound compression codec name.
  - `:keep_unrecognized_values` — per-call override (defaults to client setting, which defaults to `true`).
  - `:wait_for_ready` — per-call wait-for-ready override.
  - `:retry_policy` — per-call unary `%SkirRpc.RetryPolicy{}` override.
  - `:on_headers` — 1-arity callback receiving `%Skir.Headers{}` of initial response headers.
  - `:on_trailers` — 1-arity callback receiving `%Skir.Headers{}` of trailing response headers.
  """
  @spec invoke_remote(t(), AnyMethod.t(), term(), keyword()) ::
          {:ok, term()} | {:error, RpcError.t()}
  def invoke_remote(%__MODULE__{} = client, method, request_or_stream, opts \\ [])
      when is_list(opts) do
    unless AnyMethod.method?(method) do
      raise ArgumentError, "expected a SkirRPC method descriptor, got: #{inspect(method)}"
    end

    merged_headers =
      Headers.overridden_with(client.config.default_headers, Keyword.get(opts, :headers))

    call = %ClientInterceptCall{
      method: method,
      headers: merged_headers,
      options: opts,
      request: request_or_stream
    }

    run_client_interceptors(client.config.interceptors, call, fn final_call ->
      execute_invoke(client, final_call)
    end)
  end

  @doc "Like `invoke_remote/4`, but returns the value directly or raises `Skir.RpcError`."
  @spec invoke_remote!(t(), AnyMethod.t(), term(), keyword()) :: term()
  def invoke_remote!(client, method, request_or_stream, opts \\ []) do
    case invoke_remote(client, method, request_or_stream, opts) do
      {:ok, result} -> result
      {:error, err} -> raise err
    end
  end

  @doc """
  Opens an imperative push-based stream for `%Skir.RequestStreamingMethod{}` (returns
  `{:ok, %SkirRpc.ClientWritableCall{}}`) or `%Skir.BidiStreamingMethod{}` (returns
  `{:ok, %SkirRpc.BidiDuplexCall{}}`).
  """
  @spec open_stream(t(), RequestStreamingMethod.t() | BidiStreamingMethod.t(), keyword()) ::
          {:ok, ClientWritableCall.t() | BidiDuplexCall.t()} | {:error, RpcError.t()}
  def open_stream(%__MODULE__{} = client, method, opts \\ []) when is_list(opts) do
    unless match?(%RequestStreamingMethod{}, method) or match?(%BidiStreamingMethod{}, method) do
      raise ArgumentError,
            "open_stream/3 requires %Skir.RequestStreamingMethod{} or %Skir.BidiStreamingMethod{}"
    end

    merged_headers =
      Headers.overridden_with(client.config.default_headers, Keyword.get(opts, :headers))

    call = %ClientInterceptCall{
      method: method,
      headers: merged_headers,
      options: opts,
      request: nil
    }

    run_client_interceptors(client.config.interceptors, call, fn final_call ->
      do_open_stream(client, final_call)
    end)
  end

  @doc "Like `open_stream/3`, but raises `Skir.RpcError` on failure."
  @spec open_stream!(t(), RequestStreamingMethod.t() | BidiStreamingMethod.t(), keyword()) ::
          ClientWritableCall.t() | BidiDuplexCall.t()
  def open_stream!(client, method, opts \\ []) do
    case open_stream(client, method, opts) do
      {:ok, handle} -> handle
      {:error, err} -> raise err
    end
  end

  @doc "Checks the health of `service_name` (default `\"\"`) via built-in `skir.health.Check` (`-1`)."
  @spec check_health(t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, RpcError.t()}
  def check_health(%__MODULE__{} = client, service_name \\ "", opts \\ []) do
    invoke_remote(client, Health.health_check_method(), service_name, opts)
  end

  @doc "Watches health status updates for `service_name` (default `\"\"`) via built-in `skir.health.Watch` (`-2`)."
  @spec watch_health(t(), String.t(), keyword()) ::
          {:ok, ServerStreamingCall.t()} | {:error, RpcError.t()}
  def watch_health(%__MODULE__{} = client, service_name \\ "", opts \\ []) do
    invoke_remote(client, Health.health_watch_method(), service_name, opts)
  end

  # --- Invocation Execution ---

  defp execute_invoke(client, %ClientInterceptCall{method: %Method{}} = call) do
    policy =
      case Keyword.get(call.options, :retry_policy, client.config.retry_policy) do
        nil -> nil
        rp -> RetryPolicy.new(rp)
      end

    max_attempts = if policy, do: policy.max_attempts, else: 1
    execute_unary_with_retry(client, call, policy, 1, max_attempts)
  end

  defp execute_invoke(client, %ClientInterceptCall{method: %ResponseStreamingMethod{}} = call) do
    with {:ok, req_codec} <- resolve_req_codec(client, call.options),
         {:ok, deadline_ms} <- resolve_deadline(call.options),
         {:ok, req_frame} <-
           encode_request_frame(call.method, call.request, req_codec, client.config),
         {:ok, %{conn_pid: conn_pid, stream_id: stream_id, reader_pid: reader_pid}} <-
           start_h2_call(client, call, req_codec, deadline_ms, false) do
      HTTP2Connection.send_data(conn_pid, stream_id, req_frame, true)
      {:ok, %ServerStreamingCall{reader_pid: reader_pid}}
    end
  end

  defp execute_invoke(client, %ClientInterceptCall{method: %RequestStreamingMethod{}} = call) do
    with {:ok, %ClientWritableCall{} = writable} <- do_open_stream(client, call) do
      write_res =
        Enum.reduce_while(call.request, :ok, fn item, :ok ->
          case ClientWritableCall.write(writable, item) do
            :ok -> {:cont, :ok}
            {:error, err} -> {:halt, {:error, err}}
          end
        end)

      case write_res do
        :ok ->
          ClientWritableCall.end_stream(writable)
          ClientWritableCall.response(writable)

        {:error, err} ->
          ClientWritableCall.cancel(writable)
          {:error, err}
      end
    end
  end

  defp execute_invoke(client, %ClientInterceptCall{method: %BidiStreamingMethod{}} = call) do
    with {:ok, %BidiDuplexCall{} = duplex} <- do_open_stream(client, call) do
      # Pump outbound enumerable asynchronously while caller reads inbound responses
      spawn(fn ->
        res =
          Enum.reduce_while(call.request, :ok, fn item, :ok ->
            case BidiDuplexCall.write(duplex, item) do
              :ok -> {:cont, :ok}
              {:error, err} -> {:halt, {:error, err}}
            end
          end)

        case res do
          :ok -> BidiDuplexCall.end_stream(duplex)
          {:error, _} -> BidiDuplexCall.cancel(duplex)
        end
      end)

      {:ok, %ServerStreamingCall{reader_pid: duplex.reader_pid}}
    end
  end

  defp execute_unary_with_retry(client, call, policy, attempt, max_attempts) do
    result = execute_unary_once(client, call)

    case result do
      {:ok, _} = ok ->
        ok

      {:error, %RpcError{code: code} = err} ->
        parent_cancelled =
          case Keyword.get(call.options, :parent_context) do
            %ServerCallContext{} = ctx -> ServerCallContext.cancelled?(ctx)
            _ -> false
          end

        if policy != nil and attempt < max_attempts and not parent_cancelled and
             code in policy.retryable_codes do
          backoff = RetryPolicy.backoff_ms(policy, attempt)
          if backoff > 0, do: Process.sleep(backoff)
          execute_unary_with_retry(client, call, policy, attempt + 1, max_attempts)
        else
          {:error, err}
        end
    end
  end

  defp execute_unary_once(client, call) do
    with {:ok, req_codec} <- resolve_req_codec(client, call.options),
         {:ok, deadline_ms} <- resolve_deadline(call.options),
         {:ok, req_frame} <-
           encode_request_frame(call.method, call.request, req_codec, client.config),
         {:ok, %{conn_pid: conn_pid, stream_id: stream_id, reader_pid: reader_pid}} <-
           start_h2_call(client, call, req_codec, deadline_ms, false) do
      HTTP2Connection.send_data(conn_pid, stream_id, req_frame, true)

      case StreamReader.next_item(reader_pid) do
        {:item, value} ->
          case StreamReader.next_item(reader_pid) do
            :eof -> {:ok, value}
            {:error, err} -> {:error, err}
            {:item, _} -> {:ok, value}
          end

        :eof ->
          {:error,
           RpcError.new(:internal, "Server closed stream without sending a response message")}

        {:error, err} ->
          {:error, err}
      end
    end
  end

  defp do_open_stream(client, call) do
    with {:ok, req_codec} <- resolve_req_codec(client, call.options),
         {:ok, deadline_ms} <- resolve_deadline(call.options),
         {:ok, %{conn_pid: conn_pid, stream_id: stream_id, reader_pid: reader_pid}} <-
           start_h2_call(client, call, req_codec, deadline_ms, false) do
      base_fields = [
        conn_pid: conn_pid,
        stream_id: stream_id,
        reader_pid: reader_pid,
        method: call.method,
        req_codec: req_codec,
        max_send_message_bytes: client.config.max_send_message_bytes,
        min_compression_bytes: client.config.min_compression_bytes
      ]

      case call.method do
        %RequestStreamingMethod{} -> {:ok, struct!(ClientWritableCall, base_fields)}
        %BidiStreamingMethod{} -> {:ok, struct!(BidiDuplexCall, base_fields)}
      end
    end
  end

  defp start_h2_call(client, call, req_codec, deadline_ms, end_stream) do
    parent_ctx = Keyword.get(call.options, :parent_context)

    if match?(%ServerCallContext{}, parent_ctx) and ServerCallContext.cancelled?(parent_ctx) do
      reason = ServerCallContext.cancel_reason(parent_ctx)
      code = if reason == :deadline_exceeded, do: :deadline_exceeded, else: :cancelled
      {:error, RpcError.new(code, "Parent context already cancelled")}
    else
      wait_for_ready = Keyword.get(call.options, :wait_for_ready, client.config.wait_for_ready)

      with {:ok, ep, conn_pid} <-
             acquire_session_with_wfr(client, wait_for_ready, deadline_ms, parent_ctx) do
        keep =
          Keyword.get(
            call.options,
            :keep_unrecognized_values,
            client.config.keep_unrecognized_values
          )

        {:ok, reader_pid} =
          StreamReader.start(
            method: call.method,
            codecs: client.config.codecs,
            keep_unrecognized_values: keep,
            max_receive_message_bytes: client.config.max_receive_message_bytes,
            on_headers: Keyword.get(call.options, :on_headers),
            on_trailers: Keyword.get(call.options, :on_trailers),
            deadline_epoch_ms: deadline_ms
          )

        if match?(%ServerCallContext{}, parent_ctx) do
          ServerCallContext.on_cancel(parent_ctx, fn ->
            reason = ServerCallContext.cancel_reason(parent_ctx) || :cancelled
            StreamReader.cancel(reader_pid, reason)
          end)
        end

        h2_headers =
          build_h2_request_headers(
            ep,
            call.method,
            call.headers,
            req_codec,
            client.config.codecs,
            deadline_ms
          )

        case HTTP2Connection.open_stream(conn_pid, h2_headers, end_stream, reader_pid) do
          {:ok, stream_id} ->
            :ok = StreamReader.attach_stream(reader_pid, conn_pid, stream_id)
            {:ok, %{conn_pid: conn_pid, stream_id: stream_id, reader_pid: reader_pid}}

          {:error, reason} ->
            StreamReader.cancel(reader_pid, :cancelled)

            {:error,
             RpcError.new(:unavailable, "Failed to open HTTP/2 stream: #{inspect(reason)}")}
        end
      end
    end
  end

  defp acquire_session_with_wfr(client, wait_for_ready, deadline_ms, parent_ctx, backoff \\ 50) do
    cond do
      match?(%ServerCallContext{}, parent_ctx) and ServerCallContext.cancelled?(parent_ctx) ->
        reason = ServerCallContext.cancel_reason(parent_ctx)
        code = if reason == :deadline_exceeded, do: :deadline_exceeded, else: :cancelled
        {:error, RpcError.new(code, "Parent context cancelled")}

      deadline_ms != nil and System.system_time(:millisecond) >= deadline_ms ->
        {:error,
         RpcError.new(:deadline_exceeded, "Deadline exceeded waiting for ready connection")}

      true ->
        timeout =
          if deadline_ms do
            max(min(deadline_ms - System.system_time(:millisecond), 5_000), 50)
          else
            5_000
          end

        case GenServer.call(client.pool_pid, {:acquire_session, timeout}, timeout + 5_000) do
          {:ok, ep, conn_pid} ->
            {:ok, ep, conn_pid}

          {:error, reason} ->
            if wait_for_ready do
              sleep_ms =
                if deadline_ms do
                  min(backoff, max(deadline_ms - System.system_time(:millisecond), 0))
                else
                  backoff
                end

              if sleep_ms > 0, do: Process.sleep(sleep_ms)

              acquire_session_with_wfr(
                client,
                wait_for_ready,
                deadline_ms,
                parent_ctx,
                min(backoff * 2, 1_000)
              )
            else
              {:error, RpcError.new(:unavailable, "Failed to connect: #{inspect(reason)}")}
            end
        end
    end
  catch
    :exit, _ -> {:error, RpcError.new(:unavailable, "Client closed")}
  end

  defp build_h2_request_headers(ep, method, user_headers, req_codec, codecs, deadline_ms) do
    encoded_name = URI.encode(method.name)
    base_path = ep.base_path
    path = "#{base_path}/#{encoded_name}:#{method.number}"
    authority = format_authority(ep.authority_host, ep.port, ep.scheme)

    hdrs =
      Headers.empty()
      |> Headers.set("content-type", "application/skir")
      |> Headers.set("skir-encoding", req_codec.name)
      |> Headers.set("skir-accept-encoding", Compression.accept_encoding_header(codecs))
      |> Headers.overridden_with(user_headers)

    hdrs =
      if deadline_ms do
        rem_ms = max(deadline_ms - System.system_time(:millisecond), 1)
        Headers.set(hdrs, "skir-timeout", Timeout.format_ms(rem_ms))
      else
        hdrs
      end

    pseudo = [
      {":method", "POST"},
      {":scheme", ep.scheme},
      {":authority", authority},
      {":path", path}
    ]

    pseudo ++ Headers.entries(hdrs)
  end

  defp encode_request_frame(method, request, req_codec, config) do
    case Skir.encode_json(method.request, request) do
      {:ok, json} ->
        Framing.encode_message_frame(json, req_codec,
          max_send_message_bytes: config.max_send_message_bytes,
          min_compression_bytes: config.min_compression_bytes
        )

      {:error, err} ->
        {:error,
         RpcError.new(:invalid_argument, "Failed to encode request: " <> Exception.message(err))}
    end
  end

  defp resolve_req_codec(client, opts) do
    name = Keyword.get(opts, :request_compression, client.config.request_compression)
    Compression.fetch_codec(client.config.codecs, name)
  end

  defp resolve_deadline(opts) do
    now = System.system_time(:millisecond)

    from_timeout =
      case Keyword.get(opts, :timeout_ms) do
        nil -> nil
        ms when is_integer(ms) -> now + ms
      end

    from_deadline = Keyword.get(opts, :deadline_ms)

    from_parent =
      case Keyword.get(opts, :parent_context) do
        %ServerCallContext{deadline_epoch_ms: dl} when is_integer(dl) -> dl
        _ -> nil
      end

    candidates = Enum.reject([from_timeout, from_deadline, from_parent], &is_nil/1)

    case candidates do
      [] ->
        {:ok, nil}

      list ->
        dl = Enum.min(list)

        if dl <= now do
          {:error, RpcError.new(:deadline_exceeded, "Deadline already exceeded")}
        else
          {:ok, dl}
        end
    end
  end

  defp run_client_interceptors([], call, terminal), do: terminal.(call)

  defp run_client_interceptors([interceptor | rest], call, terminal) do
    interceptor.(call, fn next_call ->
      run_client_interceptors(rest, next_call, terminal)
    end)
  end

  # --- Pool & DNS GenServer ---

  @impl GenServer
  def init(config) do
    {:ok, _} = Application.ensure_all_started(:ssl)

    endpoints =
      case config.target_spec do
        {:static, eps} -> eps
        {:dns, dns_spec} -> resolve_dns_endpoints(dns_spec, config.dns_resolver)
      end

    refresh_timer =
      case config.target_spec do
        {:dns, _} ->
          if config.dns_refresh_interval_ms > 0 do
            Process.send_after(self(), :refresh_dns, config.dns_refresh_interval_ms)
          end

        _ ->
          nil
      end

    state = %{
      config: config,
      endpoints: endpoints,
      rr_index: 0,
      # ep_key => [conn_pid]
      sessions: %{},
      refresh_timer: refresh_timer,
      closed: false
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:close, _from, state) do
    if state.refresh_timer, do: Process.cancel_timer(state.refresh_timer)

    state.sessions
    |> Map.values()
    |> List.flatten()
    |> Enum.each(&HTTP2Connection.close/1)

    {:stop, :normal, :ok, %{state | closed: true, sessions: %{}}}
  end

  def handle_call({:acquire_session, timeout_ms}, _from, state) do
    # Re-resolve DNS on demand if currently empty
    state =
      if state.endpoints == [] and match?({:dns, _}, state.config.target_spec) do
        {:dns, dns_spec} = state.config.target_spec
        %{state | endpoints: resolve_dns_endpoints(dns_spec, state.config.dns_resolver)}
      else
        state
      end

    case state.endpoints do
      [] ->
        {:reply, {:error, :no_endpoints}, state}

      eps ->
        {ordered, next_rr} =
          select_endpoint_order(eps, state.config.load_balancing_policy, state.rr_index)

        state = %{state | rr_index: next_rr}
        try_endpoints(ordered, timeout_ms, state, :no_endpoints)
    end
  end

  @impl GenServer
  def handle_info(:refresh_dns, %{closed: true} = state), do: {:noreply, state}

  def handle_info(:refresh_dns, state) do
    {:dns, dns_spec} = state.config.target_spec
    new_eps = resolve_dns_endpoints(dns_spec, state.config.dns_resolver)

    state =
      if new_eps != [] do
        new_keys = MapSet.new(new_eps, &endpoint_key/1)

        # Drain/close sessions for removed endpoints only; keep healthy sessions for unchanged ones
        kept_sessions =
          Enum.reduce(state.sessions, %{}, fn {k, conns}, acc ->
            if MapSet.member?(new_keys, k) do
              Map.put(acc, k, conns)
            else
              Enum.each(conns, &HTTP2Connection.send_goaway/1)
              acc
            end
          end)

        %{state | endpoints: new_eps, sessions: kept_sessions}
      else
        state
      end

    timer =
      if state.config.dns_refresh_interval_ms > 0 do
        Process.send_after(self(), :refresh_dns, state.config.dns_refresh_interval_ms)
      end

    {:noreply, %{state | refresh_timer: timer}}
  end

  def handle_info({:h2_session_closed, conn_pid}, state) do
    sessions =
      Map.new(state.sessions, fn {k, conns} ->
        {k, List.delete(conns, conn_pid)}
      end)

    {:noreply, %{state | sessions: sessions}}
  end

  def handle_info({:h2_session_goaway, conn_pid}, state) do
    # Remove draining session from pool so new calls don't pick it, while open streams finish
    sessions =
      Map.new(state.sessions, fn {k, conns} ->
        {k, List.delete(conns, conn_pid)}
      end)

    {:noreply, %{state | sessions: sessions}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    sessions =
      Map.new(state.sessions, fn {k, conns} ->
        {k, List.delete(conns, pid)}
      end)

    {:noreply, %{state | sessions: sessions}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp try_endpoints([], _timeout_ms, state, last_err), do: {:reply, {:error, last_err}, state}

  defp try_endpoints([ep | rest], timeout_ms, state, _last_err) do
    case get_or_open_session(ep, timeout_ms, state) do
      {:ok, conn_pid, new_state} ->
        {:reply, {:ok, ep, conn_pid}, new_state}

      {:error, reason, new_state} ->
        try_endpoints(rest, timeout_ms, new_state, reason)
    end
  end

  defp get_or_open_session(ep, timeout_ms, state) do
    key = endpoint_key(ep)
    existing = Map.get(state.sessions, key, [])

    # Find an existing healthy session with available concurrent stream capacity
    usable =
      Enum.find(existing, fn conn_pid ->
        Process.alive?(conn_pid) and
          case HTTP2Connection.status(conn_pid) do
            {:ok,
             %{
               draining: false,
               closed: false,
               active_streams: active,
               max_concurrent_streams: max
             }} ->
              active < max

            _ ->
              false
          end
      end)

    cond do
      usable != nil ->
        {:ok, usable, state}

      length(existing) < state.config.max_sessions_per_endpoint ->
        case open_new_h2_session(ep, timeout_ms, state.config) do
          {:ok, conn_pid} ->
            Process.monitor(conn_pid)
            sessions = Map.put(state.sessions, key, existing ++ [conn_pid])
            {:ok, conn_pid, %{state | sessions: sessions}}

          {:error, reason} ->
            {:error, reason, state}
        end

      true ->
        # All sessions at max_sessions_per_endpoint; reuse first alive one
        case Enum.find(existing, &Process.alive?/1) do
          nil ->
            case open_new_h2_session(ep, timeout_ms, state.config) do
              {:ok, conn_pid} ->
                Process.monitor(conn_pid)
                sessions = Map.put(state.sessions, key, [conn_pid])
                {:ok, conn_pid, %{state | sessions: sessions}}

              {:error, reason} ->
                {:error, reason, state}
            end

          conn_pid ->
            {:ok, conn_pid, state}
        end
    end
  end

  defp open_new_h2_session(ep, timeout_ms, config) do
    pool_pid = self()
    host_charlist = String.to_charlist(ep.connect_host)

    {transport, connect_res} =
      if ep.scheme == "https" do
        ssl_opts = build_client_ssl_opts(config.tls, ep.authority_host)
        {:ssl, :ssl.connect(host_charlist, ep.port, ssl_opts, timeout_ms)}
      else
        tcp_opts = [:binary, packet: :raw, active: false, nodelay: true]
        {:gen_tcp, :gen_tcp.connect(host_charlist, ep.port, tcp_opts, timeout_ms)}
      end

    case connect_res do
      {:ok, socket} ->
        case HTTP2Connection.start_client(socket, transport,
               keepalive_interval_ms: config.keepalive_interval_ms,
               keepalive_timeout_ms: config.keepalive_timeout_ms,
               on_goaway: fn pid, _code -> send(pool_pid, {:h2_session_goaway, pid}) end,
               on_close: fn pid -> send(pool_pid, {:h2_session_closed, pid}) end
             ) do
          {:ok, conn_pid} ->
            res =
              case transport do
                :gen_tcp -> :gen_tcp.controlling_process(socket, conn_pid)
                :ssl -> :ssl.controlling_process(socket, conn_pid)
              end

            case res do
              :ok ->
                HTTP2Connection.activate(conn_pid)
                {:ok, conn_pid}

              {:error, reason} ->
                HTTP2Connection.close(conn_pid)
                {:error, reason}
            end

          {:error, reason} ->
            if transport == :ssl, do: :ssl.close(socket), else: :gen_tcp.close(socket)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp build_client_ssl_opts(tls, sni_host) do
    tls_kw =
      cond do
        is_nil(tls) -> []
        is_map(tls) -> Map.to_list(tls)
        is_list(tls) -> tls
      end

    base = [
      :binary,
      packet: :raw,
      active: false,
      nodelay: true,
      alpn_advertised_protocols: ["h2"]
    ]

    sni = Keyword.get(tls_kw, :server_name_indication, String.to_charlist(sni_host))
    verify = Keyword.get(tls_kw, :verify, :verify_peer)

    ca_opts =
      cond do
        Keyword.has_key?(tls_kw, :cacertfile) ->
          [cacertfile: String.to_charlist(to_string(tls_kw[:cacertfile]))]

        Keyword.has_key?(tls_kw, :cacerts) ->
          [cacerts: tls_kw[:cacerts]]

        verify == :verify_peer ->
          [cacerts: :public_key.cacerts_get()]

        true ->
          []
      end

    client_cert_opts =
      []
      |> maybe_put_ssl(:certfile, Keyword.get(tls_kw, :certfile))
      |> maybe_put_ssl(:keyfile, Keyword.get(tls_kw, :keyfile))
      |> maybe_put_ssl(:cert, Keyword.get(tls_kw, :cert))
      |> maybe_put_ssl(:key, Keyword.get(tls_kw, :key))

    verify_opts =
      if verify == :verify_peer do
        [
          verify: :verify_peer,
          server_name_indication: sni,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]
      else
        [verify: :verify_none]
      end

    base ++ verify_opts ++ ca_opts ++ client_cert_opts
  end

  defp maybe_put_ssl(opts, _key, nil), do: opts

  defp maybe_put_ssl(opts, key, val) when is_binary(val) and key in [:certfile, :keyfile],
    do: [{key, String.to_charlist(val)} | opts]

  defp maybe_put_ssl(opts, key, val), do: [{key, val} | opts]

  defp select_endpoint_order(eps, :pick_first, rr_index), do: {eps, rr_index}

  defp select_endpoint_order(eps, :round_robin, rr_index) do
    len = length(eps)
    idx = rem(rr_index, len)
    {head, tail} = Enum.split(eps, idx)
    {tail ++ head, rr_index + 1}
  end

  # --- Target & DNS Parsing ---

  defp parse_target(url) when is_binary(url) do
    cond do
      String.starts_with?(url, "dns:///") ->
        parse_dns_target(String.replace_prefix(url, "dns:///", ""), "http")

      String.starts_with?(url, "dns+https:///") ->
        parse_dns_target(String.replace_prefix(url, "dns+https:///", ""), "https")

      String.starts_with?(url, "dnss:///") ->
        parse_dns_target(String.replace_prefix(url, "dnss:///", ""), "https")

      true ->
        with {:ok, ep} <- parse_http_url(url) do
          {:ok, {:static, [ep]}}
        end
    end
  end

  defp parse_target(urls) when is_list(urls) and urls != [] do
    results = Enum.map(urls, &parse_http_url/1)

    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> {:ok, {:static, Enum.map(results, fn {:ok, ep} -> ep end)}}
      {:error, _} = err -> err
    end
  end

  defp parse_target(other), do: {:error, "invalid target: #{inspect(other)}"}

  defp parse_dns_target(rest, scheme) do
    uri = URI.parse("#{scheme}://#{rest}")

    if is_binary(uri.host) and uri.host != "" do
      port = uri.port || if(scheme == "https", do: 443, else: 80)
      base_path = normalize_base_path(uri.path || "")
      {:ok, {:dns, %{scheme: scheme, host: uri.host, port: port, base_path: base_path}}}
    else
      {:error, "invalid DNS target: #{rest}"}
    end
  end

  defp parse_http_url(url) when is_binary(url) do
    cond do
      String.contains?(url, "?") ->
        {:error, "URL must not contain a query string: #{url}"}

      String.contains?(url, "#") ->
        {:error, "URL must not contain a fragment: #{url}"}

      true ->
        uri = URI.parse(url)

        if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
          port = uri.port || if(uri.scheme == "https", do: 443, else: 80)

          {:ok,
           %{
             scheme: uri.scheme,
             connect_host: uri.host,
             authority_host: uri.host,
             port: port,
             base_path: normalize_base_path(uri.path || "")
           }}
        else
          {:error, "invalid HTTP(S) URL: #{url}"}
        end
    end
  end

  defp resolve_dns_endpoints(
         %{scheme: scheme, host: host, port: port, base_path: base_path},
         resolver
       ) do
    case resolver.(host) do
      {:ok, addrs} when is_list(addrs) ->
        Enum.map(addrs, fn addr ->
          {connect_host, ep_port} = parse_resolved_addr(addr, port)

          %{
            scheme: scheme,
            connect_host: connect_host,
            authority_host: host,
            port: ep_port,
            base_path: base_path
          }
        end)

      _ ->
        []
    end
  end

  defp parse_resolved_addr(addr, default_port) when is_binary(addr) do
    case String.split(addr, ":") do
      [ip, port_str] ->
        case Integer.parse(port_str) do
          {p, ""} -> {ip, p}
          _ -> {addr, default_port}
        end

      _ ->
        {addr, default_port}
    end
  end

  defp default_dns_resolver(host) do
    case :inet.getaddrs(String.to_charlist(host), :inet) do
      {:ok, ips} -> {:ok, Enum.map(ips, fn ip -> to_string(:inet.ntoa(ip)) end)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp endpoint_key(ep), do: "#{ep.scheme}://#{ep.connect_host}:#{ep.port}#{ep.base_path}"

  defp format_authority(host, port, scheme) do
    default_port = if scheme == "https", do: 443, else: 80
    h = if String.contains?(host, ":"), do: "[#{host}]", else: host
    if port == default_port, do: h, else: "#{h}:#{port}"
  end

  defp normalize_base_path(""), do: ""
  defp normalize_base_path("/"), do: ""

  defp normalize_base_path(path) do
    p = String.trim_trailing(path, "/")
    if String.starts_with?(p, "/"), do: p, else: "/" <> p
  end

  defp validate_client_opts!(opts) do
    allowed = [
      :default_headers,
      :keep_unrecognized_values,
      :request_compression,
      :min_compression_bytes,
      :codecs,
      :max_receive_message_bytes,
      :max_send_message_bytes,
      :max_sessions_per_endpoint,
      :load_balancing_policy,
      :dns_resolver,
      :dns_refresh_interval_ms,
      :wait_for_ready,
      :keepalive_interval_ms,
      :keepalive_timeout_ms,
      :retry_policy,
      :interceptors,
      :tls
    ]

    Enum.each(opts, fn {k, _v} ->
      unless k in allowed do
        raise ArgumentError, "unknown SkirRpc.StreamingRpcClient option: #{inspect(k)}"
      end
    end)

    lb = Keyword.get(opts, :load_balancing_policy, :round_robin)

    unless lb in [:round_robin, :pick_first] do
      raise ArgumentError, "load_balancing_policy must be :round_robin or :pick_first"
    end
  end
end
