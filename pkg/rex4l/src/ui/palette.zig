//! Only offer commands with a working handler and concrete arguments.
const std = @import("std");
const Command = @import("../command.zig").Command;

const Binding = @import("../keymap.zig").Binding;

pub const Item = struct {
    title: [:0]const u8,
    keywords: []const u8 = "",
    command: Command,

    pub fn shortcut(self: Item, arena: std.mem.Allocator, bindings: []const Binding) !?[:0]const u8 {
        for (bindings) |binding| {
            const same = switch (self.command) {
                .pane_resize => |resize| binding.command == .pane_resize and binding.command.pane_resize.direction == resize.direction,
                else => std.meta.eql(self.command, binding.command),
            };
            if (!same or binding.key_names.len == 0) continue;
            if (binding.mode.len == 0) return try std.mem.joinZ(arena, " ", binding.key_names);
            for (bindings) |prefix| {
                if (prefix.mode.len != 0 or prefix.command != .input_enter_mode or
                    !std.mem.eql(u8, prefix.command.input_enter_mode, binding.mode)) continue;
                const keys = try std.mem.concat(arena, []const u8, &.{ prefix.key_names, binding.key_names });
                return try std.mem.joinZ(arena, " ", keys);
            }
        }
        return null;
    }

    pub fn description(self: Item) [:0]const u8 {
        return switch (self.command) {
            .session_new => "Start a session with a new terminal.",
            .hosts_open => "Add or manage remote hosts for SSH connections.",
            .session_pick => "Choose a session to switch to.",
            .session_picker_toggle => "Show or hide the session picker.",
            .prompt_session_rename => "Give the current session a new name.",
            .session_select => |s| if (s == .next) "Switch to the next session in the list." else "Switch to the previous session in the list.",
            .session_toggle_last => "Return to the session you used most recently.",
            .window_pick => "Choose a window to switch to.",
            .window_new => "Open a new window in the current session.",
            .prompt_window_rename => "Change the name of the current window.",
            .window_select => |w| switch (w) {
                .recent => "Return to the window you used most recently.",
                .next => "Switch to the next window in this session.",
                else => "Switch to the previous window in this session.",
            },
            .pane_split => |s| switch (s.direction) {
                .left => "Open a new pane to the left of the active pane.",
                .right => "Open a new pane to the right of the active pane.",
                .up => "Open a new pane above the active pane.",
                .down => "Open a new pane below the active pane.",
            },
            .prompt_pane_rename => "Change the title of the active pane.",
            .layout_cycle => "Switch between tiled panes and scrolling columns.",
            .pane_cycle_width => "Cycle through preset widths for the active column.",
            .pane_toggle_zoom => "Expand the active pane to fill the window or restore the layout.",
            .layout_equalize => "Distribute space evenly among panes.",
            .pane_toggle_last => "Return focus to the last pane you used.",
            .pane_select => |p| if (p == .next) "Focus the next pane in this window." else "Focus the previous pane in this window.",
            .pane_focus => "Focus the neighboring pane in that direction.",
            .pane_move => "Swap the active pane with its neighbor in that direction.",
            .pane_resize => "Move the split boundary in that direction.",
            .copy_mode_enter => "Browse scrollback and select text with the keyboard.",
            .clipboard_copy => "Copy the active pane’s visible text to the clipboard.",
            .clipboard_paste => "Send clipboard text to the active pane.",
            .pane_close => "Close the active pane and its terminal.",
            .window_close => "Close the current window and all its panes.",
            else => unreachable,
        };
    }

    pub fn matches(self: Item, query: []const u8) bool {
        var words = std.mem.tokenizeAny(u8, query, " \t");
        while (words.next()) |word| {
            if (std.ascii.findIgnoreCase(self.title, word) == null and
                std.ascii.findIgnoreCase(self.keywords, word) == null) return false;
        }
        return true;
    }
};

