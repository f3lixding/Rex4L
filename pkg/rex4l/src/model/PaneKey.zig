//! One allocation owns all three slices so queued output survives reader teardown.
const std = @import("std");
const SessionKey = @import("../SessionKey.zig");
const Self = @This();

storage: []u8,
session_key: SessionKey,
block_id: []const u8,

pub fn fromParts(alloc: std.mem.Allocator, key: SessionKey, bid: []const u8) !Self {
    const storage = try std.mem.concat(alloc, u8, &.{ key.host_id, key.session_id, bid });
    const host_end = key.host_id.len;
    const session_end = host_end + key.session_id.len;
    return .{
        .storage = storage,
        .session_key = .{ .host_id = storage[0..host_end], .session_id = storage[host_end..session_end] },
        .block_id = storage[session_end..],
    };
}

pub fn dupe(self: Self, alloc: std.mem.Allocator) !Self {
    return fromParts(alloc, self.session_key, self.block_id);
}

pub fn eql(self: Self, other: Self) bool {
    return self.session_key.eql(other.session_key) and std.mem.eql(u8, self.block_id, other.block_id);
}

pub fn deinit(self: Self, alloc: std.mem.Allocator) void {
    alloc.free(self.storage);
}
