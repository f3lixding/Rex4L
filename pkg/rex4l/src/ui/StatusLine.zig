//! The strip reserves one edge. Its session and window lists open over the
//! workspace so expanding it never resizes a PTY.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const glib = @import("glib");
const Style = @import("StatusStyle.zig");
const Overview = @import("SessionPreview.zig");
const Hint = @import("WindowHint.zig");
const Icon = @import("StatusIcon.zig");
const SideStrip = @import("SideStrip.zig").SideStrip;
const MainWindow = @import("application_window.zig").MainWindow;
const Session = @import("../model/Session.zig");
const Window = @import("../model/Window.zig");
const Self = @This();
const preview_limit = 4;
const Drawer = enum { windows, sessions };

win: *MainWindow,
style: Style,
bar: *gtk.Box,
session_toggle: *gtk.Button,
drawer: Drawer = .windows,
row_count: c_int = 0,
session: *gtk.Label,
toggle: *gtk.Button,
preview: *gtk.Box,
panel: *gtk.Box,
scroll: *gtk.ScrolledWindow,
list: *gtk.ListBox,
overview: *gtk.DrawingArea,
pending_g: bool = false,
hint: Hint = .{},
populating: bool = false,
preview_source: c_uint = 0,
dragging: ?struct { token: i64, x: f64, y: f64, moved: bool = false } = null,
compact: bool = false,
// Keep the highlighted identity across a session refresh, even after reorder.
highlight: ?*Window = null,

bindings: []const @import("../keymap.zig").Binding,
menu_keys: @import("TerminalView.zig").MenuKeys = .{},

