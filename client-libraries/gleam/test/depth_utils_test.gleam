import gleam/bit_array
import gleam/bytes_tree
import gleam/list
import gleam/string
import gleeunit/should
import skir_client
import skir_client/internal/depth_utils

fn strip_skir_prefix(bytes: BitArray) -> BitArray {
  let assert <<115, 107, 105, 114, rest:bits>> = bytes
  rest
}

fn repeat_byte(byte: Int, count: Int, acc: bytes_tree.BytesTree) -> BitArray {
  case count <= 0 {
    True -> bytes_tree.to_bit_array(acc)
    False -> repeat_byte(byte, count - 1, bytes_tree.append(acc, <<byte>>))
  }
}

pub fn json_depth_counts_containers_rather_than_scalars_test() {
  list.each(["0", "true", "null", "\"text\""], fn(json) {
    depth_utils.expect_json_depth_within_limit(json, 0) |> should.be_ok
  })
  list.each(["[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]"], fn(json) {
    depth_utils.expect_json_depth_within_limit(json, 1) |> should.be_ok
    depth_utils.expect_json_depth_within_limit(json, 0) |> should.be_error
  })
  list.each(["[[0]]", "{\"key\":[]}", "[{},[]]"], fn(json) {
    depth_utils.expect_json_depth_within_limit(json, 2) |> should.be_ok
    depth_utils.expect_json_depth_within_limit(json, 1) |> should.be_error
  })
}

pub fn json_strings_ignore_delimiters_and_handle_escapes_test() {
  let value = "[{]}\"\\\"\\\\"
  let str_ser = skir_client.string_serializer()
  let list_ser = skir_client.list_serializer(str_ser)
  let encoded_str = skir_client.to_dense_json_code(str_ser, value)

  depth_utils.expect_json_depth_within_limit(encoded_str, 0) |> should.be_ok
  depth_utils.expect_json_depth_within_limit(
    skir_client.to_dense_json_code(list_ser, [value]),
    1,
  )
  |> should.be_ok
  depth_utils.expect_json_depth_within_limit("{\"[\\\"{\":0}", 1)
  |> should.be_ok
  depth_utils.expect_json_depth_within_limit("[" <> encoded_str <> ",[]]", 1)
  |> should.be_error
}

pub fn json_rejects_unmatched_and_unterminated_delimiters_test() {
  depth_utils.expect_json_depth_within_limit("]", 1) |> should.be_error
  depth_utils.expect_json_depth_within_limit("}", 1) |> should.be_error
  depth_utils.expect_json_depth_within_limit("[0", 1) |> should.be_error
  depth_utils.expect_json_depth_within_limit("\"unterminated", 1)
  |> should.be_error
}

pub fn binary_depth_counts_arrays_including_empty_arrays_test() {
  let int_ser = skir_client.int32_serializer()
  let list_ser = skir_client.list_serializer(int_ser)
  let nested_ser = skir_client.list_serializer(list_ser)

  let scalar = strip_skir_prefix(skir_client.to_bytes(int_ser, 42))
  depth_utils.expect_binary_depth_within_limit(scalar, 0) |> should.be_ok

  list.each([[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3]], fn(values) {
    let payload = strip_skir_prefix(skir_client.to_bytes(list_ser, values))
    depth_utils.expect_binary_depth_within_limit(payload, 1) |> should.be_ok
    depth_utils.expect_binary_depth_within_limit(payload, 0) |> should.be_error
  })

  list.each([[[]], [[0]]], fn(values) {
    let payload = strip_skir_prefix(skir_client.to_bytes(nested_ser, values))
    depth_utils.expect_binary_depth_within_limit(payload, 2) |> should.be_ok
    depth_utils.expect_binary_depth_within_limit(payload, 1) |> should.be_error
  })
}

pub fn binary_skips_scalar_payloads_test() {
  let int32 = skir_client.int32_serializer()
  let int64 = skir_client.int64_serializer()
  let hash64 = skir_client.hash64_serializer()
  let float32 = skir_client.float32_serializer()
  let float64 = skir_client.float64_serializer()
  let str = skir_client.string_serializer()
  let bytes = skir_client.bytes_serializer()

  let payloads = [
    skir_client.to_bytes(int32, -1),
    skir_client.to_bytes(int32, -1000),
    skir_client.to_bytes(int32, -2_147_483_648),
    skir_client.to_bytes(int32, 1000),
    skir_client.to_bytes(int32, 2_147_483_647),
    skir_client.to_bytes(int64, -9_223_372_036_854_775_808),
    skir_client.to_bytes(hash64, 18_446_744_073_709_551_615),
    skir_client.to_bytes(float32, 1.5),
    skir_client.to_bytes(float64, 1.5),
    skir_client.to_bytes(str, "[[[{"),
    skir_client.to_bytes(bytes, <<247, 250>>),
  ]

  list.each(payloads, fn(payload) {
    depth_utils.expect_binary_depth_within_limit(strip_skir_prefix(payload), 0)
    |> should.be_ok
  })
}

