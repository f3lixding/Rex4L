//! Blocking Rex control client. Run it on an I/O worker, not the GTK thread.
const std = @import("std");
const WebSocket = @import("Websocket.zig");
const protocol = @import("protocol.zig");

const Self = @This();
const Allocator = std.mem.Allocator;

const Message = std.json.Parsed(protocol.Incoming);
const max_incoming_bytes = 16 * 1024 * 1024;

alloc: Allocator,
socket: WebSocket = undefined,
welcome: ?std.json.Parsed(protocol.Incoming) = null,
next_id: u64 = 1,
reader: ?std.Io.Future(void) = null,
reader_error: anyerror = error.NotConnected,
disconnected: std.atomic.Value(bool) = .init(false),
replies: std.Io.Queue(Message) = undefined,
reply_storage: [1]Message = undefined,

/// Allocate a disconnected client. This does not perform any I/O.
/// The heap allocation keeps the socket's reader/writer buffers stationary.
pub fn init(alloc: Allocator) !*Self {
    const self = try alloc.create(Self);
    self.* = .{ .alloc = alloc };
    return self;
}

/// Convenience constructor for callers that want to connect immediately.
pub fn connect(io: std.Io, alloc: Allocator, path: []const u8) !*Self {
    const self = try init(alloc);
    errdefer self.deinit();
    try self.open(io, path);
    return self;
}

/// Connect an initialized client to an explicit Unix socket path (not a unix:// URI).
/// A failed attempt leaves the client disconnected.
pub fn open(self: *Self, io: std.Io, path: []const u8) !void {
    if (self.welcome != null) return error.AlreadyConnected;
    const alloc = self.alloc;
    try self.socket.connect(io, path, protocol.control_path, protocol.control_subprotocol);
    errdefer self.socket.close();

    const hello = try protocol.encodeHello(alloc, .{ .api_revision = 14, .api_min_revision = 14 });
    defer alloc.free(hello);

    try self.socket.sendText(hello);
    const message = try self.readMessage(max_incoming_bytes);
    errdefer message.deinit();
    if (message.value != .welcome) return error.ExpectedRexWelcome;

    const info = message.value.welcome;
    if (!std.mem.eql(u8, info.protocol, protocol.control_subprotocol) or info.limits.max_message_bytes == 0)
        return error.InvalidRexWelcome;
    if (info.api_revision != 14) return error.UnsupportedRexRevision;

    self.welcome = message;
}

/// Long-lived RPC sockets must answer WebSocket pings even between calls.
/// The session-event socket instead has its own continuous receive loop.
pub fn startRpcReader(self: *Self) !void {
    if (self.welcome == null) return error.NotConnected;
    std.debug.assert(self.reader == null);
    self.replies = .init(&self.reply_storage);
    self.reader = try self.socket.io.concurrent(readReplies, .{self});
}

fn readReplies(self: *Self) void {
    self.reader_error = self.pump();
}

fn pump(self: *Self) anyerror {
    const io = self.socket.io;
    defer self.replies.close(io);
    defer self.disconnected.store(true, .release);
    const limit = @min(max_incoming_bytes, self.welcome.?.value.welcome.limits.max_message_bytes);
    while (true) {
        const message = self.readMessage(limit) catch |err| return err;
        switch (message.value) {
            .response => self.replies.putOne(io, message) catch |err| {
                message.deinit();
                return err;
            },
            .event, .unknown => message.deinit(),
            .welcome => {
                message.deinit();
                return error.UnexpectedRexWelcome;
            },
        }
    }
}

pub fn deinit(self: *Self) void {
    const alloc = self.alloc;
    if (self.reader) |*reader| {
        const io = self.socket.io;
        self.replies.close(io);
        reader.cancel(io);
        while (self.replies.getOneUncancelable(io)) |msg| msg.deinit() else |_| {}
    }
    if (self.welcome) |welcome| {
        welcome.deinit();
        self.socket.close();
    }
    alloc.destroy(self);
}

pub fn isDisconnected(self: *Self) bool {
    return self.disconnected.load(.acquire);
}

pub fn send(self: *Self, comptime Method: type, params: Method.Params) !u64 {
    if (self.isDisconnected()) return error.NotConnected;
    const welcome = self.welcome orelse return error.NotConnected;
    const id = self.next_id;
    const next_id = std.math.add(u64, id, 1) catch return error.RequestIdExhausted;
    var id_buffer: [20]u8 = undefined;
    const id_text = try std.fmt.bufPrint(&id_buffer, "{d}", .{id});
    const bytes = try protocol.encodeRequest(self.alloc, Method, id_text, params);
    defer self.alloc.free(bytes);
    if (bytes.len > welcome.value.welcome.limits.max_message_bytes) return error.RexRequestTooLarge;
    self.socket.sendText(bytes) catch |err| {
        // The buffered writer may contain a partial frame. Never reuse it.
        self.disconnected.store(true, .release);
        return err;
    };
    self.next_id = next_id;

    return id;
}

