const std = @import("std");
const headers_mod = @import("headers.zig");

pub const Headers = headers_mod.Headers;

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

/// Structured error returned by SkirRPC method handlers on the server and
/// surfaced to callers on the client.
///
/// Backwards compatible with struct literal construction
/// (`.{ .status_code = 404, .message = "not found" }`), while supporting all
/// 16 canonical `RpcErrorCode` values, response/trailing `Headers`, and an
/// optional UTF-8 `detail` string (`withDetail`).
pub const RpcError = struct {
    /// HTTP status code from the server, or 0 for client-side/network failures.
    status_code: u16 = 500,
    /// Human-readable error message.
    message: []const u8 = "",
    /// Canonical SkirRPC error code (`1`..`16`).
    code: RpcErrorCode = .unknown,
    /// Response headers or trailing metadata associated with this error.
    headers: Headers = .{},
    /// Optional application-level error detail string (e.g., JSON-serialized payload).
    detail: []const u8 = "",

    // Internal ownership flags so `deinit` works safely whether constructed from
    // static string literals or dynamically allocated buffers.
    _owns_message: bool = false,
    _owns_detail: bool = false,

    /// Constructs an `RpcError` from a canonical `RpcErrorCode` and borrowed `message`
    /// (automatically setting `status_code = code.toHttpStatus()`).
    pub fn init(code: RpcErrorCode, message: []const u8) RpcError {
        return .{
            .code = code,
            .status_code = code.toHttpStatus(),
            .message = if (message.len > 0) message else code.asStr(),
            .headers = .{},
            .detail = "",
            ._owns_message = false,
            ._owns_detail = false,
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
            .detail = "",
            ._owns_message = true,
            ._owns_detail = false,
        };
    }

    /// Deep-clones this `RpcError` (including `message`, `headers`, and `detail`) into `allocator`.
    pub fn clone(self: RpcError, allocator: std.mem.Allocator) !RpcError {
        const msg = try allocator.dupe(u8, self.message);
        errdefer allocator.free(msg);

        var hdrs = try self.headers.clone(allocator);
        errdefer hdrs.deinit(allocator);

        var cloned_detail: []const u8 = "";
        var owns_detail = false;
        if (self.detail.len > 0) {
            cloned_detail = try allocator.dupe(u8, self.detail);
            owns_detail = true;
        }

        return .{
            .status_code = self.status_code,
            .message = msg,
            .code = self.code,
            .headers = hdrs,
            .detail = cloned_detail,
            ._owns_message = true,
            ._owns_detail = owns_detail,
        };
    }

    /// Releases any owned `message`, `headers`, and `detail` allocated with `allocator`.
    pub fn deinit(self: *RpcError, allocator: std.mem.Allocator) void {
        if (self._owns_message) {
            allocator.free(self.message);
        }
        self.headers.deinit(allocator);
        if (self._owns_detail) {
            allocator.free(self.detail);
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

    /// Duplicates `detail` into `allocator` and attaches it to this `RpcError`
    /// (releasing any previously attached owned `detail`).
    pub fn withDetail(self: RpcError, allocator: std.mem.Allocator, detail: []const u8) !RpcError {
        const duped = if (detail.len > 0) try allocator.dupe(u8, detail) else "";
        var copy = self;
        if (copy._owns_detail) {
            allocator.free(copy.detail);
        }
        copy.detail = duped;
        copy._owns_detail = detail.len > 0;
        return copy;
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

test "RpcError detail string, clone, and deinit" {
    const alloc = std.testing.allocator;

    // Backwards-compatible struct literal construction:
    const legacy: RpcError = .{ .status_code = 404, .message = "legacy not found" };
    try std.testing.expectEqual(@as(u16, 404), legacy.status_code);
    try std.testing.expectEqual(RpcErrorCode.unknown, legacy.code);
    try std.testing.expectEqualStrings("", legacy.detail);

    // Chained withDetail replacement + clone + deinit with zero leaks:
    var err = RpcError.init(.resource_exhausted, "quota exceeded");
    err = try err.withDetail(alloc, "first-reason");
    err = try err.withDetail(alloc, "second-reason ✅");
    defer err.deinit(alloc);

    try std.testing.expectEqualStrings("second-reason ✅", err.detail);

    var cloned = try err.clone(alloc);
    defer cloned.deinit(alloc);
    try std.testing.expectEqualStrings("second-reason ✅", cloned.detail);
    try std.testing.expectEqualStrings("quota exceeded", cloned.message);

    // Clearing detail with empty string frees previous owned buffer.
    err = try err.withDetail(alloc, "");
    try std.testing.expectEqualStrings("", err.detail);
}
