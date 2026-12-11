const std = @import("std");
const depth_mod = @import("depth.zig");
const method_mod = @import("method.zig");
const rpc_error_mod = @import("rpc_error.zig");
const serializer_mod = @import("serializer.zig");
const type_descriptor = @import("type_descriptor.zig");

const SerializeFormat = serializer_mod.SerializeFormat;
const Method = method_mod.Method;
const RpcError = rpc_error_mod.RpcError;
const RpcErrorCode = rpc_error_mod.RpcErrorCode;

/// The raw HTTP response returned by `Service.handleRequest`.
///
/// Pass these fields directly to your HTTP framework's response writer.
pub const RawResponse = struct {
    /// Response body to write as-is in your HTTP handler.
    data: []const u8,
    /// HTTP status code (for example: 200, 400, 404, 500).
    status_code: u16,
    /// Full HTTP/1.1 status line to write as-is when speaking raw HTTP.
    status_line: []const u8,
    /// Value to use for the `Content-Type` response header.
    content_type: []const u8,

    fn okJson(data: []const u8) RawResponse {
        return .{
            .data = data,
            .status_code = 200,
            .status_line = statusLine(200),
            .content_type = "application/json",
        };
    }

    fn okHtml(data: []const u8) RawResponse {
        return .{
            .data = data,
            .status_code = 200,
            .status_line = statusLine(200),
            .content_type = "text/html; charset=utf-8",
        };
    }

    fn badRequest(msg: []const u8) RawResponse {
        return .{
            .data = msg,
            .status_code = 400,
            .status_line = statusLine(400),
            .content_type = "text/plain; charset=utf-8",
        };
    }

    fn notFound(msg: []const u8) RawResponse {
        return .{
            .data = msg,
            .status_code = 404,
            .status_line = statusLine(404),
            .content_type = "text/plain; charset=utf-8",
        };
    }

    fn serverError(msg: []const u8, status_code: u16) RawResponse {
        return .{
            .data = msg,
            .status_code = status_code,
            .status_line = statusLine(status_code),
            .content_type = "text/plain; charset=utf-8",
        };
    }
};

/// An HTTP error status code (4xx or 5xx).
pub const HttpErrorCode = enum(u16) {
    _400_BadRequest = 400,
    _401_Unauthorized = 401,
    _402_PaymentRequired = 402,
    _403_Forbidden = 403,
    _404_NotFound = 404,
    _405_MethodNotAllowed = 405,
    _406_NotAcceptable = 406,
    _407_ProxyAuthenticationRequired = 407,
    _408_RequestTimeout = 408,
    _409_Conflict = 409,
    _410_Gone = 410,
    _411_LengthRequired = 411,
    _412_PreconditionFailed = 412,
    _413_ContentTooLarge = 413,
    _414_UriTooLong = 414,
    _415_UnsupportedMediaType = 415,
    _416_RangeNotSatisfiable = 416,
    _417_ExpectationFailed = 417,
    _418_ImATeapot = 418,
    _421_MisdirectedRequest = 421,
    _422_UnprocessableContent = 422,
    _423_Locked = 423,
    _424_FailedDependency = 424,
    _425_TooEarly = 425,
    _426_UpgradeRequired = 426,
    _428_PreconditionRequired = 428,
    _429_TooManyRequests = 429,
    _431_RequestHeaderFieldsTooLarge = 431,
    _451_UnavailableForLegalReasons = 451,
    _500_InternalServerError = 500,
    _501_NotImplemented = 501,
    _502_BadGateway = 502,
    _503_ServiceUnavailable = 503,
    _504_GatewayTimeout = 504,
    _505_HttpVersionNotSupported = 505,
    _506_VariantAlsoNegotiates = 506,
    _507_InsufficientStorage = 507,
    _508_LoopDetected = 508,
    _510_NotExtended = 510,
    _511_NetworkAuthenticationRequired = 511,

    /// Returns the numeric HTTP status code.
    pub fn asU16(self: HttpErrorCode) u16 {
        return @intFromEnum(self);
    }
};

// =============================================================================
// MethodResult, ServiceError, and MethodErrorInfo
// =============================================================================

/// Result returned by your method implementation in `Service`.
///
/// - `.ok`: successful method result.
/// - `.rpc_error`: structured client-facing `RpcError` (mapped to HTTP status via
///   `err.code.toHttpStatus()` and never masked by `can_send_unknown_error_message`).
/// - `.service_error`: legacy HTTP status error (`Deprecated`: prefer `.rpc_error`).
/// - `.unknown_error`: unexpected internal error; returned as HTTP 500 and masked
///   unless `setCanSendUnknownErrorMessage` / `setCanSendUnknownErrorMessageFn` permits.
pub fn MethodResult(comptime T: type) type {
    return union(enum) {
        ok: T,
        rpc_error: RpcError,
        service_error: ServiceError,
        unknown_error: []const u8,
    };
}

/// Deprecated: Use `RpcError` (returned via `.rpc_error` in `MethodResult`) instead.
///
/// Return this from a method implementation to control the HTTP error response
/// sent to the client.
///
/// Any method result returned as `.unknown_error` is treated as an internal
/// server error (HTTP 500). The message from unknown errors is only exposed to
/// the client when `setCanSendUnknownErrorMessage` or
/// `setCanSendUnknownErrorMessageFn` allows it.
pub const ServiceError = struct {
    /// HTTP status code to send to the client.
    status_code: HttpErrorCode,
    /// Message to send in the response body.
    ///
    /// If this is empty, the runtime falls back to the standard status text
    /// for `status_code`.
    message: []const u8,
};

/// Context passed to `Service` error hooks (`setErrorLogger` and
/// `setCanSendUnknownErrorMessageFn`).
///
/// See `Service` for documentation on the `Meta` type parameter.
pub fn MethodErrorInfo(comptime Meta: type) type {
    return struct {
        /// Name of the method being invoked.
        method_name: []const u8,
        /// The `Meta` value supplied to `handleRequest` for this invocation.
        meta: Meta,
        /// Error message returned by the method or runtime.
        error_message: []const u8,
        /// Present only when the error is a legacy `ServiceError`.
        service_error: ?ServiceError = null,
        /// Present only when the error is a structured `RpcError`.
        rpc_error: ?RpcError = null,
    };
}

const DEFAULT_STUDIO_APP_JS_URL = "https://cdn.jsdelivr.net/npm/skir-studio/dist/skir-studio-standalone.js";

fn InvokeOutcome(comptime Meta: type) type {
    _ = Meta;
    return union(enum) {
        ok_json: []const u8,
        rpc_error: RpcError,
        service_error: ServiceError,
        unknown_error: []const u8,
    };
}

