const std = @import("std");
const headers_mod = @import("headers.zig");
const method_mod = @import("method.zig");
const rpc_error_mod = @import("rpc_error.zig");
const service_mod = @import("service.zig");

pub const Headers = headers_mod.Headers;
pub const AnyMethod = method_mod.AnyMethod;
pub const RpcError = rpc_error_mod.RpcError;
pub const RpcErrorCode = rpc_error_mod.RpcErrorCode;
pub const RpcResult = rpc_error_mod.RpcResult;

/// Thread-safe cooperative cancellation token used to cancel in-flight RPCs.
pub const CancelToken = struct {
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Creates an uncancelled `CancelToken`.
    pub fn init() CancelToken {
        return .{};
    }

    /// Signals cancellation to all observers of this token. Thread-safe and idempotent.
    pub fn cancel(self: *CancelToken) void {
        self.cancelled.store(true, .release);
    }

    /// Returns `true` if `cancel()` has been called. Thread-safe.
    pub fn isCancelled(self: *const CancelToken) bool {
        return self.cancelled.load(.acquire);
    }
};

/// Callback invoked once initial HTTP response headers arrive.
pub const OnHeadersCallback = struct {
    ctx: ?*anyopaque = null,
    call_fn: *const fn (ctx: ?*anyopaque, headers: *const Headers) void,
};

/// Formats a timeout duration in milliseconds into the compact `skir-timeout`
/// wire format (`<1..8 digits><H|M|S|m|u|n>`).
pub fn formatTimeoutHeader(buf: []u8, timeout_ms: u64) []const u8 {
    const clamped: u64 = @max(@as(u64, 1), timeout_ms);
    if (clamped < 100_000_000) {
        return std.fmt.bufPrint(buf, "{d}m", .{clamped}) catch "1m";
    }
    const seconds = (clamped + 999) / 1_000;
    if (seconds < 100_000_000) {
        return std.fmt.bufPrint(buf, "{d}S", .{seconds}) catch "100000S";
    }
    const minutes = (seconds + 59) / 60;
    if (minutes < 100_000_000) {
        return std.fmt.bufPrint(buf, "{d}M", .{minutes}) catch "100000M";
    }
    const hours = @min(@as(u64, 99_999_999), (minutes + 59) / 60);
    return std.fmt.bufPrint(buf, "{d}H", .{hours}) catch "99999999H";
}

