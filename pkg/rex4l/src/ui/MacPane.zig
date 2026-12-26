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

const FontConfig = @import("ghostty-renderer").FontConfig;
const Face = struct {
    family: [:0]const u8,
    style: ?[:0]const u8,
    variations: ?[:0]const u8,
};

const Mapping = struct {
    first: u21,
    last: u21,
    family: [:0]const u8,

    fn codepoint(raw: []const u8) ?u21 {
        if (!std.mem.startsWith(u8, raw, "U+")) return null;
        return std.fmt.parseInt(u21, raw[2..], 16) catch null;
    }
};

pub const Host = struct {
    arena: std.heap.ArenaAllocator,
    settings: FontConfig,
    faces: [4]Face,
    features: ?[:0]const u8,
    mappings: []const Mapping,
    thicken: f64,

    pub fn init(alloc: std.mem.Allocator, settings: *const FontConfig) !Host {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const primary = try settings.joined(a, "font-family") orelse "Menlo";
        var faces: [4]Face = undefined;
        inline for (.{ "", "-bold", "-italic", "-bold-italic" }, 0..) |suffix, i| {
            const names = if (i == 0) primary else try settings.joined(a, "font-family" ++ suffix) orelse primary;
            faces[i] = .{
                .family = try a.printSentinel("{s}," ++ symbol_families, .{names}, 0),
                .style = try settings.joined(a, "font-style" ++ suffix),
                .variations = try settings.joined(a, "font-variation" ++ suffix),
            };
        }
        const features = try settings.joined(a, "font-feature");
        var mappings: std.ArrayList(Mapping) = .empty;
        var entries = settings.entries();
        const prefix = "font-codepoint-map=";
        while (entries.next()) |entry| {
            if (!std.mem.startsWith(u8, entry, prefix)) continue;
            const map = entry[prefix.len..];
            const sep = std.mem.indexOfScalar(u8, map, '=') orelse continue;
            const name = try a.dupeSentinel(u8, map[sep + 1 ..], 0);
            var ranges = std.mem.splitScalar(u8, map[0..sep], ',');
            while (ranges.next()) |range| {
                var ends = std.mem.splitScalar(u8, range, '-');
                const first = Mapping.codepoint(ends.first()) orelse continue;
                const last = if (ends.next()) |end| Mapping.codepoint(end) orelse continue else first;
                try mappings.append(a, .{ .first = first, .last = last, .family = name });
            }
        }
        const thicken = std.mem.eql(u8, settings.get("font-thicken") orelse "false", "true");
        const strength = std.fmt.parseInt(u8, settings.get("font-thicken-strength") orelse "255", 10) catch 255;
        return .{
            .arena = arena,
            .settings = settings.*,
            .faces = faces,
            .features = features,
            .mappings = mappings.items,
            .thicken = if (thicken) (num(strength) + 1) / 256 else 0,
        };
    }

    fn font(self: *const Host, index: usize, size: f64) *pango.FontDescription {
        const face = self.faces[index];
        if (face.style) |style| {
            if (index != 0 and std.mem.eql(u8, style, "false")) return self.font(0, size);
        }
        const desc = if (face.style) |style| pango.FontDescription.fromString(style) else pango.FontDescription.new();
        if (face.style == null) {
            desc.setStyle(if (index & 2 != 0) .italic else .normal);
            desc.setWeight(if (index & 1 != 0) .bold else .normal);
        }
        if (face.variations) |v| desc.setVariations(v);
        desc.setFamily(face.family);
        desc.setAbsoluteSize(size * pango.SCALE);
        return desc;
    }

    fn configure(self: *const Host, layout: *pango.Layout) void {
        const features = self.features orelse return;
        const attrs = pango.AttrList.new();
        defer attrs.unref();
        attrs.insert(pango.AttrFontFeatures.new(features));
        layout.setAttributes(attrs);
    }

    pub fn deinit(self: *Host) void {
        self.arena.deinit();
    }
};