fn MethodEntry(comptime Meta: type) type {
    return struct {
        name: []const u8,
        number: i64,
        doc: []const u8,
        request_type_descriptor_json: []const u8,
        response_type_descriptor_json: []const u8,
        invoke_ctx: *anyopaque,
        invoke_fn: *const fn (*anyopaque, std.mem.Allocator, []const u8, bool, i32, bool, Meta) anyerror!InvokeOutcome(Meta),
        destroy_ctx_fn: *const fn (std.mem.Allocator, *anyopaque) void,
    };
}

/// Framework-agnostic SkirRPC dispatcher for embedding unary JSON RPCs into an
/// existing HTTP/1.1 server, router, or serverless handler.
/// For a standalone HTTP/2 + streaming server, see `RpcServer` in `skir_rpc`.
///
/// Usage: call `.addMethod(...)` to register unary `Method` descriptors, then
/// mount the service on your HTTP framework (e.g. `httpz`, `zap`, `std.http.Server`)
/// by calling `.handleRequest(allocator, body, meta)` and forwarding the
/// returned `RawResponse`.
///
/// ## Handling Request Metadata
///
/// The `Meta` type parameter specifies what metadata (application state,
/// authentication, headers, etc.) your method implementations receive. There are
/// two approaches:
///
/// ### Approach 1: Pass your framework's request type directly
///
/// Set `Meta` to your framework's request pointer (or a struct wrapping your
/// app state and `*httpz.Request`). All method implementations receive the full
/// framework request object:
///
/// ```zig
/// var service = try skir_client.Service(*httpz.Request).init(allocator);
/// defer service.deinit();
/// _ = try service.addMethod(service_mod.get_user_method(), getUserImpl);
/// ```
///
/// ### Approach 2: Use a simplified custom metadata type
///
/// Set `Meta` to a minimal application struct containing only what your service
/// needs, and extract that struct from the HTTP request before calling
/// `handleRequest`:
///
/// ```zig
/// const RequestMeta = struct {
///     store: *UserStore,
///     is_admin: bool,
/// };
///
/// fn deleteUser(
///     allocator: std.mem.Allocator,
///     req: service_mod.DeleteUserRequest,
///     meta: RequestMeta,
/// ) skir_client.MethodResult(service_mod.DeleteUserResponse) {
///     _ = allocator;
///     if (!meta.is_admin) {
///         return .{ .rpc_error = skir_client.RpcError.init(.permission_denied, "Forbidden") };
///     }
///     // ...
/// }
/// ```
///
/// This approach decouples your service handlers from the HTTP framework,
/// making them trivial to unit test without mocking framework request objects.
///
/// ## Embedded `Service` (`skir_client`) vs Standalone `RpcServer` (`skir_rpc`)
///
/// Both `Service` and `RpcServer` (from the `skir_rpc` package) register the
/// same generated `Method` descriptors, route by stable method numbers, and
/// expose built-in `?list` reflection and the interactive `?studio` Skir Studio
/// web UI. `RpcServer` is an unconditional wire superset of `Service`: existing
/// `SimpleRpcClient` / `ServiceClient` callers continue to work unchanged
/// against an `RpcServer`, and `ServiceError` returned inside handlers is
/// automatically translated.
///
/// When to use which:
/// - **Use `Service` (`skir_client`)** when you want a zero-C-dependency,
///   framework-agnostic dispatcher (`handleRequest(allocator, body, meta) -> !RawResponse`)
///   that embeds into an existing HTTP/1.1 app or router and you only need
///   unary JSON RPCs.
/// - **Use `RpcServer` (`skir_rpc`)** when you want a standalone single-port
///   HTTP/2 + HTTP/1.1 server offering gRPC feature parity: unary,
///   response-streaming, request-streaming, and bidirectional-streaming RPCs
///   (for `StreamingRpcClient`), 5-byte length-prefixed `application/skir`
///   framing, message compression (`gzip`/`deflate`), deadlines & cooperative
///   cancellation, interceptors, initial/trailing headers, structured `RpcError`
///   details, TLS/mTLS, built-in health checking (`Check`/`Watch`/`/healthz`),
///   and graceful `GOAWAY` connection draining.
pub fn Service(comptime Meta: type) type {
    return struct {
        const Self = @This();
        const Entry = MethodEntry(Meta);
        const ErrorInfo = MethodErrorInfo(Meta);

        allocator: std.mem.Allocator,
        keep_unrecognized_values: bool,
        max_nesting_depth: i32,
        can_send_unknown_error_message_fn: *const fn (*const ErrorInfo) bool,
        error_logger_fn: *const fn (*const ErrorInfo) void,
        studio_app_js_url: []const u8,
        expose_schema: bool,
        by_num: std.AutoHashMap(i64, Entry),

        /// Creates a service instance with safe defaults.
        ///
        /// Defaults:
        /// - unknown error messages are not exposed to clients (`false`).
        /// - unrecognized schema values are dropped while decoding requests (`false`).
        /// - the built-in Studio page uses the CDN-hosted JavaScript bundle.
        pub fn init(allocator: std.mem.Allocator) !Self {
            return .{
                .allocator = allocator,
                .keep_unrecognized_values = false,
                .max_nesting_depth = 128,
                .can_send_unknown_error_message_fn = defaultCanSendUnknownErrorMessage(Meta),
                .error_logger_fn = defaultErrorLogger(Meta),
                .studio_app_js_url = try allocator.dupe(u8, DEFAULT_STUDIO_APP_JS_URL),
                .expose_schema = true,
                .by_num = std.AutoHashMap(i64, Entry).init(allocator),
            };
        }

        /// Controls whether request decoding keeps unrecognized schema fields
        /// and enum variants.
        ///
        /// **WARNING:** Only enable this for data from trusted sources. Malicious
        /// actors could inject fields with IDs not yet defined in your schema. If
        /// you preserve this data and later define those IDs in a future schema
        /// version, the injected data could be deserialized as valid fields,
        /// leading to security vulnerabilities or data corruption.
        ///
        /// Defaults to `false`.
        pub fn setKeepUnrecognizedValues(self: *Self, keep: bool) *Self {
            self.keep_unrecognized_values = keep;
            return self;
        }

        /// Maximum allowed container nesting depth when deserializing incoming
        /// request payloads.
        ///
        /// Setting a non-negative limit protects the server from denial-of-service
        /// attacks (such as stack overflow) caused by maliciously crafted, deeply
        /// nested JSON payloads. Requests exceeding this limit are rejected with
        /// HTTP 400 before recursive parsing occurs.
        ///
        /// Negative values disable the check. Defaults to `128`.
        pub fn setMaxNestingDepth(self: *Self, max_nesting_depth: i32) *Self {
            self.max_nesting_depth = max_nesting_depth;
            return self;
        }

        /// Sets a fixed policy for exposing unknown (non-`RpcError`,
        /// non-`ServiceError`) error messages to the client.
        ///
        /// `false` (default) masks unexpected errors as `"server error"` with
        /// HTTP status 500 to prevent leaking sensitive internal details.
        pub fn setCanSendUnknownErrorMessage(self: *Self, can: bool) *Self {
            if (can) {
                self.can_send_unknown_error_message_fn = alwaysTrueCanSend(Meta);
            } else {
                self.can_send_unknown_error_message_fn = alwaysFalseCanSend(Meta);
            }
            return self;
        }

        /// Sets a per-request predicate for exposing unknown error messages
        /// (for example, sending internal error details only when `meta.is_admin` is true).
        pub fn setCanSendUnknownErrorMessageFn(self: *Self, f: *const fn (*const ErrorInfo) bool) *Self {
            self.can_send_unknown_error_message_fn = f;
            return self;
        }

        /// Installs an error logger callback.
        ///
        /// Invoked whenever a handler returns `.rpc_error`, `.service_error`, or
        /// `.unknown_error`. The default logger prints a one-line message to stderr.
        pub fn setErrorLogger(self: *Self, logger: *const fn (*const ErrorInfo) void) *Self {
            self.error_logger_fn = logger;
            return self;
        }

        /// Overrides the JavaScript URL used by the built-in `?studio` endpoint.
        ///
        /// Skir Studio is a browser UI for exploring and testing your SkirRPC service.
        /// Only used when `expose_schema` is `true` (the default). The default value
        /// points to the CDN-hosted standalone bundle.
        pub fn setStudioAppJsUrl(self: *Self, url: []const u8) !*Self {
            const duped = try self.allocator.dupe(u8, url);
            self.allocator.free(self.studio_app_js_url);
            self.studio_app_js_url = duped;
            return self;
        }

        /// Controls whether to expose the service's method signatures and schema
        /// via the `?list` endpoint and the `?studio` (or empty query) Skir Studio
        /// web UI.
        ///
        /// Set to `false` in production if you do not want clients to inspect your
        /// service's schema or access Skir Studio. When `false`, requests to
        /// `?list`, `?studio`, or an empty query return HTTP 404 (`"not found"`).
        ///
        /// Defaults to `true`.
        pub fn setExposeSchema(self: *Self, expose: bool) *Self {
            self.expose_schema = expose;
            return self;
        }

        /// Registers one unary method implementation.
        ///
        /// `method` must be a `skir_client.Method(Req, Resp)` value, typically
        /// returned by a generated method accessor. Streaming method descriptors
        /// are rejected at compile time (use `skir_rpc.RpcServer` for streaming).
        ///
        /// `impl_fn` receives three arguments:
        /// - the allocator for request-scoped allocations,
        /// - the deserialized request value,
        /// - the `Meta` value passed to `handleRequest`.
        ///
        /// Returns `error.DuplicateMethodNumber` if the method number is
        /// already registered.
        pub fn addMethod(
            self: *Self,
            method: anytype,
            impl_fn: *const fn (
                std.mem.Allocator,
                @TypeOf(method).Req,
                Meta,
            ) MethodResult(@TypeOf(method).Resp),
        ) !*Self {
            const M = @TypeOf(method);
            comptime {
                const flags = method_mod.methodStreamingFlags(M);
                if (flags.request_stream or flags.response_stream) {
                    @compileError("Service.addMethod only supports unary Method descriptors; use skir_rpc.RpcServer for streaming RPCs");
                }
            }
            const Req = M.Req;
            const Resp = M.Resp;
            const number: i64 = method.number;
            if (self.by_num.contains(number)) {
                return error.DuplicateMethodNumber;
            }

            const BoundHandler = struct {
                req_ser: serializer_mod.Serializer(Req),
                resp_ser: serializer_mod.Serializer(Resp),
                fn_ptr: *const fn (std.mem.Allocator, Req, Meta) MethodResult(Resp),
            };

            const bound = try self.allocator.create(BoundHandler);
            errdefer self.allocator.destroy(bound);
            bound.* = .{
                .req_ser = method.request_serializer,
                .resp_ser = method.response_serializer,
                .fn_ptr = impl_fn,
            };

            // Perform all fallible allocations before touching the map so
            // that a failure leaves the service in a consistent state.
            const req_td = method.request_serializer.typeDescriptor();
            const req_td_json = try type_descriptor.typeDescriptorToJson(self.allocator, req_td);
            errdefer self.allocator.free(req_td_json);
            const resp_td = method.response_serializer.typeDescriptor();
            const resp_td_json = try type_descriptor.typeDescriptorToJson(self.allocator, resp_td);
            errdefer self.allocator.free(resp_td_json);
            const name_copy = try self.allocator.dupe(u8, method.name);
            errdefer self.allocator.free(name_copy);
            const doc_copy = try self.allocator.dupe(u8, method.doc);
            errdefer self.allocator.free(doc_copy);

            const entry: Entry = .{
                .name = name_copy,
                .number = number,
                .doc = doc_copy,
                .request_type_descriptor_json = req_td_json,
                .response_type_descriptor_json = resp_td_json,
                .invoke_ctx = @ptrCast(bound),
                .invoke_fn = struct {
                    fn invoke(
                        raw_ctx: *anyopaque,
                        allocator: std.mem.Allocator,
                        request_json: []const u8,
                        keep_unrecognized: bool,
                        max_nesting_depth: i32,
                        readable: bool,
                        meta: Meta,
                    ) anyerror!InvokeOutcome(Meta) {
                        const b: *const BoundHandler = @ptrCast(@alignCast(raw_ctx));
                        const req = serializerDeserialize(
                            Req,
                            b.req_ser,
                            allocator,
                            request_json,
                            keep_unrecognized,
                            max_nesting_depth,
                        ) catch |err| {
                            const msg = try std.fmt.allocPrint(allocator, "bad request: can't parse JSON: {s}", .{@errorName(err)});
                            return .{ .service_error = .{
                                .status_code = ._400_BadRequest,
                                .message = msg,
                            } };
                        };

                        switch (b.fn_ptr(allocator, req, meta)) {
                            .ok => |resp| {
                                const fmt: SerializeFormat = if (readable) .readableJson else .denseJson;
                                const response_json = try b.resp_ser.serialize(allocator, resp, .{ .format = fmt });
                                return .{ .ok_json = response_json };
                            },
                            .rpc_error => |rpc_err| return .{ .rpc_error = rpc_err },
                            .service_error => |svc| return .{ .service_error = svc },
                            .unknown_error => |m| return .{ .unknown_error = m },
                        }
                    }
                }.invoke,
                .destroy_ctx_fn = struct {
                    fn destroy(a: std.mem.Allocator, raw_ctx: *anyopaque) void {
                        const b: *BoundHandler = @ptrCast(@alignCast(raw_ctx));
                        a.destroy(b);
                    }
                }.destroy,
            };

            try self.by_num.put(number, entry);
            return self;
        }

        /// Releases service-owned resources.
        ///
        /// Call once when the service is no longer used.
        pub fn deinit(self: *Self) void {
            var by_num_it = self.by_num.iterator();
            while (by_num_it.next()) |kv| {
                const e = kv.value_ptr.*;
                e.destroy_ctx_fn(self.allocator, e.invoke_ctx);
                self.allocator.free(e.name);
                self.allocator.free(e.doc);
                self.allocator.free(e.request_type_descriptor_json);
                self.allocator.free(e.response_type_descriptor_json);
            }
            self.by_num.deinit();
            self.allocator.free(self.studio_app_js_url);
        }

        /// Parses and dispatches a raw HTTP/1.1 unary RPC request body.
        ///
        /// `meta` is the `Meta` value for this specific HTTP request. Build it
        /// from your framework request object before calling into the Skir runtime.
        ///
        /// The value passed to `body` must depend on the HTTP verb:
        /// - For `POST` requests, pass the raw request body text.
        /// - For `GET` requests, pass the percent-decoded query payload (use
        ///   `getPercentDecodedQueryFromUrl` to extract it from the request target).
        ///
        /// Integration pattern:
        /// ```zig
        /// var request_arena = std.heap.ArenaAllocator.init(allocator);
        /// defer request_arena.deinit();
        /// const request_allocator = request_arena.allocator();
        ///
        /// const raw_response = try service.handleRequest(request_allocator, body_for_service, meta);
        /// // Write raw_response.status_code, raw_response.content_type, and raw_response.data
        /// ```
        pub fn handleRequest(
            self: *const Self,
            allocator: std.mem.Allocator,
            body: []const u8,
            meta: Meta,
        ) !RawResponse {
            if (std.mem.eql(u8, body, "") or std.mem.eql(u8, body, "studio")) {
                if (!self.expose_schema) {
                    return RawResponse.notFound("not found");
                }
                return serveStudio(allocator, self.studio_app_js_url);
            }
            if (std.mem.eql(u8, body, "list")) {
                if (!self.expose_schema) {
                    return RawResponse.notFound("not found");
                }
                return self.serveList(allocator);
            }

            const first = if (body.len > 0) body[0] else ' ';
            if (first == '{' or std.ascii.isWhitespace(first)) {
                return self.handleJsonRequest(allocator, body, meta);
            }
            return self.handleColonRequest(allocator, body, meta);
        }

        const NameLookup = union(enum) {
            found: Entry,
            not_found,
            ambiguous,
        };

        fn lookupByName(self: *const Self, name: []const u8) NameLookup {
            var matched: ?Entry = null;
            var it = self.by_num.valueIterator();
            while (it.next()) |entry_ptr| {
                if (std.mem.eql(u8, entry_ptr.name, name)) {
                    if (matched != null) return .ambiguous;
                    matched = entry_ptr.*;
                }
            }
            if (matched) |e| return .{ .found = e };
            return .not_found;
        }

        fn serveList(self: *const Self, allocator: std.mem.Allocator) !RawResponse {
            const entries = try allocator.alloc(Entry, self.by_num.count());
            defer allocator.free(entries);

            var i: usize = 0;
            var it = self.by_num.valueIterator();
            while (it.next()) |entry_ptr| : (i += 1) {
                entries[i] = entry_ptr.*;
            }
            std.sort.pdq(Entry, entries, {}, struct {
                fn lessThan(_: void, lhs: Entry, rhs: Entry) bool {
                    return lhs.number < rhs.number;
                }
            }.lessThan);

            var out = std.ArrayList(u8).empty;
            defer out.deinit(allocator);

            try out.appendSlice(allocator, "{\"methods\":[");
            for (entries, 0..) |e, idx| {
                if (idx != 0) try out.append(allocator, ',');
                try out.appendSlice(allocator, "{\"method\":");
                try appendJsonString(&out, allocator, e.name);
                const num_str = try std.fmt.allocPrint(allocator, ",\"number\":{d}", .{e.number});
                defer allocator.free(num_str);
                try out.appendSlice(allocator, num_str);
                try out.appendSlice(allocator, ",\"request\":");
                try appendRawJsonOrNull(&out, allocator, e.request_type_descriptor_json);
                try out.appendSlice(allocator, ",\"response\":");
                try appendRawJsonOrNull(&out, allocator, e.response_type_descriptor_json);
                if (e.doc.len > 0) {
                    try out.appendSlice(allocator, ",\"doc\":");
                    try appendJsonString(&out, allocator, e.doc);
                }
                try out.append(allocator, '}');
            }
            try out.appendSlice(allocator, "]}");

            // Re-serialize with pretty-print so the whole response is uniformly
            // indented (the type-descriptor sub-blobs are already pretty JSON).
            const compact = try out.toOwnedSlice(allocator);
            defer allocator.free(compact);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, compact, .{});
            defer parsed.deinit();
            const pretty = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{ .whitespace = .indent_2 });

            return RawResponse.okJson(pretty);
        }

        fn handleJsonRequest(self: *const Self, allocator: std.mem.Allocator, body: []const u8, meta: Meta) !RawResponse {
            if (self.max_nesting_depth >= 0) {
                const outer_limit: i32 = if (self.max_nesting_depth == std.math.maxInt(i32))
                    std.math.maxInt(i32)
                else
                    self.max_nesting_depth + 1;
                depth_mod.expectJsonDepthWithinLimit(body, outer_limit) catch |err| {
                    const msg = try std.fmt.allocPrint(allocator, "bad request: {s}", .{@errorName(err)});
                    return RawResponse.badRequest(msg);
                };
            }
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
                return RawResponse.badRequest(try allocator.dupe(u8, "bad request: invalid JSON"));
            };
            defer parsed.deinit();

            const obj = if (parsed.value == .object) parsed.value.object else {
                return RawResponse.badRequest(try allocator.dupe(u8, "bad request: expected JSON object"));
            };

            const method_val = obj.get("method") orelse {
                return RawResponse.badRequest(try allocator.dupe(u8, "bad request: missing 'method' field in JSON"));
            };

            const entry = switch (method_val) {
                .integer => |n| blk: {
                    break :blk self.by_num.get(n) orelse {
                        const msg = try std.fmt.allocPrint(allocator, "bad request: method not found: {d}", .{n});
                        return RawResponse.badRequest(msg);
                    };
                },
                .string => |name| switch (self.lookupByName(name)) {
                    .found => |e| e,
                    .not_found => {
                        const msg = try std.fmt.allocPrint(allocator, "bad request: method not found: {s}", .{name});
                        return RawResponse.badRequest(msg);
                    },
                    .ambiguous => {
                        const msg = try std.fmt.allocPrint(
                            allocator,
                            "bad request: method name '{s}' is ambiguous; use method number instead",
                            .{name},
                        );
                        return RawResponse.badRequest(msg);
                    },
                },
                else => return RawResponse.badRequest(try allocator.dupe(u8, "bad request: 'method' field must be a string or integer")),
            };

            if (!obj.contains("request")) {
                return RawResponse.badRequest(try allocator.dupe(u8, "bad request: missing 'request' field in JSON"));
            }
            const request_val = obj.get("request").?;
            const request_json = try std.json.Stringify.valueAlloc(allocator, request_val, .{});
            defer allocator.free(request_json);

            return self.invokeEntry(allocator, entry, request_json, self.keep_unrecognized_values, true, meta);
        }

        fn handleColonRequest(self: *const Self, allocator: std.mem.Allocator, body: []const u8, meta: Meta) !RawResponse {
            var it = std.mem.splitScalar(u8, body, ':');
            const name_str = it.next() orelse return RawResponse.badRequest(try allocator.dupe(u8, "bad request: invalid request format"));
            const number_str = it.next() orelse return RawResponse.badRequest(try allocator.dupe(u8, "bad request: invalid request format"));
            const format_str = it.next() orelse return RawResponse.badRequest(try allocator.dupe(u8, "bad request: invalid request format"));
            const rest_start = (name_str.len + 1) + (number_str.len + 1) + format_str.len;
            if (rest_start >= body.len or body[rest_start] != ':') {
                return RawResponse.badRequest(try allocator.dupe(u8, "bad request: invalid request format"));
            }
            const request_json_raw = body[rest_start + 1 ..];

            const request_json = if (request_json_raw.len == 0) "{}" else request_json_raw;
            const entry = if (number_str.len == 0) switch (self.lookupByName(name_str)) {
                .found => |e| e,
                .not_found => {
                    const msg = try std.fmt.allocPrint(allocator, "bad request: method not found: {s}", .{name_str});
                    return RawResponse.badRequest(msg);
                },
                .ambiguous => {
                    const msg = try std.fmt.allocPrint(
                        allocator,
                        "bad request: method name '{s}' is ambiguous; use method number instead",
                        .{name_str},
                    );
                    return RawResponse.badRequest(msg);
                },
            } else blk: {
                const number = std.fmt.parseInt(i64, number_str, 10) catch {
                    return RawResponse.badRequest(try allocator.dupe(u8, "bad request: can't parse method number"));
                };
                break :blk self.by_num.get(number) orelse {
                    const msg = try std.fmt.allocPrint(allocator, "bad request: method not found: {s}; number: {d}", .{ name_str, number });
                    return RawResponse.badRequest(msg);
                };
            };

            const readable = std.mem.eql(u8, format_str, "readable");
            return self.invokeEntry(allocator, entry, request_json, self.keep_unrecognized_values, readable, meta);
        }

        fn invokeEntry(
            self: *const Self,
            allocator: std.mem.Allocator,
            entry: Entry,
            request_json: []const u8,
            keep_unrecognized: bool,
            readable: bool,
            meta: Meta,
        ) !RawResponse {
            const outcome = entry.invoke_fn(entry.invoke_ctx, allocator, request_json, keep_unrecognized, self.max_nesting_depth, readable, meta) catch |err| {
                const msg = try std.fmt.allocPrint(allocator, "{s}", .{@errorName(err)});
                defer allocator.free(msg);
                const info: ErrorInfo = .{
                    .method_name = entry.name,
                    .meta = meta,
                    .error_message = msg,
                    .service_error = null,
                    .rpc_error = null,
                };
                self.error_logger_fn(&info);

                const out_msg = if (self.can_send_unknown_error_message_fn(&info))
                    try std.fmt.allocPrint(allocator, "server error: {s}", .{msg})
                else
                    try allocator.dupe(u8, "server error");
                return RawResponse.serverError(out_msg, 500);
            };

            switch (outcome) {
                .ok_json => |response_json| return RawResponse.okJson(response_json),
                .rpc_error => |rpc_err| {
                    var mutable_err = rpc_err;
                    defer mutable_err.deinit(allocator);
                    const info: ErrorInfo = .{
                        .method_name = entry.name,
                        .meta = meta,
                        .error_message = mutable_err.message,
                        .service_error = null,
                        .rpc_error = mutable_err,
                    };
                    self.error_logger_fn(&info);

                    const http_status: u16 = if (mutable_err.code != .unknown)
                        mutable_err.code.toHttpStatus()
                    else if (mutable_err.status_code >= 400 and mutable_err.status_code < 600)
                        mutable_err.status_code
                    else
                        mutable_err.code.toHttpStatus();

                    const msg = if (mutable_err.message.len == 0)
                        try allocator.dupe(u8, mutable_err.code.asStr())
                    else
                        try allocator.dupe(u8, mutable_err.message);
                    return RawResponse.serverError(msg, http_status);
                },
                .service_error => |svc| {
                    const info: ErrorInfo = .{
                        .method_name = entry.name,
                        .meta = meta,
                        .error_message = svc.message,
                        .service_error = svc,
                        .rpc_error = null,
                    };
                    self.error_logger_fn(&info);
                    const msg = if (svc.message.len == 0)
                        try allocator.dupe(u8, httpStatusText(svc.status_code))
                    else
                        try allocator.dupe(u8, svc.message);
                    return RawResponse.serverError(msg, svc.status_code.asU16());
                },
                .unknown_error => |err_msg| {
                    const info: ErrorInfo = .{
                        .method_name = entry.name,
                        .meta = meta,
                        .error_message = err_msg,
                        .service_error = null,
                        .rpc_error = null,
                    };
                    self.error_logger_fn(&info);
                    const msg = if (self.can_send_unknown_error_message_fn(&info))
                        try std.fmt.allocPrint(allocator, "server error: {s}", .{err_msg})
                    else
                        try allocator.dupe(u8, "server error");
                    return RawResponse.serverError(msg, 500);
                },
            }
        }
    };
}

