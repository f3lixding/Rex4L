const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const TerminalView = @import("TerminalView.zig");
const RunCtx = @import("RunCtx.zig");
const Appearance = @import("../config.zig").Appearance;
const TerminalArea = @import("TerminalArea.zig");
const SessionSidebar = @import("SessionSidebar.zig");
const Row = SessionSidebar.WindowRow;
const commands = @import("../command.zig");
const SessionModel = @import("../rex/root.zig").SessionOverview;

pub const MainWindow = extern struct {
    const Self = @This();

    pub const Parent = gtk.ApplicationWindow;
    parent_instance: Parent,
    appearance: *const Appearance,
    status: *gtk.Label,
    content: *gtk.Box,
    layout: *gtk.Box,
    overlay: *gtk.Overlay,
    sidebar: ?*gtk.Widget,
    active_window: ?*const SessionSidebar.WindowRow,
    terminal_area: ?*TerminalArea,
    displayed: ?*TerminalArea,
    windows: ?*SessionSidebar.WindowRow,
    context: ?*Context,

    const Context = struct {
        alloc: std.mem.Allocator,
        run_ctx: RunCtx,
        pending: ?[]const u8 = null,
        retired: std.ArrayList(@import("PaneKey.zig")) = .empty,
    };

    pub const Class = extern struct {
        pub const Instance = Self;
        parent_class: Parent.Class,
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "Rex4LMainWindow",
    });

    pub fn new(app: *gtk.Application, appearance: *const Appearance) *Self {
        const self = gobject.ext.newInstance(Self, .{
            .application = app,
        });
        const window = gobject.ext.as(gtk.Window, self);
        window.setTitle("Rex4L");
        window.setDefaultSize(800, 600);

        self.appearance = appearance;
        self.terminal_area = null;
        self.displayed = null;
        self.windows = null;
        self.context = null;
        self.sidebar = null;
        self.active_window = null;
        self.status = gtk.Label.new("Connecting to Rex…");
        self.content = gtk.Box.new(.vertical, 0);
        self.content.as(gtk.Widget).setHexpand(1);
        self.content.append(self.status.as(gtk.Widget));
        self.layout = gtk.Box.new(.horizontal, 0);
        self.layout.append(self.content.as(gtk.Widget));
        self.overlay = gtk.Overlay.new();
        self.overlay.setChild(self.layout.as(gtk.Widget));
        window.setChild(self.overlay.as(gtk.Widget));

        return self;
    }

    pub fn showSessions(self: *Self, alloc: std.mem.Allocator, run_ctx: RunCtx, model: SessionModel) !void {
        if (self.context == null) {
            const ctx = try alloc.create(Context);
            ctx.* = .{ .alloc = alloc, .run_ctx = run_ctx };
            self.context = ctx;
            gobject.ext.as(gobject.Object, self).setDataFull("rex4l-window-context", ctx, destroyContext);
        }

        // This is the new sidebar to be built from the new info fetched
        // For the duration of this function, there exists two sets of `WindowRow`
        var sidebar = try SessionSidebar.new(alloc, model, .{
            .context = self,
            .callback = activateWindow,
        }, self.active_window);
        defer sidebar.widget.as(gobject.Object).unref();

        // Rows own the cached areas. Move unchanged entries before releasing the old sidebar.
        const ctx = self.context.?;
        // The new-window reply and layout event arrive on independent sockets.
        if (ctx.pending) |id| {
            if (findWindow(sidebar.windows, id)) |row| {
                sidebar.initial_window = row;
                ctx.alloc.free(id);
                ctx.pending = null;
            }
        }

        // Plan removals before transferring any state (allocation may fail).
        const start = ctx.retired.items.len;
        {
            errdefer {
                for (ctx.retired.items[start..]) |k| k.deinit(alloc);
                ctx.retired.shrinkRetainingCapacity(start);
            }
            var old_rows = self.windows;
            while (old_rows) |old| : (old_rows = old.next) for (old.panes, old.subscribed) |pane, subscribed| {
                if (!subscribed or findPane(sidebar.windows, old.session_id, pane.id) != null) continue;
                try ctx.retired.ensureUnusedCapacity(alloc, 1);
                ctx.retired.appendAssumeCapacity(try @import("PaneKey.zig").fromParts(alloc, old.session_id, pane.id));
            };
        }
        var old_rows = self.windows;
        while (old_rows) |old| : (old_rows = old.next) {
            preservePanes(old, sidebar.windows);
            var new_rows = sidebar.windows;
            while (new_rows) |row| : (new_rows = row.next) {
                if (!std.mem.eql(u8, old.session_id, row.session_id) or !std.mem.eql(u8, old.window_id, row.window_id)) continue;
                row.renew_ownership = old.renew_ownership;
                if (!sameLayout(old, row) or old.area == null) {
                    row.scrolling.restore(row.panes, if (old.area) |area| area.scrolling else old.scrolling, old.panes);
                    break;
                }
                row.area = old.area;
                old.area = null;
                break;
            }
        }
        const same = if (sidebar.initial_window) |row| row.area != null and row.area == self.terminal_area else false;
        if (!same) {
            if (self.terminal_area) |area| for (area.slots) |s| {
                if (s.view) |v| v.setSelected(false);
            };
            self.terminal_area = null;
        }
        self.active_window = null;
        if (self.sidebar) |old| self.layout.remove(old);
        self.layout.prepend(sidebar.widget);
        self.sidebar = sidebar.widget;
        self.windows = sidebar.windows;
        self.setActiveWindow(sidebar.initial_window);
        self.status.as(gtk.Widget).setVisible(0);
        if (sidebar.initial_window) |row| {
            if (!same) try self.openWindow(row, false);
        } else if (self.displayed) |area| {
            self.content.remove(area.asWidget());
            self.displayed = null;
        }
    }

    fn sameLayout(a: *const SessionSidebar.WindowRow, b: *const SessionSidebar.WindowRow) bool {
        if (!std.mem.eql(u8, a.session_id, b.session_id) or !std.mem.eql(u8, a.window_id, b.window_id) or a.visible_count != b.visible_count or a.panes.len != b.panes.len) return false;
        for (a.panes, b.panes) |x, y| if (!std.mem.eql(u8, x.id, y.id) or !std.meta.eql(x.rect, y.rect)) return false;
        return true;
    }

    fn destroyContext(data: ?*anyopaque) callconv(.c) void {
        const ctx: *Context = @ptrCast(@alignCast(data orelse return));
        for (ctx.retired.items) |key| key.deinit(ctx.alloc);
        ctx.retired.deinit(ctx.alloc);
        if (ctx.pending) |id| ctx.alloc.free(id);
        ctx.alloc.destroy(ctx);
    }

    fn findWindow(head: ?*SessionSidebar.WindowRow, id: []const u8) ?*SessionSidebar.WindowRow {
        var cursor = head;
        while (cursor) |row| : (cursor = row.next) if (std.mem.eql(u8, row.window_id, id)) return row;
        return null;
    }

    pub fn selectCreated(self: *Self, id: []const u8) !void {
        const ctx = self.context orelse return;
        if (ctx.pending) |old| ctx.alloc.free(old);
        ctx.pending = null;
        if (findWindow(self.windows, id)) |row| return self.openWindow(row, true);
        ctx.pending = try ctx.alloc.dupe(u8, id);
    }

    fn activateWindow(ctx: *anyopaque, row: *const SessionSidebar.WindowRow) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (self.active_window == row) return;
        self.openWindow(row, true) catch |err| self.showError(err);
    }

    fn setActiveWindow(self: *Self, row: ?*const SessionSidebar.WindowRow) void {
        if (self.active_window == row) return;
        if (self.active_window) |old| old.setActive(false);
        self.active_window = row;
        if (row) |active| active.setActive(true);
    }

    fn request(self: *Self, row: *const SessionSidebar.WindowRow, mode: RunCtx.OpenMode) !void {
        const ctx = self.context orelse return;

        const panes = row.panes[0..row.visible_count];
        const ids = try ctx.alloc.alloc([]const u8, panes.len);
        defer ctx.alloc.free(ids);

        var n: usize = 0;
        for (panes, 0..) |pane, i| {
            if (row.closed[i]) continue;
            ids[n] = pane.id;
            n += 1;
        }
        try ctx.run_ctx.dispatch(.{ .session_id = row.session_id }, .{ .open_window = .{ .blocks = ids[0..n], .mode = mode } });
    }

    fn subscribe(self: *Self, row: *const SessionSidebar.WindowRow) !void {
        const ctx = self.context orelse return;
        for (row.panes, row.subscribed, row.closed) |p, *subscribed, closed| {
            if (subscribed.* or closed) continue;
            try ctx.run_ctx.dispatch(.{ .session_id = row.session_id }, .{ .open_window = .{ .blocks = &.{p.id}, .mode = .subscribe } });
            subscribed.* = true;
        }
    }

    pub fn sessionReconnected(self: *Self, session: []const u8) void {
        var rows = self.windows;
        while (rows) |row| : (rows = row.next) {
            if (!std.mem.eql(u8, session, row.session_id)) continue;
            // Fresh data tickets belong to the newly attached control client.
            @memset(row.subscribed, false);
            @memset(row.retry_stream, false);
            row.renew_ownership = row == self.active_window;
        }
    }

    pub fn streamClosed(self: *Self, key: @import("PaneKey.zig")) void {
        const loc = findPane(self.windows, key.session(), key.block()) orelse return;
        loc.row.retry_stream[loc.index] = true;
    }

    pub fn retryStreams(self: *Self) void {
        const ctx = self.context orelse return;
        var rows = self.windows;
        while (rows) |row| : (rows = row.next) {
            for (row.panes, row.retry_stream, row.closed) |pane, *retry, closed| {
                if (!retry.* or closed) continue;
                ctx.run_ctx.dispatch(.{ .session_id = row.session_id }, .{ .open_window = .{ .blocks = &.{pane.id}, .mode = .verify_stream_close } }) catch return;
                retry.* = false;
            }
        }
    }

    pub fn subscribeNext(self: *Self) void {
        const ctx = self.context orelse return;
        while (ctx.retired.getLastOrNull()) |id| {
            ctx.run_ctx.dispatch(.{ .session_id = id.session() }, .{ .open_window = .{ .blocks = &.{id.block()}, .mode = .retire } }) catch return;
            ctx.retired.pop().?.deinit(ctx.alloc);
        }
        var cursor = self.windows;
        while (cursor) |row| : (cursor = row.next) {
            if (row.renew_ownership) {
                // Don't steal ownership from a client that took over while disconnected.
                if (row == self.active_window) self.request(row, .request) catch return;
                row.renew_ownership = false;
            }
            for (row.subscribed, row.closed) |sub, closed| {
                if (!sub and !closed) break;
            } else continue;
            self.subscribe(row) catch |err| {
                if (err != error.QueueFull) self.showError(err);
            };
            break;
        }
    }

    pub fn showOverlay(self: *Self, widget: *gtk.Widget) void {
        self.layout.as(gtk.Widget).setSensitive(0);
        self.overlay.addOverlay(widget);
    }

    pub fn dismissOverlay(self: *Self, widget: *gtk.Widget) void {
        self.overlay.removeOverlay(widget);
        self.layout.as(gtk.Widget).setSensitive(1);
        // The layout may have changed while the overlay was open.
        const area = self.terminal_area orelse return;
        if (area.focus_index >= area.slots.len) return;
        if (area.slots[area.focus_index].view) |view| _ = view.asWidget().grabFocus();
    }

    pub fn activeWindowId(self: *Self) ![]const u8 {
        const row = self.active_window orelse return error.NotReady;
        return row.window_id;
    }

    pub fn navigatePane(self: *Self, origin: commands.Context, cmd: commands.Command) !void {
        const row = self.active_window orelse return error.NotReady;
        const area = self.terminal_area orelse return error.NotReady;
        try area.navigate(row.panes[0..row.visible_count], origin, cmd);
    }

    pub fn selectWindow(self: *Self, target: commands.WindowTarget) !void {
        const row = self.active_window orelse return error.NotReady;
        const selected = windowTarget(self.windows, row, target) orelse return;
        if (selected != row) try self.openWindow(selected, true);
    }

    pub fn selectSession(self: *Self, target: commands.Target) !void {
        const row = self.active_window orelse return error.NotReady;
        var cursor = self.windows;
        var previous: ?*Row = null;
        var first: ?*Row = null;
        var last: ?*Row = null;
        var following: ?*Row = null;
        var seen = false;
        while (cursor) |item| : (cursor = item.next) {
            if (target == .id) {
                if (std.mem.eql(u8, item.session_id, target.id)) return self.openWindow(item, true);
                continue;
            }
            if (std.mem.eql(u8, item.session_id, row.session_id)) {
                seen = true;
                continue;
            }
            if (first == null) first = item;
            last = item;
            if (!seen) previous = item else if (following == null) {
                following = item;
            }
        }
        const selected = if (target == .next) previous orelse last else following orelse first;
        if (selected) |item| try self.openWindow(item, true);
    }

    fn openWindow(self: *Self, row: *const SessionSidebar.WindowRow, take: bool) !void {
        const ctx = self.context orelse return;
        try self.subscribe(row);
        const area = row.area orelse blk: {
            const a = try TerminalArea.new(ctx.alloc, ctx.run_ctx, self.appearance, row.panes[0..row.visible_count], row.focus_index, row.scrolling);
            _ = a.asWidget().as(gobject.Object).refSink();
            @constCast(row).area = a;
            break :blk a;
        };
        try self.request(row, if (take) .take else .request);
        if (self.displayed == null) {
            self.content.append(area.asWidget());
            self.displayed = area;
        }
        if (self.displayed) |old| old.asWidget().setCanTarget(@intFromBool(old == area));
        if (self.terminal_area) |previous| for (previous.slots) |s| {
            if (s.view) |v| v.setSelected(false);
        };
        for (area.slots) |s| {
            if (s.view) |v| v.setSelected(true);
        }
        self.terminal_area = area;
        self.setActiveWindow(row);
        self.status.setText(if (row.visible_count == 0) "No terminals in this window" else "Loading terminals…");
        self.status.as(gtk.Widget).setVisible(@intFromBool(row.visible_count == 0 and self.displayed == area));
        for (row.replicas[0..row.visible_count], 0..) |rep, i| if (rep) |r| {
            if (row.closed[i] or area.slots[i].view != null) continue;
            area.install(i, try TerminalView.new(ctx.alloc, ctx.run_ctx, r, row.session_id, row.panes[i].id));
            self.status.as(gtk.Widget).setVisible(0);
        };
    }

    pub fn updatePresentation(self: *Self) void {
        const target = self.terminal_area orelse return;
        const old = self.displayed orelse return;
        if (old == target) {
            target.refresh();
            return;
        }
        target.stage(old);
        if (!target.ready()) return;
        self.content.remove(old.asWidget());
        self.content.append(target.asWidget());
        target.asWidget().setCanTarget(1);
        self.displayed = target;
        self.status.as(gtk.Widget).setVisible(@intFromBool(target.slots.len == 0));
        if (target.focus_index < target.slots.len) if (target.slots[target.focus_index].view) |v| {
            _ = v.asWidget().grabFocus();
        };
    }

    const Location = struct { row: *SessionSidebar.WindowRow, index: usize };
    fn findPane(rows: ?*SessionSidebar.WindowRow, session: []const u8, block: []const u8) ?Location {
        var cursor = rows;
        while (cursor) |row| : (cursor = row.next) if (slot(row, session, block)) |i| return .{ .row = row, .index = i };
        return null;
    }

    fn preservePanes(old: *SessionSidebar.WindowRow, rows: ?*SessionSidebar.WindowRow) void {
        for (old.panes, 0..) |pane, i| {
            const dest = findPane(rows, old.session_id, pane.id) orelse continue;
            dest.row.closed[dest.index] = old.closed[i];
            dest.row.subscribed[dest.index] = old.subscribed[i];
            dest.row.retry_stream[dest.index] = old.retry_stream[i];
            dest.row.replicas[dest.index] = old.replicas[i];
            old.replicas[i] = null;
        }
    }

    pub fn blockClosed(self: *Self, key: @import("PaneKey.zig")) void {
        const loc = findPane(self.windows, key.session(), key.block()) orelse return;
        loc.row.closed[loc.index] = true;
        if (loc.index < loc.row.visible_count) if (loc.row.area) |area| if (area.slots[loc.index].view) |view| {
            view.closed = true;
        };
    }

    pub fn isActivePane(self: *Self, key: @import("PaneKey.zig")) bool {
        const row = self.active_window orelse return false;
        return !row.closed[slot(row, key.session(), key.block()) orelse return false];
    }

    fn slot(row: *const SessionSidebar.WindowRow, session: []const u8, block: []const u8) ?usize {
        if (!std.mem.eql(u8, session, row.session_id)) return null;
        for (row.panes, 0..) |pane, i| if (std.mem.eql(u8, pane.id, block)) return i;
        return null;
    }

    pub fn findActiveView(self: *Self, session: []const u8, block: []const u8) ?*TerminalView {
        const row = self.active_window orelse return null;
        const index = slot(row, session, block) orelse return null;
        if (index >= row.visible_count or row.closed[index]) return null;
        const area = self.terminal_area orelse return null;
        return area.slots[index].view;
    }

    const Target = struct { replica: *@import("Replica.zig"), view: ?*TerminalView };
    pub fn terminal(self: *Self, key: @import("PaneKey.zig")) ?Target {
        const dest = findPane(self.windows, key.session(), key.block()) orelse return null;
        const row = dest.row;
        const index = dest.index;

        return .{
            .replica = row.replicas[index] orelse return null,
            .view = if (index < row.visible_count and self.active_window == row and self.terminal_area != null) self.terminal_area.?.slots[index].view else null,
        };
    }

    pub fn showTerminal(
        self: *Self,
        io: std.Io,
        alloc: std.mem.Allocator,
        run_ctx: RunCtx,
        snapshot: []const u8,
        session_id: []const u8,
        block_id: []const u8,
    ) !void {
        const dest = findPane(self.windows, session_id, block_id) orelse return;
        const row = dest.row;
        const index = dest.index;
        if (row.closed[index]) return;
        row.retry_stream[index] = false;
        if (row.replicas[index]) |cached| {
            // Atomically replace stale terminal state, keeping the shared replica
            // and the GTK widgets (including their focus and layout) alive.
            const next = try @import("../terminal/Emulator.zig").initFromSnapshot(io, alloc, snapshot);
            cached.emulator.deinit();
            cached.emulator = next;
            if (index < row.visible_count) if (row.area) |area| {
                area.slots[index].last_size = null;
                if (area.slots[index].view) |v| {
                    v.pane_scale = 0;
                    v.didResize();
                }
            };
            if (row == self.active_window) self.status.as(gtk.Widget).setVisible(0);
            return;
        }

        const rep = try @import("Replica.zig").new(io, alloc, snapshot);
        row.replicas[index] = rep;

        if (row != self.active_window or index >= row.visible_count) return;
        const area = self.terminal_area orelse return;

        const view = try TerminalView.new(alloc, run_ctx, rep, session_id, block_id);
        area.install(index, view);
        self.status.as(gtk.Widget).setVisible(0);
    }

    pub fn showError(self: *Self, err: anyerror) void {
        var buffer: [192]u8 = undefined;
        const message = std.fmt.bufPrintSentinel(&buffer, "Rex: {s}", .{@errorName(err)}, 0) catch "Rex connection failed";
        self.status.setText(message.ptr);
        self.status.as(gtk.Widget).setVisible(1);
        std.log.err("Rex terminal: {s}", .{@errorName(err)});
    }

    pub fn present(self: *Self) void {
        gobject.ext.as(gtk.Window, self).present();
    }
};

