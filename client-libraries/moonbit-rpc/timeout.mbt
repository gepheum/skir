///|
/// Formats a duration in milliseconds as a canonical `skir-timeout` header
/// value (`<1..8 digits><unit>`, where unit is `H`, `M`, `S`, `m`, `u`, or `n`).
pub fn format_skir_timeout(timeout_ms : Int64) -> String {
  let ms = if timeout_ms < 1L { 1L } else { timeout_ms }
  if ms <= 99_999_999L {
    ms.to_string() + "m"
  } else {
    let secs = (ms + 999L) / 1000L
    if secs <= 99_999_999L {
      secs.to_string() + "S"
    } else {
      let mins = (secs + 59L) / 60L
      if mins <= 99_999_999L {
        mins.to_string() + "M"
      } else {
        let hours = (mins + 59L) / 60L
        let clamped = if hours > 99_999_999L { 99_999_999L } else { hours }
        clamped.to_string() + "H"
      }
    }
  }
}

///|
/// Parses a `skir-timeout` header value into milliseconds.
///
/// Returns `None` if the header value is malformed.
pub fn parse_skir_timeout(raw : String) -> Int64? {
  let trimmed = raw.trim().to_owned()
  let len = trimmed.length()
  if len < 2 || len > 9 {
    return None
  }
  let unit = trimmed[len - 1]
  let digits = trimmed[:len - 1].to_owned()
  let mut value : Int64 = 0L
  for i in 0..<digits.length() {
    let c = digits[i]
    if c < '0' || c > '9' {
      return None
    }
    value = value * 10L + (c.to_int() - '0'.to_int()).to_int64()
  }
  match unit {
    'H' => Some(value * 3_600_000L)
    'M' => Some(value * 60_000L)
    'S' => Some(value * 1_000L)
    'm' => Some(value)
    'u' => Some((value + 999L) / 1_000L)
    'n' => Some((value + 999_999L) / 1_000_000L)
    _ => None
  }
}
