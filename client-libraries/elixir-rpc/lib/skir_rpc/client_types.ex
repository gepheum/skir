defmodule SkirRpc.RetryPolicy do
  @moduledoc """
  Opt-in retry policy for unary RPCs on `SkirRpc.StreamingRpcClient`.

  ## Defaults
  - `:max_attempts` — `3`
  - `:initial_backoff_ms` — `100`
  - `:max_backoff_ms` — `5_000`
  - `:backoff_multiplier` — `2.0`
  - `:jitter` — `0.2` (+/-20%)
  - `:retryable_codes` — `[:unavailable]`
  """

  alias Skir.RpcErrorCode

  defstruct max_attempts: 3,
            initial_backoff_ms: 100,
            max_backoff_ms: 5_000,
            backoff_multiplier: 2.0,
            jitter: 0.2,
            retryable_codes: [:unavailable]

  @type t :: %__MODULE__{
          max_attempts: pos_integer(),
          initial_backoff_ms: non_neg_integer(),
          max_backoff_ms: non_neg_integer(),
          backoff_multiplier: number(),
          jitter: float(),
          retryable_codes: [RpcErrorCode.t()]
        }

  @doc "Creates a `%SkirRpc.RetryPolicy{}` from a keyword list or map."
  @spec new(keyword() | map()) :: t()
  def new(opts \\ [])
  def new(%__MODULE__{} = policy), do: policy
  def new(opts) when is_list(opts), do: struct!(__MODULE__, opts)
  def new(opts) when is_map(opts), do: struct!(__MODULE__, opts)

  @doc false
  def backoff_ms(%__MODULE__{} = policy, attempt) when attempt >= 1 do
    base = policy.initial_backoff_ms * :math.pow(policy.backoff_multiplier, attempt - 1)
    capped = min(base, policy.max_backoff_ms * 1.0)
    jitter_factor = 1.0 + (:rand.uniform() * 2.0 - 1.0) * policy.jitter
    max(round(capped * jitter_factor), 0)
  end
end

defmodule SkirRpc.ClientInterceptCall do
  @moduledoc """
  Call descriptor passed to `SkirRpc.StreamingRpcClient` interceptors.

  An interceptor is a 2-arity function `fn call, next -> ... end` where `call` is
  `%SkirRpc.ClientInterceptCall{}` and `next.(call)` invokes the next interceptor or
  executes the underlying RPC.
  """

  alias Skir.{AnyMethod, Headers}

  @enforce_keys [:method, :headers, :options]
  defstruct [:method, :headers, :options, :request]

  @type t :: %__MODULE__{
          method: AnyMethod.t(),
          headers: Headers.t(),
          options: keyword(),
          request: term()
        }

  @doc "Returns an updated `%ClientInterceptCall{}` with header `key` set to `value`."
  @spec with_header(t(), String.t(), String.t()) :: t()
  def with_header(%__MODULE__{} = call, key, value) do
    %{call | headers: Headers.set(call.headers, key, value)}
  end

  @doc "Returns an updated `%ClientInterceptCall{}` with `headers` overriding existing headers."
  @spec with_headers(t(), Headers.header_input()) :: t()
  def with_headers(%__MODULE__{} = call, headers) do
    %{call | headers: Headers.overridden_with(call.headers, headers)}
  end
end

