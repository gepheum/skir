use super::serializers::decode_number;

/// Rejects JSON whose container nesting exceeds `max_nesting_depth`, without
/// recursive parsing.
///
/// Scalars have depth 0; arrays and objects add one level, even when empty.
/// This is a depth check, not a full JSON validator.
pub(crate) fn expect_json_depth_within_limit(
    json_code: &str,
    max_nesting_depth: i32,
) -> Result<(), String> {
    if max_nesting_depth < 0 {
        return Err("max_nesting_depth must be non-negative".to_string());
    }
    let limit = max_nesting_depth as usize;
    let mut depth: usize = 0;
    let mut in_string = false;
    let mut escaped = false;

    for byte in json_code.bytes() {
        if in_string {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
        } else {
            match byte {
                b'"' => in_string = true,
                b'[' | b'{' => {
                    depth += 1;
                    if depth > limit {
                        return Err(format!(
                            "maximum JSON nesting depth {max_nesting_depth} exceeded"
                        ));
                    }
                }
                b']' | b'}' => {
                    if depth == 0 {
                        return Err("unmatched JSON closing delimiter".to_string());
                    }
                    depth -= 1;
                }
                _ => {}
            }
        }
    }

    if in_string || depth != 0 {
        return Err("unterminated JSON string or container".to_string());
    }
    Ok(())
}

fn read_u8(input: &mut &[u8]) -> Result<u8, String> {
    if input.is_empty() {
        return Err("unexpected end of binary input".to_string());
    }
    let b = input[0];
    *input = &input[1..];
    Ok(b)
}

fn skip_bytes(input: &mut &[u8], count: usize) -> Result<(), String> {
    if input.len() < count {
        return Err("unexpected end of binary input".to_string());
    }
    *input = &input[count..];
    Ok(())
}

