//! HarfBuzz/FreeType adapter using Ghostty's atlas allocator.
const std = @import("std");
const Atlas = @import("upstream/font/Atlas.zig");
const Self = @This();
const FontSet = opaque {};
pub const Shaped = extern struct { id: u32, offset_x: i32, offset_y: i32, advance_x: i32 };
const Bitmap = extern struct { data: ?[*]const u8, width: c_uint, height: c_uint, pitch: c_int, left: c_int, top: c_int, mode: c_uint, grays: c_uint };
extern fn rex_font_new() ?*FontSet;
extern fn rex_font_free(*FontSet) void;
extern fn rex_font_size(*FontSet, c_uint) c_int;
extern fn rex_font_shape(*FontSet, c_uint, [*]const u32, c_int, [*]Shaped, c_uint) c_int;
extern fn rex_font_raster(*FontSet, c_uint, u32, *Bitmap) c_int;

pub const Glyph = struct { region: Atlas.Region, left: i32, top: i32 };
const Key = struct { style: u32, id: u32, size: u32 };
const MaskKey = struct { width: u32, height: u32, border: u32 };
alloc: std.mem.Allocator,
font: *FontSet,
atlas: Atlas,
cache: std.AutoHashMapUnmanaged(Key, Glyph) = .empty,
masks: std.AutoHashMapUnmanaged(MaskKey, Atlas.Region) = .empty,

pub fn init(alloc: std.mem.Allocator) !Self {
    const font = rex_font_new() orelse return error.FontInitializationFailed;
    errdefer rex_font_free(font);
    return .{ .alloc = alloc, .font = font, .atlas = try Atlas.init(alloc, 256, .grayscale) };
}

pub fn deinit(self: *Self) void {
    self.cache.deinit(self.alloc);
    self.masks.deinit(self.alloc);
    self.atlas.deinit(self.alloc);
    rex_font_free(self.font);
}

pub fn shape(self: *Self, style: u32, size: u32, cps: []const u32, out: []Shaped) []Shaped {
    if (rex_font_size(self.font, size) == 0) return out[0..0];
    const count = rex_font_shape(self.font, style, cps.ptr, @intCast(cps.len), out.ptr, @intCast(out.len));
    return if (count < 0) out[0..0] else out[0..@intCast(count)];
}

pub fn glyph(self: *Self, style: u32, size: u32, id: u32) !?Glyph {
    const key: Key = .{ .style = style, .id = id, .size = size };
    if (self.cache.get(key)) |cached| return cached;
    var bitmap: Bitmap = undefined;
    if (rex_font_raster(self.font, style, id, &bitmap) == 0) return null;
    if (bitmap.width == 0 or bitmap.height == 0 or bitmap.mode != 2) return null; // FT_PIXEL_MODE_GRAY
    const src = bitmap.data orelse return null;
    const pitch = @abs(bitmap.pitch);
    if (pitch < bitmap.width or bitmap.grays < 2) return null;
    const pixels = try self.alloc.alloc(u8, @as(usize, bitmap.width) * bitmap.height);
    defer self.alloc.free(pixels);
    for (0..bitmap.height) |y| {
        const from = if (bitmap.pitch >= 0) y else bitmap.height - 1 - y;
        const row = src[from * pitch ..][0..bitmap.width];
        const dst = pixels[y * bitmap.width ..][0..bitmap.width];
        if (bitmap.grays == 256) {
            @memcpy(dst, row);
        } else {
            for (dst, row) |*d, p| d.* = @intCast(@min(255, @as(u32, p) * 255 / (bitmap.grays - 1)));
        }
    }
    const region = try self.reserve(bitmap.width, bitmap.height);
    self.atlas.set(region, pixels);
    const result: Glyph = .{ .region = region, .left = bitmap.left, .top = bitmap.top };
    try self.cache.put(self.alloc, key, result);
    return result;
}

pub fn mask(self: *Self, width: u32, height: u32, border: u32) !Atlas.Region {
    const key: MaskKey = .{ .width = width, .height = height, .border = border };
    if (self.masks.get(key)) |region| return region;
    const region = try self.reserve(width, height);
    const pixels = try self.alloc.alloc(u8, @as(usize, width) * height);
    defer self.alloc.free(pixels);
    @memset(pixels, 255);
    if (border != 0 and border * 2 < @min(width, height)) {
        for (border..height - border) |y| @memset(pixels[y * width + border ..][0 .. width - 2 * border], 0);
    }
    self.atlas.set(region, pixels);
    try self.masks.put(self.alloc, key, region);
    return region;
}

fn reserve(self: *Self, width: u32, height: u32) !Atlas.Region {
    while (true) {
        return self.atlas.reserve(self.alloc, width, height) catch |err| switch (err) {
            error.AtlasFull => {
                if (self.atlas.size >= 4096) return error.GlyphAtlasFull;
                try self.atlas.grow(self.alloc, self.atlas.size * 2);
                continue;
            },
            else => return err,
        };
    }
}
