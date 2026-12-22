//! A GTK wrapper that displays terminal view
//! An intersection between ghostty-vt and GTK

const std = @import("std");
const glib = @import("glib");
const gobject = @import("gobject");
const renderer = @import("ghostty-renderer");
const gtk = @import("gtk");
const gdk = @import("gdk");
const backend = @import("build_options").renderer;
const vt = switch (backend) {
    .software => @import("MacPane.zig"),
    .metal, .opengl => @import("ghostty-vt"),
};
const Replica = @import("../model/Replica.zig");
const CopyViewport = @import("CopyViewport.zig");
const RunCtx = @import("../RunCtx.zig");
const commands = @import("../command.zig");
const MainWindow = @import("application_window.zig").MainWindow;

const Self = @This();
pub const padding_x = 8;
pub const padding_y = 4;

// Panes share Ghostty's device and font grids, not their frame state.
var gpu: ?vt.Host = null;
var views: usize = 0;

surface: *renderer.RenderSurface,
frame_source: c_uint = 0,
sync_timeout: c_uint = 0,
cell: [2]c_int = .{ 0, 0 },
drawing: ?std.Io.Future(Drawn) = null,
/// Render the latest terminal state after the in-flight draw finishes.
/// New output requests another frame without invalidating the current one.
redraw: bool = false,
/// Discard the in-flight frame because its viewport or visibility changed.
/// A hidden pane doesn't need a replacement frame until it becomes visible.
stale: bool = false,
trace_frames: bool,
viewport: [3]c_int = .{ 0, 0, 1 },
render_failed: bool = false,
has_frame: bool = false,
selected: bool = true,
rendering: bool = true,
shortcuts: @import("Shortcuts.zig") = .{},
closed: bool = false,
replica: *Replica,
copy_viewport: ?*CopyViewport = null,
pane: ?vt.Pane = null,
pane_scale: c_int = 0,
font_size: f32,
run_ctx: RunCtx,
session_id: []const u8,
block_id: []const u8,

pub fn new(alloc: std.mem.Allocator, run_ctx: RunCtx, font: *const @import("../Font.zig"), session_id: []const u8, source: *const @import("../model/Block.zig")) !*Self {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    const session = try alloc.dupe(u8, session_id);
    errdefer alloc.free(session);
    const block = try alloc.dupe(u8, source.id);
    errdefer alloc.free(block);

    if (gpu == null) {
        const families = if (glib.getenv("REX4L_FONT_FAMILY")) |value| std.mem.span(value) else "";
        gpu = try vt.Host.init(alloc, families, font.data[0..font.len]);
    }
    self.* = .{
        .surface = renderer.RenderSurface.new(),
        .trace_frames = if (glib.getenv("REX4L_TRACE_FRAMES")) |v| std.mem.eql(u8, std.mem.span(v), "1") else false,
        .replica = source.replica.?.ref(),
        .font_size = source.font_size,
        .run_ctx = run_ctx,
        .session_id = session,
        .block_id = block,
    };
    views += 1;
    self.asWidget().setFocusable(1);

    self.asWidget().as(gobject.Object).setDataFull("rex4l-terminal-view", self, destroy);
    _ = gobject.Object.signals.notify.connect(self.asWidget(), *Self, onFocusChanged, self, .{ .detail = "has-focus" });

    // Only the focused pane receives keys. Capture Tab before GTK focus traversal.
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Self, onKeyPressed, self, .{});
    self.asWidget().addController(keys.as(gtk.EventController));

    return self;
}

pub fn asWidget(self: *Self) *gtk.Widget {
    return self.surface.asWidget();
}

/// The copy controller retains this surface until it detaches the viewport.
pub fn setCopyViewport(self: *Self, viewport: ?*CopyViewport) void {
    if (viewport != self.copy_viewport) {
        self.stale = true;
        const term = if (viewport) |v| v.frozen.terminal else self.replica.emulator.terminal;
        // Switching between replicas must invalidate cached cells, even if
        // the live terminal has not received any output while frozen.
        term.screens.active.dirty.selection = true;
    }
    self.copy_viewport = viewport;
    self.scheduleFrame(.viewport);
}