/// Simple HTTP/1.1 SkirRPC unary client built purely on Zig's standard library
/// (zero C or third-party dependencies).
///
/// Compatible with both HTTP/1.1 (`Service`) and HTTP/2 (`RpcServer` in
/// `skir_rpc`) SkirRPC services over `http://` and `https://`.
///
/// For streaming RPCs (response-streaming, request-streaming, and full-duplex
/// bidirectional streaming), HTTP/2 connection multiplexing, `dns:///` load
/// balancing, message compression (`gzip`/`deflate`), interceptors, trailing
/// headers, and structured `RpcError` details, use `StreamingRpcClient` in the
/// `skir_rpc` package.
pub const SimpleRpcClient = struct {
    /// Configuration options for `SimpleRpcClient.init`.
    pub const Options = struct {
        /// Static default HTTP headers attached to every outgoing RPC.
        /// Cloned on `init`.
        default_headers: Headers = .{},
        /// Default per-call timeout in milliseconds if neither `timeout_ms`
        /// nor `deadline_ms` is specified in `CallOptions`.
        default_timeout_ms: ?u64 = null,
        /// Whether to retain unrecognized schema fields and enum variants when
        /// deserializing responses. Defaults to `true`.
        keep_unrecognized_values: bool = true,
    };

    /// Per-call options for `SimpleRpcClient.invokeRemote`.
    pub const CallOptions = struct {
        /// Additional per-call HTTP headers overriding matching client default header keys.
        headers: Headers = .{},
        /// Relative timeout in milliseconds for this call.
        timeout_ms: ?u64 = null,
        /// Absolute deadline in Unix epoch milliseconds (e.g. `std.time.milliTimestamp() + 5000`
        /// or `Timestamp.unix_millis`).
        deadline_ms: ?i64 = null,
        /// Optional cooperative cancellation token.
        cancel_token: ?*const CancelToken = null,
        /// Optional callback invoked once HTTP response headers arrive.
        on_headers: ?OnHeadersCallback = null,
    };

    const Scheme = enum { http, https };

    allocator: std.mem.Allocator,
    service_url: []u8,
    scheme: Scheme,
    host: []u8,
    port: u16,
    path: []u8,
    default_headers: Headers,
    default_timeout_ms: ?u64,
    keep_unrecognized_values: bool,

    /// Creates a `SimpleRpcClient` targeting `service_url` (`http://...` or `https://...`).
    ///
    /// Returns `error.InvalidServiceUrl` if `service_url` contains a `?` query
    /// string or `#` fragment, or `error.UnsupportedScheme` if not `http://` or `https://`.
    pub fn init(allocator: std.mem.Allocator, service_url: []const u8, options: Options) !SimpleRpcClient {
        if (std.mem.indexOfAny(u8, service_url, "?#") != null) {
            return error.InvalidServiceUrl;
        }
        const parsed = try parseUrl(service_url);

        const url_copy = try allocator.dupe(u8, service_url);
        errdefer allocator.free(url_copy);
        const host_copy = try allocator.dupe(u8, parsed.host);
        errdefer allocator.free(host_copy);
        const path_copy = try allocator.dupe(u8, parsed.path);
        errdefer allocator.free(path_copy);
        var hdrs_copy = try options.default_headers.clone(allocator);
        errdefer hdrs_copy.deinit(allocator);

        return .{
            .allocator = allocator,
            .service_url = url_copy,
            .scheme = parsed.scheme,
            .host = host_copy,
            .port = parsed.port,
            .path = path_copy,
            .default_headers = hdrs_copy,
            .default_timeout_ms = options.default_timeout_ms,
            .keep_unrecognized_values = options.keep_unrecognized_values,
        };
    }

    /// Releases all client-owned memory.
    pub fn deinit(self: *SimpleRpcClient) void {
        self.default_headers.deinit(self.allocator);
        self.allocator.free(self.service_url);
        self.allocator.free(self.host);
        self.allocator.free(self.path);
    }

    /// No-op close method for lifecycle symmetry with `StreamingRpcClient.close()`.
    /// Call `deinit()` to release all client-owned memory.
    pub fn close(self: *SimpleRpcClient) void {
        _ = self;
    }

    /// Invokes a unary `Method(Req, Resp)` over HTTP/1.1 `POST`.
    ///
    /// All memory in the returned `RpcResult(Resp)` (either the decoded `Resp`
    /// or `RpcError` fields) is allocated using `allocator`.
    pub fn invokeRemote(
        self: *const SimpleRpcClient,
        allocator: std.mem.Allocator,
        method: anytype,
        request: @TypeOf(method).Req,
        call_opts: CallOptions,
    ) !RpcResult(@TypeOf(method).Resp) {
        const M = @TypeOf(method);
        comptime {
            const flags = method_mod.methodStreamingFlags(M);
            if (flags.request_stream or flags.response_stream) {
                @compileError("SimpleRpcClient.invokeRemote only supports unary Method descriptors; use skir_rpc.StreamingRpcClient for streaming RPCs");
            }
        }

        if (call_opts.cancel_token) |tok| {
            if (tok.isCancelled()) {
                return .{ .err = try RpcError.initOwned(allocator, .cancelled, "Call cancelled before start") };
            }
        }

        const effective_deadline_ms = resolveEffectiveDeadlineMs(call_opts, self.default_timeout_ms);
        if (effective_deadline_ms) |dl| {
            if (std.time.milliTimestamp() >= dl) {
                const msg = try std.fmt.allocPrint(allocator, "Deadline exceeded before calling {s}", .{method.name});
                return .{ .err = .{
                    .code = .deadline_exceeded,
                    .status_code = RpcErrorCode.deadline_exceeded.toHttpStatus(),
                    .message = msg,
                    ._owns_message = true,
                } };
            }
        }

        const request_json = method.request_serializer.serialize(
            allocator,
            request,
            .{ .format = .denseJson },
        ) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "failed to encode request: {s}", .{@errorName(err)});
            return .{ .err = .{
                .code = .internal,
                .status_code = 0,
                .message = msg,
                ._owns_message = true,
            } };
        };
        defer allocator.free(request_json);

        const wire_body = try std.fmt.allocPrint(allocator, "{s}:{d}::{s}", .{
            method.name,
            method.number,
            request_json,
        });
        defer allocator.free(wire_body);

        // Merge default headers -> per-call headers.
        var merged_headers = try self.default_headers.clone(allocator);
        defer merged_headers.deinit(allocator);

        if (!call_opts.headers.isEmpty()) {
            const next = try merged_headers.overriddenWith(allocator, call_opts.headers);
            merged_headers.deinit(allocator);
            merged_headers = next;
        }

        if (effective_deadline_ms) |dl| {
            const rem = dl - std.time.milliTimestamp();
            if (rem <= 0) {
                const msg = try std.fmt.allocPrint(allocator, "Deadline exceeded before calling {s}", .{method.name});
                return .{ .err = .{
                    .code = .deadline_exceeded,
                    .status_code = RpcErrorCode.deadline_exceeded.toHttpStatus(),
                    .message = msg,
                    ._owns_message = true,
                } };
            }
            var tbuf: [32]u8 = undefined;
            const timeout_hdr = formatTimeoutHeader(&tbuf, @intCast(rem));
            try merged_headers.set(allocator, "skir-timeout", timeout_hdr);
        }

        var http_resp = switch (self.scheme) {
            .http => self.executeHttpPlain(
                allocator,
                wire_body,
                &merged_headers,
                effective_deadline_ms,
                call_opts.cancel_token,
            ),
            .https => self.executeHttpsStd(
                allocator,
                wire_body,
                &merged_headers,
                effective_deadline_ms,
                call_opts.cancel_token,
            ),
        } catch |err| {
            if (err == error.Cancelled) {
                return .{ .err = try RpcError.initOwned(allocator, .cancelled, "Call cancelled") };
            }
            if (err == error.DeadlineExceeded) {
                const msg = try std.fmt.allocPrint(allocator, "Deadline exceeded calling {s}", .{method.name});
                return .{ .err = .{
                    .code = .deadline_exceeded,
                    .status_code = RpcErrorCode.deadline_exceeded.toHttpStatus(),
                    .message = msg,
                    ._owns_message = true,
                } };
            }
            const msg = try std.fmt.allocPrint(allocator, "Network error calling {s}: {s}", .{ method.name, @errorName(err) });
            return .{ .err = .{
                .code = .unavailable,
                .status_code = 0,
                .message = msg,
                ._owns_message = true,
            } };
        };
        defer {
            http_resp.headers.deinit(allocator);
            allocator.free(http_resp.body);
        }

        if (call_opts.cancel_token) |tok| {
            if (tok.isCancelled()) {
                return .{ .err = try RpcError.initOwned(allocator, .cancelled, "Call cancelled") };
            }
        }
        if (effective_deadline_ms) |dl| {
            if (std.time.milliTimestamp() > dl) {
                const msg = try std.fmt.allocPrint(allocator, "Deadline exceeded calling {s}", .{method.name});
                return .{ .err = .{
                    .code = .deadline_exceeded,
                    .status_code = RpcErrorCode.deadline_exceeded.toHttpStatus(),
                    .message = msg,
                    ._owns_message = true,
                } };
            }
        }

        if (call_opts.on_headers) |cb| {
            cb.call_fn(cb.ctx, &http_resp.headers);
        }

        if (http_resp.status_code >= 200 and http_resp.status_code < 300) {
            const value = method.response_serializer.deserialize(
                allocator,
                http_resp.body,
                .{ .keepUnrecognizedValues = self.keep_unrecognized_values },
            ) catch |err| {
                const err_headers = try http_resp.headers.clone(allocator);
                errdefer {
                    var eh = err_headers;
                    eh.deinit(allocator);
                }
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "failed to decode response: {s}",
                    .{@errorName(err)},
                );
                return .{ .err = .{
                    .code = .internal,
                    .status_code = http_resp.status_code,
                    .message = msg,
                    .headers = err_headers,
                    ._owns_message = true,
                } };
            };
            return .{ .ok = value };
        }

        // Decode non-2xx response into RpcError (honoring x-skir-rpc-code / skir-status if present).
        const code = resolveResponseErrorCode(&http_resp.headers, http_resp.status_code);
        const ct = http_resp.headers.getFirst("content-type") orelse "";
        const raw_msg = if (http_resp.headers.getFirst("skir-message")) |sm|
            try service_mod.percentDecodeQuery(allocator, sm)
        else if (std.ascii.indexOfIgnoreCase(ct, "text/plain") != null or ct.len == 0)
            try allocator.dupe(u8, std.mem.trim(u8, http_resp.body, "\r\n"))
        else
            try allocator.dupe(u8, "");

        const final_msg = if (raw_msg.len > 0) raw_msg else blk: {
            allocator.free(raw_msg);
            break :blk try std.fmt.allocPrint(allocator, "HTTP status {d}", .{http_resp.status_code});
        };
        errdefer allocator.free(final_msg);

        var err_headers = try http_resp.headers.clone(allocator);
        errdefer err_headers.deinit(allocator);

        var detail: []const u8 = "";
        var owns_detail = false;
        if (http_resp.headers.getFirst("skir-detail")) |sd| {
            if (sd.len > 0) {
                detail = try service_mod.percentDecodeQuery(allocator, sd);
                owns_detail = true;
            }
        }
        errdefer if (owns_detail) allocator.free(detail);

        return .{ .err = .{
            .status_code = http_resp.status_code,
            .code = code,
            .message = final_msg,
            .detail = detail,
            .headers = err_headers,
            ._owns_message = true,
            ._owns_detail = owns_detail,
        } };
    }

    const RawHttpResult = struct {
        status_code: u16,
        headers: Headers,
        body: []u8,
    };

    fn executeHttpPlain(
        self: *const SimpleRpcClient,
        allocator: std.mem.Allocator,
        wire_body: []const u8,
        merged_headers: *const Headers,
        deadline_ms: ?i64,
        cancel_token: ?*const CancelToken,
    ) !RawHttpResult {
        const stream = try std.net.tcpConnectToHost(allocator, self.host, self.port);
        defer stream.close();

        var req_buf: std.ArrayList(u8) = .empty;
        defer req_buf.deinit(allocator);

        const req_line = try std.fmt.allocPrint(allocator, "POST {s} HTTP/1.1\r\n", .{self.path});
        defer allocator.free(req_line);
        try req_buf.appendSlice(allocator, req_line);

        const host_hdr = if ((self.scheme == .http and self.port == 80) or (self.scheme == .https and self.port == 443))
            try std.fmt.allocPrint(allocator, "Host: {s}\r\n", .{self.host})
        else
            try std.fmt.allocPrint(allocator, "Host: {s}:{d}\r\n", .{ self.host, self.port });
        defer allocator.free(host_hdr);
        try req_buf.appendSlice(allocator, host_hdr);

        try req_buf.appendSlice(allocator, "Content-Type: text/plain; charset=utf-8\r\n");
        const cl_line = try std.fmt.allocPrint(allocator, "Content-Length: {d}\r\n", .{wire_body.len});
        defer allocator.free(cl_line);
        try req_buf.appendSlice(allocator, cl_line);
        try req_buf.appendSlice(allocator, "Connection: close\r\n");

        for (merged_headers.entries()) |entry| {
            if (isDisallowedTransportHeader(entry.name)) continue;
            const h_line = try std.fmt.allocPrint(allocator, "{s}: {s}\r\n", .{ entry.name, entry.value });
            defer allocator.free(h_line);
            try req_buf.appendSlice(allocator, h_line);
        }
        try req_buf.appendSlice(allocator, "\r\n");
        try req_buf.appendSlice(allocator, wire_body);

        try writeAllWithDeadline(stream, req_buf.items, deadline_ms, cancel_token);

        var raw_list: std.ArrayList(u8) = .empty;
        defer raw_list.deinit(allocator);

        var read_buf: [8192]u8 = undefined;
        var parsed_head: ?ParsedHttp1Head = null;

        while (true) {
            if (cancel_token) |tok| {
                if (tok.isCancelled()) return error.Cancelled;
            }
            const wait_ms = try computePollSliceMs(deadline_ms);
            var fds = [_]std.posix.pollfd{.{
                .fd = stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = try std.posix.poll(&fds, wait_ms);
            if (ready == 0) continue;

            const n = try stream.read(&read_buf);
            if (n == 0) break;
            try raw_list.appendSlice(allocator, read_buf[0..n]);
            if (raw_list.items.len > 16 * 1024 * 1024) return error.ResponseTooLarge;

            if (parsed_head == null) {
                if (std.mem.indexOf(u8, raw_list.items, "\r\n\r\n")) |hdr_end| {
                    parsed_head = try parseHttp1Head(allocator, raw_list.items[0..hdr_end], hdr_end + 4);
                }
            }
            if (parsed_head) |*ph| {
                if (ph.content_length) |cl| {
                    if (raw_list.items.len >= ph.body_offset + cl) break;
                } else if (ph.is_chunked) {
                    if (hasCompleteChunkedBody(raw_list.items[ph.body_offset..])) break;
                }
            }
        }

        errdefer if (parsed_head) |*ph| ph.headers.deinit(allocator);

        if (parsed_head == null) {
            const hdr_end = std.mem.indexOf(u8, raw_list.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
            parsed_head = try parseHttp1Head(allocator, raw_list.items[0..hdr_end], hdr_end + 4);
        }
        var ph = parsed_head.?;
        errdefer ph.headers.deinit(allocator);

        const body_raw = raw_list.items[ph.body_offset..];
        const decoded_body = if (ph.is_chunked)
            try decodeChunkedBody(allocator, body_raw)
        else if (ph.content_length) |cl| blk: {
            if (body_raw.len < cl) return error.UnexpectedEof;
            break :blk try allocator.dupe(u8, body_raw[0..cl]);
        } else try allocator.dupe(u8, body_raw);

        // Ownership transferred to return value; prevent errdefer double-free.
        const out_headers = ph.headers;
        ph.headers = .{};
        return .{
            .status_code = ph.status_code,
            .headers = out_headers,
            .body = decoded_body,
        };
    }

    fn executeHttpsStd(
        self: *const SimpleRpcClient,
        allocator: std.mem.Allocator,
        wire_body: []const u8,
        merged_headers: *const Headers,
        deadline_ms: ?i64,
        cancel_token: ?*const CancelToken,
    ) !RawHttpResult {
        try checkCancelOrDeadline(deadline_ms, cancel_token);

        const full_url = if (self.port == 443)
            try std.fmt.allocPrint(allocator, "https://{s}{s}", .{ self.host, self.path })
        else
            try std.fmt.allocPrint(allocator, "https://{s}:{d}{s}", .{ self.host, self.port, self.path });
        defer allocator.free(full_url);

        const uri = try std.Uri.parse(full_url);
        var client: std.http.Client = .{ .allocator = allocator };
        defer client.deinit();

        var extra_list: std.ArrayList(std.http.Header) = .empty;
        defer extra_list.deinit(allocator);
        for (merged_headers.entries()) |entry| {
            if (isDisallowedTransportHeader(entry.name)) continue;
            try extra_list.append(allocator, .{ .name = entry.name, .value = entry.value });
        }

        // Note: `std.http.Client.request` performs TCP connect and TLS handshake before
        // returning `req.connection`, so `SO_RCVTIMEO`/`SO_SNDTIMEO` are applied to the
        // underlying socket immediately after connection establishment to bound all
        // subsequent request write, response head, and response body I/O.
        var req = client.request(.POST, uri, .{
            .extra_headers = extra_list.items,
            .headers = .{
                .content_type = .{ .override = "text/plain; charset=utf-8" },
            },
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        }) catch |err| {
            try checkCancelOrDeadline(deadline_ms, cancel_token);
            return err;
        };
        defer req.deinit();

        try checkCancelOrDeadline(deadline_ms, cancel_token);
        if (req.connection) |conn| {
            try applySocketTimeouts(conn.stream_reader.getStream().handle, deadline_ms);
        }

        req.transfer_encoding = .{ .content_length = wire_body.len };
        var body_w = req.sendBodyUnflushed(&.{}) catch |err| {
            try checkCancelOrDeadline(deadline_ms, cancel_token);
            return err;
        };
        body_w.writer.writeAll(wire_body) catch |err| {
            try checkCancelOrDeadline(deadline_ms, cancel_token);
            return err;
        };
        body_w.end() catch |err| {
            try checkCancelOrDeadline(deadline_ms, cancel_token);
            return err;
        };
        req.connection.?.flush() catch |err| {
            try checkCancelOrDeadline(deadline_ms, cancel_token);
            return err;
        };

        try checkCancelOrDeadline(deadline_ms, cancel_token);
        if (req.connection) |conn| {
            try applySocketTimeouts(conn.stream_reader.getStream().handle, deadline_ms);
        }

        var head_buf: [8192]u8 = undefined;
        var response = req.receiveHead(&head_buf) catch |err| {
            try checkCancelOrDeadline(deadline_ms, cancel_token);
            return err;
        };

        try checkCancelOrDeadline(deadline_ms, cancel_token);
        if (req.connection) |conn| {
            try applySocketTimeouts(conn.stream_reader.getStream().handle, deadline_ms);
        }

        var resp_headers: Headers = .{};
        errdefer resp_headers.deinit(allocator);
        var hit = response.head.iterateHeaders();
        while (hit.next()) |hdr| {
            resp_headers.append(allocator, hdr.name, hdr.value) catch {};
        }

        var body_allocating = std.Io.Writer.Allocating.init(allocator);
        errdefer body_allocating.deinit();

        var transfer_buf: [4096]u8 = undefined;
        const body_reader = response.reader(&transfer_buf);
        _ = body_reader.streamRemaining(&body_allocating.writer) catch |err| {
            try checkCancelOrDeadline(deadline_ms, cancel_token);
            switch (err) {
                error.ReadFailed => return response.bodyErr() orelse err,
                else => |e| return e,
            }
        };

        try checkCancelOrDeadline(deadline_ms, cancel_token);

        return .{
            .status_code = @intFromEnum(response.head.status),
            .headers = resp_headers,
            .body = try body_allocating.toOwnedSlice(),
        };
    }
};

fn checkCancelOrDeadline(deadline_ms: ?i64, cancel_token: ?*const CancelToken) !void {
    if (cancel_token) |tok| {
        if (tok.isCancelled()) return error.Cancelled;
    }
    if (deadline_ms) |dl| {
        if (std.time.milliTimestamp() >= dl) return error.DeadlineExceeded;
    }
}

fn applySocketTimeouts(handle: std.net.Stream.Handle, deadline_ms: ?i64) !void {
    const dl = deadline_ms orelse return;
    const rem_ms = dl - std.time.milliTimestamp();
    if (rem_ms <= 0) return error.DeadlineExceeded;
    if (comptime @import("builtin").os.tag != .windows) {
        const tv: std.posix.timeval = .{
            .sec = @intCast(@divTrunc(rem_ms, 1000)),
            .usec = @intCast(@rem(rem_ms, 1000) * 1000),
        };
        const bytes = std.mem.asBytes(&tv);
        std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, bytes) catch {};
        std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, bytes) catch {};
    }
}

