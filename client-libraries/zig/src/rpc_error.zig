const std = @import("std");
const headers_mod = @import("headers.zig");
const serializer_mod = @import("serializer.zig");
const type_descriptor = @import("type_descriptor.zig");

pub const Headers = headers_mod.Headers;
const TypeDescriptor = type_descriptor.TypeDescriptor;

/// Canonical error status codes for SkirRPC, aligned 1:1 with the 16 non-OK
/// gRPC status codes (`1` through `16`).
pub const RpcErrorCode = enum(u8) {
    cancelled = 1,
    unknown = 2,
    invalid_argument = 3,
    deadline_exceeded = 4,
    not_found = 5,
    already_exists = 6,
    permission_denied = 7,
    resource_exhausted = 8,
    failed_precondition = 9,
    aborted = 10,
    out_of_range = 11,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    data_loss = 15,
    unauthenticated = 16,

    /// Returns the numeric wire status code (`1`..`16`).
    pub fn wireNumber(self: RpcErrorCode) u8 {
        return @intFromEnum(self);
    }

    /// Parses a numeric wire status code (`1`..`16`) into an `RpcErrorCode`, or `null` if out of range.
    pub fn fromWireNumber(num: i64) ?RpcErrorCode {
        if (num < 1 or num > 16) return null;
        return @enumFromInt(@as(u8, @intCast(num)));
    }

    /// Returns the canonical lowercase wire string name (e.g. `"not_found"`).
    pub fn asStr(self: RpcErrorCode) []const u8 {
        return switch (self) {
            .cancelled => "cancelled",
            .unknown => "unknown",
            .invalid_argument => "invalid_argument",
            .deadline_exceeded => "deadline_exceeded",
            .not_found => "not_found",
            .already_exists => "already_exists",
            .permission_denied => "permission_denied",
            .resource_exhausted => "resource_exhausted",
            .failed_precondition => "failed_precondition",
            .aborted => "aborted",
            .out_of_range => "out_of_range",
            .unimplemented => "unimplemented",
            .internal => "internal",
            .unavailable => "unavailable",
            .data_loss => "data_loss",
            .unauthenticated => "unauthenticated",
        };
    }

    /// Looks up an `RpcErrorCode` by its canonical string name (case-insensitive),
    /// or `null` if unrecognized.
    pub fn fromStr(raw: []const u8) ?RpcErrorCode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return null;
        const table = [_]RpcErrorCode{
            .cancelled,
            .unknown,
            .invalid_argument,
            .deadline_exceeded,
            .not_found,
            .already_exists,
            .permission_denied,
            .resource_exhausted,
            .failed_precondition,
            .aborted,
            .out_of_range,
            .unimplemented,
            .internal,
            .unavailable,
            .data_loss,
            .unauthenticated,
        };
        for (table) |c| {
            if (std.ascii.eqlIgnoreCase(trimmed, c.asStr())) return c;
        }
        return null;
    }

    /// Maps an `RpcErrorCode` to its canonical HTTP status code (used for HTTP/1.1 unary responses).
    pub fn toHttpStatus(self: RpcErrorCode) u16 {
        return switch (self) {
            .cancelled => 499,
            .unknown => 500,
            .invalid_argument => 400,
            .deadline_exceeded => 504,
            .not_found => 404,
            .already_exists => 409,
            .permission_denied => 403,
            .resource_exhausted => 429,
            .failed_precondition => 400,
            .aborted => 409,
            .out_of_range => 400,
            .unimplemented => 501,
            .internal => 500,
            .unavailable => 503,
            .data_loss => 500,
            .unauthenticated => 401,
        };
    }

    /// Maps a non-2xx HTTP status code to the corresponding `RpcErrorCode`.
    pub fn fromHttpStatus(http_status: u16) RpcErrorCode {
        return switch (http_status) {
            400, 422 => .invalid_argument,
            401 => .unauthenticated,
            403 => .permission_denied,
            404 => .not_found,
            408, 504 => .deadline_exceeded,
            409 => .already_exists,
            412 => .failed_precondition,
            416 => .out_of_range,
            429 => .resource_exhausted,
            499 => .cancelled,
            501 => .unimplemented,
            502, 503 => .unavailable,
            else => if (http_status >= 400 and http_status < 500)
                .failed_precondition
            else
                .internal,
        };
    }
};

