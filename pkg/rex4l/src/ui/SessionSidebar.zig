//! Collapsible session groups and locally selectable Rex windows.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const SessionModel = @import("../rex/root.zig").SessionOverview;
const Self = @This();
const Pane = @import("TerminalArea.zig").Pane;
const View = @import("../rex/root.zig").protocol.View;

widget: *gtk.Widget,
initial_window: ?*const WindowRow = null,
windows: ?*WindowRow,

pub const Activate = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, *const WindowRow) void,
};

pub const WindowRow = struct {
    session_id: []const u8,
    window_id: []const u8,
    session_label: [:0]const u8 = "",
    window_label: [:0]const u8 = "",
    next: ?*WindowRow = null,
    area: ?*@import("TerminalArea.zig") = null,
    subscribed: []bool,
    retry_stream: []bool,
    renew_ownership: bool = false,
    closed: []bool,
    replicas: []?*@import("Replica.zig"),
    panes: []const Pane,
    visible_count: usize,
    focus_index: usize,
    scrolling: @import("Scrolling.zig"),
    button: *gtk.Button,
    activate: Activate,
    arena: std.heap.ArenaAllocator,

    pub fn setActive(self: *const WindowRow, active: bool) void {
        const widget = self.button.as(gtk.Widget);
        if (active) widget.addCssClass("suggested-action") else widget.removeCssClass("suggested-action");
    }
};

/// Returns a sidebar with one owned GTK reference. The parent can release
/// that reference after appending `widget` to its layout.
pub fn new(alloc: std.mem.Allocator, model: SessionModel, activate: Activate, previous: ?*const WindowRow) !Self {
    const scroll = gtk.ScrolledWindow.new();
    const widget = scroll.as(gtk.Widget);
    const object = widget.as(gobject.Object);
    _ = object.refSink();
    errdefer object.unref();
    widget.setSizeRequest(220, -1);
    widget.setVexpand(1);
    widget.addCssClass("sidebar");
    scroll.setPolicy(.never, .automatic);

    const groups = gtk.Box.new(.vertical, 6);
    const group_widget = groups.as(gtk.Widget);
    group_widget.setMarginStart(8);
    group_widget.setMarginEnd(8);
    group_widget.setMarginTop(8);
    group_widget.setMarginBottom(8);
    scroll.setChild(group_widget);

    if (model.entries.items.len == 0) appendMessage(groups, "No sessions on this Rex server.");
    var windows: ?*WindowRow = null;
    var first: ?*const WindowRow = null;
    var server_active: ?*const WindowRow = null;
    var preserved: ?*const WindowRow = null;
    for (model.entries.items) |entry| {
        const name = try alloc.dupeSentinel(u8, entry.session.label, 0);
        defer alloc.free(name);
        const group = gtk.Expander.new(if (name.len == 0) "Unnamed session" else name.ptr);
        group.setExpanded(1);
        groups.append(group.as(gtk.Widget));

        const rows = gtk.Box.new(.vertical, 3);
        rows.as(gtk.Widget).setMarginStart(14);
        group.setChild(rows.as(gtk.Widget));
        switch (entry.details) {
            .view => |view| {
                var has_windows = false;
                for (view.windows orelse &.{}) |window| {
                    const id = window.window_id orelse continue;
                    const row = try appendWindow(alloc, rows, entry.session.session_id, id, window, activate);
                    row.session_label = try row.arena.allocator().dupeSentinel(u8, entry.session.label, 0);
                    row.next = windows;
                    windows = row;
                    has_windows = true;
                    if (first == null) first = row;
                    if (server_active == null) {
                        if (view.active_window_id) |active_id| {
                            if (std.mem.eql(u8, id, active_id)) server_active = row;
                        }
                    }
                    if (previous) |old| {
                        if (std.mem.eql(u8, row.session_id, old.session_id) and std.mem.eql(u8, row.window_id, old.window_id)) preserved = row;
                    }
                }
                if (!has_windows) appendMessage(rows, "No windows");
            },
            .view_error => appendMessage(rows, "Could not load windows"),
        }
    }

    return .{ .windows = windows, .widget = widget, .initial_window = preserved orelse server_active orelse first };
}

