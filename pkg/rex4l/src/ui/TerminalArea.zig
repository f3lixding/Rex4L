const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gsk = @import("gsk");
const gobject = @import("gobject");
const RunCtx = @import("../RunCtx.zig");
const Appearance = @import("../config.zig").Appearance;
const commands = @import("../command.zig");
const TerminalView = @import("TerminalView.zig");
const Self = @This();
const Scrolling = @import("../layout/Scrolling.zig");
const Backdrop = @import("Backdrop.zig");
const PaneHints = @import("PaneHints.zig");
const Animation = @import("Animation.zig");
const Window = @import("../model/Window.zig");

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
borders: *gtk.Widget,
backdrop: ?*gtk.Widget,
fixed: *gtk.Fixed,
run_ctx: RunCtx,
appearance: *const Appearance,
slots: []Slot,
width: c_int = 0,
height: c_int = 0,
scale: c_int = 1,
window: *Window,
tick_id: c_uint = 0,
started: ?i64 = null,
tick_count: u32 = 0,
transitioning: bool = false,
pointer_hidden: bool = false,
column_scroll: f64 = 0,
progress: f64 = 1,
hints: ?PaneHints = null,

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
    container: *gtk.Overlay,
    hint: ?*gtk.Label = null,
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
    window: *Window,
    backdrop: ?*gtk.Widget,
) !*Self {
    // Allocate the area and a container for each visible pane.
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    const slots = try alloc.alloc(Slot, window.visible().len);
    for (slots) |*slot| slot.* = .{ .container = gtk.Overlay.new() };

    // Initialize the area and its overlay widgets.
    const border_layer = gobject.ext.newInstance(BorderLayer, .{});
    border_layer.area = self;
    self.* = .{
        .alloc = alloc,
        .widget = gtk.Overlay.new(),
        .borders = gobject.ext.as(gtk.Widget, border_layer),
        .backdrop = backdrop,
        .fixed = gtk.Fixed.new(),
        .run_ctx = run_ctx,
        .appearance = appearance,
        .slots = slots,
        .window = window.ref(),
    };

    // Cached areas can outlive their window's widget tree. Only retain the
    // paint layer, never the overlay that owns the terminal area itself.
    if (backdrop) |base| _ = base.as(gobject.Object).ref();
    self.borders.setCanTarget(0);
    self.widget.setChild(self.borders);

    // Clip the pane strip to the viewport without letting it size the window.
    const fixed_widget = self.fixed.as(gtk.Widget);
    self.widget.addOverlay(fixed_widget);
    self.widget.setMeasureOverlay(fixed_widget, 0);
    self.widget.setClipOverlay(fixed_widget, 1);

    // Keep pane containers hidden until layout assigns their positions.
    for (slots) |slot| {
        const child = slot.container.as(gtk.Widget);
        child.setOverflow(.hidden);
        child.setOpacity(appearance.block_opacity);
        child.setVisible(0);
        self.fixed.put(child, 0, 0);
    }

    // Fill the available space and clip content at the area edges.
    const widget = self.asWidget();
    widget.setOverflow(.hidden);
    widget.setHexpand(1);
    widget.setVexpand(1);

    // The pointer may be over a different pane than the one receiving keys.
    // Scope the cursor to this area so drawers and dialogs keep their own.
    const motion = gtk.EventControllerMotion.new();
    motion.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Self, onPointerMotion, self, .{});
    _ = gtk.EventControllerMotion.signals.enter.connect(motion, *Self, onPointerMotion, self, .{});
    widget.addController(motion.as(gtk.EventController));

    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Self, hintKey, self, .{});
    widget.addController(keys.as(gtk.EventController));

    // Tie the area's lifetime to the widget and track viewport changes.
    widget.as(gobject.Object).setDataFull("rex4l-terminal-area", self, destroy);
    _ = gtk.DrawingArea.signals.resize.connect(gobject.ext.as(gtk.DrawingArea, border_layer), *Self, onResize, self, .{});
    _ = gobject.Object.signals.notify.connect(widget, *Self, onScale, self, .{ .detail = "scale-factor" });

    return self;
}

pub fn asWidget(self: *Self) *gtk.Widget {
    return self.widget.as(gtk.Widget);
}

pub fn detachViews(self: *Self) void {
    if (self.tick_id != 0) self.asWidget().removeTickCallback(self.tick_id);
    self.tick_id = 0;
    for (self.slots) |*slot| {
        const view = slot.view orelse continue;
        slot.view = null;
        view.setSelected(false);
        view.surface.clearTexture();
        slot.container.setChild(null);
    }
}