defmodule SkirRpc.StreamReader do
  @moduledoc false
  # Background GenServer owning an HTTP/2 client stream's inbound response frames,
  # decoding headers, messages, and terminal 0x02 EOS envelopes.

  use GenServer

  alias Skir.{Headers, RpcError, RpcErrorCode}
  alias SkirRpc.{Compression, Framing, HTTP2, HTTP2Connection}

  defstruct [
    :conn_pid,
    :stream_id,
    :method,
    :codecs,
    :keep_unrecognized_values,
    :max_receive_message_bytes,
    :on_headers,
    :on_trailers,
    :deadline_timer,
    resp_codec: nil,
    http_status: nil,
    response_headers: %Headers{},
    response_trailers: %Headers{},
    headers_received: false,
    eos_received: false,
    done: false,
    error: nil,
    decoder: nil,
    non_framed_body: <<>>,
    # Queue of {:item, value} | :eof | {:error, RpcError.t()}
    items: :queue.new(),
    waiters: :queue.new(),
    header_waiters: [],
    trailer_waiters: []
  ]

  def start(opts) do
    GenServer.start(__MODULE__, opts)
  end

  def attach_stream(reader_pid, conn_pid, stream_id) do
    GenServer.call(reader_pid, {:attach_stream, conn_pid, stream_id}, 5_000)
  end

  def next_item(reader_pid, timeout \\ :infinity) do
    GenServer.call(reader_pid, :next_item, timeout)
  catch
    :exit, _ -> {:error, RpcError.new(:cancelled, "Stream closed")}
  end

  def await_headers(reader_pid, timeout \\ 30_000) do
    GenServer.call(reader_pid, :await_headers, timeout)
  catch
    :exit, _ -> {:error, RpcError.new(:cancelled, "Stream closed")}
  end

  def await_trailers(reader_pid, timeout \\ 30_000) do
    GenServer.call(reader_pid, :await_trailers, timeout)
  catch
    :exit, _ -> {:error, RpcError.new(:cancelled, "Stream closed")}
  end

  def cancel(reader_pid, reason \\ :cancelled) do
    GenServer.cast(reader_pid, {:cancel, reason})
  end

  @impl GenServer
  def init(opts) do
    max_recv = Keyword.get(opts, :max_receive_message_bytes, 4_194_304)
    deadline_ms = Keyword.get(opts, :deadline_epoch_ms)

    deadline_timer =
      if deadline_ms do
        remaining = max(deadline_ms - System.system_time(:millisecond), 0)
        Process.send_after(self(), :deadline_exceeded, remaining)
      else
        nil
      end

    state = %__MODULE__{
      method: Keyword.fetch!(opts, :method),
      codecs: Keyword.fetch!(opts, :codecs),
      keep_unrecognized_values: Keyword.get(opts, :keep_unrecognized_values, true),
      max_receive_message_bytes: max_recv,
      on_headers: Keyword.get(opts, :on_headers),
      on_trailers: Keyword.get(opts, :on_trailers),
      deadline_timer: deadline_timer,
      decoder: Framing.Decoder.new(max_receive_message_bytes: max_recv)
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:attach_stream, conn_pid, stream_id}, _from, state) do
    {:reply, :ok, %{state | conn_pid: conn_pid, stream_id: stream_id}}
  end

  def handle_call(:next_item, from, state) do
    case :queue.out(state.items) do
      {{:value, item}, rest} ->
        {:reply, item, %{state | items: rest}}

      {:empty, _} ->
        if state.done do
          reply = if state.error, do: {:error, state.error}, else: :eof
          {:reply, reply, state}
        else
          {:noreply, %{state | waiters: :queue.in(from, state.waiters)}}
        end
    end
  end

  def handle_call(:await_headers, from, state) do
    if state.headers_received or state.done do
      {:reply, {:ok, state.response_headers}, state}
    else
      {:noreply, %{state | header_waiters: [from | state.header_waiters]}}
    end
  end

  def handle_call(:await_trailers, from, state) do
    if state.done do
      {:reply, {:ok, state.response_trailers}, state}
    else
      {:noreply, %{state | trailer_waiters: [from | state.trailer_waiters]}}
    end
  end

  @impl GenServer
  def handle_cast({:cancel, reason}, state) do
    if not state.done do
      if state.conn_pid && state.stream_id do
        HTTP2Connection.send_rst_stream(state.conn_pid, state.stream_id, HTTP2.error_cancel())
      end

      code = if reason == :deadline_exceeded, do: :deadline_exceeded, else: :cancelled

      err =
        RpcError.new(code, "RPC #{code}",
          headers: state.response_headers,
          trailers: state.response_trailers
        )

      {:noreply, finish_with_error(state, err)}
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info(:deadline_exceeded, state) do
    if not state.done do
      if state.conn_pid && state.stream_id do
        HTTP2Connection.send_rst_stream(state.conn_pid, state.stream_id, HTTP2.error_cancel())
      end

      err =
        RpcError.new(:deadline_exceeded, "Deadline exceeded",
          headers: state.response_headers,
          trailers: state.response_trailers
        )

      {:noreply, finish_with_error(state, err)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:h2_headers, _sid, raw_headers, end_stream}, state) do
    {status, hdrs} =
      Enum.reduce(raw_headers, {nil, Headers.empty()}, fn
        {":status", val}, {_st, acc} -> {String.to_integer(val), acc}
        {":" <> _, _}, acc -> acc
        {k, v}, {st, acc} -> {st, Headers.append(acc, k, v)}
      end)

    state =
      if not state.headers_received do
        enc = Headers.get_first(hdrs, "skir-encoding")

        resp_codec =
          case Compression.fetch_codec(state.codecs, enc) do
            {:ok, c} -> c
            {:error, _} -> Map.fetch!(state.codecs, "identity")
          end

        if is_function(state.on_headers, 1), do: safe_call(state.on_headers, hdrs)
        Enum.each(state.header_waiters, &GenServer.reply(&1, {:ok, hdrs}))

        %{
          state
          | http_status: status || 200,
            response_headers: hdrs,
            resp_codec: resp_codec,
            headers_received: true,
            header_waiters: []
        }
      else
        # Trailing HTTP/2 HEADERS frame (if any)
        %{state | response_trailers: Headers.overridden_with(state.response_trailers, hdrs)}
      end

    if end_stream do
      {:noreply, handle_stream_eof(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:h2_data, _sid, data, end_stream}, state) do
    state =
      if state.done do
        state
      else
        if state.http_status == 200 and framed_content_type?(state.response_headers) do
          process_framed_data(state, data)
        else
          %{state | non_framed_body: state.non_framed_body <> data}
        end
      end

    if end_stream and not state.done do
      {:noreply, handle_stream_eof(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:h2_rst_stream, _sid, error_code}, state) do
    if state.done do
      {:noreply, state}
    else
      code = if error_code == HTTP2.error_cancel(), do: :cancelled, else: :internal

      err =
        RpcError.new(code, "Stream reset by peer (error_code=#{error_code})",
          headers: state.response_headers
        )

      {:noreply, finish_with_error(state, err)}
    end
  end

  def handle_info({:h2_closed, _sid, reason}, state) do
    if state.done do
      {:noreply, state}
    else
      err =
        RpcError.new(:unavailable, "HTTP/2 connection closed: #{inspect(reason)}",
          headers: state.response_headers
        )

      {:noreply, finish_with_error(state, err)}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp process_framed_data(state, data) do
    case Framing.Decoder.feed(state.decoder, data) do
      {:ok, frames, next_dec} ->
        state = %{state | decoder: next_dec}

        Enum.reduce_while(frames, state, fn frame, acc ->
          case handle_decoded_frame(frame, acc) do
            {:ok, next} -> {:cont, next}
            {:done, next} -> {:halt, next}
          end
        end)

      {:error, %RpcError{} = err} ->
        finish_with_error(state, %{err | headers: state.response_headers})
    end
  end

  defp handle_decoded_frame(frame, state) do
    case Framing.decompress_frame(frame, state.resp_codec, state.max_receive_message_bytes) do
      {:error, %RpcError{} = err} ->
        {:done, finish_with_error(state, %{err | headers: state.response_headers})}

      {:ok, raw} ->
        if frame.end_stream do
          case Framing.decode_eos_payload(raw) do
            {:ok, %{code: :ok, trailers: trailers}} ->
              merged_trailers = Headers.overridden_with(state.response_trailers, trailers)
              state = %{state | eos_received: true, response_trailers: merged_trailers}
              {:done, finish_ok(state)}

            {:ok, %{code: code, message: msg, details: details, trailers: trailers}} ->
              merged_trailers = Headers.overridden_with(state.response_trailers, trailers)

              err =
                RpcError.new(code, msg,
                  headers: state.response_headers,
                  trailers: merged_trailers,
                  details: details,
                  status_code: state.http_status
                )

              {:done,
               finish_with_error(
                 %{state | eos_received: true, response_trailers: merged_trailers},
                 err
               )}

            {:error, %RpcError{} = err} ->
              {:done, finish_with_error(state, %{err | headers: state.response_headers})}
          end
        else
          policy = if state.keep_unrecognized_values, do: :preserve, else: :discard

          case Skir.decode(state.method.response, raw,
                 unknown_fields: policy,
                 max_bytes: state.max_receive_message_bytes
               ) do
            {:ok, val} ->
              {:ok, push_item(state, {:item, val})}

            {:error, err} ->
              rpc_err =
                RpcError.new(:internal, "Failed to decode response: " <> Exception.message(err),
                  headers: state.response_headers
                )

              {:done, finish_with_error(state, rpc_err)}
          end
        end
    end
  end

  defp handle_stream_eof(state) do
    cond do
      state.done ->
        state

      state.eos_received ->
        finish_ok(state)

      state.http_status != 200 or not framed_content_type?(state.response_headers) ->
        err =
          decode_header_fallback_error(
            state.http_status || 500,
            state.response_headers,
            state.non_framed_body
          )

        finish_with_error(state, err)

      true ->
        case Framing.Decoder.finish(state.decoder) do
          {:error, %RpcError{} = err} ->
            finish_with_error(state, %{err | headers: state.response_headers})

          :ok ->
            # Check fallback skir-status header if server didn't send 0x02 EOS
            case Headers.get_first(state.response_headers, "skir-status") do
              nil ->
                finish_with_error(
                  state,
                  RpcError.new(:internal, "Stream ended without End-Of-Stream frame",
                    headers: state.response_headers
                  )
                )

              raw when raw in ["0", "ok", "OK"] ->
                finish_ok(state)

              _ ->
                err =
                  decode_header_fallback_error(
                    state.http_status,
                    state.response_headers,
                    state.non_framed_body
                  )

                finish_with_error(state, err)
            end
        end
    end
  end

  defp decode_header_fallback_error(status, headers, body) do
    code =
      case Headers.get_first(headers, "skir-status") do
        nil ->
          RpcErrorCode.from_http_status(status)

        raw ->
          case RpcErrorCode.from_string(raw) do
            {:ok, c} -> c
            :error -> RpcErrorCode.from_http_status(status)
          end
      end

    message =
      case Headers.get_first(headers, "skir-message") do
        nil -> if byte_size(body) > 0, do: body, else: "HTTP status #{status}"
        encoded -> URI.decode(encoded)
      end

    raw_details =
      Headers.get_first(headers, "skir-status-details-bin") ||
        Headers.get_first(headers, "skir-error-details-bin")

    details =
      case raw_details do
        nil ->
          []

        encoded ->
          case RpcError.decode_details_base64(encoded) do
            {:ok, d} -> d
            {:error, _} -> []
          end
      end

    RpcError.new(code, message, headers: headers, details: details, status_code: status)
  end

  defp push_item(state, item) do
    case :queue.out(state.waiters) do
      {{:value, waiter}, rest_waiters} ->
        GenServer.reply(waiter, item)
        %{state | waiters: rest_waiters}

      {:empty, _} ->
        %{state | items: :queue.in(item, state.items)}
    end
  end

  defp finish_ok(state) do
    if state.deadline_timer, do: Process.cancel_timer(state.deadline_timer)

    if is_function(state.on_trailers, 1),
      do: safe_call(state.on_trailers, state.response_trailers)

    Enum.each(state.header_waiters, &GenServer.reply(&1, {:ok, state.response_headers}))
    Enum.each(state.trailer_waiters, &GenServer.reply(&1, {:ok, state.response_trailers}))
    flush_waiters(state.waiters, :eof)

    %{state | done: true, waiters: :queue.new(), header_waiters: [], trailer_waiters: []}
  end

  defp finish_with_error(state, %RpcError{} = err) do
    if state.deadline_timer, do: Process.cancel_timer(state.deadline_timer)

    if is_function(state.on_trailers, 1),
      do: safe_call(state.on_trailers, state.response_trailers)

    Enum.each(state.header_waiters, &GenServer.reply(&1, {:ok, state.response_headers}))
    Enum.each(state.trailer_waiters, &GenServer.reply(&1, {:ok, state.response_trailers}))
    flush_waiters(state.waiters, {:error, err})

    %{
      state
      | done: true,
        error: err,
        waiters: :queue.new(),
        header_waiters: [],
        trailer_waiters: []
    }
  end

  defp flush_waiters(queue, reply) do
    case :queue.out(queue) do
      {{:value, waiter}, rest} ->
        GenServer.reply(waiter, reply)
        flush_waiters(rest, reply)

      {:empty, _} ->
        :ok
    end
  end

  defp framed_content_type?(headers) do
    ct = Headers.get_first(headers, "content-type") || ""
    String.starts_with?(String.downcase(ct), "application/skir")
  end

  defp safe_call(fun, arg) do
    fun.(arg)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end

