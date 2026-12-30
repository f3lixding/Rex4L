const std = @import("std");
const Window = @import("Window.zig");
const WindowTarget = @import("../command.zig").WindowTarget;

id: @import("../SessionKey.zig"),
label: [:0]const u8,
qualified_label: ?[:0]const u8 = null,
windows: std.ArrayList(*Window) = .empty,
load_failed: bool = false,
// Borrowed from windows; rebuilt on every reconciliation.
selected: ?*Window = null,
recent: ?*Window = null,

pub fn displayName(self: *const @This()) [:0]const u8 {
    return self.qualified_label orelse if (self.label.len != 0) self.label else "Unnamed session";
}

pub fn find(self: *const @This(), id: []const u8) ?*Window {
    for (self.windows.items) |window| if (std.mem.eql(u8, window.window_id, id)) return window;
    return null;
}

pub fn target(self: *const @This(), current: *Window, choice: WindowTarget) ?*Window {
    const windows = self.windows.items;
    const pos = std.mem.indexOfScalar(*Window, windows, current) orelse return null;
    return switch (choice) {
        .next => windows[(pos + 1) % windows.len],
        .previous => windows[(pos + windows.len - 1) % windows.len],
        .index => |i| if (i < windows.len) windows[i] else null,
        .id => |id| self.find(id),
        .last => windows[windows.len - 1],
        .recent => self.recent,
    };
}
