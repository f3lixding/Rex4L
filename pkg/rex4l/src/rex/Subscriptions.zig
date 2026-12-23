//! Main-thread subscription scheduling. The worker owns sockets and receives
//! copied IDs through RunCtx; it never accesses the application model.
const std = @import("std");
const RunCtx = @import("../RunCtx.zig");
const AppState = @import("../model/AppState.zig");
const Window = @import("../model/Window.zig");
const Self = @This();

state: *AppState,
run_ctx: RunCtx,

pub fn open(self: Self, window: *Window, take: bool) !void {
    try self.subscribe(window);
    try self.request(window, if (take) .take else .request);
    if (window.zoomed) return;
    const direction = window.focus_after_unzoom orelse return;
    window.focus_after_unzoom = null;
    const target = window.navigationTarget(.{ .pane_focus = direction }) orelse return;
    try self.run_ctx.dispatch(.{ .session_id = window.session_id, .block_id = window.visible()[window.focus_index].id }, .{
        .pane_select = .{ .id = window.visible()[target].id },
    });
    window.focus_index = target;
}

fn request(self: Self, window: *Window, mode: RunCtx.OpenMode) !void {
    const alloc = self.state.alloc;
    const ids = try alloc.alloc([]const u8, window.visible().len);
    defer alloc.free(ids);
    var n: usize = 0;
    for (window.visible()) |block| {
        if (block.closed) continue;
        ids[n] = block.id;
        n += 1;
    }
    try self.run_ctx.dispatch(.{ .session_id = window.session_id }, .{ .open_window = .{ .blocks = ids[0..n], .mode = mode } });
}

fn subscribe(self: Self, window: *Window) !void {
    for (window.tiled.blocks) |*block| {
        if (block.subscribed or block.closed) continue;
        try self.run_ctx.dispatch(.{ .session_id = window.session_id }, .{ .open_window = .{ .blocks = &.{block.id}, .mode = .subscribe } });
        block.subscribed = true;
    }
}

pub fn retryStreams(self: Self) void {
    for (self.state.sessions.items) |session| for (session.windows.items) |window| {
        for (window.tiled.blocks) |*block| {
            if (!block.retry_stream or block.closed) continue;
            self.run_ctx.dispatch(.{ .session_id = session.id }, .{ .open_window = .{ .blocks = &.{block.id}, .mode = .verify_stream_close } }) catch return;
            block.retry_stream = false;
        }
    };
}

pub fn subscribeNext(self: Self) !void {
    const retired = &self.state.retired;
    while (retired.getLastOrNull()) |id| {
        self.run_ctx.dispatch(.{ .session_id = id.session() }, .{ .open_window = .{ .blocks = &.{id.block()}, .mode = .retire } }) catch return;
        retired.pop().?.deinit(self.state.alloc);
    }
    for (self.state.sessions.items) |session| for (session.windows.items) |window| {
        if (window.renew_ownership) {
            // Do not steal ownership from a client that took over while disconnected.
            if (window == self.state.active_window) self.request(window, .request) catch return;
            window.renew_ownership = false;
        }
        for (window.tiled.blocks) |block| {
            if (!block.subscribed and !block.closed) break;
        } else continue;
        self.subscribe(window) catch |err| {
            if (err != error.QueueFull) return err;
        };
        return;
    };
}
