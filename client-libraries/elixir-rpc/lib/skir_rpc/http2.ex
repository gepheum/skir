defmodule SkirRpc.HTTP2 do
  @moduledoc false
  # Pure-Elixir RFC 9113 HTTP/2 binary frame encoder & decoder.

  import Bitwise

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  @frame_data 0x0
  @frame_headers 0x1
  @frame_priority 0x2
  @frame_rst_stream 0x3
  @frame_settings 0x4
  @frame_push_promise 0x5
  @frame_ping 0x6
  @frame_goaway 0x7
  @frame_window_update 0x8
  @frame_continuation 0x9

  @flag_ack 0x1
  @flag_end_stream 0x1
  @flag_end_headers 0x4
  @flag_padded 0x8
  @flag_priority 0x20

  @error_no_error 0x0
  @error_protocol_error 0x1
  @error_internal_error 0x2
  @error_flow_control_error 0x3
  @error_refused_stream 0x7
  @error_cancel 0x8
  @error_enhance_your_calm 0xB

  @settings_header_table_size 0x1
  @settings_enable_push 0x2
  @settings_max_concurrent_streams 0x3
  @settings_initial_window_size 0x4
  @settings_max_frame_size 0x5

  def preface, do: @preface

  def frame_data, do: @frame_data
  def frame_headers, do: @frame_headers
  def frame_priority, do: @frame_priority
  def frame_rst_stream, do: @frame_rst_stream
  def frame_settings, do: @frame_settings
  def frame_push_promise, do: @frame_push_promise
  def frame_ping, do: @frame_ping
  def frame_goaway, do: @frame_goaway
  def frame_window_update, do: @frame_window_update
  def frame_continuation, do: @frame_continuation

  def flag_ack, do: @flag_ack
  def flag_end_stream, do: @flag_end_stream
  def flag_end_headers, do: @flag_end_headers
  def flag_padded, do: @flag_padded
  def flag_priority, do: @flag_priority

  def error_no_error, do: @error_no_error
  def error_protocol_error, do: @error_protocol_error
  def error_internal_error, do: @error_internal_error
  def error_flow_control_error, do: @error_flow_control_error
  def error_refused_stream, do: @error_refused_stream
  def error_cancel, do: @error_cancel
  def error_enhance_your_calm, do: @error_enhance_your_calm

  def settings_header_table_size, do: @settings_header_table_size
  def settings_enable_push, do: @settings_enable_push
  def settings_max_concurrent_streams, do: @settings_max_concurrent_streams
  def settings_initial_window_size, do: @settings_initial_window_size
  def settings_max_frame_size, do: @settings_max_frame_size

  @doc "Encodes a raw HTTP/2 frame."
  def encode_frame(type, flags, stream_id, payload) when is_binary(payload) do
    <<byte_size(payload)::24-big, type::8, flags::8, 0::1, stream_id::31-big, payload::binary>>
  end

  def encode_settings(settings_list) do
    payload =
      settings_list
      |> Enum.map(fn {id, val} -> <<id::16-big, val::32-big>> end)
      |> IO.iodata_to_binary()

    encode_frame(@frame_settings, 0, 0, payload)
  end

  def encode_settings_ack do
    encode_frame(@frame_settings, @flag_ack, 0, <<>>)
  end

  def encode_headers(stream_id, header_block, end_stream \\ false, max_frame_size \\ 16_384) do
    es_flag = if end_stream, do: @flag_end_stream, else: 0

    if byte_size(header_block) <= max_frame_size do
      encode_frame(@frame_headers, es_flag ||| @flag_end_headers, stream_id, header_block)
    else
      chunks = split_chunks(header_block, max_frame_size)
      {first, rest} = List.pop_at(chunks, 0)
      {last, middle} = List.pop_at(rest, -1)

      frames =
        [encode_frame(@frame_headers, es_flag, stream_id, first)] ++
          Enum.map(middle, &encode_frame(@frame_continuation, 0, stream_id, &1)) ++
          [encode_frame(@frame_continuation, @flag_end_headers, stream_id, last)]

      IO.iodata_to_binary(frames)
    end
  end

  def encode_data(stream_id, data, end_stream \\ false, max_frame_size \\ 16_384) do
    if byte_size(data) <= max_frame_size do
      flags = if end_stream, do: @flag_end_stream, else: 0
      encode_frame(@frame_data, flags, stream_id, data)
    else
      chunks = split_chunks(data, max_frame_size)
      {last, init} = List.pop_at(chunks, -1)
      last_flags = if end_stream, do: @flag_end_stream, else: 0

      frames =
        Enum.map(init, &encode_frame(@frame_data, 0, stream_id, &1)) ++
          [encode_frame(@frame_data, last_flags, stream_id, last)]

      IO.iodata_to_binary(frames)
    end
  end

  def encode_rst_stream(stream_id, error_code \\ @error_cancel) do
    encode_frame(@frame_rst_stream, 0, stream_id, <<error_code::32-big>>)
  end

  def encode_ping(opaque_8_bytes, ack \\ false) when byte_size(opaque_8_bytes) == 8 do
    flags = if ack, do: @flag_ack, else: 0
    encode_frame(@frame_ping, flags, 0, opaque_8_bytes)
  end

  def encode_goaway(last_stream_id, error_code \\ @error_no_error, debug_data \\ <<>>) do
    payload = <<0::1, last_stream_id::31-big, error_code::32-big, debug_data::binary>>
    encode_frame(@frame_goaway, 0, 0, payload)
  end

  def encode_window_update(stream_id, increment) when increment > 0 do
    encode_frame(@frame_window_update, 0, stream_id, <<0::1, increment::31-big>>)
  end

  @doc "Decodes all complete HTTP/2 frames from `buffer`, returning `{frames, rest}`."
  def decode_frames(buffer, acc \\ [])

  def decode_frames(
        <<len::24-big, type::8, flags::8, _r::1, stream_id::31-big, rest::binary>> = bin,
        acc
      ) do
    if byte_size(rest) >= len do
      <<payload::binary-size(^len), tail::binary>> = rest
      frame = %{type: type, flags: flags, stream_id: stream_id, payload: payload}
      decode_frames(tail, [frame | acc])
    else
      {Enum.reverse(acc), bin}
    end
  end

  def decode_frames(rest, acc), do: {Enum.reverse(acc), rest}

  @doc "Strips optional PADDED and PRIORITY fields from a HEADERS frame payload."
  def extract_header_block(flags, payload) do
    with {:ok, unpadded} <- strip_padding(flags, payload) do
      if (flags &&& @flag_priority) != 0 do
        case unpadded do
          <<_dep::32, _weight::8, block::binary>> -> {:ok, block}
          _ -> {:error, :invalid_priority_headers}
        end
      else
        {:ok, unpadded}
      end
    end
  end

  @doc "Strips optional PADDED bytes from a DATA frame payload."
  def extract_data_payload(flags, payload), do: strip_padding(flags, payload)

  defp strip_padding(flags, payload) do
    if (flags &&& @flag_padded) != 0 do
      case payload do
        <<pad_len::8, rest::binary>> when byte_size(rest) >= pad_len ->
          data_len = byte_size(rest) - pad_len
          <<data::binary-size(^data_len), _pad::binary>> = rest
          {:ok, data}

        _ ->
          {:error, :invalid_padding}
      end
    else
      {:ok, payload}
    end
  end

  def parse_settings(payload, acc \\ [])
  def parse_settings(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  def parse_settings(<<id::16-big, val::32-big, rest::binary>>, acc) do
    parse_settings(rest, [{id, val} | acc])
  end

  def parse_settings(_, _), do: {:error, :invalid_settings_payload}

  defp split_chunks(<<>>, _max), do: [<<>>]

  defp split_chunks(bin, max) do
    do_split(bin, max, [])
  end

  defp do_split(<<>>, _max, acc), do: Enum.reverse(acc)

  defp do_split(bin, max, acc) when byte_size(bin) <= max do
    Enum.reverse([bin | acc])
  end

  defp do_split(bin, max, acc) do
    <<chunk::binary-size(^max), rest::binary>> = bin
    do_split(rest, max, [chunk | acc])
  end
end
