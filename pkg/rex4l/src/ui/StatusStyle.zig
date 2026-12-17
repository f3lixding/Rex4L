//! Scope built-in rules to the status strip and its attached window list.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const Options = @import("../config.zig").StatusLine;
const Self = @This();

display: *gdk.Display,
base: *gtk.CssProvider,
overrides: ?*gtk.CssProvider = null,

pub fn init(display: *gdk.Display, options: *const Options) Self {
    const base = gtk.CssProvider.new();
    var buf: [4096]u8 = undefined;
    const css = stylesheet(&buf, options);
    base.loadFromData(css.ptr, @intCast(css.len));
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

test "GTK accepts status line and attached list rules" {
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
    var buf: [4096]u8 = undefined;
    const css = stylesheet(&buf, &.{});
    parser.loadFromData(css.ptr, @intCast(css.len));
    try std.testing.expect(valid);
}

fn stylesheet(buf: []u8, options: *const Options) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf,
        \\.rex-status-line, .rex-status-list, .rex-status-list list {{
        \\  background: {[0]s}; color: {[1]s}; font-family: monospace; font-size: {[3]d}px;
        \\}}
        \\.rex-status-line button, .rex-status-list row {{
        \\  background: transparent; color: inherit; font: inherit;
        \\  padding: 0; margin: 0; border: none; border-radius: 0;
        \\  min-width: 0; min-height: 0; box-shadow: none; text-shadow: none;
        \\}}
        \\.rex-status-line .identity, .rex-status-line .session,
        \\.rex-status-line .window, .rex-status-line .overflow {{ padding: 0 9px; }}
        \\.rex-status-line .session, .rex-status-line .window {{ background: {[2]s}; }}
        \\.rex-status-line .identity, .rex-status-line .window.active,
        \\.rex-status-list row:selected {{ background: {[1]s}; color: {[0]s}; font-weight: bold; }}
        \\.rex-status-line button:hover .window:not(.active), .rex-status-list row:hover:not(:selected) {{
        \\  background: {[2]s}; color: {[1]s}; text-decoration: underline;
        \\}}
        \\.rex-status-list .window {{ padding: 5px 9px; }}
        \\.rex-status-list .window.active {{ font-weight: bold; }}
    , .{ &options.background, &options.accent, &options.segment, options.font_size }, 0) catch unreachable;
}