const ParsedUrl = struct {
    scheme: SimpleRpcClient.Scheme,
    host: []const u8,
    port: u16,
    path: []const u8,
};

fn parseUrl(url: []const u8) !ParsedUrl {
    const scheme: SimpleRpcClient.Scheme = if (std.mem.startsWith(u8, url, "http://"))
        .http
    else if (std.mem.startsWith(u8, url, "https://"))
        .https
    else
        return error.UnsupportedScheme;

    const prefix_len: usize = switch (scheme) {
        .http => "http://".len,
        .https => "https://".len,
    };
    const default_port: u16 = switch (scheme) {
        .http => 80,
        .https => 443,
    };

    const rest = url[prefix_len..];
    const slash_idx = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash_idx];
    const path = if (slash_idx < rest.len) rest[slash_idx..] else "/";
    if (authority.len == 0) return error.InvalidHost;

    // Handle bracketed IPv6 literal `[::1]:8787` or `[::1]`
    if (authority[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidHost;
        const host = authority[1..close_bracket];
        if (host.len == 0) return error.InvalidHost;
        if (close_bracket + 1 == authority.len) {
            return .{ .scheme = scheme, .host = host, .port = default_port, .path = path };
        }
        if (authority[close_bracket + 1] != ':') return error.InvalidHost;
        const port = try std.fmt.parseInt(u16, authority[close_bracket + 2 ..], 10);
        return .{ .scheme = scheme, .host = host, .port = port, .path = path };
    }

    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon_idx| {
        const host = authority[0..colon_idx];
        if (host.len == 0) return error.InvalidHost;
        const port = try std.fmt.parseInt(u16, authority[colon_idx + 1 ..], 10);
        return .{ .scheme = scheme, .host = host, .port = port, .path = path };
    }

    return .{ .scheme = scheme, .host = authority, .port = default_port, .path = path };
}

