InternalBinary :: [].{
	min_timestamp_millis : I64
	min_timestamp_millis = -8_640_000_000_000_000

	max_timestamp_millis : I64
	max_timestamp_millis = 8_640_000_000_000_000

	min_safe_js_int : I64
	min_safe_js_int = -9_007_199_254_740_991

	max_safe_js_int : I64
	max_safe_js_int = 9_007_199_254_740_991

	max_safe_js_uint : U64
	max_safe_js_uint = 9_007_199_254_740_991

	clamp_timestamp_millis : I64 -> I64
	clamp_timestamp_millis = |ms| {
		if ms < min_timestamp_millis {
			min_timestamp_millis
		} else if ms > max_timestamp_millis {
			max_timestamp_millis
		} else {
			ms
		}
	}

	floor_div_i64 : I64, I64 -> I64
	floor_div_i64 = |dividend, divisor| {
		q = I64.div_trunc_by(dividend, divisor)
		r = I64.rem_by(dividend, divisor)
		if r < 0 {
			q - 1
		} else {
			q
		}
	}

	floor_mod_i64 : I64, I64 -> I64
	floor_mod_i64 = |dividend, divisor| {
		r = I64.rem_by(dividend, divisor)
		if r < 0 {
			r + divisor
		} else {
			r
		}
	}

	pad_2 : I64 -> Str
	pad_2 = |n| {
		s = I64.to_str(n)
		if n < 10 {
			"0${s}"
		} else {
			s
		}
	}

	pad_3 : I64 -> Str
	pad_3 = |n| {
		s = I64.to_str(n)
		if n < 10 {
			"00${s}"
		} else if n < 100 {
			"0${s}"
		} else {
			s
		}
	}

	pad_year : I64 -> Str
	pad_year = |yr| {
		mag = if (yr < 0) (0 - yr) else yr
		digits = I64.to_str(mag)
		padded =
			if mag < 10 {
				"000${digits}"
			} else if mag < 100 {
				"00${digits}"
			} else if mag < 1000 {
				"0${digits}"
			} else {
				digits
			}
		if yr < 0 {
			"-${padded}"
		} else if yr > 9999 {
			"+${padded}"
		} else {
			padded
		}
	}

	millis_to_iso8601 : I64 -> Str
	millis_to_iso8601 = |raw_ms| {
		ms = clamp_timestamp_millis(raw_ms)
		millis_part = floor_mod_i64(ms, 1000)
		secs = floor_div_i64(ms, 1000)
		sec_of_day = floor_mod_i64(secs, 86_400)
		days = floor_div_i64(secs, 86_400)

		hours = I64.div_trunc_by(sec_of_day, 3600)
		rem_sec = I64.rem_by(sec_of_day, 3600)
		minutes = I64.div_trunc_by(rem_sec, 60)
		seconds = I64.rem_by(rem_sec, 60)

		z = days + 719_468
		era = floor_div_i64(z, 146_097)
		doe = z - era * 146_097
		yoe = I64.div_trunc_by(
			doe - I64.div_trunc_by(doe, 1460) + I64.div_trunc_by(doe, 36_524) - I64.div_trunc_by(doe, 146_096),
			365,
		)
		march_yr = yoe + era * 400
		doy = doe - (365 * yoe + I64.div_trunc_by(yoe, 4) - I64.div_trunc_by(yoe, 100))
		mp = I64.div_trunc_by(5 * doy + 2, 153)
		day = doy - I64.div_trunc_by(153 * mp + 2, 5) + 1
		month = if (mp < 10) (mp + 3) else (mp - 9)
		year = if (month <= 2) (march_yr + 1) else march_yr

		"${pad_year(year)}-${pad_2(month)}-${pad_2(day)}T${pad_2(hours)}:${pad_2(minutes)}:${pad_2(seconds)}.${pad_3(millis_part)}Z"
	}

	float64_to_int64_clamped : F64 -> I64
	float64_to_int64_clamped = |f| {
		if F64.is_nan(f) {
			0
		} else if f >= 9223372036854775807.0 {
			I64.highest
		} else if f <= -9223372036854775808.0 {
			I64.lowest
		} else {
			F64.to_i64_try(f).ok_or(0)
		}
	}

	float64_to_int32_clamped : F64 -> I32
	float64_to_int32_clamped = |f| {
		if F64.is_nan(f) {
			0
		} else if f >= 2147483647.0 {
			I32.highest
		} else if f <= -2147483648.0 {
			I32.lowest
		} else {
			F64.to_i32_try(f).ok_or(0)
		}
	}

	float64_to_uint64_clamped : F64 -> U64
	float64_to_uint64_clamped = |f| {
		if F64.is_nan(f) or f <= 0.0 {
			0
		} else if f >= 18446744073709551615.0 {
			U64.highest
		} else {
			F64.to_u64_try(f).ok_or(U64.highest)
		}
	}

	parse_float64_str : Str -> F64
	parse_float64_str = |raw| {
		s = Str.trim(raw)
		if s == "NaN" or s == "nan" or s == "-NaN" or s == "+NaN" {
			F64.nan
		} else if s == "Infinity" or s == "+Infinity" or s == "inf" or s == "+inf" {
			F64.infinity
		} else if s == "-Infinity" or s == "-inf" {
			F64.negate(F64.infinity)
		} else {
			F64.from_str(s).ok_or(0.0)
		}
	}

	parse_float32_str : Str -> F32
	parse_float32_str = |raw| {
		s = Str.trim(raw)
		if s == "NaN" or s == "nan" or s == "-NaN" or s == "+NaN" {
			F32.nan
		} else if s == "Infinity" or s == "+Infinity" or s == "inf" or s == "+inf" {
			F32.infinity
		} else if s == "-Infinity" or s == "-inf" {
			F32.negate(F32.infinity)
		} else {
			match F32.from_str(s) {
				Ok(v) => v
				Err(_) => {
					f64 = parse_float64_str(s)
					if F64.is_nan(f64) {
						F32.nan
					} else if f64 > F32.to_f64(F32.highest) {
						F32.infinity
					} else if f64 < F32.to_f64(F32.lowest) {
						F32.negate(F32.infinity)
					} else {
						0.0
					}
				}
			}
		}
	}

	has_float_chars : List(U8) -> Bool
	has_float_chars = |bytes| {
		for b in bytes {
			if b == 0x2E or b == 0x65 or b == 0x45 or b == 0x49 or b == 0x69 or b == 0x4E or b == 0x6E {
				return True
			}
		}
		False
	}

	parse_int64_str : Str -> I64
	parse_int64_str = |raw| {
		s = Str.trim(raw)
		if Str.is_empty(s) {
			return 0
		}
		match I64.from_str(s) {
			Ok(v) => v
			Err(_) => {
				bytes = Str.to_utf8(s)
				if has_float_chars(bytes) {
					return float64_to_int64_clamped(parse_float64_str(s))
				}
				first = List.get(bytes, 0).ok_or(0)
				is_neg = first == 0x2D
				start_idx = if (is_neg or first == 0x2B) 1 else 0
				var $acc = 0.U128
				var $any_digit = False
				var $overflow = False
				var $i = start_idx
				while $i < List.len(bytes) {
					b = List.get(bytes, $i).ok_or(0)
					if b < 0x30 or b > 0x39 {
						break
					}
					$any_digit = True
					if !$overflow {
						d = U8.to_u128(b - 0x30)
						if $acc > 1_000_000_000_000_000_000_000 {
							$overflow = True
						} else {
							$acc = $acc * 10 + d
						}
					}
					$i = $i + 1
				}
				if !$any_digit {
					0
				} else if !is_neg {
					if $overflow or $acc >= 9_223_372_036_854_775_807 {
						I64.highest
					} else {
						I128.to_i64_wrap(U128.to_i128_wrap($acc))
					}
				} else {
					if $overflow or $acc >= 9_223_372_036_854_775_808 {
						I64.lowest
					} else {
						0 - I128.to_i64_wrap(U128.to_i128_wrap($acc))
					}
				}
			}
		}
	}

	clamp_i64_to_i32 : I64 -> I32
	clamp_i64_to_i32 = |v| {
		if v < -2_147_483_648 {
			I32.lowest
		} else if v > 2_147_483_647 {
			I32.highest
		} else {
			I64.to_i32_wrap(v)
		}
	}

	parse_int32_str : Str -> I32
	parse_int32_str = |raw| clamp_i64_to_i32(parse_int64_str(raw))

	parse_uint64_str : Str -> U64
	parse_uint64_str = |raw| {
		s = Str.trim(raw)
		if Str.is_empty(s) {
			return 0
		}
		bytes = Str.to_utf8(s)
		first = List.get(bytes, 0).ok_or(0)
		if first == 0x2D {
			return 0
		}
		match U64.from_str(s) {
			Ok(v) => v
			Err(_) => {
				if has_float_chars(bytes) {
					return float64_to_uint64_clamped(parse_float64_str(s))
				}
				start_idx = if (first == 0x2B) 1 else 0
				var $acc = 0.U128
				var $any_digit = False
				var $overflow = False
				var $i = start_idx
				while $i < List.len(bytes) {
					b = List.get(bytes, $i).ok_or(0)
					if b < 0x30 or b > 0x39 {
						break
					}
					$any_digit = True
					if !$overflow {
						d = U8.to_u128(b - 0x30)
						if $acc > 2_000_000_000_000_000_000_000 {
							$overflow = True
						} else {
							$acc = $acc * 10 + d
						}
					}
					$i = $i + 1
				}
				if !$any_digit {
					0
				} else if $overflow or $acc >= 18_446_744_073_709_551_615 {
					U64.highest
				} else {
					U128.to_u64_wrap($acc)
				}
			}
		}
	}

	append_u16_le : List(U8), U16 -> List(U8)
	append_u16_le = |buf, val| U64.append_le_bytes_to(U16.to_u64(val), buf, 2).ok_or(buf)

	append_u32_le : List(U8), U32 -> List(U8)
	append_u32_le = |buf, val| U64.append_le_bytes_to(U32.to_u64(val), buf, 4).ok_or(buf)

	append_u64_le : List(U8), U64 -> List(U8)
	append_u64_le = |buf, val| U64.append_le_bytes_to(val, buf, 8).ok_or(buf)

	encode_int32 : List(U8), I32 -> List(U8)
	encode_int32 = |buf, v| {
		if v >= 0 {
			if v <= 231 {
				List.append(buf, I32.to_u8_wrap(v))
			} else if v <= 65_535 {
				append_u16_le(List.append(buf, 232), I32.to_u16_wrap(v))
			} else {
				append_u32_le(List.append(buf, 233), I32.to_u32_wrap(v))
			}
		} else {
			if v >= -256 {
				List.append(buf, 235).append(I32.to_u8_wrap(v + 256))
			} else if v >= -65_536 {
				append_u16_le(List.append(buf, 236), I32.to_u16_wrap(v + 65_536))
			} else {
				append_u32_le(List.append(buf, 237), I32.to_u32_wrap(v))
			}
		}
	}

	encode_int64 : List(U8), I64 -> List(U8)
	encode_int64 = |buf, v| {
		if v >= -2_147_483_648 and v <= 2_147_483_647 {
			encode_int32(buf, I64.to_i32_wrap(v))
		} else {
			append_u64_le(List.append(buf, 238), I64.to_u64_wrap(v))
		}
	}

	encode_uint64 : List(U8), U64 -> List(U8)
	encode_uint64 = |buf, v| {
		if v <= 231 {
			List.append(buf, U64.to_u8_wrap(v))
		} else if v <= 65_535 {
			append_u16_le(List.append(buf, 232), U64.to_u16_wrap(v))
		} else if v <= 4_294_967_295 {
			append_u32_le(List.append(buf, 233), U64.to_u32_wrap(v))
		} else {
			append_u64_le(List.append(buf, 234), v)
		}
	}

	encode_length : List(U8), U64 -> List(U8)
	encode_length = |buf, len| encode_uint64(buf, len)

	encode_float32 : List(U8), F32 -> List(U8)
	encode_float32 = |buf, v| {
		if v == 0.0 {
			List.append(buf, 0)
		} else {
			append_u32_le(List.append(buf, 240), F32.to_bits(v))
		}
	}

	encode_float64 : List(U8), F64 -> List(U8)
	encode_float64 = |buf, v| {
		if v == 0.0 {
			List.append(buf, 0)
		} else {
			append_u64_le(List.append(buf, 241), F64.to_bits(v))
		}
	}

	encode_timestamp : List(U8), I64 -> List(U8)
	encode_timestamp = |buf, raw_ms| {
		ms = clamp_timestamp_millis(raw_ms)
		if ms == 0 {
			List.append(buf, 0)
		} else {
			append_u64_le(List.append(buf, 239), I64.to_u64_wrap(ms))
		}
	}

	encode_string : List(U8), Str -> List(U8)
	encode_string = |buf, s| {
		if Str.is_empty(s) {
			List.append(buf, 242)
		} else {
			utf8 = Str.to_utf8(s)
			with_len = encode_length(List.append(buf, 243), List.len(utf8))
			List.concat(with_len, utf8)
		}
	}

	encode_bytes : List(U8), List(U8) -> List(U8)
	encode_bytes = |buf, bs| {
		if List.is_empty(bs) {
			List.append(buf, 244)
		} else {
			with_len = encode_length(List.append(buf, 245), List.len(bs))
			List.concat(with_len, bs)
		}
	}

	read_u8 : List(U8), U64 -> Try((U8, U64), Str)
	read_u8 = |bytes, pos| {
		b = List.get(bytes, pos) ? |_| "unexpected EOF reading wire byte"
		Ok((b, pos + 1))
	}

	read_f32_le : List(U8), U64 -> Try((F32, U64), Str)
	read_f32_le = |bytes, pos| {
		bits = U32.from_le_bytes(bytes, pos) ? |_| "unexpected EOF reading float32"
		Ok((F32.from_bits(bits), pos + 4))
	}

	read_f64_le : List(U8), U64 -> Try((F64, U64), Str)
	read_f64_le = |bytes, pos| {
		bits = U64.from_le_bytes(bytes, pos) ? |_| "unexpected EOF reading float64"
		Ok((F64.from_bits(bits), pos + 8))
	}

	decode_int64 : List(U8), U64 -> Try((I64, U64), Str)
	decode_int64 = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire <= 231 {
			Ok((U8.to_i64(wire), next_pos))
		} else if wire == 232 {
			v = U16.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading u16"
			Ok((U16.to_i64(v), next_pos + 2))
		} else if wire == 233 {
			v = U32.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading u32"
			Ok((U32.to_i64(v), next_pos + 4))
		} else if wire == 234 or wire == 238 or wire == 239 {
			v = I64.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading i64"
			Ok((v, next_pos + 8))
		} else if wire == 235 {
			(b, p2) = read_u8(bytes, next_pos)?
			Ok((U8.to_i64(b) - 256, p2))
		} else if wire == 236 {
			v = U16.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading neg u16"
			Ok((U16.to_i64(v) - 65_536, next_pos + 2))
		} else if wire == 237 {
			v = I32.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading i32"
			Ok((I32.to_i64(v), next_pos + 4))
		} else if wire == 240 {
			(f, p2) = read_f32_le(bytes, next_pos)?
			Ok((float64_to_int64_clamped(F32.to_f64(f)), p2))
		} else if wire == 241 {
			(f, p2) = read_f64_le(bytes, next_pos)?
			Ok((float64_to_int64_clamped(f), p2))
		} else {
			Err("expected numeric wire tag, got ${U8.to_str(wire)}")
		}
	}

	decode_int32 : List(U8), U64 -> Try((I32, U64), Str)
	decode_int32 = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire == 240 {
			(f, p2) = read_f32_le(bytes, next_pos)?
			Ok((float64_to_int32_clamped(F32.to_f64(f)), p2))
		} else if wire == 241 {
			(f, p2) = read_f64_le(bytes, next_pos)?
			Ok((float64_to_int32_clamped(f), p2))
		} else {
			(v64, p2) = decode_int64(bytes, pos)?
			Ok((I64.to_i32_wrap(v64), p2))
		}
	}

	decode_uint64 : List(U8), U64 -> Try((U64, U64), Str)
	decode_uint64 = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire == 240 {
			(f, p2) = read_f32_le(bytes, next_pos)?
			Ok((float64_to_uint64_clamped(F32.to_f64(f)), p2))
		} else if wire == 241 {
			(f, p2) = read_f64_le(bytes, next_pos)?
			Ok((float64_to_uint64_clamped(f), p2))
		} else {
			(v64, p2) = decode_int64(bytes, pos)?
			Ok((I64.to_u64_wrap(v64), p2))
		}
	}

	decode_non_neg_count : List(U8), U64 -> Try((U64, U64), Str)
	decode_non_neg_count = |bytes, pos| {
		(v64, p2) = decode_int64(bytes, pos)?
		if v64 < 0 {
			return Err("negative length in binary stream")
		}
		count = I64.to_u64_wrap(v64)
		if count > List.len(bytes) - p2 {
			return Err("length exceeds remaining binary stream")
		}
		Ok((count, p2))
	}

	decode_float64 : List(U8), U64 -> Try((F64, U64), Str)
	decode_float64 = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire <= 231 {
			Ok((U8.to_f64(wire), next_pos))
		} else if wire == 232 {
			v = U16.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading u16"
			Ok((U16.to_f64(v), next_pos + 2))
		} else if wire == 233 {
			v = U32.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading u32"
			Ok((U32.to_f64(v), next_pos + 4))
		} else if wire == 234 {
			v = U64.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading u64"
			Ok((U64.to_f64(v), next_pos + 8))
		} else if wire == 235 {
			(b, p2) = read_u8(bytes, next_pos)?
			Ok((I32.to_f64(U8.to_i32(b) - 256), p2))
		} else if wire == 236 {
			v = U16.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading neg u16"
			Ok((I32.to_f64(U16.to_i32(v) - 65_536), next_pos + 2))
		} else if wire == 237 {
			v = I32.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading i32"
			Ok((I32.to_f64(v), next_pos + 4))
		} else if wire == 238 or wire == 239 {
			v = I64.from_le_bytes(bytes, next_pos) ? |_| "unexpected EOF reading i64"
			Ok((I64.to_f64(v), next_pos + 8))
		} else if wire == 240 {
			(f, p2) = read_f32_le(bytes, next_pos)?
			Ok((F32.to_f64(f), p2))
		} else if wire == 241 {
			read_f64_le(bytes, next_pos)
		} else {
			Err("expected float wire tag, got ${U8.to_str(wire)}")
		}
	}

	decode_float32 : List(U8), U64 -> Try((F32, U64), Str)
	decode_float32 = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire == 240 {
			read_f32_le(bytes, next_pos)
		} else {
			(f64, p2) = decode_float64(bytes, pos)?
			if F64.is_nan(f64) {
				Ok((F32.nan, p2))
			} else if F64.is_infinite(f64) {
				Ok((if (F64.is_negative(f64)) F32.negate(F32.infinity) else F32.infinity, p2))
			} else {
				# Convert F64 -> F32 via round-trip or IEEE-754 narrowing
				Ok((f64_to_f32(f64), p2))
			}
		}
	}

	f64_to_f32 : F64 -> F32
	f64_to_f32 = |val| {
		if F64.is_nan(val) {
			F32.nan
		} else if F64.is_infinite(val) {
			if (F64.is_negative(val)) F32.negate(F32.infinity) else F32.infinity
		} else if val == 0.0 {
			if (F64.to_bits(val) == F64.to_bits(-0.0)) -0.0 else 0.0
		} else {
			F32.from_str(F64.to_str(val)).ok_or(
				if (val > 0.0) F32.infinity else F32.negate(F32.infinity),
			)
		}
	}

	decode_bool : List(U8), U64 -> Try((Bool, U64), Str)
	decode_bool = |bytes, pos| {
		(f, p2) = decode_float64(bytes, pos)?
		Ok((f != 0.0 and !F64.is_nan(f), p2))
	}

	decode_string : List(U8), U64 -> Try((Str, U64), Str)
	decode_string = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire == 0 or wire == 242 {
			Ok(("", next_pos))
		} else if wire == 243 {
			(byte_len, p2) = decode_non_neg_count(bytes, next_pos)?
			slice = List.sublist(bytes, { start: p2, len: byte_len })
			Ok((Str.from_utf8_lossy(slice), p2 + byte_len))
		} else {
			Err("expected string wire tag, got ${U8.to_str(wire)}")
		}
	}

	decode_bytes : List(U8), U64 -> Try((List(U8), U64), Str)
	decode_bytes = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire == 0 or wire == 244 {
			Ok(([], next_pos))
		} else if wire == 245 {
			(byte_len, p2) = decode_non_neg_count(bytes, next_pos)?
			slice = List.sublist(bytes, { start: p2, len: byte_len })
			Ok((slice, p2 + byte_len))
		} else {
			Err("expected bytes wire tag, got ${U8.to_str(wire)}")
		}
	}

	advance_checked : List(U8), U64, U64 -> Try(U64, Str)
	advance_checked = |bytes, pos, count| {
		if count > List.len(bytes) - pos {
			Err("unexpected EOF skipping binary value")
		} else {
			Ok(pos + count)
		}
	}

	skip_value : List(U8), U64 -> Try(U64, Str)
	skip_value = |bytes, pos| {
		(wire, next_pos) = read_u8(bytes, pos)?
		if wire <= 231 or wire == 242 or wire == 244 or wire == 246 or wire == 255 {
			Ok(next_pos)
		} else if wire == 235 {
			advance_checked(bytes, next_pos, 1)
		} else if wire == 232 or wire == 236 {
			advance_checked(bytes, next_pos, 2)
		} else if wire == 233 or wire == 237 or wire == 240 {
			advance_checked(bytes, next_pos, 4)
		} else if wire == 234 or wire == 238 or wire == 239 or wire == 241 {
			advance_checked(bytes, next_pos, 8)
		} else if wire == 243 or wire == 245 {
			(byte_len, p2) = decode_non_neg_count(bytes, next_pos)?
			Ok(p2 + byte_len)
		} else if wire == 247 or wire == 251 or wire == 252 or wire == 253 or wire == 254 {
			skip_value(bytes, next_pos)
		} else if wire == 248 {
			p2 = skip_value(bytes, next_pos)?
			skip_value(bytes, p2)
		} else if wire == 249 {
			p2 = skip_value(bytes, next_pos)?
			p3 = skip_value(bytes, p2)?
			skip_value(bytes, p3)
		} else if wire == 250 {
			(count, p2) = decode_non_neg_count(bytes, next_pos)?
			var $cur = p2
			var $i = 0
			while $i < count {
				$cur = skip_value(bytes, $cur)?
				$i = $i + 1
			}
			Ok($cur)
		} else {
			Err("unknown wire tag in skip_value: ${U8.to_str(wire)}")
		}
	}

	expect_depth_within_limit : List(U8), U64, I64 -> Try({}, Str)
	expect_depth_within_limit = |bytes, start_pos, max_nesting_depth| {
		if max_nesting_depth < 0 {
			return Err("max_nesting_depth must be non-negative")
		}
		max_depth_u64 = I64.to_u64_wrap(max_nesting_depth)
		var $pos = start_pos
		var $remaining = [1]
		while !List.is_empty($remaining) {
			stack_len = List.len($remaining)
			top_idx = stack_len - 1
			top = List.get($remaining, top_idx).ok_or(0)
			if top == 0 {
				$remaining = List.sublist($remaining, { start: 0, len: top_idx })
			} else {
				$remaining = List.set($remaining, top_idx, top - 1).ok_or($remaining)
				(wire, next_pos) = read_u8(bytes, $pos)?
				var $children = 0
				if wire == 232 or wire == 236 {
					$pos = advance_checked(bytes, next_pos, 2)?
				} else if wire == 233 or wire == 237 or wire == 240 {
					$pos = advance_checked(bytes, next_pos, 4)?
				} else if wire == 234 or wire == 238 or wire == 239 or wire == 241 {
					$pos = advance_checked(bytes, next_pos, 8)?
				} else if wire == 235 {
					$pos = advance_checked(bytes, next_pos, 1)?
				} else if wire == 243 or wire == 245 {
					(byte_len, p2) = decode_non_neg_count(bytes, next_pos)?
					$pos = p2 + byte_len
				} else if wire == 247 or (wire >= 251 and wire <= 254) {
					$pos = next_pos
					$children = 1
				} else if wire == 248 {
					$pos = next_pos
					$children = 2
				} else if wire == 249 {
					$pos = next_pos
					$children = 3
				} else if wire == 250 {
					(count, p2) = decode_non_neg_count(bytes, next_pos)?
					$pos = p2
					$children = count
				} else {
					$pos = next_pos
				}
				if wire >= 246 and wire <= 254 and stack_len > max_depth_u64 {
					return Err("Maximum binary nesting depth ${I64.to_str(max_nesting_depth)} exceeded")
				}
				if $children > 0 {
					$remaining = List.append($remaining, $children)
				}
			}
		}
		if $pos != List.len(bytes) {
			Err("Extra bytes after binary value")
		} else {
			Ok({})
		}
	}
}

