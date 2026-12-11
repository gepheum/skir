const std = @import("std");
const skir_client = @import("skir_client");
const skir_rpc = @import("skir_rpc.zig");

const BidiStreamingMethod = skir_rpc.BidiStreamingMethod;
const HandlerResult = skir_rpc.HandlerResult;
const Headers = skir_rpc.Headers;
const Method = skir_rpc.Method;
const RequestStreamReader = skir_rpc.RequestStreamReader;
const RequestStreamingMethod = skir_rpc.RequestStreamingMethod;
const ResponseStreamWriter = skir_rpc.ResponseStreamWriter;
const ResponseStreamingMethod = skir_rpc.ResponseStreamingMethod;
const RpcError = skir_rpc.RpcError;
const RpcErrorCode = skir_rpc.RpcErrorCode;
const RpcServer = skir_rpc.RpcServer;
const ServerCallContext = skir_rpc.ServerCallContext;
const SimpleRpcClient = skir_rpc.SimpleRpcClient;
const StreamingRpcClient = skir_rpc.StreamingRpcClient;

fn interopEcho() Method([]const u8, []const u8) {
    return .{
        .name = "Echo",
        .number = 500,
        .request_serializer = skir_client.stringSerializer(),
        .response_serializer = skir_client.stringSerializer(),
    };
}

fn interopRange() ResponseStreamingMethod(i32, i32) {
    return .{
        .name = "Range",
        .number = 501,
        .request_serializer = skir_client.int32Serializer(),
        .response_serializer = skir_client.int32Serializer(),
    };
}

fn interopSum() RequestStreamingMethod(i32, i32) {
    return .{
        .name = "Sum",
        .number = 502,
        .request_serializer = skir_client.int32Serializer(),
        .response_serializer = skir_client.int32Serializer(),
    };
}

fn interopUpper() BidiStreamingMethod([]const u8, []const u8) {
    return .{
        .name = "Upper",
        .number = 503,
        .request_serializer = skir_client.stringSerializer(),
        .response_serializer = skir_client.stringSerializer(),
    };
}

fn resolveRepoRoot(allocator: std.mem.Allocator) ![]u8 {
    const cwd = try std.fs.cwd().realpathAlloc(allocator, "../..");
    return cwd;
}

fn fileExists(path: []const u8) bool {
    std.fs.accessAbsolute(path, .{}) catch return false;
    return true;
}

