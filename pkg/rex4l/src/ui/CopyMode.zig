//! Keyboard controller and small HUD only. TerminalView presents the frozen
//! viewport with its normal renderer, font grid, padding and scale.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const chordFromKey = @import("Shortcuts.zig").chordFromKey;
const Viewport = @import("CopyViewport.zig");
const keymap = @import("../keymap.zig");
const Emulator = @import("../terminal/Emulator.zig");
const Self = @This();

viewport: Viewport,
arena: std.heap.ArenaAllocator,
hud: *gtk.Widget,
prompt: *gtk.Label,
input: std.ArrayList(u8) = .empty,
title: *gtk.Label,
searching: ?struct {
    backward: bool,
    count: usize,
    origin: @import("CopyGrid.zig").Point,
    top: usize,
    preview: bool,
} = null,
repeat: usize = 0,
backward: bool = false,
query: []const u8 = "",
bindings: []const keymap.Binding,
matcher: keymap.Matcher = .{ .mode = "copy" },
alloc: std.mem.Allocator,

pub fn init(panel: *gtk.Overlay, emulator: *const Emulator, bindings: []const keymap.Binding, accent: [7]u8) !Self {
    // The palette can enter copy mode even when client.keymap failed.
    for (bindings) |binding| {
        if (binding.command != .copy_mode_action) continue;
        const action = binding.command.copy_mode_action;
        if (action == .exit or action == .copy) break;
    } else return error.MissingCopyModeExitBinding;
    var arena = std.heap.ArenaAllocator.init(emulator.alloc);
    errdefer arena.deinit();
    const viewport = try Viewport.init(arena.allocator(), emulator, accent);
    const box = gtk.Box.new(.vertical, 0);
    const hud = box.as(gtk.Widget);
    hud.addCssClass("rex-copy-mode");
    // The pane may be unparented before TerminalView is finalized.
    _ = hud.as(gobject.Object).refSink();
    hud.setCanTarget(0);
    hud.setFocusable(0);
    hud.setHalign(.end);
    const title = gtk.Label.new("Copy mode");
    title.as(gtk.Widget).addCssClass("dialog-title");
    box.append(title.as(gtk.Widget));
    const prompt = gtk.Label.new(null);
    prompt.setEllipsize(.start);
    prompt.setMaxWidthChars(40);
    prompt.as(gtk.Widget).addCssClass("copy-search");
    prompt.as(gtk.Widget).setVisible(0);
    box.append(prompt.as(gtk.Widget));
    panel.addOverlay(hud);
    var self = Self{ .arena = arena, .viewport = viewport, .hud = hud, .prompt = prompt, .title = title, .bindings = bindings, .alloc = emulator.alloc };
    self.position();
    return self;
}

pub fn deinit(self: *Self) void {
    if (self.hud.getParent()) |parent| gobject.ext.cast(gtk.Overlay, parent).?.removeOverlay(self.hud);
    self.hud.as(gobject.Object).unref();
    self.arena.deinit();
    self.input.deinit(self.alloc);
    self.viewport.deinit();
    self.alloc.free(self.query);
}

fn position(self: *Self) void {
    // Keep the indicator off the cursor, including on jumps to the first row.
    self.hud.setValign(if (self.viewport.cursor().y < 2) .end else .start);
}

fn refresh(self: *Self, match_end: ?usize) !void {
    try self.viewport.update(match_end);
    self.position();
    self.updateTitle();
}

fn updateTitle(self: *Self) void {
    const label: [:0]const u8 = if (self.viewport.grid.selection) |sel| switch (sel.mode) {
        .visual => "Visual",
        .line => "Visual line",
        .block => "Visual block",
    } else "Copy mode";
    const count = if (self.searching) |s| s.count else self.repeat;
    var buf: [64]u8 = undefined;
    const title = if (count == 0 or (self.searching != null and count == 1)) label else std.fmt.bufPrintSentinel(&buf, "{s} · {d}", .{ label, count }, 0) catch unreachable;
    self.title.setText(title.ptr);
}