/// Wire-serialized typed error detail payload attached to an `RpcError`.
pub const PackedErrorDetail = struct {
    /// Deterministic Skir type identifier (e.g. `"record:errors.skir:QuotaFailure"` or `"primitive:string"`).
    type_id: []const u8,
    /// Serialized Skir payload bytes (dense JSON UTF-8 or Skir `"skir"` binary; both are accepted by `Serializer.deserialize`).
    bytes: []const u8,

    pub fn clone(self: PackedErrorDetail, allocator: std.mem.Allocator) !PackedErrorDetail {
        const tid = try allocator.dupe(u8, self.type_id);
        errdefer allocator.free(tid);
        const payload = try allocator.dupe(u8, self.bytes);
        return .{ .type_id = tid, .bytes = payload };
    }

    pub fn deinit(self: PackedErrorDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.type_id);
        allocator.free(self.bytes);
    }
};

/// Computes the deterministic cross-language type identifier for any Skir `Serializer(T)`,
/// matching TypeScript's `getSerializerTypeId`, Python's `get_serializer_type_id`, and
/// Kotlin's `RpcException.getSerializerTypeId`.
///
/// The caller owns the returned slice and must free it with `allocator.free`.
pub fn getSerializerTypeId(allocator: std.mem.Allocator, ser: anytype) ![]u8 {
    const td = ser.typeDescriptor();
    return getTypeDescriptorTypeId(allocator, td);
}

/// Computes the deterministic cross-language type identifier from a `TypeDescriptor`.
pub fn getTypeDescriptorTypeId(allocator: std.mem.Allocator, td: TypeDescriptor) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    switch (td) {
        .primitive => |p| {
            try out.appendSlice(allocator, "primitive:");
            try out.appendSlice(allocator, p.asStr());
        },
        .struct_record => |s| {
            try out.appendSlice(allocator, "record:");
            try out.appendSlice(allocator, s.module_path);
            try out.append(allocator, ':');
            try out.appendSlice(allocator, s.qualified_name);
        },
        .enum_record => |e| {
            try out.appendSlice(allocator, "record:");
            try out.appendSlice(allocator, e.module_path);
            try out.append(allocator, ':');
            try out.appendSlice(allocator, e.qualified_name);
        },
        .optional => |inner| {
            try out.appendSlice(allocator, "optional:");
            try appendCompactTypeSignatureJson(&out, allocator, inner.*);
        },
        .array => |arr| {
            try out.appendSlice(allocator, "array:{\"item\":");
            try appendCompactTypeSignatureJson(&out, allocator, arr.item_type.*);
            if (arr.key_extractor.len > 0) {
                try out.appendSlice(allocator, ",\"key_extractor\":");
                try appendJsonEscapedString(&out, allocator, arr.key_extractor);
            }
            try out.append(allocator, '}');
        },
    }
    return try out.toOwnedSlice(allocator);
}

fn appendCompactTypeSignatureJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, td: TypeDescriptor) error{OutOfMemory}!void {
    switch (td) {
        .primitive => |p| {
            try out.appendSlice(allocator, "{\"kind\":\"primitive\",\"value\":\"");
            try out.appendSlice(allocator, p.asStr());
            try out.appendSlice(allocator, "\"}");
        },
        .optional => |inner| {
            try out.appendSlice(allocator, "{\"kind\":\"optional\",\"value\":");
            try appendCompactTypeSignatureJson(out, allocator, inner.*);
            try out.append(allocator, '}');
        },
        .array => |arr| {
            try out.appendSlice(allocator, "{\"kind\":\"array\",\"value\":{\"item\":");
            try appendCompactTypeSignatureJson(out, allocator, arr.item_type.*);
            if (arr.key_extractor.len > 0) {
                try out.appendSlice(allocator, ",\"key_extractor\":");
                try appendJsonEscapedString(out, allocator, arr.key_extractor);
            }
            try out.appendSlice(allocator, "}}");
        },
        .struct_record => |s| {
            try out.appendSlice(allocator, "{\"kind\":\"record\",\"value\":");
            const rid = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ s.module_path, s.qualified_name });
            defer allocator.free(rid);
            try appendJsonEscapedString(out, allocator, rid);
            try out.append(allocator, '}');
        },
        .enum_record => |e| {
            try out.appendSlice(allocator, "{\"kind\":\"record\",\"value\":");
            const rid = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ e.module_path, e.qualified_name });
            defer allocator.free(rid);
            try appendJsonEscapedString(out, allocator, rid);
            try out.append(allocator, '}');
        },
    }
}

