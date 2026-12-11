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
pub const RequestStreamingMethod = skir_client.RequestStreamingMethod;
pub const ResponseStreamingMethod = skir_client.ResponseStreamingMethod;
pub const RpcError = skir_client.RpcError;
pub const RpcErrorCode = skir_client.RpcErrorCode;
pub const ServiceError = skir_client.ServiceError;
pub const ServingStatus = health.ServingStatus;
pub const TlsServerOptions = tls.TlsServerOptions;

const DEFAULT_STUDIO_APP_JS_URL = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

/// CORS configuration for `RpcServer` (enabled by default for Skir Studio and browser `WebStreamingRpcClient`).
pub const CorsConfig = struct {
    enabled: bool = true,
    allow_origin: []const u8 = "*",
    allow_methods: []const u8 = "GET, POST, OPTIONS",
    allow_headers: []const u8 = "*",
    expose_headers: []const u8 = "*",
};

/// Result returned by SkirRPC server method handlers.
///
/// - `.ok`: successful return value (`void` `{}` for streaming handlers using `ResponseStreamWriter`).
/// - `.rpc_error`: structured `RpcError` (with any of the 16 `RpcErrorCode`s, optional trailing `Headers`, and optional UTF-8 `detail` string).
/// - `.service_error`: legacy `ServiceError` (automatically mapped to the corresponding `RpcErrorCode`).
/// - `.unknown_error`: unexpected internal error message (mapped to `.internal` and masked unless `can_send_unknown_error_message` allows).
pub fn HandlerResult(comptime T: type) type {
    return union(enum) {
        ok: T,
        rpc_error: RpcError,
        service_error: ServiceError,
        unknown_error: []const u8,
    };
}

/// Wire protocol over which an incoming server call arrived.
pub const CallProtocol = enum {
    framed,
    simple,
};

/// Internal writer vtable shared by HTTP/2 streams and HTTP/1.1 chunked `application/skir` streams.
const RawFrameSink = struct {
    ctx: *anyopaque,
    flush_headers_fn: *const fn (ctx: *anyopaque) anyerror!void,
    write_frame_fn: *const fn (ctx: *anyopaque, frame_bytes: []const u8) anyerror!void,
};

/// Internal reader vtable shared by HTTP/2 streams and HTTP/1.1 request bodies.
const RawByteSource = struct {
    ctx: *anyopaque,
    read_chunk_fn: *const fn (
        ctx: *anyopaque,
        allocator: std.mem.Allocator,
        deadline_ms: ?i64,
        cancel_token: *const CancelToken,
    ) anyerror!h2.StreamReadOutcome,
};

/// Server-side per-call context passed to every method handler, `auth_extractor`,
/// and `ServerInterceptor`.
pub fn ServerCallContext(comptime AuthMeta: type) type {
    return struct {
        const Self = @This();

        /// Request-scoped arena allocator automatically released when the call finishes.
        allocator: std.mem.Allocator,
        /// Custom authentication / application metadata produced by `auth_extractor`.
        auth: AuthMeta,
        /// Type-erased method descriptor being invoked.
        method: AnyMethod,
        /// Shortcut for `method.name`.
        method_name: []const u8,
        /// Shortcut for `method.number`.
        method_number: i64,
        /// Incoming HTTP request headers (excluding reserved protocol headers).
        request_headers: Headers,
        /// Mutable initial response headers. Populate before writing the first response
        /// message (or call `flushResponseHeaders()` to flush them immediately).
        response_headers: Headers = .{},
        /// Mutable trailing response headers sent in the terminal `0x02` End-Of-Stream
        /// envelope when the call finishes (both on success and on `RpcError`).
        response_trailers: Headers = .{},
        /// Absolute deadline in Unix epoch milliseconds if `skir-timeout` was set, or `null`.
        deadline_ms: ?i64 = null,
        /// Cooperative cancellation token triggered on client `RST_STREAM(CANCEL)`,
        /// TCP disconnect, or deadline expiry.
        cancel_token: *CancelToken,
        /// True when `cancel_token` was triggered specifically by server deadline expiry.
        timed_out: *std.atomic.Value(bool),
        /// Remote peer address (`ip:port`).
        peer: []const u8 = "unknown",
        /// Target `:authority` or `Host` header.
        authority: []const u8 = "",
        /// Wire protocol over which this call arrived (`.framed` or `.simple`).
        protocol: CallProtocol = .framed,
        /// Verified peer TLS certificate subject (e.g. `"/CN=client-1"`) when mTLS is used, or `null`.
        tls_peer_subject: ?[]const u8 = null,

        _sink: ?RawFrameSink = null,

        /// Returns `true` if the call has been cancelled or its deadline has expired.
        pub fn isCancelled(self: *const Self) bool {
            if (self.cancel_token.isCancelled()) return true;
            if (self.deadline_ms) |dl| {
                if (std.time.milliTimestamp() >= dl) return true;
            }
            return false;
        }

        /// Returns the remaining milliseconds before `deadline_ms`, or `null` if unbounded.
        pub fn remainingTimeMs(self: *const Self) ?u64 {
            const dl = self.deadline_ms orelse return null;
            const rem = dl - std.time.milliTimestamp();
            return if (rem <= 0) 0 else @intCast(rem);
        }

        /// Explicitly flushes initial HTTP `200` response headers before the first response message.
        pub fn flushResponseHeaders(self: *Self) !void {
            if (self._sink) |sink| {
                try sink.flush_headers_fn(sink.ctx);
            }
        }
    };
}

/// Typed pull-based inbound message stream passed to request-streaming and bidi-streaming handlers.
pub fn RequestStreamReader(comptime Req: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        serializer: skir_client.Serializer(Req),
        keep_unrecognized_values: bool,
        max_nesting_depth: i32 = 128,
        decoder: framing.FrameDecoder,
        decoded_queue: std.ArrayList(framing.DecodedFrame) = .empty,
        queue_idx: usize = 0,
        source: RawByteSource,
        deadline_ms: ?i64,
        cancel_token: *const CancelToken,
        timed_out: *std.atomic.Value(bool),
        eof_reached: bool = false,
        stream_error: ?RpcError = null,

        fn deinit(self: *Self) void {
            while (self.queue_idx < self.decoded_queue.items.len) : (self.queue_idx += 1) {
                self.decoded_queue.items[self.queue_idx].deinit(self.allocator);
            }
            self.decoded_queue.deinit(self.allocator);
            self.decoder.deinit();
            if (self.stream_error) |*se| se.deinit(self.allocator);
        }

        /// Reads and deserializes the next inbound `Req` message, or returns `null` when
        /// the client cleanly half-closes (`END_STREAM`) its request stream.
        pub fn next(self: *Self) !?Req {
            while (true) {
                while (self.queue_idx < self.decoded_queue.items.len) {
                    var frame = self.decoded_queue.items[self.queue_idx];
                    self.queue_idx += 1;
                    switch (frame) {
                        .message => |payload| {
                            defer self.allocator.free(payload);
                            const val = self.serializer.deserialize(
                                self.allocator,
                                payload,
                                .{
                                    .keepUnrecognizedValues = self.keep_unrecognized_values,
                                    .maxNestingDepth = self.max_nesting_depth,
                                },
                            ) catch |err| {
                                const msg = try std.fmt.allocPrint(
                                    self.allocator,
                                    "Failed to decode Skir request message: {s}",
                                    .{@errorName(err)},
                                );
                                self.recordError(.{
                                    .code = .invalid_argument,
                                    .status_code = RpcErrorCode.invalid_argument.toHttpStatus(),
                                    .message = msg,
                                    ._owns_message = true,
                                });
                                return error.RpcStreamError;
                            };
                            return val;
                        },
                        .end_stream => |*env| {
                            env.deinit(self.allocator);
                        },
                    }
                }

                self.decoded_queue.clearRetainingCapacity();
                self.queue_idx = 0;

                if (self.eof_reached) return null;

                const outcome = try self.source.read_chunk_fn(
                    self.source.ctx,
                    self.allocator,
                    self.deadline_ms,
                    self.cancel_token,
                );
                switch (outcome) {
                    .data => |chunk| {
                        defer self.allocator.free(chunk);
                        if (try self.decoder.push(chunk, &self.decoded_queue)) |frame_err| {
                            self.recordError(frame_err);
                            return error.RpcStreamError;
                        }
                    },
                    .eof => {
                        self.eof_reached = true;
                        if (try self.decoder.finish()) |loss_err| {
                            self.recordError(loss_err);
                            return error.RpcStreamError;
                        }
                        return null;
                    },
                    .deadline_exceeded => {
                        self.timed_out.store(true, .release);
                        self.recordError(try RpcError.initOwned(self.allocator, .deadline_exceeded, "Deadline exceeded reading request stream"));
                        return error.RpcStreamError;
                    },
                    .cancelled, .reset => {
                        const code: RpcErrorCode = if (self.timed_out.load(.acquire)) .deadline_exceeded else .cancelled;
                        self.recordError(try RpcError.initOwned(self.allocator, code, "Client cancelled request stream"));
                        return error.RpcStreamError;
                    },
                    .connection_closed => {
                        self.recordError(try RpcError.initOwned(self.allocator, .unavailable, "Connection closed while reading request stream"));
                        return error.RpcStreamError;
                    },
                }
            }
        }

        fn recordError(self: *Self, err: RpcError) void {
            if (self.stream_error) |*prev| prev.deinit(self.allocator);
            self.stream_error = err;
        }

        fn takeError(self: *Self) ?RpcError {
            const e = self.stream_error;
            self.stream_error = null;
            return e;
        }
    };
}

/// Typed push-based outbound message writer passed to response-streaming and bidi-streaming handlers.
pub fn ResponseStreamWriter(comptime Resp: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        serializer: skir_client.Serializer(Resp),
        encode_opts: framing.FrameEncodeOptions,
        sink: RawFrameSink,
        cancel_token: *const CancelToken,
        deadline_ms: ?i64,
        timed_out: *std.atomic.Value(bool),
        closed: bool = false,
        stream_error: ?RpcError = null,

        fn deinit(self: *Self) void {
            if (self.stream_error) |*se| se.deinit(self.allocator);
        }

        /// Flushes initial HTTP `200` response headers immediately without waiting for the first message.
        pub fn flushHeaders(self: *Self) !void {
            try self.sink.flush_headers_fn(self.sink.ctx);
        }

        /// Serializes, frames (and optionally compresses) `message`, and writes it to the stream.
        pub fn write(self: *Self, message: Resp) !void {
            if (self.closed) return error.StreamAlreadyClosed;
            if (self.deadline_ms) |dl| {
                if (std.time.milliTimestamp() >= dl) {
                    self.timed_out.store(true, .release);
                    self.recordError(try RpcError.initOwned(self.allocator, .deadline_exceeded, "Deadline exceeded writing response stream"));
                    return error.RpcStreamError;
                }
            }
            if (self.cancel_token.isCancelled()) {
                const code: RpcErrorCode = if (self.timed_out.load(.acquire)) .deadline_exceeded else .cancelled;
                self.recordError(try RpcError.initOwned(self.allocator, code, "Stream cancelled"));
                return error.RpcStreamError;
            }

            const raw_json = try self.serializer.serialize(self.allocator, message, .{ .format = .binary });
            defer self.allocator.free(raw_json);

            const encoded = try framing.encodeEnvelopeFrame(self.allocator, raw_json, self.encode_opts);
            switch (encoded) {
                .rpc_err => |re| {
                    self.recordError(re);
                    return error.RpcStreamError;
                },
                .ok => |frame_bytes| {
                    defer self.allocator.free(frame_bytes);
                    self.sink.write_frame_fn(self.sink.ctx, frame_bytes) catch |err| {
                        if (err == error.DeadlineExceeded or self.timed_out.load(.acquire)) {
                            self.timed_out.store(true, .release);
                            self.recordError(try RpcError.initOwned(self.allocator, .deadline_exceeded, "Deadline exceeded writing response stream"));
                            return error.RpcStreamError;
                        }
                        if (err == error.Cancelled or err == error.StreamReset or self.cancel_token.isCancelled()) {
                            self.recordError(try RpcError.initOwned(self.allocator, .cancelled, "Client cancelled response stream"));
                            return error.RpcStreamError;
                        }
                        return err;
                    };
                },
            }
        }

        /// Marks the writer closed (idempotent). The terminal `0x02` End-Of-Stream envelope
        /// is sent automatically when the handler returns.
        pub fn close(self: *Self) void {
            self.closed = true;
        }

        fn recordError(self: *Self, err: RpcError) void {
            if (self.stream_error) |*prev| prev.deinit(self.allocator);
            self.stream_error = err;
        }

        fn takeError(self: *Self) ?RpcError {
            const e = self.stream_error;
            self.stream_error = null;
            return e;
        }
    };
}

/// Adapts a push-based streaming callback (`writer.write(msg)`) into a handler function
/// compatible with `RpcServer.addMethod` for response-streaming or bidi-streaming methods,
/// guaranteeing `writer.close()` is invoked on completion and propagating any errors cleanly.
///
/// The wrapped `callback` takes `(input, writer, ctx)` and may return either `!void` or
/// `!HandlerResult(void)`.
pub fn usingStreamWriter(
    comptime AuthMeta: type,
    comptime Input: type,
    comptime Resp: type,
    comptime callback: anytype,
) *const fn (Input, *ResponseStreamWriter(Resp), *ServerCallContext(AuthMeta)) anyerror!HandlerResult(void) {
    return struct {
        fn wrapped(
            input: Input,
            writer: *ResponseStreamWriter(Resp),
            ctx: *ServerCallContext(AuthMeta),
        ) anyerror!HandlerResult(void) {
            defer writer.close();
            const Ret = @typeInfo(@TypeOf(callback)).@"fn".return_type.?;
            const payload_type = switch (@typeInfo(Ret)) {
                .error_union => |eu| eu.payload,
                else => Ret,
            };
            if (payload_type == void) {
                try @call(.auto, callback, .{ input, writer, ctx });
                return .{ .ok = {} };
            } else {
                return try @call(.auto, callback, .{ input, writer, ctx });
            }
        }
    }.wrapped;
}

/// Result of `AuthExtractor.extract_fn`.
pub fn AuthResult(comptime AuthMeta: type) type {
    return union(enum) {
        ok: AuthMeta,
        rpc_error: RpcError,
    };
}

/// Extracts typed `AuthMeta` from incoming request headers before invoking method handlers.
pub fn AuthExtractor(comptime AuthMeta: type) type {
    return struct {
        ctx: ?*anyopaque = null,
        extract_fn: *const fn (
            ctx: ?*anyopaque,
            allocator: std.mem.Allocator,
            headers: *const Headers,
            call_ctx: *const ServerCallContext(AuthMeta),
        ) anyerror!AuthResult(AuthMeta),
    };
}

/// Downstream continuation passed to a `ServerInterceptor`.
pub fn ServerNext(comptime AuthMeta: type) type {
    return struct {
        ctx: *anyopaque,
        call_fn: *const fn (next_ctx: *anyopaque, call_ctx: *ServerCallContext(AuthMeta)) anyerror!?RpcError,

        pub fn invoke(self: @This(), call_ctx: *ServerCallContext(AuthMeta)) anyerror!?RpcError {
            return self.call_fn(self.ctx, call_ctx);
        }
    };
}

/// Unified server-side interceptor wrapping unary, response-streaming,
/// request-streaming, and bidirectional-streaming RPCs.
pub fn ServerInterceptor(comptime AuthMeta: type) type {
    return struct {
        ctx: ?*anyopaque = null,
        intercept_fn: *const fn (
            interceptor_ctx: ?*anyopaque,
            call_ctx: *ServerCallContext(AuthMeta),
            next: ServerNext(AuthMeta),
        ) anyerror!?RpcError,
    };
}

/// Diagnostic error context passed to `RpcServer`'s `error_logger` and
/// `can_send_unknown_error_message_fn`.
pub fn ServerErrorInfo(comptime AuthMeta: type) type {
    return struct {
        method: AnyMethod,
        error_message: []const u8,
        context: *const ServerCallContext(AuthMeta),
        rpc_error: ?RpcError = null,
    };
}

