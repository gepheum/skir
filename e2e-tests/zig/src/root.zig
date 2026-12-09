// Root module for the e2e test build. Imports generated skirout files to
// verify that the generated code compiles successfully.
const std = @import("std");
const structs = @import("skirout/structs.zig");

pub const skirout_constants = @import("skirout/constants.zig");
pub const skirout_enums = @import("skirout/enums.zig");
pub const skirout_full_name = @import("skirout/full_name.zig");
pub const skirout_methods = @import("skirout/methods.zig");
pub const skirout_ownership = @import("skirout/ownership.zig");
pub const skirout_quest_collection = @import("skirout/quest_collection.zig");
pub const skirout_reflection = @import("skirout/reflection.zig");
pub const skirout_schema_change = @import("skirout/schema_change.zig");
pub const skirout_service_user = @import("skirout/service_user.zig");
pub const skirout_service = @import("skirout/service.zig");
pub const skirout_shapes = @import("skirout/shapes.zig");
pub const skirout_structs = @import("skirout/structs.zig");
pub const skirout_user = @import("skirout/user.zig");
pub const skirout_vehicles_car = @import("skirout/vehicles/car.zig");
pub const skirout_external_fantasy_game =
    @import("skirout/external/gepheum/skir_fantasy_game_example/fantasy_game.zig");
pub const skirout_external_fantasy_game_items_loot =
    @import("skirout/external/gepheum/skir_fantasy_game_example/items/loot.zig");
pub const skirout_external_goldens =
    @import("skirout/external/gepheum/skir_golden_tests/goldens.zig");
pub const skir_client = @import("skir_client");

test "structs keyed array findByKeyOrDefault" {
    var keyed = structs.Items.default.array_with_bool_key;
    const value = try keyed.findByKeyOrDefault(true);
    try std.testing.expect(!value.bool);
}

test "structs simple value construction" {
    const point = structs.Point{
        .x = 12,
        .y = 34,
    };
    try std.testing.expectEqual(@as(i32, 12), point.x);
    try std.testing.expectEqual(@as(i32, 34), point.y);
}

test "structs nested value construction" {
    const triangle = structs.Triangle{
        .color = structs.Color{ .r = 1, .g = 2, .b = 3 },
        .points = &.{
            .{ .x = 0, .y = 0 },
            .{ .x = 1, .y = 0 },
            .{ .x = 0, .y = 1 },
        },
    };
    try std.testing.expectEqual(@as(i32, 2), triangle.color.g);
    try std.testing.expectEqual(@as(usize, 3), triangle.points.len);
}

test "structs serialize to readable json" {
    const point = structs.Point{ .x = 7, .y = 9 };
    const json = try structs.Point.serializer().serialize(
        std.testing.allocator,
        point,
        .{ .format = .readableJson },
    );
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"y\"") != null);
}

test "enums obtain variant and kind" {
    const weekday: skirout_enums.Weekday = .Sunday;
    try std.testing.expect(weekday.kind() == .Sunday);
}

test "generated types support clone" {
    const point = structs.Point{ .x = 12, .y = 34 };
    const cloned_point = try point.clone(std.testing.allocator);
    try std.testing.expectEqual(@as(i32, 12), cloned_point.x);
    try std.testing.expectEqual(@as(i32, 34), cloned_point.y);

    const weekday: skirout_enums.Weekday = .Sunday;
    const cloned_weekday = try weekday.clone(std.testing.allocator);
    try std.testing.expect(cloned_weekday.kind() == .Sunday);
}

test "constants access values" {
    try std.testing.expectEqual(@as(i64, 9223372036854775807), skirout_constants.large_int64_const);
    try std.testing.expectEqual(@as(i64, 1703984028000), skirout_constants.one_timestamp_const.unix_millis);
    try std.testing.expectEqualStrings("\"Foo\"", skirout_constants.one_single_quoted_string_const);
    try std.testing.expectEqual(@as(i32, 255), skirout_constants.one_triangle_const.color.r);
    try std.testing.expectEqual(@as(usize, 3), skirout_constants.one_triangle_const.corners.len);

    const one_json = skirout_constants.one_constant_const();
    _ = one_json;
}

