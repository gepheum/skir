const std = @import("std");
const skir_client = @import("skir_client");

/// Serving status values reported by SkirRPC's built-in health service.
pub const ServingStatus = enum {
    SERVING,
    NOT_SERVING,
    UNKNOWN,
    SERVICE_UNKNOWN,

    pub fn asStr(self: ServingStatus) []const u8 {
        return switch (self) {
            .SERVING => "SERVING",
            .NOT_SERVING => "NOT_SERVING",
            .UNKNOWN => "UNKNOWN",
            .SERVICE_UNKNOWN => "SERVICE_UNKNOWN",
        };
    }

    pub fn fromStr(s: []const u8) ?ServingStatus {
        if (std.mem.eql(u8, s, "SERVING")) return .SERVING;
        if (std.mem.eql(u8, s, "NOT_SERVING")) return .NOT_SERVING;
        if (std.mem.eql(u8, s, "UNKNOWN")) return .UNKNOWN;
        if (std.mem.eql(u8, s, "SERVICE_UNKNOWN")) return .SERVICE_UNKNOWN;
        return null;
    }
};

/// Built-in Health Check unary method (`serviceName: string -> ServingStatus`, number `-1`).
pub fn healthCheckMethod() skir_client.Method([]const u8, []const u8) {
    return .{
        .name = "skir.health.Check",
        .number = -1,
        .doc = "Checks the serving health status of a named service (or '' for the overall server).",
        .request_serializer = skir_client.stringSerializer(),
        .response_serializer = skir_client.stringSerializer(),
    };
}

/// Built-in Health Watch response-streaming method (`serviceName: string -> stream ServingStatus`, number `-2`).
pub fn healthWatchMethod() skir_client.ResponseStreamingMethod([]const u8, []const u8) {
    return .{
        .name = "skir.health.Watch",
        .number = -2,
        .doc = "Streams serving health status updates for a named service (or '' for the overall server).",
        .request_serializer = skir_client.stringSerializer(),
        .response_serializer = skir_client.stringSerializer(),
    };
}

/// Alias constants matching `HealthCheckMethod` / `HealthWatchMethod` naming across SkirRPC libraries.
pub const HealthCheckMethod = healthCheckMethod;
pub const HealthWatchMethod = healthWatchMethod;

/// Thread-safe per-service health registry with condition-variable change notifications
/// for active `skir.health.Watch` streams.
pub const HealthRegistry = struct {
    allocator: std.mem.Allocator,
    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    statuses: std.StringHashMap(ServingStatus),
    version: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) !HealthRegistry {
        var map = std.StringHashMap(ServingStatus).init(allocator);
        errdefer map.deinit();
        const empty_key = try allocator.dupe(u8, "");
        errdefer allocator.free(empty_key);
        try map.put(empty_key, .SERVING);
        return .{
            .allocator = allocator,
            .statuses = map,
        };
    }

    pub fn deinit(self: *HealthRegistry) void {
        self.mutex.lock();
        var it = self.statuses.keyIterator();
        while (it.next()) |k| {
            self.allocator.free(k.*);
        }
        self.statuses.deinit();
        self.mutex.unlock();
    }

    pub fn setStatus(self: *HealthRegistry, service: []const u8, status: ServingStatus) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.statuses.getPtr(service)) |ptr| {
            if (ptr.* != status) {
                ptr.* = status;
                self.version +%= 1;
                self.cond.broadcast();
            }
            return;
        }
        const key_copy = try self.allocator.dupe(u8, service);
        errdefer self.allocator.free(key_copy);
        try self.statuses.put(key_copy, status);
        self.version +%= 1;
        self.cond.broadcast();
    }

    pub fn getStatus(self: *HealthRegistry, service: []const u8) ?ServingStatus {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.statuses.get(service);
    }

    pub fn snapshotStatusAndVersion(self: *HealthRegistry, service: []const u8) struct { status: ServingStatus, version: u64 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{
            .status = self.statuses.get(service) orelse .SERVICE_UNKNOWN,
            .version = self.version,
        };
    }

    /// Waits up to `wait_ns` for `version` to advance beyond `last_version`, waking early
    /// whenever `setStatus` broadcasts.
    pub fn waitForChange(self: *HealthRegistry, last_version: u64, wait_ns: u64) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.version == last_version) {
            self.cond.timedWait(&self.mutex, wait_ns) catch {};
        }
        return self.version;
    }
};
