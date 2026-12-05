defmodule Skir.ValidationTest do
  use ExUnit.Case, async: true

  defmodule SampleStruct do
    defstruct id: 0, name: "", __skir_unknown_fields__: %{}
    def default, do: %__MODULE__{}

    def schema do
      %{
        kind: :struct,
        module: __MODULE__,
        key: "sample.skir:SampleStruct",
        doc: "Sample struct.",
        slots: 3,
        removed: [1],
        fields: [
          %{name: :id, json_name: "id", number: 0, doc: "", type: :int32, key_path: []},
          %{name: :name, json_name: "name", number: 2, doc: "", type: :string, key_path: []}
        ]
      }
    end
  end

  defmodule SampleEnum do
    def default, do: :unknown

    def schema do
      %{
        kind: :enum,
        module: __MODULE__,
        key: "sample.skir:SampleEnum",
        doc: "",
        slots: 0,
        removed: [2],
        fields: [
          %{name: :ok, json_name: "ok", number: 1, doc: "", type: nil, key_path: []},
          %{name: :msg, json_name: "msg", number: 3, doc: "", type: :string, key_path: []}
        ]
      }
    end
  end

  test "invalid struct values return structured errors and honor byte limits" do
    value = %Skir.Unknown{format: :dense, value: "payload"}
    assert {:error, %Skir.Error{reason: :invalid_type}} = Skir.to_json(:int32, value)
    assert {:error, %Skir.Error{reason: :byte_limit}} = Skir.to_json(:int32, value, max_bytes: 2)
  end

  test "improper lists return structured errors, not ArgumentError" do
    assert {:error, %Skir.Error{}} = Skir.to_json({:array, :int32}, [1 | 2])
    assert {:error, %Skir.Error{}} = Skir.from_json({:array, :int32}, [1 | 2])
  end

  test "nested collections have a shared node budget" do
    assert {:error, %Skir.Error{reason: :node_limit}} =
             Skir.from_json({:array, {:array, :int32}}, [[1, 2], [3, 4]], max_nodes: 4)
  end

  test "JSON object keys must be UTF-8 and cannot create atoms" do
    assert {:error, %Skir.Error{reason: :invalid_utf8}} = Skir.from_json(:int32, %{<<255>> => 1})

    assert {:error, %Skir.Error{reason: :invalid_json}} =
             Skir.from_json(:int32, %{arbitrary_atom: 1})
  end

  test "malformed JSON returns structured errors while lone surrogates become U+FFFD" do
    for code <- ["[", "01", "1 trailing", <<34, 255, 34>>, "1e9999"] do
      assert {:error, %Skir.Error{reason: :invalid_json}} = Skir.decode_json(:string, code)
      assert {:error, %Skir.Error{reason: :invalid_json}} = Skir.decode(:string, code)
    end

    assert Skir.decode_json!(:string, ~s("\\uD800")) == "\uFFFD"
    assert Skir.decode_json!(:string, ~s("\\uDC00")) == "\uFFFD"
    assert Skir.decode_json!(:string, ~s("\\uD800x")) == "\uFFFDx"
    assert Skir.decode_json!(:string, ~s("\\uD83D\\uDE00")) == "😀"
  end

  test "invalid UTF-8 in binary strings and native strings is replaced with U+FFFD" do
    assert Skir.decode!(:string, <<"skir", 0xF3, 1, 0xFF>>) == "\uFFFD"
    assert Skir.decode!(:string, <<"skir", 0xF3, 3, "a", 0xFF, "b">>) == "a\uFFFDb"
    assert Skir.to_json!(:string, <<"a", 0xFF, "b">>) == "a\uFFFDb"
  end

  test "JSON strings, numbers and null round-trip through the wire codec" do
    for {type, value} <- [
          {:string, "hello \"world\"\n\t\\ 🌍"},
          {:float64, 1.25e-100},
          {:int64, 9_223_372_036_854_775_807},
          {:bool, true},
          {{:optional, :string}, nil}
        ] do
      code = Skir.encode_json!(type, value)
      assert Skir.decode_json!(type, code) == value
      assert Skir.decode!(type, code) == value
    end
  end

  test "unknown options and invalid limits are rejected" do
    for opts <- [
          [max_depth: 0],
          [max_bytes: -1],
          [max_nodes: 0],
          [max_collection_length: 0],
          [format: :dense],
          [unknown_fields: :invent],
          [surprise: 1],
          %{},
          [1]
        ] do
      assert {:error, %Skir.Error{reason: :invalid_options}} = Skir.encode(:int32, 1, opts)
    end
  end

  test "out-of-range integers, timestamps and non-finite float wire tags clamp/coerce per spec" do
    assert Skir.from_json!(:int32, "2147483648") == 2_147_483_647
    assert Skir.from_json!(:int32, "-2147483649") == -2_147_483_648
    assert Skir.from_json!(:timestamp, "8640000000000001") == 8_640_000_000_000_000
    assert Skir.from_json!(:timestamp, "-8640000000000001") == -8_640_000_000_000_000
    assert Skir.from_json!(:hash64, -1.5) == 0
    assert Skir.from_json!(:int32, "2.9") == 2
    assert Skir.from_json!(:int32, "NaN") == 0
    assert Skir.from_json!(:int32, "Infinity") == 2_147_483_647
    assert Skir.from_json!(:int32, "-Infinity") == -2_147_483_648

    # Binary float32 NaN / Infinity / -Infinity decoded as integer or bool
    assert Skir.decode!(:int32, <<"skir", 0xF0, 0x7FC00000::little-32>>) == 0
    assert Skir.decode!(:int32, <<"skir", 0xF0, 0x7F800000::little-32>>) == 2_147_483_647
    assert Skir.decode!(:int32, <<"skir", 0xF0, 0xFF800000::little-32>>) == -2_147_483_648
    assert Skir.decode!(:bool, <<"skir", 0xF0, 0x7FC00000::little-32>>) == false
    assert Skir.decode!(:bool, <<"skir", 0xF0, 0x7F800000::little-32>>) == true

    for value <- ["2x", " 2", "2\n"] do
      assert {:error, %Skir.Error{}} = Skir.from_json(:int32, value)
    end

    assert {:error, %Skir.Error{reason: :invalid_type}} = Skir.to_json(:int32, 2.0)
  end

  test "proleptic Gregorian timestamps format min, epoch and max timestamps" do
    assert Skir.encode_json!(:timestamp, 0, format: :readable) ==
             "{\n  \"unix_millis\": 0,\n  \"formatted\": \"1970-01-01T00:00:00.000Z\"\n}"

    assert Skir.encode_json!(:timestamp, -8_640_000_000_000_000, format: :readable) ==
             "{\n  \"unix_millis\": -8640000000000000,\n  \"formatted\": \"-271821-04-20T00:00:00.000Z\"\n}"

    assert Skir.encode_json!(:timestamp, 8_640_000_000_000_000, format: :readable) ==
             "{\n  \"unix_millis\": 8640000000000000,\n  \"formatted\": \"+275760-09-13T00:00:00.000Z\"\n}"
  end

  test "cross-format unknowns drop cleanly and readable unknowns are ignored" do
    s_dense =
      Skir.decode_json!({:record, SampleStruct}, "[10, 0, \"hi\", 99]", unknown_fields: :preserve)

    assert Skir.encode_json!({:record, SampleStruct}, s_dense) == "[10,0,\"hi\",99]"

    assert Skir.encode_json!({:record, SampleStruct}, s_dense, format: :readable) ==
             "{\n  \"id\": 10,\n  \"name\": \"hi\"\n}"

    # Re-encoding dense unknowns to binary drops dense-only unknowns without raising
    s_bin = Skir.encode!({:record, SampleStruct}, s_dense)
    assert Skir.decode!({:record, SampleStruct}, s_bin) == %SampleStruct{id: 10, name: "hi"}

    # Readable JSON unknown keys and enum variants are ignored
    s_read =
      Skir.decode_json!(
        {:record, SampleStruct},
        ~s({"id": 5, "name": "ok", "future": 123}),
        unknown_fields: :preserve
      )

    assert s_read.__skir_unknown_fields__ == %{}
    assert Skir.decode_json!({:record, SampleEnum}, ~s({"kind": "msg"})) == {:msg, ""}

    e_read =
      Skir.decode_json!({:record, SampleEnum}, ~s("unrecognized"), unknown_fields: :preserve)

    assert e_read == :unknown
  end

  test "new_struct!, partial_struct!, index_by and TypeDescriptor round-trip" do
    assert_raise ArgumentError, fn -> Skir.new_struct!(SampleStruct, id: 1) end
    assert Skir.new_struct!(SampleStruct, id: 1, name: "a") == %SampleStruct{id: 1, name: "a"}
    assert Skir.partial_struct!(SampleStruct, id: 1) == %SampleStruct{id: 1, name: ""}
    assert_raise KeyError, fn -> Skir.partial_struct!(SampleStruct, bogus: 1) end

    first = %SampleStruct{id: 1, name: "first"}
    second = %SampleStruct{id: 1, name: "second"}
    assert Skir.index_by([first, second], [:id]) == %{1 => second}

    td_json = Skir.RPC.TypeDescriptor.to_json({:record, SampleStruct})
    {:ok, parsed_td} = Skir.RPC.TypeDescriptor.from_json(td_json)
    assert Skir.RPC.TypeDescriptor.to_json(parsed_td) == td_json
  end

  test "malformed wire inputs retain bounded structured failures" do
    for {type, input, reason} <- [
          {:bytes, "hex:zz", :invalid_bytes},
          {:bytes, "not base64!", :invalid_bytes},
          {:int32, :not_json, :invalid_json}
        ] do
      assert {:error, %Skir.Error{reason: ^reason}} = Skir.from_json(type, input)
    end

    huge = Integer.pow(2, 2048)
    assert Skir.encode!(:float64, huge) == <<"skir", 0xF1, 0x7FF0000000000000::little-64>>

    for {call, reason} <- [
          {fn -> Skir.to_json({:array, :int32}, [1, 2], max_nodes: 2) end, :node_limit},
          {fn -> Skir.decode({:array, :int32}, <<"skir", 0xF8, 1, 2>>, max_nodes: 2) end,
           :node_limit},
          {fn -> Skir.decode(:string, <<"skir", 0xF3, 0xEE>>) end, :invalid_length},
          {fn -> Skir.decode(:int32, <<"skir", 1, 2>>) end, :trailing_bytes},
          {fn -> Skir.decode_json(:int32, "1", max_bytes: 1) end, nil},
          {fn -> Skir.decode_json({:array, :int32}, "[]", max_bytes: 1) end, :byte_limit},
          {fn -> Skir.decode_json(:string, ~s("[\\\"\\\\]"), max_depth: 1) end, nil},
          {fn -> Skir.decode_json(:int32, "[[[0]]]", max_depth: 2) end, :depth_limit},
          {fn -> Skir.from_json({:array, :int32}, [1, 2], max_collection_length: 1) end,
           :collection_limit},
          {fn -> Skir.from_json(:int32, %{"one" => 1, "two" => 2}, max_collection_length: 1) end,
           :collection_limit},
          {fn -> Skir.decode({:array, :int32}, <<"skir", 1>>) end, :invalid_type}
        ] do
      result = call.()

      if reason,
        do: assert(match?({:error, %Skir.Error{reason: ^reason}}, result)),
        else: assert(match?({:ok, _}, result))
    end

    assert {:error, %Skir.Error{reason: :byte_limit}} = Skir.encode(:int32, 1, max_bytes: 4)

    for type <- [:int32, :int64, :hash64], {input, want} <- [{false, 0}, {true, 1}] do
      assert Skir.from_json!(type, input) == want
    end
  end

  test "BEAM non-finite atoms map to canonical IEEE bits and JSON strings" do
    for {type, marker, patterns} <- [
          {:float32, 0xF0,
           [
             {:nan, "NaN", <<0x7FC00000::little-32>>},
             {:infinity, "Infinity", <<0x7F800000::little-32>>},
             {:neg_infinity, "-Infinity", <<0xFF800000::little-32>>}
           ]},
          {:float64, 0xF1,
           [
             {:nan, "NaN", <<0x7FF8000000000000::little-64>>},
             {:infinity, "Infinity", <<0x7FF0000000000000::little-64>>},
             {:neg_infinity, "-Infinity", <<0xFFF0000000000000::little-64>>}
           ]}
        ],
        {value, json, bits} <- patterns do
      expected = "skir" <> <<marker>> <> bits
      assert Skir.encode!(type, value) == expected
      assert Skir.decode!(type, expected) == value
      assert Skir.to_json!(type, value) == json
      assert Skir.from_json!(type, json) == value
    end
  end
end
