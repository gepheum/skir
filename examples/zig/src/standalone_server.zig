// Standalone HTTP/2 + HTTP/1.1 SkirRPC server (`skir_rpc.RpcServer`).
//
// How to run:
//   1) Terminal 1: zig build run-standalone-server
//   2) Terminal 2: zig build run-streaming-client
//              or: zig build run-simple-client
//
// While running:
//   - Interactive Skir Studio UI: http://127.0.0.1:8787/myapi?studio
//   - Health check endpoint:      http://127.0.0.1:8787/myapi/healthz?service=users

const std = @import("std");
const skir_rpc = @import("skir_rpc");
const service_mod = @import("skirout/service.zig");
const user_mod = @import("skirout/user.zig");

const StoredUser = struct {
    arena: std.heap.ArenaAllocator,
    user: user_mod.User,
};

const StoredEvent = struct {
    arena: std.heap.ArenaAllocator,
    event: service_mod.UserAddedEvent,
};

pub const UserStore = struct {
    mutex: std.Thread.Mutex = .{},
    backing_allocator: std.mem.Allocator,
    map: std.AutoHashMap(i32, StoredUser),
    events: std.ArrayListUnmanaged(StoredEvent) = .empty,

    pub fn init(allocator: std.mem.Allocator) UserStore {
        return .{
            .backing_allocator = allocator,
            .map = std.AutoHashMap(i32, StoredUser).init(allocator),
        };
    }

    pub fn deinit(self: *UserStore) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.arena.deinit();
        }
        self.map.deinit();
        for (self.events.items) |*ev| {
            ev.arena.deinit();
        }
        self.events.deinit(self.backing_allocator);
    }

    pub fn get(self: *UserStore, allocator: std.mem.Allocator, user_id: i32) !?user_mod.User {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.map.getPtr(user_id)) |stored| {
            return try stored.user.clone(allocator);
        }
        return null;
    }

    pub fn put(self: *UserStore, user: user_mod.User) !void {
        var user_arena = std.heap.ArenaAllocator.init(self.backing_allocator);
        errdefer user_arena.deinit();
        const cloned_user = try user.clone(user_arena.allocator());

        var event_arena = std.heap.ArenaAllocator.init(self.backing_allocator);
        errdefer event_arena.deinit();
        const event_user = try user.clone(event_arena.allocator());
        const event: service_mod.UserAddedEvent = .{
            .user = event_user,
            .added_at = .{ .unix_millis = std.time.milliTimestamp() },
        };

        self.mutex.lock();
        const old = self.map.fetchPut(cloned_user.user_id, .{
            .arena = user_arena,
            .user = cloned_user,
        }) catch |err| {
            self.mutex.unlock();
            return err;
        };
        self.events.append(self.backing_allocator, .{
            .arena = event_arena,
            .event = event,
        }) catch |err| {
            self.mutex.unlock();
            if (old) |entry| entry.value.arena.deinit();
            return err;
        };
        self.mutex.unlock();

        if (old) |entry| entry.value.arena.deinit();
    }

    pub fn snapshotUsers(
        self: *UserStore,
        allocator: std.mem.Allocator,
    ) !struct { users: []user_mod.User, event_cursor: usize } {
        self.mutex.lock();
        defer self.mutex.unlock();

        var list = std.ArrayListUnmanaged(user_mod.User).empty;
        errdefer list.deinit(allocator);

        var it = self.map.valueIterator();
        while (it.next()) |stored| {
            try list.append(allocator, try stored.user.clone(allocator));
        }
        return .{
            .users = try list.toOwnedSlice(allocator),
            .event_cursor = self.events.items.len,
        };
    }

    pub fn currentEventCursor(self: *UserStore) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.events.items.len;
    }

    pub fn nextEvent(
        self: *UserStore,
        allocator: std.mem.Allocator,
        cursor: *usize,
    ) !?service_mod.UserAddedEvent {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (cursor.* < self.events.items.len) {
            const ev = self.events.items[cursor.*].event;
            cursor.* += 1;
            return try ev.clone(allocator);
        }
        return null;
    }
};

pub const AppContext = struct {
    store: *UserStore,
};

fn extractContext(
    raw_ctx: ?*anyopaque,
    _: std.mem.Allocator,
    _: *const skir_rpc.Headers,
    _: *const skir_rpc.ServerCallContext(AppContext),
) !skir_rpc.AuthResult(AppContext) {
    const store: *UserStore = @ptrCast(@alignCast(raw_ctx.?));
    return .{ .ok = .{ .store = store } };
}

fn validateUser(
    allocator: std.mem.Allocator,
    user: user_mod.User,
) !?skir_rpc.RpcError {
    if (user.user_id <= 0) {
        const detail_json = try service_mod.InvalidUserDetail.serializer().serialize(
            allocator,
            .{
                .field = "user_id",
                .reason = "must be greater than 0",
            },
            .{ .format = .denseJson },
        );
        defer allocator.free(detail_json);
        var err = skir_rpc.RpcError.init(.invalid_argument, "user_id must be positive");
        err = try err.withDetail(allocator, detail_json);
        return err;
    }
    if (std.mem.trim(u8, user.name, " \t\r\n").len == 0) {
        const detail_json = try service_mod.InvalidUserDetail.serializer().serialize(
            allocator,
            .{
                .field = "name",
                .reason = "must not be blank",
            },
            .{ .format = .denseJson },
        );
        defer allocator.free(detail_json);
        var err = skir_rpc.RpcError.init(.invalid_argument, "name must not be empty");
        err = try err.withDetail(allocator, detail_json);
        return err;
    }
    return null;
}

