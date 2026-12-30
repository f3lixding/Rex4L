//! In-window prompts. The overlay owns its state; GTK continues to receive
//! session updates, so resolve actions by ID.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const commands = @import("../command.zig");
const palette = @import("palette.zig");
const View = @import("TerminalView.zig");
const Window = @import("application_window.zig").MainWindow;

pub fn open(win: *Window, origin: ?*View, cmd: commands.Command) !void {
    if (origin == null and cmd != .palette_open and cmd != .hosts_open) return error.NotReady;
    if (win.layout.as(gtk.Widget).getSensitive() == 0) return;
    const alloc = win.state.alloc;
    const self = try alloc.create(Dialog);
    const backdrop = gtk.Overlay.new();
    const widget = backdrop.as(gtk.Widget);
    const obj = widget.as(gobject.Object);
    _ = obj.refSink();
    defer obj.unref();
    self.* = .{ .win = win, .arena = .init(alloc), .action = cmd, .widget = widget };
    obj.setDataFull("rex4l-dialog", self, Dialog.destroy);
    const a = self.arena.allocator();
    if (origin) |view| {
        self.session = try view.session_id.dupe(a);
        self.window = try a.dupe(u8, try win.activeWindowId());
        self.block = try a.dupe(u8, view.block_id);
    }
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Dialog, Dialog.keyPressed, self, .{});
    widget.addController(keys.as(gtk.EventController));
    backdrop.setChild(gtk.Box.new(.vertical, 0).as(gtk.Widget));

    const panel = gtk.Box.new(.vertical, 10);
    const frame = panel.as(gtk.Widget);
    backdrop.addOverlay(frame);
    widget.addCssClass("dialog-backdrop");
    widget.addCssClass("rex-prompt-backdrop");
    frame.addCssClass("background");
    frame.addCssClass("dialog-panel");
    frame.addCssClass("rex-prompt");
    frame.setHalign(.center);
    frame.setValign(.center);
    frame.setSizeRequest(if (cmd == .hosts_open) 500 else if (cmd == .palette_open) 420 else 320, -1);
    const box = gtk.Box.new(.vertical, 10);
    const inner = box.as(gtk.Widget);
    if (cmd == .palette_open or cmd == .hosts_open) {
        widget.addCssClass("rex-palette-backdrop");
        frame.addCssClass("rex-command-palette");
        if (cmd == .hosts_open) frame.addCssClass("rex-hosts");
    } else {
        frame.addCssClass("rex-rename-dialog");
    }
    panel.append(inner);
    const title = gtk.Label.new(switch (cmd) {
        .palette_open => "Command Palette",
        .hosts_open => "Manage Hosts",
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
        .hosts_open => blk: {
            const hosts = try a.create(@import("HostPanel.zig"));
            try hosts.init(a, win, widget, box);
            win.context.host_panel = hosts;
            break :blk hosts.name.as(gtk.Widget);
        },
        else => blk: {
            const window = win.state.active_window orelse return error.NotReady;
            const session = win.state.sessionById(window.session_id) orelse return error.NotReady;
            const entry = gtk.Entry.new();
            self.entry = entry;
            entry.as(gtk.Widget).addCssClass("dialog-input");
            entry.as(gtk.Editable).setText(switch (cmd) {
                .prompt_session_rename => session.label.ptr,
                .prompt_window_rename => window.window_label.ptr,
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
    const cancel = gtk.Button.newWithLabel(if (cmd == .hosts_open) "Done" else "Cancel");
    const accept = gtk.Button.newWithLabel(switch (cmd) {
        .palette_open => "Run",
        .hosts_open => "Add Host",
        else => "Rename",
    });
    accept.as(gtk.Widget).addCssClass("primary-action");
    if (cmd == .palette_open) accept.as(gtk.Widget).addCssClass("run");
    _ = gtk.Button.signals.clicked.connect(cancel, *Dialog, Dialog.cancel, self, .{});
    _ = gtk.Button.signals.clicked.connect(accept, *Dialog, Dialog.accept, self, .{});
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(accept.as(gtk.Widget));
    box.append(buttons.as(gtk.Widget));
    win.showOverlay(widget);
    _ = focus.grabFocus();
    if (self.entry) |entry| entry.as(gtk.Editable).selectRegion(0, -1);
}

const Dialog = struct {
    menu_keys: View.MenuKeys = .{},
    win: *Window,
    widget: *gtk.Widget,
    action: commands.Command,
    session: @import("../SessionKey.zig") = .{ .session_id = "" },
    window: []const u8 = "",
    block: ?[]const u8 = null,
    arena: std.heap.ArenaAllocator,
    entry: ?*gtk.Entry = null,
    results: ?*gtk.ListBox = null,
    result_scroll: ?*gtk.ScrolledWindow = null,
    description: ?*gtk.Label = null,
    shortcuts: [palette.items.len]?[:0]const u8 = undefined,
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
        const empty = gtk.Label.new("No matching commands").as(gtk.Widget);
        empty.addCssClass("empty");
        list.setPlaceholder(empty);
        _ = gtk.ListBox.signals.row_activated.connect(list, *Dialog, activateRow, self, .{});
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        self.result_scroll = scroll;
        scroll.setMinContentHeight(260);
        scroll.setChild(list.as(gtk.Widget));
        box.append(scroll.as(gtk.Widget));
        const description = gtk.Label.new(null);
        self.description = description;
        description.setXalign(0);
        description.setWrap(1);
        description.setMaxWidthChars(42);
        description.as(gtk.Widget).addCssClass("command-description");
        box.append(description.as(gtk.Widget));
        _ = gtk.ListBox.signals.row_selected.connect(list, *Dialog, selectionChanged, self, .{});
        const bindings = self.win.context.subscriptions.run_ctx.bindings;
        for (palette.items, &self.shortcuts) |item, *shortcut| {
            shortcut.* = item.shortcut(self.arena.allocator(), bindings) catch null;
        }
        _ = gtk.Editable.signals.changed.connect(entry.as(gtk.Editable), *Dialog, filterCommands, self, .{});
        _ = gtk.Entry.signals.activate.connect(entry, *Dialog, enter, self, .{});
        filterCommands(entry.as(gtk.Editable), self);
        return entry.as(gtk.Widget);
    }

    fn selectionChanged(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Dialog) callconv(.c) void {
        const index = if (row) |r| r.getIndex() else -1;
        self.description.?.setText(if (index >= 0 and index < self.count)
            palette.items[self.matches[@intCast(index)]].description().ptr
        else
            "");
    }

    fn filterCommands(entry: *gtk.Editable, self: *Dialog) callconv(.c) void {
        const query = std.mem.span(entry.getText());
        const list = self.results.?;
        while (list.getRowAtIndex(0)) |row| list.remove(row.as(gtk.Widget));
        self.count = 0;
        for (palette.items, 0..) |item, index| {
            if (self.block == null) switch (item.command) {
                .hosts_open, .session_new, .session_picker_toggle, .session_pick, .window_pick => {},
                else => continue,
            };
            if (item.command == .pane_cycle_width) {
                const area = self.win.terminal_area orelse continue;
                if (!area.window.scrolling.enabled) continue;
            }
            if (!item.matches(query)) continue;
            self.matches[self.count] = index;
            self.count += 1;
            const label = gtk.Label.new(item.title.ptr);
            label.setXalign(0);
            label.setEllipsize(.end);
            label.as(gtk.Widget).setHexpand(1);
            const line = gtk.Box.new(.horizontal, 12);
            line.append(label.as(gtk.Widget));
            if (self.shortcuts[index]) |keys| {
                const hint = gtk.Label.new(keys.ptr);
                hint.as(gtk.Widget).addCssClass("command-shortcut");
                line.append(hint.as(gtk.Widget));
            }
            list.append(line.as(gtk.Widget));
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
        // Never retarget a pane command if the layout changed while typing.
        const view = if (self.block) |block| win.findActiveView(self.session, block) else null;
        win.dismissOverlay(self.widget);
        // Dismiss first so commands such as Rename can open another overlay.
        win.handleCommand(view, cmd) catch |err| win.showError(err);
    }

    fn keyPressed(_: *gtk.EventControllerKey, key: c_uint, _: c_uint, mods: gdk.ModifierType, self: *Dialog) callconv(.c) c_int {
        switch (self.menu_keys.press(self.win.context.subscriptions.run_ctx.bindings, key, mods)) {
            .exit => {
                self.close(false);
                return 1;
            },
            .pending => return 1,
            .pass => {},
        }
        if (self.results != null) return self.paletteKey(key, mods);
        return 0;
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
        if (apply and self.action == .hosts_open) return self.win.context.host_panel.?.add();
        defer self.win.dismissOverlay(self.widget);
        if (!apply) return;
        if (self.entry) |entry| {
            const label = std.mem.span(entry.as(gtk.Editable).getText());
            const ctx = self.win.context.subscriptions;
            const command: commands.Command = switch (self.action) {
                .prompt_session_rename => .{ .session_rename = label },
                .prompt_pane_rename => .{ .pane_rename = label },
                else => .{ .window_rename = label },
            };
            ctx.run_ctx.dispatch(.{ .session_id = self.session, .window_id = self.window, .block_id = self.block }, command) catch |err| self.win.showError(err);
        }
    }

    fn destroy(data: ?*anyopaque) callconv(.c) void {
        const self: *Dialog = @ptrCast(@alignCast(data.?));
        const alloc = self.arena.child_allocator;
        self.arena.deinit();
        alloc.destroy(self);
    }
};
