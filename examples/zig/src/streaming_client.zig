// Full-featured HTTP/2 SkirRPC client (`skir_rpc.StreamingRpcClient`).
// Demonstrates unary RPCs, typed error details, request-streaming,
// response-streaming, bidirectional streaming, and health checking.
//
// How to run:
//   1) Terminal 1: zig build run-standalone-server
//   2) Terminal 2: zig build run-streaming-client

const std = @import("std");
const skir_rpc = @import("skir_rpc");
const service_mod = @import("skirout/service.zig");
const user_mod = @import("skirout/user.zig");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const rpc_alloc = arena.allocator();

    var client = try skir_rpc.StreamingRpcClient.init(
        allocator,
        "http://127.0.0.1:8787/myapi",
        .{
            .request_compression = "gzip",
            .default_timeout_ms = 5_000,
        },
    );
    defer client.deinit();

    // 1. Health check
    std.debug.print("=== 1. Health check ===\n", .{});
    const health = try client.checkHealth(rpc_alloc, "users", .{});
    switch (health) {
        .ok => |status| std.debug.print("Health(users): {s}\n", .{@tagName(status)}),
        .err => |err| {
            std.debug.print("Health check failed ({s}): {s}\n", .{ err.code.asStr(), err.message });
            return error.HealthCheckFailed;
        },
    }

    // 2. Unary AddUser + GetUser
    std.debug.print("\n=== 2. Unary AddUser & GetUser ===\n", .{});
    const add_res = try client.invokeRemote(
        rpc_alloc,
        service_mod.add_user_method(),
        .{ .user = user_mod.tarzan_const },
        .{},
    );
    if (add_res == .err) return error.AddUserFailed;

    const get_res = try client.invokeRemote(
        rpc_alloc,
        service_mod.get_user_method(),
        .{ .user_id = user_mod.tarzan_const.user_id },
        .{},
    );
    switch (get_res) {
        .ok => |resp| {
            if (resp.user) |u| {
                std.debug.print("Fetched user: {s} (id={d})\n", .{ u.name, u.user_id });
            }
        },
        .err => return error.GetUserFailed,
    }

    // 3. Error detail (JSON-serialized InvalidUserDetail)
    std.debug.print("\n=== 3. Error detail ===\n", .{});
    var bad_user = user_mod.User.default;
    bad_user.user_id = 0;
    bad_user.name = "Invalid";
    const bad_res = try client.invokeRemote(
        rpc_alloc,
        service_mod.add_user_method(),
        .{ .user = bad_user },
        .{},
    );
    switch (bad_res) {
        .ok => return error.ExpectedInvalidArgument,
        .err => |err| {
            std.debug.print("Caught RpcError ({s}): {s}\n", .{ err.code.asStr(), err.message });
            if (err.detail.len > 0) {
                const detail = try service_mod.InvalidUserDetail.serializer().deserialize(
                    rpc_alloc,
                    err.detail,
                    .{ .keepUnrecognizedValues = true },
                );
                std.debug.print(
                    "  InvalidUserDetail: field={s}, reason={s}\n",
                    .{ detail.field, detail.reason },
                );
            }
        },
    }

    // 4. Request-streaming BatchAddUsers
    std.debug.print("\n=== 4. Request-streaming BatchAddUsers ===\n", .{});
    {
        var call = try client.openClientStream(rpc_alloc, service_mod.batch_add_users_method(), .{});
        defer call.deinit();

        const batch = [_]user_mod.User{
            .{
                .user_id = 1001,
                .name = "Ada Lovelace",
                .quote = "Imagination is the Discovering Faculty.",
                .pets = &.{},
                .subscription_status = .Premium,
            },
            .{
                .user_id = 1002,
                .name = "Grace Hopper",
                .quote = "It is easier to ask forgiveness than permission.",
                .pets = &.{},
                .subscription_status = .Free,
            },
        };
        for (batch) |u| {
            if ((try call.write(u)) == .err) return error.BatchWriteFailed;
        }
        switch (try call.finish()) {
            .ok => |summary| {
                std.debug.print("Batch added {d} users: {any}\n", .{
                    summary.added_count,
                    summary.user_ids,
                });
            },
            .err => return error.BatchFinishFailed,
        }
    }

    // 5. Response-streaming WatchUsers
    std.debug.print("\n=== 5. Response-streaming WatchUsers ===\n", .{});
    {
        var stream = try client.openStream(
            rpc_alloc,
            service_mod.watch_users_method(),
            .{ .include_existing = true },
            .{ .timeout_ms = 5_000 },
        );
        defer stream.deinit();

        var received: usize = 0;
        while (try stream.next()) |item| {
            switch (item) {
                .ok => |ev| {
                    std.debug.print(
                        "  Watched user: {s} (id={d})\n",
                        .{ ev.user.name, ev.user.user_id },
                    );
                    received += 1;
                    if (received >= 3) break;
                },
                .err => return error.WatchUsersFailed,
            }
        }
    }

    // 6. Bidirectional-streaming SupportChat
    std.debug.print("\n=== 6. Bidirectional-streaming SupportChat ===\n", .{});
    {
        var duplex = try client.openBidiStream(rpc_alloc, service_mod.support_chat_method(), .{});
        defer duplex.deinit();

        const messages = [_]service_mod.ChatMessage{
            .{ .sender = "Alice", .text = "Hello support!" },
            .{ .sender = "Alice", .text = "How do I upgrade my plan?" },
        };
        for (messages) |msg| {
            if ((try duplex.write(msg)) == .err) return error.ChatWriteFailed;
        }
        try duplex.closeSend();

        while (try duplex.next()) |item| {
            switch (item) {
                .ok => |reply| {
                    std.debug.print("  [{s}]: {s}\n", .{ reply.sender, reply.text });
                },
                .err => return error.ChatReadFailed,
            }
        }
    }
}
