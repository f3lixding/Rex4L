const std = @import("std");
const Self = @This();
// Reserve H/J/K/L for moving the hover without activating a hint.
const letters = "ASDFGQWERTYUIOPZXCVBNM";
const max_len = std.math.log_int(usize, letters.len, std.math.maxInt(usize)) + 1;

prefix: [max_len]u8 = undefined,
typed: usize = 0,
hover: usize = 0,
width: usize,

// Equal-length codes are prefix-free and stable as candidates disappear.
pub fn init(count: usize) Self {
    return .{ .width = std.math.log_int(usize, letters.len, @max(1, count - 1)) + 1 };
}

pub fn remaining(self: *const Self, index: usize, buf: *[max_len:0]u8) ?[:0]const u8 {
    var n = index;
    var i = self.width;
    buf[i] = 0;
    while (i > 0) {
        i -= 1;
        buf[i] = letters[n % letters.len];
        n /= letters.len;
    }
    if (!std.mem.eql(u8, buf[0..self.typed], self.prefix[0..self.typed])) return null;
    return buf[self.typed..self.width :0];
}

pub const Buffer = [max_len:0]u8;

test "no hint contains a navigation key" {
    const count = letters.len * letters.len;
    const hints = init(count);
    var buf: Buffer = undefined;
    for (0..count) |i| {
        for (hints.remaining(i, &buf).?) |letter| {
            try std.testing.expect(std.mem.indexOfScalar(u8, "HJKL", letter) == null);
        }
    }
}

test "hints expand past one letter and filter without renumbering" {
    var buf: Buffer = undefined;
    const n = letters.len;
    var hints = init(n);
    try std.testing.expectEqualStrings("M", hints.remaining(n - 1, &buf).?);
    hints = init(n + 1);
    try std.testing.expectEqualStrings("SA", hints.remaining(n, &buf).?);
    hints.prefix[0] = 'S';
    hints.typed = 1;
    try std.testing.expect(hints.remaining(0, &buf) == null);
    try std.testing.expectEqualStrings("A", hints.remaining(n, &buf).?);
    hints = init(n * n + 1);
    try std.testing.expectEqualStrings("SAA", hints.remaining(n * n, &buf).?);
}
