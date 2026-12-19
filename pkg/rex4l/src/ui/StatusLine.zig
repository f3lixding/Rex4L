//! The strip reserves one edge. Its session and window lists open over the
//! workspace so expanding it never resizes a PTY.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const glib = @import("glib");
const Style = @import("StatusStyle.zig");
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
session: *gtk.Label,
toggle: *gtk.Button,
preview: *gtk.Box,
scroll: *gtk.ScrolledWindow,
list: *gtk.ListBox,
compact: bool = false,
// Keep the highlighted identity across a session refresh, even after reorder.
highlight: ?*Window = null,

pub fn init(self: *Self, win: *MainWindow) *gtk.Widget {
    const options = &win.appearance.status_line;
    const position = options.position;
    const side = position == .left or position == .right;
    const workspace = win.overlay.as(gtk.Widget);
    self.* = .{
        .win = win,
        .style = Style.init(gobject.ext.as(gtk.Widget, win).getDisplay(), options),
        .bar = gtk.Box.new(.horizontal, 0),
        .session_toggle = gtk.Button.new(),
        .session = label(""),
        .toggle = gtk.Button.new(),
        .preview = gtk.Box.new(.horizontal, 1),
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
    self.session_toggle.as(gtk.Widget).setTooltipText("Switch session");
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
    self.scroll.setPolicy(.never, .automatic);
    self.scroll.setMaxContentHeight(300);
    self.scroll.setPropagateNaturalHeight(1);
    const viewport = gtk.Viewport.new(null, null);
    viewport.setScrollToFocus(1);
    viewport.setChild(self.list.as(gtk.Widget));
    self.scroll.setChild(viewport.as(gtk.Widget));
    const panel = self.scroll.as(gtk.Widget);
    panel.addCssClass("rex-status-list");
    panel.addCssClass(@tagName(position));
    // Anchor the drawer to the session end of the strip, even when rotated.
    panel.setHalign(if (position == .right) .end else .start);
    panel.setValign(if (position == .top or position == .right) .start else .end);
    panel.setSizeRequest(320, -1);
    panel.setVisible(0);
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Self, keyPressed, self, .{});
    panel.addController(keys.as(gtk.EventController));
    win.overlay.addOverlay(panel);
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
    const box = gtk.Box.new(.horizontal, if (location == .strip) 7 else 12);
    box.as(gtk.Widget).addCssClass("window");
    if (active) box.as(gtk.Widget).addCssClass("active");
    if (location != .compact) {
        var buf: [32]u8 = undefined;
        const number = std.fmt.bufPrintSentinel(&buf, "{d:0>2}", .{index + 1}, 0) catch unreachable;
        const badge = gtk.Label.new(number.ptr).as(gtk.Widget);
        badge.addCssClass("index");
        box.append(badge);
    }
    const title = label(name);
    title.setMaxWidthChars(if (location == .drawer) 36 else 18);
    title.as(gtk.Widget).setHexpand(@intFromBool(location == .drawer));
    box.append(title.as(gtk.Widget));
    if (active and location == .drawer) {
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
    return self.scroll.as(gtk.Widget).getVisible() != 0;
}

pub fn open(self: *Self) void {
    self.showDrawer(.windows);
}

fn showDrawer(self: *Self, drawer: Drawer) void {
    const session = self.currentSession() orelse return;
    if (self.expanded()) {
        self.clearHighlight();
        self.drawerButton().as(gtk.Widget).removeCssClass("expanded");
    } else if (self.win.layout.as(gtk.Widget).getSensitive() == 0) return;
    self.drawer = drawer;
    self.win.layout.as(gtk.Widget).setSensitive(0);
    self.drawerButton().as(gtk.Widget).addCssClass("expanded");
    self.scroll.as(gtk.Widget).setVisible(1);
    self.populate(session);
}

fn populate(self: *Self, session: *const Session) void {
    // Rows follow the same server order as Session.target(.index). Refresh
    // them on reconciliation rather than keeping pointers into old snapshots.
    while (self.list.getRowAtIndex(0)) |row| self.list.remove(row.as(gtk.Widget));
    const active = self.win.state.active_window orelse return;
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
        selected = highlighted orelse selected;
    } else {
        const target = if (self.highlight) |old| session.find(old.window_id) orelse active else active;
        for (session.windows.items, 0..) |window, i| {
            if (window == target) selected = @intCast(i);
            self.list.append(entry(window.window_label, i, window == active, .drawer));
        }
    }
    self.focusRow(selected);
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

fn focusRow(self: *Self, index: c_int) void {
    if (index < 0) return;
    const row = self.list.getRowAtIndex(index) orelse return;
    const next = switch (self.drawer) {
        .windows => (self.currentSession() orelse return).windows.items[@intCast(index)].ref(),
        .sessions => (self.sessionAt(@intCast(index)) orelse return).windows.items[0].ref(),
    };
    if (self.highlight) |old| old.unref();
    self.highlight = next;
    self.list.selectRow(row);
    _ = row.as(gtk.Widget).grabFocus();
}

fn close(self: *Self) void {
    if (!self.expanded()) return;
    self.drawerButton().as(gtk.Widget).removeCssClass("expanded");
    self.scroll.as(gtk.Widget).setVisible(0);
    self.clearHighlight();
    self.win.layout.as(gtk.Widget).setSensitive(1);
    self.win.focusTerminal();
}

fn clicked(button: *gtk.Button, self: *Self) callconv(.c) void {
    if (self.expanded() and self.drawerButton() == button) return self.close();
    self.showDrawer(if (button == self.session_toggle) .sessions else .windows);
}

fn activateRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Self) callconv(.c) void {
    const index = row.getIndex();
    if (index < 0) return;
    self.close();
    if (self.drawer == .sessions) {
        const target = self.sessionAt(@intCast(index)) orelse return;
        if (target == self.currentSession()) return;
        self.win.selectSession(.{ .id = target.id }) catch |err| self.win.showError(err);
    } else self.win.selectWindow(.{ .index = @intCast(index) }) catch |err| self.win.showError(err);
}

fn keyPressed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, self: *Self) callconv(.c) c_int {
    if (key == gdk.KEY_Escape) {
        self.close();
        return 1;
    }
    if (mods.control_mask or mods.alt_mask or mods.super_mask or mods.meta_mask) return 0;
    const row = self.list.getSelectedRow() orelse return 0;
    switch (key) {
        gdk.KEY_j, gdk.KEY_Down => self.focusRow(row.getIndex() + 1),
        gdk.KEY_k, gdk.KEY_Up => self.focusRow(row.getIndex() - 1),
        gdk.KEY_Return, gdk.KEY_KP_Enter => activateRow(self.list, row, self),
        else => return 0,
    }
    return 1;
}