pub fn init(self: *Self, win: *MainWindow, bindings: []const @import("../keymap.zig").Binding) *gtk.Widget {
    const options = &win.appearance.status_line;
    const position = options.position;
    const side = position == .left or position == .right;
    const workspace = win.overlay.as(gtk.Widget);
    self.* = .{
        .win = win,
        .bindings = bindings,
        .style = Style.init(gobject.ext.as(gtk.Widget, win).getDisplay(), options, win.appearance.window_corner_radius),
        .bar = gtk.Box.new(.horizontal, 0),
        .session_toggle = gtk.Button.new(),
        .session = label(""),
        .toggle = gtk.Button.new(),
        .preview = gtk.Box.new(.horizontal, 1),
        .panel = gtk.Box.new(.horizontal, 0),
        .overview = gtk.DrawingArea.new(),
        .scroll = gtk.ScrolledWindow.new(),
        .list = gtk.ListBox.new(),
    };
    var buf: [1024]u8 = undefined;
    const identity = std.fmt.bufPrintSentinel(&buf, "{s}@{s}", .{ glib.getUserName(), glib.getHostName() }, 0) catch "unknown@unknown";
    const bar = self.bar.as(gtk.Widget);
    bar.addCssClass("rex-status-line");
    bar.addCssClass(@tagName(position));
    bar.setSizeRequest(-1, options.thickness);
    const group = gtk.Box.new(.horizontal, 8);
    group.as(gtk.Widget).addCssClass("session-group");
    const mark = Icon.new(.layers);
    mark.addCssClass("session-mark");
    group.append(mark);
    self.session.as(gtk.Widget).addCssClass("session");
    self.session.setMaxWidthChars(24);
    group.append(self.session.as(gtk.Widget));
    self.session_toggle.setChild(group.as(gtk.Widget));
    self.session_toggle.as(gtk.Widget).setCursorFromName("pointer");
    self.session_toggle.as(gtk.Widget).setFocusOnClick(0);
    self.session_toggle.as(gtk.Widget).setTooltipText("Switch session (leader, then s)");
    _ = gtk.Button.signals.clicked.connect(self.session_toggle, *Self, clicked, self, .{});
    self.bar.append(self.session_toggle.as(gtk.Widget));

    self.toggle.setChild(self.preview.as(gtk.Widget));
    self.toggle.as(gtk.Widget).setCursorFromName("pointer");
    self.toggle.as(gtk.Widget).setFocusOnClick(0);
    self.toggle.as(gtk.Widget).setTooltipText("List windows (leader, then w)");
    _ = gtk.Button.signals.clicked.connect(self.toggle, *Self, clicked, self, .{});
    self.bar.append(self.toggle.as(gtk.Widget));

    const host = gtk.Box.new(.horizontal, 7);
    host.as(gtk.Widget).addCssClass("host");
    host.as(gtk.Widget).setHexpand(1);
    host.as(gtk.Widget).setHalign(.end);
    host.as(gtk.Widget).setTooltipText(identity.ptr);
    host.append(Icon.new(.monitor));
    const user = label(identity);
    user.setEllipsize(.middle);
    user.as(gtk.Widget).addCssClass("identity");
    host.append(user.as(gtk.Widget));
    self.bar.append(host.as(gtk.Widget));

    self.list.setSelectionMode(.browse);
    self.list.setActivateOnSingleClick(1);
    _ = gtk.ListBox.signals.row_activated.connect(self.list, *Self, activateRow, self, .{});
    _ = gtk.ListBox.signals.row_selected.connect(self.list, *Self, rowSelected, self, .{});
    const motion = gtk.EventControllerMotion.new();
    _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Self, hoverRow, self, .{});
    self.list.as(gtk.Widget).addController(motion.as(gtk.EventController));
    self.scroll.setPolicy(.external, .automatic);
    self.scroll.setMaxContentHeight(300);
    self.scroll.setPropagateNaturalHeight(1);
    const viewport = gtk.Viewport.new(null, null);
    viewport.setScrollToFocus(1);
    viewport.setChild(self.list.as(gtk.Widget));
    self.scroll.setChild(viewport.as(gtk.Widget));
    const panel = self.panel.as(gtk.Widget);
    self.panel.append(self.scroll.as(gtk.Widget));
    const overview = self.overview.as(gtk.Widget);
    overview.setHexpand(1);
    overview.setCursorFromName("pointer");
    overview.addCssClass("session-preview");
    self.overview.setDrawFunc(drawOverview, self, null);
    overview.setTooltipText("Click to open · Drag to move · Right-click to zoom · Middle-click to reset");
    const drag = gtk.GestureDrag.new();
    _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Self, dragBegin, self, .{});
    _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Self, dragUpdate, self, .{});
    _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Self, dragEnd, self, .{});
    overview.addController(drag.as(gtk.EventController));
    for ([_]c_uint{ gdk.BUTTON_SECONDARY, gdk.BUTTON_MIDDLE }) |button| {
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(button);
        _ = gtk.GestureClick.signals.pressed.connect(click, *Self, previewPressed, self, .{});
        overview.addController(click.as(gtk.EventController));
    }
    self.panel.append(overview);
    panel.addCssClass("rex-status-list");
    panel.addCssClass(@tagName(position));
    panel.setVisible(0);
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Self, keyPressed, self, .{});
    panel.addController(keys.as(gtk.EventController));
    win.overlay.addOverlay(panel);
    _ = gtk.Overlay.signals.get_child_position.connect(win.overlay, *Self, positionPanel, self, .{});
    const window = gobject.ext.as(gtk.Window, win);
    _ = gobject.Object.signals.notify.connect(window, *Self, sizeChanged, self, .{ .detail = if (side) "default-height" else "default-width" });
    self.refresh();

    const root = gtk.Box.new(if (side) .horizontal else .vertical, 0);
    workspace.setHexpand(1);
    workspace.setVexpand(1);
    root.append(workspace);
    const strip = if (side) SideStrip.new(bar, position == .right) else bar;
    if (position == .left or position == .top) root.prepend(strip) else root.append(strip);
    return root.as(gtk.Widget);
}

pub fn deinit(self: *Self) void {
    self.cancelPreview();
    self.clearHighlight();
    self.style.deinit();
}

fn label(text: [:0]const u8) *gtk.Label {
    const result = gtk.Label.new(text.ptr);
    result.setXalign(0);
    result.setEllipsize(.end);
    return result;
}

// Give space to names before indexes when the strip gets short. The drawer
// always retains the full numbering, even with a compact strip.
fn isCompact(self: *Self) bool {
    const options = &self.win.appearance.status_line;
    var width: c_int = 0;
    var height: c_int = 0;
    gobject.ext.as(gtk.Window, self.win).getDefaultSize(&width, &height);
    const length = switch (options.position) {
        .top, .bottom => width,
        .left, .right => height,
    };
    return length > 0 and length < 48 * options.font_size;
}

fn sizeChanged(_: *gtk.Window, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
    if (self.compact != self.isCompact()) self.refresh();
}

