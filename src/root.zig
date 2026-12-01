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

    /// This is the entry point of the app. It does the following:
    /// - A control worker thread owns the Rex connection and is the main control loop.
    /// - GTK runs on the main thread.
    pub fn run(self: *App) !void {
        var storage: [4]ui.PaneUpdate = undefined;
        var updates = ui.PaneQueue.init(&storage);
        var key_storage: [64]QueuedKey = undefined;
        self.keys = KeyQueue.init(&key_storage);

        defer {
            self.keys.close(self.io);
            updates.close(self.io);
            while (self.keys.getOneUncancelable(self.io)) |queued| {
                var key = queued;
                key.arena.deinit();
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

        var egress_fut = try self.io.concurrent(sendKeys, .{ self, &updates });
        defer {
            self.keys.close(self.io);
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

        const entries = sessions.value.sessions orelse &.{};
        var text: std.Io.Writer.Allocating = .init(self.alloc);
        defer text.deinit();
        if (entries.len == 0) {
            try text.writer.writeAll("No sessions on this Rex server.");
        } else {
            // Keep the full view payload, including fields our typed View omits.
            var json: std.json.Stringify = .{ .writer = &text.writer, .options = .{ .whitespace = .indent_2 } };
            try json.beginObject();
            try json.objectField("sessions");
            try json.beginArray();
            for (entries) |session| {
                const reply = try client.call(protocol.SessionView, .{ .session_id = session.session_id });
                defer reply.deinit();
                try json.beginObject();
                try json.objectField("label");
                try json.write(session.label);
                try json.objectField("session_id");
                try json.write(session.session_id);
                if (reply.value.@"error") |failure| {
                    try json.objectField("view_error");
                    try json.write(failure);
                } else {
                    try json.objectField("view");
                    try json.write(reply.value.payload orelse return error.MissingSessionView);
                }
                try json.endObject();
            }
            try json.endArray();
            try json.endObject();
        }
        const overview = try text.toOwnedSlice();
        errdefer self.alloc.free(overview);
        try updates.putOne(self.io, .{ .sessions = overview });
    }

    // For a future explicit open-pane command. Only the egress worker may
    // call this; it hands the returned ticket to the separate data reader.
    fn attachPane(self: *App, session_id: []const u8, block_id: []const u8) !std.json.Parsed(rex.protocol.DataConnect.Result) {
        const protocol = rex.protocol;
        const attach_reply = try self.client.call(protocol.SessionAttach, .{ .session_id = session_id });
        defer attach_reply.deinit();

        const attached = try attach_reply.value.parseResult(protocol.SessionAttach, self.alloc);
        defer attached.deinit();

        const data_reply = try self.client.call(protocol.DataConnect, .{ .session_id = session_id, .block_id = block_id });
        defer data_reply.deinit();
        // parseResult can borrow the reply's string storage.
        var ticket = try data_reply.value.parseResult(protocol.DataConnect, self.alloc);
        errdefer ticket.deinit();
        ticket.value.ticket = try ticket.arena.allocator().dupe(u8, ticket.value.ticket);
        return ticket;
    }

    /// Data-reader task body. Does not use the control connection or start workers.
    fn streamPane(self: *App, updates: *ui.PaneQueue, session_id: []const u8, block_id: []const u8, ticket: []const u8) !void {
        var stream: rex.TerminalStream = undefined;
        try stream.open(self.io, self.alloc, self.socket_path, ticket);
        defer stream.close();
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
        var connected = false;
        var attached_session: ?[]u8 = null;
        defer if (attached_session) |id| self.alloc.free(id);

        while (true) {
            var queued = self.keys.getOne(self.io) catch return;
            defer queued.arena.deinit();

            if (!connected) {
                self.client.open(self.io, self.socket_path) catch |err| {
                    reportFailure(self.io, updates, err);
                    return;
                };
                connected = true;
            }

            // Attachment is per control connection. Discovery does not attach
            // the egress client, so attach before sending keys to a session.
            if (attached_session == null or !std.mem.eql(u8, attached_session.?, queued.params.session_id)) {
                const id = self.attachKeySession(queued.params.session_id) catch |err| {
                    reportFailure(self.io, updates, err);
                    if (err == error.RexRejectedRequest) continue;
                    return;
                };
                if (attached_session) |old| self.alloc.free(old);
                attached_session = id;
            }

            const reply = self.client.call(rex.protocol.ClientKey, queued.params) catch |err| {
                reportFailure(self.io, updates, err);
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

    fn attachKeySession(self: *App, session_id: []const u8) ![]u8 {
        const reply = try self.client.call(rex.protocol.SessionAttach, .{ .session_id = session_id });
        defer reply.deinit();
        if (reply.value.@"error" != null) return error.RexRejectedRequest;
        return self.alloc.dupe(u8, session_id);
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
