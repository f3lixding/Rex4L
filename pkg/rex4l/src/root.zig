const std = @import("std");
const ui = @import("ui/root.zig");
const RunCtx = @import("RunCtx.zig");
const events = @import("updates.zig");
const terminal = @import("terminal/root.zig");
const rex = @import("rex/root.zig");
const pane_reader = @import("pane_reader.zig");

pub const Config = @import("config.zig");
pub const commands = @import("command.zig");

const QueuedCommand = commands.QueuedCommand;
const CommandQueue = std.Io.Queue(QueuedCommand);

pub const SessionKey = @import("SessionKey.zig");
pub const Host = @import("Host.zig");
const SshHost = @import("SshHost.zig");

test {
    _ = SshHost;
}
const HostManager = @import("HostManager.zig");

const RemoteWorker = struct {
    ssh: SshHost,
    task: std.Io.Future(void),
    stopping: std.atomic.Value(bool) = .init(false),

    fn stop(self: *RemoteWorker, io: std.Io) void {
        // Socket reads may translate cancellation into a retryable ReadFailed.
        self.stopping.store(true, .release);
        self.task.cancel(io);
    }
};

const App = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    clients: std.HashMapUnmanaged(SessionKey, *rex.Client, SessionKey.Context, 80) = .empty,
    local: Host,
    manager: HostManager = .{},
    // Registered endpoints and queued host IDs must outlive every worker.
    host_arena: std.heap.ArenaAllocator,
    remotes: std.ArrayList(*RemoteWorker) = .empty,
    config: Config = .{},
    bindings: []const @import("keymap.zig").Binding = &.{},
    // initialized in run before GTK can enqueue keys this is because otherwise
    // the backing memory would need to initialized as a field or on the heap
    commands: CommandQueue = undefined,

    fn runCtx(self: *App) RunCtx {
        return .{ .ptr = self, .enqueue = enqueue, .bindings = self.bindings };
    }

    pub fn init(io: std.Io, alloc: std.mem.Allocator, local: Host) !App {
        var app: App = .{ .io = io, .alloc = alloc, .local = local, .host_arena = .init(alloc) };
        try app.manager.register(alloc, local);
        return app;
    }

    pub fn deinit(self: *App) void {
        var it = self.clients.iterator();
        while (it.next()) |e| {
            e.key_ptr.deinit(self.alloc);
            e.value_ptr.*.deinit();
        }
        self.clients.deinit(self.alloc);
        self.manager.deinit(self.alloc);
        self.remotes.deinit(self.alloc);
        self.host_arena.deinit();
    }

    fn sessionClient(self: *App, id: SessionKey) !*rex.Client {
        if (self.clients.get(id)) |c| return c;
        const client = try self.attachSession(id);
        errdefer client.deinit();
        const owned = try id.dupe(self.alloc);
        errdefer owned.deinit(self.alloc);
        try self.clients.put(self.alloc, owned, client);
        return client;
    }

    fn attachSession(self: *App, key: SessionKey) !*rex.Client {
        const host = try self.manager.get(key.host_id);
        const client = try host.connect(self.io, self.alloc);
        errdefer client.deinit();
        try client.startRpcReader();
        try callChecked(client, rex.protocol.SessionAttach, .{ .session_id = key.session_id });
        return client;
    }

    // Only the command worker touches the client map. The periodic check is
    // local: healthy connections never generate a keepalive RPC.
    fn repairConnections(self: *App, updates: *events.PaneQueue) !void {
        var clients = self.clients.iterator();
        while (clients.next()) |entry| {
            const old = entry.value_ptr.*;
            if (!old.isDisconnected()) continue;
            const session = entry.key_ptr.*;
            const client = self.attachSession(session) catch |err| {
                if (err == error.Canceled) return err;
                // A deleted session should not be retried forever.
                if (err == error.RexRejectedRequest) {
                    const removed = self.clients.fetchRemove(session).?;
                    removed.key.deinit(self.alloc);
                    removed.value.deinit();
                    return;
                }
                continue;
            };
            entry.value_ptr.* = client;
            old.deinit();
            const id = try session.dupe(self.alloc);
            errdefer id.deinit(self.alloc);
            try updates.putOne(self.io, .{ .session_reconnected = id });
        }
    }

    fn fetchKeymap(self: *App) !std.json.Parsed(rex.protocol.Response) {
        const client = try self.local.connect(self.io, self.alloc);
        defer client.deinit();

        return client.call(rex.protocol.ClientKeymap, @import("keymap.zig").request);
    }

    pub fn run(self: *App) !void {
        const reply = self.fetchKeymap() catch |err| blk: {
            std.log.warn("local keymap unavailable: {s}", .{@errorName(err)});
            break :blk null;
        };
        defer if (reply) |r| r.deinit();

        const snapshot = if (reply) |r| r.value.parseResult(rex.protocol.ClientKeymap, self.alloc) catch |err| blk: {
            std.log.warn("invalid keymap: {s}", .{@errorName(err)});
            break :blk null;
        } else null;
        defer if (snapshot) |s| s.deinit();

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();

        defer self.bindings = &.{};

        const keymap = @import("keymap.zig");
        // Only fall back on request failure. An empty resolved keymap is intentional.
        const raw = if (snapshot) |s| s.value.bindings orelse &.{} else keymap.request.defaults[0].bindings;
        self.bindings = try keymap.resolve(arena.allocator(), raw);
        // A queue for events to be ingested by GTK UI thread
        // It is being written to by all other threads
        // A single TUI repaint can span dozens of small stream messages.
        var storage: [64]events.PaneUpdate = undefined;
        var updates = events.PaneQueue.init(&storage);

        var command_storage: [64]QueuedCommand = undefined;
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
        var discovery: std.Io.Group = .init;
        defer {
            updates.close(self.io);
            discovery.cancel(self.io);
        }
        var hosts = self.manager.hosts.valueIterator();
        while (hosts.next()) |host| try discovery.concurrent(self.io, watchSessions, .{ self, host.*, null, &updates });

        // This thread is in charge of processing incoming packets from the server
        // This is mainly done with the help of `pane_reader`
        var ingress_fut = try self.io.concurrent(ingress, .{ self, &reader_inbox, &updates });
        defer {
            reader_inbox.close(self.io);
            updates.close(self.io);
            ingress_fut.cancel(self.io);
        }

        // This thread is in charge of processing what goes to the server
        // All UI producers dispatch through App.enqueue.
        var egress_fut = try self.io.concurrent(egress, .{ self, &reader_inbox, &updates });
        defer {
            self.commands.close(self.io);
            updates.close(self.io);
            egress_fut.cancel(self.io);
        }

        // Main ui thread
        // GTK lives here
        ui.run(self.runCtx(), &self.config, self.io, self.alloc, &updates, &reader_inbox);
    }

    fn ingress(self: *App, inbox: *pane_reader.Inbox, updates: *events.PaneQueue) void {
        defer inbox.close(self.io);

        // Currently this is one thread handling all of the ingress for every pane
        // TODO: implement a work stealing thread pool for this
        // This likely means we are going have a meta construct that owns each pane
        pane_reader.run(self.io, self.alloc, inbox, updates) catch |err| reportFailure(self.io, updates, err);
    }

    fn reportFailure(io: std.Io, updates: *events.PaneQueue, err: anyerror) void {
        if (err == error.Canceled or err == error.Closed) return;
        updates.putOne(io, .{ .failed = err }) catch {};
    }

    fn watchSessions(self: *App, host: Host, worker: ?*RemoteWorker, updates: *events.PaneQueue) void {
        const remote = if (worker) |w| &w.ssh else null;
        defer if (remote) |ssh| ssh.deinit(self.io);
        var delay: i64 = 1;
        while (true) {
            self.followSessions(host, remote, updates, &delay) catch |err| {
                if (err == error.Canceled or err == error.Closed) return;
                if (worker) |w| if (w.stopping.load(.acquire)) return;
                const failure: events.PaneUpdate = if (remote != null)
                    .{ .hosts = .{ .status = .{ .id = host.id, .failure = err } } }
                else
                    .{ .failed = err };
                updates.putOne(self.io, failure) catch return;
                std.log.warn("Rex discovery [{s}]: {s}; retrying in {d}s", .{ host.id, @errorName(err), delay });
                self.io.sleep(.fromSeconds(delay), .awake) catch return;
                delay = @min(15, delay * 2);
                continue;
            };
            return;
        }
    }

    fn followSessions(self: *App, host: Host, remote: ?*const SshHost, updates: *events.PaneQueue, delay: *i64) !void {
        const protocol = rex.protocol;
        var tunnel = if (remote) |ssh| try ssh.start(self.io, self.alloc) else null;
        defer if (tunnel) |*child| remote.?.stop(self.io, child);
        // Subscribe before querying the initial view. Keep RPC replies on a
        // different socket: Client.call discards interleaved unsolicited events.
        const event_client = try host.connect(self.io, self.alloc);
        defer event_client.deinit();

        try callChecked(event_client, protocol.SessionAttachAll, .{ .event_scope = .all });
        const client = try host.connect(self.io, self.alloc);
        defer client.deinit();

        try client.startRpcReader();
        try callChecked(client, protocol.SessionAttachAll, .{ .event_scope = .session });
        var previous: ?u64 = null;
        const label = if (remote) |ssh| ssh.label else host.id;
        try self.discoverSessions(host, label, client, updates, &previous);
        delay.* = 1;
        const local = std.mem.eql(u8, host.id, self.local.id);
        if (local) {
            self.runCtx().dispatch(.{}, .hosts_list) catch |err| reportFailure(self.io, updates, err);
        } else {
            try updates.putOne(self.io, .{ .hosts = .{ .status = .{ .id = host.id } } });
        }

        while (true) {
            const message = try event_client.receive();
            defer message.deinit();

            if (message.value != .event) continue;

            if (local and std.mem.eql(u8, message.value.event.payload.type, "hosts_changed")) {
                self.runCtx().dispatch(.{}, .hosts_list) catch |err| reportFailure(self.io, updates, err);
                continue;
            }
            switch (protocol.LayoutEvent.classify(message.value.event)) {
                .ignore => {},
                .refresh => try self.discoverSessions(host, label, client, updates, &previous),
                .closed => |c| {
                    const session: SessionKey = .{ .host_id = host.id, .session_id = c.session };
                    const key = try events.PaneKey.fromParts(self.alloc, session, c.block);
                    errdefer key.deinit(self.alloc);
                    try updates.putOne(self.io, .{ .block_closed = key });
                },
            }
        }
    }

    fn discoverSessions(self: *App, host: Host, label: []const u8, client: *rex.Client, updates: *events.PaneQueue, previous: *?u64) !void {
        const protocol = rex.protocol;

        const list = try client.call(protocol.SessionList, .{});
        defer list.deinit();
        const sessions = try list.value.parseResult(protocol.SessionList, self.alloc);
        defer sessions.deinit();

        var overview: rex.SessionOverview = .{ .alloc = self.alloc, .host = host.id, .host_label = label };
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
    fn paneTicket(self: *App, key: SessionKey, block_id: []const u8) !std.json.Parsed(rex.protocol.DataConnect.Result) {
        const protocol = rex.protocol;

        const client = try self.sessionClient(key);
        const session_id = key.session_id;
        // Use the ownership connection before requesting the initial snapshot.
        // Rex defers the preference if another client owns this block.
        callChecked(client, protocol.TerminalSetTheme, .{
            .session_id = session_id,
            .block_id = block_id,
            .args = self.config.terminalTheme(),
        }) catch |err| switch (err) {
            error.RexRejectedRequest => {}, // Older servers can still stream the pane.
            else => return err,
        };
        const data_reply = try client.call(protocol.DataConnect, .{ .session_id = session_id, .block_id = block_id });
        defer data_reply.deinit();

        // parseResult can borrow the reply's string storage.
        var ticket = try data_reply.value.parseResult(protocol.DataConnect, self.alloc);
        errdefer ticket.deinit();

        ticket.value.ticket = try ticket.arena.allocator().dupe(u8, ticket.value.ticket);

        return ticket;
    }

    fn hasBlock(self: *App, session: SessionKey, block: []const u8) !bool {
        const client = try self.sessionClient(session);
        const reply = try client.call(rex.protocol.SessionView, .{ .session_id = session.session_id });
        defer reply.deinit();
        if (reply.value.@"error") |failure| if (std.mem.eql(u8, failure.code, "not_found")) return false;
        const view = try reply.value.parseResult(rex.protocol.SessionView, self.alloc);
        defer view.deinit();
        for (view.value.windows orelse &.{}) |w| for (w.layers orelse &.{}) |layer| for (layer.blocks orelse &.{}) |b| {
            if (std.mem.eql(u8, b.block_id orelse continue, block)) return true;
        };
        return false;
    }

    fn postPaneFailure(self: *App, updates: *events.PaneQueue, session: SessionKey, block: []const u8, err: anyerror) !void {
        if (err == error.Canceled or err == error.Closed) return;
        const key = try events.PaneKey.fromParts(self.alloc, session, block);
        errdefer key.deinit(self.alloc);
        try updates.putOne(self.io, .{ .pane_failed = .{ .key = key, .err = err } });
    }

    fn streamOpenFailed(self: *App, updates: *events.PaneQueue, session: SessionKey, block: []const u8, err: anyerror) !void {
        switch (err) {
            error.Canceled, error.Closed => return err,
            error.WebSocketClosed, error.EndOfStream, error.ReadFailed, error.WriteFailed, error.ConnectionRefused, error.ConnectionResetByPeer, error.BrokenPipe, error.FileNotFound, error.NotConnected => {
                const key = try events.PaneKey.fromParts(self.alloc, session, block);
                errdefer key.deinit(self.alloc);
                try updates.putOne(self.io, .{ .stream_closed = key });
            },
            else => try self.postPaneFailure(updates, session, block, err),
        }
    }

    fn enqueue(ctx: *anyopaque, origin: commands.Context, command: commands.Command) RunCtx.RunCtxError!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        var queued = try QueuedCommand.init(self.alloc, origin, command);
        errdefer queued.deinit();
        const count = self.commands.putUncancelable(self.io, &.{queued}, 0) catch return error.ShuttingDown;
        if (count == 0) return error.QueueFull;
    }

    fn startRemote(self: *App, updates: *events.PaneQueue, entry: rex.Hosts.Entry) !void {
        if (entry.id.len == 0 or self.manager.hosts.contains(entry.id) or entry.sshUrl() == null) return;
        const a = self.host_arena.allocator();
        try self.remotes.ensureUnusedCapacity(self.alloc, 1);
        const worker = try a.create(RemoteWorker);
        worker.* = .{ .ssh = try SshHost.init(a, self.io, entry), .task = undefined };
        errdefer worker.ssh.deinit(self.io);
        const host = worker.ssh.host();
        try self.manager.register(self.alloc, host);
        errdefer _ = self.manager.hosts.remove(host.id);
        worker.task = try self.io.concurrent(watchSessions, .{ self, host, worker, updates });
        self.remotes.appendAssumeCapacity(worker);
    }

    fn stopRemote(self: *App, updates: *events.PaneQueue, index: usize) !void {
        const worker = self.remotes.swapRemove(index);
        const id = worker.ssh.id;
        worker.stop(self.io);
        _ = self.manager.hosts.remove(id);
        // Removing a map entry invalidates its iterator. Restart after each match.
        while (true) {
            var keys = self.clients.keyIterator();
            const key = while (keys.next()) |key| {
                if (std.mem.eql(u8, key.host_id, id)) break key.*;
            } else break;
            const removed = self.clients.fetchRemove(key).?;
            removed.value.deinit();
            removed.key.deinit(self.alloc);
        }
        // No further overviews can arrive from the worker after this message.
        try updates.putOne(self.io, .{ .host_removed = id });
    }

    // The command worker is the only registry writer. SSH never runs on it.
    fn refreshHosts(self: *App, updates: *events.PaneQueue, command: commands.Command) !void {
        const client = try self.local.connect(self.io, self.alloc);
        defer client.deinit();
        switch (command) {
            .hosts_add => |input| try rex.Hosts.add(client, input),
            .hosts_remove => |id| {
                try rex.Hosts.remove(client, id);
                for (self.remotes.items, 0..) |worker, i| {
                    if (std.mem.eql(u8, worker.ssh.id, id)) {
                        try self.stopRemote(updates, i);
                        break;
                    }
                }
            },
            .hosts_list => {},
            else => unreachable,
        }
        const catalog = try rex.Hosts.list(client);
        errdefer catalog.deinit();
        const entries = catalog.value.hosts orelse &.{};
        // Also honor removals made by the CLI or another Rex client.
        var index = self.remotes.items.len;
        while (index != 0) {
            index -= 1;
            const id = self.remotes.items[index].ssh.id;
            for (entries) |entry| {
                if (std.mem.eql(u8, id, entry.id)) break;
            } else try self.stopRemote(updates, index);
        }
        for (entries) |entry| {
            self.startRemote(updates, entry) catch |err| {
                if (err == error.Canceled) return err;
                const id = try self.host_arena.allocator().dupe(u8, entry.id);
                try updates.putOne(self.io, .{ .hosts = .{ .status = .{ .id = id, .failure = err } } });
            };
        }
        try updates.putOne(self.io, .{ .hosts = switch (command) {
            .hosts_add => .{ .added = catalog },
            .hosts_remove => .{ .removed = catalog },
            else => .{ .list = catalog },
        } });
    }

    fn egress(self: *App, inbox: *pane_reader.Inbox, updates: *events.PaneQueue) void {
        defer self.commands.close(self.io);
        defer for (self.remotes.items) |worker| worker.stop(self.io);
        var active: ?QueuedCommand = null;
        defer if (active) |*window| window.deinit();
        defer inbox.close(self.io);

        while (true) {
            var queued = self.commands.getOne(self.io) catch return;
            var moved = false;
            defer if (!moved) queued.deinit();

            const protocol = rex.protocol;
            switch (queued.command) {
                .hosts_list, .hosts_add, .hosts_remove => {
                    self.refreshHosts(updates, queued.command) catch |err| {
                        if (err == error.Canceled or err == error.Closed) return;
                        updates.putOne(self.io, .{ .hosts = .{ .failed = err } }) catch return;
                    };
                },
                .check_connections => self.repairConnections(updates) catch |err| reportFailure(self.io, updates, err),
                .open_window => |request| {
                    const window = .{ .session_id = queued.context.session_id.?, .blocks = request.blocks, .mode = request.mode };
                    if (window.mode == .verify_stream_close) {
                        for (window.blocks) |block| {
                            const exists = self.hasBlock(window.session_id, block) catch |err| {
                                self.streamOpenFailed(updates, window.session_id, block, err) catch return;
                                continue;
                            };
                            if (exists) self.openReaders(updates, inbox, window.session_id, &.{block}) catch |err| reportFailure(self.io, updates, err);
                        }
                        continue;
                    }

                    if (window.mode == .retire) {
                        for (window.blocks) |block| {
                            const key = events.PaneKey.fromParts(self.alloc, window.session_id, block) catch return;
                            inbox.putOne(self.io, .{ .retire = key }) catch {
                                key.deinit(self.alloc);
                                return;
                            };
                        }
                        continue;
                    }

                    if (window.mode == .subscribe) {
                        self.openReaders(updates, inbox, window.session_id, window.blocks) catch |err| reportFailure(self.io, updates, err);
                        continue;
                    }

                    if (active) |*old| old.deinit();
                    active = queued;
                    moved = true;

                    if (window.blocks.len == 0) continue;

                    const client = self.sessionClient(window.session_id) catch |err| {
                        self.postPaneFailure(updates, window.session_id, window.blocks[0], err) catch return;
                        continue;
                    };

                    callChecked(client, protocol.SessionOwnBlock, .{ .session_id = window.session_id.session_id, .block_ids = window.blocks, .mode = if (window.mode == .take) .take else .request }) catch |err| {
                        self.postPaneFailure(updates, window.session_id, window.blocks[0], err) catch return;
                        // A failed ownership request belongs to this session, not the queue.
                        if (err == error.Canceled) return;
                    };
                },

                inline .resize_terminal, .send_key, .send_mouse, .send_wheel, .pane_split => |payload, tag| {
                    const window = active orelse continue;
                    const key = queued.context.session_id.?;
                    const block = queued.context.block_id.?;
                    if (!window.context.session_id.?.eql(key)) continue;
                    for (window.command.open_window.blocks) |id| {
                        if (std.mem.eql(u8, id, block)) break;
                    } else continue;
                    const client = self.clients.get(key) orelse continue;
                    const session = key.session_id;
                    if (tag == .pane_split) {
                        const cwd = self.terminalDirectory(client, session, block) catch |err| {
                            if (err == error.Canceled) return;
                            reportFailure(self.io, updates, err);
                            continue;
                        };
                        defer if (cwd) |path| self.alloc.free(path);
                        // Let the layout listener subscribe to the new shell and apply focus.
                        callChecked(client, protocol.SessionNewSplit, .{
                            .session_id = session,
                            .anchor_id = block,
                            .layout = protocol.ShellLayout.init(cwd, self.config.shell_mode),
                            .direction = switch (payload.direction) {
                                .left, .right => .horizontal,
                                .up, .down => .vertical,
                            },
                            .side = switch (payload.direction) {
                                .left, .up => .before,
                                .right, .down => .after,
                            },
                            .ratio = payload.ratio,
                        }) catch |err| reportFailure(self.io, updates, err);
                        continue;
                    }
                    const result = if (tag == .send_key)
                        callChecked(client, protocol.ClientKey, .{ .session_id = session, .block_id = block, .key = payload })
                    else if (tag == .send_wheel or tag == .send_mouse)
                        callChecked(client, if (tag == .send_mouse) protocol.BlockMouse else protocol.BlockWheel, .{ .session_id = session, .block_id = block, .event = .{ .payload = payload } })
                    else
                        callChecked(client, protocol.TerminalResize, .{
                            .session_id = session,
                            .block_id = block,
                            .args = .{ .columns = payload.columns, .rows = payload.rows, .cell_width_px = payload.cell_width_px, .cell_height_px = payload.cell_height_px },
                        });
                    result catch |err| {
                        self.postPaneFailure(updates, key, block, err) catch return;
                        // Never replay an ambiguous key write or shut down other sessions.
                        if (err == error.Canceled) return;
                    };
                },

                .window_new, .window_close, .window_rename, .session_new, .session_new_on_host, .session_rename, .pane_close, .pane_toggle_zoom, .pane_move, .pane_swap, .pane_resize, .layout_equalize, .pane_select, .pane_rename, .input_send_text => {
                    self.executeRexCommand(updates, queued.context, queued.command) catch |err| reportFailure(self.io, updates, err);
                },
                else => std.log.warn("unhandled {s} command: {s}", .{ @tagName(queued.command.destination()), @tagName(queued.command) }),
            }
        }
    }

    fn terminalDirectory(self: *App, client: *rex.Client, session: []const u8, block: ?[]const u8) !?[]const u8 {
        const Process = rex.protocol.TerminalProcess;
        const reply = try client.call(Process, .{ .session_id = session, .block_id = block orelse return null });
        defer reply.deinit();
        // Older servers may not expose process information. Keep their shell default.
        const result = reply.value.parseResult(Process, self.alloc) catch |err| switch (err) {
            error.RexRejectedRequest => return null,
            else => return err,
        };
        defer result.deinit();
        const path = result.value.directory() orelse return null;
        return try self.alloc.dupe(u8, path);
    }

    fn selectCreated(self: *App, updates: *events.PaneQueue, host: []const u8, window_id: []const u8) !void {
        const id = try (events.WindowKey{ .host_id = host, .window_id = window_id }).dupe(self.alloc);
        errdefer id.deinit(self.alloc);
        try updates.putOne(self.io, .{ .select_window = id });
    }

    fn executeRexCommand(self: *App, updates: *events.PaneQueue, ctx: commands.Context, cmd: commands.Command) !void {
        const Actions = @import("rex/PaneActions.zig");
        if (cmd == .session_new or cmd == .session_new_on_host) {
            // Creating the first remote session has no existing session context.
            const target = if (cmd == .session_new_on_host) try self.manager.get(cmd.session_new_on_host) else self.local;
            const existing = if (cmd == .session_new) ctx.session_id else null;
            const client = if (existing) |id| try self.sessionClient(id) else try target.connect(self.io, self.alloc);
            defer if (existing == null) client.deinit();
            const reply = try client.call(rex.protocol.NewSession, .{
                .initial_windows = .{.{ .layout = rex.protocol.ShellLayout.init(null, self.config.shell_mode) }},
            });
            defer reply.deinit();
            const result = try reply.value.parseResult(rex.protocol.NewSession, self.alloc);
            defer result.deinit();
            if (result.value.initial_windows.len == 0) return error.MissingTarget;
            const host = if (existing) |key| key.host_id else target.id;
            return self.selectCreated(updates, host, result.value.initial_windows[0].window_id);
        }
        const key = ctx.session_id orelse return error.MissingTarget;
        const client = try self.sessionClient(key);
        const session = key.session_id;
        switch (cmd) {
            .window_new => {
                const cwd = try self.terminalDirectory(client, session, ctx.block_id);
                defer if (cwd) |path| self.alloc.free(path);
                const reply = try client.call(rex.protocol.NewWindow, .{ .session_id = session, .layout = rex.protocol.ShellLayout.init(cwd, self.config.shell_mode) });
                defer reply.deinit();
                const result = try reply.value.parseResult(rex.protocol.NewWindow, self.alloc);
                defer result.deinit();
                try self.selectCreated(updates, key.host_id, result.value.window_id);
            },
            .window_close => try Actions.call(client, "session.close_window", .{ .session_id = session, .window_id = ctx.window_id orelse return error.MissingTarget, .undoable = true }),
            .window_rename => |label| try Actions.call(client, "session.set_window_label", .{ .session_id = session, .window_id = ctx.window_id orelse return error.MissingTarget, .label = label }),
            .session_rename => |label| try Actions.call(client, "session.set_label", .{ .session_id = session, .label = label }),
            .pane_select => |target| try Actions.call(client, "session.focus_block", .{ .session_id = session, .block_id = if (target == .id) target.id else return error.MissingTarget }),
            else => {
                const block = ctx.block_id orelse return error.MissingTarget;
                const actions = Actions{ .client = client, .session = session, .block = block };
                switch (cmd) {
                    .pane_close => try Actions.call(client, "block.close", .{ .session_id = session, .block_id = block, .undoable = true }),
                    .pane_toggle_zoom => try Actions.call(client, "session.zoom_block", .{ .session_id = session, .block_id = block }),
                    .pane_rename => |label| try Actions.call(client, "session.set_block_label", .{ .session_id = session, .block_id = block, .label = label }),
                    .pane_resize, .layout_equalize => try actions.layout(self.alloc, ctx, cmd),
                    .pane_move, .pane_swap => try Actions.call(client, "session.swap_blocks", .{ .session_id = session, .block_id = block, .other_block_id = ctx.other_block_id orelse return error.MissingTarget }),
                    .input_send_text => |text| try Actions.call(client, "block.event", .{ .session_id = session, .block_id = block, .event = .{ .type = "paste", .payload = .{ .text = text } } }),
                    else => unreachable,
                }
            },
        }
    }

    fn openReaders(self: *App, updates: *events.PaneQueue, inbox: *pane_reader.Inbox, session: SessionKey, blocks: []const []const u8) !void {
        for (blocks) |block_id| {
            const ticket = self.paneTicket(session, block_id) catch |err| {
                try self.streamOpenFailed(updates, session, block_id, err);
                continue;
            };
            defer ticket.deinit();

            const host = try self.manager.get(session.host_id);
            const pane = host.openPane(self.io, self.alloc, session, block_id, ticket.value.ticket) catch |err| {
                try self.streamOpenFailed(updates, session, block_id, err);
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

pub fn run(io: std.Io, alloc: std.mem.Allocator, socket_path: []const u8, config: Config) !void {
    const local: Host.Unix = .{ .path = socket_path };
    return runWithHosts(io, alloc, local.host(""), &.{}, config);
}

/// Hosts and their stable IDs are borrowed until the UI and all workers stop.
/// Only `local` supplies keybindings and handles commands without a session.
pub fn runWithHosts(io: std.Io, alloc: std.mem.Allocator, local: Host, additional: []const Host, config: Config) !void {
    var app: App = try .init(io, alloc, local);
    defer app.deinit();
    for (additional) |host| try app.manager.register(alloc, host);
    app.config = config;
    try app.run();
}

const test_endpoint: Host.Unix = .{ .path = "" };

test "keymap stays local and session connections never fall back to another host" {
    const Stub = struct {
        failure: anyerror,

        fn connect(ptr: *const anyopaque, _: std.Io, _: std.mem.Allocator) !*rex.Client {
            const self: *const @This() = @ptrCast(@alignCast(ptr));
            return self.failure;
        }

        fn host(self: *const @This(), id: []const u8) Host {
            return .{ .id = id, .ptr = self, .vtable = &.{ .connect = connect, .openPane = unreachablePane } };
        }

        fn unreachablePane(_: *const anyopaque, _: std.Io, _: std.mem.Allocator, _: SessionKey, _: []const u8, _: []const u8) !*pane_reader.Pane {
            unreachable;
        }
    };
    const local: Stub = .{ .failure = error.LocalAttempt };
    const remote: Stub = .{ .failure = error.RemoteAttempt };
    var app = try App.init(std.testing.io, std.testing.allocator, local.host(""));
    defer app.deinit();
    try app.manager.register(app.alloc, remote.host("box"));
    try std.testing.expectError(error.RemoteAttempt, app.sessionClient(.{ .host_id = "box", .session_id = "session:s" }));
    try std.testing.expectError(error.UnknownHost, app.sessionClient(.{ .host_id = "unknown", .session_id = "session:s" }));
    try std.testing.expectError(error.LocalAttempt, app.sessionClient(.{ .session_id = "session:s" }));
    try std.testing.expectError(error.LocalAttempt, app.fetchKeymap());
}

test "failed ownership and key writes do not stop egress for another session" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var app = try App.init(io, alloc, test_endpoint.host(""));
    defer app.deinit();
    // Disconnected clients produce deterministic errors without a live server.
    for ([_][]const u8{ "a", "b" }) |session| {
        try app.clients.put(alloc, .{ .session_id = try alloc.dupe(u8, session) }, try rex.Client.init(alloc));
    }
    var storage: [3]QueuedCommand = undefined;
    app.commands = .init(&storage);
    var messages: [3]events.PaneUpdate = undefined;
    var updates = events.PaneQueue.init(&messages);
    defer {
        updates.close(io);
        while (updates.getOneUncancelable(io)) |msg| msg.deinit(alloc) else |_| {}
    }
    var reader_storage: [1]pane_reader.Command = undefined;
    var inbox = try pane_reader.Inbox.init(&reader_storage);
    defer inbox.deinit();
    const ctx = app.runCtx();
    const open: commands.Command = .{ .open_window = .{ .blocks = &.{"block"}, .mode = .request } };
    try ctx.dispatch(.{ .session_id = .{ .session_id = "a" } }, open);
    try ctx.dispatch(.{ .session_id = .{ .session_id = "a" }, .block_id = "block" }, .{ .send_key = .{ .key = "key_x" } });
    try ctx.dispatch(.{ .session_id = .{ .session_id = "b" } }, open);
    app.commands.close(io);
    app.egress(&inbox, &updates);
    updates.close(io);
    for ([_][]const u8{ "a", "a", "b" }) |session| {
        const msg = try updates.getOne(io);
        defer msg.deinit(alloc);
        try std.testing.expectEqualStrings(session, msg.pane_failed.key.session_key.session_id);
        try std.testing.expectEqual(error.NotConnected, msg.pane_failed.err);
    }
}

test "removing a remote cancels its retry task and drops only its control clients" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var app = try App.init(io, a, test_endpoint.host(""));
    defer app.deinit();
    const Retry = struct {
        fn wait(runtime: std.Io) void {
            runtime.sleep(.fromSeconds(30), .awake) catch return;
        }
    };
    var worker = RemoteWorker{
        .ssh = .{ .id = "box", .url = "ssh://box", .label = "Box", .expected_id = null, .dir = "", .endpoint = test_endpoint },
        .task = undefined,
    };
    try app.manager.register(a, worker.ssh.host());
    try app.remotes.append(a, &worker);
    const local: SessionKey = .{ .session_id = "s" };
    for ([_]SessionKey{ local, .{ .host_id = "box", .session_id = "s" }, .{ .host_id = "box", .session_id = "t" } }) |key| {
        try app.clients.put(a, try key.dupe(a), try rex.Client.init(a));
    }
    var storage: [1]events.PaneUpdate = undefined;
    var updates = events.PaneQueue.init(&storage);
    worker.task = try io.concurrent(Retry.wait, .{io});
    try app.stopRemote(&updates, 0);
    try std.testing.expect(worker.stopping.load(.acquire) and app.remotes.items.len == 0);
    try std.testing.expectError(error.UnknownHost, app.manager.get("box"));
    try std.testing.expect(app.clients.count() == 1 and app.clients.contains(local));
    const update = try updates.getOne(io);
    try std.testing.expectEqualStrings("box", update.host_removed);
}

test "host commands own their arguments and unknown hosts never create local sessions" {
    const a = std.testing.allocator;
    var name = "dev".*;
    var url = "ssh://dev".*;
    var queued = try QueuedCommand.init(a, .{}, .{ .hosts_add = .{ .name = &name, .url = &url } });
    defer queued.deinit();
    name[0] = 'X';
    url[0] = 'X';
    try std.testing.expectEqualStrings("dev", queued.command.hosts_add.name);
    try std.testing.expectEqualStrings("ssh://dev", queued.command.hosts_add.url);
    var app = try App.init(std.testing.io, a, test_endpoint.host(""));
    defer app.deinit();
    var storage: [1]events.PaneUpdate = undefined;
    var updates = events.PaneQueue.init(&storage);
    try std.testing.expectError(error.UnknownHost, app.executeRexCommand(&updates, .{}, .{ .session_new_on_host = "missing" }));
}

test "queued window owns the block list and its IDs" {
    var id = [_]u8{'a'};
    var blocks = [_][]const u8{&id};
    var queued = try QueuedCommand.init(std.testing.allocator, .{ .session_id = .{ .session_id = "s" } }, .{ .open_window = .{ .blocks = &blocks, .mode = .take } });
    defer queued.deinit();
    id[0] = 'b';
    blocks[0] = "c";
    try std.testing.expectEqualStrings("a", queued.command.open_window.blocks[0]);
}

test "dispatch owns command arguments and origin across the queue boundary" {
    const io = std.testing.io;
    var app = try App.init(io, std.testing.allocator, test_endpoint.host(""));
    defer app.deinit();
    var storage: [2]QueuedCommand = undefined;
    app.commands = CommandQueue.init(&storage);
    const ctx = app.runCtx();
    var id = [_]u8{'a'};
    var host = [_]u8{'h'};
    try ctx.dispatch(.{ .session_id = .{ .host_id = &host, .session_id = &id } }, .{ .window_select = .{ .id = &id } });
    try ctx.dispatch(.{}, .{ .pane_rename = &id });
    try std.testing.expectError(error.QueueFull, ctx.dispatch(.{}, .{ .pane_rename = &id }));
    id[0] = 'b';
    host[0] = 'x';
    var first = try app.commands.getOne(io);
    defer first.deinit();
    var second = try app.commands.getOne(io);
    defer second.deinit();
    app.commands.close(io);
    try std.testing.expect(first.context.session_id.?.eql(.{ .host_id = "h", .session_id = "a" }));
    try std.testing.expectEqualStrings("a", first.command.window_select.id);
    try std.testing.expect(first.command.destination() == .ui);
    try std.testing.expectEqualStrings("a", second.command.pane_rename);
    try std.testing.expect(second.command.destination() == .rex);
    try std.testing.expectError(error.ShuttingDown, ctx.dispatch(.{}, .{ .pane_rename = &id }));
}

test "key queue copies text and reports full or closed without waiting" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var app = try App.init(io, alloc, test_endpoint.host(""));
    defer app.deinit();
    var storage: [1]QueuedCommand = undefined;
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
    const ctx = app.runCtx();
    const target: commands.Context = .{ .session_id = .{ .session_id = "session:test" }, .block_id = "block:test" };
    try std.testing.expectError(error.MissingTarget, ctx.dispatch(.{}, .{ .send_key = key }));
    try ctx.dispatch(target, .{ .send_key = key });
    try std.testing.expectError(error.QueueFull, ctx.dispatch(target, .{ .send_key = key }));
    text[0] = 'b';
    var queued = try app.commands.getOne(io);
    defer queued.deinit();
    try std.testing.expectEqualStrings("a", queued.command.send_key.text);
    app.commands.close(io);
    try std.testing.expectError(error.ShuttingDown, ctx.dispatch(target, .{ .send_key = key }));
}

test {
    if (@import("builtin").os.tag == .macos) _ = @import("ui/MacPane.zig");
    _ = @import("rex/PaneActions.zig");
    _ = @import("model/tests.zig");
    _ = @import("layout/Tiled.zig");
    _ = @import("layout/Scrolling.zig");
    _ = @import("ui/Animation.zig");
    _ = @import("ui/status_line_test.zig");
    _ = @import("ui/StatusStyle.zig");
    _ = @import("ui/SideStrip.zig");
    _ = @import("ui/TerminalView.zig");
    _ = @import("ui/TerminalArea.zig");
    _ = @import("ui/application_window.zig");
    _ = terminal.Emulator;
    _ = rex;
    _ = pane_reader;
}