pub fn copy(self: *Self) !void {
    if (self.viewport.grid.selection == null) return;
    const value = try self.viewport.grid.copy(self.alloc);
    defer self.alloc.free(value);
    self.hud.getClipboard().setText(value.ptr);
}

fn setQuery(self: *Self, input: []const u8) !void {
    const query = try self.alloc.dupe(u8, input);
    self.alloc.free(self.query);
    self.query = query;
}

fn search(self: *Self, backward: bool, count: usize) !void {
    if (self.query.len == 0) return;
    const end = self.viewport.grid.findNth(self.query, backward, count);
    try self.refresh(end);
    if (end == null) self.title.setText("No match");
}

fn updatePrompt(self: *Self) !void {
    const prefix: u8 = if (self.searching.?.backward) '?' else '/';
    const text = try std.fmt.allocPrintSentinel(self.alloc, "{c} {s}▏", .{ prefix, self.input.items }, 0);
    defer self.alloc.free(text);
    self.prompt.setText(text.ptr);
}

pub const Result = enum { handled, copy_exit, copy_keep, exit };

pub fn press(self: *Self, key: c_uint, mods: gdk.ModifierType) !Result {
    var chord = chordFromKey(key, mods) orelse return .handled;
    if (chord.key == .character and chord.shift) {
        const cp = chord.key.character;
        if (cp >= 'A' and cp <= 'Z') chord.key.character += 'a' - 'A' else chord.shift = false;
    }
    if (self.searching) |pending| {
        const submit = key == gdk.KEY_Return or key == gdk.KEY_KP_Enter;
        if (!submit and key != gdk.KEY_Escape) {
            // Text typed into the prompt must not start a copy-mode sequence.
            if (chord.ctrl) {
                var probe = self.matcher;
                const result = probe.press(self.bindings, chord);
                if (result == .command and result.command.copy_mode_action == .exit) return .exit;
                if (key == gdk.KEY_u) self.input.clearRetainingCapacity();
            } else if (key == gdk.KEY_BackSpace) {
                // Remove one complete UTF-8 codepoint.
                while (self.input.pop()) |byte| if (byte & 0xc0 != 0x80) break;
            } else if (!chord.super and chord.key == .character) {
                var bytes: [4]u8 = undefined;
                const n = try std.unicode.utf8Encode(@intCast(gdk.keyvalToUnicode(key)), &bytes);
                try self.input.appendSlice(self.alloc, bytes[0..n]);
            }
            try self.updatePrompt();
            return .handled;
        }
        self.searching = null;
        self.prompt.as(gtk.Widget).setVisible(0);
        self.updateTitle();
        const input = self.input.items;
        if (pending.preview) {
            if (submit and input.len == 0) {
                self.backward = pending.backward;
                return .handled;
            }
            // Cancel or a new query starts from the pre-preview location.
            self.viewport.grid.pos = pending.origin;
            self.viewport.top = pending.top;
            if (!submit) try self.refresh(null);
        }
        if (submit) {
            if (input.len != 0) try self.setQuery(input);
            self.backward = pending.backward;
            try self.search(pending.backward, pending.count);
        }
        return .handled;
    }
    const action = switch (self.matcher.press(self.bindings, chord)) {
        .command => |cmd| cmd.copy_mode_action,
        .consumed => return .handled, // Preserve the count through a key sequence.
        .pass => {
            self.repeat = 0;
            self.updateTitle();
            return .handled;
        },
    };
    // Zero starts a line unless a count is already being entered. Resolve
    // bindings first so a server override on a digit still takes priority.
    if (action == .count or (self.repeat != 0 and action == .start and key == '0')) {
        if (key >= '0' and key <= '9') self.repeat = @min(9999, self.repeat * 10 + key - '0');
        self.updateTitle();
        return .handled;
    }
    const counted = self.repeat != 0;
    const count = @max(1, self.repeat);
    if (counted) {
        self.repeat = 0;
        self.updateTitle();
    }
    const grid = &self.viewport.grid;
    const p = &grid.pos;
    switch (action) {
        .exit => return .exit,
        .copy => return .copy_exit,
        .copy_keep => return .copy_keep,
        .ignore => return .handled,
        .count => unreachable,
        .other_end => if (count % 2 == 1) grid.otherEnd(),
        .clear => grid.selection = null,
        .begin => grid.selection = .{ .anchor = p.*, .mode = .visual },
        .left => p.x -|= count,
        .right => p.x = @min(grid.cols - 1, p.x + count),
        .up => p.y -|= count,
        .down => p.y = @min(grid.rows.len - 1, p.y + count),
        .page_up, .page_down => self.viewport.scroll(action == .page_up, self.viewport.height() *| count, true),
        .scroll_up, .scroll_down => self.viewport.scroll(action == .scroll_up, count, false),
        .center => self.viewport.center(),
        .viewport_top => p.y = self.viewport.top + @min(count, self.viewport.height()) - 1,
        .viewport_middle => p.y = self.viewport.top + self.viewport.height() / 2,
        .viewport_bottom => p.y = self.viewport.top + self.viewport.height() - @min(count, self.viewport.height()),
        .first_nonblank => p.x = grid.firstNonblank(),
        .next_word, .next_space => grid.moveWord(false, false, action == .next_space, count),
        .previous_word, .previous_space => grid.moveWord(true, false, action == .previous_space, count),
        .word_end, .space_end => grid.moveWord(false, true, action == .space_end, count),
        .start => p.x = 0,
        .end => p.x = grid.endColumn(),
        .top => p.y = 0,
        .bottom => p.y = grid.rows.len - 1,
        .visual => grid.toggle(.visual),
        .line => grid.toggle(.line),
        .block => grid.toggle(.block),
        .search_forward, .search_backward => {
            const backward = action == .search_backward;
            const preview = counted and self.query.len != 0;
            self.searching = .{ .backward = backward, .count = count, .origin = p.*, .top = self.viewport.top, .preview = preview };
            if (preview) try self.search(backward, count) else self.updateTitle();
            self.input.clearRetainingCapacity();
            try self.updatePrompt();
            self.prompt.as(gtk.Widget).setVisible(1);
            return .handled;
        },
        .search_word_forward, .search_word_backward => {
            try self.setQuery(grid.currentWord() orelse return .handled);
            self.backward = action == .search_word_backward;
            try self.search(self.backward, count);
            return .handled;
        },
        .next, .previous => {
            try self.search(self.backward != (action == .previous), count);
            return .handled;
        },
    }
    try self.refresh(null);
    return .handled;
}

