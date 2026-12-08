const std = @import("std");

const zlib = @cImport({
    @cInclude("zlib.h");
});

/// Pluggable per-message compression codec for SkirRPC (`gzip`, `deflate`, or custom codecs).
pub const CompressionCodec = struct {
    /// Wire encoding name used in `skir-encoding` and `skir-accept-encoding` headers (e.g. `"gzip"`).
    name: []const u8,
    /// Optional opaque user context passed to `compress_fn` and `decompress_fn`.
    ctx: ?*anyopaque = null,
    /// Compresses `input` into a newly allocated buffer owned by `allocator`.
    compress_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8) anyerror![]u8,
    /// Decompresses `input` into a newly allocated buffer owned by `allocator`,
    /// failing immediately with `error.DecompressedMessageTooLarge` if the
    /// uncompressed output exceeds `max_output_bytes`.
    decompress_fn: *const fn (
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        input: []const u8,
        max_output_bytes: usize,
    ) anyerror![]u8,

    pub fn compress(self: CompressionCodec, allocator: std.mem.Allocator, input: []const u8) ![]u8 {
        return self.compress_fn(self.ctx, allocator, input);
    }

    pub fn decompress(
        self: CompressionCodec,
        allocator: std.mem.Allocator,
        input: []const u8,
        max_output_bytes: usize,
    ) ![]u8 {
        return self.decompress_fn(self.ctx, allocator, input, max_output_bytes);
    }
};

/// Pass-through `"identity"` (uncompressed) codec.
pub const identity_codec: CompressionCodec = .{
    .name = "identity",
    .compress_fn = struct {
        fn compress(_: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8) ![]u8 {
            return allocator.dupe(u8, input);
        }
    }.compress,
    .decompress_fn = struct {
        fn decompress(_: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8, max_output_bytes: usize) ![]u8 {
            if (input.len > max_output_bytes) return error.DecompressedMessageTooLarge;
            return allocator.dupe(u8, input);
        }
    }.decompress,
};

/// Built-in RFC 1952 `"gzip"` codec with incremental decompression-bomb protection.
pub const gzip_codec: CompressionCodec = .{
    .name = "gzip",
    .compress_fn = struct {
        fn compress(_: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8) ![]u8 {
            return zlibDeflate(allocator, input, 15 + 16);
        }
    }.compress,
    .decompress_fn = struct {
        fn decompress(_: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8, max_output_bytes: usize) ![]u8 {
            return zlibInflateBounded(allocator, input, 15 + 16, max_output_bytes);
        }
    }.decompress,
};

/// Built-in `"deflate"` codec (compresses as RFC 1950 zlib; decompresses both
/// RFC 1950 zlib-wrapped and raw RFC 1951 deflate streams) with incremental
/// decompression-bomb protection.
pub const deflate_codec: CompressionCodec = .{
    .name = "deflate",
    .compress_fn = struct {
        fn compress(_: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8) ![]u8 {
            return zlibDeflate(allocator, input, 15);
        }
    }.compress,
    .decompress_fn = struct {
        fn decompress(_: ?*anyopaque, allocator: std.mem.Allocator, input: []const u8, max_output_bytes: usize) ![]u8 {
            return zlibInflateBounded(allocator, input, 15, max_output_bytes) catch |err| switch (err) {
                error.DecompressedMessageTooLarge, error.OutOfMemory => return err,
                else => return zlibInflateBounded(allocator, input, -15, max_output_bytes),
            };
        }
    }.decompress,
};

