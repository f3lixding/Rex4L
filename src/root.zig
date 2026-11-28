const std = @import("std");
const ui = @import("ui/root.zig");
const terminal = @import("terminal/root.zig");
const rex = @import("rex/root.zig");

const KeyParams = rex.protocol.ClientKey.Params;
const KeyQueue = std.Io.Queue(QueuedKey);

const QueuedKey = struct {
    arena: std.heap.ArenaAllocator,
    params: KeyParams,

    // We need to copy all the info with regards to an input event here This is
    // because the originator of the input event (i.e. TerminalView) might not
    // hold onto these value for long enough
    fn init(alloc: std.mem.Allocator, session_id: []const u8, block_id: []const u8, key: rex.protocol.KeyEvent) !QueuedKey {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();

        const a = arena.allocator();

        var owned_key = key;
        owned_key.key = try a.dupe(u8, key.key);
        owned_key.text = try a.dupe(u8, key.text);
        owned_key.mods = try a.dupe(u8, key.mods);
        owned_key.consumed_mods = try a.dupe(u8, key.consumed_mods);

        const session = try a.dupe(u8, session_id);
        const block = try a.dupe(u8, block_id);

        return .{
            .arena = arena,
            .params = .{
                .session_id = session,
                .block_id = block,
                .key = owned_key,
            },
        };
    }
};

