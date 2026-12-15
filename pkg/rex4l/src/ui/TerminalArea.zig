const std = @import("std");
const gtk = @import("gtk");
const cairo = @import("cairo");
const gdk = @import("gdk");
const gobject = @import("gobject");
const RunCtx = @import("RunCtx.zig");
const commands = @import("../command.zig");
const TerminalView = @import("TerminalView.zig");
const Self = @This();

pub const Pane = struct { id: []const u8, rect: [4]f64 };

pub const PixelRect = struct { x: c_int, y: c_int, width: c_int, height: c_int };

pub fn pixels(rect: [4]f64, width: c_int, height: c_int) PixelRect {
    const x = edge(rect[0], width);
    const y = edge(rect[1], height);
    return .{ .x = x, .y = y, .width = @max(0, edge(rect[0] + rect[2], width) - x), .height = @max(0, edge(rect[1] + rect[3], height) - y) };
}

fn edge(value: f64, size: c_int) c_int {
    if (!std.math.isFinite(value)) return 0;
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * @as(f64, @floatFromInt(size))));
}

alloc: std.mem.Allocator,
widget: *gtk.Overlay,
fixed: *gtk.Fixed,
run_ctx: RunCtx,
slots: []Slot,
width: c_int = 0,
height: c_int = 0,
scale: c_int = 1,
focus_index: usize = 0,

const Slot = struct {
    rect: [4]f64,
    container: *gtk.Box,
    position: ?PixelRect = null,
    view: ?*TerminalView = null,
    last_size: ?RunCtx.Size = null,
};

pub fn new(alloc: std.mem.Allocator, run_ctx: RunCtx, panes: []const Pane, focus_index: usize) !*Self {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    const slots = try alloc.alloc(Slot, panes.len);
    for (slots, panes) |*slot, pane| slot.* = .{ .rect = pane.rect, .container = gtk.Box.new(.vertical, 0) };
    self.* = .{
        .alloc = alloc,
        .widget = gtk.Overlay.new(),
        .fixed = gtk.Fixed.new(),
        .run_ctx = run_ctx,
        .slots = slots,
        .focus_index = focus_index,
    };
    const base = gtk.DrawingArea.new();
    base.as(gtk.Widget).setCanTarget(0);
    base.setDrawFunc(drawBorders, self, null);
    self.widget.setChild(base.as(gtk.Widget));
    const fixed_widget = self.fixed.as(gtk.Widget);
    self.widget.addOverlay(fixed_widget);
    self.widget.setMeasureOverlay(fixed_widget, 0);
    self.widget.setClipOverlay(fixed_widget, 1);
    for (slots) |slot| {
        const child = slot.container.as(gtk.Widget);
        child.setOverflow(.hidden);
        child.setVisible(0);
        self.fixed.put(child, 0, 0);
    }
    const widget = self.asWidget();
    widget.setHexpand(1);
    widget.setVexpand(1);
    widget.as(gobject.Object).setDataFull("rex4l-terminal-area", self, destroy);
    _ = gtk.DrawingArea.signals.resize.connect(base, *Self, onResize, self, .{});
    _ = gobject.Object.signals.notify.connect(widget, *Self, onScale, self, .{ .detail = "scale-factor" });
    return self;
}

pub fn asWidget(self: *Self) *gtk.Widget {
    return self.widget.as(gtk.Widget);
}

pub fn install(self: *Self, index: usize, view: *TerminalView) void {
    self.slots[index].view = view;
    const widget = view.asWidget();
    widget.setVexpand(1);
    _ = gobject.Object.signals.notify.connect(widget, *Self, onFocus, self, .{ .detail = "has-focus" });
    const click = gtk.GestureClick.new();
    click.as(gtk.GestureSingle).setButton(gdk.BUTTON_PRIMARY);
    _ = gtk.GestureClick.signals.pressed.connect(click, *Self, onPanePressed, self, .{});
    widget.addController(click.as(gtk.EventController));
    self.slots[index].container.append(widget);
    self.place(index);
    if (index == self.focus_index) _ = widget.grabFocus();
}