fn entry(name: [:0]const u8, index: usize, active: bool, location: enum { compact, strip, drawer }) *gtk.Widget {
    var buf: [32]u8 = undefined;
    const number = std.fmt.bufPrintSentinel(&buf, "{d:0>2}", .{index + 1}, 0) catch unreachable;
    return labeledEntry(name, number, active, location == .drawer, location == .compact);
}

fn labeledEntry(name: [:0]const u8, number: [:0]const u8, active: bool, drawer: bool, compact: bool) *gtk.Widget {
    const box = gtk.Box.new(.horizontal, if (!drawer and !compact) 7 else 12);
    box.as(gtk.Widget).addCssClass("window");
    if (active) box.as(gtk.Widget).addCssClass("active");
    if (!compact) {
        const badge = gtk.Label.new(number.ptr).as(gtk.Widget);
        badge.addCssClass("index");
        box.append(badge);
    }
    const title = label(name);
    title.setMaxWidthChars(if (drawer) 36 else 18);
    title.as(gtk.Widget).setHexpand(@intFromBool(drawer));
    box.append(title.as(gtk.Widget));
    if (active and drawer) {
        const current = gtk.Label.new("Current").as(gtk.Widget);
        current.addCssClass("current");
        box.append(current);
    }
    return box.as(gtk.Widget);
}

fn currentSession(self: *Self) ?*const Session {
    const active = self.win.state.active_window orelse return null;
    return self.win.state.sessionById(active.session_id);
}

fn clearHighlight(self: *Self) void {
    if (self.highlight) |window| window.unref();
    self.highlight = null;
}

pub fn refresh(self: *Self) void {
    self.compact = self.isCompact();
    const bar = self.bar.as(gtk.Widget);
    if (self.compact) bar.addCssClass("compact") else bar.removeCssClass("compact");
    while (self.preview.as(gtk.Widget).getFirstChild()) |child| self.preview.remove(child);
    const session = self.currentSession() orelse {
        self.close();
        self.session_toggle.as(gtk.Widget).setVisible(0);
        self.toggle.as(gtk.Widget).setVisible(0);
        return;
    };
    self.session_toggle.as(gtk.Widget).setVisible(1);
    self.session.as(gtk.Widget).setTooltipText(session.label.ptr);
    self.session.setText(if (session.label.len == 0) "Unnamed session" else session.label.ptr);
    self.toggle.as(gtk.Widget).setVisible(1);
    const divider = gtk.Separator.new(.vertical).as(gtk.Widget);
    divider.addCssClass("divider");
    divider.setValign(.center);
    self.preview.append(divider);
    const windows = session.windows.items;
    const count = @min(preview_limit, windows.len);
    var active_visible = false;
    for (windows[0..count], 0..) |window, i| {
        const active = window == self.win.state.active_window;
        active_visible = active_visible or active;
        self.preview.append(entry(window.window_label, i, active, if (self.compact) .compact else .strip));
    }
    const all = gtk.Box.new(.horizontal, 6);
    all.as(gtk.Widget).addCssClass("all-windows");
    if (windows.len > count) {
        if (!active_visible) all.as(gtk.Widget).addCssClass("active");
        var buf: [32]u8 = undefined;
        const more = std.fmt.bufPrintSentinel(&buf, "+{d}", .{windows.len - count}, 0) catch unreachable;
        const overflow = gtk.Label.new(more.ptr).as(gtk.Widget);
        overflow.addCssClass("overflow");
        all.append(overflow);
    }
    all.append(Icon.new(.grid));
    self.preview.append(all.as(gtk.Widget));
    if (self.expanded()) self.populate(session);
}

fn expanded(self: *Self) bool {
    return self.panel.as(gtk.Widget).getVisible() != 0;
}

pub fn open(self: *Self) void {
    self.showDrawer(.windows);
}

pub fn showDrawer(self: *Self, drawer: Drawer) void {
    const session = self.currentSession() orelse return;
    if (self.expanded()) {
        self.clearHighlight();
        self.drawerButton().as(gtk.Widget).removeCssClass("expanded");
    } else if (self.win.layout.as(gtk.Widget).getSensitive() == 0) return;
    self.cancelPreview();
    self.drawer = drawer;
    self.menu_keys = .{};
    self.pending_g = false;
    const sessions = drawer == .sessions;
    const panel = self.panel.as(gtk.Widget);
    panel.setHalign(.fill);
    panel.setValign(.fill);
    self.overview.as(gtk.Widget).setVisible(1);
    self.scroll.as(gtk.Widget).setSizeRequest(if (sessions) 210 else 320, -1);
    panel.setVisible(1);
    self.win.layout.as(gtk.Widget).setSensitive(0);
    self.drawerButton().as(gtk.Widget).addCssClass("expanded");
    self.populate(session);
}

