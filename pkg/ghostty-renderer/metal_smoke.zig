const std = @import("std");
const core = @import("ghostty-core");

pub fn main(init: std.process.Init) !void {
    try core.globals.init(.{ .tool = init.minimal });
    defer core.globals.deinit();
    const alloc = init.gpa;
    const font = try core.FontConfig.parse("font-family=Menlo");
    var host = try core.Host.init(alloc, &font);
    defer host.deinit();
    var pane = try core.Pane.initWithOpacity(&host, 2, 10.5, 0.5);
    defer pane.deinit();
    var term = try core.Terminal.init(init.io, alloc, .{ .cols = 8, .rows = 3 });
    defer term.deinit(alloc);
    var stream: core.TerminalStream = .init(.{ .allocator = alloc, .handler = .init(&term) });
    defer stream.deinit();
    stream.nextSlice("\x1b[?25l\x1b[48;2;208;64;32m \x1b[m\r\n\x1b[1;38;2;32;240;64mAe\u{301}界\x1b[m");
    const cell = pane.renderer.size.cell;
    const w = cell.width * 8;
    const h = cell.height * 3;
    const pixels = try pane.frame(&term, w, h, 0, 0, true);
    defer alloc.free(pixels);
    try std.testing.expectEqual(@as(usize, w) * h * 4, pixels.len);
    try std.testing.expectEqual(128, pixels[pixels.len - 1]);
    // Ghostty converts the terminal's sRGB colors to the target's Display P3.
    const background = [4]u8{ 46, 75, 192, 255 };
    for (pixels[0..4], background) |got, expected| try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(expected)), @as(f32, @floatFromInt(got)), 2);
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 4 } }) |span| {
        const ink = find: for (cell.height..2 * cell.height) |y| {
            for (span[0] * cell.width..span[1] * cell.width) |x| {
                const p = pixels[(y * w + x) * 4 ..][0..4];
                if (p[1] > 100 and p[2] < p[1] / 2) break :find true;
            }
        } else false;
        try std.testing.expect(ink);
    }
    const surface = pane.renderer.swap_chain.?.frames[0].target.surface;
    const atlas = &pane.renderer.font_grid.atlas_grayscale;
    const version = atlas.modified.load(.monotonic);
    try pane.prepareFrame(&term, w, h, 0, 0, true);
    var drawing = try init.io.concurrent(core.Pane.drawPrepared, .{&pane});
    // The terminal may advance while a worker draws the previous snapshot.
    stream.nextSlice("\x1b[?25h\x1b[2 q");
    const repeated = try drawing.await(init.io);
    defer alloc.free(repeated);
    const chain = &pane.renderer.swap_chain.?;
    try std.testing.expectEqual(1, chain.frames.len);
    try std.testing.expectEqual(surface, chain.frames[0].target.surface);
    try std.testing.expectEqualSlices(u8, pixels, repeated);
    try std.testing.expectEqual(version, atlas.modified.load(.monotonic));

    const cursor = try pane.frame(&term, w, h, 0, 0, true);
    defer alloc.free(cursor);
    try std.testing.expect(!std.mem.eql(u8, repeated, cursor));
    stream.nextSlice("\x1b[?25l\x1b[3;1H\r\nscroll");
    const scrolled = try pane.frame(&term, w, h, 0, 0, true);
    defer alloc.free(scrolled);
    const row_bytes: usize = @as(usize, w) * cell.height * 4;
    try std.testing.expectEqualSlices(u8, repeated[row_bytes..][0..row_bytes], scrolled[0..row_bytes]);

    const resized = try pane.frame(&term, w + cell.width, h, 0, 0, false);
    defer alloc.free(resized);
    try std.testing.expectEqual(@as(usize, w + cell.width) * h * 4, resized.len);
    try std.testing.expectEqualSlices(u8, repeated, pixels);
    if (@import("smoke_options").presentation) try checkBridge(init, &pane, &term, w, h);
    std.debug.print("Ghostty Metal offscreen frame checks passed\n", .{});
}

fn checkBridge(init: std.process.Init, pane: *core.Pane, term: *core.Terminal, w: u32, h: u32) !void {
    const Bridge = @import("presentation").MetalBridge;
    const gdk = @import("gdk");
    if (@import("gtk").initCheck() == 0) return error.NoDisplay;
    const bridge = try Bridge.init(gdk.Display.getDefault().?);
    defer bridge.deinit();
    try pane.prepareFrame(term, w, h, 0, 0, true);
    const target = try pane.drawMetal();
    const expected = try pane.readMetal(target);
    defer init.gpa.free(expected);
    var copy = try init.io.concurrent(Bridge.copy, .{ bridge, target.surface, @as(c_int, @intCast(w)), @as(c_int, @intCast(h)) });
    const image = copy.await(init.io) orelse return error.MetalBlitFailed;
    const texture = bridge.texture(image, @intCast(w), @intCast(h));
    defer texture.as(@import("gobject").Object).unref();
    // Reuse the source before reading the GDK texture: GTK must own a snapshot.
    var stream: core.TerminalStream = .init(.{ .allocator = init.gpa, .handler = .init(term) });
    defer stream.deinit();
    stream.nextSlice("\x1b[48;2;0;0;255m\x1b[2J");
    try pane.prepareFrame(term, w, h, 0, 0, false);
    const replacement = try pane.readMetal(try pane.drawMetal());
    defer init.gpa.free(replacement);
    try std.testing.expect(!std.mem.eql(u8, expected, replacement));
    const downloader = gdk.TextureDownloader.new(texture);
    defer downloader.free();
    downloader.setFormat(.b8g8r8a8_premultiplied);
    downloader.setColorState(texture.getColorState());
    const actual = try init.gpa.alloc(u8, expected.len);
    defer init.gpa.free(actual);
    downloader.downloadInto(actual.ptr, w * 4);
    try std.testing.expectEqualSlices(u8, expected, actual);
    std.debug.print("Metal -> GTK GL frame matches BGRA readback\n", .{});
}