pub fn didFeed(self: *Self, bytes: []const u8) void {
    if (self.copy_viewport != null) return;
    if (self.trace_frames) std.debug.print("frame-trace pane={s} feed_us={d} bytes={d}\n", .{ self.block_id, glib.getMonotonicTime(), bytes.len });
    if (self.trace_frames) {
        const storage = &self.replica.emulator.terminal.screens.active.kitty_images;
        var keys = storage.placements.keyIterator();
        var image: u64 = 0;
        while (keys.next()) |k| if (storage.images.getPtr(k.image_id)) |img| {
            image = @max(image, img.generation);
        };
        std.debug.print("image-trace pane={s} feed_end_us={d} img={d}\n", .{ self.block_id, glib.getMonotonicTime(), image });
        self.surface.trace_image_pending = image;
    }
    self.scheduleFrame(.output);
}

pub fn didResize(self: *Self) void {
    self.stale = true;
    self.scheduleFrame(.resize);
}

pub fn setViewport(self: *Self, width: c_int, height: c_int, scale: c_int) void {
    const next = [3]c_int{ width, height, scale };
    if (std.meta.eql(self.viewport, next)) return;
    self.stale = true;
    self.viewport = next;
    self.scheduleFrame(.viewport);
}

fn onFocusChanged(_: *gtk.Widget, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
    self.scheduleFrame(.focus);
}

pub fn setRendering(self: *Self, enabled: bool) void {
    if (self.rendering == enabled) return;
    self.rendering = enabled;
    if (!enabled) self.stale = true;
    if (enabled) self.scheduleFrame(.viewport) else self.cancelFrame();
}

pub fn setSelected(self: *Self, selected: bool) void {
    self.selected = selected;
    if (!selected) self.stale = true;
    if (selected) self.scheduleFrame(.viewport) else self.cancelFrame();
}

fn cancelFrame(self: *Self) void {
    self.redraw = false;
    if (self.sync_timeout != 0) {
        _ = glib.Source.remove(self.sync_timeout);
        self.sync_timeout = 0;
    }
    if (self.frame_source != 0) {
        _ = glib.Source.remove(self.frame_source);
        self.frame_source = 0;
    }
}

fn scheduleFrame(self: *Self, reason: enum { output, resize, viewport, focus }) void {
    if (self.trace_frames) std.debug.print("frame-trace pane={s} request_us={d} reason={t} pending={} visible_size={}\n", .{ self.block_id, glib.getMonotonicTime(), reason, self.frame_source != 0, self.viewport[0] > 0 and self.viewport[1] > 0 });
    if (!self.selected or !self.rendering or self.viewport[0] <= 0 or self.viewport[1] <= 0) return;
    // A single DEC 2026 redraw may span many Rex stream messages. Keep the
    // previous texture until the live terminal releases its render hold.
    if (self.copy_viewport == null and self.replica.emulator.terminal.modes.get(.synchronized_output)) {
        if (self.sync_timeout == 0) {
            self.cancelFrame();
            self.sync_timeout = glib.timeoutAdd(1000, expireSync, self);
            if (self.trace_frames) std.debug.print("frame-trace pane={s} hold_us={d}\n", .{ self.block_id, glib.getMonotonicTime() });
        }
        return;
    }
    if (self.sync_timeout != 0) self.cancelFrame();
    if (self.drawing != null) {
        // Do not queue a snapshot per packet. Prepare the latest terminal state
        // once, after the worker returns exclusive ownership of the renderer.
        self.redraw = true;
        return;
    }
    if (self.frame_source == 0) self.frame_source = glib.idleAdd(renderFrame, self);
}

// Match Ghostty's fail-safe for clients that never send the closing sequence.
fn expireSync(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Self = @ptrCast(@alignCast(data orelse return 0));
    self.sync_timeout = 0;
    self.replica.emulator.terminal.modes.set(.synchronized_output, false);
    self.scheduleFrame(.output);
    return 0;
}

fn renderFrame(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Self = @ptrCast(@alignCast(data orelse return 0));
    self.frame_source = 0;

    const start = if (self.trace_frames) glib.getMonotonicTime() else 0;
    self.presentFrame() catch |err| {
        if (!self.render_failed) std.log.err("Terminal frame failed: {t}", .{err});
        self.render_failed = true;
        return 0;
    };

    if (backend == .software) self.render_failed = false;
    if (self.trace_frames) {
        const end = glib.getMonotonicTime();
        const stage = if (backend == .software) "software" else @tagName(backend) ++ "-prepare";
        std.debug.print("frame-trace pane={s} backend={s} start_us={d} end_us={d} work_us={d}\n", .{ self.block_id, stage, start, end, end - start });
    }

    return 0;
}

fn releaseGtkContext() ?*gdk.GLContext {
    const context = gdk.GLContext.getCurrent();
    if (context != null) gdk.GLContext.clearCurrent();
    return context;
}

