defmodule Skir.E2ETest do
  use ExUnit.Case, async: true

  alias Skir.Generated.{
    ConstantsSkir,
    EnumsSkir,
    MethodsSkir,
    QuestCollectionSkir,
    SchemaChangeSkir,
    StructsSkir
  }

  alias Skir.Generated.External.Gepheum.SkirFantasyGameExample.Items.LootSkir

  test "struct new requires all fields while partial defaults omitted fields" do
    assert_raise ArgumentError, fn -> StructsSkir.Point.new(x: 10) end
    p = StructsSkir.Point.new(x: 10, y: 20)
    assert p == %StructsSkir.Point{x: 10, y: 20}
    assert StructsSkir.Point.partial(x: 10) == %StructsSkir.Point{x: 10, y: 0}
    assert StructsSkir.Point.default() == %StructsSkir.Point{x: 0, y: 0}
    assert_raise KeyError, fn -> StructsSkir.Point.partial(bogus: 1) end

    # 0-field structs work with 0 args in both new/0 and partial/0
    assert StructsSkir.Foo.Zoo.new() == StructsSkir.Foo.Zoo.default()
    assert StructsSkir.Foo.Zoo.partial() == StructsSkir.Foo.Zoo.default()
  end

  test "keyword-named structs, fields and enums round-trip across dense JSON, readable JSON and binary" do
    t =
      StructsSkir.True.new(
        self: [StructsSkir.True.partial()],
        to_frozen: true,
        to_mutable: false,
        and: true
      )

    assert t.and == true
    assert StructsSkir.True.decode!(StructsSkir.True.encode!(t)) == t
    assert StructsSkir.True.decode_json!(StructsSkir.True.encode_json!(t)) == t
    assert StructsSkir.True.decode_json!(StructsSkir.True.encode_json!(t, format: :readable)) == t
    assert EnumsSkir.Weekday.decode_json!("\"sunday\"") == :sunday
  end

  test "mutually recursive structs normalize defaults and round-trip identically across all formats" do
    leaf = StructsSkir.RecA.partial()

    root =
      StructsSkir.RecA.partial(b: StructsSkir.RecB.partial(a: leaf, a_list: [nil, leaf]))

    assert StructsSkir.RecA.unwrap_a(root) == StructsSkir.RecA.default()
    assert StructsSkir.RecA.unwrap_b(leaf) == StructsSkir.RecB.default()

    assert StructsSkir.RecA.decode_json!(StructsSkir.RecA.encode_json!(root)) == root

    assert StructsSkir.RecA.decode_json!(StructsSkir.RecA.encode_json!(root, format: :readable)) ==
             root

    assert StructsSkir.RecA.decode!(StructsSkir.RecA.encode!(root)) == root
  end

  test "nested records with identical names resolve and round-trip" do
    deep =
      StructsSkir.NameCollision.Foo.Foo.Foo.partial(
        x: 7,
        top_level_foo: StructsSkir.NameCollision.Foo.partial()
      )

    mid = StructsSkir.NameCollision.Foo.Foo.new(foo: deep)
    top = StructsSkir.NameCollision.Foo.new(foo: mid)

    assert StructsSkir.NameCollision.Foo.decode!(StructsSkir.NameCollision.Foo.encode!(top)) ==
             top
  end

  test "keyed arrays support all key types and last-wins duplicate keys" do
    item1 =
      StructsSkir.Item.new(
        bool: true,
        string: "dup",
        int32: 7,
        int64: 9_007_199_254_740_993,
        user: StructsSkir.Item.User.new(id: "u1"),
        weekday: :monday,
        bytes: <<1, 2>>,
        timestamp: 1_000
      )

    item2 = %{item1 | int32: 99}

    items =
      StructsSkir.Items.partial(
        array_with_bool_key: [item1, item2],
        array_with_string_key: [item1, item2],
        array_with_int32_key: [item1, item2],
        array_with_int64_key: [item1, item2],
        array_with_wrapper_key: [item1, item2],
        array_with_enum_key: [item1, item2],
        array_with_bytes_key: [item1, item2],
        array_with_timestamp_key: [item1, item2]
      )

    assert StructsSkir.Items.index_array_with_string_key(items) == %{"dup" => item2}
    assert StructsSkir.Items.index_array_with_int32_key(items) == %{7 => item1, 99 => item2}

    assert StructsSkir.Items.index_array_with_int64_key(items) == %{
             9_007_199_254_740_993 => item2
           }

    assert StructsSkir.Items.index_array_with_wrapper_key(items) == %{"u1" => item2}
    assert StructsSkir.Items.index_array_with_enum_key(items) == %{monday: item2}
    assert StructsSkir.Items.index_array_with_bytes_key(items) == %{<<1, 2>> => item2}
    assert StructsSkir.Items.index_array_with_timestamp_key(items) == %{1_000 => item2}
  end

  test "constants and external @gepheum/skir-fantasy-game-example dependencies work" do
    assert ConstantsSkir.one_timestamp_const() == 1_703_984_028_000
    assert ConstantsSkir.one_single_quoted_string_const() == ~s("Foo")
    assert {:array, items} = ConstantsSkir.one_constant_const()
    assert length(items) == 4

    potion = LootSkir.minor_health_potion_const()
    assert potion.name == "Minor Health Potion"

    qc = QuestCollectionSkir.QuestCollection.new(collection_name: "Main", quests: [])

    assert QuestCollectionSkir.QuestCollection.decode!(
             QuestCollectionSkir.QuestCollection.encode!(qc)
           ) == qc
  end

  test "schema evolution preserves and drops fields/variants accurately" do
    before =
      SchemaChangeSkir.RemovalBefore.new(
        a: "dropped",
        b: "kept",
        es: [:c, :d, {:e, "wrapped"}]
      )

    after_val =
      SchemaChangeSkir.RemovalAfter.decode!(SchemaChangeSkir.RemovalBefore.encode!(before))

    assert after_val.b == "kept"
    assert after_val.es == [:c, :unknown, :unknown]
  end

  test "generated SkirRPC methods (including keyword-named method True) dispatch end-to-end" do
    service =
      Skir.RPC.Service.new()
      |> MethodsSkir.add_my_procedure(fn point, _meta ->
        {:ok, {:number, point.x + point.y * 1.0}}
      end)
      |> MethodsSkir.add_with_explicit_number(fn points, _meta ->
        if points == [], do: {:ok, nil}, else: {:ok, {:number, length(points) * 1.0}}
      end)
      |> MethodsSkir.add_true(fn s, _meta ->
        {:ok, String.upcase(s)}
      end)

    assert length(MethodsSkir.methods()) == 6
    assert %Skir.Method{} = MethodsSkir.my_procedure_method()
    assert %Skir.ResponseStreamingMethod{number: 78_902} = MethodsSkir.watch_points_method()
    assert %Skir.RequestStreamingMethod{number: 78_903} = MethodsSkir.upload_points_method()
    assert %Skir.BidiStreamingMethod{number: 78_904} = MethodsSkir.transform_points_method()

    transport = fn method, url, _headers, body, _opts ->
      payload =
        case method do
          :post -> body
          :get -> url |> URI.parse() |> Map.fetch!(:query) |> URI.decode()
        end

      raw = Skir.RPC.Service.handle_request(service, payload, %{})

      {:ok,
       %{status: raw.status_code, headers: [{"content-type", raw.content_type}], body: raw.data}}
    end

    client = Skir.RPC.ServiceClient.new!("http://example.test/rpc", transport: transport)

    assert MethodsSkir.my_procedure!(client, StructsSkir.Point.new(x: 2, y: 3)) == {:number, 5.0}
    assert MethodsSkir.with_explicit_number!(client, []) == nil
    assert MethodsSkir.true_!(client, "elixir", http_method: :get) == "ELIXIR"
  end
end
