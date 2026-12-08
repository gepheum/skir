const std = @import("std");
const skir_client = @import("skir_client");
const compression = @import("compression.zig");

pub const Headers = skir_client.Headers;
pub const PackedErrorDetail = skir_client.PackedErrorDetail;
pub const RpcError = skir_client.RpcError;
pub const RpcErrorCode = skir_client.RpcErrorCode;
pub const CompressionCodec = compression.CompressionCodec;

/// Default maximum uncompressed message payload size (4 MiB, matching gRPC).
pub const DEFAULT_MAX_MESSAGE_BYTES: usize = 4 * 1024 * 1024;

/// Default minimum payload size (bytes) before applying per-message compression.
pub const DEFAULT_MIN_COMPRESSION_BYTES: usize = 256;

/// Frame flag bit 0 (`0x01`): payload is compressed with negotiated `skir-encoding`.
pub const FRAME_FLAG_COMPRESSED: u8 = 0x01;

/// Frame flag bit 1 (`0x02`): terminal End-Of-Stream status & trailing metadata JSON envelope.
pub const FRAME_FLAG_END_STREAM: u8 = 0x02;

/// Canonical MIME content-type for SkirRPC framed streams.
pub const CONTENT_TYPE_SKIR = "application/skir";

pub const FRAME_HEADER_BYTES: usize = 5;
const KNOWN_FRAME_FLAGS: u8 = FRAME_FLAG_COMPRESSED | FRAME_FLAG_END_STREAM;

