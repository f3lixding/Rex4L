//! Read-only overview of a session. Draw directly from the subscribed VT grids:
//! a second RenderState would consume dirty flags belonging to the real panes.
const std = @import("std");
const cairo = @import("cairo");
const pango = @import("pango");
const pangocairo = @import("pangocairo");
const gobject = @import("gobject");
const vt = @import("ghostty-vt");
const Window = @import("../model/Window.zig");
const Hint = @import("WindowHint.zig");
const Block = @import("../model/Block.zig");
pub const Windows = struct {
    items: []const *Window,
    first: usize,
    total: usize,
};
const Options = @import("../config.zig").StatusLine;

const Rect = struct { x: f64, y: f64, w: f64, h: f64 };
fn num(n: anytype) f64 {
    return @floatFromInt(n);
}

pub const Grid = struct {
    columns: usize,
    width: f64,
    height: f64,
    count: usize,

    // Pick the arrangement with the largest usable terminal area per window.
    pub fn init(width: c_int, height: c_int, count: usize) Grid {
        var best: f64 = -1;
        var cols: usize = 1;
        for (0..count) |i| {
            const c = i + 1;
            const rows = std.math.divCeil(usize, count, c) catch unreachable;
            const w = num(width) / num(c);
            const h = num(height) / num(rows);
            // Reserve space for gutters and the title before comparing grids.
            const score = @min(w - @min(10, w / 6), 1.65 * (h - @min(34, h / 2)));
            if (score > best) {
                best = score;
                cols = c;
            }
        }
        const rows = std.math.divCeil(usize, count, cols) catch unreachable;
        return .{ .columns = cols, .width = num(width) / num(cols), .height = num(height) / num(@max(1, rows)), .count = count };
    }

    fn rect(self: Grid, i: usize) Rect {
        const row = i / self.columns;
        const remaining = @min(self.columns, self.count - row * self.columns);
        const x = num(i % self.columns) + num(self.columns - remaining) / 2;
        const gap = @min(5, self.width / 12, self.height / 12);
        return .{ .x = x * self.width + gap, .y = num(row) * self.height + gap, .w = self.width - gap * 2, .h = self.height - gap * 2 };
    }

    pub fn hit(self: Grid, x: f64, y: f64) ?usize {
        for (0..self.count) |i| {
            const r = self.rect(i);
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return i;
        }
        return null;
    }
};

pub const Canvas = struct {
    grid: Grid,
    items: []const *Window,
    width: f64,
    height: f64,
    front: ?usize = null,

    pub fn init(w: c_int, h: c_int, items: []const *Window) Canvas {
        var c = Canvas{ .grid = Grid.init(w, h, items.len), .items = items, .width = num(@max(1, w)), .height = num(@max(1, h)) };
        var latest: i64 = 0;
        for (items, 0..) |window, i| {
            if (window.canvas.raised > latest) {
                latest = window.canvas.raised;
                c.front = i;
            }
        }
        return c;
    }

    // Paint the last manipulated window on top. Hit testing walks the same
    // ordering backwards without reordering the model or its keyboard hints.
    fn index(self: Canvas, layer: usize) usize {
        const front = self.front orelse return layer;
        if (layer == self.items.len - 1) return front;
        return if (layer >= front) layer + 1 else layer;
    }

    pub fn rect(self: Canvas, i: usize) Rect {
        const base = self.grid.rect(i);
        const state = self.items[i].canvas;
        const w = @min(self.width, base.w * state.zoom);
        const h = @min(self.height, base.h * state.zoom);
        const x = if (state.center) |p| p[0] * self.width else base.x + base.w / 2;
        const y = if (state.center) |p| p[1] * self.height else base.y + base.h / 2;
        return .{ .x = std.math.clamp(x - w / 2, 0, self.width - w), .y = std.math.clamp(y - h / 2, 0, self.height - h), .w = w, .h = h };
    }

    pub fn hit(self: Canvas, x: f64, y: f64) ?usize {
        for (0..self.items.len) |n| {
            const i = self.index(self.items.len - 1 - n);
            const r = self.rect(i);
            if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) return i;
        }
        return null;
    }
};

test "canvas hit follows floating layer and stays inside viewport after zoom" {
    var a: Window = undefined;
    var b: Window = undefined;
    a.canvas = .{ .center = .{ 0.5, 0.5 }, .zoom = 4, .raised = 1 };
    b.canvas = .{ .center = .{ 0.5, 0.5 } };
    const canvas = Canvas.init(800, 500, &.{ &a, &b });
    try std.testing.expectEqual(0, canvas.hit(400, 250).?);
    try std.testing.expectEqual(800.0, canvas.rect(0).w);
    a.canvas = .{};
    b.canvas = .{};
    try std.testing.expectEqualDeep(canvas.grid.rect(0), canvas.rect(0));
}