pub fn cellSize(self: *Self, scale: c_int) ![2]c_int {
    if (self.pane_scale != scale) {
        const gtk_context = releaseGtkContext();
        defer if (gtk_context) |ctx| ctx.makeCurrent();
        const next = try vt.Pane.init(&gpu.?, @intCast(scale), self.font_size);
        self.discardDrawing();
        if (self.pane) |*old| old.deinit();
        self.pane = next;
        self.pane_scale = scale;
        self.cell = if (backend == .software) next.cell else .{ @intCast(next.renderer.size.cell.width), @intCast(next.renderer.size.cell.height) };
    }
    return self.cell;
}

fn presentFrame(self: *Self) !void {
    const width, const height, const scale = self.viewport;
    if (width <= 0 or height <= 0) return;
    const w = try std.math.mul(c_int, width, scale);
    const h = try std.math.mul(c_int, height, scale);
    _ = try self.cellSize(scale);
    const gtk_context = releaseGtkContext();
    defer if (gtk_context) |ctx| ctx.makeCurrent();
    const copy = self.copy_viewport;
    const term = if (copy) |v| v.frozen.terminal else self.replica.emulator.terminal;
    self.pane.?.setCopyMode(if (copy) |v| v.cursor() else null, if (copy) |v| v.selection_colors else null);
    const focused = copy != null or self.asWidget().hasFocus() != 0;
    if (backend != .software) {
        const pane = &self.pane.?;
        try pane.prepareFrame(term, @intCast(w), @intCast(h), @intCast(padding_x * scale), @intCast(padding_y * scale), focused);
        self.stale = false;
        self.drawing = try self.replica.emulator.io.concurrent(drawGpu, .{ pane, self, w, h, self.trace_frames });
        return;
    }
    const pixels = try self.pane.?.frame(term, @intCast(w), @intCast(h), @intCast(padding_x * scale), @intCast(padding_y * scale), focused);
    try self.publish(w, h, pixels);
}

const Drawn = struct {
    source: c_uint,
    width: c_int,
    height: c_int,
    pixels: anyerror![]u8,
    start: i64,
    end: i64,
};

// Worker: only touch the prepared pane, never GTK objects or the live VT.
fn drawGpu(pane: *vt.Pane, context: *Self, width: c_int, height: c_int, trace: bool) Drawn {
    const start = if (trace) glib.getMonotonicTime() else 0;
    const pixels = pane.drawPrepared();
    const end = if (trace) glib.getMonotonicTime() else 0;
    return .{
        .source = glib.idleAddFull(glib.PRIORITY_HIGH_IDLE, finishGpu, context, null),
        .width = width,
        .height = height,
        .pixels = pixels,
        .start = start,
        .end = end,
    };
}

// GTK thread. Joining before removing the source also handles destruction
// while the worker is still drawing and hasn't posted its callback yet.
fn discardDrawing(self: *Self) void {
    if (self.drawing) |*job| {
        const result = job.await(self.replica.emulator.io);
        self.drawing = null;
        _ = glib.Source.remove(result.source);
        if (result.pixels) |pixels| self.replica.emulator.alloc.free(pixels) else |_| {}
        self.redraw = false;
    }
}

fn finishGpu(data: ?*anyopaque) callconv(.c) c_int {
    const self: *Self = @ptrCast(@alignCast(data orelse return 0));
    const result = self.drawing.?.await(self.replica.emulator.io);
    self.drawing = null;
    defer if (self.redraw) {
        self.redraw = false;
        self.scheduleFrame(.output);
    };
    if (self.trace_frames) {
        const now = glib.getMonotonicTime();
        std.debug.print("frame-trace pane={s} backend={t} draw_us={d} handoff_us={d} stale={} redraw={}\n", .{ self.block_id, backend, result.end - result.start, now - result.end, self.stale, self.redraw });
        // The renderer belongs to the worker until await returns.
        if (backend == .opengl) {
            const wake = self.pane.?.renderer.animationWake();
            std.debug.print("frame-trace pane={s} wake={s} due_us={?d}\n", .{ self.block_id, if (wake) |w| @tagName(w.kind) else "none", if (wake) |w| now + @as(i64, @intCast(w.delay_ms)) * 1000 else null });
        }
    }
    const pixels = result.pixels catch |err| {
        if (!self.render_failed) std.log.err("{t} draw failed: {t}", .{ backend, err });
        self.render_failed = true;
        return 0;
    };
    if (self.stale) {
        self.replica.emulator.alloc.free(pixels);
        return 0;
    }
    self.publish(result.width, result.height, pixels) catch |err| {
        if (!self.render_failed) std.log.err("{t} presentation failed: {t}", .{ backend, err });
        self.render_failed = true;
        return 0;
    };
    self.render_failed = false;
    return 0;
}