fn getUser(
    req: service_mod.GetUserRequest,
    ctx: *skir_rpc.ServerCallContext(AppContext),
) !skir_rpc.HandlerResult(service_mod.GetUserResponse) {
    const found = try ctx.auth.store.get(ctx.allocator, req.user_id);
    return .{ .ok = .{ .user = found } };
}

fn addUser(
    req: service_mod.AddUserRequest,
    ctx: *skir_rpc.ServerCallContext(AppContext),
) !skir_rpc.HandlerResult(service_mod.AddUserResponse) {
    if (try validateUser(ctx.allocator, req.user)) |rpc_err| {
        return .{ .rpc_error = rpc_err };
    }
    try ctx.auth.store.put(req.user);
    return .{ .ok = service_mod.AddUserResponse.default };
}

fn watchUsers(
    req: service_mod.WatchUsersRequest,
    writer: *skir_rpc.ResponseStreamWriter(service_mod.UserAddedEvent),
    ctx: *skir_rpc.ServerCallContext(AppContext),
) !void {
    try writer.flushHeaders();

    var cursor: usize = 0;
    if (req.include_existing) {
        const snap = try ctx.auth.store.snapshotUsers(ctx.allocator);
        cursor = snap.event_cursor;
        for (snap.users) |u| {
            if (ctx.isCancelled()) return;
            try writer.write(.{
                .user = u,
                .added_at = .{ .unix_millis = std.time.milliTimestamp() },
            });
        }
    } else {
        cursor = ctx.auth.store.currentEventCursor();
    }

    while (!ctx.isCancelled()) {
        if (try ctx.auth.store.nextEvent(ctx.allocator, &cursor)) |ev| {
            try writer.write(ev);
        } else {
            std.Thread.sleep(10 * std.time.ns_per_ms);
        }
    }
}

fn batchAddUsers(
    reader: *skir_rpc.RequestStreamReader(user_mod.User),
    ctx: *skir_rpc.ServerCallContext(AppContext),
) !skir_rpc.HandlerResult(service_mod.BatchAddUsersSummary) {
    var ids = std.ArrayListUnmanaged(i32).empty;
    while (try reader.next()) |user| {
        if (try validateUser(ctx.allocator, user)) |rpc_err| {
            return .{ .rpc_error = rpc_err };
        }
        try ctx.auth.store.put(user);
        try ids.append(ctx.allocator, user.user_id);
    }
    return .{ .ok = .{
        .added_count = @intCast(ids.items.len),
        .user_ids = try ids.toOwnedSlice(ctx.allocator),
    } };
}

fn supportChat(
    reader: *skir_rpc.RequestStreamReader(service_mod.ChatMessage),
    writer: *skir_rpc.ResponseStreamWriter(service_mod.ChatMessage),
    ctx: *skir_rpc.ServerCallContext(AppContext),
) !skir_rpc.HandlerResult(void) {
    while (try reader.next()) |msg| {
        const reply_text = try std.fmt.allocPrint(
            ctx.allocator,
            "Thanks {s}, we received: {s}",
            .{ msg.sender, msg.text },
        );
        try writer.write(.{
            .sender = "support-bot",
            .text = reply_text,
        });
    }
    return .{ .ok = {} };
}

pub fn createServer(
    allocator: std.mem.Allocator,
    store: *UserStore,
    host: []const u8,
    port: u16,
) !*skir_rpc.RpcServer(AppContext) {
    var server = try skir_rpc.RpcServer(AppContext).init(allocator, .{
        .host = host,
        .port = port,
        .base_path = "/myapi",
        .response_compression = "gzip",
        .auth_extractor = .{
            .ctx = @ptrCast(store),
            .extract_fn = extractContext,
        },
    });
    errdefer server.deinit();

    _ = try server.addMethod(service_mod.get_user_method(), getUser);
    _ = try server.addMethod(service_mod.add_user_method(), addUser);
    _ = try server.addMethod(
        service_mod.watch_users_method(),
        skir_rpc.usingStreamWriter(
            AppContext,
            service_mod.WatchUsersRequest,
            service_mod.UserAddedEvent,
            watchUsers,
        ),
    );
    _ = try server.addMethod(service_mod.batch_add_users_method(), batchAddUsers);
    _ = try server.addMethod(service_mod.support_chat_method(), supportChat);
    _ = try server.setHealthStatus("users", .SERVING);

    return server;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var store = UserStore.init(allocator);
    defer store.deinit();

    var server = try createServer(allocator, &store, "127.0.0.1", 8787);
    defer server.deinit();

    const bound_port = try server.bind();
    std.debug.print(
        "Standalone SkirRPC server listening on http://127.0.0.1:{d}/myapi\n",
        .{bound_port},
    );
    std.debug.print(
        "  Skir Studio:  http://127.0.0.1:{d}/myapi?studio\n",
        .{bound_port},
    );
    std.debug.print(
        "  Health check: http://127.0.0.1:{d}/myapi/healthz?service=users\n",
        .{bound_port},
    );

    try server.serve();
}
