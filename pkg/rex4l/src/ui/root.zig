const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gtk = @import("gtk");
const gobject = @import("gobject");

const MainWindow = @import("application_window.zig").MainWindow;
const SessionOverview = @import("../rex/root.zig").SessionOverview;
pub const RunCtx = @import("RunCtx.zig");

const UiContext = struct {
    run_ctx: RunCtx,
    app: *gtk.Application,
    io: std.Io,
    alloc: std.mem.Allocator,
    updates: *PaneQueue,
};

pub const PaneKey = @import("PaneKey.zig");
pub const PaneUpdate = union(enum) {
    sessions: SessionOverview,
    snapshot: Snapshot,
    output: struct { key: PaneKey, bytes: []u8 },
    resize: struct { key: PaneKey, size: RunCtx.Size },
    pane_failed: struct { generation: u64, err: anyerror },
    failed: anyerror,

    pub const Snapshot = struct {
        generation: u64,
        storage: []u8,
        bytes: []const u8,
        session_id: []const u8,
        block_id: []const u8,
    };

    pub fn deinit(self: PaneUpdate, alloc: std.mem.Allocator) void {
        switch (self) {
            .snapshot => |snapshot| alloc.free(snapshot.storage),
            .sessions => |overview| {
                var owned = overview;
                owned.deinit();
            },
            .output => |output| {
                output.key.deinit(alloc);
                alloc.free(output.bytes);
            },
            .resize => |r| r.key.deinit(alloc),
            .failed, .pane_failed => {},
        }
    }
};

pub const PaneQueue = std.Io.Queue(PaneUpdate);

pub fn run(run_ctx: RunCtx, io: std.Io, alloc: std.mem.Allocator, updates: *PaneQueue) void {
    const app = gtk.Application.new("com.github.f3lixding.Rex4L", .{});
    defer app.unref();

    var ctx: UiContext = .{ .run_ctx = run_ctx, .app = app, .io = io, .alloc = alloc, .updates = updates };
    _ = gio.Application.signals.activate.connect(app, *UiContext, activate, &ctx, .{});

    // Drain the local handoff queue on the GTK thread; network I/O stays on the worker.
    const source = glib.timeoutAdd(2, drain, &ctx);
    defer _ = glib.Source.remove(source);

    _ = app.as(gio.Application).run(0, null);
}

fn activate(application: *gtk.Application, _: *UiContext) callconv(.c) void {
    if (application.getActiveWindow()) |window| {
        window.present();
        return;
    }
    const window = MainWindow.new(application);
    window.present();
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
            .sessions => |overview| window.showSessions(ctx.alloc, ctx.run_ctx, overview) catch |err| window.showError(err),
            .snapshot => |s| window.showTerminal(ctx.io, ctx.alloc, ctx.run_ctx, s.generation, s.bytes, s.session_id, s.block_id) catch |err| window.showError(err),
            .output => |out| if (window.terminal(out.key)) |t| {
                t.replica.emulator.feed(out.bytes);
                if (t.view) |view| view.didFeed(out.bytes);
            },
            .resize => |r| if (window.terminal(r.key)) |t| {
                t.replica.resize(r.size) catch |err| window.showError(err);
                if (t.view) |view| view.didResize();
            },
            .pane_failed => |failure| if (window.active_window != null and window.active_window.?.attachment == failure.generation) window.showError(failure.err),
            .failed => |err| window.showError(err),
        }
    }

    window.subscribeNext();
    if (window.terminal_area) |area| area.refresh();
    return 1;
}
