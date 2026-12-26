//! GTK texture presentation adapted from Ghostty's GTK RenderSurface.
//! Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
//! SPDX-License-Identifier: MIT
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const glib = @import("glib");
const gobject = @import("gobject");

pub const cursor = @import("cursor.zig");

test {
    _ = cursor;
}

// Large uploads through GTK's macOS GL renderer cause additional 16 MiB
// driver allocations. Keep uploads below that threshold, including padding.
// Beyond 192 MiB fall back to the original single-texture path.
const Bands = [16]?*gdk.Texture;
const no_bands: Bands = @splat(null);
const upload_budget = 12 * 1024 * 1024;

pub const RenderSurface = extern struct {
    const Self = @This();
    pub const Parent = gtk.Widget;
    parent_instance: Parent,
    texture: ?*gdk.Texture,
    bands: Bands,
    origin: Origin,
    trace_image_pending: u64,
    trace_image: u64,

    pub const Origin = enum(c_int) { top_left, bottom_left };

    pub const Class = extern struct {
        pub const Instance = Self;
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "Rex4LRenderSurface",
        .classInit = &classInit,
        .instanceInit = &instanceInit,
        .parent_class = &Class.parent,
    });

    pub fn new() *Self {
        return gobject.ext.newInstance(Self, .{});
    }

    pub fn asWidget(self: *Self) *gtk.Widget {
        return gobject.ext.as(gtk.Widget, self);
    }

    /// Main thread only. The surface retains its own reference to the frame.
    pub fn setTexture(self: *Self, texture: *gdk.Texture, origin: Origin) void {
        _ = texture.as(gobject.Object).ref();
        self.clearTexture();
        self.texture = texture;
        self.origin = origin;
        self.asWidget().queueDraw();
    }

    pub fn setMetalFrame(self: *Self, alloc: std.mem.Allocator, w: c_int, h: c_int, pixels: []u8) !void {
        var bands = no_bands;
        const texture = try textureFromPixels(alloc, w, h, pixels, .b8g8r8a8_premultiplied, true, &bands);
        defer texture.as(gobject.Object).unref();
        self.setTexture(texture, .top_left);
        self.bands = bands;
    }

    pub fn setOpenGLFrame(self: *Self, alloc: std.mem.Allocator, w: c_int, h: c_int, pixels: []u8) !void {
        var bands = no_bands;
        const texture = try textureFromPixels(alloc, w, h, pixels, .r8g8b8a8_premultiplied, false, &bands);
        defer texture.as(gobject.Object).unref();
        self.setTexture(texture, .bottom_left);
        self.bands = bands;
    }

    fn classInit(class: *Class) callconv(.c) void {
        gtk.Widget.virtual_methods.snapshot.implement(class, &snapshot);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    fn instanceInit(self: *Self, _: *Class) callconv(.c) void {
        self.texture = null;
        self.bands = no_bands;
        self.origin = .top_left;
        self.trace_image_pending = 0;
        self.trace_image = 0;
        self.asWidget().setOverflow(.hidden);
    }

    pub fn clearTexture(self: *Self) void {
        const old = self.texture;
        self.texture = null;
        if (old) |texture| texture.as(gobject.Object).unref();
        for (self.bands) |band| (band orelse break).as(gobject.Object).unref();
        self.bands = no_bands;
    }

    fn dispose(self: *Self) callconv(.c) void {
        self.clearTexture();
        gobject.Object.virtual_methods.dispose.call(Class.parent, self.asWidget());
    }

    fn snapshot(self: *Self, snap: *gtk.Snapshot) callconv(.c) void {
        const texture = self.texture orelse return;
        const widget = self.asWidget();
        if (widget.getWidth() == 0 or widget.getHeight() == 0) return;
        // During layout transitions the allocation animates independently of
        // the terminal grid. Fit the last frame until the new texture arrives.
        const css_w: f32 = @floatFromInt(widget.getWidth());
        const css_h: f32 = @floatFromInt(widget.getHeight());
        if (self.trace_image != 0) std.debug.print("snapshot-trace at_us={d} img={d}\n", .{ glib.getMonotonicTime(), self.trace_image });
        // Flip the entire stack, not individual bands: GL row zero belongs
        // at the bottom even when the last band is shorter than the others.
        const flip = self.origin == .bottom_left;
        if (flip) {
            snap.save();
            snap.translate(&.{ .f_x = 0, .f_y = css_h });
            snap.scale(1, -1);
        }
        defer if (flip) snap.restore();
        // Only split at native resolution: filtering across separate textures
        // during a resize could otherwise introduce visible seams.
        const scale = widget.getScaleFactor();
        if (self.bands[0] != null and texture.getWidth() == widget.getWidth() * scale and texture.getHeight() == widget.getHeight() * scale) {
            const factor: f32 = @floatFromInt(scale);
            var y: c_int = 0;
            for (self.bands) |item| {
                const band = item orelse break;
                const h: f32 = @floatFromInt(band.getHeight());
                snap.appendTexture(band, &.{
                    .f_origin = .{ .f_x = 0, .f_y = @as(f32, @floatFromInt(y)) / factor },
                    .f_size = .{ .f_width = css_w, .f_height = h / factor },
                });
                y += band.getHeight();
            }
            return;
        }
        snap.appendTexture(texture, &.{
            .f_origin = .{ .f_x = 0, .f_y = 0 },
            .f_size = .{ .f_width = css_w, .f_height = css_h },
        });
    }
};