fn publish(self: *Self, w: c_int, h: c_int, pixels: []u8) !void {
    const alloc = self.replica.emulator.alloc;
    errdefer alloc.free(pixels);
    const texture = switch (backend) {
        .software => try renderer.memoryTextureFormat(alloc, w, h, pixels, .b8g8r8a8_premultiplied),
        .metal => try renderer.memoryTextureDisplayP3(alloc, w, h, pixels),
        .opengl => try renderer.memoryTexture(alloc, w, h, pixels),
    };
    defer texture.as(gobject.Object).unref();
    if (self.trace_frames) self.surface.trace_image = self.surface.trace_image_pending;
    self.surface.setTexture(texture, if (backend == .opengl) .bottom_left else .top_left);
    if (!self.has_frame) {
        self.has_frame = true;
        std.log.debug("Presented first terminal frame ({d}×{d})", .{ w, h });
    }
}

fn destroy(data: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(data orelse return));
    const alloc = self.replica.emulator.alloc;

    self.cancelFrame();
    self.discardDrawing();
    const gtk_context = releaseGtkContext();
    defer if (gtk_context) |ctx| ctx.makeCurrent();

    if (self.pane) |*p| p.deinit();

    self.replica.unref();
    alloc.free(self.session_id);
    alloc.free(self.block_id);
    alloc.destroy(self);
    views -= 1;

    if (views == 0) {
        if (gpu) |*instance| instance.deinit();
        gpu = null;
    }
}

const Chord = @import("../keymap.zig").Chord;

pub const MenuKeys = struct {
    const keymap = @import("../keymap.zig");
    matcher: keymap.Matcher = .{ .mode = "menu" },

    pub fn press(self: *MenuKeys, bindings: []const keymap.Binding, key: c_uint, mods: gdk.ModifierType) enum { pass, pending, exit } {
        const chord = chordFromKey(key, mods) orelse return .pass;
        return switch (self.matcher.match(bindings, chord)) {
            .command => |cmd| if (cmd == .input_cancel) .exit else .pass,
            .consumed => .pending,
            .pass => .pass,
        };
    }
};

pub const chordFromKey = @import("Shortcuts.zig").chordFromKey;

const KeyEvent = @import("../rex/root.zig").protocol.KeyEvent;

fn arrowEvent(keyval: c_uint, mods: gdk.ModifierType, buf: *[32]u8) ?KeyEvent {
    const key: []const u8 = switch (keyval) {
        gdk.KEY_Up, gdk.KEY_KP_Up => "arrow_up",
        gdk.KEY_Down, gdk.KEY_KP_Down => "arrow_down",
        gdk.KEY_Left, gdk.KEY_KP_Left => "arrow_left",
        gdk.KEY_Right, gdk.KEY_KP_Right => "arrow_right",
        else => return null,
    };
    const flags = std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{
        if (mods.shift_mask) "shift+" else "",
        if (mods.control_mask) "ctrl+" else "",
        if (mods.alt_mask) "alt+" else "",
        if (mods.super_mask or mods.meta_mask) "super+" else "",
    }) catch unreachable;
    return .{ .key = key, .mods = std.mem.trimEnd(u8, flags, "+") };
}

fn tabEvent(keyval: c_uint, mods: gdk.ModifierType) ?KeyEvent {
    switch (keyval) {
        gdk.KEY_Tab, gdk.KEY_KP_Tab, gdk.KEY_ISO_Left_Tab => {},
        else => return null,
    }
    const shift = mods.shift_mask or keyval == gdk.KEY_ISO_Left_Tab;
    return .{ .key = "tab", .mods = if (mods.control_mask)
        (if (shift) "shift+ctrl" else "ctrl")
    else if (shift) "shift" else "" };
}

