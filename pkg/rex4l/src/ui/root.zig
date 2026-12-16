const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gtk = @import("gtk");
const gobject = @import("gobject");

const MainWindow = @import("application_window.zig").MainWindow;
const SessionOverview = @import("../rex/root.zig").SessionOverview;
pub const RunCtx = @import("RunCtx.zig");

const Appearance = @import("../config.zig").Appearance;
const UiContext = struct {
    run_ctx: RunCtx,
    appearance: *const Appearance,
    app: *gtk.Application,
    io: std.Io,
    alloc: std.mem.Allocator,
    updates: *PaneQueue,
};

pub const PaneKey = @import("PaneKey.zig");
pub const PaneUpdate = union(enum) {
    /// Updated session list and block layouts from the server.
    sessions: SessionOverview,
    select_window: []const u8,
    session_reconnected: []const u8,
    /// The server confirmed that the block closed.
    block_closed: PaneKey,
    /// The data socket closed; the block may still exist on the server.
    stream_closed: PaneKey,
    /// Initial terminal state for a newly subscribed block.
    snapshot: Snapshot,
    /// Incremental terminal bytes to feed into the pane's emulator.
    output: struct { key: PaneKey, bytes: []u8 },
    /// New terminal and cell dimensions reported by the server.
    resize: struct { key: PaneKey, size: RunCtx.Size },
    /// Error to display only if the affected pane is still active.
    pane_failed: struct { key: PaneKey, err: anyerror },
    /// Error to display regardless of which panes are active.
    failed: anyerror,

    pub const Snapshot = struct {
        storage: []u8,
        bytes: []const u8,
        session_id: []const u8,
        block_id: []const u8,
    };

    pub fn deinit(self: PaneUpdate, alloc: std.mem.Allocator) void {
        switch (self) {
            .block_closed, .stream_closed => |key| key.deinit(alloc),
            .snapshot => |snapshot| alloc.free(snapshot.storage),
            .select_window, .session_reconnected => |id| alloc.free(id),
            .sessions => |overview| {
                var owned = overview;
                owned.deinit();
            },
            .output => |output| {
                output.key.deinit(alloc);
                alloc.free(output.bytes);
            },
            .resize => |r| r.key.deinit(alloc),
            .pane_failed => |f| f.key.deinit(alloc),
            .failed => {},
        }
    }
};

pub const PaneQueue = std.Io.Queue(PaneUpdate);

pub fn run(run_ctx: RunCtx, appearance: *const Appearance, io: std.Io, alloc: std.mem.Allocator, updates: *PaneQueue) void {
    const app = gtk.Application.new("com.github.f3lixding.Rex4L", .{});
    defer app.unref();

    var ctx: UiContext = .{ .run_ctx = run_ctx, .appearance = appearance, .app = app, .io = io, .alloc = alloc, .updates = updates };
    _ = gio.Application.signals.activate.connect(app, *UiContext, activate, &ctx, .{});

    // Drain the local handoff queue on the GTK thread; network I/O stays on the worker.
    const source = glib.timeoutAdd(2, drain, &ctx);
    defer _ = glib.Source.remove(source);
    const recovery = glib.timeoutAdd(2000, recover, &ctx);
    defer _ = glib.Source.remove(recovery);

    _ = app.as(gio.Application).run(0, null);
}

fn activate(application: *gtk.Application, ctx: *UiContext) callconv(.c) void {
    if (application.getActiveWindow()) |window| {
        window.present();
        return;
    }
    const window = MainWindow.new(application, ctx.appearance);
    window.present();
}

fn recover(data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *UiContext = @ptrCast(@alignCast(data orelse return 0));
    ctx.run_ctx.dispatch(.{}, .check_connections) catch return 1;
    const window = gobject.ext.cast(MainWindow, ctx.app.getActiveWindow() orelse return 1) orelse return 1;
    window.retryStreams();
    return 1;
}

fn drain(data: ?*anyopaque) callconv(.c) c_int {
    const ctx: *UiContext = @ptrCast(@alignCast(data orelse return 0));
    const active = ctx.app.getActiveWindow() orelse return 1;
    const window = gobject.ext.cast(MainWindow, active) orelse return 1;

    for (0..8) |_| {
        var item: [1]PaneUpdate = undefined;
        const count = ctx.updates.getUncancelable(ctx.io, &item, 0) catch break;

        if (count == 0) break;

        const update = item[0];
        defer update.deinit(ctx.alloc);

        switch (update) {
            .select_window => |id| window.selectCreated(id) catch |err| window.showError(err),
            .block_closed => |key| window.blockClosed(key),
            .session_reconnected => |id| window.sessionReconnected(id),
            // Delay retries: block_closed can arrive later on the control socket.
            .stream_closed => |key| window.streamClosed(key),
            .sessions => |overview| window.showSessions(ctx.alloc, ctx.run_ctx, overview) catch |err| window.showError(err),
            .snapshot => |s| window.showTerminal(ctx.io, ctx.alloc, ctx.run_ctx, s.bytes, s.session_id, s.block_id) catch |err| window.showError(err),
            .output => |out| if (window.terminal(out.key)) |t| {
                t.replica.emulator.feed(out.bytes);
                if (t.view) |view| view.didFeed(out.bytes);
            },
            .resize => |r| if (window.terminal(r.key)) |t| {
                t.replica.resize(r.size) catch |err| window.showError(err);
                if (t.view) |view| view.didResize();
            },
            .pane_failed => |failure| if (window.isActivePane(failure.key)) window.showError(failure.err),
            .failed => |err| window.showError(err),
        }
    }

    window.subscribeNext();
    window.updatePresentation();
    return 1;
}
