//! Owned messages from network workers to the main-thread model.
const std = @import("std");
const SessionOverview = @import("rex/SessionOverview.zig");

const SessionKey = @import("SessionKey.zig");

// session.create returns an initial window ID, before discovery knows its session.
pub const WindowKey = struct {
    host_id: []const u8 = "",
    window_id: []const u8,

    pub fn dupe(self: WindowKey, a: std.mem.Allocator) !WindowKey {
        const host = try a.dupe(u8, self.host_id);
        errdefer a.free(host);
        return .{ .host_id = host, .window_id = try a.dupe(u8, self.window_id) };
    }

    pub fn deinit(self: WindowKey, a: std.mem.Allocator) void {
        a.free(self.host_id);
        a.free(self.window_id);
    }
};

pub const PaneKey = @import("model/PaneKey.zig");
pub const PaneUpdate = union(enum) {
    /// Updated session list and block layouts from the server.
    sessions: SessionOverview,
    hosts: @import("model/HostDirectory.zig").Event,
    /// Final update after the discovery worker has joined. ID borrows the registry arena.
    host_removed: []const u8,
    select_window: WindowKey,
    session_reconnected: SessionKey,
    /// The server confirmed that the block closed.
    block_closed: PaneKey,
    /// The data socket closed; the block may still exist on the server.
    stream_closed: PaneKey,
    /// Initial terminal state for a newly subscribed block.
    snapshot: Snapshot,
    /// Incremental terminal bytes to feed into the pane's emulator.
    output: struct { key: PaneKey, bytes: []u8 },
    /// New terminal and cell dimensions reported by the server.
    resize: struct { key: PaneKey, size: @import("command.zig").Size },
    /// Error to display only if the affected pane is still active.
    pane_failed: struct { key: PaneKey, err: anyerror },
    /// Error to display regardless of which panes are active.
    failed: anyerror,

    pub const Snapshot = struct {
        key: PaneKey,
        bytes: []const u8,
    };

    pub fn deinit(self: PaneUpdate, alloc: std.mem.Allocator) void {
        switch (self) {
            .block_closed, .stream_closed => |key| key.deinit(alloc),
            inline .select_window, .session_reconnected => |id| id.deinit(alloc),
            .hosts => |event| event.deinit(),
            .sessions => |overview| {
                var owned = overview;
                owned.deinit();
            },
            inline .snapshot, .output => |output| {
                output.key.deinit(alloc);
                alloc.free(output.bytes);
            },
            .resize => |r| r.key.deinit(alloc),
            .pane_failed => |f| f.key.deinit(alloc),
            .host_removed, .failed => {},
        }
    }
};

pub const PaneQueue = std.Io.Queue(PaneUpdate);