fn appendMessage(box: *gtk.Box, text: [*:0]const u8) void {
    const label = gtk.Label.new(text);
    label.setXalign(0);
    label.setWrap(1);
    label.as(gtk.Widget).addCssClass("dim-label");
    box.append(label.as(gtk.Widget));
}

fn appendWindow(alloc: std.mem.Allocator, rows: *gtk.Box, session_id: []const u8, window_id: []const u8, view: View.Window, activate: Activate) !*WindowRow {
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const row = try a.create(WindowRow);
    const session = try a.dupe(u8, session_id);
    const window = try a.dupe(u8, window_id);
    const title = try a.dupeSentinel(u8, if (view.label.len == 0) "Unnamed window" else view.label, 0);
    var panes: std.ArrayList(Pane) = .empty;
    for (view.layers orelse &.{}) |layer| {
        if (std.mem.eql(u8, layer.state orelse "", "minimized")) continue;
        if (layer.layout) |node| try collectPanes(a, &panes, node, layer.bounds orelse .{ 0, 0, 1, 1 }, layer.blocks orelse &.{}, view.zoomed_block_id);
    }
    const visible_count = panes.items.len;
    for (view.layers orelse &.{}) |layer| for (layer.blocks orelse &.{}) |block| {
        const id = block.block_id orelse continue;
        if (!std.mem.eql(u8, block.creator_name, "com.superlogical.terminal")) continue;
        for (panes.items) |p| {
            if (std.mem.eql(u8, p.id, id)) break;
        } else try panes.append(a, .{ .id = try a.dupe(u8, id), .rect = .{ 0, 0, 0, 0 } });
    };
    var focus_index: usize = 0;
    for (panes.items[0..visible_count], 0..) |pane, i| {
        if (std.mem.eql(u8, pane.id, view.focused_block_id orelse "")) focus_index = i;
    }
    const button = gtk.Button.new();
    const label = gtk.Label.new(title.ptr);
    label.setXalign(0);
    label.setEllipsize(.end);
    button.setChild(label.as(gtk.Widget));
    const replicas = try a.alloc(?*@import("Replica.zig"), panes.items.len);
    @memset(replicas, null);
    const subscribed = try a.alloc(bool, panes.items.len);
    @memset(subscribed, false);
    const retry_stream = try a.alloc(bool, panes.items.len);
    @memset(retry_stream, false);
    const closed = try a.alloc(bool, panes.items.len);
    @memset(closed, false);
    row.* = .{ .scrolling = try .init(a, panes.items.len), .window_label = title, .closed = closed, .subscribed = subscribed, .retry_stream = retry_stream, .visible_count = visible_count, .replicas = replicas, .session_id = session, .window_id = window, .panes = panes.items, .focus_index = focus_index, .button = button, .activate = activate, .arena = arena };
    button.as(gobject.Object).setDataFull("rex4l-window-row", row, destroyRow);
    _ = gtk.Button.signals.clicked.connect(button, *WindowRow, clicked, row, .{});
    rows.append(button.as(gtk.Widget));
    return row;
}

fn collectPanes(alloc: std.mem.Allocator, panes: *std.ArrayList(Pane), node: View.LayoutNode, rect: [4]f64, blocks: []const View.Block, zoomed: ?[]const u8) error{OutOfMemory}!void {
    if (node.split) |split| {
        const axis: usize = if (split.direction == .vertical) 1 else 0;
        const ratio = std.math.clamp(split.ratio, 0, 1);
        var before = rect;
        var after = rect;
        before[axis + 2] *= ratio;
        after[axis] += before[axis + 2];
        after[axis + 2] -= before[axis + 2];
        try collectPanes(alloc, panes, split.before, before, blocks, zoomed);
        try collectPanes(alloc, panes, split.after, after, blocks, zoomed);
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

fn clicked(_: *gtk.Button, row: *WindowRow) callconv(.c) void {
    row.activate.callback(row.activate.context, row);
}

fn destroyRow(data: ?*anyopaque) callconv(.c) void {
    const row: *WindowRow = @ptrCast(@alignCast(data orelse return));
    if (row.area) |area| area.asWidget().as(gobject.Object).unref();
    for (row.replicas) |rep| if (rep) |r| r.unref();
    var arena = row.arena;
    arena.deinit();
}
