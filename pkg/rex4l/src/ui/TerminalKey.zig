//! Storage for a client.key event, borrowed until dispatch copies it.
//! This is used to decode input events that are not captured by the pane / block
const std = @import("std");
const gdk = @import("gdk");
const KeyEvent = @import("../rex/root.zig").protocol.KeyEvent;

flags: [32]u8 = undefined,
text: [4]u8 = undefined,
name: [8]u8 = undefined,

pub fn encode(self: *@This(), base: c_uint, keyval: c_uint, mods: gdk.ModifierType, macos: bool) ?KeyEvent {
    const shift = mods.shift_mask or keyval == gdk.KEY_ISO_Left_Tab;
    const super = mods.super_mask or mods.meta_mask;
    // Shortcuts have already had first refusal. Use the same terminal event
    // as physical Escape for the traditional Ctrl+[ alias (ASCII 0x1b).
    if (base == gdk.KEY_bracketleft and mods.control_mask and !shift and !mods.alt_mask and !super)
        return .{ .key = "escape" };
    if (macos and super and !shift and !mods.control_mask and !mods.alt_mask) {
        // Leave the application accelerator to GTK. Legacy terminals have no
        // Command-delete sequence; use the standard kill-to-start binding.
        if (base == gdk.KEY_q) return null;
        if (keyval == gdk.KEY_BackSpace) return .{ .key = "key_u", .mods = "ctrl", .unshifted_codepoint = 'u' };
    }
    const flags = std.fmt.bufPrint(&self.flags, "{s}{s}{s}{s}", .{
        if (shift) "shift+" else "",
        if (mods.control_mask) "ctrl+" else "",
        if (mods.alt_mask) "alt+" else "",
        if (super) "super+" else "",
    }) catch unreachable;
    const modifiers = std.mem.trimEnd(u8, flags, "+");
    const named: ?[]const u8 = switch (keyval) {
        gdk.KEY_Up, gdk.KEY_KP_Up => "arrow_up",
        gdk.KEY_Down, gdk.KEY_KP_Down => "arrow_down",
        gdk.KEY_Left, gdk.KEY_KP_Left => "arrow_left",
        gdk.KEY_Right, gdk.KEY_KP_Right => "arrow_right",
        gdk.KEY_Tab, gdk.KEY_KP_Tab, gdk.KEY_ISO_Left_Tab => "tab",
        gdk.KEY_Return => "enter",
        gdk.KEY_KP_Enter => "numpad_enter",
        gdk.KEY_BackSpace => "backspace",
        gdk.KEY_Escape => "escape",
        gdk.KEY_Delete, gdk.KEY_KP_Delete => "delete",
        gdk.KEY_Insert, gdk.KEY_KP_Insert => "insert",
        gdk.KEY_Home, gdk.KEY_KP_Home => "home",
        gdk.KEY_End, gdk.KEY_KP_End => "end",
        gdk.KEY_Page_Up, gdk.KEY_KP_Page_Up => "page_up",
        gdk.KEY_Page_Down, gdk.KEY_KP_Page_Down => "page_down",
        gdk.KEY_F1...gdk.KEY_F25 => std.fmt.bufPrint(&self.name, "f{d}", .{keyval - gdk.KEY_F1 + 1}) catch unreachable,
        else => null,
    };
    if (named) |key| return .{ .key = key, .mods = modifiers };

    const cp = gdk.keyvalToUnicode(keyval);
    if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp > 0x10ffff) return null;
    const unshifted = gdk.keyvalToUnicode(base);
    const key: []const u8 = switch (unshifted) {
        'a'...'z' => std.fmt.bufPrint(&self.name, "key_{c}", .{@as(u8, @intCast(unshifted))}) catch unreachable,
        '0'...'9' => std.fmt.bufPrint(&self.name, "digit_{c}", .{@as(u8, @intCast(unshifted))}) catch unreachable,
        ' ' => "space",
        '-' => "minus",
        '=' => "equal",
        '[' => "bracket_left",
        ']' => "bracket_right",
        '\\' => "backslash",
        ';' => "semicolon",
        '\'' => "quote",
        ',' => "comma",
        '.' => "period",
        '/' => "slash",
        '`' => "backquote",
        else => "unidentified",
    };
    const len = std.unicode.utf8Encode(@intCast(cp), &self.text) catch return null;
    return .{
        .key = key,
        .mods = modifiers,
        .unshifted_codepoint = @intCast(unshifted),
        .text = if (mods.control_mask or super) "" else self.text[0..len],
        .consumed_mods = if (shift and !mods.control_mask and !super and cp != unshifted) "shift" else "",
    };
}

