///|
/// Rejects JSON whose container nesting exceeds `max_nesting_depth`, without
/// recursive parsing. Scalars have depth 0; arrays and objects add one level,
/// even when empty. This is a depth check, not a full JSON validator.
fn expect_json_depth_within_limit(
  json_code : String,
  max_nesting_depth : Int32,
) -> Result[Unit, String] {
  if max_nesting_depth < 0 {
    return Err("max_nesting_depth must be non-negative")
  }
  let mut depth = 0
  let mut in_string = false
  let mut escaped = false
  for c in json_code {
    if in_string {
      if escaped {
        escaped = false
      } else if c == '\\' {
        escaped = true
      } else if c == '"' {
        in_string = false
      }
    } else if c == '"' {
      in_string = true
    } else if c == '[' || c == '{' {
      depth += 1
      if depth > max_nesting_depth {
        return Err(
          "Maximum JSON nesting depth " +
          max_nesting_depth.to_string() +
          " exceeded",
        )
      }
    } else if c == ']' || c == '}' {
      depth -= 1
      if depth < 0 {
        return Err("Unmatched JSON closing delimiter")
      }
    }
  }
  if in_string || depth != 0 {
    return Err("Unterminated JSON string or container")
  }
  Ok(())
}

///|
fn skip_input_bytes(
  input : InputStream,
  count : Int64,
) -> Result[InputStream, String] {
  let available = (input.bytes.length() - input.offset).to_int64()
  if count < 0L || count > available {
    return Err("unexpected end of input")
  }
  Ok({ bytes: input.bytes, offset: input.offset + count.to_int(), })
}

///|
/// Checks Skir binary data positioned after the "skir" prefix.
/// Leaves `input` unchanged. Binary arrays and value-bearing enum wrappers add
/// one nesting level; scalar values have depth 0.
fn expect_binary_depth_within_limit(
  input : InputStream,
  max_nesting_depth : Int32,
) -> Result[Unit, String] {
  if max_nesting_depth < 0 {
    return Err("max_nesting_depth must be non-negative")
  }
  let mut cur = input
  let remaining : Array[Int64] = [1L]
  while remaining.length() > 0 {
    let last_idx = remaining.length() - 1
    if remaining[last_idx] == 0L {
      ignore(remaining.pop())
      continue
    }
    remaining[last_idx] = remaining[last_idx] - 1L
    let (wire, rest) = match cur.read_int() {
      Ok(pair) => pair
      Err(e) => return Err(e)
    }
    let (children, after_payload) : (Int64, InputStream) = match wire {
      232 | 236 =>
        match skip_input_bytes(rest, 2L) {
          Ok(next) => (0L, next)
          Err(e) => return Err(e)
        }
      233 | 237 | 240 =>
        match skip_input_bytes(rest, 4L) {
          Ok(next) => (0L, next)
          Err(e) => return Err(e)
        }
      234 | 238 | 239 | 241 =>
        match skip_input_bytes(rest, 8L) {
          Ok(next) => (0L, next)
          Err(e) => return Err(e)
        }
      235 =>
        match skip_input_bytes(rest, 1L) {
          Ok(next) => (0L, next)
          Err(e) => return Err(e)
        }
      243 | 245 =>
        match decode_number_with_tail(rest) {
          Ok((length, after_len)) => {
            if length < 0L {
              return Err("Negative binary byte length")
            }
            match skip_input_bytes(after_len, length) {
              Ok(next) => (0L, next)
              Err(e) => return Err(e)
            }
          }
          Err(e) => return Err(e)
        }
      247 | 251 | 252 | 253 | 254 => (1L, rest)
      248 => (2L, rest)
      249 => (3L, rest)
      250 =>
        match decode_number_with_tail(rest) {
          Ok((count, after_count)) => {
            if count < 0L {
              return Err("Negative binary element count")
            }
            (count, after_count)
          }
          Err(e) => return Err(e)
        }
      _ => (0L, rest)
    }
    cur = after_payload
    if wire >= 246 && wire <= 254 && remaining.length() > max_nesting_depth {
      return Err(
        "Maximum binary nesting depth " +
        max_nesting_depth.to_string() +
        " exceeded",
      )
    }
    if children > 0L {
      remaining.push(children)
    }
  }
  if cur.offset != cur.bytes.length() {
    return Err("Extra bytes after binary value")
  }
  Ok(())
}
