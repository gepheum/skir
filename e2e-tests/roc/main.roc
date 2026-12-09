app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "../../client-libraries/roc/main.roc",
}

import ./GoldensTest
import ./skirout/ConstantsSkir
import ./skirout/EnumsSkir
import ./skirout/FullNameSkir
import ./skirout/MethodsSkir
import ./skirout/QuestCollectionSkir
import ./skirout/SchemaChangeSkir
import ./skirout/StructsSkir
import ./skirout/UserSkir
import ./skirout/external/gepheum/skir_fantasy_game_example/FantasyGameSkir
import ./skirout/external/gepheum/skir_fantasy_game_example/items/LootSkir
import ./skirout/vehicles/CarSkir
import skir.Skir

main! = |_args| Ok({})

# 1. Golden test suite (@gepheum/skir-golden-tests — all 113 tests, 0 skips)
expect {
	match GoldensTest.run_all() {
		Ok(count) => count >= 113
		Err(msg) => crash msg
	}
}

# 2. Structs: mandatory all-fields construction, partial, record update, Dict hashing, JSON/binary
expect {
	full = FullNameSkir.FullName.new({
		first_name: "Tyler",
		last_name: "Fibonacci",
	})
	part = FullNameSkir.FullName.partial({
		first_name: "Tyler",
	})
	updated : FullNameSkir.FullName
	updated = { ..part, last_name: "Fibonacci" }

	dict = Dict.single(full, 99.I32)

	full.first_name == "Tyler"
		and full.last_name == "Fibonacci"
		and part.last_name == ""
		and updated == full
		and Dict.get(dict, updated) == Ok(99)
		and FullNameSkir.FullName.serializer().to_dense_json(full) == "[\"Tyler\",\"Fibonacci\"]"
		and FullNameSkir.FullName.serializer().to_dense_json(part) == "[\"Tyler\"]"
		and FullNameSkir.FullName.serializer().from_bytes(FullNameSkir.FullName.serializer().to_bytes(full)) == Ok(full)
}

# 3. Hard-recursive mutually recursive structs (RecA <-> RecB) + equality/hashing without stack overflow
expect {
	rec_b = StructsSkir.RecB.partial({
		a: Skir.Recursive.wrap(StructsSkir.RecA.default),
		a_list: Some([None, Some(StructsSkir.RecA.default)]),
	})
	rec_a = StructsSkir.RecA.partial({
		b: Skir.Recursive.wrap(rec_b),
	})

	# Wrapping default equals default and hashes identically!
	rec_a_default_wrapped = StructsSkir.RecA.partial({
		a: Skir.Recursive.wrap(StructsSkir.RecA.default),
	})
	dict = Dict.single(StructsSkir.RecA.default, "root")

	StructsSkir.RecA.default == rec_a_default_wrapped
		and Dict.get(dict, rec_a_default_wrapped) == Ok("root")
		and rec_a.unwrap_a() == StructsSkir.RecA.default
		and rec_a.unwrap_b().unwrap_a() == StructsSkir.RecA.default
		and StructsSkir.RecA.serializer().from_bytes(StructsSkir.RecA.serializer().to_bytes(rec_a)) == Ok(rec_a)
}

# 4. Nested structs, keyword-escaped fields (`and_`), and NaN float equality
expect {
	bar = StructsSkir.Foo_Bar.partial({ bar: Some("Bar") })
	t_val = StructsSkir.True.partial({ self: [], and_: Some(True) })
	nan1 = StructsSkir.Floats.new({ x: F32.nan, y: F64.nan })
	nan2 = StructsSkir.Floats.new({ x: F32.nan, y: F64.nan })

	bar.bar == Some("Bar")
		and bar.foos == None
		and t_val.and_ == Some(True)
		and nan1 == nan2
}

# 5. Keyed arrays serialize & round-trip as standard lists
expect {
	ts1 = Skir.Timestamp.from_unix_millis(1000)
	ts2 = Skir.Timestamp.from_unix_millis(2000)

	item1 = StructsSkir.Item.new({
		bool: False,
		string: "one",
		int32: 10,
		int64: 100,
		user: { id: "u1" },
		weekday: Monday,
		bytes: [1, 2],
		timestamp: ts1,
	})
	item2 = StructsSkir.Item.new({
		bool: True,
		string: "two",
		int32: 20,
		int64: 200,
		user: { id: "u2" },
		weekday: Tuesday,
		bytes: [3, 4],
		timestamp: ts2,
	})
	item2_dup : StructsSkir.Item
	item2_dup = { ..item2, string: "two-dup" }
	arr = [item1, item2, item2_dup]

	items = StructsSkir.Items.new({
		array_with_bool_key: arr,
		array_with_string_key: arr,
		array_with_int32_key: arr,
		array_with_int64_key: arr,
		array_with_wrapper_key: arr,
		array_with_enum_key: arr,
		array_with_bytes_key: arr,
		array_with_timestamp_key: arr,
	})

	rt_items = StructsSkir.Items.serializer().from_bytes(StructsSkir.Items.serializer().to_bytes(items))

	rt_items == Ok(items) and List.len(items.array_with_int32_key) == 3
}

