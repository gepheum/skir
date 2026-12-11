const std = @import("std");
const skir_client = @import("skir_client");
const compression = @import("compression.zig");
const framing = @import("framing.zig");
const h2 = @import("h2.zig");
const health = @import("health.zig");
const hpack = @import("hpack.zig");
const tls = @import("tls.zig");

pub const AnyMethod = skir_client.AnyMethod;
pub const BidiStreamingMethod = skir_client.BidiStreamingMethod;
pub const CancelToken = skir_client.CancelToken;
pub const CompressionCodec = compression.CompressionCodec;
pub const Headers = skir_client.Headers;
pub const Method = skir_client.Method;
pub const OnHeadersCallback = skir_client.OnHeadersCallback;
pub const RequestStreamingMethod = skir_client.RequestStreamingMethod;
pub const ResponseStreamingMethod = skir_client.ResponseStreamingMethod;
pub const RpcError = skir_client.RpcError;
pub const RpcErrorCode = skir_client.RpcErrorCode;
pub const RpcResult = skir_client.RpcResult;
pub const ServingStatus = health.ServingStatus;
pub const TlsClientOptions = tls.TlsClientOptions;

/// Client-side load-balancing policy across static multi-endpoint pools and `dns:///` targets.
pub const LoadBalancingPolicy = enum {
    round_robin,
    pick_first,
};

/// Single resolved endpoint returned by a custom `DnsResolver`.
pub const ResolvedAddress = struct {
    /// IPv4 or IPv6 literal (or hostname), owned by the resolver's passed allocator.
    host: []const u8,
    /// Optional port override (e.g. from SRV records). When `null`, uses the target URL's port.
    port: ?u16 = null,
};

/// Optional custom DNS / service-discovery resolver callback for `dns:///` and `dns+https:///` targets.
pub const DnsResolver = struct {
    ctx: ?*anyopaque = null,
    resolve_fn: *const fn (
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        hostname: []const u8,
        default_port: u16,
    ) anyerror![]ResolvedAddress,
};

/// Policy controlling automatic client retries on transient unary RPC failures.
pub const RetryPolicy = struct {
    /// Maximum total attempts (including the initial attempt). Defaults to `3`.
    max_attempts: u32 = 3,
    /// Initial backoff delay in milliseconds before attempt #2. Defaults to `100`.
    initial_backoff_ms: u64 = 100,
    /// Maximum backoff cap in milliseconds. Defaults to `5000`.
    max_backoff_ms: u64 = 5000,
    /// Exponential backoff multiplier. Defaults to `2.0`.
    backoff_multiplier: f64 = 2.0,
    /// Adds +/-20% random jitter to backoff intervals. Defaults to `true`.
    jitter: bool = true,
    /// Status codes eligible for retry. Defaults to `&.{.unavailable}`.
    retryable_codes: []const RpcErrorCode = &.{.unavailable},
    /// When `true`, only retries calls whose `CallOptions.idempotent` flag is `true`.
    idempotent_only: bool = false,
};

/// Propagates remaining deadline budget and cooperative cancellation from an
/// incoming `ServerCallContext` to a downstream outgoing RPC.
pub const ParentContext = struct {
    deadline_ms: ?i64 = null,
    cancel_token: ?*const CancelToken = null,

    /// Builds a `ParentContext` directly from a `*const ServerCallContext(AuthMeta)`.
    pub fn fromServerContext(server_ctx: anytype) ParentContext {
        return .{
            .deadline_ms = server_ctx.deadline_ms,
            .cancel_token = server_ctx.cancel_token,
        };
    }
};

/// Per-call options accepted by `StreamingRpcClient` invocation methods.
pub const CallOptions = struct {
    /// Additional per-call HTTP headers overriding matching client default header keys.
    headers: Headers = .{},
    /// Relative timeout in milliseconds for this call.
    timeout_ms: ?u64 = null,
    /// Absolute deadline in Unix epoch milliseconds (e.g. `std.time.milliTimestamp() + 5000` or `Timestamp.unix_millis`).
    deadline_ms: ?i64 = null,
    /// Optional parent server call context for automatic deadline & cancellation cascading.
    parent_context: ?ParentContext = null,
    /// External cooperative cancellation token (sends HTTP/2 `RST_STREAM(CANCEL)` when triggered).
    cancel_token: ?*const CancelToken = null,
    /// Per-call unary retry policy override.
    retry_policy: ?RetryPolicy = null,
    /// Explicitly disables unary retries for this call even when the client has a default `retry_policy`.
    disable_retry: bool = false,
    /// Marks whether this unary call is idempotent (consulted when `RetryPolicy.idempotent_only == true`).
    idempotent: bool = false,
    /// Per-call request compression override (`"identity"`, `"gzip"`, `"deflate"`, or custom codec name).
    request_compression: ?[]const u8 = null,
    /// Per-call `wait_for_ready` override.
    wait_for_ready: ?bool = null,
    /// Invoked once initial response headers arrive.
    on_headers: ?OnHeadersCallback = null,
    /// Invoked once trailing headers arrive at the end of the call.
    on_trailers: ?OnHeadersCallback = null,
};

/// Combined cooperative cancellation observer checking both a per-call `CancelToken`
/// and a cascaded `ParentContext` `CancelToken`.
const CombinedCancel = struct {
    a: ?*const CancelToken = null,
    b: ?*const CancelToken = null,
    local: CancelToken = CancelToken.init(),

    fn isCancelled(self: *const CombinedCancel) bool {
        if (self.local.isCancelled()) return true;
        if (self.a) |ta| if (ta.isCancelled()) return true;
        if (self.b) |tb| if (tb.isCancelled()) return true;
        return false;
    }

    fn syncLocal(self: *CombinedCancel) *const CancelToken {
        if (self.a) |ta| if (ta.isCancelled()) self.local.cancel();
        if (self.b) |tb| if (tb.isCancelled()) self.local.cancel();
        return &self.local;
    }
};

/// Call metadata passed into `ClientInterceptor`s.
pub const ClientCallInfo = struct {
    allocator: std.mem.Allocator,
    method: AnyMethod,
    /// Mutable outgoing request headers; interceptors may `.set(...)` or `.append(...)` headers.
    headers: *Headers,
    deadline_ms: ?i64,
    cancel_token: ?*const CancelToken,
};

/// Continuation passed to a `ClientInterceptor`.
pub const ClientNext = struct {
    ctx: *anyopaque,
    call_fn: *const fn (ctx: *anyopaque, info: *ClientCallInfo) anyerror!?RpcError,

    pub fn invoke(self: ClientNext, info: *ClientCallInfo) anyerror!?RpcError {
        return self.call_fn(self.ctx, info);
    }
};

/// Unified client-side interceptor wrapping unary and streaming RPCs.
pub const ClientInterceptor = struct {
    ctx: ?*anyopaque = null,
    intercept_fn: *const fn (
        interceptor_ctx: ?*anyopaque,
        info: *ClientCallInfo,
        next: ClientNext,
    ) anyerror!?RpcError,
};

