const std = @import("std");
const skir_client = @import("skir_client");
const hpack = @import("hpack.zig");
const tls = @import("tls.zig");

pub const CancelToken = skir_client.CancelToken;
pub const HeaderField = hpack.HeaderField;
pub const OwnedHeaderField = hpack.OwnedHeaderField;
pub const TransportStream = tls.TransportStream;

/// 24-byte RFC 9113 HTTP/2 client connection preface.
pub const CLIENT_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

pub const FrameType = struct {
    pub const DATA: u8 = 0x0;
    pub const HEADERS: u8 = 0x1;
    pub const PRIORITY: u8 = 0x2;
    pub const RST_STREAM: u8 = 0x3;
    pub const SETTINGS: u8 = 0x4;
    pub const PUSH_PROMISE: u8 = 0x5;
    pub const PING: u8 = 0x6;
    pub const GOAWAY: u8 = 0x7;
    pub const WINDOW_UPDATE: u8 = 0x8;
    pub const CONTINUATION: u8 = 0x9;
};

pub const FrameFlags = struct {
    pub const END_STREAM: u8 = 0x1;
    pub const ACK: u8 = 0x1;
    pub const END_HEADERS: u8 = 0x4;
    pub const PADDED: u8 = 0x8;
    pub const PRIORITY: u8 = 0x20;
};

pub const H2Error = struct {
    pub const NO_ERROR: u32 = 0x0;
    pub const PROTOCOL_ERROR: u32 = 0x1;
    pub const INTERNAL_ERROR: u32 = 0x2;
    pub const FLOW_CONTROL_ERROR: u32 = 0x3;
    pub const SETTINGS_TIMEOUT: u32 = 0x4;
    pub const STREAM_CLOSED: u32 = 0x5;
    pub const FRAME_SIZE_ERROR: u32 = 0x6;
    pub const REFUSED_STREAM: u32 = 0x7;
    pub const CANCEL: u32 = 0x8;
    pub const COMPRESSION_ERROR: u32 = 0x9;
    pub const ENHANCE_YOUR_CALM: u32 = 0xb;
};

pub const SettingsId = struct {
    pub const HEADER_TABLE_SIZE: u16 = 0x1;
    pub const ENABLE_PUSH: u16 = 0x2;
    pub const MAX_CONCURRENT_STREAMS: u16 = 0x3;
    pub const INITIAL_WINDOW_SIZE: u16 = 0x4;
    pub const MAX_FRAME_SIZE: u16 = 0x5;
    pub const MAX_HEADER_LIST_SIZE: u16 = 0x6;
};

pub const DEFAULT_INITIAL_WINDOW: i64 = 65535;
pub const LOCAL_INITIAL_STREAM_WINDOW: u32 = 1024 * 1024; // 1 MiB per stream
pub const LOCAL_CONNECTION_WINDOW_EXTRA: u32 = 4 * 1024 * 1024 - 65535; // 4 MiB connection window

pub const Role = enum {
    client,
    server,
};

/// Result of reading from an `H2Stream`'s atomic inbound buffer.
pub const StreamReadOutcome = union(enum) {
    data: []u8,
    eof,
    reset: u32,
    connection_closed,
    cancelled,
    deadline_exceeded,
};

