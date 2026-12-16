//! Owned messages from network workers to the main-thread model.
const std = @import("std");
const SessionOverview = @import("rex/SessionOverview.zig");

pub const PaneKey = @import("model/PaneKey.zig");
pub const PaneUpdate = union(enum) {
    /// Updated session list and block layouts from the server.
    sessions: SessionOverview,
    select_window: []const u8,
    session_reconnected: []const u8,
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
        storage: []u8,
        bytes: []const u8,
        session_id: []const u8,
        block_id: []const u8,
    };

    pub fn deinit(self: PaneUpdate, alloc: std.mem.Allocator) void {
        switch (self) {
            .block_closed, .stream_closed => |key| key.deinit(alloc),
            .snapshot => |snapshot| alloc.free(snapshot.storage),
            .select_window, .session_reconnected => |id| alloc.free(id),
            .sessions => |overview| {
                var owned = overview;
                owned.deinit();
            },
            .output => |output| {
                output.key.deinit(alloc);
                alloc.free(output.bytes);
            },
            .resize => |r| r.key.deinit(alloc),
            .pane_failed => |f| f.key.deinit(alloc),
            .failed => {},
        }
    }
};

pub const PaneQueue = std.Io.Queue(PaneUpdate);
