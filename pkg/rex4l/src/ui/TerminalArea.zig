const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gsk = @import("gsk");
const gobject = @import("gobject");
const RunCtx = @import("RunCtx.zig");
const Appearance = @import("../config.zig").Appearance;
const commands = @import("../command.zig");
const TerminalView = @import("TerminalView.zig");
const Self = @This();
const Scrolling = @import("Scrolling.zig");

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
appearance: *const Appearance,
slots: []Slot,
width: c_int = 0,
height: c_int = 0,
scale: c_int = 1,
focus_index: usize = 0,
scrolling: Scrolling,
tick_id: c_uint = 0,
started: ?i64 = null,
tick_count: u32 = 0,
transitioning: bool = false,
progress: f64 = 1,

const Frame = struct {
    content: PixelRect,
    normal: PixelRect,
    active: PixelRect,

    fn interpolate(a: Frame, b: Frame, p: f64) Frame {
        if (p >= 1) return b;
        var result: Frame = undefined;
        inline for (@typeInfo(Frame).@"struct".field_names) |field| {
            inline for (@typeInfo(PixelRect).@"struct".field_names) |coord| {
                const start = @field(@field(a, field), coord);
                const end = @field(@field(b, field), coord);
                @field(@field(result, field), coord) = start + @as(c_int, @intFromFloat(@round(@as(f64, @floatFromInt(end - start)) * p)));
            }
        }
        return result;
    }
};

const Slot = struct {
    rect: [4]f64,
    container: *gtk.Box,
    position: ?PixelRect = null,
    preview: ?PixelRect = null,
    from: Frame = std.mem.zeroes(Frame),
    goal: Frame = std.mem.zeroes(Frame),
    view: ?*TerminalView = null,
    last_size: ?RunCtx.Size = null,
};

