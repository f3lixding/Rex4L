//! Owned, typed snapshot of the session browser's contents.
const std = @import("std");
const protocol = @import("protocol.zig");
const Self = @This();

alloc: std.mem.Allocator,
// Borrowed from the immutable host registry, including for an empty list.
host: []const u8 = "",
host_label: []const u8 = "",
entries: std.ArrayList(Entry) = .empty,

pub const Entry = struct {
    session: protocol.SessionList.Session,
    details: union(enum) {
        view: protocol.View,
        view_error: protocol.ApiError,
    },
    // Both the typed view and its borrowed strings live here.
    backing: std.json.Parsed(protocol.Response),
};

/// Takes ownership of reply only on success.
pub fn append(self: *Self, session: protocol.SessionList.Session, reply: std.json.Parsed(protocol.Response)) !void {
    const arena = reply.arena.allocator();
    try self.entries.append(self.alloc, .{
        .session = .{
            .session_id = try arena.dupe(u8, session.session_id),
            .label = try arena.dupe(u8, session.label),
        },
        .details = if (reply.value.@"error") |failure|
            .{ .view_error = failure }
        else
            .{ .view = try std.json.parseFromValueLeaky(protocol.View, arena, reply.value.payload orelse return error.MissingSessionView, .{ .ignore_unknown_fields = true }) },
        .backing = reply,
    });
}

pub fn deinit(self: *Self) void {
    for (self.entries.items) |entry| entry.backing.deinit();
    self.entries.deinit(self.alloc);
}

/// Render for the temporary debug view. The model itself stays typed.
pub fn writeText(self: Self, writer: *std.Io.Writer) !void {
    if (self.entries.items.len == 0) return writer.writeAll("No sessions on this Rex server.");

    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2, .emit_null_optional_fields = false } };
    try json.beginObject();
    try json.objectField("sessions");
    try json.beginArray();
    for (self.entries.items) |entry| {
        switch (entry.details) {
            .view => |view| try json.write(.{ .label = entry.session.label, .session_id = entry.session.session_id, .view = view }),
            .view_error => |failure| try json.write(.{ .label = entry.session.label, .session_id = entry.session.session_id, .view_error = failure }),
        }
    }
    try json.endArray();
    try json.endObject();
}

test "overview retains typed split layout and formats it" {
    const alloc = std.testing.allocator;
    var overview: Self = .{ .alloc = alloc };
    defer overview.deinit();
    {
        const message = try protocol.decodeIncoming(alloc,
            \\{"type":"response","id":"1","payload":{"session_id":"session:s","revision":3,"windows":[{"window_id":"window:w","layers":[{"kind":"tiled","bounds":[0,0,1,1],"layout":{"rect":[0,0,1,1],"split":{"split_id":"split:s","direction":"horizontal","ratio":0.5,"before":{"rect":[0,0,0.5,1],"block_id":"block:a"},"after":{"rect":[0.5,0,0.5,1],"block_id":"block:b"}}},"blocks":[{"block_id":"block:a","owner":"client:c"}]}]}]}}
        );
        errdefer message.deinit();
        var label = [_]u8{'A'};
        try overview.append(.{ .session_id = "session:s", .label = &label }, .{ .arena = message.arena, .value = message.value.response });
        label[0] = 'B';
    }
    const entry = overview.entries.items[0];
    try std.testing.expectEqualStrings("A", entry.session.label);
    const layer = entry.details.view.windows.?[0].layers.?[0];
    try std.testing.expectEqualStrings("client:c", layer.blocks.?[0].owner.?);
    try std.testing.expectEqualStrings("block:b", layer.layout.?.split.?.after.block_id.?);
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    try overview.writeText(&text.writer);
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "\"direction\": \"horizontal\"") != null);
}
