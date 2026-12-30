//! Main-thread owner of the Rex session graph. No widget lifetimes or GTK
//! callbacks participate in reconciliation. Incoming snapshots are borrowed.
const std = @import("std");
const SessionKey = @import("../SessionKey.zig");
const WindowKey = @import("../updates.zig").WindowKey;
const Session = @import("Session.zig");
const HostDirectory = @import("HostDirectory.zig");
const PendingRestoration = @import("PendingRestoration.zig");
const Window = @import("Window.zig");
const Block = @import("Block.zig");
const Replica = @import("Replica.zig");
const PaneKey = @import("PaneKey.zig");
const Overview = @import("../rex/SessionOverview.zig");
const commands = @import("../command.zig");
const Self = @This();
pub const SerializableAppState = @import("SerializableAppState.zig");

alloc: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
sessions: std.ArrayList(Session) = .empty,
active_window: ?*Window = null,
last_session_window: ?*Window = null,
pending: ?WindowKey = null,
retired: std.ArrayList(PaneKey) = .empty,
loaded: bool = false,
unrestored: PendingRestoration = .{},
hosts: HostDirectory = .{},
default_font_size: f32 = (@import("ghostty-renderer").FontConfig{}).size,

/// Changes borrow the model and update payload until the next update.
pub const Change = union(enum) {
    none,
    sessions,
    hosts: std.meta.Tag(HostDirectory.Event),
    selection: *Window,
    closed: Location,
    snapshot: Location,
    output: struct { location: Location, bytes: []const u8 },
    resize: Location,
};

