//! Owned by a queued event; reader teardown cannot invalidate its destination.
const std = @import("std");
const Self = @This();
storage: []u8,
split: usize,

pub fn init(alloc: std.mem.Allocator, ids: []const u8, split: usize) !Self {
    return .{ .storage = try alloc.dupe(u8, ids), .split = split };
}
pub fn fromParts(alloc: std.mem.Allocator, sid: []const u8, bid: []const u8) !Self {
    return .{ .storage = try std.mem.concat(alloc, u8, &.{ sid, bid }), .split = sid.len };
}
pub fn session(self: Self) []const u8 {
    return self.storage[0..self.split];
}
pub fn block(self: Self) []const u8 {
    return self.storage[self.split..];
}
pub fn deinit(self: Self, alloc: std.mem.Allocator) void {
    alloc.free(self.storage);
}