fn populate(self: *Self, session: *const Session) void {
    self.populating = true;
    // Rows follow the same server order as Session.target(.index). Refresh
    // them on reconciliation rather than keeping pointers into old snapshots.
    self.list.setHeaderFunc(null, null, null);
    while (self.list.getRowAtIndex(0)) |row| self.list.remove(row.as(gtk.Widget));
    const active = self.win.state.active_window.?;
    var selected: c_int = 0;
    if (self.drawer == .sessions) {
        var index: usize = 0;
        var highlighted: ?c_int = null;
        for (self.win.state.sessions.items) |item| {
            if (item.windows.items.len == 0) continue;
            const current = std.mem.eql(u8, item.id, session.id);
            if (current) selected = @intCast(index);
            if (self.highlight) |old| {
                if (std.mem.eql(u8, item.id, old.session_id)) highlighted = @intCast(index);
            }
            self.list.append(entry(if (item.label.len == 0) "Unnamed session" else item.label, index, current, .drawer));
            index += 1;
        }
        self.row_count = @intCast(index);
        selected = highlighted orelse selected;
    } else {
        const total = self.windowCount();
        var highlighted: ?c_int = null;
        var i: usize = 0;
        for (self.win.state.sessions.items) |item| {
            for (item.windows.items, 0..) |window, local| {
                if (window == active) selected = @intCast(i);
                if (self.highlight) |old| {
                    if (std.mem.eql(u8, old.session_id, item.id) and std.mem.eql(u8, old.window_id, window.window_id)) highlighted = @intCast(i);
                }
                var buf: Hint.Buffer = undefined;
                const line = gtk.Box.new(.horizontal, 6);
                line.append(gtk.Label.new(if (local + 1 == item.windows.items.len) "  └─" else "  ├─").as(gtk.Widget));
                line.append(labeledEntry(window.window_label, Hint.label(i, total, &buf), window == active, true, false));
                self.list.append(line.as(gtk.Widget));
                i += 1;
            }
        }
        self.row_count = @intCast(i);
        self.list.setHeaderFunc(windowHeader, self, null);
        selected = highlighted orelse selected;
    }
    self.focusRow(selected);
    self.populating = false;
    self.updateHighlight(selected);
}

fn drawerButton(self: *Self) *gtk.Button {
    return if (self.drawer == .sessions) self.session_toggle else self.toggle;
}

// Match the session chooser's filtering and use the first window as its target.
fn sessionAt(self: *Self, index: usize) ?*const Session {
    var i: usize = 0;
    for (self.win.state.sessions.items) |*item| {
        if (item.windows.items.len == 0) continue;
        if (i == index) return item;
        i += 1;
    }
    return null;
}

fn windowCount(self: *Self) usize {
    var total: usize = 0;
    for (self.win.state.sessions.items) |item| total += item.windows.items.len;
    return total;
}

fn windowAt(self: *Self, index: usize) ?*Window {
    var remaining = index;
    for (self.win.state.sessions.items) |item| {
        if (remaining < item.windows.items.len) return item.windows.items[remaining];
        remaining -= item.windows.items.len;
    }
    return null;
}

fn windowHeader(row: *gtk.ListBoxRow, _: ?*gtk.ListBoxRow, data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data.?));
    const window = self.windowAt(@intCast(row.getIndex())) orelse return;
    const session = self.win.state.sessionById(window.session_id) orelse return;
    if (session.windows.items[0] != window) return;
    const heading = label(if (session.label.len == 0) "Unnamed session" else session.label).as(gtk.Widget);
    heading.addCssClass("heading");
    heading.setMarginTop(8);
    heading.setMarginStart(6);
    row.setHeader(heading);
}

fn stepRow(self: *Self, index: c_int) void {
    // GTK list children include session headers, not just selectable rows.
    if (self.row_count > 0) self.focusRow(@mod(index, self.row_count));
}

fn focusRow(self: *Self, index: c_int) void {
    if (index < 0) return;
    const row = self.list.getRowAtIndex(index) orelse return;
    self.list.selectRow(row);
    _ = row.as(gtk.Widget).grabFocus();
}