pub const Pane = struct {
    alloc: std.mem.Allocator,
    state: vt.RenderState = .empty,
    cell: [2]c_int,
    font_size: f64,
    host: *Host,
    baseline: f64,
    background_opacity: f64,
    // GTK can retain old textures; only draw into this private backing store.
    backing: []u8 = &.{},
    layout: ?[4]u32 = null,
    previous_cursor: ?usize = null,
    copy_cursor: ?vt.RenderState.Cursor.Viewport = null,
    selection_colors: ?[2]vt.color.RGB = null,
    row_ids: []vt.RenderState.Row.Id = &.{},
    rows_painted: usize = 0,

    pub fn setCopyMode(self: *Pane, pos: ?vt.RenderState.Cursor.Viewport, colors: ?[2]vt.color.RGB) void {
        self.selection_colors = colors;
        if ((self.copy_cursor == null) != (pos == null)) self.layout = null;
        self.copy_cursor = pos;
    }

    pub fn init(host: *Host, scale: u16, points: f32) !Pane {
        return initWithOpacity(host, scale, points, 1);
    }

    pub fn initWithOpacity(host: *Host, scale: u16, points: f32, background_opacity: f64) !Pane {
        const surface = cairo.Surface.imageCreate(.argb32, 1, 1);
        defer surface.destroy();
        const cr = cairo.Context.create(surface);
        defer cr.destroy();
        const size = @as(f64, points) * (96.0 / 72.0) * num(scale);
        if (cr.status() != .success) return error.CairoFontMetrics;
        const layout = pangocairo.createLayout(cr);
        defer layout.as(gobject.Object).unref();
        host.configure(layout);
        const desc = host.font(0, size);
        defer desc.free();
        layout.setFontDescription(desc);
        layout.setText("M", 1);
        var width: c_int = 0;
        var height: c_int = 0;
        layout.getPixelSize(&width, &height);
        const cell_height = @max(1, host.settings.adjust("cell-height", height));
        const baseline = @divTrunc(layout.getBaseline(), pango.SCALE);
        const offset = host.settings.adjust("font-baseline", height - baseline) - (height - baseline);
        return .{
            .alloc = host.arena.child_allocator,
            .cell = .{ @max(1, host.settings.adjust("cell-width", width)), cell_height },
            .font_size = size,
            .background_opacity = background_opacity,
            .host = host,
            .baseline = num(layout.getBaseline()) / pango.SCALE + num(cell_height - height) / 2 - num(offset),
        };
    }

    pub fn deinit(self: *Pane) void {
        self.alloc.free(self.backing);
        self.alloc.free(self.row_ids);
        self.state.deinit(self.alloc);
    }

    fn clearBackground(self: *const Pane, cr: *cairo.Context) void {
        // Replace the clipped backing pixels, including alpha. Blending here
        // would accumulate opacity and leave old glyphs behind on dirty rows.
        const bg = self.state.colors.background;
        cr.setOperator(.source);
        cr.setSourceRgba(num(bg.r) / 255, num(bg.g) / 255, num(bg.b) / 255, self.background_opacity);
        cr.paint();
        cr.setOperator(.over);
    }

    pub fn frame(self: *Pane, terminal: *vt.Terminal, width: u32, height: u32, pad_x: u32, pad_y: u32, focused: bool) ![]u8 {
        errdefer self.layout = null;
        try self.state.update(self.alloc, terminal);
        if (self.copy_cursor) |pos| self.state.cursor.viewport = pos;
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
        self.host.configure(text_layout);
        var current_font: ?usize = null;
        var fonts: [4]?*pango.FontDescription = @splat(null);
        defer for (fonts) |desc| if (desc) |d| d.free();
        const colors = self.state.colors;
        if (full) self.clearBackground(cr);
        const cw = num(self.cell[0]);
        const ch = num(self.cell[1]);
        const settings = &self.host.settings;
        const cursor_width = num(@max(1, settings.adjust("cursor-thickness", 2)));
        const cursor_height = num(@max(1, settings.adjust("cursor-height", self.cell[1])));
        const icon_height = num(@max(1, settings.adjust("icon-height", self.cell[1])));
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
            if (!full) self.clearBackground(cr);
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
                    const explicit = style.bg(&cell.raw, &colors.palette);
                    var bg = explicit orelse colors.background;
                    if (style.flags.inverse) std.mem.swap(vt.color.RGB, &fg, &bg);
                    const selected = if (data.selection) |range| x >= range[0] and x <= range[1] else false;
                    if (selected) {
                        bg = if (self.selection_colors) |c| c[0] else colors.foreground;
                        fg = if (self.selection_colors) |c| c[1] else colors.background;
                    }
                    if (shape == .block) {
                        bg = cc;
                        fg = colors.background;
                    }
                    if (!draw_text) {
                        // An explicit cell can have the same RGB as the default.
                        if (explicit == null and !style.flags.inverse and !selected and shape != .block) continue;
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
                        const face = @as(usize, @intFromBool(style.flags.italic)) * 2 + @intFromBool(style.flags.bold);
                        if (fonts[face] == null) fonts[face] = self.host.font(face, self.font_size);
                        for (self.host.mappings) |map| {
                            if (cp < map.first or cp > map.last) continue;
                            const mapped = fonts[face].?.copy() orelse return error.OutOfMemory;
                            defer mapped.free();
                            mapped.setFamily(map.family);
                            text_layout.setFontDescription(mapped);
                            current_font = null;
                            break;
                        } else if (current_font != face) {
                            text_layout.setFontDescription(fonts[face]);
                            current_font = face;
                        }
                        rgb(cr, fg);
                        text_layout.setText(text.items[0 .. text.items.len - 1 :0], @intCast(text.items.len - 1));
                        // Shape each grapheme with fallback without changing the VT grid advance.
                        const layout_y = self.baseline - num(text_layout.getBaseline()) / pango.SCALE;
                        if (isPrivateUse(cp)) {
                            drawIcon(cr, text_layout, left, top, if (cell.raw.wide == .wide) 2 * cw else cw, icon_height, layout_y);
                        } else {
                            cr.moveTo(left, top + layout_y);
                            pangocairo.showLayout(cr, text_layout);
                            if (self.host.thicken > 0) {
                                cr.moveTo(left, top + layout_y);
                                pangocairo.layoutPath(cr, text_layout);
                                cr.setLineWidth(self.host.thicken * self.font_size / 28);
                                cr.stroke();
                            }
                        }
                    }
                    if (!style.flags.invisible) {
                        inline for (.{ "underline", "strikethrough", "overline" }, .{ style.flags.underline != .none, style.flags.strikethrough, style.flags.overline }, .{ self.cell[1] - 2, @divTrunc(self.cell[1], 2), 0 }) |name, enabled, pos| {
                            if (enabled) {
                                rgb(cr, fg);
                                rect(cr, left, top + num(settings.adjust(name ++ "-position", pos)), cw, num(@max(1, settings.adjust(name ++ "-thickness", 1))));
                            }
                        }
                    }
                    if (shape) |s| {
                        rgb(cr, cc);
                        switch (s) {
                            .block => {},
                            .bar => rect(cr, left, top + (ch - cursor_height) / 2, cursor_width, cursor_height),
                            .underline => rect(cr, left, top + ch - cursor_width, cw, cursor_width),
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

test "configured font metrics drive the actual cell grid" {
    const alloc = std.testing.allocator;
    const settings = try FontConfig.parse("font-family=Menlo\x00adjust-cell-width=2\x00adjust-cell-height=3\x00font-feature=ss01=1\x00font-codepoint-map=U+E000-U+E001=Menlo");
    var host = try Host.init(alloc, &settings);
    defer host.deinit();
    try std.testing.expectEqual(0xe001, host.mappings[0].last);
    var base = try Host.init(alloc, &.{});
    defer base.deinit();
    var small = try Pane.init(&base, 1, 10.5);
    defer small.deinit();
    var adjusted = try Pane.init(&host, 1, 10.5);
    defer adjusted.deinit();
    try std.testing.expectEqual(small.cell[0] + 2, adjusted.cell[0]);
    try std.testing.expectEqual(small.cell[1] + 3, adjusted.cell[1]);
    var large = try Pane.init(&host, 1, 20);
    defer large.deinit();
    try std.testing.expect(large.cell[0] > adjusted.cell[0] and large.cell[1] > adjusted.cell[1]);
}

test "native pane renders VT foreground and background into opaque BGRA" {
    const alloc = std.testing.allocator;
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 8, .rows = 2 });
    defer emulator.deinit();
    emulator.stream.nextSlice("\x1b[48;2;255;0;0mX");
    var host = try Host.init(alloc, &.{});
    defer host.deinit();
    var pane = try Pane.init(&host, 1, 10.5);
    defer pane.deinit();
    const pixels = try pane.frame(emulator.terminal, 128, 64, 0, 0, false);
    defer alloc.free(pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, pixels[0..4]);
}

test "only the implicit background is translucent, including after erasing a row" {
    const alloc = std.testing.allocator;
    var host = try Host.init(alloc, &try FontConfig.parse("font-family=Menlo"));
    defer host.deinit();
    for ([_]f64{ 0, 0.5, 1 }, [_]u8{ 0, 128, 255 }) |opacity, alpha| {
        var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 8, .rows = 3 });
        defer emulator.deinit();
        emulator.feed("\x1b]11;#202020\x07\x1b[48;2;32;32;32m \x1b[0;7m \x1b[0mX\x1b[2 q");
        var pane = try Pane.initWithOpacity(&host, 1, 14, opacity);
        defer pane.deinit();
        const pixels = try pane.frame(emulator.terminal, 256, 128, 0, 0, true);
        defer alloc.free(pixels);
        const cw: usize = @intCast(pane.cell[0]);
        for ([_]usize{ 0, 1, 3 }) |x| try std.testing.expectEqual(255, pixels[x * cw * 4 + 3]);
        try std.testing.expectEqual(alpha, pixels[5 * cw * 4 + 3]);
        try std.testing.expectEqual(alpha, pixels[pixels.len - 1]);
        var ink: u8 = 0;
        for (0..@intCast(pane.cell[1])) |y| {
            for (2 * cw..3 * cw) |x| ink = @max(ink, pixels[(y * 256 + x) * 4 + 3]);
        }
        try std.testing.expectEqual(255, ink);
        emulator.feed("\x1b[?25l\r\x1b[2K");
        const cleared = try pane.frame(emulator.terminal, 256, 128, 0, 0, true);
        defer alloc.free(cleared);
        try std.testing.expectEqual(1, pane.rows_painted);
        for (0..256 * 128) |i| try std.testing.expectEqual(alpha, cleared[4 * i + 3]);
    }
}

