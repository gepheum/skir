import gleam/int
import gleam/string
import skir_rpc/internal/sys

/// Returns the current Unix epoch time in milliseconds.
pub fn now_ms() -> Int {
  sys.now_ms()
}

/// Formats a timeout duration in milliseconds into the canonical `skir-timeout`
/// wire header format (`<1..8 digits><unit>` where `<unit>` is `H`, `M`, `S`,
/// `m`, `u`, or `n`).
pub fn format_timeout_header(ms: Int) -> String {
  let clamped = case ms <= 0 {
    True -> 1
    False -> ms
  }
  case clamped <= 99_999_999 {
    True -> int.to_string(clamped) <> "m"
    False -> {
      let secs = { clamped + 999 } / 1000
      case secs <= 99_999_999 {
        True -> int.to_string(secs) <> "S"
        False -> {
          let mins = { secs + 59 } / 60
          case mins <= 99_999_999 {
            True -> int.to_string(mins) <> "M"
            False -> {
              let hours = int.min({ mins + 59 } / 60, 99_999_999)
              int.to_string(hours) <> "H"
            }
          }
        }
      }
    }
  }
}

/// Parses a `skir-timeout` wire header value into milliseconds.
///
/// Accepts `<1..8 ASCII digits><unit>` where `<unit>` is one of:
/// - `H`: hours
/// - `M`: minutes
/// - `S`: seconds
/// - `m`: milliseconds
/// - `u`: microseconds (rounded up to at least 1 ms when non-zero)
/// - `n`: nanoseconds (rounded up to at least 1 ms when non-zero)
pub fn parse_timeout_header(raw: String) -> Result(Int, String) {
  let trimmed = string.trim(raw)
  let len = string.length(trimmed)
  case len >= 2 && len <= 9 {
    False -> Error("invalid skir-timeout header: " <> raw)
    True -> {
      let digits_str = string.slice(trimmed, 0, len - 1)
      let unit = string.slice(trimmed, len - 1, 1)
      case int.parse(digits_str) {
        Error(_) -> Error("invalid digits in skir-timeout header: " <> raw)
        Ok(n) if n < 0 -> Error("negative skir-timeout header: " <> raw)
        Ok(n) ->
          case unit {
            "H" -> Ok(n * 3_600_000)
            "M" -> Ok(n * 60_000)
            "S" -> Ok(n * 1000)
            "m" -> Ok(n)
            "u" ->
              Ok(case n {
                0 -> 0
                _ -> int.max(1, { n + 999 } / 1000)
              })
            "n" ->
              Ok(case n {
                0 -> 0
                _ -> int.max(1, { n + 999_999 } / 1_000_000)
              })
            _ -> Error("unknown unit in skir-timeout header: " <> raw)
          }
      }
    }
  }
}
