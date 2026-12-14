const std = @import("std");
const ui = @import("ui/root.zig");
const terminal = @import("terminal/root.zig");
const rex = @import("rex/root.zig");
const pane_reader = @import("pane_reader.zig");

const KeyParams = rex.protocol.ClientKey.Params;

const WindowRequest = struct {
    arena: std.heap.ArenaAllocator,
    session_id: []const u8,
    blocks: []const []const u8,
    mode: ui.RunCtx.OpenMode,
};

const Command = union(enum) {
    key: QueuedKey,
    open: WindowRequest,
    resize: struct { key: ui.PaneKey, alloc: std.mem.Allocator, size: ui.RunCtx.Size },

    fn deinit(self: *Command) void {
        switch (self.*) {
            .key => |*key| key.arena.deinit(),
            .open => |*window| window.arena.deinit(),
            .resize => |r| r.key.deinit(r.alloc),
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
    clients: std.StringHashMapUnmanaged(*rex.Client) = .empty,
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
        return .{
            .io = io,
            .alloc = alloc,
            .socket_path = socket_path,
        };
    }

    pub fn deinit(self: *App) void {
        var it = self.clients.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            e.value_ptr.*.deinit();
        }
        self.clients.deinit(self.alloc);
    }

    fn sessionClient(self: *App, id: []const u8) !*rex.Client {
        if (self.clients.get(id)) |c| return c;
        const client = try rex.Client.connect(self.io, self.alloc, self.socket_path);
        errdefer client.deinit();
        try callChecked(client, rex.protocol.SessionAttach, .{ .session_id = id });
        const owned = try self.alloc.dupe(u8, id);
        errdefer self.alloc.free(owned);
        try self.clients.put(self.alloc, owned, client);
        return client;
    }

    /// This is the entry point of the app. It does the following:
    /// - A control worker thread owns the Rex connection and is the main control loop.
    /// - An egress worker to transport GTK events into server events for the server
    /// - GTK runs on the main thread.
    pub fn run(self: *App) !void {
        // A queue for events to be ingested by GTK UI thread
        // It is being written to by all other threads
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

        var reader_storage: [32]pane_reader.Command = undefined;
        var reader_inbox = try pane_reader.Inbox.init(&reader_storage);
        defer reader_inbox.deinit();
        defer {
            reader_inbox.close(self.io);
            while (reader_inbox.queue.getOneUncancelable(self.io)) |command| {
                switch (command) {
                    .add => |p| p.destroy(),
                    .retire => |k| k.deinit(self.alloc),
                }
            } else |_| {}
        }

        // This thread is in charge of receiving metadata about various sessions
        // It is also through here that layout information is conveyed from the server to the client (via writing to updates queue)
        var discovery = try self.io.concurrent(watchSessions, .{ self, &updates });
        defer {
            updates.close(self.io);
            discovery.cancel(self.io);
        }

        // This thread is in charge of processing incoming packets from the server
        // This is mainly done with the help of `pane_reader`
        var ingress_fut = try self.io.concurrent(ingress, .{ self, &reader_inbox, &updates });
        defer {
            reader_inbox.close(self.io);
            updates.close(self.io);
            ingress_fut.cancel(self.io);
        }

        // This thread is in charge of processing what goes to the server
        // Main channel of input into this thread is via writing to its commands field, which is via App's enqueue* methods
        var egress_fut = try self.io.concurrent(egress, .{ self, &reader_inbox, &updates });
        defer {
            self.commands.close(self.io);
            updates.close(self.io);
            egress_fut.cancel(self.io);
        }

        // Main ui thread
        // GTK lives here
        ui.run(.{ .ptr = self, .vtable = &ui_commands }, self.io, self.alloc, &updates);
    }

    fn ingress(self: *App, inbox: *pane_reader.Inbox, updates: *ui.PaneQueue) void {
        defer inbox.close(self.io);

        // Currently this is one thread handling all of the ingress for every pane
        // TODO: implement a work stealing thread pool for this
        // This likely means we are going have a meta construct that owns each pane
        pane_reader.run(self.io, self.alloc, inbox, updates) catch |err| reportFailure(self.io, updates, err);
    }

    fn reportFailure(io: std.Io, updates: *ui.PaneQueue, err: anyerror) void {
        if (err == error.Canceled or err == error.Closed) return;
        updates.putOne(io, .{ .failed = err }) catch {};
    }

    fn watchSessions(self: *App, updates: *ui.PaneQueue) void {
        self.followSessions(updates) catch |err| reportFailure(self.io, updates, err);
    }

    fn followSessions(self: *App, updates: *ui.PaneQueue) !void {
        const protocol = rex.protocol;
        // Subscribe before querying the initial view. Keep RPC replies on a
        // different socket: Client.call discards interleaved unsolicited events.
        const events = try rex.Client.connect(self.io, self.alloc, self.socket_path);
        defer events.deinit();

        try callChecked(events, protocol.SessionAttachAll, .{ .event_scope = .all });
        const client = try rex.Client.connect(self.io, self.alloc, self.socket_path);
        defer client.deinit();

        try callChecked(client, protocol.SessionAttachAll, .{ .event_scope = .session });
        var previous: ?u64 = null;
        try self.discoverSessions(client, updates, &previous);

        while (true) {
            const message = try events.receive();
            defer message.deinit();

            if (message.value != .event) continue;

            switch (protocol.LayoutEvent.classify(message.value.event)) {
                .ignore => {},
                .refresh => try self.discoverSessions(client, updates, &previous),
                .closed => |c| {
                    const key = try ui.PaneKey.fromParts(self.alloc, c.session, c.block);
                    errdefer key.deinit(self.alloc);
                    try updates.putOne(self.io, .{ .block_closed = key });
                },
            }
        }
    }

    fn discoverSessions(self: *App, client: *rex.Client, updates: *ui.PaneQueue, previous: *?u64) !void {
        const protocol = rex.protocol;

        const list = try client.call(protocol.SessionList, .{});
        defer list.deinit();
        const sessions = try list.value.parseResult(protocol.SessionList, self.alloc);
        defer sessions.deinit();

        var overview: rex.SessionOverview = .{ .alloc = self.alloc };
        errdefer overview.deinit();
        for (sessions.value.sessions orelse &.{}) |session| {
            const reply = try client.call(protocol.SessionView, .{ .session_id = session.session_id });
            errdefer reply.deinit();
            try overview.append(session, reply);
        }
        var text: std.Io.Writer.Allocating = .init(self.alloc);
        defer text.deinit();
        try overview.writeText(&text.writer);
        const fingerprint = std.hash.Wyhash.hash(0, text.written());
        if (previous.* == fingerprint) {
            overview.deinit();
            return;
        }
        try updates.putOne(self.io, .{ .sessions = overview });
        previous.* = fingerprint;
    }

    /// Rex server requires credentials to be connected
    fn paneTicket(self: *App, session_id: []const u8, block_id: []const u8) !std.json.Parsed(rex.protocol.DataConnect.Result) {
        const protocol = rex.protocol;

        const data_reply = try (try self.sessionClient(session_id)).call(protocol.DataConnect, .{ .session_id = session_id, .block_id = block_id });
        defer data_reply.deinit();

        // parseResult can borrow the reply's string storage.
        var ticket = try data_reply.value.parseResult(protocol.DataConnect, self.alloc);
        errdefer ticket.deinit();

        ticket.value.ticket = try ticket.arena.allocator().dupe(u8, ticket.value.ticket);

        return ticket;
    }

    fn hasBlock(self: *App, session: []const u8, block: []const u8) !bool {
        const client = self.clients.get(session) orelse return error.NotConnected;
        const reply = try client.call(rex.protocol.SessionView, .{ .session_id = session });
        defer reply.deinit();
        if (reply.value.@"error") |failure| if (std.mem.eql(u8, failure.code, "not_found")) return false;
        const view = try reply.value.parseResult(rex.protocol.SessionView, self.alloc);
        defer view.deinit();
        for (view.value.windows orelse &.{}) |w| for (w.layers orelse &.{}) |layer| for (layer.blocks orelse &.{}) |b| {
            if (std.mem.eql(u8, b.block_id orelse continue, block)) return true;
        };
        return false;
    }

    fn postPaneFailure(self: *App, updates: *ui.PaneQueue, session: []const u8, block: []const u8, err: anyerror) !void {
        if (err == error.Canceled or err == error.Closed) return;
        const key = try ui.PaneKey.fromParts(self.alloc, session, block);
        errdefer key.deinit(self.alloc);
        try updates.putOne(self.io, .{ .pane_failed = .{ .key = key, .err = err } });
    }

    fn enqueueWindow(ctx: *anyopaque, session_id: []const u8, blocks: []const []const u8, mode: ui.RunCtx.OpenMode) ui.RunCtx.RunCtxError!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const session = try a.dupe(u8, session_id);
        const ids = try a.alloc([]const u8, blocks.len);
        for (ids, blocks) |*id, block| id.* = try a.dupe(u8, block);
        return self.enqueue(.{ .open = .{ .arena = arena, .session_id = session, .blocks = ids, .mode = mode } });
    }

    fn enqueueResize(ctx: *anyopaque, session: []const u8, block: []const u8, size: ui.RunCtx.Size) ui.RunCtx.RunCtxError!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const key = try ui.PaneKey.fromParts(self.alloc, session, block);
        errdefer key.deinit(self.alloc);
        return self.enqueue(.{ .resize = .{ .key = key, .alloc = self.alloc, .size = size } });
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

    fn egress(self: *App, inbox: *pane_reader.Inbox, updates: *ui.PaneQueue) void {
        defer self.commands.close(self.io);
        var active: ?WindowRequest = null;

        defer if (active) |*window| window.arena.deinit();
        defer inbox.close(self.io);

        while (true) {
            var command = self.commands.getOne(self.io) catch return;
            var moved = false;
            defer if (!moved) command.deinit();

            const protocol = rex.protocol;
            switch (command) {
                .open => |window| {
                    if (window.mode == .verify_stream_close) {
                        for (window.blocks) |block| {
                            const exists = self.hasBlock(window.session_id, block) catch |err| {
                                self.postPaneFailure(updates, window.session_id, block, err) catch return;
                                continue;
                            };
                            if (exists) self.postPaneFailure(updates, window.session_id, block, error.WebSocketClosed) catch return;
                        }
                        continue;
                    }

                    if (window.mode == .retire) {
                        for (window.blocks) |block| {
                            const key = ui.PaneKey.fromParts(self.alloc, window.session_id, block) catch return;
                            inbox.putOne(self.io, .{ .retire = key }) catch {
                                key.deinit(self.alloc);
                                return;
                            };
                        }
                        continue;
                    }

                    if (window.mode == .subscribe) {
                        self.openReaders(updates, inbox, window) catch |err| reportFailure(self.io, updates, err);
                        continue;
                    }

                    if (active) |*old| old.arena.deinit();
                    active = window;
                    moved = true;

                    if (window.blocks.len == 0) continue;

                    const client = self.sessionClient(window.session_id) catch |err| {
                        self.postPaneFailure(updates, window.session_id, window.blocks[0], err) catch return;
                        continue;
                    };

                    callChecked(client, protocol.SessionOwnBlock, .{ .session_id = window.session_id, .block_ids = window.blocks, .mode = if (window.mode == .take) .take else .request }) catch |err| {
                        self.postPaneFailure(updates, window.session_id, window.blocks[0], err) catch return;
                        if (err != error.RexRejectedRequest) return;
                    };
                },

                .resize => |r| {
                    const window = active orelse continue;
                    if (!std.mem.eql(u8, window.session_id, r.key.session())) continue;
                    for (window.blocks) |block| {
                        if (std.mem.eql(u8, block, r.key.block())) break;
                    } else continue;
                    callChecked(self.clients.get(window.session_id) orelse continue, protocol.TerminalResize, .{
                        .session_id = window.session_id,
                        .block_id = r.key.block(),
                        .args = .{ .columns = r.size.columns, .rows = r.size.rows, .cell_width_px = r.size.cell_width_px, .cell_height_px = r.size.cell_height_px },
                    }) catch |err| {
                        self.postPaneFailure(updates, window.session_id, r.key.block(), err) catch return;
                        if (err != error.RexRejectedRequest) return;
                    };
                },

                .key => |queued| {
                    const window = active orelse continue;
                    if (!std.mem.eql(u8, window.session_id, queued.params.session_id)) continue;
                    for (window.blocks) |id| {
                        if (std.mem.eql(u8, id, queued.params.block_id orelse break)) {
                            callChecked(self.clients.get(window.session_id) orelse continue, protocol.ClientKey, queued.params) catch |err| {
                                self.postPaneFailure(updates, window.session_id, id, err) catch return;
                                if (err != error.RexRejectedRequest) return;
                            };
                            break;
                        }
                    }
                },
            }
        }
    }

    fn openReaders(self: *App, updates: *ui.PaneQueue, inbox: *pane_reader.Inbox, window: WindowRequest) !void {
        for (window.blocks) |block_id| {
            const ticket = self.paneTicket(window.session_id, block_id) catch |err| {
                if (err == error.Canceled) return err;
                try self.postPaneFailure(updates, window.session_id, block_id, err);
                continue;
            };
            defer ticket.deinit();

            const pane = pane_reader.Pane.open(self.io, self.alloc, self.socket_path, window.session_id, block_id, ticket.value.ticket) catch |err| {
                if (err == error.Canceled) return err;
                try self.postPaneFailure(updates, window.session_id, block_id, err);
                continue;
            };
            errdefer pane.destroy();

            try inbox.putOne(self.io, .{ .add = pane });
        }
    }

    fn callChecked(client: *rex.Client, comptime Method: type, params: Method.Params) !void {
        const reply = try client.call(Method, params);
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
    if (@import("builtin").os.tag == .macos) _ = @import("ui/MacPane.zig");
    _ = @import("ui/TerminalArea.zig");
    _ = @import("ui/application_window.zig");
    _ = terminal.Emulator;
    _ = rex;
    _ = pane_reader;
}
