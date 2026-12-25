const std = @import("std");
const builtin = @import("builtin");
const gio = @import("gio");
const glib = @import("glib");
const gtk = @import("gtk");
const gobject = @import("gobject");

const MainWindow = @import("application_window.zig").MainWindow;
const PaneUpdate = @import("../updates.zig").PaneUpdate;
const PaneQueue = @import("../updates.zig").PaneQueue;
const ReaderInbox = @import("../pane_reader.zig").Inbox;
const RunCtx = @import("../RunCtx.zig");
const AppState = @import("../model/AppState.zig");
const Subscriptions = @import("../rex/Subscriptions.zig");

const Config = @import("../config.zig");
const WorkspaceStore = @import("../WorkspaceStore.zig");

fn env(key: [*:0]const u8) ?[]const u8 {
    return if (glib.getenv(key)) |value| std.mem.span(value) else null;
}

const UiContext = struct {
    subscriptions: Subscriptions,
    config: *const Config,
    app: *gtk.Application,
    io: std.Io,
    alloc: std.mem.Allocator,
    updates: *PaneQueue,
    reader: *ReaderInbox,
    store: ?WorkspaceStore = null,

    fn checkpoint(self: *UiContext) void {
        const store = if (self.store) |*s| s else return;
        store.save(self.io, self.subscriptions.state, self.config.appearance.font.size) catch |err| {
            std.log.warn("Cannot save Rex4L workspace: {s}", .{@errorName(err)});
        };
    }
};

pub fn run(run_ctx: RunCtx, config: *const Config, io: std.Io, alloc: std.mem.Allocator, updates: *PaneQueue, reader: *ReaderInbox) void {
    var state = AppState.init(alloc);
    defer state.deinit();
    state.default_font_size = config.appearance.font.size;

    const app = gtk.Application.new("com.github.f3lixding.Rex4L", .{});
    defer app.unref();

    const quit = gio.SimpleAction.new("quit", null);
    defer quit.unref();
    _ = gio.SimpleAction.signals.activate.connect(quit, *gtk.Application, onQuit, app, .{});
    app.as(gio.ActionMap).addAction(quit.as(gio.Action));
    if (builtin.os.tag == .macos) {
        const shortcuts = [_:null]?[*:0]const u8{"<Meta>q"};
        app.setAccelsForAction("app.quit", &shortcuts);
    }

    var ctx: UiContext = .{ .subscriptions = .{ .state = &state, .run_ctx = run_ctx }, .config = config, .app = app, .io = io, .alloc = alloc, .updates = updates, .reader = reader };
    var paths = std.heap.ArenaAllocator.init(alloc);
    defer paths.deinit();
    if (WorkspaceStore.workspacePath(paths.allocator(), env("XDG_STATE_HOME"), env("HOME"), env("REX4L_SOCKET"))) |path| {
        ctx.store = .{ .path = path };
    } else |err| std.log.warn("Workspace persistence disabled: {s}", .{@errorName(err)});
    _ = gio.Application.signals.activate.connect(app, *UiContext, activate, &ctx, .{});

    // Drain the local handoff queue on the GTK thread; network I/O stays on the worker.
    const source = glib.timeoutAdd(2, drain, &ctx);
    defer _ = glib.Source.remove(source);
    const recovery = glib.timeoutAdd(2000, recover, &ctx);
    defer _ = glib.Source.remove(recovery);

    _ = app.as(gio.Application).run(0, null);
    ctx.checkpoint();
    closeWindows(app);
}

fn closeWindows(app: *gtk.Application) void {
    while (app.getActiveWindow()) |window| {
        if (gobject.ext.cast(MainWindow, window)) |main| main.destroyForQuit() else window.destroy();
    }
}

fn onQuit(_: *gio.SimpleAction, _: ?*glib.Variant, app: *gtk.Application) callconv(.c) void {
    // Tear down pane rendering before stopping the GTK event loop.
    closeWindows(app);
    app.as(gio.Application).quit();
}

fn activate(application: *gtk.Application, ctx: *UiContext) callconv(.c) void {
    if (application.getActiveWindow()) |window| {
        window.present();
        return;
    }
    const window = MainWindow.new(application, &ctx.config.appearance, ctx.subscriptions) catch |err| {
        std.log.err("Creating main window: {s}", .{@errorName(err)});
        return;
    };
    if (window.state.loaded) window.showSessions() catch |err| window.showError(err);
    window.present();
}

fn recover(data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *UiContext = @ptrCast(@alignCast(data orelse return 0));
    ctx.checkpoint();
    ctx.subscriptions.run_ctx.dispatch(.{}, .check_connections) catch return 1;
    ctx.subscriptions.retryStreams();
    return 1;
}

fn drain(data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *UiContext = @ptrCast(@alignCast(data orelse return 0));
    const window = if (ctx.app.getActiveWindow()) |active| gobject.ext.cast(MainWindow, active) else null;

    // Feed a whole burst before yielding to paint, but bound the main-thread
    // work so continuous output cannot starve keyboard input.
    const deadline = glib.getMonotonicTime() + 1500;
    var drained = false;
    while (true) {
        if (drained and glib.getMonotonicTime() >= deadline) break;
        var item: [1]PaneUpdate = undefined;
        const count = ctx.updates.getUncancelable(ctx.io, &item, 0) catch break;

        if (count == 0) break;
        drained = true;

        const update = item[0];
        defer update.deinit(ctx.alloc);

        const state = ctx.subscriptions.state;
        const first = !state.loaded;
        const change = state.apply(ctx.io, update) catch |err| {
            if (window) |win| win.showError(err) else std.log.err("Rex: {s}", .{@errorName(err)});
            continue;
        };
        if (first and state.loaded) {
            if (ctx.store) |*store| {
                store.restore(ctx.io, state, ctx.config.appearance.font.size) catch |err| {
                    // Preserve unreadable files, especially those from a newer version.
                    store.enabled = false;
                    std.log.warn("Cannot restore Rex4L workspace {s}: {s}", .{ store.path, @errorName(err) });
                };
            }
        }
        if (window) |win| presentChange(win, change) catch |err| win.showError(err);
    }

    if (drained) ctx.reader.wake();

    ctx.subscriptions.subscribeNext() catch |err| {
        if (window) |win| win.showError(err);
    };
    if (window) |win| win.updatePresentation();
    return 1;
}

fn presentChange(window: *MainWindow, change: AppState.Change) !void {
    switch (change) {
        .snapshot, .resize, .closed => |loc| window.context.status_line.paneChanged(loc.window),
        .output => |out| window.context.status_line.paneChanged(out.location.window),
        else => {},
    }
    switch (change) {
        .none => {},
        .sessions => try window.showSessions(),
        .selection => |selected| try window.openWindow(selected, true),
        .closed => |loc| window.blockClosed(loc),
        .snapshot => |loc| try window.showTerminal(loc),
        .output => |out| if (window.activeView(out.location)) |view| view.didFeed(out.bytes),
        .resize => |loc| if (window.activeView(loc)) |view| view.didResize(),
    }
}