fn zlibDeflate(allocator: std.mem.Allocator, input: []const u8, window_bits: c_int) ![]u8 {
    var strm: zlib.z_stream = std.mem.zeroes(zlib.z_stream);
    const init_rc = zlib.deflateInit2_(
        &strm,
        zlib.Z_DEFAULT_COMPRESSION,
        zlib.Z_DEFLATED,
        window_bits,
        8,
        zlib.Z_DEFAULT_STRATEGY,
        zlib.ZLIB_VERSION,
        @sizeOf(zlib.z_stream),
    );
    if (init_rc != zlib.Z_OK) return error.CompressFailed;
    defer _ = zlib.deflateEnd(&strm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var in_offset: usize = 0;
    var chunk_buf: [16384]u8 = undefined;

    while (true) {
        const rem_in = input.len - in_offset;
        const step_in: usize = @min(rem_in, @as(usize, std.math.maxInt(u32)));
        strm.next_in = if (step_in > 0) @constCast(input[in_offset..].ptr) else null;
        strm.avail_in = @intCast(step_in);
        const flush_mode: c_int = if (in_offset + step_in == input.len) zlib.Z_FINISH else zlib.Z_NO_FLUSH;

        while (true) {
            strm.next_out = &chunk_buf;
            strm.avail_out = chunk_buf.len;
            const rc = zlib.deflate(&strm, flush_mode);
            if (rc == zlib.Z_STREAM_ERROR) return error.CompressFailed;
            const produced = chunk_buf.len - strm.avail_out;
            if (produced > 0) {
                try out.appendSlice(allocator, chunk_buf[0..produced]);
            }
            if (rc == zlib.Z_STREAM_END) {
                return try out.toOwnedSlice(allocator);
            }
            if (strm.avail_out != 0) break;
        }
        in_offset += step_in - strm.avail_in;
    }
}

fn zlibInflateBounded(
    allocator: std.mem.Allocator,
    input: []const u8,
    window_bits: c_int,
    max_output_bytes: usize,
) ![]u8 {
    if (input.len == 0) return error.DecompressFailed;

    var strm: zlib.z_stream = std.mem.zeroes(zlib.z_stream);
    const init_rc = zlib.inflateInit2_(
        &strm,
        window_bits,
        zlib.ZLIB_VERSION,
        @sizeOf(zlib.z_stream),
    );
    if (init_rc != zlib.Z_OK) return error.DecompressFailed;
    defer _ = zlib.inflateEnd(&strm);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var in_offset: usize = 0;
    var chunk_buf: [16384]u8 = undefined;

    while (true) {
        const rem_in = input.len - in_offset;
        const step_in: usize = @min(rem_in, @as(usize, std.math.maxInt(u32)));
        strm.next_in = if (step_in > 0) @constCast(input[in_offset..].ptr) else null;
        strm.avail_in = @intCast(step_in);

        var made_progress = false;
        while (true) {
            strm.next_out = &chunk_buf;
            strm.avail_out = chunk_buf.len;
            const rc = zlib.inflate(&strm, zlib.Z_NO_FLUSH);

            if (rc != zlib.Z_OK and rc != zlib.Z_STREAM_END and rc != zlib.Z_BUF_ERROR) {
                return error.DecompressFailed;
            }

            const produced = chunk_buf.len - strm.avail_out;
            if (produced > 0) {
                made_progress = true;
                if (out.items.len + produced > max_output_bytes) {
                    return error.DecompressedMessageTooLarge;
                }
                try out.appendSlice(allocator, chunk_buf[0..produced]);
            }

            if (rc == zlib.Z_STREAM_END) {
                const consumed_now = step_in - strm.avail_in;
                if (in_offset + consumed_now != input.len) {
                    // Reject trailing garbage or concatenated members cleanly if non-whitespace,
                    // or support multi-member gzip streams.
                    in_offset += consumed_now;
                    if (in_offset == input.len) {
                        return try out.toOwnedSlice(allocator);
                    }
                    if (zlib.inflateReset(&strm) != zlib.Z_OK) return error.DecompressFailed;
                    break;
                }
                return try out.toOwnedSlice(allocator);
            }

            if (strm.avail_out != 0) break;
        }

        const consumed = step_in - strm.avail_in;
        in_offset += consumed;
        if (consumed == 0 and !made_progress) {
            return error.DecompressFailed;
        }
    }
}

/// Registry of named `CompressionCodec`s (`identity`, `gzip`, `deflate`, plus custom codecs).
pub const CompressionRegistry = struct {
    allocator: std.mem.Allocator,
    codecs: std.ArrayList(CompressionCodec) = .empty,
    accept_header_value: []u8 = &.{},

    pub fn init(allocator: std.mem.Allocator, custom_codecs: []const CompressionCodec) !CompressionRegistry {
        var reg: CompressionRegistry = .{ .allocator = allocator };
        errdefer reg.deinit();

        try reg.registerNoRebuild(identity_codec);
        try reg.registerNoRebuild(gzip_codec);
        try reg.registerNoRebuild(deflate_codec);
        for (custom_codecs) |cc| {
            try reg.registerNoRebuild(cc);
        }
        try reg.rebuildAcceptHeader();
        return reg;
    }

    pub fn deinit(self: *CompressionRegistry) void {
        if (self.accept_header_value.len > 0) {
            self.allocator.free(self.accept_header_value);
        }
        self.codecs.deinit(self.allocator);
    }

    fn registerNoRebuild(self: *CompressionRegistry, codec: CompressionCodec) !void {
        for (self.codecs.items) |*existing| {
            if (std.ascii.eqlIgnoreCase(existing.name, codec.name)) {
                existing.* = codec;
                return;
            }
        }
        try self.codecs.append(self.allocator, codec);
    }

    pub fn register(self: *CompressionRegistry, codec: CompressionCodec) !void {
        try self.registerNoRebuild(codec);
        try self.rebuildAcceptHeader();
    }

    fn rebuildAcceptHeader(self: *CompressionRegistry) !void {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);

        var count: usize = 0;
        for (self.codecs.items) |codec| {
            if (std.ascii.eqlIgnoreCase(codec.name, "identity")) continue;
            if (count > 0) try buf.appendSlice(self.allocator, ", ");
            try buf.appendSlice(self.allocator, codec.name);
            count += 1;
        }
        const owned = try buf.toOwnedSlice(self.allocator);
        if (self.accept_header_value.len > 0) {
            self.allocator.free(self.accept_header_value);
        }
        self.accept_header_value = owned;
    }

    /// Returns the `CompressionCodec` matching `name` (or `identity_codec` when `name` is null/empty).
    pub fn get(self: *const CompressionRegistry, name: ?[]const u8) ?CompressionCodec {
        const raw = name orelse return identity_codec;
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) return identity_codec;
        for (self.codecs.items) |codec| {
            if (std.ascii.eqlIgnoreCase(codec.name, trimmed)) return codec;
        }
        return null;
    }

    /// Negotiates the first supported non-identity codec listed in a client's
    /// `skir-accept-encoding` header, or `identity_codec` if none match.
    pub fn negotiate(self: *const CompressionRegistry, accept_header: ?[]const u8) CompressionCodec {
        const hdr = accept_header orelse return identity_codec;
        var it = std.mem.splitScalar(u8, hdr, ',');
        while (it.next()) |token| {
            const semi = std.mem.indexOfScalar(u8, token, ';') orelse token.len;
            const name = std.mem.trim(u8, token[0..semi], " \t");
            if (name.len == 0 or std.ascii.eqlIgnoreCase(name, "identity")) continue;
            if (self.get(name)) |codec| return codec;
        }
        return identity_codec;
    }

    /// Checks whether `accept_header` advertises support for `codec_name`.
    pub fn accepts(accept_header: ?[]const u8, codec_name: []const u8) bool {
        const hdr = accept_header orelse return false;
        var it = std.mem.splitScalar(u8, hdr, ',');
        while (it.next()) |token| {
            const semi = std.mem.indexOfScalar(u8, token, ';') orelse token.len;
            const name = std.mem.trim(u8, token[0..semi], " \t");
            if (std.ascii.eqlIgnoreCase(name, codec_name)) return true;
        }
        return false;
    }
};

