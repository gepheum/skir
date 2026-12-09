///|
test "JSON depth counts containers rather than scalar values" {
  for json in ["0", "true", "null", "\"text\""] {
    assert_true(expect_json_depth_within_limit(json, 0) is Ok(_))
  }
  for json in ["[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]"] {
    assert_true(expect_json_depth_within_limit(json, 1) is Ok(_))
    assert_true(expect_json_depth_within_limit(json, 0) is Err(_))
  }
  for json in ["[[0]]", "{\"key\":[]}", "[{},[]]"] {
    assert_true(expect_json_depth_within_limit(json, 2) is Ok(_))
    assert_true(expect_json_depth_within_limit(json, 1) is Err(_))
  }
}

///|
test "JSON strings ignore delimiters and handle escaped quotes and backslashes" {
  let value = "[{]}\"\\\"\\\\"
  let str_ser = string_serializer()
  let encoded = str_ser.to_dense_json_code(value)
  assert_true(expect_json_depth_within_limit(encoded, 0) is Ok(_))
  let vec_ser = vector_serializer(str_ser)
  assert_true(
    expect_json_depth_within_limit(
      vec_ser.to_dense_json_code(@immut_vector.from_array([value])),
      1,
    )
    is Ok(_),
  )
  assert_true(expect_json_depth_within_limit("{\"[\\\"{\":0}", 1) is Ok(_))
  assert_true(
    expect_json_depth_within_limit("[" + encoded + ",[]]", 1) is Err(_),
  )
  assert_true(expect_json_depth_within_limit("]", 1) is Err(_))
  assert_true(expect_json_depth_within_limit("[0", 1) is Err(_))
  assert_true(expect_json_depth_within_limit("\"unterminated", 1) is Err(_))
}

///|
test "binary depth counts arrays including empty arrays" {
  let int_ser = int32_serializer()
  let scalar = InputStream::from_bytes(int_ser.to_bytes(42), start_offset=4)
  assert_true(expect_binary_depth_within_limit(scalar, 0) is Ok(_))

  let vec_ser = vector_serializer(int_ser)
  let samples : Array[Array[Int32]] = [[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3]]
  for values in samples {
    let bytes = vec_ser.to_bytes(@immut_vector.from_array(values))
    let input = InputStream::from_bytes(bytes, start_offset=4)
    assert_true(expect_binary_depth_within_limit(input, 1) is Ok(_))
    assert_true(expect_binary_depth_within_limit(input, 0) is Err(_))
  }

  let nested_ser = vector_serializer(vec_ser)
  let nested_samples : Array[Array[Array[Int32]]] = [[[]], [[0]]]
  for values in nested_samples {
    let vec = @immut_vector.from_array(
      values.map(fn(inner) { @immut_vector.from_array(inner) }),
    )
    let bytes = nested_ser.to_bytes(vec)
    let input = InputStream::from_bytes(bytes, start_offset=4)
    assert_true(expect_binary_depth_within_limit(input, 2) is Ok(_))
    assert_true(expect_binary_depth_within_limit(input, 1) is Err(_))
  }
}

///|
test "binary skips scalar payloads rather than interpreting them as nesting" {
  let payloads : Array[Bytes] = [
    int32_serializer().to_bytes(-1),
    int32_serializer().to_bytes(-1000),
    int32_serializer().to_bytes(-2147483648),
    int32_serializer().to_bytes(1000),
    int32_serializer().to_bytes(2147483647),
    int64_serializer().to_bytes(-9223372036854775808L),
    hash64_serializer().to_bytes(18446744073709551615UL),
    float32_serializer().to_bytes(Float::from_double(1.5)),
    float64_serializer().to_bytes(1.5),
    string_serializer().to_bytes("[[[{"),
    bytes_serializer().to_bytes(Bytes::from_array([b'\xf7', b'\xfa'])),
  ]
  for payload in payloads {
    let input = InputStream::from_bytes(payload, start_offset=4)
    assert_true(expect_binary_depth_within_limit(input, 0) is Ok(_))
  }
}

///|
test "binary enum wrappers add nesting levels" {
  for wire in [251, 252, 253, 254] {
    let bytes = Bytes::from_array([wire.to_byte(), b'\xf7', b'\x00'])
    let input = InputStream::from_bytes(bytes)
    assert_true(expect_binary_depth_within_limit(input, 2) is Ok(_))
    assert_true(expect_binary_depth_within_limit(input, 1) is Err(_))
  }
}

