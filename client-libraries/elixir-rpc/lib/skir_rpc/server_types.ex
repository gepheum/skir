defmodule SkirRpc.ServerCallContext do
  @moduledoc """
  Per-RPC call context passed to `SkirRpc.RpcServer` handlers and interceptors.

  Provides read-only access to request metadata (`method`, `request_headers`, `auth`,
  `peer_cert`, `deadline_epoch_ms`) and mutable staging for outgoing `response_headers`,
  `response_trailers`, `flush_response_headers/1`, and cooperative cancellation
  (`cancelled?/1`, `on_cancel/2`).

  Passing `parent_context: ctx` into `SkirRpc.StreamingRpcClient` call options
  automatically propagates both the remaining deadline and cancellation to downstream RPCs.
  """

  alias Skir.{AnyMethod, Headers}

  @enforce_keys [:method, :request_headers, :state_pid]
  defstruct [
    :method,
    :request_headers,
    :auth,
    :peer_cert,
    :deadline_epoch_ms,
    :state_pid
  ]

  @type t :: %__MODULE__{
          method: AnyMethod.t(),
          request_headers: Headers.t(),
          auth: term(),
          peer_cert: binary() | nil,
          deadline_epoch_ms: integer() | nil,
          state_pid: pid()
        }

  @doc false
  def new(opts) do
    flush_fn = Keyword.get(opts, :flush_fn, fn _headers -> :ok end)

    {:ok, pid} =
      Agent.start_link(fn ->
        %{
          response_headers: Headers.empty(),
          response_trailers: Headers.empty(),
          headers_flushed: false,
          flush_fn: flush_fn,
          cancelled: false,
          cancel_reason: nil,
          cancel_callbacks: []
        }
      end)

    %__MODULE__{
      method: Keyword.fetch!(opts, :method),
      request_headers: Headers.new(Keyword.get(opts, :request_headers)),
      auth: Keyword.get(opts, :auth),
      peer_cert: Keyword.get(opts, :peer_cert),
      deadline_epoch_ms: Keyword.get(opts, :deadline_epoch_ms),
      state_pid: pid
    }
  end

  @doc false
  def stop(%__MODULE__{state_pid: pid}) do
    if Process.alive?(pid), do: Agent.stop(pid, :normal)
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Sets (replaces) an outgoing response header before headers are flushed."
  @spec set_response_header(t(), String.t(), String.t()) :: :ok
  def set_response_header(%__MODULE__{state_pid: pid}, key, value) do
    Agent.update(pid, fn st ->
      %{st | response_headers: Headers.set(st.response_headers, key, value)}
    end)
  end

  @doc "Appends an outgoing response header before headers are flushed."
  @spec append_response_header(t(), String.t(), String.t()) :: :ok
  def append_response_header(%__MODULE__{state_pid: pid}, key, value) do
    Agent.update(pid, fn st ->
      %{st | response_headers: Headers.append(st.response_headers, key, value)}
    end)
  end

  @doc "Returns the currently staged outgoing response headers."
  @spec response_headers(t()) :: Headers.t()
  def response_headers(%__MODULE__{state_pid: pid}) do
    Agent.get(pid, & &1.response_headers)
  end

  @doc "Sets (replaces) an outgoing trailing header delivered in the End-Of-Stream envelope."
  @spec set_response_trailer(t(), String.t(), String.t()) :: :ok
  def set_response_trailer(%__MODULE__{state_pid: pid}, key, value) do
    Agent.update(pid, fn st ->
      %{st | response_trailers: Headers.set(st.response_trailers, key, value)}
    end)
  end

  @doc "Appends an outgoing trailing header delivered in the End-Of-Stream envelope."
  @spec append_response_trailer(t(), String.t(), String.t()) :: :ok
  def append_response_trailer(%__MODULE__{state_pid: pid}, key, value) do
    Agent.update(pid, fn st ->
      %{st | response_trailers: Headers.append(st.response_trailers, key, value)}
    end)
  end

  @doc "Returns the currently staged outgoing response trailers."
  @spec response_trailers(t()) :: Headers.t()
  def response_trailers(%__MODULE__{state_pid: pid}) do
    Agent.get(pid, & &1.response_trailers)
  end

  @doc "Flushes initial response headers immediately (useful at the start of response-streaming RPCs)."
  @spec flush_response_headers(t()) :: :ok
  def flush_response_headers(%__MODULE__{state_pid: pid}) do
    {should_flush, flush_fn, headers} =
      Agent.get_and_update(pid, fn st ->
        if st.headers_flushed do
          {{false, nil, nil}, st}
        else
          {{true, st.flush_fn, st.response_headers}, %{st | headers_flushed: true}}
        end
      end)

    if should_flush and is_function(flush_fn, 1) do
      flush_fn.(headers)
    end

    :ok
  end

  @doc false
  def headers_flushed?(%__MODULE__{state_pid: pid}) do
    Agent.get(pid, & &1.headers_flushed)
  catch
    :exit, _ -> true
  end

  @doc "Returns `true` if the RPC has been cancelled (client reset, disconnect, or deadline exceeded)."
  @spec cancelled?(t()) :: boolean()
  def cancelled?(%__MODULE__{state_pid: pid}) do
    Agent.get(pid, & &1.cancelled)
  catch
    :exit, _ -> true
  end

  @doc "Returns the cancellation reason (`:cancelled`, `:deadline_exceeded`, etc.) or `nil`."
  @spec cancel_reason(t()) :: atom() | nil
  def cancel_reason(%__MODULE__{state_pid: pid}) do
    Agent.get(pid, & &1.cancel_reason)
  catch
    :exit, _ -> :cancelled
  end

  @doc "Registers a 0-arity callback invoked when the call is cancelled (invoked immediately if already cancelled)."
  @spec on_cancel(t(), (-> term())) :: :ok
  def on_cancel(%__MODULE__{state_pid: pid}, callback) when is_function(callback, 0) do
    already_cancelled =
      Agent.get_and_update(pid, fn st ->
        if st.cancelled do
          {true, st}
        else
          {false, %{st | cancel_callbacks: [callback | st.cancel_callbacks]}}
        end
      end)

    if already_cancelled do
      safe_invoke(callback)
    end

    :ok
  catch
    :exit, _ ->
      safe_invoke(callback)
      :ok
  end

  @doc false
  def trigger_cancel(%__MODULE__{state_pid: pid}, reason \\ :cancelled) do
    callbacks =
      Agent.get_and_update(pid, fn st ->
        if st.cancelled do
          {[], st}
        else
          {Enum.reverse(st.cancel_callbacks),
           %{st | cancelled: true, cancel_reason: reason, cancel_callbacks: []}}
        end
      end)

    Enum.each(callbacks, &safe_invoke/1)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_invoke(fun) do
    fun.()
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end