defmodule SkirRpc.ServerStreamingCall do
  @moduledoc """
  Handle for a response-streaming or stream-input bidirectional RPC call.

  Implements `Enumerable` so you can iterate with `Enum.to_list/1`, `Enum.take/2`,
  `Stream.each/2`, or `for msg <- call`. Exiting iteration early (e.g. `Enum.take(call, 1)`)
  automatically sends HTTP/2 `RST_STREAM(CANCEL)` to stop the server immediately.
  """

  alias Skir.Headers
  alias SkirRpc.StreamReader

  @enforce_keys [:reader_pid]
  defstruct [:reader_pid]

  @type t :: %__MODULE__{reader_pid: pid()}

  @doc "Blocks until initial response headers arrive and returns `{:ok, %Skir.Headers{}}`."
  @spec headers(t(), timeout()) :: {:ok, Headers.t()} | {:error, Skir.RpcError.t()}
  def headers(%__MODULE__{reader_pid: pid}, timeout \\ 30_000),
    do: StreamReader.await_headers(pid, timeout)

  @doc "Blocks until the stream completes and returns `{:ok, %Skir.Headers{}}` of trailing headers."
  @spec trailers(t(), timeout()) :: {:ok, Headers.t()} | {:error, Skir.RpcError.t()}
  def trailers(%__MODULE__{reader_pid: pid}, timeout \\ 30_000),
    do: StreamReader.await_trailers(pid, timeout)

  @doc "Cancels the stream immediately by sending HTTP/2 `RST_STREAM(CANCEL)`."
  @spec cancel(t()) :: :ok
  def cancel(%__MODULE__{reader_pid: pid}), do: StreamReader.cancel(pid, :cancelled)

  defimpl Enumerable do
    def count(_call), do: {:error, __MODULE__}
    def member?(_call, _val), do: {:error, __MODULE__}
    def slice(_call), do: {:error, __MODULE__}

    def reduce(_call, {:halt, acc}, _fun) do
      {:halted, acc}
    end

    def reduce(call, {:suspend, acc}, fun) do
      {:suspended, acc, &reduce(call, &1, fun)}
    end

    def reduce(%SkirRpc.ServerStreamingCall{reader_pid: pid} = call, {:cont, acc}, fun) do
      case StreamReader.next_item(pid) do
        {:item, value} ->
          case fun.(value, acc) do
            {:halt, next_acc} ->
              StreamReader.cancel(pid, :cancelled)
              {:halted, next_acc}

            next ->
              reduce(call, next, fun)
          end

        :eof ->
          {:done, acc}

        {:error, err} ->
          raise err
      end
    end
  end