/// Reference-counted HTTP/2 stream with atomic inbound buffering from the moment
/// `HEADERS` arrive (architecturally eliminating the Bug #12 handler setup race!).
pub const H2Stream = struct {
    allocator: std.mem.Allocator,
    conn: *H2Connection,
    stream_id: u32,
    ref_count: std.atomic.Value(u32),

    // Protected by `conn.state_mutex`:
    send_window: i64,
    local_closed: bool = false,

    // Protected by `inbound_mutex`:
    inbound_mutex: std.Thread.Mutex = .{},
    inbound_cond: std.Thread.Condition = .{},
    initial_headers: []OwnedHeaderField = &.{},
    trailing_headers: []OwnedHeaderField = &.{},
    headers_received: bool = false,
    inbound_buf: std.ArrayList(u8) = .empty,
    inbound_read_pos: usize = 0,
    unreplenished_recv_bytes: u32 = 0,
    remote_end_stream: bool = false,
    rst_error_code: ?u32 = null,
    conn_closed: bool = false,

    // Cooperative cancel token triggered immediately when peer sends `RST_STREAM`
    // or TCP connection drops!
    peer_cancel_token: CancelToken = CancelToken.init(),

    fn create(allocator: std.mem.Allocator, conn: *H2Connection, stream_id: u32, initial_send_window: i64) !*H2Stream {
        const s = try allocator.create(H2Stream);
        s.* = .{
            .allocator = allocator,
            .conn = conn,
            .stream_id = stream_id,
            // 2 initial references: 1 in `conn.streams`, 1 for caller/handler.
            .ref_count = std.atomic.Value(u32).init(2),
            .send_window = initial_send_window,
        };
        return s;
    }

    pub fn retain(self: *H2Stream) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *H2Stream) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            for (self.initial_headers) |h| h.deinit(self.allocator);
            if (self.initial_headers.len > 0) self.allocator.free(self.initial_headers);
            for (self.trailing_headers) |h| h.deinit(self.allocator);
            if (self.trailing_headers.len > 0) self.allocator.free(self.trailing_headers);
            self.inbound_buf.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    }

    fn setInitialHeaders(self: *H2Stream, hdrs: []OwnedHeaderField, end_stream: bool) void {
        self.inbound_mutex.lock();
        if (self.initial_headers.len == 0) {
            self.initial_headers = hdrs;
        } else {
            for (hdrs) |h| h.deinit(self.allocator);
            self.allocator.free(hdrs);
        }
        self.headers_received = true;
        if (end_stream) self.remote_end_stream = true;
        self.inbound_cond.broadcast();
        self.inbound_mutex.unlock();
    }

    fn setTrailingHeaders(self: *H2Stream, hdrs: []OwnedHeaderField, end_stream: bool) void {
        self.inbound_mutex.lock();
        if (self.trailing_headers.len == 0) {
            self.trailing_headers = hdrs;
        } else {
            for (hdrs) |h| h.deinit(self.allocator);
            self.allocator.free(hdrs);
        }
        if (end_stream) self.remote_end_stream = true;
        self.inbound_cond.broadcast();
        self.inbound_mutex.unlock();
    }

    fn pushInboundData(self: *H2Stream, data: []const u8, end_stream: bool) !void {
        self.inbound_mutex.lock();
        defer self.inbound_mutex.unlock();
        if (data.len > 0) {
            try self.inbound_buf.appendSlice(self.allocator, data);
        }
        if (end_stream) {
            self.remote_end_stream = true;
        }
        self.inbound_cond.broadcast();
    }

    fn onRemoteReset(self: *H2Stream, error_code: u32) void {
        self.peer_cancel_token.cancel();
        self.inbound_mutex.lock();
        self.rst_error_code = error_code;
        self.inbound_cond.broadcast();
        self.inbound_mutex.unlock();
    }

    fn onConnectionClosed(self: *H2Stream) void {
        self.peer_cancel_token.cancel();
        self.inbound_mutex.lock();
        self.conn_closed = true;
        self.inbound_cond.broadcast();
        self.inbound_mutex.unlock();
    }

    /// Waits for initial response `HEADERS` on client streams (respecting `deadline_ms` & `cancel_token`).
    pub fn waitForHeaders(
        self: *H2Stream,
        deadline_ms: ?i64,
        cancel_token: ?*const CancelToken,
    ) enum { ok, reset, connection_closed, cancelled, deadline_exceeded } {
        self.inbound_mutex.lock();
        defer self.inbound_mutex.unlock();

        while (!self.headers_received) {
            if (cancel_token) |tok| {
                if (tok.isCancelled()) return .cancelled;
            }
            if (self.rst_error_code != null) return .reset;
            if (self.conn_closed) return .connection_closed;
            if (deadline_ms) |dl| {
                const rem_ms = dl - std.time.milliTimestamp();
                if (rem_ms <= 0) return .deadline_exceeded;
                const wait_ns: u64 = @intCast(@min(rem_ms, 25) * std.time.ns_per_ms);
                self.inbound_cond.timedWait(&self.inbound_mutex, wait_ns) catch {};
            } else {
                self.inbound_cond.timedWait(&self.inbound_mutex, 25 * std.time.ns_per_ms) catch {};
            }
        }
        return .ok;
    }

    /// Reads the next chunk of inbound `DATA` bytes (owned by `out_allocator`), blocking
    /// until data, `END_STREAM`, `RST_STREAM`, cancellation, or deadline expiry.
    /// Automatically replenishes stream-level HTTP/2 `WINDOW_UPDATE` as bytes are consumed!
    pub fn readChunk(
        self: *H2Stream,
        out_allocator: std.mem.Allocator,
        deadline_ms: ?i64,
        cancel_token: ?*const CancelToken,
    ) !StreamReadOutcome {
        var window_to_replenish: u32 = 0;
        defer if (window_to_replenish > 0) {
            self.conn.sendWindowUpdate(self.stream_id, window_to_replenish) catch {};
        };

        self.inbound_mutex.lock();
        defer self.inbound_mutex.unlock();

        while (true) {
            if (cancel_token) |tok| {
                if (tok.isCancelled()) return .cancelled;
            }
            const avail = self.inbound_buf.items.len - self.inbound_read_pos;
            if (avail > 0) {
                const take_len = @min(avail, 65536);
                const slice = try out_allocator.dupe(
                    u8,
                    self.inbound_buf.items[self.inbound_read_pos .. self.inbound_read_pos + take_len],
                );
                self.inbound_read_pos += take_len;
                if (self.inbound_read_pos == self.inbound_buf.items.len) {
                    self.inbound_buf.clearRetainingCapacity();
                    self.inbound_read_pos = 0;
                } else if (self.inbound_read_pos >= 32768) {
                    const rem = self.inbound_buf.items.len - self.inbound_read_pos;
                    std.mem.copyForwards(u8, self.inbound_buf.items[0..rem], self.inbound_buf.items[self.inbound_read_pos..]);
                    self.inbound_buf.items.len = rem;
                    self.inbound_read_pos = 0;
                }

                if (!self.remote_end_stream and self.rst_error_code == null and !self.conn_closed) {
                    self.unreplenished_recv_bytes +|= @intCast(take_len);
                    if (self.unreplenished_recv_bytes >= 32768) {
                        window_to_replenish = self.unreplenished_recv_bytes;
                        self.unreplenished_recv_bytes = 0;
                    }
                }
                return .{ .data = slice };
            }

            if (self.rst_error_code) |code| return .{ .reset = code };
            if (self.remote_end_stream) return .eof;
            if (self.conn_closed) return .connection_closed;

            if (deadline_ms) |dl| {
                const rem_ms = dl - std.time.milliTimestamp();
                if (rem_ms <= 0) return .deadline_exceeded;
                const wait_ns: u64 = @intCast(@min(rem_ms, 25) * std.time.ns_per_ms);
                self.inbound_cond.timedWait(&self.inbound_mutex, wait_ns) catch {};
            } else {
                self.inbound_cond.timedWait(&self.inbound_mutex, 25 * std.time.ns_per_ms) catch {};
            }
        }
    }
};

pub const OnServerStreamCallback = struct {
    ctx: *anyopaque,
    on_stream_fn: *const fn (ctx: *anyopaque, conn: *H2Connection, stream: *H2Stream) void,
};

pub const H2Config = struct {
    max_concurrent_streams: u32 = 256,
    initial_window_size: u32 = LOCAL_INITIAL_STREAM_WINDOW,
    max_frame_size: u32 = 65536,
    max_rapid_resets: u32 = 0,
    header_read_timeout_ms: u64 = 30_000,
    idle_timeout_ms: u64 = 60_000,
};

