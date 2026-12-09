defmodule Skir.RpcErrorCode do
  @moduledoc """
  Canonical SkirRPC error codes aligned 1:1 with gRPC status codes `1..16`.

  Wire code `0` is internal `"ok"` and is not an error code.
  """

  @type t ::
          :cancelled
          | :unknown
          | :invalid_argument
          | :deadline_exceeded
          | :not_found
          | :already_exists
          | :permission_denied
          | :resource_exhausted
          | :failed_precondition
          | :aborted
          | :out_of_range
          | :unimplemented
          | :internal
          | :unavailable
          | :data_loss
          | :unauthenticated

  @codes [
    {:cancelled, "cancelled", 1, 499},
    {:unknown, "unknown", 2, 500},
    {:invalid_argument, "invalid_argument", 3, 400},
    {:deadline_exceeded, "deadline_exceeded", 4, 504},
    {:not_found, "not_found", 5, 404},
    {:already_exists, "already_exists", 6, 409},
    {:permission_denied, "permission_denied", 7, 403},
    {:resource_exhausted, "resource_exhausted", 8, 429},
    {:failed_precondition, "failed_precondition", 9, 400},
    {:aborted, "aborted", 10, 409},
    {:out_of_range, "out_of_range", 11, 400},
    {:unimplemented, "unimplemented", 12, 501},
    {:internal, "internal", 13, 500},
    {:unavailable, "unavailable", 14, 503},
    {:data_loss, "data_loss", 15, 500},
    {:unauthenticated, "unauthenticated", 16, 401}
  ]

  @all_atoms Enum.map(@codes, &elem(&1, 0))

  @doc "Returns all 16 canonical error code atoms in wire-number order (`1..16`)."
  @spec all() :: [t()]
  def all, do: @all_atoms

  @doc "Returns `true` if `code` is one of the 16 canonical `Skir.RpcErrorCode` atoms."
  @spec valid?(term()) :: boolean()
  def valid?(code) when code in @all_atoms, do: true
  def valid?(_), do: false

  @doc "Converts a canonical error code atom to its wire string (e.g. `:not_found` -> `\"not_found\"`)."
  @spec to_string(t()) :: String.t()
  for {atom, str, _wire, _http} <- @codes do
    def to_string(unquote(atom)), do: unquote(str)
  end

  @doc "Parses a canonical error code string or numeric string into an atom, returning `{:ok, code}` or `:error`."
  @spec from_string(String.t() | atom() | integer()) :: {:ok, t()} | :error
  def from_string(code) when code in @all_atoms, do: {:ok, code}

  def from_string(num) when is_integer(num), do: from_wire_number(num)

  def from_string(str) when is_binary(str) do
    normalized = str |> String.trim() |> String.downcase()

    case Integer.parse(normalized) do
      {num, ""} ->
        from_wire_number(num)

      _ ->
        do_from_string(normalized)
    end
  end

  def from_string(_), do: :error

  for {atom, str, _wire, _http} <- @codes do
    defp do_from_string(unquote(str)), do: {:ok, unquote(atom)}
  end

  defp do_from_string(_), do: :error

  @doc "Maps a canonical error code atom to its wire integer (`1..16`)."
  @spec to_wire_number(t()) :: 1..16
  for {atom, _str, wire, _http} <- @codes do
    def to_wire_number(unquote(atom)), do: unquote(wire)
  end

  @doc "Maps a wire integer (`1..16`) to its canonical error code atom, or `:error`."
  @spec from_wire_number(integer()) :: {:ok, t()} | :error
  for {atom, _str, wire, _http} <- @codes do
    def from_wire_number(unquote(wire)), do: {:ok, unquote(atom)}
  end

  def from_wire_number(_), do: :error

  @doc "Maps a canonical error code atom to its HTTP status code."
  @spec to_http_status(t()) :: pos_integer()
  for {atom, _str, _wire, http} <- @codes do
    def to_http_status(unquote(atom)), do: unquote(http)
  end

  @doc "Maps a non-2xx HTTP status code to its canonical `Skir.RpcErrorCode` atom."
  @spec from_http_status(integer()) :: t()
  def from_http_status(400), do: :invalid_argument
  def from_http_status(401), do: :unauthenticated
  def from_http_status(403), do: :permission_denied
  def from_http_status(404), do: :not_found
  def from_http_status(408), do: :deadline_exceeded
  def from_http_status(409), do: :already_exists
  def from_http_status(412), do: :failed_precondition
  def from_http_status(416), do: :out_of_range
  def from_http_status(422), do: :invalid_argument
  def from_http_status(429), do: :resource_exhausted
  def from_http_status(499), do: :cancelled
  def from_http_status(501), do: :unimplemented
  def from_http_status(502), do: :unavailable
  def from_http_status(503), do: :unavailable
  def from_http_status(504), do: :deadline_exceeded

  def from_http_status(status) when is_integer(status) and status >= 400 and status < 500,
    do: :failed_precondition

  def from_http_status(status) when is_integer(status) and status >= 500 and status < 600,
    do: :internal

  def from_http_status(_), do: :unknown
end