end

defmodule SkirRpc.ClientWritableCall do
  @moduledoc """
  Imperative push-based handle for a request-streaming RPC returned by
  `SkirRpc.StreamingRpcClient.open_stream/3`.
  """

  alias Skir.{Headers, RpcError}
  alias SkirRpc.{Framing, HTTP2Connection, StreamReader}

  @enforce_keys [
    :conn_pid,
    :stream_id,
    :reader_pid,
    :method,
    :req_codec,
    :max_send_message_bytes,
    :min_compression_bytes
  ]
  defstruct [
    :conn_pid,
    :stream_id,
    :reader_pid,
    :method,
    :req_codec,
    :max_send_message_bytes,
    :min_compression_bytes
  ]

  @type t :: %__MODULE__{}

  @doc "Encodes and writes a request message onto the open HTTP/2 stream."
  @spec write(t(), term()) :: :ok | {:error, RpcError.t()}
  def write(%__MODULE__{} = call, message) do
    with {:ok, json} <- encode_req(call.method, message),
         {:ok, frame} <-
           Framing.encode_message_frame(json, call.req_codec,
             max_send_message_bytes: call.max_send_message_bytes,
             min_compression_bytes: call.min_compression_bytes
           ) do
      HTTP2Connection.send_data(call.conn_pid, call.stream_id, frame, false)
      :ok
    end
  end

  @doc "Half-closes the client request stream (`END_STREAM`) so the server can finalize its response."
  @spec end_stream(t()) :: :ok
  def end_stream(%__MODULE__{conn_pid: conn, stream_id: sid}) do
    HTTP2Connection.send_data(conn, sid, <<>>, true)
    :ok
  end

  @doc "Awaits the single unary response after `end_stream/1`."
  @spec response(t(), timeout()) :: {:ok, term()} | {:error, RpcError.t()}
  def response(%__MODULE__{reader_pid: pid}, timeout \\ :infinity) do
    case StreamReader.next_item(pid, timeout) do
      {:item, value} ->
        # Drain until EOS so trailers and terminal status are validated
        case StreamReader.next_item(pid, timeout) do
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

  @doc "Awaits initial response headers."
  @spec headers(t(), timeout()) :: {:ok, Headers.t()} | {:error, RpcError.t()}
  def headers(%__MODULE__{reader_pid: pid}, timeout \\ 30_000),
    do: StreamReader.await_headers(pid, timeout)

  @doc "Awaits trailing response headers."
  @spec trailers(t(), timeout()) :: {:ok, Headers.t()} | {:error, RpcError.t()}
  def trailers(%__MODULE__{reader_pid: pid}, timeout \\ 30_000),
    do: StreamReader.await_trailers(pid, timeout)

  @doc "Cancels the stream immediately via `RST_STREAM(CANCEL)`."
  @spec cancel(t()) :: :ok
  def cancel(%__MODULE__{reader_pid: pid}), do: StreamReader.cancel(pid, :cancelled)

  defp encode_req(method, msg) do
    case Skir.encode_json(method.request, msg) do
      {:ok, json} -> {:ok, json}
      {:error, err} -> {:error, RpcError.new(:invalid_argument, Exception.message(err))}
    end
  end
