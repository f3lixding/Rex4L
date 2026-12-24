//! One viewport-sized background for the splash and all cached terminal areas.
//! Only the base participates in sizing. Neither the wallpaper's intrinsic
//! dimensions nor the bounds of a transformed strip can change its allocation.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const Appearance = @import("../config.zig").Appearance;
const Self = @This();

root: *gtk.Overlay,
base: *gtk.Widget,

pub fn new(appearance: *const Appearance) Self {
    const picture = if (appearance.image_len == 0) null else gtk.Picture.newForFilename(appearance.image_path[0..appearance.image_len :0].ptr);
    return init(appearance, picture);
}

pub fn init(appearance: *const Appearance, picture: ?*gtk.Picture) Self {
    const root = gtk.Overlay.new();
    root.as(gtk.Widget).setHexpand(1);
    root.as(gtk.Widget).setVexpand(1);
    const base = gtk.DrawingArea.new();
    base.setDrawFunc(draw, @constCast(appearance), null);
    base.as(gtk.Widget).setCanTarget(0);
    root.setChild(base.as(gtk.Widget));
    if (picture) |image| {
        image.setContentFit(.cover);
        image.setCanShrink(1);
        const widget = image.as(gtk.Widget);
        widget.setOpacity(appearance.image_opacity);
        widget.setCanTarget(0);
        root.addOverlay(widget);
        root.setClipOverlay(widget, 1);
    }
    return .{ .root = root, .base = base.as(gtk.Widget) };
}

pub fn addContent(self: Self, content: *gtk.Widget) *gtk.Widget {
    self.root.addOverlay(content);
    self.root.setClipOverlay(content, 1);
    return self.root.as(gtk.Widget);
}

fn draw(_: *gtk.DrawingArea, cr: *@import("cairo").Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const appearance: *const Appearance = @ptrCast(@alignCast(data.?));
    const color = rgba(appearance.scroll_background);
    cr.setSourceRgb(color.f_red, color.f_green, color.f_blue);
    cr.paint();
}

pub fn rgba(color: [7]u8) gdk.RGBA {
    var rgb: [3]f32 = undefined;
    for (&rgb, 0..) |*channel, i| {
        const byte = std.fmt.parseInt(u8, color[1 + 2 * i ..][0..2], 16) catch unreachable;
        channel.* = @as(f32, @floatFromInt(byte)) / 255;
    }
    return .{ .f_red = rgb[0], .f_green = rgb[1], .f_blue = rgb[2], .f_alpha = 1 };
}
