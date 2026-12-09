defmodule SkirRpc.Framing do
  @moduledoc """
  SkirRPC 5-byte length-prefixed framing for `application/skir` streams:

      +---------------+-----------------------------------+-----------------------+
      | flags (1B u8) | payload_length (4B u32 big-endian)| payload (length bytes)|
      +---------------+-----------------------------------+-----------------------+

  Flags:
  - `0x00`: Uncompressed Skir message frame
  - `0x01`: Compressed payload (`skir-encoding`)
  - `0x02`: Terminal End-Of-Stream (EOS) UTF-8 JSON envelope
  """

  import Bitwise

  alias Skir.{Headers, RpcError, RpcErrorCode}
  alias SkirRpc.{Compression, CompressionCodec}

  @flag_compressed 0x01
  @flag_end_stream 0x02

  @default_max_message_bytes 4_194_304

  @doc "Default maximum message size (4 MiB)."
  @spec default_max_message_bytes() :: pos_integer()
  def default_max_message_bytes, do: @default_max_message_bytes

  @doc "Returns the raw 5-byte-prefixed frame binary."
  @spec encode_frame(non_neg_integer(), binary()) :: binary()
  def encode_frame(flags, payload) when is_integer(flags) and is_binary(payload) do
    <<flags::8, byte_size(payload)::32-big, payload::binary>>
  end

  @doc """
  Encodes a message payload into a framed binary, applying compression when
  `codec.name != "identity"` and `byte_size(payload) >= min_compression_bytes`,
  and enforcing `max_send_message_bytes`.
  """
  @spec encode_message_frame(binary(), CompressionCodec.t(), keyword()) ::
          {:ok, binary()} | {:error, RpcError.t()}
  def encode_message_frame(payload, %CompressionCodec{} = codec, opts \\ [])
      when is_binary(payload) do
    max_send = Keyword.get(opts, :max_send_message_bytes, @default_max_message_bytes)

    min_comp =
      Keyword.get(opts, :min_compression_bytes, Compression.default_min_compression_bytes())

    if byte_size(payload) > max_send do
      {:error,
       RpcError.new(
         :resource_exhausted,
         "Outbound message size #{byte_size(payload)} exceeds maxSendMessageBytes (#{max_send})"
       )}
    else
      if codec.name != "identity" and byte_size(payload) >= min_comp do
        case Compression.compress(codec, payload) do
          {:ok, compressed} -> {:ok, encode_frame(@flag_compressed, compressed)}
          {:error, _} = err -> err
        end
      else
        {:ok, encode_frame(0x00, payload)}
      end
    end
  end

  @doc """
  Encodes the terminal `0x02` End-Of-Stream JSON envelope frame.

  `code` is `:ok` (wire `0`) or any `Skir.RpcErrorCode.t()` (wire `1..16`).
  """
  @spec encode_eos_frame(
          :ok | RpcErrorCode.t(),
          String.t() | nil,
          [RpcError.packed_detail()],
          Headers.t(),
          CompressionCodec.t() | nil,
          keyword()
        ) :: {:ok, binary()} | {:error, RpcError.t()}
  def encode_eos_frame(
        code,
        message \\ nil,
        details \\ [],
        trailers \\ Headers.empty(),
        codec \\ nil,
        opts \\ []
      ) do
    wire_code =
      case code do
        :ok -> 0
        other -> RpcErrorCode.to_wire_number(other)
      end

    envelope = %{"code" => wire_code}

    envelope =
      if is_binary(message) and message != "" do
        Map.put(envelope, "message", message)
      else
        envelope
      end

    envelope =
      if is_list(details) and details != [] do
        Map.put(envelope, "details", RpcError.encode_details_base64(details))
      else
        envelope
      end

    envelope =
      if not Headers.empty?(trailers) do
        Map.put(envelope, "trailers", Headers.to_multi_map(trailers))
      else
        envelope
      end

    json_bytes = JSON.encode!(envelope)

    min_comp =
      Keyword.get(opts, :min_compression_bytes, Compression.default_min_compression_bytes())

    if match?(%CompressionCodec{}, codec) and codec.name != "identity" and
         byte_size(json_bytes) >= min_comp do
      case Compression.compress(codec, json_bytes) do
        {:ok, compressed} ->
          {:ok, encode_frame(@flag_end_stream ||| @flag_compressed, compressed)}

        {:error, _} = err ->
          err
      end
    else
      {:ok, encode_frame(@flag_end_stream, json_bytes)}
    end
  end

  @doc """
  Decodes an uncompressed `0x02` End-Of-Stream JSON payload into:
  `{:ok, %{code: :ok | RpcErrorCode.t(), message: String.t(), details: [...], trailers: Headers.t()}}`.
  """
  @spec decode_eos_payload(binary()) :: {:ok, map()} | {:error, RpcError.t()}
  def decode_eos_payload(bytes) when is_binary(bytes) do
    case JSON.decode(bytes) do
      {:ok, map} when is_map(map) ->
        raw_code = Map.get(map, "code", 0)

        code =
          cond do
            raw_code == 0 or raw_code == "0" or raw_code == "ok" ->
              :ok

            true ->
              case RpcErrorCode.from_string(raw_code) do
                {:ok, c} -> c
                :error -> :unknown
              end
          end

        message =
          case Map.get(map, "message") do
            m when is_binary(m) -> m
            _ -> ""
          end

        details =
          case Map.get(map, "details") do
            d when is_binary(d) and d != "" ->
              case RpcError.decode_details_base64(d) do
                {:ok, parsed} -> parsed
                {:error, _} -> []
              end

            _ ->
              []
          end

        trailers =
          case Map.get(map, "trailers") do
            t when is_map(t) -> Headers.new(t)
            _ -> Headers.empty()
          end

        {:ok, %{code: code, message: message, details: details, trailers: trailers}}

      _ ->
        {:error, RpcError.new(:internal, "Invalid End-Of-Stream JSON envelope")}
    end
  end

  @doc "Returns `true` if the frame flags indicate a compressed payload."
  @spec compressed_flag?(non_neg_integer()) :: boolean()
  def compressed_flag?(flags), do: (flags &&& @flag_compressed) != 0

  @doc "Returns `true` if the frame flags indicate a terminal End-Of-Stream frame."
  @spec end_stream_flag?(non_neg_integer()) :: boolean()
  def end_stream_flag?(flags), do: (flags &&& @flag_end_stream) != 0

  defmodule Decoder do
    @moduledoc "Incremental streaming decoder for 5-byte length-prefixed SkirRPC frames."

    defstruct buffer: <<>>,
              max_receive_message_bytes: 4_194_304

    @type frame :: %{
            flags: non_neg_integer(),
            compressed: boolean(),
            end_stream: boolean(),
            payload: binary()
          }
    @type t :: %__MODULE__{
            buffer: binary(),
            max_receive_message_bytes: pos_integer()
          }

    @doc "Creates a new `FrameDecoder` with `:max_receive_message_bytes` (default 4 MiB)."
    @spec new(keyword()) :: t()
    def new(opts \\ []) do
      max_bytes = Keyword.get(opts, :max_receive_message_bytes, 4_194_304)
      %__MODULE__{buffer: <<>>, max_receive_message_bytes: max_bytes}
    end

    @doc "Feeds a chunk of bytes and extracts all complete frames."
    @spec feed(t(), binary()) :: {:ok, [frame()], t()} | {:error, RpcError.t()}
    def feed(%__MODULE__{buffer: buf} = decoder, chunk) when is_binary(chunk) do
      combined = if buf == <<>>, do: chunk, else: <<buf::binary, chunk::binary>>
      extract_frames(combined, decoder, [])
    end

    @doc "Asserts that no partial/truncated frame bytes remain at EOF."
    @spec finish(t()) :: :ok | {:error, RpcError.t()}
    def finish(%__MODULE__{buffer: <<>>}), do: :ok

    def finish(%__MODULE__{buffer: leftover}) do
      {:error,
       RpcError.new(
         :data_loss,
         "Truncated SkirRPC frame at end of stream (#{byte_size(leftover)} leftover bytes)"
       )}
    end

    defp extract_frames(
           <<flags::8, len::32-big, rest::binary>> = data,
           %__MODULE__{max_receive_message_bytes: max_bytes} = decoder,
           acc
         ) do
      cond do
        (flags &&& bnot(0x03)) != 0 ->
          {:error, RpcError.new(:internal, "Unknown SkirRPC frame flag bits: #{flags}")}

        len > max_bytes ->
          {:error,
           RpcError.new(
             :resource_exhausted,
             "Inbound frame length #{len} exceeds maxReceiveMessageBytes (#{max_bytes})"
           )}

        byte_size(rest) < len ->
          {:ok, Enum.reverse(acc), %{decoder | buffer: data}}

        true ->
          <<payload::binary-size(^len), tail::binary>> = rest

          frame = %{
            flags: flags,
            compressed: (flags &&& 0x01) != 0,
            end_stream: (flags &&& 0x02) != 0,
            payload: payload
          }

          extract_frames(tail, decoder, [frame | acc])
      end
    end

    defp extract_frames(partial, decoder, acc) do
      {:ok, Enum.reverse(acc), %{decoder | buffer: partial}}
    end
  end

  @doc "Decompresses a decoded frame's payload if its compressed flag is set."
  @spec decompress_frame(Decoder.frame(), CompressionCodec.t(), pos_integer()) ::
          {:ok, binary()} | {:error, RpcError.t()}
  def decompress_frame(%{compressed: false, payload: payload}, _codec, max_bytes) do
    if byte_size(payload) > max_bytes do
      {:error,
       RpcError.new(
         :resource_exhausted,
         "Inbound message size #{byte_size(payload)} exceeds maxReceiveMessageBytes (#{max_bytes})"
       )}
    else
      {:ok, payload}
    end
  end

  def decompress_frame(%{compressed: true, payload: payload}, codec, max_bytes) do
    Compression.decompress(codec, payload, max_bytes)
  end
end
