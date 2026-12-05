defmodule Skir.JsonWriter do
  @moduledoc false

  @doc "Converts internal ordered JSON representation to standard Elixir JSON terms."
  def to_term({:__skir_object__, pairs}) do
    Map.new(pairs, fn {k, v} -> {k, to_term(v)} end)
  end

  def to_term(items) when is_list(items), do: Enum.map(items, &to_term/1)

  def to_term(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, to_term(v)} end)

  def to_term(v) when is_float(v) and v == 0.0, do: 0.0
  def to_term(v), do: v

  @doc "Encodes an internal JSON value as UTF-8 JSON binary (`:dense` compact or `:readable` 2-space indented)."
  def encode(term, :dense), do: term |> write_dense() |> IO.iodata_to_binary()
  def encode(term, :readable), do: term |> write_readable(0) |> IO.iodata_to_binary()

  defp write_dense(nil), do: "null"
  defp write_dense(true), do: "true"
  defp write_dense(false), do: "false"
  defp write_dense(n) when is_integer(n), do: Integer.to_string(n)
  defp write_dense(f) when is_float(f), do: format_float(f)
  defp write_dense(s) when is_binary(s), do: JSON.encode_to_iodata!(s)

  defp write_dense([]), do: "[]"

  defp write_dense([first | rest]) do
    [?[, write_dense(first), Enum.map(rest, &[?,, write_dense(&1)]), ?]]
  end

  defp write_dense({:__skir_object__, []}), do: "{}"

  defp write_dense({:__skir_object__, [{k1, v1} | rest]}) do
    [
      ?{,
      JSON.encode_to_iodata!(k1),
      ?:,
      write_dense(v1),
      Enum.map(rest, fn {k, v} -> [?,, JSON.encode_to_iodata!(k), ?:, write_dense(v)] end),
      ?}
    ]
  end

  defp write_dense(map) when is_map(map) and not is_struct(map) do
    pairs = map |> Map.to_list() |> Enum.sort_by(&elem(&1, 0))
    write_dense({:__skir_object__, pairs})
  end

  defp write_readable(nil, _indent), do: "null"
  defp write_readable(true, _indent), do: "true"
  defp write_readable(false, _indent), do: "false"
  defp write_readable(n, _indent) when is_integer(n), do: Integer.to_string(n)
  defp write_readable(f, _indent) when is_float(f), do: format_float(f)
  defp write_readable(s, _indent) when is_binary(s), do: JSON.encode_to_iodata!(s)

  defp write_readable([], _indent), do: "[]"

  defp write_readable([first | rest], indent) do
    next_indent = indent + 2
    pad = spaces(next_indent)

    [
      "[\n",
      pad,
      write_readable(first, next_indent),
      Enum.map(rest, &[",\n", pad, write_readable(&1, next_indent)]),
      "\n",
      spaces(indent),
      "]"
    ]
  end

  defp write_readable({:__skir_object__, []}, _indent), do: "{}"

  defp write_readable({:__skir_object__, [{k1, v1} | rest]}, indent) do
    next_indent = indent + 2
    pad = spaces(next_indent)

    [
      "{\n",
      pad,
      JSON.encode_to_iodata!(k1),
      ": ",
      write_readable(v1, next_indent),
      Enum.map(rest, fn {k, v} ->
        [",\n", pad, JSON.encode_to_iodata!(k), ": ", write_readable(v, next_indent)]
      end),
      "\n",
      spaces(indent),
      "}"
    ]
  end

  defp write_readable(map, indent) when is_map(map) and not is_struct(map) do
    pairs = map |> Map.to_list() |> Enum.sort_by(&elem(&1, 0))
    write_readable({:__skir_object__, pairs}, indent)
  end

  defp format_float(f) when f == 0.0, do: "0"

  defp format_float(f) do
    s = Float.to_string(f)

    if String.ends_with?(s, ".0") and not String.contains?(s, ["e", "E"]) do
      binary_part(s, 0, byte_size(s) - 2)
    else
      s
    end
  end

  defp spaces(0), do: ""
  defp spaces(n), do: :binary.copy(" ", n)
end