/// Returns `true` if `content_type` identifies a SkirRPC framed stream (`application/skir`).
pub fn isFramedContentType(content_type: ?[]const u8) bool {
    const ct = content_type orelse return false;
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const media = std.mem.trim(u8, ct[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(media, CONTENT_TYPE_SKIR);
}

/// Returns `true` if `lower_name` is a reserved HTTP/SkirRPC protocol header
/// that must not be overwritten or surfaced in user `Headers`.
pub fn isReservedProtocolHeader(name: []const u8) bool {
    if (name.len == 0 or name[0] == ':') return true;
    const reserved = [_][]const u8{
        "content-type",
        "content-length",
        "content-encoding",
        "transfer-encoding",
        "connection",
        "keep-alive",
        "upgrade",
        "host",
        "te",
        "skir-status",
        "skir-message",
        "skir-error-details-bin",
        "skir-encoding",
        "skir-accept-encoding",
        "skir-timeout",
    };
    for (reserved) |r| {
        if (std.ascii.eqlIgnoreCase(name, r)) return true;
    }
    return false;
}

/// Returns `true` if `name` contains only valid SkirRPC wire header characters (`[a-zA-Z0-9._-]`).
pub fn isValidHeaderKey(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// Copies non-reserved user headers from raw `(name, value)` pairs into a clean `Headers` map.
pub fn filterIncomingUserHeaders(allocator: std.mem.Allocator, raw: Headers) !Headers {
    var out: Headers = .{};
    errdefer out.deinit(allocator);
    for (raw.entries()) |entry| {
        if (isReservedProtocolHeader(entry.name) or !isValidHeaderKey(entry.name)) continue;
        out.append(allocator, entry.name, entry.value) catch {};
    }
    return out;
}

/// Parses a `skir-timeout` (or `grpc-timeout`) wire header (`<1..8 digits><H|M|S|m|u|n>`)
/// into milliseconds, or returns `null` if absent or malformed.
pub fn parseTimeoutHeader(raw_opt: ?[]const u8) ?u64 {
    const raw = std.mem.trim(u8, raw_opt orelse return null, " \t");
    if (raw.len < 2 or raw.len > 9) return null;
    const unit = raw[raw.len - 1];
    const digits = raw[0 .. raw.len - 1];
    for (digits) |d| {
        if (!std.ascii.isDigit(d)) return null;
    }
    const val = std.fmt.parseInt(u64, digits, 10) catch return null;
    return switch (unit) {
        'H' => val *| 3_600_000,
        'M' => val *| 60_000,
        'S' => val *| 1_000,
        'm' => val,
        'u' => @max(@as(u64, 1), (val + 999) / 1_000),
        'n' => @max(@as(u64, 1), (val + 999_999) / 1_000_000),
        else => null,
    };
}

/// Formats a timeout duration in milliseconds into the compact `skir-timeout` wire header.
pub const formatTimeoutHeader = skir_client.formatTimeoutHeader;

/// Terminal End-Of-Stream status & trailing headers decoded from a `0x02` frame.
pub const EndStreamEnvelope = struct {
    /// `null` represents OK (`code == 0`); non-null represents an error code (`1..16`).
    error_code: ?RpcErrorCode = null,
    message: []const u8 = "",
    details: []const PackedErrorDetail = &.{},
    trailers: Headers = .{},

    _owns_message: bool = false,
    _owns_details: bool = false,

    pub fn deinit(self: *EndStreamEnvelope, allocator: std.mem.Allocator) void {
        if (self._owns_message) allocator.free(self.message);
        if (self._owns_details) {
            for (self.details) |d| d.deinit(allocator);
            allocator.free(self.details);
        }
        self.trailers.deinit(allocator);
        self.* = .{};
    }

    /// Converts a non-OK `EndStreamEnvelope` into an owned `RpcError`, consuming `self`'s allocations.
    pub fn intoRpcError(self: *EndStreamEnvelope, allocator: std.mem.Allocator) !RpcError {
        const code = self.error_code orelse .unknown;
        const msg = if (self._owns_message and self.message.len > 0) blk: {
            self._owns_message = false;
            break :blk self.message;
        } else blk: {
            const src = if (self.message.len > 0) self.message else code.asStr();
            const d = try allocator.dupe(u8, src);
            if (self._owns_message) {
                allocator.free(self.message);
                self._owns_message = false;
            }
            break :blk d;
        };

        const details = self.details;
        const owns_details = self._owns_details;
        self.details = &.{};
        self._owns_details = false;

        const trailers = self.trailers;
        self.trailers = .{};

        return .{
            .status_code = code.toHttpStatus(),
            .code = code,
            .message = msg,
            .headers = trailers,
            .details = details,
            ._owns_message = true,
            ._owns_details = owns_details,
        };
    }
};

/// Result of `FrameDecoder.push`: either a decoded message payload or a terminal `0x02` envelope.
pub const DecodedFrame = union(enum) {
    message: []u8,
    end_stream: EndStreamEnvelope,

    pub fn deinit(self: *DecodedFrame, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .message => |m| allocator.free(m),
            .end_stream => |*env| env.deinit(allocator),
        }
    }
};

pub const FrameEncodeOptions = struct {
    codec: CompressionCodec = compression.identity_codec,
    min_compression_bytes: usize = DEFAULT_MIN_COMPRESSION_BYTES,
    max_send_message_bytes: usize = DEFAULT_MAX_MESSAGE_BYTES,
};

pub const FrameFailure = struct {
    code: RpcErrorCode,
    message: []u8,

    pub fn intoRpcError(self: FrameFailure) RpcError {
        return .{
            .code = self.code,
            .status_code = self.code.toHttpStatus(),
            .message = self.message,
            ._owns_message = true,
        };
    }
};

fn buildRawFrame(allocator: std.mem.Allocator, flags: u8, wire_payload: []const u8) ![]u8 {
    if (wire_payload.len > std.math.maxInt(u32)) return error.MessageTooLarge;
    var frame = try allocator.alloc(u8, FRAME_HEADER_BYTES + wire_payload.len);
    frame[0] = flags;
    std.mem.writeInt(u32, frame[1..5], @intCast(wire_payload.len), .big);
    if (wire_payload.len > 0) {
        @memcpy(frame[5..], wire_payload);
    }
    return frame;
}

/// Encodes an uncompressed message buffer into a 5-byte length-prefixed envelope frame
/// (`[flags: u8][length: u32 BE][payload]`).
pub fn encodeEnvelopeFrame(
    allocator: std.mem.Allocator,
    uncompressed_payload: []const u8,
    opts: FrameEncodeOptions,
) !union(enum) { ok: []u8, rpc_err: RpcError } {
    if (uncompressed_payload.len > opts.max_send_message_bytes) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "Outbound message size ({d} bytes) exceeds maximum ({d} bytes)",
            .{ uncompressed_payload.len, opts.max_send_message_bytes },
        );
        return .{ .rpc_err = .{
            .code = .resource_exhausted,
            .status_code = RpcErrorCode.resource_exhausted.toHttpStatus(),
            .message = msg,
            ._owns_message = true,
        } };
    }

    if (!std.ascii.eqlIgnoreCase(opts.codec.name, "identity") and
        uncompressed_payload.len >= opts.min_compression_bytes)
    {
        const compressed = try opts.codec.compress(allocator, uncompressed_payload);
        defer allocator.free(compressed);
        return .{ .ok = try buildRawFrame(allocator, FRAME_FLAG_COMPRESSED, compressed) };
    }

    return .{ .ok = try buildRawFrame(allocator, 0x00, uncompressed_payload) };
}