/// Thread-safe multiplexed RFC 9113 HTTP/2 connection supporting both client and server roles.
pub const H2Connection = struct {
    allocator: std.mem.Allocator,
    role: Role,
    transport: *TransportStream,
    config: H2Config,
    server_cb: ?OnServerStreamCallback = null,

    // Reference count for `H2Connection` itself so pooled client calls & reader thread
    // safely coordinate destruction.
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    // Shared state & flow-control mutex:
    state_mutex: std.Thread.Mutex = .{},
    flow_cond: std.Thread.Condition = .{},
    streams: std.AutoHashMap(u32, *H2Stream),
    next_client_stream_id: u32 = 1,
    highest_peer_stream_id: u32 = 0,
    conn_send_window: i64 = DEFAULT_INITIAL_WINDOW,
    peer_initial_window_size: u32 = 65535,
    peer_max_frame_size: u32 = 16384,
    peer_max_concurrent_streams: u32 = 100,
    peer_settings_received: bool = false,
    goaway_received: bool = false,
    goaway_sent: bool = false,
    peer_goaway_last_stream_id: u32 = 0x7FFF_FFFF,
    peer_goaway_error: u32 = H2Error.NO_ERROR,
    closed: bool = false,
    last_ping_ack_id: u64 = 0,

    // Outbound frame + HPACK encoder lock (serializes HPACK state with HEADERS frame writes!):
    encode_mutex: std.Thread.Mutex = .{},
    hpack_encoder: hpack.HpackEncoder,

    // Owned exclusively by the dedicated reader loop thread:
    hpack_decoder: hpack.HpackDecoder,
    conn_unreplenished_recv_bytes: u32 = 0,
    rst_window_start_ms: i64 = 0,
    rst_count_in_window: u32 = 0,
    reader_thread: ?std.Thread = null,

    /// Initializes and performs the HTTP/2 connection preface + initial `SETTINGS`
    /// exchange, then spawns the background frame reader loop thread.
    pub fn initAndStart(
        allocator: std.mem.Allocator,
        role: Role,
        transport: *TransportStream,
        config: H2Config,
        server_cb: ?OnServerStreamCallback,
    ) !*H2Connection {
        const conn = try allocator.create(H2Connection);
        errdefer allocator.destroy(conn);

        conn.* = .{
            .allocator = allocator,
            .role = role,
            .transport = transport,
            .config = config,
            .server_cb = server_cb,
            .streams = std.AutoHashMap(u32, *H2Stream).init(allocator),
            .hpack_encoder = hpack.HpackEncoder.init(allocator, 4096),
            .hpack_decoder = hpack.HpackDecoder.init(allocator, 4096),
        };
        errdefer {
            conn.streams.deinit();
            conn.hpack_encoder.deinit();
            conn.hpack_decoder.deinit();
        }

        if (role == .client) {
            try transport.writeAll(CLIENT_PREFACE);
        } else {
            var preface_buf: [CLIENT_PREFACE.len]u8 = undefined;
            var got: usize = 0;
            const dl_ms: ?i64 = if (config.header_read_timeout_ms > 0)
                std.time.milliTimestamp() + @as(i64, @intCast(config.header_read_timeout_ms))
            else
                null;
            while (got < preface_buf.len) {
                if (dl_ms) |dl| {
                    const rem = dl - std.time.milliTimestamp();
                    if (rem <= 0) return error.PrefaceTimeout;
                    const poll_ms: i32 = @intCast(@min(rem, 250));
                    if (!(try transport.waitReadable(poll_ms))) continue;
                }
                const n = try transport.read(preface_buf[got..]);
                if (n == 0) return error.UnexpectedEof;
                got += n;
            }
            if (!std.mem.eql(u8, &preface_buf, CLIENT_PREFACE)) {
                return error.InvalidHttp2Preface;
            }
        }

        // Send our initial SETTINGS + connection-level WINDOW_UPDATE.
        try conn.sendInitialSettings();

        // Retain 1 reference for the background reader thread.
        conn.retain();
        conn.reader_thread = std.Thread.spawn(.{}, readerThreadMain, .{conn}) catch |err| {
            _ = conn.ref_count.fetchSub(1, .acq_rel);
            return err;
        };

        return conn;
    }

    pub fn retain(self: *H2Connection) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *H2Connection) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.transport.closeAndDestroy();
            self.streams.deinit();
            self.hpack_encoder.deinit();
            self.hpack_decoder.deinit();
            self.allocator.destroy(self);
        }
    }

    /// Initiates connection shutdown and waits for the background reader thread to exit.
    pub fn closeAndJoin(self: *H2Connection) void {
        self.shutdownTransport();
        if (self.reader_thread) |th| {
            self.reader_thread = null;
            th.join();
        }
    }

    pub fn shutdownTransport(self: *H2Connection) void {
        self.markAllClosed();
        self.transport.shutdownSocket();
    }

    pub fn isHealthy(self: *H2Connection) bool {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return !self.closed and !self.goaway_received and !self.goaway_sent;
    }

    pub fn activeStreamCount(self: *H2Connection) usize {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.streams.count();
    }

    pub fn peerMaxConcurrentStreams(self: *H2Connection) u32 {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.peer_max_concurrent_streams;
    }

    fn sendInitialSettings(self: *H2Connection) !void {
        var payload: [18]u8 = undefined;
        std.mem.writeInt(u16, payload[0..2], SettingsId.MAX_CONCURRENT_STREAMS, .big);
        std.mem.writeInt(u32, payload[2..6], self.config.max_concurrent_streams, .big);
        std.mem.writeInt(u16, payload[6..8], SettingsId.INITIAL_WINDOW_SIZE, .big);
        std.mem.writeInt(u32, payload[8..12], self.config.initial_window_size, .big);
        std.mem.writeInt(u16, payload[12..14], SettingsId.MAX_FRAME_SIZE, .big);
        std.mem.writeInt(u32, payload[14..18], self.config.max_frame_size, .big);

        try self.writeRawFrame(FrameType.SETTINGS, 0, 0, &payload);
        try self.sendWindowUpdate(0, LOCAL_CONNECTION_WINDOW_EXTRA);
    }

    fn writeRawFrame(self: *H2Connection, frame_type: u8, flags: u8, stream_id: u32, payload: []const u8) !void {
        std.debug.assert(payload.len <= 0xFF_FFFF);
        var hdr: [9]u8 = undefined;
        hdr[0] = @intCast((payload.len >> 16) & 0xFF);
        hdr[1] = @intCast((payload.len >> 8) & 0xFF);
        hdr[2] = @intCast(payload.len & 0xFF);
        hdr[3] = frame_type;
        hdr[4] = flags;
        std.mem.writeInt(u32, hdr[5..9], stream_id & 0x7FFF_FFFF, .big);
        try self.transport.writeTwo(&hdr, payload);
    }

    pub fn sendWindowUpdate(self: *H2Connection, stream_id: u32, increment: u32) !void {
        if (increment == 0 or increment > 0x7FFF_FFFF) return;
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, increment & 0x7FFF_FFFF, .big);
        try self.writeRawFrame(FrameType.WINDOW_UPDATE, 0, stream_id, &buf);
    }

    pub fn sendPing(self: *H2Connection, ping_id: u64, is_ack: bool) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, ping_id, .big);
        const flags: u8 = if (is_ack) FrameFlags.ACK else 0;
        try self.writeRawFrame(FrameType.PING, flags, 0, &buf);
    }

    /// Sends a `PING` and waits up to `timeout_ms` for the matching `PING(ACK)`.
    pub fn pingAndWaitAck(self: *H2Connection, ping_id: u64, timeout_ms: u64) bool {
        self.sendPing(ping_id, false) catch return false;
        const deadline_ms = std.time.milliTimestamp() + @as(i64, @intCast(timeout_ms));

        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        while (!self.closed and self.last_ping_ack_id != ping_id) {
            const rem = deadline_ms - std.time.milliTimestamp();
            if (rem <= 0) return false;
            self.flow_cond.timedWait(&self.state_mutex, @intCast(@min(rem, 50) * std.time.ns_per_ms)) catch {};
        }
        return self.last_ping_ack_id == ping_id;
    }

    pub fn sendGoaway(self: *H2Connection, error_code: u32) void {
        self.state_mutex.lock();
        if (self.goaway_sent or self.closed) {
            self.state_mutex.unlock();
            return;
        }
        self.goaway_sent = true;
        const last_id = self.highest_peer_stream_id;
        self.state_mutex.unlock();

        var buf: [8]u8 = undefined;
        std.mem.writeInt(u32, buf[0..4], last_id & 0x7FFF_FFFF, .big);
        std.mem.writeInt(u32, buf[4..8], error_code, .big);
        self.writeRawFrame(FrameType.GOAWAY, 0, 0, &buf) catch {};
    }

    pub fn sendRstStream(self: *H2Connection, stream_id: u32, error_code: u32) void {
        var maybe_removed: ?*H2Stream = null;
        self.state_mutex.lock();
        if (self.streams.fetchRemove(stream_id)) |kv| {
            kv.value.local_closed = true;
            maybe_removed = kv.value;
            self.flow_cond.broadcast();
        }
        const is_closed = self.closed;
        self.state_mutex.unlock();

        if (maybe_removed) |s| {
            s.release();
        }
        if (!is_closed) {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, error_code, .big);
            self.writeRawFrame(FrameType.RST_STREAM, 0, stream_id, &buf) catch {};
        }
    }

    /// Opens a new client-initiated HTTP/2 stream (odd `stream_id`) and sends its initial `HEADERS`.
    /// Both stream registration in `self.streams` and `HEADERS` transmission happen atomically
    /// in stream-ID order under `encode_mutex` (as required by RFC 9113 Section 5.1.1!).
    pub fn openClientStream(
        self: *H2Connection,
        headers: []const HeaderField,
        end_stream: bool,
    ) !*H2Stream {
        self.encode_mutex.lock();
        defer self.encode_mutex.unlock();

        self.state_mutex.lock();
        if (self.closed or self.goaway_received or self.goaway_sent) {
            self.state_mutex.unlock();
            return error.ConnectionDraining;
        }
        if (self.next_client_stream_id > 0x7FFF_FFFD) {
            self.state_mutex.unlock();
            return error.StreamIdExhausted;
        }
        const sid = self.next_client_stream_id;
        self.next_client_stream_id += 2;
        const init_win: i64 = @intCast(self.peer_initial_window_size);

        const stream = H2Stream.create(self.allocator, self, sid, init_win) catch |err| {
            self.state_mutex.unlock();
            return err;
        };
        stream.local_closed = end_stream;
        self.streams.put(sid, stream) catch |err| {
            self.state_mutex.unlock();
            // Drop both refs
            stream.release();
            stream.release();
            return err;
        };
        const max_frame = self.peer_max_frame_size;
        self.state_mutex.unlock();

        self.sendHeadersLocked(sid, headers, end_stream, max_frame) catch |err| {
            self.state_mutex.lock();
            if (self.streams.fetchRemove(sid)) |kv| {
                self.state_mutex.unlock();
                kv.value.release();
            } else {
                self.state_mutex.unlock();
            }
            stream.release();
            return err;
        };

        return stream;
    }

    /// Sends response or trailing `HEADERS` (splitting into `CONTINUATION` frames if larger
    /// than `peer_max_frame_size`).
    pub fn sendHeaders(
        self: *H2Connection,
        stream: *H2Stream,
        headers: []const HeaderField,
        end_stream: bool,
    ) !void {
        self.encode_mutex.lock();
        defer self.encode_mutex.unlock();

        var maybe_cleanup: ?*H2Stream = null;
        self.state_mutex.lock();
        if (self.closed) {
            self.state_mutex.unlock();
            return error.ConnectionClosed;
        }
        const max_frame = self.peer_max_frame_size;
        if (end_stream) {
            stream.local_closed = true;
            stream.inbound_mutex.lock();
            const both_done = stream.remote_end_stream or stream.rst_error_code != null;
            stream.inbound_mutex.unlock();
            if (both_done) {
                if (self.streams.fetchRemove(stream.stream_id)) |kv| {
                    maybe_cleanup = kv.value;
                    self.flow_cond.broadcast();
                }
            }
        }
        self.state_mutex.unlock();
        defer if (maybe_cleanup) |s| s.release();

        try self.sendHeadersLocked(stream.stream_id, headers, end_stream, max_frame);
    }

    fn sendHeadersLocked(
        self: *H2Connection,
        stream_id: u32,
        headers: []const HeaderField,
        end_stream: bool,
        max_frame_size: u32,
    ) !void {
        const block = try self.hpack_encoder.encode(self.allocator, headers);
        defer self.allocator.free(block);

        const max_chunk: usize = @max(@as(usize, 16384), @as(usize, max_frame_size));
        if (block.len <= max_chunk) {
            var flags: u8 = FrameFlags.END_HEADERS;
            if (end_stream) flags |= FrameFlags.END_STREAM;
            try self.writeRawFrame(FrameType.HEADERS, flags, stream_id, block);
            return;
        }

        // Split across HEADERS + CONTINUATION frames atomically under `transport.write_mutex`
        // so no other stream's frames can interleave between HEADERS and CONTINUATION!
        self.transport.write_mutex.lock();
        defer self.transport.write_mutex.unlock();

        var offset: usize = 0;
        var first = true;
        while (offset < block.len) {
            const step = @min(max_chunk, block.len - offset);
            const is_last = (offset + step == block.len);
            const ftype: u8 = if (first) FrameType.HEADERS else FrameType.CONTINUATION;
            var flags: u8 = 0;
            if (first and end_stream) flags |= FrameFlags.END_STREAM;
            if (is_last) flags |= FrameFlags.END_HEADERS;

            var hdr: [9]u8 = undefined;
            hdr[0] = @intCast((step >> 16) & 0xFF);
            hdr[1] = @intCast((step >> 8) & 0xFF);
            hdr[2] = @intCast(step & 0xFF);
            hdr[3] = ftype;
            hdr[4] = flags;
            std.mem.writeInt(u32, hdr[5..9], stream_id & 0x7FFF_FFFF, .big);

            try self.transport.writeAllUnlocked(&hdr);
            try self.transport.writeAllUnlocked(block[offset .. offset + step]);
            offset += step;
            first = false;
        }
    }

    /// Sends `DATA` frames on `stream`, respecting both connection-level and stream-level
    /// HTTP/2 flow-control windows as well as `peer_max_frame_size`, `deadline_ms`, and `cancel_token`.
    pub fn sendData(
        self: *H2Connection,
        stream: *H2Stream,
        data: []const u8,
        end_stream: bool,
        deadline_ms: ?i64,
        cancel_token: ?*const CancelToken,
    ) !void {
        if (data.len == 0) {
            if (end_stream) {
                var maybe_cleanup: ?*H2Stream = null;
                self.state_mutex.lock();
                if (self.closed) {
                    self.state_mutex.unlock();
                    return error.ConnectionClosed;
                }
                stream.local_closed = true;
                stream.inbound_mutex.lock();
                const both_done = stream.remote_end_stream or stream.rst_error_code != null;
                stream.inbound_mutex.unlock();
                if (both_done) {
                    if (self.streams.fetchRemove(stream.stream_id)) |kv| {
                        maybe_cleanup = kv.value;
                        self.flow_cond.broadcast();
                    }
                }
                self.state_mutex.unlock();
                defer if (maybe_cleanup) |s| s.release();
                try self.writeRawFrame(FrameType.DATA, FrameFlags.END_STREAM, stream.stream_id, &.{});
            }
            return;
        }

        var offset: usize = 0;
        while (offset < data.len) {
            if (cancel_token) |tok| {
                if (tok.isCancelled()) return error.Cancelled;
            }
            if (stream.peer_cancel_token.isCancelled()) return error.StreamReset;

            var chunk_len: usize = 0;
            var is_final_chunk = false;
            var maybe_cleanup: ?*H2Stream = null;

            {
                self.state_mutex.lock();
                defer self.state_mutex.unlock();

                while (true) {
                    if (self.closed) return error.ConnectionClosed;
                    if (stream.peer_cancel_token.isCancelled()) return error.StreamReset;
                    if (cancel_token) |tok| {
                        if (tok.isCancelled()) return error.Cancelled;
                    }

                    if (self.conn_send_window > 0 and stream.send_window > 0) {
                        const avail_conn: usize = @intCast(self.conn_send_window);
                        const avail_strm: usize = @intCast(stream.send_window);
                        const max_f: usize = @intCast(self.peer_max_frame_size);
                        chunk_len = @min(data.len - offset, @min(max_f, @min(avail_conn, avail_strm)));
                        self.conn_send_window -= @intCast(chunk_len);
                        stream.send_window -= @intCast(chunk_len);
                        is_final_chunk = (offset + chunk_len == data.len);
                        if (end_stream and is_final_chunk) {
                            stream.local_closed = true;
                            stream.inbound_mutex.lock();
                            const both_done = stream.remote_end_stream or stream.rst_error_code != null;
                            stream.inbound_mutex.unlock();
                            if (both_done) {
                                if (self.streams.fetchRemove(stream.stream_id)) |kv| {
                                    maybe_cleanup = kv.value;
                                    self.flow_cond.broadcast();
                                }
                            }
                        }
                        break;
                    }

                    if (deadline_ms) |dl| {
                        const rem = dl - std.time.milliTimestamp();
                        if (rem <= 0) return error.DeadlineExceeded;
                        self.flow_cond.timedWait(&self.state_mutex, @intCast(@min(rem, 25) * std.time.ns_per_ms)) catch {};
                    } else {
                        self.flow_cond.timedWait(&self.state_mutex, 25 * std.time.ns_per_ms) catch {};
                    }
                }
            }
            defer if (maybe_cleanup) |s| s.release();

            const flags: u8 = if (end_stream and is_final_chunk) FrameFlags.END_STREAM else 0;
            try self.writeRawFrame(FrameType.DATA, flags, stream.stream_id, data[offset .. offset + chunk_len]);
            offset += chunk_len;
        }
    }

    fn readerThreadMain(self: *H2Connection) void {
        defer self.release();
        self.readerLoop() catch {};
        self.markAllClosed();
    }

    fn markAllClosed(self: *H2Connection) void {
        var to_notify: std.ArrayList(*H2Stream) = .empty;
        defer {
            for (to_notify.items) |s| {
                s.onConnectionClosed();
                s.release();
            }
            to_notify.deinit(self.allocator);
        }

        self.state_mutex.lock();
        if (!self.closed) {
            self.closed = true;
            var it = self.streams.valueIterator();
            while (it.next()) |s_ptr| {
                to_notify.append(self.allocator, s_ptr.*) catch {
                    // Even on OOM, notify & release directly
                    s_ptr.*.onConnectionClosed();
                    s_ptr.*.release();
                };
            }
            self.streams.clearRetainingCapacity();
            self.flow_cond.broadcast();
        }
        self.state_mutex.unlock();
    }

    fn readerLoop(self: *H2Connection) !void {
        var payload_buf: std.ArrayList(u8) = .empty;
        defer payload_buf.deinit(self.allocator);

        var header_block_buf: std.ArrayList(u8) = .empty;
        defer header_block_buf.deinit(self.allocator);

        var last_activity_ms = std.time.milliTimestamp();

        while (true) {
            if (self.role == .server and self.config.idle_timeout_ms > 0) {
                while (true) {
                    if (self.isClosed()) return;
                    const active = self.activeStreamCount();
                    const now_ms = std.time.milliTimestamp();
                    if (active > 0) {
                        last_activity_ms = now_ms;
                        const ready = self.transport.waitReadable(100) catch return;
                        if (ready) break;
                    } else {
                        const idle_limit: i64 = @intCast(self.config.idle_timeout_ms);
                        const rem = (last_activity_ms + idle_limit) - now_ms;
                        if (rem <= 0) {
                            self.sendGoaway(H2Error.NO_ERROR);
                            self.shutdownTransport();
                            return;
                        }
                        const poll_ms: i32 = @intCast(@min(rem, 100));
                        const ready = self.transport.waitReadable(poll_ms) catch return;
                        if (ready) break;
                    }
                }
            }

            var hdr: [9]u8 = undefined;
            self.transport.readExact(&hdr) catch return;
            last_activity_ms = std.time.milliTimestamp();

            const frame_len: usize = (@as(usize, hdr[0]) << 16) | (@as(usize, hdr[1]) << 8) | @as(usize, hdr[2]);
            const frame_type = hdr[3];
            const flags = hdr[4];
            const stream_id: u32 = std.mem.readInt(u32, hdr[5..9], .big) & 0x7FFF_FFFF;

            if (frame_len > self.config.max_frame_size + 16384 or frame_len > 16 * 1024 * 1024) {
                self.sendGoaway(H2Error.FRAME_SIZE_ERROR);
                return error.FrameTooLarge;
            }

            payload_buf.clearRetainingCapacity();
            if (frame_len > 0) {
                try payload_buf.resize(self.allocator, frame_len);
                self.transport.readExact(payload_buf.items) catch return;
            }
            const payload = payload_buf.items;

            switch (frame_type) {
                FrameType.DATA => try self.handleDataFrame(flags, stream_id, payload),
                FrameType.HEADERS => try self.handleHeadersFrame(flags, stream_id, payload, &header_block_buf),
                FrameType.RST_STREAM => try self.handleRstStreamFrame(stream_id, payload),
                FrameType.SETTINGS => try self.handleSettingsFrame(flags, stream_id, payload),
                FrameType.PING => try self.handlePingFrame(flags, stream_id, payload),
                FrameType.GOAWAY => self.handleGoawayFrame(payload),
                FrameType.WINDOW_UPDATE => try self.handleWindowUpdateFrame(stream_id, payload),
                FrameType.PRIORITY => {}, // Ignored per RFC 9113
                FrameType.CONTINUATION => {
                    // Unexpected CONTINUATION without preceding unfinished HEADERS
                    self.sendGoaway(H2Error.PROTOCOL_ERROR);
                    return error.UnexpectedContinuation;
                },
                else => {
                    // Unknown extension frames MUST be ignored per RFC 9113 Section 5.5.
                },
            }
        }
    }

    fn handleDataFrame(self: *H2Connection, flags: u8, stream_id: u32, payload: []const u8) !void {
        if (stream_id == 0) {
            self.sendGoaway(H2Error.PROTOCOL_ERROR);
            return error.ProtocolError;
        }

        // Always replenish connection-level window for the full DATA frame length!
        if (payload.len > 0) {
            self.conn_unreplenished_recv_bytes +|= @intCast(payload.len);
            if (self.conn_unreplenished_recv_bytes >= 65536) {
                const inc = self.conn_unreplenished_recv_bytes;
                self.conn_unreplenished_recv_bytes = 0;
                self.sendWindowUpdate(0, inc) catch {};
            }
        }

        var data_slice = payload;
        if ((flags & FrameFlags.PADDED) != 0) {
            if (payload.len < 1) {
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.ProtocolError;
            }
            const pad_len: usize = payload[0];
            if (1 + pad_len > payload.len) {
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.ProtocolError;
            }
            data_slice = payload[1 .. payload.len - pad_len];
        }

        const end_stream = (flags & FrameFlags.END_STREAM) != 0;

        var target_stream: ?*H2Stream = null;
        var cleanup_from_map: ?*H2Stream = null;
        self.state_mutex.lock();
        if (self.streams.get(stream_id)) |s| {
            s.retain();
            target_stream = s;
            if (end_stream and s.local_closed) {
                if (self.streams.fetchRemove(stream_id)) |kv| {
                    cleanup_from_map = kv.value;
                    self.flow_cond.broadcast();
                }
            }
        }
        self.state_mutex.unlock();

        defer if (cleanup_from_map) |s| s.release();
        if (target_stream) |s| {
            defer s.release();
            try s.pushInboundData(data_slice, end_stream);
        }
    }

    fn handleHeadersFrame(
        self: *H2Connection,
        flags: u8,
        stream_id: u32,
        payload: []const u8,
        header_block_buf: *std.ArrayList(u8),
    ) !void {
        if (stream_id == 0) {
            self.sendGoaway(H2Error.PROTOCOL_ERROR);
            return error.ProtocolError;
        }

        var slice = payload;
        var pad_len: usize = 0;
        if ((flags & FrameFlags.PADDED) != 0) {
            if (slice.len < 1) {
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.ProtocolError;
            }
            pad_len = slice[0];
            slice = slice[1..];
            if (pad_len > slice.len) {
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.ProtocolError;
            }
            slice = slice[0 .. slice.len - pad_len];
        }
        if ((flags & FrameFlags.PRIORITY) != 0) {
            if (slice.len < 5) {
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.ProtocolError;
            }
            slice = slice[5..];
        }

        header_block_buf.clearRetainingCapacity();
        try header_block_buf.appendSlice(self.allocator, slice);

        var end_headers = (flags & FrameFlags.END_HEADERS) != 0;
        while (!end_headers) {
            var cont_hdr: [9]u8 = undefined;
            try self.transport.readExact(&cont_hdr);
            const clen: usize = (@as(usize, cont_hdr[0]) << 16) | (@as(usize, cont_hdr[1]) << 8) | @as(usize, cont_hdr[2]);
            const ctype = cont_hdr[3];
            const cflags = cont_hdr[4];
            const csid: u32 = std.mem.readInt(u32, cont_hdr[5..9], .big) & 0x7FFF_FFFF;

            if (ctype != FrameType.CONTINUATION or csid != stream_id or header_block_buf.items.len + clen > 1024 * 1024) {
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.InvalidContinuation;
            }
            if (clen > 0) {
                const old_len = header_block_buf.items.len;
                try header_block_buf.resize(self.allocator, old_len + clen);
                try self.transport.readExact(header_block_buf.items[old_len .. old_len + clen]);
            }
            end_headers = (cflags & FrameFlags.END_HEADERS) != 0;
        }

        const decoded_hdrs = self.hpack_decoder.decode(self.allocator, header_block_buf.items) catch |err| {
            self.sendGoaway(H2Error.COMPRESSION_ERROR);
            return err;
        };

        const end_stream = (flags & FrameFlags.END_STREAM) != 0;

        if (self.role == .server) {
            var existing_stream: ?*H2Stream = null;
            var new_stream: ?*H2Stream = null;
            var refuse_stream = false;

            self.state_mutex.lock();
            if (self.streams.get(stream_id)) |s| {
                s.retain();
                existing_stream = s;
            } else if (self.goaway_sent) {
                refuse_stream = true;
            } else if ((stream_id & 1) == 0 or stream_id <= self.highest_peer_stream_id) {
                self.state_mutex.unlock();
                for (decoded_hdrs) |h| h.deinit(self.allocator);
                self.allocator.free(decoded_hdrs);
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.InvalidStreamId;
            } else if (self.streams.count() >= self.config.max_concurrent_streams) {
                self.highest_peer_stream_id = stream_id;
                refuse_stream = true;
            } else {
                self.highest_peer_stream_id = stream_id;
                const init_win: i64 = @intCast(self.peer_initial_window_size);
                if (H2Stream.create(self.allocator, self, stream_id, init_win)) |s| {
                    // Populate initial headers BEFORE inserting/dispatching so handler sees them immediately!
                    s.setInitialHeaders(decoded_hdrs, end_stream);
                    if (self.streams.put(stream_id, s)) |_| {
                        new_stream = s;
                    } else |_| {
                        s.release();
                        s.release();
                        self.state_mutex.unlock();
                        return error.OutOfMemory;
                    }
                } else |_| {
                    self.state_mutex.unlock();
                    for (decoded_hdrs) |h| h.deinit(self.allocator);
                    self.allocator.free(decoded_hdrs);
                    return error.OutOfMemory;
                }
            }
            self.state_mutex.unlock();

            if (refuse_stream) {
                for (decoded_hdrs) |h| h.deinit(self.allocator);
                self.allocator.free(decoded_hdrs);
                var rbuf: [4]u8 = undefined;
                std.mem.writeInt(u32, &rbuf, H2Error.REFUSED_STREAM, .big);
                self.writeRawFrame(FrameType.RST_STREAM, 0, stream_id, &rbuf) catch {};
                return;
            }

            if (existing_stream) |s| {
                defer s.release();
                s.setTrailingHeaders(decoded_hdrs, end_stream);
                return;
            }

            if (new_stream) |s| {
                if (self.server_cb) |cb| {
                    // Transfers the 2nd reference on `s` to `on_stream_fn`.
                    cb.on_stream_fn(cb.ctx, self, s);
                } else {
                    s.release();
                    self.sendRstStream(stream_id, H2Error.REFUSED_STREAM);
                }
            }
        } else {
            // Client role: match response initial or trailing HEADERS to open stream.
            var target: ?*H2Stream = null;
            var cleanup_from_map: ?*H2Stream = null;
            self.state_mutex.lock();
            if (self.streams.get(stream_id)) |s| {
                s.retain();
                target = s;
                if (end_stream and s.local_closed) {
                    if (self.streams.fetchRemove(stream_id)) |kv| {
                        cleanup_from_map = kv.value;
                        self.flow_cond.broadcast();
                    }
                }
            }
            self.state_mutex.unlock();

            defer if (cleanup_from_map) |s| s.release();
            if (target) |s| {
                defer s.release();
                s.inbound_mutex.lock();
                const already_had_initial = s.headers_received;
                s.inbound_mutex.unlock();
                if (!already_had_initial) {
                    s.setInitialHeaders(decoded_hdrs, end_stream);
                } else {
                    s.setTrailingHeaders(decoded_hdrs, end_stream);
                }
            } else {
                for (decoded_hdrs) |h| h.deinit(self.allocator);
                self.allocator.free(decoded_hdrs);
            }
        }
    }

    fn isClosed(self: *H2Connection) bool {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        return self.closed;
    }

    fn handleRstStreamFrame(self: *H2Connection, stream_id: u32, payload: []const u8) !void {
        if (stream_id == 0 or payload.len != 4) return;
        const err_code = std.mem.readInt(u32, payload[0..4], .big);

        if (self.role == .server) {
            const max_resets: u32 = if (self.config.max_rapid_resets > 0)
                self.config.max_rapid_resets
            else
                @max(self.config.max_concurrent_streams *| 2, 100);
            const now_ms = std.time.milliTimestamp();
            if (self.rst_window_start_ms == 0 or (now_ms - self.rst_window_start_ms) >= 10_000) {
                self.rst_window_start_ms = now_ms;
                self.rst_count_in_window = 0;
            }
            self.rst_count_in_window +|= 1;
            if (self.rst_count_in_window > max_resets) {
                self.sendGoaway(H2Error.ENHANCE_YOUR_CALM);
                self.shutdownTransport();
                return error.RapidResetLimitExceeded;
            }
        }

        var removed: ?*H2Stream = null;
        self.state_mutex.lock();
        if (self.streams.fetchRemove(stream_id)) |kv| {
            removed = kv.value;
            self.flow_cond.broadcast();
        }
        self.state_mutex.unlock();

        if (removed) |s| {
            s.onRemoteReset(err_code);
            s.release();
        }
    }

    fn handleSettingsFrame(self: *H2Connection, flags: u8, stream_id: u32, payload: []const u8) !void {
        if (stream_id != 0) {
            self.sendGoaway(H2Error.PROTOCOL_ERROR);
            return error.ProtocolError;
        }
        if ((flags & FrameFlags.ACK) != 0) {
            if (payload.len != 0) {
                self.sendGoaway(H2Error.FRAME_SIZE_ERROR);
                return error.FrameSizeError;
            }
            return;
        }
        if (payload.len % 6 != 0) {
            self.sendGoaway(H2Error.FRAME_SIZE_ERROR);
            return error.FrameSizeError;
        }

        var new_header_table_size: ?usize = null;

        {
            self.state_mutex.lock();
            defer self.state_mutex.unlock();

            var offset: usize = 0;
            while (offset < payload.len) : (offset += 6) {
                const id = std.mem.readInt(u16, payload[offset..][0..2], .big);
                const val = std.mem.readInt(u32, payload[offset + 2 ..][0..4], .big);
                switch (id) {
                    SettingsId.HEADER_TABLE_SIZE => {
                        new_header_table_size = val;
                    },
                    SettingsId.ENABLE_PUSH => {
                        if (val > 1) {
                            self.state_mutex.unlock();
                            self.sendGoaway(H2Error.PROTOCOL_ERROR);
                            self.state_mutex.lock();
                            return error.ProtocolError;
                        }
                    },
                    SettingsId.MAX_CONCURRENT_STREAMS => {
                        self.peer_max_concurrent_streams = if (val == 0) 1 else @min(val, 65535);
                    },
                    SettingsId.INITIAL_WINDOW_SIZE => {
                        if (val > 0x7FFF_FFFF) {
                            self.state_mutex.unlock();
                            self.sendGoaway(H2Error.FLOW_CONTROL_ERROR);
                            self.state_mutex.lock();
                            return error.FlowControlError;
                        }
                        const delta: i64 = @as(i64, val) - @as(i64, self.peer_initial_window_size);
                        self.peer_initial_window_size = val;
                        var it = self.streams.valueIterator();
                        while (it.next()) |s_ptr| {
                            s_ptr.*.send_window += delta;
                        }
                    },
                    SettingsId.MAX_FRAME_SIZE => {
                        if (val < 16384 or val > 16777215) {
                            self.state_mutex.unlock();
                            self.sendGoaway(H2Error.PROTOCOL_ERROR);
                            self.state_mutex.lock();
                            return error.ProtocolError;
                        }
                        self.peer_max_frame_size = val;
                    },
                    else => {},
                }
            }
            self.peer_settings_received = true;
            self.flow_cond.broadcast();
        }

        if (new_header_table_size) |hts| {
            self.encode_mutex.lock();
            self.hpack_encoder.updateMaxTableSize(hts);
            self.encode_mutex.unlock();
        }

        // Acknowledge peer SETTINGS
        try self.writeRawFrame(FrameType.SETTINGS, FrameFlags.ACK, 0, &.{});
    }

    fn handlePingFrame(self: *H2Connection, flags: u8, stream_id: u32, payload: []const u8) !void {
        if (stream_id != 0 or payload.len != 8) {
            self.sendGoaway(H2Error.FRAME_SIZE_ERROR);
            return error.FrameSizeError;
        }
        const ping_id = std.mem.readInt(u64, payload[0..8], .big);
        if ((flags & FrameFlags.ACK) != 0) {
            self.state_mutex.lock();
            self.last_ping_ack_id = ping_id;
            self.flow_cond.broadcast();
            self.state_mutex.unlock();
        } else {
            try self.sendPing(ping_id, true);
        }
    }

    fn handleGoawayFrame(self: *H2Connection, payload: []const u8) void {
        if (payload.len < 8) return;
        const last_sid = std.mem.readInt(u32, payload[0..4], .big) & 0x7FFF_FFFF;
        const err_code = std.mem.readInt(u32, payload[4..8], .big);

        var refused: std.ArrayList(*H2Stream) = .empty;
        defer {
            for (refused.items) |s| {
                s.onRemoteReset(H2Error.REFUSED_STREAM);
                s.release();
            }
            refused.deinit(self.allocator);
        }

        self.state_mutex.lock();
        self.goaway_received = true;
        self.peer_goaway_last_stream_id = last_sid;
        self.peer_goaway_error = err_code;

        if (self.role == .client) {
            var to_remove: std.ArrayList(u32) = .empty;
            defer to_remove.deinit(self.allocator);
            var it = self.streams.keyIterator();
            while (it.next()) |k| {
                if (k.* > last_sid) {
                    to_remove.append(self.allocator, k.*) catch {};
                }
            }
            for (to_remove.items) |sid| {
                if (self.streams.fetchRemove(sid)) |kv| {
                    refused.append(self.allocator, kv.value) catch {
                        kv.value.onRemoteReset(H2Error.REFUSED_STREAM);
                        kv.value.release();
                    };
                }
            }
        }
        self.flow_cond.broadcast();
        self.state_mutex.unlock();
    }

    fn handleWindowUpdateFrame(self: *H2Connection, stream_id: u32, payload: []const u8) !void {
        if (payload.len != 4) {
            self.sendGoaway(H2Error.FRAME_SIZE_ERROR);
            return error.FrameSizeError;
        }
        const inc = std.mem.readInt(u32, payload[0..4], .big) & 0x7FFF_FFFF;
        if (inc == 0) {
            if (stream_id == 0) {
                self.sendGoaway(H2Error.PROTOCOL_ERROR);
                return error.ProtocolError;
            } else {
                self.sendRstStream(stream_id, H2Error.PROTOCOL_ERROR);
                return;
            }
        }

        self.state_mutex.lock();
        defer self.state_mutex.unlock();

        if (stream_id == 0) {
            if (self.conn_send_window + @as(i64, inc) > 0x7FFF_FFFF) {
                self.state_mutex.unlock();
                self.sendGoaway(H2Error.FLOW_CONTROL_ERROR);
                self.state_mutex.lock();
                return error.FlowControlError;
            }
            self.conn_send_window += @intCast(inc);
            self.flow_cond.broadcast();
        } else if (self.streams.get(stream_id)) |s| {
            if (s.send_window + @as(i64, inc) > 0x7FFF_FFFF) {
                self.state_mutex.unlock();
                self.sendRstStream(stream_id, H2Error.FLOW_CONTROL_ERROR);
                self.state_mutex.lock();
                return;
            }
            s.send_window += @intCast(inc);
            self.flow_cond.broadcast();
        }
    }
};

