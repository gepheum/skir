const std = @import("std");
const skir_client = @import("skir_client");
const skir_rpc = @import("skir_rpc.zig");

const AnyMethod = skir_rpc.AnyMethod;
const BidiStreamingMethod = skir_rpc.BidiStreamingMethod;
const CancelToken = skir_rpc.CancelToken;
const HandlerResult = skir_rpc.HandlerResult;
const Headers = skir_rpc.Headers;
const Method = skir_rpc.Method;
const ParentContext = skir_rpc.ParentContext;
const RequestStreamReader = skir_rpc.RequestStreamReader;
const RequestStreamingMethod = skir_rpc.RequestStreamingMethod;
const ResolvedAddress = skir_rpc.ResolvedAddress;
const ResponseStreamWriter = skir_rpc.ResponseStreamWriter;
const ResponseStreamingMethod = skir_rpc.ResponseStreamingMethod;
const RpcError = skir_rpc.RpcError;
const RpcErrorCode = skir_rpc.RpcErrorCode;
const RpcServer = skir_rpc.RpcServer;
const ServerCallContext = skir_rpc.ServerCallContext;
const ServingStatus = skir_rpc.ServingStatus;
const SimpleRpcClient = skir_rpc.SimpleRpcClient;
const StreamingRpcClient = skir_rpc.StreamingRpcClient;
const tls = skir_rpc.tls;
const usingStreamWriter = skir_rpc.usingStreamWriter;

fn echoMethod() Method([]const u8, []const u8) {
    return .{
        .name = "Echo",
        .number = 1001,
        .doc = "Unary echo method",
        .request_serializer = skir_client.stringSerializer(),
        .response_serializer = skir_client.stringSerializer(),
    };
}

fn countUpMethod() ResponseStreamingMethod(i32, i32) {
    return .{
        .name = "CountUp",
        .number = 1002,
        .doc = "Streams 1..N",
        .request_serializer = skir_client.int32Serializer(),
        .response_serializer = skir_client.int32Serializer(),
    };
}

fn sumStreamMethod() RequestStreamingMethod(i32, i32) {
    return .{
        .name = "SumStream",
        .number = 1003,
        .doc = "Sums streamed integers",
        .request_serializer = skir_client.int32Serializer(),
        .response_serializer = skir_client.int32Serializer(),
    };
}

fn chatBidiMethod() BidiStreamingMethod([]const u8, []const u8) {
    return .{
        .name = "ChatBidi",
        .number = 1004,
        .doc = "Real-time full-duplex chat",
        .request_serializer = skir_client.stringSerializer(),
        .response_serializer = skir_client.stringSerializer(),
    };
}

