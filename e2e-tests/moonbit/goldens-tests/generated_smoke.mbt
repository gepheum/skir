///|
test "generated_full_name_struct_helpers_and_roundtrip" {
  let original = @full_name.FullName::new(
    first_name="Ada",
    last_name="Lovelace",
  )
  assert_eq(original.first_name, "Ada")
  assert_eq(original.last_name, "Lovelace")

  let changed = original.copy(last_name=Set("Byron"))
  assert_eq(changed.first_name, "Ada")
  assert_eq(changed.last_name, "Byron")

  let from_default_copy = @full_name.FullName::default().copy(
    first_name=Set("Grace"),
  )
  assert_eq(from_default_copy.first_name, "Grace")
  assert_eq(from_default_copy.last_name, "")

  let serializer = @full_name.FullName::serializer()
  let dense = serializer.to_dense_json_code(changed)
  match serializer.from_json_code(dense) {
    Ok(parsed) => if parsed != changed { panic() }
    Err(_) => panic()
  }

  let encoded = serializer.to_bytes(changed)
  match serializer.from_bytes(encoded) {
    Ok(parsed) => if parsed != changed { panic() }
    Err(_) => panic()
  }
}

///|
test "generated_method_constants_are_stable" {
  assert_eq(@methods.my_procedure_method.name, "MyProcedure")
  assert_eq(@methods.with_explicit_number_method.number, 3)
  assert_eq(@methods.true_method.name, "True")

  // Access serializer fields from Method to catch API shape regressions.
  let dense = @methods.true_method.request_serializer.to_dense_json_code(
    "hello",
  )
  assert_eq(dense, "\"hello\"")

  let unary : @client.Method[@structs.Point, @enums.JsonValue] = @methods.my_procedure_method
  let watch : @client.ResponseStreamingMethod[String, @structs.Point] = @methods.watch_points_method
  let upload : @client.RequestStreamingMethod[@structs.Point, @enums.JsonValue] = @methods.upload_points_method
  let transform : @client.BidiStreamingMethod[@structs.Point, @enums.JsonValue?] = @methods.transform_points_method
  assert_eq(unary.metadata().request_stream, false)
  assert_eq(unary.metadata().response_stream, false)
  assert_eq(watch.number, 78902)
  assert_eq(watch.metadata().request_stream, false)
  assert_eq(watch.metadata().response_stream, true)
  assert_eq(upload.number, 78903)
  assert_eq(upload.metadata().request_stream, true)
  assert_eq(upload.metadata().response_stream, false)
  assert_eq(transform.number, 78904)
  assert_eq(transform.metadata().request_stream, true)
  assert_eq(transform.metadata().response_stream, true)
}

///|
test "generated_goldens_constant_roundtrip" {
  let unit_test_vec_serializer = @client.vector_serializer(
    @goldens.UnitTest::serializer(),
  )
  let dense = unit_test_vec_serializer.to_dense_json_code(
    @goldens.unit_tests_const,
  )
  match unit_test_vec_serializer.from_json_code(dense) {
    Ok(parsed) => if parsed != @goldens.unit_tests_const { panic() }
    Err(_) => panic()
  }
}

///|
test "generated_keyed_vector_wrapper_lookup" {
  let monday_item = @goldens.KeyedArrays_Item::new(
    sub_item=@goldens.KeyedArrays_SubItem::new(
      weekday=@goldens.KeyedArrays_Weekday::monday(),
    ),
  )
  let keyed = @goldens.KeyedArrays_Item_bySubItem_Weekday_Kind::from_array([
    monday_item,
  ])
  match
    keyed.find_by_sub_item_weekday_kind(
      @goldens.KeyedArrays_Weekday_kind::Monday,
    ) {
    Some(found) =>
      if found.sub_item.weekday.kind() !=
        @goldens.KeyedArrays_Weekday_kind::Monday {
        panic()
      }
    None => panic()
  }
}

///|
test "generated_enum_roundtrip_smoke" {
  let value = @goldens.EnumB::b("payload")
  let serializer = @goldens.EnumB::serializer()

  let dense = serializer.to_dense_json_code(value)
  match serializer.from_json_code(dense) {
    Ok(parsed) => if parsed != value { panic() }
    Err(_) => panic()
  }

  let encoded = serializer.to_bytes(value)
  match serializer.from_bytes(encoded) {
    Ok(parsed) => if parsed != value { panic() }
    Err(_) => panic()
  }
}

///|
test "generated_mutually_recursive_type_descriptors" {
  let rec_a_td = @structs.RecA::serializer().type_descriptor()
  assert_eq(rec_a_td.records.length(), 2)
  for r in rec_a_td.records.iter() {
    match r {
      Struct(sd) =>
        if sd.record_id == "structs.skir:RecA" ||
          sd.record_id == "structs.skir:RecB" {
          assert_eq(sd.fields.length(), 2)
        } else {
          panic()
        }
      Enum(_) => panic()
    }
  }

  let pair_td = @enums.JsonValue_Pair::serializer().type_descriptor()
  assert_eq(pair_td.records.length(), 2)
  for r in pair_td.records.iter() {
    match r {
      Struct(sd) => {
        assert_eq(sd.record_id, "enums.skir:JsonValue.Pair")
        assert_eq(sd.fields.length(), 2)
      }
      Enum(ed) => {
        assert_eq(ed.record_id, "enums.skir:JsonValue")
        assert_eq(ed.variants.length(), 6)
      }
    }
  }

  let string_eq_td = @goldens.Assertion_StringEqual::serializer().type_descriptor()
  let mut found_string_expr = false
  for r in string_eq_td.records.iter() {
    match r {
      Enum(ed) =>
        if ed.record_id ==
          "@gepheum/skir-golden-tests/goldens.skir:StringExpression" {
          found_string_expr = true
          assert_eq(ed.variants.length(), 3)
        }
      Struct(_) => ()
    }
  }
  assert_eq(found_string_expr, true)

  // Invalid wire tags for struct and enum should return Err, not desync or misread
  match @structs.Point::serializer().from_bytes(b"skir\xff") {
    Ok(_) => panic()
    Err(_) => ()
  }
  match @enums.Status::serializer().from_bytes(b"skir\xf2") {
    Ok(_) => panic()
    Err(_) => ()
  }
  // JSON payload passed to from_bytes should fall back to JSON decoding
  match @structs.Point::serializer().from_bytes(b"[1,2]") {
    Ok(pt) => {
      assert_eq(pt.x, 1)
      assert_eq(pt.y, 2)
    }
    Err(_) => panic()
  }
}
