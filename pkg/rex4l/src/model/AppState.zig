//! Main-thread owner of the Rex session graph. No widget lifetimes or GTK
//! callbacks participate in reconciliation. Incoming snapshots are borrowed.
const std = @import("std");
const Session = @import("Session.zig");
const Window = @import("Window.zig");
const Block = @import("Block.zig");
const Replica = @import("Replica.zig");
const PaneKey = @import("PaneKey.zig");
const Overview = @import("../rex/SessionOverview.zig");
const commands = @import("../command.zig");
const Self = @This();

alloc: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
sessions: std.ArrayList(Session) = .empty,
active_window: ?*Window = null,
last_session_window: ?*Window = null,
pending: ?[]const u8 = null,
retired: std.ArrayList(PaneKey) = .empty,
loaded: bool = false,
default_font_size: f32 = (@import("../Font.zig"){}).size,

/// Changes borrow the model and update payload until the next update.
pub const Change = union(enum) {
    none,
    sessions,
    selection: *Window,
    closed: Location,
    snapshot: Location,
    output: struct { location: Location, bytes: []const u8 },
    resize: Location,
};

pub fn apply(self: *Self, io: std.Io, update: @import("../updates.zig").PaneUpdate) !Change {
    switch (update) {
        .sessions => |overview| {
            try self.reconcile(overview);
            return .sessions;
        },
        .select_window => |id| if (try self.selectCreated(id)) |selected| {
            self.setActiveWindow(selected);
            return .{ .selection = selected };
        },
        .block_closed => |key| if (self.lookup(key)) |loc| {
            loc.block().closed = true;
            return .{ .closed = loc };
        },
        .session_reconnected => |id| self.sessionReconnected(id),
        // Delay retries: block_closed can arrive later on the control socket.
        .stream_closed => |key| if (self.lookup(key)) |loc| {
            loc.block().retry_stream = true;
        },
        .snapshot => |s| if (try self.snapshot(io, s.session_id, s.block_id, s.bytes)) |loc| return .{ .snapshot = loc },
        .output => |out| if (self.lookup(out.key)) |loc| {
            const rep = loc.block().replica orelse return .none;
            rep.emulator.feed(out.bytes);
            return .{ .output = .{ .location = loc, .bytes = out.bytes } };
        },
        .resize => |r| if (self.lookup(r.key)) |loc| {
            const rep = loc.block().replica orelse return .none;
            try rep.resize(r.size);
            return .{ .resize = loc };
        },
        .pane_failed => |failure| if (self.isActivePane(failure.key)) return failure.err,
        .failed => |err| return err,
    }
    return .none;
}

pub fn init(alloc: std.mem.Allocator) Self {
    return .{ .alloc = alloc, .arena = .init(alloc) };
}

pub fn deinit(self: *Self) void {
    if (self.last_session_window) |window| window.unref();
    for (self.sessions.items) |session| for (session.windows.items) |window| window.unref();
    self.arena.deinit();
    for (self.retired.items) |key| key.deinit(self.alloc);
    self.retired.deinit(self.alloc);
    if (self.pending) |id| self.alloc.free(id);
}

pub fn sessionById(self: *const Self, id: []const u8) ?*const Session {
    for (self.sessions.items) |*session| if (std.mem.eql(u8, id, session.id)) return session;
    return null;
}

fn matching(self: *const Self, window: *const Window) ?*Window {
    const session = self.sessionById(window.session_id) orelse return null;
    return session.find(window.window_id);
}

pub fn contains(self: *const Self, window: *const Window) bool {
    return self.matching(window) == window;
}

pub const Location = struct {
    window: *Window,
    index: usize,

    pub fn block(self: Location) *Block {
        return &self.window.tiled.blocks[self.index];
    }
};

pub fn locate(self: *const Self, session_id: []const u8, block_id: []const u8) ?Location {
    const session = self.sessionById(session_id) orelse return null;
    for (session.windows.items) |window| {
        if (window.indexOf(block_id)) |index| return .{ .window = window, .index = index };
    }
    return null;
}

