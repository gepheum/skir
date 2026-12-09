InternalJson :: [].{
	JsonValue := [
		JNull,
		JBool(Bool),
		JNumber(Str),
		JString(Str),
		JArray(List(JsonValue)),
		JObject(List((Str, JsonValue))),
	].{
		is_eq : JsonValue, JsonValue -> Bool
		is_eq = |left, right| match (left, right) {
			(JNull, JNull) => True
			(JBool(a), JBool(b)) => a == b
			(JNumber(a), JNumber(b)) => a == b
			(JString(a), JString(b)) => a == b
			(JArray(a), JArray(b)) => a == b
			(JObject(a), JObject(b)) => a == b
			_ => False
		}
	}

	is_ws : U8 -> Bool
	is_ws = |b| b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0D

	skip_ws : List(U8), U64 -> U64
	skip_ws = |bytes, start_idx| {
		total_len = List.len(bytes)
		var $pos = start_idx
		while $pos < total_len {
			match List.get(bytes, $pos) {
				Ok(b) => {
					if is_ws(b) {
						$pos = $pos + 1
					} else {
						break
					}
				}
				Err(_) => break
			}
		}
		$pos
	}

	hex_nibble : U8 -> Try(U8, Str)
	hex_nibble = |b| {
		if b >= 0x30 and b <= 0x39 {
			Ok(b - 0x30)
		} else if b >= 0x41 and b <= 0x46 {
			Ok(b - 0x41 + 10)
		} else if b >= 0x61 and b <= 0x66 {
			Ok(b - 0x61 + 10)
		} else {
			Err("invalid hex digit")
		}
	}

	hex_digit_ascii : U8 -> U8
	hex_digit_ascii = |nibble| {
		masked = U8.bitwise_and(nibble, 0x0F)
		if masked < 10 {
			0x30 + masked
		} else {
			0x61 + (masked - 10)
		}
	}

	append_codepoint_utf8 : List(U8), U32 -> List(U8)
	append_codepoint_utf8 = |buf, cp| {
		if cp <= 0x7F {
			List.append(buf, U32.to_u8_wrap(cp))
		} else if cp <= 0x7FF {
			b1 = U8.bitwise_or(0xC0, U32.to_u8_wrap(U32.shr_zf_wrap(cp, 6)))
			b2 = U8.bitwise_or(0x80, U8.bitwise_and(U32.to_u8_wrap(cp), 0x3F))
			buf.append(b1).append(b2)
		} else if cp >= 0xD800 and cp <= 0xDFFF {
			# Unpaired surrogate -> U+FFFD
			buf.append(0xEF).append(0xBF).append(0xBD)
		} else if cp <= 0xFFFF {
			b1 = U8.bitwise_or(0xE0, U32.to_u8_wrap(U32.shr_zf_wrap(cp, 12)))
			b2 = U8.bitwise_or(0x80, U8.bitwise_and(U32.to_u8_wrap(U32.shr_zf_wrap(cp, 6)), 0x3F))
			b3 = U8.bitwise_or(0x80, U8.bitwise_and(U32.to_u8_wrap(cp), 0x3F))
			buf.append(b1).append(b2).append(b3)
		} else if cp <= 0x10FFFF {
			b1 = U8.bitwise_or(0xF0, U32.to_u8_wrap(U32.shr_zf_wrap(cp, 18)))
			b2 = U8.bitwise_or(0x80, U8.bitwise_and(U32.to_u8_wrap(U32.shr_zf_wrap(cp, 12)), 0x3F))
			b3 = U8.bitwise_or(0x80, U8.bitwise_and(U32.to_u8_wrap(U32.shr_zf_wrap(cp, 6)), 0x3F))
			b4 = U8.bitwise_or(0x80, U8.bitwise_and(U32.to_u8_wrap(cp), 0x3F))
			buf.append(b1).append(b2).append(b3).append(b4)
		} else {
			buf.append(0xEF).append(0xBF).append(0xBD)
		}
	}

	read_u16_hex : List(U8), U64 -> Try(U32, Str)
	read_u16_hex = |bytes, pos| {
		d0 = hex_nibble(List.get(bytes, pos) ? |_| "unexpected EOF in \\u escape")?
		d1 = hex_nibble(List.get(bytes, pos + 1) ? |_| "unexpected EOF in \\u escape")?
		d2 = hex_nibble(List.get(bytes, pos + 2) ? |_| "unexpected EOF in \\u escape")?
		d3 = hex_nibble(List.get(bytes, pos + 3) ? |_| "unexpected EOF in \\u escape")?
		v0 = U32.shl_wrap(U8.to_u32(d0), 12)
		v1 = U32.shl_wrap(U8.to_u32(d1), 8)
		v2 = U32.shl_wrap(U8.to_u32(d2), 4)
		v3 = U8.to_u32(d3)
		Ok(U32.bitwise_or(U32.bitwise_or(v0, v1), U32.bitwise_or(v2, v3)))
	}

	parse_string_at : List(U8), U64 -> Try((Str, U64), Str)
	parse_string_at = |bytes, quote_pos| {
		total_len = List.len(bytes)
		var $pos = quote_pos + 1
		var $out = List.with_capacity(16)
		while $pos < total_len {
			b = List.get(bytes, $pos) ? |_| "unexpected EOF in JSON string"
			if b == 0x22 {
				return Ok((Str.from_utf8_lossy($out), $pos + 1))
			}
			if b < 0x20 {
				return Err("unescaped control character in JSON string")
			}
			if b == 0x5C {
				$pos = $pos + 1
				esc = List.get(bytes, $pos) ? |_| "unexpected EOF after backslash in JSON string"
				if esc == 0x22 or esc == 0x5C or esc == 0x2F {
					$out = List.append($out, esc)
					$pos = $pos + 1
				} else if esc == 0x62 {
					$out = List.append($out, 0x08)
					$pos = $pos + 1
				} else if esc == 0x66 {
					$out = List.append($out, 0x0C)
					$pos = $pos + 1
				} else if esc == 0x6E {
					$out = List.append($out, 0x0A)
					$pos = $pos + 1
				} else if esc == 0x72 {
					$out = List.append($out, 0x0D)
					$pos = $pos + 1
				} else if esc == 0x74 {
					$out = List.append($out, 0x09)
					$pos = $pos + 1
				} else if esc == 0x75 {
					hi = read_u16_hex(bytes, $pos + 1)?
					$pos = $pos + 5
					if hi >= 0xD800 and hi <= 0xDBFF {
						# Check for low surrogate \uDC00..\uDFFF
						b_slash = List.get(bytes, $pos).ok_or(0)
						b_u = List.get(bytes, $pos + 1).ok_or(0)
						if b_slash == 0x5C and b_u == 0x75 {
							lo = read_u16_hex(bytes, $pos + 2)?
							if lo >= 0xDC00 and lo <= 0xDFFF {
								cp = 0x10000 + U32.shl_wrap(hi - 0xD800, 10) + (lo - 0xDC00)
								$out = append_codepoint_utf8($out, cp)
								$pos = $pos + 6
							} else {
								$out = append_codepoint_utf8($out, 0xFFFD)
							}
						} else {
							$out = append_codepoint_utf8($out, 0xFFFD)
						}
					} else if hi >= 0xDC00 and hi <= 0xDFFF {
						$out = append_codepoint_utf8($out, 0xFFFD)
					} else {
						$out = append_codepoint_utf8($out, hi)
					}
				} else {
					return Err("invalid JSON escape sequence")
				}
			} else {
				$out = List.append($out, b)
				$pos = $pos + 1
			}
		}
		Err("unterminated JSON string")
	}

	is_digit : U8 -> Bool
	is_digit = |b| b >= 0x30 and b <= 0x39

	parse_number_at : List(U8), U64 -> Try((Str, U64), Str)
	parse_number_at = |bytes, start_pos| {
		total_len = List.len(bytes)
		var $pos = start_pos
		first = List.get(bytes, $pos) ? |_| "unexpected EOF in number"
		if first == 0x2D {
			$pos = $pos + 1
		}
		int_first = List.get(bytes, $pos) ? |_| "invalid JSON number"
		if int_first == 0x30 {
			$pos = $pos + 1
			if $pos < total_len {
				next_b = List.get(bytes, $pos).ok_or(0)
				if is_digit(next_b) {
					return Err("leading zero in JSON number")
				}
			}
		} else if int_first >= 0x31 and int_first <= 0x39 {
			$pos = $pos + 1
			while $pos < total_len and is_digit(List.get(bytes, $pos).ok_or(0)) {
				$pos = $pos + 1
			}
		} else {
			return Err("invalid JSON number")
		}

		if $pos < total_len and List.get(bytes, $pos).ok_or(0) == 0x2E {
			$pos = $pos + 1
			frac_first = List.get(bytes, $pos) ? |_| "trailing dot in JSON number"
			if !is_digit(frac_first) {
				return Err("expected digit after decimal point")
			}
			$pos = $pos + 1
			while $pos < total_len and is_digit(List.get(bytes, $pos).ok_or(0)) {
				$pos = $pos + 1
			}
		}

		if $pos < total_len {
			exp_b = List.get(bytes, $pos).ok_or(0)
			if exp_b == 0x65 or exp_b == 0x45 {
				$pos = $pos + 1
				sign_or_d = List.get(bytes, $pos) ? |_| "incomplete exponent in JSON number"
				if sign_or_d == 0x2B or sign_or_d == 0x2D {
					$pos = $pos + 1
				}
				exp_d = List.get(bytes, $pos) ? |_| "incomplete exponent in JSON number"
				if !is_digit(exp_d) {
					return Err("expected digit in JSON exponent")
				}
				$pos = $pos + 1
				while $pos < total_len and is_digit(List.get(bytes, $pos).ok_or(0)) {
					$pos = $pos + 1
				}
			}
		}

		slice = List.sublist(bytes, { start: start_pos, len: $pos - start_pos })
		num_str = Str.from_utf8(slice) ? |_| "invalid UTF-8 in JSON number"
		Ok((num_str, $pos))
	}

	expect_literal : List(U8), U64, List(U8) -> Try(U64, Str)
	expect_literal = |bytes, start_pos, expected| {
		exp_len = List.len(expected)
		if start_pos + exp_len > List.len(bytes) {
			return Err("unexpected EOF matching JSON literal")
		}
		slice = List.sublist(bytes, { start: start_pos, len: exp_len })
		if slice == expected {
			Ok(start_pos + exp_len)
		} else {
			Err("invalid JSON literal")
		}
	}

	parse_value_at : List(U8), U64, U64 -> Try((JsonValue, U64), Str)
	parse_value_at = |bytes, raw_pos, depth| {
		if depth > 512 {
			return Err("JSON nesting depth exceeded")
		}
		pos = skip_ws(bytes, raw_pos)
		b = List.get(bytes, pos) ? |_| "unexpected EOF in JSON"
		if b == 0x6E {
			next_pos = expect_literal(bytes, pos, [0x6E, 0x75, 0x6C, 0x6C])?
			Ok((JNull, next_pos))
		} else if b == 0x74 {
			next_pos = expect_literal(bytes, pos, [0x74, 0x72, 0x75, 0x65])?
			Ok((JBool(True), next_pos))
		} else if b == 0x66 {
			next_pos = expect_literal(bytes, pos, [0x66, 0x61, 0x6C, 0x73, 0x65])?
			Ok((JBool(False), next_pos))
		} else if b == 0x22 {
			(str_val, next_pos) = parse_string_at(bytes, pos)?
			Ok((JString(str_val), next_pos))
		} else if b == 0x5B {
			var $cur = skip_ws(bytes, pos + 1)
			first_after = List.get(bytes, $cur) ? |_| "unterminated JSON array"
			if first_after == 0x5D {
				return Ok((JArray([]), $cur + 1))
			}
			var $items = List.with_capacity(4)
			var $done = False
			while !$done {
				(item, after_item) = parse_value_at(bytes, $cur, depth + 1)?
				$items = List.append($items, item)
				$cur = skip_ws(bytes, after_item)
				sep = List.get(bytes, $cur) ? |_| "unterminated JSON array"
				if sep == 0x5D {
					$cur = $cur + 1
					$done = True
				} else if sep == 0x2C {
					$cur = skip_ws(bytes, $cur + 1)
				} else {
					return Err("expected ',' or ']' in JSON array")
				}
			}
			Ok((JArray($items), $cur))
		} else if b == 0x7B {
			var $cur = skip_ws(bytes, pos + 1)
			first_after = List.get(bytes, $cur) ? |_| "unterminated JSON object"
			if first_after == 0x7D {
				return Ok((JObject([]), $cur + 1))
			}
			var $entries = List.with_capacity(4)
			var $done = False
			while !$done {
				key_q = List.get(bytes, $cur) ? |_| "unterminated JSON object"
				if key_q != 0x22 {
					return Err("expected string key in JSON object")
				}
				(key_str, after_key) = parse_string_at(bytes, $cur)?
				after_key_ws = skip_ws(bytes, after_key)
				colon = List.get(bytes, after_key_ws) ? |_| "expected ':' in JSON object"
				if colon != 0x3A {
					return Err("expected ':' after object key")
				}
				(val, after_val) = parse_value_at(bytes, after_key_ws + 1, depth + 1)?
				$entries = List.append($entries, (key_str, val))
				$cur = skip_ws(bytes, after_val)
				sep = List.get(bytes, $cur) ? |_| "unterminated JSON object"
				if sep == 0x7D {
					$cur = $cur + 1
					$done = True
				} else if sep == 0x2C {
					$cur = skip_ws(bytes, $cur + 1)
				} else {
					return Err("expected ',' or '}' in JSON object")
				}
			}
			Ok((JObject($entries), $cur))
		} else if b == 0x2D or is_digit(b) {
			(num_str, next_pos) = parse_number_at(bytes, pos)?
			Ok((JNumber(num_str), next_pos))
		} else {
			Err("unexpected byte in JSON")
		}
	}

	parse : Str -> Try(JsonValue, Str)
	parse = |code| {
		bytes = Str.to_utf8(code)
		(val, end_pos) = parse_value_at(bytes, 0, 0)?
		final_pos = skip_ws(bytes, end_pos)
		if final_pos != List.len(bytes) {
			Err("trailing characters after JSON value")
		} else {
			Ok(val)
		}
	}

	append_escaped_str : List(U8), Str -> List(U8)
	append_escaped_str = |buf, str_val| {
		raw = Str.to_utf8(str_val)
		var $out = List.append(buf.reserve(List.len(raw) + 2), 0x22)
		for b in raw {
			if b == 0x22 {
				$out = $out.append(0x5C).append(0x22)
			} else if b == 0x5C {
				$out = $out.append(0x5C).append(0x5C)
			} else if b == 0x08 {
				$out = $out.append(0x5C).append(0x62)
			} else if b == 0x0C {
				$out = $out.append(0x5C).append(0x66)
			} else if b == 0x0A {
				$out = $out.append(0x5C).append(0x6E)
			} else if b == 0x0D {
				$out = $out.append(0x5C).append(0x72)
			} else if b == 0x09 {
				$out = $out.append(0x5C).append(0x74)
			} else if b < 0x20 {
				hi = hex_digit_ascii(U8.shr_zf_wrap(b, 4))
				lo = hex_digit_ascii(U8.bitwise_and(b, 0x0F))
				$out = $out.append(0x5C).append(0x75).append(0x30).append(0x30).append(hi).append(lo)
			} else {
				$out = List.append($out, b)
			}
		}
		List.append($out, 0x22)
	}

	escape_string : Str -> Str
	escape_string = |str_val| {
		bytes = append_escaped_str([], str_val)
		Str.from_utf8_lossy(bytes)
	}

	append_ascii : List(U8), Str -> List(U8)
	append_ascii = |buf, ascii| List.concat(buf, Str.to_utf8(ascii))

	append_spaces : List(U8), U64 -> List(U8)
	append_spaces = |buf, count| {
		var $out = buf.reserve(count)
		var $i = 0
		while $i < count {
			$out = List.append($out, 0x20)
			$i = $i + 1
		}
		$out
	}

	write_json : List(U8), JsonValue, Bool, U64 -> List(U8)
	write_json = |buf, val, pretty, indent| match val {
		JNull => append_ascii(buf, "null")
		JBool(b) => append_ascii(buf, if (b) "true" else "false")
		JNumber(n) => append_ascii(buf, n)
		JString(s) => append_escaped_str(buf, s)
		JArray(items) => {
			if List.is_empty(items) {
				append_ascii(buf, "[]")
			} else if !pretty {
				var $out = List.append(buf, 0x5B)
				var $first = True
				for item in items {
					if !$first {
						$out = List.append($out, 0x2C)
					}
					$first = False
					$out = write_json($out, item, False, 0)
				}
				List.append($out, 0x5D)
			} else {
				child_indent = indent + 2
				var $out = buf.append(0x5B).append(0x0A)
				var $first = True
				for item in items {
					if !$first {
						$out = $out.append(0x2C).append(0x0A)
					}
					$first = False
					$out = append_spaces($out, child_indent)
					$out = write_json($out, item, True, child_indent)
				}
				$out = List.append($out, 0x0A)
				$out = append_spaces($out, indent)
				List.append($out, 0x5D)
			}
		}
		JObject(entries) => {
			if List.is_empty(entries) {
				append_ascii(buf, "{}")
			} else if !pretty {
				var $out = List.append(buf, 0x7B)
				var $first = True
				for (k, v) in entries {
					if !$first {
						$out = List.append($out, 0x2C)
					}
					$first = False
					$out = append_escaped_str($out, k)
					$out = List.append($out, 0x3A)
					$out = write_json($out, v, False, 0)
				}
				List.append($out, 0x7D)
			} else {
				child_indent = indent + 2
				var $out = buf.append(0x7B).append(0x0A)
				var $first = True
				for (k, v) in entries {
					if !$first {
						$out = $out.append(0x2C).append(0x0A)
					}
					$first = False
					$out = append_spaces($out, child_indent)
					$out = append_escaped_str($out, k)
					$out = $out.append(0x3A).append(0x20)
					$out = write_json($out, v, True, child_indent)
				}
				$out = List.append($out, 0x0A)
				$out = append_spaces($out, indent)
				List.append($out, 0x7D)
			}
		}
	}

	format_compact : JsonValue -> Str
	format_compact = |val| Str.from_utf8_lossy(write_json([], val, False, 0))

	format_pretty : JsonValue -> Str
	format_pretty = |val| Str.from_utf8_lossy(write_json([], val, True, 0))

	find_field : List((Str, JsonValue)), Str -> Try(JsonValue, [NotFound])
	find_field = |entries, target_key| {
		for (k, v) in entries {
			if k == target_key {
				return Ok(v)
			}
		}
		Err(NotFound)
	}

	# Hex encoding / decoding
	encode_hex : List(U8) -> Str
	encode_hex = |bytes| {
		var $out = List.with_capacity(List.len(bytes) * 2)
		for b in bytes {
			hi = hex_digit_ascii(U8.shr_zf_wrap(b, 4))
			lo = hex_digit_ascii(U8.bitwise_and(b, 0x0F))
			$out = $out.append(hi).append(lo)
		}
		Str.from_utf8_lossy($out)
	}

	decode_hex : Str -> Try(List(U8), Str)
	decode_hex = |hex_str| {
		raw = Str.to_utf8(hex_str)
		raw_len = List.len(raw)
		if !U64.is_multiple_of(raw_len, 2) {
			return Err("odd hex string length")
		}
		var $out = List.with_capacity(raw_len // 2)
		var $i = 0
		while $i < raw_len {
			hi = hex_nibble(List.get(raw, $i).ok_or(0))?
			lo = hex_nibble(List.get(raw, $i + 1).ok_or(0))?
			$out = List.append($out, U8.bitwise_or(U8.shl_wrap(hi, 4), lo))
			$i = $i + 2
		}
		Ok($out)
	}

	# Base64 encoding / decoding (standard & URL-safe)
	b64_encode_char : U8 -> U8
	b64_encode_char = |idx| {
		v = U8.bitwise_and(idx, 63)
		if v < 26 {
			0x41 + v
		} else if v < 52 {
			0x61 + (v - 26)
		} else if v < 62 {
			0x30 + (v - 52)
		} else if v == 62 {
			0x2B
		} else {
			0x2F
		}
	}

	encode_base64 : List(U8) -> Str
	encode_base64 = |bytes| {
		total = List.len(bytes)
		if total == 0 {
			return ""
		}
		var $out = List.with_capacity(((total + 2) // 3) * 4)
		var $i = 0
		while $i + 3 <= total {
			b0 = List.get(bytes, $i).ok_or(0)
			b1 = List.get(bytes, $i + 1).ok_or(0)
			b2 = List.get(bytes, $i + 2).ok_or(0)
			c0 = b64_encode_char(U8.shr_zf_wrap(b0, 2))
			c1 = b64_encode_char(U8.bitwise_or(U8.shl_wrap(U8.bitwise_and(b0, 0x03), 4), U8.shr_zf_wrap(b1, 4)))
			c2 = b64_encode_char(U8.bitwise_or(U8.shl_wrap(U8.bitwise_and(b1, 0x0F), 2), U8.shr_zf_wrap(b2, 6)))
			c3 = b64_encode_char(U8.bitwise_and(b2, 0x3F))
			$out = $out.append(c0).append(c1).append(c2).append(c3)
			$i = $i + 3
		}
		rem = total - $i
		if rem == 1 {
			b0 = List.get(bytes, $i).ok_or(0)
			c0 = b64_encode_char(U8.shr_zf_wrap(b0, 2))
			c1 = b64_encode_char(U8.shl_wrap(U8.bitwise_and(b0, 0x03), 4))
			$out = $out.append(c0).append(c1).append(0x3D).append(0x3D)
		} else if rem == 2 {
			b0 = List.get(bytes, $i).ok_or(0)
			b1 = List.get(bytes, $i + 1).ok_or(0)
			c0 = b64_encode_char(U8.shr_zf_wrap(b0, 2))
			c1 = b64_encode_char(U8.bitwise_or(U8.shl_wrap(U8.bitwise_and(b0, 0x03), 4), U8.shr_zf_wrap(b1, 4)))
			c2 = b64_encode_char(U8.shl_wrap(U8.bitwise_and(b1, 0x0F), 2))
			$out = $out.append(c0).append(c1).append(c2).append(0x3D)
		}
		Str.from_utf8_lossy($out)
	}

	b64_decode_sextet : U8 -> Try(U8, Str)
	b64_decode_sextet = |b| {
		if b >= 0x41 and b <= 0x5A {
			Ok(b - 0x41)
		} else if b >= 0x61 and b <= 0x7A {
			Ok(b - 0x61 + 26)
		} else if b >= 0x30 and b <= 0x39 {
			Ok(b - 0x30 + 52)
		} else if b == 0x2B or b == 0x2D {
			Ok(62)
		} else if b == 0x2F or b == 0x5F {
			Ok(63)
		} else {
			Err("invalid base64 character")
		}
	}

	decode_base64 : Str -> Try(List(U8), Str)
	decode_base64 = |b64_str| {
		raw = Str.to_utf8(Str.trim(b64_str))
		# Strip '=' padding at end
		var $clean_len = List.len(raw)
		while $clean_len > 0 and List.get(raw, $clean_len - 1).ok_or(0) == 0x3D {
			$clean_len = $clean_len - 1
		}
		rem = $clean_len % 4
		if rem == 1 {
			return Err("invalid base64 length")
		}
		var $out = List.with_capacity(($clean_len * 3) // 4)
		var $i = 0
		while $i + 4 <= $clean_len {
			s0 = b64_decode_sextet(List.get(raw, $i).ok_or(0))?
			s1 = b64_decode_sextet(List.get(raw, $i + 1).ok_or(0))?
			s2 = b64_decode_sextet(List.get(raw, $i + 2).ok_or(0))?
			s3 = b64_decode_sextet(List.get(raw, $i + 3).ok_or(0))?
			b0 = U8.bitwise_or(U8.shl_wrap(s0, 2), U8.shr_zf_wrap(s1, 4))
			b1 = U8.bitwise_or(U8.shl_wrap(U8.bitwise_and(s1, 0x0F), 4), U8.shr_zf_wrap(s2, 2))
			b2 = U8.bitwise_or(U8.shl_wrap(U8.bitwise_and(s2, 0x03), 6), s3)
			$out = $out.append(b0).append(b1).append(b2)
			$i = $i + 4
		}
		if rem == 2 {
			s0 = b64_decode_sextet(List.get(raw, $i).ok_or(0))?
			s1 = b64_decode_sextet(List.get(raw, $i + 1).ok_or(0))?
			b0 = U8.bitwise_or(U8.shl_wrap(s0, 2), U8.shr_zf_wrap(s1, 4))
			$out = List.append($out, b0)
		} else if rem == 3 {
			s0 = b64_decode_sextet(List.get(raw, $i).ok_or(0))?
			s1 = b64_decode_sextet(List.get(raw, $i + 1).ok_or(0))?
			s2 = b64_decode_sextet(List.get(raw, $i + 2).ok_or(0))?
			b0 = U8.bitwise_or(U8.shl_wrap(s0, 2), U8.shr_zf_wrap(s1, 4))
			b1 = U8.bitwise_or(U8.shl_wrap(U8.bitwise_and(s1, 0x0F), 4), U8.shr_zf_wrap(s2, 2))
			$out = $out.append(b0).append(b1)
		}
		Ok($out)
	}

	expect_depth_within_limit : Str, I64 -> Try({}, Str)
	expect_depth_within_limit = |json_code, max_nesting_depth| {
		if max_nesting_depth < 0 {
			return Err("max_nesting_depth must be non-negative")
		}
		bytes = Str.to_utf8(json_code)
		len = List.len(bytes)
		var $i = 0
		var $depth = 0
		var $in_string = False
		var $escaped = False
		while $i < len {
			b = List.get(bytes, $i).ok_or(0)
			if $in_string {
				if $escaped {
					$escaped = False
				} else if b == 0x5C {
					$escaped = True
				} else if b == 0x22 {
					$in_string = False
				}
			} else if b == 0x22 {
				$in_string = True
			} else if b == 0x5B or b == 0x7B {
				$depth = $depth + 1
				if $depth > max_nesting_depth {
					return Err("Maximum JSON nesting depth ${I64.to_str(max_nesting_depth)} exceeded")
				}
			} else if b == 0x5D or b == 0x7D {
				$depth = $depth - 1
				if $depth < 0 {
					return Err("Unmatched JSON closing delimiter")
				}
			}
			$i = $i + 1
		}
		if $in_string or $depth != 0 {
			Err("Unterminated JSON string or container")
		} else {
			Ok({})
		}
	}
}

expect {
	parsed = InternalJson.parse("{\"a\": [1, true, null, \"hi\\n\\uD83D\\uDE80\"]}")
	match parsed {
		Ok(val) => {
			compact = InternalJson.format_compact(val)
			compact == "{\"a\":[1,true,null,\"hi\\n🚀\"]}"
		}
		Err(_) => False
	}
}

expect {
	lone = InternalJson.parse("\"\\uD800z\"")
	expected_str = Str.from_utf8_lossy([0xEF, 0xBF, 0xBD, 0x7A])
	lone == Ok(JString(expected_str))
}

expect {
	bytes = [0, 1, 2, 254, 255]
	b64 = InternalJson.encode_base64(bytes)
	hex = InternalJson.encode_hex(bytes)
	InternalJson.decode_base64(b64) == Ok(bytes) and InternalJson.decode_hex(hex) == Ok(bytes) and hex == "000102feff"
}

expect {
	# JSON depth counts containers rather than scalars
	scalars_ok =
		Try.is_ok(InternalJson.expect_depth_within_limit("0", 0))
			and Try.is_ok(InternalJson.expect_depth_within_limit("true", 0))
			and Try.is_ok(InternalJson.expect_depth_within_limit("null", 0))
			and Try.is_ok(InternalJson.expect_depth_within_limit("\"text\"", 0))
	depth1_ok =
		Try.is_ok(InternalJson.expect_depth_within_limit("[]", 1))
			and Try.is_err(InternalJson.expect_depth_within_limit("[]", 0))
			and Try.is_ok(InternalJson.expect_depth_within_limit("{}", 1))
			and Try.is_err(InternalJson.expect_depth_within_limit("{}", 0))
			and Try.is_ok(InternalJson.expect_depth_within_limit("[0]", 1))
			and Try.is_err(InternalJson.expect_depth_within_limit("[0]", 0))
			and Try.is_ok(InternalJson.expect_depth_within_limit("{\"key\":0}", 1))
			and Try.is_err(InternalJson.expect_depth_within_limit("{\"key\":0}", 0))
			and Try.is_ok(InternalJson.expect_depth_within_limit("[0,1,2]", 1))
			and Try.is_err(InternalJson.expect_depth_within_limit("[0,1,2]", 0))
	depth2_ok =
		Try.is_ok(InternalJson.expect_depth_within_limit("[[0]]", 2))
			and Try.is_err(InternalJson.expect_depth_within_limit("[[0]]", 1))
			and Try.is_ok(InternalJson.expect_depth_within_limit("{\"key\":[]}", 2))
			and Try.is_err(InternalJson.expect_depth_within_limit("{\"key\":[]}", 1))
			and Try.is_ok(InternalJson.expect_depth_within_limit("[{},[]]", 2))
			and Try.is_err(InternalJson.expect_depth_within_limit("[{},[]]", 1))
	scalars_ok and depth1_ok and depth2_ok
}

expect {
	# JSON strings ignore delimiters and handle escaped quotes/backslashes
	tricky = "[{]}\"\\\"\\\\"
	encoded = InternalJson.format_compact(JString(tricky))
	Try.is_ok(InternalJson.expect_depth_within_limit(encoded, 0))
		and Try.is_ok(InternalJson.expect_depth_within_limit("[${encoded}]", 1))
		and Try.is_ok(InternalJson.expect_depth_within_limit("{\"[\\\"{\":0}", 1))
		and Try.is_err(InternalJson.expect_depth_within_limit("[${encoded},[]]", 1))
		and Try.is_err(InternalJson.expect_depth_within_limit("]", 1))
		and Try.is_err(InternalJson.expect_depth_within_limit("[0", 1))
		and Try.is_err(InternalJson.expect_depth_within_limit("\"unterminated", 1))
		and Try.is_err(InternalJson.expect_depth_within_limit("0", -1))
}

expect {
	# Iterative JSON depth check handles depth 10,000 without stack overflow
	depth = 10_000
	var $buf = List.with_capacity(20_001)
	var $i = 0
	while $i < depth {
		$buf = List.append($buf, 0x5B)
		$i = $i + 1
	}
	$buf = List.append($buf, 0x30)
	var $j = 0
	while $j < depth {
		$buf = List.append($buf, 0x5D)
		$j = $j + 1
	}
	deep_json = Str.from_utf8_lossy($buf)
	Try.is_ok(InternalJson.expect_depth_within_limit(deep_json, 10_000))
		and Try.is_err(InternalJson.expect_depth_within_limit(deep_json, 9_999))
}
