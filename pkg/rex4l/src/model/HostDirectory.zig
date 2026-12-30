//! GTK's view of the server registry. Not part of the workspace file.
const std = @import("std");
const Hosts = @import("../rex/Hosts.zig");
const Self = @This();

pub const Event = union(enum) {
    list: Hosts.Catalog,
    added: Hosts.Catalog,
    removed: Hosts.Catalog,
    failed: anyerror,
    // IDs borrow the app's registry, which outlives the GTK thread.
    status: struct { id: []const u8, failure: ?anyerror = null },

    pub fn deinit(self: Event) void {
        switch (self) {
            .list, .added, .removed => |catalog| catalog.deinit(),
            else => {},
        }
    }
};

pub const Row = struct {
    id: []const u8,
    name: []const u8,
    url: ?[]const u8,
    declared: bool,
};

arena: ?std.heap.ArenaAllocator = null,
rows: []const Row = &.{},
status: std.StringHashMapUnmanaged(?anyerror) = .empty,
failure: ?anyerror = null,

pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
    if (self.arena) |arena| arena.deinit();
    self.status.deinit(alloc);
}

pub fn apply(self: *Self, alloc: std.mem.Allocator, event: Event) !void {
    switch (event) {
        .status => |s| try self.status.put(alloc, s.id, s.failure),
        .failed => |err| self.failure = err,
        .list, .added, .removed => |catalog| {
            var arena = std.heap.ArenaAllocator.init(alloc);
            errdefer arena.deinit();
            const a = arena.allocator();
            const entries = catalog.value.hosts orelse &.{};
            const rows = try a.alloc(Row, entries.len);
            for (rows, entries) |*row, entry| {
                row.* = .{
                    .id = try a.dupe(u8, entry.id),
                    .name = try a.dupe(u8, entry.label),
                    .url = if (entry.sshUrl()) |url| try a.dupe(u8, url) else null,
                    .declared = entry.source != null,
                };
            }
            if (self.arena) |old| old.deinit();
            self.arena = arena;
            self.rows = rows;
            self.failure = null;
        },
    }
}