end

defmodule SkirRpc.BidiDuplexCall do
  @moduledoc """
  Full-duplex bidirectional streaming handle returned by
  `SkirRpc.StreamingRpcClient.open_stream/3` for `%Skir.BidiStreamingMethod{}`.

  Supports interleaved `write/2` and `end_stream/1` alongside reading responses via
  `recv/2` or `Enumerable` (`Enum.to_list/1`, `Enum.take/2`, `for msg <- call`).
  """

  alias Skir.{Headers, RpcError}
  alias SkirRpc.{Framing, HTTP2Connection, StreamReader}

  @enforce_keys [
    :conn_pid,
    :stream_id,
    :reader_pid,
    :method,
    :req_codec,
    :max_send_message_bytes,
    :min_compression_bytes
  ]
  defstruct [
    :conn_pid,
    :stream_id,
    :reader_pid,
    :method,
    :req_codec,
    :max_send_message_bytes,
    :min_compression_bytes
  ]

  @type t :: %__MODULE__{}

  @doc "Encodes and writes a request message onto the open bidi HTTP/2 stream."
  @spec write(t(), term()) :: :ok | {:error, RpcError.t()}
  def write(%__MODULE__{} = call, message) do
    with {:ok, json} <- encode_req(call.method, message),
         {:ok, frame} <-
           Framing.encode_message_frame(json, call.req_codec,
             max_send_message_bytes: call.max_send_message_bytes,
             min_compression_bytes: call.min_compression_bytes
           ) do
      HTTP2Connection.send_data(call.conn_pid, call.stream_id, frame, false)
      :ok
    end
  end

  @doc "Half-closes the client outbound side (`END_STREAM`) while keeping inbound responses open."
  @spec end_stream(t()) :: :ok
  def end_stream(%__MODULE__{conn_pid: conn, stream_id: sid}) do
    HTTP2Connection.send_data(conn, sid, <<>>, true)
    :ok
  end

  @doc "Receives the next inbound response message (`{:ok, msg}`, `:eof`, or `{:error, %Skir.RpcError{}}`)."
  @spec recv(t(), timeout()) :: {:ok, term()} | :eof | {:error, RpcError.t()}
  def recv(%__MODULE__{reader_pid: pid}, timeout \\ :infinity) do
    case StreamReader.next_item(pid, timeout) do
      {:item, val} -> {:ok, val}
      :eof -> :eof
      {:error, err} -> {:error, err}
    end
  end

  @doc "Awaits initial response headers."
  @spec headers(t(), timeout()) :: {:ok, Headers.t()} | {:error, RpcError.t()}
  def headers(%__MODULE__{reader_pid: pid}, timeout \\ 30_000),
    do: StreamReader.await_headers(pid, timeout)

  @doc "Awaits trailing response headers."
  @spec trailers(t(), timeout()) :: {:ok, Headers.t()} | {:error, RpcError.t()}
  def trailers(%__MODULE__{reader_pid: pid}, timeout \\ 30_000),
    do: StreamReader.await_trailers(pid, timeout)

  @doc "Cancels the bidi stream immediately via `RST_STREAM(CANCEL)`."
  @spec cancel(t()) :: :ok
  def cancel(%__MODULE__{reader_pid: pid}), do: StreamReader.cancel(pid, :cancelled)

  defp encode_req(method, msg) do
    case Skir.encode_json(method.request, msg) do
      {:ok, json} -> {:ok, json}
      {:error, err} -> {:error, RpcError.new(:invalid_argument, Exception.message(err))}
    end
  end

  defimpl Enumerable do
    def count(_call), do: {:error, __MODULE__}
    def member?(_call, _val), do: {:error, __MODULE__}
    def slice(_call), do: {:error, __MODULE__}

    def reduce(_call, {:halt, acc}, _fun), do: {:halted, acc}

    def reduce(call, {:suspend, acc}, fun), do: {:suspended, acc, &reduce(call, &1, fun)}

    def reduce(%SkirRpc.BidiDuplexCall{reader_pid: pid} = call, {:cont, acc}, fun) do
      case StreamReader.next_item(pid) do
        {:item, value} ->
          case fun.(value, acc) do
            {:halt, next_acc} ->
              StreamReader.cancel(pid, :cancelled)
              {:halted, next_acc}

            next ->
              reduce(call, next, fun)
          end

        :eof ->
          {:done, acc}

        {:error, err} ->
          raise err
      end
    end
  end
end
