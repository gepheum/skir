defmodule Skir.RPC.TypeDescriptor do
  @moduledoc """
  Builds, serializes, and parses the self-describing type JSON used by Skir reflection,
  SkirRPC's `list` endpoint, and Skir Studio.
  """

  alias Skir.JsonWriter

  @enforce_keys [:type, :records]
  defstruct [:type, :records]

  @type t :: %__MODULE__{
          type: map(),
          records: [map()]
        }

  @primitive_types [
    :bool,
    :int32,
    :int64,
    :hash64,
    :float32,
    :float64,
    :timestamp,
    :string,
    :bytes
  ]

  @primitive_strings MapSet.new(@primitive_types, &Atom.to_string/1)

  @doc "Builds a `%Skir.RPC.TypeDescriptor{}` from a `Skir.type()`."
  @spec from_type(Skir.type()) :: t()
  def from_type(type) do
    map = to_map(type)
    %__MODULE__{type: map["type"], records: map["records"]}
  end

  @doc "Returns a JSON-compatible map representation of a `Skir.type()` or `%Skir.RPC.TypeDescriptor{}`."
  @spec to_map(Skir.type() | t()) :: map()
  def to_map(%__MODULE__{} = td), do: JsonWriter.to_term(ordered_from_descriptor(td))
  def to_map(type), do: JsonWriter.to_term(ordered_from_type(type))

  @doc "Returns the 2-space pretty-printed JSON string for a `Skir.type()` or `%Skir.RPC.TypeDescriptor{}`."
  @spec to_json(Skir.type() | t()) :: binary()
  def to_json(%__MODULE__{} = td), do: JsonWriter.encode(ordered_from_descriptor(td), :readable)
  def to_json(type), do: JsonWriter.encode(ordered_from_type(type), :readable)

  @doc "Parses a `%Skir.RPC.TypeDescriptor{}` from a UTF-8 JSON string."
  @spec from_json(binary()) :: {:ok, t()} | {:error, String.t()}
  def from_json(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, map} when is_map(map) -> from_map(map)
      {:ok, _} -> {:error, "expected TypeDescriptor JSON object"}
      {:error, _} -> {:error, "invalid JSON in TypeDescriptor"}
    end
  end

  def from_json(_), do: {:error, "expected binary JSON string"}

  @doc "Like `from_json/1`, but raises `ArgumentError` on failure."
  @spec from_json!(binary()) :: t()
  def from_json!(json) do
    case from_json(json) do
      {:ok, td} -> td
      {:error, msg} -> raise ArgumentError, msg
    end
  end

  @doc "Parses a `%Skir.RPC.TypeDescriptor{}` from a decoded JSON map."
  @spec from_map(map()) :: {:ok, t()} | {:error, String.t()}
  def from_map(%{"type" => raw_type, "records" => raw_records}) when is_list(raw_records) do
    with {:ok, type_sig} <- parse_signature(raw_type),
         {:ok, records} <- parse_records(raw_records) do
      root_id =
        case type_sig do
          %{"kind" => "record", "value" => id} -> id
          _ -> nil
        end

      sorted_records =
        Enum.sort_by(records, fn rec ->
          {if(rec["id"] == root_id, do: 0, else: 1), rec["id"]}
        end)

      {:ok, %__MODULE__{type: type_sig, records: sorted_records}}
    end
  end

  def from_map(_), do: {:error, "TypeDescriptor must contain 'type' and 'records' fields"}

  @doc "Like `from_map/1`, but raises `ArgumentError` on failure."
  @spec from_map!(map()) :: t()
  def from_map!(map) do
    case from_map(map) do
      {:ok, td} -> td
      {:error, msg} -> raise ArgumentError, msg
    end
  end

  @doc false
  def ordered_from_type(type) do
    records = collect(type, %{})

    root_id =
      case type do
        {:record, mod} -> mod.schema().key
        _ -> nil
      end

    sorted_records =
      records
      |> Map.values()
      |> Enum.sort_by(fn {id, _ordered} ->
        {if(id == root_id, do: 0, else: 1), id}
      end)
      |> Enum.map(&elem(&1, 1))

    {:__skir_object__, [{"type", ordered_signature(type)}, {"records", sorted_records}]}
  end

  defp ordered_from_descriptor(%__MODULE__{type: type_sig, records: records}) do
    root_id =
      case type_sig do
        %{"kind" => "record", "value" => id} -> id
        _ -> nil
      end

    sorted_records =
      records
      |> Enum.sort_by(fn rec ->
        {if(rec["id"] == root_id, do: 0, else: 1), rec["id"]}
      end)
      |> Enum.map(&ordered_parsed_record/1)

    {:__skir_object__,
     [{"type", ordered_parsed_signature(type_sig)}, {"records", sorted_records}]}
  end

  defp collect(type, acc) when type in @primitive_types, do: acc
  defp collect({:optional, inner}, acc), do: collect(inner, acc)
  defp collect({:array, inner}, acc), do: collect(inner, acc)

  defp collect({:array, inner, key_extractor}, acc) when is_binary(key_extractor),
    do: collect(inner, acc)

  defp collect({:record, mod}, acc) when is_atom(mod) do
    schema = mod.schema()
    id = schema.key

    if Map.has_key?(acc, id) do
      acc
    else
      acc = Map.put(acc, id, nil)

      acc =
        Enum.reduce(schema.fields, acc, fn field, nested ->
          if field.type, do: collect(field.type, nested), else: nested
        end)

      Map.put(acc, id, {id, ordered_record_descriptor(schema)})
    end
  end

  defp collect(type, _acc), do: raise(ArgumentError, "invalid Skir type: #{inspect(type)}")

  defp ordered_record_descriptor(%{kind: :struct} = schema) do
    fields =
      schema.fields
      |> Enum.sort_by(& &1.number)
      |> Enum.map(fn field ->
        pairs = [
          {"name", field.json_name},
          {"number", field.number},
          {"type", ordered_signature(field.type)}
        ]

        {:__skir_object__, maybe_append_doc(pairs, Map.get(field, :doc, ""))}
      end)

    pairs =
      [{"kind", "struct"}, {"id", schema.key}]
      |> maybe_append_doc(Map.get(schema, :doc, ""))
      |> Kernel.++([{"fields", fields}])
      |> maybe_append_removed(schema.removed)

    {:__skir_object__, pairs}
  end

  defp ordered_record_descriptor(%{kind: :enum} = schema) do
    variants =
      schema.fields
      |> Enum.sort_by(& &1.number)
      |> Enum.map(fn field ->
        pairs = [{"name", field.json_name}, {"number", field.number}]
        pairs = if field.type, do: pairs ++ [{"type", ordered_signature(field.type)}], else: pairs
        {:__skir_object__, maybe_append_doc(pairs, Map.get(field, :doc, ""))}
      end)

    pairs =
      [{"kind", "enum"}, {"id", schema.key}]
      |> maybe_append_doc(Map.get(schema, :doc, ""))
      |> Kernel.++([{"variants", variants}])
      |> maybe_append_removed(schema.removed)

    {:__skir_object__, pairs}
  end

  defp ordered_signature(type) when type in @primitive_types do
    {:__skir_object__, [{"kind", "primitive"}, {"value", Atom.to_string(type)}]}
  end

  defp ordered_signature({:optional, inner}) do
    {:__skir_object__, [{"kind", "optional"}, {"value", ordered_signature(inner)}]}
  end

  defp ordered_signature({:array, inner}) do
    {:__skir_object__,
     [{"kind", "array"}, {"value", {:__skir_object__, [{"item", ordered_signature(inner)}]}}]}
  end

  defp ordered_signature({:array, inner, key_extractor}) when is_binary(key_extractor) do
    inner_pairs = [{"item", ordered_signature(inner)}]

    inner_pairs =
      if key_extractor == "",
        do: inner_pairs,
        else: inner_pairs ++ [{"key_extractor", key_extractor}]

    {:__skir_object__, [{"kind", "array"}, {"value", {:__skir_object__, inner_pairs}}]}
  end

  defp ordered_signature({:record, mod}) when is_atom(mod) do
    {:__skir_object__, [{"kind", "record"}, {"value", mod.schema().key}]}
  end

  defp ordered_signature(type), do: raise(ArgumentError, "invalid Skir type: #{inspect(type)}")

  defp ordered_parsed_signature(%{"kind" => "primitive", "value" => p}),
    do: {:__skir_object__, [{"kind", "primitive"}, {"value", p}]}

  defp ordered_parsed_signature(%{"kind" => "optional", "value" => inner}),
    do: {:__skir_object__, [{"kind", "optional"}, {"value", ordered_parsed_signature(inner)}]}

  defp ordered_parsed_signature(%{"kind" => "record", "value" => id}),
    do: {:__skir_object__, [{"kind", "record"}, {"value", id}]}

  defp ordered_parsed_signature(%{"kind" => "array", "value" => %{"item" => item} = val}) do
    inner_pairs = [{"item", ordered_parsed_signature(item)}]

    inner_pairs =
      case Map.get(val, "key_extractor") do
        ke when is_binary(ke) and ke != "" -> inner_pairs ++ [{"key_extractor", ke}]
        _ -> inner_pairs
      end

    {:__skir_object__, [{"kind", "array"}, {"value", {:__skir_object__, inner_pairs}}]}
  end

  defp ordered_parsed_record(%{"kind" => "struct", "id" => id, "fields" => fields} = rec) do
    ordered_fields =
      fields
      |> Enum.sort_by(& &1["number"])
      |> Enum.map(fn f ->
        pairs = [
          {"name", f["name"]},
          {"number", f["number"]},
          {"type", ordered_parsed_signature(f["type"])}
        ]

        {:__skir_object__, maybe_append_doc(pairs, Map.get(f, "doc", ""))}
      end)

    pairs =
      [{"kind", "struct"}, {"id", id}]
      |> maybe_append_doc(Map.get(rec, "doc", ""))
      |> Kernel.++([{"fields", ordered_fields}])
      |> maybe_append_removed(Map.get(rec, "removed_numbers", []))

    {:__skir_object__, pairs}
  end

  defp ordered_parsed_record(%{"kind" => "enum", "id" => id, "variants" => variants} = rec) do
    ordered_variants =
      variants
      |> Enum.sort_by(& &1["number"])
      |> Enum.map(fn v ->
        pairs = [{"name", v["name"]}, {"number", v["number"]}]

        pairs =
          case Map.get(v, "type") do
            nil -> pairs
            t -> pairs ++ [{"type", ordered_parsed_signature(t)}]
          end

        {:__skir_object__, maybe_append_doc(pairs, Map.get(v, "doc", ""))}
      end)

    pairs =
      [{"kind", "enum"}, {"id", id}]
      |> maybe_append_doc(Map.get(rec, "doc", ""))
      |> Kernel.++([{"variants", ordered_variants}])
      |> maybe_append_removed(Map.get(rec, "removed_numbers", []))

    {:__skir_object__, pairs}
  end

  defp parse_signature(%{"kind" => "primitive", "value" => p}) when is_binary(p) do
    if MapSet.member?(@primitive_strings, p),
      do: {:ok, %{"kind" => "primitive", "value" => p}},
      else: {:error, "unknown primitive type: #{p}"}
  end

  defp parse_signature(%{"kind" => "optional", "value" => inner}) do
    with {:ok, parsed} <- parse_signature(inner) do
      {:ok, %{"kind" => "optional", "value" => parsed}}
    end
  end

  defp parse_signature(%{"kind" => "record", "value" => id}) when is_binary(id) and id != "" do
    {:ok, %{"kind" => "record", "value" => id}}
  end

  defp parse_signature(%{"kind" => "array", "value" => %{"item" => item} = val}) do
    with {:ok, parsed_item} <- parse_signature(item),
         {:ok, ke} <- parse_optional_string(Map.get(val, "key_extractor"), "key_extractor") do
      arr_val =
        if ke == "",
          do: %{"item" => parsed_item},
          else: %{"item" => parsed_item, "key_extractor" => ke}

      {:ok, %{"kind" => "array", "value" => arr_val}}
    end
  end

  defp parse_signature(_), do: {:error, "invalid type signature in TypeDescriptor"}

  defp parse_records(list) do
    Enum.reduce_while(list, {:ok, []}, fn raw, {:ok, acc} ->
      case parse_record(raw) do
        {:ok, rec} -> {:cont, {:ok, [rec | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp parse_record(%{"kind" => "struct", "id" => id, "fields" => raw_fields} = raw)
       when is_binary(id) and id != "" and is_list(raw_fields) do
    with {:ok, doc} <- parse_optional_string(Map.get(raw, "doc"), "doc"),
         {:ok, removed} <- parse_removed(Map.get(raw, "removed_numbers")),
         {:ok, fields} <- parse_struct_fields(raw_fields) do
      rec =
        %{"kind" => "struct", "id" => id, "fields" => fields}
        |> maybe_put_map("doc", doc, "")
        |> maybe_put_map("removed_numbers", removed, [])

      {:ok, rec}
    end
  end

  defp parse_record(%{"kind" => "enum", "id" => id, "variants" => raw_variants} = raw)
       when is_binary(id) and id != "" and is_list(raw_variants) do
    with {:ok, doc} <- parse_optional_string(Map.get(raw, "doc"), "doc"),
         {:ok, removed} <- parse_removed(Map.get(raw, "removed_numbers")),
         {:ok, variants} <- parse_enum_variants(raw_variants) do
      rec =
        %{"kind" => "enum", "id" => id, "variants" => variants}
        |> maybe_put_map("doc", doc, "")
        |> maybe_put_map("removed_numbers", removed, [])

      {:ok, rec}
    end
  end

  defp parse_record(_), do: {:error, "invalid record descriptor in TypeDescriptor"}

  defp parse_struct_fields(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      %{"name" => name, "number" => num, "type" => raw_type} = f, {:ok, acc}
      when is_binary(name) and is_integer(num) and num >= 0 ->
        with {:ok, sig} <- parse_signature(raw_type),
             {:ok, doc} <- parse_optional_string(Map.get(f, "doc"), "doc") do
          field =
            %{"name" => name, "number" => num, "type" => sig}
            |> maybe_put_map("doc", doc, "")

          {:cont, {:ok, [field | acc]}}
        else
          err -> {:halt, err}
        end

      _, _ ->
        {:halt, {:error, "invalid struct field in TypeDescriptor"}}
    end)
    |> case do
      {:ok, rev} -> {:ok, rev |> Enum.reverse() |> Enum.sort_by(& &1["number"])}
      err -> err
    end
  end

  defp parse_enum_variants(list) do
    Enum.reduce_while(list, {:ok, []}, fn
      %{"name" => name, "number" => num} = v, {:ok, acc}
      when is_binary(name) and is_integer(num) and num >= 1 ->
        with {:ok, doc} <- parse_optional_string(Map.get(v, "doc"), "doc"),
             {:ok, maybe_type} <- parse_optional_signature(Map.get(v, "type")) do
          variant =
            %{"name" => name, "number" => num}
            |> maybe_put_map("type", maybe_type, nil)
            |> maybe_put_map("doc", doc, "")

          {:cont, {:ok, [variant | acc]}}
        else
          err -> {:halt, err}
        end

      _, _ ->
        {:halt, {:error, "invalid enum variant in TypeDescriptor"}}
    end)
    |> case do
      {:ok, rev} -> {:ok, rev |> Enum.reverse() |> Enum.sort_by(& &1["number"])}
      err -> err
    end
  end

  defp parse_optional_signature(nil), do: {:ok, nil}

  defp parse_optional_signature(raw) do
    with {:ok, sig} <- parse_signature(raw), do: {:ok, sig}
  end

  defp parse_optional_string(nil, _field), do: {:ok, ""}
  defp parse_optional_string(s, _field) when is_binary(s), do: {:ok, s}
  defp parse_optional_string(_, field), do: {:error, "expected string for #{field}"}

  defp parse_removed(nil), do: {:ok, []}

  defp parse_removed(list) when is_list(list) do
    if Enum.all?(list, &(is_integer(&1) and &1 >= 0)) do
      {:ok, Enum.sort(list)}
    else
      {:error, "invalid removed_numbers in TypeDescriptor"}
    end
  end

  defp parse_removed(_), do: {:error, "invalid removed_numbers in TypeDescriptor"}

  defp maybe_put_map(map, _key, val, empty) when val == empty, do: map
  defp maybe_put_map(map, key, val, _empty), do: Map.put(map, key, val)

  defp maybe_append_doc(pairs, doc) when is_binary(doc) and doc != "",
    do: pairs ++ [{"doc", doc}]

  defp maybe_append_doc(pairs, _), do: pairs

  defp maybe_append_removed(pairs, removed) when is_list(removed) and removed != [],
    do: pairs ++ [{"removed_numbers", Enum.sort(removed)}]

  defp maybe_append_removed(pairs, _), do: pairs
end
