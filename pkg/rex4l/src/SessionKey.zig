//! Borrowed identity. Copy the slices only when crossing an ownership boundary.
const std = @import("std");
const Self = @This();

host_id: []const u8 = "",
session_id: []const u8,

pub fn eql(self: Self, other: Self) bool {
    return std.mem.eql(u8, self.host_id, other.host_id) and std.mem.eql(u8, self.session_id, other.session_id);
}

pub fn dupe(self: Self, a: std.mem.Allocator) !Self {
    const host = try a.dupe(u8, self.host_id);
    errdefer a.free(host);
    return .{ .host_id = host, .session_id = try a.dupe(u8, self.session_id) };
}

pub fn deinit(self: Self, a: std.mem.Allocator) void {
    a.free(self.host_id);
    a.free(self.session_id);
}

pub const Context = struct {
    pub fn hash(_: Context, key: Self) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, key.host_id), key.session_id);
    }

    pub fn eql(_: Context, lhs: Self, rhs: Self) bool {
        return lhs.eql(rhs);
    }
};

test "session keys compare by content without reserved delimiters" {
    const alloc = std.testing.allocator;
    const key: Self = .{ .host_id = "a/b", .session_id = "c" };
    const owned = try key.dupe(alloc);
    defer owned.deinit(alloc);
    var map: std.HashMapUnmanaged(Self, void, Context, 80) = .empty;
    defer map.deinit(alloc);
    try map.put(alloc, owned, {});
    try std.testing.expect(map.contains(key));
    try std.testing.expect(!map.contains(.{ .host_id = "a", .session_id = "b/c" }));
}