test "gzip, deflate, custom codec, and zip-bomb decompression protection" {
    const alloc = std.testing.allocator;

    const payload = "SkirRPC compression test payload! " ** 120;

    // 1. Gzip round-trip
    const gz = try gzip_codec.compress(alloc, payload);
    defer alloc.free(gz);
    try std.testing.expect(gz.len < payload.len / 4);
    const ungz = try gzip_codec.decompress(alloc, gz, payload.len);
    defer alloc.free(ungz);
    try std.testing.expectEqualStrings(payload, ungz);

    // 2. Deflate round-trip
    const df = try deflate_codec.compress(alloc, payload);
    defer alloc.free(df);
    const undf = try deflate_codec.decompress(alloc, df, payload.len);
    defer alloc.free(undf);
    try std.testing.expectEqualStrings(payload, undf);

    // 3. Zip-bomb rejection before allocating full payload
    try std.testing.expectError(
        error.DecompressedMessageTooLarge,
        gzip_codec.decompress(alloc, gz, 1024),
    );
    try std.testing.expectError(
        error.DecompressedMessageTooLarge,
        deflate_codec.decompress(alloc, df, 1024),
    );

    // 4. Custom codec registration & negotiation
    const xor_codec: CompressionCodec = .{
        .name = "x-xor",
        .compress_fn = struct {
            fn c(_: ?*anyopaque, a: std.mem.Allocator, in: []const u8) ![]u8 {
                const out = try a.alloc(u8, in.len);
                for (in, 0..) |b, i| out[i] = b ^ 0x5A;
                return out;
            }
        }.c,
        .decompress_fn = struct {
            fn d(_: ?*anyopaque, a: std.mem.Allocator, in: []const u8, max_out: usize) ![]u8 {
                if (in.len > max_out) return error.DecompressedMessageTooLarge;
                const out = try a.alloc(u8, in.len);
                for (in, 0..) |b, i| out[i] = b ^ 0x5A;
                return out;
            }
        }.d,
    };

    var reg = try CompressionRegistry.init(alloc, &.{xor_codec});
    defer reg.deinit();
    try std.testing.expectEqualStrings("gzip, deflate, x-xor", reg.accept_header_value);
    try std.testing.expectEqualStrings("x-xor", reg.negotiate("br, x-xor;q=0.9, gzip").name);
}
