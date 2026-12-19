//! Presentation only. Buttons carry IDs, not pointers into a model snapshot.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const AppState = @import("../model/AppState.zig");
const Window = @import("../model/Window.zig");
const Self = @This();

widget: *gtk.Widget,
rows: ?*WindowRow = null,

pub const Activate = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, []const u8, []const u8) void,
};

const WindowRow = struct {
    session_id: []const u8,
    window_id: []const u8,
    next: ?*WindowRow,
    button: *gtk.Button,
    activate: Activate,
    arena: std.heap.ArenaAllocator,
};

pub fn setActive(self: Self, window: ?*const Window) void {
    var rows = self.rows;
    while (rows) |row| : (rows = row.next) {
        const active = if (window) |w| std.mem.eql(u8, w.session_id, row.session_id) and std.mem.eql(u8, w.window_id, row.window_id) else false;
        const button = row.button.as(gtk.Widget);
        if (active) button.addCssClass("active") else button.removeCssClass("active");
    }
}

/// Returns a session picker with one owned GTK reference.
pub fn new(state: *const AppState, activate: Activate) !Self {
    const scroll = gtk.ScrolledWindow.new();
    const widget = scroll.as(gtk.Widget);
    const object = widget.as(gobject.Object);
    _ = object.refSink();
    errdefer object.unref();
    widget.setSizeRequest(220, -1);
    widget.setVexpand(1);
    widget.addCssClass("rex-session-picker");
    scroll.setPolicy(.never, .automatic);

    const groups = gtk.Box.new(.vertical, 6);
    const group_widget = groups.as(gtk.Widget);
    group_widget.addCssClass("sessions");
    scroll.setChild(group_widget);

    var picker = Self{ .widget = widget };
    if (state.sessions.items.len == 0) appendMessage(groups, "No sessions on this Rex server.");
    for (state.sessions.items) |session| {
        const group = gtk.Expander.new(if (session.label.len == 0) "Unnamed session" else session.label.ptr);
        group.as(gtk.Widget).addCssClass("session");
        group.setExpanded(1);
        groups.append(group.as(gtk.Widget));
        const rows = gtk.Box.new(.vertical, 0);
        group.setChild(rows.as(gtk.Widget));
        if (session.windows.items.len == 0) appendMessage(rows, if (session.load_failed) "Could not load windows" else "No windows");
        for (session.windows.items, 0..) |window, index| try picker.appendWindow(state.alloc, rows, window, index, activate);
    }
    picker.setActive(state.active_window);
    return picker;
}

fn appendMessage(box: *gtk.Box, text: [*:0]const u8) void {
    const label = gtk.Label.new(text);
    label.setXalign(0);
    label.setWrap(1);
    label.as(gtk.Widget).addCssClass("empty");
    box.append(label.as(gtk.Widget));
}

fn appendWindow(self: *Self, alloc: std.mem.Allocator, rows: *gtk.Box, window: *const Window, index: usize, activate: Activate) !void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const row = try a.create(WindowRow);
    const session_id = try a.dupe(u8, window.session_id);
    const window_id = try a.dupe(u8, window.window_id);
    const button = gtk.Button.new();
    button.as(gtk.Widget).addCssClass("window");
    const content = gtk.Box.new(.horizontal, 12);
    var buf: [32]u8 = undefined;
    const number = std.fmt.bufPrintSentinel(&buf, "{d:0>2}", .{index + 1}, 0) catch unreachable;
    const badge = gtk.Label.new(number.ptr).as(gtk.Widget);
    badge.addCssClass("index");
    content.append(badge);
    const label = gtk.Label.new(window.window_label.ptr);
    label.setXalign(0);
    label.setEllipsize(.end);
    content.append(label.as(gtk.Widget));
    button.setChild(content.as(gtk.Widget));
    row.* = .{ .session_id = session_id, .window_id = window_id, .button = button, .activate = activate, .next = self.rows, .arena = arena };
    self.rows = row;
    button.as(gobject.Object).setDataFull("rex4l-window-row", row, destroyRow);
    _ = gtk.Button.signals.clicked.connect(button, *WindowRow, clicked, row, .{});
    rows.append(button.as(gtk.Widget));
}

fn clicked(_: *gtk.Button, row: *WindowRow) callconv(.c) void {
    row.activate.callback(row.activate.context, row.session_id, row.window_id);
}

fn destroyRow(data: ?*anyopaque) callconv(.c) void {
    const row: *WindowRow = @ptrCast(@alignCast(data orelse return));
    var arena = row.arena;
    arena.deinit();
}
