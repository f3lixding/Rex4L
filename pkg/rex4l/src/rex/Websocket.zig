//! Minimal WebSocket transport for Rex's local Unix socket. No TCP or TLS.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Self = @This();

io: std.Io,
socket: std.Io.net.Stream,
input: std.Io.net.Stream.Reader,
output: std.Io.net.Stream.Writer,
read_buffer: [4096]u8,
write_buffer: [4096]u8,
write_lock: std.Io.Mutex = .init,

pub fn connect(self: *Self, io: std.Io, path: []const u8, comptime route: []const u8, comptime subprotocol: []const u8) !void {
    const address = try std.Io.net.UnixAddress.init(path);
    const socket = try address.connect(io);
    errdefer socket.close(io);
    self.io = io;
    self.write_lock = .init;
    self.socket = socket;
    // The readers borrow these buffers, so Self must stay at a stable address.
    self.input = socket.reader(io, &self.read_buffer);
    self.output = socket.writer(io, &self.write_buffer);

    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const base64 = std.base64.standard.Encoder;
    var key_buffer: [24]u8 = undefined;
    const key = base64.encode(&key_buffer, &nonce);
    const writer = &self.output.interface;
    try writer.print("GET {s} HTTP/1.1\r\nHost: localhost\r\n" ++
        "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n" ++
        "Sec-WebSocket-Protocol: {s}\r\n\r\n", .{ route, key, subprotocol });
    try writer.flush();

    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var accept_buffer: [28]u8 = undefined;
    const expected_accept = base64.encode(&accept_buffer, &digest);

    const reader = &self.input.interface;
    const status = try reader.takeDelimiterInclusive('\n');
    if (!std.mem.startsWith(u8, status, "HTTP/1.1 101 ")) return error.WebSocketUpgradeRejected;
    var accept = false;
    var protocol = false;
    var upgrade = false;
    var connection = false;
    for (0..64) |_| {
        const line = try reader.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) {
            if (!(accept and protocol and upgrade and connection)) return error.InvalidWebSocketUpgrade;
            return;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidWebSocketUpgrade;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r\n");
        if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Accept")) {
            if (accept or !std.mem.eql(u8, value, expected_accept)) return error.InvalidWebSocketUpgrade;
            accept = true;
        } else if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Protocol")) {
            if (protocol or !std.mem.eql(u8, value, subprotocol)) return error.InvalidWebSocketUpgrade;
            protocol = true;
        } else if (std.ascii.eqlIgnoreCase(name, "Upgrade")) {
            upgrade = std.ascii.eqlIgnoreCase(value, "websocket");
        } else if (std.ascii.eqlIgnoreCase(name, "Connection")) {
            var tokens = std.mem.splitScalar(u8, value, ',');
            while (tokens.next()) |token| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, token, " \t"), "upgrade")) connection = true;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Extensions")) {
            return error.InvalidWebSocketUpgrade;
        }
    }
    return error.InvalidWebSocketUpgrade;
}

pub fn close(self: *Self) void {
    self.socket.close(self.io);
}

pub fn sendText(self: *Self, text: []const u8) !void {
    try self.sendFrame(0x1, text);
}

pub fn sendBinary(self: *Self, bytes: []const u8) !void {
    return self.sendFrame(0x2, bytes);
}

fn sendFrame(self: *Self, opcode: u8, bytes: []const u8) !void {
    // An RPC write and the reader's pong must never share a partial frame.
    try self.write_lock.lock(self.io);
    defer self.write_lock.unlock(self.io);
    const writer = &self.output.interface;
    var mask: [4]u8 = undefined;
    try self.io.randomSecure(&mask);
    try writer.writeByte(0x80 | opcode);
    if (bytes.len < 126) {
        try writer.writeByte(0x80 | @as(u8, @intCast(bytes.len)));
    } else if (bytes.len <= std.math.maxInt(u16)) {
        try writer.writeByte(0xfe);
        try writer.writeInt(u16, @intCast(bytes.len), .big);
    } else {
        try writer.writeByte(0xff);
        try writer.writeInt(u64, bytes.len, .big);
    }
    try writer.writeAll(&mask);
    for (bytes, 0..) |byte, i| try writer.writeByte(byte ^ mask[i % 4]);
    try writer.flush();
}

pub fn receiveText(self: *Self, alloc: Allocator, limit: usize) ![]u8 {
    return self.receiveMessage(alloc, limit, 0x1);
}

pub fn receiveBinary(self: *Self, alloc: Allocator, limit: usize) ![]u8 {
    return self.receiveMessage(alloc, limit, 0x2);
}

pub fn fd(self: *const Self) std.posix.fd_t {
    return self.socket.socket.handle;
}