fn rowSelected(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Self) callconv(.c) void {
    if (self.populating or row == null) return;
    self.updateHighlight(row.?.getIndex());
}

fn hoverRow(_: *gtk.EventControllerMotion, _: f64, y: f64, self: *Self) callconv(.c) void {
    const row = self.list.getRowAtY(@intFromFloat(y)) orelse return;
    if (row != self.list.getSelectedRow()) self.focusRow(row.getIndex());
}

fn updateHighlight(self: *Self, index: c_int) void {
    self.hint.len = 0;
    const next = switch (self.drawer) {
        .windows => (self.windowAt(@intCast(index)) orelse return).ref(),
        .sessions => (self.sessionAt(@intCast(index)) orelse return).windows.items[0].ref(),
    };
    if (self.highlight) |old| old.unref();
    self.highlight = next;
    self.overview.as(gtk.Widget).queueDraw();
}

fn positionPanel(overlay: *gtk.Overlay, child: *gtk.Widget, rect: *gdk.Rectangle, self: *Self) callconv(.c) c_int {
    if (child != self.panel.as(gtk.Widget)) return 0;
    const workspace = overlay.as(gtk.Widget);
    const width = workspace.getWidth();
    const height = workspace.getHeight();
    const w = @min(width, 1100);
    const h = @min(height, std.math.clamp(@divTrunc(height * 2, 3), 260, 580));
    const edge = self.win.appearance.status_line.position;
    rect.* = .{
        .f_x = if (edge == .right) width - w else 0,
        .f_y = if (edge == .bottom or edge == .left) height - h else 0,
        .f_width = w,
        .f_height = h,
    };
    return 1;
}

// Coalesce bursts of output from all windows in this session. Navigating
// the list always redraws immediately, independently of this timer.
pub fn paneChanged(self: *Self, window: *Window) void {
    if (self.preview_source != 0) return;
    const highlight = self.highlight orelse return;
    if (self.drawer == .windows and highlight != window) return;
    if (!std.mem.eql(u8, highlight.session_id, window.session_id)) return;
    self.preview_source = glib.timeoutAdd(150, redrawPreview, self);
}

fn redrawPreview(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Self = @ptrCast(@alignCast(data.?));
    self.preview_source = 0;
    self.overview.as(gtk.Widget).queueDraw();
    return 0;
}

fn cancelPreview(self: *Self) void {
    if (self.preview_source != 0) _ = glib.Source.remove(self.preview_source);
    self.preview_source = 0;
}

fn previewWindows(self: *Self) ?Overview.Windows {
    if (!self.expanded()) return null;
    const highlight = self.highlight orelse return null;
    const session = self.win.state.sessionById(highlight.session_id) orelse return null;
    const items = session.windows.items;
    if (self.drawer == .sessions) return .{ .items = items, .first = 0, .total = items.len };
    const row = self.list.getSelectedRow() orelse return null;
    for (items, 0..) |window, i| {
        if (window == highlight) return .{ .items = items[i..][0..1], .first = @intCast(row.getIndex()), .total = self.windowCount() };
    }
    return null;
}

fn drawOverview(_: *gtk.DrawingArea, cr: *@import("cairo").Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data.?));
    const windows = self.previewWindows() orelse return;
    Overview.draw(cr, width, height, windows, self.win.state.active_window, &self.win.appearance.status_line, self.hint.prefix());
}

fn previewCanvas(self: *Self) ?Overview.Canvas {
    const windows = self.previewWindows() orelse return null;
    const widget = self.overview.as(gtk.Widget);
    return Overview.Canvas.init(widget.getWidth(), widget.getHeight(), windows.items);
}

fn previewPressed(click: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Self) callconv(.c) void {
    const canvas = self.previewCanvas() orelse return;
    if (click.as(gtk.GestureSingle).getButton() == gdk.BUTTON_MIDDLE) {
        for (canvas.items) |window| window.canvas = .{};
    } else {
        const state = &canvas.items[canvas.hit(x, y) orelse return].canvas;
        state.zoom = if (state.zoom >= 4) 0.5 else state.zoom * 2;
        state.raised = glib.getMonotonicTime();
    }
    self.overview.as(gtk.Widget).queueDraw();
}