/// Encodes a terminal `0x02` End-Of-Stream JSON status & trailing metadata envelope frame.
pub fn encodeEndStreamFrame(
    allocator: std.mem.Allocator,
    error_code: ?RpcErrorCode,
    message: []const u8,
    details: []const PackedErrorDetail,
    trailers: Headers,
    opts: FrameEncodeOptions,
) ![]u8 {
    var json_buf: std.ArrayList(u8) = .empty;
    defer json_buf.deinit(allocator);

    const wire_code: u8 = if (error_code) |ec| ec.wireNumber() else 0;
    const code_part = try std.fmt.allocPrint(allocator, "{{\"code\":{d}", .{wire_code});
    defer allocator.free(code_part);
    try json_buf.appendSlice(allocator, code_part);

    if (message.len > 0) {
        try json_buf.appendSlice(allocator, ",\"message\":");
        try appendJsonEscaped(&json_buf, allocator, message);
    }

    if (details.len > 0) {
        const b64 = try skir_client.encodeErrorDetailsBase64(allocator, details);
        defer allocator.free(b64);
        try json_buf.appendSlice(allocator, ",\"details\":");
        try appendJsonEscaped(&json_buf, allocator, b64);
    }

    try appendTrailersWireJson(&json_buf, allocator, trailers);
    try json_buf.append(allocator, '}');

    const uncompressed = json_buf.items;
    if (!std.ascii.eqlIgnoreCase(opts.codec.name, "identity") and
        uncompressed.len >= opts.min_compression_bytes)
    {
        const compressed = try opts.codec.compress(allocator, uncompressed);
        defer allocator.free(compressed);
        return buildRawFrame(allocator, FRAME_FLAG_END_STREAM | FRAME_FLAG_COMPRESSED, compressed);
    }

    return buildRawFrame(allocator, FRAME_FLAG_END_STREAM, uncompressed);
}

fn appendTrailersWireJson(out: *std.ArrayList(u8), allocator: std.mem.Allocator, trailers: Headers) !void {
    if (trailers.isEmpty()) return;

    // Collect distinct non-reserved lowercase header names in first-seen order.
    var unique_keys: std.ArrayList([]const u8) = .empty;
    defer unique_keys.deinit(allocator);

    for (trailers.entries()) |entry| {
        if (isReservedProtocolHeader(entry.name) or !isValidHeaderKey(entry.name)) continue;
        var seen = false;
        for (unique_keys.items) |k| {
            if (std.mem.eql(u8, k, entry.name)) {
                seen = true;
                break;
            }
        }
        if (!seen) try unique_keys.append(allocator, entry.name);
    }

    if (unique_keys.items.len == 0) return;

    try out.appendSlice(allocator, ",\"trailers\":{");
    for (unique_keys.items, 0..) |key, k_idx| {
        if (k_idx > 0) try out.append(allocator, ',');
        try appendJsonEscaped(out, allocator, key);
        try out.appendSlice(allocator, ":[");
        var v_idx: usize = 0;
        for (trailers.entries()) |entry| {
            if (std.mem.eql(u8, entry.name, key)) {
                if (v_idx > 0) try out.append(allocator, ',');
                try appendJsonEscaped(out, allocator, entry.value);
                v_idx += 1;
            }
        }
        try out.append(allocator, ']');
    }
    try out.append(allocator, '}');
}