pub fn draw(cr: *cairo.Context, width: c_int, height: c_int, windows: Windows, active: ?*Window, options: *const Options, prefix: []const u8) void {
    const canvas = Canvas.init(width, height, windows.items);
    const title = pangocairo.createLayout(cr);
    defer title.as(gobject.Object).unref();
    const font = pango.FontDescription.fromString("Sans Medium");
    defer font.free();
    font.setAbsoluteSize(12 * pango.SCALE);
    title.setFontDescription(font);
    title.setEllipsize(.end);
    title.setSingleParagraphMode(1);
    const badge = pangocairo.createLayout(cr);
    defer badge.as(gobject.Object).unref();
    const mono = pango.FontDescription.fromString("Monospace Bold");
    defer mono.free();
    mono.setAbsoluteSize(11 * pango.SCALE);
    badge.setFontDescription(mono);
    for (0..windows.items.len) |layer| {
        const i = canvas.index(layer);
        const window = windows.items[i];
        const r = canvas.rect(i);
        cr.save();
        defer cr.restore();
        cr.translate(r.x, r.y);
        cr.rectangle(0, 0, r.w, r.h);
        cr.clip();
        cr.setSourceRgb(0.055, 0.06, 0.07);
        cr.paint();
        var buf: Hint.Buffer = undefined;
        const hint = Hint.label(windows.first + i, windows.total, &buf);
        badge.setText(hint.ptr, -1);
        var tw: c_int = 0;
        var th: c_int = 0;
        badge.getPixelSize(&tw, &th);
        const bw = @max(16, num(tw) + 8);
        const header: f64 = if (r.h > 44 and r.w > bw + 32) 24 else 0;
        if (header > 0) {
            cr.setSourceRgb(0.16, 0.17, 0.19);
            cr.rectangle(0, 0, r.w, header);
            cr.fill();
            if (window == active) accent(cr, options) else cr.setSourceRgb(0.91, 0.91, 0.92);
            title.setWidth(@intFromFloat((r.w - bw - 22) * pango.SCALE));
            title.setText(window.window_label.ptr, -1);
            var h: c_int = 0;
            title.getPixelSize(null, &h);
            cr.moveTo(bw + 14, (header - num(h)) / 2);
            pangocairo.showLayout(cr, title);
        }
        const panes = window.visible();
        if (panes.len == 0) {
            message(cr, title, "No terminals", r.w, r.h, header);
        } else if (window.scrolling.enabled) {
            // Fit the entire scrolling strip without changing its real offset.
            var total: f64 = 0;
            for (window.scrolling.columns) |col| {
                if (col.index < panes.len) total += col.fraction;
            }
            var left: f64 = 0;
            for (window.scrolling.columns) |col| {
                if (col.index >= panes.len) continue;
                const w = r.w * col.fraction / total;
                drawPane(cr, .{ .x = left, .y = header, .w = w, .h = r.h - header }, panes[col.index], title);
                left += w;
            }
        } else for (panes) |block| {
            const x, const y, const w, const h = block.rect;
            drawPane(cr, .{ .x = x * r.w, .y = header + y * (r.h - header), .w = w * r.w, .h = h * (r.h - header) }, block, title);
        }
        // Keep shortcuts visible even on tiles too small for a title bar.
        cr.save();
        const scale = @min(1, r.w / (bw + 12), r.h / 24);
        cr.scale(scale, scale);
        if (std.mem.startsWith(u8, hint, prefix)) accent(cr, options) else cr.setSourceRgb(0.45, 0.46, 0.48);
        cr.rectangle(6, 4, bw, 16);
        cr.fill();
        cr.setSourceRgb(0.08, 0.08, 0.09);
        cr.moveTo(6 + (bw - num(tw)) / 2, 4 + (16 - num(th)) / 2);
        pangocairo.showLayout(cr, badge);
        cr.restore();
        if (window == active) {
            accent(cr, options);
            cr.setLineWidth(1.5);
            cr.rectangle(0.75, 0.75, r.w - 1.5, r.h - 1.5);
            cr.stroke();
        }
    }
}

fn accent(cr: *cairo.Context, options: *const Options) void {
    var channels: [3]f64 = undefined;
    for (&channels, 0..) |*channel, i| channel.* = num(std.fmt.parseInt(u8, options.accent[1 + i * 2 ..][0..2], 16) catch unreachable) / 255;
    cr.setSourceRgb(channels[0], channels[1], channels[2]);
}

fn rgb(cr: *cairo.Context, color: vt.color.RGB) void {
    cr.setSourceRgb(num(color.r) / 255, num(color.g) / 255, num(color.b) / 255);
}

fn message(cr: *cairo.Context, layout: *pango.Layout, text: [*:0]const u8, w: f64, h: f64, top: f64) void {
    if (w < 54 or h - top < 20) return;
    layout.setWidth(@intFromFloat((w - 10) * pango.SCALE));
    layout.setText(text, -1);
    var tw: c_int = 0;
    var th: c_int = 0;
    layout.getPixelSize(&tw, &th);
    cr.setSourceRgb(0.58, 0.59, 0.62);
    cr.moveTo((w - num(tw)) / 2, (h + top - num(th)) / 2);
    pangocairo.showLayout(cr, layout);
}

