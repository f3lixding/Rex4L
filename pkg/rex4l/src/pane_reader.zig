//! Multiplex the open pane data sockets on one ingress worker.
const std = @import("std");
const posix = std.c;
const rex = @import("rex/root.zig");
const events = @import("updates.zig");
const Stream = rex.TerminalStream;
const Allocator = std.mem.Allocator;

pub const Command = union(enum) {
    retire: events.PaneKey,
    add: *Pane,
};

/// Inbox is the how the egress worker tells the ingress worker which pane
/// sockets to read
pub const Inbox = struct {
    /// The channel used to communicate
    queue: std.Io.Queue(Command),
    /// The fd is used to wake the ingress worker currently polling
    fd: posix.fd_t,
    write_fd: posix.fd_t,

    pub fn init(storage: []Command) !Inbox {
        var fds: [2]posix.fd_t = undefined;
        try check(posix.pipe(&fds));
        errdefer for (fds) |fd| {
            _ = posix.close(fd);
        };

        for (fds) |fd| {
            try check(posix.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)));
            const flags = posix.fcntl(fd, posix.F.GETFL);
            try check(flags);
            const nonblock: c_int = @bitCast(@as(posix.O, .{ .NONBLOCK = true }));
            try check(posix.fcntl(fd, posix.F.SETFL, flags | nonblock));
        }

        return .{ .queue = .init(storage), .fd = fds[0], .write_fd = fds[1] };
    }

    fn check(result: c_int) !void {
        const err = posix.errno(result);
        if (err != .SUCCESS) return std.posix.unexpectedErrno(err);
    }

    pub fn deinit(self: *Inbox) void {
        _ = posix.close(self.write_fd);
        _ = posix.close(self.fd);
    }

    pub fn close(self: *Inbox, io: std.Io) void {
        self.queue.close(io);
        self.wake();
    }

    pub fn putOne(self: *Inbox, io: std.Io, command: Command) !void {
        try self.queue.putOne(io, command);
        self.wake();
    }

    // GTK also wakes this poller when it frees slots in the update queue.
    pub fn wake(self: *Inbox) void {
        // If the pipe is full, its existing bytes already wake the poller.
        while (posix.errno(posix.write(self.write_fd, "\x01", 1)) == .INTR) {}
    }

    fn acknowledge(self: *Inbox) void {
        var bytes: [256]u8 = undefined;
        while (posix.errno(posix.read(self.fd, &bytes, bytes.len)) == .INTR) {}
    }
};

