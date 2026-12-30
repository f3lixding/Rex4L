//! Only offer commands with a working handler and concrete arguments.
const std = @import("std");
const Command = @import("../command.zig").Command;

pub const Item = struct {
    title: [:0]const u8,
    keywords: []const u8 = "",
    command: Command,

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

test "palette filters titles and aliases by all query words" {
    var matches: usize = 0;
    for (items) |item| {
        try std.testing.expect(item.matches(""));
        try std.testing.expect(!item.matches("no-such-command"));
        if (item.matches("TAB new")) {
            try std.testing.expect(item.command == .window_new);
            matches += 1;
        }
    }
    try std.testing.expectEqual(1, matches);
}