pub fn install(self: *Self, index: usize, view: *TerminalView) void {
    self.slots[index].view = view;
    view.cursor_shader = self.appearance.cursor_shader;
    view.block_background_opacity = self.appearance.block_background_opacity;
    const widget = view.asWidget();
    widget.setVexpand(1);
    _ = gobject.Object.signals.notify.connect(widget, *Self, onFocus, self, .{ .detail = "has-focus" });
    const click = gtk.GestureClick.new();
    click.as(gtk.GestureSingle).setButton(0); // Listen to all mouse buttons.
    _ = gtk.GestureClick.signals.pressed.connect(click, *Self, onPanePressed, self, .{});
    _ = gtk.GestureClick.signals.released.connect(click, *TerminalView, onPaneReleased, view, .{});
    widget.addController(click.as(gtk.EventController));
    const scroll = gtk.EventControllerScroll.new(.{ .vertical = true, .horizontal = true });
    _ = gtk.EventControllerScroll.signals.scroll.connect(scroll, *Self, onScroll, self, .{});
    widget.addController(scroll.as(gtk.EventController));
    self.slots[index].container.setChild(widget);
    self.place(index);
    if (index == self.window.focus_index) _ = widget.grabFocus();
}

pub fn pickPane(self: *Self) void {
    if (self.slots.len == 0) return;
    self.hints = PaneHints.init(self.slots.len);
    self.hints.?.hover = self.window.focus_index;
    if (self.overview()) {
        self.layout(true, false);
        self.transitioning = self.tick_id != 0;
    }
    self.updateHints();
}

fn overview(self: *const Self) bool {
    return self.hints != null and self.window.scrolling.enabled and !self.window.zoomed;
}

fn finishPick(self: *Self, index: ?usize) void {
    const restore = self.overview();
    self.hints = null;
    self.borders.queueDraw();
    // Retarget from the current animation frame even on cancellation, a
    // failed dispatch, or picking the already-focused pane.
    if (restore) {
        self.layout(true, false);
        self.transitioning = self.tick_id != 0;
    }
    for (self.slots) |slot| if (slot.hint) |label| label.as(gtk.Widget).setVisible(0);
    const i = index orelse return;
    const origin = self.slots[self.window.focus_index].view orelse return;
    self.selectPane(.{ .session_id = origin.session_id, .block_id = origin.block_id }, i) catch |err| {
        std.log.warn("pick pane: {s}", .{@errorName(err)});
    };
}

fn hintKey(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, self: *Self) callconv(.c) c_int {
    const hints = if (self.hints) |*h| h else return 0;
    if (key == gdk.KEY_Shift_L or key == gdk.KEY_Shift_R) return 1;
    const plain = !mods.control_mask and !mods.alt_mask and !mods.super_mask and !mods.meta_mask;
    if (plain and (key == gdk.KEY_Return or key == gdk.KEY_KP_Enter)) {
        self.finishPick(hints.hover);
        return 1;
    }
    if (key == gdk.KEY_BackSpace and hints.typed > 0) {
        hints.typed -= 1;
    } else if (plain and key < 128 and std.ascii.isAlphabetic(@intCast(key))) {
        const letter = std.ascii.toUpper(@intCast(key));
        const direction: ?commands.Direction = switch (letter) {
            'H' => .left,
            'J' => .down,
            'K' => .up,
            'L' => .right,
            else => null,
        };
        if (direction) |dir| {
            // Leave prefix filtering so every neighbor has a visible hint.
            hints.typed = 0;
            hints.hover = self.window.navigationTargetFrom(hints.hover, .{ .pane_focus = dir }) orelse hints.hover;
        } else {
            hints.prefix[hints.typed] = letter;
            hints.typed += 1;
        }
    } else {
        self.finishPick(null);
        return 1;
    }
    self.updateHints();
    return 1;
}