fn onPanePressed(click: *gtk.GestureClick, _: c_int, _: f64, _: f64, self: *Self) callconv(.c) void {
    const widget = click.as(gtk.EventController).getWidget() orelse return;

    for (self.slots, 0..) |slot, index| {
        const view = slot.view orelse continue;
        if (view.asWidget() != widget) continue;
        if (widget.grabFocus() != 0) self.focus_index = index;
        return;
    }
}

fn onFocus(_: *gtk.Widget, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
    if (self.widget.getChild()) |base| base.queueDraw();
}

// Both panes use the same pixel band at a split. At the window edges
// shift the entire band inside the allocation instead of centering it.
fn bandStart(pos: c_int, extent: c_int, thickness: c_int) c_int {
    return std.math.clamp(pos - @divTrunc(thickness, 2), 0, @max(0, extent - thickness));
}

fn contentRect(r: PixelRect, w: c_int, h: c_int, t: c_int) PixelRect {
    const x = bandStart(r.x, w, t) + t;
    const y = bandStart(r.y, h, t) + t;
    return .{ .x = x, .y = y, .width = @max(0, bandStart(r.x + r.width, w, t) - x), .height = @max(0, bandStart(r.y + r.height, h, t) - y) };
}

fn drawBorders(_: *gtk.DrawingArea, cr: *cairo.Context, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data.?));
    const b = self.run_ctx.border;
    // Paint focus last so the shared divider takes the active color.
    for ([_]bool{ false, true }) |active| {
        const t = if (active) b.active_width else b.width;
        const color = if (active) b.active_color else b.color;
        var rgb: [3]f64 = undefined;
        for (&rgb, 0..) |*channel, i| {
            const byte = std.fmt.parseInt(u8, color[1 + 2 * i ..][0..2], 16) catch unreachable;
            channel.* = @as(f64, @floatFromInt(byte)) / 255;
        }
        cr.setSourceRgb(rgb[0], rgb[1], rgb[2]);
        const line: f64 = @floatFromInt(t);
        cr.setLineWidth(line);
        for (self.slots) |slot| {
            const focused = if (slot.view) |v| v.asWidget().hasFocus() != 0 else false;
            if (focused != active) continue;
            const r = contentRect(pixels(slot.rect, w, h), w, h, t);
            if (r.width == 0 or r.height == 0) continue;
            cr.rectangle(@as(f64, @floatFromInt(r.x)) - line / 2, @as(f64, @floatFromInt(r.y)) - line / 2, @as(f64, @floatFromInt(r.width)) + line, @as(f64, @floatFromInt(r.height)) + line);
            cr.stroke();
        }
    }
}

fn onResize(_: *gtk.DrawingArea, width: c_int, height: c_int, self: *Self) callconv(.c) void {
    self.width = width;
    self.height = height;
    self.refresh();
}

fn onScale(_: *gtk.Widget, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
    self.refresh();
}

pub fn stage(self: *Self, other: *Self) void {
    self.width = other.width;
    self.height = other.height;
    self.scale = other.scale;
    for (0..self.slots.len) |i| self.place(i);
}

pub fn ready(self: *Self) bool {
    if (self.width <= 0 or self.height <= 0) return false;
    for (self.slots) |slot| {
        const r = contentRect(pixels(slot.rect, self.width, self.height), self.width, self.height, self.run_ctx.border.inset());
        if (r.width == 0 or r.height == 0) continue;
        const view = slot.view orelse return false;
        if (!view.has_frame) return false;
    }
    return true;
}

pub fn refresh(self: *Self) void {
    self.scale = @max(1, self.asWidget().getScaleFactor());
    for (0..self.slots.len) |i| self.place(i);
}

