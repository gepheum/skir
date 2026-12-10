defmodule SkirRpc.HTTP2Connection do
  @moduledoc false
  # Full-duplex RFC 9113 HTTP/2 connection GenServer supporting both :server and :client roles
  # over :gen_tcp and :ssl sockets.

  use GenServer
  import Bitwise

  alias SkirRpc.{HPACK, HTTP2}

  @default_window_size 65_535
  @initial_stream_window 1_048_576
  @conn_window_increment 16_777_216 - @default_window_size

  defstruct [
    :role,
    :socket,
    :transport,
    :on_stream,
    :on_goaway,
    :on_close,
    :keepalive_interval_ms,
    :keepalive_timeout_ms,
    :keepalive_timer,
    :ping_timeout_timer,
    :pending_ping_data,
    :header_read_timeout_ms,
    :idle_timeout_ms,
    :preface_timer,
    :idle_timer,
    :idle_timer_ref,
    local_max_concurrent_streams: 256,
    max_rapid_resets: 512,
    rapid_reset_window_ms: 10_000,
    rst_window_start_ms: nil,
    rst_count: 0,
    buffer: <<>>,
    preface_received: false,
    hpack_decoder: %HPACK{},
    next_stream_id: 1,
    last_remote_stream_id: 0,
    peer_max_concurrent_streams: 100,
    peer_initial_window_size: @default_window_size,
    peer_max_frame_size: 16_384,
    remote_conn_window: @default_window_size,
    draining: false,
    closed: false,
    # stream_id => %{owner: pid, mon_ref: ref, remote_window: int, send_queue: :queue.queue(), local_closed: bool, remote_closed: bool}
    streams: %{},
    # Ongoing HEADERS+CONTINUATION assembly: %{stream_id: id, end_stream: bool, fragments: [bin]} | nil
    pending_headers: nil
  ]

  # --- Public API ---

  def start_server(socket, transport, opts \\ []) do
    GenServer.start(__MODULE__, {:server, socket, transport, opts})
  end

  def start_client(socket, transport, opts \\ []) do
    GenServer.start(__MODULE__, {:client, socket, transport, opts})
  end

  @doc "Opens a new client HTTP/2 stream and sends the initial HEADERS frame."
  def open_stream(conn, headers, end_stream, owner_pid) do
    GenServer.call(conn, {:open_stream, headers, end_stream, owner_pid}, 15_000)
  catch
    :exit, _ -> {:error, :closed}
  end

  @doc "Sends a HEADERS frame on an existing stream."
  def send_headers(conn, stream_id, headers, end_stream \\ false) do
    GenServer.cast(conn, {:send_headers, stream_id, headers, end_stream})
  end

  @doc "Sends a DATA frame on an existing stream (respecting flow-control windows)."
  def send_data(conn, stream_id, data, end_stream \\ false) do
    GenServer.cast(conn, {:send_data, stream_id, data, end_stream})
  end

  @doc "Sends a RST_STREAM frame to cancel/reset a stream."
  def send_rst_stream(conn, stream_id, error_code \\ HTTP2.error_cancel()) do
    GenServer.cast(conn, {:send_rst_stream, stream_id, error_code})
  end

  @doc "Sends a GOAWAY frame and marks the connection draining."
  def send_goaway(conn, error_code \\ HTTP2.error_no_error()) do
    GenServer.cast(conn, {:send_goaway, error_code})
  end

  @doc "Returns connection capacity status for pooling."
  def status(conn) do
    GenServer.call(conn, :status, 5_000)
  catch
    :exit, _ -> {:error, :closed}
  end

  @doc "Activates socket reading after ownership transfer via controlling_process."
  def activate(conn) do
    send(conn, :activate_socket)
    :ok
  end

  @doc "Closes the HTTP/2 connection immediately."
  def close(conn) do
    GenServer.cast(conn, :close)
  end

  # --- GenServer Callbacks ---

  @impl GenServer
  def init({:server, socket, transport, opts}) do
    initial_buffer = Keyword.get(opts, :initial_buffer, <<>>)
    on_stream = Keyword.fetch!(opts, :on_stream)
    on_close = Keyword.get(opts, :on_close)
    max_concurrent = Keyword.get(opts, :max_concurrent_streams, 256)
    max_rapid_resets = Keyword.get(opts, :max_rapid_resets) || max(max_concurrent * 2, 100)
    rapid_reset_window_ms = Keyword.get(opts, :rapid_reset_window_ms, 10_000)
    header_read_timeout_ms = Keyword.get(opts, :header_read_timeout_ms, 30_000)
    idle_timeout_ms = Keyword.get(opts, :idle_timeout_ms, 60_000)

    preface_timer =
      if is_integer(header_read_timeout_ms) and header_read_timeout_ms > 0 do
        Process.send_after(self(), :preface_timeout, header_read_timeout_ms)
      else
        nil
      end

    state = %__MODULE__{
      role: :server,
      socket: socket,
      transport: transport,
      on_stream: on_stream,
      on_close: on_close,
      local_max_concurrent_streams: max_concurrent,
      max_rapid_resets: max_rapid_resets,
      rapid_reset_window_ms: rapid_reset_window_ms,
      header_read_timeout_ms: header_read_timeout_ms,
      idle_timeout_ms: idle_timeout_ms,
      preface_timer: preface_timer,
      buffer: initial_buffer,
      preface_received: false,
      hpack_decoder: HPACK.new()
    }

    # Send server SETTINGS + connection WINDOW_UPDATE immediately
    settings_frame =
      HTTP2.encode_settings([
        {HTTP2.settings_max_concurrent_streams(), max_concurrent},
        {HTTP2.settings_initial_window_size(), @initial_stream_window},
        {HTTP2.settings_max_frame_size(), 16_384}
      ])

    win_update = HTTP2.encode_window_update(0, @conn_window_increment)
    raw_send(state, [settings_frame, win_update])

    {:ok, state}
  end

  def init({:client, socket, transport, opts}) do
    on_goaway = Keyword.get(opts, :on_goaway)
    on_close = Keyword.get(opts, :on_close)
    keepalive_interval_ms = Keyword.get(opts, :keepalive_interval_ms)
    keepalive_timeout_ms = Keyword.get(opts, :keepalive_timeout_ms, 5_000)

    state = %__MODULE__{
      role: :client,
      socket: socket,
      transport: transport,
      on_goaway: on_goaway,
      on_close: on_close,
      keepalive_interval_ms: keepalive_interval_ms,
      keepalive_timeout_ms: keepalive_timeout_ms,
      preface_received: true,
      hpack_decoder: HPACK.new()
    }

    settings_frame =
      HTTP2.encode_settings([
        {HTTP2.settings_enable_push(), 0},
        {HTTP2.settings_initial_window_size(), @initial_stream_window},
        {HTTP2.settings_max_frame_size(), 16_384}
      ])

    win_update = HTTP2.encode_window_update(0, @conn_window_increment)
    raw_send(state, [HTTP2.preface(), settings_frame, win_update])

    state = schedule_keepalive(state)
    {:ok, state}
  end

  @impl GenServer
  def handle_call(:status, _from, state) do
    {:reply,
     {:ok,
      %{
        draining: state.draining,
        closed: state.closed,
        active_streams: map_size(state.streams),
        max_concurrent_streams: state.peer_max_concurrent_streams
      }}, state}
  end

  def handle_call({:open_stream, headers, end_stream, owner_pid}, _from, state) do
    cond do
      state.closed ->
        {:reply, {:error, :closed}, state}

      state.draining ->
        {:reply, {:error, :draining}, state}

      map_size(state.streams) >= state.peer_max_concurrent_streams ->
        {:reply, {:error, :max_concurrent_streams}, state}

      true ->
        stream_id = state.next_stream_id
        mon_ref = Process.monitor(owner_pid)

        stream = %{
          owner: owner_pid,
          mon_ref: mon_ref,
          remote_window: state.peer_initial_window_size,
          send_queue: :queue.new(),
          local_closed: end_stream,
          remote_closed: false
        }

        header_block = HPACK.encode(headers)

        frame =
          HTTP2.encode_headers(stream_id, header_block, end_stream, state.peer_max_frame_size)

        case raw_send(state, frame) do
          :ok ->
            new_state = %{
              state
              | next_stream_id: stream_id + 2,
                streams: Map.put(state.streams, stream_id, stream)
            }

            {:reply, {:ok, stream_id}, new_state}

          {:error, reason} ->
            Process.demonitor(mon_ref, [:flush])
            {:stop, :normal, {:error, reason}, notify_and_close(state, reason)}
        end
    end
  end

  @impl GenServer
  def handle_cast({:send_headers, stream_id, headers, end_stream}, state) do
    case Map.get(state.streams, stream_id) do
      nil ->
        {:noreply, state}

      stream ->
        header_block = HPACK.encode(headers)

        frame =
          HTTP2.encode_headers(stream_id, header_block, end_stream, state.peer_max_frame_size)

        case raw_send(state, frame) do
          :ok ->
            stream = %{stream | local_closed: stream.local_closed or end_stream}
            state = update_or_cleanup_stream(state, stream_id, stream)
            maybe_stop_if_drained(state)

          {:error, reason} ->
            {:stop, :normal, notify_and_close(state, reason)}
        end
    end
  end

  def handle_cast({:send_data, stream_id, data, end_stream}, state) do
    case Map.get(state.streams, stream_id) do
      nil ->
        {:noreply, state}

      stream ->
        if stream.local_closed do
          {:noreply, state}
        else
          q = :queue.in({data, end_stream}, stream.send_queue)
          stream = %{stream | send_queue: q}
          state = %{state | streams: Map.put(state.streams, stream_id, stream)}
          state = flush_stream_send_queue(state, stream_id)
          maybe_stop_if_drained(state)
        end
    end
  end

  def handle_cast({:send_rst_stream, stream_id, error_code}, state) do
    case Map.pop(state.streams, stream_id) do
      {nil, _} ->
        {:noreply, state}

      {stream, rest_streams} ->
        if stream.mon_ref, do: Process.demonitor(stream.mon_ref, [:flush])
        _ = raw_send(state, HTTP2.encode_rst_stream(stream_id, error_code))
        state = refresh_idle_timer(%{state | streams: rest_streams})
        maybe_stop_if_drained(state)
    end
  end

  def handle_cast({:send_goaway, error_code}, state) do
    if not state.closed do
      _ = raw_send(state, HTTP2.encode_goaway(state.last_remote_stream_id, error_code))
    end

    state = %{state | draining: true}
    maybe_stop_if_drained(state)
  end

  def handle_cast(:close, state) do
    {:stop, :normal, notify_and_close(state, :closed)}
  end

  @impl GenServer
  def handle_info(:activate_socket, state) do
    setopts(state.transport, state.socket, active: :once)

    if state.buffer != <<>> do
      case process_incoming(state) do
        {:ok, new_state} -> {:noreply, refresh_idle_timer(new_state)}
        {:stop, new_state} -> {:stop, :normal, new_state}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({tag, socket, data}, %{socket: socket} = state)
      when tag in [:tcp, :ssl] do
    state = %{state | buffer: state.buffer <> data}

    case process_incoming(state) do
      {:ok, new_state} ->
        if not new_state.closed do
          setopts(new_state.transport, new_state.socket, active: :once)
        end

        maybe_stop_if_drained(refresh_idle_timer(new_state))

      {:stop, new_state} ->
        {:stop, :normal, new_state}
    end
  end

  def handle_info({tag, socket}, %{socket: socket} = state)
      when tag in [:tcp_closed, :ssl_closed] do
    {:stop, :normal, notify_and_close(state, :closed)}
  end

  def handle_info({tag, socket, reason}, %{socket: socket} = state)
      when tag in [:tcp_error, :ssl_error] do
    {:stop, :normal, notify_and_close(state, reason)}
  end

  def handle_info(:send_keepalive_ping, state) do
    if state.closed do
      {:noreply, state}
    else
      opaque = :crypto.strong_rand_bytes(8)

      case raw_send(state, HTTP2.encode_ping(opaque, false)) do
        :ok ->
          timeout_ref =
            Process.send_after(self(), :keepalive_ping_timeout, state.keepalive_timeout_ms)

          {:noreply, %{state | pending_ping_data: opaque, ping_timeout_timer: timeout_ref}}

        {:error, reason} ->
          {:stop, :normal, notify_and_close(state, reason)}
      end
    end
  end

  def handle_info(:preface_timeout, state) do
    if state.role == :server and not state.preface_received and not state.closed do
      {:stop, :normal, notify_and_close(state, :preface_timeout)}
    else
      {:noreply, %{state | preface_timer: nil}}
    end
  end

  def handle_info({:idle_timeout, ref}, %{idle_timer_ref: ref} = state) do
    if state.role == :server and not state.closed and map_size(state.streams) == 0 do
      _ =
        raw_send(state, HTTP2.encode_goaway(state.last_remote_stream_id, HTTP2.error_no_error()))

      {:stop, :normal, notify_and_close(state, :idle_timeout)}
    else
      {:noreply, %{state | idle_timer: nil, idle_timer_ref: nil}}
    end
  end

  def handle_info({:idle_timeout, _stale_ref}, state) do
    {:noreply, state}
  end

  def handle_info(:keepalive_ping_timeout, state) do
    if state.pending_ping_data != nil do
      {:stop, :normal, notify_and_close(state, :keepalive_timeout)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.streams, fn {_id, s} -> s.mon_ref == ref end) do
      nil ->
        {:noreply, state}

      {stream_id, stream} ->
        if reason != :normal and not stream.local_closed do
          err_code =
            if state.role == :client, do: HTTP2.error_cancel(), else: HTTP2.error_internal_error()

          _ = raw_send(state, HTTP2.encode_rst_stream(stream_id, err_code))
        end

        state = refresh_idle_timer(%{state | streams: Map.delete(state.streams, stream_id)})
        maybe_stop_if_drained(state)
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    if not state.closed do
      close_socket(state.transport, state.socket)
    end

    :ok
  end

  # --- Frame Processing ---

  defp process_incoming(%{role: :server, preface_received: false, buffer: buf} = state) do
    preface = HTTP2.preface()

    cond do
      byte_size(buf) < byte_size(preface) ->
        {:ok, state}

      binary_part(buf, 0, byte_size(preface)) == preface ->
        if state.preface_timer, do: Process.cancel_timer(state.preface_timer)
        rest = binary_part(buf, byte_size(preface), byte_size(buf) - byte_size(preface))

        process_incoming(%{
          state
          | preface_received: true,
            preface_timer: nil,
            buffer: rest
        })

      true ->
        {:stop, notify_and_close(state, :invalid_preface)}
    end
  end

  defp process_incoming(state) do
    {frames, rest} = HTTP2.decode_frames(state.buffer)
    state = %{state | buffer: rest}

    Enum.reduce_while(frames, {:ok, state}, fn frame, {:ok, acc} ->
      case handle_frame(frame, acc) do
        {:ok, next_state} -> {:cont, {:ok, next_state}}
        {:stop, next_state} -> {:halt, {:stop, next_state}}
      end
    end)
  end

  defp handle_frame(%{type: type, flags: flags, stream_id: stream_id, payload: payload}, state) do
    cond do
      type == HTTP2.frame_settings() ->
        handle_settings(flags, payload, state)

      type == HTTP2.frame_ping() ->
        handle_ping(flags, payload, state)

      type == HTTP2.frame_window_update() ->
        handle_window_update(stream_id, payload, state)

      type == HTTP2.frame_goaway() ->
        handle_goaway(payload, state)

      type == HTTP2.frame_rst_stream() ->
        handle_rst_stream(stream_id, payload, state)

      type == HTTP2.frame_headers() ->
        handle_headers(stream_id, flags, payload, state)

      type == HTTP2.frame_continuation() ->
        handle_continuation(stream_id, flags, payload, state)

      type == HTTP2.frame_data() ->
        handle_data(stream_id, flags, payload, state)

      type == HTTP2.frame_priority() ->
        {:ok, state}

      true ->
        # Ignore unknown frame types per RFC 9113 Section 4.1
        {:ok, state}
    end
  end

  defp handle_settings(flags, payload, state) do
    if (flags &&& HTTP2.flag_ack()) != 0 do
      {:ok, state}
    else
      case HTTP2.parse_settings(payload) do
        {:ok, entries} ->
          old_init_win = state.peer_initial_window_size

          state =
            Enum.reduce(entries, state, fn {id, val}, acc ->
              cond do
                id == HTTP2.settings_max_concurrent_streams() ->
                  %{acc | peer_max_concurrent_streams: max(val, 1)}

                id == HTTP2.settings_initial_window_size() ->
                  delta = val - old_init_win

                  updated_streams =
                    Map.new(acc.streams, fn {sid, s} ->
                      {sid, %{s | remote_window: s.remote_window + delta}}
                    end)

                  %{acc | peer_initial_window_size: val, streams: updated_streams}

                id == HTTP2.settings_max_frame_size() and val >= 16_384 and val <= 16_777_215 ->
                  %{acc | peer_max_frame_size: val}

                true ->
                  acc
              end
            end)

          _ = raw_send(state, HTTP2.encode_settings_ack())
          {:ok, flush_all_send_queues(state)}

        {:error, _} ->
          {:stop, notify_and_close(state, :protocol_error)}
      end
    end
  end

  defp handle_ping(flags, payload, state) when byte_size(payload) == 8 do
    if (flags &&& HTTP2.flag_ack()) != 0 do
      if state.pending_ping_data == payload do
        if state.ping_timeout_timer, do: Process.cancel_timer(state.ping_timeout_timer)
        state = %{state | pending_ping_data: nil, ping_timeout_timer: nil}
        {:ok, schedule_keepalive(state)}
      else
        {:ok, state}
      end
    else
      _ = raw_send(state, HTTP2.encode_ping(payload, true))
      {:ok, state}
    end
  end

  defp handle_ping(_flags, _payload, state), do: {:ok, state}

  defp handle_window_update(0, <<_r::1, inc::31-big>>, state) when inc > 0 do
    state = %{state | remote_conn_window: state.remote_conn_window + inc}
    {:ok, flush_all_send_queues(state)}
  end

  defp handle_window_update(stream_id, <<_r::1, inc::31-big>>, state) when inc > 0 do
    case Map.get(state.streams, stream_id) do
      nil ->
        {:ok, state}

      stream ->
        stream = %{stream | remote_window: stream.remote_window + inc}
        state = %{state | streams: Map.put(state.streams, stream_id, stream)}
        {:ok, flush_stream_send_queue(state, stream_id)}
    end
  end

  defp handle_window_update(_, _, state), do: {:ok, state}

  defp handle_goaway(<<_r::1, last_stream_id::31-big, error_code::32-big, _debug::binary>>, state) do
    state = %{state | draining: true}

    if is_function(state.on_goaway, 2) do
      state.on_goaway.(self(), error_code)
    end

    # Fail any streams with id > last_stream_id
    {kept, aborted} =
      Enum.split_with(state.streams, fn {sid, _} -> sid <= last_stream_id end)

    Enum.each(aborted, fn {sid, s} ->
      if s.mon_ref, do: Process.demonitor(s.mon_ref, [:flush])
      send(s.owner, {:h2_closed, sid, {:goaway, error_code}})
    end)

    {:ok, %{state | streams: Map.new(kept)}}
  end

  defp handle_goaway(_, state), do: {:ok, %{state | draining: true}}

  defp handle_rst_stream(stream_id, <<error_code::32-big>>, state) do
    state =
      if state.role == :server do
        now = System.monotonic_time(:millisecond)

        {window_start, count} =
          if state.rst_window_start_ms == nil or
               now - state.rst_window_start_ms >= state.rapid_reset_window_ms do
            {now, 1}
          else
            {state.rst_window_start_ms, state.rst_count + 1}
          end

        %{state | rst_window_start_ms: window_start, rst_count: count}
      else
        state
      end

    if state.role == :server and state.max_rapid_resets > 0 and
         state.rst_count > state.max_rapid_resets do
      _ =
        raw_send(
          state,
          HTTP2.encode_goaway(state.last_remote_stream_id, HTTP2.error_enhance_your_calm())
        )

      {:stop, notify_and_close(state, :enhance_your_calm)}
    else
      case Map.pop(state.streams, stream_id) do
        {nil, _} ->
          {:ok, state}

        {stream, rest} ->
          if stream.mon_ref, do: Process.demonitor(stream.mon_ref, [:flush])
          send(stream.owner, {:h2_rst_stream, stream_id, error_code})
          {:ok, refresh_idle_timer(%{state | streams: rest})}
      end
    end
  end

  defp handle_rst_stream(_, _, state), do: {:ok, state}

  defp handle_headers(stream_id, flags, payload, state) do
    end_stream = (flags &&& HTTP2.flag_end_stream()) != 0
    end_headers = (flags &&& HTTP2.flag_end_headers()) != 0

    case HTTP2.extract_header_block(flags, payload) do
      {:ok, block} ->
        if end_headers do
          deliver_decoded_headers(stream_id, block, end_stream, state)
        else
          pending = %{stream_id: stream_id, end_stream: end_stream, fragments: [block]}
          {:ok, %{state | pending_headers: pending}}
        end

      {:error, _} ->
        {:stop, notify_and_close(state, :protocol_error)}
    end
  end

  defp handle_continuation(
         stream_id,
         flags,
         payload,
         %{pending_headers: %{stream_id: stream_id} = pending} = state
       ) do
    end_headers = (flags &&& HTTP2.flag_end_headers()) != 0
    fragments = [payload | pending.fragments]

    if end_headers do
      full_block = fragments |> Enum.reverse() |> IO.iodata_to_binary()
      state = %{state | pending_headers: nil}
      deliver_decoded_headers(stream_id, full_block, pending.end_stream, state)
    else
      {:ok, %{state | pending_headers: %{pending | fragments: fragments}}}
    end
  end

  defp handle_continuation(_, _, _, state), do: {:stop, notify_and_close(state, :protocol_error)}

  defp deliver_decoded_headers(stream_id, block, end_stream, state) do
    case HPACK.decode(block, state.hpack_decoder) do
      {:ok, headers, new_decoder} ->
        state = %{state | hpack_decoder: new_decoder}

        case state.role do
          :server ->
            if Map.has_key?(state.streams, stream_id) do
              # Trailing headers on an existing stream
              stream = Map.fetch!(state.streams, stream_id)
              send(stream.owner, {:h2_headers, stream_id, headers, end_stream})
              stream = %{stream | remote_closed: stream.remote_closed or end_stream}
              {:ok, update_or_cleanup_stream(state, stream_id, stream)}
            else
              cond do
                state.draining ->
                  _ = raw_send(state, HTTP2.encode_rst_stream(stream_id, HTTP2.error_cancel()))
                  {:ok, state}

                map_size(state.streams) >= state.local_max_concurrent_streams ->
                  _ =
                    raw_send(
                      state,
                      HTTP2.encode_rst_stream(stream_id, HTTP2.error_refused_stream())
                    )

                  {:ok, state}

                true ->
                  state = %{
                    state
                    | last_remote_stream_id: max(state.last_remote_stream_id, stream_id)
                  }

                  {:ok, owner_pid} = state.on_stream.(self(), stream_id, headers, end_stream)
                  mon_ref = Process.monitor(owner_pid)

                  stream = %{
                    owner: owner_pid,
                    mon_ref: mon_ref,
                    remote_window: state.peer_initial_window_size,
                    send_queue: :queue.new(),
                    local_closed: false,
                    remote_closed: end_stream
                  }

                  {:ok,
                   refresh_idle_timer(%{
                     state
                     | streams: Map.put(state.streams, stream_id, stream)
                   })}
              end
            end

          :client ->
            case Map.get(state.streams, stream_id) do
              nil ->
                {:ok, state}

              stream ->
                send(stream.owner, {:h2_headers, stream_id, headers, end_stream})
                stream = %{stream | remote_closed: stream.remote_closed or end_stream}
                {:ok, update_or_cleanup_stream(state, stream_id, stream)}
            end
        end

      {:error, reason} ->
        {:stop, notify_and_close(state, {:hpack_error, reason})}
    end
  end

  defp handle_data(stream_id, flags, payload, state) do
    end_stream = (flags &&& HTTP2.flag_end_stream()) != 0
    raw_len = byte_size(payload)

    # Replenish connection window immediately
    if raw_len > 0 do
      _ = raw_send(state, HTTP2.encode_window_update(0, raw_len))
    end

    case HTTP2.extract_data_payload(flags, payload) do
      {:ok, data} ->
        case Map.get(state.streams, stream_id) do
          nil ->
            {:ok, state}

          stream ->
            if raw_len > 0 and not end_stream do
              _ = raw_send(state, HTTP2.encode_window_update(stream_id, raw_len))
            end

            send(stream.owner, {:h2_data, stream_id, data, end_stream})
            stream = %{stream | remote_closed: stream.remote_closed or end_stream}
            {:ok, update_or_cleanup_stream(state, stream_id, stream)}
        end

      {:error, _} ->
        {:stop, notify_and_close(state, :protocol_error)}
    end
  end

  # --- Flow Control Send Queue ---

  defp flush_all_send_queues(state) do
    Enum.reduce(Map.keys(state.streams), state, fn sid, acc ->
      flush_stream_send_queue(acc, sid)
    end)
  end

  defp flush_stream_send_queue(state, stream_id) do
    case Map.get(state.streams, stream_id) do
      nil ->
        state

      stream ->
        do_flush_queue(state, stream_id, stream)
    end
  end

  defp do_flush_queue(state, stream_id, stream) do
    case :queue.out(stream.send_queue) do
      {:empty, _} ->
        update_or_cleanup_stream(state, stream_id, stream)

      {{:value, {<<>>, true}}, rest_q} ->
        _ = raw_send(state, HTTP2.encode_data(stream_id, <<>>, true, state.peer_max_frame_size))
        stream = %{stream | send_queue: rest_q, local_closed: true}
        update_or_cleanup_stream(state, stream_id, stream)

      {{:value, {<<>>, false}}, rest_q} ->
        do_flush_queue(state, stream_id, %{stream | send_queue: rest_q})

      {{:value, {data, end_stream}}, rest_q} ->
        avail = min(state.remote_conn_window, stream.remote_window)

        if avail <= 0 do
          %{state | streams: Map.put(state.streams, stream_id, stream)}
        else
          size = byte_size(data)

          if size <= avail do
            _ =
              raw_send(
                state,
                HTTP2.encode_data(stream_id, data, end_stream, state.peer_max_frame_size)
              )

            new_state = %{state | remote_conn_window: state.remote_conn_window - size}

            new_stream = %{
              stream
              | send_queue: rest_q,
                remote_window: stream.remote_window - size,
                local_closed: stream.local_closed or end_stream
            }

            do_flush_queue(new_state, stream_id, new_stream)
          else
            <<chunk::binary-size(^avail), remainder::binary>> = data

            _ =
              raw_send(
                state,
                HTTP2.encode_data(stream_id, chunk, false, state.peer_max_frame_size)
              )

            new_state = %{state | remote_conn_window: state.remote_conn_window - avail}
            new_q = :queue.in_r({remainder, end_stream}, rest_q)

            new_stream = %{
              stream
              | send_queue: new_q,
                remote_window: stream.remote_window - avail
            }

            %{new_state | streams: Map.put(new_state.streams, stream_id, new_stream)}
          end
        end
    end
  end

  defp update_or_cleanup_stream(state, stream_id, stream) do
    if stream.local_closed and stream.remote_closed and :queue.is_empty(stream.send_queue) do
      if stream.mon_ref, do: Process.demonitor(stream.mon_ref, [:flush])
      refresh_idle_timer(%{state | streams: Map.delete(state.streams, stream_id)})
    else
      %{state | streams: Map.put(state.streams, stream_id, stream)}
    end
  end

  defp refresh_idle_timer(%{role: :server} = state) do
    if state.idle_timer, do: Process.cancel_timer(state.idle_timer)

    if state.preface_received and not state.closed and map_size(state.streams) == 0 and
         is_integer(state.idle_timeout_ms) and state.idle_timeout_ms > 0 do
      ref = make_ref()
      timer = Process.send_after(self(), {:idle_timeout, ref}, state.idle_timeout_ms)
      %{state | idle_timer: timer, idle_timer_ref: ref}
    else
      %{state | idle_timer: nil, idle_timer_ref: nil}
    end
  end

  defp refresh_idle_timer(state), do: state

  defp maybe_stop_if_drained(state) do
    if state.draining and map_size(state.streams) == 0 do
      {:stop, :normal, notify_and_close(state, :drained)}
    else
      {:noreply, state}
    end
  end

  defp schedule_keepalive(%{keepalive_interval_ms: ms} = state)
       when is_integer(ms) and ms > 0 do
    ref = Process.send_after(self(), :send_keepalive_ping, ms)
    %{state | keepalive_timer: ref}
  end

  defp schedule_keepalive(state), do: state

  defp notify_and_close(%{closed: true} = state, _reason), do: state

  defp notify_and_close(state, reason) do
    if state.keepalive_timer, do: Process.cancel_timer(state.keepalive_timer)
    if state.ping_timeout_timer, do: Process.cancel_timer(state.ping_timeout_timer)
    if state.preface_timer, do: Process.cancel_timer(state.preface_timer)
    if state.idle_timer, do: Process.cancel_timer(state.idle_timer)

    Enum.each(state.streams, fn {sid, s} ->
      if s.mon_ref, do: Process.demonitor(s.mon_ref, [:flush])
      send(s.owner, {:h2_closed, sid, reason})
    end)

    close_socket(state.transport, state.socket)

    if is_function(state.on_close, 1) do
      state.on_close.(self())
    end

    %{state | closed: true, streams: %{}}
  end

  defp raw_send(%{transport: :gen_tcp, socket: sock}, iodata), do: :gen_tcp.send(sock, iodata)
  defp raw_send(%{transport: :ssl, socket: sock}, iodata), do: :ssl.send(sock, iodata)

  defp setopts(:gen_tcp, sock, opts), do: :inet.setopts(sock, opts)
  defp setopts(:ssl, sock, opts), do: :ssl.setopts(sock, opts)

  defp close_socket(:gen_tcp, sock), do: :gen_tcp.close(sock)
  defp close_socket(:ssl, sock), do: :ssl.close(sock)
end