fn updateHints(self: *Self) void {
    const hints = self.hints.?;
    var matched = false;
    for (self.slots, 0..) |*slot, i| {
        var buf: PaneHints.Buffer = undefined;
        const text = hints.remaining(i, &buf) orelse {
            if (slot.hint) |label| label.as(gtk.Widget).setVisible(0);
            continue;
        };
        if (text.len == 0) return self.finishPick(i);
        matched = true;
        // Siblings above the pane containers stay readable under transforms.
        if (slot.hint == null) {
            const widget = gtk.Label.new(null);
            widget.as(gtk.Widget).setCanTarget(0);
            widget.as(gtk.Widget).addCssClass("rex-pane-hint");
            self.fixed.put(widget.as(gtk.Widget), 0, 0);
            slot.hint = widget;
        }
        const label = slot.hint.?.as(gtk.Widget);
        if (i == hints.hover) label.addCssClass("hovered") else label.removeCssClass("hovered");
        slot.hint.?.setText(text.ptr);
        slot.hint.?.as(gtk.Widget).setVisible(1);
    }
    if (!matched) return self.finishPick(null);
    self.borders.queueDraw();
    self.positionHints();
}

fn positionHints(self: *Self) void {
    for (self.slots) |slot| {
        const label = (slot.hint orelse continue).as(gtk.Widget);
        if (label.getVisible() == 0) continue;
        const r = slot.from.interpolate(slot.goal, self.progress).content;
        var w: c_int = undefined;
        var h: c_int = undefined;
        label.measure(.horizontal, -1, null, &w, null, null);
        label.measure(.vertical, -1, null, &h, null, null);
        self.fixed.move(label, @floatFromInt(r.x + @divTrunc(r.width - w, 2)), @floatFromInt(r.y + @divTrunc(r.height - h, 2)));
    }
}

pub fn hidePointer(self: *Self) void {
    if (self.pointer_hidden) return;
    self.asWidget().setCursorFromName("none");
    self.pointer_hidden = true;
}

fn restorePointer(self: *Self) void {
    if (!self.pointer_hidden) return;
    self.asWidget().setCursor(null);
    self.pointer_hidden = false;
}

fn onPointerMotion(motion: *gtk.EventControllerMotion, _: f64, _: f64, self: *Self) callconv(.c) void {
    if (!self.pointer_hidden) return;
    // GTK refreshes pointer focus after relayout with a motion event stamped
    // GDK_CURRENT_TIME (0). That event doesn't mean the mouse moved.
    if (motion.as(gtk.EventController).getCurrentEventTime() == gdk.CURRENT_TIME) return;
    self.restorePointer();
}

fn wheelPosition(controller: *gtk.EventController, widget: *gtk.Widget) ?[2]f64 {
    const native = widget.getNative() orelse return null;
    const surface = native.getSurface() orelse return null;
    const device = controller.getCurrentEventDevice() orelse return null;
    var x: f64 = undefined;
    var y: f64 = undefined;
    if (surface.getDevicePosition(device, &x, &y, null) == 0) return null;

    // Surface coordinates include the native window's decorations. Convert
    // to pane-local logical pixels before TerminalView applies the grid scale.
    var ox: f64 = undefined;
    var oy: f64 = undefined;
    native.getSurfaceTransform(&ox, &oy);
    var pos: [2]f64 = undefined;
    if (native.as(gtk.Widget).translateCoordinates(widget, x - ox, y - oy, &pos[0], &pos[1]) == 0) return null;
    return pos;
}

fn onScroll(scroll: *gtk.EventControllerScroll, dx: f64, dy: f64, self: *Self) callconv(.c) c_int {
    // Trackpad momentum can continue after typing starts. Scrolling alone
    // does not indicate that the pointer moved.
    const controller = scroll.as(gtk.EventController);
    const mods = controller.getCurrentEventState();
    if (mods.super_mask or mods.meta_mask) return 0;
    const widget = controller.getWidget() orelse return 0;
    const view = for (self.slots) |slot| {
        const pane = slot.view orelse continue;
        if (pane.asWidget() == widget) break pane;
    } else return 0;
    if (self.hints != null) return 1;
    const horizontal = @abs(dx) > @abs(dy);
    const smooth = scroll.getUnit() == .surface;
    if (!mods.shift_mask and view.wantsWheel(horizontal)) {
        const pos = wheelPosition(controller, widget) orelse return 0;
        view.sendWheel(if (horizontal) dx else dy, horizontal, smooth, pos, mods);
        return 1;
    }
    if (mods.control_mask or mods.alt_mask) return 0;
    if (horizontal or mods.shift_mask) {
        if (!self.window.scrolling.enabled or self.window.zoomed or self.window.focus_index >= self.slots.len) return 0;
        const focused = self.slots[self.window.focus_index].view orelse return 0;
        const delta = if (horizontal) dx else dy;
        if (delta == 0 or !std.math.isFinite(delta)) return 0;
        // Trackpad deltas are logical pixels, not wheel notches. Accumulate
        // across panes because the strip moves beneath the pointer.
        if (delta * self.column_scroll < 0) self.column_scroll = 0;
        self.column_scroll += if (smooth) delta / 100 else delta;
        if (@abs(self.column_scroll) < 1) return 1;
        const left = self.column_scroll < 0;
        self.column_scroll = @rem(self.column_scroll, 1);
        self.navigate(.{ .session_id = focused.session_id, .block_id = focused.block_id }, .{ .pane_focus = if (left) .left else .right }) catch |err| {
            std.log.warn("scroll column: {s}", .{@errorName(err)});
        };
        return 1;
    }
    view.scrollHistory(dy, smooth);
    return 1;
}

