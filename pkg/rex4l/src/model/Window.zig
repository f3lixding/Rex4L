//! One window layout generation. The model owns a reference; a presentation
//! may keep an older generation alive until its replacement is ready.
const std = @import("std");
const Self = @This();
const Block = @import("Block.zig");
const View = @import("../rex/protocol.zig").View;
const Tiled = @import("../layout/Tiled.zig");
const Scrolling = @import("../layout/Scrolling.zig");
const commands = @import("../command.zig");

arena: std.heap.ArenaAllocator,
refs: usize = 1,
session_id: @import("../SessionKey.zig"),
window_id: []const u8,
window_label: [:0]const u8,
tiled: Tiled,
scrolling: Scrolling,
focus_index: usize = 0,
recent_index: ?usize = null,
canvas: struct {
    // Normalized center; null follows the automatic overview grid.
    center: ?[2]f64 = null,
    zoom: f64 = 1,
    raised: i64 = 0,
} = .{},
zoomed: bool,
focus_after_unzoom: ?commands.Direction = null,
renew_ownership: bool = false,

pub fn create(alloc: std.mem.Allocator, session_id: @import("../SessionKey.zig"), window_id: []const u8, view: View.Window) !*Self {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const self = try a.create(Self);
    const tiled = try Tiled.init(a, view);
    const label = try alloc.dupeSentinel(u8, labelFor(view), 0);
    errdefer alloc.free(label);
    const session = try session_id.dupe(a);
    const id = try a.dupe(u8, window_id);
    const scrolling = try Scrolling.init(a, tiled.blocks.len);
    self.* = .{
        .arena = arena,
        .session_id = session,
        .window_id = id,
        .window_label = label,
        .tiled = tiled,
        .zoomed = view.zoomed_block_id != null,
        .scrolling = scrolling,
    };
    if (view.focused_block_id) |focused| {
        for (self.visible(), 0..) |block, i| {
            if (std.mem.eql(u8, block.id, focused)) self.focus_index = i;
        }
    }
    return self;
}

pub fn ref(self: *Self) *Self {
    self.refs += 1;
    return self;
}

pub fn unref(self: *Self) void {
    self.refs -= 1;
    if (self.refs != 0) return;
    for (self.tiled.blocks) |block| if (block.replica) |rep| rep.unref();
    var arena = self.arena;
    arena.child_allocator.free(self.window_label);
    arena.deinit();
}

pub fn visible(self: *const Self) []const Block {
    return self.tiled.blocks[0..self.tiled.visible_count];
}

pub fn indexOf(self: *const Self, id: []const u8) ?usize {
    for (self.tiled.blocks, 0..) |block, i| if (std.mem.eql(u8, block.id, id)) return i;
    return null;
}

pub fn labelFor(view: View.Window) []const u8 {
    return if (view.label.len == 0) "Unnamed window" else view.label;
}

pub fn matchesLayout(self: *const Self, view: View.Window) bool {
    return self.zoomed == (view.zoomed_block_id != null) and self.tiled.matches(view);
}

pub fn setFocus(self: *Self, index: usize) void {
    if (index == self.focus_index) return;
    self.recent_index = self.focus_index;
    self.focus_index = index;
}

pub fn inheritRecent(self: *Self, old: *const Self) void {
    if (old.visible().len == 0 or self.visible().len == 0) return;
    const previous = old.visible()[old.focus_index].id;
    self.recent_index = if (!std.mem.eql(u8, previous, self.visible()[self.focus_index].id))
        self.indexOf(previous)
    else if (old.recent_index) |i|
        self.indexOf(old.tiled.blocks[i].id)
    else
        null;
}

pub fn navigationTarget(self: *const Self, cmd: commands.Command) ?usize {
    return self.navigationTargetFrom(self.focus_index, cmd);
}

pub fn navigationTargetFrom(self: *const Self, current: usize, cmd: commands.Command) ?usize {
    const panes = self.visible();
    if (panes.len < 2) return null;
    if (cmd == .pane_toggle_last) {
        const index = self.recent_index orelse return null;
        return if (index < panes.len and index != current) index else null;
    }
    // Full-height columns retain the original vertical split neighbors.
    const vertical = cmd == .pane_focus and (cmd.pane_focus == .up or cmd.pane_focus == .down);
    if (self.scrolling.enabled and !vertical) {
        const left = switch (cmd) {
            .pane_select => |target| target == .previous,
            .pane_focus, .pane_move, .pane_swap => |dir| switch (dir) {
                .left => true,
                .right => false,
                else => return null,
            },
            else => unreachable,
        };
        return self.scrolling.adjacent(current, panes.len, left, cmd == .pane_select);
    }
    return switch (cmd) {
        .pane_focus, .pane_move, .pane_swap => |dir| Tiled.neighbor(panes, current, dir),
        .pane_select => |target| if (target == .previous) (current + panes.len - 1) % panes.len else (current + 1) % panes.len,
        else => unreachable,
    };
}

pub fn swapColumns(self: *Self, index: usize) void {
    std.mem.swap(Scrolling.Column, self.scrolling.column(index), self.scrolling.column(self.focus_index));
}