fn serializerDeserialize(
    comptime Req: type,
    ser: serializer_mod.Serializer(Req),
    allocator: std.mem.Allocator,
    request_json: []const u8,
    keep_unrecognized: bool,
    max_nesting_depth: i32,
) !Req {
    return ser.deserialize(allocator, request_json, .{
        .keepUnrecognizedValues = keep_unrecognized,
        .maxNestingDepth = max_nesting_depth,
    });
}

fn appendRawJsonOrNull(out: *std.ArrayList(u8), allocator: std.mem.Allocator, source: []const u8) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{}) catch {
        try out.appendSlice(allocator, "null");
        return;
    };
    parsed.deinit();
    try out.appendSlice(allocator, source);
}

fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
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

fn serveStudio(allocator: std.mem.Allocator, js_url: []const u8) !RawResponse {
    return RawResponse.okHtml(try studioHtml(allocator, js_url));
}

pub fn studioHtml(allocator: std.mem.Allocator, js_url: []const u8) ![]u8 {
    const safe = try htmlEscapeAttr(allocator, js_url);
    defer allocator.free(safe);
    return std.fmt.allocPrint(
        allocator,
        "<!DOCTYPE html><html>  <head>    <meta charset=\"utf-8\" />    <title>RPC Studio</title>    <link rel=\"icon\" href=\"data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><text y=%22.9em%22 font-size=%2290%22>🐙</text></svg>\">    <script src=\"{s}\"></script>  </head>  <body style=\"margin: 0; padding: 0;\">    <skir-studio-app></skir-studio-app>  </body></html>",
        .{safe},
    );
}