test "All 4 RPC modes, usingStreamWriter, compression, headers/trailers, SimpleRpcClient compat, CORS, ?list, ?studio, and health" {
    const alloc = std.testing.allocator;

    var server_cancelled_flag = std.atomic.Value(bool).init(false);

    const AppAuth = struct {
        user: []const u8,
        cancel_observed: *std.atomic.Value(bool),
    };

    var flag_ref = &server_cancelled_flag;

    var srv = try RpcServer(AppAuth).init(alloc, .{
        .host = "127.0.0.1",
        .port = 0,
        .base_path = "/api",
        .response_compression = "gzip",
        .min_compression_bytes = 16,
        .auth_extractor = .{
            .ctx = @ptrCast(&flag_ref),
            .extract_fn = struct {
                fn extract(raw: ?*anyopaque, a: std.mem.Allocator, hdrs: *const Headers, _: *const ServerCallContext(AppAuth)) !skir_rpc.AuthResult(AppAuth) {
                    const fptr: **std.atomic.Value(bool) = @ptrCast(@alignCast(raw.?));
                    const u = hdrs.getFirst("x-user") orelse "guest";
                    if (std.mem.eql(u8, u, "banned")) {
                        return .{ .rpc_error = RpcError.init(.unauthenticated, "banned user") };
                    }
                    // Intentional 25ms pause when `x-slow-auth` is set to prove Bug #12 race prevention!
                    if (hdrs.has("x-slow-auth")) {
                        std.Thread.sleep(25 * std.time.ns_per_ms);
                    }
                    return .{ .ok = .{
                        .user = try a.dupe(u8, u),
                        .cancel_observed = fptr.*,
                    } };
                }
            }.extract,
        },
    });
    defer srv.deinit();

    // 1. Unary handler
    _ = try srv.addMethod(echoMethod(), struct {
        fn handle(req: []const u8, ctx: *ServerCallContext(AppAuth)) !HandlerResult([]const u8) {
            try ctx.response_headers.set(ctx.allocator, "x-served-by", "zig-rpc");
            try ctx.response_trailers.set(ctx.allocator, "x-caller", ctx.auth.user);
            const reply = try std.fmt.allocPrint(ctx.allocator, "{s}:{s}", .{ ctx.auth.user, req });
            return .{ .ok = reply };
        }
    }.handle);

    // 2. Response-streaming handler via `usingStreamWriter` (also supports infinitewatch when req < 0 to test RST_STREAM cancel!)
    _ = try srv.addMethod(
        countUpMethod(),
        usingStreamWriter(AppAuth, i32, i32, struct {
            fn stream(n: i32, writer: *ResponseStreamWriter(i32), ctx: *ServerCallContext(AppAuth)) !void {
                if (n < 0) {
                    try writer.write(1);
                    while (!ctx.isCancelled()) {
                        std.Thread.sleep(10 * std.time.ns_per_ms);
                    }
                    ctx.auth.cancel_observed.store(true, .release);
                    return;
                }
                var i: i32 = 1;
                while (i <= n) : (i += 1) {
                    try writer.write(i);
                }
            }
        }.stream),
    );

    // 3. Request-streaming handler
    _ = try srv.addMethod(sumStreamMethod(), struct {
        fn handle(reader: *RequestStreamReader(i32), _: *ServerCallContext(AppAuth)) !HandlerResult(i32) {
            var total: i32 = 0;
            while (try reader.next()) |v| {
                total += v;
            }
            return .{ .ok = total };
        }
    }.handle);

    // 4. Real-time full-duplex bidi-streaming handler
    _ = try srv.addMethod(chatBidiMethod(), struct {
        fn handle(
            reader: *RequestStreamReader([]const u8),
            writer: *ResponseStreamWriter([]const u8),
            ctx: *ServerCallContext(AppAuth),
        ) !HandlerResult(void) {
            while (try reader.next()) |msg| {
                const upper = try ctx.allocator.alloc(u8, msg.len);
                for (msg, 0..) |ch, idx| upper[idx] = std.ascii.toUpper(ch);
                try writer.write(upper);
            }
            return .{ .ok = {} };
        }
    }.handle);

    _ = try srv.setHealthStatus("orders", .SERVING);
    const port = try srv.start();
    const base_url = try srv.boundUrl(alloc);
    defer alloc.free(base_url);

    // --- Verify SimpleRpcClient (HTTP/1.1 POST), browser HTTP/1.1 GET query, ?list, ?studio, CORS, and /healthz on the SAME port! ---
    {
        var def_hdrs = try Headers.fromSlice(alloc, &.{
            .{ .name = "x-user", .value = "alice" },
        });
        defer def_hdrs.deinit(alloc);

        var simple = try SimpleRpcClient.init(alloc, base_url, .{ .default_headers = def_hdrs });
        defer simple.deinit();

        const post_res = try simple.invokeRemote(alloc, echoMethod(), "hello-h1-post", .{});
        switch (post_res) {
            .ok => |v| {
                defer alloc.free(v);
                try std.testing.expectEqualStrings("alice:hello-h1-post", v);
            },
            .err => return error.TestUnexpectedError,
        }

        const get_rpc_resp = try rawHttp1Exchange(
            alloc,
            port,
            "GET /api?Echo:1001::%22hello-h1-get%22 HTTP/1.1\r\nHost: 127.0.0.1\r\nx-user: alice\r\nConnection: close\r\n\r\n",
        );
        defer alloc.free(get_rpc_resp);
        try std.testing.expect(std.mem.indexOf(u8, get_rpc_resp, "200 OK") != null);
        try std.testing.expect(std.mem.endsWith(u8, get_rpc_resp, "\"alice:hello-h1-get\""));

        // Verify ?list, ?studio, /healthz, and OPTIONS preflight via raw HTTP/1.1
        const list_body = try rawHttp1Exchange(alloc, port, "GET /api?list HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        defer alloc.free(list_body);
        try std.testing.expect(std.mem.indexOf(u8, list_body, "\"requestStream\": true") != null);
        try std.testing.expect(std.mem.indexOf(u8, list_body, "\"responseStream\": true") != null);
        try std.testing.expect(std.mem.indexOf(u8, list_body, "skir.health.Check") == null);

        const studio_body = try rawHttp1Exchange(alloc, port, "GET /api?studio HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        defer alloc.free(studio_body);
        try std.testing.expect(std.mem.indexOf(u8, studio_body, "<skir-studio-app>") != null);

        const healthz_resp = try rawHttp1Exchange(alloc, port, "GET /api/healthz?service=orders HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        defer alloc.free(healthz_resp);
        try std.testing.expect(std.mem.indexOf(u8, healthz_resp, "200 OK") != null);
        try std.testing.expect(std.mem.endsWith(u8, healthz_resp, "SERVING"));

        const cors_resp = try rawHttp1Exchange(alloc, port, "OPTIONS /api/Echo:1001 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        defer alloc.free(cors_resp);
        try std.testing.expect(std.mem.indexOf(u8, cors_resp, "204 No Content") != null);
        try std.testing.expect(std.mem.indexOf(u8, cors_resp, "access-control-allow-origin: *") != null);
    }

    // --- Verify StreamingRpcClient across all 4 RPC modes + compression + cancellation + health ---
    var client_hdrs = try Headers.fromSlice(alloc, &.{
        .{ .name = "x-user", .value = "bob" },
    });
    defer client_hdrs.deinit(alloc);

    var client = try StreamingRpcClient.init(alloc, base_url, .{
        .default_headers = client_hdrs,
        .request_compression = "gzip",
        .min_compression_bytes = 16,
        .keepalive_interval_ms = 80,
    });
    defer client.deinit();

    // 1. Unary with gzip compression + initial headers & trailers callbacks
    {
        var seen_hdr: ?[]u8 = null;
        defer if (seen_hdr) |s| alloc.free(s);
        var seen_trl: ?[]u8 = null;
        defer if (seen_trl) |s| alloc.free(s);

        const CbCtx = struct {
            a: std.mem.Allocator,
            dst: *?[]u8,
            key: []const u8,
        };
        var h_cb_ctx: CbCtx = .{ .a = alloc, .dst = &seen_hdr, .key = "x-served-by" };
        var t_cb_ctx: CbCtx = .{ .a = alloc, .dst = &seen_trl, .key = "x-caller" };
        const copyCb = struct {
            fn call(raw: ?*anyopaque, hdrs: *const Headers) void {
                const c: *CbCtx = @ptrCast(@alignCast(raw.?));
                if (hdrs.getFirst(c.key)) |v| {
                    c.dst.* = c.a.dupe(u8, v) catch null;
                }
            }
        }.call;

        const big_req = "compressible-zig-payload-" ** 12;
        const res = try client.invokeRemote(alloc, echoMethod(), big_req, .{
            .on_headers = .{ .ctx = @ptrCast(&h_cb_ctx), .call_fn = copyCb },
            .on_trailers = .{ .ctx = @ptrCast(&t_cb_ctx), .call_fn = copyCb },
        });
        switch (res) {
            .ok => |s| {
                defer alloc.free(s);
                try std.testing.expect(std.mem.startsWith(u8, s, "bob:"));
                try std.testing.expect(std.mem.endsWith(u8, s, big_req));
            },
            .err => return error.TestUnexpectedError,
        }
        try std.testing.expectEqualStrings("zig-rpc", seen_hdr.?);
        try std.testing.expectEqualStrings("bob", seen_trl.?);
    }

    // 2. Server-streaming full consumption
    {
        var stream = try client.openStream(alloc, countUpMethod(), 5, .{});
        defer stream.deinit();

        var got: std.ArrayList(i32) = .empty;
        defer got.deinit(alloc);
        while (try stream.next()) |item| {
            switch (item) {
                .ok => |v| try got.append(alloc, v),
                .err => return error.TestUnexpectedError,
            }
        }
        try std.testing.expectEqualSlices(i32, &.{ 1, 2, 3, 4, 5 }, got.items);
    }

    // 3. Server-streaming early `deinit()` MUST send `RST_STREAM(CANCEL)` and trigger server `ctx.cancel_token`!
    {
        {
            var stream = try client.openStream(alloc, countUpMethod(), -1, .{});
            defer stream.deinit();
            const first = (try stream.next()).?;
            try std.testing.expectEqual(@as(i32, 1), first.ok);
            // Exiting scope here runs `stream.deinit()`, sending RST_STREAM(CANCEL)!
        }
        var waited_ms: usize = 0;
        while (!server_cancelled_flag.load(.acquire) and waited_ms < 1500) : (waited_ms += 10) {
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
        try std.testing.expect(server_cancelled_flag.load(.acquire));
    }

    // 4. Client-streaming WITH slow `auth_extractor` (`x-slow-auth`) proving Bug #12 fast-request race prevention!
    {
        var slow_hdrs = try Headers.fromSlice(alloc, &.{
            .{ .name = "x-slow-auth", .value = "1" },
        });
        defer slow_hdrs.deinit(alloc);

        var cstream = try client.openClientStream(alloc, sumStreamMethod(), .{
            .headers = slow_hdrs,
        });
        defer cstream.deinit();

        // Stream all 10 chunks + END_STREAM immediately while server auth_extractor is still sleeping!
        var k: i32 = 1;
        while (k <= 10) : (k += 1) {
            const wr = try cstream.write(k);
            switch (wr) {
                .ok => {},
                .err => return error.TestUnexpectedError,
            }
        }
        const sum_res = try cstream.finish();
        switch (sum_res) {
            .ok => |total| try std.testing.expectEqual(@as(i32, 55), total),
            .err => return error.TestUnexpectedError,
        }
    }

    // 5. Real-time ping-pong bidirectional streaming interleaving!
    {
        var bidi = try client.openBidiStream(alloc, chatBidiMethod(), .{});
        defer bidi.deinit();

        try std.testing.expect((try bidi.write("ping")) == .ok);
        const r1 = (try bidi.next()).?;
        defer alloc.free(r1.ok);
        try std.testing.expectEqualStrings("PING", r1.ok);

        try std.testing.expect((try bidi.write("zig-0.15")) == .ok);
        const r2 = (try bidi.next()).?;
        defer alloc.free(r2.ok);
        try std.testing.expectEqualStrings("ZIG-0.15", r2.ok);

        try bidi.closeSend();
        try std.testing.expect((try bidi.next()) == null);
    }

    // 6. Health check & live streaming health watch
    {
        const hc = try client.checkHealth(alloc, "orders", .{});
        try std.testing.expectEqual(ServingStatus.SERVING, hc.ok);

        var watch = try client.watchHealth(alloc, "orders", .{});
        defer watch.deinit();

        const init_st = (try watch.next()).?;
        try std.testing.expectEqual(ServingStatus.SERVING, init_st.ok);

        _ = try srv.setHealthStatus("orders", .NOT_SERVING);
        const next_st = (try watch.next()).?;
        try std.testing.expectEqual(ServingStatus.NOT_SERVING, next_st.ok);
    }
}

fn testCodeMethod() Method(i32, i32) {
    return .{
        .name = "TestCode",
        .number = 2001,
        .request_serializer = skir_client.int32Serializer(),
        .response_serializer = skir_client.int32Serializer(),
    };
}

test "All 16 RpcErrorCodes, typed binary error details, unknown error masking, interceptors, deadlines, ParentContext cascading, retries, and wait_for_ready" {
    const alloc = std.testing.allocator;

    const code_method = testCodeMethod();

    const cascade_method: Method(i32, i32) = .{
        .name = "Cascade",
        .number = 2002,
        .request_serializer = skir_client.int32Serializer(),
        .response_serializer = skir_client.int32Serializer(),
    };

    // Downstream server for testing `ParentContext` deadline cascading, retries, and error codes:
    var attempt_counter = std.atomic.Value(i32).init(0);

    var downstream = try RpcServer(*std.atomic.Value(i32)).init(alloc, .{
        .port = 0,
        .default_auth = &attempt_counter,
        .can_send_unknown_error_message = false,
    });
    defer downstream.deinit();

    _ = try downstream.addMethod(code_method, struct {
        fn handle(req: i32, ctx: *ServerCallContext(*std.atomic.Value(i32))) !HandlerResult(i32) {
            if (req >= 1 and req <= 16) {
                const code = RpcErrorCode.fromWireNumber(req).?;
                var err = RpcError.init(code, code.asStr());
                err = try err.withDetail(ctx.allocator, skir_client.int32Serializer(), req * 100);
                err = try err.withDetail(ctx.allocator, skir_client.stringSerializer(), code.asStr());
                return .{ .rpc_error = err };
            }
            if (req == 99) {
                // Unexpected error -> must be masked as "internal server error"!
                return error.DatabaseExploded;
            }
            if (req == 200) {
                // Slow handler to trigger deadline_exceeded
                var elapsed: usize = 0;
                while (!ctx.isCancelled() and elapsed < 400) : (elapsed += 10) {
                    std.Thread.sleep(10 * std.time.ns_per_ms);
                }
                return .{ .ok = 200 };
            }
            if (req == 300) {
                // Transient unavailable twice, succeeds on 3rd attempt!
                const n = ctx.auth.fetchAdd(1, .acq_rel) + 1;
                if (n < 3) {
                    return .{ .rpc_error = RpcError.init(.unavailable, "try again") };
                }
                return .{ .ok = n };
            }
            return .{ .ok = req };
        }
    }.handle);

    _ = try downstream.start();
    const down_url = try downstream.boundUrl(alloc);
    defer alloc.free(down_url);

    var server_interceptor_hits = std.atomic.Value(usize).init(0);
    var client_interceptor_hits = std.atomic.Value(usize).init(0);

    var down_client = try StreamingRpcClient.init(alloc, down_url, .{});
    defer down_client.deinit();

    _ = try down_client.use(.{
        .ctx = @ptrCast(&client_interceptor_hits),
        .intercept_fn = struct {
            fn intercept(raw: ?*anyopaque, info: *skir_rpc.ClientCallInfo, next: skir_rpc.ClientNext) !?RpcError {
                const hits: *std.atomic.Value(usize) = @ptrCast(@alignCast(raw.?));
                _ = hits.fetchAdd(1, .monotonic);
                try info.headers.set(info.allocator, "x-client-intercepted", "true");
                return next.invoke(info);
            }
        }.intercept,
    });

    // Gateway server forwarding calls to `downstream` with `ParentContext.fromServerContext(ctx)`:
    var gateway = try RpcServer(*StreamingRpcClient).init(alloc, .{
        .port = 0,
        .default_auth = down_client,
    });
    defer gateway.deinit();

    _ = try gateway.use(.{
        .ctx = @ptrCast(&server_interceptor_hits),
        .intercept_fn = struct {
            fn intercept(raw: ?*anyopaque, ctx: *ServerCallContext(*StreamingRpcClient), next: skir_rpc.ServerNext(*StreamingRpcClient)) !?RpcError {
                const hits: *std.atomic.Value(usize) = @ptrCast(@alignCast(raw.?));
                _ = hits.fetchAdd(1, .monotonic);
                if (ctx.request_headers.has("x-block-me")) {
                    return RpcError.init(.permission_denied, "blocked by server interceptor");
                }
                return next.invoke(ctx);
            }
        }.intercept,
    });

    _ = try gateway.addMethod(cascade_method, struct {
        fn handle(req: i32, ctx: *ServerCallContext(*StreamingRpcClient)) !HandlerResult(i32) {
            const res = try ctx.auth.invokeRemote(ctx.allocator, testCodeMethod(), req, .{
                .parent_context = ParentContext.fromServerContext(ctx),
            });
            return switch (res) {
                .ok => |v| .{ .ok = v },
                .err => |re| .{ .rpc_error = re },
            };
        }
    }.handle);

    _ = try gateway.start();
    const gw_url = try gateway.boundUrl(alloc);
    defer alloc.free(gw_url);

    var gw_client = try StreamingRpcClient.init(alloc, gw_url, .{});
    defer gw_client.deinit();

    // 1. Verify all 16 RpcErrorCodes + typed binary details round-trip!
    var code_num: i32 = 1;
    while (code_num <= 16) : (code_num += 1) {
        var res = try down_client.invokeRemote(alloc, code_method, code_num, .{});
        switch (res) {
            .ok => return error.TestUnexpectedError,
            .err => |*e| {
                defer e.deinit(alloc);
                const expected_code = RpcErrorCode.fromWireNumber(code_num).?;
                try std.testing.expectEqual(expected_code, e.code);
                const int_det = (try e.getDetail(alloc, skir_client.int32Serializer(), true)).?;
                try std.testing.expectEqual(code_num * 100, int_det);
                const str_det = (try e.getDetail(alloc, skir_client.stringSerializer(), true)).?;
                defer alloc.free(str_det);
                try std.testing.expectEqualStrings(expected_code.asStr(), str_det);
            },
        }
    }

    // 2. Unknown error masking
    {
        var res = try down_client.invokeRemote(alloc, code_method, 99, .{});
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.internal, res.err.code);
        try std.testing.expectEqualStrings("internal server error", res.err.message);
    }

    // 3. Server interceptor short-circuit
    {
        var blk_hdrs = try Headers.fromSlice(alloc, &.{.{ .name = "x-block-me", .value = "1" }});
        defer blk_hdrs.deinit(alloc);
        var res = try gw_client.invokeRemote(alloc, cascade_method, 7, .{ .headers = blk_hdrs });
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.permission_denied, res.err.code);
        try std.testing.expectEqualStrings("blocked by server interceptor", res.err.message);
    }

    // 4. ParentContext deadline cascading through gateway -> downstream!
    {
        var res = try gw_client.invokeRemote(alloc, cascade_method, 200, .{ .timeout_ms = 60 });
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.deadline_exceeded, res.err.code);
    }
    try std.testing.expect(server_interceptor_hits.load(.acquire) >= 2);
    try std.testing.expect(client_interceptor_hits.load(.acquire) >= 18);

    // 5. Unary RetryPolicy (succeeds on attempt 3) & idempotent_only check
    {
        attempt_counter.store(0, .release);
        const res = try down_client.invokeRemote(alloc, code_method, 300, .{
            .retry_policy = .{
                .max_attempts = 4,
                .initial_backoff_ms = 10,
                .max_backoff_ms = 40,
            },
        });
        try std.testing.expectEqual(@as(i32, 3), res.ok);

        attempt_counter.store(0, .release);
        var no_retry_res = try down_client.invokeRemote(alloc, code_method, 300, .{
            .idempotent = false,
            .retry_policy = .{
                .max_attempts = 4,
                .initial_backoff_ms = 10,
                .idempotent_only = true,
            },
        });
        defer no_retry_res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.unavailable, no_retry_res.err.code);
        try std.testing.expectEqual(@as(i32, 1), attempt_counter.load(.acquire));
    }

    // 6. `wait_for_ready`: grab an available ephemeral port, close probe socket, start client call
    //    BEFORE starting RpcServer, then start RpcServer 60ms later!
    {
        const probe_addr = try std.net.Address.parseIp("127.0.0.1", 0);
        var probe = try probe_addr.listen(.{ .reuse_address = true });
        const reserved_port = probe.listen_address.getPort();
        probe.deinit();

        var delayed_srv = try RpcServer(void).init(alloc, .{
            .host = "127.0.0.1",
            .port = reserved_port,
        });
        defer delayed_srv.deinit();

        _ = try delayed_srv.addMethod(code_method, struct {
            fn h(req: i32, _: *ServerCallContext(void)) !HandlerResult(i32) {
                return .{ .ok = req + 1 };
            }
        }.h);

        const delayed_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{reserved_port});
        defer alloc.free(delayed_url);

        var wfr_client = try StreamingRpcClient.init(alloc, delayed_url, .{
            .wait_for_ready = true,
        });
        defer wfr_client.deinit();

        const starter = try std.Thread.spawn(.{}, struct {
            fn run(s: *RpcServer(void)) void {
                std.Thread.sleep(60 * std.time.ns_per_ms);
                _ = s.start() catch {};
            }
        }.run, .{delayed_srv});
        defer starter.join();

        const wfr_res = try wfr_client.invokeRemote(alloc, code_method, 41, .{ .timeout_ms = 3000 });
        try std.testing.expectEqual(@as(i32, 42), wfr_res.ok);
    }
}