/// Configuration options for `RpcServer(AuthMeta)`.
pub fn RpcServerOptions(comptime AuthMeta: type) type {
    return struct {
        /// Host / interface IP to bind (e.g. `"127.0.0.1"` or `"0.0.0.0"`). Defaults to `"127.0.0.1"`.
        host: []const u8 = "127.0.0.1",
        /// TCP port to bind (`0` selects an ephemeral OS port; read via `server.boundPort()`).
        port: u16 = 0,
        /// URL path prefix where RPC endpoints are mounted (e.g. `"/myapi"` or `"/"`). Defaults to `"/"`.
        base_path: []const u8 = "/",
        /// Optional TLS / mutual-TLS configuration. When `null`, runs cleartext `h2c` + HTTP/1.1 on the same port.
        tls: ?TlsServerOptions = null,
        /// Extracts typed `AuthMeta` from incoming request headers before invoking handlers.
        auth_extractor: ?AuthExtractor(AuthMeta) = null,
        /// Default `AuthMeta` value used when `auth_extractor` is `null` (defaults to `{}` when `AuthMeta == void`).
        default_auth: ?AuthMeta = if (AuthMeta == void) {} else null,
        /// Server-side interceptors executed in registration order around every RPC.
        interceptors: []const ServerInterceptor(AuthMeta) = &.{},

        /// Whether to keep unrecognized schema fields and enum variants when deserializing requests.
        ///
        /// **WARNING:** Only enable this for data from trusted sources. Malicious
        /// actors could inject fields with IDs not yet defined in your schema. If
        /// you preserve this data and later define those IDs in a future schema
        /// version, the injected data could be deserialized as valid fields,
        /// leading to security vulnerabilities or data corruption.
        ///
        /// Defaults to `false`.
        keep_unrecognized_values: bool = false,

        /// Maximum allowed container nesting depth when deserializing incoming
        /// request payloads (both Skir binary and JSON).
        ///
        /// Setting a non-negative limit protects the server from denial-of-service
        /// attacks (such as stack overflow) caused by maliciously crafted, deeply
        /// nested payloads. Requests exceeding this limit are rejected with
        /// `invalid_argument` (framed) or HTTP 400 (HTTP/1.1 unary) before
        /// recursive parsing occurs.
        ///
        /// Negative values disable the check. Defaults to `128`.
        max_nesting_depth: i32 = 128,

        /// Whether unexpected (non-`RpcError`, non-`ServiceError`) error messages may be
        /// exposed to clients. Defaults to `false` (masks as `"internal server error"`).
        can_send_unknown_error_message: bool = false,
        /// Optional per-call predicate overriding `can_send_unknown_error_message`.
        can_send_unknown_error_message_fn: ?*const fn (*const ServerErrorInfo(AuthMeta)) bool = null,
        /// Callback invoked whenever an unexpected error occurs during method execution.
        error_logger: ?*const fn (*const ServerErrorInfo(AuthMeta)) void = null,

        /// Maximum inbound uncompressed message size in bytes. Defaults to 4 MiB.
        max_receive_message_bytes: usize = framing.DEFAULT_MAX_MESSAGE_BYTES,
        /// Maximum outbound uncompressed message size in bytes. Defaults to 4 MiB.
        max_send_message_bytes: usize = framing.DEFAULT_MAX_MESSAGE_BYTES,
        /// Preferred server response compression when accepted by the client (`"gzip"`, `"deflate"`, `"identity"`, or `null` for auto-negotiation).
        response_compression: ?[]const u8 = null,
        /// Minimum payload size in bytes before compressing an outbound frame. Defaults to `256`.
        min_compression_bytes: usize = framing.DEFAULT_MIN_COMPRESSION_BYTES,
        /// Additional custom `CompressionCodec`s to register alongside built-in `gzip` and `deflate`.
        compression_codecs: []const CompressionCodec = &.{},
        /// HTTP/2 `SETTINGS_MAX_CONCURRENT_STREAMS` per connection. Defaults to `256`.
        max_concurrent_streams: u32 = 256,
        /// Maximum client `RST_STREAM` frames allowed within a 10-second window on an HTTP/2
        /// connection before sending `GOAWAY(ENHANCE_YOUR_CALM)` and closing. `0` defaults to
        /// `max(max_concurrent_streams * 2, 100)`.
        max_rapid_resets: u32 = 0,
        /// Maximum time in milliseconds to read an HTTP/1.1 request head or HTTP/2 connection
        /// preface before closing the connection. Defaults to `30_000`.
        header_read_timeout_ms: u64 = 30_000,
        /// Maximum time in milliseconds an idle connection (0 active streams) may stay open
        /// without inbound data before closing cleanly. Defaults to `60_000`.
        idle_timeout_ms: u64 = 60_000,
        /// Enables built-in Health Check (`skir.health.Check`, `skir.health.Watch`, `GET /healthz`). Defaults to `true`.
        enable_health_service: bool = true,
        /// CORS configuration (enabled by default).
        cors: CorsConfig = .{},
        /// URL for the Skir Studio standalone JS bundle served at `?studio`.
        ///
        /// Only used when `expose_schema` is `true` (the default).
        studio_app_js_url: []const u8 = DEFAULT_STUDIO_APP_JS_URL,
        /// Whether to expose the service's method signatures and schema via the
        /// `?list` reflection endpoint and the `?studio` (or empty query) Skir
        /// Studio web UI.
        ///
        /// Set to `false` in production if you do not want clients to inspect your
        /// service's schema or access Skir Studio. When `false`, requests to
        /// `?list`, `?studio`, or an empty query return HTTP 404 (`"not found"`).
        ///
        /// Defaults to `true`.
        expose_schema: bool = true,
    };
}

