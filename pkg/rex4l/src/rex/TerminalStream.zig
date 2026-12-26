//! Initial terminal attachment and output for rex.data.terminal.v1.
//! Wire reference: https://github.com/shuv1337/rex-rune/blob/master/src/wire.rs
const std = @import("std");
const protocol = @import("protocol.zig");
const WebSocket = @import("Websocket.zig");
const Self = @This();
const Allocator = std.mem.Allocator;

const max_message = 16 * 1024 * 1024;
const max_snapshot = 256 * 1024 * 1024;
const max_metadata = 1024 * 1024;

socket: WebSocket,
nonce: u64,

/// Initialize in place: the WebSocket borrows its own buffers.
pub fn open(self: *Self, io: std.Io, alloc: Allocator, path: []const u8, ticket: []const u8) !void {
    var hello: [17]u8 = undefined;
    hello[0] = 1;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    if (try decoder.calcSizeForSlice(ticket) != 16) return error.InvalidDataTicket;
    try decoder.decode(hello[1..], ticket);

    try self.socket.connect(io, path, protocol.data_path, protocol.terminal_subprotocol);
    errdefer self.close();
    try self.socket.sendBinary(&hello);
    const welcome = try self.socket.receiveBinary(alloc, 32);
    defer alloc.free(welcome);
    if (welcome.len != 0 and welcome[0] == 0x82) return error.DataTicketRejected;
    if (welcome.len != 32 or welcome[0] != 0x81) return error.InvalidDataWelcome;
    self.nonce = std.mem.readInt(u64, welcome[24..32], .little);
    if (self.nonce == 0) return error.InvalidDataWelcome;
}

pub fn close(self: *Self) void {
    self.socket.close();
}

pub const Receiver = WebSocket.BinaryReceiver;
pub const ControlReply = WebSocket.ControlReply;
pub const Event = WebSocket.BinaryEvent;

pub fn fd(self: *const Self) std.posix.fd_t {
    return self.socket.fd();
}

pub fn receiver(alloc: Allocator) Receiver {
    return Receiver.init(alloc, max_message);
}

pub fn tryReceive(self: *Self, state: *Receiver) !?Event {
    return self.socket.tryReceiveBinary(state);
}

pub const SnapshotBuffer = struct {
    bytes: std.ArrayList(u8) = .empty,
    scan: SnapshotScan = .{},

    pub fn deinit(self: *SnapshotBuffer, alloc: Allocator) void {
        self.bytes.deinit(alloc);
        self.* = .{};
    }

    pub fn push(self: *SnapshotBuffer, alloc: Allocator, chunk: []const u8) !?usize {
        if (chunk.len > max_snapshot + max_message - self.bytes.items.len) return error.SnapshotTooLarge;
        try self.bytes.appendSlice(alloc, chunk);
        if (try self.scan.scan(self.bytes.items)) |end| return end;
        if (self.bytes.items.len >= max_snapshot) return error.SnapshotTooLarge;
        return null;
    }
};

pub fn receive(self: *Self, alloc: Allocator) ![]u8 {
    return self.socket.receiveBinary(alloc, max_message);
}

/// Returns the complete snapshot and any live bytes received with its end.
/// Both slices are backed by `bytes`, which the caller owns.
pub fn readSnapshot(self: *Self, alloc: Allocator) !Snapshot {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    var scan: SnapshotScan = .{};
    while (true) {
        const chunk = try self.receive(alloc);
        defer alloc.free(chunk);
        if (chunk.len > max_snapshot + max_message - bytes.items.len) return error.SnapshotTooLarge;
        try bytes.appendSlice(alloc, chunk);
        if (try scan.scan(bytes.items)) |end| return .{ .bytes = try bytes.toOwnedSlice(alloc), .end = end };
        if (bytes.items.len >= max_snapshot) return error.SnapshotTooLarge;
    }
}

pub const Snapshot = struct { bytes: []u8, end: usize };

