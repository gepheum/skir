defmodule Skir.Primitive do
  @moduledoc false
  alias Skir.{Binary, Error, Limits, Timestamp, Utf8}

  @safe 9_007_199_254_740_991
  @int32_min -2_147_483_648
  @int32_max 2_147_483_647
  @signed_min -9_223_372_036_854_775_808
  @signed_max 9_223_372_036_854_775_807
  @unsigned_max 18_446_744_073_709_551_615
  @float32_max 3.4028234663852886e38

  def default(:bool), do: false
  def default(type) when type in [:string, :bytes], do: ""
  def default(type) when type in [:float32, :float64], do: 0.0
  def default(type) when type in [:int32, :int64, :hash64, :timestamp], do: 0

  def encode(type, value, ctx) do
    value = validate(type, value, ctx)

    encoded =
      if ctx.format == :binary, do: binary_value(type, value), else: json_value(type, value, ctx)

    {encoded, value == default(type)}
  end

  def decode(type, input, %{format: :binary} = ctx) do
    node = Binary.semantic(input)

    case node do
      {:number, 0} -> default(type)
      _ -> validate(type, from_binary(type, node, ctx), ctx)
    end
  end

  def decode(type, 0, _ctx), do: default(type)
  def decode(type, input, ctx), do: validate(type, from_json(type, input, ctx), ctx)

  defp validate(:bool, v, _) when is_boolean(v), do: v
  defp validate(:int32, v, ctx), do: clamp_integer(v, @int32_min, @int32_max, ctx)
  defp validate(:int64, v, ctx), do: clamp_integer(v, @signed_min, @signed_max, ctx)

  defp validate(:timestamp, v, ctx),
    do: clamp_integer(v, Timestamp.min_millis(), Timestamp.max_millis(), ctx)

  defp validate(:hash64, v, ctx), do: clamp_integer(v, 0, @unsigned_max, ctx)

  defp validate(type, v, _ctx)
       when type in [:float32, :float64] and v in [:nan, :infinity, :neg_infinity],
       do: v

  defp validate(:float32, v, _ctx) when is_number(v) do
    cond do
      v > @float32_max -> :infinity
      v < -@float32_max -> :neg_infinity
      true -> v * 1.0
    end
  rescue
    ArithmeticError -> if v >= 0, do: :infinity, else: :neg_infinity
  end

  defp validate(:float64, v, _ctx) when is_number(v) do
    v * 1.0
  rescue
    ArithmeticError -> if v >= 0, do: :infinity, else: :neg_infinity
  end

  defp validate(:string, v, ctx) when is_binary(v) do
    Limits.bytes(v, ctx)
    sanitized = Utf8.sanitize(v)
    Limits.bytes(sanitized, ctx)
    sanitized
  end

  defp validate(:bytes, v, ctx) when is_binary(v), do: Limits.bytes(v, ctx)
  defp validate(_, _, ctx), do: Error.fail(ctx, :invalid_type)

  defp clamp_integer(v, lo, hi, ctx) do
    unless is_integer(v), do: Error.fail(ctx, :invalid_type, "expected integer")

    cond do
      v < lo -> lo
      v > hi -> hi
      true -> v
    end
  end

  defp bounds(:int32), do: {@int32_min, @int32_max}
  defp bounds(:int64), do: {@signed_min, @signed_max}
  defp bounds(:hash64), do: {0, @unsigned_max}
  defp bounds(:timestamp), do: {Timestamp.min_millis(), Timestamp.max_millis()}

  defp binary_value(:bool, v), do: {:number, if(v, do: 1, else: 0)}
  defp binary_value(:int32, v), do: {:number, v}
  defp binary_value(type, v), do: {type, v}

  defp json_value(:bool, v, %{format: :dense}), do: if(v, do: 1, else: 0)

  defp json_value(type, v, _) when type in [:int64, :hash64] and (v > @safe or v < -@safe),
    do: Integer.to_string(v)

  defp json_value(:bytes, v, %{format: :readable}), do: "hex:" <> Base.encode16(v, case: :lower)
  defp json_value(:bytes, v, _), do: Base.encode64(v)
  defp json_value(type, :nan, _) when type in [:float32, :float64], do: "NaN"
  defp json_value(type, :infinity, _) when type in [:float32, :float64], do: "Infinity"
  defp json_value(type, :neg_infinity, _) when type in [:float32, :float64], do: "-Infinity"

  defp json_value(:timestamp, v, %{format: :readable}) do
    {:__skir_object__, [{"unix_millis", v}, {"formatted", Timestamp.format_iso8601(v)}]}
  end

  defp json_value(_, v, _), do: v

  defp from_json(:bool, v, _) when is_boolean(v), do: v
  defp from_json(:bool, v, _) when is_number(v), do: v != 0
  defp from_json(:bool, "true", _), do: true
  defp from_json(:bool, v, _) when v in ["false", "", "0", "-0", "0.0", "-0.0", "NaN"], do: false
  defp from_json(:bool, v, _) when v in ["Infinity", "-Infinity"], do: true
  defp from_json(:bool, v, ctx) when is_binary(v), do: parse_number_for_bool(v, ctx)

  defp from_json(type, v, _)
       when type in [:int32, :int64, :hash64, :timestamp] and is_boolean(v),
       do: if(v, do: 1, else: 0)

  defp from_json(type, v, _)
       when type in [:int32, :int64, :hash64, :timestamp] and is_float(v),
       do: trunc(v)

  defp from_json(type, "NaN", _) when type in [:int32, :int64, :hash64, :timestamp], do: 0

  defp from_json(type, "Infinity", _) when type in [:int32, :int64, :hash64, :timestamp],
    do: elem(bounds(type), 1)

  defp from_json(type, "-Infinity", _) when type in [:int32, :int64, :hash64, :timestamp],
    do: elem(bounds(type), 0)

  defp from_json(:timestamp, %{"unix_millis" => v}, ctx), do: from_json(:timestamp, v, ctx)

  defp from_json(type, v, ctx)
       when type in [:int32, :int64, :hash64, :timestamp] and is_binary(v),
       do: parse_integer(v, type, ctx)

  defp from_json(type, "NaN", _) when type in [:float32, :float64], do: :nan
  defp from_json(type, "Infinity", _) when type in [:float32, :float64], do: :infinity
  defp from_json(type, "-Infinity", _) when type in [:float32, :float64], do: :neg_infinity

  defp from_json(type, v, _) when type in [:float32, :float64] and is_boolean(v),
    do: if(v, do: 1.0, else: 0.0)

  defp from_json(type, v, ctx) when type in [:float32, :float64] and is_binary(v) do
    case Float.parse(v) do
      {f, ""} -> f
      _ -> Error.fail(ctx, :invalid_float)
    end
  end

  defp from_json(:bytes, "hex:" <> hex, ctx) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, v} -> v
      :error -> Error.fail(ctx, :invalid_bytes)
    end
  end

  defp from_json(:bytes, v, ctx) when is_binary(v) do
    case Base.decode64(v, padding: false) do
      {:ok, bytes} -> bytes
      :error -> Error.fail(ctx, :invalid_bytes)
    end
  end

  defp from_json(_, v, _), do: v

  defp parse_number_for_bool(v, ctx) do
    cond do
      Regex.match?(~r/\A-?(0|[1-9][0-9]*)\z/, v) ->
        v != "0" and v != "-0"

      true ->
        case Float.parse(v) do
          {f, ""} -> f != 0.0
          _ -> Error.fail(ctx, :invalid_integer)
        end
    end
  end

  defp parse_integer(v, type, ctx) do
    {lo, hi} = bounds(type)

    cond do
      Regex.match?(~r/\A-?(0|[1-9][0-9]*)\z/, v) ->
        if byte_size(v) > 30 do
          if String.starts_with?(v, "-"), do: lo, else: hi
        else
          String.to_integer(v)
        end

      true ->
        case Float.parse(v) do
          {f, ""} -> trunc(f)
          _ -> Error.fail(ctx, :invalid_integer)
        end
    end
  end

  defp from_binary(:bool, {kind, n}, _)
       when kind in [:number, :int64, :hash64, :timestamp, :float32, :float64] and is_number(n),
       do: n != 0

  defp from_binary(:bool, {kind, :nan}, _) when kind in [:float32, :float64], do: false

  defp from_binary(:bool, {kind, inf}, _)
       when kind in [:float32, :float64] and inf in [:infinity, :neg_infinity],
       do: true

  defp from_binary(type, {kind, v}, _)
       when type in [:int32, :int64, :hash64, :timestamp] and
              kind in [:number, :int64, :hash64, :timestamp],
       do: v

  defp from_binary(type, {kind, v}, _)
       when type in [:int32, :int64, :hash64, :timestamp] and kind in [:float32, :float64] and
              is_number(v),
       do: trunc(v)

  defp from_binary(type, {kind, :nan}, _)
       when type in [:int32, :int64, :hash64, :timestamp] and kind in [:float32, :float64],
       do: 0

  defp from_binary(type, {kind, :infinity}, _)
       when type in [:int32, :int64, :hash64, :timestamp] and kind in [:float32, :float64],
       do: elem(bounds(type), 1)

  defp from_binary(type, {kind, :neg_infinity}, _)
       when type in [:int32, :int64, :hash64, :timestamp] and kind in [:float32, :float64],
       do: elem(bounds(type), 0)

  defp from_binary(type, {kind, v}, _)
       when type in [:float32, :float64] and
              kind in [:number, :int64, :hash64, :timestamp, :float32, :float64],
       do: v

  defp from_binary(type, {type, v}, _) when type in [:string, :bytes], do: v
  defp from_binary(_, _, ctx), do: Error.fail(ctx, :invalid_type)
end
