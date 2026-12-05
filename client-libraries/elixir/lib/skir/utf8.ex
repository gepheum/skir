defmodule Skir.Utf8 do
  @moduledoc false

  @replacement <<0xEF, 0xBF, 0xBD>>

  @doc """
  Replaces invalid UTF-8 maximal subparts with U+FFFD (`\\uFFFD`).
  Returns `bytes` unchanged with zero allocation when already valid UTF-8.
  """
  def sanitize(bytes) when is_binary(bytes) do
    if String.valid?(bytes), do: bytes, else: do_sanitize(bytes, <<>>)
  end

  defp do_sanitize(<<>>, acc), do: acc

  defp do_sanitize(<<cp::utf8, rest::binary>>, acc),
    do: do_sanitize(rest, <<acc::binary, cp::utf8>>)

  # Truncated 3-byte prefixes (valid 2-byte prefix followed by non-continuation or EOF)
  defp do_sanitize(<<0xE0, b1, rest::binary>>, acc) when b1 in 0xA0..0xBF,
    do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<b0, b1, rest::binary>>, acc)
       when b0 in 0xE1..0xEC and b1 in 0x80..0xBF,
       do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<0xED, b1, rest::binary>>, acc) when b1 in 0x80..0x9F,
    do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<b0, b1, rest::binary>>, acc)
       when b0 in 0xEE..0xEF and b1 in 0x80..0xBF,
       do: do_sanitize(rest, <<acc::binary, @replacement>>)

  # Truncated 4-byte prefixes (valid 2- or 3-byte prefix)
  defp do_sanitize(<<0xF0, b1, b2, rest::binary>>, acc)
       when b1 in 0x90..0xBF and b2 in 0x80..0xBF,
       do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<0xF0, b1, rest::binary>>, acc) when b1 in 0x90..0xBF,
    do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<b0, b1, b2, rest::binary>>, acc)
       when b0 in 0xF1..0xF3 and b1 in 0x80..0xBF and b2 in 0x80..0xBF,
       do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<b0, b1, rest::binary>>, acc)
       when b0 in 0xF1..0xF3 and b1 in 0x80..0xBF,
       do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<0xF4, b1, b2, rest::binary>>, acc)
       when b1 in 0x80..0x8F and b2 in 0x80..0xBF,
       do: do_sanitize(rest, <<acc::binary, @replacement>>)

  defp do_sanitize(<<0xF4, b1, rest::binary>>, acc) when b1 in 0x80..0x8F,
    do: do_sanitize(rest, <<acc::binary, @replacement>>)

  # Single invalid byte (including 0x80..0xC1, 0xF5..0xFF, CESU-8 surrogates 0xED 0xA0..0xBF, etc.)
  defp do_sanitize(<<_bad, rest::binary>>, acc),
    do: do_sanitize(rest, <<acc::binary, @replacement>>)

  @doc """
  Replaces lone UTF-16 surrogate escapes (`\\uD800`..`\\uDFFF`) inside JSON string
  literals with `\\uFFFD` while preserving valid high+low surrogate pairs.
  """
  def sanitize_json_surrogates(code) when is_binary(code) do
    case :binary.match(code, ["\\uD", "\\ud"]) do
      :nomatch -> code
      _ -> scan_json_outside(code, <<>>)
    end
  end

  defp scan_json_outside(<<>>, acc), do: acc

  defp scan_json_outside(<<?", rest::binary>>, acc),
    do: scan_json_string(rest, <<acc::binary, ?">>)

  defp scan_json_outside(<<ch, rest::binary>>, acc),
    do: scan_json_outside(rest, <<acc::binary, ch>>)

  defp scan_json_string(<<>>, acc), do: acc

  defp scan_json_string(<<?", rest::binary>>, acc),
    do: scan_json_outside(rest, <<acc::binary, ?">>)

  defp scan_json_string(<<?\\, ?u, h1, h2, h3, h4, rest::binary>>, acc) do
    case parse_hex4(h1, h2, h3, h4) do
      {:ok, cp} when cp in 0xD800..0xDBFF ->
        case rest do
          <<?\\, ?u, l1, l2, l3, l4, tail::binary>> ->
            case parse_hex4(l1, l2, l3, l4) do
              {:ok, low} when low in 0xDC00..0xDFFF ->
                scan_json_string(
                  tail,
                  <<acc::binary, ?\\, ?u, h1, h2, h3, h4, ?\\, ?u, l1, l2, l3, l4>>
                )

              _ ->
                scan_json_string(rest, <<acc::binary, "\\uFFFD">>)
            end

          _ ->
            scan_json_string(rest, <<acc::binary, "\\uFFFD">>)
        end

      {:ok, cp} when cp in 0xDC00..0xDFFF ->
        scan_json_string(rest, <<acc::binary, "\\uFFFD">>)

      _ ->
        scan_json_string(rest, <<acc::binary, ?\\, ?u, h1, h2, h3, h4>>)
    end
  end

  defp scan_json_string(<<?\\, ch, rest::binary>>, acc),
    do: scan_json_string(rest, <<acc::binary, ?\\, ch>>)

  defp scan_json_string(<<ch, rest::binary>>, acc),
    do: scan_json_string(rest, <<acc::binary, ch>>)

  defp parse_hex4(a, b, c, d) do
    with {:ok, v1} <- hex_nibble(a),
         {:ok, v2} <- hex_nibble(b),
         {:ok, v3} <- hex_nibble(c),
         {:ok, v4} <- hex_nibble(d) do
      {:ok, v1 * 4096 + v2 * 256 + v3 * 16 + v4}
    end
  end

  defp hex_nibble(c) when c in ?0..?9, do: {:ok, c - ?0}
  defp hex_nibble(c) when c in ?A..?F, do: {:ok, c - ?A + 10}
  defp hex_nibble(c) when c in ?a..?f, do: {:ok, c - ?a + 10}
  defp hex_nibble(_), do: :error
end