fn resolveEffectiveDeadlineMs(call_opts: SimpleRpcClient.CallOptions, default_timeout_ms: ?u64) ?i64 {
    var result: ?i64 = call_opts.deadline_ms;
    const timeout_opt: ?u64 = if (call_opts.timeout_ms != null)
        call_opts.timeout_ms
    else if (call_opts.deadline_ms == null)
        default_timeout_ms
    else
        null;

    if (timeout_opt) |tms| {
        const clamped: i64 = @intCast(@min(tms, @as(u64, std.math.maxInt(i64) / 2)));
        const d = std.time.milliTimestamp() + clamped;
        result = if (result) |prev| @min(prev, d) else d;
    }
    return result;
}

fn computePollSliceMs(deadline_ms: ?i64) !i32 {
    if (deadline_ms) |dl| {
        const rem = dl - std.time.milliTimestamp();
        if (rem <= 0) return error.DeadlineExceeded;
        return @intCast(@min(rem, 25));
    }
    return 25;
}

fn writeAllWithDeadline(
    stream: std.net.Stream,
    data: []const u8,
    deadline_ms: ?i64,
    cancel_token: ?*const CancelToken,
) !void {
    var written: usize = 0;
    while (written < data.len) {
        if (cancel_token) |tok| {
            if (tok.isCancelled()) return error.Cancelled;
        }
        const wait_ms = try computePollSliceMs(deadline_ms);
        var fds = [_]std.posix.pollfd{.{
            .fd = stream.handle,
            .events = std.posix.POLL.OUT,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&fds, wait_ms);
        if (ready == 0) continue;
        const n = try stream.write(data[written..]);
        if (n == 0) return error.ConnectionResetByPeer;
        written += n;
    }
}

fn isDisallowedTransportHeader(lower_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(lower_name, "host") or
        std.ascii.eqlIgnoreCase(lower_name, "content-length") or
        std.ascii.eqlIgnoreCase(lower_name, "content-type") or
        std.ascii.eqlIgnoreCase(lower_name, "connection") or
        std.ascii.eqlIgnoreCase(lower_name, "transfer-encoding");
}

const ParsedHttp1Head = struct {
    status_code: u16,
    headers: Headers,
    content_length: ?usize,
    is_chunked: bool,
    body_offset: usize,
};

fn parseHttp1Head(allocator: std.mem.Allocator, head_bytes: []const u8, body_offset: usize) !ParsedHttp1Head {
    var lines = std.mem.splitSequence(u8, head_bytes, "\r\n");
    const status_line = lines.next() orelse return error.InvalidHttpResponse;
    var status_parts = std.mem.tokenizeScalar(u8, status_line, ' ');
    _ = status_parts.next() orelse return error.InvalidHttpResponse; // HTTP/1.1
    const code_str = status_parts.next() orelse return error.InvalidHttpResponse;
    const status_code = try std.fmt.parseInt(u16, code_str, 10);

    var hdrs: Headers = .{};
    errdefer hdrs.deinit(allocator);

    var content_length: ?usize = null;
    var is_chunked = false;

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const k = std.mem.trim(u8, line[0..colon], " \t");
        const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(k, "content-length")) {
            content_length = std.fmt.parseInt(usize, v, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(k, "transfer-encoding")) {
            if (std.ascii.indexOfIgnoreCase(v, "chunked") != null) {
                is_chunked = true;
            }
        }
        hdrs.append(allocator, k, v) catch {};
    }

    return .{
        .status_code = status_code,
        .headers = hdrs,
        .content_length = content_length,
        .is_chunked = is_chunked,
        .body_offset = body_offset,
    };
}