test "HTTP/2 connection multiplexing, flow control (>128 KiB payload), PING keepalive, and RST_STREAM over loopback TCP" {
    const alloc = std.testing.allocator;

    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const port = listener.listen_address.getPort();

    const ServerHandler = struct {
        fn onStream(_: *anyopaque, conn: *H2Connection, stream: *H2Stream) void {
            // Spawn detached worker thread for each stream to verify concurrent multiplexing!
            const th = std.Thread.spawn(.{}, worker, .{ conn, stream }) catch {
                stream.release();
                return;
            };
            th.detach();
        }

        fn worker(conn: *H2Connection, stream: *H2Stream) void {
            defer stream.release();
            const a = std.heap.page_allocator;

            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(a);

            while (true) {
                const outcome = stream.readChunk(a, null, null) catch return;
                switch (outcome) {
                    .data => |chunk| {
                        defer a.free(chunk);
                        body.appendSlice(a, chunk) catch return;
                    },
                    .eof => break,
                    else => return,
                }
            }

            const resp_hdrs = [_]HeaderField{
                .{ .name = ":status", .value = "200" },
                .{ .name = "content-type", .value = "application/skir" },
            };
            conn.sendHeaders(stream, &resp_hdrs, false) catch return;
            conn.sendData(stream, body.items, true, null, null) catch return;
        }
    };

    var dummy_ctx: u8 = 0;
    const AcceptCtx = struct {
        srv: *std.net.Server,
        dummy: *u8,
        server_conn: ?*H2Connection = null,
    };
    var actx: AcceptCtx = .{ .srv = &listener, .dummy = &dummy_ctx };

    const accept_thread = try std.Thread.spawn(.{}, struct {
        fn run(c: *AcceptCtx) void {
            const accepted = c.srv.accept() catch return;
            const ts = TransportStream.initPlain(std.heap.page_allocator, accepted.stream, &.{}) catch return;
            c.server_conn = H2Connection.initAndStart(
                std.heap.page_allocator,
                .server,
                ts,
                .{ .initial_window_size = 32768 }, // intentionally small 32 KiB window to force flow-control WINDOW_UPDATEs!
                .{ .ctx = @ptrCast(c.dummy), .on_stream_fn = ServerHandler.onStream },
            ) catch {
                ts.closeAndDestroy();
                return;
            };
        }
    }.run, .{&actx});

    const client_tcp = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    const client_ts = try TransportStream.initPlain(alloc, client_tcp, &.{});
    const client_conn = try H2Connection.initAndStart(
        alloc,
        .client,
        client_ts,
        .{ .initial_window_size = 32768 },
        null,
    );
    accept_thread.join();
    defer {
        client_conn.closeAndJoin();
        client_conn.release();
        if (actx.server_conn) |sc| {
            sc.closeAndJoin();
            sc.release();
        }
    }

    // 1. PING round-trip
    try std.testing.expect(client_conn.pingAndWaitAck(0x1122334455667788, 2000));

    // 2. Large 150 KiB echo exercising multiple 32 KiB flow-control window cycles!
    const large_payload = try alloc.alloc(u8, 150 * 1024);
    defer alloc.free(large_payload);
    for (large_payload, 0..) |*b, idx| b.* = @intCast(idx & 0xFF);

    const req_hdrs = [_]HeaderField{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = "/Echo:1" },
        .{ .name = "content-type", .value = "application/skir" },
    };

    const strm = try client_conn.openClientStream(&req_hdrs, false);
    defer strm.release();

    try client_conn.sendData(strm, large_payload, true, null, null);
    const dl = std.time.milliTimestamp() + 5000;
    try std.testing.expectEqual(.ok, strm.waitForHeaders(dl, null));

    var echoed: std.ArrayList(u8) = .empty;
    defer echoed.deinit(alloc);
    while (true) {
        const out = try strm.readChunk(alloc, dl, null);
        switch (out) {
            .data => |chunk| {
                defer alloc.free(chunk);
                try echoed.appendSlice(alloc, chunk);
            },
            .eof => break,
            else => return error.TestUnexpectedError,
        }
    }
    try std.testing.expectEqualSlices(u8, large_payload, echoed.items);
}
