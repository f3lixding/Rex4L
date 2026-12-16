const std = @import("std");

// Mode changes transform every pane at once. Start and finish at rest,
// unlike directional navigation which should respond immediately.
pub fn transitionProgress(elapsed_us: i64) f64 {
    const t = std.math.clamp(@as(f64, @floatFromInt(elapsed_us)) / 180_000, 0, 1);
    return t * t * (3 - 2 * t);
}

test "mode transitions ease in and out without overshooting" {
    try std.testing.expectEqual(0, transitionProgress(-1));
    try std.testing.expectEqual(0.5, transitionProgress(90_000));
    try std.testing.expectEqual(1, transitionProgress(180_000));
    try std.testing.expect(transitionProgress(8_333) < 0.01);
    try std.testing.expect(transitionProgress(171_667) > 0.99);
}

pub fn progress(elapsed_us: i64) f64 {
    const remaining = 1 - std.math.clamp(@as(f64, @floatFromInt(elapsed_us)) / 250_000, 0, 1);
    return 1 - remaining * remaining * remaining;
}

test "navigation starts and ends at the requested bounds" {
    try std.testing.expectEqual(0, progress(0));
    try std.testing.expectEqual(1, progress(300_000));
}
