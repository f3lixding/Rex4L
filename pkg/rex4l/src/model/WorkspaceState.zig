//! Durable client preferences. No terminal contents, runtime handles or server layouts.
const std = @import("std");
const RuntimeWindow = @import("Window.zig");
const Self = @This();

version: u32 = 1,
font_zoom: f32 = 0,
active_session: ?[]const u8 = null,
previous_session: ?[]const u8 = null,
sessions: []const Session = &.{},

pub const Session = struct {
    id: []const u8,
    selected_window: ?[]const u8 = null,
    windows: []const Window = &.{},
};

pub const Window = struct {
    id: []const u8,
    focused_block: ?[]const u8 = null,
    scrolling: bool = false,
    offset: c_int = 0,
    center: ?[2]f64 = null,
    zoom: f64 = 1,
    front: bool = false,
    // Stored in scrolling order, not server layout order.
    columns: []const Column = &.{},

    pub fn capture(a: std.mem.Allocator, window: *RuntimeWindow, base: f32, front: bool) !Window {
        const columns = try a.alloc(Column, window.scrolling.columns.len);
        for (columns, window.scrolling.columns) |*saved, col| {
            const block = window.tiled.blocks[col.index];
            saved.* = .{ .id = try a.dupe(u8, block.id), .fraction = col.fraction, .font_zoom = block.font_size - base };
        }
        const visible = window.visible();
        return .{
            .id = try a.dupe(u8, window.window_id),
            .focused_block = if (window.focus_index < visible.len) try a.dupe(u8, visible[window.focus_index].id) else null,
            .scrolling = window.scrolling.enabled,
            .offset = window.scrolling.offset,
            .center = window.canvas.center,
            .zoom = window.canvas.zoom,
            .front = front,
            .columns = columns,
        };
    }

    pub fn restore(self: Window, window: *RuntimeWindow, base: f32) void {
        if (self.focused_block) |id| {
            if (window.indexOf(id)) |i| {
                if (i < window.visible().len) window.focus_index = i;
            }
        }
        window.canvas = .{
            .center = if (self.center) |p| .{ std.math.clamp(p[0], 0, 1), std.math.clamp(p[1], 0, 1) } else null,
            .zoom = std.math.clamp(self.zoom, 0.5, 4),
            .raised = @intFromBool(self.front),
        };
        window.scrolling.enabled = self.scrolling;
        window.scrolling.offset = self.offset;
        const columns = window.scrolling.columns;
        // Move surviving columns to the front. Missing or duplicate IDs cannot
        // displace new blocks or create duplicate indices.
        var next: usize = 0;
        for (self.columns) |saved| {
            for (columns[next..], next..) |col, i| {
                const block = &window.tiled.blocks[col.index];
                if (!std.mem.eql(u8, saved.id, block.id)) continue;
                block.font_size = std.math.clamp(base + saved.font_zoom, 1, 128);
                std.mem.copyBackwards(@TypeOf(col), columns[next + 1 .. i + 1], columns[next..i]);
                columns[next] = .{ .index = col.index, .fraction = std.math.clamp(saved.fraction, 0.1, 3) };
                next += 1;
                break;
            }
        }
    }
};

pub const Column = struct {
    id: []const u8,
    fraction: f64 = 0.5,
    font_zoom: f32 = 0,
};

pub fn encode(self: Self, a: std.mem.Allocator) ![]u8 {
    return std.json.Stringify.valueAlloc(a, self, .{ .emit_null_optional_fields = false });
}

/// Parsed strings may borrow bytes. Both must live until restoration finishes.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) !Self {
    const saved = try std.json.parseFromSliceLeaky(Self, arena, bytes, .{ .ignore_unknown_fields = true });
    if (saved.version != 1) return error.UnsupportedWorkspaceVersion;
    return saved;
}