test "dns:/// round-robin load balancing and dynamic DNS refresh" {
    const alloc = std.testing.allocator;

    const id_method: Method(i32, i32) = .{
        .name = "BackendId",
        .number = 3001,
        .request_serializer = skir_client.int32Serializer(),
        .response_serializer = skir_client.int32Serializer(),
    };

    var srv1 = try RpcServer(i32).init(alloc, .{ .port = 0, .default_auth = 1 });
    defer srv1.deinit();
    _ = try srv1.addMethod(id_method, struct {
        fn h(_: i32, ctx: *ServerCallContext(i32)) !HandlerResult(i32) {
            return .{ .ok = ctx.auth };
        }
    }.h);
    const port1 = try srv1.start();

    var srv2 = try RpcServer(i32).init(alloc, .{ .port = 0, .default_auth = 2 });
    defer srv2.deinit();
    _ = try srv2.addMethod(id_method, struct {
        fn h(_: i32, ctx: *ServerCallContext(i32)) !HandlerResult(i32) {
            return .{ .ok = ctx.auth };
        }
    }.h);
    const port2 = try srv2.start();

    const DnsMock = struct {
        p1: u16,
        p2: u16,
        include_both: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    };
    var dns_mock: DnsMock = .{ .p1 = port1, .p2 = port2 };

    var lb_client = try StreamingRpcClient.init(alloc, "dns:///backends.internal:9999", .{
        .load_balancing_policy = .round_robin,
        .dns_refresh_interval_ms = 0,
        .dns_resolver = .{
            .ctx = @ptrCast(&dns_mock),
            .resolve_fn = struct {
                fn resolve(raw: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: u16) ![]ResolvedAddress {
                    const m: *DnsMock = @ptrCast(@alignCast(raw.?));
                    if (m.include_both.load(.acquire)) {
                        var out = try a.alloc(ResolvedAddress, 2);
                        out[0] = .{ .host = try a.dupe(u8, "127.0.0.1"), .port = m.p1 };
                        out[1] = .{ .host = try a.dupe(u8, "127.0.0.1"), .port = m.p2 };
                        return out;
                    } else {
                        var out = try a.alloc(ResolvedAddress, 1);
                        out[0] = .{ .host = try a.dupe(u8, "127.0.0.1"), .port = m.p2 };
                        return out;
                    }
                }
            }.resolve,
        },
    });
    defer lb_client.deinit();

    var seen1 = false;
    var seen2 = false;
    for (0..6) |_| {
        const res = try lb_client.invokeRemote(alloc, id_method, 0, .{});
        if (res.ok == 1) seen1 = true;
        if (res.ok == 2) seen2 = true;
    }
    try std.testing.expect(seen1 and seen2);

    // Update DNS to only backend 2 and refresh!
    dns_mock.include_both.store(false, .release);
    try lb_client.refreshDns();

    for (0..4) |_| {
        const res = try lb_client.invokeRemote(alloc, id_method, 0, .{});
        try std.testing.expectEqual(@as(i32, 2), res.ok);
    }
}