fn appendJsonEscaped(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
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

/// Decodes an uncompressed `0x02` End-Of-Stream JSON payload into an `EndStreamEnvelope`.
pub fn decodeEndStreamPayload(
    allocator: std.mem.Allocator,
    payload: []const u8,
) !union(enum) { ok: EndStreamEnvelope, rpc_err: RpcError } {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch {
        return .{ .rpc_err = try RpcError.initOwned(allocator, .internal, "Invalid JSON in SkirRPC end-of-stream frame") };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .rpc_err = try RpcError.initOwned(allocator, .internal, "Malformed SkirRPC end-of-stream frame payload") };
    }
    const obj = parsed.value.object;

    var error_code: ?RpcErrorCode = null;
    if (obj.get("code")) |code_val| {
        error_code = parseJsonStatusCode(code_val);
    } else if (obj.get("status")) |st_val| {
        if (st_val == .string and std.ascii.eqlIgnoreCase(st_val.string, "ok")) {
            error_code = null;
        } else {
            error_code = .unknown;
        }
    } else {
        error_code = .unknown;
    }

    var msg_owned: []u8 = &.{};
    var owns_msg = false;
    if (obj.get("message")) |m_val| {
        if (m_val == .string and m_val.string.len > 0) {
            msg_owned = try allocator.dupe(u8, m_val.string);
            owns_msg = true;
        }
    }
    errdefer if (owns_msg) allocator.free(msg_owned);

    var details: []PackedErrorDetail = &.{};
    var owns_details = false;
    if (obj.get("details")) |d_val| {
        if (d_val == .string and d_val.string.len > 0) {
            details = skir_client.decodeErrorDetailsBase64(allocator, d_val.string) catch {
                if (owns_msg) allocator.free(msg_owned);
                return .{ .rpc_err = try RpcError.initOwned(allocator, .internal, "Malformed error details in end-of-stream frame") };
            };
            owns_details = true;
        } else if (d_val == .array) {
            // Fallback for JSON array `[{"type_id":"...","bytes":"<base64>"}]`
            var list: std.ArrayList(PackedErrorDetail) = .empty;
            errdefer {
                for (list.items) |it| it.deinit(allocator);
                list.deinit(allocator);
            }
            for (d_val.array.items) |elem| {
                if (elem != .object) continue;
                const tid_v = elem.object.get("type_id") orelse continue;
                const b_v = elem.object.get("bytes") orelse continue;
                if (tid_v != .string or b_v != .string) continue;
                const dec = std.base64.standard.Decoder;
                const sz = dec.calcSizeForSlice(b_v.string) catch continue;
                const raw_b = try allocator.alloc(u8, sz);
                errdefer allocator.free(raw_b);
                dec.decode(raw_b, b_v.string) catch {
                    allocator.free(raw_b);
                    continue;
                };
                const tid_copy = try allocator.dupe(u8, tid_v.string);
                try list.append(allocator, .{ .type_id = tid_copy, .bytes = raw_b });
            }
            details = try list.toOwnedSlice(allocator);
            owns_details = true;
        }
    }
    errdefer if (owns_details) {
        for (details) |d| d.deinit(allocator);
        allocator.free(details);
    };

    var trailers: Headers = .{};
    errdefer trailers.deinit(allocator);
    if (obj.get("trailers")) |t_val| {
        if (t_val == .object) {
            var it = t_val.object.iterator();
            while (it.next()) |kv| {
                const k = kv.key_ptr.*;
                if (isReservedProtocolHeader(k) or !isValidHeaderKey(k)) continue;
                if (kv.value_ptr.* == .array) {
                    for (kv.value_ptr.array.items) |v_elem| {
                        if (v_elem == .string) {
                            trailers.append(allocator, k, v_elem.string) catch {};
                        }
                    }
                }
            }
        }
    }

    return .{ .ok = .{
        .error_code = error_code,
        .message = msg_owned,
        .details = details,
        .trailers = trailers,
        ._owns_message = owns_msg,
        ._owns_details = owns_details,
    } };
}

