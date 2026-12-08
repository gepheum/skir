const std = @import("std");
const rpc_error_mod = @import("rpc_error.zig");
const serializer_mod = @import("serializer.zig");

const Method = serializer_mod.Method;
const RpcErrorCode = rpc_error_mod.RpcErrorCode;

pub const RpcError = rpc_error_mod.RpcError;
pub const RpcResult = rpc_error_mod.RpcResult;

const Header = struct {
    /// Header name.
    key: []const u8,
    /// Header value.
    value: []const u8,
};

const ServiceClientImpl = struct {
    allocator: std.mem.Allocator,
    service_url: []const u8,
    headers: std.ArrayList(Header),
};

/// Deprecated: Use `SimpleRpcClient` (in `skir_client`) for unary HTTP/1.1 RPCs
/// or `StreamingRpcClient` (in `skir_rpc`) for HTTP/2 & streaming RPCs.
///
/// Sends unary RPCs to a SkirRPC service over HTTP/1.1.
pub const ServiceClient = opaque {
    fn impl(self: *ServiceClient) *ServiceClientImpl {
        return @ptrCast(@alignCast(self));
    }

    fn constImpl(self: *const ServiceClient) *const ServiceClientImpl {
        return @ptrCast(@alignCast(self));
    }

    /// Creates a client targeting `service_url`.
    ///
    /// The URL must not include a query string. Per-call data belongs in the
    /// request payload, not URL query parameters.
    ///
    /// The returned pointer must be released with `deinit`.
    pub fn init(allocator: std.mem.Allocator, service_url: []const u8) !*ServiceClient {
        if (std.mem.indexOfScalar(u8, service_url, '?') != null) {
            return error.InvalidServiceUrl;
        }
        const p = try allocator.create(ServiceClientImpl);
        errdefer allocator.destroy(p);
        p.* = .{
            .allocator = allocator,
            .service_url = try allocator.dupe(u8, service_url),
            .headers = .empty,
        };
        return @ptrCast(p);
    }

    /// Releases all client-owned allocations, including the client itself.
    ///
    /// Call once when the client is no longer needed.
    pub fn deinit(self: *ServiceClient) void {
        const i = self.impl();
        const allocator = i.allocator;
        for (i.headers.items) |h| {
            allocator.free(h.key);
            allocator.free(h.value);
        }
        i.headers.deinit(allocator);
        allocator.free(i.service_url);
        allocator.destroy(i);
    }

    /// Adds an HTTP header sent with every invocation.
    ///
    /// Can be chained while setting up the client.
    pub fn addHeader(self: *ServiceClient, key: []const u8, value: []const u8) !*ServiceClient {
        const i = self.impl();
        if (std.mem.indexOfAny(u8, key, "\r\n") != null) return error.InvalidHeaderName;
        if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidHeaderValue;
        const k = try i.allocator.dupe(u8, key);
        errdefer i.allocator.free(k);
        const v = try i.allocator.dupe(u8, value);
        errdefer i.allocator.free(v);
        try i.headers.append(i.allocator, .{
            .key = k,
            .value = v,
        });
        return self;
    }

    /// Invokes a remote method and returns either a decoded response or
    /// `RpcError`.
    ///
    /// `method` must be a `skir_client.Method(Req, Resp)` value, typically
    /// returned by a generated method accessor.
    ///
    /// The request is serialized using dense JSON. Successful responses are
    /// deserialized while keeping unrecognized values so the client can talk to
    /// a newer server schema when possible.
    ///
    /// For errors:
    /// - non-2xx HTTP responses become `RpcError` with the server status code;
    /// - transport/client failures use `status_code = 0`.
    ///
    /// All response allocations (success payload and error message) are made
    /// with `allocator`. Pass a per-call arena allocator when you want to
    /// release everything for an invocation in one `arena.deinit()`.
    pub fn invokeRemote(
        self: *const ServiceClient,
        allocator: std.mem.Allocator,
        method: anytype,
        request: @TypeOf(method).Req,
    ) !RpcResult(@TypeOf(method).Resp) {
        const Resp = @TypeOf(method).Resp;
        const i = self.constImpl();
        const request_json = method.request_serializer.serialize(
            allocator,
            request,
            .{ .format = .denseJson },
        ) catch |err| {
            return RpcResult(Resp){ .err = .{
                .status_code = 0,
                .code = .internal,
                .message = try std.fmt.allocPrint(allocator, "failed to encode request: {s}", .{@errorName(err)}),
                ._owns_message = true,
            } };
        };
        defer allocator.free(request_json);

        const wire_body = try std.fmt.allocPrint(allocator, "{s}:{d}::{s}", .{ method.name, method.number, request_json });
        defer allocator.free(wire_body);

        const parsed = parseServiceUrl(i.service_url) catch |err| {
            return RpcResult(Resp){ .err = .{
                .status_code = 0,
                .code = .invalid_argument,
                .message = try std.fmt.allocPrint(allocator, "invalid service URL: {s}", .{@errorName(err)}),
                ._owns_message = true,
            } };
        };

        const response = doHttpPost(
            allocator,
            parsed,
            wire_body,
            i.headers.items,
        ) catch |err| {
            return RpcResult(Resp){ .err = .{
                .status_code = 0,
                .code = .unavailable,
                .message = try std.fmt.allocPrint(allocator, "{s}", .{@errorName(err)}),
                ._owns_message = true,
            } };
        };
        defer allocator.free(response.content_type);
        defer allocator.free(response.body);

        if (response.status_code < 200 or response.status_code >= 300) {
            const msg = if (std.mem.indexOf(u8, response.content_type, "text/plain") != null)
                try allocator.dupe(u8, response.body)
            else
                try allocator.dupe(u8, "");
            return RpcResult(Resp){
                .err = .{
                    .status_code = response.status_code,
                    .code = RpcErrorCode.fromHttpStatus(response.status_code),
                    .message = msg,
                    ._owns_message = true,
                },
            };
        }

        const value = method.response_serializer.deserialize(allocator, response.body, .{ .keepUnrecognizedValues = true }) catch |err| {
            return RpcResult(Resp){
                .err = .{
                    .status_code = 0,
                    .code = .internal,
                    .message = try std.fmt.allocPrint(
                        allocator,
                        "failed to decode response: {s}",
                        .{@errorName(err)},
                    ),
                    ._owns_message = true,
                },
            };
        };

        return RpcResult(Resp){ .ok = value };
    }
};

