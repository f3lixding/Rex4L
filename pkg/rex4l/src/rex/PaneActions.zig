//! Layout mutations run on the session worker. Resolve split borders from a
//! fresh view rather than retaining GTK's potentially stale layout pointers.
const std = @import("std");
const protocol = @import("protocol.zig");
const Client = @import("Client.zig");
const commands = @import("../command.zig");
const Node = protocol.View.LayoutNode;
const Self = @This();
const eql = std.mem.eql;

client: *Client,
session: []const u8,
block: []const u8,

pub fn call(client: *Client, comptime method: []const u8, params: anytype) !void {
    const reply = try client.call(struct {
        pub const name = method;
        pub const Params = @TypeOf(params);
    }, params);
    defer reply.deinit();
    if (reply.value.@"error") |failure| {
        std.log.warn("Rex {s}: {s}", .{ method, failure.code });
        return error.RexRejectedRequest;
    }
}

fn contains(node: Node, id: []const u8) bool {
    if (node.block_id) |block| return eql(u8, block, id);
    const s = node.split orelse return false;
    return contains(s.before, id) or contains(s.after, id);
}

fn leaf(node: Node) ![]const u8 {
    if (node.block_id) |id| return id;
    return leaf((node.split orelse return error.EmptySplit).before);
}

fn resize(self: Self, split: *const protocol.View.Split, ratio: f64) !void {
    try call(self.client, "session.resize_pane", .{
        .session_id = self.session,
        .before_block_id = try leaf(split.before),
        .after_block_id = try leaf(split.after),
        .direction = split.direction,
        .ratio = ratio,
    });
}

// Count consecutive splits on one axis. Three side-by-side panes need a
// 1/3 outer divider, not two dividers both set to 1/2.
fn span(node: Node, horizontal: bool) f64 {
    const s = node.split orelse return 1;
    if ((s.direction == .horizontal) != horizontal) return 1;
    return span(s.before, horizontal) + span(s.after, horizontal);
}

fn balancedRatio(s: *const protocol.View.Split) f64 {
    const before = span(s.before, s.direction == .horizontal);
    return before / (before + span(s.after, s.direction == .horizontal));
}

fn balance(self: Self, node: Node) !void {
    const s = node.split orelse return;
    const ratio = balancedRatio(s);
    if (@abs(s.ratio - ratio) > 0.000001) try self.resize(s, ratio);
    try self.balance(s.before);
    try self.balance(s.after);
}

const Border = struct { split: *const protocol.View.Split, extent: f64, pane: f64 };
fn border(node: Node, block: []const u8, dir: commands.Direction) ?Border {
    const horizontal = dir == .left or dir == .right;
    const axis: usize = if (horizontal) 2 else 3;
    var current = node;
    var preferred: ?Border = null;
    var fallback: ?Border = null;
    while (current.split) |s| {
        const before = contains(s.before, block);
        if ((s.direction == .horizontal) == horizontal) {
            const candidate = Border{ .split = s, .extent = current.rect[axis], .pane = 0 };
            fallback = candidate;
            if (before == (dir == .right or dir == .down)) preferred = candidate;
        }
        current = if (before) s.before else s.after;
    }
    var result = preferred orelse fallback orelse return null;
    result.pane = current.rect[axis];
    return result;
}

pub fn layout(self: Self, alloc: std.mem.Allocator, ctx: commands.Context, cmd: commands.Command) !void {
    const reply = try self.client.call(protocol.SessionView, .{ .session_id = self.session });
    defer reply.deinit();
    const view = try reply.value.parseResult(protocol.SessionView, alloc);
    defer view.deinit();
    for (view.value.windows orelse &.{}) |window| {
        for (window.layers orelse &.{}) |layer| {
            const root = layer.layout orelse continue;
            if (!contains(root, self.block)) continue;
            if (cmd == .layout_equalize) return self.balance(root);
            const dir = cmd.pane_resize.direction;
            const edge = border(root, self.block, dir) orelse return;
            const horizontal = dir == .left or dir == .right;
            const negative = dir == .left or dir == .up;
            const cells = if (horizontal) ctx.columns else ctx.rows;
            if (cells == 0 or edge.extent <= 0) return error.InvalidPaneSize;
            const delta = @as(f64, @floatFromInt(cmd.pane_resize.cells orelse 5)) * edge.pane / edge.extent / @as(f64, @floatFromInt(cells));
            return self.resize(edge.split, std.math.clamp(edge.split.ratio + (if (negative) -delta else delta), 0.01, 0.99));
        }
    }
    return error.MissingTarget;
}

test "resizing chooses the border on the requested side of the pane" {
    const a = Node{ .block_id = "a", .rect = .{ 0, 0, 0.5, 1 } };
    const b = Node{ .block_id = "b", .rect = .{ 0.5, 0, 0.25, 1 } };
    const c = Node{ .block_id = "c", .rect = .{ 0.75, 0, 0.25, 1 } };
    const right = Node{ .rect = .{ 0.5, 0, 0.5, 1 }, .split = &.{ .direction = .horizontal, .ratio = 0.5, .before = b, .after = c } };
    const root = Node{ .rect = .{ 0, 0, 1, 1 }, .split = &.{ .direction = .horizontal, .ratio = 0.5, .before = a, .after = right } };
    try std.testing.expect(border(root, "b", .left).?.split == root.split.?);
    try std.testing.expect(border(root, "b", .right).?.split == right.split.?);
    try std.testing.expect(border(root, "b", .up) == null);
    try std.testing.expectEqual(@as(f64, 1.0 / 3.0), balancedRatio(root.split.?));
    try std.testing.expectEqual(@as(f64, 0.5), balancedRatio(right.split.?));
}