/// Shared low-level HTTP/2 framed call state backing `ServerStreamingCall`,
/// `ClientWritableCall`, and `BidiDuplexCall`.
const ActiveStreamState = struct {
    allocator: std.mem.Allocator,
    client: *StreamingRpcClient,
    conn: ?*h2.H2Connection = null,
    stream: ?*h2.H2Stream = null,
    method: AnyMethod,

    outbound_codec: CompressionCodec,
    min_compression_bytes: usize,
    max_send_message_bytes: usize,
    max_receive_message_bytes: usize,
    keep_unrecognized_values: bool,

    deadline_ms: ?i64,
    combined_cancel: CombinedCancel,

    on_headers: ?OnHeadersCallback,
    on_trailers: ?OnHeadersCallback,

    initial_headers: Headers = .{},
    trailing_headers: Headers = .{},
    initial_detail: []const u8 = "",
    _owns_initial_detail: bool = false,
    http_status: u16 = 200,
    headers_loaded: bool = false,
    headers_cb_fired: bool = false,
    trailers_cb_fired: bool = false,

    decoder: framing.FrameDecoder,
    decoded_frames: std.ArrayList(framing.DecodedFrame) = .empty,
    frame_idx: usize = 0,

    state_mutex: std.Thread.Mutex = .{},
    send_closed: bool = false,
    eos_received: bool = false,
    terminal_emitted: bool = false,
    rst_sent: bool = false,
    startup_error: ?RpcError = null,

    fn deinit(self: *ActiveStreamState) void {
        // CRITICAL: If consumer exits stream before receiving End-Of-Stream,
        // automatically send `RST_STREAM(CANCEL)` so server aborts immediately!
        self.state_mutex.lock();
        const need_rst = !self.eos_received and !self.rst_sent;
        self.state_mutex.unlock();
        if (need_rst) {
            self.sendCancelRst();
        }
        if (self.stream) |s| s.release();
        if (self.conn) |c| c.release();

        while (self.frame_idx < self.decoded_frames.items.len) : (self.frame_idx += 1) {
            self.decoded_frames.items[self.frame_idx].deinit(self.allocator);
        }
        self.decoded_frames.deinit(self.allocator);
        self.decoder.deinit();
        self.initial_headers.deinit(self.allocator);
        self.trailing_headers.deinit(self.allocator);
        if (self._owns_initial_detail) self.allocator.free(self.initial_detail);
        if (self.startup_error) |*se| se.deinit(self.allocator);
    }

    fn takeStartupError(self: *ActiveStreamState) ?RpcError {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        if (self.startup_error) |se| {
            self.startup_error = null;
            self.eos_received = true;
            return se;
        }
        return null;
    }

    fn stashStartupError(self: *ActiveStreamState, re: RpcError) void {
        self.state_mutex.lock();
        defer self.state_mutex.unlock();
        if (self.startup_error) |*old| old.deinit(self.allocator);
        self.startup_error = re;
        self.eos_received = false;
    }

    fn markEosReceived(self: *ActiveStreamState) void {
        self.state_mutex.lock();
        self.eos_received = true;
        self.state_mutex.unlock();
    }

    fn sendCancelRst(self: *ActiveStreamState) void {
        self.combined_cancel.local.cancel();
        self.state_mutex.lock();
        const already_sent = self.rst_sent;
        self.rst_sent = true;
        self.state_mutex.unlock();
        if (!already_sent) {
            if (self.conn) |c| {
                if (self.stream) |s| {
                    c.sendRstStream(s.stream_id, h2.H2Error.CANCEL);
                }
            }
        }
    }

    fn ensureResponseHeaders(self: *ActiveStreamState) !?RpcError {
        if (self.takeStartupError()) |se| {
            return se;
        }
        if (self.headers_loaded) return null;

        const strm = self.stream orelse {
            self.markEosReceived();
            return try RpcError.initOwned(self.allocator, .unavailable, "Stream failed to open");
        };

        const tok = self.combined_cancel.syncLocal();
        const wait_res = strm.waitForHeaders(self.deadline_ms, tok);
        switch (wait_res) {
            .ok => {},
            .cancelled => {
                self.sendCancelRst();
                self.markEosReceived();
                return try RpcError.initOwned(self.allocator, .cancelled, "Call cancelled");
            },
            .deadline_exceeded => {
                self.sendCancelRst();
                self.markEosReceived();
                const msg = try std.fmt.allocPrint(self.allocator, "Deadline exceeded calling {s}", .{self.method.name});
                return .{
                    .code = .deadline_exceeded,
                    .status_code = RpcErrorCode.deadline_exceeded.toHttpStatus(),
                    .message = msg,
                    ._owns_message = true,
                };
            },
            .reset => {
                self.markEosReceived();
                strm.inbound_mutex.lock();
                const rcode = strm.rst_error_code orelse h2.H2Error.INTERNAL_ERROR;
                strm.inbound_mutex.unlock();
                if (rcode == h2.H2Error.CANCEL) {
                    return try RpcError.initOwned(self.allocator, .cancelled, "Stream cancelled by server");
                }
                const msg = try std.fmt.allocPrint(self.allocator, "HTTP/2 stream reset (code={d})", .{rcode});
                return .{
                    .code = .unavailable,
                    .status_code = 0,
                    .message = msg,
                    ._owns_message = true,
                };
            },
            .connection_closed => {
                self.markEosReceived();
                return try RpcError.initOwned(self.allocator, .unavailable, "HTTP/2 connection closed before response headers");
            },
        }

        // Parse initial response headers
        var raw_resp_hdrs: Headers = .{};
        defer raw_resp_hdrs.deinit(self.allocator);

        strm.inbound_mutex.lock();
        for (strm.initial_headers) |hf| {
            if (std.mem.eql(u8, hf.name, ":status")) {
                self.http_status = std.fmt.parseInt(u16, hf.value, 10) catch 500;
            } else if (hf.name.len > 0 and hf.name[0] != ':') {
                raw_resp_hdrs.append(self.allocator, hf.name, hf.value) catch {};
            }
        }
        strm.inbound_mutex.unlock();

        const resp_enc = raw_resp_hdrs.getFirst("skir-encoding");
        const inbound_codec = self.client.compression_registry.get(resp_enc) orelse {
            self.sendCancelRst();
            self.markEosReceived();
            const msg = try std.fmt.allocPrint(self.allocator, "Server responded with unsupported compression '{s}'", .{resp_enc.?});
            return .{
                .code = .internal,
                .status_code = 500,
                .message = msg,
                ._owns_message = true,
            };
        };
        self.decoder.codec = inbound_codec;

        self.initial_headers = try framing.filterIncomingUserHeaders(self.allocator, raw_resp_hdrs);
        if (raw_resp_hdrs.getFirst("skir-detail")) |sd| {
            if (sd.len > 0) {
                self.initial_detail = try skir_client.percentDecodeQuery(self.allocator, sd);
                self._owns_initial_detail = true;
            }
        }
        self.headers_loaded = true;

        // Check for Trailers-Only `skir-status` in initial headers
        if (raw_resp_hdrs.getFirst("skir-status")) |raw_status| {
            self.markEosReceived();
            return try self.decodeHeaderFallbackStatus(&raw_resp_hdrs, raw_status);
        }

        if (self.http_status == 200) {
            self.fireOnHeadersIfNeeded();
        }
        return null;
    }

    fn fireOnHeadersIfNeeded(self: *ActiveStreamState) void {
        if (!self.headers_cb_fired) {
            self.headers_cb_fired = true;
            if (self.on_headers) |cb| {
                cb.call_fn(cb.ctx, &self.initial_headers);
            }
        }
    }

    fn fireOnTrailersIfNeeded(self: *ActiveStreamState) void {
        if (!self.trailers_cb_fired) {
            self.trailers_cb_fired = true;
            if (self.on_trailers) |cb| {
                cb.call_fn(cb.ctx, &self.trailing_headers);
            }
        }
    }

    fn decodeHeaderFallbackStatus(self: *ActiveStreamState, hdrs_src: *const Headers, raw_status: []const u8) !RpcError {
        const trimmed = std.mem.trim(u8, raw_status, " \t");
        if (std.mem.eql(u8, trimmed, "0") or std.ascii.eqlIgnoreCase(trimmed, "ok")) {
            return RpcError.init(.unknown, "");
        }
        const code: RpcErrorCode = blk: {
            if (std.fmt.parseInt(i64, trimmed, 10)) |num| {
                break :blk RpcErrorCode.fromWireNumber(num) orelse .unknown;
            } else |_| {}
            break :blk RpcErrorCode.fromStr(trimmed) orelse .unknown;
        };

        const msg = if (hdrs_src.getFirst("skir-message")) |sm|
            try skir_client.percentDecodeQuery(self.allocator, sm)
        else
            try self.allocator.dupe(u8, code.asStr());
        errdefer self.allocator.free(msg);

        var detail: []const u8 = "";
        var owns_detail = false;
        if (hdrs_src.getFirst("skir-detail")) |sd| {
            if (sd.len > 0) {
                detail = try skir_client.percentDecodeQuery(self.allocator, sd);
                owns_detail = true;
            }
        }
        errdefer if (owns_detail) self.allocator.free(detail);

        const user_trailers = try framing.filterIncomingUserHeaders(self.allocator, hdrs_src.*);
        self.trailing_headers.deinit(self.allocator);
        self.trailing_headers = try user_trailers.clone(self.allocator);
        self.fireOnHeadersIfNeeded();
        self.fireOnTrailersIfNeeded();

        return .{
            .code = code,
            .status_code = code.toHttpStatus(),
            .message = msg,
            .headers = user_trailers,
            .detail = detail,
            ._owns_message = true,
            ._owns_detail = owns_detail,
        };
    }

    fn writeSerializedMessage(self: *ActiveStreamState, raw_json: []const u8, end_stream: bool) !?RpcError {
        if (self.takeStartupError()) |se| {
            return se;
        }
        self.state_mutex.lock();
        const is_send_closed = self.send_closed;
        self.state_mutex.unlock();
        if (is_send_closed) {
            return try RpcError.initOwned(self.allocator, .failed_precondition, "Request stream is already closed");
        }
        if (self.combined_cancel.isCancelled()) {
            self.sendCancelRst();
            return try RpcError.initOwned(self.allocator, .cancelled, "Call cancelled");
        }
        if (self.deadline_ms) |dl| {
            if (std.time.milliTimestamp() >= dl) {
                self.sendCancelRst();
                return try RpcError.initOwned(self.allocator, .deadline_exceeded, "Deadline exceeded sending request");
            }
        }

        const encoded = try framing.encodeEnvelopeFrame(self.allocator, raw_json, .{
            .codec = self.outbound_codec,
            .min_compression_bytes = self.min_compression_bytes,
            .max_send_message_bytes = self.max_send_message_bytes,
        });
        switch (encoded) {
            .rpc_err => |re| {
                self.sendCancelRst();
                return re;
            },
            .ok => |frame_bytes| {
                defer self.allocator.free(frame_bytes);
                if (end_stream) {
                    self.state_mutex.lock();
                    self.send_closed = true;
                    self.state_mutex.unlock();
                }
                const conn = self.conn orelse return try RpcError.initOwned(self.allocator, .unavailable, "Connection unavailable");
                const strm = self.stream orelse return try RpcError.initOwned(self.allocator, .unavailable, "Stream unavailable");
                const tok = self.combined_cancel.syncLocal();
                conn.sendData(strm, frame_bytes, end_stream, self.deadline_ms, tok) catch |err| {
                    if (err == error.DeadlineExceeded) {
                        self.sendCancelRst();
                        return try RpcError.initOwned(self.allocator, .deadline_exceeded, "Deadline exceeded sending request");
                    }
                    if (err == error.Cancelled) {
                        self.sendCancelRst();
                        return try RpcError.initOwned(self.allocator, .cancelled, "Call cancelled");
                    }
                    // Note: server may have already replied with an early `0x02` error and closed the stream;
                    // returning `null` here lets `nextTyped` read and surface that exact server `RpcError`!
                    return null;
                };
                return null;
            },
        }
    }

    fn closeSendHalf(self: *ActiveStreamState) !void {
        self.state_mutex.lock();
        if (self.send_closed or self.rst_sent) {
            self.state_mutex.unlock();
            return;
        }
        self.send_closed = true;
        self.state_mutex.unlock();
        if (self.conn) |c| {
            if (self.stream) |s| {
                const tok = self.combined_cancel.syncLocal();
                c.sendData(s, &.{}, true, self.deadline_ms, tok) catch {};
            }
        }
    }

    fn nextTyped(
        self: *ActiveStreamState,
        comptime Resp: type,
        resp_ser: skir_client.Serializer(Resp),
    ) !?RpcResult(Resp) {
        if (self.terminal_emitted) return null;

        if (try self.ensureResponseHeaders()) |hdr_err| {
            if (hdr_err.message.len == 0 and hdr_err.code == .unknown) {
                // Trailers-only OK
                self.terminal_emitted = true;
                return null;
            }
            self.terminal_emitted = true;
            return .{ .err = hdr_err };
        }

        const strm = self.stream.?;

        // Non-200 HTTP response without framed `application/skir`
        if (self.http_status != 200) {
            var err_body: std.ArrayList(u8) = .empty;
            defer err_body.deinit(self.allocator);
            const tok = self.combined_cancel.syncLocal();
            while (true) {
                const out = try strm.readChunk(self.allocator, self.deadline_ms, tok);
                switch (out) {
                    .data => |chunk| {
                        defer self.allocator.free(chunk);
                        try err_body.appendSlice(self.allocator, chunk);
                    },
                    else => break,
                }
            }
            self.markEosReceived();
            self.terminal_emitted = true;
            self.fireOnHeadersIfNeeded();
            self.fireOnTrailersIfNeeded();
            const code = RpcErrorCode.fromHttpStatus(self.http_status);
            const trimmed = std.mem.trim(u8, err_body.items, " \t\r\n");
            const msg = if (trimmed.len > 0)
                try self.allocator.dupe(u8, trimmed)
            else
                try std.fmt.allocPrint(self.allocator, "HTTP status {d}", .{self.http_status});
            const detail = self.initial_detail;
            const owns_detail = self._owns_initial_detail;
            self.initial_detail = "";
            self._owns_initial_detail = false;
            return .{ .err = .{
                .code = code,
                .status_code = self.http_status,
                .message = msg,
                .headers = try self.initial_headers.clone(self.allocator),
                .detail = detail,
                ._owns_message = true,
                ._owns_detail = owns_detail,
            } };
        }

        while (true) {
            while (self.frame_idx < self.decoded_frames.items.len) {
                var frame = self.decoded_frames.items[self.frame_idx];
                self.frame_idx += 1;
                switch (frame) {
                    .message => |payload| {
                        defer self.allocator.free(payload);
                        const val = resp_ser.deserialize(
                            self.allocator,
                            payload,
                            .{ .keepUnrecognizedValues = self.keep_unrecognized_values },
                        ) catch |err| {
                            self.sendCancelRst();
                            self.markEosReceived();
                            self.terminal_emitted = true;
                            const msg = try std.fmt.allocPrint(
                                self.allocator,
                                "Failed to decode Skir response message: {s}",
                                .{@errorName(err)},
                            );
                            return .{ .err = .{
                                .code = .invalid_argument,
                                .status_code = 400,
                                .message = msg,
                                ._owns_message = true,
                            } };
                        };
                        return .{ .ok = val };
                    },
                    .end_stream => |*env| {
                        self.markEosReceived();
                        self.terminal_emitted = true;

                        // Merge any HTTP/2 trailing headers with `0x02` envelope trailers
                        var h2_trailers: Headers = .{};
                        defer h2_trailers.deinit(self.allocator);
                        strm.inbound_mutex.lock();
                        for (strm.trailing_headers) |hf| {
                            if (hf.name.len > 0 and hf.name[0] != ':') {
                                h2_trailers.append(self.allocator, hf.name, hf.value) catch {};
                            }
                        }
                        strm.inbound_mutex.unlock();

                        var filtered_h2 = try framing.filterIncomingUserHeaders(self.allocator, h2_trailers);
                        defer filtered_h2.deinit(self.allocator);

                        self.trailing_headers.deinit(self.allocator);
                        self.trailing_headers = try filtered_h2.mergedWith(self.allocator, env.trailers);
                        self.fireOnHeadersIfNeeded();
                        self.fireOnTrailersIfNeeded();

                        if (env.error_code != null) {
                            var rpc_err = try env.intoRpcError(self.allocator);
                            rpc_err.headers.deinit(self.allocator);
                            rpc_err.headers = try self.trailing_headers.clone(self.allocator);
                            return .{ .err = rpc_err };
                        }
                        env.deinit(self.allocator);
                        return null;
                    },
                }
            }

            self.decoded_frames.clearRetainingCapacity();
            self.frame_idx = 0;

            const tok = self.combined_cancel.syncLocal();
            const out = try strm.readChunk(self.allocator, self.deadline_ms, tok);
            switch (out) {
                .data => |chunk| {
                    defer self.allocator.free(chunk);
                    if (try self.decoder.push(chunk, &self.decoded_frames)) |frame_err| {
                        self.sendCancelRst();
                        self.markEosReceived();
                        self.terminal_emitted = true;
                        return .{ .err = frame_err };
                    }
                },
                .eof => {
                    self.markEosReceived();
                    self.terminal_emitted = true;
                    if (try self.decoder.finish()) |loss_err| {
                        return .{ .err = loss_err };
                    }

                    // Check HTTP/2 trailing headers fallback if no `0x02` frame arrived
                    var raw_trls: Headers = .{};
                    defer raw_trls.deinit(self.allocator);
                    strm.inbound_mutex.lock();
                    for (strm.trailing_headers) |hf| {
                        if (hf.name.len > 0 and hf.name[0] != ':') {
                            raw_trls.append(self.allocator, hf.name, hf.value) catch {};
                        }
                    }
                    strm.inbound_mutex.unlock();

                    if (raw_trls.getFirst("skir-status")) |raw_st| {
                        const fallback_err = try self.decodeHeaderFallbackStatus(&raw_trls, raw_st);
                        if (fallback_err.message.len == 0 and fallback_err.code == .unknown) {
                            return null;
                        }
                        return .{ .err = fallback_err };
                    }

                    return .{ .err = try RpcError.initOwned(
                        self.allocator,
                        .unavailable,
                        "Stream closed before receiving SkirRPC end-of-stream frame",
                    ) };
                },
                .cancelled => {
                    self.sendCancelRst();
                    self.markEosReceived();
                    self.terminal_emitted = true;
                    return .{ .err = try RpcError.initOwned(self.allocator, .cancelled, "Call cancelled") };
                },
                .deadline_exceeded => {
                    self.sendCancelRst();
                    self.markEosReceived();
                    self.terminal_emitted = true;
                    const msg = try std.fmt.allocPrint(self.allocator, "Deadline exceeded calling {s}", .{self.method.name});
                    return .{ .err = .{
                        .code = .deadline_exceeded,
                        .status_code = RpcErrorCode.deadline_exceeded.toHttpStatus(),
                        .message = msg,
                        ._owns_message = true,
                    } };
                },
                .reset => |rcode| {
                    self.markEosReceived();
                    self.terminal_emitted = true;
                    if (rcode == h2.H2Error.CANCEL) {
                        return .{ .err = try RpcError.initOwned(self.allocator, .cancelled, "Stream cancelled") };
                    }
                    const msg = try std.fmt.allocPrint(self.allocator, "HTTP/2 stream closed prematurely (rstCode={d})", .{rcode});
                    return .{ .err = .{
                        .code = .unavailable,
                        .status_code = 0,
                        .message = msg,
                        ._owns_message = true,
                    } };
                },
                .connection_closed => {
                    self.markEosReceived();
                    self.terminal_emitted = true;
                    return .{ .err = try RpcError.initOwned(self.allocator, .unavailable, "HTTP/2 connection closed mid-stream") };
                },
            }
        }
    }
};

