defmodule Skir.RpcError do
  @moduledoc """
  Canonical SkirRPC error exception shared across `Skir.RPC.Service`, `Skir.SimpleRpcClient`,
  `SkirRpc.RpcServer`, and `SkirRpc.StreamingRpcClient`.

  Supports all 16 canonical `Skir.RpcErrorCode` atoms, response headers and trailing headers
  (`Skir.Headers`), and typed Skir error details (`with_detail/3`, `get_detail/2`, `get_details/2`)
  serialized in the cross-language SkirRPC wire format.
  """

  alias Skir.{Headers, RpcErrorCode}
  alias Skir.RPC.TypeDescriptor

  defexception code: :unknown,
               message: "",
               headers: %Headers{},
               trailers: %Headers{},
               details: [],
               status_code: nil

  @type packed_detail :: {String.t(), binary()}
  @type t :: %__MODULE__{
          code: RpcErrorCode.t(),
          message: String.t(),
          headers: Headers.t(),
          trailers: Headers.t(),
          details: [packed_detail()],
          status_code: non_neg_integer() | nil
        }

  @impl Exception
  def exception(opts) when is_list(opts) do
    code = normalize_code!(Keyword.get(opts, :code, :unknown))
    message = Keyword.get(opts, :message, "") |> to_string()
    headers = Headers.new(Keyword.get(opts, :headers))
    trailers = Headers.new(Keyword.get(opts, :trailers))
    details = Keyword.get(opts, :details, [])
    status_code = Keyword.get(opts, :status_code)

    %__MODULE__{
      code: code,
      message: message,
      headers: headers,
      trailers: trailers,
      details: details,
      status_code: status_code
    }
  end

  def exception(message) when is_binary(message) do
    %__MODULE__{code: :unknown, message: message}
  end

  @doc "Constructs a `%Skir.RpcError{}` with the given canonical `code`, `message`, and optional `:headers`, `:trailers`, `:details`, `:status_code`."
  @spec new(RpcErrorCode.t() | String.t() | integer(), String.t(), keyword()) :: t()
  def new(code, message \\ "", opts \\ []) when is_binary(message) and is_list(opts) do
    exception([code: code, message: message] ++ opts)
  end

  @doc "Returns the HTTP status code corresponding to this error's canonical code."
  @spec http_status(t()) :: pos_integer()
  def http_status(%__MODULE__{code: code}), do: RpcErrorCode.to_http_status(code)

  @doc """
  Computes the deterministic cross-language `type_id` string for a `Skir.type()`
  (e.g. `"record:errors.skir:QuotaFailure"` or `"primitive:string"`).
  """
  @spec type_id(Skir.type()) :: String.t()
  def type_id(skir_type) do
    %{"type" => %{"kind" => kind, "value" => value}} = TypeDescriptor.to_map(skir_type)

    if is_binary(value) do
      "#{kind}:#{value}"
    else
      "#{kind}:#{compact_json(value)}"
    end
  end

  @doc """
  Attaches a typed Skir error detail to the error and returns the updated `%Skir.RpcError{}`.
  """
  @spec with_detail(t(), Skir.type(), term()) :: t()
  def with_detail(%__MODULE__{} = error, skir_type, value) do
    id = type_id(skir_type)
    payload = Skir.encode_json!(skir_type, value)
    %{error | details: error.details ++ [{id, payload}]}
  end

  @doc """
  Decodes and returns the first attached error detail matching `skir_type`, or `nil` if none match.
  """
  @spec get_detail(t(), Skir.type()) :: term() | nil
  def get_detail(%__MODULE__{} = error, skir_type) do
    id = type_id(skir_type)

    Enum.find_value(error.details, fn
      {^id, payload} ->
        case Skir.decode(skir_type, payload, unknown_fields: :preserve) do
          {:ok, val} -> val
          {:error, _} -> nil
        end

      _ ->
        nil
    end)
  end

  @doc """
  Decodes and returns all attached error details matching `skir_type`.
  """
  @spec get_details(t(), Skir.type()) :: [term()]
  def get_details(%__MODULE__{} = error, skir_type) do
    id = type_id(skir_type)

    error.details
    |> Enum.flat_map(fn
      {^id, payload} ->
        case Skir.decode(skir_type, payload, unknown_fields: :preserve) do
          {:ok, val} -> [val]
          {:error, _} -> []
        end

      _ ->
        []
    end)
  end

  @doc """
  Packs a list of `{type_id, payload}` error details into the canonical SkirRPC binary wire format:
  `[count: u16 BE]` followed by `count` entries of
  `[type_id_len: u16 BE][type_id UTF-8][payload_len: u32 BE][payload]`.
  """
  @spec pack_details([packed_detail()]) :: binary()
  def pack_details(details) when is_list(details) do
    count = length(details)

    if count > 0xFFFF do
      raise ArgumentError, "too many error details: #{count}"
    end

    entries =
      Enum.map(details, fn {id, payload} ->
        id_bin = to_string(id)
        payload_bin = IO.iodata_to_binary(payload)

        <<byte_size(id_bin)::16-big, id_bin::binary, byte_size(payload_bin)::32-big,
          payload_bin::binary>>
      end)

    IO.iodata_to_binary([<<count::16-big>> | entries])
  end

  @doc "Unpacks binary wire error details into a list of `{type_id, payload}` tuples."
  @spec unpack_details(binary()) :: {:ok, [packed_detail()]} | {:error, String.t()}
  def unpack_details(<<>>), do: {:ok, []}

  def unpack_details(<<count::16-big, rest::binary>>) do
    do_unpack_details(count, rest, [])
  end

  def unpack_details(_), do: {:error, "truncated error details header"}

  defp do_unpack_details(0, <<>>, acc), do: {:ok, Enum.reverse(acc)}
  defp do_unpack_details(0, _extra, _acc), do: {:error, "trailing bytes in error details"}

  defp do_unpack_details(
         remaining,
         <<id_len::16-big, id::binary-size(id_len), payload_len::32-big,
           payload::binary-size(payload_len), rest::binary>>,
         acc
       ) do
    do_unpack_details(remaining - 1, rest, [{id, payload} | acc])
  end

  defp do_unpack_details(_, _, _), do: {:error, "truncated error details entry"}

  @doc "Base64-encodes packed error details for wire headers and EOS envelopes."
  @spec encode_details_base64([packed_detail()]) :: String.t()
  def encode_details_base64([]), do: ""
  def encode_details_base64(details), do: details |> pack_details() |> Base.encode64()

  @doc "Decodes Base64-encoded packed error details."
  @spec decode_details_base64(String.t()) :: {:ok, [packed_detail()]} | {:error, String.t()}
  def decode_details_base64(""), do: {:ok, []}

  def decode_details_base64(encoded) when is_binary(encoded) do
    case Base.decode64(String.trim(encoded), ignore: :whitespace, padding: false) do
      {:ok, bin} -> unpack_details(bin)
      :error -> {:error, "invalid base64 in error details"}
    end
  end

  def decode_details_base64(_), do: {:error, "invalid error details"}

  defp normalize_code!(code) do
    case RpcErrorCode.from_string(code) do
      {:ok, atom} -> atom
      :error -> raise ArgumentError, "invalid Skir.RpcErrorCode: #{inspect(code)}"
    end
  end

  defp compact_json(term) do
    term
    |> canonical_json_iodata()
    |> IO.iodata_to_binary()
  end

  defp canonical_json_iodata(map) when is_map(map) do
    pairs =
      map
      |> Map.to_list()
      |> Enum.sort_by(fn {k, _} -> to_string(k) end)
      |> Enum.map(fn {k, v} ->
        [JSON.encode_to_iodata!(to_string(k)), ":", canonical_json_iodata(v)]
      end)
      |> Enum.intersperse(",")

    ["{", pairs, "}"]
  end

  defp canonical_json_iodata(list) when is_list(list) do
    ["[", list |> Enum.map(&canonical_json_iodata/1) |> Enum.intersperse(","), "]"]
  end

  defp canonical_json_iodata(other), do: JSON.encode_to_iodata!(other)
end
