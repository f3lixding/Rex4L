//! Execute UI commands on the GTK thread and dispatch server operations through RunCtx.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const commands = @import("../command.zig");
const View = @import("TerminalView.zig");
const Window = @import("application_window.zig").MainWindow;
const Row = @import("SessionSidebar.zig").WindowRow;
const Chord = @import("../keymap.zig").Chord;

pub fn handle(view: *View, cmd: commands.Command) !void {
    const root = view.asWidget().getRoot() orelse return error.NotReady;
    const win = gobject.ext.cast(Window, root) orelse return error.NotReady;
    const row = win.active_window orelse return error.NotReady;
    const term = view.replica.emulator.terminal;
    const ctx = commands.Context{ .session_id = view.session_id, .block_id = view.block_id, .window_id = row.window_id, .columns = term.cols, .rows = term.rows };
    switch (cmd) {
        .pane_focus, .pane_select, .pane_move, .pane_swap => {
            const area = win.terminal_area orelse return;
            const panes = row.panes[0..row.visible_count];
            if (panes.len < 2) return;
            const current = for (panes, 0..) |pane, i| {
                if (std.mem.eql(u8, pane.id, view.block_id)) break i;
            } else return;
            const index = switch (cmd) {
                .pane_focus, .pane_move, .pane_swap => |dir| neighbor(panes, current, dir) orelse return,
                .pane_select => |target| if (target == .previous) (current + panes.len - 1) % panes.len else (current + 1) % panes.len,
                else => unreachable,
            };
            if (cmd == .pane_move or cmd == .pane_swap) {
                var origin = ctx;
                origin.other_block_id = panes[index].id;
                return view.run_ctx.dispatch(origin, cmd);
            }
            const target = area.slots[index].view orelse return;
            try view.run_ctx.dispatch(ctx, .{ .pane_select = .{ .id = panes[index].id } });
            area.focus_index = index;
            _ = target.asWidget().grabFocus();
        },
        .window_select => |target| {
            const selected = windowTarget(win.windows, row, target) orelse return;
            if (selected != row) try win.openWindow(selected, true);
        },
        .session_select => |target| {
            var cursor = win.windows;
            var previous: ?*Row = null;
            var first: ?*Row = null;
            var last: ?*Row = null;
            var following: ?*Row = null;
            var seen = false;
            while (cursor) |item| : (cursor = item.next) {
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
            if (selected) |item| try win.openWindow(item, true);
        },
        .prompt_window_rename, .prompt_session_rename, .prompt_pane_rename, .session_pick, .copy_mode_enter => try Dialog.open(win, row, view, cmd),
        .clipboard_paste => {
            // Keep the originating view alive until GTK finishes reading the clipboard.
            _ = view.asWidget().as(gobject.Object).ref();
            view.asWidget().getClipboard().readTextAsync(null, pasteReady, view);
        },
        .clipboard_copy => {
            const alloc = view.replica.emulator.alloc;
            const text = try term.plainStringUnwrapped(alloc);
            defer alloc.free(text);
            const z = try alloc.dupeSentinel(u8, text, 0);
            defer alloc.free(z);
            view.asWidget().getClipboard().setText(z.ptr);
        },
        .input_send_key => |text| {
            const chord = Chord.parse(text) orelse return error.InvalidKey;
            if (chord.key != .character or chord.key.character > 127) return error.InvalidKey;
            const letter: u8 = @intCast(chord.key.character);
            var key = [_]u8{ 'k', 'e', 'y', '_', letter };
            const char = [_]u8{letter};
            try view.run_ctx.dispatch(ctx, .{ .send_key = .{
                .key = if (std.ascii.isLower(letter)) &key else "unidentified",
                .text = if (chord.ctrl) "" else &char,
                .mods = if (chord.ctrl) "ctrl" else "",
                .unshifted_codepoint = letter,
            } });
        },
        else => try view.run_ctx.dispatch(ctx, cmd),
    }
}

fn pasteReady(source: ?*gobject.Object, result: *@import("gio").AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const view: *View = @ptrCast(@alignCast(data.?));
    defer view.asWidget().as(gobject.Object).unref();
    const clipboard = gobject.ext.cast(gdk.Clipboard, source orelse return) orelse return;
    const text = clipboard.readTextFinish(result, null) orelse return;
    defer @import("glib").free(text);
    if (!view.selected or view.closed or view.asWidget().getRoot() == null) return;
    view.run_ctx.dispatch(.{ .session_id = view.session_id, .block_id = view.block_id }, .{ .input_send_text = std.mem.span(text) }) catch |err| std.log.warn("paste: {s}", .{@errorName(err)});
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

const Pane = @import("TerminalArea.zig").Pane;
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

const Dialog = struct {
    win: *Window,
    action: commands.Command,
    session: []const u8,
    window: []const u8,
    block: []const u8 = "",
    arena: std.heap.ArenaAllocator,
    choices: std.ArrayList([]const u8) = .empty,
    entry: ?*gtk.Entry = null,
    text: ?*gtk.TextView = null,
    selecting: bool = false,
    dialog: *gtk.Dialog,
    sessions: ?*gtk.ComboBox = null,

    fn open(win: *Window, row: *const Row, view: *View, cmd: commands.Command) !void {
        const alloc = view.replica.emulator.alloc;
        const self = try alloc.create(Dialog);
        const dialog = gtk.Dialog.new();
        self.* = .{ .win = win, .arena = .init(alloc), .action = cmd, .session = "", .window = "", .dialog = dialog };
        const w = dialog.as(gtk.Window);
        errdefer w.destroy();
        dialog.as(gobject.Object).setDataFull("shortcut-dialog", self, destroy);
        const a = self.arena.allocator();
        self.session = try a.dupe(u8, row.session_id);
        self.window = try a.dupe(u8, row.window_id);
        self.block = try a.dupe(u8, view.block_id);
        w.setTransientFor(gobject.ext.as(gtk.Window, win));
        w.setDestroyWithParent(1);
        w.setModal(1);
        _ = dialog.addButton("Cancel", 0);
        const box = dialog.getContentArea();
        switch (cmd) {
            .session_pick => {
                w.setTitle("Switch session");
                const list = gtk.ComboBoxText.new();
                var cursor = win.windows;
                var last: []const u8 = "";
                while (cursor) |item| : (cursor = item.next) {
                    if (std.mem.eql(u8, item.session_id, last)) continue;
                    last = item.session_id;
                    list.appendText(item.session_label.ptr);
                    try self.choices.append(a, try a.dupe(u8, item.session_id));
                }
                list.as(gtk.ComboBox).setActive(0);
                self.sessions = list.as(gtk.ComboBox);
                box.append(list.as(gtk.Widget));
                _ = dialog.addButton("Switch", 1);
            },
            .copy_mode_enter => {
                w.setTitle("Copy mode — v select · y copy and exit · Shift+Enter copy · q exit");
                w.setDefaultSize(800, 500);
                const text = gtk.TextView.new();
                self.text = text;
                text.setEditable(0);
                text.setMonospace(1);
                const contents = try view.replica.emulator.terminal.screens.active.dumpStringAlloc(a, .{ .screen = .{} });
                const z = try a.dupeSentinel(u8, contents, 0);
                const buffer = text.getBuffer();
                buffer.setText(z.ptr, -1);
                var end: gtk.TextIter = undefined;
                buffer.getEndIter(&end);
                buffer.placeCursor(&end);
                text.scrollMarkOnscreen(buffer.getInsert());
                const scroll = gtk.ScrolledWindow.new();
                scroll.setChild(text.as(gtk.Widget));
                scroll.as(gtk.Widget).setVexpand(1);
                box.append(scroll.as(gtk.Widget));
                _ = dialog.addButton("Copy", 1);
                const keys = gtk.EventControllerKey.new();
                keys.as(gtk.EventController).setPropagationPhase(.capture);
                _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Dialog, copyKey, self, .{});
                text.as(gtk.Widget).addController(keys.as(gtk.EventController));
                w.setFocus(text.as(gtk.Widget));
            },
            else => {
                const session = cmd == .prompt_session_rename;
                const pane = cmd == .prompt_pane_rename;
                w.setTitle(if (session) "Rename session" else if (pane) "Rename pane" else "Rename window");
                const entry = gtk.Entry.new();
                self.entry = entry;
                entry.as(gtk.Editable).setText(if (session) row.session_label.ptr else if (pane) "" else row.window_label.ptr);
                entry.as(gtk.Editable).selectRegion(0, -1);
                entry.setActivatesDefault(1);
                box.append(entry.as(gtk.Widget));
                _ = dialog.addButton("Rename", 1);
                w.setFocus(entry.as(gtk.Widget));
            },
        }
        dialog.setDefaultResponse(1);
        _ = gtk.Dialog.signals.response.connect(dialog, *Dialog, response, self, .{});
        w.present();
    }

    fn copyKey(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, self: *Dialog) callconv(.c) c_int {
        if (mods.control_mask or mods.alt_mask or mods.super_mask) return 0;
        const text = self.text.?;
        const buffer = text.getBuffer();
        var pos: gtk.TextIter = undefined;
        buffer.getIterAtMark(&pos, buffer.getInsert());
        switch (key) {
            gdk.KEY_Escape, gdk.KEY_q => self.dialog.response(0),
            gdk.KEY_y => self.dialog.response(1),
            gdk.KEY_Return => if (mods.shift_mask) buffer.copyClipboard(text.as(gtk.Widget).getClipboard()) else self.dialog.response(1),
            gdk.KEY_v => {
                self.selecting = !self.selecting;
                buffer.placeCursor(&pos);
            },
            gdk.KEY_h, gdk.KEY_l, gdk.KEY_j, gdk.KEY_k, gdk.KEY_Left, gdk.KEY_Right, gdk.KEY_Up, gdk.KEY_Down => {
                switch (key) {
                    gdk.KEY_h, gdk.KEY_Left => _ = pos.backwardCursorPosition(),
                    gdk.KEY_l, gdk.KEY_Right => _ = pos.forwardCursorPosition(),
                    else => {
                        const col = pos.getLineOffset();
                        if (key == gdk.KEY_j or key == gdk.KEY_Down) {
                            if (pos.forwardLine() == 0) return 1;
                        } else if (pos.backwardLine() == 0) return 1;
                        if (pos.endsLine() == 0) _ = pos.forwardToLineEnd();
                        pos.setLineOffset(@min(col, pos.getLineOffset()));
                    },
                }
                if (self.selecting or mods.shift_mask) buffer.moveMark(buffer.getInsert(), &pos) else buffer.placeCursor(&pos);
                text.scrollMarkOnscreen(buffer.getInsert());
            },
            else => return 0,
        }
        return 1;
    }

    fn response(dialog: *gtk.Dialog, id: c_int, self: *Dialog) callconv(.c) void {
        defer dialog.as(gtk.Window).destroy();
        if (id != 1) return;
        if (self.text) |text| {
            text.getBuffer().copyClipboard(text.as(gtk.Widget).getClipboard());
        } else if (self.entry) |entry| {
            const label = std.mem.span(entry.as(gtk.Editable).getText());
            const ctx = self.win.context orelse return;
            const command: commands.Command = switch (self.action) {
                .prompt_session_rename => .{ .session_rename = label },
                .prompt_pane_rename => .{ .pane_rename = label },
                else => .{ .window_rename = label },
            };
            ctx.run_ctx.dispatch(.{ .session_id = self.session, .window_id = self.window, .block_id = self.block }, command) catch |err| self.win.showError(err);
        } else if (self.sessions) |list| {
            const index = std.math.cast(usize, list.getActive()) orelse return;
            var cursor = self.win.windows;
            while (cursor) |row| : (cursor = row.next) {
                if (!std.mem.eql(u8, row.session_id, self.choices.items[index])) continue;
                self.win.openWindow(row, true) catch |err| self.win.showError(err);
                break;
            }
        }
    }

    fn destroy(data: ?*anyopaque) callconv(.c) void {
        const self: *Dialog = @ptrCast(@alignCast(data.?));
        const alloc = self.arena.child_allocator;
        self.arena.deinit();
        alloc.destroy(self);
    }
};
