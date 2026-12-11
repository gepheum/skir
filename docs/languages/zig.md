# Zig

This guide explains how to use Skir in a Zig project.

## Set up

In your `skir.yml` file, add the following snippet under `generators`:

```yaml
- mod: skir-zig-gen
  outDir: ./src/skirout
  config: {}
```

The generated Zig code has a runtime dependency on `skir_client`. Add it to your `build.zig.zon`:

```zig
.dependencies = .{
    .skir_client = .{
        .url = "https://github.com/gepheum/skir-zig-client/archive/refs/heads/main.tar.gz",
        .hash = "<hash printed by zig fetch>",
    },
},
```

Then fetch the archive once to get the hash:

```bash
zig fetch https://github.com/gepheum/skir-zig-client/archive/refs/heads/main.tar.gz
```

For more information, see this Zig project [example](https://github.com/gepheum/skir-zig-example).

## Generated code guide

The examples below are for the code generated from [this](https://github.com/gepheum/skir-zig-example/blob/main/skir-src/user.skir) .skir file.

### Referring to generated symbols

```zig
// Import the Zig module generated from "user.skir".
const user_mod = @import("skirout/user.zig");
const skir = @import("skir_client.zig");

// Now you can use: user_mod.User, user_mod.UserRegistry,
// user_mod.SubscriptionStatus, user_mod.tarzan_const, etc.
```

### Structs

Skir generates a plain Zig struct for every struct in the .skir file. All fields are value types; the struct is not heap-allocated by the generator.

```zig
// Skir generates a plain Zig struct for each struct in the .skir schema.
const john: user_mod.User = .{
    .user_id = 42,
    .name = "John Doe",
    .quote = "Coffee is just a socially acceptable form of rage.",
    .pets = &.{.{
        .name = "Dumbo",
        .height_in_meters = 1.0,
        .picture = "🐘",
        ._unrecognized = null,
    }},
    .subscription_status = .Free,
    ._unrecognized = null, // Present in every struct; always set to null
};

std.debug.print("{s}\n", .{john.name});
// John Doe
```

#### Default value

```zig
// To create a value with only some fields set, start from the default
// and override what you need. All other fields keep their default values.
var jane = user_mod.User.default;
jane.name = "Jane";
jane.quote = "I came, I saw, I deleted the cache.";
std.debug.print("{s}\n", .{jane.name});
// Jane
std.debug.print("{d}\n", .{jane.user_id});
// 0
```

#### Creating modified copies

```zig
// For a shallow copy, use a plain assignment.
var evil_jane = jane;
evil_jane.name = "Evil Jane";

// For a deep copy, use clone().
var evil_john = try john.clone(arena_allocator);
evil_john.name = "Evil John";
evil_john.quote = "I solemnly swear I am up to no good.";

std.debug.print("{s}\n", .{evil_john.name});
// Evil John
std.debug.print("{d}\n", .{evil_john.user_id});
// 42
```

### Enums

The definition of the `SubscriptionStatus` enum in the .skir file is:

```skir
enum SubscriptionStatus {
  free;
  trial: Trial;
  premium;
}
```

Skir generates a tagged union for every enum in the .skir file.

#### Making enum values

```zig
const trial_payload: user_mod.SubscriptionStatus.Trial_ = .{
    .start_time = .{ .unix_millis = 1_744_974_198_000 },
    ._unrecognized = null,
};

const some_statuses = [_]user_mod.SubscriptionStatus{
    user_mod.SubscriptionStatus.unknown,
    .Free,
    .Premium,
    .{ .Trial = &trial_payload },
};
_ = some_statuses;
```

#### Conditions on enums

```zig
fn subscriptionInfoText(status: user_mod.SubscriptionStatus) []const u8 {
    return switch (status) {
        .Unknown => "Unknown subscription status",
        .Free => "Free user",
        .Trial => |trial| blk: {
            _ = trial;
            break :blk "On trial since (some timestamp)";
        },
        .Premium => "Premium user",
    };
}

std.debug.print("{s}\n", .{subscriptionInfoText(john.subscription_status)});
// Free user
std.debug.print("{s}\n", .{subscriptionInfoText(user_mod.SubscriptionStatus.unknown)});
// Unknown subscription status
std.debug.print("{s}\n", .{subscriptionInfoText(.{ .Trial = &trial_payload })});
// On trial since (some timestamp)
```

### Serialization

`User.serializer()` returns a serializer which can serialize and deserialize instances of `User`.

```zig
const user_serializer = user_mod.User.serializer();

const john_dense_json = try user_serializer.serialize(
    arena_allocator,
    john,
    .{ .format = .denseJson },
);
std.debug.print("{s}\n", .{john_dense_json});
// [42,"John Doe","Coffee is just a socially acceptable form of rage.",[["Dumbo",1,"🐘"]],1]

const john_readable_json = try user_serializer.serialize(
    arena_allocator,
    john,
    .{ .format = .readableJson },
);
std.debug.print("{s}\n", .{john_readable_json});
// {
//   "user_id": 42,
//   "name": "John Doe",
//   ...
// }

const john_binary = try user_serializer.serialize(
    arena_allocator,
    john,
    .{ .format = .binary },
);
```

#### Deserialization

```zig
// deserialize() auto-detects the format (dense JSON, readable JSON, or
// binary) from the input bytes — the same call works for all three.
// Pass an arena allocator; everything allocated through it is freed at
// once by calling arena.deinit().

// Deserialize from dense JSON.
const from_dense = try user_serializer.deserialize(
    arena_allocator,
    john_dense_json,
    .{},
);
std.debug.print("{s}\n", .{from_dense.name});
// John Doe

// Deserialize from readable JSON — same call, different bytes.
const from_readable = try user_serializer.deserialize(
    arena_allocator,
    john_readable_json,
    .{},
);
std.debug.print("{s}\n", .{from_readable.name});
// John Doe

// Deserialize from binary — same call again.
const from_binary = try user_serializer.deserialize(
    arena_allocator,
    john_binary,
    .{},
);
std.debug.print("{s}\n", .{from_binary.name});
// John Doe
```

#### Primitive serializers

```zig
// skir.boolSerializer(), skir.int32Serializer(), etc. return serializers
// for Zig primitive types.
_ = try skir.boolSerializer().serialize(
    arena_allocator,
    true,
    .{ .format = .denseJson },
);
_ = try skir.int32Serializer().serialize(
    arena_allocator,
    @as(i32, 3),
    .{ .format = .denseJson },
);
_ = try skir.int64Serializer().serialize(
    arena_allocator,
    @as(i64, 9_223_372_036_854_775_807),
    .{ .format = .denseJson },
);
_ = try skir.hash64Serializer().serialize(
    arena_allocator,
    @as(u64, 18_446_744_073_709_551_615),
    .{ .format = .denseJson },
);
_ = try skir.timestampSerializer().serialize(
    arena_allocator,
    skir.Timestamp{ .unix_millis = 1_743_682_787_000 },
    .{ .format = .denseJson },
);
_ = try skir.float32Serializer().serialize(
    arena_allocator,
    @as(f32, 3.14),
    .{ .format = .denseJson },
);
_ = try skir.float64Serializer().serialize(
    arena_allocator,
    @as(f64, 3.14),
    .{ .format = .denseJson },
);
_ = try skir.stringSerializer().serialize(
    arena_allocator,
    "Foo",
    .{ .format = .denseJson },
);
_ = try skir.bytesSerializer().serialize(
    arena_allocator,
    @as([]const u8, &.{ 1, 2, 3 }),
    .{ .format = .denseJson },
);
```

#### Composite serializers

```zig
const opt_string_ser = skir.optionalSerializer(skir.stringSerializer());
_ = try opt_string_ser.serialize(
    arena_allocator,
    @as(?[]const u8, null),
    .{ .format = .denseJson },
);

const bool_array_ser = skir.arraySerializer(skir.boolSerializer());
_ = try bool_array_ser.serialize(
    arena_allocator,
    @as([]const bool, &.{ true, false }),
    .{ .format = .denseJson },
);
```

### Constants

```zig
// Constants declared with 'const' in the .skir file are available as
// module-level values in the generated Zig file.
const tarzan = user_mod.tarzan_const;
std.debug.print("{s}\n", .{tarzan.name});
// Tarzan

const tarzan_json = try user_serializer.serialize(
    arena_allocator,
    tarzan,
    .{ .format = .readableJson },
);
std.debug.print("{s}\n", .{tarzan_json});
// {
//   "user_id": 123,
//   "name": "Tarzan",
//   ...
// }
```

### Keyed arrays

```zig
// In the .skir file:
//   struct UserRegistry {
//     users: [User|user_id];
//   }
// The '|user_id' part tells Skir to generate a search keyed by user_id.

var users = [_]user_mod.User{ john, jane, evil_john, tarzan };
var registry = user_mod.UserRegistry{
    .users = skir.KeyedArray(user_mod.User.By_UserId).init(
        arena_allocator,
        users[0..],
    ),
    ._unrecognized = null,
};

const found = try registry.users.findByKey(42);
if (found) |u| {
    std.debug.print("{s}\n", .{u.name});
    // Evil John (last duplicate wins)
}

const not_found = try registry.users.findByKey(43);
std.debug.print("{}\n", .{not_found == null});
// true

const found_or_default = try registry.users.findByKeyOrDefault(999);
std.debug.print("{d}\n", .{found_or_default.pets.len});
// 0
```

### SkirRPC services

#### Starting a server

Use `skir_rpc.RpcServer` (from `skir-zig-rpc`) to run a standalone HTTP/2 + HTTP/1.1 server with streaming support:

```zig
const std = @import("std");
const skir_rpc = @import("skir_rpc");
const service_mod = @import("skirout/service.zig");

fn getUser(req: service_mod.GetUserRequest, ctx: *skir_rpc.ServerCallContext(AppContext)) !skir_rpc.HandlerResult(service_mod.GetUserResponse) {
    return .{ .ok = .{ .user = try ctx.auth.store.get(ctx.allocator, req.user_id) } };
}

fn supportChat(reader: *skir_rpc.RequestStreamReader(service_mod.ChatMessage), writer: *skir_rpc.ResponseStreamWriter(service_mod.ChatMessage), ctx: *skir_rpc.ServerCallContext(AppContext)) !skir_rpc.HandlerResult(void) {
    while (try reader.next()) |msg| {
        const reply = try std.fmt.allocPrint(ctx.allocator, "Echo: {s}", .{msg.text});
        try writer.write(.{ .sender = "bot", .text = reply });
    }
    return .{ .ok = {} };
}

var server = try skir_rpc.RpcServer(AppContext).init(allocator, .{
    .host = "127.0.0.1", .port = 8787, .base_path = "/myapi",
    .auth_extractor = .{ .ctx = @ptrCast(&store), .extract_fn = extractContext },
});
defer server.deinit();
_ = try server.addMethod(service_mod.get_user_method(), getUser);
_ = try server.addMethod(service_mod.support_chat_method(), supportChat);
_ = try server.bind();
try server.serve();
```

Full examples: [Standalone HTTP/2 (`RpcServer`)](https://github.com/gepheum/skir-zig-example/blob/main/src/standalone_server.zig), [Embedded std.http.Server (`Service`)](https://github.com/gepheum/skir-zig-example/blob/main/src/start_service.zig).

#### Calling a service

```zig
const std = @import("std");
const skir_rpc = @import("skir_rpc");
const service_mod = @import("skirout/service.zig");

var client = try skir_rpc.StreamingRpcClient.init(allocator, "http://127.0.0.1:8787/myapi", .{});
defer client.deinit();

// Unary call
const res = try client.invokeRemote(rpc_alloc, service_mod.get_user_method(), .{ .user_id = 42 }, .{});
if (res == .ok) if (res.ok.user) |u| std.debug.print("{s}\n", .{u.name});

// Response streaming
var stream = try client.openStream(rpc_alloc, service_mod.watch_users_method(), .{ .include_existing = true }, .{});
defer stream.deinit();
while (try stream.next()) |item| {
    if (item == .ok) {
        std.debug.print("{s}\n", .{item.ok.user.name});
        break;
    }
}
```

Use `SimpleRpcClient` (from `skir_client`) for zero-dependency HTTP/1.1 unary calls.

Full examples: [StreamingRpcClient](https://github.com/gepheum/skir-zig-example/blob/main/src/streaming_client.zig), [SimpleRpcClient](https://github.com/gepheum/skir-zig-example/blob/main/src/simple_client.zig).

### Reflection

Reflection allows you to inspect a Skir type at runtime.

```zig
const type_descriptor = user_serializer.typeDescriptor();
switch (type_descriptor) {
    .struct_record => |sd| {
        std.debug.print("{s} has {d} fields\n", .{ sd.name, sd.fields.len });
        // User has 5 fields
        if (sd.fieldByName("name")) |f| {
            std.debug.print("field 'name' number={d}\n", .{f.number});
            // field 'name' number=1
        }
    },
    else => {},
}

const enum_type_descriptor =
    user_mod.SubscriptionStatus.serializer().typeDescriptor();
switch (enum_type_descriptor) {
    .enum_record => |ed| {
        std.debug.print("{s} has {d} variants\n", .{ ed.name, ed.variants.len });
        // SubscriptionStatus has 3 variants
        if (ed.variantByName("trial")) |variant| {
            std.debug.print("variant trial number={d}\n", .{variant.number()});
            // variant trial number=2
        }
    },
    else => {},
}
```