pub fn zoom(self: *Self, origin: Location, scope: commands.FontScope, delta: f32) void {
    if (scope == .active) {
        const block = origin.block();
        block.font_size = std.math.clamp(block.font_size + delta, 1, 128);
        return;
    }
    self.default_font_size = std.math.clamp(self.default_font_size + delta, 1, 128);
    for (self.sessions.items) |session| for (session.windows.items) |window| {
        for (window.tiled.blocks) |*block| block.font_size = std.math.clamp(block.font_size + delta, 1, 128);
    };
}

pub fn lookup(self: *const Self, key: PaneKey) ?Location {
    return self.locate(key.session(), key.block());
}

pub fn isActivePane(self: *const Self, key: PaneKey) bool {
    const loc = self.lookup(key) orelse return false;
    return self.active_window == loc.window and !loc.block().closed;
}

fn findWindow(self: *const Self, id: []const u8) ?*Window {
    for (self.sessions.items) |session| if (session.find(id)) |window| return window;
    return null;
}

// The new-window reply and overview arrive on independent sockets.
pub fn selectCreated(self: *Self, id: []const u8) !?*Window {
    const found = self.findWindow(id);
    const pending = if (found == null) try self.alloc.dupe(u8, id) else null;
    if (self.pending) |old| self.alloc.free(old);
    self.pending = pending;
    return found;
}

// Snapshots normally preserve tab order. Only search when a tab moved.
fn windowAt(session: ?*const Session, index: usize, id: []const u8) ?*Window {
    const s = session orelse return null;
    if (index < s.windows.items.len) {
        const candidate = s.windows.items[index];
        if (std.mem.eql(u8, candidate.window_id, id)) return candidate;
    }
    return s.find(id);
}

pub fn reconcile(self: *Self, overview: Overview) !void {
    var next = init(self.alloc);
    errdefer next.deinit();
    const a = next.arena.allocator();
    // Reused windows still belong to the live snapshot until commit.
    const Rename = struct { window: *Window, label: [:0]const u8 };
    var renames: std.ArrayList(Rename) = .empty;
    errdefer for (renames.items) |rename| self.alloc.free(rename.label);
    var server_active: ?*Window = null;
    var first: ?*Window = null;
    try next.sessions.ensureTotalCapacity(a, overview.entries.items.len);
    for (overview.entries.items) |entry| {
        const id_copy = try a.dupe(u8, entry.session.session_id);
        const session_label = try a.dupeSentinel(u8, entry.session.label, 0);
        const session = try next.sessions.addOne(a);
        session.* = .{ .id = id_copy, .label = session_label };
        const view = switch (entry.details) {
            .view => |v| v,
            .view_error => {
                session.load_failed = true;
                continue;
            },
        };
        const previous = self.sessionById(session.id);
        const windows = view.windows orelse &.{};
        try session.windows.ensureTotalCapacity(a, windows.len);
        for (windows) |source| {
            const id = source.window_id orelse continue;
            const candidate = windowAt(previous, session.windows.items.len, id);
            const window = if (candidate != null and candidate.?.matchesLayout(source)) blk: {
                const existing = candidate.?;
                const label = Window.labelFor(source);
                if (!std.mem.eql(u8, existing.window_label, label)) {
                    try renames.ensureUnusedCapacity(a, 1);
                    renames.appendAssumeCapacity(.{ .window = existing, .label = try self.alloc.dupeSentinel(u8, label, 0) });
                }
                break :blk existing.ref();
            } else try Window.create(self.alloc, session.id, id, source);
            session.windows.appendAssumeCapacity(window);
            if (first == null) first = window;
            if (server_active == null and std.mem.eql(u8, view.active_window_id orelse "", id)) server_active = window;
        }
    }

    // Prepare retirements before committing. Failure leaves the live graph,
    // pending selection and previously queued retirements untouched.
    for (self.sessions.items) |session| for (session.windows.items, 0..) |window, i| {
        if (windowAt(next.sessionById(session.id), i, window.window_id) == window) continue;
        for (window.tiled.blocks) |block| {
            if (!block.subscribed or next.locate(session.id, block.id) != null) continue;
            try next.retired.ensureUnusedCapacity(self.alloc, 1);
            next.retired.appendAssumeCapacity(try PaneKey.fromParts(self.alloc, session.id, block.id));
        }
    };
    try next.retired.appendSlice(self.alloc, self.retired.items);
    self.retired.clearRetainingCapacity();
    // All fallible work is complete. Apply staged metadata changes in place.
    for (renames.items) |rename| {
        self.alloc.free(rename.window.window_label);
        rename.window.window_label = rename.label;
    }

    const pending = if (self.pending) |id| next.findWindow(id) else null;
    if (pending == null) {
        next.pending = self.pending;
        self.pending = null;
    }
    const preserved = if (self.active_window) |window| next.matching(window) else null;
    next.active_window = pending orelse preserved orelse server_active orelse first;
    for (next.sessions.items) |session| for (session.windows.items, 0..) |window, i| {
        if (windowAt(self.sessionById(session.id), i, window.window_id)) |existing| {
            if (existing == window) continue;
            window.renew_ownership = existing.renew_ownership;
            window.canvas = existing.canvas;
            window.scrolling.reconcile(window.tiled.blocks, &existing.scrolling, existing.tiled.blocks);
            if (existing.focus_after_unzoom != null and self.active_window == existing and next.active_window == window and existing.visible().len == 1) {
                const origin = window.indexOf(existing.visible()[0].id) orelse window.visible().len;
                if (origin < window.visible().len) {
                    window.focus_index = origin;
                    window.focus_after_unzoom = existing.focus_after_unzoom;
                }
            }
        }
        // A block may have moved to a different window in this session.
        for (window.tiled.blocks) |*block| {
            if (self.locate(session.id, block.id)) |old| {
                block.inherit(old.block());
            } else block.font_size = self.default_font_size;
        }
    };
    if (next.active_window) |active| {
        const previous = if (self.active_window) |old|
            next.otherSessionWindow(old, active)
        else
            null;
        const remembered = previous orelse if (self.last_session_window) |old| next.otherSessionWindow(old, active) else null;
        if (remembered) |window| next.last_session_window = window.ref();
    }
    next.default_font_size = self.default_font_size;
    next.loaded = true;
    self.deinit();
    self.* = next;
}