const MemoryHolder = struct {
    alloc: std.mem.Allocator,
    pixels: []u8,
};

/// Wrap a tightly packed premultiplied RGBA frame in a GdkTexture.
/// Takes ownership of pixels on success. The caller owns the texture reference.
pub fn memoryTexture(alloc: std.mem.Allocator, width: c_int, height: c_int, pixels: []u8) !*gdk.Texture {
    return memoryTextureFormat(alloc, width, height, pixels, .r8g8b8a8_premultiplied);
}

pub fn memoryTextureFormat(alloc: std.mem.Allocator, width: c_int, height: c_int, pixels: []u8, format: gdk.MemoryFormat) !*gdk.Texture {
    return textureFromPixels(alloc, width, height, pixels, format, false, null);
}

pub fn memoryTextureDisplayP3(alloc: std.mem.Allocator, width: c_int, height: c_int, pixels: []u8) !*gdk.Texture {
    return textureFromPixels(alloc, width, height, pixels, .b8g8r8a8_premultiplied, true, null);
}

pub fn displayP3() !*gdk.ColorState {
    const params = gdk.CicpParams.new();
    defer params.unref();
    params.setColorPrimaries(12); // SMPTE EG 432-1 (Display P3)
    params.setTransferFunction(13); // sRGB transfer
    params.setMatrixCoefficients(0); // RGB
    params.setRange(.full);
    return params.buildColorState(null) orelse return error.UnsupportedDisplayP3;
}

fn textureFromPixels(alloc: std.mem.Allocator, width: c_int, height: c_int, pixels: []u8, format: gdk.MemoryFormat, comptime display_p3: bool, bands: ?*Bands) !*gdk.Texture {
    if (format != .r8g8b8a8_premultiplied and format != .b8g8r8a8_premultiplied) return error.InvalidFrameFormat;
    if (width <= 0 or height <= 0) return error.InvalidFrameSize;
    const stride = try std.math.mul(usize, @intCast(width), 4);
    if (pixels.len != try std.math.mul(usize, stride, @intCast(height))) return error.InvalidFrameSize;
    const color = if (display_p3) try displayP3() else {};
    defer if (display_p3) color.unref();
    const holder = try alloc.create(MemoryHolder);
    holder.* = .{ .alloc = alloc, .pixels = pixels };

    // GdkMemoryTexture retains the GBytes, which frees pixels at last unref.
    const bytes = glib.Bytes.newWithFreeFunc(pixels.ptr, pixels.len, &memoryDestroy, holder);
    defer bytes.unref();
    if (!display_p3) {
        if (bands) |out| buildBands(format, bytes, stride, @intCast(height), upload_budget, out);
        return gdk.MemoryTexture.new(width, height, format, bytes, stride).as(gdk.Texture);
    }
    const builder = gdk.MemoryTextureBuilder.new();
    defer builder.unref();
    builder.setWidth(width);
    builder.setHeight(height);
    builder.setFormat(format);
    builder.setStride(stride);
    builder.setColorState(color);
    builder.setBytes(bytes);
    const full = builder.build();
    if (bands) |out| buildBands(builder, bytes, stride, @intCast(height), upload_budget, out);
    return full;
}

// Use the basic constructor for sRGB so Linux does not require GTK 4.16's
// color-state builder. Metal supplies a preconfigured Display P3 builder.
fn buildBands(source: anytype, bytes: *glib.Bytes, stride: usize, height: usize, budget: usize, out: *Bands) void {
    const rows = budget / stride;
    if (rows == 0 or rows >= height or rows * out.len < height) return;
    var y: usize = 0;
    for (out) |*band| {
        const h = @min(rows, height - y);
        // GBytes slices retain the original frame; no pixel copies.
        const slice = bytes.newFromBytes(y * stride, h * stride);
        defer slice.unref();
        if (@TypeOf(source) == gdk.MemoryFormat) {
            band.* = gdk.MemoryTexture.new(@intCast(stride / 4), @intCast(h), source, slice, stride).as(gdk.Texture);
        } else {
            source.setHeight(@intCast(h));
            source.setBytes(slice);
            band.* = source.build();
        }
        y += h;
        if (y == height) break;
    }
}

fn memoryDestroy(data: ?*anyopaque) callconv(.c) void {
    const holder: *MemoryHolder = @ptrCast(@alignCast(data orelse return));
    const alloc = holder.alloc;
    alloc.free(holder.pixels);
    alloc.destroy(holder);
}

test "memory texture owns its frame storage" {
    const alloc = std.testing.allocator;
    const pixels = try alloc.dupe(u8, &.{ 0xff, 0, 0, 0xff, 0, 0, 0xff, 0xff });
    const texture = memoryTexture(alloc, 2, 1, pixels) catch |err| {
        alloc.free(pixels);
        return err;
    };
    defer texture.as(gobject.Object).unref();
    try std.testing.expectEqual(@as(c_int, 2), texture.getWidth());
    try std.testing.expectEqual(@as(c_int, 1), texture.getHeight());
}

