const std = @import("std");
const Self = @This();
const letters = "ASDFGHJKLQWERTYUIOPZXCVBNM";
const max_len = std.math.log_int(usize, letters.len, std.math.maxInt(usize)) + 1;

prefix: [max_len]u8 = undefined,
typed: usize = 0,
width: usize,

// Equal-length base-26 codes are prefix-free and stable as candidates disappear.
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

test "hints expand past one letter and filter without renumbering" {
    var buf: Buffer = undefined;
    var hints = init(26);
    try std.testing.expectEqualStrings("M", hints.remaining(25, &buf).?);
    hints = init(27);
    try std.testing.expectEqualStrings("SA", hints.remaining(26, &buf).?);
    hints.prefix[0] = 'S';
    hints.typed = 1;
    try std.testing.expect(hints.remaining(0, &buf) == null);
    try std.testing.expectEqualStrings("A", hints.remaining(26, &buf).?);
    hints = init(677);
    try std.testing.expectEqualStrings("SAA", hints.remaining(676, &buf).?);
}