test "counts survive a search prompt and reset after one command or cancellation" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var emulator = try Emulator.initPreview(std.testing.io, a, .{ .cols = 20, .rows = 4 });
    defer emulator.deinit();
    emulator.feed("hit hit\r\nhit\r\nhit\r\nlast");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const window = gtk.Window.new();
    defer window.destroy();
    const box = gtk.Overlay.new();
    window.setChild(box.as(gtk.Widget));
    const bindings = try keymap.resolve(arena.allocator(), keymap.request.defaults[0].bindings);
    var mode = try init(box, &emulator, bindings, "#ffb86c".*);
    defer mode.deinit();
    const p = &mode.viewport.grid.pos;
    const expect = std.testing.expect;
    for ("2/") |k| _ = try mode.press(k, .{});
    for ("hit") |k| _ = try mode.press(k, .{});
    _ = try mode.press(gdk.KEY_Return, .{});
    try expect(p.y == 0 and p.x == 4);
    try expect(mode.viewport.frozen.terminal.screens.active.selection != null);
    for ("2n") |k| _ = try mode.press(k, .{});
    try expect(p.y == 2 and p.x == 0);
    _ = try mode.press('n', .{});
    try expect(p.y == 0 and p.x == 0);
    for ("2/") |k| _ = try mode.press(k, .{});
    try expect(p.y == 1 and p.x == 0);
    _ = try mode.press(gdk.KEY_Escape, .{});
    try expect(p.y == 0 and p.x == 0);
    for ("2?") |k| _ = try mode.press(k, .{});
    try expect(p.y == 1 and p.x == 0);
    _ = try mode.press(gdk.KEY_Return, .{});
    try expect(p.y == 1 and p.x == 0);
    for ("3/") |k| _ = try mode.press(k, .{});
    _ = try mode.press(gdk.KEY_Escape, .{});
    _ = try mode.press('j', .{});
    try expect(p.y == 2);
    for ("10l") |k| _ = try mode.press(k, .{});
    try expect(p.x == 10);
    for ("0v3lo") |k| _ = try mode.press(k, .{});
    try expect(p.x == 0 and mode.viewport.grid.selection.?.anchor.x == 3);
    _ = try mode.press(gdk.KEY_Escape, .{});
    try expect(mode.viewport.grid.selection == null);
    for ("9999999k") |k| _ = try mode.press(k, .{});
    try expect(p.y == 0);
}