pub fn setActiveWindow(self: *Self, window: *Window) void {
    if (self.active_window) |old| {
        if (!std.mem.eql(u8, old.session_id, window.session_id)) {
            const retained = old.ref();
            if (self.last_session_window) |previous| previous.unref();
            self.last_session_window = retained;
        }
    }
    self.active_window = window;
}

fn otherSessionWindow(self: *const Self, previous: *const Window, active: *const Window) ?*Window {
    if (std.mem.eql(u8, previous.session_id, active.session_id)) return null;
    const session = self.sessionById(previous.session_id) orelse return null;
    return session.find(previous.window_id) orelse if (session.windows.items.len != 0) session.windows.items[0] else null;
}

pub fn lastSessionWindow(self: *const Self) ?*Window {
    return self.otherSessionWindow(self.last_session_window orelse return null, self.active_window orelse return null);
}

pub fn sessionTarget(self: *const Self, target: commands.Target) ?*Window {
    const active = self.active_window orelse return null;
    const sessions = self.sessions.items;
    if (target == .id) {
        const session = self.sessionById(target.id) orelse return null;
        return if (session.windows.items.len != 0) session.windows.items[0] else null;
    }
    const current = for (sessions, 0..) |session, i| {
        if (std.mem.eql(u8, session.id, active.session_id)) break i;
    } else return null;
    for (1..sessions.len) |distance| {
        const delta = if (target == .next) distance else sessions.len - distance;
        const windows = sessions[(current + delta) % sessions.len].windows.items;
        if (windows.len != 0) return windows[0];
    }
    return null;
}

pub fn sessionReconnected(self: *Self, id: []const u8) void {
    const session = self.sessionById(id) orelse return;
    for (session.windows.items) |window| {
        for (window.tiled.blocks) |*block| {
            block.subscribed = false;
            block.retry_stream = false;
        }
        window.renew_ownership = window == self.active_window;
    }
}

pub fn snapshot(self: *Self, io: std.Io, session: []const u8, id: []const u8, bytes: []const u8) !?Location {
    const loc = self.locate(session, id) orelse return null;
    const block = loc.block();
    if (block.closed) return null;
    if (block.replica) |rep| {
        const emulator = try @import("../terminal/Emulator.zig").initFromSnapshot(io, self.alloc, bytes);
        rep.emulator.deinit();
        rep.emulator = emulator;
    } else block.replica = try Replica.new(io, self.alloc, bytes);
    block.retry_stream = false;
    return loc;
}