const ParsedServiceUrl = struct {
    host: []const u8,
    port: u16,
    path: []const u8,
};

fn parseServiceUrl(url: []const u8) !ParsedServiceUrl {
    const prefix = "http://";
    if (!std.mem.startsWith(u8, url, prefix)) return error.UnsupportedScheme;

    const rest = url[prefix.len..];
    const slash_idx = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const host_port = rest[0..slash_idx];
    const path = if (slash_idx < rest.len) rest[slash_idx..] else "/";

    const colon_idx = std.mem.lastIndexOfScalar(u8, host_port, ':');
    if (colon_idx) |idx| {
        const host = host_port[0..idx];
        const port = try std.fmt.parseInt(u16, host_port[idx + 1 ..], 10);
        if (host.len == 0) return error.InvalidHost;
        return .{ .host = host, .port = port, .path = path };
    }

    if (host_port.len == 0) return error.InvalidHost;
    return .{ .host = host_port, .port = 80, .path = path };
}

const HttpResponse = struct {
    status_code: u16,
    content_type: []u8,
    body: []u8,
};

fn doHttpPost(
    allocator: std.mem.Allocator,
    parsed: ParsedServiceUrl,
    body: []const u8,
    headers: []const Header,
) !HttpResponse {
    const stream = try std.net.tcpConnectToHost(allocator, parsed.host, parsed.port);
    defer stream.close();

    var line_buf: [256]u8 = undefined;
    const request_line = try std.fmt.bufPrint(&line_buf, "POST {s} HTTP/1.1\r\n", .{parsed.path});
    try stream.writeAll(request_line);
    const host_line = try std.fmt.bufPrint(&line_buf, "Host: {s}\r\n", .{parsed.host});
    try stream.writeAll(host_line);
    try stream.writeAll("Content-Type: text/plain; charset=utf-8\r\n");
    const content_len_line = try std.fmt.bufPrint(&line_buf, "Content-Length: {d}\r\n", .{body.len});
    try stream.writeAll(content_len_line);
    try stream.writeAll("Connection: close\r\n");
    for (headers) |h| {
        const header_line = try std.fmt.allocPrint(allocator, "{s}: {s}\r\n", .{ h.key, h.value });
        defer allocator.free(header_line);
        try stream.writeAll(header_line);
    }
    try stream.writeAll("\r\n");
    try stream.writeAll(body);

    var raw_list = std.ArrayList(u8).empty;
    defer raw_list.deinit(allocator);

    var read_buf: [8192]u8 = undefined;
    while (true) {
        const n = try stream.read(&read_buf);
        if (n == 0) break;
        try raw_list.appendSlice(allocator, read_buf[0..n]);
        if (raw_list.items.len > 8 * 1024 * 1024) return error.ResponseTooLarge;
    }

    const raw = raw_list.items;

    const headers_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const headers_block = raw[0..headers_end];
    const body_slice = raw[headers_end + 4 ..];

    const line_end = std.mem.indexOf(u8, headers_block, "\r\n") orelse headers_block.len;
    const status_line = headers_block[0..line_end];
    var status_it = std.mem.splitScalar(u8, status_line, ' ');
    _ = status_it.next();
    const status_code_str = status_it.next() orelse return error.InvalidHttpResponse;
    const status_code = try std.fmt.parseInt(u16, status_code_str, 10);

    const content_type = try headerValue(allocator, headers_block, "content-type");
    const body_copy = try allocator.dupe(u8, body_slice);

    return .{
        .status_code = status_code,
        .content_type = content_type,
        .body = body_copy,
    };
}

