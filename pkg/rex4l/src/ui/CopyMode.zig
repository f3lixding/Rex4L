//! Keyboard controller and small HUD only. TerminalView presents the frozen
//! viewport with its normal renderer, font grid, padding and scale.
const std = @import("std");
const gtk = @import("gtk");
const gdk = @import("gdk");
const gobject = @import("gobject");
const View = @import("TerminalView.zig");
const Viewport = @import("CopyViewport.zig");
const keymap = @import("../keymap.zig");
const Emulator = @import("../terminal/Emulator.zig");
const Self = @This();

viewport: Viewport,
view: ?*View = null,
hud: *gtk.Widget,
prompt: *gtk.Entry,
title: *gtk.Label,
searching: ?bool = null,
backward: bool = false,
query: []const u8 = "",
bindings: []const keymap.Binding,
matcher: keymap.Matcher = .{ .mode = "copy" },
alloc: std.mem.Allocator,

pub fn init(a: std.mem.Allocator, panel: *gtk.Box, emulator: *const Emulator, bindings: []const keymap.Binding, accent: [7]u8) !Self {
    // The palette can open this modal even when client.keymap failed. Do
    // not capture the keyboard if the server supplied no way to leave.
    for (bindings) |binding| {
        if (binding.command != .copy_mode_action) continue;
        const action = binding.command.copy_mode_action;
        if (action == .exit or action == .copy) break;
    } else return error.MissingCopyModeExitBinding;
    const viewport = try Viewport.init(a, emulator, accent);
    const box = gtk.Box.new(.vertical, 0);
    const hud = box.as(gtk.Widget);
    hud.addCssClass("rex-copy-mode");
    hud.setFocusable(1);
    hud.setHalign(.end);
    const title = gtk.Label.new("Copy mode");
    title.as(gtk.Widget).addCssClass("dialog-title");
    box.append(title.as(gtk.Widget));
    const prompt = gtk.Entry.new();
    prompt.as(gtk.Widget).setVisible(0);
    box.append(prompt.as(gtk.Widget));
    panel.append(hud);
    panel.as(gtk.Widget).setValign(.fill);
    hud.setVexpand(1);
    var self = Self{ .viewport = viewport, .hud = hud, .prompt = prompt, .title = title, .bindings = bindings, .alloc = emulator.alloc };
    self.position();
    return self;
}

pub fn attach(self: *Self, view: *View) void {
    // A session refresh can unparent the surface while the overlay is open.
    _ = view.asWidget().as(gobject.Object).ref();
    self.view = view;
    view.setCopyViewport(&self.viewport);
}

pub fn detach(self: *Self) void {
    const view = self.view orelse return;
    self.view = null;
    view.setCopyViewport(null);
    view.asWidget().as(gobject.Object).unref();
}

pub fn deinit(self: *Self) void {
    self.detach();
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
    self.title.setText(if (self.viewport.grid.selection) |sel| switch (sel.mode) {
        .visual => "Visual",
        .line => "Visual line",
        .block => "Visual block",
    } else "Copy mode");
    if (self.view) |view| view.setCopyViewport(&self.viewport);
}

pub fn copy(self: *Self) !void {
    if (self.viewport.grid.selection == null) return;
    const value = try self.viewport.grid.copy(self.alloc);
    defer self.alloc.free(value);
    self.hud.getClipboard().setText(value.ptr);
}

fn search(self: *Self, backward: bool) !void {
    if (self.query.len == 0) return;
    const end = self.viewport.grid.find(self.query, backward);
    try self.refresh(end);
    if (end == null) self.title.setText("No match");
}

pub const Result = enum { pass, handled, copy_exit, copy_keep, exit };

pub fn press(self: *Self, key: c_uint, mods: gdk.ModifierType) !Result {
    var chord = View.chordFromKey(key, mods) orelse return if (self.searching != null) .pass else .handled;
    if (chord.key == .character and chord.shift) {
        const cp = chord.key.character;
        if (cp >= 'A' and cp <= 'Z') chord.key.character += 'a' - 'A' else chord.shift = false;
    }
    if (self.searching) |backward| {
        if (key == gdk.KEY_Return or key == gdk.KEY_KP_Enter) {
            const input = std.mem.span(self.prompt.as(gtk.Editable).getText());
            if (input.len != 0) {
                const query = try self.alloc.dupe(u8, input);
                self.alloc.free(self.query);
                self.query = query;
            }
            self.backward = backward;
            try self.search(backward);
        } else if (key != gdk.KEY_Escape) {
            // Text typed into the prompt must not start a copy-mode sequence.
            if (chord.ctrl) {
                var probe = self.matcher;
                const result = probe.press(self.bindings, chord);
                if (result == .command and result.command.copy_mode_action == .exit) return .exit;
            }
            return .pass;
        }
        self.searching = null;
        self.prompt.as(gtk.Widget).setVisible(0);
        _ = self.hud.grabFocus();
        return .handled;
    }
    const action = switch (self.matcher.press(self.bindings, chord)) {
        .command => |cmd| cmd.copy_mode_action,
        .pass, .consumed => return .handled,
    };
    const grid = &self.viewport.grid;
    const p = &grid.pos;
    switch (action) {
        .exit => return .exit,
        .copy => return .copy_exit,
        .copy_keep => return .copy_keep,
        .ignore => return .handled,
        .left => p.x -|= 1,
        .right => p.x = @min(grid.cols - 1, p.x + 1),
        .up => p.y -|= 1,
        .down => p.y = @min(grid.rows.len - 1, p.y + 1),
        .page_up, .page_down => self.viewport.page(action == .page_up),
        .start => p.x = 0,
        .end => p.x = grid.endColumn(),
        .top => p.y = 0,
        .bottom => p.y = grid.rows.len - 1,
        .visual => grid.toggle(.visual),
        .line => grid.toggle(.line),
        .block => grid.toggle(.block),
        .search_forward, .search_backward => {
            self.searching = action == .search_backward;
            self.prompt.setPlaceholderText(if (self.searching.?) "? Search backward" else "/ Search forward");
            self.prompt.as(gtk.Editable).setText("");
            self.prompt.as(gtk.Widget).setVisible(1);
            _ = self.prompt.as(gtk.Widget).grabFocus();
            return .handled;
        },
        .next, .previous => {
            try self.search(self.backward != (action == .previous));
            return .handled;
        },
    }
    try self.refresh(null);
    return .handled;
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
    const box = gtk.Box.new(.vertical, 0);
    window.setChild(box.as(gtk.Widget));
    try std.testing.expectError(error.MissingCopyModeExitBinding, init(arena.allocator(), box, &emulator, &.{}, "#ffb86c".*));
    const bindings = try keymap.resolve(arena.allocator(), keymap.request.defaults[0].bindings);
    var mode = try init(arena.allocator(), box, &emulator, bindings, "#ffb86c".*);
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
    mode.prompt.as(gtk.Editable).setText("one");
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
    try expect(try mode.press(gdk.KEY_c, ctrl) == .exit);
}
