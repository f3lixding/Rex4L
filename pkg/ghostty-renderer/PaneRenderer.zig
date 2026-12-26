//! Offscreen host for Ghostty's renderer; the terminal is borrowed from Rex.
const std = @import("std");
const metal = @import("builtin").os.tag == .macos;
const r = @import("renderer.zig");
const font = @import("font/main.zig");
const Config = @import("config/Config.zig");
const vt = @import("lib_vt.zig");
pub const Terminal = vt.Terminal;
pub const TerminalStream = vt.TerminalStream;
pub const globals = @import("global.zig");
pub const CursorStyle = vt.CursorStyle;
pub const Style = vt.Style;
pub const RenderState = vt.RenderState;
pub const snapshot = vt.snapshot;
pub const color = vt.color;
pub const apc = vt.apc;
pub const Dmabuf = r.OpenGL.Dmabuf;

pub const Host = struct {
    grids: font.SharedGridSet,
    device: *r.Device,
    config: Config,
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator, families: []const u8, settings: []const u8) !Host {
        const pool = if (metal) @import("objc").AutoreleasePool.init() else {};
        defer if (metal) pool.deinit();
        var grids = try font.SharedGridSet.init(alloc);
        errdefer grids.deinit();
        const device = try r.Device.init(alloc, .{});
        errdefer device.deinit(alloc);
        var config = try Config.default(alloc);
        errdefer config.deinit();
        var names = std.mem.splitScalar(u8, families, ',');
        while (names.next()) |name| {
            const family = std.mem.trim(u8, name, " \t");
            if (family.len == 0) continue;
            try config.@"font-family".parseCLI(config.arenaAlloc(), family);
        }
        var options = std.mem.tokenizeScalar(u8, settings, 0);
        while (options.next()) |entry| {
            const sep = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            const key = entry[0..sep];
            if (families.len != 0 and std.mem.eql(u8, key, "font-family")) continue;
            if (!std.mem.startsWith(u8, key, "font-") and !std.mem.startsWith(u8, key, "adjust-") and !std.mem.eql(u8, key, "freetype-load-flags")) continue;
            @import("cli/args.zig").parseIntoField(Config, config.arenaAlloc(), &config, key, entry[sep + 1 ..]) catch |err| {
                if (err == error.OutOfMemory) return err;
                std.log.warn("Ignoring invalid Ghostty setting {s}: {s}", .{ key, @errorName(err) });
            };
        }
        inline for (.{ "font-family-bold", "font-family-italic", "font-family-bold-italic" }) |key| {
            if (@field(config, key).list.items.len == 0) @field(config, key) = config.@"font-family";
        }
        return .{ .alloc = alloc, .grids = grids, .device = device, .config = config };
    }
    pub fn deinit(self: *Host) void {
        self.config.deinit();
        self.device.deinit(self.alloc);
        self.grids.deinit();
    }
};