test "TLS and mutual TLS (mTLS) with ALPN h2 and verified client certificate subject" {
    const alloc = std.testing.allocator;

    var pki = try generateTestMtlsPki(alloc);
    defer pki.deinit(alloc);

    var srv = try RpcServer(void).init(alloc, .{
        .host = "127.0.0.1",
        .port = 0,
        .tls = .{
            .cert_pem = pki.server_cert_pem,
            .key_pem = pki.server_key_pem,
            .ca_pem = pki.ca_cert_pem,
            .require_client_cert = true,
        },
    });
    defer srv.deinit();

    _ = try srv.addMethod(echoMethod(), struct {
        fn handle(req: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
            const subj = ctx.tls_peer_subject orelse "no-cert";
            const out = try std.fmt.allocPrint(ctx.allocator, "{s}=>{s}", .{ subj, req });
            return .{ .ok = out };
        }
    }.handle);

    _ = try srv.start();
    const https_url = try srv.boundUrl(alloc);
    defer alloc.free(https_url);

    // 1. Authenticated mTLS client succeeds and server sees verified `/CN=skir-mtls-client`!
    {
        var mtls_client = try StreamingRpcClient.init(alloc, https_url, .{
            .tls = .{
                .ca_pem = pki.ca_cert_pem,
                .cert_pem = pki.client_cert_pem,
                .key_pem = pki.client_key_pem,
                .server_name = "localhost",
                .verify_peer = true,
            },
        });
        defer mtls_client.deinit();

        const res = try mtls_client.invokeRemote(alloc, echoMethod(), "hello-mtls", .{});
        switch (res) {
            .ok => |s| {
                defer alloc.free(s);
                try std.testing.expect(std.mem.indexOf(u8, s, "CN=skir-mtls-client") != null);
                try std.testing.expect(std.mem.endsWith(u8, s, "=>hello-mtls"));
            },
            .err => return error.TestUnexpectedError,
        }
    }

    // 2. Client WITHOUT client certificate is rejected by mTLS handshake (`unavailable`)!
    {
        var uncert_client = try StreamingRpcClient.init(alloc, https_url, .{
            .tls = .{
                .ca_pem = pki.ca_cert_pem,
                .server_name = "localhost",
                .verify_peer = true,
            },
        });
        defer uncert_client.deinit();

        var res = try uncert_client.invokeRemote(alloc, echoMethod(), "blocked", .{});
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.unavailable, res.err.code);
    }
}

fn rawHttp1Exchange(allocator: std.mem.Allocator, port: u16, raw_req: []const u8) ![]u8 {
    const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    defer stream.close();
    try stream.writeAll(raw_req);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try stream.read(&buf);
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return try out.toOwnedSlice(allocator);
}

const TestPki = struct {
    ca_cert_pem: []u8,
    server_cert_pem: []u8,
    server_key_pem: []u8,
    client_cert_pem: []u8,
    client_key_pem: []u8,

    fn deinit(self: *TestPki, allocator: std.mem.Allocator) void {
        allocator.free(self.ca_cert_pem);
        allocator.free(self.server_cert_pem);
        allocator.free(self.server_key_pem);
        allocator.free(self.client_cert_pem);
        allocator.free(self.client_key_pem);
    }
};

fn generateCertAndKeyPem(
    allocator: std.mem.Allocator,
    cn: [:0]const u8,
    issuer_cert_opt: ?*tls.c.X509,
    issuer_key_opt: ?*tls.c.EVP_PKEY,
    is_ca: bool,
    san_opt: ?[:0]const u8,
    out_x509: ?**tls.c.X509,
    out_pkey: ?**tls.c.EVP_PKEY,
) !struct { cert_pem: []u8, key_pem: []u8 } {
    const c = tls.c;
    const pkey = c.EVP_PKEY_Q_keygen(null, null, "RSA", @as(usize, 2048)) orelse return error.KeyGenFailed;
    errdefer if (out_pkey == null) c.EVP_PKEY_free(pkey);

    const x509 = c.X509_new() orelse return error.CertGenFailed;
    errdefer if (out_x509 == null) c.X509_free(x509);

    _ = c.X509_set_version(x509, 2); // X.509 v3
    _ = c.ASN1_INTEGER_set(c.X509_get_serialNumber(x509), if (is_ca) 1 else if (san_opt != null) 2 else 3);
    _ = c.X509_gmtime_adj(c.X509_getm_notBefore(x509), -60);
    _ = c.X509_gmtime_adj(c.X509_getm_notAfter(x509), 3600);
    _ = c.X509_set_pubkey(x509, pkey);

    const subj = c.X509_NAME_new() orelse return error.CertGenFailed;
    defer c.X509_NAME_free(subj);
    _ = c.X509_NAME_add_entry_by_txt(subj, "CN", c.MBSTRING_ASC, cn.ptr, -1, -1, 0);
    _ = c.X509_set_subject_name(x509, subj);

    const issuer_cert = issuer_cert_opt orelse x509;
    const issuer_key = issuer_key_opt orelse pkey;
    _ = c.X509_set_issuer_name(x509, c.X509_get_subject_name(issuer_cert));

    var v3_ctx: c.X509V3_CTX = std.mem.zeroes(c.X509V3_CTX);
    c.X509V3_set_ctx(&v3_ctx, issuer_cert, x509, null, null, 0);

    if (is_ca) {
        if (c.X509V3_EXT_conf_nid(null, &v3_ctx, c.NID_basic_constraints, "critical,CA:TRUE")) |ext| {
            _ = c.X509_add_ext(x509, ext, -1);
            c.X509_EXTENSION_free(ext);
        }
        if (c.X509V3_EXT_conf_nid(null, &v3_ctx, c.NID_key_usage, "critical,keyCertSign,cRLSign")) |ext| {
            _ = c.X509_add_ext(x509, ext, -1);
            c.X509_EXTENSION_free(ext);
        }
    } else {
        if (c.X509V3_EXT_conf_nid(null, &v3_ctx, c.NID_basic_constraints, "CA:FALSE")) |ext| {
            _ = c.X509_add_ext(x509, ext, -1);
            c.X509_EXTENSION_free(ext);
        }
        if (san_opt) |san| {
            if (c.X509V3_EXT_conf_nid(null, &v3_ctx, c.NID_subject_alt_name, san.ptr)) |ext| {
                _ = c.X509_add_ext(x509, ext, -1);
                c.X509_EXTENSION_free(ext);
            }
        }
    }

    if (c.X509_sign(x509, issuer_key, c.EVP_sha256()) == 0) return error.CertSignFailed;

    const cert_pem = try bioToOwnedSlice(allocator, struct {
        fn w(b: *c.BIO, arg: *anyopaque) c_int {
            return c.PEM_write_bio_X509(b, @ptrCast(arg));
        }
    }.w, x509);
    errdefer allocator.free(cert_pem);

    const key_pem = try bioToOwnedSlice(allocator, struct {
        fn w(b: *c.BIO, arg: *anyopaque) c_int {
            return c.PEM_write_bio_PrivateKey(b, @ptrCast(arg), null, null, 0, null, null);
        }
    }.w, pkey);

    if (out_x509) |ox| ox.* = x509 else c.X509_free(x509);
    if (out_pkey) |op| op.* = pkey else c.EVP_PKEY_free(pkey);

    return .{ .cert_pem = cert_pem, .key_pem = key_pem };
}