fn dragBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *Self) callconv(.c) void {
    self.dragging = null;
    const canvas = self.previewCanvas() orelse return;
    const i = canvas.hit(x, y) orelse return;
    const r = canvas.rect(i);
    const token = glib.getMonotonicTime();
    canvas.items[i].canvas.raised = token;
    self.dragging = .{ .token = token, .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

fn dragUpdate(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *Self) callconv(.c) void {
    const drag = self.dragging orelse return;
    if (!drag.moved and @abs(dx) < 4 and @abs(dy) < 4) return;
    const canvas = self.previewCanvas() orelse return;
    const state = &canvas.items[canvas.front orelse return].canvas;
    if (state.raised != drag.token) return;
    self.dragging.?.moved = true;
    state.center = .{ std.math.clamp((drag.x + dx) / canvas.width, 0, 1), std.math.clamp((drag.y + dy) / canvas.height, 0, 1) };
    self.overview.as(gtk.Widget).queueDraw();
}

fn dragEnd(gesture: *gtk.GestureDrag, dx: f64, dy: f64, self: *Self) callconv(.c) void {
    dragUpdate(gesture, dx, dy, self);
    const drag = self.dragging orelse return;
    self.dragging = null;
    if (drag.moved) return;
    const canvas = self.previewCanvas() orelse return;
    const window = canvas.items[canvas.front orelse return];
    if (window.canvas.raised == drag.token) self.activatePreview(window);
}

fn activatePreview(self: *Self, window: *Window) void {
    self.close();
    if (self.win.state.active_window != window) self.win.openWindow(window, true) catch |err| self.win.showError(err);
}

fn close(self: *Self) void {
    if (!self.expanded()) return;
    self.drawerButton().as(gtk.Widget).removeCssClass("expanded");
    self.dragging = null;
    self.cancelPreview();
    self.panel.as(gtk.Widget).setVisible(0);
    self.clearHighlight();
    self.win.layout.as(gtk.Widget).setSensitive(1);
    self.win.focusContent();
}

fn clicked(button: *gtk.Button, self: *Self) callconv(.c) void {
    if (self.expanded() and self.drawerButton() == button) return self.close();
    self.showDrawer(if (button == self.session_toggle) .sessions else .windows);
}

fn activateRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Self) callconv(.c) void {
    const index = row.getIndex();
    if (index < 0) return;
    if (self.drawer == .windows) return self.activatePreview(self.windowAt(@intCast(index)) orelse return);
    self.close();
    const target = self.sessionAt(@intCast(index)) orelse return;
    if (target == self.currentSession()) return;
    self.win.selectSession(.{ .id = target.id }) catch |err| self.win.showError(err);
}

fn keyPressed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, self: *Self) callconv(.c) c_int {
    return self.handleKey(key, mods);
}

pub fn handleKey(self: *Self, key: c_uint, mods: gdk.ModifierType) c_int {
    switch (self.menu_keys.press(self.bindings, key, mods)) {
        .exit => {
            self.close();
            return 1;
        },
        .pending => return 1,
        .pass => {},
    }
    if (mods.control_mask or mods.alt_mask or mods.super_mask or mods.meta_mask) return 0;
    const row = self.list.getSelectedRow() orelse return 0;
    const g = self.pending_g;
    self.pending_g = false;
    if (self.previewWindows()) |windows| {
        const cp = gdk.keyvalToUnicode(key);
        if (key == gdk.KEY_BackSpace and self.hint.len != 0) {
            self.hint.len -= 1;
            self.overview.as(gtk.Widget).queueDraw();
            return 1;
        }
        if (Hint.accepts(cp)) {
            if (self.hint.press(@intCast(cp), windows.total)) |index| {
                const target = if (self.drawer == .windows) self.windowAt(index) orelse return 1 else windows.items[index];
                self.activatePreview(target);
            } else self.overview.as(gtk.Widget).queueDraw();
            return 1;
        }
        if (self.hint.len != 0 and cp != 0) {
            self.hint.len = 0;
            self.overview.as(gtk.Widget).queueDraw();
        }
    }
    switch (key) {
        gdk.KEY_q => self.close(),
        gdk.KEY_g => if (g) self.focusRow(0) else {
            self.pending_g = true;
        },
        gdk.KEY_Home => self.focusRow(0),
        gdk.KEY_G, gdk.KEY_End => self.focusRow(self.row_count - 1),
        gdk.KEY_j => self.stepRow(row.getIndex() + 1),
        gdk.KEY_k => self.stepRow(row.getIndex() - 1),
        gdk.KEY_Return, gdk.KEY_KP_Enter => activateRow(self.list, row, self),
        else => return 0,
    }
    return 1;
}
