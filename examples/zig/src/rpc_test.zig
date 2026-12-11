const std = @import("std");
const skir_client = @import("skir_client");
const skir_rpc = @import("skir_rpc");
const service_mod = @import("skirout/service.zig");
const user_mod = @import("skirout/user.zig");
const standalone_server = @import("standalone_server.zig");

test "Embedded skir_client.Service handles unary AddUser and GetUser" {
    const allocator = std.testing.allocator;

    var store = standalone_server.UserStore.init(allocator);
    defer store.deinit();

    var service = try skir_client.Service(*standalone_server.UserStore).init(allocator);
    defer service.deinit();

    _ = try service.addMethod(service_mod.add_user_method(), struct {
        fn handle(
            _: std.mem.Allocator,
            req: service_mod.AddUserRequest,
            s: *standalone_server.UserStore,
        ) skir_client.MethodResult(service_mod.AddUserResponse) {
            s.put(req.user) catch return .{ .unknown_error = "store put failed" };
            return .{ .ok = service_mod.AddUserResponse.default };
        }
    }.handle);

    _ = try service.addMethod(service_mod.get_user_method(), struct {
        fn handle(
            alloc: std.mem.Allocator,
            req: service_mod.GetUserRequest,
            s: *standalone_server.UserStore,
        ) skir_client.MethodResult(service_mod.GetUserResponse) {
            const u = s.get(alloc, req.user_id) catch return .{ .unknown_error = "store get failed" };
            return .{ .ok = .{ .user = u } };
        }
    }.handle);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const req_alloc = arena.allocator();

    const add_json = try service_mod.AddUserRequest.serializer().serialize(
        req_alloc,
        .{ .user = user_mod.tarzan_const },
        .{ .format = .denseJson },
    );
    const add_body = try std.fmt.allocPrint(req_alloc, "AddUser:23456::{s}", .{add_json});
    const add_resp = try service.handleRequest(req_alloc, add_body, &store);
    try std.testing.expectEqual(@as(u16, 200), add_resp.status_code);

    const get_json = try service_mod.GetUserRequest.serializer().serialize(
        req_alloc,
        .{ .user_id = 123 },
        .{ .format = .denseJson },
    );
    const get_body = try std.fmt.allocPrint(req_alloc, "GetUser:12345::{s}", .{get_json});
    const get_resp = try service.handleRequest(req_alloc, get_body, &store);
    try std.testing.expectEqual(@as(u16, 200), get_resp.status_code);

    const decoded = try service_mod.GetUserResponse.serializer().deserialize(
        req_alloc,
        get_resp.data,
        .{},
    );
    try std.testing.expect(decoded.user != null);
    try std.testing.expectEqualStrings("Tarzan", decoded.user.?.name);
}

