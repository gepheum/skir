const std = @import("std");

/// Case-insensitive multi-value HTTP header container used across SkirRPC
/// clients and servers.
///
/// Header names are normalized to trimmed lowercase ASCII upon insertion.
/// A default-initialized `Headers{}` (`Headers.empty`) performs zero heap
/// allocations and can be safely passed to `deinit`.
pub const Headers = struct {
    /// Single `(name, value)` header pair. Inside a `Headers` instance, `name`
    /// is always stored in trimmed lowercase ASCII.
    pub const Entry = struct {
        name: []const u8,
        value: []const u8,
    };

    /// Sequential iterator over `(name, value)` entries in insertion order.
    pub const Iterator = struct {
        items: []const Entry,
        index: usize = 0,

        pub fn next(self: *Iterator) ?Entry {
            if (self.index >= self.items.len) return null;
            const entry = self.items[self.index];
            self.index += 1;
            return entry;
        }
    };

    entries_list: std.ArrayList(Entry) = .empty,

    /// Zero-allocation empty `Headers` value.
    pub const empty: Headers = .{};

    /// Creates an empty `Headers` map (zero allocations until entries are added).
    pub fn init() Headers {
        return .{};
    }

    /// Releases all owned header names, values, and backing storage.
    ///
    /// Safe to call on a default-initialized `Headers{}`.
    pub fn deinit(self: *Headers, allocator: std.mem.Allocator) void {
        for (self.entries_list.items) |entry| {
            allocator.free(entry.name);
            allocator.free(entry.value);
        }
        self.entries_list.deinit(allocator);
        self.* = .{};
    }

    /// Deep-clones all header entries into `allocator`.
    pub fn clone(self: Headers, allocator: std.mem.Allocator) !Headers {
        var out: Headers = .{};
        errdefer out.deinit(allocator);
        try out.entries_list.ensureTotalCapacity(allocator, self.entries_list.items.len);
        for (self.entries_list.items) |entry| {
            const k = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, entry.value);
            out.entries_list.appendAssumeCapacity(.{ .name = k, .value = v });
        }
        return out;
    }

    /// Constructs a `Headers` map from a slice of `(name, value)` pairs,
    /// preserving duplicate header names in insertion order.
    pub fn fromSlice(allocator: std.mem.Allocator, pairs: []const Entry) !Headers {
        var out: Headers = .{};
        errdefer out.deinit(allocator);
        for (pairs) |pair| {
            try out.append(allocator, pair.name, pair.value);
        }
        return out;
    }

    /// Returns `true` when no header entries are present.
    pub fn isEmpty(self: Headers) bool {
        return self.entries_list.items.len == 0;
    }

    /// Returns the total number of `(name, value)` entries.
    pub fn count(self: Headers) usize {
        return self.entries_list.items.len;
    }

    /// Returns all `(lowercase_name, value)` entries in insertion order.
    pub fn entries(self: Headers) []const Entry {
        return self.entries_list.items;
    }

    /// Returns an iterator over all `(lowercase_name, value)` entries.
    pub fn iterator(self: *const Headers) Iterator {
        return .{ .items = self.entries_list.items };
    }

    /// Returns `true` if at least one value is present for `name` (case-insensitive).
    pub fn has(self: Headers, name: []const u8) bool {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0) return false;
        for (self.entries_list.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) return true;
        }
        return false;
    }

    /// Returns the first value associated with `name` (case-insensitive) without allocating,
    /// or `null` if absent.
    pub fn getFirst(self: Headers, name: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0) return null;
        for (self.entries_list.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) return entry.value;
        }
        return null;
    }

    /// Returns the last value associated with `name` (case-insensitive) without allocating,
    /// or `null` if absent.
    pub fn getLast(self: Headers, name: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0) return null;
        var i: usize = self.entries_list.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.entries_list.items[i];
            if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) return entry.value;
        }
        return null;
    }

    /// Returns the `", "`-joined value(s) for `name` (case-insensitive) matching
    /// standard Web `Headers.get()`, allocated with `allocator`, or `null` if absent.
    pub fn get(self: Headers, allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0) return null;

        var matches: usize = 0;
        var total_len: usize = 0;
        for (self.entries_list.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) {
                if (matches > 0) total_len += 2;
                total_len += entry.value.len;
                matches += 1;
            }
        }
        if (matches == 0) return null;

        var buf = try allocator.alloc(u8, total_len);
        var pos: usize = 0;
        var seen: usize = 0;
        for (self.entries_list.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) {
                if (seen > 0) {
                    buf[pos] = ',';
                    buf[pos + 1] = ' ';
                    pos += 2;
                }
                @memcpy(buf[pos .. pos + entry.value.len], entry.value);
                pos += entry.value.len;
                seen += 1;
            }
        }
        return buf;
    }

    /// Returns an owned slice of all values associated with `name` (case-insensitive)
    /// in insertion order. The inner string slices borrow from `self`; free only
    /// the returned outer slice with `allocator.free(slice)`.
    pub fn getAll(self: Headers, allocator: std.mem.Allocator, name: []const u8) ![]const []const u8 {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0) return try allocator.alloc([]const u8, 0);

        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.entries_list.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) {
                try out.append(allocator, entry.value);
            }
        }
        return try out.toOwnedSlice(allocator);
    }

    /// Replaces any existing values for `name` (case-insensitive) with `value`.
    pub fn set(self: *Headers, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        const key_owned = try validateAndNormalizeName(allocator, name);
        errdefer allocator.free(key_owned);
        try validateValue(value);
        const val_owned = try allocator.dupe(u8, value);
        errdefer allocator.free(val_owned);

        try self.entries_list.ensureUnusedCapacity(allocator, 1);
        self.delete(allocator, key_owned);
        self.entries_list.appendAssumeCapacity(.{ .name = key_owned, .value = val_owned });
    }

    /// Appends `value` to the list of values for `name` (case-insensitive).
    pub fn append(self: *Headers, allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
        const key_owned = try validateAndNormalizeName(allocator, name);
        errdefer allocator.free(key_owned);
        try validateValue(value);
        const val_owned = try allocator.dupe(u8, value);
        errdefer allocator.free(val_owned);

        try self.entries_list.append(allocator, .{ .name = key_owned, .value = val_owned });
    }

    /// Alias for `append`.
    pub const insert = append;

    /// Removes all values associated with `name` (case-insensitive).
    pub fn delete(self: *Headers, allocator: std.mem.Allocator, name: []const u8) void {
        const trimmed = std.mem.trim(u8, name, " \t");
        if (trimmed.len == 0) return;

        var write_idx: usize = 0;
        for (self.entries_list.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) {
                allocator.free(entry.name);
                allocator.free(entry.value);
            } else {
                self.entries_list.items[write_idx] = entry;
                write_idx += 1;
            }
        }
        self.entries_list.items.len = write_idx;
    }

    /// Returns a new `Headers` starting from `self`, where any key present in
    /// `overrides` replaces all values for that key from `self` (while preserving
    /// multi-values within `overrides`).
    pub fn overriddenWith(self: Headers, allocator: std.mem.Allocator, overrides: Headers) !Headers {
        var out = try self.clone(allocator);
        errdefer out.deinit(allocator);
        for (overrides.entries_list.items) |entry| {
            out.delete(allocator, entry.name);
        }
        for (overrides.entries_list.items) |entry| {
            try out.append(allocator, entry.name, entry.value);
        }
        return out;
    }

    /// Returns a new `Headers` containing all entries from `self` followed by
    /// all entries from `extra` (appending multi-values when keys collide).
    pub fn mergedWith(self: Headers, allocator: std.mem.Allocator, extra: Headers) !Headers {
        var out = try self.clone(allocator);
        errdefer out.deinit(allocator);
        for (extra.entries_list.items) |entry| {
            try out.append(allocator, entry.name, entry.value);
        }
        return out;
    }

    /// Structural equality check on normalized `(name, value)` sequences.
    pub fn eql(self: Headers, other: Headers) bool {
        if (self.entries_list.items.len != other.entries_list.items.len) return false;
        for (self.entries_list.items, other.entries_list.items) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name)) return false;
            if (!std.mem.eql(u8, a.value, b.value)) return false;
        }
        return true;
    }
};

