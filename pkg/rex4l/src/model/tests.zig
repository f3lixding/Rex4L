const std = @import("std");
const AppState = @import("AppState.zig");
const PaneKey = @import("PaneKey.zig");
const Overview = @import("../rex/SessionOverview.zig");
const View = @import("../rex/protocol.zig").View;
const expect = std.testing.expect;
const alloc = std.testing.allocator;
const sid: @import("../SessionKey.zig") = .{ .session_id = "s" };
const rect = [4]f64{ 0, 0, 1, 1 };
const single: View.Window = .{
    .window_id = "w",
    .layers = &.{.{
        .layout = .{ .rect = rect, .block_id = "p" },
        .blocks = &.{.{ .block_id = "p", .creator_name = "com.superlogical.terminal" }},
    }},
};
const split: View.Window = .{
    .window_id = "w",
    .layers = &.{.{
        .layout = .{ .rect = rect, .split = &.{
            .direction = .horizontal,
            .ratio = 0.5,
            .before = .{ .rect = rect, .block_id = "sibling" },
            .after = .{ .rect = rect, .block_id = "p" },
        } },
        .blocks = &.{
            .{ .block_id = "p", .creator_name = "com.superlogical.terminal" },
            .{ .block_id = "sibling", .creator_name = "com.superlogical.terminal" },
        },
    }},
};

// Reconcile a borrowed snapshot. No GTK widgets or server connections required.
fn reconcile(state: *AppState, windows: []const View.Window) !void {
    var entries = [_]Overview.Entry{.{
        .session = .{ .session_id = "s", .label = "session" },
        .details = .{ .view = .{ .session_id = "s", .revision = 1, .windows = windows } },
        .backing = undefined,
    }};
    try state.reconcile(.{ .alloc = alloc, .entries = .fromOwnedSlice(&entries) });
}

const box_sid: @import("../SessionKey.zig") = .{ .host_id = "box", .session_id = "s" };

fn reportHost(state: *AppState, host: []const u8, status: enum { ok, failed, empty }) !void {
    var entries = [_]Overview.Entry{.{
        .session = .{ .session_id = "s", .label = "session" },
        .details = if (status == .failed) .{ .view_error = .{ .code = "unavailable" } } else .{ .view = .{ .session_id = "s", .revision = 1, .windows = &.{single} } },
        .backing = undefined,
    }};
    try state.reconcile(.{ .alloc = alloc, .host = host, .entries = if (status == .empty) .empty else .fromOwnedSlice(&entries) });
}

test "forgetting a host retires only its streams and clears pending navigation" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try reportHost(&state, "", .ok);
    try reportHost(&state, "box", .ok);
    try state.hosts.apply(alloc, .{ .status = .{ .id = "box" } });
    const remote = state.locate(box_sid, "p").?;
    state.setActiveWindow(remote.window);
    remote.block().subscribed = true;
    _ = try state.selectCreated(.{ .host_id = "box", .window_id = "pending" });
    const change = try state.apply(std.testing.io, .{ .host_removed = "box" });
    try expect(change == .sessions and state.sessionById(box_sid) == null);
    try expect(state.pending == null and !state.hosts.status.contains("box"));
    try expect(state.active_window == state.locate(sid, "p").?.window);
    try expect(state.retired.items.len == 1 and state.retired.items[0].session_key.eql(box_sid));
}

test "same session, window and block IDs remain isolated across host snapshots" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try reportHost(&state, "", .ok);
    const local = state.locate(sid, "p").?.window;
    try expect(try state.selectCreated(.{ .host_id = "box", .window_id = "w" }) == null);
    try reportHost(&state, "box", .ok);
    const remote = state.locate(box_sid, "p").?.window;
    try expect(remote != local and state.active_window == remote);
    try reportHost(&state, "box", .failed);
    try reportHost(&state, "", .ok);
    try expect(state.locate(box_sid, "p").?.window == remote);
    try expect(state.locate(sid, "p").?.window == local);
    try reportHost(&state, "box", .empty);
    try expect(state.sessionById(box_sid) == null and state.active_window == local);
}