pub const items = [_]Item{
    .{ .title = "New Session", .keywords = "create new-session", .command = .session_new },
    .{ .title = "Manage Hosts…", .keywords = "add connect remote ssh server", .command = .hosts_open },
    .{ .title = "Switch Session…", .keywords = "pick list", .command = .session_pick },
    .{ .title = "Toggle SessionPicker", .keywords = "show hide", .command = .session_picker_toggle },
    .{ .title = "Rename Session…", .command = .prompt_session_rename },
    .{ .title = "Next Session", .command = .{ .session_select = .next } },
    .{ .title = "Previous Session", .command = .{ .session_select = .previous } },
    .{ .title = "Toggle Last Session", .keywords = "switch previous recent", .command = .session_toggle_last },
    .{ .title = "List Windows…", .keywords = "switch tab status line", .command = .window_pick },
    .{ .title = "New Window", .keywords = "tab create new-window", .command = .window_new },
    .{ .title = "Rename Window…", .keywords = "tab", .command = .prompt_window_rename },
    .{ .title = "Toggle Last Window", .keywords = "tab recent", .command = .{ .window_select = .recent } },
    .{ .title = "Next Window", .keywords = "tab", .command = .{ .window_select = .next } },
    .{ .title = "Previous Window", .keywords = "tab", .command = .{ .window_select = .previous } },
    .{ .title = "Split Pane Right", .keywords = "horizontal", .command = .{ .pane_split = .{ .direction = .right } } },
    .{ .title = "Split Pane Down", .keywords = "vertical", .command = .{ .pane_split = .{ .direction = .down } } },
    .{ .title = "Split Pane Left", .keywords = "horizontal", .command = .{ .pane_split = .{ .direction = .left } } },
    .{ .title = "Split Pane Up", .keywords = "vertical", .command = .{ .pane_split = .{ .direction = .up } } },
    .{ .title = "Rename Pane…", .command = .prompt_pane_rename },
    .{ .title = "Toggle Scrolling View", .keywords = "layout tiled columns", .command = .{ .layout_cycle = .next } },
    .{ .title = "Cycle Pane Width", .keywords = "resize scrolling column", .command = .pane_cycle_width },
    .{ .title = "Toggle Pane Zoom", .command = .pane_toggle_zoom },
    .{ .title = "Balance Panes", .keywords = "equalize layout splits", .command = .layout_equalize },
    .{ .title = "Toggle Last Pane", .keywords = "focus recent", .command = .pane_toggle_last },
    .{ .title = "Focus Next Pane", .command = .{ .pane_select = .next } },
    .{ .title = "Focus Previous Pane", .command = .{ .pane_select = .previous } },
    .{ .title = "Enter Copy Mode", .keywords = "scrollback", .command = .copy_mode_enter },
    .{ .title = "Copy Visible Text", .keywords = "clipboard", .command = .clipboard_copy },
    .{ .title = "Paste", .keywords = "clipboard", .command = .clipboard_paste },
} ++ directional ++ [_]Item{
    .{ .title = "Close Pane", .keywords = "kill", .command = .pane_close },
    .{ .title = "Close Window", .keywords = "tab kill", .command = .window_close },
};

const directional = blk: {
    var result: [12]Item = undefined;
    for (.{ "Left", "Right", "Up", "Down" }, [_]@import("../command.zig").Direction{ .left, .right, .up, .down }, 0..) |name, dir, i| {
        result[i] = .{ .title = "Focus Pane " ++ name, .command = .{ .pane_focus = dir } };
        result[i + 4] = .{ .title = "Move Pane " ++ name, .keywords = "swap", .command = .{ .pane_move = dir } };
        result[i + 8] = .{ .title = "Resize Pane " ++ name, .command = .{ .pane_resize = .{ .direction = dir } } };
    }
    break :blk result;
};

test "palette shortcuts include configured mode prefixes and match command arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bindings = [_]Binding{
        .{ .mode = "", .keys = &.{}, .key_names = &.{"ctrl+a"}, .command = .{ .input_enter_mode = "tmux" }, .once = true },
        .{ .mode = "tmux", .keys = &.{}, .key_names = &.{ "g", "h" }, .command = .{ .pane_focus = .left }, .once = false },
    };
    try std.testing.expectEqualStrings("ctrl+a g h", (try directional[0].shortcut(a, &bindings)).?);
    try std.testing.expect(try directional[1].shortcut(a, &bindings) == null);
    try std.testing.expect(try directional[0].shortcut(a, bindings[1..]) == null);
}

test "palette filters titles and aliases by all query words" {
    var matches: usize = 0;
    for (items) |item| {
        try std.testing.expect(item.description().len > 0);
        try std.testing.expect(item.matches(""));
        try std.testing.expect(!item.matches("no-such-command"));
        if (item.matches("TAB new")) {
            try std.testing.expect(item.command == .window_new);
            matches += 1;
        }
    }
    try std.testing.expectEqual(1, matches);
}