expect InternalBinary.millis_to_iso8601(0) == "1970-01-01T00:00:00.000Z"
expect InternalBinary.millis_to_iso8601(1_692_999_034_586) == "2023-08-25T21:30:34.586Z"
expect InternalBinary.millis_to_iso8601(-1000) == "1969-12-31T23:59:59.000Z"
expect InternalBinary.millis_to_iso8601(-1) == "1969-12-31T23:59:59.999Z"
expect InternalBinary.encode_int32([], -1) == [235, 255]
expect InternalBinary.decode_int32([235, 255], 0) == Ok((-1, 2))

expect {
	# Binary depth counts arrays (including empty) and enum wrappers
	scalar_ok = Try.is_ok(InternalBinary.expect_depth_within_limit([42], 0, 0))
	empty_arr_ok =
		Try.is_ok(InternalBinary.expect_depth_within_limit([246], 0, 1))
			and Try.is_err(InternalBinary.expect_depth_within_limit([246], 0, 0))
	arr1_ok =
		Try.is_ok(InternalBinary.expect_depth_within_limit([247, 0], 0, 1))
			and Try.is_err(InternalBinary.expect_depth_within_limit([247, 0], 0, 0))
	arr4_ok =
		Try.is_ok(InternalBinary.expect_depth_within_limit([250, 4, 0, 1, 2, 3], 0, 1))
			and Try.is_err(InternalBinary.expect_depth_within_limit([250, 4, 0, 1, 2, 3], 0, 0))
	nested_ok =
		Try.is_ok(InternalBinary.expect_depth_within_limit([247, 246], 0, 2))
			and Try.is_err(InternalBinary.expect_depth_within_limit([247, 246], 0, 1))
			and Try.is_ok(InternalBinary.expect_depth_within_limit([247, 247, 0], 0, 2))
			and Try.is_err(InternalBinary.expect_depth_within_limit([247, 247, 0], 0, 1))
	enum_ok =
		Try.is_ok(InternalBinary.expect_depth_within_limit([251, 247, 0], 0, 2))
			and Try.is_err(InternalBinary.expect_depth_within_limit([251, 247, 0], 0, 1))
			and Try.is_ok(InternalBinary.expect_depth_within_limit([252, 247, 0], 0, 2))
			and Try.is_err(InternalBinary.expect_depth_within_limit([252, 247, 0], 0, 1))
			and Try.is_ok(InternalBinary.expect_depth_within_limit([253, 247, 0], 0, 2))
			and Try.is_err(InternalBinary.expect_depth_within_limit([253, 247, 0], 0, 1))
			and Try.is_ok(InternalBinary.expect_depth_within_limit([254, 247, 0], 0, 2))
			and Try.is_err(InternalBinary.expect_depth_within_limit([254, 247, 0], 0, 1))
	trailing_rejected = Try.is_err(InternalBinary.expect_depth_within_limit([0, 0], 0, 0))
	neg_rejected = Try.is_err(InternalBinary.expect_depth_within_limit([0], 0, -1))
	scalar_ok and empty_arr_ok and arr1_ok and arr4_ok and nested_ok and enum_ok and trailing_rejected and neg_rejected
}

expect {
	# Iterative binary depth check handles depth 10,000 without stack overflow
	depth = 10_000
	var $buf = List.with_capacity(10_001)
	var $i = 0
	while $i < depth {
		$buf = List.append($buf, 247)
		$i = $i + 1
	}
	$buf = List.append($buf, 0)
	Try.is_ok(InternalBinary.expect_depth_within_limit($buf, 0, 10_000))
		and Try.is_err(InternalBinary.expect_depth_within_limit($buf, 0, 9_999))
}
