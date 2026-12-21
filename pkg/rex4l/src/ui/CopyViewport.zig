//! A private VT screen for copy mode. The live replica keeps parsing output;
//! neither its scroll position nor its selection is changed by navigation.
const std = @import("std");
const vt = @import("ghostty-vt");
const Emulator = @import("../terminal/Emulator.zig");
const Grid = @import("CopyGrid.zig");
const Self = @This();

frozen: Emulator,
grid: Grid,
top: usize,
selection_colors: [2]vt.color.RGB,

pub fn init(arena: std.mem.Allocator, live: *const Emulator, accent: [7]u8) !Self {
    var bytes: std.Io.Writer.Allocating = .init(live.alloc);
    defer bytes.deinit();
    try vt.snapshot.encode(live.alloc, &bytes.writer, live.terminal, .{ .continuation = .ground });
    var frozen = try Emulator.initFromSnapshot(live.io, live.alloc, bytes.written());
    errdefer frozen.deinit();
    const term = frozen.terminal;
    term.modes.set(.synchronized_output, false);
    term.modes.set(.cursor_visible, true);
    term.screens.active.cursor.cursor_style = .block;
    const grid = try Grid.init(arena, term.screens.active);
    return .{
        .frozen = frozen,
        .grid = grid,
        .top = grid.rows.len - term.rows,
        .selection_colors = .{ try vt.color.RGB.parse(&accent), try vt.color.RGB.parse(@import("StatusStyle.zig").ink(accent)) },
    };
}

pub fn deinit(self: *Self) void {
    self.frozen.deinit();
}

pub fn cursor(self: *const Self) vt.RenderState.Cursor.Viewport {
    const p = self.grid.pos;
    const pin = self.frozen.terminal.screens.active.pages.pin(.{ .screen = .{ .x = @intCast(p.x), .y = @intCast(p.y) } }).?;
    return .{ .x = @intCast(p.x), .y = @intCast(p.y - self.top), .wide_tail = pin.rowAndCell().cell.wide == .spacer_tail };
}

pub fn height(self: *const Self) usize {
    return self.frozen.terminal.rows;
}

pub fn scroll(self: *Self, up: bool, lines: usize, move_cursor: bool) void {
    const bottom = self.grid.rows.len - self.height();
    self.top = if (up) self.top -| lines else @min(bottom, self.top +| lines);
    const y = &self.grid.pos.y;
    if (move_cursor) y.* = if (up) y.* -| lines else y.* +| lines;
    y.* = std.math.clamp(y.*, self.top, self.top + self.height() - 1);
}

pub fn center(self: *Self) void {
    self.top = @min(self.grid.rows.len - self.height(), self.grid.pos.y -| (self.height() / 2));
}

pub fn update(self: *Self, match_end: ?usize) !void {
    const term = self.frozen.terminal;
    const screen = term.screens.active;
    const grid = &self.grid;
    const p = grid.pos;
    self.top = std.math.clamp(self.top, p.y + 1 -| term.rows, p.y);
    term.scrollViewport(.{ .row = self.top });
    const first, const last = if (grid.selection != null) grid.bounds() else [2]usize{ p.y, p.y };
    const left = if (grid.selection != null) grid.range(first)[0] else p.x;
    const right = if (grid.selection != null) grid.range(last)[1] else match_end orelse return screen.clearSelection();
    const start = screen.pages.pin(.{ .screen = .{ .x = @intCast(left), .y = @intCast(first) } }).?;
    const end = screen.pages.pin(.{ .screen = .{ .x = @intCast(right), .y = @intCast(last) } }).?;
    try screen.select(.init(start, end, if (grid.selection) |s| s.mode == .block else false));
}