test "methods access values" {
    const procedure = skirout_methods.my_procedure_method();
    try std.testing.expectEqualStrings("MyProcedure", procedure.name);
    try std.testing.expectEqual(@as(i64, 674706602), procedure.number);

    const explicit = skirout_methods.with_explicit_number_method();
    try std.testing.expectEqualStrings("WithExplicitNumber", explicit.name);
    try std.testing.expectEqual(@as(i64, 3), explicit.number);

    const true_method = skirout_methods.true_method();
    try std.testing.expectEqualStrings("True", true_method.name);
    try std.testing.expectEqual(@as(i64, 78901), true_method.number);

    const watch: skir_client.ResponseStreamingMethod([]const u8, skirout_structs.Point) = skirout_methods.watch_points_method();
    try std.testing.expectEqual(@as(i64, 78902), watch.number);
    try std.testing.expect(!@TypeOf(watch).request_stream);
    try std.testing.expect(@TypeOf(watch).response_stream);

    const upload: skir_client.RequestStreamingMethod(skirout_structs.Point, skirout_enums.JsonValue) = skirout_methods.upload_points_method();
    try std.testing.expectEqual(@as(i64, 78903), upload.number);
    try std.testing.expect(@TypeOf(upload).request_stream);
    try std.testing.expect(!@TypeOf(upload).response_stream);

    const transform: skir_client.BidiStreamingMethod(skirout_structs.Point, ?skirout_enums.JsonValue) = skirout_methods.transform_points_method();
    try std.testing.expectEqual(@as(i64, 78904), transform.number);
    try std.testing.expect(@TypeOf(transform).request_stream);
    try std.testing.expect(@TypeOf(transform).response_stream);
}

test "bug 1: integer and container decoders do not panic on out-of-range inputs" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(std.math.maxInt(i32), try skir_client.int32Serializer().deserialize(alloc, "9999999999999", .{}));
    try std.testing.expectEqual(std.math.minInt(i32), try skir_client.int32Serializer().deserialize(alloc, "-9999999999999", .{}));
    try std.testing.expectEqual(@as(i32, 0), try skir_client.int32Serializer().deserialize(alloc, "\"NaN\"", .{}));
    try std.testing.expectEqual(std.math.maxInt(i32), try skir_client.int32Serializer().deserialize(alloc, "\"Infinity\"", .{}));
    try std.testing.expectEqual(std.math.minInt(i32), try skir_client.int32Serializer().deserialize(alloc, "\"-Infinity\"", .{}));

    try std.testing.expectEqual(std.math.maxInt(i64), try skir_client.int64Serializer().deserialize(alloc, "1e30", .{}));
    try std.testing.expectEqual(std.math.minInt(i64), try skir_client.int64Serializer().deserialize(alloc, "-1e30", .{}));
    try std.testing.expectEqual(@as(i64, 0), try skir_client.int64Serializer().deserialize(alloc, "\"NaN\"", .{}));

    try std.testing.expectEqual(std.math.maxInt(u64), try skir_client.hash64Serializer().deserialize(alloc, "1e30", .{}));
    try std.testing.expectEqual(@as(u64, 0), try skir_client.hash64Serializer().deserialize(alloc, "-1e30", .{}));
    try std.testing.expectEqual(@as(u64, 0), try skir_client.hash64Serializer().deserialize(alloc, "\"NaN\"", .{}));

    const arr_s = skir_client.arraySerializer(skir_client.int32Serializer());
    try std.testing.expectError(error.InvalidWireType, arr_s.deserialize(alloc, "skir\x01", .{}));
    try std.testing.expectError(error.InvalidWireType, arr_s.deserialize(alloc, "skir\xff", .{}));
    try std.testing.expectError(error.InvalidWireType, arr_s.deserialize(alloc, "skir\xfa\xeb\xff", .{}));
    try std.testing.expectError(error.InvalidWireType, skir_client.stringSerializer().deserialize(alloc, "skir\xf3\xeb\xff", .{}));
    try std.testing.expectError(error.InvalidWireType, skir_client.bytesSerializer().deserialize(alloc, "skir\xf5\xeb\xff", .{}));
}

test "bug 2: int64 and hash64 decode float32 and float64 wire tags and consume payload bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const f64_bytes = try skir_client.float64Serializer().serialize(alloc, 42.0, .{ .format = .binary });
    try std.testing.expectEqual(@as(i64, 42), try skir_client.int64Serializer().deserialize(alloc, f64_bytes, .{}));
    try std.testing.expectEqual(@as(u64, 42), try skir_client.hash64Serializer().deserialize(alloc, f64_bytes, .{}));

    const f32_arr_bytes = try skir_client.arraySerializer(skir_client.float32Serializer()).serialize(
        alloc,
        &.{ 10.0, 20.0 },
        .{ .format = .binary },
    );
    const i64_arr = try skir_client.arraySerializer(skir_client.int64Serializer()).deserialize(alloc, f32_arr_bytes, .{});
    try std.testing.expectEqualSlices(i64, &.{ 10, 20 }, i64_arr);
}