/// Active server-streaming RPC call handle returned by `StreamingRpcClient.openStream`.
///
/// Consume items in a loop via `while (try call.next()) |item| { ... }`, and always
/// `defer call.deinit();` — calling `deinit()` before the stream reaches End-Of-Stream
/// automatically sends `RST_STREAM(CANCEL)` to cancel the server handler immediately!
pub fn ServerStreamingCall(comptime Resp: type) type {
    return struct {
        const Self = @This();

        state: ActiveStreamState,
        resp_serializer: if (Resp == ServingStatus) void else skir_client.Serializer(Resp),

        /// Reads the next streamed `RpcResult(Resp)` (`.ok` message or terminal `.err`),
        /// or returns `null` when the stream finishes cleanly.
        pub fn next(self: *Self) !?RpcResult(Resp) {
            if (comptime Resp == ServingStatus) {
                const raw_opt = try self.state.nextTyped([]const u8, skir_client.stringSerializer());
                if (raw_opt) |item| {
                    switch (item) {
                        .err => |re| return .{ .err = re },
                        .ok => |status_str| {
                            defer self.state.allocator.free(status_str);
                            return .{ .ok = ServingStatus.fromStr(status_str) orelse .UNKNOWN };
                        },
                    }
                }
                return null;
            }
            return self.state.nextTyped(Resp, self.resp_serializer);
        }

        /// Waits for and returns the initial response `Headers` from the server.
        pub fn headers(self: *Self) !*const Headers {
            if (try self.state.ensureResponseHeaders()) |re| {
                // Re-stash startup/header error so `next()` surfaces it cleanly
                self.state.stashStartupError(re);
            }
            return &self.state.initial_headers;
        }

        /// Returns the response trailing `Headers` populated once the stream finishes.
        pub fn trailers(self: *const Self) *const Headers {
            return &self.state.trailing_headers;
        }

        /// Cancels the in-flight stream immediately (`RST_STREAM(CANCEL)`).
        pub fn cancel(self: *Self) void {
            self.state.sendCancelRst();
        }

        /// Releases stream resources, automatically sending `RST_STREAM(CANCEL)` if called
        /// before End-Of-Stream!
        pub fn deinit(self: *Self) void {
            const a = self.state.allocator;
            self.state.deinit();
            a.destroy(self);
        }
    };
}

/// Active client-streaming RPC call handle returned by `StreamingRpcClient.openClientStream`.
///
/// Push zero or more request messages via `const w = try call.write(req);`, then call
/// `const res = try call.finish();` to half-close the request stream and await the
/// server's unary `RpcResult(Resp)`. Always `defer call.deinit();`.
pub fn ClientWritableCall(comptime Req: type, comptime Resp: type) type {
    return struct {
        const Self = @This();

        state: ActiveStreamState,
        req_serializer: skir_client.Serializer(Req),
        resp_serializer: skir_client.Serializer(Resp),
        finished: bool = false,

        /// Serializes and sends `req` on the outbound HTTP/2 stream, immediately surfacing
        /// any `RpcError` (such as `resource_exhausted`, `cancelled`, or `deadline_exceeded`).
        pub fn write(self: *Self, req: Req) !RpcResult(void) {
            const raw_json = try self.req_serializer.serialize(self.state.allocator, req, .{ .format = .binary });
            defer self.state.allocator.free(raw_json);
            if (try self.state.writeSerializedMessage(raw_json, false)) |re| {
                return .{ .err = re };
            }
            return .{ .ok = {} };
        }

        /// Half-closes the outbound request stream (`END_STREAM`) and awaits the server's
        /// single `RpcResult(Resp)`.
        pub fn finish(self: *Self) !RpcResult(Resp) {
            if (self.finished) {
                return .{ .err = try RpcError.initOwned(self.state.allocator, .failed_precondition, "ClientWritableCall.finish already called") };
            }
            self.finished = true;

            try self.state.closeSendHalf();

            var got_value: ?Resp = null;
            while (try self.state.nextTyped(Resp, self.resp_serializer)) |item| {
                switch (item) {
                    .err => |re| return .{ .err = re },
                    .ok => |val| {
                        if (got_value != null) {
                            self.state.sendCancelRst();
                            const msg = try std.fmt.allocPrint(
                                self.state.allocator,
                                "Received multiple response messages for '{s}'",
                                .{self.state.method.name},
                            );
                            return .{ .err = .{
                                .code = .internal,
                                .status_code = 500,
                                .message = msg,
                                ._owns_message = true,
                            } };
                        }
                        got_value = val;
                    },
                }
            }

            if (got_value) |v| {
                return .{ .ok = v };
            }
            const msg = try std.fmt.allocPrint(
                self.state.allocator,
                "Server closed stream without returning a response for '{s}'",
                .{self.state.method.name},
            );
            return .{ .err = .{
                .code = .internal,
                .status_code = 500,
                .message = msg,
                ._owns_message = true,
            } };
        }

        pub fn headers(self: *Self) !*const Headers {
            if (try self.state.ensureResponseHeaders()) |re| {
                self.state.stashStartupError(re);
            }
            return &self.state.initial_headers;
        }

        pub fn trailers(self: *const Self) *const Headers {
            return &self.state.trailing_headers;
        }

        pub fn cancel(self: *Self) void {
            self.state.sendCancelRst();
        }

        pub fn deinit(self: *Self) void {
            const a = self.state.allocator;
            self.state.deinit();
            a.destroy(self);
        }
    };
}

/// Active full-duplex bidirectional-streaming RPC call handle returned by
/// `StreamingRpcClient.openBidiStream`.
///
/// Interleave `try call.write(req);`, `try call.closeSend();`, and
/// `while (try call.next()) |item| { ... }` freely (even across concurrent threads!).
/// Always `defer call.deinit();`.
pub fn BidiDuplexCall(comptime Req: type, comptime Resp: type) type {
    return struct {
        const Self = @This();

        state: ActiveStreamState,
        req_serializer: skir_client.Serializer(Req),
        resp_serializer: skir_client.Serializer(Resp),

        /// Serializes and sends `req` immediately on the outbound HTTP/2 stream, immediately
        /// surfacing any `RpcError` (such as `resource_exhausted`, `cancelled`, or `deadline_exceeded`).
        pub fn write(self: *Self, req: Req) !RpcResult(void) {
            const raw_json = try self.req_serializer.serialize(self.state.allocator, req, .{ .format = .binary });
            defer self.state.allocator.free(raw_json);
            if (try self.state.writeSerializedMessage(raw_json, false)) |re| {
                return .{ .err = re };
            }
            return .{ .ok = {} };
        }

        /// Half-closes the client request stream (`END_STREAM`) while continuing to read
        /// server responses via `next()`.
        pub fn closeSend(self: *Self) !void {
            try self.state.closeSendHalf();
        }

        /// Alias for `closeSend`.
        pub const end = closeSend;

        /// Reads the next streamed `RpcResult(Resp)` from the server, or `null` at clean End-Of-Stream.
        pub fn next(self: *Self) !?RpcResult(Resp) {
            return self.state.nextTyped(Resp, self.resp_serializer);
        }

        pub fn headers(self: *Self) !*const Headers {
            if (try self.state.ensureResponseHeaders()) |re| {
                self.state.stashStartupError(re);
            }
            return &self.state.initial_headers;
        }

        pub fn trailers(self: *const Self) *const Headers {
            return &self.state.trailing_headers;
        }

        pub fn cancel(self: *Self) void {
            self.state.sendCancelRst();
        }

        pub fn deinit(self: *Self) void {
            const a = self.state.allocator;
            self.state.deinit();
            a.destroy(self);
        }
    };
}