fn headerValue(allocator: std.mem.Allocator, headers_block: []const u8, key_lower: []const u8) ![]u8 {
    var it = std.mem.splitSequence(u8, headers_block, "\r\n");
    _ = it.next(); // status line
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const k = std.mem.trim(u8, line[0..colon], " ");
        if (std.ascii.eqlIgnoreCase(k, key_lower)) {
            const v = std.mem.trim(u8, line[colon + 1 ..], " ");
            return allocator.dupe(u8, v);
        }
    }
    return allocator.dupe(u8, "");
}

fn compileGuardInvokeRemote() void {
    const M = Method(i32, i32);
    const method: M = undefined;
    const request: M.Req = 123;
    const client: *const ServiceClient = undefined;
    const allocator: std.mem.Allocator = undefined;
    const ret = @TypeOf(client.invokeRemote(allocator, method, request));
    // ret is an error union; check only the payload type (the error set is inferred).
    const info = @typeInfo(ret);
    if (info != .error_union) @compileError("ServiceClient.invokeRemote must return an error union");
    if (info.error_union.payload != RpcResult(M.Resp)) {
        @compileError("ServiceClient.invokeRemote signature changed");
    }
}

test "ServiceClient API invokeRemote compile guard" {
    comptime {
        compileGuardInvokeRemote();
    }
}