fn appendJsonEscapedString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) error{OutOfMemory}!void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => if (c < 0x20) {
                var hex_buf: [6]u8 = undefined;
                const formatted = std.fmt.bufPrint(&hex_buf, "\\u{X:0>4}", .{c}) catch unreachable;
                try out.appendSlice(allocator, formatted);
            } else {
                try out.append(allocator, c);
            },
        }
    }
    try out.append(allocator, '"');
}

/// Encodes a slice of `PackedErrorDetail` entries into the canonical SkirRPC
/// binary wire format:
/// `[count: u16 BE] ( [typeIdLen: u16 BE][typeId UTF-8][payloadLen: u32 BE][payload] )*`
pub fn encodeErrorDetailsWire(allocator: std.mem.Allocator, details: []const PackedErrorDetail) ![]u8 {
    if (details.len > std.math.maxInt(u16)) return error.TooManyErrorDetails;
    var total_bytes: usize = 2;
    for (details) |d| {
        if (d.type_id.len > std.math.maxInt(u16)) return error.ErrorDetailTypeIdTooLong;
        if (d.bytes.len > std.math.maxInt(u32)) return error.ErrorDetailPayloadTooLarge;
        total_bytes += 2 + d.type_id.len + 4 + d.bytes.len;
    }

    var out = try allocator.alloc(u8, total_bytes);
    std.mem.writeInt(u16, out[0..2], @intCast(details.len), .big);
    var offset: usize = 2;
    for (details) |d| {
        std.mem.writeInt(u16, out[offset..][0..2], @intCast(d.type_id.len), .big);
        offset += 2;
        @memcpy(out[offset .. offset + d.type_id.len], d.type_id);
        offset += d.type_id.len;
        std.mem.writeInt(u32, out[offset..][0..4], @intCast(d.bytes.len), .big);
        offset += 4;
        @memcpy(out[offset .. offset + d.bytes.len], d.bytes);
        offset += d.bytes.len;
    }
    return out;
}

/// Decodes a canonical SkirRPC binary error-details buffer into an owned slice
/// of owned `PackedErrorDetail` entries.
pub fn decodeErrorDetailsWire(allocator: std.mem.Allocator, buf: []const u8) ![]PackedErrorDetail {
    if (buf.len < 2) return try allocator.alloc(PackedErrorDetail, 0);
    const count = std.mem.readInt(u16, buf[0..2], .big);
    var offset: usize = 2;

    var list: std.ArrayList(PackedErrorDetail) = .empty;
    errdefer {
        for (list.items) |item| item.deinit(allocator);
        list.deinit(allocator);
    }

    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (offset + 2 > buf.len) break;
        const id_len = std.mem.readInt(u16, buf[offset..][0..2], .big);
        offset += 2;
        if (offset + id_len + 4 > buf.len) break;
        const id_slice = buf[offset .. offset + id_len];
        offset += id_len;
        const payload_len = std.mem.readInt(u32, buf[offset..][0..4], .big);
        offset += 4;
        if (offset + payload_len > buf.len) break;
        const payload_slice = buf[offset .. offset + payload_len];
        offset += payload_len;

        const tid = try allocator.dupe(u8, id_slice);
        errdefer allocator.free(tid);
        const payload = try allocator.dupe(u8, payload_slice);
        errdefer allocator.free(payload);
        try list.append(allocator, .{ .type_id = tid, .bytes = payload });
    }
    return try list.toOwnedSlice(allocator);
}

