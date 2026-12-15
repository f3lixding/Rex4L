const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const commands = @import("../command.zig");
const View = @import("TerminalView.zig");
const Window = @import("application_window.zig").MainWindow;

pub fn open(win: *Window, view: *View, cmd: commands.Command) !void {
    try Dialog.open(win, view, cmd);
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

    fn open(win: *Window, view: *View, cmd: commands.Command) !void {
        const row = win.active_window orelse return error.NotReady;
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
            self.win.selectSession(.{ .id = self.choices.items[index] }) catch |err| self.win.showError(err);
        }
    }

    fn destroy(data: ?*anyopaque) callconv(.c) void {
        const self: *Dialog = @ptrCast(@alignCast(data.?));
        const alloc = self.arena.child_allocator;
        self.arena.deinit();
        alloc.destroy(self);
    }
};
