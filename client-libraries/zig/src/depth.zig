const std = @import("std");
const decode_utils = @import("decode_utils.zig");
const serializers = @import("serializers.zig");

pub const DepthError = error{
    InvalidMaxNestingDepth,
    MaxNestingDepthExceeded,
    UnmatchedClosingDelimiter,
    UnterminatedJson,
    UnexpectedEndOfInput,
    InvalidWireType,
    NegativeLength,
    UnexpectedTrailingBytes,
};

/// Rejects JSON whose container nesting exceeds `max_nesting_depth`, without
/// recursive parsing. Scalars have depth 0; arrays and objects add one level,
/// even when empty. This is a depth check, not a full JSON validator.
pub fn expectJsonDepthWithinLimit(json_code: []const u8, max_nesting_depth: i32) DepthError!void {
    if (max_nesting_depth < 0) return error.InvalidMaxNestingDepth;
    const limit: usize = @intCast(max_nesting_depth);
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;

    for (json_code) |ch| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_string = false;
            }
        } else {
            switch (ch) {
                '"' => in_string = true,
                '[', '{' => {
                    depth += 1;
                    if (depth > limit) return error.MaxNestingDepthExceeded;
                },
                ']', '}' => {
                    if (depth == 0) return error.UnmatchedClosingDelimiter;
                    depth -= 1;
                },
                else => {},
            }
        }
    }

    if (in_string or depth != 0) return error.UnterminatedJson;
}

fn skipBytes(input: *[]const u8, count: usize) error{UnexpectedEndOfInput}!void {
    if (input.*.len < count) return error.UnexpectedEndOfInput;
    input.* = input.*[count..];
}

/// Checks Skir binary data positioned after the `"skir"` prefix.
/// Leaves `bytes` unchanged. Binary arrays and value-bearing enum wrappers add
/// one nesting level; scalar values have depth 0.
pub fn expectBinaryDepthWithinLimit(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    max_nesting_depth: i32,
) !void {
    if (max_nesting_depth < 0) return error.InvalidMaxNestingDepth;
    const limit: usize = @intCast(max_nesting_depth);
    var input: []const u8 = bytes;
    var remaining: std.ArrayList(i64) = .empty;
    defer remaining.deinit(allocator);
    try remaining.append(allocator, 1);

    while (remaining.items.len > 0) {
        const last_idx = remaining.items.len - 1;
        if (remaining.items[last_idx] == 0) {
            _ = remaining.pop();
            continue;
        }
        remaining.items[last_idx] -= 1;
        const wire = try decode_utils.readU8(&input);
        const children: i64 = switch (wire) {
            232, 236 => blk: {
                try skipBytes(&input, 2);
                break :blk 0;
            },
            233, 237, 240 => blk: {
                try skipBytes(&input, 4);
                break :blk 0;
            },
            234, 238, 239, 241 => blk: {
                try skipBytes(&input, 8);
                break :blk 0;
            },
            235 => blk: {
                try skipBytes(&input, 1);
                break :blk 0;
            },
            243, 245 => blk: {
                const length = try decode_utils.decodeNumber(&input);
                if (length < 0) return error.NegativeLength;
                const len_u64: u64 = @intCast(length);
                if (len_u64 > input.len) return error.UnexpectedEndOfInput;
                input = input[@intCast(len_u64)..];
                break :blk 0;
            },
            247, 251...254 => 1,
            248 => 2,
            249 => 3,
            250 => blk: {
                const count = try decode_utils.decodeNumber(&input);
                if (count < 0) return error.NegativeLength;
                break :blk count;
            },
            else => 0,
        };
        if (wire >= 246 and wire <= 254) {
            if (remaining.items.len > limit) return error.MaxNestingDepthExceeded;
        }
        if (children > 0) {
            try remaining.append(allocator, children);
        }
    }

    if (input.len != 0) return error.UnexpectedTrailingBytes;
}

// =============================================================================
// Unit tests
// =============================================================================

test "JSON depth counts containers rather than scalar values" {
    for ([_][]const u8{ "0", "true", "null", "\"text\"" }) |json| {
        try expectJsonDepthWithinLimit(json, 0);
    }
    for ([_][]const u8{ "[]", "{}", "[0]", "{\"key\":0}", "[0,1,2]" }) |json| {
        try expectJsonDepthWithinLimit(json, 1);
        try std.testing.expectError(error.MaxNestingDepthExceeded, expectJsonDepthWithinLimit(json, 0));
    }
    for ([_][]const u8{ "[[0]]", "{\"key\":[]}", "[{},[]]" }) |json| {
        try expectJsonDepthWithinLimit(json, 2);
        try std.testing.expectError(error.MaxNestingDepthExceeded, expectJsonDepthWithinLimit(json, 1));
    }
}

