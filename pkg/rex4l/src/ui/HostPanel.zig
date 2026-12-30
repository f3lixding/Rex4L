//! Content of the Manage Hosts overlay. Registry and SSH work stay off GTK.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const Hosts = @import("../rex/Hosts.zig");
const Directory = @import("../model/HostDirectory.zig");
const Window = @import("application_window.zig").MainWindow;
const Self = @This();

arena: std.mem.Allocator,
win: *Window,
widget: *gtk.Widget,
list: *gtk.ListBox,
name: *gtk.Entry,
url: *gtk.Entry,
message: *gtk.Label,
confirm: *gtk.Box,
question: *gtk.Label,
cancel_remove: *gtk.Button,
confirm_remove: *gtk.Button,
remove_id: ?[]const u8 = null,
saving: bool = false,

pub fn init(self: *Self, arena: std.mem.Allocator, win: *Window, widget: *gtk.Widget, box: *gtk.Box) !void {
    self.* = .{
        .arena = arena,
        .win = win,
        .widget = widget,
        .list = gtk.ListBox.new(),
        .name = gtk.Entry.new(),
        .url = gtk.Entry.new(),
        .message = gtk.Label.new(null),
        .confirm = gtk.Box.new(.horizontal, 6),
        .question = gtk.Label.new(null),
        .cancel_remove = gtk.Button.newWithLabel("Cancel"),
        .confirm_remove = gtk.Button.newWithLabel("Remove"),
    };
    const scroll = gtk.ScrolledWindow.new();
    scroll.setPolicy(.never, .automatic);
    scroll.setMinContentHeight(176);
    self.list.as(gtk.Widget).addCssClass("command-palette");
    self.list.setSelectionMode(.single);
    const empty = gtk.Label.new("No remote hosts saved").as(gtk.Widget);
    empty.addCssClass("empty");
    self.list.setPlaceholder(empty);
    _ = gtk.ListBox.signals.row_activated.connect(self.list, *Self, newSession, self, .{});
    scroll.setChild(self.list.as(gtk.Widget));
    box.append(scroll.as(gtk.Widget));

    self.confirm.as(gtk.Widget).addCssClass("host-confirm");
    self.confirm.as(gtk.Widget).setVisible(0);
    self.question.setXalign(0);
    self.question.setWrap(1);
    self.question.as(gtk.Widget).setHexpand(1);
    self.confirm.append(self.question.as(gtk.Widget));
    const cancel = self.cancel_remove;
    const remove = self.confirm_remove;
    remove.as(gtk.Widget).addCssClass("primary-action");
    _ = gtk.Button.signals.clicked.connect(cancel, *Self, cancelRemove, self, .{});
    _ = gtk.Button.signals.clicked.connect(remove, *Self, confirmRemove, self, .{});
    self.confirm.append(cancel.as(gtk.Widget));
    self.confirm.append(remove.as(gtk.Widget));
    box.append(self.confirm.as(gtk.Widget));

    self.name.setPlaceholderText("Host name, e.g. Studio");
    self.url.setPlaceholderText("ssh://alice@studio:2222");
    for ([_]*gtk.Entry{ self.name, self.url }) |entry| {
        entry.as(gtk.Widget).addCssClass("dialog-input");
        box.append(entry.as(gtk.Widget));
    }
    _ = gtk.Entry.signals.activate.connect(self.name, *Self, advance, self, .{});
    _ = gtk.Entry.signals.activate.connect(self.url, *Self, submit, self, .{});
    self.message.setXalign(0);
    self.message.setWrap(1);
    self.message.as(gtk.Widget).addCssClass("host-detail");
    box.append(self.message.as(gtk.Widget));
    try self.refresh(.list);
    try win.context.subscriptions.run_ctx.dispatch(.{}, .hosts_list);
}

fn advance(_: *gtk.Entry, self: *Self) callconv(.c) void {
    _ = self.url.as(gtk.Widget).grabFocus();
}

fn submit(_: *gtk.Entry, self: *Self) callconv(.c) void {
    self.add();
}

fn text(entry: *gtk.Entry) []const u8 {
    return std.mem.trim(u8, std.mem.span(entry.as(gtk.Editable).getText()), " \t\n\r");
}

pub fn add(self: *Self) void {
    if (self.saving or self.remove_id != null) return;
    const input: Hosts.Add = .{ .name = text(self.name), .url = text(self.url) };
    input.validate() catch |err| {
        self.message.setText(if (err == error.InvalidHostName) "Enter a host name." else "Use ssh://host or ssh://user@host:port, without a password.");
        return;
    };
    for (self.win.state.hosts.rows) |row| {
        if (std.ascii.eqlIgnoreCase(row.name, input.name)) return self.message.setText("That name is already in use.");
        if (row.url) |url| {
            if (std.mem.eql(u8, url, input.url)) return self.message.setText("That SSH URL is already saved.");
        }
    }
    self.win.context.subscriptions.run_ctx.dispatch(.{}, .{ .hosts_add = input }) catch |err| return self.message.setText(@errorName(err));
    self.saving = true;
    self.message.setText("Saving host…");
}

fn hostAt(self: *Self, row: *gtk.ListBoxRow) ?Directory.Row {
    const index = row.getIndex();
    const rows = self.win.state.hosts.rows;
    if (index < 0 or index >= rows.len) return null;
    return rows[@intCast(index)];
}