fn bioToOwnedSlice(
    allocator: std.mem.Allocator,
    write_fn: *const fn (*tls.c.BIO, *anyopaque) c_int,
    obj: *anyopaque,
) ![]u8 {
    const c = tls.c;
    const bio = c.BIO_new(c.BIO_s_mem()) orelse return error.OutOfMemory;
    defer _ = c.BIO_free(bio);
    if (write_fn(bio, obj) != 1) return error.PemWriteFailed;

    var data_ptr: [*c]u8 = null;
    // BIO_CTRL_INFO = 3
    const len = c.BIO_ctrl(bio, 3, 0, @ptrCast(&data_ptr));
    if (len <= 0 or data_ptr == null) return error.PemWriteFailed;
    return try allocator.dupe(u8, data_ptr[0..@intCast(len)]);
}

fn generateTestMtlsPki(allocator: std.mem.Allocator) !TestPki {
    const c = tls.c;
    var ca_x509: *c.X509 = undefined;
    var ca_pkey: *c.EVP_PKEY = undefined;
    const ca = try generateCertAndKeyPem(allocator, "skir-test-ca", null, null, true, null, &ca_x509, &ca_pkey);
    defer {
        allocator.free(ca.key_pem);
        c.X509_free(ca_x509);
        c.EVP_PKEY_free(ca_pkey);
    }
    errdefer allocator.free(ca.cert_pem);

    const srv = try generateCertAndKeyPem(
        allocator,
        "localhost",
        ca_x509,
        ca_pkey,
        false,
        "DNS:localhost,IP:127.0.0.1",
        null,
        null,
    );
    errdefer {
        allocator.free(srv.cert_pem);
        allocator.free(srv.key_pem);
    }

    const cli = try generateCertAndKeyPem(
        allocator,
        "skir-mtls-client",
        ca_x509,
        ca_pkey,
        false,
        null,
        null,
        null,
    );

    return .{
        .ca_cert_pem = ca.cert_pem,
        .server_cert_pem = srv.cert_pem,
        .server_key_pem = srv.key_pem,
        .client_cert_pem = cli.cert_pem,
        .client_key_pem = cli.key_pem,
    };
}

test "End-to-end zip-bomb protection enforces max_receive_message_bytes with resource_exhausted" {
    const alloc = std.testing.allocator;

    // 1. Server enforces max_receive_message_bytes = 256 on decompressed payload
    {
        var strict_srv = try RpcServer(void).init(alloc, .{
            .port = 0,
            .max_receive_message_bytes = 256,
        });
        defer strict_srv.deinit();

        _ = try strict_srv.addMethod(echoMethod(), struct {
            fn h(req: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
                return .{ .ok = try ctx.allocator.dupe(u8, req) };
            }
        }.h);
        _ = try strict_srv.start();
        const url = try strict_srv.boundUrl(alloc);
        defer alloc.free(url);

        var zip_client = try StreamingRpcClient.init(alloc, url, .{
            .request_compression = "gzip",
            .min_compression_bytes = 16,
        });
        defer zip_client.deinit();

        // 4096 identical bytes compress to ~30 bytes on the wire (< 256), but expand to > 4096 bytes!
        const bomb = "Z" ** 4096;
        var res = try zip_client.invokeRemote(alloc, echoMethod(), bomb, .{});
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.resource_exhausted, res.err.code);
    }

    // 2. Client enforces max_receive_message_bytes = 256 on decompressed server response
    {
        var zip_srv = try RpcServer(void).init(alloc, .{
            .port = 0,
            .response_compression = "gzip",
            .min_compression_bytes = 16,
        });
        defer zip_srv.deinit();

        _ = try zip_srv.addMethod(echoMethod(), struct {
            fn h(_: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
                const big = try ctx.allocator.alloc(u8, 4096);
                @memset(big, 'R');
                return .{ .ok = big };
            }
        }.h);
        _ = try zip_srv.start();
        const url = try zip_srv.boundUrl(alloc);
        defer alloc.free(url);

        var strict_client = try StreamingRpcClient.init(alloc, url, .{
            .max_receive_message_bytes = 256,
        });
        defer strict_client.deinit();

        var res = try strict_client.invokeRemote(alloc, echoMethod(), "hi", .{});
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.resource_exhausted, res.err.code);
    }
}

test "StreamingRpcClient.connect pre-warms HTTP/2 session and respects cancel/deadline/closed" {
    const alloc = std.testing.allocator;

    var srv = try RpcServer(void).init(alloc, .{ .port = 0 });
    defer srv.deinit();

    _ = try srv.addMethod(echoMethod(), struct {
        fn h(req: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
            return .{ .ok = try ctx.allocator.dupe(u8, req) };
        }
    }.h);
    _ = try srv.start();
    const url = try srv.boundUrl(alloc);
    defer alloc.free(url);

    var client = try StreamingRpcClient.init(alloc, url, .{});
    defer client.deinit();

    try std.testing.expectEqual(@as(usize, 0), client.activeSessionCount());

    // Cancelled before connect fails immediately with .cancelled
    {
        var tok = CancelToken.init();
        tok.cancel();
        var res = try client.connect(alloc, .{ .cancel_token = &tok });
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.cancelled, res.err.code);
        try std.testing.expectEqual(@as(usize, 0), client.activeSessionCount());
    }

    // Expired deadline fails immediately with .deadline_exceeded
    {
        var res = try client.connect(alloc, .{ .deadline_ms = std.time.milliTimestamp() - 10 });
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.deadline_exceeded, res.err.code);
        try std.testing.expectEqual(@as(usize, 0), client.activeSessionCount());
    }

    // Eagerly warms an HTTP/2 session before any RPC
    {
        const res = try client.connect(alloc, .{ .timeout_ms = 5000 });
        try std.testing.expect(res == .ok);
        try std.testing.expectEqual(@as(usize, 1), client.activeSessionCount());
    }

    // Subsequent connect reuses warm session
    try std.testing.expect((try client.connect(alloc, .{})) == .ok);
    try std.testing.expectEqual(@as(usize, 1), client.activeSessionCount());

    // RPC uses the pre-warmed session
    {
        const res = try client.invokeRemote(alloc, echoMethod(), "warm", .{});
        defer alloc.free(res.ok);
        try std.testing.expectEqualStrings("warm", res.ok);
        try std.testing.expectEqual(@as(usize, 1), client.activeSessionCount());
    }

    // Connect after close fails with .failed_precondition
    client.close();
    {
        var res = try client.connect(alloc, .{});
        defer res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.failed_precondition, res.err.code);
    }
}