fn validateAndNormalizeName(allocator: std.mem.Allocator, raw_name: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_name, " \t");
    if (trimmed.len == 0) return error.InvalidHeaderName;
    for (trimmed) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ':' or c == '\r' or c == '\n') {
            return error.InvalidHeaderName;
        }
    }
    const lower = try allocator.alloc(u8, trimmed.len);
    for (trimmed, 0..) |c, i| {
        lower[i] = std.ascii.toLower(c);
    }
    return lower;
}

fn validateValue(value: []const u8) !void {
    if (std.mem.indexOfAny(u8, value, "\r\n\x00") != null) {
        return error.InvalidHeaderValue;
    }
}

test "Headers case-insensitive multi-value operations and zero leaks" {
    const alloc = std.testing.allocator;

    var empty_hdrs: Headers = .{};
    empty_hdrs.deinit(alloc);
    try std.testing.expect(empty_hdrs.isEmpty());

    var h = try Headers.fromSlice(alloc, &.{
        .{ .name = "X-Custom", .value = "one" },
        .{ .name = "x-custom", .value = "two" },
        .{ .name = "Authorization", .value = "Bearer abc" },
    });
    defer h.deinit(alloc);

    try std.testing.expect(h.has("X-CUSTOM"));
    try std.testing.expect(!h.has("x-missing"));
    try std.testing.expectEqual(@as(usize, 3), h.count());
    try std.testing.expectEqualStrings("one", h.getFirst("x-custom").?);
    try std.testing.expectEqualStrings("two", h.getLast("X-Custom").?);

    const joined = (try h.get(alloc, "X-Custom")).?;
    defer alloc.free(joined);
    try std.testing.expectEqualStrings("one, two", joined);

    const all = try h.getAll(alloc, "X-CUSTOM");
    defer alloc.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("one", all[0]);
    try std.testing.expectEqualStrings("two", all[1]);

    try h.set(alloc, "X-CUSTOM", "replaced");
    try std.testing.expectEqualStrings("replaced", h.getFirst("x-custom").?);
    try std.testing.expectEqual(@as(usize, 2), h.count());

    var overrides = try Headers.fromSlice(alloc, &.{
        .{ .name = "x-custom", .value = "ov1" },
        .{ .name = "x-custom", .value = "ov2" },
        .{ .name = "x-extra", .value = "yes" },
    });
    defer overrides.deinit(alloc);

    var overridden = try h.overriddenWith(alloc, overrides);
    defer overridden.deinit(alloc);
    const ov_joined = (try overridden.get(alloc, "x-custom")).?;
    defer alloc.free(ov_joined);
    try std.testing.expectEqualStrings("ov1, ov2", ov_joined);
    try std.testing.expectEqualStrings("Bearer abc", overridden.getFirst("authorization").?);
    try std.testing.expectEqualStrings("yes", overridden.getFirst("x-extra").?);

    var merged = try h.mergedWith(alloc, overrides);
    defer merged.deinit(alloc);
    const merged_joined = (try merged.get(alloc, "x-custom")).?;
    defer alloc.free(merged_joined);
    try std.testing.expectEqualStrings("replaced, ov1, ov2", merged_joined);

    h.delete(alloc, "AUTHORIZATION");
    try std.testing.expect(!h.has("authorization"));

    try std.testing.expectError(error.InvalidHeaderName, h.set(alloc, "Bad:Name", "v"));
    try std.testing.expectError(error.InvalidHeaderName, h.set(alloc, "Bad\r\nName", "v"));
    try std.testing.expectError(error.InvalidHeaderValue, h.set(alloc, "x-ok", "bad\r\nval"));
}
