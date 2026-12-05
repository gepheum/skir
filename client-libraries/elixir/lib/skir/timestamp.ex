defmodule Skir.Timestamp do
  @moduledoc false

  @min_millis -8_640_000_000_000_000
  @max_millis 8_640_000_000_000_000

  def min_millis, do: @min_millis
  def max_millis, do: @max_millis

  def clamp(ms) when is_integer(ms) do
    cond do
      ms < @min_millis -> @min_millis
      ms > @max_millis -> @max_millis
      true -> ms
    end
  end

  @doc """
  Formats Unix milliseconds in `[-8_640_000_000_000_000, +8_640_000_000_000_000]`
  as a proleptic Gregorian UTC ISO-8601 string with millisecond precision.
  """
  def format_iso8601(ms) when is_integer(ms) do
    ms = clamp(ms)
    days = Integer.floor_div(ms, 86_400_000)
    rem_ms = Integer.mod(ms, 86_400_000)

    hour = div(rem_ms, 3_600_000)
    rem_ms = rem(rem_ms, 3_600_000)
    minute = div(rem_ms, 60_000)
    rem_ms = rem(rem_ms, 60_000)
    second = div(rem_ms, 1_000)
    millis = rem(rem_ms, 1_000)

    {year, month, day} = civil_from_days(days)

    format_year(year) <>
      "-" <>
      pad2(month) <>
      "-" <>
      pad2(day) <>
      "T" <>
      pad2(hour) <>
      ":" <>
      pad2(minute) <>
      ":" <>
      pad2(second) <>
      "." <>
      pad3(millis) <>
      "Z"
  end

  # Howard Hinnant's proleptic Gregorian civil_from_days algorithm.
  defp civil_from_days(days) do
    z = days + 719_468
    era = Integer.floor_div(z, 146_097)
    doe = z - era * 146_097
    yoe = div(doe - div(doe, 1_460) + div(doe, 36_524) - div(doe, 146_096), 365)
    y = yoe + era * 400
    doy = doe - (365 * yoe + div(yoe, 4) - div(yoe, 100))
    mp = div(5 * doy + 2, 153)
    day = doy - div(153 * mp + 2, 5) + 1
    month = if mp < 10, do: mp + 3, else: mp - 9
    year = if month <= 2, do: y + 1, else: y
    {year, month, day}
  end

  defp format_year(year) when year >= 0 and year <= 9_999,
    do: year |> Integer.to_string() |> String.pad_leading(4, "0")

  defp format_year(year) when year > 9_999,
    do: "+" <> (year |> Integer.to_string() |> String.pad_leading(6, "0"))

  defp format_year(year) when year < 0,
    do: "-" <> (-year |> Integer.to_string() |> String.pad_leading(6, "0"))

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
  defp pad3(n), do: n |> Integer.to_string() |> String.pad_leading(3, "0")
end
