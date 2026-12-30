//! Durable client preferences. No terminal contents, runtime handles or server layouts.
const std = @import("std");
const RuntimeWindow = @import("Window.zig");
const Self = @This();

const SessionKey = @import("../SessionKey.zig");

version: u32 = 2,
font_zoom: f32 = 0,
active_session: ?SessionKey = null,
previous_session: ?SessionKey = null,
sessions: []const Session = &.{},

pub const Session = struct {
    id: SessionKey,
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

// Only version 1 used plain local IDs or slash-qualified remote IDs.
fn legacyKey(id: []const u8) SessionKey {
    const i = std.mem.indexOfScalar(u8, id, '/') orelse return .{ .session_id = id };
    return .{ .host_id = id[0..i], .session_id = id[i + 1 ..] };
}

/// Parsed strings may borrow bytes. Both must live until restoration finishes.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) !Self {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const header = try std.json.parseFromSliceLeaky(struct { version: u32 = 1 }, arena, bytes, options);
    switch (header.version) {
        2 => return std.json.parseFromSliceLeaky(Self, arena, bytes, options),
        1 => {},
        else => return error.UnsupportedWorkspaceVersion,
    }
    const legacy = try std.json.parseFromSliceLeaky(struct {
        font_zoom: f32 = 0,
        active_session: ?[]const u8 = null,
        previous_session: ?[]const u8 = null,
        sessions: []const struct {
            id: []const u8,
            selected_window: ?[]const u8 = null,
            windows: []const Window = &.{},
        } = &.{},
    }, arena, bytes, options);
    const sessions = try arena.alloc(Session, legacy.sessions.len);
    for (sessions, legacy.sessions) |*session, old| {
        session.* = .{ .id = legacyKey(old.id), .selected_window = old.selected_window, .windows = old.windows };
    }
    return .{
        .font_zoom = legacy.font_zoom,
        .active_session = if (legacy.active_session) |id| legacyKey(id) else null,
        .previous_session = if (legacy.previous_session) |id| legacyKey(id) else null,
        .sessions = sessions,
    };
}

test "legacy IDs migrate once and structured keys preserve slashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var saved = try decode(a,
        \\{"version":1,"active_session":"dev/s","previous_session":"s","sessions":[{"id":"dev/s","selected_window":"w"}]}
    );
    try std.testing.expect(saved.active_session.?.eql(saved.sessions[0].id));
    try std.testing.expect(saved.previous_session.?.eql(.{ .session_id = "s" }));
    saved.active_session = .{ .host_id = "a/b", .session_id = "s/c" };
    const restored = try decode(a, try saved.encode(a));
    try std.testing.expect(restored.active_session.?.eql(saved.active_session.?));
    try std.testing.expect(restored.sessions[0].id.eql(.{ .host_id = "dev", .session_id = "s" }));
    try std.testing.expectEqualStrings("w", restored.sessions[0].selected_window.?);
}