/// Multiplexed HTTP/2 SkirRPC client supporting all 4 RPC modes (unary,
/// response-streaming, request-streaming, and full-duplex bidirectional streaming),
/// HTTP/2 session pooling (`max_sessions_per_endpoint`), `dns:///` & `dns+https:///`
/// round-robin load balancing with periodic DNS refresh, `wait_for_ready`,
/// `PING` keepalives, unary retries, `gzip`/`deflate`/custom compression,
/// TLS/mTLS, deadlines & `ParentContext` cascading, and interceptors.
pub const StreamingRpcClient = struct {
    pub const Options = struct {
        /// Static default HTTP headers attached to every outgoing RPC.
        default_headers: Headers = .{},
        /// Client interceptors executed in registration order around every RPC.
        interceptors: []const ClientInterceptor = &.{},
        /// Default request payload compression (`"identity"`, `"gzip"`, `"deflate"`, or custom codec name).
        request_compression: ?[]const u8 = null,
        /// Minimum payload size in bytes before compressing an outbound frame. Defaults to `256`.
        min_compression_bytes: usize = framing.DEFAULT_MIN_COMPRESSION_BYTES,
        /// Additional custom `CompressionCodec`s to register alongside built-in `gzip` and `deflate`.
        compression_codecs: []const CompressionCodec = &.{},
        /// Whether to retain unrecognized schema fields and enum variants when deserializing responses.
        /// Defaults to `true`.
        keep_unrecognized_values: bool = true,
        /// Default per-call timeout in milliseconds if not overridden in `CallOptions`.
        default_timeout_ms: ?u64 = null,
        /// Maximum inbound uncompressed response message size in bytes. Defaults to 4 MiB.
        max_receive_message_bytes: usize = framing.DEFAULT_MAX_MESSAGE_BYTES,
        /// Maximum outbound uncompressed request message size in bytes. Defaults to 4 MiB.
        max_send_message_bytes: usize = framing.DEFAULT_MAX_MESSAGE_BYTES,
        /// TLS / mutual-TLS options when connecting to `https://` or `dns+https:///` endpoints.
        tls: ?TlsClientOptions = null,
        /// Load-balancing policy across multiple endpoints or `dns:///` targets. Defaults to `.round_robin`.
        load_balancing_policy: LoadBalancingPolicy = .round_robin,
        /// Maximum concurrent HTTP/2 sessions opened per endpoint when `MAX_CONCURRENT_STREAMS` fills. Defaults to `4`.
        max_sessions_per_endpoint: usize = 4,
        /// Periodic background DNS re-resolution interval in ms for `dns:///` targets (`0` disables background refresh).
        dns_refresh_interval_ms: u64 = 30_000,
        /// Optional custom DNS resolver callback for `dns:///` and `dns+https:///` targets.
        dns_resolver: ?DnsResolver = null,
        /// When `true`, waits and retries connection establishment with backoff until ready, cancelled, or deadline expiry.
        wait_for_ready: bool = false,
        /// Default unary retry policy. Disabled unless configured.
        retry_policy: ?RetryPolicy = null,
        /// Interval in ms between HTTP/2 `PING` keepalive frames on pooled sessions (`null` disables keepalive pings).
        keepalive_interval_ms: ?u64 = null,
        /// Timeout in ms waiting for an HTTP/2 `PING` ACK before evicting a dead session. Defaults to `5000`.
        keepalive_timeout_ms: u64 = 5000,
    };

    const ParsedEndpoint = struct {
        is_https: bool,
        host: []u8,
        port: u16,
        tls_server_name: []u8,
        authority: []u8,
        base_path: []u8,
        origin_key: []u8,

        fn deinit(self: *ParsedEndpoint, allocator: std.mem.Allocator) void {
            allocator.free(self.host);
            allocator.free(self.tls_server_name);
            allocator.free(self.authority);
            allocator.free(self.base_path);
            allocator.free(self.origin_key);
        }
    };

    const Subchannel = struct {
        endpoint: ParsedEndpoint,
        connections: std.ArrayList(*h2.H2Connection) = .empty,

        fn deinit(self: *Subchannel, allocator: std.mem.Allocator) void {
            for (self.connections.items) |conn| {
                conn.closeAndJoin();
                conn.release();
            }
            self.connections.deinit(allocator);
            self.endpoint.deinit(allocator);
            allocator.destroy(self);
        }
    };

    allocator: std.mem.Allocator,
    options: Options,
    default_headers: Headers,
    request_compression: ?[]u8,
    interceptors: std.ArrayList(ClientInterceptor) = .empty,
    compression_registry: compression.CompressionRegistry,
    tls_ctx: ?tls.TlsClientContext = null,

    is_dns_target: bool,
    dns_template: ?ParsedEndpoint = null,

    pool_mutex: std.Thread.Mutex = .{},
    subchannels: std.ArrayList(*Subchannel) = .empty,
    rr_cursor: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    ping_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),

    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    maint_mutex: std.Thread.Mutex = .{},
    maint_cond: std.Thread.Condition = .{},
    maint_thread: ?std.Thread = null,

    /// Initializes a `StreamingRpcClient` targeting a single URL (`http://...`, `https://...`,
    /// `dns:///host:port/...`, or `dns+https:///host:port/...`).
    pub fn init(allocator: std.mem.Allocator, target_url: []const u8, options: Options) !*StreamingRpcClient {
        const targets = [_][]const u8{target_url};
        return initMulti(allocator, &targets, options);
    }

    /// Initializes a `StreamingRpcClient` load-balancing across one or more endpoint URLs.
    pub fn initMulti(
        allocator: std.mem.Allocator,
        target_urls: []const []const u8,
        options: Options,
    ) !*StreamingRpcClient {
        if (target_urls.len == 0) return error.EmptyEndpointList;

        const self = try allocator.create(StreamingRpcClient);
        errdefer allocator.destroy(self);

        var hdrs_copy = try options.default_headers.clone(allocator);
        errdefer hdrs_copy.deinit(allocator);

        const req_comp_copy: ?[]u8 = if (options.request_compression) |rc| try allocator.dupe(u8, rc) else null;
        errdefer if (req_comp_copy) |rc| allocator.free(rc);

        var ints: std.ArrayList(ClientInterceptor) = .empty;
        errdefer ints.deinit(allocator);
        try ints.appendSlice(allocator, options.interceptors);

        var comp_reg = try compression.CompressionRegistry.init(allocator, options.compression_codecs);
        errdefer comp_reg.deinit();

        // Check whether any target requires HTTPS so we initialize `TlsClientContext` when needed.
        var needs_tls = (options.tls != null);
        for (target_urls) |u| {
            if (std.mem.startsWith(u8, u, "https://") or
                std.mem.startsWith(u8, u, "dns+https://") or
                std.mem.startsWith(u8, u, "dnss://"))
            {
                needs_tls = true;
            }
        }
        var tls_client_ctx: ?tls.TlsClientContext = null;
        if (needs_tls) {
            tls_client_ctx = try tls.TlsClientContext.init(options.tls orelse .{});
        }
        errdefer if (tls_client_ctx) |*tc| tc.deinit();

        const first_url = target_urls[0];
        const is_dns = target_urls.len == 1 and
            (std.mem.startsWith(u8, first_url, "dns://") or
                std.mem.startsWith(u8, first_url, "dns+https://") or
                std.mem.startsWith(u8, first_url, "dnss://"));

        self.* = .{
            .allocator = allocator,
            .options = options,
            .default_headers = hdrs_copy,
            .request_compression = req_comp_copy,
            .interceptors = ints,
            .compression_registry = comp_reg,
            .tls_ctx = tls_client_ctx,
            .is_dns_target = is_dns,
        };
        errdefer {
            for (self.subchannels.items) |sc| sc.deinit(allocator);
            self.subchannels.deinit(allocator);
            if (self.dns_template) |*dt| dt.deinit(allocator);
        }

        if (is_dns) {
            const is_https = std.mem.startsWith(u8, first_url, "dns+https://") or
                std.mem.startsWith(u8, first_url, "dnss://");
            const stripped = if (std.mem.startsWith(u8, first_url, "dns+https:///"))
                first_url["dns+https:///".len..]
            else if (std.mem.startsWith(u8, first_url, "dns+https://"))
                first_url["dns+https://".len..]
            else if (std.mem.startsWith(u8, first_url, "dnss:///"))
                first_url["dnss:///".len..]
            else if (std.mem.startsWith(u8, first_url, "dnss://"))
                first_url["dnss://".len..]
            else if (std.mem.startsWith(u8, first_url, "dns:///"))
                first_url["dns:///".len..]
            else
                first_url["dns://".len..];

            const normalized = try std.fmt.allocPrint(
                allocator,
                "{s}://{s}",
                .{ if (is_https) "https" else "http", stripped },
            );
            defer allocator.free(normalized);
            self.dns_template = try parseEndpointUrl(allocator, normalized, options.tls);
        } else {
            for (target_urls) |u| {
                var ep = try parseEndpointUrl(allocator, u, options.tls);
                errdefer ep.deinit(allocator);
                const sc = try allocator.create(Subchannel);
                sc.* = .{ .endpoint = ep };
                try self.subchannels.append(allocator, sc);
            }
        }

        const want_maint = (options.keepalive_interval_ms != null) or
            (is_dns and options.dns_refresh_interval_ms > 0);
        if (want_maint) {
            self.maint_thread = try std.Thread.spawn(.{}, maintenanceLoop, .{self});
        }

        return self;
    }

    /// Closes all pooled HTTP/2 sessions, stops background DNS/keepalive threads, and
    /// releases all client-owned memory.
    pub fn deinit(self: *StreamingRpcClient) void {
        self.close();
        self.interceptors.deinit(self.allocator);
        self.compression_registry.deinit();
        if (self.tls_ctx) |*tc| tc.deinit();
        if (self.dns_template) |*dt| dt.deinit(self.allocator);
        if (self.request_compression) |rc| self.allocator.free(rc);
        self.default_headers.deinit(self.allocator);
        self.subchannels.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Closes all pooled HTTP/2 sessions and stops background tasks (idempotent).
    /// Call `deinit()` to release the `StreamingRpcClient` struct itself.
    pub fn close(self: *StreamingRpcClient) void {
        if (self.closed.swap(true, .acq_rel)) return;

        self.maint_mutex.lock();
        self.maint_cond.broadcast();
        self.maint_mutex.unlock();

        if (self.maint_thread) |th| {
            self.maint_thread = null;
            th.join();
        }

        var to_close: std.ArrayList(*Subchannel) = .empty;
        defer to_close.deinit(self.allocator);

        self.pool_mutex.lock();
        to_close.appendSlice(self.allocator, self.subchannels.items) catch {};
        self.subchannels.clearRetainingCapacity();
        self.pool_mutex.unlock();

        for (to_close.items) |sc| {
            sc.deinit(self.allocator);
        }
    }

    /// Appends a `ClientInterceptor` to this client.
    pub fn use(self: *StreamingRpcClient, interceptor: ClientInterceptor) !*StreamingRpcClient {
        try self.interceptors.append(self.allocator, interceptor);
        return self;
    }

    /// Returns the number of currently open and healthy pooled HTTP/2 sessions.
    pub fn activeSessionCount(self: *StreamingRpcClient) usize {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        var total: usize = 0;
        for (self.subchannels.items) |sc| {
            for (sc.connections.items) |c| {
                if (c.isHealthy()) total += 1;
            }
        }
        return total;
    }

    /// Eagerly establishes and warms an HTTP/2 session to the configured endpoint
    /// before the first RPC (respecting `timeout_ms`, `deadline_ms`, `cancel_token`,
    /// `parent_context`, and `wait_for_ready`).
    pub fn connect(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        opts: CallOptions,
    ) !RpcResult(void) {
        if (self.closed.load(.acquire)) {
            return .{ .err = try RpcError.initOwned(allocator, .failed_precondition, "StreamingRpcClient is closed") };
        }
        const deadline_ms = self.resolveEffectiveDeadlineMs(opts);
        var combined_cancel: CombinedCancel = .{
            .a = opts.cancel_token,
            .b = if (opts.parent_context) |pc| pc.cancel_token else null,
        };
        if (combined_cancel.isCancelled()) {
            return .{ .err = try RpcError.initOwned(allocator, .cancelled, "Connect cancelled before start") };
        }
        if (deadline_ms) |dl| {
            if (std.time.milliTimestamp() >= dl) {
                return .{ .err = try RpcError.initOwned(allocator, .deadline_exceeded, "Deadline already expired") };
            }
        }
        const wait_for_ready = opts.wait_for_ready orelse self.options.wait_for_ready;
        const acquired = try self.acquirePooledConnection(allocator, wait_for_ready, deadline_ms, &combined_cancel);
        switch (acquired) {
            .rpc_err => |re| return .{ .err = re },
            .ok => |acq| {
                // Release our caller ref and temporary strings; the pooled session stays warm in the subchannel.
                acq.conn.release();
                allocator.free(acq.authority);
                allocator.free(acq.base_path);
                return .{ .ok = {} };
            },
        }
    }

    /// Triggers an immediate DNS re-resolution when configured with a `dns:///` target.
    pub fn refreshDns(self: *StreamingRpcClient) !void {
        if (!self.is_dns_target or self.closed.load(.acquire)) return;
        try self.performDnsRefresh();
    }

    // =========================================================================
    // Built-in Health Checking Helpers
    // =========================================================================

    /// Invokes the built-in unary `skir.health.Check` (`-1`) RPC.
    pub fn checkHealth(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        service_name: []const u8,
        call_opts: CallOptions,
    ) !RpcResult(ServingStatus) {
        const res = try self.invokeRemote(allocator, health.healthCheckMethod(), service_name, call_opts);
        switch (res) {
            .err => |re| return .{ .err = re },
            .ok => |status_str| {
                defer allocator.free(status_str);
                const parsed = ServingStatus.fromStr(status_str) orelse .UNKNOWN;
                return .{ .ok = parsed };
            },
        }
    }

    /// Opens a real-time server-streaming `skir.health.Watch` (`-2`) subscription.
    pub fn watchHealth(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        service_name: []const u8,
        call_opts: CallOptions,
    ) !*ServerStreamingCall(ServingStatus) {
        const method = health.healthWatchMethod();
        const req_json = try method.request_serializer.serialize(allocator, service_name, .{ .format = .binary });
        defer allocator.free(req_json);

        const handle = try allocator.create(ServerStreamingCall(ServingStatus));
        errdefer allocator.destroy(handle);

        const state = try self.startStreamingPipeline(allocator, AnyMethod.from(method), call_opts, req_json, true);
        handle.* = .{
            .state = state,
            .resp_serializer = {},
        };
        return handle;
    }

    // =========================================================================
    // All 4 RPC Invocation Modes
    // =========================================================================

    /// Invokes a unary `Method(Req, Resp)` over multiplexed HTTP/2, applying any
    /// configured `RetryPolicy`.
    pub fn invokeRemote(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        method: anytype,
        request: @TypeOf(method).Req,
        call_opts: CallOptions,
    ) !RpcResult(@TypeOf(method).Resp) {
        const M = @TypeOf(method);
        comptime {
            const flags = skir_client.methodStreamingFlags(M);
            if (flags.request_stream or flags.response_stream) {
                @compileError("StreamingRpcClient.invokeRemote expects a unary Method descriptor; use openStream, openClientStream, or openBidiStream for streaming RPCs");
            }
        }

        if (self.closed.load(.acquire)) {
            return .{ .err = try RpcError.initOwned(allocator, .failed_precondition, "StreamingRpcClient is closed") };
        }

        const policy: ?RetryPolicy = if (call_opts.disable_retry)
            null
        else
            (call_opts.retry_policy orelse self.options.retry_policy);

        const allow_retry = if (policy) |p|
            (!p.idempotent_only or call_opts.idempotent) and p.max_attempts > 1
        else
            false;

        const max_attempts: u32 = if (allow_retry) policy.?.max_attempts else 1;
        var backoff_ms: f64 = if (policy) |p| @floatFromInt(p.initial_backoff_ms) else 50.0;
        const max_backoff_ms: f64 = if (policy) |p| @floatFromInt(@max(@as(u64, 1), p.max_backoff_ms)) else 2000.0;
        const mult: f64 = if (policy) |p| @max(1.0, p.backoff_multiplier) else 2.0;

        const overall_deadline = self.resolveEffectiveDeadlineMs(call_opts);
        var combined_cancel: CombinedCancel = .{
            .a = call_opts.cancel_token,
            .b = if (call_opts.parent_context) |pc| pc.cancel_token else null,
        };

        var prng = std.Random.DefaultPrng.init(@bitCast(std.time.milliTimestamp()));

        var attempt: u32 = 1;
        while (attempt <= max_attempts) : (attempt += 1) {
            var attempt_opts = call_opts;
            attempt_opts.deadline_ms = overall_deadline;
            attempt_opts.timeout_ms = null;

            const attempt_res = try self.invokeUnarySingleAttempt(allocator, method, request, attempt_opts);
            switch (attempt_res) {
                .ok => |v| return .{ .ok = v },
                .err => |rpc_err| {
                    var mutable_err = rpc_err;
                    const retryable = allow_retry and
                        attempt < max_attempts and
                        !self.closed.load(.acquire) and
                        !combined_cancel.isCancelled() and
                        isRetryableCode(policy.?.retryable_codes, mutable_err.code);

                    if (!retryable) {
                        return .{ .err = mutable_err };
                    }

                    const jitter_factor: f64 = if (policy.?.jitter)
                        0.8 + prng.random().float(f64) * 0.4
                    else
                        1.0;
                    const wait_ms_f = @min(max_backoff_ms, backoff_ms * jitter_factor);
                    const wait_ms: u64 = @intFromFloat(@max(1.0, @round(wait_ms_f)));

                    if (overall_deadline) |dl| {
                        if (std.time.milliTimestamp() + @as(i64, @intCast(wait_ms)) >= dl) {
                            return .{ .err = mutable_err };
                        }
                    }

                    mutable_err.deinit(allocator);
                    if (!sleepInterruptible(wait_ms, &combined_cancel)) {
                        return .{ .err = try RpcError.initOwned(allocator, .cancelled, "Call cancelled during retry backoff") };
                    }
                    backoff_ms = @min(max_backoff_ms, backoff_ms * mult);
                },
            }
        }
        return .{ .err = try RpcError.initOwned(allocator, .internal, "Unreachable retry state") };
    }

    fn invokeUnarySingleAttempt(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        method: anytype,
        request: @TypeOf(method).Req,
        call_opts: CallOptions,
    ) !RpcResult(@TypeOf(method).Resp) {
        const Resp = @TypeOf(method).Resp;
        const req_json = method.request_serializer.serialize(allocator, request, .{ .format = .binary }) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "Failed to serialize request: {s}", .{@errorName(err)});
            return .{ .err = .{
                .code = .internal,
                .status_code = 0,
                .message = msg,
                ._owns_message = true,
            } };
        };
        defer allocator.free(req_json);

        var merged_headers = try self.prepareCallHeaders(allocator, call_opts);
        defer merged_headers.deinit(allocator);

        const deadline_ms = self.resolveEffectiveDeadlineMs(call_opts);
        var combined_cancel: CombinedCancel = .{
            .a = call_opts.cancel_token,
            .b = if (call_opts.parent_context) |pc| pc.cancel_token else null,
        };

        var call_info: ClientCallInfo = .{
            .allocator = allocator,
            .method = AnyMethod.from(method),
            .headers = &merged_headers,
            .deadline_ms = deadline_ms,
            .cancel_token = combined_cancel.syncLocal(),
        };

        const UnaryTerm = struct {
            client: *StreamingRpcClient,
            alloc: std.mem.Allocator,
            req_bytes: []const u8,
            resp_ser: skir_client.Serializer(Resp),
            opts: CallOptions,
            ok_val: ?Resp = null,
        };
        var uterm: UnaryTerm = .{
            .client = self,
            .alloc = allocator,
            .req_bytes = req_json,
            .resp_ser = method.response_serializer,
            .opts = call_opts,
        };

        const term_next: ClientNext = .{
            .ctx = @ptrCast(&uterm),
            .call_fn = struct {
                fn call(raw_u: *anyopaque, info: *ClientCallInfo) anyerror!?RpcError {
                    const u: *UnaryTerm = @ptrCast(@alignCast(raw_u));
                    var state = try u.client.openActiveStreamState(
                        u.alloc,
                        info.method,
                        info.headers.*,
                        info.deadline_ms,
                        u.opts,
                        u.req_bytes,
                        true,
                    );
                    defer state.deinit();

                    var got_resp: ?Resp = null;
                    while (try state.nextTyped(Resp, u.resp_ser)) |item| {
                        switch (item) {
                            .err => |re| return re,
                            .ok => |val| {
                                if (got_resp != null) {
                                    state.sendCancelRst();
                                    return try RpcError.initOwned(u.alloc, .internal, "Received multiple responses for unary RPC");
                                }
                                got_resp = val;
                            },
                        }
                    }
                    if (got_resp) |v| {
                        u.ok_val = v;
                        return null;
                    }
                    return try RpcError.initOwned(u.alloc, .internal, "Server closed stream without returning a response");
                }
            }.call,
        };

        const maybe_err = try self.runClientInterceptorChain(0, &call_info, term_next);
        if (maybe_err) |re| {
            return .{ .err = re };
        }
        if (uterm.ok_val) |v| {
            return .{ .ok = v };
        }
        return .{ .err = try RpcError.initOwned(allocator, .internal, "Client interceptor did not invoke next") };
    }

    /// Opens a server-streaming `ResponseStreamingMethod(Req, Resp)` call, returning a
    /// heap-allocated `*ServerStreamingCall(Resp)` (always `defer stream.deinit();`).
    pub fn openStream(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        method: anytype,
        request: @TypeOf(method).Req,
        call_opts: CallOptions,
    ) !*ServerStreamingCall(@TypeOf(method).Resp) {
        const M = @TypeOf(method);
        comptime {
            const flags = skir_client.methodStreamingFlags(M);
            if (flags.request_stream or !flags.response_stream) {
                @compileError("StreamingRpcClient.openStream expects a ResponseStreamingMethod descriptor");
            }
        }
        const Resp = M.Resp;

        const req_json = try method.request_serializer.serialize(allocator, request, .{ .format = .binary });
        defer allocator.free(req_json);

        const handle = try allocator.create(ServerStreamingCall(Resp));
        errdefer allocator.destroy(handle);

        const state = try self.startStreamingPipeline(allocator, AnyMethod.from(method), call_opts, req_json, true);
        handle.* = .{
            .state = state,
            .resp_serializer = method.response_serializer,
        };
        return handle;
    }

    /// Opens a client-streaming `RequestStreamingMethod(Req, Resp)` call, returning a
    /// heap-allocated `*ClientWritableCall(Req, Resp)` (always `defer call.deinit();`).
    pub fn openClientStream(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        method: anytype,
        call_opts: CallOptions,
    ) !*ClientWritableCall(@TypeOf(method).Req, @TypeOf(method).Resp) {
        const M = @TypeOf(method);
        comptime {
            const flags = skir_client.methodStreamingFlags(M);
            if (!flags.request_stream or flags.response_stream) {
                @compileError("StreamingRpcClient.openClientStream expects a RequestStreamingMethod descriptor");
            }
        }
        const Req = M.Req;
        const Resp = M.Resp;

        const handle = try allocator.create(ClientWritableCall(Req, Resp));
        errdefer allocator.destroy(handle);

        const state = try self.startStreamingPipeline(allocator, AnyMethod.from(method), call_opts, null, false);
        handle.* = .{
            .state = state,
            .req_serializer = method.request_serializer,
            .resp_serializer = method.response_serializer,
        };
        return handle;
    }

    /// Opens a full-duplex `BidiStreamingMethod(Req, Resp)` call, returning a
    /// heap-allocated `*BidiDuplexCall(Req, Resp)` (always `defer call.deinit();`).
    pub fn openBidiStream(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        method: anytype,
        call_opts: CallOptions,
    ) !*BidiDuplexCall(@TypeOf(method).Req, @TypeOf(method).Resp) {
        const M = @TypeOf(method);
        comptime {
            const flags = skir_client.methodStreamingFlags(M);
            if (!flags.request_stream or !flags.response_stream) {
                @compileError("StreamingRpcClient.openBidiStream expects a BidiStreamingMethod descriptor");
            }
        }
        const Req = M.Req;
        const Resp = M.Resp;

        const handle = try allocator.create(BidiDuplexCall(Req, Resp));
        errdefer allocator.destroy(handle);

        const state = try self.startStreamingPipeline(allocator, AnyMethod.from(method), call_opts, null, false);
        handle.* = .{
            .state = state,
            .req_serializer = method.request_serializer,
            .resp_serializer = method.response_serializer,
        };
        return handle;
    }

    fn startStreamingPipeline(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        any_m: AnyMethod,
        call_opts: CallOptions,
        initial_req_json: ?[]const u8,
        end_stream_after_initial: bool,
    ) !ActiveStreamState {
        if (self.closed.load(.acquire)) {
            var st = self.makeEmptyStreamState(allocator, any_m, null, call_opts);
            st.startup_error = try RpcError.initOwned(allocator, .failed_precondition, "StreamingRpcClient is closed");
            return st;
        }

        var merged_headers = try self.prepareCallHeaders(allocator, call_opts);
        defer merged_headers.deinit(allocator);

        const deadline_ms = self.resolveEffectiveDeadlineMs(call_opts);
        var combined_cancel: CombinedCancel = .{
            .a = call_opts.cancel_token,
            .b = if (call_opts.parent_context) |pc| pc.cancel_token else null,
        };

        var call_info: ClientCallInfo = .{
            .allocator = allocator,
            .method = any_m,
            .headers = &merged_headers,
            .deadline_ms = deadline_ms,
            .cancel_token = combined_cancel.syncLocal(),
        };

        const StreamTerm = struct {
            client: *StreamingRpcClient,
            alloc: std.mem.Allocator,
            opts: CallOptions,
            init_req: ?[]const u8,
            end_after_init: bool,
            opened_state: ?ActiveStreamState = null,
        };
        var sterm: StreamTerm = .{
            .client = self,
            .alloc = allocator,
            .opts = call_opts,
            .init_req = initial_req_json,
            .end_after_init = end_stream_after_initial,
        };

        const term_next: ClientNext = .{
            .ctx = @ptrCast(&sterm),
            .call_fn = struct {
                fn call(raw_s: *anyopaque, info: *ClientCallInfo) anyerror!?RpcError {
                    const st: *StreamTerm = @ptrCast(@alignCast(raw_s));
                    var opened = try st.client.openActiveStreamState(
                        st.alloc,
                        info.method,
                        info.headers.*,
                        info.deadline_ms,
                        st.opts,
                        st.init_req,
                        st.end_after_init,
                    );
                    if (opened.startup_error) |se| {
                        opened.startup_error = null;
                        opened.deinit();
                        return se;
                    }
                    st.opened_state = opened;
                    return null;
                }
            }.call,
        };

        const maybe_err = try self.runClientInterceptorChain(0, &call_info, term_next);
        if (maybe_err) |re| {
            if (sterm.opened_state) |*os| os.deinit();
            var failed = self.makeEmptyStreamState(allocator, any_m, deadline_ms, call_opts);
            failed.startup_error = re;
            return failed;
        }

        if (sterm.opened_state) |os| {
            return os;
        }
        var not_called = self.makeEmptyStreamState(allocator, any_m, deadline_ms, call_opts);
        not_called.startup_error = try RpcError.initOwned(allocator, .internal, "Client interceptor did not invoke next");
        return not_called;
    }

    fn makeEmptyStreamState(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        any_m: AnyMethod,
        deadline_ms: ?i64,
        call_opts: CallOptions,
    ) ActiveStreamState {
        return .{
            .allocator = allocator,
            .client = self,
            .method = any_m,
            .outbound_codec = compression.identity_codec,
            .min_compression_bytes = self.options.min_compression_bytes,
            .max_send_message_bytes = self.options.max_send_message_bytes,
            .max_receive_message_bytes = self.options.max_receive_message_bytes,
            .keep_unrecognized_values = self.options.keep_unrecognized_values,
            .deadline_ms = deadline_ms,
            .combined_cancel = .{
                .a = call_opts.cancel_token,
                .b = if (call_opts.parent_context) |pc| pc.cancel_token else null,
            },
            .on_headers = call_opts.on_headers,
            .on_trailers = call_opts.on_trailers,
            .decoder = framing.FrameDecoder.init(allocator, self.options.max_receive_message_bytes, compression.identity_codec),
            .rst_sent = true,
        };
    }

    fn openActiveStreamState(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        any_m: AnyMethod,
        outgoing_user_headers: Headers,
        deadline_ms: ?i64,
        call_opts: CallOptions,
        initial_req_json: ?[]const u8,
        end_stream_after_initial: bool,
    ) !ActiveStreamState {
        var state = self.makeEmptyStreamState(allocator, any_m, deadline_ms, call_opts);
        state.rst_sent = false;
        errdefer state.deinit();

        if (state.combined_cancel.isCancelled()) {
            state.rst_sent = true;
            state.startup_error = try RpcError.initOwned(allocator, .cancelled, "Call cancelled before start");
            return state;
        }
        if (deadline_ms) |dl| {
            if (std.time.milliTimestamp() >= dl) {
                state.rst_sent = true;
                state.startup_error = try RpcError.initOwned(allocator, .deadline_exceeded, "Deadline already expired");
                return state;
            }
        }

        const req_comp_name = call_opts.request_compression orelse self.request_compression orelse "identity";
        const outbound_codec = self.compression_registry.get(req_comp_name) orelse {
            state.rst_sent = true;
            const msg = try std.fmt.allocPrint(allocator, "Unknown request compression codec '{s}'", .{req_comp_name});
            state.startup_error = .{
                .code = .invalid_argument,
                .status_code = 400,
                .message = msg,
                ._owns_message = true,
            };
            return state;
        };
        state.outbound_codec = outbound_codec;

        // Pre-validate initial request message size before opening stream if present!
        var preencoded_frame: ?[]u8 = null;
        defer if (preencoded_frame) |pf| allocator.free(pf);
        if (initial_req_json) |rj| {
            const enc = try framing.encodeEnvelopeFrame(allocator, rj, .{
                .codec = outbound_codec,
                .min_compression_bytes = self.options.min_compression_bytes,
                .max_send_message_bytes = self.options.max_send_message_bytes,
            });
            switch (enc) {
                .rpc_err => |re| {
                    state.rst_sent = true;
                    state.startup_error = re;
                    return state;
                },
                .ok => |f| preencoded_frame = f,
            }
        }

        const wait_for_ready = call_opts.wait_for_ready orelse self.options.wait_for_ready;
        const acquired = try self.acquirePooledConnection(allocator, wait_for_ready, deadline_ms, &state.combined_cancel);
        switch (acquired) {
            .rpc_err => |re| {
                state.rst_sent = true;
                state.startup_error = re;
                return state;
            },
            .ok => |acq| {
                defer {
                    allocator.free(acq.base_path);
                    allocator.free(acq.authority);
                }
                state.conn = acq.conn;

                const encoded_name = try skir_client.percentEncodeComponent(allocator, any_m.name);
                defer allocator.free(encoded_name);
                const prefix = if (std.mem.eql(u8, acq.base_path, "/")) "" else acq.base_path;
                const req_path = try std.fmt.allocPrint(allocator, "{s}/{s}:{d}", .{ prefix, encoded_name, any_m.number });
                defer allocator.free(req_path);

                var h2_hdrs: std.ArrayList(hpack.HeaderField) = .empty;
                defer h2_hdrs.deinit(allocator);

                try h2_hdrs.append(allocator, .{ .name = ":method", .value = "POST" });
                try h2_hdrs.append(allocator, .{ .name = ":scheme", .value = if (acq.is_https) "https" else "http" });
                try h2_hdrs.append(allocator, .{ .name = ":authority", .value = acq.authority });
                try h2_hdrs.append(allocator, .{ .name = ":path", .value = req_path });
                try h2_hdrs.append(allocator, .{ .name = "content-type", .value = framing.CONTENT_TYPE_SKIR });
                try h2_hdrs.append(allocator, .{ .name = "te", .value = "trailers" });
                try h2_hdrs.append(allocator, .{
                    .name = "skir-accept-encoding",
                    .value = self.compression_registry.accept_header_value,
                });
                if (!std.ascii.eqlIgnoreCase(outbound_codec.name, "identity")) {
                    try h2_hdrs.append(allocator, .{ .name = "skir-encoding", .value = outbound_codec.name });
                }

                var tbuf: [32]u8 = undefined;
                if (deadline_ms) |dl| {
                    const rem = dl - std.time.milliTimestamp();
                    if (rem <= 0) {
                        state.rst_sent = true;
                        state.startup_error = try RpcError.initOwned(allocator, .deadline_exceeded, "Deadline already expired");
                        return state;
                    }
                    const thdr = framing.formatTimeoutHeader(&tbuf, @intCast(rem));
                    try h2_hdrs.append(allocator, .{ .name = "skir-timeout", .value = thdr });
                }

                for (outgoing_user_headers.entries()) |entry| {
                    if (framing.isReservedProtocolHeader(entry.name) or !framing.isValidHeaderKey(entry.name)) continue;
                    try h2_hdrs.append(allocator, .{ .name = entry.name, .value = entry.value });
                }

                const strm = acq.conn.openClientStream(h2_hdrs.items, false) catch |err| {
                    state.rst_sent = true;
                    const msg = try std.fmt.allocPrint(allocator, "Failed to open HTTP/2 stream: {s}", .{@errorName(err)});
                    state.startup_error = .{
                        .code = .unavailable,
                        .status_code = 0,
                        .message = msg,
                        ._owns_message = true,
                    };
                    return state;
                };
                state.stream = strm;

                if (preencoded_frame) |pf| {
                    if (end_stream_after_initial) state.send_closed = true;
                    const tok = state.combined_cancel.syncLocal();
                    acq.conn.sendData(strm, pf, end_stream_after_initial, deadline_ms, tok) catch |err| {
                        if (err == error.DeadlineExceeded) {
                            state.sendCancelRst();
                            state.startup_error = try RpcError.initOwned(allocator, .deadline_exceeded, "Deadline exceeded sending request");
                            return state;
                        }
                        if (err == error.Cancelled) {
                            state.sendCancelRst();
                            state.startup_error = try RpcError.initOwned(allocator, .cancelled, "Call cancelled");
                            return state;
                        }
                    };
                }

                return state;
            },
        }
    }

    fn runClientInterceptorChain(
        self: *StreamingRpcClient,
        idx: usize,
        info: *ClientCallInfo,
        terminal: ClientNext,
    ) anyerror!?RpcError {
        if (idx >= self.interceptors.items.len) {
            return terminal.invoke(info);
        }
        const current = self.interceptors.items[idx];
        const Link = struct {
            client: *StreamingRpcClient,
            next_idx: usize,
            term: ClientNext,
        };
        var link: Link = .{
            .client = self,
            .next_idx = idx + 1,
            .term = terminal,
        };
        const next_step: ClientNext = .{
            .ctx = @ptrCast(&link),
            .call_fn = struct {
                fn call(raw_l: *anyopaque, ci: *ClientCallInfo) anyerror!?RpcError {
                    const l: *const Link = @ptrCast(@alignCast(raw_l));
                    return l.client.runClientInterceptorChain(l.next_idx, ci, l.term);
                }
            }.call,
        };
        return current.intercept_fn(current.ctx, info, next_step);
    }

    fn prepareCallHeaders(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        call_opts: CallOptions,
    ) !Headers {
        var merged = try self.default_headers.clone(allocator);
        errdefer merged.deinit(allocator);

        if (!call_opts.headers.isEmpty()) {
            const next = try merged.overriddenWith(allocator, call_opts.headers);
            merged.deinit(allocator);
            merged = next;
        }
        return merged;
    }

    fn resolveEffectiveDeadlineMs(self: *const StreamingRpcClient, call_opts: CallOptions) ?i64 {
        var res: ?i64 = if (call_opts.parent_context) |pc| pc.deadline_ms else null;
        if (call_opts.deadline_ms) |dl| {
            res = if (res) |prev| @min(prev, dl) else dl;
        }
        const eff_timeout: ?u64 = if (call_opts.timeout_ms != null)
            call_opts.timeout_ms
        else if (call_opts.deadline_ms == null and res == null)
            self.options.default_timeout_ms
        else
            null;

        if (eff_timeout) |tms| {
            const clamped: i64 = @intCast(@min(tms, @as(u64, std.math.maxInt(i64) / 2)));
            const d = std.time.milliTimestamp() + clamped;
            res = if (res) |prev| @min(prev, d) else d;
        }
        return res;
    }

    // =========================================================================
    // Subchannel Pool, Dynamic DNS Re-Resolution, `wait_for_ready` & Keepalives
    // =========================================================================

    const AcquiredConn = struct {
        conn: *h2.H2Connection,
        is_https: bool,
        authority: []u8,
        base_path: []u8,
    };

    fn acquirePooledConnection(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        wait_for_ready: bool,
        deadline_ms: ?i64,
        combined_cancel: *CombinedCancel,
    ) !union(enum) { ok: AcquiredConn, rpc_err: RpcError } {
        var backoff_ms: u64 = 25;
        const max_backoff_ms: u64 = 250;

        while (true) {
            if (self.closed.load(.acquire)) {
                return .{ .rpc_err = try RpcError.initOwned(allocator, .failed_precondition, "StreamingRpcClient is closed") };
            }
            if (combined_cancel.isCancelled()) {
                return .{ .rpc_err = try RpcError.initOwned(allocator, .cancelled, "Call cancelled") };
            }

            if (self.tryPickAndAcquireAcrossSubchannels(allocator)) |acq| {
                return .{ .ok = acq };
            } else |last_err| {
                if (!wait_for_ready or self.closed.load(.acquire) or combined_cancel.isCancelled()) {
                    if (combined_cancel.isCancelled()) {
                        return .{ .rpc_err = try RpcError.initOwned(allocator, .cancelled, "Call cancelled") };
                    }
                    const msg = try std.fmt.allocPrint(allocator, "Failed to connect HTTP/2 session: {s}", .{@errorName(last_err)});
                    return .{ .rpc_err = .{
                        .code = .unavailable,
                        .status_code = 0,
                        .message = msg,
                        ._owns_message = true,
                    } };
                }

                const now = std.time.milliTimestamp();
                if (deadline_ms) |dl| {
                    if (now >= dl) {
                        return .{ .rpc_err = try RpcError.initOwned(
                            allocator,
                            .deadline_exceeded,
                            "Deadline exceeded while waiting for channel to become ready",
                        ) };
                    }
                }

                const sleep_ms: u64 = if (deadline_ms) |dl|
                    @min(backoff_ms, @as(u64, @intCast(@max(@as(i64, 1), dl - now))))
                else
                    backoff_ms;

                if (!sleepInterruptible(sleep_ms, combined_cancel)) {
                    return .{ .rpc_err = try RpcError.initOwned(allocator, .cancelled, "Call cancelled while waiting for channel") };
                }
                backoff_ms = @min(max_backoff_ms, (backoff_ms * 16) / 10);

                if (self.is_dns_target) {
                    self.performDnsRefresh() catch {};
                }
            }
        }
    }

    fn tryPickAndAcquireAcrossSubchannels(self: *StreamingRpcClient, allocator: std.mem.Allocator) !AcquiredConn {
        if (self.is_dns_target) {
            self.pool_mutex.lock();
            const empty = (self.subchannels.items.len == 0);
            self.pool_mutex.unlock();
            if (empty) {
                try self.performDnsRefresh();
            }
        }

        self.pool_mutex.lock();
        const count = self.subchannels.items.len;
        self.pool_mutex.unlock();
        if (count == 0) return error.NoEndpointsAvailable;

        const start_idx: usize = switch (self.options.load_balancing_policy) {
            .round_robin => self.rr_cursor.fetchAdd(1, .monotonic) % count,
            .pick_first => 0,
        };

        var last_err: anyerror = error.ConnectionRefused;
        var offset: usize = 0;
        while (offset < count) : (offset += 1) {
            const idx = (start_idx + offset) % count;
            if (self.tryAcquireOnSubchannelIndex(allocator, idx)) |acq| {
                return acq;
            } else |err| {
                last_err = err;
            }
        }
        return last_err;
    }

    fn tryAcquireOnSubchannelIndex(
        self: *StreamingRpcClient,
        allocator: std.mem.Allocator,
        sc_idx: usize,
    ) !AcquiredConn {
        const max_sessions = @max(@as(usize, 1), self.options.max_sessions_per_endpoint);
        var dead_to_close: std.ArrayList(*h2.H2Connection) = .empty;
        defer {
            for (dead_to_close.items) |dc| {
                dc.closeAndJoin();
                dc.release();
            }
            dead_to_close.deinit(allocator);
        }

        var dial_ep: ?ParsedEndpoint = null;
        defer if (dial_ep) |*ep| ep.deinit(allocator);

        {
            self.pool_mutex.lock();
            defer self.pool_mutex.unlock();

            if (sc_idx >= self.subchannels.items.len) return error.SubchannelEvicted;
            const sc = self.subchannels.items[sc_idx];

            // Prune dead / GOAWAY-draining connections
            var i: usize = sc.connections.items.len;
            while (i > 0) {
                i -= 1;
                const c = sc.connections.items[i];
                if (!c.isHealthy()) {
                    _ = sc.connections.swapRemove(i);
                    dead_to_close.append(allocator, c) catch {
                        c.closeAndJoin();
                        c.release();
                    };
                }
            }

            // 1. Prefer an existing healthy connection with spare MAX_CONCURRENT_STREAMS capacity
            var best_spare: ?*h2.H2Connection = null;
            var best_spare_load: usize = std.math.maxInt(usize);
            var least_loaded_any: ?*h2.H2Connection = null;
            var least_loaded_count: usize = std.math.maxInt(usize);

            for (sc.connections.items) |c| {
                const active = c.activeStreamCount();
                const max_s: usize = c.peerMaxConcurrentStreams();
                if (active < least_loaded_count) {
                    least_loaded_count = active;
                    least_loaded_any = c;
                }
                if (active < max_s and active < best_spare_load) {
                    best_spare_load = active;
                    best_spare = c;
                }
            }

            if (best_spare) |chosen| {
                chosen.retain();
                return .{
                    .conn = chosen,
                    .is_https = sc.endpoint.is_https,
                    .authority = try allocator.dupe(u8, sc.endpoint.authority),
                    .base_path = try allocator.dupe(u8, sc.endpoint.base_path),
                };
            }

            if (sc.connections.items.len >= max_sessions) {
                if (least_loaded_any) |chosen| {
                    chosen.retain();
                    return .{
                        .conn = chosen,
                        .is_https = sc.endpoint.is_https,
                        .authority = try allocator.dupe(u8, sc.endpoint.authority),
                        .base_path = try allocator.dupe(u8, sc.endpoint.base_path),
                    };
                }
            }

            // Snapshot endpoint details so we dial outside `pool_mutex`!
            dial_ep = try cloneParsedEndpoint(allocator, sc.endpoint);
        }

        const ep = dial_ep.?;
        const new_conn = try self.dialEndpoint(ep);

        // Insert newly dialed connection into subchannel if still present
        self.pool_mutex.lock();
        var inserted = false;
        for (self.subchannels.items) |sc| {
            if (std.mem.eql(u8, sc.endpoint.origin_key, ep.origin_key)) {
                if (sc.connections.items.len < max_sessions) {
                    if (sc.connections.append(self.allocator, new_conn)) |_| {
                        new_conn.retain(); // 1 ref for pool, 1 ref returned to caller
                        inserted = true;
                    } else |_| {}
                }
                break;
            }
        }
        self.pool_mutex.unlock();

        if (!inserted) {
            // Still usable by caller; when caller finishes, wait: if caller only `release()`s without `closeAndJoin()`,
            // reader thread holds a ref! So if we couldn't pool it, re-check pool or let pool adopt it regardless of cap
            // so `close()` always joins its reader thread!
            self.pool_mutex.lock();
            if (!self.closed.load(.acquire) and self.subchannels.items.len > 0) {
                if (self.subchannels.items[0].connections.append(self.allocator, new_conn)) |_| {
                    new_conn.retain();
                    inserted = true;
                } else |_| {}
            }
            self.pool_mutex.unlock();
            if (!inserted) {
                new_conn.closeAndJoin();
                new_conn.release();
                return error.ClientClosed;
            }
        }

        return .{
            .conn = new_conn,
            .is_https = ep.is_https,
            .authority = try allocator.dupe(u8, ep.authority),
            .base_path = try allocator.dupe(u8, ep.base_path),
        };
    }

    fn dialEndpoint(self: *StreamingRpcClient, ep: ParsedEndpoint) !*h2.H2Connection {
        const tcp_stream = try std.net.tcpConnectToHost(self.allocator, ep.host, ep.port);
        var tcp_owned = true;
        errdefer if (tcp_owned) tcp_stream.close();

        const ts: *tls.TransportStream = if (ep.is_https) blk: {
            const tctx = &(self.tls_ctx orelse return error.TlsNotConfigured);
            const t = try tctx.connectStream(self.allocator, tcp_stream, ep.tls_server_name);
            tcp_owned = false;
            errdefer t.closeAndDestroy();
            if (t.negotiatedAlpn()) |alpn| {
                if (!std.mem.eql(u8, alpn, "h2")) return error.AlpnH2NotNegotiated;
            }
            break :blk t;
        } else blk: {
            const t = try tls.TransportStream.initPlain(self.allocator, tcp_stream, &.{});
            tcp_owned = false;
            break :blk t;
        };
        errdefer ts.closeAndDestroy();

        return try h2.H2Connection.initAndStart(self.allocator, .client, ts, .{}, null);
    }

    fn performDnsRefresh(self: *StreamingRpcClient) !void {
        const tmpl = self.dns_template orelse return;

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const resolved_list: []ResolvedAddress = if (self.options.dns_resolver) |resolver|
            try resolver.resolve_fn(resolver.ctx, sa, tmpl.host, tmpl.port)
        else blk: {
            const addr_list = try std.net.getAddressList(sa, tmpl.host, tmpl.port);
            defer addr_list.deinit();
            var list: std.ArrayList(ResolvedAddress) = .empty;
            for (addr_list.addrs) |addr| {
                var ip_buf: [128]u8 = undefined;
                const formatted = try std.fmt.bufPrint(&ip_buf, "{f}", .{addr});
                // Strip `:port` from formatted `ip:port` / `[ipv6]:port`
                const host_only: []const u8 = if (formatted.len > 0 and formatted[0] == '[') inner: {
                    const cb = std.mem.indexOfScalar(u8, formatted, ']') orelse formatted.len;
                    break :inner formatted[1..cb];
                } else inner: {
                    const lc = std.mem.lastIndexOfScalar(u8, formatted, ':') orelse formatted.len;
                    break :inner formatted[0..lc];
                };
                try list.append(sa, .{
                    .host = try sa.dupe(u8, host_only),
                    .port = addr.getPort(),
                });
            }
            break :blk list.items;
        };

        if (resolved_list.len == 0) {
            self.pool_mutex.lock();
            const has_existing = self.subchannels.items.len > 0;
            self.pool_mutex.unlock();
            if (has_existing) return;
            return error.DnsLookupEmpty;
        }

        // Build deduplicated target endpoints preserving original `tmpl.tls_server_name` and `tmpl.authority`!
        var desired_eps: std.ArrayList(ParsedEndpoint) = .empty;
        defer {
            for (desired_eps.items) |*ep| ep.deinit(self.allocator);
            desired_eps.deinit(self.allocator);
        }

        for (resolved_list) |rec| {
            const port = rec.port orelse tmpl.port;
            const origin = try std.fmt.allocPrint(
                self.allocator,
                "{s}://{s}:{d}",
                .{ if (tmpl.is_https) "https" else "http", rec.host, port },
            );
            var dup = false;
            for (desired_eps.items) |existing| {
                if (std.mem.eql(u8, existing.origin_key, origin)) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                self.allocator.free(origin);
                continue;
            }
            errdefer self.allocator.free(origin);

            const h_copy = try self.allocator.dupe(u8, rec.host);
            errdefer self.allocator.free(h_copy);
            const sni_copy = try self.allocator.dupe(u8, tmpl.tls_server_name);
            errdefer self.allocator.free(sni_copy);
            const auth_copy = try self.allocator.dupe(u8, tmpl.authority);
            errdefer self.allocator.free(auth_copy);
            const bp_copy = try self.allocator.dupe(u8, tmpl.base_path);
            errdefer self.allocator.free(bp_copy);

            try desired_eps.append(self.allocator, .{
                .is_https = tmpl.is_https,
                .host = h_copy,
                .port = port,
                .tls_server_name = sni_copy,
                .authority = auth_copy,
                .base_path = bp_copy,
                .origin_key = origin,
            });
        }

        var evicted: std.ArrayList(*Subchannel) = .empty;
        defer {
            for (evicted.items) |sc| sc.deinit(self.allocator);
            evicted.deinit(self.allocator);
        }

        self.pool_mutex.lock();
        if (!self.closed.load(.acquire)) {
            var next_scs: std.ArrayList(*Subchannel) = .empty;

            // Keep existing subchannels that are still in `desired_eps`, evict removed ones
            for (self.subchannels.items) |existing_sc| {
                var still_present = false;
                for (desired_eps.items) |dep| {
                    if (std.mem.eql(u8, existing_sc.endpoint.origin_key, dep.origin_key)) {
                        still_present = true;
                        break;
                    }
                }
                if (still_present) {
                    next_scs.append(self.allocator, existing_sc) catch {
                        evicted.append(self.allocator, existing_sc) catch existing_sc.deinit(self.allocator);
                    };
                } else {
                    evicted.append(self.allocator, existing_sc) catch existing_sc.deinit(self.allocator);
                }
            }

            // Add newly discovered endpoints
            var idx: usize = 0;
            while (idx < desired_eps.items.len) {
                const dep = desired_eps.items[idx];
                var already = false;
                for (next_scs.items) |sc| {
                    if (std.mem.eql(u8, sc.endpoint.origin_key, dep.origin_key)) {
                        already = true;
                        break;
                    }
                }
                if (!already) {
                    if (self.allocator.create(Subchannel)) |new_sc| {
                        new_sc.* = .{ .endpoint = dep };
                        if (next_scs.append(self.allocator, new_sc)) |_| {
                            _ = desired_eps.orderedRemove(idx);
                            continue;
                        } else |_| {
                            self.allocator.destroy(new_sc);
                        }
                    } else |_| {}
                }
                idx += 1;
            }

            self.subchannels.deinit(self.allocator);
            self.subchannels = next_scs;
        }
        self.pool_mutex.unlock();
    }

    fn maintenanceLoop(self: *StreamingRpcClient) void {
        const ka_ms = self.options.keepalive_interval_ms orelse std.math.maxInt(u64);
        const dns_ms = if (self.is_dns_target and self.options.dns_refresh_interval_ms > 0)
            self.options.dns_refresh_interval_ms
        else
            std.math.maxInt(u64);
        const tick_ms = @max(@as(u64, 15), @min(ka_ms, dns_ms));

        var last_ka = std.time.milliTimestamp();
        var last_dns = last_ka;

        while (!self.closed.load(.acquire)) {
            self.maint_mutex.lock();
            if (!self.closed.load(.acquire)) {
                self.maint_cond.timedWait(&self.maint_mutex, tick_ms * std.time.ns_per_ms) catch {};
            }
            self.maint_mutex.unlock();
            if (self.closed.load(.acquire)) break;

            const now = std.time.milliTimestamp();

            if (self.options.keepalive_interval_ms) |interval| {
                if (now - last_ka >= @as(i64, @intCast(interval))) {
                    last_ka = now;
                    self.runKeepalivePings();
                }
            }

            if (self.is_dns_target and self.options.dns_refresh_interval_ms > 0) {
                if (now - last_dns >= @as(i64, @intCast(self.options.dns_refresh_interval_ms))) {
                    last_dns = now;
                    self.performDnsRefresh() catch {};
                }
            }
        }
    }

    fn runKeepalivePings(self: *StreamingRpcClient) void {
        var snapshot: std.ArrayList(*h2.H2Connection) = .empty;
        defer {
            for (snapshot.items) |c| c.release();
            snapshot.deinit(self.allocator);
        }

        self.pool_mutex.lock();
        for (self.subchannels.items) |sc| {
            for (sc.connections.items) |c| {
                if (c.isHealthy()) {
                    c.retain();
                    snapshot.append(self.allocator, c) catch c.release();
                }
            }
        }
        self.pool_mutex.unlock();

        for (snapshot.items) |conn| {
            if (self.closed.load(.acquire)) break;
            const pid = self.ping_seq.fetchAdd(1, .monotonic);
            if (!conn.pingAndWaitAck(pid, self.options.keepalive_timeout_ms)) {
                conn.shutdownTransport();
            }
        }
    }

    fn cloneParsedEndpoint(allocator: std.mem.Allocator, src: ParsedEndpoint) !ParsedEndpoint {
        const h = try allocator.dupe(u8, src.host);
        errdefer allocator.free(h);
        const sni = try allocator.dupe(u8, src.tls_server_name);
        errdefer allocator.free(sni);
        const auth = try allocator.dupe(u8, src.authority);
        errdefer allocator.free(auth);
        const bp = try allocator.dupe(u8, src.base_path);
        errdefer allocator.free(bp);
        const ok = try allocator.dupe(u8, src.origin_key);
        return .{
            .is_https = src.is_https,
            .host = h,
            .port = src.port,
            .tls_server_name = sni,
            .authority = auth,
            .base_path = bp,
            .origin_key = ok,
        };
    }

    fn parseEndpointUrl(
        allocator: std.mem.Allocator,
        url: []const u8,
        tls_opts: ?TlsClientOptions,
    ) !ParsedEndpoint {
        if (std.mem.indexOfAny(u8, url, "?#") != null) return error.InvalidServiceUrl;

        const is_https = if (std.mem.startsWith(u8, url, "https://"))
            true
        else if (std.mem.startsWith(u8, url, "http://"))
            false
        else
            return error.UnsupportedScheme;

        const prefix_len: usize = if (is_https) "https://".len else "http://".len;
        const default_port: u16 = if (is_https) 443 else 80;

        const rest = url[prefix_len..];
        const slash_idx = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const authority_raw = rest[0..slash_idx];
        const raw_path = if (slash_idx < rest.len) rest[slash_idx..] else "/";
        if (authority_raw.len == 0) return error.InvalidHost;

        var host_slice: []const u8 = undefined;
        var port: u16 = default_port;

        if (authority_raw[0] == '[') {
            const cb = std.mem.indexOfScalar(u8, authority_raw, ']') orelse return error.InvalidHost;
            host_slice = authority_raw[1..cb];
            if (host_slice.len == 0) return error.InvalidHost;
            if (cb + 1 < authority_raw.len) {
                if (authority_raw[cb + 1] != ':') return error.InvalidHost;
                port = try std.fmt.parseInt(u16, authority_raw[cb + 2 ..], 10);
            }
        } else if (std.mem.lastIndexOfScalar(u8, authority_raw, ':')) |colon_idx| {
            host_slice = authority_raw[0..colon_idx];
            if (host_slice.len == 0) return error.InvalidHost;
            port = try std.fmt.parseInt(u16, authority_raw[colon_idx + 1 ..], 10);
        } else {
            host_slice = authority_raw;
        }

        const norm_bp: []u8 = blk: {
            const trimmed = std.mem.trimRight(u8, raw_path, "/");
            if (trimmed.len == 0) break :blk try allocator.dupe(u8, "/");
            break :blk try allocator.dupe(u8, trimmed);
        };
        errdefer allocator.free(norm_bp);

        const host_owned = try allocator.dupe(u8, host_slice);
        errdefer allocator.free(host_owned);

        const sni_src = if (tls_opts) |to| (to.server_name orelse host_slice) else host_slice;
        const sni_owned = try allocator.dupe(u8, sni_src);
        errdefer allocator.free(sni_owned);

        const auth_owned = try allocator.dupe(u8, authority_raw);
        errdefer allocator.free(auth_owned);

        const origin = try std.fmt.allocPrint(
            allocator,
            "{s}://{s}:{d}",
            .{ if (is_https) "https" else "http", host_slice, port },
        );

        return .{
            .is_https = is_https,
            .host = host_owned,
            .port = port,
            .tls_server_name = sni_owned,
            .authority = auth_owned,
            .base_path = norm_bp,
            .origin_key = origin,
        };
    }
};

fn isRetryableCode(codes: []const RpcErrorCode, target: RpcErrorCode) bool {
    for (codes) |c| {
        if (c == target) return true;
    }
    return false;
}

fn sleepInterruptible(total_ms: u64, cancel: *const CombinedCancel) bool {
    var remaining = total_ms;
    while (remaining > 0) {
        if (cancel.isCancelled()) return false;
        const step: u64 = @min(remaining, @as(u64, 15));
        std.Thread.sleep(step * std.time.ns_per_ms);
        remaining -= step;
    }
    return !cancel.isCancelled();
}
