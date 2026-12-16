const Replica = @import("Replica.zig");

id: []const u8,
/// Normalized tiled bounds. Hidden blocks have no allocated rectangle.
rect: [4]f64 = .{ 0, 0, 0, 0 },
replica: ?*Replica = null,
closed: bool = false,
subscribed: bool = false,
retry_stream: bool = false,

pub fn inherit(self: *@This(), previous: *const @This()) void {
    self.closed = previous.closed;
    self.subscribed = previous.subscribed;
    self.retry_stream = previous.retry_stream;
    if (previous.replica) |rep| self.replica = rep.ref();
}
