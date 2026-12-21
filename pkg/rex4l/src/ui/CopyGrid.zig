//! Text index for clipboard extraction and search, never used to draw the screen.
const std = @import("std");
const Self = @This();
pub const Mode = enum { visual, line, block };
pub const Point = struct { x: usize, y: usize };
const Selection = struct { mode: Mode, anchor: Point };
const Offset = usize;
const Row = struct {
    text: []const u8,
    // ASCII rows need no lookup table. A wide character owns both cells.
    offsets: ?[]const Offset,
    wraps: bool,

    fn offset(self: Row, x: usize) Offset {
        return if (self.offsets) |map| map[x] else x;
    }
    // Map any byte of a grapheme back to its leading cell, even when a
    // search matched only a combining mark or the base of a cluster.
    fn col(self: Row, byte: usize) usize {
        const map = self.offsets orelse return byte;
        var x: usize = 0;
        for (map, 0..) |off, i| {
            if (off > byte) break;
            if (off != map[x]) x = i;
        }
        return x;
    }
};
rows: []Row,
cols: usize,
pos: Point,
selection: ?Selection = null,

pub fn init(a: std.mem.Allocator, screen: anytype) !Self {
    const cols: usize = screen.pages.cols;
    const rows = try a.alloc(Row, screen.pages.total_rows);
    const first = screen.pages.pin(.{ .screen = .{} }).?;
    var it = first.rowIterator(.right_down, null);
    var bytes: std.ArrayList(u8) = .empty;
    const offsets = try a.alloc(Offset, cols + 1);
    for (rows) |*row| {
        const pin = it.next().?;
        bytes.clearRetainingCapacity();
        var special = false;
        for (pin.cells(.all), 0..) |*cell, x| {
            if (cell.wide == .spacer_tail and x > 0) {
                offsets[x] = offsets[x - 1];
                special = true;
                continue;
            }
            offsets[x] = bytes.items.len;
            const cp = cell.codepoint();
            try append(&bytes, a, if (cp == 0) ' ' else cp);
            if (cp >= 128) special = true;
            if (cell.content_tag == .codepoint_grapheme) {
                special = true;
                if (pin.grapheme(cell)) |extra| for (extra) |part| {
                    try append(&bytes, a, part);
                };
            }
        }
        offsets[cols] = bytes.items.len;
        row.* = .{ .text = try a.dupe(u8, bytes.items), .offsets = if (special) try a.dupe(Offset, offsets) else null, .wraps = pin.rowAndCell().row.wrap };
    }
    return .{ .rows = rows, .cols = cols, .pos = .{ .x = screen.cursor.x, .y = rows.len - screen.pages.rows + screen.cursor.y } };
}

fn append(bytes: *std.ArrayList(u8), a: std.mem.Allocator, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = try std.unicode.utf8Encode(cp, &buf);
    try bytes.appendSlice(a, buf[0..n]);
}

pub fn toggle(self: *Self, mode: Mode) void {
    if (self.selection) |sel| {
        self.selection = if (sel.mode == mode) null else .{ .mode = mode, .anchor = sel.anchor };
    } else self.selection = .{ .mode = mode, .anchor = self.pos };
}

pub fn otherEnd(self: *Self) void {
    if (self.selection) |*sel| std.mem.swap(Point, &self.pos, &sel.anchor);
}

pub fn bounds(self: *const Self) [2]usize {
    const y = self.selection.?.anchor.y;
    return .{ @min(y, self.pos.y), @max(y, self.pos.y) };
}

pub fn range(self: *const Self, y: usize) [2]usize {
    const sel = self.selection.?;
    const a = sel.anchor;
    const b = self.pos;
    var left: usize = 0;
    var right = self.cols - 1;
    if (sel.mode == .block or (sel.mode == .visual and a.y == b.y)) {
        left = @min(a.x, b.x);
        right = @max(a.x, b.x);
    } else if (sel.mode == .visual) {
        const start = if (a.y < b.y) a else b;
        const end = if (a.y < b.y) b else a;
        if (y == start.y) left = start.x;
        if (y == end.y) right = end.x;
    }
    const row = self.rows[y];
    if (left > 0 and row.offset(left) == row.offset(left - 1)) left -= 1;
    if (row.offset(right) == row.offset(right + 1)) right += 1;
    return .{ left, right };
}