test "bug 4: enum wrapper binary keep_unrecognized, variant 0 unknown, and removed variants dropped in JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Variant 0 with keepUnrecognizedValues = true must stay Unknown(null)
    const e0_json = try skirout_schema_change.EnumAfter.serializer().deserialize(alloc, "0", .{ .keepUnrecognizedValues = true });
    try std.testing.expect(e0_json == .Unknown and e0_json.Unknown == null);
    const e0_bin = try skirout_schema_change.EnumAfter.serializer().deserialize(alloc, "skir\x00", .{ .keepUnrecognizedValues = true });
    try std.testing.expect(e0_bin == .Unknown and e0_bin.Unknown == null);

    // Removed variant numbers in JSON must be dropped even when keepUnrecognizedValues = true
    const before = skirout_schema_change.RemovalBefore{
        .a = "AA",
        .b = "BB",
        .es = &.{
            .C,
            .D,
            .{ .E = "EE" },
        },
    };
    const before_json = try skirout_schema_change.RemovalBefore.serializer().serialize(alloc, before, .{});
    const after_val = try skirout_schema_change.RemovalAfter.serializer().deserialize(alloc, before_json, .{ .keepUnrecognizedValues = true });
    const after_json = try skirout_schema_change.RemovalAfter.serializer().serialize(alloc, after_val, .{});
    const round_trip = try skirout_schema_change.RemovalBefore.serializer().deserialize(alloc, after_json, .{ .keepUnrecognizedValues = true });
    try std.testing.expectEqual(@as(usize, 3), round_trip.es.len);
    try std.testing.expect(round_trip.es[0] == .C);
    try std.testing.expect(round_trip.es[1] == .Unknown);
    try std.testing.expect(round_trip.es[2] == .Unknown);

    // Wrapper variant binary decode forwards keepUnrecognizedValues to wrapped payload
    const my_enum_Keep = try skirout_external_goldens.MyEnum.serializer().deserialize(
        alloc,
        "skir\xfe\xfa\x05\x01\x01\x01\x02\x02",
        .{ .keepUnrecognizedValues = true },
    );
    const reencoded = try skirout_external_goldens.MyEnum.serializer().serialize(alloc, my_enum_Keep, .{ .format = .binary });
    try std.testing.expectEqualSlices(u8, "skir\xfe\xfa\x05\x01\x01\x01\x00\x02", reencoded);
}

test "bug 5: typeDescriptor asJson deduplicates records by module_path:qualified_name" {
    const alloc = std.testing.allocator;
    const user_td_a = skirout_user.User.serializer().typeDescriptor();
    const user_td_b = skirout_service_user.User.serializer().typeDescriptor();

    const enum_td_a: skir_client.TypeDescriptor = .{
        .enum_record = .{
            .name = "Status",
            .qualified_name = "Status",
            .module_path = "mod_a.skir",
            .variants = &.{},
        },
    };
    const enum_td_b: skir_client.TypeDescriptor = .{
        .enum_record = .{
            .name = "Status",
            .qualified_name = "Status",
            .module_path = "mod_b.skir",
            .variants = &.{},
        },
    };

    const fields = [_]skir_client.StructField{
        .{ .name = "u1", .number = 0, .field_type = &user_td_a },
        .{ .name = "u2", .number = 1, .field_type = &user_td_b },
        .{ .name = "s1", .number = 2, .field_type = &enum_td_a },
        .{ .name = "s2", .number = 3, .field_type = &enum_td_b },
    };
    const holder_td: skir_client.TypeDescriptor = .{
        .struct_record = .{
            .name = "Holder",
            .qualified_name = "Holder",
            .module_path = "holder.skir",
            .fields = &fields,
        },
    };

    const json = try holder_td.asJson(alloc);
    defer alloc.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"id\": \"user.skir:User\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"id\": \"service_user.skir:User\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"id\": \"service_user.skir:SubscriptionStatus\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"id\": \"mod_a.skir:Status\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"id\": \"mod_b.skir:Status\"") != null);
}

test "bug 6: struct unrecognized fields are only preserved in their original format" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Point has fields x=0, y=1 (no trailing removed slots).
    const from_json = try structs.Point.serializer().deserialize(alloc, "[10,20,99]", .{ .keepUnrecognizedValues = true });
    const re_json = try structs.Point.serializer().serialize(alloc, from_json, .{ .format = .denseJson });
    try std.testing.expectEqualStrings("[10,20,99]", re_json);
    const to_bin = try structs.Point.serializer().serialize(alloc, from_json, .{ .format = .binary });
    try std.testing.expectEqualSlices(u8, "skir\xf8\x0a\x14", to_bin);

    const from_bin = try structs.Point.serializer().deserialize(alloc, "skir\xf9\x0a\x14\x63", .{ .keepUnrecognizedValues = true });
    const re_bin = try structs.Point.serializer().serialize(alloc, from_bin, .{ .format = .binary });
    try std.testing.expectEqualSlices(u8, "skir\xf9\x0a\x14\x63", re_bin);
    const to_json = try structs.Point.serializer().serialize(alloc, from_bin, .{ .format = .denseJson });
    try std.testing.expectEqualStrings("[10,20]", to_json);
}