test "workspace survives a restart with a changed font config and new windows" {
    const Store = @import("../WorkspaceStore.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var startup = std.heap.ArenaAllocator.init(alloc);
    defer startup.deinit();
    var store: Store = .{ .dir = tmp.dir, .path = "state/workspace.json" };
    var entries = [_]Overview.Entry{
        .{ .session = .{ .session_id = "a", .label = "A" }, .details = .{ .view = .{ .session_id = "a", .revision = 1, .active_window_id = "a1", .windows = &.{.{ .window_id = "a1" }} } }, .backing = undefined },
        .{ .session = .{ .session_id = "b", .label = "B" }, .details = .{ .view = .{ .session_id = "b", .revision = 1, .active_window_id = "b1", .windows = &.{ .{ .window_id = "b1" }, split } } }, .backing = undefined },
    };
    const overview: Overview = .{ .alloc = alloc, .entries = .fromOwnedSlice(&entries) };
    {
        var state = AppState.init(alloc);
        defer state.deinit();
        state.default_font_size = 12;
        try store.restore(io, startup.allocator(), &state, 12);
        try state.reconcile(overview);
        try store.save(io, &state, 12);
        const loc = state.locate(.{ .session_id = "b" }, "p").?;
        const w = loc.window;
        state.setActiveWindow(w);
        w.focus_index = 1;
        w.scrolling.enabled = true;
        w.scrolling.offset = 120;
        w.scrolling.columns[0] = .{ .index = 1, .fraction = 0.75 };
        w.scrolling.columns[1] = .{ .index = 0 };
        w.canvas = .{ .center = .{ 0.25, 0.6 }, .zoom = 2, .raised = 1234 };
        state.zoom(loc, .all, 2);
        state.zoom(loc, .active, 3);
        try store.save(io, &state, 12);
    }
    var restarted = AppState.init(alloc);
    defer restarted.deinit();
    try store.restore(io, startup.allocator(), &restarted, 14);
    try restarted.reconcile(overview);
    const w = restarted.active_window.?;
    try expect(w == restarted.sessionById(.{ .session_id = "b" }).?.find("w").?);
    try expect(restarted.lastSessionWindow() == restarted.sessionById(.{ .session_id = "a" }).?.find("a1"));
    try expect(w.focus_index == 1 and w.scrolling.enabled and w.scrolling.offset == 120);
    try expect(w.scrolling.columns[0].index == 1 and w.scrolling.columns[0].fraction == 0.75);
    try expect(w.canvas.center.?[0] == 0.25 and w.canvas.zoom == 2 and w.canvas.raised > 0);
    try expect(restarted.default_font_size == 16);
    try expect(restarted.locate(.{ .session_id = "b" }, "p").?.block().font_size == 19);
    try expect(restarted.locate(.{ .session_id = "b" }, "sibling").?.block().font_size == 16);
    try restarted.reconcile(overview);
    try expect(restarted.active_window == w);
    var extra = single;
    extra.window_id = "b1";
    entries[1].details.view.windows = &.{ .{ .window_id = "new" }, extra };
    var fallback = AppState.init(alloc);
    defer fallback.deinit();
    try store.restore(io, startup.allocator(), &fallback, 14);
    try fallback.reconcile(overview);
    try expect(fallback.active_window == fallback.sessionById(.{ .session_id = "b" }).?.find("b1"));
    try expect(fallback.active_window.?.visible()[0].font_size == 16);
}

test "checkpoints keep offline and failed hosts until successful discovery" {
    const Store = @import("../WorkspaceStore.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var store: Store = .{ .dir = tmp.dir, .path = "workspace.json" };
    {
        var state = AppState.init(alloc);
        defer state.deinit();
        try reportHost(&state, "", .ok);
        try reportHost(&state, "box", .ok);
        const remote = state.locate(box_sid, "p").?.window;
        remote.canvas.zoom = 3;
        state.setActiveWindow(remote);
        try store.save(io, &state, 12);
    }
    {
        var state = AppState.init(alloc);
        defer state.deinit();
        try store.restore(io, arena.allocator(), &state, 12);
        try reportHost(&state, "", .ok);
        state.active_window.?.canvas.zoom = 2;
        try store.save(io, &state, 12);
        try reportHost(&state, "box", .failed);
        state.active_window.?.canvas.zoom = 2.5;
        try store.save(io, &state, 12);
    }
    var state = AppState.init(alloc);
    defer state.deinit();
    try store.restore(io, arena.allocator(), &state, 12);
    try reportHost(&state, "", .ok);
    try expect(state.active_window.?.canvas.zoom == 2.5);
    state.setActiveWindow(state.active_window.?); // GTK presents the fallback.
    try reportHost(&state, "box", .ok);
    try expect(state.active_window.?.canvas.zoom == 3);
    try expect(state.lastSessionWindow().?.canvas.zoom == 2.5);
    state.active_window.?.canvas.zoom = 1;
    try reportHost(&state, "box", .ok);
    try expect(state.active_window.?.canvas.zoom == 1);
    try reportHost(&state, "box", .empty);
    const saved = try state.captureWorkspace(arena.allocator(), 12);
    try expect(saved.sessions.len == 1);
}

test "pending restoration consumes entries in place only for authoritative host reports" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try state.restoreWorkspace(.{ .sessions = &.{
        .{ .id = sid },
        .{ .id = .{ .host_id = "box", .session_id = "deleted" } },
        .{ .id = box_sid },
    } }, 12);
    const storage = state.unrestored.sessions.items.ptr;
    try reportHost(&state, "box", .failed);
    try expect(state.unrestored.sessions.items.len == 2);
    try reportHost(&state, "", .ok);
    try expect(state.unrestored.sessions.items.ptr == storage);
    try expect(state.unrestored.sessions.items.len == 1);
    try expect(state.unrestored.sessions.items[0].id.eql(box_sid));
    try reportHost(&state, "box", .ok);
    try expect(state.unrestored.sessions.items.len == 0);
}

test "late discovery restores preferences without overriding an explicit switch" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try state.restoreWorkspace(.{ .active_session = box_sid, .sessions = &.{.{ .id = box_sid, .windows = &.{.{ .id = "w", .zoom = 2 }} }} }, 12);
    try reportHost(&state, "", .ok);
    try reportHost(&state, "other", .ok);
    const selected = state.locate(.{ .host_id = "other", .session_id = "s" }, "p").?.window;
    state.setActiveWindow(selected);
    try reportHost(&state, "box", .ok);
    try expect(state.active_window == selected);
    try expect(state.locate(box_sid, "p").?.window.canvas.zoom == 2);
}