/// Encodes `details` into Base64 for the `"details"` field of a `0x02` End-Of-Stream JSON envelope
/// or `skir-error-details-bin` header.
pub fn encodeErrorDetailsBase64(allocator: std.mem.Allocator, details: []const PackedErrorDetail) ![]u8 {
    const wire = try encodeErrorDetailsWire(allocator, details);
    defer allocator.free(wire);
    const enc = std.base64.standard.Encoder;
    const out_len = enc.calcSize(wire.len);
    const out = try allocator.alloc(u8, out_len);
    _ = enc.encode(out, wire);
    return out;
}

/// Decodes Base64-encoded packed error details (accepting both padded and unpadded Base64).
pub fn decodeErrorDetailsBase64(allocator: std.mem.Allocator, b64: []const u8) ![]PackedErrorDetail {
    const trimmed = std.mem.trim(u8, b64, " \t\r\n");
    if (trimmed.len == 0) return try allocator.alloc(PackedErrorDetail, 0);

    const rem = trimmed.len % 4;
    var padded_buf: ?[]u8 = null;
    defer if (padded_buf) |p| allocator.free(p);

    const input: []const u8 = if (rem == 0) trimmed else blk: {
        const pad_count = 4 - rem;
        if (pad_count == 3) return error.InvalidBase64;
        const p = try allocator.alloc(u8, trimmed.len + pad_count);
        @memcpy(p[0..trimmed.len], trimmed);
        @memset(p[trimmed.len..], '=');
        padded_buf = p;
        break :blk p;
    };

    const dec = std.base64.standard.Decoder;
    const max_size = try dec.calcSizeForSlice(input);
    const raw = try allocator.alloc(u8, max_size);
    defer allocator.free(raw);
    try dec.decode(raw, input);
    return try decodeErrorDetailsWire(allocator, raw);
}

