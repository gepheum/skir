import InternalJson
import InternalRpc
import InternalSerializer

## Internal runtime helpers called by `skir-roc-gen` generated code and companion
## `skir-roc-rpc` package. Do not depend on this module directly in application
## code; use `Skir` instead.
SkirInternal :: [].{
	Unrecognized : InternalSerializer.Unrecognized
	StructFieldSpec(t) : InternalSerializer.StructFieldSpec(t)
	EnumInspection : InternalSerializer.EnumInspection
	EnumVariantSpec(t) : InternalSerializer.EnumVariantSpec(t)
	JsonValue : InternalJson.JsonValue

	json_parse : Str -> Try(JsonValue, Str)
	json_parse = InternalJson.parse

	json_expect_depth_within_limit : Str, I64 -> Try({}, Str)
	json_expect_depth_within_limit = InternalJson.expect_depth_within_limit

	json_format_compact : JsonValue -> Str
	json_format_compact = InternalJson.format_compact

	json_format_pretty : JsonValue -> Str
	json_format_pretty = InternalJson.format_pretty

	json_find_field : List((Str, JsonValue)), Str -> Try(JsonValue, [NotFound])
	json_find_field = InternalJson.find_field

	type_descriptor_to_json_value : InternalSerializer.TypeDescriptor -> JsonValue
	type_descriptor_to_json_value = InternalSerializer.type_descriptor_to_json_value

	serializer_from_jv : InternalSerializer.Serializer(a), JsonValue, Bool -> Try(a, Str)
	serializer_from_jv = InternalSerializer.serializer_from_jv

	to_ascii_lower : Str -> Str
	to_ascii_lower = InternalRpc.to_ascii_lower

	percent_encode_uri_component : Str -> Str
	percent_encode_uri_component = InternalRpc.percent_encode_uri_component

	percent_decode : Str -> Str
	percent_decode = InternalRpc.percent_decode

	unrecognized_empty : Unrecognized
	unrecognized_empty = InternalSerializer.Unrecognized.empty

	float32_eq : F32, F32 -> Bool
	float32_eq = |a, b| (a == b) or (F32.is_nan(a) and F32.is_nan(b))

	float64_eq : F64, F64 -> Bool
	float64_eq = |a, b| (a == b) or (F64.is_nan(a) and F64.is_nan(b))

	recursive_eq : InternalSerializer.Recursive(a), InternalSerializer.Recursive(a), (() -> a) -> Bool
		where [a.is_eq : a, a -> Bool]
	recursive_eq = |left, right, default_thunk|
		InternalSerializer.recursive_eq_with_default(left, right, default_thunk)

	recursive_hash : InternalSerializer.Recursive(a), Hasher, (() -> a) -> Hasher
		where [
			a.is_eq : a, a -> Bool,
			a.to_hash : a, Hasher -> Hasher,
		]
	recursive_hash = |rec, hasher, default_thunk|
		InternalSerializer.recursive_hash_with_default(rec, hasher, default_thunk)

	keyed_array_serializer : InternalSerializer.Serializer(a), Str -> InternalSerializer.Serializer(List(a))
	keyed_array_serializer = InternalSerializer.keyed_array_serializer

	lazy_serializer : (() -> InternalSerializer.Serializer(a)) -> InternalSerializer.Serializer(a)
	lazy_serializer = InternalSerializer.lazy_serializer

	recursive_serializer : (() -> InternalSerializer.Serializer(a)) -> InternalSerializer.Serializer(InternalSerializer.Recursive(a))
	recursive_serializer = InternalSerializer.recursive_serializer

	struct_field : Str, I32, InternalSerializer.Serializer(v), Str, (t -> v), (t, v -> t) -> StructFieldSpec(t)
	struct_field = InternalSerializer.struct_field

	struct_serializer : {
		record_id : Str,
		doc : Str,
		default_value : t,
		get_unrecognized : t -> Unrecognized,
		set_unrecognized : t, Unrecognized -> t,
		removed_numbers : List(I32),
		fields : List(StructFieldSpec(t)),
	} -> InternalSerializer.Serializer(t)
	struct_serializer = InternalSerializer.struct_serializer

	const_variant : I32, Str, Str, t -> EnumVariantSpec(t)
	const_variant = InternalSerializer.const_variant

	wrapper_variant : I32, Str, InternalSerializer.Serializer(v), Str, (v -> t), (t -> InternalSerializer.Option(v)) -> EnumVariantSpec(t)
	wrapper_variant = InternalSerializer.wrapper_variant

	enum_serializer : {
		record_id : Str,
		doc : Str,
		unknown_default : t,
		wrap_unknown : Unrecognized -> t,
		inspect_enum : t -> EnumInspection,
		removed_numbers : List(I32),
		variants : List(EnumVariantSpec(t)),
	} -> InternalSerializer.Serializer(t)
	enum_serializer = InternalSerializer.enum_serializer
}