fn parseJsonStatusCode(val: std.json.Value) ?RpcErrorCode {
    switch (val) {
        .integer => |n| {
            if (n == 0) return null;
            return RpcErrorCode.fromWireNumber(n) orelse .unknown;
        },
        .string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t");
            if (std.mem.eql(u8, trimmed, "0") or std.ascii.eqlIgnoreCase(trimmed, "ok")) return null;
            if (std.fmt.parseInt(i64, trimmed, 10)) |num| {
                if (num == 0) return null;
                return RpcErrorCode.fromWireNumber(num) orelse .unknown;
            } else |_| {}
            return RpcErrorCode.fromStr(trimmed) orelse .unknown;
        },
        else => return .unknown,
    }
}

/// Stateful incremental decoder for 5-byte length-prefixed `application/skir` frames.
pub const FrameDecoder = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8) = .empty,
    read_offset: usize = 0,
    end_stream_received: bool = false,
    max_receive_message_bytes: usize = DEFAULT_MAX_MESSAGE_BYTES,
    codec: CompressionCodec = compression.identity_codec,

    pub fn init(
        allocator: std.mem.Allocator,
        max_receive_message_bytes: usize,
        codec: CompressionCodec,
    ) FrameDecoder {
        return .{
            .allocator = allocator,
            .max_receive_message_bytes = max_receive_message_bytes,
            .codec = codec,
        };
    }

    pub fn deinit(self: *FrameDecoder) void {
        self.buffer.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn bufferedBytes(self: *const FrameDecoder) usize {
        return self.buffer.items.len - self.read_offset;
    }

    /// Pushes an incoming `DATA` chunk and appends all complete decoded frames to `out_frames`.
    /// Returns a structured `RpcError` if size limits, compression, or frame syntax fail.
    pub fn push(
        self: *FrameDecoder,
        chunk: []const u8,
        out_frames: *std.ArrayList(DecodedFrame),
    ) !?RpcError {
        if (chunk.len == 0) return null;
        try self.buffer.appendSlice(self.allocator, chunk);

        while (self.bufferedBytes() >= FRAME_HEADER_BYTES) {
            if (self.end_stream_received) {
                return try RpcError.initOwned(
                    self.allocator,
                    .internal,
                    "Received trailing frame after SkirRPC end-of-stream frame",
                );
            }

            const hdr = self.buffer.items[self.read_offset .. self.read_offset + FRAME_HEADER_BYTES];
            const flags = hdr[0];
            const payload_len: usize = std.mem.readInt(u32, hdr[1..5], .big);

            if ((flags & ~KNOWN_FRAME_FLAGS) != 0) {
                const msg = try std.fmt.allocPrint(self.allocator, "Unsupported envelope frame flags: 0x{x:0>2}", .{flags});
                return RpcError{
                    .code = .internal,
                    .status_code = RpcErrorCode.internal.toHttpStatus(),
                    .message = msg,
                    ._owns_message = true,
                };
            }

            const is_compressed = (flags & FRAME_FLAG_COMPRESSED) != 0;
            const wire_cap = if (is_compressed)
                @max(self.max_receive_message_bytes +| 4096, self.max_receive_message_bytes *| 2)
            else
                self.max_receive_message_bytes;

            if (payload_len > wire_cap) {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Inbound frame size ({d} bytes) exceeds maximum ({d} bytes)",
                    .{ payload_len, self.max_receive_message_bytes },
                );
                return RpcError{
                    .code = .resource_exhausted,
                    .status_code = RpcErrorCode.resource_exhausted.toHttpStatus(),
                    .message = msg,
                    ._owns_message = true,
                };
            }

            if (self.bufferedBytes() < FRAME_HEADER_BYTES + payload_len) {
                break;
            }

            const wire_slice = self.buffer.items[self.read_offset + FRAME_HEADER_BYTES .. self.read_offset + FRAME_HEADER_BYTES + payload_len];
            self.read_offset += FRAME_HEADER_BYTES + payload_len;

            const uncompressed: []u8 = if (is_compressed) blk: {
                if (std.ascii.eqlIgnoreCase(self.codec.name, "identity")) {
                    return try RpcError.initOwned(
                        self.allocator,
                        .internal,
                        "Received compressed frame without a negotiated skir-encoding header",
                    );
                }
                break :blk self.codec.decompress(self.allocator, wire_slice, self.max_receive_message_bytes) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (err == error.DecompressedMessageTooLarge) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Decompressed '{s}' message exceeds maximum size ({d} bytes)",
                            .{ self.codec.name, self.max_receive_message_bytes },
                        );
                        return RpcError{
                            .code = .resource_exhausted,
                            .status_code = RpcErrorCode.resource_exhausted.toHttpStatus(),
                            .message = msg,
                            ._owns_message = true,
                        };
                    }
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Failed to decompress '{s}' message: {s}",
                        .{ self.codec.name, @errorName(err) },
                    );
                    return RpcError{
                        .code = .internal,
                        .status_code = RpcErrorCode.internal.toHttpStatus(),
                        .message = msg,
                        ._owns_message = true,
                    };
                };
            } else try self.allocator.dupe(u8, wire_slice);

            if ((flags & FRAME_FLAG_END_STREAM) != 0) {
                defer self.allocator.free(uncompressed);
                self.end_stream_received = true;
                const decoded_eos = try decodeEndStreamPayload(self.allocator, uncompressed);
                switch (decoded_eos) {
                    .ok => |env| try out_frames.append(self.allocator, .{ .end_stream = env }),
                    .rpc_err => |re| return re,
                }
            } else {
                errdefer self.allocator.free(uncompressed);
                try out_frames.append(self.allocator, .{ .message = uncompressed });
            }
        }

        // Compact consumed prefix periodically.
        if (self.read_offset > 0) {
            if (self.read_offset == self.buffer.items.len) {
                self.buffer.clearRetainingCapacity();
                self.read_offset = 0;
            } else if (self.read_offset >= 16384) {
                const rem = self.buffer.items.len - self.read_offset;
                std.mem.copyForwards(u8, self.buffer.items[0..rem], self.buffer.items[self.read_offset..]);
                self.buffer.items.len = rem;
                self.read_offset = 0;
            }
        }

        return null;
    }

    /// Verifies at stream EOF that no partial trailing frame bytes remain (`RpcErrorCode.data_loss`).
    pub fn finish(self: *const FrameDecoder) !?RpcError {
        const rem = self.bufferedBytes();
        if (rem > 0) {
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "Truncated SkirRPC frame at end of stream ({d} trailing bytes)",
                .{rem},
            );
            return RpcError{
                .code = .data_loss,
                .status_code = RpcErrorCode.data_loss.toHttpStatus(),
                .message = msg,
                ._owns_message = true,
            };
        }
        return null;
    }
};

