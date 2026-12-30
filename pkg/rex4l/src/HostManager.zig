//! Populated at bootstrap, read-only while discovery and command workers run.
const std = @import("std");
const Host = @import("Host.zig");
const Self = @This();

hosts: std.StringHashMapUnmanaged(Host) = .empty,

pub fn register(self: *Self, alloc: std.mem.Allocator, host: Host) !void {
    if (std.mem.indexOfScalar(u8, host.id, '/') != null) return error.InvalidHostId;
    const entry = try self.hosts.getOrPut(alloc, host.id);
    if (entry.found_existing) return error.DuplicateHost;
    entry.value_ptr.* = host;
}

pub fn get(self: *const Self, id: []const u8) !Host {
    return self.hosts.get(id) orelse error.UnknownHost;
}

pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
    self.hosts.deinit(alloc);
}

test "host IDs are unique and unknown hosts never fall back" {
    const alloc = std.testing.allocator;
    var manager: Self = .{};
    defer manager.deinit(alloc);
    const endpoint: Host.Unix = .{ .path = "test.sock" };
    try manager.register(alloc, endpoint.host("one"));
    try std.testing.expectError(error.DuplicateHost, manager.register(alloc, endpoint.host("one")));
    try std.testing.expectError(error.InvalidHostId, manager.register(alloc, endpoint.host("a/b")));
    try std.testing.expectError(error.UnknownHost, manager.get("two"));
}
