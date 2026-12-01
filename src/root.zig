const std = @import("std");
const ui = @import("ui/root.zig");
const terminal = @import("terminal/root.zig");
const rex = @import("rex/root.zig");

const KeyParams = rex.protocol.ClientKey.Params;

const WindowRequest = struct {
    arena: std.heap.ArenaAllocator,
    generation: u64,
    session_id: []const u8,
    blocks: []const []const u8,
    take: bool,
};

const Command = union(enum) {
    key: QueuedKey,
    open: WindowRequest,
    resize: struct { generation: u64, index: usize, size: ui.RunCtx.Size },

    fn deinit(self: *Command) void {
        switch (self.*) {
            .key => |*key| key.arena.deinit(),
            .open => |*window| window.arena.deinit(),
            .resize => {},
        }
    }
};

const CommandQueue = std.Io.Queue(Command);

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
    commands: CommandQueue = undefined,

    const ui_commands: ui.RunCtx.VTable = .{
        .open_window = enqueueWindow,
        .resize_pane = enqueueResize,
        .send_key = enqueueKey,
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

    /// This is the entry point of the app. It does the following:
    /// - A control worker thread owns the Rex connection and is the main control loop.
    /// - GTK runs on the main thread.
    pub fn run(self: *App) !void {
        var storage: [4]ui.PaneUpdate = undefined;
        var updates = ui.PaneQueue.init(&storage);
        var command_storage: [64]Command = undefined;
        self.commands = CommandQueue.init(&command_storage);

        defer {
            self.commands.close(self.io);
            updates.close(self.io);

            while (self.commands.getOneUncancelable(self.io)) |queued| {
                var command = queued;
                command.deinit();
            } else |_| {}

            while (updates.getOneUncancelable(self.io)) |item| {
                item.deinit(self.alloc);
            } else |_| {}
        }

        var ingress_fut = try self.io.concurrent(ingress, .{ self, &updates });
        defer {
            updates.close(self.io);
            ingress_fut.cancel(self.io);
        }

        var egress_fut = try self.io.concurrent(egress, .{ self, &updates });
        defer {
            self.commands.close(self.io);
            updates.close(self.io);
            egress_fut.cancel(self.io);
        }

        ui.run(.{ .ptr = self, .vtable = &ui_commands }, self.io, self.alloc, &updates);
    }

    fn ingress(self: *App, updates: *ui.PaneQueue) void {
        self.discoverSessions(updates) catch |err| reportFailure(self.io, updates, err);
    }

    fn reportFailure(io: std.Io, updates: *ui.PaneQueue, err: anyerror) void {
        if (err == error.Canceled or err == error.Closed) return;
        updates.putOne(io, .{ .failed = err }) catch {};
    }

    fn discoverSessions(self: *App, updates: *ui.PaneQueue) !void {
        const protocol = rex.protocol;
        const client = try rex.Client.connect(self.io, self.alloc, self.socket_path);
        defer client.deinit();

        // Listing alone does not authorize session.view. This grants access
        // on this connection without joining any individual session.
        const attach_reply = try client.call(protocol.SessionAttachAll, .{ .event_scope = .session });
        defer attach_reply.deinit();

        const sessions = try attach_reply.value.parseResult(protocol.SessionAttachAll, self.alloc);
        defer sessions.deinit();

        var overview: rex.SessionOverview = .{ .alloc = self.alloc };
        errdefer overview.deinit();
        for (sessions.value.sessions orelse &.{}) |session| {
            const reply = try client.call(protocol.SessionView, .{ .session_id = session.session_id });
            errdefer reply.deinit();
            try overview.append(session, reply);
        }
        try updates.putOne(self.io, .{ .sessions = overview });
    }

    /// Rex server requires credentials to be connected
    fn paneTicket(self: *App, session_id: []const u8, block_id: []const u8) !std.json.Parsed(rex.protocol.DataConnect.Result) {
        const protocol = rex.protocol;

        const data_reply = try self.client.call(protocol.DataConnect, .{ .session_id = session_id, .block_id = block_id });
        defer data_reply.deinit();

        // parseResult can borrow the reply's string storage.
        var ticket = try data_reply.value.parseResult(protocol.DataConnect, self.alloc);
        errdefer ticket.deinit();

        ticket.value.ticket = try ticket.arena.allocator().dupe(u8, ticket.value.ticket);

        return ticket;
    }

    const PaneTarget = struct { generation: u64, index: usize, session_id: []const u8, block_id: []const u8 };

    fn readPane(self: *App, updates: *ui.PaneQueue, target: PaneTarget, ticket: std.json.Parsed(rex.protocol.DataConnect.Result)) std.Io.Cancelable!void {
        defer ticket.deinit();

        self.streamPane(updates, target, ticket.value.ticket) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            // A socket read can wrap cancellation in ReadFailed. Don't wait
            // for queue space here while the egress worker is joining us.
            _ = updates.putUncancelable(self.io, &.{.{ .pane_failed = .{ .generation = target.generation, .err = err } }}, 0) catch 0;
        };
    }

    fn postPaneFailure(io: std.Io, updates: *ui.PaneQueue, generation: u64, err: anyerror) (std.Io.Cancelable || std.Io.QueueClosedError)!void {
        if (err == error.Canceled or err == error.Closed) return;
        try updates.putOne(io, .{ .pane_failed = .{ .generation = generation, .err = err } });
    }

    fn streamPane(self: *App, updates: *ui.PaneQueue, target: PaneTarget, ticket: []const u8) !void {
        const session_id = target.session_id;
        const block_id = target.block_id;
        var stream: rex.TerminalStream = undefined;

        try stream.open(self.io, self.alloc, self.socket_path, ticket);
        defer stream.close();

        var filter = rex.TerminalStream.OutputFilter.init(stream.nonce);
        defer filter.deinit(self.alloc);

        const sink: OutputSink = .{ .app = self, .updates = updates, .target = target };
        {
            const initial = try stream.readSnapshot(self.alloc);
            defer self.alloc.free(initial.bytes);
            // Keep the snapshot and its pane IDs in one queue-owned allocation.
            const snapshot = try std.mem.concat(self.alloc, u8, &.{ initial.bytes[0..initial.end], session_id, block_id });
            updates.putOne(self.io, .{ .snapshot = .{
                .generation = target.generation,
                .index = target.index,
                .storage = snapshot,
                .bytes = snapshot[0..initial.end],
                .session_id = snapshot[initial.end..][0..session_id.len],
                .block_id = snapshot[initial.end + session_id.len ..],
            } }) catch |err| {
                self.alloc.free(snapshot);
                return err;
            };
            try filter.dispatch(self.alloc, initial.bytes[initial.end..], sink);
        }

        while (true) {
            const chunk = try stream.receive(self.alloc);
            defer self.alloc.free(chunk);
            try filter.dispatch(self.alloc, chunk, sink);
        }
    }

    const OutputSink = struct {
        app: *App,
        updates: *ui.PaneQueue,
        target: PaneTarget,

        pub fn output(self: OutputSink, bytes: []const u8) !void {
            const owned = try self.app.alloc.dupe(u8, bytes);
            errdefer self.app.alloc.free(owned);
            try self.updates.putOne(self.app.io, .{ .output = .{ .generation = self.target.generation, .index = self.target.index, .bytes = owned } });
        }

        pub fn metadata(self: OutputSink, bytes: []const u8) !void {
            const data = std.json.parseFromSlice(struct {
                type: []const u8,
                cols: ?u16 = null,
                rows: ?u16 = null,
                cell_width_px: u16 = 0,
                cell_height_px: u16 = 0,
            }, self.app.alloc, bytes, .{ .ignore_unknown_fields = true }) catch return;
            defer data.deinit();
            if (!std.mem.eql(u8, data.value.type, "resize")) return;
            const cols = data.value.cols orelse return;
            const rows = data.value.rows orelse return;
            if (cols == 0 or rows == 0) return;
            try self.updates.putOne(self.app.io, .{ .resize = .{
                .generation = self.target.generation,
                .index = self.target.index,
                .size = .{ .columns = cols, .rows = rows, .cell_width_px = data.value.cell_width_px, .cell_height_px = data.value.cell_height_px },
            } });
        }
    };

    fn enqueueWindow(ctx: *anyopaque, generation: u64, session_id: []const u8, blocks: []const []const u8, take: bool) ui.RunCtx.RunCtxError!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const session = try a.dupe(u8, session_id);
        const ids = try a.alloc([]const u8, blocks.len);
        for (ids, blocks) |*id, block| id.* = try a.dupe(u8, block);
        return self.enqueue(.{ .open = .{ .arena = arena, .generation = generation, .session_id = session, .blocks = ids, .take = take } });
    }

    fn enqueueResize(ctx: *anyopaque, generation: u64, index: usize, size: ui.RunCtx.Size) ui.RunCtx.RunCtxError!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.enqueue(.{ .resize = .{ .generation = generation, .index = index, .size = size } });
    }

    fn enqueueKey(ctx: *anyopaque, session_id: []const u8, block_id: []const u8, key: rex.protocol.KeyEvent) ui.RunCtx.RunCtxError!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        var queued = try QueuedKey.init(self.alloc, session_id, block_id, key);
        errdefer queued.arena.deinit();
        return self.enqueue(.{ .key = queued });
    }

    fn enqueue(self: *App, command: Command) ui.RunCtx.RunCtxError!void {
        const count = self.commands.putUncancelable(self.io, &.{command}, 0) catch return error.ShuttingDown;
        if (count == 0) return error.QueueFull;
    }

    fn egress(self: *App, updates: *ui.PaneQueue) void {
        defer self.commands.close(self.io);
        var connected = false;
        var active: ?WindowRequest = null;
        defer if (active) |*window| window.arena.deinit();
        var readers: std.Io.Group = .init;
        defer readers.cancel(self.io);

        while (true) {
            var command = self.commands.getOne(self.io) catch return;
            var moved = false;
            defer if (!moved) command.deinit();

            if (!connected) {
                self.client.open(self.io, self.socket_path) catch |err| {
                    reportFailure(self.io, updates, err);
                    return;
                };
                connected = true;
            }

            const protocol = rex.protocol;
            switch (command) {
                .open => |window| {
                    readers.cancel(self.io);
                    if (active) |*old| {
                        defer old.arena.deinit();
                        self.callChecked(protocol.SessionDetach, .{ .session_id = old.session_id }) catch |err| {
                            if (err != error.RexRejectedRequest) return reportFailure(self.io, updates, err);
                        };
                    }
                    active = window;
                    moved = true;
                    if (window.blocks.len == 0) continue;
                    self.openReaders(updates, &readers, window) catch |err| {
                        postPaneFailure(self.io, updates, window.generation, err) catch return;
                        if (err != error.RexRejectedRequest) return;
                    };
                },
                .resize => |r| {
                    const window = active orelse continue;
                    if (r.generation != window.generation or r.index >= window.blocks.len) continue;
                    self.callChecked(protocol.TerminalResize, .{
                        .session_id = window.session_id,
                        .block_id = window.blocks[r.index],
                        .args = .{ .columns = r.size.columns, .rows = r.size.rows, .cell_width_px = r.size.cell_width_px, .cell_height_px = r.size.cell_height_px },
                    }) catch |err| {
                        postPaneFailure(self.io, updates, r.generation, err) catch return;
                        if (err != error.RexRejectedRequest) return;
                    };
                },
                .key => |queued| {
                    const window = active orelse continue;
                    if (!std.mem.eql(u8, window.session_id, queued.params.session_id)) continue;
                    for (window.blocks) |id| {
                        if (std.mem.eql(u8, id, queued.params.block_id orelse break)) {
                            self.callChecked(protocol.ClientKey, queued.params) catch |err| {
                                postPaneFailure(self.io, updates, window.generation, err) catch return;
                                if (err != error.RexRejectedRequest) return;
                            };
                            break;
                        }
                    }
                },
            }
        }
    }

    fn openReaders(self: *App, updates: *ui.PaneQueue, readers: *std.Io.Group, window: WindowRequest) !void {
        const protocol = rex.protocol;

        try self.callChecked(protocol.SessionAttach, .{ .session_id = window.session_id });
        try self.callChecked(protocol.SessionOwnBlock, .{
            .session_id = window.session_id,
            .block_ids = window.blocks,
            .mode = if (window.take) .take else .request,
        });

        for (window.blocks, 0..) |block_id, index| {
            const ticket = self.paneTicket(window.session_id, block_id) catch |err| {
                try postPaneFailure(self.io, updates, window.generation, err);
                if (err == error.RexRejectedRequest) continue;
                return err;
            };
            errdefer ticket.deinit();

            try readers.concurrent(self.io, readPane, .{ self, updates, .{
                .generation = window.generation,
                .index = index,
                .session_id = window.session_id,
                .block_id = block_id,
            }, ticket });
        }
    }

    fn callChecked(self: *App, comptime Method: type, params: Method.Params) !void {
        const reply = try self.client.call(Method, params);
        defer reply.deinit();
        if (reply.value.@"error") |failure| {
            std.log.warn("Rex {s}: {s}", .{ Method.name, failure.code });
            return error.RexRejectedRequest;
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
    var storage: [1]Command = undefined;
    app.commands = CommandQueue.init(&storage);
    defer {
        app.commands.close(io);
        while (app.commands.getOneUncancelable(io)) |item| {
            var pending = item;
            pending.deinit();
        } else |_| {}
    }

    var text = [_]u8{'a'};
    const key: rex.protocol.KeyEvent = .{ .key = "key_a", .text = &text };
    try App.enqueueKey(&app, "session:test", "block:test", key);
    try std.testing.expectError(error.QueueFull, App.enqueueKey(&app, "session:test", "block:test", key));
    text[0] = 'b';
    var queued = try app.commands.getOne(io);
    defer queued.deinit();
    try std.testing.expectEqualStrings("a", queued.key.params.key.text);
    app.commands.close(io);
    try std.testing.expectError(error.ShuttingDown, App.enqueueKey(&app, "session:test", "block:test", key));
}

test {
    _ = @import("ui/TerminalArea.zig");
    _ = terminal.Emulator;
    _ = rex;
}