fn htmlEscapeAttr(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '"' => try out.appendSlice(allocator, "&#34;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn statusLine(code: u16) []const u8 {
    return switch (code) {
        200 => "HTTP/1.1 200 OK\r\n",
        204 => "HTTP/1.1 204 No Content\r\n",
        499 => "HTTP/1.1 499 Client Closed Request\r\n",
        else => blk: {
            const parsed = std.meta.intToEnum(HttpErrorCode, code) catch break :blk "HTTP/1.1 500 Internal Server Error\r\n";
            break :blk switch (parsed) {
                ._400_BadRequest => "HTTP/1.1 400 Bad Request\r\n",
                ._401_Unauthorized => "HTTP/1.1 401 Unauthorized\r\n",
                ._402_PaymentRequired => "HTTP/1.1 402 Payment Required\r\n",
                ._403_Forbidden => "HTTP/1.1 403 Forbidden\r\n",
                ._404_NotFound => "HTTP/1.1 404 Not Found\r\n",
                ._405_MethodNotAllowed => "HTTP/1.1 405 Method Not Allowed\r\n",
                ._406_NotAcceptable => "HTTP/1.1 406 Not Acceptable\r\n",
                ._407_ProxyAuthenticationRequired => "HTTP/1.1 407 Proxy Authentication Required\r\n",
                ._408_RequestTimeout => "HTTP/1.1 408 Request Timeout\r\n",
                ._409_Conflict => "HTTP/1.1 409 Conflict\r\n",
                ._410_Gone => "HTTP/1.1 410 Gone\r\n",
                ._411_LengthRequired => "HTTP/1.1 411 Length Required\r\n",
                ._412_PreconditionFailed => "HTTP/1.1 412 Precondition Failed\r\n",
                ._413_ContentTooLarge => "HTTP/1.1 413 Content Too Large\r\n",
                ._414_UriTooLong => "HTTP/1.1 414 URI Too Long\r\n",
                ._415_UnsupportedMediaType => "HTTP/1.1 415 Unsupported Media Type\r\n",
                ._416_RangeNotSatisfiable => "HTTP/1.1 416 Range Not Satisfiable\r\n",
                ._417_ExpectationFailed => "HTTP/1.1 417 Expectation Failed\r\n",
                ._418_ImATeapot => "HTTP/1.1 418 I'm a Teapot\r\n",
                ._421_MisdirectedRequest => "HTTP/1.1 421 Misdirected Request\r\n",
                ._422_UnprocessableContent => "HTTP/1.1 422 Unprocessable Content\r\n",
                ._423_Locked => "HTTP/1.1 423 Locked\r\n",
                ._424_FailedDependency => "HTTP/1.1 424 Failed Dependency\r\n",
                ._425_TooEarly => "HTTP/1.1 425 Too Early\r\n",
                ._426_UpgradeRequired => "HTTP/1.1 426 Upgrade Required\r\n",
                ._428_PreconditionRequired => "HTTP/1.1 428 Precondition Required\r\n",
                ._429_TooManyRequests => "HTTP/1.1 429 Too Many Requests\r\n",
                ._431_RequestHeaderFieldsTooLarge => "HTTP/1.1 431 Request Header Fields Too Large\r\n",
                ._451_UnavailableForLegalReasons => "HTTP/1.1 451 Unavailable For Legal Reasons\r\n",
                ._500_InternalServerError => "HTTP/1.1 500 Internal Server Error\r\n",
                ._501_NotImplemented => "HTTP/1.1 501 Not Implemented\r\n",
                ._502_BadGateway => "HTTP/1.1 502 Bad Gateway\r\n",
                ._503_ServiceUnavailable => "HTTP/1.1 503 Service Unavailable\r\n",
                ._504_GatewayTimeout => "HTTP/1.1 504 Gateway Timeout\r\n",
                ._505_HttpVersionNotSupported => "HTTP/1.1 505 HTTP Version Not Supported\r\n",
                ._506_VariantAlsoNegotiates => "HTTP/1.1 506 Variant Also Negotiates\r\n",
                ._507_InsufficientStorage => "HTTP/1.1 507 Insufficient Storage\r\n",
                ._508_LoopDetected => "HTTP/1.1 508 Loop Detected\r\n",
                ._510_NotExtended => "HTTP/1.1 510 Not Extended\r\n",
                ._511_NetworkAuthenticationRequired => "HTTP/1.1 511 Network Authentication Required\r\n",
            };
        },
    };
}

pub fn httpStatusText(code: HttpErrorCode) []const u8 {
    return switch (code) {
        ._400_BadRequest => "Bad Request",
        ._401_Unauthorized => "Unauthorized",
        ._402_PaymentRequired => "Payment Required",
        ._403_Forbidden => "Forbidden",
        ._404_NotFound => "Not Found",
        ._405_MethodNotAllowed => "Method Not Allowed",
        ._406_NotAcceptable => "Not Acceptable",
        ._407_ProxyAuthenticationRequired => "Proxy Authentication Required",
        ._408_RequestTimeout => "Request Timeout",
        ._409_Conflict => "Conflict",
        ._410_Gone => "Gone",
        ._411_LengthRequired => "Length Required",
        ._412_PreconditionFailed => "Precondition Failed",
        ._413_ContentTooLarge => "Content Too Large",
        ._414_UriTooLong => "URI Too Long",
        ._415_UnsupportedMediaType => "Unsupported Media Type",
        ._416_RangeNotSatisfiable => "Range Not Satisfiable",
        ._417_ExpectationFailed => "Expectation Failed",
        ._418_ImATeapot => "I'm a Teapot",
        ._421_MisdirectedRequest => "Misdirected Request",
        ._422_UnprocessableContent => "Unprocessable Content",
        ._423_Locked => "Locked",
        ._424_FailedDependency => "Failed Dependency",
        ._425_TooEarly => "Too Early",
        ._426_UpgradeRequired => "Upgrade Required",
        ._428_PreconditionRequired => "Precondition Required",
        ._429_TooManyRequests => "Too Many Requests",
        ._431_RequestHeaderFieldsTooLarge => "Request Header Fields Too Large",
        ._451_UnavailableForLegalReasons => "Unavailable For Legal Reasons",
        ._500_InternalServerError => "Internal Server Error",
        ._501_NotImplemented => "Not Implemented",
        ._502_BadGateway => "Bad Gateway",
        ._503_ServiceUnavailable => "Service Unavailable",
        ._504_GatewayTimeout => "Gateway Timeout",
        ._505_HttpVersionNotSupported => "HTTP Version Not Supported",
        ._506_VariantAlsoNegotiates => "Variant Also Negotiates",
        ._507_InsufficientStorage => "Insufficient Storage",
        ._508_LoopDetected => "Loop Detected",
        ._510_NotExtended => "Not Extended",
        ._511_NetworkAuthenticationRequired => "Network Authentication Required",
    };
}

/// Extracts and percent-decodes the query string from a URL.
///
/// Pass the full HTTP request target (e.g. `/myapi?list` or
/// `/myapi?{"method":"GetUser",...}`). The `?` and everything before it are
/// stripped; the remainder is percent-decoded and returned as an owned slice.
///
/// Returns an empty owned slice when the URL has no `?` component. Invalid
/// `%xx` escape sequences are passed through as-is rather than causing an
/// error.
///
/// The caller owns the returned slice and must free it.
///
/// Typical GET request handling:
/// ```zig
/// const body = try skir_client.getPercentDecodedQueryFromUrl(allocator, req.target);
/// defer allocator.free(body);
/// const raw_response = try service.handleRequest(allocator, body, meta);
/// ```
pub fn getPercentDecodedQueryFromUrl(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    const query_start = std.mem.indexOfScalar(u8, url, '?') orelse {
        return allocator.dupe(u8, "");
    };
    const raw_query = url[query_start + 1 ..];
    return percentDecodeQuery(allocator, raw_query);
}

pub fn percentDecodeQuery(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const c = input[i];
        if (c == '%' and i + 2 < input.len) {
            const hi = std.fmt.charToDigit(input[i + 1], 16) catch {
                try out.append(allocator, c);
                continue;
            };
            const lo = std.fmt.charToDigit(input[i + 2], 16) catch {
                try out.append(allocator, c);
                continue;
            };
            try out.append(allocator, @as(u8, @intCast((hi << 4) | lo)));
            i += 2;
        } else {
            try out.append(allocator, c);
        }
    }

    return out.toOwnedSlice(allocator);
}