pub fn receive(self: *Self) !std.json.Parsed(protocol.Incoming) {
    const welcome = self.welcome orelse return error.NotConnected;
    if (self.reader) |*reader| {
        return self.replies.getOne(self.socket.io) catch |err| switch (err) {
            error.Closed => {
                reader.await(self.socket.io);
                return self.reader_error;
            },
            error.Canceled => return err,
        };
    }
    return self.readMessage(@min(max_incoming_bytes, welcome.value.welcome.limits.max_message_bytes));
}

/// Convenience for a single outstanding request. Discards unsolicited events;
/// use send/receive directly when the caller also needs to process events.
/// Inspect the returned response's error or call parseResult before deinit.
pub fn call(self: *Self, comptime Method: type, params: Method.Params) !std.json.Parsed(protocol.Response) {
    const id = try self.send(Method, params);
    var id_buffer: [20]u8 = undefined;
    const id_text = try std.fmt.bufPrint(&id_buffer, "{d}", .{id});
    while (true) {
        const message = try self.receive();
        switch (message.value) {
            .response => |response| {
                if (std.mem.eql(u8, id_text, response.id)) {
                    return .{ .arena = message.arena, .value = response };
                }
                message.deinit();
                return error.UnexpectedRexResponse;
            },
            .event, .unknown => message.deinit(),
            .welcome => {
                message.deinit();
                return error.UnexpectedRexWelcome;
            },
        }
    }
}

fn readMessage(self: *Self, limit: usize) !std.json.Parsed(protocol.Incoming) {
    const bytes = try self.socket.receiveText(self.alloc, limit);
    defer self.alloc.free(bytes);

    return protocol.decodeIncoming(self.alloc, bytes);
}

test "idle RPC socket answers ping without a pending call and forwards the next response" {
    const io = std.testing.io;
    const c = std.c;
    var fds: [2]c.fd_t = undefined;
    try std.testing.expectEqual(c.E.SUCCESS, c.errno(c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds)));
    defer _ = c.close(fds[1]);
    const client = try init(std.testing.allocator);
    defer client.deinit();
    const ws = &client.socket;
    ws.io = io;
    ws.write_lock = .init;
    ws.socket = .{ .socket = .{ .handle = fds[0], .address = undefined } };
    ws.input = ws.socket.reader(io, &ws.read_buffer);
    ws.output = ws.socket.writer(io, &ws.write_buffer);
    client.welcome = try protocol.decodeIncoming(client.alloc,
        \\{"type":"welcome","protocol":"rex.control.v1","api_revision":14,"limits":{"max_message_bytes":1048576}}
    );
    try client.startRpcReader();
    const ping = "\x89\x01p";
    try std.testing.expectEqual(3, c.write(fds[1], ping.ptr, ping.len));
    var poll = [1]c.pollfd{.{ .fd = fds[1], .events = c.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(1, c.poll(&poll, 1, 2000));
    var pong: [7]u8 = undefined;
    try std.testing.expectEqual(7, c.read(fds[1], &pong, pong.len));
    try std.testing.expectEqualSlices(u8, "\x8a\x81", pong[0..2]);
    try std.testing.expectEqual('p', pong[6] ^ pong[2]);
    const response =
        \\{"type":"response","id":"1","payload":{}}
    ;
    const frame = [_]u8{ 0x81, response.len } ++ response.*;
    try std.testing.expectEqual(@as(isize, frame.len), c.write(fds[1], &frame, frame.len));
    const msg = try client.receive();
    defer msg.deinit();
    try std.testing.expectEqualStrings("1", msg.value.response.id);

    // An idle peer close must wake the next waiter and mark the socket for
    // repair before any subsequent command attempts to use its writer.
    const close = "\x88\x00";
    try std.testing.expectEqual(2, c.write(fds[1], close.ptr, close.len));
    try std.testing.expectError(error.WebSocketClosed, client.receive());
    try std.testing.expect(client.isDisconnected());
    try std.testing.expectError(error.NotConnected, client.send(protocol.ServerVersion, .{}));
}

test "client starts disconnected" {
    const client = try init(std.testing.allocator);
    defer client.deinit();

    try std.testing.expectError(error.NotConnected, client.send(protocol.ServerVersion, .{}));
    try std.testing.expectError(error.NotConnected, client.receive());
}