const App = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    client: *rex.Client,
    socket_path: []const u8,
    // initialized in run before GTK can enqueue keys this is because otherwise
    // the backing memory would need to initialized as a field or on the heap
    keys: KeyQueue = undefined,

    const ui_commands: ui.RunCtx.VTable = .{
        .open_pane = paneCommandNotReady,
        .send_key = enqueueKey,
        .close_pane_view = paneCommandNotReady,
    };

    pub fn init(io: std.Io, alloc: std.mem.Allocator, socket_path: []const u8) !App {
        const client = try rex.Client.init(alloc);

        return .{
            .io = io,
            .alloc = alloc,
            .client = client,
            .socket_path = socket_path,
        };
    }

    pub fn deinit(self: App) void {
        self.client.deinit();
    }

    pub fn run(self: *App) !void {
        var storage: [4]ui.PaneUpdate = undefined;
        var updates = ui.PaneQueue.init(&storage);
        var key_storage: [64]QueuedKey = undefined;
        self.keys = KeyQueue.init(&key_storage);

        var worker = try self.io.concurrent(streamPane, .{ self, &updates });
        defer {
            updates.close(self.io);
            worker.cancel(self.io);

            while (self.keys.getOneUncancelable(self.io)) |queued| {
                var key = queued;
                key.arena.deinit();
            } else |_| {}

            while (updates.getOneUncancelable(self.io)) |item| {
                item.deinit(self.alloc);
            } else |_| {}
        }

        ui.run(.{ .ptr = self, .vtable = &ui_commands }, self.io, self.alloc, &updates);
    }

    fn streamPane(self: *App, updates: *ui.PaneQueue) void {
        defer self.keys.close(self.io);
        self.attachPane(updates) catch |err| {
            if (err == error.Canceled or err == error.Closed) return;
            updates.putOne(self.io, .{ .failed = err }) catch {};
        };
    }

    fn attachPane(self: *App, updates: *ui.PaneQueue) !void {
        const protocol = rex.protocol;
        try self.client.open(self.io, self.socket_path);

        const list_reply = try self.client.call(protocol.SessionList, .{});
        defer list_reply.deinit();

        const sessions = try list_reply.value.parseResult(protocol.SessionList, self.alloc);
        defer sessions.deinit();

        // For prototype only
        // TODO: replace this with targetted pane attachment
        var chosen: ?[]const u8 = null;
        for (sessions.value.sessions orelse &.{}) |session| {
            if (!std.mem.eql(u8, session.label, "Rex4L")) continue;
            if (chosen != null) return error.AmbiguousRex4LSession;
            chosen = session.session_id;
        }

        const session_id = chosen orelse return error.Rex4LSessionNotFound;
        const attach_reply = try self.client.call(protocol.SessionAttach, .{ .session_id = session_id });
        defer attach_reply.deinit();

        const attached = try attach_reply.value.parseResult(protocol.SessionAttach, self.alloc);
        defer attached.deinit();

        const block_id = try focusedTerminal(attached.value.view);

        {
            const ownblock_reply = try self.client.call(protocol.SessionOwnBlock, .{
                .session_id = session_id,
                .block_ids = &.{block_id},
                .mode = .request,
            });
            defer ownblock_reply.deinit();

            const result = try ownblock_reply.value.parseResult(protocol.SessionOwnBlock, self.alloc);
            defer result.deinit();

            if (result.value.blocks) |blocks| {
                // I am just going to assume that this means we had successfully acquired ownership here
                std.debug.print("Ownership acquired for {d} blocks\n", .{blocks.len});

                // TODO: take in real size of the pane here instead of a fixed size
                const resize_reply = try self.client.call(protocol.TerminalResize, .{
                    .session_id = session_id,
                    .block_id = block_id,
                    .args = .{ .columns = 200, .rows = 100 },
                });
                defer resize_reply.deinit();

                if (resize_reply.value.@"error") |e| {
                    std.debug.print("Error resizing {any}\n", .{e});
                }
            }
        }

        const data_reply = try self.client.call(protocol.DataConnect, .{ .session_id = session_id, .block_id = block_id });
        defer data_reply.deinit();

        const ticket = try data_reply.value.parseResult(protocol.DataConnect, self.alloc);
        defer ticket.deinit();

        var stream: rex.TerminalStream = undefined;
        try stream.open(self.io, self.alloc, self.socket_path, ticket.value.ticket);
        defer stream.close();

        // Setup is finished. Send keys on the attached control connection while
        // this task keeps reading from the separate data socket.
        // TODO: find a better place to run this
        var egress = try self.io.concurrent(sendKeys, .{ self, updates });
        defer egress.cancel(self.io);
        var filter = rex.TerminalStream.OutputFilter.init(stream.nonce);
        {
            const initial = try stream.readSnapshot(self.alloc);
            defer self.alloc.free(initial.bytes);
            // Keep the snapshot and its pane IDs in one queue-owned allocation.
            const snapshot = try std.mem.concat(self.alloc, u8, &.{ initial.bytes[0..initial.end], session_id, block_id });
            updates.putOne(self.io, .{ .snapshot = .{
                .storage = snapshot,
                .bytes = snapshot[0..initial.end],
                .session_id = snapshot[initial.end..][0..session_id.len],
                .block_id = snapshot[initial.end + session_id.len ..],
            } }) catch |err| {
                self.alloc.free(snapshot);
                return err;
            };
            try self.queueOutput(updates, &filter, initial.bytes[initial.end..]);
        }

        while (true) {
            const chunk = try stream.receive(self.alloc);
            defer self.alloc.free(chunk);
            try self.queueOutput(updates, &filter, chunk);
        }
    }

    fn queueOutput(self: *App, updates: *ui.PaneQueue, filter: *rex.TerminalStream.OutputFilter, bytes: []const u8) !void {
        const output = try filter.filter(self.alloc, bytes);
        errdefer self.alloc.free(output);

        if (output.len == 0) {
            self.alloc.free(output);
            return;
        }

        try updates.putOne(self.io, .{ .output = output });
    }

    fn focusedTerminal(view: rex.protocol.View) ![]const u8 {
        const active = view.active_window_id orelse return error.NoActiveWindow;
        for (view.windows orelse &.{}) |window| {
            if (!std.mem.eql(u8, window.window_id orelse continue, active)) continue;
            const focused = window.focused_block_id orelse return error.NoFocusedBlock;
            for (window.layers orelse &.{}) |layer| {
                for (layer.blocks orelse &.{}) |block| {
                    if (!std.mem.eql(u8, block.block_id orelse continue, focused)) continue;
                    if (!std.mem.eql(u8, block.creator_name, "com.superlogical.terminal")) return error.FocusedBlockIsNotTerminal;
                    return focused;
                }
            }
            return error.FocusedBlockNotFound;
        }
        return error.NoActiveWindow;
    }

    fn paneCommandNotReady(_: *anyopaque, _: []const u8, _: []const u8) ui.RunCtx.RunCtxError!void {
        return error.NotReady;
    }

    fn enqueueKey(ctx: *anyopaque, session_id: []const u8, block_id: []const u8, key: rex.protocol.KeyEvent) ui.RunCtx.RunCtxError!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        var queued = try QueuedKey.init(self.alloc, session_id, block_id, key);
        errdefer queued.arena.deinit();
        // min = 0: GTK does not wait for queue space.
        const count = self.keys.putUncancelable(self.io, &.{queued}, 0) catch return error.ShuttingDown;
        if (count == 0) return error.QueueFull;
    }

    fn sendKeys(self: *App, updates: *ui.PaneQueue) void {
        defer self.keys.close(self.io);

        while (true) {
            var queued = self.keys.getOne(self.io) catch return;
            defer queued.arena.deinit();

            const reply = self.client.call(rex.protocol.ClientKey, queued.params) catch |err| {
                if (err != error.Canceled) updates.putOne(self.io, .{ .failed = err }) catch {};
                return;
            };
            defer reply.deinit();

            if (reply.value.@"error") |failure| {
                std.log.warn("Rex rejected key input: {s}", .{failure.code});
                updates.putOne(self.io, .{ .failed = error.RexRejectedKey }) catch return;
            }
            // Successful replies do not change the screen. The data reader
            // delivers any resulting terminal output through updates.
        }
    }
};

pub fn run(io: std.Io, alloc: std.mem.Allocator, socket_path: []const u8) !void {
    var app: App = try .init(io, alloc, socket_path);
    defer app.deinit();

    try app.run();
}

test "key queue copies text and reports full or closed without waiting" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var app = try App.init(io, alloc, "");
    defer app.deinit();
    var storage: [1]QueuedKey = undefined;
    app.keys = KeyQueue.init(&storage);
    defer {
        app.keys.close(io);
        while (app.keys.getOneUncancelable(io)) |item| {
            var pending = item;
            pending.arena.deinit();
        } else |_| {}
    }

    var text = [_]u8{'a'};
    const key: rex.protocol.KeyEvent = .{ .key = "key_a", .text = &text };
    try App.enqueueKey(&app, "session:test", "block:test", key);
    try std.testing.expectError(error.QueueFull, App.enqueueKey(&app, "session:test", "block:test", key));
    text[0] = 'b';
    var queued = try app.keys.getOne(io);
    defer queued.arena.deinit();
    try std.testing.expectEqualStrings("a", queued.params.key.text);
    app.keys.close(io);
    try std.testing.expectError(error.ShuttingDown, App.enqueueKey(&app, "session:test", "block:test", key));
}

test {
    _ = terminal.Emulator;
    _ = rex;
}