fn defaultCanSendUnknownErrorMessage(comptime Meta: type) fn (*const MethodErrorInfo(Meta)) bool {
    return struct {
        fn f(_: *const MethodErrorInfo(Meta)) bool {
            return false;
        }
    }.f;
}

fn alwaysTrueCanSend(comptime Meta: type) fn (*const MethodErrorInfo(Meta)) bool {
    return struct {
        fn f(_: *const MethodErrorInfo(Meta)) bool {
            return true;
        }
    }.f;
}

fn alwaysFalseCanSend(comptime Meta: type) fn (*const MethodErrorInfo(Meta)) bool {
    return struct {
        fn f(_: *const MethodErrorInfo(Meta)) bool {
            return false;
        }
    }.f;
}

fn defaultErrorLogger(comptime Meta: type) fn (*const MethodErrorInfo(Meta)) void {
    return struct {
        fn f(info: *const MethodErrorInfo(Meta)) void {
            std.debug.print("skir: error in method {s}: {s}\n", .{ info.method_name, info.error_message });
        }
    }.f;
}

fn apiGuardImpl(_: std.mem.Allocator, req: i32, _: void) MethodResult(i32) {
    return .{ .ok = req };
}

fn compileGuardAddMethod() void {
    const M = Method(i32, i32);
    const method: M = undefined;
    // Verify that Req/Resp aliases work and impl_fn type is correctly inferred.
    _ = @as(
        *const fn (std.mem.Allocator, @TypeOf(method).Req, void) MethodResult(@TypeOf(method).Resp),
        apiGuardImpl,
    );
    // Verify addMethod is present on Service.
    if (!@hasDecl(Service(void), "addMethod")) @compileError("Service.addMethod is missing");
}