/// Finds the boundary between the initial Ghostty snapshot and live pane data.
/// Network message boundaries need not coincide with any of these fields:
///
///     [envelope][record] ... [FINISH record] | [live bytes ...]
///                                           ^ end (exclusive)
///
/// The 10-byte envelope is the ASCII magic `GHOSTSNP` followed by version 1
/// (`u16`). All integers are little-endian. Each record starts immediately
/// after the previous one and has this layout, relative to its own start:
///
///     Bytes       Field
///     [0..2]      Tag (u16); 6 identifies FINISH
///     [2..6]      Payload length N (u32), excluding the header
///     [6..10]     CRC32C (u32) over the first six bytes and the payload
///     [10..10+N]  Payload (N bytes)
///
/// The scanner uses lengths to skip payloads, not a byte search for FINISH.
/// Ghostty's decoder validates checksums and record contents later.
const SnapshotScan = struct {
    const envelope = "GHOSTSNP\x01\x00";
    const header_len = 10;
    const finish_tag = 6;
    offset: usize = 0,

    /// Pass the entire accumulated buffer on each call, not just the new chunk.
    /// On `null`, append more bytes and retry. `offset` stays at the start of
    /// the incomplete envelope or record, even if its header was already read.
    /// Once FINISH is complete, `bytes[0..end]` is the snapshot and `bytes[end..]`
    /// is any live data received in the same message. Stop scanning at that point.
    fn scan(self: *SnapshotScan, bytes: []const u8) !?usize {
        if (self.offset == 0) {
            if (bytes.len < envelope.len) return null;
            if (!std.mem.startsWith(u8, bytes, envelope)) return error.UnsupportedSnapshot;
            self.offset = envelope.len;
        }
        while (bytes.len - self.offset >= header_len) {
            const header = bytes[self.offset..][0..header_len];
            const len = std.mem.readInt(u32, header[2..6], .little);
            if (self.offset + header_len > max_snapshot or len > max_snapshot - self.offset - header_len)
                return error.SnapshotTooLarge;
            const end = self.offset + header_len + len;
            if (end > bytes.len) return null;
            self.offset = end;
            if (std.mem.readInt(u16, header[0..2], .little) == finish_tag) return end;
        }
        return null;
    }
};

/// Separate nonce-tagged Rex metadata from ordinary VT output, in wire order.
pub const OutputFilter = struct {
    prefix: [32]u8 = undefined,
    prefix_len: usize = 0,
    matched: usize = 0,
    metadata_bytes: std.ArrayList(u8) = .empty,
    metadata_escape: bool = false,

    pub fn init(nonce: u64) OutputFilter {
        var self: OutputFilter = .{};
        self.prefix_len = (std.fmt.bufPrint(&self.prefix, "\x1b_rex1;{d};", .{nonce}) catch unreachable).len;
        return self;
    }

    pub fn deinit(self: *OutputFilter, alloc: Allocator) void {
        self.metadata_bytes.deinit(alloc);
    }

    pub fn dispatch(self: *OutputFilter, alloc: Allocator, bytes: []const u8, sink: anytype) !void {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(alloc);
        const prefix = self.prefix[0..self.prefix_len];
        for (bytes) |byte| {
            if (self.matched == prefix.len) {
                if (self.metadata_escape and byte == '\\') {
                    if (output.items.len != 0) try sink.output(output.items);
                    output.clearRetainingCapacity();
                    try sink.metadata(self.metadata_bytes.items[0 .. self.metadata_bytes.items.len - 1]);
                    self.metadata_bytes.clearRetainingCapacity();
                    self.matched = 0;
                    self.metadata_escape = false;
                } else {
                    if (self.metadata_bytes.items.len >= max_metadata) return error.DataMetadataTooLarge;
                    try self.metadata_bytes.append(alloc, byte);
                    self.metadata_escape = byte == 0x1b;
                }
                continue;
            }
            if (byte == prefix[self.matched]) {
                self.matched += 1;
                continue;
            }
            try output.appendSlice(alloc, prefix[0..self.matched]);
            self.matched = 0;
            if (byte == prefix[0]) self.matched = 1 else try output.append(alloc, byte);
        }
        if (output.items.len != 0) try sink.output(output.items);
    }
};

test "snapshot boundary can span messages and leave live output" {
    const bytes = "GHOSTSNP\x01\x00" ++ "\x06\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "live";
    var scan: SnapshotScan = .{};
    try std.testing.expectEqual(@as(?usize, null), try scan.scan(bytes[0..17]));
    const end = (try scan.scan(bytes)).?;
    try std.testing.expectEqualStrings("live", bytes[end..]);
}

test "dispatch Rex metadata across messages in output order" {
    const Sink = struct {
        writer: *std.Io.Writer,
        fn output(self: @This(), bytes: []const u8) !void {
            try self.writer.writeAll(bytes);
        }
        fn metadata(self: @This(), bytes: []const u8) !void {
            try self.writer.print("<{s}>", .{bytes});
        }
    };
    const alloc = std.testing.allocator;
    var filter = OutputFilter.init(42);
    defer filter.deinit(alloc);
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    const sink: Sink = .{ .writer = &text.writer };
    try filter.dispatch(alloc, "a\x1b_rex1;", sink);
    try filter.dispatch(alloc, "42;{}\x1b", sink);
    try filter.dispatch(alloc, "\\b\x1b[32m", sink);
    try std.testing.expectEqualStrings("a<{}>b\x1b[32m", text.written());
}