test "copy viewport preserves styled pixels and block cursor, independent of live output" {
    const alloc = std.testing.allocator;
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 16, .rows = 3 });
    defer emulator.deinit();
    emulator.feed("history\r\n\x1b[1;3;38;2;0;221;128;44mstyled 界\x1b[0m\r\nsecond\r\nlast");
    var host = try Host.init(alloc, &try FontConfig.parse("font-family=Menlo\x00adjust-cell-width=-15%"));
    defer host.deinit();
    var pane = try Pane.initWithOpacity(&host, 2, 10.5, 0.5);
    defer pane.deinit();
    const before = try pane.frame(emulator.terminal, 400, 160, 8, 4, true);
    defer alloc.free(before);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var copy = try @import("CopyViewport.zig").init(arena.allocator(), &emulator, "#ffb86c".*);
    defer copy.deinit();
    emulator.feed("\r\nnew output");
    pane.setCopyMode(copy.cursor(), copy.selection_colors);
    const frozen = try pane.frame(copy.frozen.terminal, 400, 160, 8, 4, true);
    defer alloc.free(frozen);
    try std.testing.expectEqualSlices(u8, before, frozen);
    copy.grid.pos = .{ .x = 0, .y = 0 };
    copy.grid.toggle(.block);
    copy.grid.pos = .{ .x = 2, .y = 1 };
    copy.top = 0;
    try copy.update(null);
    pane.setCopyMode(copy.cursor(), copy.selection_colors);
    const selected = try pane.frame(copy.frozen.terminal, 400, 160, 8, 4, true);
    defer alloc.free(selected);
    const first = (4 * 400 + 8) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 0x6c, 0xb8, 0xff, 255 }, selected[first..][0..4]);
    try std.testing.expectEqual(1, pane.state.cursor.viewport.?.y);
    try std.testing.expectEqual(2, pane.state.cursor.viewport.?.x);
    try std.testing.expectEqual(.block, pane.state.cursor.visual_style);
    pane.setCopyMode(null, null);
    const after = try pane.frame(emulator.terminal, 400, 160, 8, 4, true);
    defer alloc.free(after);
    var reference = try Pane.initWithOpacity(&host, 2, 10.5, 0.5);
    defer reference.deinit();
    const live = try reference.frame(emulator.terminal, 400, 160, 8, 4, true);
    defer alloc.free(live);
    try std.testing.expectEqualSlices(u8, live, after);
}

test "incremental frames match full redraws for typing, cursor movement, scrolling and resize" {
    const alloc = std.testing.allocator;
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, alloc, .{ .cols = 12, .rows = 5 });
    defer emulator.deinit();
    var host = try Host.init(alloc, &try FontConfig.parse("font-family=Menlo"));
    defer host.deinit();
    var pane = try Pane.init(&host, 1, 10.5);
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
        var reference = try Pane.init(&host, 1, 10.5);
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
