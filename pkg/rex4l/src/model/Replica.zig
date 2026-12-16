//! Main-thread terminal state. Views can retain a replica while being replaced.
const std = @import("std");
const Emulator = @import("../terminal/Emulator.zig");
const Size = @import("../command.zig").Size;
const Self = @This();

emulator: Emulator,
refs: usize = 1,

pub fn new(io: std.Io, alloc: std.mem.Allocator, snapshot: []const u8) !*Self {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);

    self.* = .{ .emulator = try Emulator.initFromSnapshot(io, alloc, snapshot) };

    return self;
}

pub fn ref(self: *Self) *Self {
    self.refs += 1;
    return self;
}

pub fn unref(self: *Self) void {
    self.refs -= 1;
    if (self.refs != 0) return;

    const alloc = self.emulator.alloc;
    self.emulator.deinit();
    alloc.destroy(self);
}

pub fn resize(self: *Self, size: Size) !void {
    try self.emulator.terminal.resize(
        self.emulator.alloc,
        .{
            .cols = size.columns,
            .rows = size.rows,
            .cell_size_px = if (size.cell_width_px > 0 and size.cell_height_px > 0) .{ .width = size.cell_width_px, .height = size.cell_height_px } else null,
        },
    );
}