pub fn new(
    alloc: std.mem.Allocator,
    run_ctx: RunCtx,
    appearance: *const Appearance,
    panes: []const Pane,
    focus_index: usize,
    cached: Scrolling,
) !*Self {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    // A staged area may outlive the sidebar arena that created it.
    var scrolling = cached;
    scrolling.columns = try alloc.dupe(Scrolling.Column, cached.columns);
    errdefer alloc.free(scrolling.columns);
    const slots = try alloc.alloc(Slot, panes.len);
    for (slots, panes) |*slot, pane| slot.* = .{ .rect = pane.rect, .container = gtk.Box.new(.vertical, 0) };
    self.* = .{
        .alloc = alloc,
        .widget = gtk.Overlay.new(),
        .fixed = gtk.Fixed.new(),
        .run_ctx = run_ctx,
        .appearance = appearance,
        .slots = slots,
        .focus_index = focus_index,
        .scrolling = scrolling,
    };
    const layer = gobject.ext.newInstance(BorderLayer, .{});
    layer.area = self;
    const base = gobject.ext.as(gtk.DrawingArea, layer);
    base.as(gtk.Widget).setCanTarget(0);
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
    widget.setOverflow(.hidden);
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
        if (widget.grabFocus() != 0) self.focus(index);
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

// Emit solid GSK nodes instead of rasterizing and uploading a viewport-sized
// Cairo surface on every frame. Keep DrawingArea's allocation/resize signal.
const BorderLayer = extern struct {
    pub const Parent = gtk.DrawingArea;
    parent_instance: Parent,
    area: *Self,

    pub const Class = extern struct {
        pub const Instance = BorderLayer;
        parent_class: Parent.Class,
    };
    pub const getGObjectType = gobject.ext.defineClass(BorderLayer, .{
        .name = "Rex4LBorderLayer",
        .classInit = &classInit,
    });

    fn classInit(class: *Class) callconv(.c) void {
        gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
    }

    fn snapshot(layer: *BorderLayer, snap: *gtk.Snapshot) callconv(.c) void {
        layer.area.drawBorders(snap);
    }
};

fn rgba(color: [7]u8) gdk.RGBA {
    var rgb: [3]f32 = undefined;
    for (&rgb, 0..) |*channel, i| {
        const byte = std.fmt.parseInt(u8, color[1 + 2 * i ..][0..2], 16) catch unreachable;
        channel.* = @as(f32, @floatFromInt(byte)) / 255;
    }
    return .{ .f_red = rgb[0], .f_green = rgb[1], .f_blue = rgb[2], .f_alpha = 1 };
}

fn fill(snap: *gtk.Snapshot, color: gdk.RGBA, x: c_int, y: c_int, w: c_int, h: c_int) void {
    snap.appendColor(&color, &.{
        .f_origin = .{ .f_x = @floatFromInt(x), .f_y = @floatFromInt(y) },
        .f_size = .{ .f_width = @floatFromInt(w), .f_height = @floatFromInt(h) },
    });
}

fn drawBorders(self: *Self, snap: *gtk.Snapshot) void {
    const b = self.appearance.border;
    if (self.scrolling.enabled or self.progress < 1) {
        fill(snap, rgba(self.appearance.scroll_background), 0, 0, self.width, self.height);
    }
    // Paint focus last so the shared divider takes the active color.
    for ([_]bool{ false, true }) |active| {
        const t = if (active) b.active_width else b.width;
        const color = rgba(if (active) b.active_color else b.color);
        for (self.slots) |slot| {
            const focused = if (slot.view) |v| v.asWidget().hasFocus() != 0 else false;
            if (focused != active) continue;
            const frame = slot.from.interpolate(slot.goal, self.progress);
            const r = if (active) frame.active else frame.normal;
            if (r.width == 0 or r.height == 0) continue;
            if (r.x - t >= self.width or r.x + r.width + t <= 0) continue;
            fill(snap, color, r.x - t, r.y - t, r.width + 2 * t, t);
            fill(snap, color, r.x - t, r.y + r.height, r.width + 2 * t, t);
            fill(snap, color, r.x - t, r.y, t, r.height);
            fill(snap, color, r.x + r.width, r.y, t, r.height);
        }
    }
}

fn onResize(_: *gtk.DrawingArea, width: c_int, height: c_int, self: *Self) callconv(.c) void {
    self.scale = @max(1, self.asWidget().getScaleFactor());
    self.setSize(width, height);
}

fn onScale(_: *gtk.Widget, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
    self.refresh();
}

pub fn stage(self: *Self, other: *Self) void {
    self.scale = other.scale;
    self.setSize(other.width, other.height);
}

pub fn ready(self: *Self) bool {
    if (self.width <= 0 or self.height <= 0) return false;
    for (self.slots) |slot| {
        const r = slot.goal.content;
        if (r.width == 0 or r.height == 0 or r.x >= self.width or r.x + r.width <= 0) continue;
        const view = slot.view orelse return false;
        if (!view.has_frame) return false;
    }
    return true;
}

fn setSize(self: *Self, width: c_int, height: c_int) void {
    if (width == self.width and height == self.height) return self.present();
    self.width = width;
    self.height = height;
    self.layout(false, false);
}

pub fn toggleScrolling(self: *Self) void {
    self.scrolling.enabled = !self.scrolling.enabled;
    self.layout(true, self.scrolling.enabled);
    self.transitioning = self.tick_id != 0;
}

pub fn centerFocused(self: *Self) void {
    if (self.scrolling.enabled) self.layout(true, true);
}

fn focus(self: *Self, index: usize) void {
    if (index == self.focus_index) return;
    self.focus_index = index;
    if (self.scrolling.enabled) self.layout(true, false);
}

pub fn resizeColumn(self: *Self, cmd: commands.Command) void {
    if (self.width <= 0 or self.slots.len == 0) return;
    if (cmd == .layout_equalize) {
        for (self.scrolling.columns) |*col| col.fraction = 0.5;
    } else {
        const resize = cmd.pane_resize;
        if (resize.direction == .up or resize.direction == .down) return;
        const view = self.slots[self.focus_index].view orelse return;
        const cell = view.cellSize(self.scale) catch return;
        const delta = @as(f64, @floatFromInt(resize.cells orelse 5)) * @as(f64, @floatFromInt(cell[0])) / @as(f64, @floatFromInt(self.scale * self.width));
        const col = self.scrolling.column(self.focus_index);
        col.fraction = std.math.clamp(col.fraction + if (resize.direction == .left) -delta else delta, 0.1, 3);
    }
    self.layout(true, false);
}

// In the strip, adjacent outer rectangles overlap by one border band.
// Center each stroke in that band, never against the viewport clip edge.
fn stripRect(self: *Self, col: Scrolling.Column, t: c_int) PixelRect {
    const band = self.appearance.border.inset();
    const pad = @divTrunc(band - t, 2);
    return .{ .x = col.x - self.scrolling.offset + pad + t, .y = t, .width = @max(0, col.width - band - t), .height = @max(0, self.height - 2 * t) };
}

fn layout(self: *Self, animate: bool, center: bool) void {
    const b = self.appearance.border;
    for (self.slots) |*slot| slot.from = slot.from.interpolate(slot.goal, self.progress);

    if (self.scrolling.enabled) {
        self.scrolling.arrange(self.width, b.inset(), self.slots.len, self.focus_index, center);

        for (self.scrolling.columns) |col| {
            if (col.index >= self.slots.len) continue;
            self.slots[col.index].goal = .{
                .content = self.stripRect(col, b.inset()),
                .normal = self.stripRect(col, b.width),
                .active = self.stripRect(col, b.active_width),
            };
        }
    } else {
        for (self.slots) |*slot| {
            const rect = pixels(slot.rect, self.width, self.height);
            slot.goal = .{
                .content = contentRect(rect, self.width, self.height, b.inset()),
                .normal = contentRect(rect, self.width, self.height, b.width),
                .active = contentRect(rect, self.width, self.height, b.active_width),
            };
        }
    }

    if (animate) for (self.slots) |slot| {
        if (std.meta.eql(slot.from, slot.goal)) continue;

        self.started = null;
        self.tick_count = 0;
        self.progress = 0;

        if (self.tick_id == 0)
            self.tick_id = self.asWidget().addTickCallback(tick, self, null);

        return;
    };

    if (self.tick_id != 0) self.asWidget().removeTickCallback(self.tick_id);

    self.tick_id = 0;
    self.transitioning = false;
    self.progress = 1;
    self.present();
}

fn tick(_: *gtk.Widget, clock: *gdk.FrameClock, data: ?*anyopaque) callconv(.c) c_int {
    const self: *Self = @ptrCast(@alignCast(data.?));
    const now = clock.getFrameTime();

    if (self.started == null) self.started = now;
    const elapsed = now - self.started.?;
    self.tick_count += 1;
    self.progress = if (self.transitioning) Scrolling.transitionProgress(elapsed) else Scrolling.progress(elapsed);
    self.present();

    if (self.progress < 1) return 1;

    if (self.transitioning and self.focus_index < self.slots.len and elapsed > 0) {
        if (self.slots[self.focus_index].view) |view| {
            if (view.trace_frames) std.debug.print("frame-trace transition ticks={d} elapsed_us={d} tick_hz={d}\n", .{ self.tick_count, elapsed, @divTrunc(@as(i64, self.tick_count - 1) * 1_000_000, elapsed) });
        }
    }

    self.transitioning = false;
    self.tick_id = 0;

    return 0;
}

fn present(self: *Self) void {
    for (0..self.slots.len) |i| self.place(i);
    if (self.widget.getChild()) |base| base.queueDraw();
}

pub fn refresh(self: *Self) void {
    // The 2ms update drain must not repeat placement between frame-clock ticks.
    if (self.tick_id != 0) return;
    self.scale = @max(1, self.asWidget().getScaleFactor());
    for (0..self.slots.len) |i| self.place(i);
}

fn place(self: *Self, index: usize) void {
    const slot = &self.slots[index];
    const view = slot.view orelse return;
    const r = slot.from.interpolate(slot.goal, self.progress).content;
    const width = r.width;
    const height = r.height;
    const visible = width > 0 and height > 0;
    const widget = slot.container.as(gtk.Widget);
    // Keep the last allocation through the transition, including reversals.
    // Transform its cached render node instead of measuring each pane per tick.
    if (self.progress < 1 and visible and slot.position != null and slot.position.?.width > 0 and slot.position.?.height > 0) {
        const allocated = slot.position.?;
        if (!std.meta.eql(slot.preview orelse allocated, r)) {
            const translation = gsk.Transform.translate(null, &.{ .f_x = @floatFromInt(r.x), .f_y = @floatFromInt(r.y) });
            // scale consumes the translation; GtkFixed retains the result.
            const transform = gsk.Transform.scale(translation, @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(allocated.width)), @as(f32, @floatFromInt(height)) / @as(f32, @floatFromInt(allocated.height)));
            defer gsk.Transform.unref(transform);
            self.fixed.setChildTransform(widget, transform);
            slot.preview = r;
        }
    } else if (slot.preview != null or slot.position == null or !std.meta.eql(slot.position.?, r)) {
        slot.preview = null;
        widget.setVisible(@intFromBool(visible));
        if (visible) {
            self.fixed.move(widget, @floatFromInt(r.x), @floatFromInt(r.y));
            if (slot.position == null or slot.position.?.width != width or slot.position.?.height != height) widget.setSizeRequest(width, height);
        }
        slot.position = r;
    }
    // Keep a half-screen warm on either side, including the destination
    // of a rapid jump. Output still feeds every replica while offscreen.
    const margin = @divTrunc(self.width, 2);
    const goal = slot.goal.content;
    view.setRendering((r.x < self.width + margin and r.x + width > -margin) or (goal.x < self.width and goal.x + goal.width > 0));
    // Only move/scale the last texture. Never reflow the PTY per tick.
    if (self.progress < 1) return;
    view.setViewport(width, height, self.scale);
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
    self.alloc.free(self.scrolling.columns);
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
    // Full-height columns have no vertical neighbors. Keep the original
    // split-tree relationships for up/down focus in either view.
    const vertical = cmd == .pane_focus and (cmd.pane_focus == .up or cmd.pane_focus == .down);
    if (self.scrolling.enabled and !vertical) {
        const left = switch (cmd) {
            .pane_select => |target| target == .previous,
            .pane_focus, .pane_move, .pane_swap => |dir| switch (dir) {
                .left => true,
                .right => false,
                else => return,
            },
            else => unreachable,
        };
        const index = self.scrolling.adjacent(self.focus_index, panes.len, left, cmd == .pane_select) orelse return;
        if (cmd == .pane_move or cmd == .pane_swap) {
            std.mem.swap(Scrolling.Column, self.scrolling.column(index), self.scrolling.column(self.focus_index));
            self.layout(true, false);
            return;
        }
        return self.select(panes, ctx, index);
    }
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
    return self.select(panes, ctx, index);
}

fn select(self: *Self, panes: []const Pane, ctx: commands.Context, index: usize) !void {
    const target = self.slots[index].view orelse return;
    try self.run_ctx.dispatch(ctx, .{ .pane_select = .{ .id = panes[index].id } });
    self.focus(index);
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
