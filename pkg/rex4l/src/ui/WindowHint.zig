//! Preview shortcuts in display order. Leave j/k, gg/G and q to the drawer.
const std = @import("std");
const Self = @This();
const letters = "abcdefhilmnoprstuvwxyz";
const base = letters.len;
const digits = "123456789";
// At least four bits per letter, including on 64-bit systems.
pub const Buffer = [@bitSizeOf(usize) / 4 + 1]u8;

bytes: Buffer = undefined,
len: usize = 0,

pub fn prefix(self: *const Self) []const u8 {
    return self.bytes[0..self.len];
}

pub fn label(index: usize, count: usize, buf: *Buffer) [:0]const u8 {
    std.debug.assert(index < count);
    if (index < digits.len) {
        buf[0] = digits[index];
        buf[1] = 0;
        return buf[0..1 :0];
    }
    const total = count - digits.len;
    var rank = index - digits.len;
    var width: usize = 1;
    var capacity: usize = base;
    // Expand only the last labels into longer sequences. For example, when
    // one more key is needed, replace z with za and zb, never z and za.
    while (capacity < total) {
        const branches = (total - capacity - 1) / (base - 1) + 1;
        if (branches <= capacity) {
            const short = capacity - branches;
            if (rank >= short) {
                rank += short * (base - 1);
                width += 1;
            }
            break;
        }
        capacity *= base;
        width += 1;
    }
    for (0..width) |i| {
        buf[width - i - 1] = letters[rank % base];
        rank /= base;
    }
    buf[width] = 0;
    return buf[0..width :0];
}

pub fn accepts(cp: u32) bool {
    return cp < 128 and std.mem.indexOfScalar(u8, digits ++ letters, std.ascii.toLower(@intCast(cp))) != null;
}

pub fn press(self: *Self, key: u8, count: usize) ?usize {
    if (std.mem.indexOfScalar(u8, digits, key)) |i| {
        self.len = 0;
        return if (i < count) i else null;
    }
    self.bytes[self.len] = std.ascii.toLower(key);
    self.len += 1;
    var buf: Buffer = undefined;
    for (0..count) |i| {
        const hint = label(i, count, &buf);
        if (!std.mem.startsWith(u8, hint, self.prefix())) continue;
        if (hint.len > self.len) return null;
        self.len = 0;
        return i;
    }
    self.len = 0;
    return null;
}

test "preview hints are short, unambiguous and preserve navigation" {
    var buf: Buffer = undefined;
    try std.testing.expectEqualStrings("9", label(8, 12, &buf));
    try std.testing.expectEqualStrings("a", label(9, 12, &buf));
    try std.testing.expectEqualStrings("b", label(10, 12, &buf));
    try std.testing.expect(accepts('1') and accepts('a') and accepts('Z'));
    for ("gjkqG") |key| try std.testing.expect(!accepts(key));
    const expanded = digits.len + base + 1;
    try std.testing.expectEqualStrings("za", label(expanded - 2, expanded, &buf));
    try std.testing.expectEqualStrings("zb", label(expanded - 1, expanded, &buf));
    for ([_]usize{ 1, 9, 10, expanded, 100, 510 }) |count| {
        for (0..count) |i| {
            const hint = label(i, count, &buf);
            try std.testing.expect(std.mem.indexOfAny(u8, hint, "gjkq") == null);
            var input: Self = .{};
            for (hint, 0..) |key, pos| {
                const result = input.press(key, count);
                if (pos + 1 < hint.len) try std.testing.expect(result == null) else try std.testing.expectEqual(i, result.?);
            }
            try std.testing.expect(input.len == 0);
        }
    }
}