fn hasCompleteChunkedBody(buf: []const u8) bool {
    var pos: usize = 0;
    while (true) {
        const line_end = std.mem.indexOfPos(u8, buf, pos, "\r\n") orelse return false;
        const size_line = buf[pos..line_end];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const hex_part = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = std.fmt.parseInt(usize, hex_part, 16) catch return false;
        pos = line_end + 2;
        if (chunk_len == 0) {
            return std.mem.indexOfPos(u8, buf, pos, "\r\n") != null;
        }
        if (pos + chunk_len + 2 > buf.len) return false;
        pos += chunk_len + 2;
    }
}

fn decodeChunkedBody(allocator: std.mem.Allocator, buf: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var pos: usize = 0;
    while (pos < buf.len) {
        const line_end = std.mem.indexOfPos(u8, buf, pos, "\r\n") orelse return error.InvalidHttpResponse;
        const size_line = buf[pos..line_end];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const hex_part = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = try std.fmt.parseInt(usize, hex_part, 16);
        pos = line_end + 2;
        if (chunk_len == 0) break;
        if (pos + chunk_len + 2 > buf.len) return error.UnexpectedEof;
        try out.appendSlice(allocator, buf[pos .. pos + chunk_len]);
        pos += chunk_len + 2;
    }
    return try out.toOwnedSlice(allocator);
}

