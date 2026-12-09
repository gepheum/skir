defmodule Skir do
  @moduledoc """
  Official Elixir runtime for generated Skir schemas.

  Non-bang functions return `{:ok, value}` or `{:error, %Skir.Error{}}`.
  Bang functions raise `Skir.Error`. `encode/3` produces framed Skir binary;
  `encode_json/3` produces a UTF-8 JSON string (`format: :dense` by default, or
  2-space indented `format: :readable` for debugging). `to_json/3` returns an
  Elixir JSON term.

  Unknown fields are discarded by default on decode. With `unknown_fields: :preserve`,
  unrecognized dense-JSON and binary values are preserved across round-trips in the
  same wire format and silently dropped when serializing to another format or to
  readable JSON. No atom is created from untrusted input. SkirRPC lives under `Skir.RPC`.
  """
  alias Skir.{Binary, Codec, DepthUtils, Error, JsonWriter, Limits, Utf8}

  @type primitive ::
          :bool | :int32 | :int64 | :hash64 | :float32 | :float64 | :timestamp | :string | :bytes
  @type type ::
          primitive()
          | {:optional, type()}
          | {:array, type()}
          | {:array, type(), String.t()}
          | {:record, module()}
  @type float_value :: float() | integer() | :nan | :infinity | :neg_infinity
  @type result(value) :: {:ok, value} | {:error, Error.t()}

  @doc "Returns the zero/default value for a primitive, composite, or generated record type."
  @spec default(type()) :: term()
  def default(type), do: Codec.default(type)

  @doc "Converts a native value to a dense JSON term, or readable JSON term with `format: :readable`."
  @spec to_json(type(), term(), keyword()) :: result(term())
  def to_json(type, value, opts \\ []) do
    capture(fn ->
      ctx = Limits.context(opts, :dense, :encode)
      Limits.native_term(value, ctx)
      {result, _} = Codec.encode(type, value, ctx)
      Limits.json_term(result, ctx)
      JsonWriter.to_term(result)
    end)
  end

  @doc "Decodes a dense or readable JSON term. Unknown fields are discarded by default."
  @spec from_json(type(), term(), keyword()) :: result(term())
  def from_json(type, value, opts \\ []) do
    capture(fn ->
      ctx = Limits.context(opts, :dense)
      Limits.json_term(value, ctx)
      Codec.decode(type, value, ctx)
    end)
  end

  @doc "Encodes a value as a UTF-8 JSON string. Dense JSON is the default; use `format: :readable` for 2-space indented JSON."
  @spec encode_json(type(), term(), keyword()) :: result(binary())
  def encode_json(type, value, opts \\ []) do
    capture(fn ->
      ctx = Limits.context(opts, :dense, :encode)
      Limits.native_term(value, ctx)
      {term, _} = Codec.encode(type, value, ctx)
      Limits.json_term(term, ctx)
      code = JsonWriter.encode(term, ctx.format)
      Limits.bytes(code, ctx)
    end)
  end

  @doc "Decodes a UTF-8 JSON string, accepting dense and readable JSON and enforcing resource limits."
  @spec decode_json(type(), binary(), keyword()) :: result(term())
  def decode_json(type, code, opts \\ []) do
    capture(fn ->
      {max_nesting_depth, rest_opts} = pop_max_nesting_depth(opts)
      json_decode(type, code, Limits.context(rest_opts, :dense), max_nesting_depth)
    end)
  end

  @doc "Encodes a value as Skir binary with the `skir` prefix. This is not Erlang external-term format."
  @spec encode(type(), term(), keyword()) :: result(binary())
  def encode(type, value, opts \\ []) do
    capture(fn ->
      ctx = Limits.context(opts, :binary, :encode)
      Limits.native_term(value, ctx)
      {node, _} = Codec.encode(type, value, ctx)
      body = Binary.encode_value(node, ctx)
      Limits.size(byte_size(body) + 4, ctx)
      "skir" <> body
    end)
  end

  @doc "Decodes framed Skir binary or JSON bytes, validating the input and enforcing resource limits."
  @spec decode(type(), binary(), keyword()) :: result(term())
  def decode(type, bytes, opts \\ []) do
    capture(fn ->
      {max_nesting_depth, rest_opts} = pop_max_nesting_depth(opts)
      ctx = Limits.context(rest_opts, :binary)
      Limits.bytes(bytes, ctx)

      case bytes do
        <<"skir", body::binary>> ->
          if max_nesting_depth >= 0 do
            DepthUtils.expect_binary_depth_within_limit!(body, max_nesting_depth, ctx)
          end

          Codec.decode(type, Binary.decode_value(body, ctx), ctx)

        _ ->
          json_decode(type, bytes, %{ctx | format: :dense}, max_nesting_depth)
      end
    end)
  end

  for name <- [:to_json, :from_json, :encode_json, :decode_json, :encode, :decode] do
    bang = String.to_atom("#{name}!")
    @doc "Like `#{name}/3`, but returns the value directly and raises `Skir.Error` on failure."
    @spec unquote(bang)(type(), term(), keyword()) :: term()
    def unquote(bang)(type, value, opts \\ []) do
      case unquote(name)(type, value, opts) do
        {:ok, result} -> result
        {:error, error} -> raise error
      end
    end
  end

  @doc "Builds a map index for a keyed array. When duplicate keys exist, the last item wins."
  @spec index_by(list(), [atom() | {atom(), module()}]) :: map()
  def index_by(values, path) when is_list(values) and is_list(path) do
    Enum.reduce(values, %{}, fn value, acc ->
      key =
        Enum.reduce(path, value, fn step, item ->
          case {step, item} do
            {:kind, {tag, _}} when is_atom(tag) ->
              tag

            {:kind, tag} when is_atom(tag) ->
              tag

            {{field, mod}, :skir_default} when is_atom(field) and is_atom(mod) ->
              Map.fetch!(mod.default(), field)

            {{field, mod}, map} when is_atom(field) and is_atom(mod) and is_map(map) ->
              case Map.fetch!(map, field) do
                :skir_default -> mod.default()
                v -> v
              end

            {field, map} when is_atom(field) and is_map(map) ->
              Map.fetch!(map, field)

            _ ->
              raise ArgumentError, "invalid keyed-array path"
          end
        end)

      Map.put(acc, key, value)
    end)
  end

  @doc false
  def new_struct!(mod, attrs) do
    build_struct!(mod, attrs, true)
  end

  @doc false
  def partial_struct!(mod, attrs) do
    build_struct!(mod, attrs, false)
  end

  @doc false
  def unwrap_recursive(:skir_default, mod), do: mod.default()
  def unwrap_recursive(value, _mod), do: value

  defp build_struct!(mod, attrs, require_all) do
    pairs = attrs_to_pairs!(attrs)
    schema = mod.schema()
    field_map = Map.new(schema.fields, &{&1.name, &1})

    {acc, seen} =
      Enum.reduce(pairs, {mod.default(), MapSet.new()}, fn {key, value}, {struct_acc, seen_acc} ->
        case Map.fetch(field_map, key) do
          {:ok, field} ->
            normalized = Codec.normalize_field_value(field, value)
            {Map.put(struct_acc, key, normalized), MapSet.put(seen_acc, key)}

          :error ->
            raise KeyError, key: key, term: struct_acc
        end
      end)

    if require_all do
      missing =
        for field <- schema.fields, not MapSet.member?(seen, field.name), do: field.name

      if missing != [] do
        raise ArgumentError,
              "the following keys must also be given when building struct #{inspect(mod)}: #{inspect(missing)}"
      end
    end

    acc
  end

  defp attrs_to_pairs!(attrs) when is_list(attrs) do
    Enum.map(attrs, fn
      {k, v} when is_atom(k) -> {k, v}
      other -> raise ArgumentError, "expected keyword list or map, got entry: #{inspect(other)}"
    end)
  end

  defp attrs_to_pairs!(attrs) when is_map(attrs) and not is_struct(attrs), do: Map.to_list(attrs)

  defp attrs_to_pairs!(other),
    do: raise(ArgumentError, "expected keyword list or map, got: #{inspect(other)}")

  defp pop_max_nesting_depth(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.pop(opts, :max_nesting_depth, -1) do
        {depth, rest} when is_integer(depth) -> {depth, rest}
        _ -> Error.fail(%{}, :invalid_options, "max_nesting_depth must be an integer")
      end
    else
      {-1, opts}
    end
  end

  defp pop_max_nesting_depth(opts), do: {-1, opts}

  defp json_decode(type, code, ctx, max_nesting_depth) do
    Limits.bytes(code, ctx)

    if max_nesting_depth >= 0 do
      DepthUtils.expect_json_depth_within_limit!(code, max_nesting_depth, ctx)
    end

    Limits.json_code(code, ctx)
    sanitized = Utf8.sanitize_json_surrogates(code)
    Limits.bytes(sanitized, ctx)

    try do
      case JSON.decode(sanitized, nil, integer: &decode_json_integer/1) do
        {term, nil, ""} ->
          Limits.json_term(term, ctx)
          Codec.decode(type, term, ctx)

        _ ->
          Error.fail(ctx, :invalid_json)
      end
    rescue
      e in Error -> reraise e, __STACKTRACE__
      _ -> Error.fail(ctx, :invalid_json)
    end
  end

  # 310 bytes allow 309 digits plus a sign, covering all int64/hash64 and finite float64 values
  # without letting JSON allocate arbitrarily large integers.
  defp decode_json_integer(digits) when byte_size(digits) <= 310, do: String.to_integer(digits)
  defp decode_json_integer(_), do: Error.fail(%{}, :invalid_json, "integer out of range")

  defp capture(fun) do
    {:ok, fun.()}
  rescue
    error in Error -> {:error, error}
  end
end