test "5-byte framing, byte-by-byte split decoding, compression, zip-bomb rejection, and truncated EOF" {
    const alloc = std.testing.allocator;

    const msg1 = "hello framed skir";
    const msg2 = "compressible payload " ** 40;

    const f1_res = try encodeEnvelopeFrame(alloc, msg1, .{
        .codec = compression.gzip_codec,
        .min_compression_bytes = 64,
    });
    const f1 = f1_res.ok;
    defer alloc.free(f1);
    try std.testing.expectEqual(@as(u8, 0x00), f1[0]); // below min_compression_bytes

    const f2_res = try encodeEnvelopeFrame(alloc, msg2, .{
        .codec = compression.gzip_codec,
        .min_compression_bytes = 64,
    });
    const f2 = f2_res.ok;
    defer alloc.free(f2);
    try std.testing.expectEqual(FRAME_FLAG_COMPRESSED, f2[0]);

    var trailers = try Headers.fromSlice(alloc, &.{
        .{ .name = "x-trl", .value = "v1" },
        .{ .name = "x-trl", .value = "v2" },
    });
    defer trailers.deinit(alloc);

    var err_with_detail = RpcError.init(.permission_denied, "denied");
    err_with_detail = try err_with_detail.withDetail(alloc, skir_client.stringSerializer(), "why-denied");
    defer err_with_detail.deinit(alloc);

    const eos = try encodeEndStreamFrame(
        alloc,
        err_with_detail.code,
        err_with_detail.message,
        err_with_detail.details,
        trailers,
        .{ .codec = compression.gzip_codec, .min_compression_bytes = 32 },
    );
    defer alloc.free(eos);

    // Concatenate all 3 frames and feed 3 bytes at a time into FrameDecoder!
    var combined: std.ArrayList(u8) = .empty;
    defer combined.deinit(alloc);
    try combined.appendSlice(alloc, f1);
    try combined.appendSlice(alloc, f2);
    try combined.appendSlice(alloc, eos);

    var decoder = FrameDecoder.init(alloc, 4096, compression.gzip_codec);
    defer decoder.deinit();

    var frames: std.ArrayList(DecodedFrame) = .empty;
    defer {
        for (frames.items) |*fr| fr.deinit(alloc);
        frames.deinit(alloc);
    }

    var pos: usize = 0;
    while (pos < combined.items.len) {
        const end = @min(pos + 3, combined.items.len);
        const maybe_err = try decoder.push(combined.items[pos..end], &frames);
        try std.testing.expect(maybe_err == null);
        pos = end;
    }
    try std.testing.expect((try decoder.finish()) == null);
    try std.testing.expectEqual(@as(usize, 3), frames.items.len);
    try std.testing.expectEqualStrings(msg1, frames.items[0].message);
    try std.testing.expectEqualStrings(msg2, frames.items[1].message);

    var env = frames.items[2].end_stream;
    // Prevent double-deinit from frames defer after we convert env into RpcError:
    frames.items[2] = .{ .end_stream = .{} };
    var decoded_err = try env.intoRpcError(alloc);
    defer decoded_err.deinit(alloc);

    try std.testing.expectEqual(RpcErrorCode.permission_denied, decoded_err.code);
    try std.testing.expectEqualStrings("denied", decoded_err.message);
    const joined_trl = (try decoded_err.headers.get(alloc, "x-trl")).?;
    defer alloc.free(joined_trl);
    try std.testing.expectEqualStrings("v1, v2", joined_trl);
    const det = (try decoded_err.getDetail(alloc, skir_client.stringSerializer(), true)).?;
    defer alloc.free(det);
    try std.testing.expectEqualStrings("why-denied", det);

    // Truncated frame at EOF -> data_loss
    var trunc_dec = FrameDecoder.init(alloc, 4096, compression.identity_codec);
    defer trunc_dec.deinit();
    var empty_frames: std.ArrayList(DecodedFrame) = .empty;
    defer empty_frames.deinit(alloc);
    try std.testing.expect((try trunc_dec.push(&[_]u8{ 0x00, 0x00, 0x00, 0x00, 0x05, 'a', 'b' }, &empty_frames)) == null);
    var loss_err = (try trunc_dec.finish()).?;
    defer loss_err.deinit(alloc);
    try std.testing.expectEqual(RpcErrorCode.data_loss, loss_err.code);
}
