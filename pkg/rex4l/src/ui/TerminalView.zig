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
const Mouse = @import("../rex/protocol.zig").BlockMouse.Payload;
const CursorShader = @import("CursorShader.zig");
const CopyMode = @import("CopyMode.zig");
const RunCtx = @import("../RunCtx.zig");
const commands = @import("../command.zig");
const MainWindow = @import("application_window.zig").MainWindow;

const Self = @This();
// The border is already excluded from the allocated viewport. Use every
// whole cell inside it, with the same origin for PTY sizing and rendering.
pub const padding_x = 0;
pub const padding_y = 0;

// Panes share Ghostty's device and font grids, not their frame state.
var gpu: ?vt.Host = null;
var metal_bridge: ?renderer.MetalBridge = null;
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
allow_dmabuf: bool = false,
has_frame: bool = false,
selected: bool = true,
rendering: bool = true,
shortcuts: @import("Shortcuts.zig") = .{},
closed: bool = false,
replica: *Replica,
copy_mode: ?CopyMode = null,
pane: ?vt.Pane = null,
pane_scale: c_int = 0,
scroll_remainder: f64 = 0,
wheel_remainder: [2]f64 = .{ 0, 0 },
pressed_button: ?Mouse.Button = null,
cursor_shader: CursorShader.Effect = .off,
block_background_opacity: f64 = 1,
font_size: f32,
run_ctx: RunCtx,
session_id: @import("../SessionKey.zig"),
block_id: []const u8,