defmodule SkirRpc.ServerErrorInfo do
  @moduledoc "Diagnostic context passed to `SkirRpc.RpcServer` `:error_logger` and `:can_send_unknown_error_message` callbacks."

  alias Skir.{AnyMethod, Headers}

  defstruct [:kind, :error, :message, :method, :request_headers, :auth, :stacktrace]

  @type t :: %__MODULE__{
          kind: :controlled | :unknown,
          error: term(),
          message: String.t(),
          method: AnyMethod.t() | nil,
          request_headers: Headers.t(),
          auth: term(),
          stacktrace: list() | nil
        }
end

defmodule SkirRpc.ServerInterceptCall do
  @moduledoc """
  Call descriptor passed to `SkirRpc.RpcServer` interceptors.

  An interceptor is a 2-arity function `fn call, next -> ... end` where `call` is
  `%SkirRpc.ServerInterceptCall{}` and `next.(call)` invokes the next interceptor or
  the registered method handler.
  """

  alias Skir.AnyMethod
  alias SkirRpc.ServerCallContext

  @enforce_keys [:method, :context]
  defstruct [:method, :context, :request]

  @type t :: %__MODULE__{
          method: AnyMethod.t(),
          context: ServerCallContext.t(),
          request: term()
        }
end

defmodule SkirRpc.StreamWriter do
  @moduledoc """
  Imperative push-based response writer passed to handlers wrapped with
  `SkirRpc.RpcServer.using_stream_writer/1`.
  """

  @enforce_keys [:write_fn]
  defstruct [:write_fn]

  @type t :: %__MODULE__{write_fn: (term() -> :ok | {:error, term()})}

  @doc "Pushes a response message onto the outbound stream."
  @spec write(t(), term()) :: :ok | {:error, term()}
  def write(%__MODULE__{write_fn: fun}, item), do: fun.(item)
end
