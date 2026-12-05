import ./skirout/external/gepheum/skir_golden_tests/GoldensSkir
import skir.Skir

GoldensTest :: [].{
	EvaluatedValue :: {
		to_bytes_fn : () -> List(U8),
		to_dense_json_fn : () -> Str,
		to_readable_json_fn : () -> Str,
		type_descriptor_json_fn : () -> Str,
		from_json_keep_fn : Str -> Try(EvaluatedValue, Str),
		from_json_drop_fn : Str -> Try(EvaluatedValue, Str),
		from_bytes_drop_fn : List(U8) -> Try(EvaluatedValue, Str),
	}.{
		make : a, Skir.Serializer(a) -> EvaluatedValue
		make = |val, ser| EvaluatedValue.{
			to_bytes_fn: || ser.to_bytes(val),
			to_dense_json_fn: || ser.to_dense_json(val),
			to_readable_json_fn: || ser.to_readable_json(val),
			type_descriptor_json_fn: || ser.type_descriptor().as_json_code(),
			from_json_keep_fn: |code| {
				v = ser.from_json_keep_unrecognized(code)?
				Ok(make(v, ser))
			},
			from_json_drop_fn: |code| {
				v = ser.from_json(code)?
				Ok(make(v, ser))
			},
			from_bytes_drop_fn: |bs| {
				v = ser.from_bytes(bs)?
				Ok(make(v, ser))
			},
		}

		bytes : EvaluatedValue -> List(U8)
		bytes = |ev| (ev.to_bytes_fn)()

		dense_json : EvaluatedValue -> Str
		dense_json = |ev| (ev.to_dense_json_fn)()

		readable_json : EvaluatedValue -> Str
		readable_json = |ev| (ev.to_readable_json_fn)()

		td_json : EvaluatedValue -> Str
		td_json = |ev| (ev.type_descriptor_json_fn)()

		parse_keep : EvaluatedValue, Str -> Try(EvaluatedValue, Str)
		parse_keep = |ev, code| (ev.from_json_keep_fn)(code)

		parse_drop : EvaluatedValue, Str -> Try(EvaluatedValue, Str)
		parse_drop = |ev, code| (ev.from_json_drop_fn)(code)

		decode_drop : EvaluatedValue, List(U8) -> Try(EvaluatedValue, Str)
		decode_drop = |ev, bs| (ev.from_bytes_drop_fn)(bs)
	}

	bytes_starts_with : List(U8), List(U8) -> Bool
	bytes_starts_with = |full, prefix| {
		pref_len = List.len(prefix)
		if List.len(full) < pref_len {
			False
		} else {
			List.sublist(full, { start: 0, len: pref_len }) == prefix
		}
	}

	contains_bytes : List(List(U8)), List(U8) -> Bool
	contains_bytes = |candidates, target| {
		for item in candidates {
			if item == target {
				return True
			}
		}
		False
	}

	contains_str : List(Str), Str -> Bool
	contains_str = |candidates, target| {
		for item in candidates {
			if item == target {
				return True
			}
		}
		False
	}

	evaluate_bytes : GoldensSkir.BytesExpression -> Try(List(U8), Str)
	evaluate_bytes = |expr| match expr {
		Literal(bs) => Ok(bs)
		ToBytes(tv) => {
			ev = evaluate_typed_value(tv)?
			Ok(EvaluatedValue.bytes(ev))
		}
		Unknown(_) => Err("unknown BytesExpression variant")
	}

	evaluate_string : GoldensSkir.StringExpression -> Try(Str, Str)
	evaluate_string = |expr| match expr {
		Literal(s) => Ok(s)
		ToDenseJson(tv) => {
			ev = evaluate_typed_value(tv)?
			Ok(EvaluatedValue.dense_json(ev))
		}
		ToReadableJson(tv) => {
			ev = evaluate_typed_value(tv)?
			Ok(EvaluatedValue.readable_json(ev))
		}
		Unknown(_) => Err("unknown StringExpression variant")
	}

	evaluate_typed_value : GoldensSkir.TypedValue -> Try(EvaluatedValue, Str)
	evaluate_typed_value = |tv| match tv {
		Unknown(_) => Err("unknown TypedValue variant")
		Bool(v) => Ok(EvaluatedValue.make(v, Skir.bool_serializer()))
		Int32(v) => Ok(EvaluatedValue.make(v, Skir.int32_serializer()))
		Int64(v) => Ok(EvaluatedValue.make(v, Skir.int64_serializer()))
		Hash64(v) => Ok(EvaluatedValue.make(v, Skir.hash64_serializer()))
		Float32(v) => Ok(EvaluatedValue.make(v, Skir.float32_serializer()))
		Float64(v) => Ok(EvaluatedValue.make(v, Skir.float64_serializer()))
		Timestamp(v) => Ok(EvaluatedValue.make(v, Skir.timestamp_serializer()))
		String(v) => Ok(EvaluatedValue.make(v, Skir.string_serializer()))
		Bytes(v) => Ok(EvaluatedValue.make(v, Skir.bytes_serializer()))
		BoolOptional(v) => Ok(EvaluatedValue.make(v, Skir.optional_serializer(Skir.bool_serializer())))
		Ints(v) => Ok(EvaluatedValue.make(v, Skir.array_serializer(Skir.int32_serializer())))
		Point(v) => Ok(EvaluatedValue.make(v, GoldensSkir.Point.serializer()))
		Color(v) => Ok(EvaluatedValue.make(v, GoldensSkir.Color.serializer()))
		MyEnum(v) => Ok(EvaluatedValue.make(v, GoldensSkir.MyEnum.serializer()))
		EnumA(v) => Ok(EvaluatedValue.make(v, GoldensSkir.EnumA.serializer()))
		EnumB(v) => Ok(EvaluatedValue.make(v, GoldensSkir.EnumB.serializer()))
		KeyedArrays(v) => Ok(EvaluatedValue.make(v, GoldensSkir.KeyedArrays.serializer()))
		RecStruct(v) => Ok(EvaluatedValue.make(v, GoldensSkir.RecStruct.serializer()))
		RecEnum(v) => Ok(EvaluatedValue.make(v, GoldensSkir.RecEnum.serializer()))
		RoundTripDenseJson(inner) => {
			ev = evaluate_typed_value(inner)?
			EvaluatedValue.parse_drop(ev, EvaluatedValue.dense_json(ev))
		}
		RoundTripReadableJson(inner) => {
			ev = evaluate_typed_value(inner)?
			EvaluatedValue.parse_drop(ev, EvaluatedValue.readable_json(ev))
		}
		RoundTripBytes(inner) => {
			ev = evaluate_typed_value(inner)?
			EvaluatedValue.decode_drop(ev, EvaluatedValue.bytes(ev))
		}
		PointFromJsonKeepUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.Point.serializer().from_json_keep_unrecognized(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Point.serializer()))
		}
		PointFromJsonDropUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.Point.serializer().from_json(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Point.serializer()))
		}
		PointFromBytesKeepUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.Point.serializer().from_bytes_keep_unrecognized(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Point.serializer()))
		}
		PointFromBytesDropUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.Point.serializer().from_bytes(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Point.serializer()))
		}
		ColorFromJsonKeepUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.Color.serializer().from_json_keep_unrecognized(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Color.serializer()))
		}
		ColorFromJsonDropUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.Color.serializer().from_json(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Color.serializer()))
		}
		ColorFromBytesKeepUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.Color.serializer().from_bytes_keep_unrecognized(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Color.serializer()))
		}
		ColorFromBytesDropUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.Color.serializer().from_bytes(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.Color.serializer()))
		}
		MyEnumFromJsonKeepUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.MyEnum.serializer().from_json_keep_unrecognized(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.MyEnum.serializer()))
		}
		MyEnumFromJsonDropUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.MyEnum.serializer().from_json(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.MyEnum.serializer()))
		}
		MyEnumFromBytesKeepUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.MyEnum.serializer().from_bytes_keep_unrecognized(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.MyEnum.serializer()))
		}
		MyEnumFromBytesDropUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.MyEnum.serializer().from_bytes(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.MyEnum.serializer()))
		}
		EnumAFromJsonKeepUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.EnumA.serializer().from_json_keep_unrecognized(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumA.serializer()))
		}
		EnumAFromJsonDropUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.EnumA.serializer().from_json(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumA.serializer()))
		}
		EnumAFromBytesKeepUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.EnumA.serializer().from_bytes_keep_unrecognized(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumA.serializer()))
		}
		EnumAFromBytesDropUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.EnumA.serializer().from_bytes(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumA.serializer()))
		}
		EnumBFromJsonKeepUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.EnumB.serializer().from_json_keep_unrecognized(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumB.serializer()))
		}
		EnumBFromJsonDropUnrecognized(expr) => {
			code = evaluate_string(expr)?
			v = GoldensSkir.EnumB.serializer().from_json(code)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumB.serializer()))
		}
		EnumBFromBytesKeepUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.EnumB.serializer().from_bytes_keep_unrecognized(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumB.serializer()))
		}
		EnumBFromBytesDropUnrecognized(expr) => {
			bs = evaluate_bytes(expr)?
			v = GoldensSkir.EnumB.serializer().from_bytes(bs)?
			Ok(EvaluatedValue.make(v, GoldensSkir.EnumB.serializer()))
		}
	}

	verify_reserialize_one : GoldensSkir.TypedValue, GoldensSkir.Assertion_ReserializeValue -> Try({}, Str)
	verify_reserialize_one = |tv, spec| {
		ev = evaluate_typed_value(tv)?
		actual_bytes = EvaluatedValue.bytes(ev)
		if !contains_bytes(spec.expected_bytes, actual_bytes) {
			return Err("bytes mismatch: got hex:${Skir.bytes_to_hex(actual_bytes)}")
		}
		actual_dense = EvaluatedValue.dense_json(ev)
		if !contains_str(spec.expected_dense_json, actual_dense) {
			return Err("dense JSON mismatch: got ${actual_dense}")
		}
		actual_readable = EvaluatedValue.readable_json(ev)
		if !contains_str(spec.expected_readable_json, actual_readable) {
			return Err("readable JSON mismatch: got ${actual_readable}")
		}
		Ok({})
	}

	verify_reserialize_value : GoldensSkir.Assertion_ReserializeValue -> Try({}, Str)
	verify_reserialize_value = |spec| {
		variants = [
			spec.value,
			RoundTripDenseJson(spec.value),
			RoundTripReadableJson(spec.value),
			RoundTripBytes(spec.value),
		]
		for tv in variants {
			_ = verify_reserialize_one(tv, spec)?
		}

		# Skip-value verification: "skir" + 248 (2-slot struct) + payload + 1 (Point.x = 1)
		for exp_bs in spec.expected_bytes {
			if List.len(exp_bs) < 4 {
				return Err("expected_bytes shorter than 4 bytes")
			}
			payload = List.sublist(exp_bs, { start: 4, len: List.len(exp_bs) - 4 })
			buf = List.concat([0x73, 0x6B, 0x69, 0x72, 248], payload).append(1)
			pt = GoldensSkir.Point.serializer().from_bytes(buf)?
			if pt.x != 1 {
				return Err("skip-value test expected pt.x == 1, got ${I32.to_str(pt.x)}")
			}
		}

		canonical = evaluate_typed_value(spec.value)?

		for alt_json_expr in spec.alternative_jsons {
			alt_json = evaluate_string(alt_json_expr)?
			rt = EvaluatedValue.parse_keep(canonical, alt_json)?
			rt_dense = EvaluatedValue.dense_json(rt)
			if !contains_str(spec.expected_dense_json, rt_dense) {
				return Err("alternative JSON round-trip mismatch: got ${rt_dense} from ${alt_json}")
			}
		}

		all_expected_jsons = List.concat(spec.expected_dense_json, spec.expected_readable_json)
		for exp_json in all_expected_jsons {
			rt = EvaluatedValue.parse_keep(canonical, exp_json)?
			rt_dense = EvaluatedValue.dense_json(rt)
			if !contains_str(spec.expected_dense_json, rt_dense) {
				return Err("expected JSON round-trip mismatch: got ${rt_dense}")
			}
		}

		for alt_bs_expr in spec.alternative_bytes {
			alt_bs = evaluate_bytes(alt_bs_expr)?
			rt = EvaluatedValue.decode_drop(canonical, alt_bs)?
			rt_bs = EvaluatedValue.bytes(rt)
			if !contains_bytes(spec.expected_bytes, rt_bs) {
				return Err("alternative bytes round-trip mismatch: got hex:${Skir.bytes_to_hex(rt_bs)}")
			}
		}

		for exp_bs in spec.expected_bytes {
			rt = EvaluatedValue.decode_drop(canonical, exp_bs)?
			rt_bs = EvaluatedValue.bytes(rt)
			if !contains_bytes(spec.expected_bytes, rt_bs) {
				return Err("expected bytes round-trip mismatch: got hex:${Skir.bytes_to_hex(rt_bs)}")
			}
		}

		match spec.expected_type_descriptor {
			None => Ok({})
			Some(expected_td) => {
				actual_td = EvaluatedValue.td_json(canonical)
				if actual_td != expected_td {
					return Err("TypeDescriptor mismatch:\nactual:\n${actual_td}\nexpected:\n${expected_td}")
				}
				parsed_td = Skir.TypeDescriptor.parse_from_json_code(expected_td)?
				reparsed_str = parsed_td.as_json_code()
				if reparsed_str != expected_td {
					return Err("TypeDescriptor round-trip mismatch:\n${reparsed_str}")
				}
				Ok({})
			}
		}
	}

	verify_large_string : GoldensSkir.Assertion_ReserializeLargeString -> Try({}, Str)
	verify_large_string = |spec| {
		count = if (spec.num_chars < 0) 0 else I32.to_u64_wrap(spec.num_chars)
		str_val = Str.repeat("a", count)
		ser = Skir.string_serializer()

		rt_dense = ser.from_json(ser.to_dense_json(str_val))?
		if rt_dense != str_val {
			return Err("large string dense JSON round-trip mismatch")
		}
		rt_readable = ser.from_json(ser.to_readable_json(str_val))?
		if rt_readable != str_val {
			return Err("large string readable JSON round-trip mismatch")
		}
		bs = ser.to_bytes(str_val)
		if !bytes_starts_with(bs, spec.expected_byte_prefix) {
			return Err("large string byte prefix mismatch")
		}
		rt_bs = ser.from_bytes(bs)?
		if rt_bs != str_val {
			return Err("large string binary round-trip mismatch")
		}
		Ok({})
	}

	verify_large_array : GoldensSkir.Assertion_ReserializeLargeArray -> Try({}, Str)
	verify_large_array = |spec| {
		count = if (spec.num_items < 0) 0 else I32.to_u64_wrap(spec.num_items)
		var $arr = List.with_capacity(count)
		var $i = 0
		while $i < count {
			$arr = List.append($arr, 1.I32)
			$i = $i + 1
		}
		ser = Skir.array_serializer(Skir.int32_serializer())

		rt_dense = ser.from_json(ser.to_dense_json($arr))?
		if rt_dense != $arr {
			return Err("large array dense JSON round-trip mismatch")
		}
		rt_readable = ser.from_json(ser.to_readable_json($arr))?
		if rt_readable != $arr {
			return Err("large array readable JSON round-trip mismatch")
		}
		bs = ser.to_bytes($arr)
		if !bytes_starts_with(bs, spec.expected_byte_prefix) {
			return Err("large array byte prefix mismatch")
		}
		rt_bs = ser.from_bytes(bs)?
		if rt_bs != $arr {
			return Err("large array binary round-trip mismatch")
		}
		Ok({})
	}

	verify_assertion : GoldensSkir.Assertion -> Try({}, Str)
	verify_assertion = |assertion| match assertion {
		Unknown(_) => Err("unexpected Unknown assertion")
		BytesEqual(a) => {
			actual = evaluate_bytes(a.actual)?
			expected = evaluate_bytes(a.expected)?
			if actual == expected {
				Ok({})
			} else {
				Err("BytesEqual failed: got hex:${Skir.bytes_to_hex(actual)}, expected hex:${Skir.bytes_to_hex(expected)}")
			}
		}
		BytesIn(a) => {
			actual = evaluate_bytes(a.actual)?
			if contains_bytes(a.expected, actual) {
				Ok({})
			} else {
				Err("BytesIn failed: got hex:${Skir.bytes_to_hex(actual)}")
			}
		}
		StringEqual(a) => {
			actual = evaluate_string(a.actual)?
			expected = evaluate_string(a.expected)?
			if actual == expected {
				Ok({})
			} else {
				Err("StringEqual failed: got '${actual}', expected '${expected}'")
			}
		}
		StringIn(a) => {
			actual = evaluate_string(a.actual)?
			if contains_str(a.expected, actual) {
				Ok({})
			} else {
				Err("StringIn failed: got '${actual}'")
			}
		}
		ReserializeValue(a) => verify_reserialize_value(a)
		ReserializeLargeString(a) => verify_large_string(a)
		ReserializeLargeArray(a) => verify_large_array(a)
		EnumAFromJsonIsConstant(a) => {
			code = evaluate_string(a.actual)?
			val = GoldensSkir.EnumA.serializer().from_json_with_options(code, a.keep_unrecognized)?
			match val {
				A => Ok({})
				_ => Err("expected EnumA.A from JSON ${code}")
			}
		}
		EnumAFromBytesIsConstant(a) => {
			bs = evaluate_bytes(a.actual)?
			val = GoldensSkir.EnumA.serializer().from_bytes_with_options(bs, a.keep_unrecognized)?
			match val {
				A => Ok({})
				_ => Err("expected EnumA.A from bytes")
			}
		}
		EnumBFromJsonIsWrapperB(a) => {
			code = evaluate_string(a.actual)?
			val = GoldensSkir.EnumB.serializer().from_json_with_options(code, a.keep_unrecognized)?
			match val {
				B(s) =>
					if s == a.expected {
						Ok({})
					} else {
						Err("expected EnumB.B('${a.expected}'), got '${s}'")
					}
				_ => Err("expected EnumB.B from JSON ${code}")
			}
		}
		EnumBFromBytesIsWrapperB(a) => {
			bs = evaluate_bytes(a.actual)?
			val = GoldensSkir.EnumB.serializer().from_bytes_with_options(bs, a.keep_unrecognized)?
			match val {
				B(s) =>
					if s == a.expected {
						Ok({})
					} else {
						Err("expected EnumB.B('${a.expected}'), got '${s}'")
					}
				_ => Err("expected EnumB.B from bytes")
			}
		}
	}

	run_all : () -> Try(U64, Str)
	run_all = || {
		tests = GoldensSkir.unit_tests
		for ut in tests {
			match verify_assertion(ut.assertion) {
				Ok({}) => {}
				Err(msg) => {
					return Err("Golden test #${I32.to_str(ut.test_number)} failed: ${msg}")
				}
			}
		}
		Ok(List.len(tests))
	}
}
