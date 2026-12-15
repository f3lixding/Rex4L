//! Software cell renderer for macOS, where the Linux EGL backend is unavailable.
const std = @import("std");
const cairo = @import("cairo");
const gobject = @import("gobject");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const vt = @import("ghostty-vt");
const cursor = @import("ghostty-renderer").cursor;

// CoreText's generic fallback can select an unrelated font for private-use glyphs.
const symbol_families = "Symbols Nerd Font Mono,JetBrainsMono Nerd Font Mono,monospace";

pub const Host = struct {
    alloc: std.mem.Allocator,
    family: [:0]const u8,

    pub fn init(alloc: std.mem.Allocator, family: [:0]const u8) !Host {
        const primary = if (family.len == 0) "Menlo" else family;
        return .{
            .alloc = alloc,
            .family = try alloc.printSentinel("{s}," ++ symbol_families, .{primary}, 0),
        };
    }

    pub fn deinit(self: *Host) void {
        self.alloc.free(self.family);
    }
};

pub const Pane = struct {
    alloc: std.mem.Allocator,
    state: vt.RenderState = .empty,
    cell: [2]c_int,
    font_size: f64,
    family: [:0]const u8,
    baseline: f64,
    // GTK can retain old textures; only draw into this private backing store.
    backing: []u8 = &.{},
    layout: ?[4]u32 = null,
    previous_cursor: ?usize = null,
    row_ids: []vt.RenderState.Row.Id = &.{},
    rows_painted: usize = 0,

    pub fn init(host: *Host, scale: u16) !Pane {
        const surface = cairo.Surface.imageCreate(.argb32, 1, 1);
        defer surface.destroy();
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        const size = 14 * num(scale);
        if (cr.status() != .success) return error.CairoFontMetrics;
        const layout = pangocairo.createLayout(cr);
        defer layout.as(gobject.Object).unref();
        const desc = font(host.family, size);
        defer desc.free();
        layout.setFontDescription(desc);
        layout.setText("M", 1);
        var width: c_int = 0;
        var height: c_int = 0;
        layout.getPixelSize(&width, &height);
        return .{
            .alloc = host.alloc,
            .cell = .{ @max(1, width), @max(1, height) },
            .font_size = size,
            .family = host.family,
            .baseline = num(layout.getBaseline()) / pango.SCALE,
        };
    }

    pub fn deinit(self: *Pane) void {
        self.alloc.free(self.backing);
        self.alloc.free(self.row_ids);
        self.state.deinit(self.alloc);
    }

    pub fn frame(self: *Pane, terminal: *vt.Terminal, width: u32, height: u32, pad_x: u32, pad_y: u32, focused: bool) ![]u8 {
        errdefer self.layout = null;
        try self.state.update(self.alloc, terminal);
        const stride = try std.math.mul(c_int, @intCast(width), 4);
        const len = try std.math.mul(usize, @intCast(stride), height);
        const layout = [4]u32{ width, height, pad_x, pad_y };
        const rows = self.state.row_data.len;
        const full = self.layout == null or !std.meta.eql(self.layout.?, layout) or self.state.dirty == .full or self.row_ids.len != rows;
        if (len != self.backing.len) self.backing = try self.alloc.realloc(self.backing, len);
        if (rows != self.row_ids.len) self.row_ids = try self.alloc.realloc(self.row_ids, rows);
        const surface = cairo.Surface.imageCreateForData(self.backing.ptr, .argb32, @intCast(width), @intCast(height), stride);
        defer surface.destroy();
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        if (cr.status() != .success) return error.CairoFrame;
        const text_layout = pangocairo.createLayout(cr);
        defer text_layout.as(gobject.Object).unref();
        text_layout.setSingleParagraphMode(1);
        const desc = font(self.family, self.font_size);
        defer desc.free();
        var current_font: ?[2]bool = null;
        const colors = self.state.colors;
        if (full) {
            rgb(cr, colors.background);
            cr.paint();
        }
        const cw = num(self.cell[0]);
        const ch = num(self.cell[1]);
        const cursor_style = cursor.style(&self.state, .{ .focused = focused, .blink_visible = true });
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.alloc);

        const cursor_y: ?usize = if (self.state.cursor.viewport) |v| v.y else null;
        self.rows_painted = 0;
        for (self.state.row_data.items(.cells), 0..) |row, y| {
            const top = num(pad_y) + num(y) * ch;
            if (top >= num(height)) break;
            const data = self.state.row_data.get(y);
            const id = data.id();
            if (!full and !data.dirty and self.previous_cursor != y and cursor_y != y and self.row_ids[y].eql(id)) continue;
            self.row_ids[y] = id;
            self.rows_painted += 1;
            cr.save();
            defer cr.restore();
            cr.rectangle(0, top, num(width), ch);
            cr.clip();
            if (!full) {
                rgb(cr, colors.background);
                cr.paint();
            }
            // Draw backgrounds before text so double-width glyphs can span two cells.
            for ([_]bool{ false, true }) |draw_text| {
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
                        if (std.meta.eql(bg, colors.background)) continue;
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
                        const face = [2]bool{ style.flags.italic, style.flags.bold };
                        if (current_font == null or !std.meta.eql(current_font.?, face)) {
                            desc.setStyle(if (face[0]) .italic else .normal);
                            desc.setWeight(if (face[1]) .bold else .normal);
                            text_layout.setFontDescription(desc);
                            current_font = face;
                        }
                        rgb(cr, fg);
                        text_layout.setText(text.items[0 .. text.items.len - 1 :0], @intCast(text.items.len - 1));
                        // Shape each grapheme with fallback without changing the VT grid advance.
                        const layout_y = self.baseline - num(text_layout.getBaseline()) / pango.SCALE;
                        if (isPrivateUse(cp)) {
                            drawIcon(cr, text_layout, left, top, if (cell.raw.wide == .wide) 2 * cw else cw, ch, layout_y);
                        } else {
                            cr.moveTo(left, top + layout_y);
                            pangocairo.showLayout(cr, text_layout);
                        }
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
        self.layout = layout;
        self.previous_cursor = cursor_y;
        self.state.dirty = .false;
        @memset(self.state.row_data.items(.dirty), false);
        // Cairo ARGB32 is already premultiplied BGRA on macOS.
        return self.alloc.dupe(u8, self.backing);
    }
};

test "native pane renders VT foreground and background into opaque BGRA" {
    const alloc = std.testing.allocator;
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 8, .rows = 2 });
    defer emulator.deinit();
    emulator.stream.nextSlice("\x1b[48;2;255;0;0mX");
    var host = try Host.init(alloc, "");
    defer host.deinit();
    var pane = try Pane.init(&host, 1);
    defer pane.deinit();
    const pixels = try pane.frame(emulator.terminal, 128, 64, 0, 0, false);
    defer alloc.free(pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, pixels[0..4]);
}