# =============================================================================
# Unit Tests for SkirInternal Codegen Helpers
# =============================================================================

# 1. Struct serializer with unrecognized field preservation, removed slots, TypeDescriptor
expect {
	TestPoint : { x : I32, unrec : SkirInternal.Unrecognized }
	pt_default : TestPoint
	pt_default = { x: 0, unrec: SkirInternal.unrecognized_empty }
	pt_ser = SkirInternal.struct_serializer({
		record_id: "test.skir:Point",
		doc: "A test point",
		default_value: pt_default,
		get_unrecognized: |p| p.unrec,
		set_unrecognized: |p, u| { ..p, unrec: u },
		removed_numbers: [1],
		fields: [
			SkirInternal.struct_field("x", 0, InternalSerializer.int32_serializer(), "", |p| p.x, |p, v| { ..p, x: v }),
		],
	})

	kept = InternalSerializer.Serializer.from_json_with_options(pt_ser, "[10,99,42]", True)
	dropped = InternalSerializer.Serializer.from_json_with_options(pt_ser, "[10,99,42]", False)
	removed_only = InternalSerializer.Serializer.from_json_with_options(pt_ser, "[10,99]", True)
	td = InternalSerializer.Serializer.type_descriptor(pt_ser)
	td_roundtrip = InternalSerializer.TypeDescriptor.parse_from_json_code(InternalSerializer.TypeDescriptor.as_json_code(td))

	match (kept, dropped, removed_only, td_roundtrip) {
		(Ok(kp), Ok(dp), Ok(rp), Ok(td2)) =>
			InternalSerializer.Serializer.to_dense_json(pt_ser, kp) == "[10,0,42]"
				and InternalSerializer.Serializer.to_dense_json(pt_ser, dp) == "[10]"
				and InternalSerializer.Serializer.to_dense_json(pt_ser, rp) == "[10]"
				and td == td2
		_ => False
	}
}

# 2. Enum schema evolution, optional payload null, removed variants, and unrecognized preservation
expect {
	TestEnum : [Unknown(SkirInternal.Unrecognized), Free, OptNum(InternalSerializer.Option(I32))]
	enum_ser : InternalSerializer.Serializer(TestEnum)
	enum_ser = SkirInternal.enum_serializer({
		record_id: "test.skir:TestEnum",
		doc: "",
		unknown_default: Unknown(SkirInternal.unrecognized_empty),
		wrap_unknown: |u| Unknown(u),
		inspect_enum: |e| match e {
			Unknown(u) => UnknownVariant(u)
			Free => KnownVariant(1)
			OptNum(_) => KnownVariant(2)
		},
		removed_numbers: [3],
		variants: [
			SkirInternal.const_variant(1, "free", "", Free),
			SkirInternal.wrapper_variant(
				2,
				"opt_num",
				InternalSerializer.optional_serializer(InternalSerializer.int32_serializer()),
				"",
				|v| OptNum(v),
				|e| match e {
					OptNum(v) => Some(v)
					_ => None
				},
			),
		],
	})

	ev_const_to_wrap = InternalSerializer.Serializer.from_json(enum_ser, "2")
	ev_null_payload = InternalSerializer.Serializer.from_json(enum_ser, "{\"kind\": \"opt_num\", \"value\": null}")
	ev_wrap_to_const = InternalSerializer.Serializer.from_json(enum_ser, "[1, \"ignored\"]")
	ev_removed = InternalSerializer.Serializer.from_json_with_options(enum_ser, "[3, 99]", True)
	ev_future = InternalSerializer.Serializer.from_json_with_options(enum_ser, "[9, 99]", True)

	match (ev_const_to_wrap, ev_null_payload, ev_wrap_to_const, ev_removed, ev_future) {
		(Ok(OptNum(None)), Ok(OptNum(None)), Ok(Free), Ok(Unknown(_)), Ok(fut)) =>
			InternalSerializer.Serializer.to_dense_json(enum_ser, fut) == "[9,99]"
				and InternalSerializer.Serializer.to_readable_json(enum_ser, fut) == "\"unknown\""
		_ => False
	}
}

# 3. Float NaN equality & Recursive equality
expect {
	r_def : InternalSerializer.Recursive(I32)
	r_def = InternalSerializer.Recursive.default()
	r_zero = InternalSerializer.Recursive.wrap(0.I32)
	r_five = InternalSerializer.Recursive.wrap(5.I32)

	SkirInternal.float32_eq(F32.nan, F32.nan)
		and SkirInternal.float64_eq(F64.nan, F64.nan)
		and SkirInternal.recursive_eq(r_def, r_zero, || 0)
		and !SkirInternal.recursive_eq(r_def, r_five, || 0)
}