test "workspace snapshot owns IDs, skips stale panes and rejects unknown versions" {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = blk: {
        var state = AppState.init(alloc);
        defer state.deinit();
        state.default_font_size = 12;
        try reconcile(&state, &.{split});
        state.active_window.?.scrolling.enabled = true;
        state.active_window.?.scrolling.column(1).fraction = 0.8;
        break :blk try state.captureWorkspace(a, 12);
    };
    var restarted = AppState.init(alloc);
    defer restarted.deinit();
    try restarted.restoreWorkspace(try AppState.SerializableAppState.decode(a, try saved.encode(a)), 12);
    try reconcile(&restarted, &.{single});
    const w = restarted.active_window.?;
    try expect(w.focus_index == 0 and w.scrolling.enabled and w.scrolling.column(0).fraction == 0.8);
    try std.testing.expectError(error.UnsupportedWorkspaceVersion, AppState.SerializableAppState.decode(a, "{\"version\":3}"));
}

test "last session toggles to the window left behind and survives reconciliation" {
    var state = AppState.init(alloc);
    defer state.deinit();
    var entries = [_]Overview.Entry{
        .{
            .session = .{ .session_id = "a", .label = "A" },
            .details = .{ .view = .{ .session_id = "a", .revision = 1, .windows = &.{ .{ .window_id = "a1" }, .{ .window_id = "a2" } } } },
            .backing = undefined,
        },
        .{
            .session = .{ .session_id = "b", .label = "B" },
            .details = .{ .view = .{ .session_id = "b", .revision = 1, .windows = &.{.{ .window_id = "b1" }} } },
            .backing = undefined,
        },
    };
    const overview: Overview = .{ .alloc = alloc, .entries = .fromOwnedSlice(&entries) };
    try state.reconcile(overview);
    try expect(state.lastSessionWindow() == null);
    const a2 = state.sessionById(.{ .session_id = "a" }).?.find("a2").?;
    const b1 = state.sessionById(.{ .session_id = "b" }).?.find("b1").?;
    state.setActiveWindow(a2);
    try expect(state.lastSessionWindow() == null);
    state.setActiveWindow(b1);
    try state.reconcile(overview);
    try expect(state.lastSessionWindow() == a2);
    state.setActiveWindow(state.lastSessionWindow().?);
    try expect(state.lastSessionWindow() == b1);
    try state.reconcile(.{ .alloc = alloc, .entries = .fromOwnedSlice(entries[0..1]) });
    try expect(state.lastSessionWindow() == null);
}

