defmodule Skir.DepthUtils do
  @moduledoc false
  alias Skir.Error

  @doc """
  Rejects JSON whose container nesting exceeds `max_nesting_depth`, without recursive parsing.
  Scalars have depth 0; arrays and objects add one level, even when empty.
  This is a depth check, not a full JSON validator.
  """
  def expect_json_depth_within_limit!(json_code, max_nesting_depth, ctx \\ %{}) do
    unless is_binary(json_code) do
      Error.fail(ctx, :invalid_type, "expected binary")
    end

    unless is_integer(max_nesting_depth) and max_nesting_depth >= 0 do
      Error.fail(ctx, :invalid_options, "max_nesting_depth must be non-negative")
    end

    scan_json(json_code, 0, false, false, max_nesting_depth, ctx)
  end

  @doc """
  Checks Skir binary data positioned after the `"skir"` prefix.
  Leaves `bytes` unchanged. Binary arrays and value-bearing enum wrappers add
  one nesting level; scalar values have depth 0.
  """
  def expect_binary_depth_within_limit!(bytes, max_nesting_depth, ctx \\ %{}) do
    unless is_binary(bytes) do
      Error.fail(ctx, :invalid_type, "expected binary")
    end

    unless is_integer(max_nesting_depth) and max_nesting_depth >= 0 do
      Error.fail(ctx, :invalid_options, "max_nesting_depth must be non-negative")
    end

    scan_binary(bytes, [1], 1, max_nesting_depth, ctx)
  end

  defp scan_json(<<>>, 0, false, false, _max_depth, _ctx), do: :ok

  defp scan_json(<<>>, _depth, _in_string, _escaped, _max_depth, ctx) do
    Error.fail(ctx, :invalid_json, "Unterminated JSON string or container")
  end

  defp scan_json(<<_, rest::binary>>, depth, true, true, max_depth, ctx) do
    scan_json(rest, depth, true, false, max_depth, ctx)
  end

  defp scan_json(<<?\\, rest::binary>>, depth, true, false, max_depth, ctx) do
    scan_json(rest, depth, true, true, max_depth, ctx)
  end

  defp scan_json(<<?", rest::binary>>, depth, true, false, max_depth, ctx) do
    scan_json(rest, depth, false, false, max_depth, ctx)
  end

  defp scan_json(<<_, rest::binary>>, depth, true, false, max_depth, ctx) do
    scan_json(rest, depth, true, false, max_depth, ctx)
  end

  defp scan_json(<<?", rest::binary>>, depth, false, false, max_depth, ctx) do
    scan_json(rest, depth, true, false, max_depth, ctx)
  end

  defp scan_json(<<char, rest::binary>>, depth, false, false, max_depth, ctx)
       when char in [?[, ?{] do
    next_depth = depth + 1

    if next_depth > max_depth do
      Error.fail(ctx, :depth_limit, "Maximum JSON nesting depth #{max_depth} exceeded")
    end

    scan_json(rest, next_depth, false, false, max_depth, ctx)
  end

  defp scan_json(<<char, rest::binary>>, depth, false, false, max_depth, ctx)
       when char in [?], ?}] do
    next_depth = depth - 1

    if next_depth < 0 do
      Error.fail(ctx, :invalid_json, "Unmatched JSON closing delimiter")
    end

    scan_json(rest, next_depth, false, false, max_depth, ctx)
  end

  defp scan_json(<<_, rest::binary>>, depth, false, false, max_depth, ctx) do
    scan_json(rest, depth, false, false, max_depth, ctx)
  end

  defp scan_binary(<<>>, [], 0, _max_depth, _ctx), do: :ok

  defp scan_binary(_extra, [], 0, _max_depth, ctx) do
    Error.fail(ctx, :trailing_bytes, "Extra bytes after binary value")
  end

  defp scan_binary(rest, [0 | tail], stack_len, max_depth, ctx) do
    scan_binary(rest, tail, stack_len - 1, max_depth, ctx)
  end

  defp scan_binary(<<>>, [_ | _], _stack_len, _max_depth, ctx) do
    Error.fail(ctx, :truncated, "Unexpected EOF in Skir binary stream")
  end

  defp scan_binary(<<wire, rest::binary>>, [top | tail], stack_len, max_depth, ctx) do
    next_remaining = [top - 1 | tail]
    {children, after_scalar} = consume_wire(wire, rest, ctx)

    if wire in 246..254 and stack_len > max_depth do
      Error.fail(ctx, :depth_limit, "Maximum binary nesting depth #{max_depth} exceeded")
    end

    if children > 0 do
      scan_binary(after_scalar, [children | next_remaining], stack_len + 1, max_depth, ctx)
    else
      scan_binary(after_scalar, next_remaining, stack_len, max_depth, ctx)
    end
  end

  defp consume_wire(wire, rest, ctx) when wire in [232, 236],
    do: {0, skip_bytes(rest, 2, ctx)}

  defp consume_wire(wire, rest, ctx) when wire in [233, 237, 240],
    do: {0, skip_bytes(rest, 4, ctx)}

  defp consume_wire(wire, rest, ctx) when wire in [234, 238, 239, 241],
    do: {0, skip_bytes(rest, 8, ctx)}

  defp consume_wire(235, rest, ctx),
    do: {0, skip_bytes(rest, 1, ctx)}

  defp consume_wire(wire, rest, ctx) when wire in [243, 245] do
    {length, after_len} = decode_number(rest, ctx)

    if length < 0 do
      Error.fail(ctx, :invalid_length, "Negative binary byte length")
    end

    {0, skip_bytes(after_len, length, ctx)}
  end

  defp consume_wire(wire, rest, _ctx) when wire == 247 or wire in 251..254, do: {1, rest}
  defp consume_wire(248, rest, _ctx), do: {2, rest}
  defp consume_wire(249, rest, _ctx), do: {3, rest}

  defp consume_wire(250, rest, ctx) do
    {count, after_count} = decode_number(rest, ctx)

    if count < 0 do
      Error.fail(ctx, :invalid_length, "Negative binary element count")
    end

    {count, after_count}
  end

  defp consume_wire(_wire, rest, _ctx), do: {0, rest}

  defp skip_bytes(bin, n, _ctx) when is_integer(n) and n >= 0 and n <= byte_size(bin) do
    <<_::binary-size(^n), rest::binary>> = bin
    rest
  end

  defp skip_bytes(_bin, _n, ctx) do
    Error.fail(ctx, :truncated, "Unexpected EOF in Skir binary stream")
  end

  defp decode_number(<<n, rest::binary>>, _ctx) when n <= 231, do: {n, rest}
  defp decode_number(<<232, n::little-unsigned-16, rest::binary>>, _ctx), do: {n, rest}
  defp decode_number(<<233, n::little-unsigned-32, rest::binary>>, _ctx), do: {n, rest}
  defp decode_number(<<234, n::little-unsigned-64, rest::binary>>, _ctx), do: {n, rest}
  defp decode_number(<<235, n, rest::binary>>, _ctx), do: {n - 256, rest}
  defp decode_number(<<236, n::little-unsigned-16, rest::binary>>, _ctx), do: {n - 65_536, rest}
  defp decode_number(<<237, n::little-signed-32, rest::binary>>, _ctx), do: {n, rest}
  defp decode_number(<<238, n::little-signed-64, rest::binary>>, _ctx), do: {n, rest}
  defp decode_number(<<239, n::little-signed-64, rest::binary>>, _ctx), do: {n, rest}

  defp decode_number(<<240, n::little-float-32, rest::binary>>, _ctx), do: {trunc(n), rest}
  defp decode_number(<<240, _::binary-size(4), rest::binary>>, _ctx), do: {0, rest}

  defp decode_number(<<241, n::little-float-64, rest::binary>>, _ctx), do: {trunc(n), rest}
  defp decode_number(<<241, _::binary-size(8), rest::binary>>, _ctx), do: {0, rest}

  defp decode_number(_bin, ctx) do
    Error.fail(ctx, :truncated, "Unexpected EOF or invalid number wire tag")
  end
end
