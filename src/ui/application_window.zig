const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const TerminalView = @import("TerminalView.zig");
const RunCtx = @import("RunCtx.zig");
const SessionSidebar = @import("SessionSidebar.zig");
const SessionModel = @import("../rex/root.zig").SessionOverview;

pub const MainWindow = extern struct {
    const Self = @This();

    pub const Parent = gtk.ApplicationWindow;
    parent_instance: Parent,
    status: *gtk.Label,
    content: *gtk.Box,
    layout: *gtk.Box,
    sidebar: ?*gtk.Widget,
    active_window: ?*const SessionSidebar.WindowRow,
    view: ?*TerminalView,

    pub const Class = extern struct {
        pub const Instance = Self;
        parent_class: Parent.Class,
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "Rex4LMainWindow",
    });

    pub fn new(app: *gtk.Application) *Self {
        const self = gobject.ext.newInstance(Self, .{
            .application = app,
        });
        const window = gobject.ext.as(gtk.Window, self);
        window.setTitle("Rex4L");
        window.setDefaultSize(800, 600);

        self.view = null;
        self.sidebar = null;
        self.active_window = null;
        self.status = gtk.Label.new("Connecting to Rex…");
        self.content = gtk.Box.new(.vertical, 0);
        self.content.as(gtk.Widget).setHexpand(1);
        self.content.append(self.status.as(gtk.Widget));
        self.layout = gtk.Box.new(.horizontal, 0);
        self.layout.append(self.content.as(gtk.Widget));
        window.setChild(self.layout.as(gtk.Widget));

        return self;
    }

    pub fn showSessions(self: *Self, alloc: std.mem.Allocator, model: SessionModel) !void {
        const sidebar = try SessionSidebar.new(alloc, model, .{
            .context = self,
            .callback = activateWindow,
        }, self.active_window);
        defer sidebar.widget.as(gobject.Object).unref();

        self.active_window = null;
        if (self.sidebar) |old| self.layout.remove(old);
        self.layout.prepend(sidebar.widget);
        self.sidebar = sidebar.widget;
        self.setActiveWindow(sidebar.initial_window);
        self.status.as(gtk.Widget).setVisible(0);
    }

    fn activateWindow(ctx: *anyopaque, row: *const SessionSidebar.WindowRow) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.setActiveWindow(row);
    }

    fn setActiveWindow(self: *Self, row: ?*const SessionSidebar.WindowRow) void {
        if (self.active_window == row) return;
        if (self.active_window) |old| old.setActive(false);
        self.active_window = row;
        if (row) |active| active.setActive(true);
    }

    pub fn showTerminal(self: *Self, io: std.Io, alloc: std.mem.Allocator, run_ctx: RunCtx, snapshot: []const u8, session_id: []const u8, block_id: []const u8) !void {
        if (self.view != null) return error.UnexpectedSecondSnapshot;
        const view = try TerminalView.initFromSnapshot(io, alloc, run_ctx, snapshot, session_id, block_id);
        view.asWidget().setVexpand(1);
        self.content.append(view.asWidget());

        // We are making it focused here for the prototype
        // But in reality we might not want to do that
        // TODO: codify focusing logic
        _ = view.asWidget().grabFocus();

        self.view = view;
        self.status.as(gtk.Widget).setVisible(0);
        std.log.info("Rex terminal snapshot displayed", .{});
    }

    pub fn applyOutput(self: *Self, bytes: []const u8) !void {
        const view = self.view orelse return;
        try view.feed(bytes);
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