test "pane zoom follows block identity and global zoom includes hidden and future panes" {
    var state = AppState.init(alloc);
    defer state.deinit();
    state.default_font_size = 12.5;
    try reconcile(&state, &.{single});
    state.zoom(state.locate(sid, "p").?, .active, 1);
    const other: View.Window = .{
        .window_id = "other",
        .layers = &.{.{
            .layout = .{ .rect = rect, .block_id = "hidden" },
            .blocks = &.{.{ .block_id = "hidden", .creator_name = "com.superlogical.terminal" }},
        }},
    };
    try reconcile(&state, &.{ split, other });
    const p = state.locate(sid, "p").?;
    const sibling = state.locate(sid, "sibling").?;
    try expect(p.block().font_size == 13.5 and sibling.block().font_size == 12.5);
    state.zoom(p, .all, -1);
    const hidden = state.locate(sid, "hidden").?;
    try expect(hidden.window != state.active_window and hidden.block().font_size == 11.5);
    try expect(p.block().font_size == 12.5 and sibling.block().font_size == 11.5);
    try reconcile(&state, &.{single});
    try reconcile(&state, &.{split});
    try expect(state.locate(sid, "sibling").?.block().font_size == 11.5);
    const current = state.locate(sid, "p").?;
    state.zoom(current, .active, -200);
    try expect(current.block().font_size == 1);
    state.zoom(current, .all, 200);
    try expect(current.block().font_size == 128 and state.default_font_size == 128);
}

test "adding a sibling preserves a hidden pane's subscription, replica, and queued output destination" {
    const io = std.testing.io;
    const vt = @import("ghostty-vt");
    var source = try @import("../terminal/Emulator.zig").initPreview(io, alloc, .{ .cols = 12, .rows = 3 });
    defer source.deinit();
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    try vt.snapshot.encode(alloc, &bytes.writer, source.terminal, .{ .continuation = .ground });
    var state = AppState.init(alloc);
    defer state.deinit();
    try reconcile(&state, &.{ .{ .window_id = "other" }, single });
    const first = (try state.snapshot(io, sid, "p", bytes.written())).?;
    try expect(first.window != state.active_window);
    first.block().subscribed = true;
    const rep = first.block().replica.?;
    const key = try PaneKey.fromParts(alloc, sid, "p");
    defer key.deinit(alloc);
    var a = [_]u8{'A'};
    var b = [_]u8{'B'};
    _ = try state.apply(io, .{ .output = .{ .key = key, .bytes = &a } });
    _ = try state.apply(io, .{ .resize = .{ .key = key, .size = .{ .columns = 20, .rows = 4, .cell_width_px = 0, .cell_height_px = 0 } } });
    try reconcile(&state, &.{ .{ .window_id = "other" }, split });
    const loc = state.lookup(key).?;
    try expect(loc.index == 1 and loc.block().subscribed);
    try expect(!loc.window.tiled.blocks[0].subscribed);
    try expect(loc.block().replica == rep);
    const change = try state.apply(io, .{ .output = .{ .key = key, .bytes = &b } });
    try expect(change.output.location.block() == loc.block());
    var render: vt.RenderState = .empty;
    defer render.deinit(alloc);
    try rep.emulator.updateRenderState(&render);
    const cells = render.row_data.items(.cells)[0];
    try std.testing.expectEqual(@as(u21, 'A'), cells.get(0).raw.codepoint());
    try std.testing.expectEqual(@as(u21, 'B'), cells.get(1).raw.codepoint());
    try std.testing.expectEqual(@as(u16, 20), rep.emulator.terminal.cols);
    _ = try state.apply(io, .{ .stream_closed = key });
    try expect(loc.block().retry_stream);
    state.sessionReconnected(sid);
    try expect(!loc.block().subscribed and !loc.block().retry_stream);
    try expect(state.active_window.?.renew_ownership and !loc.window.renew_ownership);
    _ = try state.snapshot(io, sid, "p", bytes.written());
    try expect(state.lookup(key).?.block().replica == rep);
    try std.testing.expectEqual(@as(u16, 12), rep.emulator.terminal.cols);
}

