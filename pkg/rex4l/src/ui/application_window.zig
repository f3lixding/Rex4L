const std = @import("std");
const gtk = @import("gtk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const TerminalView = @import("TerminalView.zig");
const Appearance = @import("../config.zig").Appearance;
const TerminalArea = @import("TerminalArea.zig");
const Backdrop = @import("Backdrop.zig");
const SessionPicker = @import("SessionPicker.zig");
const StatusLine = @import("StatusLine.zig");
const gdk = @import("gdk");
const commands = @import("../command.zig");
const AppState = @import("../model/AppState.zig");
const Window = @import("../model/Window.zig");
const Subscriptions = @import("../rex/Subscriptions.zig");

pub const MainWindow = extern struct {
    const Self = @This();
    pub const Parent = gtk.ApplicationWindow;
    parent_instance: Parent,
    state: *AppState,
    appearance: *const Appearance,
    status: *gtk.Label,
    splash: *gtk.Widget,
    content: *gtk.Box,
    backdrop: *gtk.Widget,
    layout: *gtk.Box,
    overlay: *gtk.Overlay,
    terminal_area: ?*TerminalArea,
    displayed: ?*TerminalArea,
    context: *Context,

    const Context = struct {
        alloc: std.mem.Allocator,
        subscriptions: Subscriptions,
        status_line: StatusLine = undefined,
        session_picker: ?SessionPicker = null,
        host_panel: ?*@import("HostPanel.zig") = null,
        session_picker_hidden: bool,
        window_keys: @import("Shortcuts.zig") = .{},
        areas: std.ArrayList(*TerminalArea) = .empty,
    };

    pub const Class = extern struct {
        pub const Instance = Self;
        parent_class: Parent.Class,
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{ .name = "Rex4LMainWindow" });

    pub fn new(app: *gtk.Application, appearance: *const Appearance, subscriptions: Subscriptions) !*Self {
        const alloc = subscriptions.state.alloc;
        const ctx = try alloc.create(Context);
        ctx.* = .{ .alloc = alloc, .subscriptions = subscriptions, .session_picker_hidden = appearance.session_picker_hidden };
        const self = gobject.ext.newInstance(Self, .{ .application = app });
        self.context = ctx;
        self.state = subscriptions.state;
        gobject.ext.as(gobject.Object, self).setDataFull("rex4l-window-context", ctx, destroyContext);
        const window = gobject.ext.as(gtk.Window, self);
        window.setTitle("Rex4L");
        window.setDecorated(@intFromBool(appearance.window_decorations));
        window.setDefaultSize(800, 600);

        self.appearance = appearance;
        self.terminal_area = null;
        self.displayed = null;
        self.status = gtk.Label.new("Connecting to Rex…");
        self.content = gtk.Box.new(.vertical, 0);
        self.content.as(gtk.Widget).setHexpand(1);
        self.content.append(self.status.as(gtk.Widget));
        self.splash = newSplash();
        self.content.append(self.splash);
        self.layout = gtk.Box.new(.horizontal, 0);

        const backdrop = Backdrop.new(appearance);
        self.backdrop = backdrop.base;
        self.layout.append(backdrop.addContent(self.content.as(gtk.Widget)));
        self.overlay = gtk.Overlay.new();
        self.overlay.setChild(self.layout.as(gtk.Widget));

        const content = ctx.status_line.init(self, subscriptions.run_ctx.bindings);
        if (appearance.window_corner_radius != 0 and !appearance.window_decorations) {
            window.as(gtk.Widget).addCssClass("rex-rounded");
            content.addCssClass("rex-window-content");
            content.setOverflow(.hidden);
        }
        window.setChild(content);

        // Bubble unhandled keys so focused dialogs and drawers keep their own bindings.
        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Self, onKeyPressed, self, .{});
        window.as(gtk.Widget).addController(keys.as(gtk.EventController));

        return self;
    }

    fn newSplash() *gtk.Widget {
        // Keep the shared SVG definitions and logo, skipping the icon-only backdrop.
        const svg = comptime blk: {
            @setEvalBranchQuota(20_000);
            const icon = @embedFile("Rex4L.svg");
            const background = std.mem.find(u8, icon, "<g id=\"icon-background\"") orelse @compileError("Missing Rex4L icon background");
            const logo = std.mem.find(u8, icon, "<g id=\"logo\"") orelse @compileError("Missing Rex4L logo");
            if (logo <= background) @compileError("Rex4L logo must follow the icon background");
            break :blk icon[0..background] ++ icon[logo..];
        };
        const bytes = glib.Bytes.newStatic(svg.ptr, svg.len);
        defer bytes.unref();
        const icon = gio.BytesIcon.new(bytes);
        defer icon.as(gobject.Object).unref();
        const image = gtk.Image.newFromGicon(icon.as(gio.Icon));
        image.setPixelSize(320);
        image.as(gtk.Widget).setOpacity(0.25);

        const splash = gtk.Overlay.new();
        splash.addOverlay(image.as(gtk.Widget));
        const widget = splash.as(gtk.Widget);
        widget.setVexpand(1);
        widget.setFocusable(1);
        widget.setVisible(0);
        return widget;
    }

    fn destroyContext(data: ?*anyopaque) callconv(.c) void {
        const ctx: *Context = @ptrCast(@alignCast(data orelse return));
        ctx.status_line.deinit();
        releaseAreas(ctx);
        ctx.alloc.destroy(ctx);
    }

    fn releaseAreas(ctx: *Context) void {
        for (ctx.areas.items) |area| area.asWidget().as(gobject.Object).unref();
        ctx.areas.deinit(ctx.alloc);
        ctx.areas = .empty;
    }

    pub fn destroyForQuit(self: *Self) void {
        const window = gobject.ext.as(gtk.Window, self);
        // Detach the widget tree and drop cached areas now, rather than
        // relying on when GTK releases its last reference to the window.
        window.setChild(null);
        self.terminal_area = null;
        self.displayed = null;
        for (self.context.areas.items) |area| area.detachViews();
        releaseAreas(self.context);
        window.destroy();
    }

    fn cachedArea(self: *Self, window: *Window) ?*TerminalArea {
        for (self.context.areas.items) |area| if (area.window == window) return area;
        return null;
    }

    fn areaFor(self: *Self, window: *Window) !*TerminalArea {
        if (self.cachedArea(window)) |area| return area;
        const ctx = self.context;
        try ctx.areas.ensureUnusedCapacity(ctx.alloc, 1);
        const area = try TerminalArea.new(ctx.alloc, ctx.subscriptions.run_ctx, self.appearance, window, self.backdrop);
        _ = area.asWidget().as(gobject.Object).refSink();
        ctx.areas.appendAssumeCapacity(area);
        return area;
    }

    // The content box holds its own reference to the displayed area. It can
    // stay on screen during staging even after dropping the cache reference.
    fn pruneAreas(self: *Self) void {
        const areas = &self.context.areas;
        var i: usize = 0;
        while (i < areas.items.len) {
            const area = areas.items[i];
            if (self.state.contains(area.window)) {
                i += 1;
                continue;
            }
            if (self.terminal_area == area) {
                for (area.slots) |slot| if (slot.view) |v| v.setSelected(false);
                self.terminal_area = null;
            }
            _ = areas.swapRemove(i);
            area.asWidget().as(gobject.Object).unref();
        }
    }

    fn onKeyPressed(controller: *gtk.EventControllerKey, key: c_uint, code: c_uint, mods: gdk.ModifierType, self: *Self) callconv(.c) c_int {
        if (self.layout.as(gtk.Widget).getSensitive() == 0) return 0;
        // A focused terminal already matched this event, including its current mode.
        // Never retry a passed key against a second matcher in normal mode.
        if (self.displayed) |area| {
            if (gobject.ext.as(gtk.Window, self).getFocus()) |focus| {
                if (focus.isAncestor(area.asWidget()) != 0) return 0;
            }
        }
        const ctx = self.context;
        return self.handleWindowShortcut(ctx.window_keys.press(ctx.subscriptions.run_ctx.bindings, controller, key, code, mods));
    }

    fn handleWindowShortcut(self: *Self, result: @import("../keymap.zig").Matcher.Result) c_int {
        switch (result) {
            .pass => return 0,
            .consumed => return 1,
            .command => |cmd| {
                self.handleCommand(null, cmd) catch |err| self.showError(err);
                return 1;
            },
        }
    }

    pub fn handleCommand(self: *Self, view: ?*TerminalView, cmd: commands.Command) !void {
        switch (cmd) {
            .session_new => try self.context.subscriptions.run_ctx.dispatch(.{ .session_id = if (view) |v| v.session_id else null }, cmd),
            .palette_open, .hosts_open => try @import("dialogs.zig").open(self, view, cmd),
            .session_picker_toggle => self.toggleSessionPicker(),
            .session_pick, .window_pick => {
                // Sessions without windows can still be listed in the sidebar.
                if (self.state.active_window == null) {
                    if (self.context.session_picker_hidden) self.toggleSessionPicker();
                } else if (cmd == .session_pick) self.pickSession() else self.pickWindow();
            },
            else => if (view) |pane| try pane.handlePaneCommand(self, cmd),
        }
    }

    pub fn toggleSessionPicker(self: *Self) void {
        const ctx = self.context;
        const picker = ctx.session_picker orelse return;
        ctx.session_picker_hidden = !ctx.session_picker_hidden;
        picker.widget.setVisible(@intFromBool(!ctx.session_picker_hidden));
        if (ctx.session_picker_hidden) self.focusContent();
    }

    pub fn showSessions(self: *Self) !void {
        self.pruneAreas();
        self.context.status_line.refresh();
        const next = try SessionPicker.new(self.state, .{ .context = self, .callback = activateWindow });
        if (self.context.session_picker) |old| self.layout.remove(old.widget);
        self.context.session_picker = next;
        if (next) |picker| {
            defer picker.widget.as(gobject.Object).unref();
            picker.widget.setVisible(@intFromBool(!self.context.session_picker_hidden));
            self.layout.prepend(picker.widget);
        }
        self.status.as(gtk.Widget).setVisible(0);
        if (self.state.active_window) |window| {
            if (self.terminal_area == null or self.terminal_area.?.window != window) try self.openWindow(window, false);
        } else {
            if (self.displayed) |area| {
                self.content.remove(area.asWidget());
                self.displayed = null;
            }
            self.splash.setVisible(1);
            if (self.layout.as(gtk.Widget).getSensitive() != 0) _ = self.splash.grabFocus();
        }
    }

    fn activateWindow(ctx: *anyopaque, session_id: @import("../SessionKey.zig"), window_id: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const session = self.state.sessionById(session_id) orelse return;
        const window = session.find(window_id) orelse return;
        if (self.terminal_area) |area| if (area.window == window) return;
        self.openWindow(window, true) catch |err| self.showError(err);
    }

    pub fn pickSession(self: *Self) void {
        self.context.status_line.showDrawer(.sessions);
    }

    pub fn pickWindow(self: *Self) void {
        self.context.status_line.open();
    }

    pub fn showOverlay(self: *Self, widget: *gtk.Widget) void {
        self.context.status_line.bar.as(gtk.Widget).setSensitive(0);
        self.layout.as(gtk.Widget).setSensitive(0);
        self.overlay.addOverlay(widget);
    }

    pub fn dismissOverlay(self: *Self, widget: *gtk.Widget) void {
        // GTK needs the intact parent chain to release the focused entry's ancestors.
        gobject.ext.as(gtk.Window, self).setFocus(null);
        self.context.host_panel = null;
        self.overlay.removeOverlay(widget);
        self.context.status_line.bar.as(gtk.Widget).setSensitive(1);
        self.layout.as(gtk.Widget).setSensitive(1);
        self.focusContent();
    }

    pub fn focusContent(self: *Self) void {
        if (self.terminal_area) |area| {
            restoreFocus(area);
        } else if (self.state.active_window == null and self.splash.getVisible() != 0) {
            _ = self.splash.grabFocus();
        }
    }

    fn restoreFocus(area: *TerminalArea) void {
        const index = area.window.focus_index;
        if (index >= area.slots.len) return;
        if (area.slots[index].view) |view| _ = view.asWidget().grabFocus();
    }

    pub fn activeWindowId(self: *Self) ![]const u8 {
        return (self.state.active_window orelse return error.NotReady).window_id;
    }

    pub fn zoom(self: *Self, view: *TerminalView, scope: commands.FontScope, delta: f32) !void {
        const origin = self.state.locate(view.session_id, view.block_id) orelse return error.NotReady;
        self.state.zoom(origin, scope, delta);
        for (self.context.areas.items) |area| {
            if (scope == .active and area.window != origin.window) continue;
            for (area.slots, area.window.visible()) |slot, block| {
                const v = slot.view orelse continue;
                if (v.font_size == block.font_size) continue;
                v.font_size = block.font_size;
                v.pane_scale = 0; // Rebuild the font grid even if the display scale is unchanged.
                v.didResize();
            }
        }
        if (self.terminal_area) |area| area.refresh();
    }

    pub fn navigatePane(self: *Self, origin: commands.Context, cmd: commands.Command) !void {
        const area = self.terminal_area orelse return error.NotReady;
        try area.navigate(origin, cmd);
    }

    pub fn selectWindow(self: *Self, target: commands.WindowTarget) !void {
        const current = self.state.active_window orelse return error.NotReady;
        const session = self.state.sessionById(current.session_id) orelse return error.NotReady;
        const selected = session.target(current, target) orelse return;
        if (selected != current) try self.openWindow(selected, true);
    }

    pub fn selectSession(self: *Self, target: commands.SessionTarget) !void {
        if (self.state.sessionTarget(target)) |selected| try self.openWindow(selected, true);
    }

    pub fn toggleLastSession(self: *Self) !void {
        if (self.state.lastSessionWindow()) |selected| try self.openWindow(selected, true);
    }

    pub fn openWindow(self: *Self, window: *Window, take: bool) !void {
        const area = try self.areaFor(window);
        try self.context.subscriptions.open(window, take);
        self.context.window_keys = .{};
        self.splash.setVisible(0);
        if (self.displayed == null) {
            self.content.append(area.asWidget());
            self.displayed = area;
        }
        if (self.displayed) |old| old.asWidget().setCanTarget(@intFromBool(old == area));
        if (self.terminal_area) |previous| for (previous.slots) |slot| {
            if (slot.view) |v| v.setSelected(false);
        };
        for (area.slots) |slot| if (slot.view) |v| v.setSelected(true);
        self.terminal_area = area;
        self.state.setActiveWindow(window);
        self.context.status_line.refresh();
        if (self.context.session_picker) |picker| picker.setActive(window);
        self.status.setText(if (area.slots.len == 0) "No terminals in this window" else "Loading terminals…");
        self.status.as(gtk.Widget).setVisible(@intFromBool(area.slots.len == 0 and self.displayed == area));
        for (window.visible(), 0..) |block, i| {
            if (!block.closed and block.replica != null and area.slots[i].view == null) try self.install(area, i);
        }
    }

    fn install(self: *Self, area: *TerminalArea, index: usize) !void {
        const block = &area.window.visible()[index];
        const view = try TerminalView.new(self.context.alloc, self.context.subscriptions.run_ctx, &self.appearance.font, area.window.session_id, block);
        area.install(index, view);
        self.status.as(gtk.Widget).setVisible(0);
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
        restoreFocus(target);
    }

    pub fn blockClosed(self: *Self, loc: AppState.Location) void {
        const area = self.cachedArea(loc.window) orelse return;
        if (loc.index >= area.slots.len) return;
        if (area.slots[loc.index].view) |view| view.closed = true;
    }

    pub fn findActiveView(self: *Self, session: @import("../SessionKey.zig"), block: []const u8) ?*TerminalView {
        const loc = self.state.locate(session, block) orelse return null;
        return self.activeView(loc);
    }

    pub fn activeView(self: *Self, loc: AppState.Location) ?*TerminalView {
        const area = self.terminal_area orelse return null;
        if (area.window != loc.window or loc.index >= area.slots.len or loc.block().closed) return null;
        return area.slots[loc.index].view;
    }

    pub fn showTerminal(self: *Self, loc: AppState.Location) !void {
        const area = self.cachedArea(loc.window) orelse return;
        if (loc.index >= area.slots.len) return;
        const slot = &area.slots[loc.index];
        slot.last_size = null;
        if (slot.view) |view| {
            view.pane_scale = 0;
            view.didResize();
        } else if (area == self.terminal_area) try self.install(area, loc.index);
        if (area == self.terminal_area) self.status.as(gtk.Widget).setVisible(0);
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

test "Manage Hosts works from an empty session picker and routes new sessions by host ID" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const RunCtx = @import("../RunCtx.zig");
    const Recorder = struct {
        listed: bool = false,
        added: bool = false,
        removed: bool = false,
        created: bool = false,

        fn enqueue(ptr: *anyopaque, _: commands.Context, cmd: commands.Command) RunCtx.RunCtxError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            switch (cmd) {
                .hosts_list => self.listed = true,
                .hosts_add => |input| self.added = std.mem.eql(u8, input.name, "Studio") and std.mem.eql(u8, input.url, "ssh://studio"),
                .hosts_remove => |id| self.removed = std.mem.eql(u8, id, "host:2"),
                .session_new_on_host => |id| self.created = std.mem.eql(u8, id, "host:1"),
                else => unreachable,
            }
        }
    };
    var recorder: Recorder = .{};
    var state = AppState.init(std.testing.allocator);
    defer state.deinit();
    const app = gtk.Application.new(null, .{});
    defer app.as(gobject.Object).unref();
    try std.testing.expect(app.as(gio.Application).register(null, null) != 0);
    const win = try MainWindow.new(app, &.{}, .{ .state = &state, .run_ctx = .{ .ptr = &recorder, .enqueue = Recorder.enqueue, .bindings = &.{} } });
    defer win.destroyForQuit();
    try win.showSessions();
    try win.handleCommand(null, .palette_open);
    const search = gobject.ext.as(gtk.Window, win).getFocus().?.getAncestor(gtk.Entry.getGObjectType()).?;
    gobject.ext.cast(gtk.Entry, search).?.as(gtk.Editable).setText("manage hosts");
    gobject.signalEmitByName(search.as(gobject.Object), "activate");
    const panel = win.context.host_panel.?;
    try std.testing.expect(recorder.listed);
    panel.name.as(gtk.Editable).setText("Studio");
    panel.url.as(gtk.Editable).setText("not a url");
    panel.add();
    try std.testing.expect(!panel.saving);
    panel.url.as(gtk.Editable).setText("ssh://studio");
    panel.add();
    try std.testing.expect(recorder.added);
    const Hosts = @import("../rex/Hosts.zig");
    const result = try std.json.parseFromSlice(@TypeOf(@as(Hosts.Catalog, undefined).value), state.alloc,
        \\{"hosts":[{"id":"host:1","label":"Studio","endpoints":["ssh://studio"]},{"id":"host:2","label":"Offline","endpoints":["ssh://offline"],"source":"init.lua:3"}]}
    , .{});
    defer result.deinit();
    try state.hosts.apply(state.alloc, .{ .added = result });
    try panel.refresh(.added);
    try std.testing.expect(!panel.saving and panel.list.getRowAtIndex(0).?.getActivatable() == 0);
    try std.testing.expect(panel.list.as(gtk.Widget).hasCssClass("command-palette") != 0);
    const remove = panel.list.getRowAtIndex(1).?.getChild().?.getLastChild().?;
    gobject.signalEmitByName(remove.as(gobject.Object), "clicked");
    try std.testing.expect(panel.remove_id != null and !recorder.removed);
    gobject.signalEmitByName(panel.cancel_remove.as(gobject.Object), "clicked");
    try std.testing.expect(panel.remove_id == null and !recorder.removed);
    gobject.signalEmitByName(remove.as(gobject.Object), "clicked");
    // A different host can connect while the confirmation is open.
    try state.hosts.apply(state.alloc, .{ .status = .{ .id = "host:1" } });
    try panel.refresh(.status);
    gobject.signalEmitByName(panel.confirm_remove.as(gobject.Object), "clicked");
    try std.testing.expect(recorder.removed and !recorder.created and panel.saving);
    try panel.refresh(.removed);
    gobject.signalEmitByName(panel.list.as(gobject.Object), "row-activated", panel.list.getRowAtIndex(0).?);
    try std.testing.expect(recorder.created and win.context.host_panel == null);
}

