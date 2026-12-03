//! Temporary scrollable drawing of the server's session hierarchy.
const std = @import("std");
const cairo = @import("cairo");
const gtk = @import("gtk");
const Self = @This();

alloc: std.mem.Allocator,
text: [:0]u8,

const line_height = 18;
const padding = 12;

pub fn new(alloc: std.mem.Allocator, text: []const u8) !*gtk.Widget {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    self.* = .{ .alloc = alloc, .text = try alloc.dupeSentinel(u8, text, 0) };

    var lines = std.mem.splitScalar(u8, self.text, '\n');
    var count: usize = 0;
    var longest: usize = 0;
    while (lines.next()) |line| {
        count += 1;
        longest = @max(longest, line.len);
        // Give each line its own NUL terminator for cairo_show_text.
        self.text[@intFromPtr(line.ptr) - @intFromPtr(self.text.ptr) + line.len] = 0;
    }

    const area = gtk.DrawingArea.new();
    area.setContentWidth(@intCast(@min(longest *| 9 +| 2 * padding, std.math.maxInt(c_int))));
    area.setContentHeight(@intCast(@min(count *| line_height +| 2 * padding, std.math.maxInt(c_int))));
    area.setDrawFunc(draw, self, destroy);

    const scrolled = gtk.ScrolledWindow.new();
    scrolled.as(gtk.Widget).setVexpand(1);
    scrolled.setChild(area.as(gtk.Widget));
    return scrolled.as(gtk.Widget);
}

fn draw(_: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data orelse return));
    cr.setSourceRgb(0.08, 0.08, 0.08);
    cr.paint();
    cr.setSourceRgb(0.90, 0.90, 0.90);
    cr.selectFontFace("monospace", .normal, .normal);
    cr.setFontSize(14);

    var lines = std.mem.splitScalar(u8, self.text, 0);
    var y: f64 = padding + 14;
    while (lines.next()) |line| {
        cr.moveTo(padding, y);
        const offset = @intFromPtr(line.ptr) - @intFromPtr(self.text.ptr);
        cr.showText(self.text[offset..][0..line.len :0].ptr);
        y += line_height;
    }
}

fn destroy(data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data orelse return));
    const alloc = self.alloc;
    alloc.free(self.text);
    alloc.destroy(self);
}