test "unchanged windows retain identity and local layout; replacement can coexist with staged presentation" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try reconcile(&state, &.{split});
    const original = state.active_window.?.ref();
    defer original.unref();
    original.focus_index = 1;
    original.scrolling.enabled = true;
    original.scrolling.offset = 150;
    original.scrolling.column(1).fraction = 0.75;
    original.swapColumns(0);
    original.tiled.blocks[0].subscribed = true;
    var renamed = split;
    renamed.label = "renamed";
    try reconcile(&state, &.{renamed});
    try expect(state.active_window == original);
    try std.testing.expectEqualStrings("renamed", original.window_label);
    try expect(original.focus_index == 1 and original.scrolling.columns[0].index == 1);
    try reconcile(&state, &.{single});
    const replacement = state.active_window.?;
    try expect(!state.contains(original));
    try expect(original.visible().len == 2 and replacement.visible().len == 1);
    try expect(replacement.scrolling.enabled and replacement.scrolling.offset == 150);
    try expect(replacement.scrolling.column(0).fraction == 0.75);
    try expect(state.retired.items.len == 1);
    try std.testing.expectEqualStrings("sibling", state.retired.items[0].block_id);
}

test "recent pane toggles back without recording repeated focus" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try reconcile(&state, &.{split});
    const window = state.active_window.?;
    try expect(window.navigationTarget(.pane_toggle_last) == null);
    window.setFocus(1);
    window.setFocus(1);
    window.setFocus(window.navigationTarget(.pane_toggle_last).?);
    try expect(window.focus_index == 0);
    try expect(window.navigationTarget(.pane_toggle_last) == 1);
}

test "recent window follows identity across reorder and toggles back" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try reconcile(&state, &.{ .{ .window_id = "a" }, .{ .window_id = "b" } });
    state.setActiveWindow(state.sessionById(sid).?.find("b").?);
    try reconcile(&state, &.{ .{ .window_id = "b" }, .{ .window_id = "a" } });
    const session = state.sessionById(sid).?;
    state.setActiveWindow(session.target(state.active_window.?, .recent).?);
    try expect(state.active_window == session.find("a"));
    try expect(session.recent == session.find("b"));
}

test "pending selection, tab numbers and wrap in server order" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try expect(try state.selectCreated(.{ .window_id = "b" }) == null);
    try reconcile(&state, &.{ .{ .window_id = "a" }, .{ .window_id = "b" }, .{ .window_id = "c" } });
    const session = state.sessionById(sid).?;
    const windows = session.windows.items;
    try expect(state.pending == null and state.active_window == windows[1]);
    try expect(session.target(windows[0], .next) == windows[1]);
    try expect(session.target(windows[0], .previous) == windows[2]);
    try expect(session.target(windows[2], .next) == windows[0]);
    try expect(session.target(windows[1], .{ .index = 0 }) == windows[0]);
    try expect(session.target(windows[1], .{ .index = 3 }) == null);
}

fn reconcileFailure(a: std.mem.Allocator) !void {
    var state = AppState.init(a);
    defer state.deinit();
    const other: View.Window = .{ .window_id = "other", .label = "old" };
    try reconcile(&state, &.{ split, other });
    const before = state.active_window.?;
    const retained = state.sessionById(sid).?.find("other").?;
    before.tiled.blocks[0].subscribed = true;
    _ = try state.selectCreated(.{ .window_id = "pending" });
    var renamed = other;
    renamed.label = "new";
    reconcile(&state, &.{ renamed, single }) catch |err| {
        try expect(state.active_window == before and before.visible().len == 2);
        try std.testing.expectEqualStrings("old", retained.window_label);
        try expect(retained.refs == 1);
        try expect(state.retired.items.len == 0 and state.pending != null);
        return err;
    };
}