test "empty server accepts New Session from the palette and restores the splash after the last window" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const RunCtx = @import("../RunCtx.zig");
    const Recorder = struct {
        created: usize = 0,

        fn enqueue(ptr: *anyopaque, ctx: commands.Context, cmd: commands.Command) RunCtx.RunCtxError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            switch (cmd) {
                .session_new => {
                    if (ctx.session_id != null or ctx.block_id != null) return error.MissingTarget;
                    self.created += 1;
                },
                .open_window => {},
                else => unreachable,
            }
        }
    };
    var recorder = Recorder{};
    var state = AppState.init(std.testing.allocator);
    defer state.deinit();
    const app = gtk.Application.new(null, .{});
    defer app.as(gobject.Object).unref();
    try std.testing.expect(app.as(gio.Application).register(null, null) != 0);
    const arena = state.arena.allocator();
    const keymap = @import("../keymap.zig");
    const bindings = try keymap.resolve(arena, &.{
        // Test-only sequence to exercise multi-key shortcuts on the splash screen.
        .{ .keys = &.{ "x", "x" }, .action = "session.new" },
        .{ .keys = &.{"ctrl+shift+t"}, .action = "client.session_picker.toggle" },
    });
    const win = try MainWindow.new(app, &.{}, .{
        .state = &state,
        .run_ctx = .{ .ptr = &recorder, .enqueue = Recorder.enqueue, .bindings = bindings },
    });
    defer win.destroyForQuit();
    const window = gobject.ext.as(gtk.Window, win);
    try std.testing.expect(win.splash.getVisible() == 0);
    try win.showSessions();
    try std.testing.expect(win.splash.getVisible() != 0 and window.getFocus() == win.splash);
    try win.handleCommand(null, .pane_close);
    try win.handleCommand(null, .palette_open);
    const entry = window.getFocus().?.getAncestor(gtk.Entry.getGObjectType()).?;
    const search = gobject.ext.cast(gtk.Entry, entry).?.as(gtk.Editable);
    search.setText("New Window");
    gobject.signalEmitByName(entry.as(gobject.Object), "activate");
    try std.testing.expect(win.layout.as(gtk.Widget).getSensitive() == 0);
    search.setText("New Session");
    gobject.signalEmitByName(entry.as(gobject.Object), "activate");
    try std.testing.expectEqual(1, recorder.created);
    try std.testing.expect(window.getFocus() == win.splash);

    const matcher = &win.context.window_keys.matcher;
    const toggle = keymap.Chord.parse("ctrl+shift+t").?;
    const hidden = win.context.session_picker_hidden;
    try std.testing.expect(win.context.session_picker == null);
    try std.testing.expectEqual(1, win.handleWindowShortcut(matcher.pressKey(bindings, toggle, 'T')));
    try std.testing.expectEqual(hidden, win.context.session_picker_hidden);
    const chordFromKey = @import("Shortcuts.zig").chordFromKey;
    for ([_]c_uint{ gdk.KEY_Up, gdk.KEY_Down, gdk.KEY_Left, gdk.KEY_Right }) |key| {
        try std.testing.expect(chordFromKey(key, .{}) == null);
        try std.testing.expect(chordFromKey(key, .{ .control_mask = true }) == null);
    }
    const x = chordFromKey('x', .{}).?;
    for (1..3) |expected| {
        try std.testing.expectEqual(1, win.handleWindowShortcut(matcher.pressTimedKey(bindings, x, 'x', 0)));
        try std.testing.expectEqual(expected, recorder.created);
    }

    try state.sessions.append(arena, .{ .id = .{ .session_id = "s" }, .label = "session" });
    const active = try Window.create(state.alloc, .{ .session_id = "s" }, "w", .{ .window_id = "w" });
    try state.sessions.items[0].windows.append(arena, active);
    state.active_window = active;
    try win.showSessions();
    try std.testing.expect(win.splash.getVisible() == 0 and win.displayed != null);
    const picker = win.context.session_picker.?.widget;
    try std.testing.expectEqual(!hidden, picker.getVisible() != 0);
    try std.testing.expectEqual(0, win.handleWindowShortcut(matcher.pressKey(bindings, keymap.Chord.parse("ctrl+t").?, 't')));
    try std.testing.expectEqual(!hidden, picker.getVisible() != 0);
    try std.testing.expectEqual(1, win.handleWindowShortcut(matcher.pressKey(bindings, toggle, 'T')));
    try std.testing.expectEqual(hidden, picker.getVisible() != 0);
    state.active_window = null;
    state.sessions.clearRetainingCapacity();
    active.unref();
    try win.showSessions();
    try std.testing.expect(win.displayed == null and window.getFocus() == win.splash);
    try std.testing.expect(win.context.session_picker == null);
    const backdrop = win.layout.as(gtk.Widget).getFirstChild().?;
    try std.testing.expect(win.content.as(gtk.Widget).getParent() == backdrop);
    try std.testing.expect(win.backdrop.getParent() == backdrop);
    win.toggleSessionPicker();
    try state.sessions.append(arena, .{ .id = .{ .session_id = "other" }, .label = "default" });
    try win.showSessions();
    try std.testing.expect(win.context.session_picker == null);
    const other = try Window.create(state.alloc, .{ .session_id = "other" }, "w2", .{ .window_id = "w2" });
    try state.sessions.items[0].windows.append(arena, other);
    state.active_window = other;
    try win.showSessions();
    try std.testing.expectEqual(hidden, win.context.session_picker.?.widget.getVisible() != 0);
}
