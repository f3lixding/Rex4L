const std = @import("std");
const core = @import("ghostty-vt");

pub fn main(init: std.process.Init) !void {
    try core.globals.init(.{ .tool = init.minimal });
    defer core.globals.deinit();
    const alloc = init.gpa;
    const font = try core.FontConfig.parse("adjust-cell-width=1\x00font-feature=ss01");
    var host = try core.Host.init(alloc, &font);
    defer host.deinit();
    var pane = try core.Pane.initWithOpacity(&host, 1, 11, 0.5);
    defer pane.deinit();
    var term = try core.Terminal.init(init.io, alloc, .{ .cols = 8, .rows = 3 });
    defer term.deinit(alloc);
    var stream: core.TerminalStream = .init(.{ .allocator = alloc, .handler = .init(&term) });
    defer stream.deinit();
    // True-color background at the upper left; colored, bold, wide and
    // combining text on the next row, with the cursor hidden.
    stream.nextSlice("\x1b[?25l\x1b[48;2;208;64;32m \x1b[0m\r\n\x1b[1;38;2;32;240;64mAe\u{301}界\x1b[0m");
    const cell = pane.renderer.size.cell;
    const w = cell.width * 8;
    const h = cell.height * 3;
    const pixels = try pane.frame(&term, w, h, 0, 0, true);
    defer alloc.free(pixels);
    try std.testing.expectEqual(128, pixels[3]);
    const upper_left = ((h - 1) * w) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 208, 64, 32, 255 }, pixels[upper_left..][0..4]);
    for ([_][2]usize{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 4 } }) |span| {
        const ink = find: for (cell.height..2 * cell.height) |y| {
            for (span[0] * cell.width..span[1] * cell.width) |x| {
                const p = pixels[(y * w + x) * 4 ..][0..4];
                if (p[1] > 100 and p[0] < p[1] / 2) break :find true;
            }
        } else false;
        try std.testing.expect(ink);
    }
    const target = pane.renderer.swap_chain.?.frames[0].target.texture.id;
    const atlas = &pane.renderer.font_grid.atlas_grayscale;
    const version = atlas.modified.load(.monotonic);
    // Move EGL to a worker while the owner continues feeding the terminal.
    try pane.prepareFrame(&term, w, h, 0, 0, true);
    var drawing = try init.io.concurrent(core.Pane.drawPrepared, .{&pane});
    stream.nextSlice("\x1b[?25h\x1b[2 q");
    const repeated = try drawing.await(init.io);
    defer alloc.free(repeated);
    const chain = &pane.renderer.swap_chain.?;
    try std.testing.expectEqual(1, chain.frames.len);
    try std.testing.expectEqual(target, chain.frames[0].target.texture.id);
    try std.testing.expectEqualSlices(u8, pixels, repeated);
    try std.testing.expectEqual(version, atlas.modified.load(.monotonic));
    // Rebind on the original thread and verify the new cursor is visible.
    const cursor = try pane.frame(&term, w, h, 0, 0, true);
    defer alloc.free(cursor);
    try std.testing.expect(!std.mem.eql(u8, repeated, cursor));
    const resized = try pane.frame(&term, w + cell.width, h, 0, 0, false);
    defer alloc.free(resized);
    try std.testing.expectEqual((w + cell.width) * h * 4, resized.len);
    if (@import("smoke_options").dmabuf) try checkDmabuf(init, &pane, &term, &stream, w, h, cursor);
    std.debug.print("Ghostty renderer: styled grapheme and wide cells, cursor, atlas reuse and resize verified\n", .{});
}

fn checkDmabuf(init: std.process.Init, pane: *core.Pane, term: *core.Terminal, stream: *core.TerminalStream, w: u32, h: u32, expected: []const u8) !void {
    const importer = @import("presentation").dmabuf;
    const gdk = @import("gdk");
    if (@import("gtk").initCheck() == 0) return error.NoDisplay;
    const display = gdk.Display.getDefault() orelse return error.NoDisplay;
    if (!importer.supported(display)) return error.NoDmabufFormats;
    gdk.GLContext.clearCurrent();
    try pane.prepareFrame(term, w, h, 0, 0, true);
    var job = try init.io.concurrent(core.Pane.drawOpenGL, .{ pane, true });
    const frame = try job.await(init.io);
    if (frame != .dmabuf) {
        frame.deinit();
        return error.NoDmabufExport;
    }
    const texture = try importer.texture(display, frame.dmabuf);
    defer texture.as(@import("gobject").Object).unref();
    // Export another frame before sampling the first to catch storage reuse.
    stream.nextSlice("\x1b[48;2;0;0;255m\x1b[2J");
    gdk.GLContext.clearCurrent();
    try pane.prepareFrame(term, w, h, 0, 0, true);
    const newer = try pane.drawOpenGL(true);
    defer newer.deinit();
    try std.testing.expect(newer == .dmabuf);
    const download = gdk.TextureDownloader.new(texture);
    defer download.free();
    download.setFormat(.r8g8b8a8_premultiplied);
    const actual = try init.gpa.alloc(u8, expected.len);
    defer init.gpa.free(actual);
    download.downloadInto(actual.ptr, w * 4);
    try std.testing.expectEqualSlices(u8, expected, actual);
    std.debug.print("DMA-BUF snapshot matches EGL readback after a second export\n", .{});
}
