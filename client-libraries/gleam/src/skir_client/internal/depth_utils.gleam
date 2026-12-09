import gleam/bit_array
import gleam/int
import skir_client/internal/decode_utils

/// Rejects JSON whose container nesting exceeds `max_nesting_depth`, without
/// recursive parsing. Scalars have depth 0; arrays and objects add one level,
/// even when empty. This is a depth check, not a full JSON validator.
pub fn expect_json_depth_within_limit(
  json_code: String,
  max_nesting_depth: Int,
) -> Result(Nil, String) {
  case max_nesting_depth < 0 {
    True -> Error("max_nesting_depth must be non-negative")
    False ->
      scan_json_bytes(
        bit_array.from_string(json_code),
        max_nesting_depth,
        0,
        False,
        False,
      )
  }
}

fn scan_json_bytes(
  bits: BitArray,
  max_nesting_depth: Int,
  depth: Int,
  in_string: Bool,
  escaped: Bool,
) -> Result(Nil, String) {
  case bits {
    <<>> ->
      case in_string || depth != 0 {
        True -> Error("Unterminated JSON string or container")
        False -> Ok(Nil)
      }
    <<byte, rest:bits>> ->
      case in_string {
        True ->
          case escaped {
            True -> scan_json_bytes(rest, max_nesting_depth, depth, True, False)
            False ->
              case byte {
                // '\\'
                92 ->
                  scan_json_bytes(rest, max_nesting_depth, depth, True, True)
                // '"'
                34 ->
                  scan_json_bytes(rest, max_nesting_depth, depth, False, False)
                _ ->
                  scan_json_bytes(rest, max_nesting_depth, depth, True, False)
              }
          }
        False ->
          case byte {
            // '"'
            34 -> scan_json_bytes(rest, max_nesting_depth, depth, True, False)
            // '[' or '{'
            91 | 123 -> {
              let next_depth = depth + 1
              case next_depth > max_nesting_depth {
                True ->
                  Error(
                    "Maximum JSON nesting depth "
                    <> int.to_string(max_nesting_depth)
                    <> " exceeded",
                  )
                False ->
                  scan_json_bytes(
                    rest,
                    max_nesting_depth,
                    next_depth,
                    False,
                    False,
                  )
              }
            }
            // ']' or '}'
            93 | 125 -> {
              let next_depth = depth - 1
              case next_depth < 0 {
                True -> Error("Unmatched JSON closing delimiter")
                False ->
                  scan_json_bytes(
                    rest,
                    max_nesting_depth,
                    next_depth,
                    False,
                    False,
                  )
              }
            }
            _ -> scan_json_bytes(rest, max_nesting_depth, depth, False, False)
          }
      }
    _ -> Error("Invalid non-byte-aligned JSON input")
  }
}

/// Checks Skir binary data positioned after the "skir" prefix.
/// Binary arrays and value-bearing enum wrappers add one nesting level;
/// scalar values have depth 0.
pub fn expect_binary_depth_within_limit(
  bits: BitArray,
  max_nesting_depth: Int,
) -> Result(Nil, String) {
  case max_nesting_depth < 0 {
    True -> Error("max_nesting_depth must be non-negative")
    False -> scan_binary(bits, max_nesting_depth, [1], 1)
  }
}

fn scan_binary(
  bits: BitArray,
  max_nesting_depth: Int,
  remaining: List(Int),
  stack_depth: Int,
) -> Result(Nil, String) {
  case remaining {
    [] ->
      case bits {
        <<>> -> Ok(Nil)
        _ -> Error("Extra bytes after binary value")
      }
    [0, ..tail] -> scan_binary(bits, max_nesting_depth, tail, stack_depth - 1)
    [top, ..tail] -> {
      let next_remaining = [top - 1, ..tail]
      case bits {
        <<wire, rest:bits>> ->
          case decode_wire_children(wire, rest) {
            Error(e) -> Error(e)
            Ok(#(children, after_payload)) ->
              case
                wire >= 246 && wire <= 254 && stack_depth > max_nesting_depth
              {
                True ->
                  Error(
                    "Maximum binary nesting depth "
                    <> int.to_string(max_nesting_depth)
                    <> " exceeded",
                  )
                False ->
                  case children > 0 {
                    True ->
                      scan_binary(
                        after_payload,
                        max_nesting_depth,
                        [children, ..next_remaining],
                        stack_depth + 1,
                      )
                    False ->
                      scan_binary(
                        after_payload,
                        max_nesting_depth,
                        next_remaining,
                        stack_depth,
                      )
                  }
              }
          }
        _ -> Error("Unexpected end of binary input")
      }
    }
  }
}

fn decode_wire_children(
  wire: Int,
  rest: BitArray,
) -> Result(#(Int, BitArray), String) {
  case wire {
    232 | 236 ->
      case rest {
        <<_:bytes-size(2), r:bits>> -> Ok(#(0, r))
        _ -> Error("Unexpected end of binary input")
      }
    233 | 237 | 240 ->
      case rest {
        <<_:bytes-size(4), r:bits>> -> Ok(#(0, r))
        _ -> Error("Unexpected end of binary input")
      }
    234 | 238 | 239 | 241 ->
      case rest {
        <<_:bytes-size(8), r:bits>> -> Ok(#(0, r))
        _ -> Error("Unexpected end of binary input")
      }
    235 ->
      case rest {
        <<_:bytes-size(1), r:bits>> -> Ok(#(0, r))
        _ -> Error("Unexpected end of binary input")
      }
    243 | 245 ->
      case decode_utils.decode_number(rest) {
        Error(e) -> Error(e)
        Ok(#(length, _)) if length < 0 -> Error("Negative binary byte length")
        Ok(#(length, after_len)) ->
          case after_len {
            <<_:bytes-size(length), r:bits>> -> Ok(#(0, r))
            _ -> Error("Unexpected end of binary input")
          }
      }
    247 | 251 | 252 | 253 | 254 -> Ok(#(1, rest))
    248 -> Ok(#(2, rest))
    249 -> Ok(#(3, rest))
    250 ->
      case decode_utils.decode_number(rest) {
        Error(e) -> Error(e)
        Ok(#(count, _)) if count < 0 -> Error("Negative binary element count")
        Ok(#(count, after_count)) -> Ok(#(count, after_count))
      }
    _ -> Ok(#(0, rest))
  }
}
