//! Cursor-local software fragment shaders. Shade only the outgoing frame,
//! never the incremental backing store, so moving the cursor leaves no trail.
const std = @import("std");
pub const Effect = enum { off, glow, ring };

pub fn apply(effect: Effect, pixels: []u8, width: i32, height: i32, cell: [2]i32, col: u32, row: u32, flipped: bool) void {
    if (effect == .off or width <= 0 or height <= 0 or cell[0] <= 0 or cell[1] <= 0) return;
    const stride = @as(usize, @intCast(width)) * 4;
    if (pixels.len / stride < height) return;
    const cx = @as(i64, col) * cell[0] + @divTrunc(cell[0], 2);
    const cy = @as(i64, row) * cell[1] + @divTrunc(cell[1], 2);
    if (cx >= width or cy >= height) return;
    const radius: i64 = @max(cell[0], cell[1]);
    const inv = 1 / @as(f32, @floatFromInt(radius));
    var y: i64 = @max(0, cy - radius);
    while (y < @min(height, cy + radius)) : (y += 1) {
        const dy = @as(f32, @floatFromInt(y - cy)) * inv;
        const line: usize = @intCast(if (flipped) height - 1 - y else y);
        var x: i64 = @max(0, cx - radius);
        while (x < @min(width, cx + radius)) : (x += 1) {
            const dx = @as(f32, @floatFromInt(x - cx)) * inv;
            const d2 = dx * dx + dy * dy;
            if (d2 >= 1) continue;
            const strength = switch (effect) {
                .off => unreachable,
                .glow => 0.34 * (1 - d2) * (1 - d2),
                .ring => @max(0, 0.85 - 9 * @abs(@sqrt(d2) - 0.7)),
            };
            // Screen towards white. The same math works for premultiplied
            // RGBA and BGRA; leave the alpha channel untouched.
            const p = pixels[line * stride + @as(usize, @intCast(x)) * 4 ..][0..4];
            for (p[0..3]) |*channel| channel.* += @intFromFloat(strength * @as(f32, @floatFromInt(p[3] -| channel.*)));
        }
    }
}

test "cursor shaders clip at edges and respect framebuffer orientation" {
    for ([_]Effect{ .glow, .ring }) |effect| {
        var top: [10 * 20 * 4]u8 = @splat(0);
        for (0..200) |i| top[i * 4 + 3] = 128;
        var bottom = top;
        apply(effect, &top, 10, 20, .{ 4, 8 }, 0, 0, false);
        apply(effect, &bottom, 10, 20, .{ 4, 8 }, 0, 0, true);
        var lit = false;
        for (0..20) |y| {
            try std.testing.expectEqualSlices(u8, top[y * 40 ..][0..40], bottom[(19 - y) * 40 ..][0..40]);
            for (0..10) |x| {
                const p = top[y * 40 + x * 4 ..][0..4];
                try std.testing.expect(p[3] == 128 and p[0] <= 128);
                lit = lit or p[0] != 0;
            }
        }
        try std.testing.expect(lit);
    }
}