test "JSON depth rejects malformed inputs" {
    for ([_][]const u8{ "]", "}", "[0]]", "\"unterminated", "[0", "{\"k\":0" }) |json| {
        try std.testing.expect(expectJsonDepthWithinLimit(json, 10) == error.UnmatchedClosingDelimiter or
            expectJsonDepthWithinLimit(json, 10) == error.UnterminatedJson);
    }
}

test "JSON strings ignore delimiters and handle escaped quotes and backslashes" {
    const allocator = std.testing.allocator;
    const value = "[{]}\"\\\"\\\\";
    const str_ser = comptime serializers.stringSerializer();
    const arr_ser = comptime serializers.arraySerializer(str_ser);

    const str_json = try str_ser.serialize(allocator, value, .{});
    defer allocator.free(str_json);
    try expectJsonDepthWithinLimit(str_json, 0);

    const arr_json = try arr_ser.serialize(allocator, &[_][]const u8{value}, .{});
    defer allocator.free(arr_json);
    try expectJsonDepthWithinLimit(arr_json, 1);

    try expectJsonDepthWithinLimit("{\"[\\\"{\":0}", 1);

    const nested = try std.fmt.allocPrint(allocator, "[{s},[]]", .{str_json});
    defer allocator.free(nested);
    try std.testing.expectError(error.MaxNestingDepthExceeded, expectJsonDepthWithinLimit(nested, 1));
}

test "binary depth counts arrays including empty arrays" {
    const allocator = std.testing.allocator;
    const int_ser = comptime serializers.int32Serializer();
    const scalar = try int_ser.serialize(allocator, 42, .{ .format = .binary });
    defer allocator.free(scalar);
    try expectBinaryDepthWithinLimit(allocator, scalar[4..], 0);

    const list_ser = comptime serializers.arraySerializer(int_ser);
    const lists = [_][]const i32{
        &.{},
        &.{0},
        &.{ 0, 1 },
        &.{ 0, 1, 2 },
        &.{ 0, 1, 2, 3 },
    };
    for (lists) |values| {
        const bytes = try list_ser.serialize(allocator, values, .{ .format = .binary });
        defer allocator.free(bytes);
        try expectBinaryDepthWithinLimit(allocator, bytes[4..], 1);
        try std.testing.expectError(error.MaxNestingDepthExceeded, expectBinaryDepthWithinLimit(allocator, bytes[4..], 0));
    }

    const nested_ser = comptime serializers.arraySerializer(list_ser);
    const empty_inner = [_][]const i32{&.{}};
    const non_empty_inner = [_][]const i32{&.{0}};
    for ([_][]const []const i32{ &empty_inner, &non_empty_inner }) |values| {
        const bytes = try nested_ser.serialize(allocator, values, .{ .format = .binary });
        defer allocator.free(bytes);
        try expectBinaryDepthWithinLimit(allocator, bytes[4..], 2);
        try std.testing.expectError(error.MaxNestingDepthExceeded, expectBinaryDepthWithinLimit(allocator, bytes[4..], 1));
    }
}

test "binary skips scalar payloads rather than interpreting them as nesting" {
    const allocator = std.testing.allocator;
    const payloads = [_][]u8{
        try serializers.int32Serializer().serialize(allocator, -1, .{ .format = .binary }),
        try serializers.int32Serializer().serialize(allocator, -1000, .{ .format = .binary }),
        try serializers.int32Serializer().serialize(allocator, std.math.minInt(i32), .{ .format = .binary }),
        try serializers.int32Serializer().serialize(allocator, 1000, .{ .format = .binary }),
        try serializers.int32Serializer().serialize(allocator, std.math.maxInt(i32), .{ .format = .binary }),
        try serializers.int64Serializer().serialize(allocator, std.math.minInt(i64), .{ .format = .binary }),
        try serializers.hash64Serializer().serialize(allocator, std.math.maxInt(u64), .{ .format = .binary }),
        try serializers.float32Serializer().serialize(allocator, 1.5, .{ .format = .binary }),
        try serializers.float64Serializer().serialize(allocator, 1.5, .{ .format = .binary }),
        try serializers.stringSerializer().serialize(allocator, "[[[{", .{ .format = .binary }),
        try serializers.bytesSerializer().serialize(allocator, &[_]u8{ 247, 250 }, .{ .format = .binary }),
    };
    defer for (payloads) |p| allocator.free(p);

    for (payloads) |payload| {
        try expectBinaryDepthWithinLimit(allocator, payload[4..], 0);
    }
}