test "adding a sibling preserves a hidden pane's subscription, replica, and queued output destination" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const vt = @import("ghostty-vt");
    const Replica = @import("Replica.zig");
    var source = try @import("../terminal/Emulator.zig").initPreview(io, alloc, .{ .cols = 12, .rows = 3 });
    defer source.deinit();
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try vt.snapshot.encode(alloc, &bytes.writer, source.terminal, .{ .continuation = .ground });
    var cached = [_]?*Replica{null};
    defer if (cached[0]) |rep| rep.unref();
    var row: SessionSidebar.WindowRow = undefined;
    var subscribed = [_]bool{true};
    row.subscribed = &subscribed;
    var retry = [_]bool{false};
    row.retry_stream = &retry;
    row.area = null;
    var closed = [_]bool{false};
    row.closed = &closed;
    row.next = null;
    row.session_id = "s";
    row.panes = &.{.{ .id = "p", .rect = .{ 0, 0, 1, 1 } }};
    row.visible_count = 1;
    row.replicas = &cached;
    var window: MainWindow = undefined;
    window.windows = &row;
    window.active_window = null;
    window.terminal_area = null;
    try window.showTerminal(io, alloc, undefined, bytes.written(), "s", "p");
    const key = try @import("PaneKey.zig").init(alloc, "sp", 1);
    defer key.deinit(alloc);
    const t = window.terminal(key).?;
    try std.testing.expect(t.view == null);
    t.replica.emulator.feed("A");
    try t.replica.resize(.{ .columns = 20, .rows = 4, .cell_width_px = 0, .cell_height_px = 0 });
    t.replica.emulator.feed("B");
    var state: vt.RenderState = .empty;
    defer state.deinit(alloc);
    try t.replica.emulator.updateRenderState(&state);
    const cells = state.row_data.items(.cells)[0];
    try std.testing.expectEqual(@as(u21, 'A'), cells.get(0).raw.codepoint());
    try std.testing.expectEqual(@as(u21, 'B'), cells.get(1).raw.codepoint());
    try std.testing.expectEqual(@as(u16, 20), t.replica.emulator.terminal.cols);
    var split = row;
    split.panes = &.{ .{ .id = "sibling", .rect = .{ 0, 0, 0.5, 1 } }, .{ .id = "p", .rect = .{ 0.5, 0, 0.5, 1 } } };
    var flags = [_]bool{ false, false };
    var replicas = [_]?*Replica{ null, null };
    split.replicas = &replicas;
    split.subscribed = &flags;
    var retry_split = [_]bool{ false, false };
    split.retry_stream = &retry_split;
    var closed_split = [_]bool{ false, false };
    split.closed = &closed_split;
    MainWindow.preservePanes(&row, &split);
    defer replicas[1].?.unref();
    window.windows = &split;
    try std.testing.expect(!flags[0] and flags[1]);
    try std.testing.expect(window.terminal(key).?.replica == t.replica);
    try std.testing.expect(cached[0] == null);
    window.streamClosed(key);
    try std.testing.expect(retry_split[1]);
    window.sessionReconnected("s");
    try std.testing.expect(!flags[1] and !retry_split[1]);
    try window.showTerminal(io, alloc, undefined, bytes.written(), "s", "p");
    try std.testing.expect(window.terminal(key).?.replica == t.replica);
    try std.testing.expectEqual(@as(u16, 12), t.replica.emulator.terminal.cols);
}
// Sidebar rows are linked in reverse server order. Tab numbers are zero-based
// within a session and navigation wraps without crossing session boundaries.
fn windowTarget(head: ?*Row, row: *const Row, target: commands.WindowTarget) ?*Row {
    var count: usize = 0;
    var position: usize = 0;
    var cursor = head;
    while (cursor) |item| : (cursor = item.next) {
        if (!std.mem.eql(u8, row.session_id, item.session_id)) continue;
        if (item == row) position = count;
        count += 1;
    }
    if (count == 0) return null;
    var index = switch (target) {
        .next => (position + count - 1) % count,
        .previous => (position + 1) % count,
        .index => |i| if (i < count) count - 1 - i else return null,
        else => return null,
    };
    cursor = head;
    while (cursor) |item| : (cursor = item.next) {
        if (!std.mem.eql(u8, row.session_id, item.session_id)) continue;
        if (index == 0) return item;
        index -= 1;
    }
    return null;
}

test "tab numbers and next/previous wrap inside one session" {
    var rows: [4]Row = undefined;
    for (&rows, 0..) |*row, i| {
        row.session_id = if (i == 3) "other" else "active";
        row.next = if (i == 0) null else &rows[i - 1];
    }
    const head = &rows[3];
    try std.testing.expect(windowTarget(head, &rows[0], .next).? == &rows[1]);
    try std.testing.expect(windowTarget(head, &rows[0], .previous).? == &rows[2]);
    try std.testing.expect(windowTarget(head, &rows[2], .next).? == &rows[0]);
    try std.testing.expect(windowTarget(head, &rows[1], .{ .index = 0 }).? == &rows[0]);
    try std.testing.expect(windowTarget(head, &rows[1], .{ .index = 3 }) == null);
}