/// Structured error returned by SkirRPC method handlers on the server and
/// surfaced to callers on the client.
///
/// Backwards compatible with struct literal construction
/// (`.{ .status_code = 404, .message = "not found" }`), while supporting all
/// 16 canonical `RpcErrorCode` values, response/trailing `Headers`, and typed
/// Skir error details (`withDetail`, `getDetail`, `getDetails`).
pub const RpcError = struct {
    /// HTTP status code from the server, or 0 for client-side/network failures.
    status_code: u16 = 500,
    /// Human-readable error message.
    message: []const u8 = "",
    /// Canonical SkirRPC error code (`1`..`16`).
    code: RpcErrorCode = .unknown,
    /// Response headers or trailing metadata associated with this error.
    headers: Headers = .{},
    /// Attached typed Skir error details.
    details: []const PackedErrorDetail = &.{},

    // Internal ownership flags so `deinit` works safely whether constructed from
    // static string literals or dynamically allocated buffers.
    _owns_message: bool = false,
    _owns_details: bool = false,

    /// Constructs an `RpcError` from a canonical `RpcErrorCode` and borrowed `message`
    /// (automatically setting `status_code = code.toHttpStatus()`).
    pub fn init(code: RpcErrorCode, message: []const u8) RpcError {
        return .{
            .code = code,
            .status_code = code.toHttpStatus(),
            .message = if (message.len > 0) message else code.asStr(),
            .headers = .{},
            .details = &.{},
            ._owns_message = false,
            ._owns_details = false,
        };
    }

    /// Constructs an `RpcError` with `message` duplicated into `allocator`.
    pub fn initOwned(allocator: std.mem.Allocator, code: RpcErrorCode, message: []const u8) !RpcError {
        const msg_src = if (message.len > 0) message else code.asStr();
        const duped = try allocator.dupe(u8, msg_src);
        return .{
            .code = code,
            .status_code = code.toHttpStatus(),
            .message = duped,
            .headers = .{},
            .details = &.{},
            ._owns_message = true,
            ._owns_details = false,
        };
    }

    /// Deep-clones this `RpcError` (including `message`, `headers`, and `details`) into `allocator`.
    pub fn clone(self: RpcError, allocator: std.mem.Allocator) !RpcError {
        const msg = try allocator.dupe(u8, self.message);
        errdefer allocator.free(msg);

        var hdrs = try self.headers.clone(allocator);
        errdefer hdrs.deinit(allocator);

        var cloned_details: []PackedErrorDetail = &.{};
        var owns_details = false;
        if (self.details.len > 0) {
            cloned_details = try allocator.alloc(PackedErrorDetail, self.details.len);
            owns_details = true;
            var initialized: usize = 0;
            errdefer {
                for (cloned_details[0..initialized]) |d| d.deinit(allocator);
                allocator.free(cloned_details);
            }
            for (self.details, 0..) |d, idx| {
                cloned_details[idx] = try d.clone(allocator);
                initialized += 1;
            }
        }

        return .{
            .status_code = self.status_code,
            .message = msg,
            .code = self.code,
            .headers = hdrs,
            .details = cloned_details,
            ._owns_message = true,
            ._owns_details = owns_details,
        };
    }

    /// Releases any owned `message`, `headers`, and `details` allocated with `allocator`.
    pub fn deinit(self: *RpcError, allocator: std.mem.Allocator) void {
        if (self._owns_message) {
            allocator.free(self.message);
        }
        self.headers.deinit(allocator);
        if (self._owns_details) {
            for (self.details) |d| {
                d.deinit(allocator);
            }
            allocator.free(self.details);
        }
        self.* = .{};
    }

    /// Returns a copy of this `RpcError` carrying `headers` (transferring ownership of `headers`).
    pub fn withHeaders(self: RpcError, headers: Headers) RpcError {
        var copy = self;
        copy.headers = headers;
        return copy;
    }

    /// Clones `headers` into `allocator` and attaches them to this `RpcError`
    /// (releasing any previously attached owned `headers`).
    pub fn withHeadersCloned(self: RpcError, allocator: std.mem.Allocator, headers: Headers) !RpcError {
        const cloned = try headers.clone(allocator);
        var copy = self;
        copy.headers.deinit(allocator);
        copy.headers = cloned;
        return copy;
    }

    /// Serializes `detail_value` using `ser` and appends it to this error's `details` list.
    ///
    /// Safe to chain multiple `.withDetail(...)` calls with zero intermediate leaks.
    pub fn withDetail(
        self: RpcError,
        allocator: std.mem.Allocator,
        ser: anytype,
        detail_value: @TypeOf(ser).Value,
    ) !RpcError {
        const tid = try getSerializerTypeId(allocator, ser);
        errdefer allocator.free(tid);
        const payload = try ser.serialize(allocator, detail_value, .{ .format = .denseJson });
        errdefer allocator.free(payload);

        var new_list = try allocator.alloc(PackedErrorDetail, self.details.len + 1);
        var initialized: usize = 0;
        errdefer {
            for (new_list[0..initialized]) |d| d.deinit(allocator);
            allocator.free(new_list);
        }

        if (self._owns_details) {
            // Transfer ownership of existing PackedErrorDetail items directly and free only old slice spine.
            for (self.details, 0..) |d, idx| {
                new_list[idx] = d;
            }
            new_list[self.details.len] = .{ .type_id = tid, .bytes = payload };
            allocator.free(self.details);
        } else {
            for (self.details, 0..) |d, idx| {
                new_list[idx] = try d.clone(allocator);
                initialized += 1;
            }
            new_list[self.details.len] = .{ .type_id = tid, .bytes = payload };
        }

        var copy = self;
        copy.details = new_list;
        copy._owns_details = true;
        return copy;
    }

    /// Decodes the first attached detail matching `ser`, or returns `null` if none match.
    pub fn getDetail(
        self: RpcError,
        allocator: std.mem.Allocator,
        ser: anytype,
        keep_unrecognized: bool,
    ) !?@TypeOf(ser).Value {
        const target_id = try getSerializerTypeId(allocator, ser);
        defer allocator.free(target_id);

        for (self.details) |entry| {
            if (std.mem.eql(u8, entry.type_id, target_id)) {
                return try ser.deserialize(allocator, entry.bytes, .{
                    .keepUnrecognizedValues = keep_unrecognized,
                });
            }
        }
        return null;
    }

    /// Decodes all attached details matching `ser` in attachment order.
    pub fn getDetails(
        self: RpcError,
        allocator: std.mem.Allocator,
        ser: anytype,
        keep_unrecognized: bool,
    ) ![]@TypeOf(ser).Value {
        const T = @TypeOf(ser).Value;
        const target_id = try getSerializerTypeId(allocator, ser);
        defer allocator.free(target_id);

        var out: std.ArrayList(T) = .empty;
        errdefer out.deinit(allocator);
        for (self.details) |entry| {
            if (std.mem.eql(u8, entry.type_id, target_id)) {
                const val = try ser.deserialize(allocator, entry.bytes, .{
                    .keepUnrecognizedValues = keep_unrecognized,
                });
                try out.append(allocator, val);
            }
        }
        return try out.toOwnedSlice(allocator);
    }
};