pub fn apply(self: *Self, io: std.Io, update: @import("../updates.zig").PaneUpdate) !Change {
    switch (update) {
        .hosts => |event| {
            try self.hosts.apply(self.alloc, event);
            return .{ .hosts = std.meta.activeTag(event) };
        },
        .host_removed => |host| {
            // Unlike an outage, explicit removal retires this host's windows and streams.
            try self.reconcile(.{ .alloc = self.alloc, .host = host });
            _ = self.hosts.status.remove(host);
            if (self.pending) |key| {
                if (std.mem.eql(u8, key.host_id, host)) {
                    key.deinit(self.alloc);
                    self.pending = null;
                }
            }
            return .sessions;
        },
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
        .snapshot => |s| if (try self.snapshot(io, s.key.session_key, s.key.block_id, s.bytes)) |loc| return .{ .snapshot = loc },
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
    self.unrestored.deinit(self.alloc);
    self.hosts.deinit(self.alloc);
    if (self.last_session_window) |window| window.unref();
    for (self.sessions.items) |session| for (session.windows.items) |window| window.unref();
    self.arena.deinit();
    for (self.retired.items) |key| key.deinit(self.alloc);
    self.retired.deinit(self.alloc);
    if (self.pending) |id| id.deinit(self.alloc);
}

pub fn sessionById(self: *const Self, id: SessionKey) ?*Session {
    for (self.sessions.items) |*session| if (id.eql(session.id)) return session;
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

pub fn locate(self: *const Self, session_id: SessionKey, block_id: []const u8) ?Location {
    const session = self.sessionById(session_id) orelse return null;
    for (session.windows.items) |window| {
        if (window.indexOf(block_id)) |index| return .{ .window = window, .index = index };
    }
    return null;
}

/// Live preferences are copied; pending preferences still borrow the startup arena.
pub fn captureWorkspace(self: *const Self, a: std.mem.Allocator, configured_size: f32) !SerializableAppState {
    const pending = self.unrestored.sessions.items;
    const sessions = try a.alloc(SerializableAppState.Session, self.sessions.items.len + pending.len);
    var count: usize = 0;
    for (self.sessions.items) |session| {
        // An initial failed view is only a placeholder, not an empty session.
        if (session.load_failed and session.windows.items.len == 0) continue;
        const saved = &sessions[count];
        count += 1;
        const windows = try a.alloc(SerializableAppState.Window, session.windows.items.len);
        var latest: i64 = 0;
        for (session.windows.items) |w| latest = @max(latest, w.canvas.raised);
        for (windows, session.windows.items) |*window, w| {
            window.* = try .capture(a, w, self.default_font_size, latest > 0 and w.canvas.raised == latest);
        }
        saved.* = .{
            .id = try session.id.dupe(a),
            .selected_window = if (session.selected) |w| try a.dupe(u8, w.window_id) else null,
            .windows = windows,
        };
    }
    @memcpy(sessions[count..][0..pending.len], pending);
    const active = self.unrestored.active_session orelse if (self.active_window) |w| w.session_id else null;
    const previous = self.unrestored.previous_session orelse if (self.lastSessionWindow()) |w| w.session_id else null;
    return .{
        .font_zoom = self.default_font_size - configured_size,
        .active_session = if (active) |id| try id.dupe(a) else null,
        .previous_session = if (previous) |id| try id.dupe(a) else null,
        .sessions = sessions[0 .. count + pending.len],
    };
}

/// Called before discovery. Saved strings and window preferences must outlive the model.
pub fn restoreWorkspace(self: *Self, saved: SerializableAppState, configured_size: f32) !void {
    std.debug.assert(!self.loaded);
    const pending = try PendingRestoration.init(self.alloc, saved);
    self.unrestored.deinit(self.alloc);
    self.unrestored = pending;
    self.default_font_size = std.math.clamp(configured_size + saved.font_zoom, 1, 128);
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
    return self.locate(key.session_key, key.block_id);
}

pub fn isActivePane(self: *const Self, key: PaneKey) bool {
    const loc = self.lookup(key) orelse return false;
    return self.active_window == loc.window and !loc.block().closed;
}

fn findWindow(self: *const Self, key: WindowKey) ?*Window {
    for (self.sessions.items) |session| {
        if (!std.mem.eql(u8, session.id.host_id, key.host_id)) continue;
        if (session.find(key.window_id)) |window| return window;
    }
    return null;
}

// The new-window reply and overview arrive on independent sockets.
pub fn selectCreated(self: *Self, id: WindowKey) !?*Window {
    const found = self.findWindow(id);
    const pending = if (found == null) try id.dupe(self.alloc) else null;
    if (self.pending) |old| old.deinit(self.alloc);
    self.pending = pending;
    return found;
}

// Snapshots normally preserve window order. Only search when a window moved.
fn windowAt(session: ?*const Session, index: usize, id: []const u8) ?*Window {
    const s = session orelse return null;
    if (index < s.windows.items.len) {
        const candidate = s.windows.items[index];
        if (std.mem.eql(u8, candidate.window_id, id)) return candidate;
    }
    return s.find(id);
}

// Copy arena-owned metadata, retaining the live windows and their streams.
fn retainSession(next: *Self, old: Session) !void {
    const a = next.arena.allocator();
    var copy = old;
    copy.id = try old.id.dupe(a);
    copy.label = try a.dupeSentinel(u8, old.label, 0);
    if (old.qualified_label) |label| copy.qualified_label = try a.dupeSentinel(u8, label, 0);
    copy.windows = .fromOwnedSlice(try a.dupe(*Window, old.windows.items));
    for (copy.windows.items) |w| _ = w.ref();
    next.sessions.appendAssumeCapacity(copy);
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
    try next.sessions.ensureTotalCapacity(a, self.sessions.items.len + overview.entries.items.len);
    // Replace this host's contiguous group in place, preserving picker order.
    var tail = self.sessions.items;
    while (tail.len != 0 and !std.mem.eql(u8, tail[0].id.host_id, overview.host)) : (tail = tail[1..]) {
        try next.retainSession(tail[0]);
    }
    for (overview.entries.items) |entry| {
        const key: SessionKey = .{ .host_id = overview.host, .session_id = entry.session.session_id };
        if (entry.details == .view_error) {
            if (self.sessionById(key)) |old| {
                try next.retainSession(old.*);
                next.sessions.items[next.sessions.items.len - 1].load_failed = true;
                continue;
            }
        }
        const session_label = try a.dupeSentinel(u8, entry.session.label, 0);
        const id_copy = try key.dupe(a);
        const session = next.sessions.addOneAssumeCapacity();
        session.* = .{ .id = id_copy, .label = session_label };
        if (overview.host_label.len != 0) {
            session.qualified_label = try std.fmt.allocPrintSentinel(a, "{s} / {s}", .{ overview.host_label, session.displayName() }, 0);
        }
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
            if (std.mem.eql(u8, view.active_window_id orelse "", id)) {
                session.selected = window;
                if (server_active == null) server_active = window;
            }
        }
        if (previous) |old| {
            if (old.selected) |w| session.selected = session.find(w.window_id) orelse session.selected;
            if (old.recent) |w| session.recent = session.find(w.window_id);
            if (session.recent == session.selected) session.recent = null;
        }
        if (session.selected == null and session.windows.items.len != 0) session.selected = session.windows.items[0];
    }

    for (tail) |old| {
        if (!std.mem.eql(u8, old.id.host_id, overview.host)) try next.retainSession(old);
    }
    if (first == null) {
        for (next.sessions.items) |session| {
            if (session.selected) |w| {
                first = w;
                break;
            }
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
    if (pending orelse preserved orelse server_active orelse first) |w| next.setActiveWindow(w);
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
            window.inheritRecent(existing);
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
    std.mem.swap(HostDirectory, &next.hosts, &self.hosts);
    std.mem.swap(PendingRestoration, &next.unrestored, &self.unrestored);
    if (pending != null) next.unrestored.cancelSelection();
    next.unrestored.restoreHost(&next, overview.host);
    self.deinit();
    self.* = next;
}

pub fn setActiveWindow(self: *Self, window: *Window) void {
    // GTK also calls this when presenting the model's automatic fallback.
    if (self.active_window != window) self.unrestored.cancelSelection();
    if (self.active_window) |old| {
        if (!old.session_id.eql(window.session_id)) {
            const retained = old.ref();
            if (self.last_session_window) |previous| previous.unref();
            self.last_session_window = retained;
        }
    }
    self.active_window = window;
    for (self.sessions.items) |*session| {
        if (session.id.eql(window.session_id)) {
            if (session.selected != window) session.recent = session.selected;
            session.selected = window;
            break;
        }
    }
}

fn otherSessionWindow(self: *const Self, previous: *const Window, active: *const Window) ?*Window {
    if (previous.session_id.eql(active.session_id)) return null;
    const session = self.sessionById(previous.session_id) orelse return null;
    return session.find(previous.window_id) orelse if (session.windows.items.len != 0) session.windows.items[0] else null;
}

pub fn lastSessionWindow(self: *const Self) ?*Window {
    return self.otherSessionWindow(self.last_session_window orelse return null, self.active_window orelse return null);
}

pub fn sessionTarget(self: *const Self, target: commands.SessionTarget) ?*Window {
    const active = self.active_window orelse return null;
    const sessions = self.sessions.items;
    if (target == .id) {
        const session = self.sessionById(target.id) orelse return null;
        return session.selected;
    }
    const current = for (sessions, 0..) |session, i| {
        if (session.id.eql(active.session_id)) break i;
    } else return null;
    for (1..sessions.len) |distance| {
        const delta = if (target == .next) distance else sessions.len - distance;
        if (sessions[(current + delta) % sessions.len].selected) |w| return w;
    }
    return null;
}

pub fn sessionReconnected(self: *Self, id: SessionKey) void {
    const session = self.sessionById(id) orelse return;
    for (session.windows.items) |window| {
        for (window.tiled.blocks) |*block| {
            block.subscribed = false;
            block.retry_stream = false;
        }
        window.renew_ownership = window == self.active_window;
    }
}

pub fn snapshot(self: *Self, io: std.Io, session: SessionKey, id: []const u8, bytes: []const u8) !?Location {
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