test "TypeScript (SimpleRpcClient, WebStreamingRpcClient, and Node StreamingRpcClient) interoperates with Zig RpcServer" {
    const alloc = std.testing.allocator;

    const repo_root = try resolveRepoRoot(alloc);
    defer alloc.free(repo_root);

    const ts_client_js = try std.fmt.allocPrint(alloc, "{s}/client-libraries/typescript/dist/esm/skir-client.js", .{repo_root});
    defer alloc.free(ts_client_js);
    const ts_rpc_js = try std.fmt.allocPrint(alloc, "{s}/client-libraries/typescript-rpc/dist/esm/index.js", .{repo_root});
    defer alloc.free(ts_rpc_js);
    const ts_web_js = try std.fmt.allocPrint(alloc, "{s}/client-libraries/typescript-rpc/dist/esm/web-client.js", .{repo_root});
    defer alloc.free(ts_web_js);

    if (!fileExists(ts_client_js) or !fileExists(ts_rpc_js) or !fileExists(ts_web_js)) {
        return error.SkipZigTest;
    }

    var srv = try RpcServer([]const u8).init(alloc, .{
        .host = "127.0.0.1",
        .port = 0,
        .base_path = "/interop",
        .response_compression = "gzip",
        .min_compression_bytes = 16,
        .default_auth = "anon",
        .auth_extractor = .{
            .extract_fn = struct {
                fn extract(_: ?*anyopaque, a: std.mem.Allocator, hdrs: *const Headers, _: *const ServerCallContext([]const u8)) !skir_rpc.AuthResult([]const u8) {
                    const c = hdrs.getFirst("x-client") orelse "anon";
                    return .{ .ok = try a.dupe(u8, c) };
                }
            }.extract,
        },
    });
    defer srv.deinit();

    _ = try srv.addMethod(interopEcho(), struct {
        fn h(req: []const u8, ctx: *ServerCallContext([]const u8)) !HandlerResult([]const u8) {
            if (std.mem.eql(u8, req, "fail")) {
                var err = RpcError.init(.invalid_argument, "zig rejected");
                err = try err.withDetail(ctx.allocator, "detail:from-zig ✅");
                return .{ .rpc_error = err };
            }
            try ctx.response_headers.set(ctx.allocator, "x-srv", "zig");
            try ctx.response_trailers.set(ctx.allocator, "x-trl", "ok");
            return .{ .ok = try std.fmt.allocPrint(ctx.allocator, "{s}:{s}", .{ ctx.auth, req }) };
        }
    }.h);

    _ = try srv.addMethod(interopRange(), struct {
        fn h(n: i32, writer: *ResponseStreamWriter(i32), _: *ServerCallContext([]const u8)) !HandlerResult(void) {
            var i: i32 = 1;
            while (i <= n) : (i += 1) {
                try writer.write(i);
            }
            return .{ .ok = {} };
        }
    }.h);

    _ = try srv.addMethod(interopSum(), struct {
        fn h(reader: *RequestStreamReader(i32), _: *ServerCallContext([]const u8)) !HandlerResult(i32) {
            var s: i32 = 0;
            while (try reader.next()) |v| s += v;
            return .{ .ok = s };
        }
    }.h);

    _ = try srv.addMethod(interopUpper(), struct {
        fn h(reader: *RequestStreamReader([]const u8), writer: *ResponseStreamWriter([]const u8), ctx: *ServerCallContext([]const u8)) !HandlerResult(void) {
            while (try reader.next()) |msg| {
                const up = try ctx.allocator.alloc(u8, msg.len);
                for (msg, 0..) |ch, idx| up[idx] = std.ascii.toUpper(ch);
                try writer.write(up);
            }
            return .{ .ok = {} };
        }
    }.h);

    _ = try srv.start();
    const url = try srv.boundUrl(alloc);
    defer alloc.free(url);

    const script = try std.fmt.allocPrint(
        alloc,
        \\import assert from "node:assert/strict";
        \\import {{ primitiveSerializer, SimpleRpcClient }} from "file://{s}";
        \\import {{ RpcError, StreamingRpcClient }} from "file://{s}";
        \\import {{ WebStreamingRpcClient }} from "file://{s}";
        \\
        \\const strSer = primitiveSerializer("string");
        \\const i32Ser = primitiveSerializer("int32");
        \\const Echo = {{ name: "Echo", number: 500, requestSerializer: strSer, responseSerializer: strSer, doc: "" }};
        \\const Range = {{ name: "Range", number: 501, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" }};
        \\const Sum = {{ name: "Sum", number: 502, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" }};
        \\const Upper = {{ name: "Upper", number: 503, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" }};
        \\
        \\const url = "{s}";
        \\const simple = new SimpleRpcClient(url, {{ headers: {{ "x-client": "ts-simple" }} }});
        \\assert.equal(await simple.invokeRemote(Echo, "hi-post"), "ts-simple:hi-post");
        \\assert.equal(await simple.invokeRemote(Echo, "hi-get", {{ httpMethod: "GET" }}), "ts-simple:hi-get");
        \\await assert.rejects(
        \\  () => simple.invokeRemote(Echo, "fail"),
        \\  (err) => {{
        \\    assert(err instanceof RpcError);
        \\    assert.equal(err.detail, "detail:from-zig ✅");
        \\    return true;
        \\  }},
        \\);
        \\
        \\const web = new WebStreamingRpcClient(url, {{ headers: {{ "x-client": "ts-web" }}, requestCompression: "gzip" }});
        \\assert.equal(await web.invokeRemote(Echo, "from-fetch"), "ts-web:from-fetch");
        \\const webNums = [];
        \\for await (const x of web.invokeRemote(Range, 4)) webNums.push(x);
        \\assert.deepEqual(webNums, [1, 2, 3, 4]);
        \\
        \\const h2 = new StreamingRpcClient(url, {{ headers: {{ "x-client": "ts-h2" }}, requestCompression: "gzip", minCompressionBytes: 16 }});
        \\try {{
        \\  let hdr = "", trl = "";
        \\  const big = "hello-zig-".repeat(20);
        \\  const out = await h2.invokeRemote(Echo, big, {{
        \\    onHeaders: (h) => {{ hdr = h.get("x-srv") ?? ""; }},
        \\    onTrailers: (t) => {{ trl = t.get("x-trl") ?? ""; }},
        \\  }});
        \\  assert.equal(out, "ts-h2:" + big);
        \\  assert.equal(hdr, "zig");
        \\  assert.equal(trl, "ok");
        \\
        \\  await assert.rejects(
        \\    () => h2.invokeRemote(Echo, "fail"),
        \\    (err) => {{
        \\      assert(err instanceof RpcError);
        \\      assert.equal(err.code, "invalid_argument");
        \\      assert.equal(err.detail, "detail:from-zig ✅");
        \\      return true;
        \\    }},
        \\  );
        \\
        \\  assert.equal(await h2.invokeRemote(Sum, [10, 15, 17]), 42);
        \\
        \\  const replies = [];
        \\  for await (const r of h2.invokeRemote(Upper, ["zig", "node"])) replies.push(r);
        \\  assert.deepEqual(replies, ["ZIG", "NODE"]);
        \\}} finally {{
        \\  await h2.close();
        \\}}
    ,
        .{ ts_client_js, ts_rpc_js, ts_web_js, url },
    );
    defer alloc.free(script);

    const run_res = std.process.Child.run(.{
        .allocator = alloc,
        .argv = &.{ "node", "--input-type=module", "-e", script },
    }) catch return error.SkipZigTest;
    defer {
        alloc.free(run_res.stdout);
        alloc.free(run_res.stderr);
    }

    if (run_res.term != .Exited or run_res.term.Exited != 0) {
        std.debug.print("Node interop stderr:\n{s}\nstdout:\n{s}\n", .{ run_res.stderr, run_res.stdout });
        return error.TestUnexpectedError;
    }
}

test "Zig StreamingRpcClient and SimpleRpcClient interoperate with TypeScript RpcServer" {
    const alloc = std.testing.allocator;

    const repo_root = try resolveRepoRoot(alloc);
    defer alloc.free(repo_root);

    const ts_client_js = try std.fmt.allocPrint(alloc, "{s}/client-libraries/typescript/dist/esm/skir-client.js", .{repo_root});
    defer alloc.free(ts_client_js);
    const ts_rpc_js = try std.fmt.allocPrint(alloc, "{s}/client-libraries/typescript-rpc/dist/esm/index.js", .{repo_root});
    defer alloc.free(ts_rpc_js);

    if (!fileExists(ts_client_js) or !fileExists(ts_rpc_js)) {
        return error.SkipZigTest;
    }

    const script = try std.fmt.allocPrint(
        alloc,
        \\import {{ primitiveSerializer, RpcError }} from "file://{s}";
        \\import {{ RpcServer }} from "file://{s}";
        \\
        \\const strSer = primitiveSerializer("string");
        \\const i32Ser = primitiveSerializer("int32");
        \\const Echo = {{ name: "Echo", number: 500, requestSerializer: strSer, responseSerializer: strSer, doc: "" }};
        \\const Range = {{ name: "Range", number: 501, requestSerializer: i32Ser, responseSerializer: i32Ser, responseStream: true, doc: "" }};
        \\const Sum = {{ name: "Sum", number: 502, requestSerializer: i32Ser, responseSerializer: i32Ser, requestStream: true, doc: "" }};
        \\const Upper = {{ name: "Upper", number: 503, requestSerializer: strSer, responseSerializer: strSer, requestStream: true, responseStream: true, doc: "" }};
        \\
        \\const server = new RpcServer({{ basePath: "/ts", responseCompression: "gzip", minCompressionBytes: 16 }});
        \\server.addMethod(Echo, async (req, ctx) => {{
        \\  if (req === "fail") {{
        \\    throw new RpcError("permission_denied", "ts denied", {{ detail: "detail:from-ts ✅" }});
        \\  }}
        \\  ctx.responseHeaders.set("x-srv", "ts-node");
        \\  ctx.responseTrailers.set("x-trl", "ts-done");
        \\  return "ts:" + req;
        \\}});
        \\server.addMethod(Range, async function* (n) {{
        \\  for (let i = 1; i <= n; i++) yield i;
        \\}});
        \\server.addMethod(Sum, async (reqs) => {{
        \\  let s = 0;
        \\  for await (const v of reqs) s += v;
        \\  return s;
        \\}});
        \\server.addMethod(Upper, async function* (reqs) {{
        \\  for await (const s of reqs) yield s.toUpperCase();
        \\}});
        \\
        \\const addr = await server.listen({{ port: 0, host: "127.0.0.1" }});
        \\process.stdout.write(addr.url + "\n");
        \\process.stdin.resume();
        \\process.stdin.on("end", async () => {{
        \\  await server.shutdown({{ gracePeriodMs: 100 }});
        \\  process.exit(0);
        \\}});
    ,
        .{ ts_client_js, ts_rpc_js },
    );
    defer alloc.free(script);

    var child = std.process.Child.init(&.{ "node", "--input-type=module", "-e", script }, alloc);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    child.spawn() catch return error.SkipZigTest;
    defer {
        if (child.stdin) |*in| {
            in.close();
            child.stdin = null;
        }
        _ = child.wait() catch {};
    }

    // Read printed server URL line from stdout
    var url_line_buf: [256]u8 = undefined;
    var url_len: usize = 0;
    const stdout = child.stdout.?;
    while (url_len < url_line_buf.len) {
        var one: [1]u8 = undefined;
        const n = try stdout.read(&one);
        if (n == 0) break;
        if (one[0] == '\n') break;
        url_line_buf[url_len] = one[0];
        url_len += 1;
    }
    const ts_url = std.mem.trim(u8, url_line_buf[0..url_len], " \r\n");
    try std.testing.expect(std.mem.startsWith(u8, ts_url, "http://127.0.0.1:"));

    // 1. Zig SimpleRpcClient -> TypeScript RpcServer
    {
        var simple = try SimpleRpcClient.init(alloc, ts_url, .{});
        defer simple.deinit();
        const sres = try simple.invokeRemote(alloc, interopEcho(), "from-zig-simple", .{});
        defer alloc.free(sres.ok);
        try std.testing.expectEqualStrings("ts:from-zig-simple", sres.ok);

        var serr = try simple.invokeRemote(alloc, interopEcho(), "fail", .{});
        defer serr.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.permission_denied, serr.err.code);
        try std.testing.expectEqualStrings("detail:from-ts ✅", serr.err.detail);
    }

    // 2. Zig StreamingRpcClient -> TypeScript RpcServer (all 4 modes + deflate/gzip + headers/trailers + error detail!)
    var client = try StreamingRpcClient.init(alloc, ts_url, .{
        .request_compression = "deflate",
        .min_compression_bytes = 16,
    });
    defer client.deinit();

    // Unary with headers/trailers & compression
    {
        var seen_h: ?[]u8 = null;
        defer if (seen_h) |s| alloc.free(s);
        var seen_t: ?[]u8 = null;
        defer if (seen_t) |s| alloc.free(s);
        const Ctx = struct { a: std.mem.Allocator, out: *?[]u8, k: []const u8 };
        var hc: Ctx = .{ .a = alloc, .out = &seen_h, .k = "x-srv" };
        var tc: Ctx = .{ .a = alloc, .out = &seen_t, .k = "x-trl" };
        const cb = struct {
            fn f(p: ?*anyopaque, hdrs: *const Headers) void {
                const c: *Ctx = @ptrCast(@alignCast(p.?));
                if (hdrs.getFirst(c.k)) |v| c.out.* = c.a.dupe(u8, v) catch null;
            }
        }.f;

        const big = "zig-to-ts-" ** 20;
        const res = try client.invokeRemote(alloc, interopEcho(), big, .{
            .on_headers = .{ .ctx = @ptrCast(&hc), .call_fn = cb },
            .on_trailers = .{ .ctx = @ptrCast(&tc), .call_fn = cb },
        });
        defer alloc.free(res.ok);
        const expected = try std.fmt.allocPrint(alloc, "ts:{s}", .{big});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, res.ok);
        try std.testing.expectEqualStrings("ts-node", seen_h.?);
        try std.testing.expectEqualStrings("ts-done", seen_t.?);
    }

    // RpcError detail string from TypeScript -> Zig!
    {
        var err_res = try client.invokeRemote(alloc, interopEcho(), "fail", .{});
        defer err_res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.permission_denied, err_res.err.code);
        try std.testing.expectEqualStrings("ts denied", err_res.err.message);
        try std.testing.expectEqualStrings("detail:from-ts ✅", err_res.err.detail);
    }

    // Response-streaming (taking first 3 of 5 and cancelling early via `deinit()`)
    {
        var stream = try client.openStream(alloc, interopRange(), 5, .{});
        defer stream.deinit();
        try std.testing.expectEqual(@as(i32, 1), (try stream.next()).?.ok);
        try std.testing.expectEqual(@as(i32, 2), (try stream.next()).?.ok);
        try std.testing.expectEqual(@as(i32, 3), (try stream.next()).?.ok);
    }

    // Request-streaming
    {
        var cstream = try client.openClientStream(alloc, interopSum(), .{});
        defer cstream.deinit();
        try std.testing.expect((try cstream.write(7)) == .ok);
        try std.testing.expect((try cstream.write(8)) == .ok);
        try std.testing.expect((try cstream.write(9)) == .ok);
        const sum_res = try cstream.finish();
        try std.testing.expectEqual(@as(i32, 24), sum_res.ok);
    }

    // Bidirectional-streaming
    {
        var bidi = try client.openBidiStream(alloc, interopUpper(), .{});
        defer bidi.deinit();
        try std.testing.expect((try bidi.write("hello")) == .ok);
        try std.testing.expect((try bidi.write("typescript")) == .ok);
        try bidi.closeSend();

        const up1 = (try bidi.next()).?;
        defer alloc.free(up1.ok);
        const up2 = (try bidi.next()).?;
        defer alloc.free(up2.ok);
        try std.testing.expect((try bidi.next()) == null);
        try std.testing.expectEqualStrings("HELLO", up1.ok);
        try std.testing.expectEqualStrings("TYPESCRIPT", up2.ok);
    }
}

test "Python (SimpleRpcClient and StreamingRpcClient) interoperates with Zig RpcServer" {
    const alloc = std.testing.allocator;

    const repo_root = try resolveRepoRoot(alloc);
    defer alloc.free(repo_root);

    const py_bin = try std.fmt.allocPrint(alloc, "{s}/client-libraries/python-rpc/.venv/bin/python", .{repo_root});
    defer alloc.free(py_bin);
    if (!fileExists(py_bin)) return error.SkipZigTest;

    var srv = try RpcServer([]const u8).init(alloc, .{
        .host = "127.0.0.1",
        .port = 0,
        .base_path = "/py-interop",
        .response_compression = "gzip",
        .min_compression_bytes = 16,
        .default_auth = "anon",
        .auth_extractor = .{
            .extract_fn = struct {
                fn extract(_: ?*anyopaque, a: std.mem.Allocator, hdrs: *const Headers, _: *const ServerCallContext([]const u8)) !skir_rpc.AuthResult([]const u8) {
                    const c = hdrs.getFirst("x-client") orelse "anon";
                    return .{ .ok = try a.dupe(u8, c) };
                }
            }.extract,
        },
    });
    defer srv.deinit();

    _ = try srv.addMethod(interopEcho(), struct {
        fn h(req: []const u8, ctx: *ServerCallContext([]const u8)) !HandlerResult([]const u8) {
            if (std.mem.eql(u8, req, "fail")) {
                var err = RpcError.init(.resource_exhausted, "zig quota exceeded");
                err = try err.withDetail(ctx.allocator, "detail:zig-to-py ✅");
                return .{ .rpc_error = err };
            }
            try ctx.response_headers.set(ctx.allocator, "x-srv", "zig");
            try ctx.response_trailers.set(ctx.allocator, "x-trl", "ok");
            return .{ .ok = try std.fmt.allocPrint(ctx.allocator, "{s}:{s}", .{ ctx.auth, req }) };
        }
    }.h);

    _ = try srv.addMethod(interopRange(), struct {
        fn h(n: i32, writer: *ResponseStreamWriter(i32), _: *ServerCallContext([]const u8)) !HandlerResult(void) {
            var i: i32 = 1;
            while (i <= n) : (i += 1) try writer.write(i);
            return .{ .ok = {} };
        }
    }.h);

    _ = try srv.addMethod(interopSum(), struct {
        fn h(reader: *RequestStreamReader(i32), _: *ServerCallContext([]const u8)) !HandlerResult(i32) {
            var s: i32 = 0;
            while (try reader.next()) |v| s += v;
            return .{ .ok = s };
        }
    }.h);

    _ = try srv.addMethod(interopUpper(), struct {
        fn h(reader: *RequestStreamReader([]const u8), writer: *ResponseStreamWriter([]const u8), ctx: *ServerCallContext([]const u8)) !HandlerResult(void) {
            while (try reader.next()) |msg| {
                const up = try ctx.allocator.alloc(u8, msg.len);
                for (msg, 0..) |ch, idx| up[idx] = std.ascii.toUpper(ch);
                try writer.write(up);
            }
            return .{ .ok = {} };
        }
    }.h);

    _ = try srv.start();
    const url = try srv.boundUrl(alloc);
    defer alloc.free(url);

    const script = try std.fmt.allocPrint(
        alloc,
        \\import asyncio
        \\import skir
        \\from skir import BidiStreamingMethod, Method, RequestStreamingMethod, ResponseStreamingMethod, RpcError, SimpleRpcClient
        \\from skir_rpc import StreamingRpcClient
        \\
        \\STR = skir.primitive_serializer("string")
        \\I32 = skir.primitive_serializer("int32")
        \\Echo = Method("Echo", 500, STR, STR)
        \\Range = ResponseStreamingMethod("Range", 501, I32, I32)
        \\Sum = RequestStreamingMethod("Sum", 502, I32, I32)
        \\Upper = BidiStreamingMethod("Upper", 503, STR, STR)
        \\
        \\url = "{s}"
        \\
        \\async def main():
        \\    simple = SimpleRpcClient(url, headers={{"x-client": "py-simple"}})
        \\    assert simple.invoke_remote(Echo, "post-hi") == "py-simple:post-hi"
        \\
        \\    for codec in ("gzip", "deflate"):
        \\        async with StreamingRpcClient(
        \\            url,
        \\            headers={{"x-client": f"py-{{codec}}"}},
        \\            request_compression=codec,
        \\            min_compression_bytes=16,
        \\        ) as client:
        \\            hdrs, trls = [], []
        \\            big = "hello-from-python-" * 15
        \\            out = await client.invoke_remote(Echo, big, on_headers=hdrs.append, on_trailers=trls.append)
        \\            assert out == f"py-{{codec}}:{{big}}"
        \\            assert hdrs[0].get("x-srv") == "zig"
        \\            assert trls[0].get("x-trl") == "ok"
        \\
        \\            try:
        \\                await client.invoke_remote(Echo, "fail")
        \\                raise AssertionError("expected RpcError")
        \\            except RpcError as err:
        \\                assert err.code == "resource_exhausted"
        \\                assert err.detail == "detail:zig-to-py ✅"
        \\
        \\            nums = [x async for x in client.invoke_remote(Range, 4)]
        \\            assert nums == [1, 2, 3, 4]
        \\
        \\            assert await client.invoke_remote(Sum, [11, 13, 18]) == 42
        \\
        \\            async with client.open_stream(Upper) as bidi:
        \\                await bidi.write("zig")
        \\                await bidi.write("python")
        \\                bidi.end()
        \\                replies = [m async for m in bidi]
        \\            assert replies == ["ZIG", "PYTHON"]
        \\
        \\asyncio.run(main())
    ,
        .{url},
    );
    defer alloc.free(script);

    const run_res = std.process.Child.run(.{
        .allocator = alloc,
        .argv = &.{ py_bin, "-c", script },
    }) catch return error.SkipZigTest;
    defer {
        alloc.free(run_res.stdout);
        alloc.free(run_res.stderr);
    }

    if (run_res.term != .Exited or run_res.term.Exited != 0) {
        std.debug.print("Python interop stderr:\n{s}\nstdout:\n{s}\n", .{ run_res.stderr, run_res.stdout });
        return error.TestUnexpectedError;
    }
}

test "Zig StreamingRpcClient and SimpleRpcClient interoperate with Python RpcServer" {
    const alloc = std.testing.allocator;

    const repo_root = try resolveRepoRoot(alloc);
    defer alloc.free(repo_root);

    const py_bin = try std.fmt.allocPrint(alloc, "{s}/client-libraries/python-rpc/.venv/bin/python", .{repo_root});
    defer alloc.free(py_bin);
    if (!fileExists(py_bin)) return error.SkipZigTest;

    const script =
        \\import asyncio, sys
        \\import skir
        \\from skir import BidiStreamingMethod, Method, RequestStreamingMethod, ResponseStreamingMethod, RpcError
        \\from skir_rpc import RpcServer
        \\
        \\STR = skir.primitive_serializer("string")
        \\I32 = skir.primitive_serializer("int32")
        \\Echo = Method("Echo", 500, STR, STR)
        \\Range = ResponseStreamingMethod("Range", 501, I32, I32)
        \\Sum = RequestStreamingMethod("Sum", 502, I32, I32)
        \\Upper = BidiStreamingMethod("Upper", 503, STR, STR)
        \\
        \\async def main():
        \\    server = RpcServer(base_path="/py", response_compression="gzip", min_compression_bytes=16)
        \\
        \\    def echo(req, ctx):
        \\        if req == "fail":
        \\            raise RpcError("not_found", "py missing", detail="detail:from-py ✅")
        \\        ctx.response_headers.set("x-srv", "python")
        \\        ctx.response_trailers.set("x-trl", "py-done")
        \\        return "py:" + req
        \\
        \\    async def rng(n):
        \\        for i in range(1, n + 1):
        \\            yield i
        \\
        \\    async def total(reqs):
        \\        s = 0
        \\        async for v in reqs:
        \\            s += v
        \\        return s
        \\
        \\    async def upper(reqs):
        \\        async for s in reqs:
        \\            yield s.upper()
        \\
        \\    server.add_method(Echo, echo)
        \\    server.add_method(Range, rng)
        \\    server.add_method(Sum, total)
        \\    server.add_method(Upper, upper)
        \\
        \\    addr = await server.listen(port=0, host="127.0.0.1")
        \\    sys.stdout.write(addr.url + "\n")
        \\    sys.stdout.flush()
        \\    loop = asyncio.get_running_loop()
        \\    await loop.run_in_executor(None, sys.stdin.read)
        \\    await server.shutdown(grace_period_secs=0.1)
        \\
        \\asyncio.run(main())
    ;

    var child = std.process.Child.init(&.{ py_bin, "-c", script }, alloc);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Inherit;
    child.spawn() catch return error.SkipZigTest;
    defer {
        if (child.stdin) |*in| {
            in.close();
            child.stdin = null;
        }
        _ = child.wait() catch {};
    }

    var url_line_buf: [256]u8 = undefined;
    var url_len: usize = 0;
    const stdout = child.stdout.?;
    while (url_len < url_line_buf.len) {
        var one: [1]u8 = undefined;
        const n = try stdout.read(&one);
        if (n == 0) break;
        if (one[0] == '\n') break;
        url_line_buf[url_len] = one[0];
        url_len += 1;
    }
    const py_url = std.mem.trim(u8, url_line_buf[0..url_len], " \r\n");
    try std.testing.expect(std.mem.startsWith(u8, py_url, "http://127.0.0.1:"));

    // 1. Zig SimpleRpcClient -> Python RpcServer
    {
        var simple = try SimpleRpcClient.init(alloc, py_url, .{});
        defer simple.deinit();
        const sres = try simple.invokeRemote(alloc, interopEcho(), "from-zig-simple", .{});
        defer alloc.free(sres.ok);
        try std.testing.expectEqualStrings("py:from-zig-simple", sres.ok);
    }

    // 2. Zig StreamingRpcClient -> Python RpcServer
    var client = try StreamingRpcClient.init(alloc, py_url, .{
        .request_compression = "gzip",
        .min_compression_bytes = 16,
    });
    defer client.deinit();

    {
        var seen_h: ?[]u8 = null;
        defer if (seen_h) |s| alloc.free(s);
        var seen_t: ?[]u8 = null;
        defer if (seen_t) |s| alloc.free(s);
        const Ctx = struct { a: std.mem.Allocator, out: *?[]u8, k: []const u8 };
        var hc: Ctx = .{ .a = alloc, .out = &seen_h, .k = "x-srv" };
        var tc: Ctx = .{ .a = alloc, .out = &seen_t, .k = "x-trl" };
        const cb = struct {
            fn f(p: ?*anyopaque, hdrs: *const Headers) void {
                const c: *Ctx = @ptrCast(@alignCast(p.?));
                if (hdrs.getFirst(c.k)) |v| c.out.* = c.a.dupe(u8, v) catch null;
            }
        }.f;

        const big = "zig-to-python-" ** 16;
        const res = try client.invokeRemote(alloc, interopEcho(), big, .{
            .on_headers = .{ .ctx = @ptrCast(&hc), .call_fn = cb },
            .on_trailers = .{ .ctx = @ptrCast(&tc), .call_fn = cb },
        });
        defer alloc.free(res.ok);
        const expected = try std.fmt.allocPrint(alloc, "py:{s}", .{big});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, res.ok);
        try std.testing.expectEqualStrings("python", seen_h.?);
        try std.testing.expectEqualStrings("py-done", seen_t.?);
    }

    // RpcError detail string from Python -> Zig
    {
        var err_res = try client.invokeRemote(alloc, interopEcho(), "fail", .{});
        defer err_res.err.deinit(alloc);
        try std.testing.expectEqual(RpcErrorCode.not_found, err_res.err.code);
        try std.testing.expectEqualStrings("py missing", err_res.err.message);
        try std.testing.expectEqualStrings("detail:from-py ✅", err_res.err.detail);
    }

    // Response-streaming (early `deinit()` cancellation after 3 items)
    {
        var stream = try client.openStream(alloc, interopRange(), 5, .{});
        defer stream.deinit();
        try std.testing.expectEqual(@as(i32, 1), (try stream.next()).?.ok);
        try std.testing.expectEqual(@as(i32, 2), (try stream.next()).?.ok);
        try std.testing.expectEqual(@as(i32, 3), (try stream.next()).?.ok);
    }

    // Request-streaming
    {
        var cstream = try client.openClientStream(alloc, interopSum(), .{});
        defer cstream.deinit();
        try std.testing.expect((try cstream.write(10)) == .ok);
        try std.testing.expect((try cstream.write(20)) == .ok);
        try std.testing.expect((try cstream.write(30)) == .ok);
        const sum_res = try cstream.finish();
        try std.testing.expectEqual(@as(i32, 60), sum_res.ok);
    }

    // Bidirectional-streaming
    {
        var bidi = try client.openBidiStream(alloc, interopUpper(), .{});
        defer bidi.deinit();
        try std.testing.expect((try bidi.write("hello")) == .ok);
        try std.testing.expect((try bidi.write("python")) == .ok);
        try bidi.closeSend();

        const up1 = (try bidi.next()).?;
        defer alloc.free(up1.ok);
        const up2 = (try bidi.next()).?;
        defer alloc.free(up2.ok);
        try std.testing.expect((try bidi.next()) == null);
        try std.testing.expectEqualStrings("HELLO", up1.ok);
        try std.testing.expectEqualStrings("PYTHON", up2.ok);
    }
}
