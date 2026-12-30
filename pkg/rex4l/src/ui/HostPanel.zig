//! Content of the Manage Hosts overlay. Registry and SSH work stay off GTK.
const std = @import("std");
const gtk = @import("gtk");
const Hosts = @import("../rex/Hosts.zig");
const Directory = @import("../model/HostDirectory.zig");
const Window = @import("application_window.zig").MainWindow;
const Self = @This();

win: *Window,
widget: *gtk.Widget,
list: *gtk.ListBox,
name: *gtk.Entry,
url: *gtk.Entry,
message: *gtk.Label,
saving: bool = false,

pub fn init(self: *Self, win: *Window, widget: *gtk.Widget, box: *gtk.Box) !void {
    self.* = .{ .win = win, .widget = widget, .list = gtk.ListBox.new(), .name = gtk.Entry.new(), .url = gtk.Entry.new(), .message = gtk.Label.new(null) };
    const scroll = gtk.ScrolledWindow.new();
    scroll.setPolicy(.never, .automatic);
    scroll.setMinContentHeight(160);
    self.list.setSelectionMode(.none);
    self.list.setPlaceholder(gtk.Label.new("No remote hosts saved").as(gtk.Widget));
    _ = gtk.ListBox.signals.row_activated.connect(self.list, *Self, newSession, self, .{});
    scroll.setChild(self.list.as(gtk.Widget));
    box.append(scroll.as(gtk.Widget));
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
    if (self.saving) return;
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

fn newSession(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Self) callconv(.c) void {
    const directory = &self.win.state.hosts;
    const index = row.getIndex();
    if (index < 0 or index >= directory.rows.len) return;
    const host = directory.rows[@intCast(index)];
    const failure = directory.status.get(host.id) orelse return;
    if (host.url == null or failure != null) return;
    self.win.context.subscriptions.run_ctx.dispatch(.{}, .{ .session_new_on_host = host.id }) catch |err| return self.message.setText(@errorName(err));
    self.win.dismissOverlay(self.widget);
}

pub fn refresh(self: *Self, event: std.meta.Tag(Directory.Event)) !void {
    const directory = &self.win.state.hosts;
    if (event == .failed or event == .added) self.saving = false;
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
    } else if (event == .list and !self.saving) {
        self.message.setText("Uses your SSH config and agent. Rex must already be running on the host.");
    }
    while (self.list.getRowAtIndex(0)) |row| self.list.remove(row.as(gtk.Widget));
    const a = self.win.state.alloc;
    for (directory.rows) |host| {
        const status = directory.status.get(host.id);
        const connected = host.url != null and status != null and status.? == null;
        const note: []const u8 = if (host.url == null) "No SSH endpoint" else if (status) |failure| if (failure) |err| switch (err) {
            error.SshProbeFailed => "Retrying · check SSH login and Rex",
            error.WrongRexHost => "Wrong Rex server",
            else => "Retrying · connection failed",
        } else "Connected" else "Connecting…";
        const caption = try std.fmt.allocPrintSentinel(a, "{s}{s} · {s}\n{s}", .{ host.name, if (host.declared) " (init.lua)" else "", note, host.url orelse "" }, 0);
        defer a.free(caption);
        const label = gtk.Label.new(caption.ptr);
        label.setXalign(0);
        label.setEllipsize(.end);
        label.as(gtk.Widget).setHexpand(1);
        label.as(gtk.Widget).setTooltipText(caption.ptr);
        const line = gtk.Box.new(.horizontal, 8);
        line.append(label.as(gtk.Widget));
        if (connected) line.append(gtk.Label.new("New Session →").as(gtk.Widget));
        const row = gtk.ListBoxRow.new();
        row.setActivatable(@intFromBool(connected));
        row.setChild(line.as(gtk.Widget));
        self.list.append(row.as(gtk.Widget));
    }
}