pub const Pane = struct {
    host: *Host,
    key: font.SharedGridSet.Key,
    renderer: r.Renderer,
    mutex: std.Io.Mutex = .init,
    pub fn init(host: *Host, scale: u16, points: f32) !Pane {
        return initWithOpacity(host, scale, points, 1);
    }
    pub fn initWithOpacity(host: *Host, scale: u16, points: f32, background_opacity: f64) !Pane {
        const pool = if (metal) @import("objc").AutoreleasePool.init() else {};
        defer if (metal) pool.deinit();
        var fc = try font.SharedGridSet.DerivedConfig.init(host.alloc, &host.config);
        defer fc.deinit();
        const key, const grid = try host.grids.ref(&fc, .{ .points = points, .xdpi = scale * 96, .ydpi = scale * 96 });
        errdefer host.grids.deref(key);
        var config = try r.Renderer.DerivedConfig.init(host.alloc, &host.config);
        errdefer config.deinit();
        config.background_opacity = background_opacity;
        config.background_opacity_cells = false;
        const renderer = try r.Renderer.init(host.alloc, .{ .config = config, .device = host.device, .font_grid = grid, .size = .{ .screen = .{ .width = 1, .height = 1 }, .cell = .{ .width = grid.metrics.cell_width, .height = grid.metrics.cell_height }, .padding = .{} } });
        return .{ .host = host, .key = key, .renderer = renderer };
    }
    pub fn deinit(self: *Pane) void {
        if (!metal) self.renderer.api.enterContext() catch unreachable;
        self.renderer.threadExit();
        self.renderer.deinit();
        self.host.grids.deref(self.key);
    }

    pub fn setCopyMode(self: *Pane, pos: ?RenderState.Cursor.Viewport, colors: ?[2]color.RGB) void {
        self.renderer.copy_cursor = pos;
        if (colors) |c| {
            self.renderer.config.selection_background = .{ .color = .{ .r = c[0].r, .g = c[0].g, .b = c[0].b } };
            self.renderer.config.selection_foreground = .{ .color = .{ .r = c[1].r, .g = c[1].g, .b = c[1].b } };
        } else {
            self.renderer.config.selection_background = self.host.config.@"selection-background";
            self.renderer.config.selection_foreground = self.host.config.@"selection-foreground";
        }
    }

    pub fn frame(self: *Pane, terminal: *Terminal, width: u32, height: u32, pad_x: u32, pad_y: u32, focused: bool) ![]u8 {
        try self.prepareFrame(terminal, width, height, pad_x, pad_y, focused);
        return self.drawPrepared();
    }

    /// Snapshot the borrowed terminal on its owner thread. A GPU worker may
    /// then draw the prepared state with exclusive access to this pane.
    pub fn prepareFrame(self: *Pane, terminal: *Terminal, width: u32, height: u32, pad_x: u32, pad_y: u32, focused: bool) !void {
        const pool = if (metal) @import("objc").AutoreleasePool.init() else {};
        defer if (metal) pool.deinit();
        // setScreenSize updates the GL viewport. Unbind even on error so
        // the next draw can acquire this pane's context on a different thread.
        if (!metal) try self.renderer.api.enterContext();
        defer if (!metal) self.renderer.api.threadExit();
        if (metal) {
            if (width == 0 or height == 0) return error.EmptyMetalTarget;
            self.renderer.api.viewport = .{ .width = width, .height = height };
            self.renderer.api.completed = null;
        }
        var size = self.renderer.size;
        size.screen = .{ .width = width, .height = height };
        size.padding = .{ .left = pad_x, .right = pad_x, .top = pad_y, .bottom = pad_y };
        self.renderer.setScreenSize(size);
        if (self.renderer.focused != focused) try self.renderer.setFocus(focused);
        var state: r.State = .{ .mutex = &self.mutex, .terminal = terminal };
        try self.renderer.updateFrame(&state, true);
    }

    /// Borrowed until the next draw or pane destruction.
    pub fn drawMetal(self: *Pane) !r.Metal.Target {
        const pool = @import("objc").AutoreleasePool.init();
        defer pool.deinit();
        try self.renderer.drawFrame(true);
        const target = self.renderer.api.completed orelse return error.NoCompletedFrame;
        defer self.renderer.api.completed = null;
        const viewport = self.renderer.api.viewport;
        if (target.width != viewport.width or target.height != viewport.height) return error.UnexpectedFrameSize;
        return target;
    }

    pub fn readMetal(self: *Pane, target: r.Metal.Target) ![]u8 {
        return r.Metal.copyPixels(self.host.alloc, target);
    }

    pub fn drawOpenGL(self: *Pane, allow_dmabuf: bool) !r.OpenGL.ExportedFrame {
        try self.renderer.api.enterContext();
        defer self.renderer.api.threadExit();
        self.renderer.setPresentationHealth(if (allow_dmabuf) .healthy else .unhealthy);
        try self.renderer.drawFrame(true);
        return self.renderer.takeFrame() orelse return error.NoCompletedFrame;
    }

    pub fn drawPrepared(self: *Pane) ![]u8 {
        if (metal) return self.readMetal(try self.drawMetal());
        const output = try self.drawOpenGL(false);
        return switch (output) {
            .memory => |m| m.pixels,
            .dmabuf => {
                output.deinit();
                return error.UnexpectedFrameFormat;
            },
        };
    }
};
