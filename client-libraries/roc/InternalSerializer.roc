import InternalBinary
import InternalJson
import InternalTypeDescriptor

InternalSerializer :: [].{
	Option(a) := [None, Some(a)].{
		is_some : Option(a) -> Bool
		is_some = |opt| match opt {
			Some(_) => True
			None => False
		}

		is_none : Option(a) -> Bool
		is_none = |opt| match opt {
			None => True
			Some(_) => False
		}

		unwrap_or : Option(a), a -> a
		unwrap_or = |opt, fallback| match opt {
			Some(val) => val
			None => fallback
		}

		map : Option(a), (a -> b) -> Option(b)
		map = |opt, transform| match opt {
			Some(val) => Some(transform(val))
			None => None
		}

		is_eq : Option(a), Option(a) -> Bool
			where [a.is_eq : a, a -> Bool]
		is_eq = |left, right| match (left, right) {
			(None, None) => True
			(Some(lv), Some(rv)) => lv.is_eq(rv)
			_ => False
		}

		to_hash : Option(a), Hasher -> Hasher
			where [a.to_hash : a, Hasher -> Hasher]
		to_hash = |opt, hasher| match opt {
			None => Hasher.write_u8(hasher, 0)
			Some(val) => val.to_hash(Hasher.write_u8(hasher, 1))
		}
	}

	Timestamp :: { millis : I64 }.{
		epoch : Timestamp
		epoch = Timestamp.{ millis: 0 }

		from_unix_millis : I64 -> Timestamp
		from_unix_millis = |raw_ms|
			Timestamp.{ millis: InternalBinary.clamp_timestamp_millis(raw_ms) }

		from_unix_seconds : F64 -> Timestamp
		from_unix_seconds = |secs| {
			if !F64.is_finite(secs) {
				epoch
			} else {
				ms = F64.round_to_i64_try(secs * 1000.0).ok_or(
					if (secs > 0.0) InternalBinary.max_timestamp_millis else InternalBinary.min_timestamp_millis,
				)
				from_unix_millis(ms)
			}
		}

		unix_millis : Timestamp -> I64
		unix_millis = |ts| ts.millis

		unix_seconds : Timestamp -> F64
		unix_seconds = |ts| I64.to_f64(ts.millis) / 1000.0

		to_iso8601 : Timestamp -> Str
		to_iso8601 = |ts| InternalBinary.millis_to_iso8601(ts.millis)

		is_eq : Timestamp, Timestamp -> Bool
		is_eq = |a, b| a.millis == b.millis

		to_hash : Timestamp, Hasher -> Hasher
		to_hash = |ts, hasher| Hasher.write_i64(hasher, ts.millis)

		to_inspect : Timestamp -> Str
		to_inspect = |ts| "Timestamp(${InternalBinary.millis_to_iso8601(ts.millis)})"
	}

	Recursive(a) :: [Default, Boxed(Box(a))].{
		default : () -> Recursive(_a)
		default = || Recursive.Default

		wrap : a -> Recursive(a)
		wrap = |val| Recursive.Boxed(Box.box(val))

		get : Recursive(a), (() -> a) -> a
		get = |rec, default_thunk| match rec {
			Default => default_thunk()
			Boxed(boxed) => Box.unbox(boxed)
		}
	}

	recursive_is_default_with : Recursive(a), (a -> Bool) -> Bool
	recursive_is_default_with = |rec, pred| match rec {
		Default => True
		Boxed(boxed) => pred(Box.unbox(boxed))
	}

	recursive_eq_with_default : Recursive(a), Recursive(a), (() -> a) -> Bool
		where [a.is_eq : a, a -> Bool]
	recursive_eq_with_default = |left, right, default_thunk| match (left, right) {
		(Default, Default) => True
		(Boxed(lv), Boxed(rv)) => Box.unbox(lv).is_eq(Box.unbox(rv))
		(Default, Boxed(rv)) => Box.unbox(rv).is_eq(default_thunk())
		(Boxed(lv), Default) => Box.unbox(lv).is_eq(default_thunk())
	}

	recursive_hash_with_default : Recursive(a), Hasher, (() -> a) -> Hasher
		where [
			a.is_eq : a, a -> Bool,
			a.to_hash : a, Hasher -> Hasher,
		]
	recursive_hash_with_default = |rec, hasher, default_thunk| match rec {
		Default => Hasher.write_u8(hasher, 0)
		Boxed(boxed) => {
			val = Box.unbox(boxed)
			if val.is_eq(default_thunk()) {
				Hasher.write_u8(hasher, 0)
			} else {
				val.to_hash(Hasher.write_u8(hasher, 1))
			}
		}
	}

	Unrecognized :: [
		Empty,
		DenseJsonStruct({ total_slots : U64, tail : List(InternalJson.JsonValue) }),
		BinaryStruct({ total_slots : U64, tail : List(U8) }),
		DenseJsonEnum(InternalJson.JsonValue),
		BinaryEnum(List(U8)),
	].{
		empty : Unrecognized
		empty = Unrecognized.Empty

		is_present : Unrecognized -> Bool
		is_present = |u| match u {
			Empty => False
			_ => True
		}

		as_dense_struct : Unrecognized -> Option({ total_slots : U64, tail : List(InternalJson.JsonValue) })
		as_dense_struct = |u| match u {
			DenseJsonStruct(d) => Some(d)
			_ => None
		}

		from_dense_struct : U64, List(InternalJson.JsonValue) -> Unrecognized
		from_dense_struct = |total_slots, tail| Unrecognized.DenseJsonStruct({ total_slots, tail })

		as_binary_struct : Unrecognized -> Option({ total_slots : U64, tail : List(U8) })
		as_binary_struct = |u| match u {
			BinaryStruct(d) => Some(d)
			_ => None
		}

		from_binary_struct : U64, List(U8) -> Unrecognized
		from_binary_struct = |total_slots, tail| Unrecognized.BinaryStruct({ total_slots, tail })

		as_dense_enum : Unrecognized -> Option(InternalJson.JsonValue)
		as_dense_enum = |u| match u {
			DenseJsonEnum(jv) => Some(jv)
			_ => None
		}

		from_dense_enum : InternalJson.JsonValue -> Unrecognized
		from_dense_enum = |jv| Unrecognized.DenseJsonEnum(jv)

		as_binary_enum : Unrecognized -> Option(List(U8))
		as_binary_enum = |u| match u {
			BinaryEnum(bs) => Some(bs)
			_ => None
		}

		from_binary_enum : List(U8) -> Unrecognized
		from_binary_enum = |bs| Unrecognized.BinaryEnum(bs)
	}

	TypeDescriptor :: { inner : InternalTypeDescriptor.TypeDescriptorData }.{
		as_json_code : TypeDescriptor -> Str
		as_json_code = |td| InternalTypeDescriptor.TypeDescriptorData.to_json_code(td.inner)

		parse_from_json_code : Str -> Try(TypeDescriptor, Str)
		parse_from_json_code = |code| {
			parsed = InternalTypeDescriptor.TypeDescriptorData.from_json_code(code)?
			Ok(TypeDescriptor.{ inner: parsed })
		}

		is_eq : TypeDescriptor, TypeDescriptor -> Bool
		is_eq = |a, b| a.inner == b.inner

		to_inspect : TypeDescriptor -> Str
		to_inspect = |td| as_json_code(td)
	}

	type_descriptor_from_data : InternalTypeDescriptor.TypeDescriptorData -> TypeDescriptor
	type_descriptor_from_data = |d| TypeDescriptor.{ inner: d }

	type_descriptor_to_json_value : TypeDescriptor -> InternalJson.JsonValue
	type_descriptor_to_json_value = |td| InternalTypeDescriptor.TypeDescriptorData.to_json_value(td.inner)

	StructFieldSpec(t) :: {
		name : Str,
		number : I32,
		doc : Str,
		is_field_default : t -> Bool,
		field_to_json : t, Bool -> InternalJson.JsonValue,
		decode_field_json : t, InternalJson.JsonValue, Bool -> Try(t, Str),
		encode_field : List(U8), t -> List(U8),
		decode_field_bin : t, List(U8), U64, Bool -> Try((t, U64), Str),
		type_sig_fn : () -> InternalTypeDescriptor.TypeSignature,
		collect_fn : Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor)),
	}.{
		make : {
			name : Str,
			number : I32,
			doc : Str,
			is_field_default : t -> Bool,
			field_to_json : t, Bool -> InternalJson.JsonValue,
			decode_field_json : t, InternalJson.JsonValue, Bool -> Try(t, Str),
			encode_field : List(U8), t -> List(U8),
			decode_field_bin : t, List(U8), U64, Bool -> Try((t, U64), Str),
			type_sig_fn : () -> InternalTypeDescriptor.TypeSignature,
			collect_fn : Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor)),
		} -> StructFieldSpec(t)
		make = |spec| StructFieldSpec.{
			name: spec.name,
			number: spec.number,
			doc: spec.doc,
			is_field_default: spec.is_field_default,
			field_to_json: spec.field_to_json,
			decode_field_json: spec.decode_field_json,
			encode_field: spec.encode_field,
			decode_field_bin: spec.decode_field_bin,
			type_sig_fn: spec.type_sig_fn,
			collect_fn: spec.collect_fn,
		}

		field_name : StructFieldSpec(t) -> Str
		field_name = |f| f.name

		field_number : StructFieldSpec(t) -> I32
		field_number = |f| f.number

		field_doc : StructFieldSpec(t) -> Str
		field_doc = |f| f.doc

		check_default : StructFieldSpec(t), t -> Bool
		check_default = |f, s| (f.is_field_default)(s)

		to_jv : StructFieldSpec(t), t, Bool -> InternalJson.JsonValue
		to_jv = |f, s, readable| (f.field_to_json)(s, readable)

		from_jv : StructFieldSpec(t), t, InternalJson.JsonValue, Bool -> Try(t, Str)
		from_jv = |f, s, jv, keep| (f.decode_field_json)(s, jv, keep)

		enc_bin : StructFieldSpec(t), List(U8), t -> List(U8)
		enc_bin = |f, buf, s| (f.encode_field)(buf, s)

		dec_bin : StructFieldSpec(t), t, List(U8), U64, Bool -> Try((t, U64), Str)
		dec_bin = |f, s, bytes, pos, keep| (f.decode_field_bin)(s, bytes, pos, keep)

		sig : StructFieldSpec(t) -> InternalTypeDescriptor.TypeSignature
		sig = |f| (f.type_sig_fn)()

		collect : StructFieldSpec(t), Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor))
		collect = |f, v, r| (f.collect_fn)(v, r)
	}

	EnumInspection := [
		UnknownVariant(Unrecognized),
		KnownVariant(I32),
	]

	EnumVariantSpec(t) :: {
		is_wrapper : Bool,
		number : I32,
		name : Str,
		upper_name : Str,
		doc : Str,
		default_instance_fn : () -> t,
		variant_to_json : t, Bool -> InternalJson.JsonValue,
		decode_payload_json : InternalJson.JsonValue, Bool -> Try(t, Str),
		encode_variant : List(U8), t -> List(U8),
		decode_payload_bin : List(U8), U64, Bool -> Try((t, U64), Str),
		descriptor_fn : () -> InternalTypeDescriptor.FieldOrVariant,
		collect_fn : Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor)),
	}.{
		make : {
			is_wrapper : Bool,
			number : I32,
			name : Str,
			upper_name : Str,
			doc : Str,
			default_instance_fn : () -> t,
			variant_to_json : t, Bool -> InternalJson.JsonValue,
			decode_payload_json : InternalJson.JsonValue, Bool -> Try(t, Str),
			encode_variant : List(U8), t -> List(U8),
			decode_payload_bin : List(U8), U64, Bool -> Try((t, U64), Str),
			descriptor_fn : () -> InternalTypeDescriptor.FieldOrVariant,
			collect_fn : Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor)),
		} -> EnumVariantSpec(t)
		make = |spec| EnumVariantSpec.{
			is_wrapper: spec.is_wrapper,
			number: spec.number,
			name: spec.name,
			upper_name: spec.upper_name,
			doc: spec.doc,
			default_instance_fn: spec.default_instance_fn,
			variant_to_json: spec.variant_to_json,
			decode_payload_json: spec.decode_payload_json,
			encode_variant: spec.encode_variant,
			decode_payload_bin: spec.decode_payload_bin,
			descriptor_fn: spec.descriptor_fn,
			collect_fn: spec.collect_fn,
		}

		is_wrap : EnumVariantSpec(t) -> Bool
		is_wrap = |v| v.is_wrapper

		var_num : EnumVariantSpec(t) -> I32
		var_num = |v| v.number

		matches_name : EnumVariantSpec(t), Str -> Bool
		matches_name = |v, target|
			v.name == target or v.upper_name == target or Str.caseless_ascii_equals(v.name, target)

		def_inst : EnumVariantSpec(t) -> t
		def_inst = |v| (v.default_instance_fn)()

		to_jv : EnumVariantSpec(t), t, Bool -> InternalJson.JsonValue
		to_jv = |v, e, readable| (v.variant_to_json)(e, readable)

		dec_jv : EnumVariantSpec(t), InternalJson.JsonValue, Bool -> Try(t, Str)
		dec_jv = |v, jv, keep| (v.decode_payload_json)(jv, keep)

		enc_bin : EnumVariantSpec(t), List(U8), t -> List(U8)
		enc_bin = |v, buf, e| (v.encode_variant)(buf, e)

		dec_bin : EnumVariantSpec(t), List(U8), U64, Bool -> Try((t, U64), Str)
		dec_bin = |v, bytes, pos, keep| (v.decode_payload_bin)(bytes, pos, keep)

		desc : EnumVariantSpec(t) -> InternalTypeDescriptor.FieldOrVariant
		desc = |v| (v.descriptor_fn)()

		collect : EnumVariantSpec(t), Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor))
		collect = |v, vis, recs| (v.collect_fn)(vis, recs)
	}

	Serializer(a) :: {
		default_fn : () -> a,
		is_default_fn : a -> Bool,
		to_json_fn : a, Bool -> InternalJson.JsonValue,
		from_json_fn : InternalJson.JsonValue, Bool -> Try(a, Str),
		encode_fn : List(U8), a -> List(U8),
		decode_fn : List(U8), U64, Bool -> Try((a, U64), Str),
		type_sig_fn : () -> InternalTypeDescriptor.TypeSignature,
		collect_records_fn : Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor)),
	}.{
		to_dense_json : Serializer(a), a -> Str
		to_dense_json = |ser, val| InternalJson.format_compact((ser.to_json_fn)(val, False))

		to_readable_json : Serializer(a), a -> Str
		to_readable_json = |ser, val| InternalJson.format_pretty((ser.to_json_fn)(val, True))

		from_json : Serializer(a), Str -> Try(a, Str)
		from_json = |ser, code| from_json_with_options(ser, code, False)

		from_json_keep_unrecognized : Serializer(a), Str -> Try(a, Str)
		from_json_keep_unrecognized = |ser, code| from_json_with_options(ser, code, True)

		from_json_with_options : Serializer(a), Str, Bool -> Try(a, Str)
		from_json_with_options = |ser, code, keep|
			from_json_with_max_nesting_depth(ser, code, keep, -1)

		from_json_with_max_nesting_depth : Serializer(a), Str, Bool, I64 -> Try(a, Str)
		from_json_with_max_nesting_depth = |ser, code, keep, max_nesting_depth| {
			if max_nesting_depth >= 0 {
				InternalJson.expect_depth_within_limit(code, max_nesting_depth)?
			}
			jv = InternalJson.parse(code)?
			(ser.from_json_fn)(jv, keep)
		}

		to_bytes : Serializer(a), a -> List(U8)
		to_bytes = |ser, val| (ser.encode_fn)([0x73, 0x6B, 0x69, 0x72], val)

		from_bytes : Serializer(a), List(U8) -> Try(a, Str)
		from_bytes = |ser, bytes| from_bytes_with_options(ser, bytes, False)

		from_bytes_keep_unrecognized : Serializer(a), List(U8) -> Try(a, Str)
		from_bytes_keep_unrecognized = |ser, bytes| from_bytes_with_options(ser, bytes, True)

		from_bytes_with_options : Serializer(a), List(U8), Bool -> Try(a, Str)
		from_bytes_with_options = |ser, bytes, keep|
			from_bytes_with_max_nesting_depth(ser, bytes, keep, -1)

		from_bytes_with_max_nesting_depth : Serializer(a), List(U8), Bool, I64 -> Try(a, Str)
		from_bytes_with_max_nesting_depth = |ser, bytes, keep, max_nesting_depth| {
			has_header =
				List.len(bytes) >= 4
					and List.get(bytes, 0).ok_or(0) == 0x73
					and List.get(bytes, 1).ok_or(0) == 0x6B
					and List.get(bytes, 2).ok_or(0) == 0x69
					and List.get(bytes, 3).ok_or(0) == 0x72
			if has_header {
				if List.len(bytes) < 5 {
					return Err("truncated skir binary header")
				}
				if max_nesting_depth >= 0 {
					InternalBinary.expect_depth_within_limit(bytes, 4, max_nesting_depth)?
				}
				(val, end_pos) = (ser.decode_fn)(bytes, 4, keep)?
				if end_pos != List.len(bytes) {
					Err("trailing bytes after skir binary payload")
				} else {
					Ok(val)
				}
			} else {
				json_str = Str.from_utf8(bytes) ? |_| "invalid skir bytes: missing header and not valid UTF-8"
				from_json_with_max_nesting_depth(ser, json_str, keep, max_nesting_depth)
			}
		}

		type_descriptor : Serializer(a) -> TypeDescriptor
		type_descriptor = |ser| {
			s = (ser.type_sig_fn)()
			(_, recs) = (ser.collect_records_fn)(Set.empty(), [])
			type_descriptor_from_data({
				type_sig: s,
				records: recs,
			})
		}
	}

	make_serializer : {
		default_fn : () -> a,
		is_default_fn : a -> Bool,
		to_json_fn : a, Bool -> InternalJson.JsonValue,
		from_json_fn : InternalJson.JsonValue, Bool -> Try(a, Str),
		encode_fn : List(U8), a -> List(U8),
		decode_fn : List(U8), U64, Bool -> Try((a, U64), Str),
		type_sig_fn : () -> InternalTypeDescriptor.TypeSignature,
		collect_records_fn : Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor)),
	} -> Serializer(a)
	make_serializer = |spec| Serializer.{
		default_fn: spec.default_fn,
		is_default_fn: spec.is_default_fn,
		to_json_fn: spec.to_json_fn,
		from_json_fn: spec.from_json_fn,
		encode_fn: spec.encode_fn,
		decode_fn: spec.decode_fn,
		type_sig_fn: spec.type_sig_fn,
		collect_records_fn: spec.collect_records_fn,
	}

	serializer_default_val : Serializer(a) -> a
	serializer_default_val = |ser| (ser.default_fn)()

	serializer_is_default_val : Serializer(a), a -> Bool
	serializer_is_default_val = |ser, val| (ser.is_default_fn)(val)

	serializer_to_jv : Serializer(a), a, Bool -> InternalJson.JsonValue
	serializer_to_jv = |ser, val, readable| (ser.to_json_fn)(val, readable)

	serializer_from_jv : Serializer(a), InternalJson.JsonValue, Bool -> Try(a, Str)
	serializer_from_jv = |ser, jv, keep| (ser.from_json_fn)(jv, keep)

	serializer_enc_bin : Serializer(a), List(U8), a -> List(U8)
	serializer_enc_bin = |ser, buf, val| (ser.encode_fn)(buf, val)

	serializer_dec_bin : Serializer(a), List(U8), U64, Bool -> Try((a, U64), Str)
	serializer_dec_bin = |ser, bytes, pos, keep| (ser.decode_fn)(bytes, pos, keep)

	serializer_sig : Serializer(a) -> InternalTypeDescriptor.TypeSignature
	serializer_sig = |ser| (ser.type_sig_fn)()

	serializer_collect : Serializer(a), Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor))
	serializer_collect = |ser, v, r| (ser.collect_records_fn)(v, r)

	no_records : Set(Str), List(InternalTypeDescriptor.RecordDescriptor) -> (Set(Str), List(InternalTypeDescriptor.RecordDescriptor))
	no_records = |visited, recs| (visited, recs)

	bool_serializer : () -> Serializer(Bool)
	bool_serializer = || make_serializer({
		default_fn: || False,
		is_default_fn: |v| !v,
		to_json_fn: |v, readable|
			if readable {
				JBool(v)
			} else {
				JNumber(if (v) "1" else "0")
			},
		from_json_fn: |jv, _keep| match jv {
			JBool(b) => Ok(b)
			JNumber(ns) => {
				f = InternalBinary.parse_float64_str(ns)
				Ok(f != 0.0 and !F64.is_nan(f))
			}
			JString(s) => {
				if Str.is_empty(s) or s == "0" or s == "0.0" or s == "-0" or s == "-0.0" or s == "false" or s == "FALSE" {
					Ok(False)
				} else {
					Ok(True)
				}
			}
			JNull => Ok(False)
			_ => Err("expected bool in JSON")
		},
		encode_fn: |buf, v| List.append(buf, if (v) 1 else 0),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_bool(bytes, pos),
		type_sig_fn: || Primitive("bool"),
		collect_records_fn: no_records,
	})

	int32_serializer : () -> Serializer(I32)
	int32_serializer = || make_serializer({
		default_fn: || 0,
		is_default_fn: |v| v == 0,
		to_json_fn: |v, _readable| JNumber(I32.to_str(v)),
		from_json_fn: |jv, _keep| match jv {
			JNumber(ns) => Ok(InternalBinary.parse_int32_str(ns))
			JString(s) => Ok(InternalBinary.parse_int32_str(s))
			JBool(b) => Ok(if (b) 1 else 0)
			JNull => Ok(0)
			_ => Err("expected int32 in JSON")
		},
		encode_fn: |buf, v| InternalBinary.encode_int32(buf, v),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_int32(bytes, pos),
		type_sig_fn: || Primitive("int32"),
		collect_records_fn: no_records,
	})

	int64_serializer : () -> Serializer(I64)
	int64_serializer = || make_serializer({
		default_fn: || 0,
		is_default_fn: |v| v == 0,
		to_json_fn: |v, _readable|
			if v >= InternalBinary.min_safe_js_int and v <= InternalBinary.max_safe_js_int {
				JNumber(I64.to_str(v))
			} else {
				JString(I64.to_str(v))
			},
		from_json_fn: |jv, _keep| match jv {
			JNumber(ns) => Ok(InternalBinary.parse_int64_str(ns))
			JString(s) => Ok(InternalBinary.parse_int64_str(s))
			JBool(b) => Ok(if (b) 1 else 0)
			JNull => Ok(0)
			_ => Err("expected int64 in JSON")
		},
		encode_fn: |buf, v| InternalBinary.encode_int64(buf, v),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_int64(bytes, pos),
		type_sig_fn: || Primitive("int64"),
		collect_records_fn: no_records,
	})

	hash64_serializer : () -> Serializer(U64)
	hash64_serializer = || make_serializer({
		default_fn: || 0,
		is_default_fn: |v| v == 0,
		to_json_fn: |v, _readable|
			if v <= InternalBinary.max_safe_js_uint {
				JNumber(U64.to_str(v))
			} else {
				JString(U64.to_str(v))
			},
		from_json_fn: |jv, _keep| match jv {
			JNumber(ns) => Ok(InternalBinary.parse_uint64_str(ns))
			JString(s) => Ok(InternalBinary.parse_uint64_str(s))
			JBool(b) => Ok(if (b) 1 else 0)
			JNull => Ok(0)
			_ => Err("expected hash64 in JSON")
		},
		encode_fn: |buf, v| InternalBinary.encode_uint64(buf, v),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_uint64(bytes, pos),
		type_sig_fn: || Primitive("hash64"),
		collect_records_fn: no_records,
	})

	float32_serializer : () -> Serializer(F32)
	float32_serializer = || make_serializer({
		default_fn: || 0.0,
		is_default_fn: |v| v == 0.0,
		to_json_fn: |v, _readable| {
			if F32.is_nan(v) {
				JString("NaN")
			} else if F32.is_infinite(v) {
				JString(if (F32.is_negative(v)) "-Infinity" else "Infinity")
			} else if v == 0.0 {
				JNumber("0")
			} else {
				JNumber(F32.to_str(v))
			}
		},
		from_json_fn: |jv, _keep| match jv {
			JNumber(ns) => Ok(InternalBinary.parse_float32_str(ns))
			JString(s) => Ok(InternalBinary.parse_float32_str(s))
			JBool(b) => Ok(if (b) 1.0 else 0.0)
			JNull => Ok(0.0)
			_ => Err("expected float32 in JSON")
		},
		encode_fn: |buf, v| InternalBinary.encode_float32(buf, v),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_float32(bytes, pos),
		type_sig_fn: || Primitive("float32"),
		collect_records_fn: no_records,
	})

	float64_serializer : () -> Serializer(F64)
	float64_serializer = || make_serializer({
		default_fn: || 0.0,
		is_default_fn: |v| v == 0.0,
		to_json_fn: |v, _readable| {
			if F64.is_nan(v) {
				JString("NaN")
			} else if F64.is_infinite(v) {
				JString(if (F64.is_negative(v)) "-Infinity" else "Infinity")
			} else if v == 0.0 {
				JNumber("0")
			} else {
				JNumber(F64.to_str(v))
			}
		},
		from_json_fn: |jv, _keep| match jv {
			JNumber(ns) => Ok(InternalBinary.parse_float64_str(ns))
			JString(s) => Ok(InternalBinary.parse_float64_str(s))
			JBool(b) => Ok(if (b) 1.0 else 0.0)
			JNull => Ok(0.0)
			_ => Err("expected float64 in JSON")
		},
		encode_fn: |buf, v| InternalBinary.encode_float64(buf, v),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_float64(bytes, pos),
		type_sig_fn: || Primitive("float64"),
		collect_records_fn: no_records,
	})

	timestamp_serializer : () -> Serializer(Timestamp)
	timestamp_serializer = || make_serializer({
		default_fn: || Timestamp.epoch,
		is_default_fn: |ts| Timestamp.unix_millis(ts) == 0,
		to_json_fn: |ts, readable| {
			ms = InternalBinary.clamp_timestamp_millis(Timestamp.unix_millis(ts))
			if readable {
				JObject([
					("unix_millis", JNumber(I64.to_str(ms))),
					("formatted", JString(InternalBinary.millis_to_iso8601(ms))),
				])
			} else {
				JNumber(I64.to_str(ms))
			}
		},
		from_json_fn: |jv, _keep| match jv {
			JNumber(ns) => Ok(Timestamp.from_unix_millis(InternalBinary.parse_int64_str(ns)))
			JString(s) => Ok(Timestamp.from_unix_millis(InternalBinary.parse_int64_str(s)))
			JObject(entries) => {
				match InternalJson.find_field(entries, "unix_millis") {
					Ok(JNumber(ns)) => Ok(Timestamp.from_unix_millis(InternalBinary.parse_int64_str(ns)))
					Ok(JString(s)) => Ok(Timestamp.from_unix_millis(InternalBinary.parse_int64_str(s)))
					Ok(_) => Err("invalid unix_millis in timestamp object")
					Err(_) => Ok(Timestamp.epoch)
				}
			}
			JNull => Ok(Timestamp.epoch)
			_ => Err("expected timestamp in JSON")
		},
		encode_fn: |buf, ts| InternalBinary.encode_timestamp(buf, Timestamp.unix_millis(ts)),
		decode_fn: |bytes, pos, _keep| {
			(ms, p2) = InternalBinary.decode_int64(bytes, pos)?
			Ok((Timestamp.from_unix_millis(ms), p2))
		},
		type_sig_fn: || Primitive("timestamp"),
		collect_records_fn: no_records,
	})

	string_serializer : () -> Serializer(Str)
	string_serializer = || make_serializer({
		default_fn: || "",
		is_default_fn: |s| Str.is_empty(s),
		to_json_fn: |s, _readable| JString(s),
		from_json_fn: |jv, _keep| match jv {
			JString(s) => Ok(s)
			JNumber("0") => Ok("")
			JNull => Ok("")
			_ => Err("expected string in JSON")
		},
		encode_fn: |buf, s| InternalBinary.encode_string(buf, s),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_string(bytes, pos),
		type_sig_fn: || Primitive("string"),
		collect_records_fn: no_records,
	})

	bytes_serializer : () -> Serializer(List(U8))
	bytes_serializer = || make_serializer({
		default_fn: || [],
		is_default_fn: |bs| List.is_empty(bs),
		to_json_fn: |bs, readable| {
			if readable {
				JString("hex:${InternalJson.encode_hex(bs)}")
			} else {
				JString(InternalJson.encode_base64(bs))
			}
		},
		from_json_fn: |jv, _keep| match jv {
			JString(s) => {
				if Str.starts_with(s, "hex:") {
					InternalJson.decode_hex(Str.drop_prefix(s, "hex:"))
				} else {
					InternalJson.decode_base64(s)
				}
			}
			JNumber("0") => Ok([])
			JNull => Ok([])
			_ => Err("expected bytes string in JSON")
		},
		encode_fn: |buf, bs| InternalBinary.encode_bytes(buf, bs),
		decode_fn: |bytes, pos, _keep| InternalBinary.decode_bytes(bytes, pos),
		type_sig_fn: || Primitive("bytes"),
		collect_records_fn: no_records,
	})

	optional_serializer : Serializer(a) -> Serializer(Option(a))
	optional_serializer = |inner| make_serializer({
		default_fn: || None,
		is_default_fn: |opt| Option.is_none(opt),
		to_json_fn: |opt, readable| match opt {
			None => JNull
			Some(val) => serializer_to_jv(inner, val, readable)
		},
		from_json_fn: |jv, keep| match jv {
			JNull => Ok(None)
			_ => {
				val = serializer_from_jv(inner, jv, keep)?
				Ok(Some(val))
			}
		},
		encode_fn: |buf, opt| match opt {
			None => List.append(buf, 255)
			Some(val) => serializer_enc_bin(inner, buf, val)
		},
		decode_fn: |bytes, pos, keep| {
			wire = List.get(bytes, pos) ? |_| "unexpected EOF decoding optional"
			if wire == 255 {
				Ok((None, pos + 1))
			} else {
				(val, p2) = serializer_dec_bin(inner, bytes, pos, keep)?
				Ok((Some(val), p2))
			}
		},
		type_sig_fn: || Optional(Box.box(serializer_sig(inner))),
		collect_records_fn: |visited, recs| serializer_collect(inner, visited, recs),
	})

	keyed_array_serializer : Serializer(a), Str -> Serializer(List(a))
	keyed_array_serializer = |inner, key_extractor| make_serializer({
		default_fn: || [],
		is_default_fn: |items| List.is_empty(items),
		to_json_fn: |items, readable|
			JArray(List.map(items, |item| serializer_to_jv(inner, item, readable))),
		from_json_fn: |jv, keep| match jv {
			JArray(raw_items) => {
				var $out = List.with_capacity(List.len(raw_items))
				for raw_item in raw_items {
					decoded = serializer_from_jv(inner, raw_item, keep)?
					$out = List.append($out, decoded)
				}
				Ok($out)
			}
			JNumber("0") => Ok([])
			JNull => Ok([])
			_ => Err("expected JSON array")
		},
		encode_fn: |buf, items| {
			count = List.len(items)
			var $out =
				if count == 0 {
					return List.append(buf, 246)
				} else if count == 1 {
					List.append(buf, 247)
				} else if count == 2 {
					List.append(buf, 248)
				} else if count == 3 {
					List.append(buf, 249)
				} else {
					InternalBinary.encode_length(List.append(buf, 250), count)
				}
			for item in items {
				$out = serializer_enc_bin(inner, $out, item)
			}
			$out
		},
		decode_fn: |bytes, pos, keep| {
			(wire, next_pos) = InternalBinary.read_u8(bytes, pos)?
			if wire == 0 or wire == 246 {
				return Ok(([], next_pos))
			}
			(count, start_items_pos) =
				if wire >= 247 and wire <= 249 {
					(U8.to_u64(wire - 246), next_pos)
				} else if wire == 250 {
					InternalBinary.decode_non_neg_count(bytes, next_pos)?
				} else {
					return Err("expected array wire tag, got ${U8.to_str(wire)}")
				}
			var $out = List.with_capacity(count)
			var $cur = start_items_pos
			var $i = 0
			while $i < count {
				(elem, after_elem) = serializer_dec_bin(inner, bytes, $cur, keep)?
				$out = List.append($out, elem)
				$cur = after_elem
				$i = $i + 1
			}
			Ok(($out, $cur))
		},
		type_sig_fn: || Array({
			item: Box.box(serializer_sig(inner)),
			key_extractor,
		}),
		collect_records_fn: |visited, recs| serializer_collect(inner, visited, recs),
	})

	lazy_serializer : (() -> Serializer(a)) -> Serializer(a)
	lazy_serializer = |thunk| make_serializer({
		default_fn: || serializer_default_val(thunk()),
		is_default_fn: |val| serializer_is_default_val(thunk(), val),
		to_json_fn: |val, readable| serializer_to_jv(thunk(), val, readable),
		from_json_fn: |jv, keep| serializer_from_jv(thunk(), jv, keep),
		encode_fn: |buf, val| serializer_enc_bin(thunk(), buf, val),
		decode_fn: |bytes, pos, keep| serializer_dec_bin(thunk(), bytes, pos, keep),
		type_sig_fn: || serializer_sig(thunk()),
		collect_records_fn: |visited, recs| serializer_collect(thunk(), visited, recs),
	})

	recursive_serializer : (() -> Serializer(a)) -> Serializer(Recursive(a))
	recursive_serializer = |thunk| make_serializer({
		default_fn: || Recursive.default(),
		is_default_fn: |rec| recursive_is_default_with(rec, |v| serializer_is_default_val(thunk(), v)),
		to_json_fn: |rec, readable| {
			if recursive_is_default_with(rec, |_| False) {
				if (readable) JObject([]) else JArray([])
			} else {
				inner = thunk()
				val = Recursive.get(rec, || serializer_default_val(inner))
				serializer_to_jv(inner, val, readable)
			}
		},
		from_json_fn: |jv, keep| {
			inner = thunk()
			val = serializer_from_jv(inner, jv, keep)?
			if serializer_is_default_val(inner, val) {
				Ok(Recursive.default())
			} else {
				Ok(Recursive.wrap(val))
			}
		},
		encode_fn: |buf, rec| {
			if recursive_is_default_with(rec, |_| False) {
				List.append(buf, 246)
			} else {
				inner = thunk()
				val = Recursive.get(rec, || serializer_default_val(inner))
				serializer_enc_bin(inner, buf, val)
			}
		},
		decode_fn: |bytes, pos, keep| {
			inner = thunk()
			(val, p2) = serializer_dec_bin(inner, bytes, pos, keep)?
			if serializer_is_default_val(inner, val) {
				Ok((Recursive.default(), p2))
			} else {
				Ok((Recursive.wrap(val), p2))
			}
		},
		type_sig_fn: || serializer_sig(thunk()),
		collect_records_fn: |visited, recs| serializer_collect(thunk(), visited, recs),
	})

	struct_field : Str, I32, Serializer(v), Str, (t -> v), (t, v -> t) -> StructFieldSpec(t)
	struct_field = |name, number, field_ser, doc, getter, setter| StructFieldSpec.make({
		name,
		number,
		doc,
		is_field_default: |s| serializer_is_default_val(field_ser, getter(s)),
		field_to_json: |s, readable| serializer_to_jv(field_ser, getter(s), readable),
		decode_field_json: |s, jv, keep| {
			v = serializer_from_jv(field_ser, jv, keep)?
			Ok(setter(s, v))
		},
		encode_field: |buf, s| serializer_enc_bin(field_ser, buf, getter(s)),
		decode_field_bin: |s, bytes, pos, keep| {
			(v, p2) = serializer_dec_bin(field_ser, bytes, pos, keep)?
			Ok((setter(s, v), p2))
		},
		type_sig_fn: || serializer_sig(field_ser),
		collect_fn: |vis, recs| serializer_collect(field_ser, vis, recs),
	})

	find_struct_field_by_slot : List(StructFieldSpec(t)), U64 -> Option(StructFieldSpec(t))
	find_struct_field_by_slot = |fields, slot_u64| {
		for f in fields {
			num = StructFieldSpec.field_number(f)
			if num >= 0 and I32.to_u64_wrap(num) == slot_u64 {
				return Some(f)
			}
		}
		None
	}

	find_struct_field_by_name : List(StructFieldSpec(t)), Str -> Option(StructFieldSpec(t))
	find_struct_field_by_name = |fields, target_name| {
		for f in fields {
			if StructFieldSpec.field_name(f) == target_name {
				return Some(f)
			}
		}
		None
	}

	struct_serializer : {
		record_id : Str,
		doc : Str,
		default_value : t,
		get_unrecognized : t -> Unrecognized,
		set_unrecognized : t, Unrecognized -> t,
		removed_numbers : List(I32),
		fields : List(StructFieldSpec(t)),
	} -> Serializer(t)
	struct_serializer = |cfg| {
		var $max_field_slot = -1.I32
		for f in cfg.fields {
			num = StructFieldSpec.field_number(f)
			if num > $max_field_slot {
				$max_field_slot = num
			}
		}
		var $max_incl_removed = $max_field_slot
		for rem in cfg.removed_numbers {
			if rem > $max_incl_removed {
				$max_incl_removed = rem
			}
		}
		num_slots_incl_removed : U64
		num_slots_incl_removed =
			if $max_incl_removed < 0 {
				0
			} else {
				I32.to_u64_wrap($max_incl_removed) + 1
			}

		make_serializer({
			default_fn: || cfg.default_value,
			is_default_fn: |s| {
				if Unrecognized.is_present((cfg.get_unrecognized)(s)) {
					return False
				}
				for f in cfg.fields {
					if !StructFieldSpec.check_default(f, s) {
						return False
					}
				}
				True
			},
			to_json_fn: |s, readable| {
				if readable {
					var $obj_entries = List.with_capacity(List.len(cfg.fields))
					for f in cfg.fields {
						if !StructFieldSpec.check_default(f, s) {
							$obj_entries = List.append($obj_entries, (StructFieldSpec.field_name(f), StructFieldSpec.to_jv(f, s, True)))
						}
					}
					JObject($obj_entries)
				} else {
					unrec = (cfg.get_unrecognized)(s)
					match Unrecognized.as_dense_struct(unrec) {
						Some(unrec_data) => {
							if unrec_data.total_slots > num_slots_incl_removed {
								var $arr = List.with_capacity(unrec_data.total_slots)
								var $slot = 0
								while $slot < num_slots_incl_removed {
									match find_struct_field_by_slot(cfg.fields, $slot) {
										Some(f) => {
											$arr = List.append($arr, StructFieldSpec.to_jv(f, s, False))
										}
										None => {
											$arr = List.append($arr, JNumber("0"))
										}
									}
									$slot = $slot + 1
								}
								return JArray(List.concat($arr, unrec_data.tail))
							}
						}
						None => {}
					}

					var $max_active = -1.I32
					for f in cfg.fields {
						num = StructFieldSpec.field_number(f)
						if !StructFieldSpec.check_default(f, s) and num > $max_active {
							$max_active = num
						}
					}
					if $max_active < 0 {
						JArray([])
					} else {
						active_count = I32.to_u64_wrap($max_active) + 1
						var $arr = List.with_capacity(active_count)
						var $slot = 0
						while $slot < active_count {
							match find_struct_field_by_slot(cfg.fields, $slot) {
								Some(f) => {
									$arr = List.append($arr, StructFieldSpec.to_jv(f, s, False))
								}
								None => {
									$arr = List.append($arr, JNumber("0"))
								}
							}
							$slot = $slot + 1
						}
						JArray($arr)
					}
				}
			},
			from_json_fn: |jv, keep| match jv {
				JArray(items) => {
					total_len = List.len(items)
					var $acc = cfg.default_value
					for f in cfg.fields {
						num = StructFieldSpec.field_number(f)
						if num >= 0 {
							slot_idx = I32.to_u64_wrap(num)
							if slot_idx < total_len {
								match List.get(items, slot_idx) {
									Ok(item_jv) => {
										$acc = StructFieldSpec.from_jv(f, $acc, item_jv, keep)?
									}
									Err(_) => {}
								}
							}
						}
					}
					if keep and total_len > num_slots_incl_removed {
						tail = List.sublist(
							items,
							{
								start: num_slots_incl_removed,
								len: total_len - num_slots_incl_removed,
							},
						)
						$acc = (cfg.set_unrecognized)(
							$acc,
							Unrecognized.from_dense_struct(total_len, tail),
						)
					}
					Ok($acc)
				}
				JObject(entries) => {
					var $acc = cfg.default_value
					for (k, val_jv) in entries {
						match find_struct_field_by_name(cfg.fields, k) {
							Some(f) => {
								$acc = StructFieldSpec.from_jv(f, $acc, val_jv, keep)?
							}
							None => {}
						}
					}
					Ok($acc)
				}
				JNumber("0") => Ok(cfg.default_value)
				JNull => Ok(cfg.default_value)
				_ => Err("expected JSON array or object for struct ${cfg.record_id}")
			},
			encode_fn: |buf, s| {
				unrec = (cfg.get_unrecognized)(s)
				match Unrecognized.as_binary_struct(unrec) {
					Some(unrec_bin) => {
						if unrec_bin.total_slots > num_slots_incl_removed {
							total = unrec_bin.total_slots
							var $out =
								if total == 1 {
									List.append(buf, 247)
								} else if total == 2 {
									List.append(buf, 248)
								} else if total == 3 {
									List.append(buf, 249)
								} else {
									InternalBinary.encode_length(List.append(buf, 250), total)
								}
							var $slot = 0
							while $slot < num_slots_incl_removed {
								match find_struct_field_by_slot(cfg.fields, $slot) {
									Some(f) => {
										$out = StructFieldSpec.enc_bin(f, $out, s)
									}
									None => {
										$out = List.append($out, 0)
									}
								}
								$slot = $slot + 1
							}
							return List.concat($out, unrec_bin.tail)
						}
					}
					None => {}
				}

				var $max_active = -1.I32
				for f in cfg.fields {
					num = StructFieldSpec.field_number(f)
					if !StructFieldSpec.check_default(f, s) and num > $max_active {
						$max_active = num
					}
				}
				if $max_active < 0 {
					List.append(buf, 246)
				} else {
					active_count = I32.to_u64_wrap($max_active) + 1
					var $out =
						if active_count == 1 {
							List.append(buf, 247)
						} else if active_count == 2 {
							List.append(buf, 248)
						} else if active_count == 3 {
							List.append(buf, 249)
						} else {
							InternalBinary.encode_length(List.append(buf, 250), active_count)
						}
					var $slot = 0
					while $slot < active_count {
						match find_struct_field_by_slot(cfg.fields, $slot) {
							Some(f) => {
								$out = StructFieldSpec.enc_bin(f, $out, s)
							}
							None => {
								$out = List.append($out, 0)
							}
						}
						$slot = $slot + 1
					}
					$out
				}
			},
			decode_fn: |bytes, pos, keep| {
				(wire, next_pos) = InternalBinary.read_u8(bytes, pos)?
				if wire == 0 or wire == 246 {
					return Ok((cfg.default_value, next_pos))
				}
				(slot_count, start_slots_pos) =
					if wire >= 247 and wire <= 249 {
						(U8.to_u64(wire - 246), next_pos)
					} else if wire == 250 {
						InternalBinary.decode_non_neg_count(bytes, next_pos)?
					} else {
						return Err("expected struct wire tag, got ${U8.to_str(wire)}")
					}

				var $acc = cfg.default_value
				var $cur = start_slots_pos
				var $slot = 0
				known_limit = U64.min(slot_count, num_slots_incl_removed)
				while $slot < known_limit {
					match find_struct_field_by_slot(cfg.fields, $slot) {
						Some(f) => {
							(updated, after_f) = StructFieldSpec.dec_bin(f, $acc, bytes, $cur, keep)?
							$acc = updated
							$cur = after_f
						}
						None => {
							$cur = InternalBinary.skip_value(bytes, $cur)?
						}
					}
					$slot = $slot + 1
				}

				if slot_count > num_slots_incl_removed {
					tail_start = $cur
					while $slot < slot_count {
						$cur = InternalBinary.skip_value(bytes, $cur)?
						$slot = $slot + 1
					}
					if keep {
						tail_bytes = List.sublist(
							bytes,
							{
								start: tail_start,
								len: $cur - tail_start,
							},
						)
						$acc = (cfg.set_unrecognized)(
							$acc,
							Unrecognized.from_binary_struct(slot_count, tail_bytes),
						)
					}
				}
				Ok(($acc, $cur))
			},
			type_sig_fn: || Record(cfg.record_id),
			collect_records_fn: |visited, recs| {
				if Set.contains(visited, cfg.record_id) {
					return (visited, recs)
				}
				next_visited = Set.insert(visited, cfg.record_id)
				field_descriptors = List.map(
					cfg.fields,
					|f| StructField({
						name: StructFieldSpec.field_name(f),
						number: StructFieldSpec.field_number(f),
						field_type: StructFieldSpec.sig(f),
						doc: StructFieldSpec.field_doc(f),
					}),
				)
				self_rec : InternalTypeDescriptor.RecordDescriptor
				self_rec = {
					is_enum: False,
					id: cfg.record_id,
					doc: cfg.doc,
					entries: field_descriptors,
					removed_numbers: cfg.removed_numbers,
				}
				var $v = next_visited
				var $r = List.append(recs, self_rec)
				for f in cfg.fields {
					(v2, r2) = StructFieldSpec.collect(f, $v, $r)
					$v = v2
					$r = r2
				}
				($v, $r)
			},
		})
	}

	const_variant : I32, Str, Str, t -> EnumVariantSpec(t)
	const_variant = |number, name, doc, instance| EnumVariantSpec.make({
		is_wrapper: False,
		number,
		name,
		upper_name: Str.with_ascii_uppercased(name),
		doc,
		default_instance_fn: || instance,
		variant_to_json: |_e, readable|
			if (readable) JString(name) else JNumber(I32.to_str(number)),
		decode_payload_json: |_jv, _keep| Ok(instance),
		encode_variant: |buf, _e| InternalBinary.encode_int32(buf, number),
		decode_payload_bin: |bytes, pos, _keep| {
			p2 = InternalBinary.skip_value(bytes, pos)?
			Ok((instance, p2))
		},
		descriptor_fn: || ConstantVariant({ name, number, doc }),
		collect_fn: no_records,
	})

	wrapper_variant : I32, Str, Serializer(v), Str, (v -> t), (t -> Option(v)) -> EnumVariantSpec(t)
	wrapper_variant = |number, name, payload_ser, doc, wrap_fn, extract_fn| EnumVariantSpec.make({
		is_wrapper: True,
		number,
		name,
		upper_name: Str.with_ascii_uppercased(name),
		doc,
		default_instance_fn: || wrap_fn(serializer_default_val(payload_ser)),
		variant_to_json: |e, readable| {
			payload = match extract_fn(e) {
				Some(val) => val
				None => serializer_default_val(payload_ser)
			}
			if readable {
				JObject([
					("kind", JString(name)),
					("value", serializer_to_jv(payload_ser, payload, True)),
				])
			} else {
				JArray([
					JNumber(I32.to_str(number)),
					serializer_to_jv(payload_ser, payload, False),
				])
			}
		},
		decode_payload_json: |jv, keep| {
			val = serializer_from_jv(payload_ser, jv, keep)?
			Ok(wrap_fn(val))
		},
		encode_variant: |buf, e| {
			payload = match extract_fn(e) {
				Some(val) => val
				None => serializer_default_val(payload_ser)
			}
			prefix =
				if number >= 1 and number <= 4 {
					List.append(buf, U8.plus_wrap(250, I32.to_u8_wrap(number)))
				} else {
					InternalBinary.encode_int32(List.append(buf, 248), number)
				}
			serializer_enc_bin(payload_ser, prefix, payload)
		},
		decode_payload_bin: |bytes, pos, keep| {
			(val, p2) = serializer_dec_bin(payload_ser, bytes, pos, keep)?
			Ok((wrap_fn(val), p2))
		},
		descriptor_fn: || WrapperVariant({
			name,
			number,
			payload_type: serializer_sig(payload_ser),
			doc,
		}),
		collect_fn: |vis, recs| serializer_collect(payload_ser, vis, recs),
	})

	find_enum_variant_by_num : List(EnumVariantSpec(t)), I32 -> Option(EnumVariantSpec(t))
	find_enum_variant_by_num = |variants, num| {
		for v in variants {
			if EnumVariantSpec.var_num(v) == num {
				return Some(v)
			}
		}
		None
	}

	find_enum_variant_by_name : List(EnumVariantSpec(t)), Str -> Option(EnumVariantSpec(t))
	find_enum_variant_by_name = |variants, target| {
		for v in variants {
			if EnumVariantSpec.matches_name(v, target) {
				return Some(v)
			}
		}
		None
	}

	is_removed_num : List(I32), I32 -> Bool
	is_removed_num = |removed, num| {
		for r in removed {
			if r == num {
				return True
			}
		}
		False
	}

	enum_serializer : {
		record_id : Str,
		doc : Str,
		unknown_default : t,
		wrap_unknown : Unrecognized -> t,
		inspect_enum : t -> EnumInspection,
		removed_numbers : List(I32),
		variants : List(EnumVariantSpec(t)),
	} -> Serializer(t)
	enum_serializer = |cfg| make_serializer({
		default_fn: || cfg.unknown_default,
		is_default_fn: |e| match (cfg.inspect_enum)(e) {
			UnknownVariant(u) => !Unrecognized.is_present(u)
			KnownVariant(_) => False
		},
		to_json_fn: |e, readable| match (cfg.inspect_enum)(e) {
			UnknownVariant(u) => {
				if readable {
					JString("unknown")
				} else {
					match Unrecognized.as_dense_enum(u) {
						Some(raw_jv) => raw_jv
						None => JNumber("0")
					}
				}
			}
			KnownVariant(num) => match find_enum_variant_by_num(cfg.variants, num) {
				Some(v) => EnumVariantSpec.to_jv(v, e, readable)
				None => if (readable) JString("unknown") else JNumber("0")
			}
		},
		from_json_fn: |jv, keep| match jv {
			JNull => Ok(cfg.unknown_default)
			JNumber(ns) => {
				num = InternalBinary.parse_int32_str(ns)
				if num == 0 or is_removed_num(cfg.removed_numbers, num) {
					Ok(cfg.unknown_default)
				} else {
					match find_enum_variant_by_num(cfg.variants, num) {
						Some(v) => Ok(EnumVariantSpec.def_inst(v))
						None =>
							if keep {
								Ok((cfg.wrap_unknown)(Unrecognized.from_dense_enum(jv)))
							} else {
								Ok(cfg.unknown_default)
							}
					}
				}
			}
			JString(s) => {
				if s == "unknown" or s == "UNKNOWN" or s == "0" or Str.is_empty(s) {
					Ok(cfg.unknown_default)
				} else {
					match find_enum_variant_by_name(cfg.variants, s) {
						Some(v) => Ok(EnumVariantSpec.def_inst(v))
						None => {
							match I32.from_str(s) {
								Ok(num) => {
									if num == 0 or is_removed_num(cfg.removed_numbers, num) {
										Ok(cfg.unknown_default)
									} else {
										match find_enum_variant_by_num(cfg.variants, num) {
											Some(v2) => Ok(EnumVariantSpec.def_inst(v2))
											None => Ok(cfg.unknown_default)
										}
									}
								}
								Err(_) => Ok(cfg.unknown_default)
							}
						}
					}
				}
			}
			JArray(items) => {
				if List.is_empty(items) {
					return Ok(cfg.unknown_default)
				}
				first_jv = List.get(items, 0) ? |_| "empty enum array"
				num = match first_jv {
					JNumber(ns) => InternalBinary.parse_int32_str(ns)
					JString(s) => InternalBinary.parse_int32_str(s)
					_ => {
						return Err("invalid enum variant tag in array")
					}
				}
				if num == 0 or is_removed_num(cfg.removed_numbers, num) {
					return Ok(cfg.unknown_default)
				}
				match find_enum_variant_by_num(cfg.variants, num) {
					Some(v) => {
						if !EnumVariantSpec.is_wrap(v) {
							Ok(EnumVariantSpec.def_inst(v))
						} else if List.len(items) >= 2 {
							payload_jv = List.get(items, 1) ? |_| "missing enum payload"
							EnumVariantSpec.dec_jv(v, payload_jv, keep)
						} else {
							Ok(EnumVariantSpec.def_inst(v))
						}
					}
					None =>
						if keep {
							Ok((cfg.wrap_unknown)(Unrecognized.from_dense_enum(jv)))
						} else {
							Ok(cfg.unknown_default)
						}
				}
			}
			JObject(entries) => {
				kind_str = match InternalJson.find_field(entries, "kind") {
					Ok(JString(ks)) => ks
					Ok(_) => {
						return Err("enum object kind must be string")
					}
					Err(_) => {
						return Ok(cfg.unknown_default)
					}
				}
				if kind_str == "unknown" or kind_str == "UNKNOWN" {
					return Ok(cfg.unknown_default)
				}
				match find_enum_variant_by_name(cfg.variants, kind_str) {
					Some(v) => {
						if !EnumVariantSpec.is_wrap(v) {
							Ok(EnumVariantSpec.def_inst(v))
						} else {
							match InternalJson.find_field(entries, "value") {
								Ok(payload_jv) => EnumVariantSpec.dec_jv(v, payload_jv, keep)
								Err(_) => Ok(EnumVariantSpec.def_inst(v))
							}
						}
					}
					None => Ok(cfg.unknown_default)
				}
			}
			_ => Err("expected enum value in JSON")
		},
		encode_fn: |buf, e| match (cfg.inspect_enum)(e) {
			UnknownVariant(u) => match Unrecognized.as_binary_enum(u) {
				Some(raw_bytes) => List.concat(buf, raw_bytes)
				None => List.append(buf, 0)
			}
			KnownVariant(num) => match find_enum_variant_by_num(cfg.variants, num) {
				Some(v) => EnumVariantSpec.enc_bin(v, buf, e)
				None => List.append(buf, 0)
			}
		},
		decode_fn: |bytes, pos, keep| {
			start_pos = pos
			(wire, next_pos) = InternalBinary.read_u8(bytes, pos)?
			if wire <= 241 {
				(num, after_num) = InternalBinary.decode_int32(bytes, pos)?
				if num == 0 or is_removed_num(cfg.removed_numbers, num) {
					Ok((cfg.unknown_default, after_num))
				} else {
					match find_enum_variant_by_num(cfg.variants, num) {
						Some(v) => Ok((EnumVariantSpec.def_inst(v), after_num))
						None =>
							if keep {
								raw = List.sublist(bytes, { start: start_pos, len: after_num - start_pos })
								Ok(((cfg.wrap_unknown)(Unrecognized.from_binary_enum(raw)), after_num))
							} else {
								Ok((cfg.unknown_default, after_num))
							}
					}
				}
			} else if (wire >= 251 and wire <= 254) or wire == 248 {
				(num, payload_pos) =
					if wire >= 251 and wire <= 254 {
						(U8.to_i32(wire - 250), next_pos)
					} else {
						InternalBinary.decode_int32(bytes, next_pos)?
					}
				if num == 0 or is_removed_num(cfg.removed_numbers, num) {
					after_skip = InternalBinary.skip_value(bytes, payload_pos)?
					Ok((cfg.unknown_default, after_skip))
				} else {
					match find_enum_variant_by_num(cfg.variants, num) {
						Some(v) => EnumVariantSpec.dec_bin(v, bytes, payload_pos, keep)
						None => {
							after_skip = InternalBinary.skip_value(bytes, payload_pos)?
							if keep {
								raw = List.sublist(bytes, { start: start_pos, len: after_skip - start_pos })
								Ok(((cfg.wrap_unknown)(Unrecognized.from_binary_enum(raw)), after_skip))
							} else {
								Ok((cfg.unknown_default, after_skip))
							}
						}
					}
				}
			} else {
				Err("expected enum wire tag, got ${U8.to_str(wire)}")
			}
		},
		type_sig_fn: || Record(cfg.record_id),
		collect_records_fn: |visited, recs| {
			if Set.contains(visited, cfg.record_id) {
				return (visited, recs)
			}
			next_visited = Set.insert(visited, cfg.record_id)
			variant_descriptors = List.map(cfg.variants, |v| EnumVariantSpec.desc(v))
			self_rec : InternalTypeDescriptor.RecordDescriptor
			self_rec = {
				is_enum: True,
				id: cfg.record_id,
				doc: cfg.doc,
				entries: variant_descriptors,
				removed_numbers: cfg.removed_numbers,
			}
			var $v = next_visited
			var $r = List.append(recs, self_rec)
			for v in cfg.variants {
				(v2, r2) = EnumVariantSpec.collect(v, $v, $r)
				$v = v2
				$r = r2
			}
			($v, $r)
		},
	})
}