pub fn binary_enum_wrappers_add_nesting_levels_test() {
  list.each([251, 252, 253, 254], fn(wire) {
    let payload = <<wire, 247, 0>>
    depth_utils.expect_binary_depth_within_limit(payload, 2) |> should.be_ok
    depth_utils.expect_binary_depth_within_limit(payload, 1) |> should.be_error
  })
}

pub fn binary_rejects_trailing_bytes_test() {
  depth_utils.expect_binary_depth_within_limit(<<0, 0>>, 0) |> should.be_error
}

pub fn depth_checks_are_iterative_for_deeply_nested_inputs_test() {
  let depth = 10_000
  let json = string.repeat("[", depth) <> "0" <> string.repeat("]", depth)
  depth_utils.expect_json_depth_within_limit(json, depth) |> should.be_ok
  depth_utils.expect_json_depth_within_limit(json, depth - 1) |> should.be_error

  let binary =
    bytes_tree.from_bit_array(repeat_byte(247, depth, bytes_tree.new()))
    |> bytes_tree.append(<<0>>)
    |> bytes_tree.to_bit_array()
  depth_utils.expect_binary_depth_within_limit(binary, depth) |> should.be_ok
  depth_utils.expect_binary_depth_within_limit(binary, depth - 1)
  |> should.be_error
}

pub fn negative_depth_limits_are_rejected_in_internal_utils_test() {
  depth_utils.expect_json_depth_within_limit("0", -1) |> should.be_error
  depth_utils.expect_binary_depth_within_limit(<<0>>, -1) |> should.be_error
}

pub fn serializer_enforces_depth_limits_in_json_and_binary_test() {
  let ser =
    skir_client.list_serializer(
      skir_client.list_serializer(skir_client.int32_serializer()),
    )
  let value = [[42]]
  let json = skir_client.to_dense_json_code(ser, value)
  let binary = skir_client.to_bytes(ser, value)
  let json_bytes = bit_array.from_string(json)

  list.each([False, True], fn(keep) {
    skir_client.from_json_code_with_options(
      ser,
      json,
      keep_unrecognized_values: keep,
      max_nesting_depth: 2,
    )
    |> should.equal(Ok(value))

    skir_client.from_json_code_with_options(
      ser,
      json,
      keep_unrecognized_values: keep,
      max_nesting_depth: 1,
    )
    |> should.be_error

    list.each([binary, json_bytes], fn(bytes) {
      skir_client.from_bytes_with_options(
        ser,
        bytes,
        keep_unrecognized_values: keep,
        max_nesting_depth: 2,
      )
      |> should.equal(Ok(value))

      skir_client.from_bytes_with_options(
        ser,
        bytes,
        keep_unrecognized_values: keep,
        max_nesting_depth: 1,
      )
      |> should.be_error
    })
  })
}

pub fn serializer_negative_depth_limits_disable_checks_test() {
  let ser = skir_client.list_serializer(skir_client.int32_serializer())
  let value = [42]
  let json = skir_client.to_dense_json_code(ser, value)
  let binary = skir_client.to_bytes(ser, value)
  let json_bytes = bit_array.from_string(json)

  list.each([-1, -2], fn(max_depth) {
    skir_client.from_json_code_with_options(
      ser,
      json,
      keep_unrecognized_values: False,
      max_nesting_depth: max_depth,
    )
    |> should.equal(Ok(value))

    list.each([binary, json_bytes], fn(bytes) {
      skir_client.from_bytes_with_options(
        ser,
        bytes,
        keep_unrecognized_values: False,
        max_nesting_depth: max_depth,
      )
      |> should.equal(Ok(value))
    })
  })
}

pub fn serializer_zero_depth_allows_scalars_and_rejects_containers_test() {
  let int_ser = skir_client.int32_serializer()
  skir_client.from_json_code_with_options(
    int_ser,
    "42",
    keep_unrecognized_values: False,
    max_nesting_depth: 0,
  )
  |> should.equal(Ok(42))

  list.each(
    [skir_client.to_bytes(int_ser, 42), bit_array.from_string("42")],
    fn(bytes) {
      skir_client.from_bytes_with_options(
        int_ser,
        bytes,
        keep_unrecognized_values: False,
        max_nesting_depth: 0,
      )
      |> should.equal(Ok(42))
    },
  )

  let list_ser = skir_client.list_serializer(int_ser)
  skir_client.from_json_code_with_options(
    list_ser,
    "[]",
    keep_unrecognized_values: False,
    max_nesting_depth: 0,
  )
  |> should.be_error

  list.each(
    [skir_client.to_bytes(list_ser, []), bit_array.from_string("[]")],
    fn(bytes) {
      skir_client.from_bytes_with_options(
        list_ser,
        bytes,
        keep_unrecognized_values: False,
        max_nesting_depth: 0,
      )
      |> should.be_error
    },
  )
}