test "ClientWritableCall.write & BidiDuplexCall.write surface RpcError immediately and BidiDuplexCall is thread-safe" {
    const alloc = std.testing.allocator;

    var srv = try RpcServer(void).init(alloc, .{ .port = 0 });
    defer srv.deinit();

    _ = try srv.addMethod(chatBidiMethod(), struct {
        fn h(
            reader: *RequestStreamReader([]const u8),
            writer: *ResponseStreamWriter([]const u8),
            ctx: *ServerCallContext(void),
        ) !HandlerResult(void) {
            while (try reader.next()) |msg| {
                defer ctx.allocator.free(msg);
                const upper = try std.ascii.allocUpperString(ctx.allocator, msg);
                defer ctx.allocator.free(upper);
                try writer.write(upper);
            }
            return .{ .ok = {} };
        }
    }.h);
    _ = try srv.start();
    const url = try srv.boundUrl(alloc);
    defer alloc.free(url);

    // 1. Immediate `resource_exhausted` error on write() exceeding `max_send_message_bytes`
    {
        var small_client = try StreamingRpcClient.init(alloc, url, .{
            .max_send_message_bytes = 16,
        });
        defer small_client.deinit();

        var bidi = try small_client.openBidiStream(alloc, chatBidiMethod(), .{});
        defer bidi.deinit();

        const big = "X" ** 64;
        var w_res = try bidi.write(big);
        defer w_res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.resource_exhausted, w_res.err.code);
    }

    // 2. Concurrent 2-thread BidiDuplexCall (writer thread + reader thread)
    {
        var client = try StreamingRpcClient.init(alloc, url, .{});
        defer client.deinit();

        var bidi = try client.openBidiStream(alloc, chatBidiMethod(), .{});
        defer bidi.deinit();

        const WriterArgs = struct {
            call: *@TypeOf(bidi.*),
            failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        };
        var wargs: WriterArgs = .{ .call = bidi };
        const writer_thread = try std.Thread.spawn(.{}, struct {
            fn run(args: *WriterArgs) void {
                const msgs = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon" };
                for (msgs) |m| {
                    const wr = args.call.write(m) catch {
                        args.failed.store(true, .release);
                        return;
                    };
                    if (wr == .err) {
                        var e = wr.err;
                        e.deinit(args.call.state.allocator);
                        args.failed.store(true, .release);
                        return;
                    }
                }
                args.call.closeSend() catch {
                    args.failed.store(true, .release);
                };
            }
        }.run, .{&wargs});

        var received: usize = 0;
        const expected = [_][]const u8{ "ALPHA", "BETA", "GAMMA", "DELTA", "EPSILON" };
        while (try bidi.next()) |item| {
            switch (item) {
                .ok => |val| {
                    defer alloc.free(val);
                    try std.testing.expect(received < expected.len);
                    try std.testing.expectEqualStrings(expected[received], val);
                    received += 1;
                },
                .err => |re| {
                    var mutable_re = re;
                    mutable_re.deinit(alloc);
                    return error.TestUnexpectedError;
                },
            }
        }
        writer_thread.join();
        try std.testing.expect(!wargs.failed.load(.acquire));
        try std.testing.expectEqual(expected.len, received);
    }
}

