//! Owned, NUL-delimited Ghostty options. Repeated entries retain fallback order.
const std = @import("std");
const Font = @This();

size: f32 = if (@import("builtin").os.tag == .macos) 10.5 else 11,
data: [8192]u8 = undefined,
len: usize = 0,

pub fn parse(raw: []const u8) !Font {
    var result: Font = .{};
    if (raw.len > result.data.len) return error.InvalidLuaConfig;
    @memcpy(result.data[0..raw.len], raw);
    result.len = raw.len;
    if (result.get("font-size")) |s| result.size = try std.fmt.parseFloat(f32, s);
    return result;
}

pub fn entries(self: *const Font) std.mem.TokenIterator(u8, .scalar) {
    return std.mem.tokenizeScalar(u8, self.data[0..self.len], 0);
}

pub fn get(self: *const Font, comptime key: []const u8) ?[]const u8 {
    var it = self.entries();
    while (it.next()) |entry| {
        if (std.mem.startsWith(u8, entry, key ++ "=")) return entry[key.len + 1 ..];
    }
    return null;
}

pub fn joined(self: *const Font, alloc: std.mem.Allocator, comptime key: []const u8) !?[:0]const u8 {
    var values: std.ArrayList(u8) = .empty;
    defer values.deinit(alloc);
    var it = self.entries();
    while (it.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, key ++ "=")) continue;
        if (values.items.len != 0) try values.append(alloc, ',');
        try values.appendSlice(alloc, entry[key.len + 1 ..]);
    }
    if (values.items.len == 0) return null;
    return try values.toOwnedSliceSentinel(alloc, 0);
}

pub fn adjust(self: *const Font, comptime key: []const u8, base: c_int) c_int {
    const raw = self.get("adjust-" ++ key) orelse return base;
    const percent = std.mem.endsWith(u8, raw, "%");
    const n = std.fmt.parseInt(c_int, raw[0 .. raw.len - @as(usize, @intFromBool(percent))], 10) catch return base;
    return base + if (percent) @divTrunc(base * n + 50 * @as(c_int, std.math.sign(n)), 100) else n;
}
