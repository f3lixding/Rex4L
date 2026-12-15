const std = @import("std");
const SetTheme = @import("rex/protocol.zig").TerminalSetTheme;

pub fn named(name: []const u8) ?SetTheme.Args {
    if (std.ascii.eqlIgnoreCase(name, "Gruvbox Dark")) return gruvbox_dark;
    if (std.ascii.eqlIgnoreCase(name, "Gruvbox Light")) return gruvbox_light;
    return null;
}

pub const gruvbox_light: SetTheme.Args = .{
    .background = "#fbf1c7",
    .foreground = "#3c3836",
    .cursor = "#3c3836",
    .scheme = .light,
    .palette = indexed(.{
        "#fbf1c7", "#cc241d", "#98971a", "#d79921",
        "#458588", "#b16286", "#689d6a", "#7c6f64",
        "#928374", "#9d0006", "#79740e", "#b57614",
        "#076678", "#8f3f71", "#427b58", "#3c3836",
    }),
};

pub const gruvbox_dark: SetTheme.Args = .{
    .background = "#282828",
    .foreground = "#ebdbb2",
    .cursor = "#ebdbb2",
    .scheme = .dark,
    .palette = indexed(.{
        "#282828", "#cc241d", "#98971a", "#d79921",
        "#458588", "#b16286", "#689d6a", "#a89984",
        "#928374", "#fb4934", "#b8bb26", "#fabd2f",
        "#83a598", "#d3869b", "#8ec07c", "#ebdbb2",
    }),
};

fn indexed(comptime colors: [16][]const u8) [16][]const u8 {
    var palette: [16][]const u8 = undefined;
    for (colors, 0..) |color, i| palette[i] = std.fmt.comptimePrint("{d}={s}", .{ i, color });
    return palette;
}

test "Gruvbox uses Rex indexed ANSI overrides on the target block" {
    const alloc = std.testing.allocator;
    const request = try @import("rex/protocol.zig").encodeRequest(alloc, SetTheme, "1", .{
        .session_id = "s",
        .block_id = "b",
        .args = gruvbox_dark,
    });
    defer alloc.free(request);
    const parsed = try std.json.parseFromSlice(struct { method: []const u8, payload: SetTheme.Params }, alloc, request, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("com.superlogical.terminal.set_theme", parsed.value.method);
    try std.testing.expectEqualStrings("b", parsed.value.payload.block_id);
    const args = parsed.value.payload.args;
    try std.testing.expectEqualStrings("#282828", args.background);
    try std.testing.expectEqualStrings("0=#282828", args.palette[0]);
    try std.testing.expectEqualStrings("15=#ebdbb2", args.palette[15]);
}