test "RpcServer framed binary wire format and max_nesting_depth" {
    const framing = @import("framing.zig");
    const compression = @import("compression.zig");
    const alloc = std.testing.allocator;
    const Nested = []const []const []const u8;
    const Deep = []const Nested;
    const nested_ser = comptime skir_client.arraySerializer(skir_client.arraySerializer(skir_client.stringSerializer()));
    const deep_ser = comptime skir_client.arraySerializer(nested_ser);
    const m_nested: skir_client.Method(Nested, Nested) = .{
        .name = "Nested",
        .number = 9101,
        .request_serializer = nested_ser,
        .response_serializer = nested_ser,
        .doc = "",
    };
    const m_deep: skir_client.Method(Deep, Deep) = .{
        .name = "Deep",
        .number = 9102,
        .request_serializer = deep_ser,
        .response_serializer = deep_ser,
        .doc = "",
    };

    var server = try RpcServer(void).init(alloc, .{
        .port = 0,
        .max_nesting_depth = 2,
    });
    defer server.deinit();

    _ = try server.addMethod(m_nested, struct {
        fn handle(req: Nested, _: *ServerCallContext(void)) anyerror!HandlerResult(Nested) {
            return .{ .ok = req };
        }
    }.handle);
    _ = try server.addMethod(m_deep, struct {
        fn handle(req: Deep, _: *ServerCallContext(void)) anyerror!HandlerResult(Deep) {
            return .{ .ok = req };
        }
    }.handle);

    const bound_port = try server.start();
    const url = try server.boundUrl(alloc);
    defer alloc.free(url);

    // 1. Verify framed call with UTF-8 JSON request payload is accepted transparently
    //    and server replies with Skir binary payload ("skir" prefix).
    {
        const json_frame_res = try framing.encodeEnvelopeFrame(alloc, "[[\"from-json\"]]", .{});
        const json_frame = json_frame_res.ok;
        defer alloc.free(json_frame);

        var stream = try std.net.tcpConnectToAddress(try std.net.Address.parseIp4("127.0.0.1", bound_port));
        defer stream.close();
        const req_hdr = try std.fmt.allocPrint(
            alloc,
            "POST /Nested:9101 HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/skir\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ bound_port, json_frame.len },
        );
        defer alloc.free(req_hdr);
        try stream.writeAll(req_hdr);
        try stream.writeAll(json_frame);

        var resp_buf: std.ArrayList(u8) = .empty;
        defer resp_buf.deinit(alloc);
        var tmp: [1024]u8 = undefined;
        while (true) {
            const n = stream.read(&tmp) catch break;
            if (n == 0) break;
            try resp_buf.appendSlice(alloc, tmp[0..n]);
        }
        const header_end = std.mem.indexOf(u8, resp_buf.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
        const body_raw = resp_buf.items[header_end + 4 ..];
        // Unchunk HTTP/1.1 chunked response body
        var unchunked: std.ArrayList(u8) = .empty;
        defer unchunked.deinit(alloc);
        var pos: usize = 0;
        while (pos < body_raw.len) {
            const crlf = std.mem.indexOfPos(u8, body_raw, pos, "\r\n") orelse break;
            const chunk_len = try std.fmt.parseInt(usize, std.mem.trim(u8, body_raw[pos..crlf], " \t"), 16);
            pos = crlf + 2;
            if (chunk_len == 0) break;
            try unchunked.appendSlice(alloc, body_raw[pos .. pos + chunk_len]);
            pos += chunk_len + 2;
        }
        var dec = framing.FrameDecoder.init(alloc, framing.DEFAULT_MAX_MESSAGE_BYTES, compression.identity_codec);
        defer dec.deinit();
        var frames: std.ArrayList(framing.DecodedFrame) = .empty;
        defer {
            for (frames.items) |*f| f.deinit(alloc);
            frames.deinit(alloc);
        }
        try std.testing.expect((try dec.push(unchunked.items, &frames)) == null);
        try std.testing.expect(frames.items.len >= 1);
        try std.testing.expect(frames.items[0] == .message);
        const payload = frames.items[0].message;
        try std.testing.expect(payload.len >= 4);
        try std.testing.expectEqualStrings("skir", payload[0..4]);
    }

    // 2. Framed client: depth 2 succeeds, depth 3 rejected with invalid_argument
    {
        var client = try StreamingRpcClient.init(alloc, url, .{});
        defer client.deinit();

        const inner = [_][]const u8{"ok"};
        const ok_val = [_][]const []const u8{&inner};
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();

        const ok_res = try client.invokeRemote(arena.allocator(), m_nested, &ok_val, .{});
        try std.testing.expect(ok_res == .ok);
        try std.testing.expectEqual(@as(usize, 1), ok_res.ok.len);

        const deep_val = [_]Nested{&ok_val};
        const bad_res = try client.invokeRemote(arena.allocator(), m_deep, &deep_val, .{});
        try std.testing.expect(bad_res == .err);
        try std.testing.expectEqual(RpcErrorCode.invalid_argument, bad_res.err.code);
    }

    // 3. HTTP/1.1 unary: depth 2 succeeds, depth 3 rejected with 400
    {
        var simple = try skir_client.SimpleRpcClient.init(alloc, url, .{});
        defer simple.deinit();

        const inner = [_][]const u8{"ok"};
        const ok_val = [_][]const []const u8{&inner};
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();

        const ok_res = try simple.invokeRemote(arena.allocator(), m_nested, &ok_val, .{});
        try std.testing.expect(ok_res == .ok);

        const deep_val = [_]Nested{&ok_val};
        const bad_res = try simple.invokeRemote(arena.allocator(), m_deep, &deep_val, .{});
        try std.testing.expect(bad_res == .err);
        try std.testing.expectEqual(@as(u16, 400), bad_res.err.status_code);
    }
}

fn writeRawH2Frame(stream: std.net.Stream, frame_type: u8, flags: u8, stream_id: u32, payload: []const u8) !void {
    var hdr: [9]u8 = undefined;
    hdr[0] = @intCast((payload.len >> 16) & 0xFF);
    hdr[1] = @intCast((payload.len >> 8) & 0xFF);
    hdr[2] = @intCast(payload.len & 0xFF);
    hdr[3] = frame_type;
    hdr[4] = flags;
    std.mem.writeInt(u32, hdr[5..9], stream_id & 0x7FFF_FFFF, .big);
    try stream.writeAll(&hdr);
    if (payload.len > 0) {
        try stream.writeAll(payload);
    }
}

const RawH2Frame = struct {
    frame_type: u8,
    flags: u8,
    stream_id: u32,
    payload: []u8,
};

fn readExactPoll(stream: std.net.Stream, buf: []u8, timeout_ms: i64) !bool {
    const dl = std.time.milliTimestamp() + timeout_ms;
    var got: usize = 0;
    while (got < buf.len) {
        const rem = dl - std.time.milliTimestamp();
        if (rem <= 0) return false;
        var fds = [_]std.posix.pollfd{.{
            .fd = stream.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const n_ready = std.posix.poll(&fds, @intCast(@min(rem, 200))) catch return false;
        if (n_ready == 0) continue;
        const n = stream.read(buf[got..]) catch return false;
        if (n == 0) return false;
        got += n;
    }
    return true;
}

fn readRawH2Frame(allocator: std.mem.Allocator, stream: std.net.Stream, timeout_ms: i64) !?RawH2Frame {
    var hdr: [9]u8 = undefined;
    if (!(try readExactPoll(stream, &hdr, timeout_ms))) return null;
    const len: usize = (@as(usize, hdr[0]) << 16) | (@as(usize, hdr[1]) << 8) | @as(usize, hdr[2]);
    const ftype = hdr[3];
    const flags = hdr[4];
    const sid: u32 = std.mem.readInt(u32, hdr[5..9], .big) & 0x7FFF_FFFF;
    const payload = try allocator.alloc(u8, len);
    errdefer allocator.free(payload);
    if (len > 0) {
        if (!(try readExactPoll(stream, payload, timeout_ms))) {
            allocator.free(payload);
            return null;
        }
    }
    return .{
        .frame_type = ftype,
        .flags = flags,
        .stream_id = sid,
        .payload = payload,
    };
}

fn rawHttp1ExchangeTolerant(allocator: std.mem.Allocator, port: u16, raw_req: []const u8) ![]u8 {
    const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    defer stream.close();
    stream.writeAll(raw_req) catch {};

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    const dl = std.time.milliTimestamp() + 2000;
    while (true) {
        const rem = dl - std.time.milliTimestamp();
        if (rem <= 0) break;
        var fds = [_]std.posix.pollfd{.{
            .fd = stream.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, @intCast(@min(rem, 200))) catch break;
        if (ready == 0) continue;
        const n = stream.read(&buf) catch break;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return try out.toOwnedSlice(allocator);
}

test "server hardening: HTTP/1.1 unary body size cap (Content-Length + chunked -> 413) and header block cap (-> 431)" {
    const alloc = std.testing.allocator;
    const h2_mod = @import("h2.zig");
    _ = h2_mod;

    var srv = try RpcServer(void).init(alloc, .{
        .max_receive_message_bytes = 128,
    });
    defer srv.deinit();

    _ = try srv.addMethod(echoMethod(), struct {
        fn handle(req: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
            return .{ .ok = try std.fmt.allocPrint(ctx.allocator, "ok:{s}", .{req}) };
        }
    }.handle);

    const port = try srv.start();

    // 1. Within limit -> 200
    {
        const body = "Echo:1001:dense:\"hi\"";
        const req = try std.fmt.allocPrint(
            alloc,
            "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ body.len, body },
        );
        defer alloc.free(req);
        const resp = try rawHttp1ExchangeTolerant(alloc, port, req);
        defer alloc.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"ok:hi\"") != null);
    }

    // 2. Oversized Content-Length -> immediate 413 without sending body
    {
        const req = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: 999999\r\nConnection: keep-alive\r\n\r\n";
        const resp = try rawHttp1ExchangeTolerant(alloc, port, req);
        defer alloc.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 413 Payload Too Large"));
        try std.testing.expect(std.ascii.indexOfIgnoreCase(resp, "connection: close\r\n") != null);
    }

    // 3. Oversized chunked POST (declared chunk > 128) -> immediate 413 before reading chunk
    {
        const req = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n100\r\n";
        const resp = try rawHttp1ExchangeTolerant(alloc, port, req);
        defer alloc.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 413 Payload Too Large"));
        try std.testing.expect(std.ascii.indexOfIgnoreCase(resp, "connection: close\r\n") != null);
    }

    // 4. Multi-chunk cumulative overflow -> 413
    {
        var req_buf: std.ArrayList(u8) = .empty;
        defer req_buf.deinit(alloc);
        try req_buf.appendSlice(alloc, "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n");
        const c1 = "a" ** 80;
        const c2 = "b" ** 80;
        try req_buf.appendSlice(alloc, "50\r\n" ++ c1 ++ "\r\n50\r\n" ++ c2 ++ "\r\n0\r\n\r\n");
        const resp = try rawHttp1ExchangeTolerant(alloc, port, req_buf.items);
        defer alloc.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 413 Payload Too Large"));
    }

    // 5. Oversized HTTP/1.1 header block (> 64 KiB) -> 431
    {
        var req_buf: std.ArrayList(u8) = .empty;
        defer req_buf.deinit(alloc);
        try req_buf.appendSlice(alloc, "GET / HTTP/1.1\r\nHost: localhost\r\nX-Pad: ");
        try req_buf.appendNTimes(alloc, 'A', 70_000);
        try req_buf.appendSlice(alloc, "\r\n\r\n");
        const resp = try rawHttp1ExchangeTolerant(alloc, port, req_buf.items);
        defer alloc.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 431 "));
    }
}

test "server hardening: HTTP/2 simple unary POST body size cap (Content-Length + DATA -> 413)" {
    const alloc = std.testing.allocator;
    const h2_mod = @import("h2.zig");
    const hpack_mod = @import("hpack.zig");

    var srv = try RpcServer(void).init(alloc, .{
        .max_receive_message_bytes = 64,
    });
    defer srv.deinit();
    _ = try srv.addMethod(echoMethod(), struct {
        fn handle(req: []const u8, _: *ServerCallContext(void)) !HandlerResult([]const u8) {
            return .{ .ok = req };
        }
    }.handle);

    const port = try srv.start();

    const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
    defer stream.close();

    var enc = hpack_mod.HpackEncoder.init(alloc, 4096);
    defer enc.deinit();
    var dec = hpack_mod.HpackDecoder.init(alloc, 4096);
    defer dec.deinit();

    try stream.writeAll(h2_mod.CLIENT_PREFACE);
    try writeRawH2Frame(stream, h2_mod.FrameType.SETTINGS, 0, 0, &.{});

    // Stream 1: Content-Length > 64 -> immediate 413
    {
        const h1 = try enc.encode(alloc, &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":path", .value = "/" },
            .{ .name = ":scheme", .value = "http" },
            .{ .name = ":authority", .value = "localhost" },
            .{ .name = "content-type", .value = "text/plain" },
            .{ .name = "content-length", .value = "9999" },
        });
        defer alloc.free(h1);
        try writeRawH2Frame(stream, h2_mod.FrameType.HEADERS, h2_mod.FrameFlags.END_HEADERS, 1, h1);
    }

    // Stream 3: No Content-Length, DATA > 64 -> 413
    {
        const h3 = try enc.encode(alloc, &.{
            .{ .name = ":method", .value = "POST" },
            .{ .name = ":path", .value = "/" },
            .{ .name = ":scheme", .value = "http" },
            .{ .name = ":authority", .value = "localhost" },
            .{ .name = "content-type", .value = "text/plain" },
        });
        defer alloc.free(h3);
        try writeRawH2Frame(stream, h2_mod.FrameType.HEADERS, h2_mod.FrameFlags.END_HEADERS, 3, h3);
        const big_data = "x" ** 100;
        try writeRawH2Frame(stream, h2_mod.FrameType.DATA, h2_mod.FrameFlags.END_STREAM, 3, big_data);
    }

    var s1_413 = false;
    var s3_413 = false;
    var reads: usize = 0;
    while ((!s1_413 or !s3_413) and reads < 20) : (reads += 1) {
        const maybe_f = try readRawH2Frame(alloc, stream, 2000);
        const f = maybe_f orelse break;
        defer alloc.free(f.payload);
        if (f.frame_type == h2_mod.FrameType.HEADERS) {
            const hdrs = try dec.decode(alloc, f.payload);
            defer {
                for (hdrs) |h| h.deinit(alloc);
                alloc.free(hdrs);
            }
            for (hdrs) |h| {
                if (std.mem.eql(u8, h.name, ":status") and std.mem.eql(u8, h.value, "413")) {
                    if (f.stream_id == 1) s1_413 = true;
                    if (f.stream_id == 3) s3_413 = true;
                }
            }
        }
    }
    try std.testing.expect(s1_413);
    try std.testing.expect(s3_413);
}

test "server hardening: HTTP/2 MAX_CONCURRENT_STREAMS (REFUSED_STREAM) and Rapid Reset (GOAWAY ENHANCE_YOUR_CALM)" {
    const alloc = std.testing.allocator;
    const h2_mod = @import("h2.zig");
    const hpack_mod = @import("hpack.zig");

    var srv = try RpcServer(void).init(alloc, .{
        .max_concurrent_streams = 2,
        .max_rapid_resets = 5,
    });
    defer srv.deinit();

    _ = try srv.addMethod(echoMethod(), struct {
        fn handle(req: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
            var waited: usize = 0;
            while (!ctx.isCancelled() and waited < 200) : (waited += 1) {
                std.Thread.sleep(10 * std.time.ns_per_ms);
            }
            return .{ .ok = req };
        }
    }.handle);

    const port = try srv.start();

    // Part A: MAX_CONCURRENT_STREAMS = 2 -> 3rd stream gets RST_STREAM(REFUSED_STREAM = 0x07)
    {
        const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
        defer stream.close();

        var enc = hpack_mod.HpackEncoder.init(alloc, 4096);
        defer enc.deinit();

        try stream.writeAll(h2_mod.CLIENT_PREFACE);
        try writeRawH2Frame(stream, h2_mod.FrameType.SETTINGS, 0, 0, &.{});

        const sids = [_]u32{ 1, 3, 5 };
        for (sids) |sid| {
            const hb = try enc.encode(alloc, &.{
                .{ .name = ":method", .value = "POST" },
                .{ .name = ":path", .value = "/Echo:1001" },
                .{ .name = ":scheme", .value = "http" },
                .{ .name = ":authority", .value = "localhost" },
                .{ .name = "content-type", .value = "application/skir" },
            });
            defer alloc.free(hb);
            try writeRawH2Frame(stream, h2_mod.FrameType.HEADERS, h2_mod.FrameFlags.END_HEADERS, sid, hb);
        }

        var refused_code: ?u32 = null;
        var i: usize = 0;
        while (i < 12) : (i += 1) {
            const maybe_f = try readRawH2Frame(alloc, stream, 2000);
            const f = maybe_f orelse break;
            defer alloc.free(f.payload);
            if (f.frame_type == h2_mod.FrameType.RST_STREAM and f.stream_id == 5 and f.payload.len == 4) {
                refused_code = std.mem.readInt(u32, f.payload[0..4], .big);
                break;
            }
        }
        try std.testing.expectEqual(@as(?u32, h2_mod.H2Error.REFUSED_STREAM), refused_code);
    }

    // Part B: Rapid Reset (6 RST_STREAM frames > threshold 5 -> GOAWAY(ENHANCE_YOUR_CALM = 0x0B) + disconnect)
    {
        const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
        defer stream.close();

        var enc = hpack_mod.HpackEncoder.init(alloc, 4096);
        defer enc.deinit();

        try stream.writeAll(h2_mod.CLIENT_PREFACE);
        try writeRawH2Frame(stream, h2_mod.FrameType.SETTINGS, 0, 0, &.{});

        var rst_payload: [4]u8 = undefined;
        std.mem.writeInt(u32, &rst_payload, h2_mod.H2Error.CANCEL, .big);

        var idx: u32 = 0;
        while (idx < 6) : (idx += 1) {
            const sid: u32 = 1 + (idx * 2);
            const hb = try enc.encode(alloc, &.{
                .{ .name = ":method", .value = "POST" },
                .{ .name = ":path", .value = "/Echo:1001" },
                .{ .name = ":scheme", .value = "http" },
                .{ .name = ":authority", .value = "localhost" },
                .{ .name = "content-type", .value = "application/skir" },
            });
            defer alloc.free(hb);
            try writeRawH2Frame(stream, h2_mod.FrameType.HEADERS, h2_mod.FrameFlags.END_HEADERS, sid, hb);
            try writeRawH2Frame(stream, h2_mod.FrameType.RST_STREAM, 0, sid, &rst_payload);
        }

        var goaway_code: ?u32 = null;
        var i: usize = 0;
        while (i < 20) : (i += 1) {
            const maybe_f = try readRawH2Frame(alloc, stream, 2000);
            const f = maybe_f orelse break;
            defer alloc.free(f.payload);
            if (f.frame_type == h2_mod.FrameType.GOAWAY and f.payload.len >= 8) {
                goaway_code = std.mem.readInt(u32, f.payload[4..8], .big);
                break;
            }
        }
        try std.testing.expectEqual(@as(?u32, h2_mod.H2Error.ENHANCE_YOUR_CALM), goaway_code);
        // Connection must be closed by server after GOAWAY
        var closed_after_goaway = false;
        var drain: usize = 0;
        while (drain < 10) : (drain += 1) {
            const next_f = try readRawH2Frame(alloc, stream, 1000);
            if (next_f) |nf| {
                alloc.free(nf.payload);
            } else {
                closed_after_goaway = true;
                break;
            }
        }
        try std.testing.expect(closed_after_goaway);
    }
}

test "server hardening: Slowloris header-read timeout and HTTP/2 idle timeout" {
    const alloc = std.testing.allocator;
    const h2_mod = @import("h2.zig");

    var srv = try RpcServer(void).init(alloc, .{
        .header_read_timeout_ms = 150,
        .idle_timeout_ms = 150,
    });
    defer srv.deinit();

    const port = try srv.start();

    // 1. Slowloris HTTP/1.1 partial headers -> server closes cleanly within timeout
    {
        const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
        defer stream.close();
        try stream.writeAll("POST / HTTP/1.1\r\nHost: localhost\r\n");

        const t0 = std.time.milliTimestamp();
        var buf: [64]u8 = undefined;
        var fds = [_]std.posix.pollfd{.{
            .fd = stream.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = try std.posix.poll(&fds, 1000);
        const elapsed = std.time.milliTimestamp() - t0;
        try std.testing.expect(ready > 0);
        const n = stream.read(&buf) catch 0;
        try std.testing.expectEqual(@as(usize, 0), n);
        try std.testing.expect(elapsed < 900);
    }

    // 2. Idle HTTP/2 connection (0 active streams) -> GOAWAY(NO_ERROR) + clean close
    {
        const stream = try std.net.tcpConnectToAddress(std.net.Address.initIp4(.{ 127, 0, 0, 1 }, port));
        defer stream.close();
        try stream.writeAll(h2_mod.CLIENT_PREFACE);
        try writeRawH2Frame(stream, h2_mod.FrameType.SETTINGS, 0, 0, &.{});

        var goaway_code: ?u32 = null;
        var i: usize = 0;
        while (i < 10) : (i += 1) {
            const maybe_f = try readRawH2Frame(alloc, stream, 1000);
            const f = maybe_f orelse break;
            defer alloc.free(f.payload);
            if (f.frame_type == h2_mod.FrameType.GOAWAY and f.payload.len >= 8) {
                goaway_code = std.mem.readInt(u32, f.payload[4..8], .big);
                break;
            }
        }
        try std.testing.expectEqual(@as(?u32, h2_mod.H2Error.NO_ERROR), goaway_code);
    }
}

test "RpcServer expose_schema option controls ?list, ?studio, and empty query" {
    const alloc = std.testing.allocator;
    const echo = echoMethod();

    // Default (true): ?list, ?studio, and empty query return 200.
    {
        var srv = try RpcServer(void).init(alloc, .{});
        defer srv.deinit();
        _ = try srv.addMethod(echo, struct {
            fn handle(req: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
                return .{ .ok = try ctx.allocator.dupe(u8, req) };
            }
        }.handle);
        const port = try srv.start();

        for ([_][]const u8{
            "GET /?list HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            "GET /?studio HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        }) |raw_req| {
            const resp = try rawHttp1Exchange(alloc, port, raw_req);
            defer alloc.free(resp);
            try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200"));
        }
    }

    // expose_schema = false: ?list, ?studio, and empty query return 404; RPC calls still work.
    {
        var srv = try RpcServer(void).init(alloc, .{
            .expose_schema = false,
        });
        defer srv.deinit();
        _ = try srv.addMethod(echo, struct {
            fn handle(req: []const u8, ctx: *ServerCallContext(void)) !HandlerResult([]const u8) {
                return .{ .ok = try ctx.allocator.dupe(u8, req) };
            }
        }.handle);
        const port = try srv.start();

        for ([_][]const u8{
            "GET /?list HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            "GET /?studio HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
        }) |raw_req| {
            const resp = try rawHttp1Exchange(alloc, port, raw_req);
            defer alloc.free(resp);
            try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 404"));
            try std.testing.expect(std.mem.indexOf(u8, resp, "text/plain; charset=utf-8") != null);
            try std.testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\nnot found"));
        }

        const base_url = try srv.boundUrl(alloc);
        defer alloc.free(base_url);
        var simple = try SimpleRpcClient.init(alloc, base_url, .{});
        defer simple.deinit();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const res = try simple.invokeRemote(arena.allocator(), echo, "hello", .{});
        switch (res) {
            .ok => |val| try std.testing.expectEqualStrings("hello", val),
            .err => return error.TestUnexpectedResult,
        }
    }
}