fn drawPane(cr: *cairo.Context, bounds: Rect, block: Block, title: *pango.Layout) void {
    if (bounds.w <= 2 or bounds.h <= 2) return;
    const r = Rect{ .x = bounds.x + 1, .y = bounds.y + 1, .w = bounds.w - 2, .h = bounds.h - 2 };
    cr.save();
    defer cr.restore();
    cr.translate(r.x, r.y);
    cr.rectangle(0, 0, r.w, r.h);
    cr.clip();
    cr.setSourceRgb(0.12, 0.13, 0.14);
    cr.paint();
    if (block.closed) return message(cr, title, "Closed", r.w, r.h, 0);
    const replica = block.replica orelse return message(cr, title, "Loading…", r.w, r.h, 0);
    const term = replica.emulator.terminal;
    const palette = &term.colors.palette.current;
    const foreground = term.colors.foreground.get() orelse palette[7];
    const background = term.colors.background.get() orelse palette[0];
    rgb(cr, background);
    cr.paint();
    if (term.cols == 0 or term.rows == 0) return;
    const pad = @min(5, r.w / 12, r.h / 12);
    const scale = @min((r.w - 2 * pad) / (10 * num(term.cols)), (r.h - 2 * pad) / (18 * num(term.rows)));
    // At the smallest LOD just show pane geometry, without scanning cells.
    if (scale < 0.045) return;
    cr.translate(pad, pad);
    cr.scale(scale, scale);
    cr.selectFontFace(if (@import("builtin").os.tag == .macos) "Menlo" else "monospace", .normal, .normal);
    cr.setFontSize(16);
    var rows = term.screens.active.pages.rowIterator(.right_down, .{ .viewport = .{} }, null);
    var y: f64 = 0;
    while (rows.next()) |pin| : (y += 18) {
        for (pin.cells(.all), 0..) |*cell, col| {
            const style = pin.style(cell);
            var fg = style.fg(.{ .default = foreground, .palette = palette });
            var bg = style.bg(cell, palette) orelse background;
            if (style.flags.inverse) std.mem.swap(vt.color.RGB, &fg, &bg);
            const x = num(col) * 10;
            if (!std.meta.eql(bg, background)) {
                rgb(cr, bg);
                cr.rectangle(x, y, 10, 18);
                cr.fill();
            }
            const cp = cell.codepoint();
            if (cp <= ' ' or style.flags.invisible) continue;
            rgb(cr, fg);
            if (scale < 0.15) {
                // At minimap scale, retain the shape and color of the text.
                cr.rectangle(x, y + 4, 9, 10);
                cr.fill();
            } else {
                var bytes: [5]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &bytes) catch continue;
                bytes[len] = 0;
                cr.moveTo(x, y + 14);
                cr.showText(bytes[0..len :0]);
            }
        }
    }
}

test "drawing a terminal thumbnail preserves viewport contents and dirty flags" {
    const alloc = std.testing.allocator;
    var replica = @import("../model/Replica.zig"){ .emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 40, .rows = 12 }) };
    defer replica.emulator.deinit();
    replica.emulator.feed("\x1b[32mhello\x1b[0m");
    const term = replica.emulator.terminal;
    const pin = term.screens.active.pages.pin(.{ .viewport = .{} }).?;
    const dirty = pin.isDirty();
    const surface = cairo.Surface.imageCreate(.argb32, 220, 130);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    const title = pangocairo.createLayout(cr);
    defer title.as(gobject.Object).unref();
    drawPane(cr, .{ .x = 0, .y = 0, .w = 220, .h = 130 }, .{ .id = "test", .replica = &replica }, title);
    try std.testing.expect(cr.status() == .success);
    try std.testing.expectEqual(dirty, pin.isDirty());
    try std.testing.expectEqual(@as(u21, 'h'), pin.cells(.all)[0].codepoint());
    try std.testing.expect(term.cols == 40 and term.rows == 12);
}

test "overview fits all windows and hit testing matches centered partial rows" {
    for ([_][2]c_int{ .{ 660, 350 }, .{ 210, 440 } }) |size| {
        for (1..65) |n| {
            const grid = Grid.init(size[0], size[1], n);
            for (0..n) |i| {
                const r = grid.rect(i);
                try std.testing.expect(r.w > 0 and r.h > 0 and r.x >= 0 and r.y >= 0);
                try std.testing.expect(r.x + r.w <= num(size[0]) and r.y + r.h <= num(size[1]));
                try std.testing.expectEqual(i, grid.hit(r.x + r.w / 2, r.y + r.h / 2).?);
            }
        }
    }
}