test "Service API addMethod compile guard" {
    comptime {
        compileGuardAddMethod();
    }
}

test "getPercentDecodedQueryFromUrl preserves literal plus signs" {
    const alloc = std.testing.allocator;
    const decoded = try getPercentDecodedQueryFromUrl(alloc, "/api?Foo:123::%22a+b%20c%22");
    defer alloc.free(decoded);
    try std.testing.expectEqualStrings("Foo:123::\"a+b c\"", decoded);
}

test "Service handles colon, JSON, optional null request, rpc_error, service_error, unknown_error masking, list, and studio" {
    const alloc = std.testing.allocator;
    const serializers = @import("serializers.zig");

    const TestMeta = struct {
        is_admin: bool = false,
        logged_errors: *usize,
        last_rpc_code: *?RpcErrorCode,
    };

    const echo_method: Method(?[]const u8, []const u8) = .{
        .name = "Echo",
        .number = 101,
        .doc = "Echoes string or handles errors",
        .request_serializer = serializers.optionalSerializer(serializers.stringSerializer()),
        .response_serializer = serializers.stringSerializer(),
    };

    var svc = try Service(TestMeta).init(alloc);
    defer svc.deinit();

    _ = svc.setErrorLogger(struct {
        fn log(info: *const MethodErrorInfo(TestMeta)) void {
            info.meta.logged_errors.* += 1;
            if (info.rpc_error) |re| {
                info.meta.last_rpc_code.* = re.code;
            }
        }
    }.log);

    _ = svc.setCanSendUnknownErrorMessageFn(struct {
        fn canSend(info: *const MethodErrorInfo(TestMeta)) bool {
            return info.meta.is_admin;
        }
    }.canSend);

    _ = try svc.addMethod(echo_method, struct {
        fn handle(a: std.mem.Allocator, req: ?[]const u8, _: TestMeta) MethodResult([]const u8) {
            const s = req orelse return .{ .ok = a.dupe(u8, "<null>") catch unreachable };
            if (std.mem.eql(u8, s, "rpc_deny")) {
                return .{ .rpc_error = RpcError.init(.permission_denied, "custom permission message") };
            }
            if (std.mem.eql(u8, s, "rpc_cancel")) {
                return .{ .rpc_error = RpcError.init(.cancelled, "client cancelled") };
            }
            if (std.mem.eql(u8, s, "svc_err")) {
                return .{ .service_error = .{ .status_code = ._409_Conflict, .message = "legacy conflict" } };
            }
            if (std.mem.eql(u8, s, "secret_crash")) {
                return .{ .unknown_error = "db password leaked" };
            }
            return .{ .ok = a.dupe(u8, s) catch unreachable };
        }
    }.handle);

    // Duplicate method number rejected without leaks:
    try std.testing.expectError(error.DuplicateMethodNumber, svc.addMethod(echo_method, struct {
        fn dup(_: std.mem.Allocator, _: ?[]const u8, _: TestMeta) MethodResult([]const u8) {
            return .{ .ok = "" };
        }
    }.dup));

    var logged: usize = 0;
    var last_code: ?RpcErrorCode = null;
    const user_meta: TestMeta = .{ .is_admin = false, .logged_errors = &logged, .last_rpc_code = &last_code };
    const admin_meta: TestMeta = .{ .is_admin = true, .logged_errors = &logged, .last_rpc_code = &last_code };

    // 1. Studio endpoint
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r1 = try svc.handleRequest(arena.allocator(), "", user_meta);
        try std.testing.expectEqual(@as(u16, 200), r1.status_code);
        try std.testing.expect(std.mem.indexOf(u8, r1.data, "<skir-studio-app>") != null);
    }

    // 2. ?list endpoint
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r2 = try svc.handleRequest(arena.allocator(), "list", user_meta);
        try std.testing.expectEqual(@as(u16, 200), r2.status_code);
        try std.testing.expect(std.mem.indexOf(u8, r2.data, "\"method\": \"Echo\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, r2.data, "\"number\": 101") != null);
    }

    // 3. Colon request (preserving colons inside request JSON!)
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r3 = try svc.handleRequest(arena.allocator(), "Echo:101::\"a:b:c\"", user_meta);
        try std.testing.expectEqual(@as(u16, 200), r3.status_code);
        try std.testing.expectEqualStrings("\"a:b:c\"", r3.data);
    }

    // 4. JSON object request with null request payload (`T?`)
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r4 = try svc.handleRequest(arena.allocator(), "{\"method\":\"Echo\",\"request\":null}", user_meta);
        try std.testing.expectEqual(@as(u16, 200), r4.status_code);
        try std.testing.expectEqualStrings("\"<null>\"", r4.data);
    }

    // 5. Structured RpcError is never masked even when can_send_unknown_error_message is false
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r5 = try svc.handleRequest(arena.allocator(), "Echo:101::\"rpc_deny\"", user_meta);
        try std.testing.expectEqual(@as(u16, 403), r5.status_code);
        try std.testing.expectEqualStrings("custom permission message", r5.data);
        try std.testing.expectEqual(RpcErrorCode.permission_denied, last_code.?);

        const r_cancel = try svc.handleRequest(arena.allocator(), "Echo:101::\"rpc_cancel\"", user_meta);
        try std.testing.expectEqual(@as(u16, 499), r_cancel.status_code);
        try std.testing.expectEqualStrings("client cancelled", r_cancel.data);
    }

    // 6. Legacy ServiceError
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r6 = try svc.handleRequest(arena.allocator(), "Echo:101::\"svc_err\"", user_meta);
        try std.testing.expectEqual(@as(u16, 409), r6.status_code);
        try std.testing.expectEqualStrings("legacy conflict", r6.data);
    }

    // 7. Unknown error masked for non-admin, exposed for admin
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r_masked = try svc.handleRequest(arena.allocator(), "Echo:101::\"secret_crash\"", user_meta);
        try std.testing.expectEqual(@as(u16, 500), r_masked.status_code);
        try std.testing.expectEqualStrings("server error", r_masked.data);

        const r_exposed = try svc.handleRequest(arena.allocator(), "Echo:101::\"secret_crash\"", admin_meta);
        try std.testing.expectEqual(@as(u16, 500), r_exposed.status_code);
        try std.testing.expectEqualStrings("server error: db password leaked", r_exposed.data);
    }

    try std.testing.expectEqual(@as(usize, 5), logged);
}