pub const ControlReply = struct {
    bytes: [131]u8 = undefined,
    len: usize = 0,
    sent: usize = 0,

    pub fn init(io: std.Io, close_frame: bool, payload: []const u8) !ControlReply {
        if (payload.len > 125) return error.InvalidWebSocketFrame;
        var reply: ControlReply = .{ .len = payload.len + 6 };
        reply.bytes[0] = if (close_frame) 0x88 else 0x8a;
        reply.bytes[1] = 0x80 | @as(u8, @intCast(payload.len));
        try io.randomSecure(reply.bytes[2..6]);
        for (payload, 0..) |byte, i| reply.bytes[6 + i] = byte ^ reply.bytes[2 + i % 4];
        return reply;
    }

    /// Returns false if the socket needs another writable turn.
    pub fn flush(self: *ControlReply, socket_fd: std.posix.fd_t) !bool {
        const c = std.c;
        const bytes = self.bytes[self.sent..self.len];
        const result = c.sendto(socket_fd, bytes.ptr, bytes.len, c.MSG.DONTWAIT | c.MSG.NOSIGNAL, null, 0);

        switch (c.errno(result)) {
            .SUCCESS => self.sent += @intCast(result),
            .AGAIN, .INTR => return false,
            else => |err| return std.posix.unexpectedErrno(err),
        }

        return self.sent == self.len;
    }
};

pub const BinaryEvent = union(enum) {
    message: []u8,
    ping: []u8,
    pong: []u8,
    close: []u8,

    pub fn deinit(self: BinaryEvent, alloc: Allocator) void {
        switch (self) {
            inline else => |bytes| alloc.free(bytes),
        }
    }
};

/// Keep one receiver per socket, and don't mix blocking reads with it once
/// it has started. The limit applies to the entire fragmented message.
pub const BinaryReceiver = struct {
    alloc: Allocator,
    limit: usize,
    pending: std.ArrayList(u8) = .empty,
    start: usize = 0,
    message: std.ArrayList(u8) = .empty,
    fragmented: bool = false,
    closed: bool = false,

    pub fn init(alloc: Allocator, limit: usize) BinaryReceiver {
        return .{ .alloc = alloc, .limit = limit };
    }

    pub fn deinit(self: *BinaryReceiver) void {
        self.pending.deinit(self.alloc);
        self.message.deinit(self.alloc);
    }

    fn append(self: *BinaryReceiver, bytes: []const u8) !void {
        if (self.start != 0) {
            const remaining = self.pending.items[self.start..];
            @memmove(self.pending.items[0..remaining.len], remaining);
            self.pending.items.len = remaining.len;
            self.start = 0;
        }

        try self.pending.appendSlice(self.alloc, bytes);
    }

    fn next(self: *BinaryReceiver) !?BinaryEvent {
        while (true) {
            const bytes = self.pending.items[self.start..];
            if (bytes.len < 2) return null;

            const first = bytes[0];
            const second = bytes[1];
            if ((first & 0x70) != 0 or (second & 0x80) != 0) return error.InvalidWebSocketFrame;

            const final = (first & 0x80) != 0;
            const opcode = first & 0x0f;
            const length_code = second & 0x7f;
            const control = opcode >= 8;

            if (control) {
                if (!final or length_code > 125 or opcode > 0xa or (opcode == 8 and length_code == 1))
                    return error.InvalidWebSocketFrame;
            } else if (opcode != (if (self.fragmented) @as(u8, 0) else @as(u8, 2))) {
                return error.InvalidWebSocketFrame;
            }

            const header_len: usize = switch (length_code) {
                126 => 4,
                127 => 10,
                else => 2,
            };
            if (bytes.len < header_len) return null;

            const len: u64 = switch (length_code) {
                126 => std.mem.readInt(u16, bytes[2..4], .big),
                127 => std.mem.readInt(u64, bytes[2..10], .big),
                else => length_code,
            };
            if ((length_code == 126 and len < 126) or
                (length_code == 127 and (len <= std.math.maxInt(u16) or len > std.math.maxInt(i64))))
                return error.InvalidWebSocketFrame;
            if (!control and len > self.limit - self.message.items.len) return error.WebSocketMessageTooLarge;
            if (len > bytes.len - header_len) return null;

            const payload = bytes[header_len..][0..@intCast(len)];
            if (control) {
                const owned = try self.alloc.dupe(u8, payload);
                self.start += header_len + payload.len;
                self.closed = opcode == 8;

                return switch (opcode) {
                    8 => .{ .close = owned },
                    9 => .{ .ping = owned },
                    10 => .{ .pong = owned },
                    else => unreachable,
                };
            }

            try self.message.appendSlice(self.alloc, payload);
            self.start += header_len + payload.len;
            self.fragmented = !final;

            if (final) return .{ .message = try self.message.toOwnedSlice(self.alloc) };
        }
    }
};