fn onPaneReleased(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, view: *TerminalView) callconv(.c) void {
    view.releaseMouse(.{ x, y }, click.as(gtk.EventController).getCurrentEventState());
}

fn onPanePressed(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Self) callconv(.c) void {
    self.restorePointer();
    const widget = click.as(gtk.EventController).getWidget() orelse return;

    for (self.slots, 0..) |slot, index| {
        const view = slot.view orelse continue;
        if (view.asWidget() != widget) continue;
        if (self.hints != null) return self.finishPick(index);
        const button = click.as(gtk.GestureSingle).getCurrentButton();
        if (button == gdk.BUTTON_PRIMARY and widget.grabFocus() != 0) self.focus(index);
        view.pressMouse(button, .{ x, y }, click.as(gtk.EventController).getCurrentEventState());
        return;
    }
}

fn onFocus(_: *gtk.Widget, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
    self.restorePointer();
    self.borders.queueDraw();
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

// Emit solid GSK nodes for the borders that animate on every frame.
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

fn fill(snap: *gtk.Snapshot, color: gdk.RGBA, x: c_int, y: c_int, w: c_int, h: c_int) void {
    snap.appendColor(&color, &.{
        .f_origin = .{ .f_x = @floatFromInt(x), .f_y = @floatFromInt(y) },
        .f_size = .{ .f_width = @floatFromInt(w), .f_height = @floatFromInt(h) },
    });
}

fn drawBorders(self: *Self, snap: *gtk.Snapshot) void {
    const b = self.appearance.border;
    // Paint focus last so the shared divider takes the active color.
    for ([_]bool{ false, true }) |active| {
        const t = if (active) b.active_width else b.width;
        const color = Backdrop.rgba(if (active) b.active_color else b.color);
        for (self.slots, 0..) |slot, i| {
            const focused = if (self.hints) |hints| hints.hover == i else if (slot.view) |v| v.asWidget().hasFocus() != 0 else false;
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
    self.column_scroll = 0;
    self.window.scrolling.enabled = !self.window.scrolling.enabled;
    self.layout(true, self.window.scrolling.enabled);
    self.transitioning = self.tick_id != 0;
}

pub fn centerFocused(self: *Self) void {
    if (self.window.scrolling.enabled) self.layout(true, true);
}

fn focus(self: *Self, index: usize) void {
    if (index == self.window.focus_index) return;
    self.window.setFocus(index);
    if (self.window.scrolling.enabled) self.layout(true, false);
}

pub fn resizeColumn(self: *Self, cmd: commands.Command) void {
    if (self.width <= 0 or self.slots.len == 0) return;
    if (cmd == .layout_equalize) {
        for (self.window.scrolling.columns) |*col| col.fraction = 0.5;
    } else {
        const resize = cmd.pane_resize;
        if (resize.direction == .up or resize.direction == .down) return;
        const view = self.slots[self.window.focus_index].view orelse return;
        const cell = view.cellSize(self.scale) catch return;
        const delta = @as(f64, @floatFromInt(resize.cells orelse 5)) * @as(f64, @floatFromInt(cell[0])) / @as(f64, @floatFromInt(self.scale * self.width));
        const col = self.window.scrolling.column(self.window.focus_index);
        col.fraction = std.math.clamp(col.fraction + if (resize.direction == .left) -delta else delta, 0.1, 3);
    }
    self.layout(true, false);
}

// In the strip, adjacent outer rectangles overlap by one border band.
// Center each stroke in that band, never against the viewport clip edge.
fn stripRect(self: *Self, col: Scrolling.Column, t: c_int) PixelRect {
    const band = self.appearance.border.inset();
    const pad = @divTrunc(band - t, 2);
    return .{ .x = col.x - self.window.scrolling.offset + pad + t, .y = t, .width = @max(0, col.width - band - t), .height = @max(0, self.height - 2 * t) };
}

// Fit the strip's content at a uniform scale and keep borders at screen
// resolution. Work in visual column order without changing the saved scroll.
fn layoutOverview(self: *Self) void {
    const b = self.appearance.border;
    const band = b.inset();
    const n: c_int = @intCast(self.slots.len);
    const gap = @min(16, @divTrunc(self.width, 5 * (n + 1)));
    var total: c_int = 0;
    for (self.slots) |slot| total += slot.goal.content.width;
    const available = @max(0, self.width - gap * (n + 1) - 2 * band * n);
    const scale = @min(0.85, @as(f64, @floatFromInt(available)) / @as(f64, @floatFromInt(@max(1, total))));
    const height = scaled(@max(0, self.height - 2 * band), scale);
    const span = scaled(total, scale) + 2 * band * n + gap * (n - 1);
    var x = @divTrunc(self.width - span, 2) + band;
    var consumed: c_int = 0;
    for (self.window.scrolling.columns) |col| {
        if (col.index >= self.slots.len) continue;
        const frame = &self.slots[col.index].goal;
        const left = scaled(consumed, scale);
        consumed += frame.content.width;
        const width = scaled(consumed, scale) - left;
        const rect = PixelRect{ .x = x + left, .y = @divTrunc(self.height - height, 2), .width = width, .height = height };
        frame.* = .{ .content = rect, .normal = rect, .active = rect };
        x += 2 * band + gap;
    }
}

fn scaled(value: c_int, scale: f64) c_int {
    return @intFromFloat(@round(@as(f64, @floatFromInt(value)) * scale));
}

fn layout(self: *Self, animate: bool, center: bool) void {
    const b = self.appearance.border;
    for (self.slots) |*slot| slot.from = slot.from.interpolate(slot.goal, self.progress);

    // Zoom uses the full tiled rectangle without changing the saved strip.
    if (self.window.scrolling.enabled and !self.window.zoomed) {
        self.window.scrolling.arrange(self.width, b.inset(), self.slots.len, self.window.focus_index, center);

        for (self.window.scrolling.columns) |col| {
            if (col.index >= self.slots.len) continue;
            self.slots[col.index].goal = .{
                .content = self.stripRect(col, b.inset()),
                .normal = self.stripRect(col, b.width),
                .active = self.stripRect(col, b.active_width),
            };
        }
        if (self.overview()) self.layoutOverview();
    } else {
        for (self.slots, self.window.visible()) |*slot, block| {
            const rect = pixels(block.rect, self.width, self.height);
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
    self.progress = if (self.transitioning) Animation.transitionProgress(elapsed) else Animation.progress(elapsed);
    self.present();

    if (self.progress < 1) return 1;

    if (self.transitioning and self.window.focus_index < self.slots.len and elapsed > 0) {
        if (self.slots[self.window.focus_index].view) |view| {
            if (view.trace_frames) std.debug.print("frame-trace transition ticks={d} elapsed_us={d} tick_hz={d}\n", .{ self.tick_count, elapsed, @divTrunc(@as(i64, self.tick_count - 1) * 1_000_000, elapsed) });
        }
    }

    self.transitioning = false;
    self.tick_id = 0;

    return 0;
}

fn present(self: *Self) void {
    if (self.hints != null) self.positionHints();
    for (0..self.slots.len) |i| self.place(i);
    // A transformed pane can leave newly exposed pixels out of GTK's damage
    // region. Rebuild the full Cairo background on layout frames, including
    // the final frame that replaces the transform with a real allocation.
    // Normal terminal output and the polling refresh bypass present().
    if (self.backdrop) |base| base.queueDraw();
    self.borders.queueDraw();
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
    // The settled overview is still a preview: keep full-size allocations
    // and live textures, including panes normally outside the warm margin.
    const previewing = self.progress < 1 or self.overview();
    if (previewing and visible and slot.position != null and slot.position.?.width > 0 and slot.position.?.height > 0) {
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
    if (previewing) return;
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
    if (self.backdrop) |base| base.as(gobject.Object).unref();
    self.window.unref();
    self.alloc.free(self.slots);
    self.alloc.destroy(self);
}

test "pane hints consume letters, filter, backtrack and cancel" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const fixed = gtk.Fixed.new();
    _ = fixed.as(gobject.Object).refSink();
    defer fixed.as(gobject.Object).unref();
    const keys = gtk.EventControllerKey.new();
    defer keys.as(gobject.Object).unref();
    var slots: [27]Slot = @splat(.{ .container = undefined });
    var area: Self = undefined;
    var model: Window = undefined;
    model.scrolling.enabled = false;
    model.focus_index = 0;
    area.borders = fixed.as(gtk.Widget);
    area.window = &model;
    area.fixed = fixed;
    area.slots = &slots;
    area.progress = 1;
    area.pickPane();
    const first = slots[0].hint.?.as(gtk.Widget);
    try std.testing.expectEqual(1, hintKey(keys, 's', 0, .{}, &area));
    try std.testing.expect(first.getVisible() == 0);
    try std.testing.expectEqualStrings("A", std.mem.span(slots[22].hint.?.getText()));
    try std.testing.expectEqual(1, hintKey(keys, gdk.KEY_BackSpace, 0, .{}, &area));
    try std.testing.expect(first.getVisible() != 0);
    try std.testing.expectEqual(1, hintKey(keys, gdk.KEY_Escape, 0, .{}, &area));
    try std.testing.expect(first.getVisible() == 0);
    try std.testing.expectEqual(0, hintKey(keys, 'a', 0, .{}, &area));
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

test "typing keeps the pointer hidden across layout motion and scrolling" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    var area: Self = undefined;
    area.widget = gtk.Overlay.new();
    area.pointer_hidden = false;
    const widget = area.asWidget();
    _ = widget.as(gobject.Object).refSink();
    defer widget.as(gobject.Object).unref();
    const motion = gtk.EventControllerMotion.new();
    defer motion.as(gobject.Object).unref();
    area.hidePointer();
    area.hidePointer();
    try std.testing.expectEqualStrings("none", std.mem.span(widget.getCursor().?.getName().?));
    // No current GDK event: same timestamp as a synthetic layout motion.
    onPointerMotion(motion, 10, 25, &area);
    try std.testing.expect(area.pointer_hidden);
    const scroll = gtk.EventControllerScroll.new(.{ .vertical = true });
    defer scroll.as(gobject.Object).unref();
    try std.testing.expect(wheelPosition(scroll.as(gtk.EventController), widget) == null);
    _ = onScroll(scroll, 0, 0.1, &area);
    try std.testing.expect(area.pointer_hidden);
    area.restorePointer();
    try std.testing.expect(!area.pointer_hidden);
    try std.testing.expect(widget.getCursor() == null);
}

test "solid and wallpaper backdrops cover the viewport through resizing and overview" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const model = try Window.create(alloc, .{ .session_id = "s" }, "w", .{
        .window_id = "w",
        .layers = &.{.{
            .layout = .{ .rect = .{ 0, 0, 1, 1 }, .block_id = "p" },
            .blocks = &.{.{ .block_id = "p", .creator_name = "com.superlogical.terminal" }},
        }},
    });
    defer model.unref();
    for ([_]bool{ false, true }) |wallpaper| try checkBackdrop(model, wallpaper);
}

fn checkBackdrop(model: *Window, wallpaper: bool) !void {
    const renderer = @import("ghostty-renderer");
    const alloc = std.testing.allocator;
    const appearance = Appearance{ .scroll_background = "#123456".* };
    const bg = try renderer.memoryTexture(alloc, 1, 1, try alloc.dupe(u8, &.{ 0, 255, 0, 255 }));
    defer bg.as(gobject.Object).unref();
    const backdrop = Backdrop.init(&appearance, if (wallpaper) gtk.Picture.newForPaintable(bg.as(gdk.Paintable)) else null);
    const expected: u32 = if (wallpaper) 0xff00ff00 else 0xff123456;
    const area = try Self.new(alloc, undefined, &appearance, model, backdrop.base);
    const window = gtk.Window.new();
    defer window.destroy();
    const root = backdrop.addContent(area.asWidget());
    window.setChild(root);
    const width = 320;
    const height = 120;
    window.setDefaultSize(width, height);
    window.present();
    root.allocate(width, height, -1, null);
    model.scrolling.enabled = true;
    area.layout(false, true);
    const pane = renderer.RenderSurface.new();
    const texture = try renderer.memoryTexture(alloc, 1, 1, try alloc.dupe(u8, &.{ 255, 255, 255, 255 }));
    defer texture.as(gobject.Object).unref();
    pane.setTexture(texture, .top_left);
    pane.asWidget().setVexpand(1);
    area.slots[0].container.setChild(pane.asWidget());
    for ([_]f64{ 0.5, 0.25, 0.625 }) |fraction| {
        model.scrolling.column(0).fraction = fraction;
        area.layout(false, false);
        const slot = area.slots[0];
        const r = slot.goal.content;
        const box = slot.container.as(gtk.Widget);
        box.setVisible(1);
        box.setSizeRequest(r.width, r.height);
        area.fixed.move(box, @floatFromInt(r.x), @floatFromInt(r.y));
        area.slots[0].position = r;
        const buffer = try snapshotPixels(window, root, width, height);
        const row = buffer[width * (height / 2) ..][0..width];
        const col = model.scrolling.column(0);
        const left: usize = @intCast(col.x - model.scrolling.offset);
        const right = left + @as(usize, @intCast(col.width));
        try std.testing.expectEqual(@as(u32, 0xffffffff), row[(left + right) / 2]);
        for (row[0..left]) |pixel| try std.testing.expectEqual(expected, pixel);
        for (row[right..]) |pixel| try std.testing.expectEqual(expected, pixel);
    }

    // Exercise the actual pane transform, not just the goal rectangles.
    var view: TerminalView = undefined;
    view.surface = pane;
    view.rendering = true;
    area.slots[0].view = &view;
    defer area.slots[0].view = null;
    area.pickPane();
    for ([_]f64{ 0.5, 1.0 }) |progress| {
        area.progress = progress;
        area.present();
        const buffer = try snapshotPixels(window, root, width, height);
        try std.testing.expectEqual(height, backdrop.base.getHeight());
        const preview = area.slots[0].preview.?;
        const bottom: usize = @intCast(preview.y + preview.height + appearance.border.inset());
        try std.testing.expect(bottom < height);
        for (buffer[bottom * width ..]) |pixel| try std.testing.expectEqual(expected, pixel);
    }
}

fn snapshotPixels(window: *gtk.Window, root: *gtk.Widget, comptime width: c_int, comptime height: c_int) ![width * height]u32 {
    root.allocate(width, height, -1, null);
    const snap = gtk.Snapshot.new();
    window.as(gtk.Widget).snapshotChild(root, snap);
    const node = snap.freeToNode() orelse return error.MissingBackdrop;
    defer node.unref();
    var buffer: [width * height]u32 = @splat(0);
    const output = window.as(gtk.Native).getRenderer().?.renderTexture(node, &.{
        .f_origin = .{ .f_x = 0, .f_y = 0 },
        .f_size = .{ .f_width = width, .f_height = height },
    });
    defer output.as(gobject.Object).unref();
    output.download(@ptrCast(&buffer), width * 4);
    return buffer;
}

test "fractional splits remain adjacent at different sizes" {
    for ([_]c_int{ 801, 1279 }) |width| {
        const left = pixels(.{ 0, 0, 0.4, 1 }, width, 500);
        const right = pixels(.{ 0.4, 0, 0.6, 1 }, width, 500);
        try std.testing.expectEqual(left.width, right.x);
        try std.testing.expectEqual(width, left.width + right.width);
    }
}

pub fn navigate(self: *Self, ctx: commands.Context, cmd: commands.Command) !void {
    const panes = self.window.visible();
    if (cmd == .pane_focus and self.window.zoomed) {
        // The server restores the split geometry asynchronously. Don't toggle
        // zoom twice if another direction arrives before the layout update.
        if (self.window.focus_after_unzoom == null) try self.run_ctx.dispatch(ctx, .pane_toggle_zoom);
        self.window.focus_after_unzoom = cmd.pane_focus;
        return;
    }
    const index = self.window.navigationTarget(cmd) orelse return;
    if (cmd == .pane_move or cmd == .pane_swap) {
        if (self.window.scrolling.enabled) {
            self.window.swapColumns(index);
            self.layout(true, false);
            return;
        }
        var origin = ctx;
        origin.other_block_id = panes[index].id;
        return self.run_ctx.dispatch(origin, cmd);
    }
    try self.selectPane(ctx, index);
}

fn selectPane(self: *Self, ctx: commands.Context, index: usize) !void {
    const target = self.slots[index].view orelse return;
    try self.run_ctx.dispatch(ctx, .{ .pane_select = .{ .id = target.block_id } });
    self.focus(index);
    _ = target.asWidget().grabFocus();
}

test "scrolling hints fit reordered columns and retain the offscreen pane's full viewport" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const rect = [4]f64{ 0, 0, 1, 1 };
    const model = try Window.create(alloc, .{ .session_id = "s" }, "w", .{
        .window_id = "w",
        .layers = &.{.{
            .layout = .{ .rect = rect, .split = &.{
                .direction = .vertical,
                .ratio = 0.5,
                .before = .{ .rect = .{ 0, 0, 1, 0.5 }, .block_id = "a" },
                .after = .{ .rect = .{ 0, 0.5, 1, 0.5 }, .block_id = "b" },
            } },
            .blocks = &.{
                .{ .block_id = "a", .creator_name = "com.superlogical.terminal" },
                .{ .block_id = "b", .creator_name = "com.superlogical.terminal" },
            },
        }},
    });
    defer model.unref();
    const area = try Self.new(alloc, undefined, &.{}, model, null);
    const window = gtk.Window.new();
    defer window.destroy();
    window.setChild(area.asWidget());
    const keys = gtk.EventControllerKey.new();
    defer keys.as(gobject.Object).unref();
    area.pickPane();
    try std.testing.expectEqual(1, hintKey(keys, 'j', 0, .{}, area));
    try std.testing.expectEqual(1, area.hints.?.hover);
    try std.testing.expect(area.slots[1].hint.?.as(gtk.Widget).hasCssClass("hovered") != 0);
    try std.testing.expectEqual(0, model.focus_index);
    try std.testing.expectEqual(1, hintKey(keys, 'k', 0, .{}, area));
    try std.testing.expectEqual(0, area.hints.?.hover);
    area.finishPick(null);
    model.scrolling.enabled = true;
    std.mem.swap(Scrolling.Column, &model.scrolling.columns[0], &model.scrolling.columns[1]);
    model.scrolling.column(1).fraction = 2;
    area.setSize(1000, 600);
    const offset = model.scrolling.offset;
    const slot = &area.slots[1];
    const original = slot.goal.content;
    slot.position = original;
    var view: TerminalView = undefined;
    view.viewport = .{ original.width, original.height, 1 };
    view.rendering = false;
    view.selected = false;
    view.trace_frames = false;
    slot.view = &view;
    area.pickPane();
    try std.testing.expect(area.transitioning and area.progress == 0);
    area.layout(false, false);
    const left = slot.goal.content;
    const right = area.slots[0].goal.content;
    try std.testing.expect(left.x > 0 and left.x + left.width < right.x);
    try std.testing.expect(right.x + right.width < area.width and left.height < original.height);
    try std.testing.expect(view.rendering);
    try std.testing.expectEqual(left, slot.preview.?);
    try std.testing.expectEqual(original, slot.position.?);
    try std.testing.expectEqual(original.width, view.viewport[0]);
    for ("hhllh", [_]usize{ 1, 1, 0, 0, 1 }) |key, expected| {
        try std.testing.expectEqual(1, hintKey(keys, key, 0, .{}, area));
        try std.testing.expectEqual(expected, area.hints.?.hover);
        try std.testing.expectEqual(0, model.focus_index);
        try std.testing.expectEqual(left, slot.goal.content);
    }
    try std.testing.expectEqual(1, hintKey(keys, gdk.KEY_Escape, 0, .{}, area));
    try std.testing.expectEqual(0, model.focus_index);
    try std.testing.expect(area.transitioning);
    try std.testing.expectEqual(original, slot.goal.content);
    try std.testing.expectEqual(offset, model.scrolling.offset);
    slot.view = null;
}

test "zoom fills the same area in scrolling and tiled views without resizing the column" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const model = try Window.create(alloc, .{ .session_id = "s" }, "w", .{
        .window_id = "w",
        .zoomed_block_id = "p",
        .layers = &.{.{
            .layout = .{ .rect = .{ 0, 0, 1, 1 }, .block_id = "p" },
            .blocks = &.{.{ .block_id = "p", .creator_name = "com.superlogical.terminal" }},
        }},
    });
    defer model.unref();
    const area = try Self.new(alloc, undefined, &.{}, model, null);
    const window = gtk.Window.new();
    defer window.destroy();
    window.setChild(area.asWidget());
    area.width = 800;
    area.height = 400;
    area.layout(false, false);
    const tiled = area.slots[0].goal;
    model.scrolling.enabled = true;
    model.scrolling.column(0).fraction = 0.25;
    model.scrolling.offset = 120;
    area.layout(false, false);
    try std.testing.expectEqual(tiled, area.slots[0].goal);
    try std.testing.expectEqual(120, model.scrolling.offset);
    model.zoomed = false;
    area.layout(false, false);
    try std.testing.expect(area.slots[0].goal.content.width < tiled.content.width);
    try std.testing.expectEqual(0.25, model.scrolling.column(0).fraction);
}