test "copy mode GTK keys preserve selection, search direction and scrollback" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const a = std.testing.allocator;
    var emulator = try Emulator.initPreview(std.testing.io, a, .{ .cols = 10, .rows = 3 });
    defer emulator.deinit();
    emulator.feed("one\r\ntwo\r\none\r\none\r\nlast");
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const window = gtk.Window.new();
    defer window.destroy();
    const box = gtk.Overlay.new();
    window.setChild(box.as(gtk.Widget));
    try std.testing.expectError(error.MissingCopyModeExitBinding, init(box, &emulator, &.{}, "#ffb86c".*));
    const bindings = try keymap.resolve(arena.allocator(), keymap.request.defaults[0].bindings);
    var mode = try init(box, &emulator, bindings, "#ffb86c".*);
    defer mode.deinit();
    box.as(gtk.Widget).allocate(640, 480, -1, null);
    try std.testing.expect(mode.hud.getWidth() < 320 and mode.hud.getHeight() < 80);
    const grid = &mode.viewport.grid;
    const shift: gdk.ModifierType = .{ .shift_mask = true };
    const ctrl: gdk.ModifierType = .{ .control_mask = true };
    const expect = std.testing.expect;
    try expect(grid.pos.y == 4);
    _ = try mode.press(gdk.KEY_u, ctrl);
    try expect(grid.pos.y == 1 and mode.viewport.top == 0);
    _ = try mode.press(gdk.KEY_d, ctrl);
    try expect(grid.pos.y == 4);
    _ = try mode.press(gdk.KEY_V, shift);
    try expect(grid.selection.?.mode == .line);
    _ = try mode.press(gdk.KEY_question, shift);
    try expect(mode.hud.getCanTarget() == 0 and mode.hud.getFocusable() == 0);
    _ = try mode.press(gdk.KEY_A, shift);
    _ = try mode.press(gdk.KEY_eacute, .{});
    try std.testing.expectEqualStrings("Aé", mode.input.items);
    _ = try mode.press(gdk.KEY_BackSpace, .{});
    try std.testing.expectEqualStrings("A", mode.input.items);
    _ = try mode.press(gdk.KEY_u, ctrl);
    for ("one") |k| _ = try mode.press(k, .{});
    _ = try mode.press(gdk.KEY_Return, .{});
    try expect(grid.pos.y == 3);
    _ = try mode.press(gdk.KEY_n, .{});
    try expect(grid.pos.y == 2);
    _ = try mode.press(gdk.KEY_N, shift);
    try expect(grid.pos.y == 3);
    _ = try mode.press(gdk.KEY_n, .{});
    try expect(grid.pos.y == 2);
    try expect(try mode.press(gdk.KEY_Return, shift) == .copy_keep);
    try std.testing.expectEqualStrings("one\none\nlast", try grid.copy(arena.allocator()));
    _ = try mode.press(gdk.KEY_v, ctrl);
    try expect(grid.selection.?.mode == .block);
    _ = try mode.press(gdk.KEY_g, .{});
    try expect(grid.pos.y == 0);
    try expect(try mode.press(gdk.KEY_Return, .{}) == .copy_exit);
    try expect(try mode.press(gdk.KEY_bracketleft, ctrl) == .exit);
    try expect(try mode.press(gdk.KEY_c, ctrl) == .exit);
}