/// Checks Skir binary data positioned after the `"skir"` prefix.
///
/// Leaves `bytes` unchanged. Binary arrays and value-bearing enum wrappers add
/// one nesting level; scalar values have depth 0.
pub(crate) fn expect_binary_depth_within_limit(
    bytes: &[u8],
    max_nesting_depth: i32,
) -> Result<(), String> {
    if max_nesting_depth < 0 {
        return Err("max_nesting_depth must be non-negative".to_string());
    }
    let limit = max_nesting_depth as usize;
    let mut input = bytes;
    let mut remaining: Vec<i64> = vec![1];

    while let Some(&top) = remaining.last() {
        if top == 0 {
            remaining.pop();
            continue;
        }
        *remaining.last_mut().unwrap() -= 1;
        let wire = read_u8(&mut input)?;
        let children: i64 = match wire {
            232 | 236 => {
                skip_bytes(&mut input, 2)?;
                0
            }
            233 | 237 | 240 => {
                skip_bytes(&mut input, 4)?;
                0
            }
            234 | 238 | 239 | 241 => {
                skip_bytes(&mut input, 8)?;
                0
            }
            235 => {
                skip_bytes(&mut input, 1)?;
                0
            }
            243 | 245 => {
                let length = decode_number(&mut input)?;
                if length < 0 {
                    return Err("negative binary byte length".to_string());
                }
                let len = usize::try_from(length)
                    .map_err(|_| "unexpected end of binary input".to_string())?;
                skip_bytes(&mut input, len)?;
                0
            }
            247 | 251..=254 => 1,
            248 => 2,
            249 => 3,
            250 => {
                let count = decode_number(&mut input)?;
                if count < 0 {
                    return Err("negative binary element count".to_string());
                }
                count
            }
            _ => 0,
        };
        if (246..=254).contains(&wire) && remaining.len() > limit {
            return Err(format!(
                "maximum binary nesting depth {max_nesting_depth} exceeded"
            ));
        }
        if children > 0 {
            remaining.push(children);
        }
    }

    if !input.is_empty() {
        return Err("extra bytes after binary value".to_string());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::serializer::{DeserializeOptions, JsonFlavor, Serializer, UnrecognizedValues};

    #[test]
    fn json_depth_counts_containers_rather_than_scalars() {
        for json in ["0", "true", "null", "\"text\""] {
            expect_json_depth_within_limit(json, 0).unwrap();
        }
        for json in ["[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]"] {
            expect_json_depth_within_limit(json, 1).unwrap();
            assert!(expect_json_depth_within_limit(json, 0).is_err());
        }
        for json in ["[[0]]", "{\"key\":[]}", "[{},[]]"] {
            expect_json_depth_within_limit(json, 2).unwrap();
            assert!(expect_json_depth_within_limit(json, 1).is_err());
        }
    }

    #[test]
    fn json_depth_rejects_malformed_inputs() {
        for json in ["]", "}", "[0]]", "\"unterminated", "[0", "{\"k\":0"] {
            assert!(expect_json_depth_within_limit(json, 10).is_err());
        }
    }

    #[test]
    fn json_strings_ignore_delimiters_and_handle_escapes() {
        let value = "[{]}\"\\\"\\\\".to_string();
        let str_ser = Serializer::string();
        let arr_ser = Serializer::array(Serializer::string());
        expect_json_depth_within_limit(&str_ser.to_json(&value, JsonFlavor::Dense), 0).unwrap();
        expect_json_depth_within_limit(
            &arr_ser.to_json(&vec![value.clone()], JsonFlavor::Dense),
            1,
        )
        .unwrap();
        expect_json_depth_within_limit("{\"[\\\"{\":0}", 1).unwrap();
        let nested = format!("[{},[]]", str_ser.to_json(&value, JsonFlavor::Dense));
        assert!(expect_json_depth_within_limit(&nested, 1).is_err());
    }

    #[test]
    fn binary_depth_counts_arrays_including_empty() {
        let scalar = Serializer::int32().to_bytes(&42);
        expect_binary_depth_within_limit(&scalar[4..], 0).unwrap();

        let list_ser = Serializer::array(Serializer::int32());
        for values in [vec![], vec![0], vec![0, 1], vec![0, 1, 2], vec![0, 1, 2, 3]] {
            let bytes = list_ser.to_bytes(&values);
            expect_binary_depth_within_limit(&bytes[4..], 1).unwrap();
            assert!(expect_binary_depth_within_limit(&bytes[4..], 0).is_err());
        }

        let nested_ser = Serializer::array(Serializer::array(Serializer::int32()));
        for values in [vec![vec![]], vec![vec![0]]] {
            let bytes = nested_ser.to_bytes(&values);
            expect_binary_depth_within_limit(&bytes[4..], 2).unwrap();
            assert!(expect_binary_depth_within_limit(&bytes[4..], 1).is_err());
        }
    }

    #[test]
    fn binary_skips_scalar_payloads() {
        let payloads = [
            Serializer::int32().to_bytes(&-1),
            Serializer::int32().to_bytes(&-1000),
            Serializer::int32().to_bytes(&i32::MIN),
            Serializer::int32().to_bytes(&1000),
            Serializer::int32().to_bytes(&i32::MAX),
            Serializer::int64().to_bytes(&i64::MIN),
            Serializer::hash64().to_bytes(&u64::MAX),
            Serializer::float32().to_bytes(&1.5),
            Serializer::float64().to_bytes(&1.5),
            Serializer::string().to_bytes(&"[[[{".to_string()),
            Serializer::bytes().to_bytes(&vec![247u8, 250u8]),
        ];
        for payload in payloads {
            expect_binary_depth_within_limit(&payload[4..], 0).unwrap();
        }
    }

    #[test]
    fn binary_enum_wrappers_add_nesting_levels() {
        for wire in 251u8..=254 {
            let bytes = [wire, 247, 0];
            expect_binary_depth_within_limit(&bytes, 2).unwrap();
            assert!(expect_binary_depth_within_limit(&bytes, 1).is_err());
        }
    }

    #[test]
    fn depth_checks_are_iterative_for_deep_nesting() {
        let depth = 10_000;
        let json = format!("{}0{}", "[".repeat(depth), "]".repeat(depth));
        expect_json_depth_within_limit(&json, depth as i32).unwrap();
        assert!(expect_json_depth_within_limit(&json, (depth - 1) as i32).is_err());

        let mut binary = vec![247u8; depth];
        binary.push(0);
        expect_binary_depth_within_limit(&binary, depth as i32).unwrap();
        assert!(expect_binary_depth_within_limit(&binary, (depth - 1) as i32).is_err());
    }

    #[test]
    fn negative_depth_limits_rejected_internally() {
        assert!(expect_json_depth_within_limit("0", -1).is_err());
        assert!(expect_binary_depth_within_limit(&[0], -1).is_err());
    }

    #[test]
    fn binary_trailing_and_truncated_rejected() {
        assert!(expect_binary_depth_within_limit(&[0, 0], 0).is_err());
        assert!(expect_binary_depth_within_limit(&[], 0).is_err());
        assert!(expect_binary_depth_within_limit(&[247], 1).is_err());
    }

    #[test]
    fn serializer_enforces_depth_limits() {
        let ser = Serializer::array(Serializer::array(Serializer::int32()));
        let value = vec![vec![42]];
        let json = ser.to_json(&value, JsonFlavor::Dense);
        let binary = ser.to_bytes(&value);

        for policy in [UnrecognizedValues::Drop, UnrecognizedValues::Keep] {
            let ok_opts = DeserializeOptions::new()
                .with_unrecognized_values(policy)
                .with_max_nesting_depth(2);
            let fail_opts = DeserializeOptions::new()
                .with_unrecognized_values(policy)
                .with_max_nesting_depth(1);

            assert_eq!(ser.from_json_with_options(&json, ok_opts).unwrap(), value);
            assert!(ser.from_json_with_options(&json, fail_opts).is_err());

            for payload in [binary.as_slice(), json.as_bytes()] {
                assert_eq!(
                    ser.from_bytes_with_options(payload, ok_opts).unwrap(),
                    value
                );
                assert!(ser.from_bytes_with_options(payload, fail_opts).is_err());
            }
        }
    }

    #[test]
    fn serializer_negative_depth_disables_check() {
        let ser = Serializer::array(Serializer::int32());
        let value = vec![42];
        let json = ser.to_json(&value, JsonFlavor::Dense);
        let binary = ser.to_bytes(&value);

        for limit in [-1, -2] {
            let opts = DeserializeOptions::new().with_max_nesting_depth(limit);
            assert_eq!(ser.from_json_with_options(&json, opts).unwrap(), value);
            for payload in [binary.as_slice(), json.as_bytes()] {
                assert_eq!(ser.from_bytes_with_options(payload, opts).unwrap(), value);
            }
        }
    }

    #[test]
    fn serializer_zero_depth_allows_scalars_rejects_containers() {
        let zero = DeserializeOptions::new().with_max_nesting_depth(0);
        let int_ser = Serializer::int32();
        assert_eq!(int_ser.from_json_with_options("42", zero).unwrap(), 42);
        let int_bin = int_ser.to_bytes(&42);
        for payload in [int_bin.as_slice(), b"42".as_slice()] {
            assert_eq!(int_ser.from_bytes_with_options(payload, zero).unwrap(), 42);
        }

        let arr_ser = Serializer::array(Serializer::int32());
        assert!(arr_ser.from_json_with_options("[]", zero).is_err());
        let empty_bin = arr_ser.to_bytes(&vec![]);
        for payload in [empty_bin.as_slice(), b"[]".as_slice()] {
            assert!(arr_ser.from_bytes_with_options(payload, zero).is_err());
        }
    }
}
