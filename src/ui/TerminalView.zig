//! A GTK wrapper that displays terminal view
//! An intersection between ghostty-vt and GTK

const std = @import("std");
const cairo = @import("cairo");
const gtk = @import("gtk");
const gdk = @import("gdk");
const vt = @import("ghostty-vt");
const Emulator = @import("../terminal/root.zig").Emulator;
const RunCtx = @import("RunCtx.zig");

const Self = @This();
pub const cell_width = 9;
pub const cell_height = 18;
pub const padding_x = 8;
pub const padding_y = 4;

area: *gtk.DrawingArea,
emulator: Emulator,
render_state: vt.RenderState = .empty,
run_ctx: RunCtx,
session_id: []const u8,
block_id: []const u8,

pub fn initFromSnapshot(io: std.Io, alloc: std.mem.Allocator, run_ctx: RunCtx, snapshot: []const u8, session_id: []const u8, block_id: []const u8) !*Self {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    const session = try alloc.dupe(u8, session_id);
    errdefer alloc.free(session);
    const block = try alloc.dupe(u8, block_id);
    errdefer alloc.free(block);

    var emulator = try Emulator.initFromSnapshot(io, alloc, snapshot);
    errdefer emulator.deinit();

    var state: vt.RenderState = .empty;
    errdefer state.deinit(alloc);

    try emulator.updateRenderState(&state);
    self.* = .{
        .area = gtk.DrawingArea.new(),
        .emulator = emulator,
        .render_state = state,
        .run_ctx = run_ctx,
        .session_id = session,
        .block_id = block,
    };
    self.asWidget().setFocusable(1);

    // GTK owns this callback data once registered and passes it back to draw.
    // The drawing area calls destroy when it releases the callback.
    self.area.setDrawFunc(draw, self, destroy);

    // Key handling
    const keys = gtk.EventControllerKey.new();
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Self, onKeyPressed, self, .{});
    self.asWidget().addController(keys.as(gtk.EventController));

    return self;
}

pub fn asWidget(self: *Self) *gtk.Widget {
    return self.area.as(gtk.Widget);
}

pub fn feed(self: *Self, bytes: []const u8) !void {
    self.emulator.feed(bytes);
    try self.emulator.updateRenderState(&self.render_state);
    self.asWidget().queueDraw();
}

pub fn resize(self: *Self, size: RunCtx.Size) !void {
    try self.emulator.terminal.resize(self.emulator.alloc, .{
        .cols = size.columns,
        .rows = size.rows,
        .cell_size_px = if (size.cell_width_px > 0 and size.cell_height_px > 0)
            .{ .width = size.cell_width_px, .height = size.cell_height_px }
        else
            null,
    });
    try self.emulator.updateRenderState(&self.render_state);
    self.asWidget().queueDraw();
}

fn draw(_: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data orelse return));

    cr.setSourceRgb(0.08, 0.08, 0.08);
    cr.paint();
    cr.setSourceRgb(0.90, 0.90, 0.90);
    // TODO: make this configurable
    cr.selectFontFace("monospace", .normal, .normal);
    cr.setFontSize(14);

    const rows = self.render_state.row_data.items(.cells);
    for (rows, 0..) |row, y| {
        for (0..row.len) |x| {
            const cp = row.get(x).raw.codepoint();
            if (cp == 0 or cp == ' ') continue;
            var text: [5]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, text[0..4]) catch continue;
            text[len] = 0;
            cr.moveTo(padding_x + cell_width * @as(f64, @floatFromInt(x)), padding_y + 14 + cell_height * @as(f64, @floatFromInt(y)));
            cr.showText(text[0..len :0].ptr);
        }
    }
}

fn destroy(data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data orelse return));
    const alloc = self.emulator.alloc;
    self.render_state.deinit(alloc);
    self.emulator.deinit();
    alloc.free(self.session_id);
    alloc.free(self.block_id);
    alloc.destroy(self);
}

fn onKeyPressed(
    _: *gtk.EventControllerKey,
    keyval: c_uint,
    keycode: c_uint,
    modifiers: gdk.ModifierType,
    self: *Self,
) callconv(.c) c_int {
    _ = keycode;
    if (modifiers.alt_mask or modifiers.super_mask or modifiers.meta_mask) return 0;

    if (modifiers.control_mask) {
        const cp = gdk.keyvalToUnicode(keyval);
        if (cp > 0x7f) return 0;
        const letter = std.ascii.toLower(@intCast(cp));
        if (!std.ascii.isLower(letter)) return 0;
        var key_name = [_]u8{ 'k', 'e', 'y', '_', letter };
        return self.queueKey(.{
            .key = &key_name,
            .mods = if (modifiers.shift_mask) "shift+ctrl" else "ctrl",
            .unshifted_codepoint = letter,
        });
    }

    var text_buffer: [4]u8 = undefined;
    const key = switch (keyval) {
        gdk.KEY_Return => "enter",
        gdk.KEY_KP_Enter => "numpad_enter",
        gdk.KEY_BackSpace => "backspace",
        else => "unidentified",
    };

    const text = if (keyval == gdk.KEY_Return or keyval == gdk.KEY_KP_Enter or keyval == gdk.KEY_BackSpace)
        ""
    else blk: {
        const cp = gdk.keyvalToUnicode(keyval);
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp > 0x10ffff) return 0;
        const len = std.unicode.utf8Encode(@intCast(cp), &text_buffer) catch return 0;
        break :blk text_buffer[0..len];
    };

    return self.queueKey(.{
        .key = key,
        .text = text,
        .mods = if (modifiers.shift_mask) "shift" else "",
        .consumed_mods = if (text.len != 0 and modifiers.shift_mask) "shift" else "",
    });
}

fn queueKey(self: *Self, event: @import("../rex/root.zig").protocol.KeyEvent) c_int {
    self.run_ctx.sendKey(self.session_id, self.block_id, event) catch |err| {
        std.log.debug("could not queue terminal key: {s}", .{@errorName(err)});
        return 0;
    };

    return 1;
}