# 6. Exhaustive enum pattern matching, EmptyEnum, Unknown equality, recursive JsonValue, and constants
expect {
	empty_decoded = EnumsSkir.EmptyEnum.serializer().from_json("\"UNKNOWN\"")
	is_empty_ok = match empty_decoded {
		Ok(val) => match val {
			Unknown(_) => val == EnumsSkir.EmptyEnum.unknown
		}
		Err(_) => False
	}

	# Unknown decoded with unrecognized payload still compares equal to EnumsSkir.Weekday.unknown!
	unrec_weekday = EnumsSkir.Weekday.serializer().from_json_keep_unrecognized("999")
	weekday_eq_ok = unrec_weekday == Ok(EnumsSkir.Weekday.unknown)

	describe_json : EnumsSkir.JsonValue -> Str
	describe_json = |jv| match jv {
		Unknown(_) => "unknown"
		Null => "null"
		Boolean(b) => if (b) "true" else "false"
		Number(n) => F64.to_str(n)
		String(s) => s
		Array(items) => "array:${U64.to_str(List.len(items))}"
		Object(pairs) => "object:${U64.to_str(List.len(pairs))}"
	}

	is_empty_ok
		and weekday_eq_ok
		and describe_json(ConstantsSkir.one_constant) == "array:4"
		and ConstantsSkir.one_timestamp.unix_millis() == 1_703_984_028_000
		and ConstantsSkir.one_single_quoted_string == "\"Foo\""
}

# 7. External package imports (FantasyGameSkir, LootSkir, QuestCollectionSkir, CarSkir, UserSkir, SchemaChangeSkir)
expect {
	qc = QuestCollectionSkir.QuestCollection.partial({
		quests: [
			FantasyGameSkir.Quest.partial({
				quest_id: 1,
				title: "Slay the Roc",
			}),
		],
	})
	loot = LootSkir.LootTable.default
	car = CarSkir.Car.partial({})
	user = UserSkir.User.partial({ user_id: 42 })
	sc = SchemaChangeSkir.EnumBefore.default

	List.len(qc.quests) == 1
		and loot == LootSkir.LootTable.default
		and car == CarSkir.Car.default
		and user.user_id == 42
		and sc == SchemaChangeSkir.EnumBefore.default
}

# 8. Generated Methods + Service + ServiceClient end-to-end
expect {
	svc =
		Skir.Service.empty()
			.add_stateless_method(
				MethodsSkir.my_procedure,
				|pt, _meta|
					Ok(EnumsSkir.JsonValue.Number(I32.to_f64(pt.x + pt.y))),
			)
			.add_stateless_method(
				MethodsSkir.true,
				|req_str, _meta|
					if req_str == "fail" {
						Err(Skir.ServiceError.bad_request("invalid input"))
					} else {
						Ok("echo:${req_str}")
					},
			)

	client = match Skir.ServiceClient.new("http://localhost:8787/rpc") {
		Ok(c) => c
		Err(e) => crash e
	}

	pt_req = StructsSkir.Point.new({ x: 12, y: 30 })
	http_req = client.build_request(MethodsSkir.my_procedure, pt_req, {})
	req_body = Str.from_utf8_lossy(http_req.body())
	raw_resp = svc.handle_stateless_request(req_body, {})
	decoded_resp = Skir.ServiceClient.decode_response(MethodsSkir.my_procedure, raw_resp.to_http_response(), False)

	err_req = client.build_request(MethodsSkir.true, "fail", {})
	err_raw = svc.handle_stateless_request(Str.from_utf8_lossy(err_req.body()), {})

	decoded_resp == Ok(EnumsSkir.JsonValue.Number(42.0))
		and err_raw.status_code == 400
		and err_raw.data == "invalid input"
}

# 9. Generated streaming method descriptor variations
expect {
	unary : Skir.Method(StructsSkir.Point, EnumsSkir.JsonValue)
	unary = MethodsSkir.my_procedure
	watch : Skir.ResponseStreamingMethod(Str, StructsSkir.Point)
	watch = MethodsSkir.watch_points
	upload : Skir.RequestStreamingMethod(StructsSkir.Point, EnumsSkir.JsonValue)
	upload = MethodsSkir.upload_points
	transform : Skir.BidiStreamingMethod(StructsSkir.Point, Skir.Option(EnumsSkir.JsonValue))
	transform = MethodsSkir.transform_points

	unary.number == 23456
		and watch.number == 78902
		and upload.number == 78903
		and transform.number == 78904
}
