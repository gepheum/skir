defmodule Skir.SimpleRpcClient do
  @moduledoc """
  Zero-dependency HTTP/1.1 unary SkirRPC client built on Erlang/OTP `:httpc`.

  Compatible with **both** embedded HTTP/1.1 services (`Skir.Service` / `Skir.RPC.Service`)
  and standalone HTTP/2 services (`SkirRpc.RpcServer` in `skir_rpc`).

  For streaming RPCs (response-streaming, request-streaming, bidirectional streaming),
  HTTP/2 multiplexing, message compression, interceptors, trailing headers, load balancing,
  and keepalives, use `SkirRpc.StreamingRpcClient` from `skir_rpc`.
  """

  alias Skir.{Headers, RpcError, RpcErrorCode}

  @max_error_body_bytes 1024
  @default_timeout_ms 30_000

  @enforce_keys [:service_url, :default_headers, :keep_unrecognized_values, :timeout_ms]
  defstruct [
    :service_url,
    :default_headers,
    :keep_unrecognized_values,
    :timeout_ms,
    :ssl_opts
  ]

  @type t :: %__MODULE__{
          service_url: String.t(),
          default_headers: Headers.t(),
          keep_unrecognized_values: boolean(),
          timeout_ms: pos_integer() | :infinity,
          ssl_opts: keyword() | nil
        }

  @doc """
  Creates a new `%Skir.SimpleRpcClient{}` targeting `service_url`.

  `service_url` must be a valid `http://` or `https://` URL without a query string or fragment.

  ## Options
  - `:default_headers` — static default headers (`Skir.Headers.t()`, map, or tuple list) sent on every call.
  - `:keep_unrecognized_values` — whether to keep unrecognized values when deserializing responses. Defaults to `true`.
  - `:timeout_ms` — default request timeout in milliseconds (default `30_000`).
  - `:ssl_opts` — optional Erlang `:ssl` options for HTTPS connections.
  """
  @spec new(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def new(service_url, opts \\ [])

  def new(service_url, opts) when is_binary(service_url) and is_list(opts) do
    cond do
      String.contains?(service_url, "?") ->
        {:error, "service URL must not contain a query string"}

      String.contains?(service_url, "#") ->
        {:error, "service URL must not contain a fragment"}

      true ->
        uri = URI.parse(service_url)

        if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
          validate_opts!(opts)

          default_headers = Headers.new(Keyword.get(opts, :default_headers))
          keep_unrecognized_values = Keyword.get(opts, :keep_unrecognized_values, true)
          timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
          ssl_opts = Keyword.get(opts, :ssl_opts)

          {:ok,
           %__MODULE__{
             service_url: service_url,
             default_headers: default_headers,
             keep_unrecognized_values: keep_unrecognized_values,
             timeout_ms: timeout_ms,
             ssl_opts: ssl_opts
           }}
        else
          {:error, "service URL is not a valid URL: #{service_url}"}
        end
    end
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  def new(_service_url, _opts), do: {:error, "service URL is not a valid URL"}

  @doc "Like `new/2`, but raises `ArgumentError` on invalid URL or options."
  @spec new!(String.t(), keyword()) :: t()
  def new!(service_url, opts \\ []) do
    case new(service_url, opts) do
      {:ok, client} -> client
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc """
  Invokes a unary `%Skir.Method{}` over HTTP/1.1 `POST`, returning `{:ok, response}`
  or `{:error, %Skir.RpcError{}}`.

  ## Options
  - `:headers` — per-call headers overriding `:default_headers` for matching names.
  - `:keep_unrecognized_values` — whether to keep unrecognized values when deserializing the response (defaults to the client's setting, which defaults to `true`).
  - `:timeout_ms` — per-call timeout in milliseconds.
  - `:deadline_ms` — absolute Unix epoch deadline in milliseconds (`System.system_time(:millisecond)`).
  - `:on_headers` — optional 1-arity callback receiving `%Skir.Headers{}` of response headers.
  """
  @spec invoke_remote(t(), Skir.Method.t(), term(), keyword()) ::
          {:ok, term()} | {:error, RpcError.t()}
  def invoke_remote(client, method, request, opts \\ [])

  def invoke_remote(%__MODULE__{} = client, %Skir.Method{} = method, request, opts)
      when is_list(opts) do
    validate_call_opts!(opts)

    with {:ok, timeout_ms} <- resolve_timeout(client.timeout_ms, opts),
         {:ok, request_json} <- encode_request(method, request) do
      merged =
        client.default_headers
        |> Headers.overridden_with(Keyword.get(opts, :headers))

      body = method.name <> ":" <> Integer.to_string(method.number) <> "::" <> request_json
      keep = Keyword.get(opts, :keep_unrecognized_values, client.keep_unrecognized_values)
      on_headers = Keyword.get(opts, :on_headers)

      do_httpc_post(client, method, merged, body, timeout_ms, keep, on_headers)
    end
  rescue
    e in ArgumentError -> {:error, RpcError.new(:invalid_argument, Exception.message(e))}
  end

  def invoke_remote(%__MODULE__{}, method, _request, _opts) do
    raise ArgumentError,
          "Skir.SimpleRpcClient only supports unary %Skir.Method{}, got: #{inspect(method)}. " <>
            "Use SkirRpc.StreamingRpcClient for streaming methods."
  end

  @doc "Like `invoke_remote/4`, but returns the decoded response directly or raises `Skir.RpcError`."
  @spec invoke_remote!(t(), Skir.Method.t(), term(), keyword()) :: term()
  def invoke_remote!(client, method, request, opts \\ []) do
    case invoke_remote(client, method, request, opts) do
      {:ok, response} -> response
      {:error, error} -> raise error
    end
  end

  @doc "Closes the client (no-op for stateless `:httpc` requests, provided for API parity)."
  @spec close(t()) :: :ok
  def close(%__MODULE__{}), do: :ok

  defp do_httpc_post(client, method, headers, body, timeout_ms, keep, on_headers) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    url_charlist = String.to_charlist(client.service_url)

    req_headers =
      headers
      |> Headers.delete("content-type")
      |> Headers.entries()
      |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    http_opts = build_http_opts(client, timeout_ms)

    case :httpc.request(
           :post,
           {url_charlist, req_headers, ~c"text/plain; charset=utf-8", body},
           http_opts,
           body_format: :binary
         ) do
      {:ok, {{_http_version, status, _reason}, resp_headers_raw, resp_body}} ->
        resp_headers = parse_httpc_headers(resp_headers_raw)
        if is_function(on_headers, 1), do: on_headers.(resp_headers)
        handle_response(method, status, resp_headers, resp_body, keep)

      {:error, :timeout} ->
        {:error, RpcError.new(:deadline_exceeded, "Request timed out")}

      {:error, {:failed_connect, _} = reason} ->
        {:error, RpcError.new(:unavailable, "Request failed: #{inspect(reason)}")}

      {:error, :socket_closed_remotely} ->
        {:error, RpcError.new(:unavailable, "Request failed: socket closed remotely")}

      {:error, reason} ->
        {:error, RpcError.new(:unavailable, "Request failed: #{inspect(reason)}")}
    end
  end

  defp handle_response(method, status, resp_headers, resp_body, keep)
       when status >= 200 and status < 300 do
    case Headers.get_first(resp_headers, "skir-status") do
      nil ->
        decode_success_body(method, resp_body, resp_headers, keep)

      raw_status when raw_status in ["0", "ok", "OK"] ->
        decode_success_body(method, resp_body, resp_headers, keep)

      _non_ok ->
        {:error, decode_structured_error(status, resp_headers, resp_body)}
    end
  end

  defp handle_response(_method, status, resp_headers, resp_body, _keep) do
    {:error, decode_structured_error(status, resp_headers, resp_body)}
  end

  defp decode_success_body(method, resp_body, resp_headers, keep) do
    policy = if keep, do: :preserve, else: :discard

    case Skir.decode_json(method.response, resp_body, unknown_fields: policy) do
      {:ok, value} ->
        {:ok, value}

      {:error, err} ->
        {:error,
         RpcError.new(:internal, "failed to decode response: " <> Exception.message(err),
           headers: resp_headers,
           status_code: 200
         )}
    end
  end

  defp decode_structured_error(status, resp_headers, resp_body) do
    code =
      case Headers.get_first(resp_headers, "skir-status") do
        nil ->
          RpcErrorCode.from_http_status(status)

        raw ->
          case RpcErrorCode.from_string(raw) do
            {:ok, parsed} -> parsed
            :error -> RpcErrorCode.from_http_status(status)
          end
      end

    message =
      case Headers.get_first(resp_headers, "skir-message") do
        nil ->
          fallback_error_message(status, resp_headers, resp_body)

        encoded_msg ->
          URI.decode(encoded_msg)
      end

    raw_details =
      Headers.get_first(resp_headers, "skir-status-details-bin") ||
        Headers.get_first(resp_headers, "skir-error-details-bin")

    details =
      case raw_details do
        nil ->
          []

        encoded ->
          case RpcError.decode_details_base64(encoded) do
            {:ok, parsed} -> parsed
            {:error, _} -> []
          end
      end

    RpcError.new(code, message,
      headers: resp_headers,
      details: details,
      status_code: status
    )
  end

  defp fallback_error_message(status, resp_headers, resp_body) do
    ct = Headers.get_first(resp_headers, "content-type") || ""

    if String.contains?(String.downcase(ct), "text/plain") and byte_size(resp_body) > 0 do
      truncate_body(resp_body)
    else
      "HTTP status #{status}"
    end
  end

  defp truncate_body(body) when byte_size(body) <= @max_error_body_bytes, do: body

  defp truncate_body(body) do
    prefix = binary_part(body, 0, @max_error_body_bytes)

    prefix =
      case :unicode.characters_to_binary(prefix) do
        {:incomplete, complete, _} -> complete
        _ -> prefix
      end

    prefix <> "... (truncated)"
  end

  defp parse_httpc_headers(raw_headers) do
    Enum.reduce(raw_headers, Headers.empty(), fn {k, v}, acc ->
      Headers.append(acc, to_string(k), to_string(v))
    end)
  end

  defp build_http_opts(client, timeout_ms) do
    base = [timeout: timeout_ms, connect_timeout: min_timeout(timeout_ms, 10_000)]

    if String.starts_with?(client.service_url, "https://") do
      ssl =
        client.ssl_opts ||
          [
            verify: :verify_peer,
            cacerts: :public_key.cacerts_get(),
            customize_hostname_check: [
              match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
            ]
          ]

      [{:ssl, ssl} | base]
    else
      base
    end
  end

  defp min_timeout(:infinity, b), do: b
  defp min_timeout(a, b), do: min(a, b)

  defp resolve_timeout(default_timeout_ms, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, default_timeout_ms)
    deadline_ms = Keyword.get(opts, :deadline_ms)

    effective =
      case deadline_ms do
        nil ->
          timeout_ms

        dl when is_integer(dl) ->
          remaining = dl - System.system_time(:millisecond)

          cond do
            remaining <= 0 -> :expired
            timeout_ms == :infinity -> remaining
            true -> min(timeout_ms, remaining)
          end

        other ->
          raise ArgumentError, "deadline_ms must be an integer, got: #{inspect(other)}"
      end

    case effective do
      :expired -> {:error, RpcError.new(:deadline_exceeded, "Deadline exceeded before request")}
      val when val == :infinity or (is_integer(val) and val > 0) -> {:ok, val}
      _ -> {:error, RpcError.new(:deadline_exceeded, "Timeout must be positive")}
    end
  end

  defp encode_request(method, request) do
    case Skir.encode_json(method.request, request) do
      {:ok, json} ->
        {:ok, json}

      {:error, err} ->
        {:error,
         RpcError.new(:invalid_argument, "failed to encode request: " <> Exception.message(err))}
    end
  end

  defp validate_opts!(opts) do
    allowed = [:default_headers, :keep_unrecognized_values, :timeout_ms, :ssl_opts]

    Enum.each(opts, fn {k, _v} ->
      unless k in allowed do
        raise ArgumentError, "unknown Skir.SimpleRpcClient option: #{inspect(k)}"
      end
    end)

    keep = Keyword.get(opts, :keep_unrecognized_values, true)

    unless is_boolean(keep) do
      raise ArgumentError, "keep_unrecognized_values must be a boolean"
    end
  end

  defp validate_call_opts!(opts) do
    allowed = [:headers, :keep_unrecognized_values, :timeout_ms, :deadline_ms, :on_headers]

    Enum.each(opts, fn {k, _v} ->
      unless k in allowed do
        raise ArgumentError, "unknown Skir.SimpleRpcClient call option: #{inspect(k)}"
      end
    end)
  end
end
