defmodule SkirRpc.Timeout do
  @moduledoc """
  Wire encoding and parsing for the `skir-timeout` header (`<1..8 digits><unit>`),
  where `<unit>` is `H` (hours), `M` (minutes), `S` (seconds), `m` (milliseconds),
  `u` (microseconds), or `n` (nanoseconds).
  """

  @max_value 99_999_999

  @doc "Formats a positive duration in milliseconds as a `skir-timeout` header string."
  @spec format_ms(integer()) :: String.t()
  def format_ms(ms) when is_integer(ms) and ms <= 0, do: "1n"

  def format_ms(ms) when is_integer(ms) do
    cond do
      ms <= @max_value ->
        "#{ms}m"

      div(ms, 1_000) <= @max_value ->
        "#{div(ms + 999, 1_000)}S"

      div(ms, 60_000) <= @max_value ->
        "#{div(ms + 59_999, 60_000)}M"

      true ->
        hours = min(div(ms + 3_599_999, 3_600_000), @max_value)
        "#{hours}H"
    end
  end

  @doc "Parses a `skir-timeout` header value into milliseconds (`{:ok, ms}` or `:error`)."
  @spec parse_ms(String.t() | nil) :: {:ok, non_neg_integer()} | :error
  def parse_ms(nil), do: :error
  def parse_ms(""), do: :error

  def parse_ms(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Regex.run(~r/\A([0-9]{1,8})([HMSmun])\z/, trimmed) do
      [_, digits, unit] ->
        n = String.to_integer(digits)

        ms =
          case unit do
            "H" -> n * 3_600_000
            "M" -> n * 60_000
            "S" -> n * 1_000
            "m" -> n
            "u" -> div(n, 1_000)
            "n" -> div(n, 1_000_000)
          end

        {:ok, ms}

      _ ->
        :error
    end
  end

  def parse_ms(_), do: :error
end
