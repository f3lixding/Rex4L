//! Renderer-only baseline; requires neither a Rex server nor a GTK window.
const std = @import("std");
const MacPane = @import("ui/MacPane.zig");
const Emulator = @import("terminal/Emulator.zig");
const now = @import("glib").getMonotonicTime;

const cols = 150;
const rows = 50;
const samples = 101;
const line = "\x1b[32m0123456789\x1b[m  src/ui/TerminalView.zig  common words: the quick brown fox jumped over the lazy dog";
const page = blk: {
    var text: []const u8 = "";
    for (0..rows - 1) |_| text = text ++ line ++ "\r\n";
    break :blk text ++ line;
};

pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.c_allocator;
    var host = try MacPane.Host.init(alloc, "Menlo", "");
    defer host.deinit();
    for ([_]Workload{
        .{ .name = "typing", .input = "x", .setup = "\x1b[1;1H" },
        .{ .name = "cursor motion", .input = "\x1b[A", .setup = "\x1b[50;1H" },
        .{ .name = "scroll down", .input = "\x1b[50;1H\r\n" ++ line },
        .{ .name = "scroll up", .input = "\x1b[H\x1bM" ++ line },
        .{ .name = "region scroll", .input = "\x1b[49;1H\n" ++ line, .setup = "\x1b[1;49r" },
        .{ .name = "page redraw", .input = "\x1b[H" ++ page },
    }) |workload| try measure(init.io, &host, workload);
}

const Workload = struct { name: []const u8, input: []const u8, setup: []const u8 = "" };

fn measure(io: std.Io, host: *MacPane.Host, workload: Workload) !void {
    const alloc = std.heap.c_allocator;
    var emulator = try Emulator.initPreview(io, alloc, .{ .cols = cols, .rows = rows });
    defer emulator.deinit();
    var pane = try MacPane.Pane.init(host, 2, 10.5);
    defer pane.deinit();
    const width: u32 = @intCast(pane.cell[0] * cols);
    const height: u32 = @intCast(pane.cell[1] * rows);

    emulator.feed(page);
    emulator.feed(workload.setup);
    alloc.free(try pane.frame(emulator.terminal, width, height, 0, 0, true));
    var times: [samples]i64 = undefined;
    var painted: usize = 0;
    for (&times, 0..) |*elapsed, i| {
        if (std.mem.eql(u8, workload.name, "cursor motion") and i % (rows - 1) == 0) {
            emulator.feed(workload.setup);
            alloc.free(try pane.frame(emulator.terminal, width, height, 0, 0, true));
        }
        emulator.feed(workload.input);
        const start = now();
        const pixels = try pane.frame(emulator.terminal, width, height, 0, 0, true);
        elapsed.* = now() - start;
        alloc.free(pixels);
        painted += pane.rows_painted;
    }
    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    std.debug.print("{s: >13}: {d}x{d}, {d:.1} rows/frame, median {d} us, p95 {d} us\n", .{
        workload.name, width, height, @as(f64, @floatFromInt(painted)) / samples, times[samples / 2], times[(samples * 95 + 99) / 100 - 1],
    });
}