pub fn copy(self: *const Self, a: std.mem.Allocator) ![:0]u8 {
    const first, const last = self.bounds();
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    for (first..last + 1) |y| {
        const row = self.rows[y];
        const start, const end = self.range(y);
        const text = row.text[row.offset(start)..row.offset(end + 1)];
        const block = self.selection.?.mode == .block;
        const join = !block and row.wraps and y != last;
        try result.appendSlice(a, if (block or join) text else std.mem.trimEnd(u8, text, " "));
        if (!join and y != last) try result.append(a, '\n');
    }
    return result.toOwnedSliceSentinel(a, 0);
}

pub fn firstNonblank(self: *const Self) usize {
    const row = self.rows[self.pos.y];
    return row.col(std.mem.findNone(u8, row.text, " ") orelse 0);
}

pub fn endColumn(self: *const Self) usize {
    const row = self.rows[self.pos.y];
    return row.col(std.mem.trimEnd(u8, row.text, " ").len -| 1);
}

fn isWord(self: *const Self, point: Point, big: bool) bool {
    const row = self.rows[point.y];
    const ch = row.text[row.offset(point.x)];
    return if (big) ch != ' ' else ch >= 128 or ch == '_' or std.ascii.isAlphanumeric(ch);
}

// Return a neighboring grapheme, skipping the spacer cell of wide glyphs.
fn step(self: *const Self, p: Point, back: bool) ?Point {
    const row = self.rows[p.y];
    if (back) {
        var x = p.x;
        while (x > 0 and row.offset(x - 1) == row.offset(p.x)) x -= 1;
        if (x > 0) return .{ .x = x - 1, .y = p.y };
        return if (p.y == 0) null else .{ .x = self.cols - 1, .y = p.y - 1 };
    }
    var x = p.x + 1;
    while (x < self.cols and row.offset(x) == row.offset(p.x)) x += 1;
    if (x < self.cols) return .{ .x = x, .y = p.y };
    return if (p.y + 1 == self.rows.len) null else .{ .x = 0, .y = p.y + 1 };
}

pub fn moveWord(self: *Self, back: bool, end: bool, big: bool, count: usize) void {
    var remaining = count;
    var point = self.pos;
    while (self.step(point, back)) |p| {
        point = p;
        if (!self.isWord(p, big)) continue;
        if (self.step(p, !end)) |neighbor| {
            const same_line = p.y == neighbor.y or self.rows[@min(p.y, neighbor.y)].wraps;
            if (same_line and self.isWord(neighbor, big)) continue;
        }
        const row = self.rows[p.y];
        self.pos = .{ .x = row.col(row.offset(p.x)), .y = p.y };
        remaining -= 1;
        if (remaining == 0) break;
    }
}

/// Return the physical-row word and normalize the search origin so # skips it.
pub fn currentWord(self: *Self) ?[]const u8 {
    if (!self.isWord(self.pos, false)) return null;
    const y = self.pos.y;
    const row = self.rows[y];
    var right = self.pos.x + 1;
    while (right < self.cols and self.isWord(.{ .x = right, .y = y }, false)) right += 1;
    while (self.pos.x > 0 and self.isWord(.{ .x = self.pos.x - 1, .y = y }, false)) self.pos.x -= 1;
    return row.text[row.offset(self.pos.x)..row.offset(right)];
}

pub fn findNth(self: *Self, query: []const u8, backward: bool, count: usize) ?usize {
    var end = self.find(query, backward) orelse return null;
    const first = self.pos;
    var remaining = count - 1;
    while (remaining > 0) {
        end = self.find(query, backward) orelse return null;
        remaining -= 1;
        // Once wrapped, skip whole cycles instead of scanning history again.
        if (std.meta.eql(first, self.pos)) remaining %= count - 1 - remaining;
    }
    return end;
}

