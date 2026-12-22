//! Each keyboard target owns its prefix, mode and repeat state.
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const keymap = @import("../keymap.zig");
const Chord = keymap.Chord;

matcher: keymap.Matcher = .{},

pub fn press(
    self: *@This(),
    bindings: []const keymap.Binding,
    controller: *gtk.EventControllerKey,
    keyval: c_uint,
    keycode: c_uint,
    mods: gdk.ModifierType,
) keymap.Matcher.Result {
    return self.pressTranslated(bindings, baseKey(controller, keyval, keycode), keyval, mods);
}

pub fn baseKey(controller: *gtk.EventControllerKey, keyval: c_uint, keycode: c_uint) c_uint {
    // Match the unshifted key (e.g. Shift+5), but keep the produced character
    // for layout-dependent shortcuts such as the palette's ':'.
    const widget = controller.as(gtk.EventController).getWidget() orelse return keyval;
    var base = keyval;
    // GDK on macOS can select the alternate key group for Option.
    const group: c_int = if (@import("builtin").os.tag == .macos) 0 else @intCast(controller.getGroup());
    if (widget.getDisplay().translateKey(keycode, .{}, group, &base, null, null, null) == 0) base = keyval;
    return base;
}

pub fn pressTranslated(self: *@This(), bindings: []const keymap.Binding, base: c_uint, keyval: c_uint, mods: gdk.ModifierType) keymap.Matcher.Result {
    const chord = chordFromKey(base, mods) orelse return .pass;
    return self.matcher.pressTimedKey(bindings, chord, gdk.keyvalToUnicode(keyval), glib.getMonotonicTime());
}

pub fn chordFromKey(keyval: c_uint, mods: gdk.ModifierType) ?Chord {
    const named: ?Chord.Named = switch (keyval) {
        gdk.KEY_Up, gdk.KEY_Down, gdk.KEY_Left, gdk.KEY_Right => return null,
        gdk.KEY_Return, gdk.KEY_KP_Enter => .enter,
        gdk.KEY_Tab, gdk.KEY_KP_Tab, gdk.KEY_ISO_Left_Tab => .tab,
        gdk.KEY_BackSpace => .backspace,
        gdk.KEY_Escape => .escape,
        gdk.KEY_Delete => .delete,
        gdk.KEY_Insert => .insert,
        gdk.KEY_Home => .home,
        gdk.KEY_End => .end,
        gdk.KEY_Page_Up => .page_up,
        gdk.KEY_Page_Down => .page_down,
        else => null,
    };
    const cp = gdk.keyvalToUnicode(keyval);
    if (named == null and (cp < 32 or cp > 0x10ffff)) return null;
    return .{
        .key = if (named) |n| .{ .named = n } else .{ .character = @intCast(cp) },
        .shift = mods.shift_mask,
        .ctrl = mods.control_mask,
        .alt = mods.alt_mask,
        .super = mods.super_mask or mods.meta_mask,
    };
}
