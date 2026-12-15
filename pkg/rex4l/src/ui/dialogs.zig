//! In-window prompts. The overlay owns its state; GTK continues to receive
//! session updates, so never retain a sidebar row or terminal view here.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const commands = @import("../command.zig");
const palette = @import("palette.zig");
const View = @import("TerminalView.zig");
const Window = @import("application_window.zig").MainWindow;

pub fn open(win: *Window, view: *View, cmd: commands.Command) !void {
    const row = win.active_window orelse return error.NotReady;
    if (win.layout.as(gtk.Widget).getSensitive() == 0) return;
    const alloc = view.replica.emulator.alloc;
    const self = try alloc.create(Dialog);
    const backdrop = gtk.Overlay.new();
    const widget = backdrop.as(gtk.Widget);
    const obj = widget.as(gobject.Object);
    _ = obj.refSink();
    defer obj.unref();
    self.* = .{ .win = win, .arena = .init(alloc), .action = cmd, .widget = widget };
    obj.setDataFull("rex4l-dialog", self, Dialog.destroy);
    const a = self.arena.allocator();
    self.session = try a.dupe(u8, row.session_id);
    self.window = try a.dupe(u8, row.window_id);
    self.block = try a.dupe(u8, view.block_id);
    widget.addCssClass("dialog-backdrop");
    backdrop.setChild(gtk.Box.new(.vertical, 0).as(gtk.Widget));

    const panel = gtk.Box.new(.vertical, 10);
    const frame = panel.as(gtk.Widget);
    frame.addCssClass("background");
    frame.addCssClass("dialog-panel");
    backdrop.addOverlay(frame);
    if (cmd == .copy_mode_enter) {
        _ = gtk.Overlay.signals.get_child_position.connect(backdrop, *Dialog, Dialog.positionCopy, self, .{});
    } else {
        frame.setHalign(.center);
        frame.setValign(.center);
        frame.setSizeRequest(if (cmd == .palette_open) 420 else 320, -1);
    }
    const box = gtk.Box.new(.vertical, 10);
    const inner = box.as(gtk.Widget);
    inner.setMarginStart(14);
    inner.setMarginEnd(14);
    inner.setMarginTop(14);
    inner.setMarginBottom(14);
    panel.append(inner);
    const title = gtk.Label.new(switch (cmd) {
        .palette_open => "Command Palette",
        .session_pick => "Switch session",
        .copy_mode_enter => "Copy mode — v select · y copy · q exit",
        .prompt_session_rename => "Rename session",
        .prompt_pane_rename => "Rename pane",
        .prompt_window_rename => "Rename window",
        else => return error.InvalidCommand,
    });
    title.as(gtk.Widget).addCssClass("dialog-title");
    title.setXalign(0);
    title.setEllipsize(.end);
    box.append(title.as(gtk.Widget));
    const focus: *gtk.Widget = switch (cmd) {
        .palette_open => self.commandList(box),
        .session_pick => try self.sessionList(box),
        .copy_mode_enter => try self.copyView(box, view),
        else => blk: {
            const entry = gtk.Entry.new();
            self.entry = entry;
            entry.as(gtk.Widget).addCssClass("dialog-input");
            entry.as(gtk.Editable).setText(switch (cmd) {
                .prompt_session_rename => row.session_label.ptr,
                .prompt_window_rename => row.window_label.ptr,
                else => "",
            });
            _ = gtk.Entry.signals.activate.connect(entry, *Dialog, Dialog.enter, self, .{});
            box.append(entry.as(gtk.Widget));
            break :blk entry.as(gtk.Widget);
        },
    };
    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).addCssClass("dialog-actions");
    buttons.as(gtk.Widget).setHalign(.end);
    const cancel = gtk.Button.newWithLabel("Cancel");
    const accept = gtk.Button.newWithLabel(switch (cmd) {
        .palette_open => "Run",
        .session_pick => "Switch",
        .copy_mode_enter => "Copy",
        else => "Rename",
    });
    _ = gtk.Button.signals.clicked.connect(cancel, *Dialog, Dialog.cancel, self, .{});
    _ = gtk.Button.signals.clicked.connect(accept, *Dialog, Dialog.accept, self, .{});
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(accept.as(gtk.Widget));
    box.append(buttons.as(gtk.Widget));
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Dialog, Dialog.keyPressed, self, .{});
    widget.addController(keys.as(gtk.EventController));
    win.showOverlay(widget);
    _ = focus.grabFocus();
    if (self.entry) |entry| entry.as(gtk.Editable).selectRegion(0, -1);
}

