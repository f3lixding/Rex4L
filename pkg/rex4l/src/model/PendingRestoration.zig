//! Runtime preferences still waiting for a successful host snapshot.
const std = @import("std");
const AppState = @import("AppState.zig");
const SessionKey = @import("../SessionKey.zig");
const Saved = @import("SerializableAppState.zig");
const Self = @This();

active_session: ?SessionKey = null,
previous_session: ?SessionKey = null,
// We own the mutable list. Strings and nested preferences borrow the startup arena.
sessions: std.ArrayList(Saved.Session) = .empty,

pub fn init(alloc: std.mem.Allocator, saved: Saved) !Self {
    return .{
        .active_session = saved.active_session,
        .previous_session = saved.previous_session,
        .sessions = .fromOwnedSlice(try alloc.dupe(Saved.Session, saved.sessions)),
    };
}

pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
    self.sessions.deinit(alloc);
}

pub fn cancelSelection(self: *Self) void {
    self.active_session = null;
    self.previous_session = null;
}

pub fn restoreHost(self: *Self, state: *AppState, host: []const u8) void {
    // Walk backwards so swapRemove only moves entries we've already visited.
    var i = self.sessions.items.len;
    while (i > 0) {
        i -= 1;
        const entry = self.sessions.items[i];
        if (!std.mem.eql(u8, entry.id.host_id, host)) continue;

        if (state.sessionById(entry.id)) |session| {
            if (session.load_failed) continue;
            if (entry.selected_window) |id| session.selected = session.find(id) orelse session.selected;
            for (entry.windows) |window| {
                if (session.find(window.id)) |w| window.restore(w, state.default_font_size);
            }
            if (state.active_window) |w| {
                if (w.session_id.eql(entry.id)) state.active_window = session.selected;
            }
        }
        // Restored, or confirmed absent by this host's successful session list.
        _ = self.sessions.swapRemove(i);
    }

    // The previous host can report an empty list before the active host arrives.
    if (self.previous_session) |id| {
        if (std.mem.eql(u8, id.host_id, host) and state.sessionById(id) == null) self.previous_session = null;
    }
    if (self.active_session) |id| {
        if (!std.mem.eql(u8, id.host_id, host)) return;
        if (state.sessionById(id)) |session| {
            if (session.load_failed) return;
            state.active_window = session.selected orelse state.active_window;
        }
        self.active_session = null;
    }
    if (self.previous_session) |id| {
        if (state.sessionById(id)) |session| {
            if (session.load_failed) return;
            if (session.selected) |w| {
                if (state.active_window != w and state.last_session_window == null) state.last_session_window = w.ref();
            }
        } else if (!std.mem.eql(u8, id.host_id, host)) return;
        self.previous_session = null;
    }
}