pub const Pane = struct {
    alloc: Allocator,
    /// Pane-owned buffer containing the session ID followed by the block ID,
    /// with no separator. For example, session `abc` and block `1234` give
    /// `ids = "abc1234"` and `session_len = 3`. See `message` for how a
    /// snapshot update copies these IDs into its own storage.
    ids: []u8,
    /// Byte offset where the block ID begins: `ids[0..session_len]` is the
    /// session ID and `ids[session_len..]` is the block ID.
    session_len: usize,
    stream: Stream,
    receiver: Stream.Receiver,
    snapshot: Stream.SnapshotBuffer = .{},
    filter: Stream.OutputFilter,
    have_snapshot: bool = false,
    ready: bool = true,
    ended: bool = false,
    closing: bool = false,
    reply: ?Stream.ControlReply = null,
    pending: std.ArrayList(events.PaneUpdate) = .empty,
    sent: usize = 0,

    // Connection setup still blocks, so this runs on the control worker
    // before it transfers ownership to ingress. The stream never moves.
    pub fn open(io: std.Io, alloc: Allocator, path: []const u8, session_id: []const u8, block_id: []const u8, ticket: []const u8) !*Pane {
        const self = try alloc.create(Pane);
        errdefer alloc.destroy(self);

        const ids = try std.mem.concat(alloc, u8, &.{ session_id, block_id });
        errdefer alloc.free(ids);

        self.* = .{
            .alloc = alloc,
            .ids = ids,
            .session_len = session_id.len,
            .stream = undefined,
            .receiver = Stream.receiver(alloc),
            .filter = undefined,
        };

        try self.stream.open(io, alloc, path, ticket);
        self.filter = Stream.OutputFilter.init(self.stream.nonce);

        return self;
    }

    pub fn destroy(self: *Pane) void {
        const alloc = self.alloc;
        self.stream.close();
        self.receiver.deinit();
        self.snapshot.deinit(alloc);
        self.filter.deinit(alloc);
        for (self.pending.items[self.sent..]) |item| item.deinit(alloc);
        self.pending.deinit(alloc);
        alloc.free(self.ids);
        alloc.destroy(self);
    }

    fn flushUpdates(self: *Pane, io: std.Io, updates: *events.PaneQueue) !bool {
        self.sent += try updates.put(io, self.pending.items[self.sent..], 0);
        if (self.sent != self.pending.items.len) return false;
        self.pending.clearRetainingCapacity();
        self.sent = 0;
        return true;
    }

    fn receive(self: *Pane, io: std.Io) !void {
        const event = self.stream.tryReceive(&self.receiver) catch |err| switch (err) {
            error.WouldBlock => {
                self.ready = false;
                return;
            },
            else => return err,
        } orelse return;
        defer event.deinit(self.alloc);

        switch (event) {
            .message => |bytes| try self.message(bytes),
            .ping => |payload| self.reply = try Stream.ControlReply.init(io, false, payload),
            .pong => {},
            .close => |payload| {
                self.closing = true;
                self.reply = try Stream.ControlReply.init(io, true, payload);
            },
        }
    }

    /// Queue the initial snapshot before dispatching any live output.
    /// The snapshot update owns one allocation: `[snapshot bytes][self.ids]`.
    /// For example, with 8 snapshot bytes, `ids = "abc1234"` and `session_len = 3`:
    ///
    ///     storage
    ///     ┌──────────────────┬──────────┬───────────┐
    ///     │     AAAABBBB     │   abc    │   1234    │
    ///     └──────────────────┴──────────┴───────────┘
    ///     0                  8          11          15
    ///     │                  │          │           │
    ///     └ Snapshot         └ Session  └ Block     └ End
    ///
    /// `session_len` counts from the start of `ids`, not `storage`. The block
    /// ID starts at byte 3 in `ids`, but at byte `end + session_len = 11` in
    /// `storage`, because `end` is the length of the snapshot alone (8).
    fn message(self: *Pane, bytes: []const u8) !void {
        if (self.have_snapshot) return self.filter.dispatch(self.alloc, bytes, self);

        const end = (try self.snapshot.push(self.alloc, bytes)) orelse return;
        const snapshot = self.snapshot.bytes.items;
        const storage = try std.mem.concat(self.alloc, u8, &.{ snapshot[0..end], self.ids });

        self.pending.append(self.alloc, .{ .snapshot = .{
            .storage = storage,
            .bytes = storage[0..end],
            .session_id = storage[end..][0..self.session_len],
            .block_id = storage[end + self.session_len ..],
        } }) catch |err| {
            self.alloc.free(storage);
            return err;
        };

        self.have_snapshot = true;
        defer self.snapshot.deinit(self.alloc);

        try self.filter.dispatch(self.alloc, snapshot[end..], self);
    }

    pub fn output(self: *Pane, bytes: []const u8) !void {
        const owned = try self.alloc.dupe(u8, bytes);
        errdefer self.alloc.free(owned);
        const key = try events.PaneKey.init(self.alloc, self.ids, self.session_len);
        errdefer key.deinit(self.alloc);
        try self.pending.append(self.alloc, .{ .output = .{ .key = key, .bytes = owned } });
    }

    pub fn metadata(self: *Pane, bytes: []const u8) !void {
        const parsed = std.json.parseFromSlice(struct {
            type: []const u8,
            cols: ?u16 = null,
            rows: ?u16 = null,
            cell_width_px: u16 = 0,
            cell_height_px: u16 = 0,
        }, self.alloc, bytes, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const data = parsed.value;
        if (!std.mem.eql(u8, data.type, "resize")) return;
        const cols = data.cols orelse return;
        const rows = data.rows orelse return;
        if (cols == 0 or rows == 0) return;
        const key = try events.PaneKey.init(self.alloc, self.ids, self.session_len);
        errdefer key.deinit(self.alloc);
        try self.pending.append(self.alloc, .{ .resize = .{
            .key = key,
            .size = .{ .columns = cols, .rows = rows, .cell_width_px = data.cell_width_px, .cell_height_px = data.cell_height_px },
        } });
    }

    fn fail(self: *Pane, err: anyerror) !void {
        self.ended = true;
        self.reply = null;
        const key = try events.PaneKey.init(self.alloc, self.ids, self.session_len);
        errdefer key.deinit(self.alloc);
        try self.pending.append(self.alloc, switch (err) {
            error.WebSocketClosed, error.EndOfStream, error.ConnectionResetByPeer, error.BrokenPipe, error.WriteFailed, error.ReadFailed => .{ .stream_closed = key },
            else => .{ .pane_failed = .{ .key = key, .err = err } },
        });
    }
};

pub fn run(io: std.Io, alloc: Allocator, inbox: *Inbox, updates: *events.PaneQueue) !void {
    var panes: std.ArrayList(*Pane) = .empty;
    defer {
        for (panes.items) |pane| pane.destroy();
        panes.deinit(alloc);
    }

    var fds: std.ArrayList(posix.pollfd) = .empty;
    defer fds.deinit(alloc);

    while (true) {
        try io.checkCancel();

        inbox.acknowledge();

        var command_budget_hit = true;
        for (0..16) |_| {
            var item: [1]Command = undefined;
            if (try inbox.queue.get(io, &item, 0) == 0) {
                command_budget_hit = false;
                break;
            }

            switch (item[0]) {
                .retire => |id| {
                    defer id.deinit(alloc);
                    var i = panes.items.len;
                    while (i > 0) {
                        i -= 1;
                        if (panes.items[i].session_len == id.split and std.mem.eql(u8, panes.items[i].ids, id.storage)) panes.swapRemove(i).destroy();
                    }
                },

                .add => |pane| {
                    errdefer pane.destroy();
                    // A replacement snapshot supersedes the old stream, even if
                    // the data socket survived a control reconnect. Never mix them.
                    for (panes.items, 0..) |old, i| {
                        if (old.session_len != pane.session_len or !std.mem.eql(u8, old.ids, pane.ids)) continue;
                        old.destroy();
                        panes.items[i] = pane;
                        break;
                    } else try panes.append(alloc, pane);
                },
            }
        }

        var index: usize = 0;
        var immediate = command_budget_hit;
        fds.clearRetainingCapacity();

        try fds.append(alloc, .{ .fd = inbox.fd, .events = posix.POLL.IN, .revents = 0 });

        while (index < panes.items.len) {
            const pane = panes.items[index];
            const drained = try pane.flushUpdates(io, updates);
            if (drained and pane.ended) {
                _ = panes.swapRemove(index);
                pane.destroy();
                continue;
            }

            if (drained and pane.ready and pane.reply == null) {
                // One receive step per pane per pass, including buffered frames.
                pane.receive(io) catch |err| try pane.fail(err);
            }

            const blocked = pane.pending.items.len != pane.sent;
            if (blocked) {
                // Flush new updates immediately. If the GTK queue is full,
                // its consumer wakes us via the inbox pipe after draining.
                if (drained) immediate = true;
            } else if (pane.ready and !pane.ended and pane.reply == null) {
                immediate = true;
            }

            try fds.append(alloc, .{
                .fd = if (pane.ended or blocked) -1 else pane.stream.fd(),
                .events = if (pane.reply != null) posix.POLL.OUT else posix.POLL.IN,
                .revents = 0,
            });

            index += 1;
        }

        const result = posix.poll(
            fds.items.ptr,
            @intCast(fds.items.len),
            if (immediate) 0 else -1,
        );

        switch (posix.errno(result)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }

        for (panes.items, fds.items[1..]) |pane, fd| {
            if (fd.revents == 0) continue;

            if (pane.reply) |*reply| {
                const done = reply.flush(fd.fd) catch |err| {
                    try pane.fail(err);
                    continue;
                };

                if (done) {
                    pane.reply = null;
                    if (pane.closing) try pane.fail(error.WebSocketClosed);
                }
            } else {
                pane.ready = true;
            }
        }

        // When the UI queue has little room, vary who gets the first slot.
        if (panes.items.len > 1) std.mem.rotate(*Pane, panes.items, 1);
    }
}

test "pane keeps output and resize updates in order under backpressure" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var storage: [1]events.PaneUpdate = undefined;
    var updates = events.PaneQueue.init(&storage);
    defer {
        updates.close(io);
        while (updates.getOneUncancelable(io)) |item| item.deinit(alloc) else |_| {}
    }
    var pane: Pane = .{
        .alloc = alloc,
        .ids = &.{},
        .session_len = 0,
        .stream = undefined,
        .receiver = undefined,
        .filter = undefined,
    };
    defer {
        for (pane.pending.items[pane.sent..]) |item| item.deinit(alloc);
        pane.pending.deinit(alloc);
    }
    try pane.output("before");
    try pane.metadata("{\"type\":\"resize\",\"cols\":80,\"rows\":24}");
    try pane.output("after");

    try std.testing.expect(!try pane.flushUpdates(io, &updates));
    try std.testing.expect(!try pane.flushUpdates(io, &updates));
    const before = try updates.getOne(io);
    defer before.deinit(alloc);
    try std.testing.expectEqualStrings("before", before.output.bytes);
    try std.testing.expect(!try pane.flushUpdates(io, &updates));
    const resize = try updates.getOne(io);
    defer resize.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 80), resize.resize.size.columns);
    try std.testing.expect(try pane.flushUpdates(io, &updates));
    const after = try updates.getOne(io);
    defer after.deinit(alloc);
    try std.testing.expectEqualStrings("after", after.output.bytes);
}