test "named keys retain modifiers and have no text" {
    var buf: @This() = .{};
    for ([_]c_uint{ gdk.KEY_Up, gdk.KEY_Down, gdk.KEY_Left, gdk.KEY_Right, gdk.KEY_BackSpace, gdk.KEY_Delete, gdk.KEY_Tab }, [_][]const u8{ "arrow_up", "arrow_down", "arrow_left", "arrow_right", "backspace", "delete", "tab" }) |key, name| {
        const plain = buf.encode(key, key, .{}, true).?;
        try std.testing.expectEqualStrings(name, plain.key);
        try std.testing.expectEqualStrings("", plain.mods);
        try std.testing.expectEqualStrings("", plain.text);
        const event = buf.encode(key, key, .{ .alt_mask = true }, true).?;
        try std.testing.expectEqualStrings(name, event.key);
        try std.testing.expectEqualStrings("", event.text);
        try std.testing.expectEqualStrings("alt", event.mods);
    }
    try std.testing.expectEqualStrings("ctrl", buf.encode(gdk.KEY_KP_Left, gdk.KEY_KP_Left, .{ .control_mask = true }, false).?.mods);
    try std.testing.expectEqualStrings("shift", buf.encode(gdk.KEY_Tab, gdk.KEY_ISO_Left_Tab, .{}, false).?.mods);
    try std.testing.expectEqualStrings("shift+ctrl", buf.encode(gdk.KEY_Tab, gdk.KEY_KP_Tab, .{ .shift_mask = true, .control_mask = true }, false).?.mods);
    try std.testing.expectEqualStrings("super", buf.encode(gdk.KEY_BackSpace, gdk.KEY_BackSpace, .{ .super_mask = true }, false).?.mods);
    const kill = buf.encode(gdk.KEY_BackSpace, gdk.KEY_BackSpace, .{ .meta_mask = true }, true).?;
    try std.testing.expectEqualStrings("key_u", kill.key);
    try std.testing.expectEqualStrings("ctrl", kill.mods);
}

test "unbound modified characters retain the base key and modifier" {
    var buf: @This() = .{};
    for ("jknp") |letter| {
        const event = buf.encode(letter, letter, .{ .alt_mask = true }, true).?;
        try std.testing.expectEqualStrings(&.{ 'k', 'e', 'y', '_', letter }, event.key);
        try std.testing.expectEqualStrings("alt", event.mods);
        try std.testing.expectEqualStrings(&.{letter}, event.text);
        try std.testing.expectEqual(letter, event.unshifted_codepoint);
    }
    const ctrl = buf.encode(']', ']', .{ .control_mask = true }, false).?;
    try std.testing.expectEqualStrings("bracket_right", ctrl.key);
    try std.testing.expectEqualStrings("ctrl", ctrl.mods);
    try std.testing.expectEqualStrings("", ctrl.text);
    const shifted = buf.encode('5', '%', .{ .shift_mask = true }, false).?;
    try std.testing.expectEqualStrings("%", shifted.text);
    try std.testing.expectEqualStrings("shift", shifted.consumed_mods);
}

test "only unmodified Ctrl+[ aliases physical Escape after shortcut handling" {
    var buf: @This() = .{};
    const esc = buf.encode(gdk.KEY_Escape, gdk.KEY_Escape, .{}, false).?;
    const alias = buf.encode('[', '[', .{ .control_mask = true }, false).?;
    try std.testing.expectEqualDeep(esc, alias);
    try std.testing.expectEqualStrings("[", buf.encode('[', '[', .{}, false).?.text);
    try std.testing.expectEqualStrings("shift+ctrl", buf.encode('[', '{', .{ .control_mask = true, .shift_mask = true }, false).?.mods);
    try std.testing.expectEqualStrings("ctrl+alt", buf.encode('[', '[', .{ .control_mask = true, .alt_mask = true }, true).?.mods);
}
