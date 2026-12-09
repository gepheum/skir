# typed: false
# frozen_string_literal: true

require "minitest/autorun"
require "skir"

class DepthUtilsTest < Minitest::Test
  def test_json_depth_counts_containers_rather_than_scalar_values
    ["0", "true", "null", '"text"'].each do |json|
      Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, 0)
    end
    ["[]", "{}", "[0]", '{"key":0}', "[0,1,2]"].each do |json|
      Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, 1)
      assert_raises(ArgumentError) do
        Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, 0)
      end
    end
    ["[[0]]", '{"key":[]}', "[{},[]]"].each do |json|
      Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, 2)
      assert_raises(ArgumentError) do
        Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, 1)
      end
    end
  end

  def test_json_strings_ignore_delimiters_and_handle_escapes
    str_ser = Skir.primitive_serializer("string")
    arr_ser = Skir.array_serializer(str_ser)
    value = '[{]}"\\"\\\\'
    Skir::Internal::DepthUtils.expect_json_depth_within_limit(str_ser.to_json_code(value), 0)
    Skir::Internal::DepthUtils.expect_json_depth_within_limit(arr_ser.to_json_code([value]), 1)
    Skir::Internal::DepthUtils.expect_json_depth_within_limit('{"[\\"{" :0}', 1)
    assert_raises(ArgumentError) do
      Skir::Internal::DepthUtils.expect_json_depth_within_limit("[#{str_ser.to_json_code(value)},[]]", 1)
    end
  end

  def test_json_unmatched_and_unterminated_fail
    ["]", "}", "[", '"unterminated'].each do |json|
      assert_raises(ArgumentError) do
        Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, 10)
      end
    end
  end

  def test_binary_buffer_starts_at_value_and_remains_unchanged
    buffer = [247, 0].pack("C*")
    original = buffer.dup
    Skir::Internal::DepthUtils.expect_binary_depth_within_limit(buffer, 1)
    assert_raises(ArgumentError) do
      Skir::Internal::DepthUtils.expect_binary_depth_within_limit(buffer, 0)
    end
    assert_equal original, buffer
  end

  def test_binary_depth_counts_arrays_including_empty_arrays
    i32_ser = Skir.primitive_serializer("int32")
    arr_ser = Skir.array_serializer(i32_ser)
    nested_ser = Skir.array_serializer(arr_ser)

    scalar = i32_ser.to_bytes(42).byteslice(4..)
    Skir::Internal::DepthUtils.expect_binary_depth_within_limit(scalar, 0)

    [[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3]].each do |values|
      payload = arr_ser.to_bytes(values).byteslice(4..)
      Skir::Internal::DepthUtils.expect_binary_depth_within_limit(payload, 1)
      assert_raises(ArgumentError) do
        Skir::Internal::DepthUtils.expect_binary_depth_within_limit(payload, 0)
      end
    end

    [[[]], [[0]]].each do |values|
      payload = nested_ser.to_bytes(values).byteslice(4..)
      Skir::Internal::DepthUtils.expect_binary_depth_within_limit(payload, 2)
      assert_raises(ArgumentError) do
        Skir::Internal::DepthUtils.expect_binary_depth_within_limit(payload, 1)
      end
    end
  end

  def test_binary_skips_scalar_payloads_rather_than_interpreting_as_nesting
    i32_ser = Skir.primitive_serializer("int32")
    i64_ser = Skir.primitive_serializer("int64")
    h64_ser = Skir.primitive_serializer("hash64")
    f32_ser = Skir.primitive_serializer("float32")
    f64_ser = Skir.primitive_serializer("float64")
    str_ser = Skir.primitive_serializer("string")
    bytes_ser = Skir.primitive_serializer("bytes")

    payloads = [
      i32_ser.to_bytes(-1),
      i32_ser.to_bytes(-1000),
      i32_ser.to_bytes(-2_147_483_648),
      i32_ser.to_bytes(1000),
      i32_ser.to_bytes(2_147_483_647),
      i64_ser.to_bytes(-9_223_372_036_854_775_808),
      h64_ser.to_bytes((1 << 64) - 1),
      f32_ser.to_bytes(1.5),
      f64_ser.to_bytes(1.5),
      str_ser.to_bytes("[[[{"),
      bytes_ser.to_bytes([247, 250].pack("C*"))
    ]
    payloads.each do |payload|
      Skir::Internal::DepthUtils.expect_binary_depth_within_limit(payload.byteslice(4..), 0)
    end
  end

  def test_binary_enum_wrappers_add_nesting_levels
    (251..254).each do |wire|
      buffer = [wire, 247, 0].pack("C*")
      Skir::Internal::DepthUtils.expect_binary_depth_within_limit(buffer, 2)
      assert_raises(ArgumentError) do
        Skir::Internal::DepthUtils.expect_binary_depth_within_limit(buffer, 1)
      end
    end
  end

  def test_depth_checks_are_iterative_for_deeply_nested_inputs
    depth = 10_000
    json = ("[" * depth) + "0" + ("]" * depth)
    Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, depth)
    assert_raises(ArgumentError) do
      Skir::Internal::DepthUtils.expect_json_depth_within_limit(json, depth - 1)
    end

    binary = ("\xF7".b * depth) + "\x00".b
    Skir::Internal::DepthUtils.expect_binary_depth_within_limit(binary, depth)
    assert_raises(ArgumentError) do
      Skir::Internal::DepthUtils.expect_binary_depth_within_limit(binary, depth - 1)
    end
  end

  def test_negative_depth_limits_are_rejected_by_direct_utils
    assert_raises(ArgumentError) do
      Skir::Internal::DepthUtils.expect_json_depth_within_limit("0", -1)
    end
    assert_raises(ArgumentError) do
      Skir::Internal::DepthUtils.expect_binary_depth_within_limit("\x00".b, -1)
    end
  end

  def test_serializer_enforces_depth_limits_in_json_and_binary_formats
    serializer = Skir.array_serializer(Skir.array_serializer(Skir.primitive_serializer("int32")))
    value = [[42]]
    json = serializer.to_json_code(value)
    binary = serializer.to_bytes(value)

    [false, true].each do |keep_unrecognized|
      assert_equal value, serializer.from_json_code(json, keep_unrecognized_values: keep_unrecognized, max_nesting_depth: 2)
      assert_raises(ArgumentError) do
        serializer.from_json_code(json, keep_unrecognized_values: keep_unrecognized, max_nesting_depth: 1)
      end
      [binary, json.b].each do |bytes|
        assert_equal value, serializer.from_bytes(bytes, keep_unrecognized_values: keep_unrecognized, max_nesting_depth: 2)
        assert_raises(ArgumentError) do
          serializer.from_bytes(bytes, keep_unrecognized_values: keep_unrecognized, max_nesting_depth: 1)
        end
      end
    end
  end

  def test_serializer_negative_depth_limits_disable_checks
    serializer = Skir.array_serializer(Skir.primitive_serializer("int32"))
    value = [42]
    json = serializer.to_json_code(value)
    binary = serializer.to_bytes(value)

    [-1, -2].each do |max_nesting_depth|
      assert_equal value, serializer.from_json_code(json, max_nesting_depth: max_nesting_depth)
      [binary, json.b].each do |bytes|
        assert_equal value, serializer.from_bytes(bytes, max_nesting_depth: max_nesting_depth)
      end
    end
  end

  def test_serializer_zero_depth_allows_scalars_but_rejects_containers
    i32_ser = Skir.primitive_serializer("int32")
    assert_equal 42, i32_ser.from_json_code("42", max_nesting_depth: 0)
    [i32_ser.to_bytes(42), "42".b].each do |bytes|
      assert_equal 42, i32_ser.from_bytes(bytes, max_nesting_depth: 0)
    end

    arr_ser = Skir.array_serializer(i32_ser)
    assert_raises(ArgumentError) { arr_ser.from_json_code("[]", max_nesting_depth: 0) }
    [arr_ser.to_bytes([]), "[]".b].each do |bytes|
      assert_raises(ArgumentError) { arr_ser.from_bytes(bytes, max_nesting_depth: 0) }
    end
  end
end