test "Metal texture retains its Display P3 color state and bytes" {
    if (@import("builtin").os.tag != .macos or !@hasDecl(@import("ghostty-vt"), "Pane")) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const pixels = try alloc.dupe(u8, &.{ 46, 75, 192, 255 });
    const texture = memoryTextureDisplayP3(alloc, 1, 1, pixels) catch |err| {
        alloc.free(pixels);
        return err;
    };
    defer texture.as(gobject.Object).unref();
    const cicp = texture.getColorState().createCicpParams() orelse return error.MissingColorState;
    defer cicp.unref();
    try std.testing.expectEqual(@as(c_uint, 12), cicp.getColorPrimaries());
    try std.testing.expectEqual(@as(c_uint, 13), cicp.getTransferFunction());
}

test "upload bands retain their rows and the final partial band" {
    try checkBands(gdk.MemoryFormat.r8g8b8a8_premultiplied);
    if (@import("builtin").os.tag == .macos) {
        const builder = gdk.MemoryTextureBuilder.new();
        defer builder.unref();
        builder.setWidth(1);
        builder.setStride(4);
        builder.setFormat(.r8g8b8a8_premultiplied);
        try checkBands(builder);
    }
}

fn checkBands(builder: anytype) !void {
    const pixels = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255 };
    const bytes = glib.Bytes.new(&pixels, pixels.len);
    var bands = no_bands;
    defer for (bands) |band| (band orelse break).as(gobject.Object).unref();
    buildBands(builder, bytes, 4, 3, 12, &bands);
    try std.testing.expect(bands[0] == null);
    buildBands(builder, bytes, 4, 3, 8, &bands);
    bytes.unref();
    try std.testing.expectEqual(2, bands[0].?.getHeight());
    try std.testing.expectEqual(1, bands[1].?.getHeight());
    try std.testing.expect(bands[2] == null);
    var result: [pixels.len]u8 = undefined;
    bands[0].?.download(&result, 4);
    bands[1].?.download(result[8..], 4);
    // Texture.download returns native Cairo ARGB32 (BGRA on little endian).
    if (@import("builtin").cpu.arch.endian() == .little)
        try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 6, 5, 4, 255, 9, 8, 7, 255 }, &result)
    else
        try std.testing.expectEqualSlices(u8, &.{ 255, 1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9 }, &result);
}

test "OpenGL snapshot flips both band order and rows within bands" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const window = gtk.Window.new();
    defer window.destroy();
    const surface = RenderSurface.new();
    const widget = surface.asWidget();
    window.setChild(widget);
    window.as(gtk.Widget).realize();
    widget.allocate(1, 3, -1, null);
    const scale: usize = @intCast(widget.getScaleFactor());
    const stride = scale * 4;
    const pixels = try std.testing.allocator.alloc(u8, stride * scale * 3);
    defer std.testing.allocator.free(pixels);
    // Red, green and blue from the bottom up. Force a two-row band and a
    // one-row tail without making the test allocate a full desktop frame.
    for (0..pixels.len / 4) |i| {
        const rgba = pixels[i * 4 ..][0..4];
        rgba.* = .{ 0, 0, 0, 255 };
        rgba[i / (scale * scale)] = 255;
    }
    const bytes = glib.Bytes.new(pixels.ptr, pixels.len);
    defer bytes.unref();
    const format = gdk.MemoryFormat.r8g8b8a8_premultiplied;
    const full = gdk.MemoryTexture.new(@intCast(scale), @intCast(scale * 3), format, bytes, stride).as(gdk.Texture);
    defer full.as(gobject.Object).unref();
    surface.setTexture(full, .bottom_left);
    buildBands(format, bytes, stride, 3 * scale, 2 * stride * scale, &surface.bands);
    const snap = gtk.Snapshot.new();
    surface.snapshot(snap);
    const node = snap.freeToNode() orelse return error.MissingFrame;
    defer node.unref();
    const output = window.as(gtk.Native).getRenderer().?.renderTexture(node, null);
    defer output.as(gobject.Object).unref();
    try std.testing.expectEqual(1, output.getWidth());
    try std.testing.expectEqual(3, output.getHeight());
    var result: [3]u32 = undefined;
    output.download(@ptrCast(&result), 4);
    try std.testing.expectEqualSlices(u32, &.{ 0xff0000ff, 0xff00ff00, 0xffff0000 }, &result);
}

test "invalid frame does not consume pixels" {
    const alloc = std.testing.allocator;
    const pixels = try alloc.alloc(u8, 4);
    defer alloc.free(pixels);
    try std.testing.expectError(error.InvalidFrameSize, memoryTexture(alloc, 2, 1, pixels));
}

test "register render surface and compile GTK callbacks" {
    try std.testing.expect(RenderSurface.getGObjectType() != 0);
    std.testing.refAllDecls(RenderSurface);
}