test "Service enforces max_nesting_depth" {
    const serializers = @import("serializers.zig");
    const alloc = std.testing.allocator;
    const Nested = []const []const []const u8;
    const nested_ser = serializers.arraySerializer(serializers.arraySerializer(serializers.stringSerializer()));
    const nested_method: Method(Nested, Nested) = .{
        .name = "Nested",
        .number = 9001,
        .request_serializer = nested_ser,
        .response_serializer = nested_ser,
        .doc = "",
    };

    var svc = try Service(void).init(alloc);
    defer svc.deinit();
    _ = svc.setMaxNestingDepth(2);
    _ = try svc.addMethod(nested_method, struct {
        fn handle(_: std.mem.Allocator, req: Nested, _: void) MethodResult(Nested) {
            return .{ .ok = req };
        }
    }.handle);

    // At limit (depth 2) — colon & JSON object
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r1 = try svc.handleRequest(arena.allocator(), "Nested:9001::[[\"a\"]]", {});
        try std.testing.expectEqual(@as(u16, 200), r1.status_code);
        const r2 = try svc.handleRequest(arena.allocator(), "{\"method\":\"Nested\",\"request\":[[\"a\"]]}", {});
        try std.testing.expectEqual(@as(u16, 200), r2.status_code);
    }

    // Above limit (depth 3) — colon & JSON object
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r3 = try svc.handleRequest(arena.allocator(), "Nested:9001::[[[\"a\"]]]", {});
        try std.testing.expectEqual(@as(u16, 400), r3.status_code);
        const r4 = try svc.handleRequest(arena.allocator(), "{\"method\":\"Nested\",\"request\":[[[\"a\"]]]}", {});
        try std.testing.expectEqual(@as(u16, 400), r4.status_code);
    }
}

