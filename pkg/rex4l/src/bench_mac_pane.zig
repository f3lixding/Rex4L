//! Renderer-only comparison; requires neither a Rex server nor a GTK window.
const std = @import("std");
const core = @import("ghostty-vt");
const metal = @hasDecl(core, "Pane");
const backend = if (metal) core else @import("ui/MacPane.zig");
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
    if (metal) try core.globals.init(.{ .tool = init.minimal });
    defer if (metal) core.globals.deinit();
    const alloc = std.heap.c_allocator;
    const font = try @import("ghostty-renderer").FontConfig.parse("font-family=Menlo");
    var host = try backend.Host.init(alloc, &font);
    defer host.deinit();
    for ([_]Workload{
        .{ .name = "typing", .input = "x", .setup = "\x1b[1;1H" },
        .{ .name = "cursor motion", .input = "\x1b[A", .setup = "\x1b[50;1H", .reset_every = rows - 1 },
        .{ .name = "scroll down", .input = "\x1b[50;1H\r\n" ++ line },
        .{ .name = "scroll up", .input = "\x1b[H\x1bM" ++ line },
        .{ .name = "region scroll", .input = "\x1b[49;1H\n" ++ line, .setup = "\x1b[1;49r" },
        .{ .name = "page redraw", .input = "\x1b[H" ++ page },
    }) |workload| try measure(init.io, &host, workload);
}

const Workload = struct { name: []const u8, input: []const u8, setup: []const u8 = "", reset_every: ?usize = null };

fn measure(io: std.Io, host: *backend.Host, workload: Workload) !void {
    const alloc = std.heap.c_allocator;
    var emulator = try Emulator.initPreview(io, alloc, .{ .cols = cols, .rows = rows });
    defer emulator.deinit();
    var pane = try backend.Pane.init(host, 2, 10.5);
    defer pane.deinit();
    const cell: [2]u32 = if (metal)
        .{ pane.renderer.size.cell.width, pane.renderer.size.cell.height }
    else
        .{ @intCast(pane.cell[0]), @intCast(pane.cell[1]) };
    const width = cell[0] * cols;
    const height = cell[1] * rows;

    emulator.feed(page);
    emulator.feed(workload.setup);
    alloc.free(try pane.frame(emulator.terminal, width, height, 0, 0, true));
    var times: [samples]i64 = undefined;
    for (&times, 0..) |*elapsed, i| {
        if (workload.reset_every) |reset| {
            if (i > 0 and i % reset == 0) {
                emulator.feed(workload.setup);
                alloc.free(try pane.frame(emulator.terminal, width, height, 0, 0, true));
            }
        }
        emulator.feed(workload.input);
        const start = now();
        const pixels = try pane.frame(emulator.terminal, width, height, 0, 0, true);
        elapsed.* = now() - start;
        alloc.free(pixels);
    }
    std.mem.sort(i64, &times, {}, std.sort.asc(i64));
    std.debug.print("{s: >13} ({s}): {d}x{d}, median {d} us, p95 {d} us\n", .{
        workload.name, if (metal) "metal" else "software", width, height, times[samples / 2], times[(samples * 95 + 99) / 100 - 1],
    });
}
