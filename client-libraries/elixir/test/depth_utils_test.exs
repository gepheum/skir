defmodule Skir.DepthUtilsTest do
  use ExUnit.Case, async: true

  alias Skir.DepthUtils

  test "JSON depth counts containers rather than scalar values" do
    for json <- ["0", "true", "null", "\"text\""] do
      assert :ok == DepthUtils.expect_json_depth_within_limit!(json, 0)
    end

    for json <- ["[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]"] do
      assert :ok == DepthUtils.expect_json_depth_within_limit!(json, 1)

      assert_raise Skir.Error, fn ->
        DepthUtils.expect_json_depth_within_limit!(json, 0)
      end
    end

    for json <- ["[[0]]", "{\"key\":[]}", "[{},[]]"] do
      assert :ok == DepthUtils.expect_json_depth_within_limit!(json, 2)

      assert_raise Skir.Error, fn ->
        DepthUtils.expect_json_depth_within_limit!(json, 1)
      end
    end
  end

  test "JSON strings ignore delimiters and handle escaped quotes and backslashes" do
    value = "[{]}\"\\\"\\\\"
    assert :ok == DepthUtils.expect_json_depth_within_limit!(Skir.encode_json!(:string, value), 0)

    assert :ok ==
             DepthUtils.expect_json_depth_within_limit!(
               Skir.encode_json!({:array, :string}, [value]),
               1
             )

    assert :ok == DepthUtils.expect_json_depth_within_limit!("{\"[\\\"{\":0}", 1)

    assert_raise Skir.Error, fn ->
      DepthUtils.expect_json_depth_within_limit!(
        "[#{Skir.encode_json!(:string, value)},[]]",
        1
      )
    end
  end

  test "JSON unmatched closing delimiters and unterminated strings/containers fail" do
    for json <- ["]", "}", "[", "\"unterminated"] do
      assert_raise Skir.Error, fn ->
        DepthUtils.expect_json_depth_within_limit!(json, 10)
      end
    end
  end

  test "binary buffer starts at the value and remains unchanged" do
    buffer = <<247, 0>>
    assert :ok == DepthUtils.expect_binary_depth_within_limit!(buffer, 1)

    assert_raise Skir.Error, fn ->
      DepthUtils.expect_binary_depth_within_limit!(buffer, 0)
    end

    assert buffer == <<247, 0>>
  end

  test "binary depth counts arrays including empty arrays" do
    <<"skir", scalar::binary>> = Skir.encode!(:int32, 42)
    assert :ok == DepthUtils.expect_binary_depth_within_limit!(scalar, 0)

    for values <- [[], [0], [0, 1], [0, 1, 2], [0, 1, 2, 3]] do
      <<"skir", body::binary>> = Skir.encode!({:array, :int32}, values)
      assert :ok == DepthUtils.expect_binary_depth_within_limit!(body, 1)

      assert_raise Skir.Error, fn ->
        DepthUtils.expect_binary_depth_within_limit!(body, 0)
      end
    end

    for values <- [[[]], [[0]]] do
      <<"skir", body::binary>> = Skir.encode!({:array, {:array, :int32}}, values)
      assert :ok == DepthUtils.expect_binary_depth_within_limit!(body, 2)

      assert_raise Skir.Error, fn ->
        DepthUtils.expect_binary_depth_within_limit!(body, 1)
      end
    end
  end

  test "binary skips scalar payloads rather than interpreting them as nesting" do
    payloads = [
      Skir.encode!(:int32, -1),
      Skir.encode!(:int32, -1000),
      Skir.encode!(:int32, -2_147_483_648),
      Skir.encode!(:int32, 1000),
      Skir.encode!(:int32, 2_147_483_647),
      Skir.encode!(:int64, -9_223_372_036_854_775_808),
      Skir.encode!(:hash64, 18_446_744_073_709_551_615),
      Skir.encode!(:float32, 1.5),
      Skir.encode!(:float64, 1.5),
      Skir.encode!(:string, "[[[{"),
      Skir.encode!(:bytes, <<247, 250>>)
    ]

    for <<"skir", body::binary>> <- payloads do
      assert :ok == DepthUtils.expect_binary_depth_within_limit!(body, 0)
    end
  end

  test "binary enum wrappers add nesting levels" do
    for wire <- 251..254 do
      buffer = <<wire, 247, 0>>
      assert :ok == DepthUtils.expect_binary_depth_within_limit!(buffer, 2)

      assert_raise Skir.Error, fn ->
        DepthUtils.expect_binary_depth_within_limit!(buffer, 1)
      end
    end
  end

  test "depth checks are iterative for deeply nested inputs" do
    depth = 10_000
    json = String.duplicate("[", depth) <> "0" <> String.duplicate("]", depth)
    assert :ok == DepthUtils.expect_json_depth_within_limit!(json, depth)

    assert_raise Skir.Error, fn ->
      DepthUtils.expect_json_depth_within_limit!(json, depth - 1)
    end

    binary = :binary.copy(<<247>>, depth) <> <<0>>
    assert :ok == DepthUtils.expect_binary_depth_within_limit!(binary, depth)

    assert_raise Skir.Error, fn ->
      DepthUtils.expect_binary_depth_within_limit!(binary, depth - 1)
    end
  end

  test "negative depth limits are rejected by direct utils" do
    assert_raise Skir.Error, fn -> DepthUtils.expect_json_depth_within_limit!("0", -1) end
    assert_raise Skir.Error, fn -> DepthUtils.expect_binary_depth_within_limit!(<<0>>, -1) end
  end

  test "decode_json and decode enforce max_nesting_depth in JSON and binary formats" do
    type = {:array, {:array, :int32}}
    value = [[42]]
    json = Skir.encode_json!(type, value)
    binary = Skir.encode!(type, value)

    for unknown_fields <- [:discard, :preserve] do
      assert {:ok, ^value} =
               Skir.decode_json(type, json,
                 unknown_fields: unknown_fields,
                 max_nesting_depth: 2
               )

      assert {:error, %Skir.Error{reason: :depth_limit}} =
               Skir.decode_json(type, json,
                 unknown_fields: unknown_fields,
                 max_nesting_depth: 1
               )

      for bytes <- [binary, json] do
        assert {:ok, ^value} =
                 Skir.decode(type, bytes,
                   unknown_fields: unknown_fields,
                   max_nesting_depth: 2
                 )

        assert {:error, %Skir.Error{reason: :depth_limit}} =
                 Skir.decode(type, bytes,
                   unknown_fields: unknown_fields,
                   max_nesting_depth: 1
                 )
      end
    end

    assert ^value = Skir.decode_json!(type, json, max_nesting_depth: 2)
    assert ^value = Skir.decode!(type, binary, max_nesting_depth: 2)
  end

  test "negative max_nesting_depth disables checks" do
    type = {:array, :int32}
    value = [42]
    json = Skir.encode_json!(type, value)
    binary = Skir.encode!(type, value)

    for max_nesting_depth <- [-1, -2] do
      assert {:ok, ^value} = Skir.decode_json(type, json, max_nesting_depth: max_nesting_depth)

      for bytes <- [binary, json] do
        assert {:ok, ^value} = Skir.decode(type, bytes, max_nesting_depth: max_nesting_depth)
      end
    end
  end

  test "zero max_nesting_depth allows scalars but rejects containers" do
    assert {:ok, 42} = Skir.decode_json(:int32, "42", max_nesting_depth: 0)

    for bytes <- [Skir.encode!(:int32, 42), "42"] do
      assert {:ok, 42} = Skir.decode(:int32, bytes, max_nesting_depth: 0)
    end

    type = {:array, :int32}

    assert {:error, %Skir.Error{reason: :depth_limit}} =
             Skir.decode_json(type, "[]", max_nesting_depth: 0)

    for bytes <- [Skir.encode!(type, []), "[]"] do
      assert {:error, %Skir.Error{reason: :depth_limit}} =
               Skir.decode(type, bytes, max_nesting_depth: 0)
    end
  end

  test "from_json does not accept max_nesting_depth" do
    assert {:error, %Skir.Error{reason: :invalid_options}} =
             Skir.from_json(:int32, 42, max_nesting_depth: 1)
  end
end