const Dialog = struct {
    win: *Window,
    widget: *gtk.Widget,
    action: commands.Command,
    session: []const u8 = "",
    window: []const u8 = "",
    block: []const u8 = "",
    arena: std.heap.ArenaAllocator,
    choices: std.ArrayList([]const u8) = .empty,
    entry: ?*gtk.Entry = null,
    text: ?*gtk.TextView = null,
    selecting: bool = false,
    sessions: ?*gtk.ListBox = null,
    pending_g: bool = false,
    results: ?*gtk.ListBox = null,
    result_scroll: ?*gtk.ScrolledWindow = null,
    matches: [palette.items.len]usize = undefined,
    count: usize = 0,

    fn commandList(self: *Dialog, box: *gtk.Box) *gtk.Widget {
        const entry = gtk.Entry.new();
        self.entry = entry;
        entry.setPlaceholderText("Search commands…");
        entry.as(gtk.Widget).addCssClass("dialog-input");
        box.append(entry.as(gtk.Widget));
        const list = gtk.ListBox.new();
        self.results = list;
        list.as(gtk.Widget).addCssClass("command-palette");
        list.setSelectionMode(.browse);
        list.setPlaceholder(gtk.Label.new("No matching commands").as(gtk.Widget));
        _ = gtk.ListBox.signals.row_activated.connect(list, *Dialog, activateRow, self, .{});
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        self.result_scroll = scroll;
        scroll.setMinContentHeight(260);
        scroll.setChild(list.as(gtk.Widget));
        box.append(scroll.as(gtk.Widget));
        _ = gtk.Editable.signals.changed.connect(entry.as(gtk.Editable), *Dialog, filterCommands, self, .{});
        _ = gtk.Entry.signals.activate.connect(entry, *Dialog, enter, self, .{});
        filterCommands(entry.as(gtk.Editable), self);
        return entry.as(gtk.Widget);
    }

    fn filterCommands(entry: *gtk.Editable, self: *Dialog) callconv(.c) void {
        const query = std.mem.span(entry.getText());
        const list = self.results.?;
        while (list.getRowAtIndex(0)) |row| list.remove(row.as(gtk.Widget));
        self.count = 0;
        for (palette.items, 0..) |item, index| {
            if (!item.matches(query)) continue;
            self.matches[self.count] = index;
            self.count += 1;
            const label = gtk.Label.new(item.title.ptr);
            label.setXalign(0);
            label.as(gtk.Widget).setMarginTop(5);
            label.as(gtk.Widget).setMarginBottom(5);
            list.append(label.as(gtk.Widget));
        }
        list.selectRow(list.getRowAtIndex(0));
        self.result_scroll.?.getVadjustment().setValue(0);
    }

    fn paletteKey(self: *Dialog, key: c_uint, mods: gdk.ModifierType) c_int {
        const list = self.results.?;
        const down = key == gdk.KEY_Down or (mods.control_mask and (key == gdk.KEY_n or key == gdk.KEY_j));
        const up = key == gdk.KEY_Up or (mods.control_mask and (key == gdk.KEY_p or key == gdk.KEY_k));
        if (!down and !up) return 0;
        const selected = list.getSelectedRow() orelse return 1;
        const next = selected.getIndex() + @as(c_int, if (down) 1 else -1);
        if (next < 0 or next >= self.count) return 1;
        const row = list.getRowAtIndex(next) orelse return 1;
        list.selectRow(row);
        _ = row.as(gtk.Widget).grabFocus();
        _ = self.entry.?.grabFocusWithoutSelecting();
        return 1;
    }

    fn runSelected(self: *Dialog) void {
        const row = self.results.?.getSelectedRow() orelse return;
        const cmd = palette.items[self.matches[@intCast(row.getIndex())]].command;
        const win = self.win;
        // Resolve the original pane again: the layout can change while typing.
        const view = win.findActiveView(self.session, self.block);
        win.dismissOverlay(self.widget);
        // Dismiss first so commands such as Rename can open another overlay.
        if (view) |v| v.handleCommand(cmd) catch |err| win.showError(err);
    }

    fn sessionList(self: *Dialog, box: *gtk.Box) !*gtk.Widget {
        const a = self.arena.allocator();
        const list = gtk.ListBox.new();
        self.sessions = list;
        list.as(gtk.Widget).addCssClass("session-picker");
        list.setSelectionMode(.browse);
        list.setActivateOnSingleClick(0);
        // Sidebar links run backwards. Copy the IDs in display order so a
        // refresh cannot retarget the selected item while the list is open.
        var cursor = self.win.windows;
        var last: ?[]const u8 = null;
        while (cursor) |item| : (cursor = item.next) {
            if (last) |id| if (std.mem.eql(u8, item.session_id, id)) continue;
            last = item.session_id;
            const label = gtk.Label.new(if (item.session_label.len == 0) "Unnamed session" else item.session_label.ptr);
            label.setXalign(0);
            label.setEllipsize(.end);
            label.as(gtk.Widget).setMarginTop(6);
            label.as(gtk.Widget).setMarginBottom(6);
            list.prepend(label.as(gtk.Widget));
            try self.choices.append(a, try a.dupe(u8, item.session_id));
        }
        std.mem.reverse([]const u8, self.choices.items);
        const current = for (self.choices.items, 0..) |id, i| {
            if (std.mem.eql(u8, id, self.session)) break i;
        } else return error.NotReady;
        const selected = list.getRowAtIndex(@intCast(current)) orelse return error.NotReady;
        list.selectRow(selected);
        _ = gtk.ListBox.signals.row_activated.connect(list, *Dialog, activateRow, self, .{});
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.setMaxContentHeight(320);
        scroll.setPropagateNaturalHeight(1);
        scroll.setChild(list.as(gtk.Widget));
        box.append(scroll.as(gtk.Widget));
        return selected.as(gtk.Widget);
    }

    fn positionCopy(overlay: *gtk.Overlay, _: *gtk.Widget, rect: *gdk.Rectangle, self: *Dialog) callconv(.c) c_int {
        const area = self.win.displayed orelse return 0;
        for (area.slots) |slot| {
            const view = slot.view orelse continue;
            if (!std.mem.eql(u8, view.block_id, self.block) or !std.mem.eql(u8, view.session_id, self.session)) continue;
            const pane = view.asWidget();
            var x: f64 = 0;
            var y: f64 = 0;
            if (pane.translateCoordinates(overlay.as(gtk.Widget), 0, 0, &x, &y) == 0) return 0;
            rect.* = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = pane.getWidth(), .f_height = pane.getHeight() };
            return 1;
        }
        return 0;
    }

    fn copyView(self: *Dialog, box: *gtk.Box, view: *View) !*gtk.Widget {
        const text = gtk.TextView.new();
        self.text = text;
        text.setEditable(0);
        text.setMonospace(1);
        const a = self.arena.allocator();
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
        return text.as(gtk.Widget);
    }

    fn keyPressed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, self: *Dialog) callconv(.c) c_int {
        if (key == gdk.KEY_Escape) {
            self.close(false);
            return 1;
        }
        if (self.results != null) return self.paletteKey(key, mods);
        if (mods.control_mask or mods.alt_mask or mods.super_mask) return 0;
        if (self.sessions) |list| {
            const selected = list.getSelectedRow() orelse return 0;
            const index = selected.getIndex();
            const g = self.pending_g;
            self.pending_g = false;
            switch (key) {
                gdk.KEY_q => self.close(false),
                gdk.KEY_Return, gdk.KEY_KP_Enter => self.close(true),
                else => {
                    if (key == gdk.KEY_g and !g) {
                        self.pending_g = true;
                        return 1;
                    }
                    const next = sessionIndex(key, index, @intCast(self.choices.items.len)) orelse return 0;
                    const row = list.getRowAtIndex(next) orelse return 1;
                    list.selectRow(row);
                    _ = row.as(gtk.Widget).grabFocus();
                },
            }
            return 1;
        }
        const text = self.text orelse return 0;
        const buffer = text.getBuffer();
        var pos: gtk.TextIter = undefined;
        buffer.getIterAtMark(&pos, buffer.getInsert());
        switch (key) {
            gdk.KEY_q => self.close(false),
            gdk.KEY_y => self.close(true),
            gdk.KEY_Return => if (mods.shift_mask) buffer.copyClipboard(text.as(gtk.Widget).getClipboard()) else self.close(true),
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

    fn activateRow(list: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Dialog) callconv(.c) void {
        list.selectRow(row);
        self.close(true);
    }

    fn enter(_: *gtk.Entry, self: *Dialog) callconv(.c) void {
        self.close(true);
    }

    fn cancel(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.close(false);
    }

    fn accept(_: *gtk.Button, self: *Dialog) callconv(.c) void {
        self.close(true);
    }

    fn close(self: *Dialog, apply: bool) void {
        if (apply and self.results != null) return self.runSelected();
        defer self.win.dismissOverlay(self.widget);
        if (!apply) return;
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
            const row = list.getSelectedRow() orelse return;
            self.win.selectSession(.{ .id = self.choices.items[@intCast(row.getIndex())] }) catch |err| self.win.showError(err);
        }
    }

    fn destroy(data: ?*anyopaque) callconv(.c) void {
        const self: *Dialog = @ptrCast(@alignCast(data.?));
        const alloc = self.arena.child_allocator;
        self.arena.deinit();
        alloc.destroy(self);
    }
};

fn sessionIndex(key: c_uint, index: c_int, count: c_int) ?c_int {
    if (count <= 0) return null;
    return switch (key) {
        gdk.KEY_j, gdk.KEY_Down => @min(index + 1, count - 1),
        gdk.KEY_k, gdk.KEY_Up => @max(index - 1, 0),
        gdk.KEY_g, gdk.KEY_Home => 0,
        gdk.KEY_G, gdk.KEY_End => count - 1,
        else => null,
    };
}

test "session picker Vim motion stays within list bounds" {
    try std.testing.expectEqual(2, sessionIndex(gdk.KEY_j, 1, 3).?);
    try std.testing.expectEqual(2, sessionIndex(gdk.KEY_j, 2, 3).?);
    try std.testing.expectEqual(0, sessionIndex(gdk.KEY_k, 0, 3).?);
    try std.testing.expectEqual(0, sessionIndex(gdk.KEY_g, 2, 3).?);
    try std.testing.expectEqual(2, sessionIndex(gdk.KEY_G, 0, 3).?);
    try std.testing.expect(sessionIndex(gdk.KEY_j, 0, 0) == null);
}
