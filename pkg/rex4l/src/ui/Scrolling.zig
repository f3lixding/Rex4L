//! Client-side, per-window strip. Indices refer to the server's pane list;
//! moving a column never mutates the tiled split tree.
const std = @import("std");
const Self = @This();

pub const Column = struct {
    index: usize,
    fraction: f64 = 0.5,
    x: c_int = 0,
    width: c_int = 0,
};

columns: []Column,
enabled: bool = false,
offset: c_int = 0,

pub fn init(alloc: std.mem.Allocator, count: usize) !Self {
    const columns = try alloc.alloc(Column, count);
    for (columns, 0..) |*col, i| col.* = .{ .index = i };
    return .{ .columns = columns };
}

// Preserve hidden (e.g. zoomed-out) blocks too. Insert new blocks beside
// their predecessor in split-tree order without reordering existing columns.
pub fn restore(self: *Self, panes: anytype, old: Self, previous: @TypeOf(panes)) void {
    self.enabled = old.enabled;
    self.offset = old.offset;
    var n: usize = 0;
    for (old.columns) |col| {
        for (panes, 0..) |pane, i| {
            if (!std.mem.eql(u8, pane.id, previous[col.index].id)) continue;
            self.columns[n] = .{ .index = i, .fraction = col.fraction };
            n += 1;
            break;
        }
    }
    for (0..panes.len) |i| {
        var at: usize = 0;
        for (self.columns[0..n], 0..) |col, j| {
            if (col.index == i) break;
            if (col.index + 1 == i) at = j + 1;
        } else {
            std.mem.copyBackwards(Column, self.columns[at + 1 .. n + 1], self.columns[at..n]);
            self.columns[at] = .{ .index = i };
            n += 1;
        }
    }
}

pub fn column(self: Self, index: usize) *Column {
    for (self.columns) |*col| if (col.index == index) return col;
    unreachable;
}

pub fn adjacent(self: Self, index: usize, count: usize, left: bool, wrap: bool) ?usize {
    var first: ?usize = null;
    var found = false;
    for (0..self.columns.len) |i| {
        const col = self.columns[if (left) self.columns.len - i - 1 else i];
        if (col.index >= count) continue;
        if (first == null) first = col.index;
        if (found) return col.index;
        if (col.index == index) found = true;
    }
    return if (wrap) first else null;
}

pub fn arrange(self: *Self, viewport: c_int, border: c_int, count: usize, focus: usize, center: bool) void {
    if (viewport <= 0 or count == 0) return;
    var x: c_int = 0;
    for (self.columns) |*col| {
        if (col.index >= count) continue;
        col.x = x;
        col.width = @max(2 * border + 1, @as(c_int, @intFromFloat(@round(col.fraction * @as(f64, @floatFromInt(viewport))))));
        x += col.width - border;
    }
    const active = self.column(focus);
    self.offset = reveal(self.offset, active.x, active.width, viewport, center);
}

fn reveal(offset: c_int, x: c_int, width: c_int, viewport: c_int, center: bool) c_int {
    if (width >= viewport) return x;
    if (center) return x - @divTrunc(viewport - width, 2);
    return std.math.clamp(offset, x + width - viewport, x);
}

// Mode changes transform every pane at once. Start and finish at rest,
// unlike directional navigation which should respond immediately.
pub fn transitionProgress(elapsed_us: i64) f64 {
    const t = std.math.clamp(@as(f64, @floatFromInt(elapsed_us)) / 180_000, 0, 1);
    return t * t * (3 - 2 * t);
}

test "mode transitions ease in and out without overshooting" {
    try std.testing.expectEqual(0, transitionProgress(-1));
    try std.testing.expectEqual(0.5, transitionProgress(90_000));
    try std.testing.expectEqual(1, transitionProgress(180_000));
    try std.testing.expect(transitionProgress(8_333) < 0.01);
    try std.testing.expect(transitionProgress(171_667) > 0.99);
}

pub fn progress(elapsed_us: i64) f64 {
    const remaining = 1 - std.math.clamp(@as(f64, @floatFromInt(elapsed_us)) / 250_000, 0, 1);
    return 1 - remaining * remaining * remaining;
}

test "center on entry, then reveal minimally, including oversized columns" {
    try std.testing.expectEqual(-250, reveal(0, 0, 500, 1000, true));
    try std.testing.expectEqual(250, reveal(0, 500, 500, 1000, true));
    try std.testing.expectEqual(250, reveal(250, 500, 500, 1000, false));
    try std.testing.expectEqual(500, reveal(250, 1000, 500, 1000, false));
    try std.testing.expectEqual(0, reveal(500, 0, 500, 1000, false));
    try std.testing.expectEqual(500, reveal(800, 500, 1400, 1000, true));
    try std.testing.expectEqual(500, reveal(800, 500, 1400, 1000, false));
    try std.testing.expectEqual(0, progress(0));
    try std.testing.expectEqual(1, progress(300_000));
}

test "arrange shares one divider, leaves centered end space and keeps widths on focus" {
    var strip = try init(std.testing.allocator, 3);
    defer std.testing.allocator.free(strip.columns);
    strip.arrange(1000, 3, 3, 0, true);
    try std.testing.expectEqual(-250, strip.offset);
    try std.testing.expectEqual(497, strip.column(1).x);
    strip.arrange(1000, 3, 3, 1, false);
    try std.testing.expectEqual(-3, strip.offset);
    strip.arrange(1000, 3, 3, 2, false);
    try std.testing.expectEqual(494, strip.offset);
    strip.columns[1].fraction = 1.25;
    strip.arrange(1000, 3, 3, 1, false);
    try std.testing.expectEqual(497, strip.offset);
    try std.testing.expectEqual(1250, strip.column(1).width);
    try std.testing.expectEqual(500, strip.column(2).width);
}

test "reconcile by identity and skip hidden panes in visual order" {
    const Pane = struct { id: []const u8 };
    var before = try init(std.testing.allocator, 3);
    defer std.testing.allocator.free(before.columns);
    before.enabled = true;
    before.columns[1].fraction = 1.25;
    std.mem.swap(Column, &before.columns[0], &before.columns[1]);
    var after = try init(std.testing.allocator, 3);
    defer std.testing.allocator.free(after.columns);
    after.restore(@as([]const Pane, &.{ .{ .id = "a" }, .{ .id = "d" }, .{ .id = "b" } }), before, &.{ .{ .id = "a" }, .{ .id = "b" }, .{ .id = "c" } });
    try std.testing.expect(after.enabled);
    try std.testing.expectEqual(1.25, after.column(2).fraction);
    try std.testing.expectEqual(0, after.adjacent(2, 3, false, false).?);
    try std.testing.expectEqual(1, after.adjacent(0, 2, true, true).?);
    try std.testing.expectEqual(null, after.adjacent(0, 2, true, false));
}