fn resolveResponseErrorCode(resp_headers: *const Headers, status_code: u16) RpcErrorCode {
    const raw_hdr = resp_headers.getFirst("x-skir-rpc-code") orelse
        resp_headers.getFirst("skir-status");
    if (raw_hdr) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (std.fmt.parseInt(i64, trimmed, 10)) |num| {
            if (RpcErrorCode.fromWireNumber(num)) |c| return c;
        } else |_| {}
        if (RpcErrorCode.fromStr(trimmed)) |c| return c;
    }
    return RpcErrorCode.fromHttpStatus(status_code);
}

pub fn percentEncodeComponent(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const hex = "0123456789ABCDEF";
    for (input) |c| {
        const unreserved = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '-' or c == '_' or c == '.' or c == '~';
        if (unreserved) {
            try out.append(allocator, c);
        } else {
            try out.appendSlice(allocator, &[_]u8{ '%', hex[c >> 4], hex[c & 0x0F] });
        }
    }
    return try out.toOwnedSlice(allocator);
}

test "SimpleRpcClient end-to-end over TCP: POST, default_headers, per-call headers, on_headers, timeouts, cancellation, and RpcError" {
    const alloc = std.testing.allocator;
    const serializers = @import("serializers.zig");
    const Method = method_mod.Method;
    const Service = service_mod.Service;

    const ServerMeta = struct {
        auth_header: []const u8,
        timeout_header: []const u8,
    };

    const echo_method: Method([]const u8, []const u8) = .{
        .name = "Echo",
        .number = 777,
        .doc = "Test echo",
        .request_serializer = serializers.stringSerializer(),
        .response_serializer = serializers.stringSerializer(),
    };

    var svc = try Service(ServerMeta).init(alloc);
    defer svc.deinit();
    _ = svc.setErrorLogger(struct {
        fn noop(_: *const service_mod.MethodErrorInfo(ServerMeta)) void {}
    }.noop);

    _ = try svc.addMethod(echo_method, struct {
        fn handle(a: std.mem.Allocator, req: []const u8, meta: ServerMeta) service_mod.MethodResult([]const u8) {
            if (std.mem.eql(u8, req, "slow")) {
                std.Thread.sleep(200 * std.time.ns_per_ms);
                return .{ .ok = a.dupe(u8, "done") catch unreachable };
            }
            if (std.mem.eql(u8, req, "not_found")) {
                return .{ .rpc_error = RpcError.init(.not_found, "item missing") };
            }
            const formatted = std.fmt.allocPrint(a, "{s}|{s}|{s}", .{
                req,
                meta.auth_header,
                meta.timeout_header,
            }) catch unreachable;
            return .{ .ok = formatted };
        }
    }.handle);

    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const port = listener.listen_address.getPort();

    var stop_flag = std.atomic.Value(bool).init(false);

    const ServerThreadCtx = struct {
        srv: *std.net.Server,
        service: *const Service(ServerMeta),
        stop: *std.atomic.Value(bool),
    };
    var tctx: ServerThreadCtx = .{
        .srv = &listener,
        .service = &svc,
        .stop = &stop_flag,
    };

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(ctx: *ServerThreadCtx) void {
            while (!ctx.stop.load(.acquire)) {
                var conn = ctx.srv.accept() catch break;
                defer conn.stream.close();
                if (ctx.stop.load(.acquire)) break;

                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const a = arena.allocator();

                var buf: std.ArrayList(u8) = .empty;
                var tmp: [4096]u8 = undefined;
                var hdr_end_opt: ?usize = null;
                var content_len: usize = 0;

                while (true) {
                    const n = conn.stream.read(&tmp) catch break;
                    if (n == 0) break;
                    buf.appendSlice(a, tmp[0..n]) catch break;
                    if (hdr_end_opt == null) {
                        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |he| {
                            hdr_end_opt = he;
                            var lines = std.mem.splitSequence(u8, buf.items[0..he], "\r\n");
                            _ = lines.next();
                            while (lines.next()) |line| {
                                if (std.mem.indexOfScalar(u8, line, ':')) |c| {
                                    const k = std.mem.trim(u8, line[0..c], " ");
                                    const v = std.mem.trim(u8, line[c + 1 ..], " ");
                                    if (std.ascii.eqlIgnoreCase(k, "content-length")) {
                                        content_len = std.fmt.parseInt(usize, v, 10) catch 0;
                                    }
                                }
                            }
                        }
                    }
                    if (hdr_end_opt) |he| {
                        if (buf.items.len >= he + 4 + content_len) break;
                    }
                }
                const he = hdr_end_opt orelse continue;
                const head = buf.items[0..he];
                var lines = std.mem.splitSequence(u8, head, "\r\n");
                const req_line = lines.next() orelse continue;
                var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
                const verb = parts.next() orelse continue;
                if (!std.mem.eql(u8, verb, "POST")) continue;

                var auth_val: []const u8 = "";
                var timeout_val: []const u8 = "";
                var want_custom_code: ?[]const u8 = null;
                while (lines.next()) |line| {
                    if (std.mem.indexOfScalar(u8, line, ':')) |c| {
                        const k = std.mem.trim(u8, line[0..c], " ");
                        const v = std.mem.trim(u8, line[c + 1 ..], " ");
                        if (std.ascii.eqlIgnoreCase(k, "authorization")) auth_val = v;
                        if (std.ascii.eqlIgnoreCase(k, "skir-timeout")) timeout_val = v;
                        if (std.ascii.eqlIgnoreCase(k, "x-force-rpc-code")) want_custom_code = v;
                    }
                }

                if (want_custom_code) |forced| {
                    const resp_wire = std.fmt.allocPrint(
                        a,
                        "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain; charset=utf-8\r\nx-skir-rpc-code: {s}\r\nskir-detail: field%3Astate%20100%25%20caf%C3%A9\r\nx-server-tag: zig-test\r\nContent-Length: 12\r\nConnection: close\r\n\r\nforced error",
                        .{forced},
                    ) catch continue;
                    conn.stream.writeAll(resp_wire) catch {};
                    continue;
                }

                const body_for_svc = buf.items[he + 4 .. he + 4 + content_len];

                const raw_resp = ctx.service.handleRequest(a, body_for_svc, .{
                    .auth_header = auth_val,
                    .timeout_header = timeout_val,
                }) catch continue;

                const out = std.fmt.allocPrint(
                    a,
                    "{s}Content-Type: {s}\r\nx-server-tag: zig-test\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ raw_resp.status_line, raw_resp.content_type, raw_resp.data.len, raw_resp.data },
                ) catch continue;
                conn.stream.writeAll(out) catch {};
            }
        }
    }.run, .{&tctx});
    defer {
        stop_flag.store(true, .release);
        if (std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port))) |s| {
            s.close();
        } else |_| {}
        server_thread.join();
    }

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/myapi", .{port});
    defer alloc.free(url);

    // Reject query strings in service_url:
    const bad_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/myapi?foo=1", .{port});
    defer alloc.free(bad_url);
    try std.testing.expectError(error.InvalidServiceUrl, SimpleRpcClient.init(alloc, bad_url, .{}));

    var default_hdrs = try Headers.fromSlice(alloc, &.{
        .{ .name = "Authorization", .value = "Bearer static" },
    });
    defer default_hdrs.deinit(alloc);

    var client = try SimpleRpcClient.init(alloc, url, .{
        .default_headers = default_hdrs,
    });
    defer client.deinit();

    // 1. POST with default_headers + timeout + on_headers callback
    var seen_server_tag: ?[]u8 = null;
    defer if (seen_server_tag) |t| alloc.free(t);

    const OnHdrCtx = struct {
        a: std.mem.Allocator,
        out: *?[]u8,
    };
    var on_hdr_ctx: OnHdrCtx = .{ .a = alloc, .out = &seen_server_tag };

    {
        const res = try client.invokeRemote(alloc, echo_method, "hello post", .{
            .timeout_ms = 2000,
            .on_headers = .{
                .ctx = @ptrCast(&on_hdr_ctx),
                .call_fn = struct {
                    fn call(ctx: ?*anyopaque, hdrs: *const Headers) void {
                        const c: *OnHdrCtx = @ptrCast(@alignCast(ctx.?));
                        if (hdrs.getFirst("x-server-tag")) |v| {
                            c.out.* = c.a.dupe(u8, v) catch null;
                        }
                    }
                }.call,
            },
        });
        switch (res) {
            .ok => |s| {
                defer alloc.free(s);
                try std.testing.expect(std.mem.startsWith(u8, s, "hello post|Bearer static|"));
                try std.testing.expect(std.mem.endsWith(u8, s, "m"));
            },
            .err => return error.TestUnexpectedError,
        }
        try std.testing.expectEqualStrings("zig-test", seen_server_tag.?);
    }

    // 2. POST with per-call header override and special characters (`+`, `:`, spaces)
    {
        var call_hdrs = try Headers.fromSlice(alloc, &.{
            .{ .name = "Authorization", .value = "Bearer call-override" },
        });
        defer call_hdrs.deinit(alloc);

        const res = try client.invokeRemote(alloc, echo_method, "post+a:b c", .{
            .headers = call_hdrs,
        });
        switch (res) {
            .ok => |s| {
                defer alloc.free(s);
                try std.testing.expectEqualStrings("post+a:b c|Bearer call-override|", s);
            },
            .err => return error.TestUnexpectedError,
        }
    }

    // 3. HTTP status -> RpcErrorCode.not_found
    {
        var res = try client.invokeRemote(alloc, echo_method, "not_found", .{});
        switch (res) {
            .ok => return error.TestUnexpectedError,
            .err => |*e| {
                defer e.deinit(alloc);
                try std.testing.expectEqual(RpcErrorCode.not_found, e.code);
                try std.testing.expectEqual(@as(u16, 404), e.status_code);
                try std.testing.expectEqualStrings("item missing", e.message);
                try std.testing.expectEqualStrings("zig-test", e.headers.getFirst("x-server-tag").?);
            },
        }
    }

    // 4. x-skir-rpc-code header overrides generic HTTP 400 status code
    {
        var force_hdrs = try Headers.fromSlice(alloc, &.{
            .{ .name = "x-force-rpc-code", .value = "failed_precondition" },
        });
        defer force_hdrs.deinit(alloc);

        var res = try client.invokeRemote(alloc, echo_method, "anything", .{
            .headers = force_hdrs,
        });
        switch (res) {
            .ok => return error.TestUnexpectedError,
            .err => |*e| {
                defer e.deinit(alloc);
                try std.testing.expectEqual(RpcErrorCode.failed_precondition, e.code);
                try std.testing.expectEqualStrings("forced error", e.message);
                try std.testing.expectEqualStrings("field:state 100% café", e.detail);
            },
        }
    }

    // 5. Client timeout -> RpcErrorCode.deadline_exceeded
    {
        var res = try client.invokeRemote(alloc, echo_method, "slow", .{
            .timeout_ms = 40,
        });
        switch (res) {
            .ok => |s| {
                alloc.free(s);
                return error.TestUnexpectedError;
            },
            .err => |*e| {
                defer e.deinit(alloc);
                try std.testing.expectEqual(RpcErrorCode.deadline_exceeded, e.code);
            },
        }
    }

    // 6. Pre-cancelled CancelToken -> RpcErrorCode.cancelled
    {
        var tok = CancelToken.init();
        tok.cancel();
        var res = try client.invokeRemote(alloc, echo_method, "never", .{
            .cancel_token = &tok,
        });
        switch (res) {
            .ok => return error.TestUnexpectedError,
            .err => |*e| {
                defer e.deinit(alloc);
                try std.testing.expectEqual(RpcErrorCode.cancelled, e.code);
            },
        }
    }
}
