//! The compact line owns a fixed strip below the workspace. Its window list
//! overlays the bottom of the workspace so expanding it never resizes a PTY.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const MainWindow = @import("application_window.zig").MainWindow;
const Session = @import("../model/Session.zig");
const Window = @import("../model/Window.zig");
const Self = @This();
const preview_limit = 4;

win: *MainWindow,
bar: *gtk.Box,
session: *gtk.Label,
toggle: *gtk.Button,
preview: *gtk.Box,
scroll: *gtk.ScrolledWindow,
list: *gtk.ListBox,
// Keep the highlighted identity across a session refresh, even after reorder.
highlight: ?*Window = null,

pub fn init(self: *Self, win: *MainWindow) void {
    self.* = .{
        .win = win,
        .bar = gtk.Box.new(.horizontal, 12),
        .session = label(""),
        .toggle = gtk.Button.new(),
        .preview = gtk.Box.new(.horizontal, 10),
        .scroll = gtk.ScrolledWindow.new(),
        .list = gtk.ListBox.new(),
    };
    var buf: [1024]u8 = undefined;
    const identity = std.fmt.bufPrintSentinel(&buf, "{s}@{s}", .{ glib.getUserName(), glib.getHostName() }, 0) catch "unknown@unknown";
    self.bar.append(label(identity).as(gtk.Widget));
    self.bar.append(self.session.as(gtk.Widget));
    self.toggle.setChild(self.preview.as(gtk.Widget));
    self.toggle.as(gtk.Widget).setFocusOnClick(0);
    self.toggle.as(gtk.Widget).setTooltipText("List windows (leader, then w)");
    _ = gtk.Button.signals.clicked.connect(self.toggle, *Self, clicked, self, .{});
    self.bar.append(self.toggle.as(gtk.Widget));

    self.list.setSelectionMode(.browse);
    self.list.setActivateOnSingleClick(1);
    _ = gtk.ListBox.signals.row_activated.connect(self.list, *Self, activateRow, self, .{});
    self.scroll.setPolicy(.never, .automatic);
    self.scroll.setMaxContentHeight(240);
    self.scroll.setPropagateNaturalHeight(1);
    const viewport = gtk.Viewport.new(null, null);
    viewport.setScrollToFocus(1);
    viewport.setChild(self.list.as(gtk.Widget));
    self.scroll.setChild(viewport.as(gtk.Widget));
    const panel = self.scroll.as(gtk.Widget);
    panel.setValign(.end);
    panel.setVisible(0);
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Self, keyPressed, self, .{});
    panel.addController(keys.as(gtk.EventController));
    win.overlay.addOverlay(panel);
    self.refresh();
}

fn label(text: [:0]const u8) *gtk.Label {
    const result = gtk.Label.new(text.ptr);
    result.setXalign(0);
    result.setEllipsize(.end);
    return result;
}

fn windowEntry(window: *Window, index: usize, active: bool) *gtk.Widget {
    const box = gtk.Box.new(.horizontal, 2);
    var buf: [32]u8 = undefined;
    const number = std.fmt.bufPrintSentinel(&buf, "{d}:", .{index + 1}, 0) catch unreachable;
    box.append(gtk.Label.new(number.ptr).as(gtk.Widget));
    box.append(label(window.window_label).as(gtk.Widget));
    if (active) box.append(gtk.Label.new("*").as(gtk.Widget));
    return box.as(gtk.Widget);
}

fn currentSession(self: *Self) ?*const Session {
    const active = self.win.state.active_window orelse return null;
    return self.win.state.sessionById(active.session_id);
}

pub fn clearHighlight(self: *Self) void {
    if (self.highlight) |window| window.unref();
    self.highlight = null;
}

pub fn refresh(self: *Self) void {
    while (self.preview.as(gtk.Widget).getFirstChild()) |child| self.preview.remove(child);
    const session = self.currentSession() orelse {
        self.close();
        self.session.setText("");
        self.toggle.as(gtk.Widget).setVisible(0);
        return;
    };
    self.session.setText(if (session.label.len == 0) "Unnamed session" else session.label.ptr);
    self.toggle.as(gtk.Widget).setVisible(1);
    const windows = session.windows.items;
    const count = @min(preview_limit, windows.len);
    for (windows[0..count], 0..) |window, i| {
        self.preview.append(windowEntry(window, i, window == self.win.state.active_window));
    }
    if (windows.len > count) {
        var buf: [32]u8 = undefined;
        const more = std.fmt.bufPrintSentinel(&buf, "+{d}", .{windows.len - count}, 0) catch unreachable;
        self.preview.append(gtk.Label.new(more.ptr).as(gtk.Widget));
    }
    if (self.expanded()) self.populate(session);
}

fn expanded(self: *Self) bool {
    return self.scroll.as(gtk.Widget).getVisible() != 0;
}

pub fn open(self: *Self) void {
    if (self.win.layout.as(gtk.Widget).getSensitive() == 0) return;
    const session = self.currentSession() orelse return;
    self.win.layout.as(gtk.Widget).setSensitive(0);
    self.scroll.as(gtk.Widget).setVisible(1);
    self.populate(session);
}

fn populate(self: *Self, session: *const Session) void {
    // Rows follow the same server order as Session.target(.index). Refresh
    // them on reconciliation rather than keeping pointers into old snapshots.
    while (self.list.getRowAtIndex(0)) |row| self.list.remove(row.as(gtk.Widget));
    const active = self.win.state.active_window orelse return;
    const target = if (self.highlight) |old| session.find(old.window_id) orelse active else active;
    var selected: c_int = 0;
    for (session.windows.items, 0..) |window, i| {
        if (window == target) selected = @intCast(i);
        self.list.append(windowEntry(window, i, window == self.win.state.active_window));
    }
    self.focusRow(selected);
}

fn focusRow(self: *Self, index: c_int) void {
    if (index < 0) return;
    const row = self.list.getRowAtIndex(index) orelse return;
    const session = self.currentSession() orelse return;
    const next = session.windows.items[@intCast(index)].ref();
    if (self.highlight) |old| old.unref();
    self.highlight = next;
    self.list.selectRow(row);
    _ = row.as(gtk.Widget).grabFocus();
}

fn close(self: *Self) void {
    if (!self.expanded()) return;
    self.scroll.as(gtk.Widget).setVisible(0);
    self.clearHighlight();
    self.win.layout.as(gtk.Widget).setSensitive(1);
    self.win.focusTerminal();
}

fn clicked(_: *gtk.Button, self: *Self) callconv(.c) void {
    if (self.expanded()) self.close() else self.open();
}

fn activateRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Self) callconv(.c) void {
    const index = row.getIndex();
    if (index < 0) return;
    self.close();
    self.win.selectWindow(.{ .index = @intCast(index) }) catch |err| self.win.showError(err);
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