///|
test "binary rejects trailing bytes" {
  let bytes = Bytes::from_array([b'\x00', b'\x00'])
  let input = InputStream::from_bytes(bytes)
  assert_true(expect_binary_depth_within_limit(input, 0) is Err(_))
}

///|
test "depth checks are iterative for deeply nested inputs" {
  let depth = 10000
  let sb = StringBuilder()
  for _ in 0..<depth {
    sb.write_char('[')
  }
  sb.write_char('0')
  for _ in 0..<depth {
    sb.write_char(']')
  }
  let deep_json = sb.to_string()
  assert_true(expect_json_depth_within_limit(deep_json, depth) is Ok(_))
  assert_true(expect_json_depth_within_limit(deep_json, depth - 1) is Err(_))

  let bin_arr : Array[Byte] = []
  for _ in 0..<depth {
    bin_arr.push(b'\xf7')
  }
  bin_arr.push(b'\x00')
  let deep_bin = InputStream::from_bytes(Bytes::from_array(bin_arr))
  assert_true(expect_binary_depth_within_limit(deep_bin, depth) is Ok(_))
  assert_true(expect_binary_depth_within_limit(deep_bin, depth - 1) is Err(_))
}

///|
test "negative depth limits are rejected in internal helpers" {
  assert_true(expect_json_depth_within_limit("0", -1) is Err(_))
  let input = InputStream::from_bytes(Bytes::from_array([b'\x00']))
  assert_true(expect_binary_depth_within_limit(input, -1) is Err(_))
}

///|
test "deserialization enforces depth limits in JSON and binary formats" {
  let ser = vector_serializer(vector_serializer(int32_serializer()))
  let value = @immut_vector.from_array([@immut_vector.from_array([42])])
  let json = ser.to_dense_json_code(value)
  let binary = ser.to_bytes(value)
  let json_bytes = @utf8.encode(json)

  for policy in [UnrecognizedValues::Drop, UnrecognizedValues::Keep] {
    assert_eq(
      ser.from_json_code(json, unrecognized_values=policy, max_nesting_depth=2),
      Ok(value),
    )
    assert_true(
      ser.from_json_code(json, unrecognized_values=policy, max_nesting_depth=1)
      is Err(_),
    )
    for bytes in [binary, json_bytes] {
      assert_eq(
        ser.from_bytes(bytes, unrecognized_values=policy, max_nesting_depth=2),
        Ok(value),
      )
      assert_true(
        ser.from_bytes(bytes, unrecognized_values=policy, max_nesting_depth=1)
        is Err(_),
      )
    }
  }
  assert_eq(ser.from_json_code(json, max_nesting_depth=2), Ok(value))
  assert_eq(ser.from_bytes(binary, max_nesting_depth=2), Ok(value))
}

///|
test "negative depth limits disable checks in public APIs" {
  let ser = vector_serializer(int32_serializer())
  let value = @immut_vector.from_array([42])
  let json = ser.to_dense_json_code(value)
  let binary = ser.to_bytes(value)
  let json_bytes = @utf8.encode(json)

  for max_depth in [-1, -2] {
    assert_eq(ser.from_json_code(json, max_nesting_depth=max_depth), Ok(value))
    for bytes in [binary, json_bytes] {
      assert_eq(ser.from_bytes(bytes, max_nesting_depth=max_depth), Ok(value))
    }
  }
}

///|
test "zero depth allows scalars and rejects containers" {
  let int_ser = int32_serializer()
  assert_eq(int_ser.from_json_code("42", max_nesting_depth=0), Ok(42))
  for bytes in [int_ser.to_bytes(42), @utf8.encode("42")] {
    assert_eq(int_ser.from_bytes(bytes, max_nesting_depth=0), Ok(42))
  }

  let vec_ser = vector_serializer(int_ser)
  assert_true(vec_ser.from_json_code("[]", max_nesting_depth=0) is Err(_))
  for
    bytes in [
      vec_ser.to_bytes(@immut_vector.from_array([])),
      @utf8.encode("[]"),
    ] {
    assert_true(vec_ser.from_bytes(bytes, max_nesting_depth=0) is Err(_))
  }
}