test "RpcServer end-to-end: SimpleRpcClient, StreamingRpcClient, error details, all 3 streaming modes, and health" {
    const allocator = std.testing.allocator;

    var store = standalone_server.UserStore.init(allocator);
    defer store.deinit();

    var server = try standalone_server.createServer(allocator, &store, "127.0.0.1", 0);
    defer server.deinit();

    _ = try server.start();
    const base_url = try server.boundUrl(allocator);
    defer allocator.free(base_url);

    var rpc_arena = std.heap.ArenaAllocator.init(allocator);
    defer rpc_arena.deinit();
    const rpc_alloc = rpc_arena.allocator();

    // 1. SimpleRpcClient (HTTP/1.1 unary) against standalone RpcServer
    {
        var simple = try skir_client.SimpleRpcClient.init(allocator, base_url, .{});
        defer simple.deinit();

        const add_res = try simple.invokeRemote(
            rpc_alloc,
            service_mod.add_user_method(),
            .{ .user = user_mod.tarzan_const },
            .{},
        );
        try std.testing.expect(add_res == .ok);

        const get_res = try simple.invokeRemote(
            rpc_alloc,
            service_mod.get_user_method(),
            .{ .user_id = 123 },
            .{},
        );
        switch (get_res) {
            .ok => |resp| {
                try std.testing.expect(resp.user != null);
                try std.testing.expectEqualStrings("Tarzan", resp.user.?.name);
            },
            .err => return error.TestUnexpectedError,
        }
    }

    // 2. StreamingRpcClient (HTTP/2) across all RPC modes, error details, and health
    var client = try skir_rpc.StreamingRpcClient.init(allocator, base_url, .{
        .request_compression = "gzip",
        .default_timeout_ms = 5_000,
    });
    defer client.deinit();

    // Health check
    const health_res = try client.checkHealth(rpc_alloc, "users", .{});
    switch (health_res) {
        .ok => |status| try std.testing.expectEqual(skir_rpc.ServingStatus.SERVING, status),
        .err => return error.TestUnexpectedError,
    }

    // Error detail on invalid user (JSON-serialized InvalidUserDetail)
    var invalid_user = user_mod.User.default;
    invalid_user.user_id = 0;
    invalid_user.name = "Bad";
    const err_res = try client.invokeRemote(
        rpc_alloc,
        service_mod.add_user_method(),
        .{ .user = invalid_user },
        .{},
    );
    switch (err_res) {
        .ok => return error.TestUnexpectedError,
        .err => |err| {
            try std.testing.expectEqual(skir_rpc.RpcErrorCode.invalid_argument, err.code);
            try std.testing.expect(err.detail.len > 0);
            const detail = try service_mod.InvalidUserDetail.serializer().deserialize(
                rpc_alloc,
                err.detail,
                .{ .keepUnrecognizedValues = true },
            );
            try std.testing.expectEqualStrings("user_id", detail.field);
            try std.testing.expectEqualStrings("must be greater than 0", detail.reason);
        },
    }

    // Request-streaming BatchAddUsers
    {
        var call = try client.openClientStream(rpc_alloc, service_mod.batch_add_users_method(), .{});
        defer call.deinit();

        try std.testing.expect((try call.write(.{
            .user_id = 1001,
            .name = "Ada",
            .quote = "",
            .pets = &.{},
            .subscription_status = .Premium,
        })) == .ok);
        try std.testing.expect((try call.write(.{
            .user_id = 1002,
            .name = "Grace",
            .quote = "",
            .pets = &.{},
            .subscription_status = .Free,
        })) == .ok);

        switch (try call.finish()) {
            .ok => |summary| {
                try std.testing.expectEqual(@as(i32, 2), summary.added_count);
                try std.testing.expectEqual(@as(usize, 2), summary.user_ids.len);
                try std.testing.expectEqual(@as(i32, 1001), summary.user_ids[0]);
                try std.testing.expectEqual(@as(i32, 1002), summary.user_ids[1]);
            },
            .err => return error.TestUnexpectedError,
        }
    }

    // Response-streaming WatchUsers (existing + live event)
    {
        var stream = try client.openStream(
            rpc_alloc,
            service_mod.watch_users_method(),
            .{ .include_existing = true },
            .{ .timeout_ms = 5_000 },
        );
        defer stream.deinit();

        // Trigger a live addition while the watch stream is open
        const live_res = try client.invokeRemote(
            rpc_alloc,
            service_mod.add_user_method(),
            .{ .user = .{
                .user_id = 1003,
                .name = "Alan",
                .quote = "",
                .pets = &.{},
                .subscription_status = .Free,
            } },
            .{},
        );
        try std.testing.expect(live_res == .ok);

        var seen_alan = false;
        var count: usize = 0;
        while (count < 4) : (count += 1) {
            const item = (try stream.next()) orelse return error.TestUnexpectedError;
            switch (item) {
                .ok => |ev| {
                    if (ev.user.user_id == 1003) seen_alan = true;
                },
                .err => return error.TestUnexpectedError,
            }
        }
        try std.testing.expect(seen_alan);
    }

    // Bidirectional-streaming SupportChat
    {
        var duplex = try client.openBidiStream(rpc_alloc, service_mod.support_chat_method(), .{});
        defer duplex.deinit();

        try std.testing.expect((try duplex.write(.{ .sender = "Alice", .text = "hi" })) == .ok);
        try std.testing.expect((try duplex.write(.{ .sender = "Alice", .text = "bye" })) == .ok);
        try duplex.closeSend();

        var reply_count: usize = 0;
        while (try duplex.next()) |item| {
            switch (item) {
                .ok => |reply| {
                    try std.testing.expectEqualStrings("support-bot", reply.sender);
                    reply_count += 1;
                },
                .err => return error.TestUnexpectedError,
            }
        }
        try std.testing.expectEqual(@as(usize, 2), reply_count);
    }
}