test "binary enum wrappers add nesting levels" {
    const allocator = std.testing.allocator;
    for ([_]u8{ 251, 252, 253, 254 }) |wire| {
        const buf = [_]u8{ wire, 247, 0 };
        try expectBinaryDepthWithinLimit(allocator, &buf, 2);
        try std.testing.expectError(error.MaxNestingDepthExceeded, expectBinaryDepthWithinLimit(allocator, &buf, 1));
    }
}

test "depth checks are iterative for deeply nested inputs" {
    const allocator = std.testing.allocator;
    const depth: usize = 10000;

    const json = try allocator.alloc(u8, depth * 2 + 1);
    defer allocator.free(json);
    @memset(json[0..depth], '[');
    json[depth] = '0';
    @memset(json[depth + 1 ..], ']');
    try expectJsonDepthWithinLimit(json, @intCast(depth));
    try std.testing.expectError(error.MaxNestingDepthExceeded, expectJsonDepthWithinLimit(json, @intCast(depth - 1)));

    const binary = try allocator.alloc(u8, depth + 1);
    defer allocator.free(binary);
    @memset(binary[0..depth], 247);
    binary[depth] = 0;
    try expectBinaryDepthWithinLimit(allocator, binary, @intCast(depth));
    try std.testing.expectError(error.MaxNestingDepthExceeded, expectBinaryDepthWithinLimit(allocator, binary, @intCast(depth - 1)));
}

test "negative depth limits are rejected internally" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidMaxNestingDepth, expectJsonDepthWithinLimit("0", -1));
    try std.testing.expectError(error.InvalidMaxNestingDepth, expectBinaryDepthWithinLimit(allocator, &[_]u8{0}, -1));
}

test "binary trailing and truncated inputs are rejected" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnexpectedTrailingBytes, expectBinaryDepthWithinLimit(allocator, &[_]u8{ 0, 0 }, 0));
    try std.testing.expectError(error.UnexpectedEndOfInput, expectBinaryDepthWithinLimit(allocator, &.{}, 0));
    try std.testing.expectError(error.UnexpectedEndOfInput, expectBinaryDepthWithinLimit(allocator, &[_]u8{247}, 1));
}

test "Serializer.deserialize enforces depth limits in JSON and binary formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const inner_ser = comptime serializers.arraySerializer(serializers.int32Serializer());
    const outer_ser = comptime serializers.arraySerializer(inner_ser);
    const inner = [_]i32{42};
    const value = [_][]const i32{&inner};

    const json = try outer_ser.serialize(alloc, &value, .{ .format = .denseJson });
    const binary = try outer_ser.serialize(alloc, &value, .{ .format = .binary });

    for ([_]bool{ false, true }) |keep| {
        for ([_][]const u8{ json, binary }) |payload| {
            const got = try outer_ser.deserialize(alloc, payload, .{
                .keepUnrecognizedValues = keep,
                .maxNestingDepth = 2,
            });
            try std.testing.expectEqual(@as(usize, 1), got.len);
            try std.testing.expectEqual(@as(usize, 1), got[0].len);
            try std.testing.expectEqual(@as(i32, 42), got[0][0]);

            try std.testing.expectError(
                error.MaxNestingDepthExceeded,
                outer_ser.deserialize(alloc, payload, .{
                    .keepUnrecognizedValues = keep,
                    .maxNestingDepth = 1,
                }),
            );
        }
    }
}

test "Serializer.deserialize negative depth limits disable checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const ser = serializers.arraySerializer(serializers.int32Serializer());
    const value = [_]i32{42};
    const json = try ser.serialize(alloc, &value, .{ .format = .denseJson });
    const binary = try ser.serialize(alloc, &value, .{ .format = .binary });

    for ([_]i32{ -1, -2 }) |limit| {
        for ([_][]const u8{ json, binary }) |payload| {
            const got = try ser.deserialize(alloc, payload, .{ .maxNestingDepth = limit });
            try std.testing.expectEqual(@as(usize, 1), got.len);
            try std.testing.expectEqual(@as(i32, 42), got[0]);
        }
    }
}

test "Serializer.deserialize zero depth allows scalars and rejects containers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const int_ser = comptime serializers.int32Serializer();
    const int_bin = try int_ser.serialize(alloc, 42, .{ .format = .binary });
    for ([_][]const u8{ "42", int_bin }) |payload| {
        try std.testing.expectEqual(@as(i32, 42), try int_ser.deserialize(alloc, payload, .{ .maxNestingDepth = 0 }));
    }

    const arr_ser = comptime serializers.arraySerializer(int_ser);
    const empty_bin = try arr_ser.serialize(alloc, &.{}, .{ .format = .binary });
    for ([_][]const u8{ "[]", empty_bin }) |payload| {
        try std.testing.expectError(
            error.MaxNestingDepthExceeded,
            arr_ser.deserialize(alloc, payload, .{ .maxNestingDepth = 0 }),
        );
    }
}