/// Result of a remote unary invocation.
///
/// - `.ok`: decoded response value.
/// - `.err`: structured `RpcError`.
pub fn RpcResult(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: RpcError,
    };
}

test "RpcErrorCode mappings across all 16 canonical codes" {
    const all_codes = [_]RpcErrorCode{
        .cancelled,
        .unknown,
        .invalid_argument,
        .deadline_exceeded,
        .not_found,
        .already_exists,
        .permission_denied,
        .resource_exhausted,
        .failed_precondition,
        .aborted,
        .out_of_range,
        .unimplemented,
        .internal,
        .unavailable,
        .data_loss,
        .unauthenticated,
    };

    for (all_codes, 1..) |code, expected_num| {
        try std.testing.expectEqual(@as(u8, @intCast(expected_num)), code.wireNumber());
        try std.testing.expectEqual(code, RpcErrorCode.fromWireNumber(@intCast(expected_num)).?);
        try std.testing.expectEqual(code, RpcErrorCode.fromStr(code.asStr()).?);
    }
    try std.testing.expectEqual(@as(?RpcErrorCode, null), RpcErrorCode.fromWireNumber(0));
    try std.testing.expectEqual(@as(?RpcErrorCode, null), RpcErrorCode.fromWireNumber(17));
    try std.testing.expectEqual(@as(?RpcErrorCode, null), RpcErrorCode.fromStr("not_a_code"));
    try std.testing.expectEqual(RpcErrorCode.not_found, RpcErrorCode.fromStr("  NOT_FOUND ").?);

    try std.testing.expectEqual(@as(u16, 499), RpcErrorCode.cancelled.toHttpStatus());
    try std.testing.expectEqual(@as(u16, 404), RpcErrorCode.not_found.toHttpStatus());
    try std.testing.expectEqual(@as(u16, 429), RpcErrorCode.resource_exhausted.toHttpStatus());
    try std.testing.expectEqual(@as(u16, 503), RpcErrorCode.unavailable.toHttpStatus());
    try std.testing.expectEqual(@as(u16, 401), RpcErrorCode.unauthenticated.toHttpStatus());

    try std.testing.expectEqual(RpcErrorCode.invalid_argument, RpcErrorCode.fromHttpStatus(400));
    try std.testing.expectEqual(RpcErrorCode.invalid_argument, RpcErrorCode.fromHttpStatus(422));
    try std.testing.expectEqual(RpcErrorCode.deadline_exceeded, RpcErrorCode.fromHttpStatus(408));
    try std.testing.expectEqual(RpcErrorCode.deadline_exceeded, RpcErrorCode.fromHttpStatus(504));
    try std.testing.expectEqual(RpcErrorCode.failed_precondition, RpcErrorCode.fromHttpStatus(418));
    try std.testing.expectEqual(RpcErrorCode.internal, RpcErrorCode.fromHttpStatus(500));
    try std.testing.expectEqual(RpcErrorCode.unavailable, RpcErrorCode.fromHttpStatus(502));
}