fn newSession(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Self) callconv(.c) void {
    if (self.saving or self.remove_id != null) return;
    const host = self.hostAt(row) orelse return;
    const failure = self.win.state.hosts.status.get(host.id) orelse return;
    if (host.url == null or failure != null) return;
    self.win.context.subscriptions.run_ctx.dispatch(.{}, .{ .session_new_on_host = host.id }) catch |err| return self.message.setText(@errorName(err));
    self.win.dismissOverlay(self.widget);
}

fn askRemove(button: *gtk.Button, self: *Self) callconv(.c) void {
    if (self.saving) return;
    const ancestor = button.as(gtk.Widget).getAncestor(gtk.ListBoxRow.getGObjectType()) orelse return;
    const row = gobject.ext.cast(gtk.ListBoxRow, ancestor) orelse return;
    const host = self.hostAt(row) orelse return;
    // The registry can refresh and reorder while the user is confirming.
    const id = self.arena.dupe(u8, host.id) catch return;
    const detail = if (host.declared) "Rex will hide this entry without editing init.lua. " else "";
    const question = std.fmt.allocPrintSentinel(self.arena, "Remove {s}? {s}Remote sessions will keep running.", .{ host.name, detail }, 0) catch return;
    self.remove_id = id;
    self.question.setText(question.ptr);
    self.list.selectRow(row);
    self.confirm.as(gtk.Widget).setVisible(1);
    _ = self.cancel_remove.as(gtk.Widget).grabFocus();
}

fn hideConfirmation(self: *Self) void {
    self.remove_id = null;
    self.confirm.as(gtk.Widget).setVisible(0);
}

fn cancelRemove(_: *gtk.Button, self: *Self) callconv(.c) void {
    self.hideConfirmation();
    _ = self.name.as(gtk.Widget).grabFocus();
}

fn confirmRemove(_: *gtk.Button, self: *Self) callconv(.c) void {
    const id = self.remove_id orelse return;
    self.win.context.subscriptions.run_ctx.dispatch(.{}, .{ .hosts_remove = id }) catch |err| return self.message.setText(@errorName(err));
    self.hideConfirmation();
    self.saving = true;
    self.message.setText("Removing host…");
}

pub fn refresh(self: *Self, event: std.meta.Tag(Directory.Event)) !void {
    const directory = &self.win.state.hosts;
    if (event == .failed or event == .added or event == .removed) self.saving = false;
    if (self.remove_id) |id| {
        for (directory.rows) |host| {
            if (std.mem.eql(u8, host.id, id)) break;
        } else self.hideConfirmation();
    }
    if (directory.failure) |err| {
        self.message.setText(switch (err) {
            error.HostConflict => "Name already in use or host registry conflict.",
            error.HostRegistryRejected => "Rex rejected the request. Check the name, URL and server version.",
            else => "Could not reach the local Rex host registry.",
        });
    } else if (event == .added) {
        self.name.as(gtk.Editable).setText("");
        self.url.as(gtk.Editable).setText("");
        self.message.setText("Saved. Open existing sessions in the session picker.");
    } else if (event == .removed) {
        self.message.setText("Host removed. Remote sessions were not closed.");
    } else if (event == .list and !self.saving) {
        self.message.setText("Uses your SSH config and agent. Rex must already be running on the host.");
    }
    while (self.list.getRowAtIndex(0)) |row| self.list.remove(row.as(gtk.Widget));
    for (directory.rows) |host| try self.appendRow(host);
}

fn appendRow(self: *Self, host: Directory.Row) !void {
    const status = self.win.state.hosts.status.get(host.id);
    const connected = host.url != null and status != null and status.? == null;
    const note: []const u8 = if (host.url == null) "No SSH endpoint" else if (status) |failure| if (failure) |err| switch (err) {
        error.SshProbeFailed => "Retrying · check SSH login and Rex",
        error.WrongRexHost => "Wrong Rex server",
        else => "Retrying · connection failed",
    } else "Connected" else "Connecting…";
    const a = self.win.state.alloc;
    const name = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ host.name, if (host.declared) " · init.lua" else "" }, 0);
    defer a.free(name);
    const subtitle = try std.fmt.allocPrintSentinel(a, "{s}{s}{s}", .{ note, if (host.url != null) " · " else "", host.url orelse "" }, 0);
    defer a.free(subtitle);
    const info = gtk.Box.new(.vertical, 3);
    info.as(gtk.Widget).setHexpand(1);
    const title = gtk.Label.new(name.ptr);
    title.as(gtk.Widget).addCssClass("host-name");
    const detail = gtk.Label.new(subtitle.ptr);
    detail.as(gtk.Widget).addCssClass("host-detail");
    for ([_]*gtk.Label{ title, detail }) |label| {
        label.setXalign(0);
        label.setEllipsize(.end);
        info.append(label.as(gtk.Widget));
    }
    info.as(gtk.Widget).setTooltipText(subtitle.ptr);
    const line = gtk.Box.new(.horizontal, 8);
    line.append(info.as(gtk.Widget));
    if (connected) {
        const action = gtk.Label.new("New Session →").as(gtk.Widget);
        action.addCssClass("host-action");
        line.append(action);
    }
    const remove = gtk.Button.newWithLabel("Remove");
    remove.as(gtk.Widget).addCssClass("host-remove");
    remove.as(gtk.Widget).setValign(.center);
    _ = gtk.Button.signals.clicked.connect(remove, *Self, askRemove, self, .{});
    line.append(remove.as(gtk.Widget));
    const row = gtk.ListBoxRow.new();
    row.setActivatable(@intFromBool(connected));
    row.setChild(line.as(gtk.Widget));
    self.list.append(row.as(gtk.Widget));
    if (self.remove_id) |id| {
        if (std.mem.eql(u8, host.id, id)) self.list.selectRow(row);
    }
}
