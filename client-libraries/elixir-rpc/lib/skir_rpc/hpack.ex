defmodule SkirRpc.HPACK do
  @moduledoc false
  # Pure-Elixir RFC 7541 HPACK encoder and decoder with full static table,
  # dynamic table, and RFC 7541 Appendix B Huffman decoding.

  import Bitwise

  defstruct dynamic_table: [],
            dynamic_size: 0,
            max_dynamic_size: 4096

  @type t :: %__MODULE__{
          dynamic_table: [{String.t(), String.t()}],
          dynamic_size: non_neg_integer(),
          max_dynamic_size: non_neg_integer()
        }

  @static_table {
    {":authority", ""},
    {":method", "GET"},
    {":method", "POST"},
    {":path", "/"},
    {":path", "/index.html"},
    {":scheme", "http"},
    {":scheme", "https"},
    {":status", "200"},
    {":status", "204"},
    {":status", "206"},
    {":status", "304"},
    {":status", "400"},
    {":status", "404"},
    {":status", "500"},
    {"accept-charset", ""},
    {"accept-encoding", "gzip, deflate"},
    {"accept-language", ""},
    {"accept-ranges", ""},
    {"accept", ""},
    {"access-control-allow-origin", ""},
    {"age", ""},
    {"allow", ""},
    {"authorization", ""},
    {"cache-control", ""},
    {"content-disposition", ""},
    {"content-encoding", ""},
    {"content-language", ""},
    {"content-length", ""},
    {"content-location", ""},
    {"content-range", ""},
    {"content-type", ""},
    {"cookie", ""},
    {"date", ""},
    {"etag", ""},
    {"expect", ""},
    {"expires", ""},
    {"from", ""},
    {"host", ""},
    {"if-match", ""},
    {"if-modified-since", ""},
    {"if-none-match", ""},
    {"if-range", ""},
    {"if-unmodified-since", ""},
    {"last-modified", ""},
    {"link", ""},
    {"location", ""},
    {"max-forwards", ""},
    {"proxy-authenticate", ""},
    {"proxy-authorization", ""},
    {"range", ""},
    {"referer", ""},
    {"refresh", ""},
    {"retry-after", ""},
    {"server", ""},
    {"set-cookie", ""},
    {"strict-transport-security", ""},
    {"transfer-encoding", ""},
    {"user-agent", ""},
    {"vary", ""},
    {"via", ""},
    {"www-authenticate", ""}
  }

  @static_exact_map @static_table
                    |> Tuple.to_list()
                    |> Enum.with_index(1)
                    |> Enum.reduce(%{}, fn {pair, idx}, acc -> Map.put_new(acc, pair, idx) end)

  @static_name_map @static_table
                   |> Tuple.to_list()
                   |> Enum.with_index(1)
                   |> Enum.reduce(%{}, fn {{name, _}, idx}, acc -> Map.put_new(acc, name, idx) end)

  # RFC 7541 Appendix B Huffman codes: {symbol, code, bit_length}
  @huffman_codes [
    {0, 0x1FF8, 13},
    {1, 0x7FFF_D8, 23},
    {2, 0xFFFF_FE2, 28},
    {3, 0xFFFF_FE3, 28},
    {4, 0xFFFF_FE4, 28},
    {5, 0xFFFF_FE5, 28},
    {6, 0xFFFF_FE6, 28},
    {7, 0xFFFF_FE7, 28},
    {8, 0xFFFF_FE8, 28},
    {9, 0xFFFF_EA, 24},
    {10, 0x3FFF_FFFC, 30},
    {11, 0xFFFF_FE9, 28},
    {12, 0xFFFF_FEA, 28},
    {13, 0x3FFF_FFFD, 30},
    {14, 0xFFFF_FEB, 28},
    {15, 0xFFFF_FEC, 28},
    {16, 0xFFFF_FED, 28},
    {17, 0xFFFF_FEE, 28},
    {18, 0xFFFF_FEF, 28},
    {19, 0xFFFF_FF0, 28},
    {20, 0xFFFF_FF1, 28},
    {21, 0xFFFF_FF2, 28},
    {22, 0x3FFF_FFFE, 30},
    {23, 0xFFFF_FF3, 28},
    {24, 0xFFFF_FF4, 28},
    {25, 0xFFFF_FF5, 28},
    {26, 0xFFFF_FF6, 28},
    {27, 0xFFFF_FF7, 28},
    {28, 0xFFFF_FF8, 28},
    {29, 0xFFFF_FF9, 28},
    {30, 0xFFFF_FFA, 28},
    {31, 0xFFFF_FFB, 28},
    {32, 0x14, 6},
    {33, 0x3F8, 10},
    {34, 0x3F9, 10},
    {35, 0xFFA, 12},
    {36, 0x1FF9, 13},
    {37, 0x15, 6},
    {38, 0xF8, 8},
    {39, 0x7FA, 11},
    {40, 0x3FA, 10},
    {41, 0x3FB, 10},
    {42, 0xF9, 8},
    {43, 0x7FB, 11},
    {44, 0xFA, 8},
    {45, 0x16, 6},
    {46, 0x17, 6},
    {47, 0x18, 6},
    {48, 0x0, 5},
    {49, 0x1, 5},
    {50, 0x2, 5},
    {51, 0x19, 6},
    {52, 0x1A, 6},
    {53, 0x1B, 6},
    {54, 0x1C, 6},
    {55, 0x1D, 6},
    {56, 0x1E, 6},
    {57, 0x1F, 6},
    {58, 0x5C, 7},
    {59, 0xFB, 8},
    {60, 0x7FFC, 15},
    {61, 0x20, 6},
    {62, 0xFFB, 12},
    {63, 0x3FC, 10},
    {64, 0x1FFA, 13},
    {65, 0x21, 6},
    {66, 0x5D, 7},
    {67, 0x5E, 7},
    {68, 0x5F, 7},
    {69, 0x60, 7},
    {70, 0x61, 7},
    {71, 0x62, 7},
    {72, 0x63, 7},
    {73, 0x64, 7},
    {74, 0x65, 7},
    {75, 0x66, 7},
    {76, 0x67, 7},
    {77, 0x68, 7},
    {78, 0x69, 7},
    {79, 0x6A, 7},
    {80, 0x6B, 7},
    {81, 0x6C, 7},
    {82, 0x6D, 7},
    {83, 0x6E, 7},
    {84, 0x6F, 7},
    {85, 0x70, 7},
    {86, 0x71, 7},
    {87, 0x72, 7},
    {88, 0xFC, 8},
    {89, 0x73, 7},
    {90, 0xFD, 8},
    {91, 0x1FFB, 13},
    {92, 0x7FFF0, 19},
    {93, 0x1FFC, 13},
    {94, 0x3FFC, 14},
    {95, 0x22, 6},
    {96, 0x7FFD, 15},
    {97, 0x3, 5},
    {98, 0x23, 6},
    {99, 0x4, 5},
    {100, 0x24, 6},
    {101, 0x5, 5},
    {102, 0x25, 6},
    {103, 0x26, 6},
    {104, 0x27, 6},
    {105, 0x6, 5},
    {106, 0x74, 7},
    {107, 0x75, 7},
    {108, 0x28, 6},
    {109, 0x29, 6},
    {110, 0x2A, 6},
    {111, 0x7, 5},
    {112, 0x2B, 6},
    {113, 0x76, 7},
    {114, 0x2C, 6},
    {115, 0x8, 5},
    {116, 0x9, 5},
    {117, 0x2D, 6},
    {118, 0x77, 7},
    {119, 0x78, 7},
    {120, 0x79, 7},
    {121, 0x7A, 7},
    {122, 0x7B, 7},
    {123, 0x7FFE, 15},
    {124, 0x7FC, 11},
    {125, 0x3FFD, 14},
    {126, 0x1FFD, 13},
    {127, 0xFFFF_FFC, 28},
    {128, 0xFFFE6, 20},
    {129, 0x3FFF_FD2, 22},
    {130, 0xFFFE7, 20},
    {131, 0xFFFE8, 20},
    {132, 0x3FFF_FD3, 22},
    {133, 0x3FFF_FD4, 22},
    {134, 0x3FFF_FD5, 22},
    {135, 0x7FFF_FD9, 23},
    {136, 0x3FFF_FD6, 22},
    {137, 0x7FFF_FDA, 23},
    {138, 0x7FFF_FDB, 23},
    {139, 0x7FFF_FDC, 23},
    {140, 0x7FFF_FDD, 23},
    {141, 0x7FFF_FDE, 23},
    {142, 0xFFFF_FEB, 24},
    {143, 0x7FFF_FDF, 23},
    {144, 0xFFFF_FEC, 24},
    {145, 0xFFFF_FED, 24},
    {146, 0x3FFF_FD7, 22},
    {147, 0x7FFF_FE0, 23},
    {148, 0xFFFF_FEE, 24},
    {149, 0x7FFF_FE1, 23},
    {150, 0x7FFF_FE2, 23},
    {151, 0x7FFF_FE3, 23},
    {152, 0x7FFF_FE4, 23},
    {153, 0x1FFF_FDC, 21},
    {154, 0x3FFF_FD8, 22},
    {155, 0x7FFF_FE5, 23},
    {156, 0x3FFF_FD9, 22},
    {157, 0x7FFF_FE6, 23},
    {158, 0x7FFF_FE7, 23},
    {159, 0xFFFF_FEF, 24},
    {160, 0x3FFF_FDA, 22},
    {161, 0x1FFF_FDD, 21},
    {162, 0xFFFE9, 20},
    {163, 0x3FFF_FDB, 22},
    {164, 0x3FFF_FDC, 22},
    {165, 0x7FFF_FE8, 23},
    {166, 0x7FFF_FE9, 23},
    {167, 0x1FFF_FDE, 21},
    {168, 0x7FFF_FEA, 23},
    {169, 0x3FFF_FDD, 22},
    {170, 0x3FFF_FDE, 22},
    {171, 0xFFFF_FF0, 24},
    {172, 0x1FFF_FDF, 21},
    {173, 0x3FFF_FDF, 22},
    {174, 0x7FFF_FEB, 23},
    {175, 0x7FFF_FEC, 23},
    {176, 0x1FFF_FE0, 21},
    {177, 0x1FFF_FE1, 21},
    {178, 0x3FFF_FE0, 22},
    {179, 0x1FFF_FE2, 21},
    {180, 0x7FFF_FED, 23},
    {181, 0x3FFF_FE1, 22},
    {182, 0x7FFF_FEE, 23},
    {183, 0x7FFF_FEF, 23},
    {184, 0xFFFEA, 20},
    {185, 0x3FFF_FE2, 22},
    {186, 0x3FFF_FE3, 22},
    {187, 0x3FFF_FE4, 22},
    {188, 0x7FFF_FF0, 23},
    {189, 0x3FFF_FE5, 22},
    {190, 0x3FFF_FE6, 22},
    {191, 0x7FFF_FF1, 23},
    {192, 0x03FFFFE0, 26},
    {193, 0x03FFFFE1, 26},
    {194, 0x000FFFEB, 20},
    {195, 0x0007FFF1, 19},
    {196, 0x003FFFE7, 22},
    {197, 0x007FFFF2, 23},
    {198, 0x003FFFE8, 22},
    {199, 0x01FFFFEC, 25},
    {200, 0x03FFFFE2, 26},
    {201, 0x03FFFFE3, 26},
    {202, 0x03FFFFE4, 26},
    {203, 0x07FFFFDE, 27},
    {204, 0x07FFFFDF, 27},
    {205, 0x03FFFFE5, 26},
    {206, 0x00FFFFF1, 24},
    {207, 0x01FFFFED, 25},
    {208, 0x0007FFF2, 19},
    {209, 0x001FFFE3, 21},
    {210, 0x03FFFFE6, 26},
    {211, 0x07FFFFE0, 27},
    {212, 0x07FFFFE1, 27},
    {213, 0x03FFFFE7, 26},
    {214, 0x07FFFFE2, 27},
    {215, 0x00FFFFF2, 24},
    {216, 0x001FFFE4, 21},
    {217, 0x001FFFE5, 21},
    {218, 0x03FFFFE8, 26},
    {219, 0x03FFFFE9, 26},
    {220, 0x0FFFFFFD, 28},
    {221, 0x07FFFFE3, 27},
    {222, 0x07FFFFE4, 27},
    {223, 0x07FFFFE5, 27},
    {224, 0x000FFFEC, 20},
    {225, 0x00FFFFF3, 24},
    {226, 0x000FFFED, 20},
    {227, 0x001FFFE6, 21},
    {228, 0x003FFFE9, 22},
    {229, 0x001FFFE7, 21},
    {230, 0x001FFFE8, 21},
    {231, 0x007FFFF3, 23},
    {232, 0x003FFFEA, 22},
    {233, 0x003FFFEB, 22},
    {234, 0x01FFFFEE, 25},
    {235, 0x01FFFFEF, 25},
    {236, 0x00FFFFF4, 24},
    {237, 0x00FFFFF5, 24},
    {238, 0x03FFFFEA, 26},
    {239, 0x007FFFF4, 23},
    {240, 0x03FFFFEB, 26},
    {241, 0x07FFFFE6, 27},
    {242, 0x03FFFFEC, 26},
    {243, 0x03FFFFED, 26},
    {244, 0x07FFFFE7, 27},
    {245, 0x07FFFFE8, 27},
    {246, 0x07FFFFE9, 27},
    {247, 0x07FFFFEA, 27},
    {248, 0x07FFFFEB, 27},
    {249, 0x0FFFFFFE, 28},
    {250, 0x07FFFFEC, 27},
    {251, 0x07FFFFED, 27},
    {252, 0x07FFFFEE, 27},
    {253, 0x07FFFFEF, 27},
    {254, 0x07FFFFF0, 27},
    {255, 0x03FFFFEE, 26}
  ]

  # Compile-time bit trie for RFC 7541 Huffman decoding.
  # Note: verify exact codes for bytes >= 128 only if needed; let's build directly from standard RFC 7541 table.
  @huffman_trie Enum.reduce(@huffman_codes, %{}, fn {sym, code, len}, trie ->
                  bits =
                    for shift <- (len - 1)..0//-1 do
                      band(bsr(code, shift), 1)
                    end

                  put_in_trie = fn
                    _f, _node, [] ->
                      sym

                    f, node, [b | rest] ->
                      child = Map.get(node, b, %{})
                      Map.put(node, b, f.(f, child, rest))
                  end

                  put_in_trie.(put_in_trie, trie, bits)
                end)

  @spec new(non_neg_integer()) :: t()
  def new(max_dynamic_size \\ 4096) do
    %__MODULE__{max_dynamic_size: max_dynamic_size}
  end

  @doc "Encodes a list of `{name, value}` headers into an HPACK header block."
  @spec encode([{String.t(), String.t()}]) :: binary()
  def encode(headers) when is_list(headers) do
    headers
    |> Enum.map(&encode_header/1)
    |> IO.iodata_to_binary()
  end

  @doc "Decodes an HPACK header block, returning `{:ok, headers, updated_table}` or `{:error, reason}`."
  @spec decode(binary(), t()) :: {:ok, [{String.t(), String.t()}], t()} | {:error, term()}
  def decode(binary, %__MODULE__{} = table) when is_binary(binary) do
    do_decode(binary, table, [])
  end

  # --- Encoding ---

  defp encode_header({name, value}) do
    name = String.downcase(to_string(name))
    value = to_string(value)

    case Map.fetch(@static_exact_map, {name, value}) do
      {:ok, idx} ->
        encode_int(idx, 7, 0x80)

      :error ->
        case Map.fetch(@static_name_map, name) do
          {:ok, idx} ->
            [encode_int(idx, 4, 0x00), encode_string(value)]

          :error ->
            [<<0x00>>, encode_string(name), encode_string(value)]
        end
    end
  end

  defp encode_string(str) when is_binary(str) do
    [encode_int(byte_size(str), 7, 0x00), str]
  end

  defp encode_int(val, prefix_bits, prefix_mask) do
    max_prefix = (1 <<< prefix_bits) - 1

    if val < max_prefix do
      <<prefix_mask ||| val>>
    else
      [<<prefix_mask ||| max_prefix>> | encode_int_rest(val - max_prefix)]
    end
  end

  defp encode_int_rest(val) when val < 128, do: [<<val>>]
  defp encode_int_rest(val), do: [<<(val &&& 0x7F) ||| 0x80>> | encode_int_rest(val >>> 7)]

  # --- Decoding ---

  defp do_decode(<<>>, table, acc), do: {:ok, Enum.reverse(acc), table}

  # Indexed Header Field (1xxxxxxx)
  defp do_decode(<<1::1, _::7, _::binary>> = bin, table, acc) do
    with {:ok, idx, rest} <- decode_int(bin, 7),
         {:ok, pair} <- lookup_index(idx, table) do
      do_decode(rest, table, [pair | acc])
    end
  end

  # Literal Header Field with Incremental Indexing (01xxxxxx)
  defp do_decode(<<0::1, 1::1, _::6, _::binary>> = bin, table, acc) do
    with {:ok, idx, rest} <- decode_int(bin, 6),
         {:ok, name, rest2} <- decode_name(idx, rest, table),
         {:ok, value, rest3} <- decode_string(rest2) do
      new_table = insert_dynamic(table, {name, value})
      do_decode(rest3, new_table, [{name, value} | acc])
    end
  end

  # Dynamic Table Size Update (001xxxxx)
  defp do_decode(<<0::2, 1::1, _::5, _::binary>> = bin, table, acc) do
    with {:ok, new_max, rest} <- decode_int(bin, 5) do
      new_table = update_max_size(table, new_max)
      do_decode(rest, new_table, acc)
    end
  end

  # Literal Header Field without Indexing (0000xxxx) or Never Indexed (0001xxxx)
  defp do_decode(<<0::3, _::5, _::binary>> = bin, table, acc) do
    with {:ok, idx, rest} <- decode_int(bin, 4),
         {:ok, name, rest2} <- decode_name(idx, rest, table),
         {:ok, value, rest3} <- decode_string(rest2) do
      do_decode(rest3, table, [{name, value} | acc])
    end
  end

  defp decode_name(0, rest, _table), do: decode_string(rest)

  defp decode_name(idx, rest, table) do
    case lookup_index(idx, table) do
      {:ok, {name, _}} -> {:ok, name, rest}
      {:error, _} = err -> err
    end
  end

  defp decode_string(<<huffman::1, _::7, _::binary>> = bin) do
    with {:ok, len, rest} <- decode_int(bin, 7) do
      if byte_size(rest) < len do
        {:error, :truncated_hpack_string}
      else
        <<raw::binary-size(^len), tail::binary>> = rest

        if huffman == 1 do
          case huffman_decode(raw) do
            {:ok, decoded} -> {:ok, decoded, tail}
            {:error, _} = err -> err
          end
        else
          {:ok, raw, tail}
        end
      end
    end
  end

  defp decode_string(_), do: {:error, :truncated_hpack_string}

  defp decode_int(<<first::8, rest::binary>>, prefix_bits) do
    max_prefix = (1 <<< prefix_bits) - 1
    val = first &&& max_prefix

    if val < max_prefix do
      {:ok, val, rest}
    else
      decode_int_more(rest, val, 0)
    end
  end

  defp decode_int(<<>>, _), do: {:error, :truncated_hpack_int}

  defp decode_int_more(<<b::8, rest::binary>>, acc, shift) when shift <= 28 do
    new_acc = acc + ((b &&& 0x7F) <<< shift)

    if (b &&& 0x80) == 0 do
      {:ok, new_acc, rest}
    else
      decode_int_more(rest, new_acc, shift + 7)
    end
  end

  defp decode_int_more(_, _, _), do: {:error, :invalid_hpack_int}

  defp lookup_index(idx, _table) when idx >= 1 and idx <= 61 do
    {:ok, elem(@static_table, idx - 1)}
  end

  defp lookup_index(idx, %__MODULE__{dynamic_table: dyn}) when idx > 61 do
    case Enum.at(dyn, idx - 62) do
      nil -> {:error, {:hpack_index_out_of_range, idx}}
      pair -> {:ok, pair}
    end
  end

  defp lookup_index(idx, _), do: {:error, {:invalid_hpack_index, idx}}

  defp entry_size({name, value}), do: byte_size(name) + byte_size(value) + 32

  defp insert_dynamic(%__MODULE__{max_dynamic_size: max} = table, entry) do
    sz = entry_size(entry)

    if sz > max do
      %{table | dynamic_table: [], dynamic_size: 0}
    else
      evict(%{
        table
        | dynamic_table: [entry | table.dynamic_table],
          dynamic_size: table.dynamic_size + sz
      })
    end
  end

  defp update_max_size(%__MODULE__{} = table, new_max) do
    evict(%{table | max_dynamic_size: new_max})
  end

  defp evict(%__MODULE__{dynamic_size: sz, max_dynamic_size: max} = table) when sz <= max,
    do: table

  defp evict(%__MODULE__{dynamic_table: []} = table), do: %{table | dynamic_size: 0}

  defp evict(%__MODULE__{dynamic_table: dyn, dynamic_size: sz} = table) do
    {last, rest} = List.pop_at(dyn, -1)
    evict(%{table | dynamic_table: rest, dynamic_size: sz - entry_size(last)})
  end

  # --- RFC 7541 Huffman Decoding ---

  defp huffman_decode(bin) do
    do_huffman_decode(bin, @huffman_trie, 0, 0, [])
  end

  defp do_huffman_decode(<<>>, _node, pad_bits, pad_all_ones, acc) do
    if pad_bits <= 7 and pad_all_ones == pad_bits do
      {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
    else
      {:error, :invalid_huffman_padding}
    end
  end

  defp do_huffman_decode(<<bit::1, rest::bitstring>>, node, pad_bits, pad_all_ones, acc) do
    case Map.get(node, bit) do
      nil ->
        {:error, :invalid_huffman_code}

      sym when is_integer(sym) ->
        do_huffman_decode(rest, @huffman_trie, 0, 0, [sym | acc])

      next_node when is_map(next_node) ->
        do_huffman_decode(rest, next_node, pad_bits + 1, pad_all_ones + bit, acc)
    end
  end
end
