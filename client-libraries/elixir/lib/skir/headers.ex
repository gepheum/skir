defmodule Skir.Headers do
  @moduledoc """
  Immutable, case-insensitive, multi-value HTTP/RPC headers container.

  Header names are normalized to lowercase ASCII strings on insertion while preserving
  insertion order and multiple values per header name. Since Elixir structs are naturally
  immutable, update functions (`set/3`, `append/3`, `delete/2`, `overridden_with/2`,
  `merged_with/2`) return a new `%Skir.Headers{}` struct without mutating the input.
  """

  defstruct entries: []

  @type header_input ::
          t()
          | %{optional(String.t() | atom()) => String.t() | [String.t()]}
          | [{String.t() | atom(), String.t() | [String.t()]}]
          | nil

  @type t :: %__MODULE__{entries: [{String.t(), String.t()}]}

  @doc "Returns an empty `%Skir.Headers{}`."
  @spec empty() :: t()
  def empty, do: %__MODULE__{entries: []}

  @doc "Constructs a `%Skir.Headers{}` from a map, keyword/tuple list, `%Skir.Headers{}`, or `nil`."
  @spec new(header_input()) :: t()
  def new(init \\ nil)
  def new(nil), do: empty()
  def new(%__MODULE__{} = headers), do: headers

  def new(map) when is_map(map) do
    Enum.reduce(map, empty(), fn {k, v}, acc ->
      put_entry(acc, k, v)
    end)
  end

  def new(list) when is_list(list) do
    Enum.reduce(list, empty(), fn
      {k, v}, acc -> put_entry(acc, k, v)
      other, _acc -> raise ArgumentError, "invalid header entry: #{inspect(other)}"
    end)
  end

  def new(other), do: raise(ArgumentError, "invalid headers input: #{inspect(other)}")

  @doc "Alias for `new/1`."
  @spec of(header_input()) :: t()
  def of(init \\ nil), do: new(init)

  @doc "Constructs a `%Skir.Headers{}` from a map of `name => value` (or `name => [values]`)."
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map), do: new(map)

  @doc "Constructs a `%Skir.Headers{}` from a map of `name => [value1, value2, ...]`."
  @spec from_multi_map(%{optional(String.t() | atom()) => [String.t()]}) :: t()
  def from_multi_map(map) when is_map(map) do
    Enum.reduce(map, empty(), fn {k, values}, acc ->
      unless is_list(values) do
        raise ArgumentError,
              "expected list of header values for #{inspect(k)}, got: #{inspect(values)}"
      end

      Enum.reduce(values, acc, fn v, inner -> append(inner, k, v) end)
    end)
  end

  @doc "Replaces all existing values for `name` with `value` (or a list of values)."
  @spec set(t(), String.t() | atom(), String.t() | [String.t()]) :: t()
  def set(%__MODULE__{} = headers, name, values) when is_list(values) do
    k = normalize_name(name)

    if k == "" do
      headers
    else
      cleaned = Enum.map(values, &to_header_value/1)
      filtered = Enum.reject(headers.entries, fn {existing, _} -> existing == k end)
      added = Enum.map(cleaned, fn v -> {k, v} end)
      %__MODULE__{entries: filtered ++ added}
    end
  end

  def set(%__MODULE__{} = headers, name, value) do
    k = normalize_name(name)

    if k == "" do
      headers
    else
      v = to_header_value(value)
      filtered = Enum.reject(headers.entries, fn {existing, _} -> existing == k end)
      %__MODULE__{entries: filtered ++ [{k, v}]}
    end
  end

  @doc "Appends an additional value for `name` without replacing existing values."
  @spec append(t(), String.t() | atom(), String.t()) :: t()
  def append(%__MODULE__{} = headers, name, value) do
    k = normalize_name(name)

    if k == "" do
      headers
    else
      v = to_header_value(value)
      %__MODULE__{entries: headers.entries ++ [{k, v}]}
    end
  end

  @doc "Removes all values for `name` (case-insensitive)."
  @spec delete(t(), String.t() | atom()) :: t()
  def delete(%__MODULE__{} = headers, name) do
    k = normalize_name(name)
    %__MODULE__{entries: Enum.reject(headers.entries, fn {existing, _} -> existing == k end)}
  end

  @doc "Returns all values for `name` joined with `\", \"`, or `nil` if absent."
  @spec get(t(), String.t() | atom()) :: String.t() | nil
  def get(%__MODULE__{} = headers, name) do
    case get_all(headers, name) do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  @doc "Returns the first value for `name`, or `nil` if absent."
  @spec get_first(t(), String.t() | atom()) :: String.t() | nil
  def get_first(%__MODULE__{} = headers, name) do
    k = normalize_name(name)

    Enum.find_value(headers.entries, fn
      {^k, v} -> v
      _ -> nil
    end)
  end

  @doc "Returns all values for `name` in insertion order."
  @spec get_all(t(), String.t() | atom()) :: [String.t()]
  def get_all(%__MODULE__{} = headers, name) do
    k = normalize_name(name)
    for {^k, v} <- headers.entries, do: v
  end

  @doc "Returns `true` if `name` is present (case-insensitive)."
  @spec has?(t(), String.t() | atom()) :: boolean()
  def has?(%__MODULE__{} = headers, name) do
    k = normalize_name(name)
    Enum.any?(headers.entries, fn {existing, _} -> existing == k end)
  end

  @doc "Returns `true` if there are no header entries."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{entries: []}), do: true
  def empty?(%__MODULE__{}), do: false

  @doc "Returns all `{lowercase_name, value}` pairs in insertion order."
  @spec entries(t()) :: [{String.t(), String.t()}]
  def entries(%__MODULE__{entries: entries}), do: entries

  @doc "Returns a map of `lowercase_name => [values]`."
  @spec to_multi_map(t()) :: %{String.t() => [String.t()]}
  def to_multi_map(%__MODULE__{entries: entries}) do
    entries
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      Map.update(acc, k, [v], fn existing -> existing ++ [v] end)
    end)
  end

  @doc """
  Returns a new `%Skir.Headers{}` where any header name present in `overrides`
  replaces all values for that name in `base`.
  """
  @spec overridden_with(t(), header_input()) :: t()
  def overridden_with(%__MODULE__{} = base, overrides) do
    other = new(overrides)
    override_keys = MapSet.new(other.entries, fn {k, _} -> k end)
    kept = Enum.reject(base.entries, fn {k, _} -> MapSet.member?(override_keys, k) end)
    %__MODULE__{entries: kept ++ other.entries}
  end

  @doc """
  Returns a new `%Skir.Headers{}` with all entries from `additions` appended to `base`.
  """
  @spec merged_with(t(), header_input()) :: t()
  def merged_with(%__MODULE__{} = base, additions) do
    other = new(additions)
    %__MODULE__{entries: base.entries ++ other.entries}
  end

  defp put_entry(acc, k, values) when is_list(values) do
    Enum.reduce(values, acc, fn v, inner -> append(inner, k, v) end)
  end

  defp put_entry(acc, k, v), do: append(acc, k, v)

  defp normalize_name(name) when is_binary(name), do: name |> String.trim() |> String.downcase()
  defp normalize_name(name) when is_atom(name), do: name |> Atom.to_string() |> normalize_name()
  defp normalize_name(other), do: raise(ArgumentError, "invalid header name: #{inspect(other)}")

  defp to_header_value(value) when is_binary(value), do: value

  defp to_header_value(value) when is_integer(value) or is_float(value) or is_atom(value),
    do: to_string(value)

  defp to_header_value(other), do: raise(ArgumentError, "invalid header value: #{inspect(other)}")
end