fn place(self: *Self, index: usize) void {
    const slot = &self.slots[index];
    const view = slot.view orelse return;
    const r = contentRect(pixels(slot.rect, self.width, self.height), self.width, self.height, self.run_ctx.border.inset());
    const width = r.width;
    const height = r.height;
    view.setViewport(width, height, self.scale);
    const visible = width > 0 and height > 0;
    if (slot.position == null or !std.meta.eql(slot.position.?, r)) {
        const widget = slot.container.as(gtk.Widget);
        widget.setVisible(@intFromBool(visible));
        if (visible) {
            self.fixed.move(widget, @floatFromInt(r.x), @floatFromInt(r.y));
            widget.setSizeRequest(r.width, r.height);
        }
        slot.position = r;
    }
    if (!visible) return;
    const cell = view.cellSize(self.scale) catch return;
    const size: RunCtx.Size = .{
        .columns = count((width - 2 * TerminalView.padding_x) *| self.scale, cell[0]),
        .rows = count((height - 2 * TerminalView.padding_y) *| self.scale, cell[1]),
        .cell_width_px = @intCast(cell[0]),
        .cell_height_px = @intCast(cell[1]),
    };
    if (slot.last_size) |old| if (std.meta.eql(old, size)) return;
    if (view.closed) return;
    self.run_ctx.dispatch(.{ .session_id = view.session_id, .block_id = view.block_id }, .{ .resize_terminal = size }) catch return;
    slot.last_size = size;
}

fn count(pixels_count: c_int, cell: c_int) u16 {
    return @intCast(std.math.clamp(@divTrunc(pixels_count, cell), 1, std.math.maxInt(u16)));
}

fn destroy(data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data orelse return));
    self.alloc.free(self.slots);
    self.alloc.destroy(self);
}

test "outer borders stay inside and odd and even dividers occupy one band" {
    for ([_]c_int{ 1, 2, 3, 4 }) |t| {
        const a = contentRect(pixels(.{ 0, 0, 0.5, 1 }, 801, 500), 801, 500, t);
        const b = contentRect(pixels(.{ 0.5, 0, 0.5, 1 }, 801, 500), 801, 500, t);
        try std.testing.expectEqual(t, a.x);
        try std.testing.expectEqual(t, b.x - (a.x + a.width));
        try std.testing.expectEqual(801 - t, b.x + b.width);
        try std.testing.expectEqual(500 - 2 * t, a.height);
    }
}

test "fractional splits remain adjacent at different sizes" {
    for ([_]c_int{ 801, 1279 }) |width| {
        const left = pixels(.{ 0, 0, 0.4, 1 }, width, 500);
        const right = pixels(.{ 0.4, 0, 0.6, 1 }, width, 500);
        try std.testing.expectEqual(left.width, right.x);
        try std.testing.expectEqual(width, left.width + right.width);
    }
}

pub fn navigate(self: *Self, panes: []const Pane, ctx: commands.Context, cmd: commands.Command) !void {
    if (panes.len < 2) return;
    const block = ctx.block_id orelse return error.MissingTarget;
    const current = for (panes, 0..) |pane, i| {
        if (std.mem.eql(u8, pane.id, block)) break i;
    } else return;
    const index = switch (cmd) {
        .pane_focus, .pane_move, .pane_swap => |dir| neighbor(panes, current, dir) orelse return,
        .pane_select => |target| if (target == .previous) (current + panes.len - 1) % panes.len else (current + 1) % panes.len,
        else => unreachable,
    };
    if (cmd == .pane_move or cmd == .pane_swap) {
        var origin = ctx;
        origin.other_block_id = panes[index].id;
        return self.run_ctx.dispatch(origin, cmd);
    }
    const target = self.slots[index].view orelse return;
    try self.run_ctx.dispatch(ctx, .{ .pane_select = .{ .id = panes[index].id } });
    self.focus_index = index;
    _ = target.asWidget().grabFocus();
}

fn neighbor(panes: []const Pane, current: usize, dir: commands.Direction) ?usize {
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
    const panes = [_]Pane{
        .{ .id = "a", .rect = .{ 0, 0, 0.5, 1 } },
        .{ .id = "b", .rect = .{ 0.5, 0, 0.5, 0.5 } },
        .{ .id = "c", .rect = .{ 0.5, 0.5, 0.5, 0.5 } },
    };
    try std.testing.expectEqual(0, neighbor(&panes, 2, .left).?);
    try std.testing.expectEqual(1, neighbor(&panes, 2, .up).?);
    try std.testing.expect(neighbor(&panes, 2, .right) == null);
}