test "bug 8: timestamp readable JSON omits formatted string for dates outside 0000..9999 without panicking" {
    const alloc = std.testing.allocator;
    const min_ts = skir_client.Timestamp{ .unix_millis = -8_640_000_000_000_000 };
    const min_json = try skir_client.timestampSerializer().serialize(alloc, min_ts, .{ .format = .readableJson });
    defer alloc.free(min_json);
    try std.testing.expectEqualStrings("{\n  \"unix_millis\": -8640000000000000\n}", min_json);

    const max_ts = skir_client.Timestamp{ .unix_millis = 8_640_000_000_000_000 };
    const max_json = try skir_client.timestampSerializer().serialize(alloc, max_ts, .{ .format = .readableJson });
    defer alloc.free(max_json);
    try std.testing.expectEqualStrings("{\n  \"unix_millis\": 8640000000000000\n}", max_json);
}

test "typeDescriptorFromJson rejects malformed JSON types without panicking" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.InvalidTypeDescriptor, skir_client.typeDescriptorFromJson(alloc, "123"));
    try std.testing.expectError(error.InvalidTypeDescriptor, skir_client.typeDescriptorFromJson(alloc, "{\"type\": 123, \"records\": 456}"));
    try std.testing.expectError(
        error.InvalidTypeDescriptor,
        skir_client.typeDescriptorFromJson(
            alloc,
            "{\"type\":{\"kind\":\"record\",\"value\":\"foo.skir:Bar\"},\"records\":[{\"kind\":\"struct\",\"id\":\"foo.skir:Bar\",\"removed_numbers\":[9999999999999]}]}",
        ),
    );
}

test "StructAdapter, EnumAdapter, and Serializer reject invalid wire tags and trailing bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try std.testing.expectError(error.InvalidWireType, structs.Point.serializer().deserialize(alloc, "skir\x01", .{}));
    try std.testing.expectError(error.InvalidWireType, skirout_enums.Weekday.serializer().deserialize(alloc, "skir\xff", .{}));
    try std.testing.expectError(error.UnexpectedTrailingBytes, skir_client.int32Serializer().deserialize(alloc, "skir\x01\x02", .{}));
}

test "cross-width float and bool binary decode and invalid UTF-8 scrubbing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const f64_bytes = try skir_client.float64Serializer().serialize(alloc, 2.5, .{ .format = .binary });
    const f32_val = try skir_client.float32Serializer().deserialize(alloc, f64_bytes, .{});
    try std.testing.expectEqual(@as(f32, 2.5), f32_val);

    const f32_bytes = try skir_client.float32Serializer().serialize(alloc, 2.5, .{ .format = .binary });
    const f64_val = try skir_client.float64Serializer().deserialize(alloc, f32_bytes, .{});
    try std.testing.expectEqual(@as(f64, 2.5), f64_val);

    const half_bytes = try skir_client.float32Serializer().serialize(alloc, 0.5, .{ .format = .binary });
    const bool_val = try skir_client.boolSerializer().deserialize(alloc, half_bytes, .{});
    try std.testing.expect(bool_val);

    const bad_utf8 = try skir_client.stringSerializer().deserialize(alloc, "skir\xf3\x03a\xffb", .{});
    try std.testing.expectEqualStrings("a\xef\xbf\xbdb", bad_utf8);
}

test "KeyedArray supports string keys and keeps first match on duplicate keys" {
    const alloc = std.testing.allocator;
    const Item = struct {
        id: []const u8,
        val: i32,
    };
    const Spec = struct {
        pub const Value = Item;
        pub const Key = []const u8;
        pub const default_value = Item{ .id = "", .val = 0 };
        pub const key_extractor = "id";
        pub fn getKey(item: Item) []const u8 {
            return item.id;
        }
    };
    var items = [_]Item{
        .{ .id = "dup", .val = 10 },
        .{ .id = "dup", .val = 20 },
    };
    var ka = skir_client.KeyedArray(Spec).init(alloc, &items);
    defer ka.deinit();
    const found = (try ka.findByKey("dup")).?;
    try std.testing.expectEqual(@as(i32, 10), found.val);
}
