//! Convert a Rex split tree into normalized, navigable terminal rectangles.
const std = @import("std");
const View = @import("../rex/protocol.zig").View;
const Block = @import("../model/Block.zig");
const Direction = @import("../command.zig").Direction;

blocks: []Block,
visible_count: usize,

pub fn init(alloc: std.mem.Allocator, view: View.Window) !@This() {
    var blocks: std.ArrayList(Block) = .empty;
    for (view.layers orelse &.{}) |layer| {
        if (std.mem.eql(u8, layer.state orelse "", "minimized")) continue;
        if (layer.layout) |node| try collect(alloc, &blocks, node, layer.bounds orelse .{ 0, 0, 1, 1 }, layer.blocks orelse &.{}, view.zoomed_block_id);
    }
    const visible_count = blocks.items.len;
    // Keep hidden terminals subscribed even when zoom excludes them from layout.
    for (view.layers orelse &.{}) |layer| for (layer.blocks orelse &.{}) |block| {
        const id = block.block_id orelse continue;
        if (!std.mem.eql(u8, block.creator_name, "com.superlogical.terminal")) continue;
        for (blocks.items) |existing| {
            if (std.mem.eql(u8, existing.id, id)) break;
        } else try blocks.append(alloc, .{ .id = try alloc.dupe(u8, id) });
    };
    return .{ .blocks = blocks.items, .visible_count = visible_count };
}

fn collect(alloc: std.mem.Allocator, panes: *std.ArrayList(Block), node: View.LayoutNode, rect: [4]f64, blocks: []const View.Block, zoomed: ?[]const u8) error{OutOfMemory}!void {
    if (node.split) |split| {
        const axis: usize = if (split.direction == .vertical) 1 else 0;
        const ratio = std.math.clamp(split.ratio, 0, 1);
        var before = rect;
        var after = rect;
        before[axis + 2] *= ratio;
        after[axis] += before[axis + 2];
        after[axis + 2] -= before[axis + 2];
        try collect(alloc, panes, split.before, before, blocks, zoomed);
        try collect(alloc, panes, split.after, after, blocks, zoomed);
        return;
    }
    const id = node.block_id orelse return;
    if (zoomed) |target| if (!std.mem.eql(u8, id, target)) return;
    for (blocks) |block| {
        if (std.mem.eql(u8, block.block_id orelse continue, id) and std.mem.eql(u8, block.creator_name, "com.superlogical.terminal")) {
            try panes.append(alloc, .{ .id = try alloc.dupe(u8, id), .rect = if (zoomed != null) .{ 0, 0, 1, 1 } else rect });
            return;
        }
    }
}

pub fn neighbor(panes: []const Block, current: usize, dir: Direction) ?usize {
    const axis: usize = if (dir == .left or dir == .right) 0 else 1;
    const cross = 1 - axis;
    const from = panes[current].rect;
    var best: ?usize = null;
    var score: f64 = std.math.inf(f64);
    for (panes, 0..) |pane, i| {
        const to = pane.rect;
        const gap = if (dir == .left or dir == .up) from[axis] - (to[axis] + to[axis + 2]) else to[axis] - (from[axis] + from[axis + 2]);
        if (gap < -0.000001 or @max(from[cross], to[cross]) >= @min(from[cross] + from[cross + 2], to[cross] + to[cross + 2])) continue;
        const distance = gap + @abs(from[cross] + from[cross + 2] / 2 - to[cross] - to[cross + 2] / 2);
        if (distance < score) {
            score = distance;
            best = i;
        }
    }
    return best;
}

test "directional focus skips diagonal panes and stops at the edge" {
    const panes = [_]Block{
        .{ .id = "a", .rect = .{ 0, 0, 0.5, 1 } },
        .{ .id = "b", .rect = .{ 0.5, 0, 0.5, 0.5 } },
        .{ .id = "c", .rect = .{ 0.5, 0.5, 0.5, 0.5 } },
    };
    try std.testing.expectEqual(0, neighbor(&panes, 2, .left).?);
    try std.testing.expectEqual(1, neighbor(&panes, 2, .up).?);
    try std.testing.expect(neighbor(&panes, 2, .right) == null);
}
