// Zero-dependency HTTP/1.1 unary client (`skir_client.SimpleRpcClient`).
// Compatible with both the embedded `Service` (`zig build run-start-service`)
// and the standalone HTTP/2 `RpcServer` (`zig build run-standalone-server`).
//
// How to run:
//   1) Terminal 1: zig build run-start-service  (or zig build run-standalone-server)
//   2) Terminal 2: zig build run-simple-client

const std = @import("std");
const skir = @import("skir_client");
const service_mod = @import("skirout/service.zig");
const user_mod = @import("skirout/user.zig");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const rpc_alloc = arena.allocator();

    var client = try skir.SimpleRpcClient.init(allocator, "http://127.0.0.1:8787/myapi", .{});
    defer client.deinit();

    std.debug.print("\nAbout to add 2 users: John Doe and Tarzan\n", .{});

    const john: user_mod.User = .{
        .user_id = 42,
        .name = "John Doe",
        .quote = "",
        .pets = &.{},
        .subscription_status = .Free,
        ._unrecognized = null,
    };

    try addUser(&client, john, rpc_alloc);
    try addUser(&client, user_mod.tarzan_const, rpc_alloc);

    std.debug.print("Done\n", .{});

    const get_result = try client.invokeRemote(
        rpc_alloc,
        service_mod.get_user_method(),
        .{ .user_id = 123 },
        .{},
    );

    switch (get_result) {
        .ok => |resp| {
            if (resp.user) |found_user| {
                const as_json = try user_mod.User.serializer().serialize(
                    allocator,
                    found_user,
                    .{ .format = .readableJson },
                );
                defer allocator.free(as_json);
                std.debug.print("Found user: {s}\n", .{as_json});
            } else {
                std.debug.print("User not found\n", .{});
            }
        },
        .err => |rpc_err| {
            std.debug.print(
                "GetUser failed ({s}): {s}\n",
                .{ rpc_err.code.asStr(), rpc_err.message },
            );
            return error.RemoteInvocationFailed;
        },
    }
}

fn addUser(
    client: *skir.SimpleRpcClient,
    user: user_mod.User,
    rpc_alloc: std.mem.Allocator,
) !void {
    const result = try client.invokeRemote(
        rpc_alloc,
        service_mod.add_user_method(),
        .{ .user = user },
        .{},
    );

    switch (result) {
        .ok => {
            std.debug.print("Added user {s} (id={d})\n", .{ user.name, user.user_id });
        },
        .err => |rpc_err| {
            std.debug.print(
                "AddUser failed ({s}): {s}\n",
                .{ rpc_err.code.asStr(), rpc_err.message },
            );
            return error.RemoteInvocationFailed;
        },
    }
}