/// Receive at most one event without waiting for socket I/O (Linux).
/// `null` means bytes were read but no event is complete yet. `WouldBlock`
/// means there are no more bytes available now. In both cases partial input
/// stays in `state`. Drive this until WouldBlock, or reschedule it yourself
/// after hitting a work budget: it can hold data not visible to poll().
/// The caller owns returned events and handles ping/close replies separately.
/// Errors other than WouldBlock terminate this receiver.
pub fn tryReceiveBinary(self: *Self, state: *BinaryReceiver) !?BinaryEvent {
    if (state.closed) return error.WebSocketClosed;
    if (try state.next()) |event| return event;

    // The blocking HTTP upgrade (and data hello) may have read ahead.
    const reader = &self.input.interface;
    const buffered = reader.buffered();
    if (buffered.len != 0) {
        try state.append(buffered);
        reader.toss(buffered.len);
        return state.next();
    }

    const c = std.c;
    var buf: [4096]u8 = undefined;

    while (true) {
        const result = c.recvfrom(self.socket.socket.handle, &buf, buf.len, c.MSG.DONTWAIT, null, null);
        switch (c.errno(result)) {
            .SUCCESS => {
                if (result == 0) return error.EndOfStream;
                try state.append(buf[0..@intCast(result)]);
                return state.next();
            },
            .AGAIN => return error.WouldBlock,
            .INTR => continue,
            .CONNRESET => return error.ConnectionResetByPeer,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

/// Receive one complete message, including any continuation frames.
fn receiveMessage(self: *Self, alloc: Allocator, limit: usize, message_opcode: u8) ![]u8 {
    const reader = &self.input.interface;
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(alloc);
    var fragmented = false;
    while (true) {
        const first = try reader.takeByte();
        const second = try reader.takeByte();
        if ((first & 0x70) != 0 or (second & 0x80) != 0) return error.InvalidWebSocketFrame;
        const final = (first & 0x80) != 0;
        const opcode = first & 0x0f;
        const length_code = second & 0x7f;
        if (opcode >= 8) {
            if (!final or length_code > 125) return error.InvalidWebSocketFrame;
            var control: [125]u8 = undefined;
            const payload = control[0..length_code];
            try reader.readSliceAll(payload);
            switch (opcode) {
                0x8 => {
                    if (payload.len == 1) return error.InvalidWebSocketFrame;
                    self.sendFrame(0x8, payload) catch {};
                    return error.WebSocketClosed;
                },
                0x9 => try self.sendFrame(0xa, payload),
                0xa => {},
                else => return error.InvalidWebSocketFrame,
            }
            continue;
        }
        if (opcode != (if (fragmented) @as(u8, 0) else message_opcode)) return error.InvalidWebSocketFrame;
        const len: u64 = switch (length_code) {
            126 => try reader.takeInt(u16, .big),
            127 => try reader.takeInt(u64, .big),
            else => length_code,
        };
        if ((length_code == 126 and len < 126) or
            (length_code == 127 and (len <= std.math.maxInt(u16) or len > std.math.maxInt(i64))))
            return error.InvalidWebSocketFrame;
        const start = message.items.len;
        if (len > limit - start) return error.WebSocketMessageTooLarge;
        try message.resize(alloc, start + @as(usize, @intCast(len)));
        try reader.readSliceAll(message.items[start..]);
        if (final) {
            if (message_opcode == 0x1 and !std.unicode.utf8ValidateSlice(message.items)) return error.InvalidWebSocketText;
            return message.toOwnedSlice(alloc);
        }
        fragmented = true;
    }
}

test "nonblocking binary receive preserves partial frames across WouldBlock" {
    const c = std.c;
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var fds: [2]c.fd_t = undefined;
    const result = c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds);
    try std.testing.expectEqual(c.E.SUCCESS, c.errno(result));
    defer _ = c.close(fds[1]);

    var ws: Self = undefined;
    ws.io = io;
    ws.socket = .{ .socket = .{ .handle = fds[0], .address = undefined } };
    defer ws.close();
    // Simulate a byte already buffered by the blocking handshake reader.
    ws.input = ws.socket.reader(io, &ws.read_buffer);
    ws.read_buffer[0] = 0x02;
    ws.input.interface.end = 1;
    var receiver = BinaryReceiver.init(alloc, 32);
    defer receiver.deinit();

    try std.testing.expect((try ws.tryReceiveBinary(&receiver)) == null);
    try std.testing.expectError(error.WouldBlock, ws.tryReceiveBinary(&receiver));
    const partial = "\x02a";
    try std.testing.expectEqual(@as(isize, partial.len), c.write(fds[1], partial.ptr, partial.len));
    try std.testing.expect((try ws.tryReceiveBinary(&receiver)) == null);
    try std.testing.expectError(error.WouldBlock, ws.tryReceiveBinary(&receiver));

    const rest = "b\x89\x01p\x80\x02cd";
    try std.testing.expectEqual(@as(isize, rest.len), c.write(fds[1], rest.ptr, rest.len));
    const ping = (try ws.tryReceiveBinary(&receiver)).?;
    defer ping.deinit(alloc);
    try std.testing.expectEqualStrings("p", ping.ping);
    const event = (try ws.tryReceiveBinary(&receiver)).?;
    defer event.deinit(alloc);
    try std.testing.expectEqualStrings("abcd", event.message);
    try std.testing.expectError(error.WouldBlock, ws.tryReceiveBinary(&receiver));
}

test "nonblocking receiver rejects oversized fragmented messages" {
    var receiver = BinaryReceiver.init(std.testing.allocator, 3);
    defer receiver.deinit();
    try receiver.append("\x02\x02ab\x80\x02");
    try std.testing.expectError(error.WebSocketMessageTooLarge, receiver.next());
}