test "incremental frames match full redraws for typing, cursor movement, scrolling and resize" {
    const alloc = std.testing.allocator;
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 12, .rows = 5 });
    defer emulator.deinit();
    var host = try Host.init(alloc, "Menlo");
    defer host.deinit();
    var pane = try Pane.init(&host, 1);
    defer pane.deinit();
    for ([_][]const u8{
        "first\r\nsecond\r\nthird",
        "!",
        "\x1b[1;1H",
        "\x1b[44;1;3mZ e\u{301} 界 \u{e0b0}\u{e606}\u{f030b}\x1b[0m",
        "\x1b[5;1Hlast\r\nnext",
        "\x1b[2;4r\x1b[4;1H\n",
        "\x1b[?25l",
        "\x1b[?25h",
        "",
    }, 0..) |input, i| {
        emulator.stream.nextSlice(input);
        const width: u32 = if (i == 8) 240 else 200;
        const got = try pane.frame(emulator.terminal, width, 160, 4, 3, i != 7);
        defer alloc.free(got);
        if (i == 1) try std.testing.expectEqual(@as(usize, 1), pane.rows_painted);
        if (i == 2) try std.testing.expectEqual(@as(usize, 2), pane.rows_painted);
        var reference = try Pane.init(&host, 1);
        defer reference.deinit();
        const expected = try reference.frame(emulator.terminal, width, 160, 4, 3, i != 7);
        defer alloc.free(expected);
        try std.testing.expectEqualSlices(u8, expected, got);
    }
}

fn isPrivateUse(cp: u21) bool {
    return switch (cp) {
        0xe000...0xf8ff, 0xf0000...0xffffd, 0x100000...0x10fffd => true,
        else => false,
    };
}

fn drawIcon(cr: *cairo.Context, layout: *pango.Layout, left: f64, top: f64, cw: f64, ch: f64, layout_y: f64) void {
    var ink: pango.Rectangle = undefined;
    layout.getExtents(&ink, null);
    const w = num(ink.f_width) / pango.SCALE;
    const h = num(ink.f_height) / pango.SCALE;
    if (w <= 0 or h <= 0) return;
    const fit = @min(1, cw / w, ch / h);
    const ink_x = num(ink.f_x) / pango.SCALE;
    const ink_y = num(ink.f_y) / pango.SCALE;
    const x = std.math.clamp(ink_x, 0, @max(0, cw - w * fit));
    const y = std.math.clamp(layout_y + ink_y, 0, @max(0, ch - h * fit));
    cr.save();
    defer cr.restore();
    cr.translate(left + x, top + y);
    cr.scale(fit, fit);
    cr.moveTo(-ink_x, -ink_y);
    pangocairo.showLayout(cr, layout);
}

fn num(x: anytype) f64 {
    return @floatFromInt(x);
}

fn font(family: [:0]const u8, size: f64) *pango.FontDescription {
    const desc = pango.FontDescription.new();
    desc.setFamily(family);
    desc.setAbsoluteSize(size * pango.SCALE);
    return desc;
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