test "failed reconciliation does not partially retire blocks or invalidate the active window" {
    try std.testing.checkAllAllocationFailures(alloc, reconcileFailure, .{});
}

test "directional focus resumes once from the zoomed pane after the split returns" {
    const commands = @import("../command.zig");
    const Recorder = struct {
        selections: usize = 0,

        fn enqueue(ptr: *anyopaque, ctx: commands.Context, cmd: commands.Command) @import("../RunCtx.zig").RunCtxError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            switch (cmd) {
                .open_window => {},
                .pane_select => |target| {
                    if (!std.mem.eql(u8, ctx.block_id.?, "p") or !std.mem.eql(u8, target.id, "sibling")) return error.MissingTarget;
                    self.selections += 1;
                },
                else => unreachable,
            }
        }
    };
    var state = AppState.init(alloc);
    defer state.deinit();
    var recorder: Recorder = .{};
    const subscriptions: @import("../rex/Subscriptions.zig") = .{
        .state = &state,
        .run_ctx = .{ .ptr = &recorder, .enqueue = Recorder.enqueue },
    };
    var zoomed = split;
    zoomed.zoomed_block_id = "p";
    try reconcile(&state, &.{zoomed});
    try expect(state.active_window.?.zoomed);
    state.active_window.?.focus_after_unzoom = .left;
    try reconcile(&state, &.{split});
    const restored = state.active_window.?;
    try expect(!restored.zoomed and restored.focus_index == 1);
    try subscriptions.open(restored, false);
    try expect(restored.focus_index == 0);
    try subscriptions.open(restored, false);
    try expect(recorder.selections == 1);

    // Moving beyond the right edge still restores the layout without wrapping.
    try reconcile(&state, &.{zoomed});
    state.active_window.?.focus_after_unzoom = .right;
    try reconcile(&state, &.{split});
    try subscriptions.open(state.active_window.?, false);
    try expect(state.active_window.?.focus_index == 1 and recorder.selections == 1);
}

test "unchanged snapshots avoid allocating candidate windows and labels" {
    var counter = std.testing.FailingAllocator.init(alloc, .{});
    var state = AppState.init(counter.allocator());
    defer state.deinit();
    try reconcile(&state, &.{split});
    const original = state.active_window.?;
    const label = original.window_label.ptr;
    const initial = counter.allocations;
    try reconcile(&state, &.{split});
    try expect(counter.allocations - initial < initial);
    try expect(state.active_window == original and original.window_label.ptr == label);
    try expect(original.refs == 1);
}

test "layout matching checks geometry, hidden blocks and zoom state" {
    var state = AppState.init(alloc);
    defer state.deinit();
    try reconcile(&state, &.{split});
    const original = state.active_window.?;
    var layer = split.layers.?[0];
    var changed = split;
    layer.bounds = .{ 0, 0, 0.75, 1 };
    changed.layers = &.{layer};
    try expect(!original.matchesLayout(changed));
    var zoomed = split;
    zoomed.zoomed_block_id = "p";
    try reconcile(&state, &.{zoomed});
    const with_hidden = state.active_window.?;
    try expect(with_hidden.matchesLayout(zoomed));
    var only = single;
    only.zoomed_block_id = "p";
    try expect(!with_hidden.matchesLayout(only));
    try reconcile(&state, &.{only});
    try expect(!state.active_window.?.matchesLayout(single));
}

test "reordered windows reuse by id, not by tab position" {
    var state = AppState.init(alloc);
    defer state.deinit();
    const one: View.Window = .{ .window_id = "one" };
    const other: View.Window = .{ .window_id = "other" };
    try reconcile(&state, &.{ one, other });
    const first = state.active_window.?;
    const second = state.sessionById(sid).?.windows.items[1];
    try reconcile(&state, &.{ other, one });
    const windows = state.sessionById(sid).?.windows.items;
    try expect(windows[0] == second and windows[1] == first);
    try expect(state.active_window == first);
}