/// Standalone single-port HTTP/2 + HTTP/1.1 SkirRPC server.
///
/// `RpcServer` is an unconditional wire superset of `skir_client.Service`:
/// - Supports TLS/mTLS with ALPN (`"h2"`, `"http/1.1"`) and cleartext `h2c` prior
///   knowledge (`"PRI "`) + HTTP/1.1 on a **single TCP port**.
/// - Supports all 4 RPC modes (unary, response-streaming, request-streaming,
///   and full-duplex bidirectional streaming) via a single unified `addMethod`.
/// - Preserves 100% compatibility with `SimpleRpcClient`, `ServiceClient`, and
///   browser `WebStreamingRpcClient` on the same port.
/// - Includes built-in Health Checking (`skir.health.Check` `-1`, `skir.health.Watch` `-2`,
///   and HTTP `GET /healthz`), `?list` reflection, `?studio` Skir Studio UI,
///   per-message compression (`gzip`, `deflate`, custom codecs), deadlines,
///   cooperative cancellation, interceptors, and graceful `GOAWAY` draining.
pub fn RpcServer(comptime AuthMeta: type) type {
    return struct {
        const Self = @This();
        pub const CallContext = ServerCallContext(AuthMeta);
        pub const Options = RpcServerOptions(AuthMeta);
        pub const Interceptor = ServerInterceptor(AuthMeta);
        pub const ErrorInfo = ServerErrorInfo(AuthMeta);

        const FramedExecutionParams = struct {
            source: RawByteSource,
            sink: RawFrameSink,
            inbound_codec: CompressionCodec,
            outbound_codec: CompressionCodec,
        };

        const SimpleExecutionResult = union(enum) {
            ok_json: []u8,
            rpc_err: RpcError,
        };

        const RegisteredMethod = struct {
            method: AnyMethod,
            name_owned: []u8,
            doc_owned: []u8,
            req_td_json: []u8,
            resp_td_json: []u8,
            is_builtin: bool,
            handler_ctx: *anyopaque,
            invoke_framed_fn: *const fn (
                server: *Self,
                handler_ctx: *anyopaque,
                call_ctx: *CallContext,
                params: FramedExecutionParams,
            ) anyerror!?RpcError,
            invoke_simple_fn: ?*const fn (
                server: *Self,
                handler_ctx: *anyopaque,
                call_ctx: *CallContext,
                request_json: []const u8,
                readable_response: bool,
            ) anyerror!SimpleExecutionResult,
            destroy_ctx_fn: *const fn (allocator: std.mem.Allocator, handler_ctx: *anyopaque) void,
        };

        allocator: std.mem.Allocator,
        host: []u8,
        configured_port: u16,
        base_path: []u8,
        studio_app_js_url: []u8,
        response_compression: ?[]u8,
        options: Options,
        tls_ctx: ?tls.TlsServerContext = null,
        compression_registry: compression.CompressionRegistry,
        health_registry: health.HealthRegistry,
        interceptors: std.ArrayList(Interceptor) = .empty,
        methods_by_num: std.AutoHashMap(i64, RegisteredMethod),

        listener: ?std.net.Server = null,
        actual_port: std.atomic.Value(u16) = std.atomic.Value(u16).init(0),
        accept_thread: ?std.Thread = null,
        shutting_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        conn_mutex: std.Thread.Mutex = .{},
        drain_cond: std.Thread.Condition = .{},
        in_flight_calls: usize = 0,
        active_workers: usize = 0,
        active_h2_conns: std.ArrayList(*h2.H2Connection) = .empty,
        active_h1_streams: std.ArrayList(*tls.TransportStream) = .empty,

        /// Creates a heap-allocated `RpcServer(AuthMeta)` instance.
        /// Release with `server.deinit()`.
        pub fn init(allocator: std.mem.Allocator, options: Options) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);

            const host_copy = try allocator.dupe(u8, options.host);
            errdefer allocator.free(host_copy);
            const norm_base = try normalizeBasePath(allocator, options.base_path);
            errdefer allocator.free(norm_base);
            const studio_copy = try allocator.dupe(u8, options.studio_app_js_url);
            errdefer allocator.free(studio_copy);
            const resp_comp_copy: ?[]u8 = if (options.response_compression) |rc| try allocator.dupe(u8, rc) else null;
            errdefer if (resp_comp_copy) |rc| allocator.free(rc);

            var tls_server_ctx: ?tls.TlsServerContext = null;
            if (options.tls) |tls_opts| {
                tls_server_ctx = try tls.TlsServerContext.init(tls_opts);
            }
            errdefer if (tls_server_ctx) |*tc| tc.deinit();

            var comp_reg = try compression.CompressionRegistry.init(allocator, options.compression_codecs);
            errdefer comp_reg.deinit();

            var health_reg = try health.HealthRegistry.init(allocator);
            errdefer health_reg.deinit();

            var ints: std.ArrayList(Interceptor) = .empty;
            errdefer ints.deinit(allocator);
            try ints.appendSlice(allocator, options.interceptors);

            self.* = .{
                .allocator = allocator,
                .host = host_copy,
                .configured_port = options.port,
                .base_path = norm_base,
                .studio_app_js_url = studio_copy,
                .response_compression = resp_comp_copy,
                .options = options,
                .tls_ctx = tls_server_ctx,
                .compression_registry = comp_reg,
                .health_registry = health_reg,
                .interceptors = ints,
                .methods_by_num = std.AutoHashMap(i64, RegisteredMethod).init(allocator),
            };
            errdefer self.methods_by_num.deinit();

            if (options.enable_health_service) {
                try self.registerBuiltinHealthMethods();
            }

            return self;
        }

        /// Shuts down the server (if still running) and frees all owned memory.
        pub fn deinit(self: *Self) void {
            self.shutdown(100);

            var it = self.methods_by_num.valueIterator();
            while (it.next()) |m| {
                m.destroy_ctx_fn(self.allocator, m.handler_ctx);
                self.allocator.free(m.name_owned);
                self.allocator.free(m.doc_owned);
                self.allocator.free(m.req_td_json);
                self.allocator.free(m.resp_td_json);
            }
            self.methods_by_num.deinit();
            self.interceptors.deinit(self.allocator);
            self.active_h2_conns.deinit(self.allocator);
            self.active_h1_streams.deinit(self.allocator);
            self.health_registry.deinit();
            self.compression_registry.deinit();
            if (self.tls_ctx) |*tc| tc.deinit();
            if (self.response_compression) |rc| self.allocator.free(rc);
            self.allocator.free(self.studio_app_js_url);
            self.allocator.free(self.base_path);
            self.allocator.free(self.host);
            self.allocator.destroy(self);
        }

        /// Appends a `ServerInterceptor` to the server's interceptor chain.
        pub fn use(self: *Self, interceptor: Interceptor) !*Self {
            try self.interceptors.append(self.allocator, interceptor);
            return self;
        }

        /// Updates the serving health status reported by `skir.health.Check`,
        /// `skir.health.Watch`, and HTTP `GET /healthz`.
        pub fn setHealthStatus(self: *Self, service: []const u8, status: ServingStatus) !*Self {
            try self.health_registry.setStatus(service, status);
            return self;
        }

        /// Returns the bound TCP port (useful when configured with `port = 0`).
        pub fn boundPort(self: *const Self) u16 {
            return self.actual_port.load(.acquire);
        }

        /// Formats the full base URL of this server (e.g. `"http://127.0.0.1:8787/myapi"`),
        /// suitable for passing directly to `StreamingRpcClient.init` or `SimpleRpcClient.init`.
        pub fn boundUrl(self: *const Self, allocator: std.mem.Allocator) ![]u8 {
            const scheme = if (self.tls_ctx != null) "https" else "http";
            const connect_host = if (std.mem.eql(u8, self.host, "0.0.0.0"))
                "127.0.0.1"
            else if (std.mem.eql(u8, self.host, "::"))
                "[::1]"
            else if (std.mem.indexOfScalar(u8, self.host, ':') != null and self.host[0] != '[')
                return std.fmt.allocPrint(
                    allocator,
                    "{s}://[{s}]:{d}{s}",
                    .{ scheme, self.host, self.boundPort(), if (std.mem.eql(u8, self.base_path, "/")) "" else self.base_path },
                )
            else
                self.host;

            const path_part = if (std.mem.eql(u8, self.base_path, "/")) "" else self.base_path;
            return std.fmt.allocPrint(allocator, "{s}://{s}:{d}{s}", .{
                scheme,
                connect_host,
                self.boundPort(),
                path_part,
            });
        }

        /// Computes the expected handler function pointer type for method descriptor `M`.
        pub fn HandlerFn(comptime M: type) type {
            const flags = skir_client.methodStreamingFlags(M);
            if (!flags.request_stream and !flags.response_stream) {
                return *const fn (M.Req, *CallContext) anyerror!HandlerResult(M.Resp);
            } else if (!flags.request_stream and flags.response_stream) {
                return *const fn (M.Req, *ResponseStreamWriter(M.Resp), *CallContext) anyerror!HandlerResult(void);
            } else if (flags.request_stream and !flags.response_stream) {
                return *const fn (*RequestStreamReader(M.Req), *CallContext) anyerror!HandlerResult(M.Resp);
            } else {
                return *const fn (*RequestStreamReader(M.Req), *ResponseStreamWriter(M.Resp), *CallContext) anyerror!HandlerResult(void);
            }
        }

        /// Registers a handler for any SkirRPC method descriptor (`Method`,
        /// `ResponseStreamingMethod`, `RequestStreamingMethod`, or `BidiStreamingMethod`),
        /// dispatching automatically on its comptime streaming cardinality flags:
        /// - Unary: `fn (req: Req, ctx: *CallContext) anyerror!HandlerResult(Resp)`
        /// - Response-streaming: `fn (req: Req, writer: *ResponseStreamWriter(Resp), ctx: *CallContext) anyerror!HandlerResult(void)`
        /// - Request-streaming: `fn (reader: *RequestStreamReader(Req), ctx: *CallContext) anyerror!HandlerResult(Resp)`
        /// - Bidi-streaming: `fn (reader: *RequestStreamReader(Req), writer: *ResponseStreamWriter(Resp), ctx: *CallContext) anyerror!HandlerResult(void)`
        pub fn addMethod(
            self: *Self,
            method: anytype,
            handler_fn: HandlerFn(@TypeOf(method)),
        ) !*Self {
            const M = @TypeOf(method);
            const flags = comptime skir_client.methodStreamingFlags(M);
            if (!flags.request_stream and !flags.response_stream) {
                return self.registerUnaryInternal(method, false, handler_fn);
            } else if (!flags.request_stream and flags.response_stream) {
                return self.registerResponseStreamingInternal(method, false, handler_fn);
            } else if (flags.request_stream and !flags.response_stream) {
                return self.registerRequestStreamingInternal(method, handler_fn);
            } else {
                return self.registerBidiStreamingInternal(method, handler_fn);
            }
        }

        fn registerRequestStreamingInternal(
            self: *Self,
            method: anytype,
            handler_fn: *const fn (*RequestStreamReader(@TypeOf(method).Req), *CallContext) anyerror!HandlerResult(@TypeOf(method).Resp),
        ) !*Self {
            const M = @TypeOf(method);
            const Req = M.Req;
            const Resp = M.Resp;
            if (self.methods_by_num.contains(method.number)) return error.DuplicateMethodNumber;

            const Bound = struct {
                req_ser: skir_client.Serializer(Req),
                resp_ser: skir_client.Serializer(Resp),
                fn_ptr: *const fn (*RequestStreamReader(Req), *CallContext) anyerror!HandlerResult(Resp),
            };
            const bound = try self.allocator.create(Bound);
            errdefer self.allocator.destroy(bound);
            bound.* = .{
                .req_ser = method.request_serializer,
                .resp_ser = method.response_serializer,
                .fn_ptr = handler_fn,
            };

            try self.insertRegisteredMethod(
                AnyMethod.from(method),
                method.request_serializer.typeDescriptor(),
                method.response_serializer.typeDescriptor(),
                false,
                @ptrCast(bound),
                struct {
                    fn invokeFramed(
                        srv: *Self,
                        raw_ctx: *anyopaque,
                        call_ctx: *CallContext,
                        params: FramedExecutionParams,
                    ) anyerror!?RpcError {
                        const b: *const Bound = @ptrCast(@alignCast(raw_ctx));
                        var reader = RequestStreamReader(Req){
                            .allocator = call_ctx.allocator,
                            .serializer = b.req_ser,
                            .keep_unrecognized_values = srv.options.keep_unrecognized_values,
                            .max_nesting_depth = srv.options.max_nesting_depth,
                            .decoder = framing.FrameDecoder.init(
                                call_ctx.allocator,
                                srv.options.max_receive_message_bytes,
                                params.inbound_codec,
                            ),
                            .source = params.source,
                            .deadline_ms = call_ctx.deadline_ms,
                            .cancel_token = call_ctx.cancel_token,
                            .timed_out = call_ctx.timed_out,
                        };
                        defer reader.deinit();

                        const res = b.fn_ptr(&reader, call_ctx) catch |err| {
                            if (reader.takeError()) |re| return re;
                            return try srv.normalizeUnexpectedZigError(err, call_ctx);
                        };
                        if (reader.takeError()) |re| return re;

                        switch (res) {
                            .ok => |resp_val| {
                                var writer = srv.makeStreamWriter(Resp, b.resp_ser, call_ctx, params);
                                defer writer.deinit();
                                writer.write(resp_val) catch |err| {
                                    if (writer.takeError()) |we| return we;
                                    return try srv.normalizeUnexpectedZigError(err, call_ctx);
                                };
                                return null;
                            },
                            .rpc_error => |re| return try re.clone(call_ctx.allocator),
                            .service_error => |se| return try serviceErrorToOwnedRpcError(call_ctx.allocator, se),
                            .unknown_error => |msg| return try srv.normalizeUnknownMessage(msg, call_ctx),
                        }
                    }
                }.invokeFramed,
                null,
                struct {
                    fn destroy(a: std.mem.Allocator, p: *anyopaque) void {
                        const b: *Bound = @ptrCast(@alignCast(p));
                        a.destroy(b);
                    }
                }.destroy,
            );
            return self;
        }

        fn registerBidiStreamingInternal(
            self: *Self,
            method: anytype,
            handler_fn: *const fn (*RequestStreamReader(@TypeOf(method).Req), *ResponseStreamWriter(@TypeOf(method).Resp), *CallContext) anyerror!HandlerResult(void),
        ) !*Self {
            const M = @TypeOf(method);
            const Req = M.Req;
            const Resp = M.Resp;
            if (self.methods_by_num.contains(method.number)) return error.DuplicateMethodNumber;

            const Bound = struct {
                req_ser: skir_client.Serializer(Req),
                resp_ser: skir_client.Serializer(Resp),
                fn_ptr: *const fn (*RequestStreamReader(Req), *ResponseStreamWriter(Resp), *CallContext) anyerror!HandlerResult(void),
            };
            const bound = try self.allocator.create(Bound);
            errdefer self.allocator.destroy(bound);
            bound.* = .{
                .req_ser = method.request_serializer,
                .resp_ser = method.response_serializer,
                .fn_ptr = handler_fn,
            };

            try self.insertRegisteredMethod(
                AnyMethod.from(method),
                method.request_serializer.typeDescriptor(),
                method.response_serializer.typeDescriptor(),
                false,
                @ptrCast(bound),
                struct {
                    fn invokeFramed(
                        srv: *Self,
                        raw_ctx: *anyopaque,
                        call_ctx: *CallContext,
                        params: FramedExecutionParams,
                    ) anyerror!?RpcError {
                        const b: *const Bound = @ptrCast(@alignCast(raw_ctx));
                        var reader = RequestStreamReader(Req){
                            .allocator = call_ctx.allocator,
                            .serializer = b.req_ser,
                            .keep_unrecognized_values = srv.options.keep_unrecognized_values,
                            .max_nesting_depth = srv.options.max_nesting_depth,
                            .decoder = framing.FrameDecoder.init(
                                call_ctx.allocator,
                                srv.options.max_receive_message_bytes,
                                params.inbound_codec,
                            ),
                            .source = params.source,
                            .deadline_ms = call_ctx.deadline_ms,
                            .cancel_token = call_ctx.cancel_token,
                            .timed_out = call_ctx.timed_out,
                        };
                        defer reader.deinit();

                        var writer = srv.makeStreamWriter(Resp, b.resp_ser, call_ctx, params);
                        defer writer.deinit();

                        const res = b.fn_ptr(&reader, &writer, call_ctx) catch |err| {
                            if (writer.takeError()) |we| return we;
                            if (reader.takeError()) |re| return re;
                            return try srv.normalizeUnexpectedZigError(err, call_ctx);
                        };
                        if (writer.takeError()) |we| return we;
                        if (reader.takeError()) |re| return re;

                        switch (res) {
                            .ok => return null,
                            .rpc_error => |re| return try re.clone(call_ctx.allocator),
                            .service_error => |se| return try serviceErrorToOwnedRpcError(call_ctx.allocator, se),
                            .unknown_error => |msg| return try srv.normalizeUnknownMessage(msg, call_ctx),
                        }
                    }
                }.invokeFramed,
                null,
                struct {
                    fn destroy(a: std.mem.Allocator, p: *anyopaque) void {
                        const b: *Bound = @ptrCast(@alignCast(p));
                        a.destroy(b);
                    }
                }.destroy,
            );
            return self;
        }

        fn registerUnaryInternal(
            self: *Self,
            method: anytype,
            is_builtin: bool,
            handler_fn: *const fn (@TypeOf(method).Req, *CallContext) anyerror!HandlerResult(@TypeOf(method).Resp),
        ) !*Self {
            const M = @TypeOf(method);
            const Req = M.Req;
            const Resp = M.Resp;
            if (self.methods_by_num.contains(method.number)) return error.DuplicateMethodNumber;

            const Bound = struct {
                req_ser: skir_client.Serializer(Req),
                resp_ser: skir_client.Serializer(Resp),
                fn_ptr: *const fn (Req, *CallContext) anyerror!HandlerResult(Resp),
            };
            const bound = try self.allocator.create(Bound);
            errdefer self.allocator.destroy(bound);
            bound.* = .{
                .req_ser = method.request_serializer,
                .resp_ser = method.response_serializer,
                .fn_ptr = handler_fn,
            };

            try self.insertRegisteredMethod(
                AnyMethod.from(method),
                method.request_serializer.typeDescriptor(),
                method.response_serializer.typeDescriptor(),
                is_builtin,
                @ptrCast(bound),
                struct {
                    fn invokeFramed(
                        srv: *Self,
                        raw_ctx: *anyopaque,
                        call_ctx: *CallContext,
                        params: FramedExecutionParams,
                    ) anyerror!?RpcError {
                        const b: *const Bound = @ptrCast(@alignCast(raw_ctx));
                        var reader = RequestStreamReader(Req){
                            .allocator = call_ctx.allocator,
                            .serializer = b.req_ser,
                            .keep_unrecognized_values = srv.options.keep_unrecognized_values,
                            .max_nesting_depth = srv.options.max_nesting_depth,
                            .decoder = framing.FrameDecoder.init(
                                call_ctx.allocator,
                                srv.options.max_receive_message_bytes,
                                params.inbound_codec,
                            ),
                            .source = params.source,
                            .deadline_ms = call_ctx.deadline_ms,
                            .cancel_token = call_ctx.cancel_token,
                            .timed_out = call_ctx.timed_out,
                        };
                        defer reader.deinit();

                        const first_req = reader.next() catch |err| {
                            if (reader.takeError()) |re| return re;
                            return try srv.normalizeUnexpectedZigError(err, call_ctx);
                        };
                        const req_val = first_req orelse {
                            return try RpcError.initOwned(call_ctx.allocator, .invalid_argument, "Missing request message for unary RPC");
                        };
                        const extra = reader.next() catch |err| {
                            if (reader.takeError()) |re| return re;
                            return try srv.normalizeUnexpectedZigError(err, call_ctx);
                        };
                        if (extra != null) {
                            return try RpcError.initOwned(call_ctx.allocator, .invalid_argument, "Received multiple request messages for unary RPC");
                        }

                        const res = b.fn_ptr(req_val, call_ctx) catch |err| {
                            return try srv.normalizeUnexpectedZigError(err, call_ctx);
                        };
                        switch (res) {
                            .ok => |resp_val| {
                                var writer = srv.makeStreamWriter(Resp, b.resp_ser, call_ctx, params);
                                defer writer.deinit();
                                writer.write(resp_val) catch |err| {
                                    if (writer.takeError()) |we| return we;
                                    return try srv.normalizeUnexpectedZigError(err, call_ctx);
                                };
                                return null;
                            },
                            .rpc_error => |re| return try re.clone(call_ctx.allocator),
                            .service_error => |se| return try serviceErrorToOwnedRpcError(call_ctx.allocator, se),
                            .unknown_error => |msg| return try srv.normalizeUnknownMessage(msg, call_ctx),
                        }
                    }
                }.invokeFramed,
                struct {
                    fn invokeSimple(
                        srv: *Self,
                        raw_ctx: *anyopaque,
                        call_ctx: *CallContext,
                        request_json: []const u8,
                        readable_response: bool,
                    ) anyerror!SimpleExecutionResult {
                        const b: *const Bound = @ptrCast(@alignCast(raw_ctx));
                        const req_val = b.req_ser.deserialize(
                            call_ctx.allocator,
                            request_json,
                            .{
                                .keepUnrecognizedValues = srv.options.keep_unrecognized_values,
                                .maxNestingDepth = srv.options.max_nesting_depth,
                            },
                        ) catch |err| {
                            const msg = try std.fmt.allocPrint(call_ctx.allocator, "bad request: can't parse JSON: {s}", .{@errorName(err)});
                            return .{ .rpc_err = .{
                                .code = .invalid_argument,
                                .status_code = 400,
                                .message = msg,
                                ._owns_message = true,
                            } };
                        };

                        const res = b.fn_ptr(req_val, call_ctx) catch |err| {
                            return .{ .rpc_err = try srv.normalizeUnexpectedZigError(err, call_ctx) };
                        };
                        switch (res) {
                            .ok => |resp_val| {
                                const fmt: skir_client.SerializeFormat = if (readable_response) .readableJson else .denseJson;
                                const out_json = try b.resp_ser.serialize(call_ctx.allocator, resp_val, .{ .format = fmt });
                                return .{ .ok_json = out_json };
                            },
                            .rpc_error => |re| return .{ .rpc_err = try re.clone(call_ctx.allocator) },
                            .service_error => |se| return .{ .rpc_err = try serviceErrorToOwnedRpcError(call_ctx.allocator, se) },
                            .unknown_error => |msg| return .{ .rpc_err = try srv.normalizeUnknownMessage(msg, call_ctx) },
                        }
                    }
                }.invokeSimple,
                struct {
                    fn destroy(a: std.mem.Allocator, p: *anyopaque) void {
                        const b: *Bound = @ptrCast(@alignCast(p));
                        a.destroy(b);
                    }
                }.destroy,
            );
            return self;
        }

        fn registerResponseStreamingInternal(
            self: *Self,
            method: anytype,
            is_builtin: bool,
            handler_fn: *const fn (@TypeOf(method).Req, *ResponseStreamWriter(@TypeOf(method).Resp), *CallContext) anyerror!HandlerResult(void),
        ) !*Self {
            const M = @TypeOf(method);
            const Req = M.Req;
            const Resp = M.Resp;
            if (self.methods_by_num.contains(method.number)) return error.DuplicateMethodNumber;

            const Bound = struct {
                req_ser: skir_client.Serializer(Req),
                resp_ser: skir_client.Serializer(Resp),
                fn_ptr: *const fn (Req, *ResponseStreamWriter(Resp), *CallContext) anyerror!HandlerResult(void),
            };
            const bound = try self.allocator.create(Bound);
            errdefer self.allocator.destroy(bound);
            bound.* = .{
                .req_ser = method.request_serializer,
                .resp_ser = method.response_serializer,
                .fn_ptr = handler_fn,
            };

            try self.insertRegisteredMethod(
                AnyMethod.from(method),
                method.request_serializer.typeDescriptor(),
                method.response_serializer.typeDescriptor(),
                is_builtin,
                @ptrCast(bound),
                struct {
                    fn invokeFramed(
                        srv: *Self,
                        raw_ctx: *anyopaque,
                        call_ctx: *CallContext,
                        params: FramedExecutionParams,
                    ) anyerror!?RpcError {
                        const b: *const Bound = @ptrCast(@alignCast(raw_ctx));
                        var reader = RequestStreamReader(Req){
                            .allocator = call_ctx.allocator,
                            .serializer = b.req_ser,
                            .keep_unrecognized_values = srv.options.keep_unrecognized_values,
                            .max_nesting_depth = srv.options.max_nesting_depth,
                            .decoder = framing.FrameDecoder.init(
                                call_ctx.allocator,
                                srv.options.max_receive_message_bytes,
                                params.inbound_codec,
                            ),
                            .source = params.source,
                            .deadline_ms = call_ctx.deadline_ms,
                            .cancel_token = call_ctx.cancel_token,
                            .timed_out = call_ctx.timed_out,
                        };
                        defer reader.deinit();

                        const first_req = reader.next() catch |err| {
                            if (reader.takeError()) |re| return re;
                            return try srv.normalizeUnexpectedZigError(err, call_ctx);
                        };
                        const req_val = first_req orelse {
                            return try RpcError.initOwned(call_ctx.allocator, .invalid_argument, "Missing request message for response-streaming RPC");
                        };

                        var writer = srv.makeStreamWriter(Resp, b.resp_ser, call_ctx, params);
                        defer writer.deinit();

                        const res = b.fn_ptr(req_val, &writer, call_ctx) catch |err| {
                            if (writer.takeError()) |we| return we;
                            return try srv.normalizeUnexpectedZigError(err, call_ctx);
                        };
                        if (writer.takeError()) |we| return we;

                        switch (res) {
                            .ok => return null,
                            .rpc_error => |re| return try re.clone(call_ctx.allocator),
                            .service_error => |se| return try serviceErrorToOwnedRpcError(call_ctx.allocator, se),
                            .unknown_error => |msg| return try srv.normalizeUnknownMessage(msg, call_ctx),
                        }
                    }
                }.invokeFramed,
                null,
                struct {
                    fn destroy(a: std.mem.Allocator, p: *anyopaque) void {
                        const b: *Bound = @ptrCast(@alignCast(p));
                        a.destroy(b);
                    }
                }.destroy,
            );
            return self;
        }

        fn registerBuiltinHealthMethods(self: *Self) !void {
            // 1. HealthCheckMethod (-1)
            const hc = health.healthCheckMethod();
            const srv_ptr_1 = try self.allocator.create(*Self);
            errdefer self.allocator.destroy(srv_ptr_1);
            srv_ptr_1.* = self;

            try self.insertRegisteredMethod(
                AnyMethod.from(hc),
                hc.request_serializer.typeDescriptor(),
                hc.response_serializer.typeDescriptor(),
                true,
                @ptrCast(srv_ptr_1),
                struct {
                    fn invokeFramed(srv: *Self, _: *anyopaque, call_ctx: *CallContext, params: FramedExecutionParams) anyerror!?RpcError {
                        var reader = RequestStreamReader([]const u8){
                            .allocator = call_ctx.allocator,
                            .serializer = skir_client.stringSerializer(),
                            .keep_unrecognized_values = true,
                            .decoder = framing.FrameDecoder.init(call_ctx.allocator, srv.options.max_receive_message_bytes, params.inbound_codec),
                            .source = params.source,
                            .deadline_ms = call_ctx.deadline_ms,
                            .cancel_token = call_ctx.cancel_token,
                            .timed_out = call_ctx.timed_out,
                        };
                        defer reader.deinit();
                        const svc_name = (reader.next() catch {
                            if (reader.takeError()) |re| return re;
                            return try RpcError.initOwned(call_ctx.allocator, .invalid_argument, "Invalid health check request");
                        }) orelse "";
                        const st = srv.health_registry.getStatus(svc_name) orelse {
                            const msg = try std.fmt.allocPrint(call_ctx.allocator, "Unknown health service '{s}'", .{svc_name});
                            return RpcError{
                                .code = .not_found,
                                .status_code = 404,
                                .message = msg,
                                ._owns_message = true,
                            };
                        };
                        var writer = srv.makeStreamWriter([]const u8, skir_client.stringSerializer(), call_ctx, params);
                        defer writer.deinit();
                        writer.write(st.asStr()) catch {
                            if (writer.takeError()) |we| return we;
                        };
                        return null;
                    }
                }.invokeFramed,
                struct {
                    fn invokeSimple(srv: *Self, _: *anyopaque, call_ctx: *CallContext, request_json: []const u8, readable: bool) anyerror!SimpleExecutionResult {
                        const svc_name = skir_client.stringSerializer().deserialize(call_ctx.allocator, request_json, .{}) catch {
                            return .{ .rpc_err = try RpcError.initOwned(call_ctx.allocator, .invalid_argument, "bad request: invalid health check string") };
                        };
                        const st = srv.health_registry.getStatus(svc_name) orelse {
                            const msg = try std.fmt.allocPrint(call_ctx.allocator, "Unknown health service '{s}'", .{svc_name});
                            return .{ .rpc_err = .{
                                .code = .not_found,
                                .status_code = 404,
                                .message = msg,
                                ._owns_message = true,
                            } };
                        };
                        const fmt: skir_client.SerializeFormat = if (readable) .readableJson else .denseJson;
                        const out = try skir_client.stringSerializer().serialize(call_ctx.allocator, st.asStr(), .{ .format = fmt });
                        return .{ .ok_json = out };
                    }
                }.invokeSimple,
                struct {
                    fn destroy(a: std.mem.Allocator, p: *anyopaque) void {
                        const sp: **Self = @ptrCast(@alignCast(p));
                        a.destroy(sp);
                    }
                }.destroy,
            );

            // 2. HealthWatchMethod (-2)
            const hw = health.healthWatchMethod();
            const srv_ptr_2 = try self.allocator.create(*Self);
            errdefer self.allocator.destroy(srv_ptr_2);
            srv_ptr_2.* = self;

            try self.insertRegisteredMethod(
                AnyMethod.from(hw),
                hw.request_serializer.typeDescriptor(),
                hw.response_serializer.typeDescriptor(),
                true,
                @ptrCast(srv_ptr_2),
                struct {
                    fn invokeFramed(srv: *Self, _: *anyopaque, call_ctx: *CallContext, params: FramedExecutionParams) anyerror!?RpcError {
                        var reader = RequestStreamReader([]const u8){
                            .allocator = call_ctx.allocator,
                            .serializer = skir_client.stringSerializer(),
                            .keep_unrecognized_values = true,
                            .decoder = framing.FrameDecoder.init(call_ctx.allocator, srv.options.max_receive_message_bytes, params.inbound_codec),
                            .source = params.source,
                            .deadline_ms = call_ctx.deadline_ms,
                            .cancel_token = call_ctx.cancel_token,
                            .timed_out = call_ctx.timed_out,
                        };
                        defer reader.deinit();
                        const svc_name = (reader.next() catch {
                            if (reader.takeError()) |re| return re;
                            return try RpcError.initOwned(call_ctx.allocator, .invalid_argument, "Invalid health watch request");
                        }) orelse "";

                        var writer = srv.makeStreamWriter([]const u8, skir_client.stringSerializer(), call_ctx, params);
                        defer writer.deinit();

                        var snap = srv.health_registry.snapshotStatusAndVersion(svc_name);
                        writer.write(snap.status.asStr()) catch {
                            if (writer.takeError()) |we| return we;
                            return null;
                        };
                        var last_sent = snap.status;
                        var last_ver = snap.version;

                        while (!call_ctx.isCancelled() and !srv.shutting_down.load(.acquire)) {
                            last_ver = srv.health_registry.waitForChange(last_ver, 30 * std.time.ns_per_ms);
                            if (call_ctx.isCancelled()) break;
                            snap = srv.health_registry.snapshotStatusAndVersion(svc_name);
                            last_ver = snap.version;
                            if (snap.status != last_sent) {
                                last_sent = snap.status;
                                writer.write(snap.status.asStr()) catch {
                                    if (writer.takeError()) |we| return we;
                                    break;
                                };
                            }
                        }
                        if (call_ctx.timed_out.load(.acquire)) {
                            return try RpcError.initOwned(call_ctx.allocator, .deadline_exceeded, "Deadline exceeded in skir.health.Watch");
                        }
                        return null;
                    }
                }.invokeFramed,
                null,
                struct {
                    fn destroy(a: std.mem.Allocator, p: *anyopaque) void {
                        const sp: **Self = @ptrCast(@alignCast(p));
                        a.destroy(sp);
                    }
                }.destroy,
            );
        }

        fn insertRegisteredMethod(
            self: *Self,
            any_m: AnyMethod,
            req_td: skir_client.TypeDescriptor,
            resp_td: skir_client.TypeDescriptor,
            is_builtin: bool,
            handler_ctx: *anyopaque,
            invoke_framed_fn: *const fn (*Self, *anyopaque, *CallContext, FramedExecutionParams) anyerror!?RpcError,
            invoke_simple_fn: ?*const fn (*Self, *anyopaque, *CallContext, []const u8, bool) anyerror!SimpleExecutionResult,
            destroy_ctx_fn: *const fn (std.mem.Allocator, *anyopaque) void,
        ) !void {
            errdefer destroy_ctx_fn(self.allocator, handler_ctx);

            const name_owned = try self.allocator.dupe(u8, any_m.name);
            errdefer self.allocator.free(name_owned);
            const doc_owned = try self.allocator.dupe(u8, any_m.doc);
            errdefer self.allocator.free(doc_owned);
            const req_json_const = try skir_client.typeDescriptorToJson(self.allocator, req_td);
            const req_json: []u8 = @constCast(req_json_const);
            errdefer self.allocator.free(req_json);
            const resp_json_const = try skir_client.typeDescriptorToJson(self.allocator, resp_td);
            const resp_json: []u8 = @constCast(resp_json_const);
            errdefer self.allocator.free(resp_json);

            const stored_any: AnyMethod = .{
                .name = name_owned,
                .number = any_m.number,
                .doc = doc_owned,
                .request_stream = any_m.request_stream,
                .response_stream = any_m.response_stream,
            };

            try self.methods_by_num.put(any_m.number, .{
                .method = stored_any,
                .name_owned = name_owned,
                .doc_owned = doc_owned,
                .req_td_json = req_json,
                .resp_td_json = resp_json,
                .is_builtin = is_builtin,
                .handler_ctx = handler_ctx,
                .invoke_framed_fn = invoke_framed_fn,
                .invoke_simple_fn = invoke_simple_fn,
                .destroy_ctx_fn = destroy_ctx_fn,
            });
        }

        fn makeStreamWriter(
            self: *const Self,
            comptime Resp: type,
            resp_ser: skir_client.Serializer(Resp),
            call_ctx: *CallContext,
            params: FramedExecutionParams,
        ) ResponseStreamWriter(Resp) {
            return .{
                .allocator = call_ctx.allocator,
                .serializer = resp_ser,
                .encode_opts = .{
                    .codec = params.outbound_codec,
                    .min_compression_bytes = self.options.min_compression_bytes,
                    .max_send_message_bytes = self.options.max_send_message_bytes,
                },
                .sink = params.sink,
                .cancel_token = call_ctx.cancel_token,
                .deadline_ms = call_ctx.deadline_ms,
                .timed_out = call_ctx.timed_out,
            };
        }

        /// Binds the listening TCP socket if not already bound, returning the bound port.
        pub fn bind(self: *Self) !u16 {
            if (self.listener != null) return self.boundPort();
            self.shutting_down.store(false, .release);

            const addr = try std.net.Address.parseIp(self.host, self.configured_port);
            var srv = try addr.listen(.{ .reuse_address = true });
            const port = srv.listen_address.getPort();
            self.listener = srv;
            self.actual_port.store(port, .release);
            return port;
        }

        /// Starts accepting HTTP/2 and HTTP/1.1 connections in a background thread and returns
        /// the bound TCP port immediately.
        pub fn start(self: *Self) !u16 {
            if (self.accept_thread != null) return error.AlreadyRunning;
            const port = try self.bind();
            self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
            return port;
        }

        /// Runs the accept loop synchronously on the current thread until `shutdown` is called.
        pub fn serve(self: *Self) !void {
            _ = try self.bind();
            self.acceptLoop();
        }

        /// Gracefully drains active RPCs (setting overall health to `"NOT_SERVING"`, sending
        /// HTTP/2 `GOAWAY(NO_ERROR)`, and waiting up to `grace_ms` for in-flight streams to
        /// complete) before closing remaining sockets and joining worker threads.
        pub fn shutdown(self: *Self, grace_ms: u64) void {
            if (self.shutting_down.swap(true, .acq_rel)) {
                // Ensure accept thread is joined even if called twice
                if (self.accept_thread) |th| {
                    self.accept_thread = null;
                    th.join();
                }
                return;
            }

            self.health_registry.setStatus("", .NOT_SERVING) catch {};

            // Wake up blocking `accept()` by connecting briefly to our own port before closing listener.
            const port = self.actual_port.load(.acquire);
            if (port != 0 and self.listener != null) {
                const wake_ip = if (std.mem.indexOfScalar(u8, self.host, ':') != null) "::1" else "127.0.0.1";
                if (std.net.Address.parseIp(wake_ip, port)) |wake_addr| {
                    if (std.net.tcpConnectToAddress(wake_addr)) |s| {
                        s.close();
                    } else |_| {}
                } else |_| {}
            }

            if (self.accept_thread) |th| {
                self.accept_thread = null;
                th.join();
            }

            if (self.listener) |*l| {
                l.deinit();
                self.listener = null;
            }

            // Send GOAWAY(NO_ERROR) on all active HTTP/2 connections.
            self.conn_mutex.lock();
            for (self.active_h2_conns.items) |conn| {
                conn.sendGoaway(h2.H2Error.NO_ERROR);
            }

            const deadline_ms = std.time.milliTimestamp() + @as(i64, @intCast(grace_ms));
            while (self.in_flight_calls > 0) {
                const rem = deadline_ms - std.time.milliTimestamp();
                if (rem <= 0) break;
                self.drain_cond.timedWait(&self.conn_mutex, @intCast(@min(rem, 25) * std.time.ns_per_ms)) catch {};
            }

            // Force-shutdown remaining open transports so connection/worker threads exit promptly.
            for (self.active_h2_conns.items) |conn| {
                conn.shutdownTransport();
            }
            for (self.active_h1_streams.items) |ts| {
                ts.shutdownSocket();
            }

            while (self.active_workers > 0) {
                self.drain_cond.timedWait(&self.conn_mutex, 25 * std.time.ns_per_ms) catch {};
            }
            self.conn_mutex.unlock();
        }

        fn onWorkerStart(self: *Self) void {
            self.conn_mutex.lock();
            self.active_workers += 1;
            self.conn_mutex.unlock();
        }

        fn onWorkerEnd(self: *Self) void {
            self.conn_mutex.lock();
            if (self.active_workers > 0) self.active_workers -= 1;
            if (self.active_workers == 0) self.drain_cond.broadcast();
            self.conn_mutex.unlock();
        }

        fn onCallStart(self: *Self) void {
            self.conn_mutex.lock();
            self.in_flight_calls += 1;
            self.conn_mutex.unlock();
        }

        fn onCallEnd(self: *Self) void {
            self.conn_mutex.lock();
            if (self.in_flight_calls > 0) self.in_flight_calls -= 1;
            if (self.in_flight_calls == 0) self.drain_cond.broadcast();
            self.conn_mutex.unlock();
        }

        fn acceptLoop(self: *Self) void {
            while (!self.shutting_down.load(.acquire)) {
                const listener_ptr = &(self.listener orelse break);
                const accepted = listener_ptr.accept() catch {
                    if (self.shutting_down.load(.acquire)) break;
                    continue;
                };
                if (self.shutting_down.load(.acquire)) {
                    accepted.stream.close();
                    break;
                }

                self.onWorkerStart();
                const th = std.Thread.spawn(.{}, handleAcceptedSocketThread, .{ self, accepted }) catch {
                    accepted.stream.close();
                    self.onWorkerEnd();
                    continue;
                };
                th.detach();
            }
        }

        fn handleAcceptedSocketThread(self: *Self, accepted: std.net.Server.Connection) void {
            defer self.onWorkerEnd();

            var peer_buf: [128]u8 = undefined;
            const peer_str = std.fmt.bufPrint(&peer_buf, "{f}", .{accepted.address}) catch "unknown";

            if (self.tls_ctx) |*tctx| {
                const ts = tctx.acceptStream(self.allocator, accepted.stream) catch {
                    accepted.stream.close();
                    return;
                };
                const alpn = ts.negotiatedAlpn() orelse "http/1.1";
                if (std.mem.eql(u8, alpn, "h2")) {
                    self.runH2Session(ts, peer_str);
                } else {
                    self.runHttp1Session(ts, peer_str);
                }
            } else {
                tls.configureSocket(accepted.stream.handle);
                // Peek first 4 bytes to demultiplex HTTP/2 `h2c` ("PRI ") vs HTTP/1.1!
                const peek_timeout_ms: i64 = if (self.options.header_read_timeout_ms > 0)
                    @intCast(self.options.header_read_timeout_ms)
                else
                    5000;
                const peek_deadline_ms = std.time.milliTimestamp() + peek_timeout_ms;

                var peek_buf: [4]u8 = undefined;
                var got: usize = 0;
                while (got < 4) {
                    const rem = peek_deadline_ms - std.time.milliTimestamp();
                    if (rem <= 0) {
                        accepted.stream.close();
                        return;
                    }
                    var fds = [_]std.posix.pollfd{.{
                        .fd = accepted.stream.handle,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    }};
                    const poll_ms: i32 = @intCast(@min(rem, 250));
                    const ready = std.posix.poll(&fds, poll_ms) catch {
                        accepted.stream.close();
                        return;
                    };
                    if (ready == 0) continue;

                    const n = accepted.stream.read(peek_buf[got..]) catch break;
                    if (n == 0) break;
                    got += n;
                    if (got > 0 and !std.mem.startsWith(u8, "PRI ", peek_buf[0..got])) break;
                }
                if (got == 0) {
                    accepted.stream.close();
                    return;
                }

                const ts = tls.TransportStream.initPlain(self.allocator, accepted.stream, peek_buf[0..got]) catch {
                    accepted.stream.close();
                    return;
                };

                if (got == 4 and std.mem.eql(u8, &peek_buf, "PRI ")) {
                    self.runH2Session(ts, peer_str);
                } else {
                    self.runHttp1Session(ts, peer_str);
                }
            }
        }

        // =====================================================================
        // HTTP/2 Session & Stream Dispatch
        // =====================================================================

        const H2SessionMeta = struct {
            server: *Self,
            peer: []u8,
            tls_subject: ?[]u8,
        };

        fn runH2Session(self: *Self, ts: *tls.TransportStream, peer_str: []const u8) void {
            const peer_copy = self.allocator.dupe(u8, peer_str) catch {
                ts.closeAndDestroy();
                return;
            };
            defer self.allocator.free(peer_copy);

            const tls_subj = ts.peerCertificateSubject(self.allocator) catch null;
            defer if (tls_subj) |s| self.allocator.free(s);

            var meta: H2SessionMeta = .{
                .server = self,
                .peer = peer_copy,
                .tls_subject = tls_subj,
            };

            const conn = h2.H2Connection.initAndStart(
                self.allocator,
                .server,
                ts,
                .{
                    .max_concurrent_streams = self.options.max_concurrent_streams,
                    .max_rapid_resets = self.options.max_rapid_resets,
                    .header_read_timeout_ms = self.options.header_read_timeout_ms,
                    .idle_timeout_ms = self.options.idle_timeout_ms,
                },
                .{
                    .ctx = @ptrCast(&meta),
                    .on_stream_fn = onH2ServerStream,
                },
            ) catch {
                ts.closeAndDestroy();
                return;
            };

            self.conn_mutex.lock();
            self.active_h2_conns.append(self.allocator, conn) catch {};
            self.conn_mutex.unlock();

            // Block this connection thread on `reader_thread.join()` so `meta` outlives all callbacks!
            if (conn.reader_thread) |th| {
                conn.reader_thread = null;
                th.join();
            }

            self.conn_mutex.lock();
            for (self.active_h2_conns.items, 0..) |c, idx| {
                if (c == conn) {
                    _ = self.active_h2_conns.swapRemove(idx);
                    break;
                }
            }
            self.conn_mutex.unlock();

            conn.release();
        }

        fn onH2ServerStream(raw_meta: *anyopaque, conn: *h2.H2Connection, stream: *h2.H2Stream) void {
            const meta: *const H2SessionMeta = @ptrCast(@alignCast(raw_meta));
            const srv = meta.server;

            const StreamTask = struct {
                server: *Self,
                conn: *h2.H2Connection,
                stream: *h2.H2Stream,
                peer: []u8,
                tls_subject: ?[]u8,
            };

            const task = srv.allocator.create(StreamTask) catch {
                stream.release();
                return;
            };
            const peer_copy = srv.allocator.dupe(u8, meta.peer) catch {
                srv.allocator.destroy(task);
                stream.release();
                return;
            };
            const subj_copy: ?[]u8 = if (meta.tls_subject) |s| (srv.allocator.dupe(u8, s) catch null) else null;

            conn.retain();
            task.* = .{
                .server = srv,
                .conn = conn,
                .stream = stream,
                .peer = peer_copy,
                .tls_subject = subj_copy,
            };

            srv.onWorkerStart();
            const th = std.Thread.spawn(.{}, struct {
                fn run(t: *StreamTask) void {
                    const s = t.server;
                    defer {
                        t.stream.release();
                        t.conn.release();
                        s.allocator.free(t.peer);
                        if (t.tls_subject) |subj| s.allocator.free(subj);
                        s.allocator.destroy(t);
                        s.onWorkerEnd();
                    }
                    s.handleH2StreamWorker(t.conn, t.stream, t.peer, t.tls_subject);
                }
            }.run, .{task}) catch {
                conn.release();
                stream.release();
                srv.allocator.free(peer_copy);
                if (subj_copy) |sc| srv.allocator.free(sc);
                srv.allocator.destroy(task);
                srv.onWorkerEnd();
                return;
            };
            th.detach();
        }

        fn handleH2StreamWorker(
            self: *Self,
            conn: *h2.H2Connection,
            stream: *h2.H2Stream,
            peer: []const u8,
            tls_subject: ?[]const u8,
        ) void {
            var call_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer call_arena.deinit();
            const a = call_arena.allocator();

            // Snapshot initial headers received on the stream.
            var raw_headers: Headers = .{};
            var verb: []const u8 = "GET";
            var raw_path: []const u8 = "/";
            var authority: []const u8 = "";

            stream.inbound_mutex.lock();
            for (stream.initial_headers) |hf| {
                if (std.mem.eql(u8, hf.name, ":method")) {
                    verb = a.dupe(u8, hf.value) catch "GET";
                } else if (std.mem.eql(u8, hf.name, ":path")) {
                    raw_path = a.dupe(u8, hf.value) catch "/";
                } else if (std.mem.eql(u8, hf.name, ":authority")) {
                    authority = a.dupe(u8, hf.value) catch "";
                } else if (hf.name.len > 0 and hf.name[0] != ':') {
                    raw_headers.append(a, hf.name, hf.value) catch {};
                }
            }
            stream.inbound_mutex.unlock();

            if (authority.len == 0) {
                authority = raw_headers.getFirst("host") orelse "";
            }

            const q_idx = std.mem.indexOfScalar(u8, raw_path, '?');
            const pathname = if (q_idx) |qi| raw_path[0..qi] else raw_path;
            const raw_query = if (q_idx) |qi| raw_path[qi + 1 ..] else "";

            // 1. CORS OPTIONS preflight
            if (std.ascii.eqlIgnoreCase(verb, "OPTIONS") and self.options.cors.enabled) {
                var hdrs = std.ArrayList(hpack.HeaderField).empty;
                hdrs.append(a, .{ .name = ":status", .value = "204" }) catch return;
                self.appendCorsH2Headers(a, &hdrs);
                conn.sendHeaders(stream, hdrs.items, true) catch {};
                return;
            }

            // 2. GET /healthz
            if (std.ascii.eqlIgnoreCase(verb, "GET") and self.options.enable_health_service and self.isHealthHttpPath(pathname)) {
                const svc = extractServiceQueryParam(a, raw_query);
                const st_opt = self.health_registry.getStatus(svc);
                const code_str = if (st_opt) |st| (if (st == .SERVING) "200" else "503") else "404";
                const body = if (st_opt) |st| st.asStr() else "SERVICE_UNKNOWN";

                var hdrs = std.ArrayList(hpack.HeaderField).empty;
                hdrs.append(a, .{ .name = ":status", .value = code_str }) catch return;
                hdrs.append(a, .{ .name = "content-type", .value = "text/plain; charset=utf-8" }) catch return;
                self.appendCorsH2Headers(a, &hdrs);
                conn.sendHeaders(stream, hdrs.items, false) catch return;
                conn.sendData(stream, body, true, null, null) catch {};
                return;
            }

            // 3. Framed `application/skir` stream
            const ct = raw_headers.getFirst("content-type");
            if (std.ascii.eqlIgnoreCase(verb, "POST") and framing.isFramedContentType(ct)) {
                var sink_state = H2FrameSinkState{
                    .allocator = a,
                    .server = self,
                    .conn = conn,
                    .stream = stream,
                    .outbound_codec_name = "identity",
                    .response_headers_ptr = undefined,
                    .deadline_ms = null,
                    .cancel_token = &stream.peer_cancel_token,
                };
                const source: RawByteSource = .{
                    .ctx = @ptrCast(stream),
                    .read_chunk_fn = struct {
                        fn read(raw_s: *anyopaque, alloc: std.mem.Allocator, dl: ?i64, tok: *const CancelToken) !h2.StreamReadOutcome {
                            const s: *h2.H2Stream = @ptrCast(@alignCast(raw_s));
                            return s.readChunk(alloc, dl, tok);
                        }
                    }.read,
                };
                self.executeFramedRpc(
                    a,
                    pathname,
                    raw_headers,
                    authority,
                    peer,
                    tls_subject,
                    &stream.peer_cancel_token,
                    source,
                    &sink_state,
                    H2FrameSinkState.asRawSink(&sink_state),
                    struct {
                        fn finish(st: *H2FrameSinkState, end_frame: []const u8) void {
                            st.flushHeaders() catch return;
                            st.conn.sendData(st.stream, end_frame, true, st.deadline_ms, st.cancel_token) catch {};
                        }
                    }.finish,
                );
                return;
            }

            // 4. Unconditional Simple HTTP/1.1 unary protocol over HTTP/2 on base_path
            if (self.matchesBasePath(pathname)) {
                const body_text: []const u8 = if (std.ascii.eqlIgnoreCase(verb, "GET"))
                    skir_client.percentDecodeQuery(a, raw_query) catch {
                        self.sendH2SimpleResponse(a, conn, stream, 400, "text/plain; charset=utf-8", null, "bad request: invalid query");
                        return;
                    }
                else if (std.ascii.eqlIgnoreCase(verb, "POST")) blk: {
                    if (raw_headers.getFirst("content-length")) |cl_str| {
                        const trimmed_cl = std.mem.trim(u8, cl_str, " \t");
                        const parsed_cl = std.fmt.parseInt(usize, trimmed_cl, 10) catch |err| {
                            if (err == error.Overflow) {
                                self.sendH2SimpleResponse(a, conn, stream, 413, "text/plain; charset=utf-8", "resource_exhausted", "Payload Too Large");
                                return;
                            }
                            self.sendH2SimpleResponse(a, conn, stream, 400, "text/plain; charset=utf-8", null, "bad request: invalid content-length");
                            return;
                        };
                        if (parsed_cl > self.options.max_receive_message_bytes) {
                            self.sendH2SimpleResponse(a, conn, stream, 413, "text/plain; charset=utf-8", "resource_exhausted", "Payload Too Large");
                            return;
                        }
                    }
                    var body_buf: std.ArrayList(u8) = .empty;
                    while (true) {
                        const out = stream.readChunk(a, null, &stream.peer_cancel_token) catch {
                            self.sendH2SimpleResponse(a, conn, stream, 400, "text/plain; charset=utf-8", null, "bad request: failed to read body");
                            return;
                        };
                        switch (out) {
                            .data => |chunk| {
                                if (body_buf.items.len + chunk.len > self.options.max_receive_message_bytes) {
                                    self.sendH2SimpleResponse(a, conn, stream, 413, "text/plain; charset=utf-8", "resource_exhausted", "Payload Too Large");
                                    return;
                                }
                                body_buf.appendSlice(a, chunk) catch return;
                            },
                            .eof => break,
                            else => return,
                        }
                    }
                    break :blk body_buf.items;
                } else {
                    self.sendH2SimpleResponse(a, conn, stream, 405, "text/plain; charset=utf-8", null, "Method Not Allowed");
                    return;
                };

                var extra_resp_headers: Headers = .{};
                var rpc_code_hdr: ?[]const u8 = null;
                var rpc_detail_hdr: ?[]const u8 = null;
                const raw_resp = self.executeSimpleProtocol(
                    a,
                    body_text,
                    raw_headers,
                    authority,
                    peer,
                    tls_subject,
                    &stream.peer_cancel_token,
                    &extra_resp_headers,
                    &rpc_code_hdr,
                    &rpc_detail_hdr,
                ) catch return;

                var status_str_buf: [8]u8 = undefined;
                const status_str = std.fmt.bufPrint(&status_str_buf, "{d}", .{raw_resp.status_code}) catch "500";
                var hdrs = std.ArrayList(hpack.HeaderField).empty;
                hdrs.append(a, .{ .name = ":status", .value = status_str }) catch return;
                hdrs.append(a, .{ .name = "content-type", .value = raw_resp.content_type }) catch return;
                if (rpc_code_hdr) |code_s| {
                    hdrs.append(a, .{ .name = "x-skir-rpc-code", .value = code_s }) catch {};
                }
                if (rpc_detail_hdr) |detail_s| {
                    if (detail_s.len > 0) {
                        const enc_detail = skir_client.percentEncodeComponent(a, detail_s) catch "";
                        if (enc_detail.len > 0) {
                            hdrs.append(a, .{ .name = "skir-detail", .value = enc_detail }) catch {};
                        }
                    }
                }
                for (extra_resp_headers.entries()) |eh| {
                    if (framing.isReservedProtocolHeader(eh.name)) continue;
                    hdrs.append(a, .{ .name = eh.name, .value = eh.value }) catch {};
                }
                self.appendCorsH2Headers(a, &hdrs);
                conn.sendHeaders(stream, hdrs.items, raw_resp.data.len == 0) catch return;
                if (raw_resp.data.len > 0) {
                    conn.sendData(stream, raw_resp.data, true, null, null) catch {};
                }
                return;
            }

            self.sendH2SimpleResponse(a, conn, stream, 404, "text/plain; charset=utf-8", null, "Not Found");
        }

        const H2FrameSinkState = struct {
            allocator: std.mem.Allocator,
            server: *Self,
            conn: *h2.H2Connection,
            stream: *h2.H2Stream,
            outbound_codec_name: []const u8,
            response_headers_ptr: *const Headers,
            deadline_ms: ?i64,
            cancel_token: *const CancelToken,
            headers_sent: bool = false,

            fn flushHeaders(self: *H2FrameSinkState) !void {
                if (self.headers_sent) return;
                self.headers_sent = true;

                var hdrs = std.ArrayList(hpack.HeaderField).empty;
                try hdrs.append(self.allocator, .{ .name = ":status", .value = "200" });
                try hdrs.append(self.allocator, .{ .name = "content-type", .value = framing.CONTENT_TYPE_SKIR });
                try hdrs.append(self.allocator, .{
                    .name = "skir-accept-encoding",
                    .value = self.server.compression_registry.accept_header_value,
                });
                if (!std.ascii.eqlIgnoreCase(self.outbound_codec_name, "identity")) {
                    try hdrs.append(self.allocator, .{ .name = "skir-encoding", .value = self.outbound_codec_name });
                }
                self.server.appendCorsH2Headers(self.allocator, &hdrs);
                for (self.response_headers_ptr.entries()) |entry| {
                    if (framing.isReservedProtocolHeader(entry.name) or !framing.isValidHeaderKey(entry.name)) continue;
                    try hdrs.append(self.allocator, .{ .name = entry.name, .value = entry.value });
                }
                try self.conn.sendHeaders(self.stream, hdrs.items, false);
            }

            fn writeFrame(self: *H2FrameSinkState, frame_bytes: []const u8) !void {
                try self.flushHeaders();
                try self.conn.sendData(self.stream, frame_bytes, false, self.deadline_ms, self.cancel_token);
            }

            fn asRawSink(self: *H2FrameSinkState) RawFrameSink {
                return .{
                    .ctx = @ptrCast(self),
                    .flush_headers_fn = struct {
                        fn f(p: *anyopaque) !void {
                            const st: *H2FrameSinkState = @ptrCast(@alignCast(p));
                            try st.flushHeaders();
                        }
                    }.f,
                    .write_frame_fn = struct {
                        fn w(p: *anyopaque, bytes: []const u8) !void {
                            const st: *H2FrameSinkState = @ptrCast(@alignCast(p));
                            try st.writeFrame(bytes);
                        }
                    }.w,
                };
            }
        };

        fn sendH2SimpleResponse(
            self: *const Self,
            allocator: std.mem.Allocator,
            conn: *h2.H2Connection,
            stream: *h2.H2Stream,
            status: u16,
            content_type: []const u8,
            rpc_code: ?[]const u8,
            body: []const u8,
        ) void {
            var code_buf: [8]u8 = undefined;
            const code_s = std.fmt.bufPrint(&code_buf, "{d}", .{status}) catch "500";
            var hdrs = std.ArrayList(hpack.HeaderField).empty;
            hdrs.append(allocator, .{ .name = ":status", .value = code_s }) catch return;
            hdrs.append(allocator, .{ .name = "content-type", .value = content_type }) catch return;
            if (rpc_code) |rc| {
                hdrs.append(allocator, .{ .name = "x-skir-rpc-code", .value = rc }) catch {};
            }
            self.appendCorsH2Headers(allocator, &hdrs);
            conn.sendHeaders(stream, hdrs.items, body.len == 0) catch return;
            if (body.len > 0) {
                conn.sendData(stream, body, true, null, null) catch {};
            }
        }

        fn appendCorsH2Headers(self: *const Self, allocator: std.mem.Allocator, hdrs: *std.ArrayList(hpack.HeaderField)) void {
            if (!self.options.cors.enabled) return;
            hdrs.append(allocator, .{ .name = "access-control-allow-origin", .value = self.options.cors.allow_origin }) catch {};
            hdrs.append(allocator, .{ .name = "access-control-allow-methods", .value = self.options.cors.allow_methods }) catch {};
            hdrs.append(allocator, .{ .name = "access-control-allow-headers", .value = self.options.cors.allow_headers }) catch {};
            hdrs.append(allocator, .{ .name = "access-control-expose-headers", .value = self.options.cors.expose_headers }) catch {};
        }

        // =====================================================================
        // HTTP/1.1 Session & Request Dispatch (Simple + Chunked Framed Fallback)
        // =====================================================================

        fn runHttp1Session(self: *Self, ts: *tls.TransportStream, peer_str: []const u8) void {
            self.conn_mutex.lock();
            self.active_h1_streams.append(self.allocator, ts) catch {};
            self.conn_mutex.unlock();

            defer {
                self.conn_mutex.lock();
                for (self.active_h1_streams.items, 0..) |item, idx| {
                    if (item == ts) {
                        _ = self.active_h1_streams.swapRemove(idx);
                        break;
                    }
                }
                self.conn_mutex.unlock();
                ts.closeAndDestroy();
            }

            const tls_subj = ts.peerCertificateSubject(self.allocator) catch null;
            defer if (tls_subj) |s| self.allocator.free(s);

            var leftover: std.ArrayList(u8) = .empty;
            defer leftover.deinit(self.allocator);

            var requests_handled: usize = 0;
            while (!self.shutting_down.load(.acquire)) {
                const keep_open = self.handleSingleHttp1Request(ts, &leftover, peer_str, tls_subj, requests_handled == 0) catch break;
                requests_handled += 1;
                if (!keep_open) break;
            }
        }

        fn handleSingleHttp1Request(
            self: *Self,
            ts: *tls.TransportStream,
            leftover: *std.ArrayList(u8),
            peer_str: []const u8,
            tls_subj: ?[]const u8,
            is_first_request: bool,
        ) !bool {
            var call_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer call_arena.deinit();
            const a = call_arena.allocator();

            var tmp: [8192]u8 = undefined;

            // On subsequent keep-alive requests with empty buffer, enforce idle timeout waiting for first byte.
            if (!is_first_request and leftover.items.len == 0) {
                const idle_ms: i64 = if (self.options.idle_timeout_ms > 0) @intCast(self.options.idle_timeout_ms) else 60_000;
                const idle_dl = std.time.milliTimestamp() + idle_ms;
                while (leftover.items.len == 0) {
                    if (self.shutting_down.load(.acquire)) return false;
                    const rem = idle_dl - std.time.milliTimestamp();
                    if (rem <= 0) return false;
                    const poll_ms: i32 = @intCast(@min(rem, 250));
                    if (!(try ts.waitReadable(poll_ms))) continue;
                    const n = try ts.read(&tmp);
                    if (n == 0) return false;
                    try leftover.appendSlice(self.allocator, tmp[0..n]);
                }
            }

            // Enforce total header-read deadline and 64 KiB header block cap.
            const head_timeout_ms: i64 = if (self.options.header_read_timeout_ms > 0) @intCast(self.options.header_read_timeout_ms) else 30_000;
            const head_dl = std.time.milliTimestamp() + head_timeout_ms;

            var hdr_end_opt: ?usize = std.mem.indexOf(u8, leftover.items, "\r\n\r\n");
            while (hdr_end_opt == null) {
                if (leftover.items.len > 65536) {
                    try self.writeHttp1SimpleResponse(a, ts, 431, "text/plain; charset=utf-8", null, null, .{}, "Request Header Fields Too Large", true);
                    return false;
                }
                if (self.shutting_down.load(.acquire)) return false;
                const rem = head_dl - std.time.milliTimestamp();
                if (rem <= 0) return false;
                const poll_ms: i32 = @intCast(@min(rem, 250));
                if (!(try ts.waitReadable(poll_ms))) continue;
                const n = try ts.read(&tmp);
                if (n == 0) return false;
                try leftover.appendSlice(self.allocator, tmp[0..n]);
                if (leftover.items.len > 65536) {
                    try self.writeHttp1SimpleResponse(a, ts, 431, "text/plain; charset=utf-8", null, null, .{}, "Request Header Fields Too Large", true);
                    return false;
                }
                hdr_end_opt = std.mem.indexOf(u8, leftover.items, "\r\n\r\n");
            }
            const hdr_end = hdr_end_opt.?;
            if (hdr_end > 65536) {
                try self.writeHttp1SimpleResponse(a, ts, 431, "text/plain; charset=utf-8", null, null, .{}, "Request Header Fields Too Large", true);
                return false;
            }
            const head_copy = try a.dupe(u8, leftover.items[0..hdr_end]);

            // Remove consumed header block from `leftover`.
            const after_hdr_len = leftover.items.len - (hdr_end + 4);
            std.mem.copyForwards(u8, leftover.items[0..after_hdr_len], leftover.items[hdr_end + 4 ..]);
            leftover.items.len = after_hdr_len;

            var lines = std.mem.splitSequence(u8, head_copy, "\r\n");
            const req_line = lines.next() orelse return false;
            var req_parts = std.mem.tokenizeScalar(u8, req_line, ' ');
            const verb = req_parts.next() orelse return false;
            const raw_target = req_parts.next() orelse return false;
            const http_ver = req_parts.next() orelse "HTTP/1.1";

            var raw_headers: Headers = .{};
            var content_len: ?usize = null;
            var content_len_overflow = false;
            var is_chunked = false;
            var want_close = std.ascii.eqlIgnoreCase(http_ver, "HTTP/1.0");

            while (lines.next()) |line| {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const k = std.mem.trim(u8, line[0..colon], " \t");
                const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(k, "content-length")) {
                    if (std.fmt.parseInt(usize, v, 10)) |parsed| {
                        content_len = parsed;
                    } else |err| {
                        if (err == error.Overflow) content_len_overflow = true;
                    }
                } else if (std.ascii.eqlIgnoreCase(k, "transfer-encoding")) {
                    if (std.ascii.indexOfIgnoreCase(v, "chunked") != null) is_chunked = true;
                } else if (std.ascii.eqlIgnoreCase(k, "connection")) {
                    if (std.ascii.indexOfIgnoreCase(v, "close") != null) want_close = true;
                    if (std.ascii.indexOfIgnoreCase(v, "keep-alive") != null) want_close = false;
                }
                raw_headers.append(a, k, v) catch {};
            }

            const authority = raw_headers.getFirst("host") orelse "";
            const q_idx = std.mem.indexOfScalar(u8, raw_target, '?');
            const pathname = if (q_idx) |qi| raw_target[0..qi] else raw_target;
            const raw_query = if (q_idx) |qi| raw_target[qi + 1 ..] else "";

            const is_framed_post = std.ascii.eqlIgnoreCase(verb, "POST") and framing.isFramedContentType(raw_headers.getFirst("content-type"));
            const max_body_bytes: usize = if (is_framed_post)
                self.options.max_receive_message_bytes *| 4 +| 65536
            else
                self.options.max_receive_message_bytes;

            // Read full HTTP/1.1 request body (either fixed Content-Length or chunked)
            const body_bytes: []u8 = if (is_chunked)
                self.readHttp1ChunkedRequestBody(a, ts, leftover, max_body_bytes) catch |err| {
                    if (err == error.RequestTooLarge) {
                        try self.writeHttp1SimpleResponse(a, ts, 413, "text/plain; charset=utf-8", "resource_exhausted", null, .{}, "Payload Too Large", true);
                        return false;
                    }
                    return err;
                }
            else if (content_len_overflow) {
                try self.writeHttp1SimpleResponse(a, ts, 413, "text/plain; charset=utf-8", "resource_exhausted", null, .{}, "Payload Too Large", true);
                return false;
            } else if (content_len) |cl| blk: {
                if (cl > max_body_bytes) {
                    try self.writeHttp1SimpleResponse(a, ts, 413, "text/plain; charset=utf-8", "resource_exhausted", null, .{}, "Payload Too Large", true);
                    return false;
                }
                while (leftover.items.len < cl) {
                    const n = try ts.read(&tmp);
                    if (n == 0) return false;
                    try leftover.appendSlice(self.allocator, tmp[0..n]);
                }
                const out = try a.dupe(u8, leftover.items[0..cl]);
                const rem = leftover.items.len - cl;
                std.mem.copyForwards(u8, leftover.items[0..rem], leftover.items[cl..]);
                leftover.items.len = rem;
                break :blk out;
            } else &.{};

            // 1. CORS OPTIONS preflight
            if (std.ascii.eqlIgnoreCase(verb, "OPTIONS") and self.options.cors.enabled) {
                try self.writeHttp1SimpleResponse(a, ts, 204, "text/plain; charset=utf-8", null, null, .{}, "", want_close);
                return !want_close;
            }

            // 2. GET /healthz
            if (std.ascii.eqlIgnoreCase(verb, "GET") and self.options.enable_health_service and self.isHealthHttpPath(pathname)) {
                const svc = extractServiceQueryParam(a, raw_query);
                const st_opt = self.health_registry.getStatus(svc);
                const status_code: u16 = if (st_opt) |st| (if (st == .SERVING) 200 else 503) else 404;
                const resp_body = if (st_opt) |st| st.asStr() else "SERVICE_UNKNOWN";
                try self.writeHttp1SimpleResponse(a, ts, status_code, "text/plain; charset=utf-8", null, null, .{}, resp_body, want_close);
                return !want_close;
            }

            // 3. HTTP/1.1 chunked `application/skir` framed streaming (for `WebStreamingRpcClient` & fallback!)
            if (std.ascii.eqlIgnoreCase(verb, "POST") and framing.isFramedContentType(raw_headers.getFirst("content-type"))) {
                var mem_source = MemoryByteSource{ .data = body_bytes };
                var peer_tok = CancelToken.init();
                var h1_sink = H1ChunkedFrameSinkState{
                    .allocator = a,
                    .server = self,
                    .ts = ts,
                    .outbound_codec_name = "identity",
                    .response_headers_ptr = undefined,
                    .want_close = want_close,
                };
                self.executeFramedRpc(
                    a,
                    pathname,
                    raw_headers,
                    authority,
                    peer_str,
                    tls_subj,
                    &peer_tok,
                    MemoryByteSource.asRawSource(&mem_source),
                    &h1_sink,
                    H1ChunkedFrameSinkState.asRawSink(&h1_sink),
                    struct {
                        fn finish(st: *H1ChunkedFrameSinkState, end_frame: []const u8) void {
                            st.writeFrame(end_frame) catch return;
                            st.ts.writeAll("0\r\n\r\n") catch {};
                        }
                    }.finish,
                );
                return !want_close;
            }

            // 4. Simple HTTP/1.1 unary protocol on `base_path`
            if (self.matchesBasePath(pathname)) {
                const body_for_simple: []const u8 = if (std.ascii.eqlIgnoreCase(verb, "GET"))
                    try skir_client.percentDecodeQuery(a, raw_query)
                else if (std.ascii.eqlIgnoreCase(verb, "POST"))
                    body_bytes
                else {
                    try self.writeHttp1SimpleResponse(a, ts, 405, "text/plain; charset=utf-8", null, null, .{}, "Method Not Allowed", want_close);
                    return !want_close;
                };

                var peer_tok = CancelToken.init();
                var extra_resp_headers: Headers = .{};
                var rpc_code_hdr: ?[]const u8 = null;
                var rpc_detail_hdr: ?[]const u8 = null;
                const raw_resp = try self.executeSimpleProtocol(
                    a,
                    body_for_simple,
                    raw_headers,
                    authority,
                    peer_str,
                    tls_subj,
                    &peer_tok,
                    &extra_resp_headers,
                    &rpc_code_hdr,
                    &rpc_detail_hdr,
                );
                try self.writeHttp1SimpleResponse(
                    a,
                    ts,
                    raw_resp.status_code,
                    raw_resp.content_type,
                    rpc_code_hdr,
                    rpc_detail_hdr,
                    extra_resp_headers,
                    raw_resp.data,
                    want_close,
                );
                return !want_close;
            }

            try self.writeHttp1SimpleResponse(a, ts, 404, "text/plain; charset=utf-8", null, null, .{}, "Not Found", want_close);
            return !want_close;
        }

        const MemoryByteSource = struct {
            data: []const u8,
            consumed: bool = false,

            fn asRawSource(self: *MemoryByteSource) RawByteSource {
                return .{
                    .ctx = @ptrCast(self),
                    .read_chunk_fn = struct {
                        fn read(p: *anyopaque, alloc: std.mem.Allocator, _: ?i64, tok: *const CancelToken) !h2.StreamReadOutcome {
                            if (tok.isCancelled()) return .cancelled;
                            const ms: *MemoryByteSource = @ptrCast(@alignCast(p));
                            if (ms.consumed or ms.data.len == 0) {
                                ms.consumed = true;
                                return .eof;
                            }
                            ms.consumed = true;
                            return .{ .data = try alloc.dupe(u8, ms.data) };
                        }
                    }.read,
                };
            }
        };

        const H1ChunkedFrameSinkState = struct {
            allocator: std.mem.Allocator,
            server: *Self,
            ts: *tls.TransportStream,
            outbound_codec_name: []const u8,
            response_headers_ptr: *const Headers,
            want_close: bool,
            headers_sent: bool = false,

            fn flushHeaders(self: *H1ChunkedFrameSinkState) !void {
                if (self.headers_sent) return;
                self.headers_sent = true;

                var buf: std.ArrayList(u8) = .empty;
                try buf.appendSlice(self.allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/skir\r\nTransfer-Encoding: chunked\r\n");
                const acc_line = try std.fmt.allocPrint(
                    self.allocator,
                    "skir-accept-encoding: {s}\r\n",
                    .{self.server.compression_registry.accept_header_value},
                );
                try buf.appendSlice(self.allocator, acc_line);
                if (!std.ascii.eqlIgnoreCase(self.outbound_codec_name, "identity")) {
                    const enc_line = try std.fmt.allocPrint(self.allocator, "skir-encoding: {s}\r\n", .{self.outbound_codec_name});
                    try buf.appendSlice(self.allocator, enc_line);
                }
                if (self.want_close) {
                    try buf.appendSlice(self.allocator, "Connection: close\r\n");
                }
                try self.server.appendCorsH1Headers(self.allocator, &buf);
                for (self.response_headers_ptr.entries()) |entry| {
                    if (framing.isReservedProtocolHeader(entry.name) or !framing.isValidHeaderKey(entry.name)) continue;
                    const l = try std.fmt.allocPrint(self.allocator, "{s}: {s}\r\n", .{ entry.name, entry.value });
                    try buf.appendSlice(self.allocator, l);
                }
                try buf.appendSlice(self.allocator, "\r\n");
                try self.ts.writeAll(buf.items);
            }

            fn writeFrame(self: *H1ChunkedFrameSinkState, frame_bytes: []const u8) !void {
                try self.flushHeaders();
                if (frame_bytes.len == 0) return;
                var chunk_hdr: [32]u8 = undefined;
                const prefix = try std.fmt.bufPrint(&chunk_hdr, "{x}\r\n", .{frame_bytes.len});
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(self.allocator, prefix);
                try out.appendSlice(self.allocator, frame_bytes);
                try out.appendSlice(self.allocator, "\r\n");
                try self.ts.writeAll(out.items);
            }

            fn asRawSink(self: *H1ChunkedFrameSinkState) RawFrameSink {
                return .{
                    .ctx = @ptrCast(self),
                    .flush_headers_fn = struct {
                        fn f(p: *anyopaque) !void {
                            const st: *H1ChunkedFrameSinkState = @ptrCast(@alignCast(p));
                            try st.flushHeaders();
                        }
                    }.f,
                    .write_frame_fn = struct {
                        fn w(p: *anyopaque, bytes: []const u8) !void {
                            const st: *H1ChunkedFrameSinkState = @ptrCast(@alignCast(p));
                            try st.writeFrame(bytes);
                        }
                    }.w,
                };
            }
        };

        fn readHttp1ChunkedRequestBody(
            self: *Self,
            allocator: std.mem.Allocator,
            ts: *tls.TransportStream,
            leftover: *std.ArrayList(u8),
            max_bytes: usize,
        ) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            var tmp: [4096]u8 = undefined;

            while (true) {
                while (std.mem.indexOf(u8, leftover.items, "\r\n") == null) {
                    if (leftover.items.len > 8192) return error.InvalidChunkSize;
                    const n = try ts.read(&tmp);
                    if (n == 0) return error.UnexpectedEof;
                    try leftover.appendSlice(self.allocator, tmp[0..n]);
                }
                const line_end = std.mem.indexOf(u8, leftover.items, "\r\n").?;
                const size_line = leftover.items[0..line_end];
                const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
                const hex_str = std.mem.trim(u8, size_line[0..semi], " \t");
                if (hex_str.len == 0) return error.InvalidChunkSize;
                const chunk_len = std.fmt.parseInt(usize, hex_str, 16) catch |err| {
                    if (err == error.Overflow) return error.RequestTooLarge;
                    return err;
                };

                // Enforce byte cap BEFORE reading or allocating chunk bytes!
                if (chunk_len > max_bytes or out.items.len > max_bytes - chunk_len) {
                    return error.RequestTooLarge;
                }

                const needed = line_end + 2 + chunk_len + 2;
                while (leftover.items.len < needed) {
                    const n = try ts.read(&tmp);
                    if (n == 0) return error.UnexpectedEof;
                    try leftover.appendSlice(self.allocator, tmp[0..n]);
                }
                if (chunk_len > 0) {
                    try out.appendSlice(allocator, leftover.items[line_end + 2 .. line_end + 2 + chunk_len]);
                }
                const rem = leftover.items.len - needed;
                std.mem.copyForwards(u8, leftover.items[0..rem], leftover.items[needed..]);
                leftover.items.len = rem;
                if (chunk_len == 0) break;
            }
            return out.items;
        }

        fn writeHttp1SimpleResponse(
            self: *const Self,
            allocator: std.mem.Allocator,
            ts: *tls.TransportStream,
            status_code: u16,
            content_type: []const u8,
            rpc_code: ?[]const u8,
            rpc_detail: ?[]const u8,
            extra_headers: Headers,
            body: []const u8,
            close_conn: bool,
        ) !void {
            var out: std.ArrayList(u8) = .empty;
            const status_line = switch (status_code) {
                413 => "HTTP/1.1 413 Payload Too Large\r\n",
                431 => "HTTP/1.1 431 Request Header Fields Too Large\r\n",
                else => skir_client.statusLine(status_code),
            };
            try out.appendSlice(allocator, status_line);
            const ct_line = try std.fmt.allocPrint(allocator, "Content-Type: {s}\r\nContent-Length: {d}\r\n", .{
                content_type,
                body.len,
            });
            try out.appendSlice(allocator, ct_line);
            if (rpc_code) |rc| {
                const rc_line = try std.fmt.allocPrint(allocator, "x-skir-rpc-code: {s}\r\n", .{rc});
                try out.appendSlice(allocator, rc_line);
            }
            if (rpc_detail) |rd| {
                if (rd.len > 0) {
                    const enc_rd = try skir_client.percentEncodeComponent(allocator, rd);
                    const rd_line = try std.fmt.allocPrint(allocator, "skir-detail: {s}\r\n", .{enc_rd});
                    try out.appendSlice(allocator, rd_line);
                }
            }
            if (close_conn) {
                try out.appendSlice(allocator, "Connection: close\r\n");
            }
            try self.appendCorsH1Headers(allocator, &out);
            for (extra_headers.entries()) |eh| {
                if (framing.isReservedProtocolHeader(eh.name)) continue;
                const l = try std.fmt.allocPrint(allocator, "{s}: {s}\r\n", .{ eh.name, eh.value });
                try out.appendSlice(allocator, l);
            }
            try out.appendSlice(allocator, "\r\n");
            try out.appendSlice(allocator, body);
            try ts.writeAll(out.items);
        }

        fn appendCorsH1Headers(self: *const Self, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
            if (!self.options.cors.enabled) return;
            const lines = try std.fmt.allocPrint(
                allocator,
                "access-control-allow-origin: {s}\r\naccess-control-allow-methods: {s}\r\naccess-control-allow-headers: {s}\r\naccess-control-expose-headers: {s}\r\n",
                .{
                    self.options.cors.allow_origin,
                    self.options.cors.allow_methods,
                    self.options.cors.allow_headers,
                    self.options.cors.expose_headers,
                },
            );
            try out.appendSlice(allocator, lines);
        }

        // =====================================================================
        // Unified Framed Execution Pipeline (Auth -> Interceptors -> Handler -> 0x02 EOS)
        // =====================================================================

        fn executeFramedRpc(
            self: *Self,
            allocator: std.mem.Allocator,
            pathname: []const u8,
            raw_headers: Headers,
            authority: []const u8,
            peer: []const u8,
            tls_subject: ?[]const u8,
            peer_cancel_token: *CancelToken,
            source: RawByteSource,
            sink_state: anytype,
            raw_sink: RawFrameSink,
            finish_fn: *const fn (@TypeOf(sink_state), []const u8) void,
        ) void {
            var empty_hdrs: Headers = .{};
            sink_state.response_headers_ptr = &empty_hdrs;

            if (self.shutting_down.load(.acquire)) {
                const end_f = framing.encodeEndStreamFrame(allocator, .unavailable, "Server is shutting down", "", .{}, .{}) catch return;
                finish_fn(sink_state, end_f);
                return;
            }

            self.onCallStart();
            defer self.onCallEnd();

            // 1. Parse path & resolve method
            const registered = self.resolveFramedMethod(allocator, pathname) catch |err| {
                const code: RpcErrorCode = if (err == error.MethodNotFound or err == error.InvalidEndpointPath) .unimplemented else .invalid_argument;
                const msg = std.fmt.allocPrint(allocator, "Failed to resolve SkirRPC endpoint '{s}': {s}", .{ pathname, @errorName(err) }) catch "Method not found";
                const end_f = framing.encodeEndStreamFrame(allocator, code, msg, "", .{}, .{}) catch return;
                finish_fn(sink_state, end_f);
                return;
            };

            // 2. Negotiate inbound & outbound compression codecs
            const req_enc = raw_headers.getFirst("skir-encoding");
            const inbound_codec = self.compression_registry.get(req_enc) orelse {
                const msg = std.fmt.allocPrint(allocator, "Unsupported request compression encoding '{s}'", .{req_enc.?}) catch "Unsupported encoding";
                const end_f = framing.encodeEndStreamFrame(allocator, .unimplemented, msg, "", .{}, .{}) catch return;
                finish_fn(sink_state, end_f);
                return;
            };

            const accept_enc = raw_headers.getFirst("skir-accept-encoding");
            const outbound_codec: CompressionCodec = if (self.response_compression) |pref_name| blk: {
                if (std.ascii.eqlIgnoreCase(pref_name, "identity")) break :blk compression.identity_codec;
                if (self.compression_registry.get(pref_name)) |pref_codec| {
                    if (compression.CompressionRegistry.accepts(accept_enc, pref_codec.name)) {
                        break :blk pref_codec;
                    }
                }
                break :blk compression.identity_codec;
            } else self.compression_registry.negotiate(accept_enc);

            sink_state.outbound_codec_name = outbound_codec.name;

            // 3. Deadline & cooperative cancellation watchdog
            const raw_timeout = raw_headers.getFirst("skir-timeout") orelse raw_headers.getFirst("grpc-timeout");
            const timeout_ms = framing.parseTimeoutHeader(raw_timeout);
            const deadline_ms: ?i64 = if (timeout_ms) |tms|
                std.time.milliTimestamp() + @as(i64, @intCast(@min(tms, @as(u64, std.math.maxInt(i64) / 2))))
            else
                null;

            if (@hasField(@TypeOf(sink_state.*), "deadline_ms")) {
                sink_state.deadline_ms = deadline_ms;
            }

            var call_cancel = CancelToken.init();
            var timed_out = std.atomic.Value(bool).init(false);
            var watchdog_done = std.atomic.Value(bool).init(false);
            var watchdog_cond_mutex: std.Thread.Mutex = .{};
            var watchdog_cond: std.Thread.Condition = .{};

            const WatchdogCtx = struct {
                peer_tok: *CancelToken,
                call_tok: *CancelToken,
                timed_out: *std.atomic.Value(bool),
                done: *std.atomic.Value(bool),
                dl: ?i64,
                mtx: *std.Thread.Mutex,
                cnd: *std.Thread.Condition,
            };
            var wd_ctx: WatchdogCtx = .{
                .peer_tok = peer_cancel_token,
                .call_tok = &call_cancel,
                .timed_out = &timed_out,
                .done = &watchdog_done,
                .dl = deadline_ms,
                .mtx = &watchdog_cond_mutex,
                .cnd = &watchdog_cond,
            };
            var wd_thread: ?std.Thread = null;
            if (deadline_ms != null or true) {
                wd_thread = std.Thread.spawn(.{}, struct {
                    fn run(c: *WatchdogCtx) void {
                        while (!c.done.load(.acquire)) {
                            if (c.peer_tok.isCancelled()) {
                                c.call_tok.cancel();
                                break;
                            }
                            if (c.dl) |dl| {
                                if (std.time.milliTimestamp() >= dl) {
                                    c.timed_out.store(true, .release);
                                    c.call_tok.cancel();
                                    break;
                                }
                            }
                            c.mtx.lock();
                            if (!c.done.load(.acquire)) {
                                c.cnd.timedWait(c.mtx, 15 * std.time.ns_per_ms) catch {};
                            }
                            c.mtx.unlock();
                        }
                    }
                }.run, .{&wd_ctx}) catch null;
            }
            defer {
                watchdog_cond_mutex.lock();
                watchdog_done.store(true, .release);
                watchdog_cond.broadcast();
                watchdog_cond_mutex.unlock();
                if (wd_thread) |th| th.join();
            }

            if (@hasField(@TypeOf(sink_state.*), "cancel_token")) {
                sink_state.cancel_token = &call_cancel;
            }

            // 4. Build CallContext & run auth_extractor
            const user_req_headers = framing.filterIncomingUserHeaders(allocator, raw_headers) catch Headers{};
            var call_ctx = CallContext{
                .allocator = allocator,
                .auth = self.initialDefaultAuth(),
                .method = registered.method,
                .method_name = registered.method.name,
                .method_number = registered.method.number,
                .request_headers = user_req_headers,
                .deadline_ms = deadline_ms,
                .cancel_token = &call_cancel,
                .timed_out = &timed_out,
                .peer = peer,
                .authority = authority,
                .protocol = .framed,
                .tls_peer_subject = tls_subject,
                ._sink = raw_sink,
            };
            sink_state.response_headers_ptr = &call_ctx.response_headers;

            if (self.options.auth_extractor) |extractor| {
                const auth_res = extractor.extract_fn(extractor.ctx, allocator, &call_ctx.request_headers, &call_ctx) catch |err| {
                    const rpc_err = self.normalizeUnexpectedZigError(err, &call_ctx) catch return;
                    self.finishFramedWithError(allocator, &call_ctx, outbound_codec, rpc_err, sink_state, finish_fn);
                    return;
                };
                switch (auth_res) {
                    .ok => |a_val| call_ctx.auth = a_val,
                    .rpc_error => |re| {
                        self.finishFramedWithError(allocator, &call_ctx, outbound_codec, re, sink_state, finish_fn);
                        return;
                    },
                }
            }

            // 5. Run ServerInterceptor chain -> method handler
            const exec_params: FramedExecutionParams = .{
                .source = source,
                .sink = raw_sink,
                .inbound_codec = inbound_codec,
                .outbound_codec = outbound_codec,
            };

            const TerminalState = struct {
                srv: *Self,
                reg: RegisteredMethod,
                params: FramedExecutionParams,
            };
            var term: TerminalState = .{
                .srv = self,
                .reg = registered,
                .params = exec_params,
            };

            const terminal_next: ServerNext(AuthMeta) = .{
                .ctx = @ptrCast(&term),
                .call_fn = struct {
                    fn call(raw_t: *anyopaque, cctx: *CallContext) anyerror!?RpcError {
                        const t: *const TerminalState = @ptrCast(@alignCast(raw_t));
                        return t.reg.invoke_framed_fn(t.srv, t.reg.handler_ctx, cctx, t.params);
                    }
                }.call,
            };

            const maybe_err = self.runInterceptorChain(0, &call_ctx, terminal_next) catch |err| blk: {
                break :blk self.normalizeUnexpectedZigError(err, &call_ctx) catch null;
            };

            if (maybe_err) |rpc_err| {
                self.finishFramedWithError(allocator, &call_ctx, outbound_codec, rpc_err, sink_state, finish_fn);
                return;
            }

            if (timed_out.load(.acquire)) {
                const de = RpcError.init(.deadline_exceeded, "Deadline exceeded");
                self.finishFramedWithError(allocator, &call_ctx, outbound_codec, de, sink_state, finish_fn);
                return;
            }

            const ok_eos = framing.encodeEndStreamFrame(
                allocator,
                null,
                "",
                "",
                call_ctx.response_trailers,
                .{
                    .codec = outbound_codec,
                    .min_compression_bytes = self.options.min_compression_bytes,
                    .max_send_message_bytes = self.options.max_send_message_bytes,
                },
            ) catch return;
            finish_fn(sink_state, ok_eos);
        }

        fn finishFramedWithError(
            self: *const Self,
            allocator: std.mem.Allocator,
            call_ctx: *const CallContext,
            outbound_codec: CompressionCodec,
            rpc_err: RpcError,
            sink_state: anytype,
            finish_fn: *const fn (@TypeOf(sink_state), []const u8) void,
        ) void {
            const merged_trailers = call_ctx.response_trailers.mergedWith(allocator, rpc_err.headers) catch call_ctx.response_trailers;
            const end_f = framing.encodeEndStreamFrame(
                allocator,
                rpc_err.code,
                rpc_err.message,
                rpc_err.detail,
                merged_trailers,
                .{
                    .codec = outbound_codec,
                    .min_compression_bytes = self.options.min_compression_bytes,
                    .max_send_message_bytes = self.options.max_send_message_bytes,
                },
            ) catch return;
            finish_fn(sink_state, end_f);
        }

        fn runInterceptorChain(
            self: *Self,
            idx: usize,
            call_ctx: *CallContext,
            terminal: ServerNext(AuthMeta),
        ) anyerror!?RpcError {
            if (idx >= self.interceptors.items.len) {
                return terminal.invoke(call_ctx);
            }
            const current = self.interceptors.items[idx];
            const ChainLink = struct {
                srv: *Self,
                next_idx: usize,
                term: ServerNext(AuthMeta),
            };
            var link: ChainLink = .{
                .srv = self,
                .next_idx = idx + 1,
                .term = terminal,
            };
            const next_step: ServerNext(AuthMeta) = .{
                .ctx = @ptrCast(&link),
                .call_fn = struct {
                    fn call(raw_l: *anyopaque, cctx: *CallContext) anyerror!?RpcError {
                        const l: *const ChainLink = @ptrCast(@alignCast(raw_l));
                        return l.srv.runInterceptorChain(l.next_idx, cctx, l.term);
                    }
                }.call,
            };
            return current.intercept_fn(current.ctx, call_ctx, next_step);
        }

        // =====================================================================
        // Simple HTTP/1.1 Unary Protocol Execution (?studio, ?list, colon, JSON)
        // =====================================================================

        fn executeSimpleProtocol(
            self: *Self,
            allocator: std.mem.Allocator,
            body: []const u8,
            raw_headers: Headers,
            authority: []const u8,
            peer: []const u8,
            tls_subject: ?[]const u8,
            cancel_token: *CancelToken,
            out_resp_headers: *Headers,
            out_rpc_code: *?[]const u8,
            out_rpc_detail: *?[]const u8,
        ) !skir_client.RawResponse {
            if (std.mem.eql(u8, body, "") or std.mem.eql(u8, body, "studio")) {
                if (!self.options.expose_schema) {
                    return .{
                        .data = "not found",
                        .status_code = 404,
                        .status_line = skir_client.statusLine(404),
                        .content_type = "text/plain; charset=utf-8",
                    };
                }
                const html = try skir_client.studioHtml(allocator, self.studio_app_js_url);
                return .{
                    .data = html,
                    .status_code = 200,
                    .status_line = skir_client.statusLine(200),
                    .content_type = "text/html; charset=utf-8",
                };
            }
            if (std.mem.eql(u8, body, "list")) {
                if (!self.options.expose_schema) {
                    return .{
                        .data = "not found",
                        .status_code = 404,
                        .status_line = skir_client.statusLine(404),
                        .content_type = "text/plain; charset=utf-8",
                    };
                }
                return self.serveReflectedList(allocator);
            }

            // Parse colon or JSON request
            const first = if (body.len > 0) body[0] else ' ';
            var registered: RegisteredMethod = undefined;
            var request_json: []const u8 = "{}";
            var readable = false;

            if (first == '{' or std.ascii.isWhitespace(first)) {
                if (self.options.max_nesting_depth >= 0) {
                    const outer_limit: i32 = if (self.options.max_nesting_depth == std.math.maxInt(i32))
                        std.math.maxInt(i32)
                    else
                        self.options.max_nesting_depth + 1;
                    checkJsonDepth(body, outer_limit) catch |err| {
                        const msg = try std.fmt.allocPrint(allocator, "bad request: {s}", .{@errorName(err)});
                        return simpleBadRequest(msg);
                    };
                }
                const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
                    return simpleBadRequest("bad request: invalid JSON");
                };
                if (parsed.value != .object) return simpleBadRequest("bad request: expected JSON object");
                const obj = parsed.value.object;
                const m_val = obj.get("method") orelse return simpleBadRequest("bad request: missing 'method' field in JSON");
                switch (m_val) {
                    .integer => |n| {
                        registered = self.methods_by_num.get(n) orelse {
                            const msg = try std.fmt.allocPrint(allocator, "bad request: method not found: {d}", .{n});
                            return simpleBadRequest(msg);
                        };
                    },
                    .string => |name| {
                        registered = self.lookupMethodByName(name) catch |err| {
                            const msg = if (err == error.AmbiguousMethodName)
                                try std.fmt.allocPrint(allocator, "bad request: method name '{s}' is ambiguous; use method number instead", .{name})
                            else
                                try std.fmt.allocPrint(allocator, "bad request: method not found: {s}", .{name});
                            return simpleBadRequest(msg);
                        };
                    },
                    else => return simpleBadRequest("bad request: 'method' field must be a string or integer"),
                }
                if (!obj.contains("request")) {
                    return simpleBadRequest("bad request: missing 'request' field in JSON");
                }
                request_json = try std.json.Stringify.valueAlloc(allocator, obj.get("request").?, .{});
                readable = true;
            } else {
                var it = std.mem.splitScalar(u8, body, ':');
                const name_s = it.next() orelse return simpleBadRequest("bad request: invalid request format");
                const num_s = it.next() orelse return simpleBadRequest("bad request: invalid request format");
                const fmt_s = it.next() orelse return simpleBadRequest("bad request: invalid request format");
                const rest_start = (name_s.len + 1) + (num_s.len + 1) + fmt_s.len;
                if (rest_start >= body.len or body[rest_start] != ':') {
                    return simpleBadRequest("bad request: invalid request format");
                }
                const raw_req = body[rest_start + 1 ..];
                request_json = if (raw_req.len == 0) "{}" else raw_req;
                readable = std.mem.eql(u8, fmt_s, "readable");

                if (num_s.len == 0) {
                    registered = self.lookupMethodByName(name_s) catch |err| {
                        const msg = if (err == error.AmbiguousMethodName)
                            try std.fmt.allocPrint(allocator, "bad request: method name '{s}' is ambiguous; use method number instead", .{name_s})
                        else
                            try std.fmt.allocPrint(allocator, "bad request: method not found: {s}", .{name_s});
                        return simpleBadRequest(msg);
                    };
                } else {
                    const num = std.fmt.parseInt(i64, num_s, 10) catch {
                        return simpleBadRequest("bad request: can't parse method number");
                    };
                    registered = self.methods_by_num.get(num) orelse {
                        const msg = try std.fmt.allocPrint(allocator, "bad request: method not found: {s}; number: {d}", .{ name_s, num });
                        return simpleBadRequest(msg);
                    };
                }
            }

            const invoke_simple = registered.invoke_simple_fn orelse {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "bad request: streaming method '{s}' requires framed SkirRPC (StreamingRpcClient)",
                    .{registered.method.name},
                );
                return simpleBadRequest(msg);
            };

            self.onCallStart();
            defer self.onCallEnd();

            const raw_timeout = raw_headers.getFirst("skir-timeout") orelse raw_headers.getFirst("grpc-timeout");
            const timeout_ms = framing.parseTimeoutHeader(raw_timeout);
            const deadline_ms: ?i64 = if (timeout_ms) |tms|
                std.time.milliTimestamp() + @as(i64, @intCast(@min(tms, @as(u64, std.math.maxInt(i64) / 2))))
            else
                null;

            var timed_out = std.atomic.Value(bool).init(false);
            const user_headers = try framing.filterIncomingUserHeaders(allocator, raw_headers);
            var call_ctx = CallContext{
                .allocator = allocator,
                .auth = self.initialDefaultAuth(),
                .method = registered.method,
                .method_name = registered.method.name,
                .method_number = registered.method.number,
                .request_headers = user_headers,
                .deadline_ms = deadline_ms,
                .cancel_token = cancel_token,
                .timed_out = &timed_out,
                .peer = peer,
                .authority = authority,
                .protocol = .simple,
                .tls_peer_subject = tls_subject,
            };

            if (self.options.auth_extractor) |extractor| {
                const auth_res = extractor.extract_fn(extractor.ctx, allocator, &call_ctx.request_headers, &call_ctx) catch |err| {
                    const rpc_err = try self.normalizeUnexpectedZigError(err, &call_ctx);
                    out_rpc_code.* = rpc_err.code.asStr();
                    out_rpc_detail.* = if (rpc_err.detail.len > 0) rpc_err.detail else null;
                    return simpleErrorResponse(rpc_err);
                };
                switch (auth_res) {
                    .ok => |a_val| call_ctx.auth = a_val,
                    .rpc_error => |re| {
                        out_rpc_code.* = re.code.asStr();
                        out_rpc_detail.* = if (re.detail.len > 0) re.detail else null;
                        out_resp_headers.* = try re.headers.clone(allocator);
                        return simpleErrorResponse(re);
                    },
                }
            }

            const SimpleTerm = struct {
                srv: *Self,
                reg: RegisteredMethod,
                fn_ptr: *const fn (*Self, *anyopaque, *CallContext, []const u8, bool) anyerror!SimpleExecutionResult,
                req_json: []const u8,
                readable: bool,
                ok_json: ?[]u8 = null,
            };
            var sterm: SimpleTerm = .{
                .srv = self,
                .reg = registered,
                .fn_ptr = invoke_simple,
                .req_json = request_json,
                .readable = readable,
            };

            const term_next: ServerNext(AuthMeta) = .{
                .ctx = @ptrCast(&sterm),
                .call_fn = struct {
                    fn call(raw_s: *anyopaque, cctx: *CallContext) anyerror!?RpcError {
                        const st: *SimpleTerm = @ptrCast(@alignCast(raw_s));
                        const res = try st.fn_ptr(st.srv, st.reg.handler_ctx, cctx, st.req_json, st.readable);
                        switch (res) {
                            .ok_json => |j| {
                                st.ok_json = j;
                                return null;
                            },
                            .rpc_err => |re| return re,
                        }
                    }
                }.call,
            };

            const maybe_err = self.runInterceptorChain(0, &call_ctx, term_next) catch |err|
                try self.normalizeUnexpectedZigError(err, &call_ctx);

            out_resp_headers.* = try call_ctx.response_headers.clone(allocator);

            if (maybe_err) |re| {
                out_rpc_code.* = re.code.asStr();
                out_rpc_detail.* = if (re.detail.len > 0) re.detail else null;
                if (!re.headers.isEmpty()) {
                    out_resp_headers.* = try out_resp_headers.mergedWith(allocator, re.headers);
                }
                return simpleErrorResponse(re);
            }

            return .{
                .data = sterm.ok_json orelse "null",
                .status_code = 200,
                .status_line = skir_client.statusLine(200),
                .content_type = "application/json",
            };
        }

        fn serveReflectedList(self: *const Self, allocator: std.mem.Allocator) !skir_client.RawResponse {
            var entries: std.ArrayList(RegisteredMethod) = .empty;
            var it = self.methods_by_num.valueIterator();
            while (it.next()) |m_ptr| {
                if (!m_ptr.is_builtin) {
                    try entries.append(allocator, m_ptr.*);
                }
            }
            std.sort.pdq(RegisteredMethod, entries.items, {}, struct {
                fn lessThan(_: void, a: RegisteredMethod, b: RegisteredMethod) bool {
                    return a.method.number < b.method.number;
                }
            }.lessThan);

            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(allocator, "{\"methods\":[");
            for (entries.items, 0..) |e, idx| {
                if (idx > 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"method\":");
                try appendJsonEscaped(&out, allocator, e.method.name);
                const meta_str = try std.fmt.allocPrint(
                    allocator,
                    ",\"number\":{d},\"requestStream\":{s},\"responseStream\":{s},\"request\":{s},\"response\":{s}",
                    .{
                        e.method.number,
                        if (e.method.request_stream) "true" else "false",
                        if (e.method.response_stream) "true" else "false",
                        e.req_td_json,
                        e.resp_td_json,
                    },
                );
                try out.appendSlice(allocator, meta_str);
                if (e.method.doc.len > 0) {
                    try out.appendSlice(allocator, ",\"doc\":");
                    try appendJsonEscaped(&out, allocator, e.method.doc);
                }
                try out.append(allocator, '}');
            }
            try out.appendSlice(allocator, "]}");

            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.items, .{});
            const pretty = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{ .whitespace = .indent_2 });
            return .{
                .data = pretty,
                .status_code = 200,
                .status_line = skir_client.statusLine(200),
                .content_type = "application/json",
            };
        }

        // =====================================================================
        // Routing & Error Normalization Helpers
        // =====================================================================

        fn resolveFramedMethod(self: *const Self, allocator: std.mem.Allocator, pathname: []const u8) !RegisteredMethod {
            const suffix: []const u8 = if (std.mem.eql(u8, self.base_path, "/")) blk: {
                if (!std.mem.startsWith(u8, pathname, "/") or pathname.len <= 1) return error.InvalidEndpointPath;
                break :blk pathname[1..];
            } else blk: {
                if (!std.mem.startsWith(u8, pathname, self.base_path)) return error.InvalidEndpointPath;
                const rem = pathname[self.base_path.len..];
                if (!std.mem.startsWith(u8, rem, "/") or rem.len <= 1) return error.InvalidEndpointPath;
                break :blk rem[1..];
            };

            if (std.mem.indexOfScalar(u8, suffix, '/') != null) return error.InvalidEndpointPath;
            const decoded = try skir_client.percentDecodeQuery(allocator, suffix);

            if (std.mem.lastIndexOfScalar(u8, decoded, ':')) |colon_idx| {
                const num_part = decoded[colon_idx + 1 ..];
                const num = std.fmt.parseInt(i64, num_part, 10) catch return error.InvalidMethodNumber;
                return self.methods_by_num.get(num) orelse return error.MethodNotFound;
            }

            if (std.fmt.parseInt(i64, decoded, 10)) |num| {
                return self.methods_by_num.get(num) orelse return error.MethodNotFound;
            } else |_| {
                return self.lookupMethodByName(decoded);
            }
        }

        fn lookupMethodByName(self: *const Self, name: []const u8) !RegisteredMethod {
            var found: ?RegisteredMethod = null;
            var it = self.methods_by_num.valueIterator();
            while (it.next()) |m_ptr| {
                if (std.mem.eql(u8, m_ptr.method.name, name)) {
                    if (found != null) return error.AmbiguousMethodName;
                    found = m_ptr.*;
                }
            }
            return found orelse error.MethodNotFound;
        }

        fn isHealthHttpPath(self: *const Self, pathname: []const u8) bool {
            if (std.mem.eql(u8, pathname, "/healthz")) return true;
            if (!std.mem.eql(u8, self.base_path, "/") and
                std.mem.startsWith(u8, pathname, self.base_path) and
                std.mem.eql(u8, pathname[self.base_path.len..], "/healthz"))
            {
                return true;
            }
            return false;
        }

        fn matchesBasePath(self: *const Self, pathname: []const u8) bool {
            if (std.mem.eql(u8, self.base_path, "/")) {
                return std.mem.eql(u8, pathname, "/");
            }
            if (std.mem.eql(u8, pathname, self.base_path)) return true;
            if (pathname.len == self.base_path.len + 1 and
                std.mem.startsWith(u8, pathname, self.base_path) and
                pathname[pathname.len - 1] == '/')
            {
                return true;
            }
            return false;
        }

        fn initialDefaultAuth(self: *const Self) AuthMeta {
            if (AuthMeta == void) return {};
            if (self.options.default_auth) |da| return da;
            return undefined;
        }

        fn normalizeUnexpectedZigError(self: *const Self, err: anyerror, call_ctx: *const CallContext) !RpcError {
            if (call_ctx.timed_out.load(.acquire)) {
                return RpcError.initOwned(call_ctx.allocator, .deadline_exceeded, "Deadline exceeded");
            }
            if (call_ctx.cancel_token.isCancelled()) {
                return RpcError.initOwned(call_ctx.allocator, .cancelled, "Call cancelled");
            }
            return self.normalizeUnknownMessage(@errorName(err), call_ctx);
        }

        fn normalizeUnknownMessage(self: *const Self, raw_msg: []const u8, call_ctx: *const CallContext) !RpcError {
            const info: ErrorInfo = .{
                .method = call_ctx.method,
                .error_message = raw_msg,
                .context = call_ctx,
                .rpc_error = null,
            };
            if (self.options.error_logger) |logger| {
                logger(&info);
            }
            const can_send = if (self.options.can_send_unknown_error_message_fn) |pred|
                pred(&info)
            else
                self.options.can_send_unknown_error_message;

            const msg = if (can_send)
                try std.fmt.allocPrint(call_ctx.allocator, "server error: {s}", .{raw_msg})
            else
                try call_ctx.allocator.dupe(u8, "internal server error");

            return .{
                .code = .internal,
                .status_code = 500,
                .message = msg,
                ._owns_message = true,
            };
        }
    };
}

