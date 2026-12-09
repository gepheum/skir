defmodule SkirRpc.CompressionCodec do
  @moduledoc """
  Pluggable message compression codec for SkirRPC framed streams.

  Built-in codecs (`"identity"`, `"gzip"`, `"deflate"`) are provided by `SkirRpc.Compression`.
  Custom codecs can be registered via the `:codecs` option on `SkirRpc.RpcServer` and
  `SkirRpc.StreamingRpcClient`.
  """

  @enforce_keys [:name, :compress, :decompress]
  defstruct [:name, :compress, :decompress]

  @type t :: %__MODULE__{
          name: String.t(),
          compress: (binary() -> {:ok, binary()} | {:error, term()}),
          decompress: (binary(), pos_integer() -> {:ok, binary()} | {:error, term()})
        }
end

defmodule SkirRpc.Compression do
  @moduledoc """
  Built-in SkirRPC compression codecs (`"identity"`, `"gzip"`, `"deflate"`) with
  bounded streaming decompression to prevent decompression bombs (`RESOURCE_EXHAUSTED`).
  """

  alias Skir.RpcError
  alias SkirRpc.CompressionCodec

  @default_min_compression_bytes 256

  @doc "Default minimum uncompressed payload size (256 bytes) before compressing an outbound frame."
  @spec default_min_compression_bytes() :: pos_integer()
  def default_min_compression_bytes, do: @default_min_compression_bytes

  @doc "Returns the built-in codec registry map (`name => %CompressionCodec{}`)."
  @spec builtin_codecs() :: %{String.t() => CompressionCodec.t()}
  def builtin_codecs do
    %{
      "identity" => identity_codec(),
      "gzip" => gzip_codec(),
      "deflate" => deflate_codec()
    }
  end

  @doc "Builds a codec registry combining built-in codecs with optional custom codecs."
  @spec build_registry([CompressionCodec.t()] | %{String.t() => CompressionCodec.t()}) ::
          %{String.t() => CompressionCodec.t()}
  def build_registry(custom \\ [])

  def build_registry(custom) when is_map(custom) do
    Map.merge(builtin_codecs(), custom)
  end

  def build_registry(custom) when is_list(custom) do
    Enum.reduce(custom, builtin_codecs(), fn %CompressionCodec{name: name} = codec, acc ->
      Map.put(acc, String.downcase(name), codec)
    end)
  end

  @doc "Looks up a codec by name (case-insensitive) in `registry`."
  @spec fetch_codec(%{String.t() => CompressionCodec.t()}, String.t() | nil) ::
          {:ok, CompressionCodec.t()} | {:error, RpcError.t()}
  def fetch_codec(registry, nil), do: {:ok, Map.fetch!(registry, "identity")}
  def fetch_codec(registry, ""), do: {:ok, Map.fetch!(registry, "identity")}

  def fetch_codec(registry, name) when is_binary(name) do
    normalized = name |> String.trim() |> String.downcase()

    case Map.fetch(registry, normalized) do
      {:ok, codec} ->
        {:ok, codec}

      :error ->
        {:error, RpcError.new(:unimplemented, "Unsupported compression encoding: #{name}")}
    end
  end

  @doc "Returns the comma-separated list of supported non-identity encodings for `skir-accept-encoding`."
  @spec accept_encoding_header(%{String.t() => CompressionCodec.t()}) :: String.t()
  def accept_encoding_header(registry) do
    registry
    |> Map.keys()
    |> Enum.reject(&(&1 == "identity"))
    |> Enum.sort()
    |> Enum.join(", ")
  end

  @doc "Negotiates an outbound response encoding from the preferred server encoding and the client's `skir-accept-encoding` header."
  @spec negotiate(
          String.t() | nil,
          String.t() | nil,
          %{String.t() => CompressionCodec.t()}
        ) :: CompressionCodec.t()
  def negotiate(nil, _accept, registry), do: Map.fetch!(registry, "identity")
  def negotiate("identity", _accept, registry), do: Map.fetch!(registry, "identity")

  def negotiate(preferred, accept_header, registry) when is_binary(preferred) do
    pref = preferred |> String.trim() |> String.downcase()

    accepted =
      if is_binary(accept_header) and accept_header != "" do
        accept_header
        |> String.split(",")
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
        |> MapSet.new()
      else
        MapSet.new()
      end

    if pref != "identity" and Map.has_key?(registry, pref) and MapSet.member?(accepted, pref) do
      Map.fetch!(registry, pref)
    else
      Map.fetch!(registry, "identity")
    end
  end

  @doc "Compresses `data` using `codec`."
  @spec compress(CompressionCodec.t(), binary()) :: {:ok, binary()} | {:error, RpcError.t()}
  def compress(%CompressionCodec{compress: fun, name: name}, data) when is_binary(data) do
    case fun.(data) do
      {:ok, bin} when is_binary(bin) ->
        {:ok, bin}

      {:error, %RpcError{} = err} ->
        {:error, err}

      {:error, reason} ->
        {:error, RpcError.new(:internal, "Compression (#{name}) failed: #{inspect(reason)}")}
    end
  end

  @doc "Decompresses `data` using `codec`, aborting with `:resource_exhausted` if output exceeds `max_bytes`."
  @spec decompress(CompressionCodec.t(), binary(), pos_integer()) ::
          {:ok, binary()} | {:error, RpcError.t()}
  def decompress(%CompressionCodec{decompress: fun, name: name}, data, max_bytes)
      when is_binary(data) and is_integer(max_bytes) and max_bytes > 0 do
    case fun.(data, max_bytes) do
      {:ok, bin} when is_binary(bin) ->
        if byte_size(bin) > max_bytes do
          {:error,
           RpcError.new(
             :resource_exhausted,
             "Decompressed message exceeds max size of #{max_bytes} bytes"
           )}
        else
          {:ok, bin}
        end

      {:error, %RpcError{} = err} ->
        {:error, err}

      {:error, :decompression_limit_exceeded} ->
        {:error,
         RpcError.new(
           :resource_exhausted,
           "Decompressed message exceeds max size of #{max_bytes} bytes"
         )}

      {:error, reason} ->
        {:error, RpcError.new(:internal, "Decompression (#{name}) failed: #{inspect(reason)}")}
    end
  end

  defp identity_codec do
    %CompressionCodec{
      name: "identity",
      compress: fn data -> {:ok, data} end,
      decompress: fn data, max_bytes ->
        if byte_size(data) > max_bytes do
          {:error, :decompression_limit_exceeded}
        else
          {:ok, data}
        end
      end
    }
  end

  defp gzip_codec do
    %CompressionCodec{
      name: "gzip",
      compress: fn data ->
        try do
          {:ok, :zlib.gzip(data)}
        rescue
          e -> {:error, e}
        end
      end,
      decompress: fn data, max_bytes ->
        bounded_inflate(data, 16 + 15, max_bytes)
      end
    }
  end

  defp deflate_codec do
    %CompressionCodec{
      name: "deflate",
      compress: fn data ->
        z = :zlib.open()

        try do
          :ok = :zlib.deflateInit(z, :default, :deflated, 15, 8, :default)
          chunks = :zlib.deflate(z, data, :finish)
          :ok = :zlib.deflateEnd(z)
          {:ok, IO.iodata_to_binary(chunks)}
        rescue
          e -> {:error, e}
        after
          safe_zlib_close(z)
        end
      end,
      decompress: fn data, max_bytes ->
        # Accept zlib-wrapped deflate (windowBits 15), falling back to raw deflate (-15)
        case bounded_inflate(data, 15, max_bytes) do
          {:ok, _} = ok ->
            ok

          {:error, :decompression_limit_exceeded} = limit ->
            limit

          {:error, _} ->
            bounded_inflate(data, -15, max_bytes)
        end
      end
    }
  end

  defp bounded_inflate(data, window_bits, max_bytes) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window_bits)
      # Feed small input slices and use safeInflate so zip bombs abort immediately without OOM
      result = inflate_chunks(z, data, max_bytes, [], 0)
      result
    rescue
      e -> {:error, e}
    after
      safe_zlib_close(z)
    end
  end

  defp inflate_chunks(z, data, max_bytes, acc, total) do
    case :zlib.safeInflate(z, data) do
      {:continue, chunk} ->
        bin = IO.iodata_to_binary(chunk)
        new_total = total + byte_size(bin)

        if new_total > max_bytes do
          {:error, :decompression_limit_exceeded}
        else
          inflate_chunks(z, <<>>, max_bytes, [bin | acc], new_total)
        end

      {:finished, chunk} ->
        bin = IO.iodata_to_binary(chunk)
        new_total = total + byte_size(bin)

        if new_total > max_bytes do
          {:error, :decompression_limit_exceeded}
        else
          :ok = :zlib.inflateEnd(z)
          {:ok, acc |> Enum.reverse([bin]) |> IO.iodata_to_binary()}
        end
    end
  end

  defp safe_zlib_close(z) do
    :zlib.close(z)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
