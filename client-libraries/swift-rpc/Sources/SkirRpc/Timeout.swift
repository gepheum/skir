import Foundation

/// Encodes a timeout duration in seconds into the canonical `skir-timeout` wire format
/// (`<1..8 digits><unit>` where `<unit>` is `H`, `M`, `S`, `m`, `u`, or `n`).
public func encodeSkirTimeout(_ seconds: TimeInterval) -> String {
  let clampedMs = max(1, Int64((seconds * 1000.0).rounded()))
  if clampedMs <= 99_999_999 {
    return "\(clampedMs)m"
  }
  let secs = max(1, clampedMs / 1000)
  if secs <= 99_999_999 {
    return "\(secs)S"
  }
  let mins = max(1, secs / 60)
  if mins <= 99_999_999 {
    return "\(mins)M"
  }
  let hours = min(99_999_999, max(1, mins / 60))
  return "\(hours)H"
}

/// Parses a `skir-timeout` header value (`<1..8 digits><H|M|S|m|u|n>`) into seconds.
/// Returns `nil` if the header is malformed.
public func parseSkirTimeout(_ raw: String) -> TimeInterval? {
  let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  guard trimmed.count >= 2 && trimmed.count <= 9 else { return nil }
  guard let unit = trimmed.last else { return nil }
  let digits = trimmed.dropLast()
  guard !digits.isEmpty && digits.allSatisfy({ $0.isASCII && $0.isNumber }),
    let value = Int64(digits), value >= 0
  else {
    return nil
  }
  switch unit {
  case "H": return Double(value) * 3600.0
  case "M": return Double(value) * 60.0
  case "S": return Double(value)
  case "m": return Double(value) / 1_000.0
  case "u": return Double(value) / 1_000_000.0
  case "n": return Double(value) / 1_000_000_000.0
  default: return nil
  }
}
