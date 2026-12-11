defmodule Skir.RpcError do
  @moduledoc """
  Canonical SkirRPC error exception shared across `Skir.RPC.Service`, `Skir.SimpleRpcClient`,
  `SkirRpc.RpcServer`, and `SkirRpc.StreamingRpcClient`.

  Supports all 16 canonical `Skir.RpcErrorCode` atoms, response headers and trailing headers
  (`Skir.Headers`), and an optional UTF-8 `detail` string (`with_detail/2`, `:detail`).
  """

  alias Skir.{Headers, RpcErrorCode}

  defexception code: :unknown,
               message: "",
               headers: %Headers{},
               trailers: %Headers{},
               detail: "",
               status_code: nil

  @type t :: %__MODULE__{
          code: RpcErrorCode.t(),
          message: String.t(),
          headers: Headers.t(),
          trailers: Headers.t(),
          detail: String.t(),
          status_code: non_neg_integer() | nil
        }

  @impl Exception
  def exception(opts) when is_list(opts) do
    code = normalize_code!(Keyword.get(opts, :code, :unknown))
    message = (Keyword.get(opts, :message) || "") |> to_string()
    headers = Headers.new(Keyword.get(opts, :headers))
    trailers = Headers.new(Keyword.get(opts, :trailers))
    detail = (Keyword.get(opts, :detail) || "") |> to_string()
    status_code = Keyword.get(opts, :status_code)

    %__MODULE__{
      code: code,
      message: message,
      headers: headers,
      trailers: trailers,
      detail: detail,
      status_code: status_code
    }
  end

  def exception(message) when is_binary(message) do
    %__MODULE__{code: :unknown, message: message}
  end

  @doc "Constructs a `%Skir.RpcError{}` with the given canonical `code`, `message`, and optional `:headers`, `:trailers`, `:detail`, `:status_code`."
  @spec new(RpcErrorCode.t() | String.t() | integer(), String.t() | nil, keyword()) :: t()
  def new(code, message \\ nil, opts \\ [])
      when (is_binary(message) or is_nil(message)) and is_list(opts) do
    exception([code: code, message: message] ++ opts)
  end

  @doc "Returns the HTTP status code corresponding to this error's canonical code."
  @spec http_status(t()) :: pos_integer()
  def http_status(%__MODULE__{code: code}), do: RpcErrorCode.to_http_status(code)

  @doc """
  Attaches a UTF-8 `detail` string to the error and returns the updated `%Skir.RpcError{}`.
  """
  @spec with_detail(t(), String.t()) :: t()
  def with_detail(%__MODULE__{} = error, detail) when is_binary(detail) do
    %{error | detail: detail}
  end

  defp normalize_code!(code) do
    case RpcErrorCode.from_string(code) do
      {:ok, atom} -> atom
      :error -> raise ArgumentError, "invalid Skir.RpcErrorCode: #{inspect(code)}"
    end
  end
end