test "getSerializerTypeId, RpcError typed details, and Base64 wire packing" {
    const alloc = std.testing.allocator;
    const serializers = @import("serializers.zig");

    const str_id = try getSerializerTypeId(alloc, serializers.stringSerializer());
    defer alloc.free(str_id);
    try std.testing.expectEqualStrings("primitive:string", str_id);

    const opt_i32_id = try getSerializerTypeId(alloc, serializers.optionalSerializer(serializers.int32Serializer()));
    defer alloc.free(opt_i32_id);
    try std.testing.expectEqualStrings("optional:{\"kind\":\"primitive\",\"value\":\"int32\"}", opt_i32_id);

    const arr_bool_id = try getSerializerTypeId(alloc, serializers.arraySerializer(serializers.boolSerializer()));
    defer alloc.free(arr_bool_id);
    try std.testing.expectEqualStrings("array:{\"item\":{\"kind\":\"primitive\",\"value\":\"bool\"}}", arr_bool_id);

    const rec_td: TypeDescriptor = .{
        .struct_record = .{
            .name = "QuotaFailure",
            .qualified_name = "QuotaFailure",
            .module_path = "errors.skir",
        },
    };
    const rec_id = try getTypeDescriptorTypeId(alloc, rec_td);
    defer alloc.free(rec_id);
    try std.testing.expectEqualStrings("record:errors.skir:QuotaFailure", rec_id);

    const keyed_td: TypeDescriptor = .{
        .array = .{
            .item_type = &rec_td,
            .key_extractor = "subject",
        },
    };
    const keyed_id = try getTypeDescriptorTypeId(alloc, keyed_td);
    defer alloc.free(keyed_id);
    try std.testing.expectEqualStrings(
        "array:{\"item\":{\"kind\":\"record\",\"value\":\"errors.skir:QuotaFailure\"},\"key_extractor\":\"subject\"}",
        keyed_id,
    );

    // Backwards-compatible struct literal construction:
    const legacy: RpcError = .{ .status_code = 404, .message = "legacy not found" };
    try std.testing.expectEqual(@as(u16, 404), legacy.status_code);
    try std.testing.expectEqual(RpcErrorCode.unknown, legacy.code);

    // Chained withDetail + wire Base64 round-trip + getDetail / getDetails with zero leaks:
    var err = RpcError.init(.resource_exhausted, "quota exceeded");
    err = try err.withDetail(alloc, serializers.stringSerializer(), "first-reason");
    err = try err.withDetail(alloc, serializers.int32Serializer(), 42);
    err = try err.withDetail(alloc, serializers.stringSerializer(), "second-reason");
    defer err.deinit(alloc);

    const b64 = try encodeErrorDetailsBase64(alloc, err.details);
    defer alloc.free(b64);

    const decoded_details = try decodeErrorDetailsBase64(alloc, b64);
    var roundtrip: RpcError = .{
        .code = err.code,
        .status_code = err.status_code,
        .message = err.message,
        .details = decoded_details,
        ._owns_details = true,
    };
    defer roundtrip.deinit(alloc);

    const first_str = (try roundtrip.getDetail(alloc, serializers.stringSerializer(), true)).?;
    defer alloc.free(first_str);
    try std.testing.expectEqualStrings("first-reason", first_str);

    const num = (try roundtrip.getDetail(alloc, serializers.int32Serializer(), true)).?;
    try std.testing.expectEqual(@as(i32, 42), num);

    const missing = try roundtrip.getDetail(alloc, serializers.boolSerializer(), true);
    try std.testing.expectEqual(@as(?bool, null), missing);

    const all_strs = try roundtrip.getDetails(alloc, serializers.stringSerializer(), true);
    defer {
        for (all_strs) |s| alloc.free(s);
        alloc.free(all_strs);
    }
    try std.testing.expectEqual(@as(usize, 2), all_strs.len);
    try std.testing.expectEqualStrings("first-reason", all_strs[0]);
    try std.testing.expectEqualStrings("second-reason", all_strs[1]);
}
