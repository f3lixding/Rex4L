//! Software cell renderer for macOS, where the Linux EGL backend is unavailable.
const std = @import("std");
const cairo = @import("cairo");
const vt = @import("ghostty-vt");
const cursor = @import("ghostty-renderer").cursor;

pub const Host = struct {
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator) !Host {
        return .{ .alloc = alloc };
    }
};

pub const Pane = struct {
    alloc: std.mem.Allocator,
    state: vt.RenderState = .empty,
    cell: [2]c_int,
    font_size: f64,
    baseline: f64,

    pub fn init(host: *Host, scale: u16) !Pane {
        const surface = cairo.Surface.imageCreate(.argb32, 1, 1);
        defer surface.destroy();
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        const size = 14 * num(scale);
        font(cr, size, false, false);
        var ext: cairo.FontExtents = undefined;
        cr.fontExtents(&ext);
        if (cr.status() != .success) return error.CairoFontMetrics;
        return .{
            .alloc = host.alloc,
            .cell = .{ @max(1, @as(c_int, @intFromFloat(@ceil(ext.max_x_advance)))), @max(1, @as(c_int, @intFromFloat(@ceil(ext.height)))) },
            .font_size = size,
            .baseline = @ceil(ext.ascent),
        };
    }

    pub fn deinit(self: *Pane) void {
        self.state.deinit(self.alloc);
    }

    pub fn frame(self: *Pane, terminal: *vt.Terminal, width: u32, height: u32, pad_x: u32, pad_y: u32, focused: bool) ![]u8 {
        try self.state.update(self.alloc, terminal);
        const stride = try std.math.mul(c_int, @intCast(width), 4);
        const pixels = try self.alloc.alloc(u8, try std.math.mul(usize, @intCast(stride), height));
        errdefer self.alloc.free(pixels);
        const surface = cairo.Surface.imageCreateForData(pixels.ptr, .argb32, @intCast(width), @intCast(height), stride);
        defer surface.destroy();
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        const colors = self.state.colors;
        rgb(cr, colors.background);
        cr.paint();
        const cw = num(self.cell[0]);
        const ch = num(self.cell[1]);
        const cursor_style = cursor.style(&self.state, .{ .focused = focused, .blink_visible = true });
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.alloc);

        // Draw backgrounds before text so double-width glyphs can span two cells.
        for ([_]bool{ false, true }) |draw_text| {
            for (self.state.row_data.items(.cells), 0..) |row, y| {
                const top = num(pad_y) + num(y) * ch;
                if (top >= num(height)) break;
                for (0..row.len) |x| {
                    const left = num(pad_x) + num(x) * cw;
                    if (left >= num(width)) break;
                    const cell = row.get(x);
                    const style: vt.Style = if (cell.raw.hasStyling()) cell.style else .{};
                    const shape = if (self.state.cursor.viewport) |v| (if (v.x == x and v.y == y) cursor_style else null) else null;
                    const cc = colors.cursor orelse colors.foreground;
                    var fg = style.fg(.{ .default = colors.foreground, .palette = &colors.palette });
                    var bg = style.bg(&cell.raw, &colors.palette) orelse colors.background;
                    if (style.flags.inverse) std.mem.swap(vt.color.RGB, &fg, &bg);
                    if (shape == .block) {
                        bg = cc;
                        fg = colors.background;
                    }
                    if (!draw_text) {
                        rgb(cr, bg);
                        rect(cr, left, top, cw, ch);
                        continue;
                    }
                    const cp = cell.raw.codepoint();
                    if (cp != 0 and cp != ' ' and !style.flags.invisible) {
                        text.clearRetainingCapacity();
                        try appendCodepoint(&text, self.alloc, cp);
                        if (cell.raw.content_tag == .codepoint_grapheme) for (cell.grapheme) |extra| try appendCodepoint(&text, self.alloc, extra);
                        try text.append(self.alloc, 0);
                        font(cr, self.font_size, style.flags.italic, style.flags.bold);
                        rgb(cr, fg);
                        cr.moveTo(left, top + self.baseline);
                        cr.showText(text.items[0 .. text.items.len - 1 :0]);
                    }
                    if (shape) |s| {
                        rgb(cr, cc);
                        switch (s) {
                            .block => {},
                            .bar => rect(cr, left, top, 2, ch),
                            .underline => rect(cr, left, top + ch - 2, cw, 2),
                            .block_hollow => {
                                cr.rectangle(left + 0.5, top + 0.5, cw - 1, ch - 1);
                                cr.setLineWidth(1);
                                cr.stroke();
                            },
                            else => {},
                        }
                    }
                }
            }
        }
        if (cr.status() != .success) return error.CairoFrame;
        surface.flush();
        // Cairo native-endian ARGB32 is BGRA on the supported macOS CPUs.
        var i: usize = 0;
        while (i < pixels.len) : (i += 4) std.mem.swap(u8, &pixels[i], &pixels[i + 2]);
        return pixels;
    }
};

test "native pane renders VT foreground and background into opaque RGBA" {
    const alloc = std.testing.allocator;
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 8, .rows = 2 });
    defer emulator.deinit();
    emulator.stream.nextSlice("\x1b[48;2;255;0;0mX");
    var host = try Host.init(alloc);
    var pane = try Pane.init(&host, 1);
    defer pane.deinit();
    const pixels = try pane.frame(emulator.terminal, 128, 64, 0, 0, false);
    defer alloc.free(pixels);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[0..4]);
}

fn num(x: anytype) f64 {
    return @floatFromInt(x);
}

fn font(cr: *cairo.Context, size: f64, italic: bool, bold: bool) void {
    cr.selectFontFace("Menlo", if (italic) .italic else .normal, if (bold) .bold else .normal);
    cr.setFontSize(size);
}

fn rgb(cr: *cairo.Context, color: vt.color.RGB) void {
    cr.setSourceRgb(num(color.r) / 255, num(color.g) / 255, num(color.b) / 255);
}

fn rect(cr: *cairo.Context, x: f64, y: f64, width: f64, height: f64) void {
    cr.rectangle(x, y, width, height);
    cr.fill();
}

fn appendCodepoint(text: *std.ArrayList(u8), alloc: std.mem.Allocator, cp: u21) !void {
    var bytes: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &bytes) catch return;
    try text.appendSlice(alloc, bytes[0..len]);
}