fn onKeyPressed(
    controller: *gtk.EventControllerKey,
    keyval: c_uint,
    keycode: c_uint,
    modifiers: gdk.ModifierType,
    self: *Self,
) callconv(.c) c_int {
    if (!self.selected or self.closed) return 0;

    // Arrows have no printable text. Send named keys to Rex and stop them
    // bubbling to GtkWindow's default focus navigation.
    var arrow_mods: [32]u8 = undefined;
    if (arrowEvent(keyval, modifiers, &arrow_mods)) |event| return self.queueKey(event);

    switch (self.shortcuts.press(self.run_ctx.bindings, controller, keyval, keycode, modifiers)) {
        .pass => {},
        .consumed => return 1,
        .command => |cmd| {
            const root = self.asWidget().getRoot() orelse return 0;
            const win = gobject.ext.cast(MainWindow, root) orelse return 0;
            win.handleCommand(self, cmd) catch |err| std.log.warn("shortcut {s}: {s}", .{ @tagName(cmd), @errorName(err) });
            return 1;
        },
    }

    if (modifiers.alt_mask or modifiers.super_mask or modifiers.meta_mask) return 0;

    if (tabEvent(keyval, modifiers)) |event| return self.queueKey(event);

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

fn queueKey(self: *Self, event: KeyEvent) c_int {
    self.run_ctx.dispatch(.{ .session_id = self.session_id, .block_id = self.block_id }, .{ .send_key = event }) catch |err| {
        std.log.debug("could not queue terminal key: {s}", .{@errorName(err)});
        return 0;
    };

    return 1;
}

/// Execute a resolved command on the GTK thread, capturing the originating
/// pane before handing server operations off to the worker.
pub fn handlePaneCommand(self: *Self, win: *MainWindow, cmd: commands.Command) !void {
    const term = self.replica.emulator.terminal;

    const ctx = commands.Context{
        .session_id = self.session_id,
        .block_id = self.block_id,
        .window_id = try win.activeWindowId(),
        .columns = term.cols,
        .rows = term.rows,
    };

    switch (cmd) {
        .layout_cycle => (win.terminal_area orelse return error.NotReady).toggleScrolling(),
        .layout_center => (win.terminal_area orelse return error.NotReady).centerFocused(),
        .pane_resize, .layout_equalize => {
            const area = win.terminal_area orelse return error.NotReady;
            if (area.window.scrolling.enabled) area.resizeColumn(cmd) else try self.run_ctx.dispatch(ctx, cmd);
        },
        .pane_focus, .pane_select, .pane_move, .pane_swap => try win.navigatePane(ctx, cmd),

        .window_select => |target| try win.selectWindow(target),
        .session_select => |target| try win.selectSession(target),
        .session_toggle_last => try win.toggleLastSession(),
        .font_increase => |scope| try win.zoom(self, scope, 1),
        .font_decrease => |scope| try win.zoom(self, scope, -1),

        .prompt_window_rename,
        .prompt_session_rename,
        .prompt_pane_rename,
        .copy_mode_enter,
        => try @import("dialogs.zig").open(win, self, cmd),

        .clipboard_paste => {
            // Keep the originating view alive until GTK finishes reading the clipboard.
            _ = self.asWidget().as(gobject.Object).ref();
            self.asWidget().getClipboard().readTextAsync(null, pasteReady, self);
        },

        .clipboard_copy => {
            const alloc = self.replica.emulator.alloc;
            const text = try term.plainStringUnwrapped(alloc);
            defer alloc.free(text);
            const z = try alloc.dupeSentinel(u8, text, 0);
            defer alloc.free(z);
            self.asWidget().getClipboard().setText(z.ptr);
        },

        .input_send_key => |text| {
            const chord = Chord.parse(text) orelse return error.InvalidKey;
            if (chord.key != .character or chord.key.character > 127) return error.InvalidKey;
            const letter: u8 = @intCast(chord.key.character);
            var key = [_]u8{ 'k', 'e', 'y', '_', letter };
            const char = [_]u8{letter};
            try self.run_ctx.dispatch(ctx, .{ .send_key = .{
                .key = if (std.ascii.isLower(letter)) &key else "unidentified",
                .text = if (chord.ctrl) "" else &char,
                .mods = if (chord.ctrl) "ctrl" else "",
                .unshifted_codepoint = letter,
            } });
        },

        else => try self.run_ctx.dispatch(ctx, cmd),
    }
}

fn pasteReady(source: ?*gobject.Object, result: *@import("gio").AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const view: *Self = @ptrCast(@alignCast(data.?));
    defer view.asWidget().as(gobject.Object).unref();
    const clipboard = gobject.ext.cast(gdk.Clipboard, source orelse return) orelse return;
    const text = clipboard.readTextFinish(result, null) orelse return;
    defer glib.free(text);
    if (!view.selected or view.closed or view.asWidget().getRoot() == null) return;
    view.run_ctx.dispatch(.{ .session_id = view.session_id, .block_id = view.block_id }, .{ .input_send_text = std.mem.span(text) }) catch |err| std.log.warn("paste: {s}", .{@errorName(err)});
}

test "Tab and reverse Tab are named terminal events, not printable input" {
    const tab = tabEvent(gdk.KEY_Tab, .{}).?;
    try std.testing.expectEqualStrings("tab", tab.key);
    try std.testing.expectEqualStrings("", tab.text);
    try std.testing.expectEqualStrings("", tab.mods);
    try std.testing.expectEqualStrings("shift", tabEvent(gdk.KEY_ISO_Left_Tab, .{}).?.mods);
    try std.testing.expectEqualStrings("shift", tabEvent(gdk.KEY_Tab, .{ .shift_mask = true }).?.mods);
    try std.testing.expectEqualStrings("ctrl", tabEvent(gdk.KEY_KP_Tab, .{ .control_mask = true }).?.mods);
    try std.testing.expect(tabEvent(gdk.KEY_Return, .{}) == null);
}

test "arrows produce named terminal events without text" {
    var buf: [32]u8 = undefined;
    for ([_]c_uint{ gdk.KEY_Up, gdk.KEY_Down, gdk.KEY_Left, gdk.KEY_Right }, [_][]const u8{ "arrow_up", "arrow_down", "arrow_left", "arrow_right" }) |key, name| {
        const event = arrowEvent(key, .{}, &buf).?;
        try std.testing.expectEqualStrings(name, event.key);
        try std.testing.expectEqualStrings("", event.text);
        try std.testing.expectEqualStrings("", event.mods);
    }
    try std.testing.expectEqualStrings("ctrl", arrowEvent(gdk.KEY_KP_Left, .{ .control_mask = true }, &buf).?.mods);
}

test "a busy pane coalesces redraws and retires its pending completion before teardown" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var replica: Replica = .{ .emulator = try @import("../terminal/Emulator.zig").initPreview(io, alloc, .{ .cols = 12, .rows = 3 }) };
    defer replica.emulator.deinit();
    var view: Self = .{
        .surface = undefined,
        .trace_frames = false,
        .replica = &replica,
        .viewport = .{ 100, 60, 1 },
        .font_size = 10,
        .run_ctx = undefined,
        .session_id = "s",
        .block_id = "b",
    };
    const Fake = struct {
        fn complete() Drawn {
            return .{
                .source = glib.idleAdd(unexpectedCompletion, null),
                .width = 1,
                .height = 1,
                .pixels = std.testing.allocator.alloc(u8, 4),
                .start = 0,
                .end = 0,
            };
        }
        fn unexpectedCompletion(_: ?*anyopaque) callconv(.c) c_int {
            @panic("completion outlived its pane");
        }
    };
    view.drawing = try io.concurrent(Fake.complete, .{});
    defer view.discardDrawing();
    for (0..32) |_| view.scheduleFrame(.output);
    try std.testing.expect(view.redraw and view.frame_source == 0);
    view.setViewport(80, 40, 1);
    try std.testing.expect(view.stale and view.redraw);
    view.setSelected(false);
    view.discardDrawing();
    try std.testing.expect(view.drawing == null and !view.redraw);
}

test "split synchronized redraw cancels pending paint until the final chunk" {
    var replica: Replica = .{ .emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 12, .rows = 3 }) };
    defer replica.emulator.deinit();
    var view: Self = .{
        .surface = undefined,
        .trace_frames = false,
        .replica = &replica,
        .viewport = .{ 100, 60, 1 },
        .font_size = 10,
        .run_ctx = undefined,
        .session_id = "s",
        .block_id = "b",
    };
    defer view.cancelFrame();
    view.scheduleFrame(.focus);
    try std.testing.expect(view.frame_source != 0);
    replica.emulator.feed("\x1b[?2026hfirst");
    view.didFeed("\x1b[?2026hfirst");
    const timer = view.sync_timeout;
    try std.testing.expect(timer != 0 and view.frame_source == 0);
    replica.emulator.feed("\r\nsecond\x1b[?202");
    view.didFeed("\r\nsecond\x1b[?202");
    try std.testing.expect(view.sync_timeout == timer and view.frame_source == 0);
    replica.emulator.feed("6l");
    view.didFeed("6l");
    try std.testing.expect(view.sync_timeout == 0 and view.frame_source != 0);
    view.setSelected(false);
    try std.testing.expect(view.frame_source == 0);
}
