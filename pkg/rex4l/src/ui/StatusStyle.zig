//! Shared GTK theme for the strip, drawer, prompts and session picker.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const Options = @import("../config.zig").StatusLine;
const Self = @This();

display: *gdk.Display,
base: *gtk.CssProvider,
overrides: ?*gtk.CssProvider = null,

pub fn init(display: *gdk.Display, options: *const Options, radius: u16) Self {
    const base = gtk.CssProvider.new();
    apply(base, options, radius);
    gtk.StyleContext.addProviderForDisplay(display, base.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    var style = Self{ .display = display, .base = base };
    if (options.cssFile()) |path| {
        const overrides = gtk.CssProvider.new();
        overrides.loadFromPath(path.ptr);
        gtk.StyleContext.addProviderForDisplay(display, overrides.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1);
        style.overrides = overrides;
    }
    return style;
}

pub fn deinit(self: Self) void {
    for ([_]?*gtk.CssProvider{ self.base, self.overrides }) |provider| {
        const css = provider orelse continue;
        gtk.StyleContext.removeProviderForDisplay(self.display, css.as(gtk.StyleProvider));
        css.unref();
    }
}

fn apply(provider: *gtk.CssProvider, options: *const Options, radius: u16) void {
    const rules = @embedFile("status-line.css");
    var buffer: [rules.len + 640]u8 = undefined;
    const css = std.fmt.bufPrintSentinel(&buffer,
        \\@define-color rex_surface {s};
        \\@define-color rex_raised {s};
        \\@define-color rex_gold {s};
        \\@define-color rex_ink {s};
        \\.rex-status-line, .rex-status-list, .rex-status-list list, .rex-prompt, .rex-session-picker {{ font-size: {d}px; }}
        \\window.rex-rounded {{ background: transparent; }}
        \\window.rex-rounded .rex-window-content {{ background: @rex_surface; border-radius: {d}px; }}
        \\window.rex-rounded.maximized .rex-window-content, window.rex-rounded.fullscreen .rex-window-content {{ border-radius: 0; }}
        \\{s}
    , .{ &options.background, &options.segment, &options.accent, ink(options.background), options.font_size, radius, rules }, 0) catch unreachable;
    provider.loadFromData(css.ptr, @intCast(css.len));
}

// Custom light surfaces need dark type, independent of the OS theme.
pub fn ink(background: [7]u8) [:0]const u8 {
    var rgb: [3]u32 = undefined;
    for (&rgb, 0..) |*c, i| c.* = std.fmt.parseInt(u8, background[1 + i * 2 ..][0..2], 16) catch unreachable;
    return if (299 * rgb[0] + 587 * rgb[1] + 114 * rgb[2] > 128000) "#202126" else "#f0efed";
}

test "GTK accepts status line, drawer, prompt and session picker rules" {
    const parser = gtk.CssProvider.new();
    defer parser.unref();
    var valid = true;
    const check = struct {
        fn failed(_: *gtk.CssProvider, _: *gtk.CssSection, err: *@import("glib").Error, ok: *bool) callconv(.c) void {
            std.debug.print("Status CSS: {?s}\n", .{err.f_message});
            ok.* = false;
        }
    };
    _ = gtk.CssProvider.signals.parsing_error.connect(parser, *bool, check.failed, &valid, .{});
    apply(parser, &.{}, 12);
    try std.testing.expect(valid);
}