test "Service expose_schema option controls list, studio, and empty query" {
    const serializers = @import("serializers.zig");
    const alloc = std.testing.allocator;
    const echo_method: Method([]const u8, []const u8) = .{
        .name = "Echo",
        .number = 9002,
        .request_serializer = serializers.stringSerializer(),
        .response_serializer = serializers.stringSerializer(),
        .doc = "",
    };

    // Default (true): list, studio, and empty query return 200.
    {
        var svc = try Service(void).init(alloc);
        defer svc.deinit();
        _ = try svc.addMethod(echo_method, struct {
            fn handle(_: std.mem.Allocator, req: []const u8, _: void) MethodResult([]const u8) {
                return .{ .ok = req };
            }
        }.handle);

        for ([_][]const u8{ "list", "studio", "" }) |body| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const resp = try svc.handleRequest(arena.allocator(), body, {});
            try std.testing.expectEqual(@as(u16, 200), resp.status_code);
        }
    }

    // expose_schema = false: list, studio, and empty query return 404; RPC calls still return 200.
    {
        var svc = try Service(void).init(alloc);
        defer svc.deinit();
        _ = svc.setExposeSchema(false);
        _ = try svc.addMethod(echo_method, struct {
            fn handle(_: std.mem.Allocator, req: []const u8, _: void) MethodResult([]const u8) {
                return .{ .ok = req };
            }
        }.handle);

        for ([_][]const u8{ "list", "studio", "" }) |body| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const resp = try svc.handleRequest(arena.allocator(), body, {});
            try std.testing.expectEqual(@as(u16, 404), resp.status_code);
            try std.testing.expectEqualStrings("text/plain; charset=utf-8", resp.content_type);
            try std.testing.expectEqualStrings("not found", resp.data);
        }

        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const rpc_resp = try svc.handleRequest(arena.allocator(), "Echo:9002::\"hello\"", {});
        try std.testing.expectEqual(@as(u16, 200), rpc_resp.status_code);
        try std.testing.expectEqualStrings("\"hello\"", rpc_resp.data);
    }
}
