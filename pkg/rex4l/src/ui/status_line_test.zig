const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const MainWindow = @import("application_window.zig").MainWindow;
const StatusLine = @import("StatusLine.zig");
const Window = @import("../model/Window.zig");
const AppState = @import("../model/AppState.zig");
const Appearance = @import("../config.zig").Appearance;

test "status line adapts to its edge, marks overflow and preserves all drawer entries" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var state = AppState.init(a);
    defer state.deinit();
    const arena = state.arena.allocator();
    try state.sessions.append(arena, .{ .label = "workbench", .id = "s" });
    try state.sessions.append(arena, .{ .label = "empty", .id = "empty" });
    try state.sessions.append(arena, .{ .label = "docs", .id = "docs" });
    try state.sessions.items[2].windows.append(arena, try Window.create(a, "docs", "w", .{ .window_id = "w" }));
    const session = &state.sessions.items[0];
    const names = [_][]const u8{ "editor", "server", "git", "shell", "build", "logs", "docs" };
    for (names) |name| try session.windows.append(arena, try Window.create(a, "s", name, .{ .window_id = name, .label = name }));

    for ([_]@import("../config.zig").StatusLine.Position{ .top, .right, .bottom, .left }) |position| {
        const side = position == .left or position == .right;
        const appearance = Appearance{ .status_line = .{ .position = position } };
        state.active_window = session.windows.items[1];
        const win = gobject.ext.newInstance(MainWindow, .{});
        const window = gobject.ext.as(gtk.Window, win);
        defer window.destroy();
        window.setDefaultSize(840, 520);
        win.appearance = &appearance;
        win.state = &state;
        win.layout = gtk.Box.new(.horizontal, 0);
        win.overlay = gtk.Overlay.new();
        win.overlay.setChild(win.layout.as(gtk.Widget));
        var line: StatusLine = undefined;
        const root = line.init(win);
        defer line.deinit();
        window.setChild(root);
        root.allocate(840, 520, -1, null);
        try std.testing.expectEqual(side, line.compact);
        try std.testing.expectEqual(appearance.status_line.thickness, line.bar.as(gtk.Widget).getHeight());
        window.setDefaultSize(520, 840);
        try std.testing.expectEqual(!side, line.compact);
        try std.testing.expect(line.preview.as(gtk.Widget).getLastChild().?.hasCssClass("active") == 0);
        state.active_window = session.windows.items[6];
        line.refresh();
        try std.testing.expect(line.preview.as(gtk.Widget).getLastChild().?.hasCssClass("active") != 0);
        line.open();
        try std.testing.expectEqual(6, line.list.getSelectedRow().?.getIndex());
        gobject.signalEmitByName(line.session_toggle.as(gobject.Object), "clicked");
        try std.testing.expectEqual(0, line.list.getSelectedRow().?.getIndex());
        try std.testing.expect(line.list.getRowAtIndex(1) != null and line.list.getRowAtIndex(2) == null);
        gobject.signalEmitByName(line.list.as(gobject.Object), "row-activated", line.list.getSelectedRow().?);
        try std.testing.expect(line.scroll.as(gtk.Widget).getVisible() == 0);
        try std.testing.expect(state.active_window == session.windows.items[6]);
    }
}