pub fn new(alloc: std.mem.Allocator, run_ctx: RunCtx, font: *const renderer.FontConfig, session_id: @import("../SessionKey.zig"), source: *const @import("../model/Block.zig")) !*Self {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    const session = try session_id.dupe(alloc);
    errdefer session.deinit(alloc);
    const block = try alloc.dupe(u8, source.id);
    errdefer alloc.free(block);

    if (gpu == null) {
        gpu = try vt.Host.init(alloc, font);
        if (backend == .metal and glib.getenv("REX4L_METAL_READBACK") == null) {
            if (gdk.Display.getDefault()) |display| {
                metal_bridge = renderer.MetalBridge.init(display) catch |err| blk: {
                    std.log.warn("Metal bridge unavailable: {t}; using readback", .{err});
                    break :blk null;
                };
            }
        }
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
    if (backend == .opengl) self.allow_dmabuf = renderer.dmabuf.supported(self.asWidget().getDisplay());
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

fn enterCopyMode(self: *Self, accent: [7]u8) !void {
    if (self.copy_mode != null) return;
    const parent = self.asWidget().getParent() orelse return error.NotReady;
    const panel = gobject.ext.cast(gtk.Overlay, parent) orelse return error.NotReady;
    self.copy_mode = try CopyMode.init(panel, &self.replica.emulator, self.run_ctx.bindings, accent);
    self.copy_mode.?.viewport.frozen.terminal.screens.active.dirty.selection = true;
    self.stale = true;
    self.scheduleFrame(.viewport);
}

fn leaveCopyMode(self: *Self) void {
    if (self.copy_mode) |*mode| mode.deinit() else return;
    self.copy_mode = null;
    // Invalidate cached cells even if no output arrived while frozen.
    self.replica.emulator.terminal.screens.active.dirty.selection = true;
    self.stale = true;
    self.scheduleFrame(.viewport);
}

fn copyKey(self: *Self, key: c_uint, mods: gdk.ModifierType) !void {
    const mode = &self.copy_mode.?;
    switch (try mode.press(key, mods)) {
        .handled => self.scheduleFrame(.viewport),
        .copy_keep => try mode.copy(),
        .copy_exit => {
            try mode.copy();
            self.leaveCopyMode();
        },
        .exit => self.leaveCopyMode(),
    }
}

pub fn didFeed(self: *Self, bytes: []const u8) void {
    if (self.copy_mode != null) return;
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

fn acceptsPointer(self: *const Self) bool {
    return !self.closed and self.selected and self.copy_mode == null;
}

pub fn pressMouse(self: *Self, button: c_uint, pos: [2]f64, mods: gdk.ModifierType) void {
    self.pressed_button = null;
    if (!self.acceptsPointer() or self.replica.emulator.terminal.flags.mouse_event == .none) return;
    const name: Mouse.Button = switch (button) {
        gdk.BUTTON_PRIMARY => .left,
        gdk.BUTTON_MIDDLE => .middle,
        gdk.BUTTON_SECONDARY => .right,
        else => return,
    };
    if (self.sendMouse(name, true, pos, mods)) self.pressed_button = name;
}

pub fn releaseMouse(self: *Self, pos: [2]f64, mods: gdk.ModifierType) void {
    // Pair only presses delivered to this pane, even if focus moved.
    const button = self.pressed_button orelse return;
    self.pressed_button = null;
    if (!self.acceptsPointer()) return;
    switch (self.replica.emulator.terminal.flags.mouse_event) {
        .none, .x10 => return, // X10 reports presses only.
        else => _ = self.sendMouse(button, false, pos, mods),
    }
}

fn sendMouse(self: *Self, button: Mouse.Button, pressed: bool, pos: [2]f64, mods: gdk.ModifierType) bool {
    const x, const y = self.pointerCell(pos);
    self.run_ctx.dispatch(.{ .session_id = self.session_id, .block_id = self.block_id }, .{ .send_mouse = .{
        .x = x,
        .y = y,
        .button = button,
        .action = if (pressed) .press else .release,
        .mods = pointerMods(mods),
    } }) catch |err| {
        std.log.debug("could not queue terminal click: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

fn pointerMods(mods: gdk.ModifierType) []const u8 {
    const flags = @as(u3, @intFromBool(mods.shift_mask)) | (@as(u3, @intFromBool(mods.control_mask)) << 1) | (@as(u3, @intFromBool(mods.alt_mask)) << 2);
    return ([_][]const u8{ "", "shift", "ctrl", "shift+ctrl", "alt", "shift+alt", "ctrl+alt", "shift+ctrl+alt" })[flags];
}

pub fn wantsWheel(self: *const Self, horizontal: bool) bool {
    if (!self.acceptsPointer()) return false;
    const term = self.replica.emulator.terminal;
    return term.flags.mouse_event != .none or
        (!horizontal and term.screens.active_key == .alternate and term.modes.get(.mouse_alternate_scroll));
}

pub fn sendWheel(self: *Self, delta: f64, horizontal: bool, smooth: bool, pos: [2]f64, mods: gdk.ModifierType) void {
    if (!std.math.isFinite(delta) or delta == 0) return;
    const term = self.replica.emulator.terminal;
    const axis: usize = if (horizontal) 0 else 1;
    const scale: f64 = @floatFromInt(self.viewport[2]);
    const remainder = &self.wheel_remainder[axis];
    if (delta * remainder.* < 0 or !smooth) remainder.* = 0;
    const distance = if (smooth) delta * scale / @as(f64, @floatFromInt(@max(1, self.cell[axis]))) else delta;
    const steps = remainder.* + distance;
    remainder.* = @rem(steps, 1);
    // Rex emits one mouse report per call regardless of magnitude. Limit
    // bursts from accelerated trackpads so typing can still enter the queue.
    const count: usize = @intFromFloat(@min(16, @abs(steps)));
    if (count == 0) return;
    if (term.flags.mouse_event == .none) {
        // DECSET 1007: alternate-screen apps without mouse tracking get arrows.
        for (0..count) |_| {
            if (self.queueKey(.{ .key = if (steps < 0) "arrow_up" else "arrow_down" }) == 0) break;
        }
        return;
    }
    const direction: i8 = if (steps < 0) -1 else 1;
    const x, const y = self.pointerCell(pos);
    const wheel: @import("../rex/protocol.zig").BlockWheel.Payload = .{
        .x = x,
        .y = y,
        .delta_x = if (horizontal) direction else 0,
        .delta_y = if (horizontal) 0 else direction,
        .mods = pointerMods(mods),
    };
    for (0..count) |_| {
        self.run_ctx.dispatch(.{ .session_id = self.session_id, .block_id = self.block_id }, .{ .send_wheel = wheel }) catch |err| {
            std.log.debug("could not queue terminal wheel: {s}", .{@errorName(err)});
            break;
        };
    }
}

fn pointerCell(self: *const Self, pos: [2]f64) [2]u16 {
    const term = self.replica.emulator.terminal;
    const scale: f64 = @floatFromInt(self.viewport[2]);
    return .{
        cellIndex(pos[0] * scale, self.cell[0], term.cols),
        cellIndex(pos[1] * scale, self.cell[1], term.rows),
    };
}

fn cellIndex(pixel: f64, extent: c_int, limit: u16) u16 {
    if (!std.math.isFinite(pixel)) return 0;
    const cell = pixel / @as(f64, @floatFromInt(@max(1, extent)));
    return @intFromFloat(std.math.clamp(cell, 0, @as(f64, @floatFromInt(limit -| 1))));
}

pub fn scrollHistory(self: *Self, dy: f64, smooth: bool) void {
    if (dy == 0 or !std.math.isFinite(dy)) return;
    const rows = if (smooth)
        dy * @as(f64, @floatFromInt(self.viewport[2])) / @as(f64, @floatFromInt(@max(1, self.cell[1])))
    else
        dy * 3;
    if (rows * self.scroll_remainder < 0) self.scroll_remainder = 0;
    const total = std.math.clamp(self.scroll_remainder + rows, -65535, 65535);
    const lines: isize = @intFromFloat(total);
    self.scroll_remainder = total - @trunc(total);
    if (lines == 0) return;
    if (self.copy_mode) |*mode| {
        const copy = &mode.viewport;
        copy.scroll(lines < 0, @abs(lines), false);
        copy.update(null) catch |err| std.log.warn("scroll selection: {s}", .{@errorName(err)});
    } else {
        self.replica.emulator.terminal.scrollViewport(.{ .delta = lines });
    }
    self.scheduleFrame(.viewport);
}

fn followInput(self: *Self) void {
    self.scroll_remainder = 0;
    const term = self.replica.emulator.terminal;
    if (self.copy_mode != null or term.screens.active.viewportIsBottom()) return;
    term.scrollViewport(.bottom);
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
    if (self.copy_mode == null and self.replica.emulator.terminal.modes.get(.synchronized_output)) {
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
        const next = try vt.Pane.initWithOpacity(&gpu.?, @intCast(scale), self.font_size, self.block_background_opacity);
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
    const copy = if (self.copy_mode) |*mode| &mode.viewport else null;
    const term = if (copy) |v| v.frozen.terminal else self.replica.emulator.terminal;
    self.pane.?.setCopyMode(if (copy) |v| v.cursor() else null, if (copy) |v| v.selection_colors else null);
    const focused = self.asWidget().hasFocus() != 0;
    if (backend != .software) {
        const pane = &self.pane.?;
        try pane.prepareFrame(term, @intCast(w), @intCast(h), @intCast(padding_x * scale), @intCast(padding_y * scale), focused);
        self.stale = false;
        // CPU cursor effects still require writable pixels.
        const transfer: Transfer = if (self.cursor_shader != .off) .readback else if (metal_bridge) |b| .{ .metal = b } else if (self.allow_dmabuf) .dmabuf else .readback;
        self.drawing = try self.replica.emulator.io.concurrent(drawGpu, .{ pane, self, w, h, self.trace_frames, transfer });
        return;
    }
    const pixels = try self.pane.?.frame(term, @intCast(w), @intCast(h), @intCast(padding_x * scale), @intCast(padding_y * scale), focused);
    try self.publish(w, h, pixels);
}

const Drawn = struct {
    source: c_uint,
    width: c_int,
    height: c_int,
    frame: anyerror!Frame,
    start: i64,
    end: i64,
};

const Transfer = union(enum) { readback, metal: renderer.MetalBridge, dmabuf };

const Frame = union(enum) {
    pixels: []u8,
    dmabuf: if (backend == .opengl) vt.Dmabuf else void,
    image: *renderer.MetalBridge.Image,

    fn discard(self: Frame, alloc: std.mem.Allocator) void {
        switch (self) {
            .pixels => |pixels| alloc.free(pixels),
            .dmabuf => |frame| if (backend == .opengl) frame.deinit() else unreachable,
            .image => |image| if (backend == .metal) renderer.MetalBridge.discard(image) else unreachable,
        }
    }
};

// Worker: only touch the prepared pane, never GTK objects or the live VT.
fn drawFrame(pane: *vt.Pane, transfer: Transfer) !Frame {
    if (backend == .opengl and transfer == .dmabuf) {
        return switch (try pane.drawOpenGL(true)) {
            .dmabuf => |frame| .{ .dmabuf = frame },
            .memory => |m| .{ .pixels = m.pixels },
        };
    }
    if (backend == .metal and transfer == .metal) {
        const b = transfer.metal;
        const target = try pane.drawMetal();
        if (b.copy(target.surface, @intCast(target.width), @intCast(target.height))) |image| return .{ .image = image };
        return .{ .pixels = try pane.readMetal(target) };
    }
    return .{ .pixels = try pane.drawPrepared() };
}

fn drawGpu(pane: *vt.Pane, context: *Self, width: c_int, height: c_int, trace: bool, transfer: Transfer) Drawn {
    const start = if (trace) glib.getMonotonicTime() else 0;
    const frame = drawFrame(pane, transfer);
    const end = if (trace) glib.getMonotonicTime() else 0;
    return .{
        .source = glib.idleAddFull(glib.PRIORITY_HIGH_IDLE, finishGpu, context, null),
        .width = width,
        .height = height,
        .frame = frame,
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
        if (result.frame) |frame| frame.discard(self.replica.emulator.alloc) else |_| {}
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
    const frame = result.frame catch |err| {
        if (!self.render_failed) std.log.err("{t} draw failed: {t}", .{ backend, err });
        self.render_failed = true;
        return 0;
    };
    if (self.stale) {
        frame.discard(self.replica.emulator.alloc);
        return 0;
    }
    self.publishFrame(result.width, result.height, frame) catch |err| {
        if (!self.render_failed) std.log.err("{t} presentation failed: {t}", .{ backend, err });
        self.render_failed = true;
        return 0;
    };
    self.render_failed = false;
    return 0;
}

fn publishFrame(self: *Self, w: c_int, h: c_int, frame: Frame) !void {
    switch (frame) {
        .pixels => |pixels| return self.publish(w, h, pixels),
        .dmabuf => |buffer| if (backend == .opengl) {
            const texture = renderer.dmabuf.texture(self.asWidget().getDisplay(), buffer) catch |err| {
                // finishGpu schedules this retry even if no more output arrives.
                self.allow_dmabuf = false;
                self.redraw = true;
                std.log.warn("DMA-BUF import failed ({t}); retrying with CPU readback", .{err});
                return;
            };
            defer texture.as(gobject.Object).unref();
            self.surface.setTexture(texture, .bottom_left);
            self.didPublish(w, h);
        } else unreachable,
        .image => |image| if (backend == .metal) {
            const texture = metal_bridge.?.texture(image, w, h);
            defer texture.as(gobject.Object).unref();
            self.surface.setTexture(texture, .top_left);
            self.didPublish(w, h);
        } else unreachable,
    }
}

fn publish(self: *Self, w: c_int, h: c_int, pixels: []u8) !void {
    const alloc = self.replica.emulator.alloc;
    errdefer alloc.free(pixels);
    if (self.cursor_shader != .off and self.asWidget().hasFocus() != 0) {
        const state = if (backend == .software) &self.pane.?.state else &self.pane.?.renderer.terminal_state;
        if (state.cursor.visible) {
            if (state.cursor.viewport) |pos| CursorShader.apply(self.cursor_shader, pixels, w, h, self.cell, pos.x, pos.y, backend == .opengl);
        }
    }
    switch (backend) {
        .metal => try self.surface.setMetalFrame(alloc, w, h, pixels),
        .opengl => try self.surface.setOpenGLFrame(alloc, w, h, pixels),
        .software => {
            const texture = try renderer.memoryTextureFormat(alloc, w, h, pixels, .b8g8r8a8_premultiplied);
            defer texture.as(gobject.Object).unref();
            self.surface.setTexture(texture, .top_left);
        },
    }
    self.didPublish(w, h);
}

fn didPublish(self: *Self, w: c_int, h: c_int) void {
    if (self.trace_frames) self.surface.trace_image = self.surface.trace_image_pending;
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

    if (self.copy_mode) |*mode| mode.deinit();
    self.replica.unref();
    self.session_id.deinit(alloc);
    alloc.free(self.block_id);
    alloc.destroy(self);
    views -= 1;

    if (views == 0) {
        if (backend == .metal) {
            if (metal_bridge) |bridge| bridge.deinit();
            metal_bridge = null;
        }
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

fn onKeyPressed(
    controller: *gtk.EventControllerKey,
    keyval: c_uint,
    keycode: c_uint,
    modifiers: gdk.ModifierType,
    self: *Self,
) callconv(.c) c_int {
    if (!self.selected or self.closed) return 0;
    // Consume even unbound keys before shortcuts or PTY input.
    if (self.copy_mode != null) {
        self.copyKey(keyval, modifiers) catch |err| {
            const root = self.asWidget().getRoot() orelse return 1;
            const win = gobject.ext.cast(MainWindow, root) orelse return 1;
            win.showError(err);
        };
        return 1;
    }

    const base = @import("Shortcuts.zig").baseKey(controller, keyval, keycode);
    switch (self.shortcuts.pressTranslated(self.run_ctx.bindings, base, keyval, modifiers)) {
        .pass => {},
        .consumed => return 1,
        .command => |cmd| {
            const root = self.asWidget().getRoot() orelse return 0;
            const win = gobject.ext.cast(MainWindow, root) orelse return 0;
            win.handleCommand(self, cmd) catch |err| std.log.warn("shortcut {s}: {s}", .{ @tagName(cmd), @errorName(err) });
            return 1;
        },
    }

    const macos = @import("builtin").os.tag == .macos;
    var translated = keyval;
    if (macos and modifiers.alt_mask) {
        // Option is terminal Alt, not a request for a symbol or dead key.
        var state = modifiers;
        state.alt_mask = false;
        if (self.asWidget().getDisplay().translateKey(keycode, state, 0, &translated, null, null, null) == 0) translated = base;
    }
    var buf: @import("TerminalKey.zig") = .{};
    const event = buf.encode(base, translated, modifiers, macos) orelse return 0;
    if (self.queueKey(event) == 0) return 0;
    self.followInput();
    if (self.asWidget().getRoot()) |root| {
        if (gobject.ext.cast(MainWindow, root)) |win| {
            if (win.terminal_area) |area| area.hidePointer();
        }
    }
    return 1;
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
        .pane_pick => (win.terminal_area orelse return error.NotReady).pickPane(),
        .layout_center => (win.terminal_area orelse return error.NotReady).centerFocused(),
        .pane_cycle_width => {
            const area = win.terminal_area orelse return error.NotReady;
            if (!area.window.scrolling.enabled) {
                self.shortcuts.matcher = .{};
                return;
            }
            area.window.scrolling.cycleWidth(area.window.focus_index);
            area.centerFocused();
        },
        .pane_resize, .layout_equalize => {
            const area = win.terminal_area orelse return error.NotReady;
            if (area.window.scrolling.enabled) area.resizeColumn(cmd) else try self.run_ctx.dispatch(ctx, cmd);
        },
        .pane_focus, .pane_select, .pane_toggle_last, .pane_move, .pane_swap => try win.navigatePane(ctx, cmd),

        .window_select => |target| try win.selectWindow(target),
        .session_select => |target| try win.selectSession(target),
        .session_toggle_last => try win.toggleLastSession(),
        .font_increase => |scope| try win.zoom(self, scope, 1),
        .font_decrease => |scope| try win.zoom(self, scope, -1),

        .prompt_window_rename,
        .prompt_session_rename,
        .prompt_pane_rename,
        => try @import("dialogs.zig").open(win, self, cmd),
        .copy_mode_enter => try self.enterCopyMode(win.appearance.status_line.accent),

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
    if (!view.selected or view.closed or view.copy_mode != null or view.asWidget().getRoot() == null) return;
    view.run_ctx.dispatch(.{ .session_id = view.session_id, .block_id = view.block_id }, .{ .input_send_text = std.mem.span(text) }) catch |err| {
        std.log.warn("paste: {s}", .{@errorName(err)});
        return;
    };
    view.followInput();
}

test "copy mode and search keep pane focus and consume keys without disabling the layout" {
    if (gtk.initCheck() == 0) return error.SkipZigTest;
    const keymap = @import("../keymap.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var replica: Replica = .{ .emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 12, .rows = 3 }) };
    defer replica.emulator.deinit();
    const window = gtk.Window.new();
    defer window.destroy();
    const panel = gtk.Overlay.new();
    window.setChild(panel.as(gtk.Widget));
    var view: Self = .{
        .surface = renderer.RenderSurface.new(),
        .trace_frames = false,
        .replica = &replica,
        .font_size = 10,
        .run_ctx = .{ .ptr = &replica, .enqueue = struct {
            fn unexpected(_: *anyopaque, _: commands.Context, _: commands.Command) RunCtx.RunCtxError!void {
                unreachable;
            }
        }.unexpected, .bindings = try keymap.resolve(arena.allocator(), keymap.request.defaults[0].bindings) },
        .session_id = .{ .session_id = "s" },
        .block_id = "b",
    };
    const pane = view.asWidget();
    pane.setFocusable(1);
    panel.setChild(pane);
    const keys = gtk.EventControllerKey.new();
    pane.addController(keys.as(gtk.EventController));
    _ = pane.grabFocus();
    try view.enterCopyMode("#ffb86c".*);
    defer view.leaveCopyMode();
    for ([_]c_uint{ gdk.KEY_F12, '/', 'j', 'k' }) |key| {
        try std.testing.expect(onKeyPressed(keys, key, 0, .{}, &view) == 1);
        try std.testing.expect(window.getFocus() == pane and pane.isSensitive() != 0);
    }
    try std.testing.expectEqualStrings("jk", view.copy_mode.?.input.items);
    _ = onKeyPressed(keys, gdk.KEY_Escape, 0, .{}, &view);
    try std.testing.expect(view.copy_mode.?.searching == null);
    _ = onKeyPressed(keys, gdk.KEY_c, 0, .{ .control_mask = true }, &view);
    try std.testing.expect(view.copy_mode == null and pane.getNextSibling() == null);
    try std.testing.expect(window.getFocus() == pane);
}

test "mouse reporting routes clicks and wheel input to the targeted pane" {
    const Sink = struct {
        count: usize = 0,
        last: commands.Command = undefined,
        fn enqueue(ptr: *anyopaque, ctx: commands.Context, cmd: commands.Command) RunCtx.RunCtxError!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (!std.mem.eql(u8, ctx.block_id.?, "hovered")) return error.MissingTarget;
            self.count += 1;
            self.last = cmd;
        }
    };
    var sink: Sink = .{};
    var replica: Replica = .{ .emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 12, .rows = 3 }) };
    defer replica.emulator.deinit();
    var view: Self = .{
        .surface = undefined,
        .trace_frames = false,
        .replica = &replica,
        .cell = .{ 16, 32 },
        .viewport = .{ 96, 48, 2 },
        .font_size = 10,
        .run_ctx = .{ .ptr = &sink, .enqueue = Sink.enqueue },
        .session_id = .{ .session_id = "s" },
        .block_id = "hovered",
    };
    try std.testing.expect(!view.wantsWheel(false));
    replica.emulator.feed("\x1b[?1049h\x1b[?1000h\x1b[?1003h\x1b[?1004h\x1b[?1006h");
    try std.testing.expect(view.wantsWheel(false) and view.wantsWheel(true));
    view.sendWheel(-8, false, true, .{ 35, 17 }, .{});
    try std.testing.expectEqual(0, sink.count);
    view.sendWheel(-8, false, true, .{ 35, 17 }, .{});
    try std.testing.expectEqual(1, sink.count);
    try std.testing.expectEqual(-1, sink.last.send_wheel.delta_y);
    try std.testing.expectEqual(4, sink.last.send_wheel.x);
    try std.testing.expectEqual(1, sink.last.send_wheel.y);
    view.sendWheel(1, false, false, .{ -1, 500 }, .{ .alt_mask = true });
    try std.testing.expectEqual(1, sink.last.send_wheel.delta_y);
    try std.testing.expectEqual(0, sink.last.send_wheel.x);
    try std.testing.expectEqual(2, sink.last.send_wheel.y);
    try std.testing.expectEqualStrings("alt", sink.last.send_wheel.mods);
    replica.emulator.feed("\x1b[?1006l\x1b[?1003l\x1b[?1000l\x1b[?1007h");
    try std.testing.expect(view.wantsWheel(false) and !view.wantsWheel(true));
    view.sendWheel(1, false, false, .{ 0, 0 }, .{});
    try std.testing.expectEqualStrings("arrow_down", sink.last.send_key.key);
    replica.emulator.feed("\x1b[?1007l");
    try std.testing.expect(!view.wantsWheel(false));
    replica.emulator.feed("\x1b[?1049l");
    try std.testing.expect(!view.wantsWheel(false));

    sink.count = 0;
    view.pressMouse(gdk.BUTTON_PRIMARY, .{ 35, 17 }, .{});
    replica.emulator.feed("\x1b[?1000h\x1b[?1006h");
    view.releaseMouse(.{ 35, 17 }, .{});
    try std.testing.expectEqual(0, sink.count); // No orphan release after a mode switch.
    view.pressMouse(gdk.BUTTON_PRIMARY, .{ 35, 17 }, .{ .control_mask = true });
    try std.testing.expectEqual(1, sink.count);
    try std.testing.expectEqual(.press, sink.last.send_mouse.action);
    try std.testing.expectEqual(.left, sink.last.send_mouse.button);
    try std.testing.expectEqualStrings("ctrl", sink.last.send_mouse.mods);
    try std.testing.expectEqual(4, sink.last.send_mouse.x);
    try std.testing.expectEqual(1, sink.last.send_mouse.y);
    view.releaseMouse(.{ 45, 17 }, .{});
    try std.testing.expectEqual(2, sink.count);
    try std.testing.expectEqual(.release, sink.last.send_mouse.action);
    try std.testing.expectEqual(5, sink.last.send_mouse.x);
    replica.emulator.feed("\x1b[?1000l\x1b[?9h");
    view.pressMouse(gdk.BUTTON_SECONDARY, .{ 0, 0 }, .{});
    view.releaseMouse(.{ 0, 0 }, .{});
    try std.testing.expectEqual(3, sink.count);
    try std.testing.expectEqual(.right, sink.last.send_mouse.button);
    try std.testing.expectEqual(.press, sink.last.send_mouse.action);
}

test "wheel and fractional trackpad scrolling use pane history and typing follows input" {
    var replica: Replica = .{ .emulator = try @import("../terminal/Emulator.zig").initPreview(std.testing.io, std.testing.allocator, .{ .cols = 12, .rows = 3 }) };
    defer replica.emulator.deinit();
    replica.emulator.feed("a\r\nb\r\nc\r\nd\r\ne\r\nf");
    var view: Self = .{
        .surface = undefined,
        .trace_frames = false,
        .replica = &replica,
        .cell = .{ 16, 32 },
        .viewport = .{ 0, 0, 2 },
        .font_size = 10,
        .run_ctx = undefined,
        .session_id = .{ .session_id = "s" },
        .block_id = "b",
    };
    const screen = replica.emulator.terminal.screens.active;
    view.scrollHistory(-8, true);
    try std.testing.expect(screen.viewportIsBottom());
    view.scrollHistory(-8, true);
    try std.testing.expect(!screen.viewportIsBottom());
    view.scrollHistory(1, false);
    try std.testing.expect(screen.viewportIsBottom());
    view.scrollHistory(-1, false);
    try std.testing.expect(!screen.viewportIsBottom());
    view.followInput();
    try std.testing.expect(screen.viewportIsBottom());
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
        .session_id = .{ .session_id = "s" },
        .block_id = "b",
    };
    const Fake = struct {
        fn complete() Drawn {
            return .{
                .source = glib.idleAdd(unexpectedCompletion, null),
                .width = 1,
                .height = 1,
                .frame = .{ .pixels = std.testing.allocator.alloc(u8, 4) catch unreachable },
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
        .session_id = .{ .session_id = "s" },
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