fn normalizeBasePath(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "/")) {
        return allocator.dupe(u8, "/");
    }
    const no_trailing = std.mem.trimRight(u8, trimmed, "/");
    if (no_trailing.len == 0) return allocator.dupe(u8, "/");
    if (no_trailing[0] == '/') {
        return allocator.dupe(u8, no_trailing);
    }
    return std.fmt.allocPrint(allocator, "/{s}", .{no_trailing});
}

fn extractServiceQueryParam(allocator: std.mem.Allocator, raw_query: []const u8) []const u8 {
    if (raw_query.len == 0) return "";
    var it = std.mem.splitScalar(u8, raw_query, '&');
    while (it.next()) |pair| {
        if (std.mem.startsWith(u8, pair, "service=")) {
            return skir_client.percentDecodeQuery(allocator, pair["service=".len..]) catch "";
        }
    }
    return "";
}

fn serviceErrorToOwnedRpcError(allocator: std.mem.Allocator, se: ServiceError) !RpcError {
    const http_code = se.status_code.asU16();
    const code = RpcErrorCode.fromHttpStatus(http_code);
    const msg_src = if (se.message.len > 0) se.message else skir_client.httpStatusText(se.status_code);
    return .{
        .status_code = http_code,
        .code = code,
        .message = try allocator.dupe(u8, msg_src),
        ._owns_message = true,
    };
}

fn simpleBadRequest(msg: []const u8) skir_client.RawResponse {
    return .{
        .data = msg,
        .status_code = 400,
        .status_line = skir_client.statusLine(400),
        .content_type = "text/plain; charset=utf-8",
    };
}

fn simpleErrorResponse(re: RpcError) skir_client.RawResponse {
    const http_status: u16 = if (re.code != .unknown)
        re.code.toHttpStatus()
    else if (re.status_code >= 400 and re.status_code < 600)
        re.status_code
    else
        re.code.toHttpStatus();
    const msg = if (re.message.len > 0) re.message else re.code.asStr();
    return .{
        .data = msg,
        .status_code = http_status,
        .status_line = skir_client.statusLine(http_status),
        .content_type = "text/plain; charset=utf-8",
    };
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

fn checkJsonDepth(json_code: []const u8, max_nesting_depth: i32) !void {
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