test "ServiceClient backward compatibility round-trip over TCP" {
    const alloc = std.testing.allocator;
    const serializers = @import("serializers.zig");
    const service_mod = @import("service.zig");

    const add_method: Method(i32, i32) = .{
        .name = "AddTen",
        .number = 42,
        .doc = "",
        .request_serializer = serializers.int32Serializer(),
        .response_serializer = serializers.int32Serializer(),
    };

    var svc = try service_mod.Service([]const u8).init(alloc);
    defer svc.deinit();
    _ = svc.setErrorLogger(struct {
        fn noop(_: *const service_mod.MethodErrorInfo([]const u8)) void {}
    }.noop);
    _ = try svc.addMethod(add_method, struct {
        fn handle(_: std.mem.Allocator, x: i32, hdr: []const u8) service_mod.MethodResult(i32) {
            if (!std.mem.eql(u8, hdr, "secret")) {
                return .{ .rpc_error = RpcError.init(.unauthenticated, "missing token") };
            }
            return .{ .ok = x + 10 };
        }
    }.handle);

    const addr = try std.net.Address.parseIp("127.0.0.1", 0);
    var listener = try addr.listen(.{ .reuse_address = true });
    defer listener.deinit();
    const port = listener.listen_address.getPort();

    const Ctx = struct {
        srv: *std.net.Server,
        svc: *const service_mod.Service([]const u8),
    };
    var ctx: Ctx = .{ .srv = &listener, .svc = &svc };

    const th = try std.Thread.spawn(.{}, struct {
        fn run(c: *Ctx) void {
            for (0..2) |_| {
                var conn = c.srv.accept() catch return;
                defer conn.stream.close();
                var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var buf: std.ArrayList(u8) = .empty;
                var tmp: [1024]u8 = undefined;
                var he_opt: ?usize = null;
                var cl: usize = 0;
                while (true) {
                    const n = conn.stream.read(&tmp) catch break;
                    if (n == 0) break;
                    buf.appendSlice(a, tmp[0..n]) catch break;
                    if (he_opt == null) {
                        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |he| {
                            he_opt = he;
                            var ls = std.mem.splitSequence(u8, buf.items[0..he], "\r\n");
                            while (ls.next()) |l| {
                                if (std.mem.indexOfScalar(u8, l, ':')) |ci| {
                                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, l[0..ci], " "), "content-length")) {
                                        cl = std.fmt.parseInt(usize, std.mem.trim(u8, l[ci + 1 ..], " "), 10) catch 0;
                                    }
                                }
                            }
                        }
                    }
                    if (he_opt) |he| {
                        if (buf.items.len >= he + 4 + cl) break;
                    }
                }
                const he = he_opt orelse return;
                const slice = buf.items;
                var tok: []const u8 = "";
                var lines = std.mem.splitSequence(u8, slice[0..he], "\r\n");
                while (lines.next()) |l| {
                    if (std.mem.indexOfScalar(u8, l, ':')) |ci| {
                        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, l[0..ci], " "), "x-token")) {
                            tok = std.mem.trim(u8, l[ci + 1 ..], " ");
                        }
                    }
                }
                const resp = c.svc.handleRequest(a, slice[he + 4 .. he + 4 + cl], tok) catch return;
                const wire = std.fmt.allocPrint(
                    a,
                    "{s}Content-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ resp.status_line, resp.content_type, resp.data.len, resp.data },
                ) catch return;
                conn.stream.writeAll(wire) catch {};
            }
        }
    }.run, .{&ctx});
    defer th.join();

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/rpc", .{port});
    defer alloc.free(url);

    const client = try ServiceClient.init(alloc, url);
    defer client.deinit();

    // Call 1 without header -> 401
    {
        var res = try client.invokeRemote(alloc, add_method, 5);
        switch (res) {
            .ok => return error.TestUnexpectedError,
            .err => |*e| {
                defer e.deinit(alloc);
                try std.testing.expectEqual(@as(u16, 401), e.status_code);
                try std.testing.expectEqual(RpcErrorCode.unauthenticated, e.code);
                try std.testing.expectEqualStrings("missing token", e.message);
            },
        }
    }

    // Call 2 with header -> 15
    _ = try client.addHeader("X-Token", "secret");
    {
        const res = try client.invokeRemote(alloc, add_method, 5);
        switch (res) {
            .ok => |v| try std.testing.expectEqual(@as(i32, 15), v),
            .err => return error.TestUnexpectedError,
        }
    }
}
