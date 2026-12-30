//! Borrowed, immutable connection factory. Implementations must outlive all workers.
const std = @import("std");
const Client = @import("rex/root.zig").Client;
const Pane = @import("pane_reader.zig").Pane;
const Host = @This();
const SessionKey = @import("SessionKey.zig");
const Allocator = std.mem.Allocator;

id: []const u8,
ptr: *const anyopaque,
vtable: *const VTable,

pub const VTable = struct {
    connect: *const fn (*const anyopaque, std.Io, Allocator) anyerror!*Client,
    openPane: *const fn (*const anyopaque, std.Io, Allocator, SessionKey, []const u8, []const u8) anyerror!*Pane,
};

pub fn connect(self: Host, io: std.Io, alloc: Allocator) !*Client {
    return self.vtable.connect(self.ptr, io, alloc);
}

// The pane reader uses the qualified key locally; only the ticket goes on the wire.
pub fn openPane(self: Host, io: std.Io, alloc: Allocator, key: SessionKey, block: []const u8, ticket: []const u8) !*Pane {
    return self.vtable.openPane(self.ptr, io, alloc, key, block, ticket);
}

/// A local Rex socket or the local end of a forwarded socket.
pub const Unix = struct {
    path: []const u8,

    pub fn host(self: *const Unix, id: []const u8) Host {
        return .{ .id = id, .ptr = self, .vtable = &.{ .connect = dial, .openPane = open } };
    }

    fn dial(ptr: *const anyopaque, io: std.Io, alloc: Allocator) !*Client {
        const self: *const Unix = @ptrCast(@alignCast(ptr));
        return Client.connect(io, alloc, self.path);
    }

    fn open(ptr: *const anyopaque, io: std.Io, alloc: Allocator, key: SessionKey, block: []const u8, ticket: []const u8) !*Pane {
        const self: *const Unix = @ptrCast(@alignCast(ptr));
        return Pane.open(io, alloc, self.path, key, block, ticket);
    }
};