/// Search strictly beyond the cursor, wrapping once. Return the last matched cell.
pub fn find(self: *Self, query: []const u8, backward: bool) ?usize {
    if (query.len == 0) return null;
    var y = self.pos.y;
    for (0..self.rows.len + 1) |i| {
        const row = self.rows[y];
        const byte = row.offset(self.pos.x);
        const match = if (backward) blk: {
            const end = if (i == 0) @min(row.text.len, byte + query.len - 1) else row.text.len;
            break :blk std.mem.findLast(u8, row.text[0..end], query);
        } else std.mem.findPos(u8, row.text, if (i == 0) byte + 1 else 0, query);
        if (match) |at| {
            self.pos = .{ .x = row.col(at), .y = y };
            const last = row.col(at + query.len - 1);
            return if (row.offset(last) == row.offset(last + 1)) last + 1 else last;
        }
        y = if (backward) (y + self.rows.len - 1) % self.rows.len else (y + 1) % self.rows.len;
    }
    return null;
}

test "other end preserves every selection and moves the active endpoint" {
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 8, .rows = 3 });
    defer emulator.deinit();
    emulator.feed("abcdef\r\n123456\r\nghijkl");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var grid = try init(a, emulator.terminal.screens.active);
    const start = Point{ .x = 4, .y = 0 };
    const end = Point{ .x = 1, .y = 2 };
    for ([_]Mode{ .visual, .block, .line }) |mode| {
        grid.pos = start;
        grid.toggle(mode);
        grid.pos = end;
        const before = try grid.copy(a);
        grid.otherEnd();
        try std.testing.expectEqual(start, grid.pos);
        try std.testing.expectEqual(end, grid.selection.?.anchor);
        try std.testing.expectEqualStrings(before, try grid.copy(a));
        grid.pos.y += 1;
        try std.testing.expectEqual([2]usize{ 1, 2 }, grid.bounds());
        grid.toggle(mode);
    }
}

test "word motions distinguish punctuation, whitespace and wide glyphs" {
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 12, .rows = 3 });
    defer emulator.deinit();
    emulator.feed("  a-b  界x\r\nnext");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var grid = try init(arena.allocator(), emulator.terminal.screens.active);
    grid.pos = .{ .x = 0, .y = 0 };
    try std.testing.expectEqual(2, grid.firstNonblank());
    grid.moveWord(false, false, false, 2);
    try std.testing.expectEqual(4, grid.pos.x);
    grid.moveWord(false, true, false, 1);
    try std.testing.expectEqual(9, grid.pos.x);
    try std.testing.expectEqualStrings("界x", grid.currentWord().?);
    grid.moveWord(false, false, true, 1);
    try std.testing.expectEqual(Point{ .x = 0, .y = 1 }, grid.pos);
    grid.moveWord(true, false, true, 2);
    try std.testing.expectEqual(Point{ .x = 2, .y = 0 }, grid.pos);
}

test "combining marks and soft wraps stay intact when copying" {
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 4, .rows = 3 });
    defer emulator.deinit();
    emulator.feed("abce\u{301}fg");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var grid = try init(a, emulator.terminal.screens.active);
    grid.pos = .{ .x = 0, .y = 0 };
    try std.testing.expectEqual(3, grid.find("\u{301}", false).?);
    try std.testing.expectEqual(3, grid.pos.x);
    grid.toggle(.visual);
    grid.pos = .{ .x = 1, .y = 1 };
    try std.testing.expectEqualStrings("e\u{301}fg", try grid.copy(a));
}

test "reverse block, whole lines, wide cells and wrapping search" {
    var emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 8, .rows = 3 });
    defer emulator.deinit();
    emulator.feed("ab界c\r\n12345\r\nabxyz");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var grid = try init(a, emulator.terminal.screens.active);
    grid.pos = .{ .x = 3, .y = 1 };
    grid.toggle(.block);
    try std.testing.expectEqualStrings("4", try grid.copy(a));
    grid.pos = .{ .x = 1, .y = 0 };
    try std.testing.expectEqualStrings("b界\n234", try grid.copy(a));
    grid.toggle(.line);
    try std.testing.expectEqualStrings("ab界c\n12345", try grid.copy(a));
    grid.toggle(.visual);
    try std.testing.expectEqualStrings("b界c\n1234", try grid.copy(a));
    try std.testing.expect(grid.find("ab", false) != null and grid.pos.y == 2);
    try std.testing.expect(grid.find("ab", false) != null and grid.pos.y == 0);
    try std.testing.expect(grid.find("ab", true) != null and grid.pos.y == 2);
    try std.testing.expect(grid.find("nope", true) == null and grid.pos.y == 2);
}
