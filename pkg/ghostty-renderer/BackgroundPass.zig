//! GTK embedding adapter for Ghostty's upstream OpenGL cell shaders.
const std = @import("std");
const vt = @import("ghostty-vt");
const FontAtlas = @import("FontAtlas.zig");
const cursor = @import("src/cursor.zig");

const shader_dir = "upstream/renderer/shaders/glsl/";
const vertex = @embedFile(shader_dir ++ "full_screen.v.glsl");
const fragment = @embedFile(shader_dir ++ "bg_color.f.glsl");
const include = "#include \"common.glsl\"\n";
const fragment_expanded = expand(fragment);
const cells_fragment = expand(@embedFile(shader_dir ++ "cell_bg.f.glsl"));
const text_vertex = expand(@embedFile(shader_dir ++ "cell_text.v.glsl"));
const text_fragment = expand(@embedFile(shader_dir ++ "cell_text.f.glsl"));

fn expand(comptime source: []const u8) [:0]const u8 {
    if (!std.mem.startsWith(u8, source, include)) @compileError("Ghostty shader include changed");
    return @embedFile(shader_dir ++ "common.glsl") ++ "\n" ++ source[include.len..] ++ "\x00"[0..0 :0];
}

const Handle = ?*anyopaque;
const Bool = c_uint;
const Egl = struct {
    eglGetPlatformDisplay: *const fn (c_uint, Handle, ?[*]const isize) callconv(.c) Handle,
    eglInitialize: *const fn (Handle, ?*c_int, ?*c_int) callconv(.c) Bool,
    eglTerminate: *const fn (Handle) callconv(.c) Bool,
    eglBindAPI: *const fn (c_uint) callconv(.c) Bool,
    eglChooseConfig: *const fn (Handle, [*]const c_int, *Handle, c_int, *c_int) callconv(.c) Bool,
    eglCreatePbufferSurface: *const fn (Handle, Handle, [*]const c_int) callconv(.c) Handle,
    eglDestroySurface: *const fn (Handle, Handle) callconv(.c) Bool,
    eglCreateContext: *const fn (Handle, Handle, Handle, [*]const c_int) callconv(.c) Handle,
    eglDestroyContext: *const fn (Handle, Handle) callconv(.c) Bool,
    eglMakeCurrent: *const fn (Handle, Handle, Handle, Handle) callconv(.c) Bool,
    eglGetProcAddress: *const fn ([*:0]const u8) callconv(.c) ?*const anyopaque,
};

const Gl = struct {
    glCreateShader: *const fn (c_uint) callconv(.c) c_uint,
    glShaderSource: *const fn (c_uint, c_int, *const [*:0]const u8, ?*const c_int) callconv(.c) void,
    glCompileShader: *const fn (c_uint) callconv(.c) void,
    glGetShaderiv: *const fn (c_uint, c_uint, *c_int) callconv(.c) void,
    glGetShaderInfoLog: *const fn (c_uint, c_int, *c_int, [*]u8) callconv(.c) void,
    glDeleteShader: *const fn (c_uint) callconv(.c) void,
    glCreateProgram: *const fn () callconv(.c) c_uint,
    glAttachShader: *const fn (c_uint, c_uint) callconv(.c) void,
    glLinkProgram: *const fn (c_uint) callconv(.c) void,
    glGetProgramiv: *const fn (c_uint, c_uint, *c_int) callconv(.c) void,
    glDeleteProgram: *const fn (c_uint) callconv(.c) void,
    glUseProgram: *const fn (c_uint) callconv(.c) void,
    glGenVertexArrays: *const fn (c_int, *c_uint) callconv(.c) void,
    glBindVertexArray: *const fn (c_uint) callconv(.c) void,
    glDeleteVertexArrays: *const fn (c_int, *const c_uint) callconv(.c) void,
    glGenBuffers: *const fn (c_int, *c_uint) callconv(.c) void,
    glBindBuffer: *const fn (c_uint, c_uint) callconv(.c) void,
    glBufferData: *const fn (c_uint, isize, *const anyopaque, c_uint) callconv(.c) void,
    glBindBufferBase: *const fn (c_uint, c_uint, c_uint) callconv(.c) void,
    glDeleteBuffers: *const fn (c_int, *const c_uint) callconv(.c) void,
    glViewport: *const fn (c_int, c_int, c_int, c_int) callconv(.c) void,
    glDrawArrays: *const fn (c_uint, c_int, c_int) callconv(.c) void,
    glReadPixels: *const fn (c_int, c_int, c_int, c_int, c_uint, c_uint, [*]u8) callconv(.c) void,
    glGetError: *const fn () callconv(.c) c_uint,
    glGenTextures: *const fn (c_int, *c_uint) callconv(.c) void,
    glDeleteTextures: *const fn (c_int, *const c_uint) callconv(.c) void,
    glBindTexture: *const fn (c_uint, c_uint) callconv(.c) void,
    glTexParameteri: *const fn (c_uint, c_uint, c_int) callconv(.c) void,
    glPixelStorei: *const fn (c_uint, c_int) callconv(.c) void,
    glTexImage2D: *const fn (c_uint, c_int, c_int, c_int, c_int, c_int, c_uint, c_uint, [*]const u8) callconv(.c) void,
    glEnable: *const fn (c_uint) callconv(.c) void,
    glBlendFunc: *const fn (c_uint, c_uint) callconv(.c) void,
    glEnableVertexAttribArray: *const fn (c_uint) callconv(.c) void,
    glVertexAttribIPointer: *const fn (c_uint, c_int, c_uint, c_int, ?*const anyopaque) callconv(.c) void,
    glVertexAttribDivisor: *const fn (c_uint, c_uint) callconv(.c) void,
    glDrawArraysInstanced: *const fn (c_uint, c_int, c_int, c_int) callconv(.c) void,
};

// Matches the std140 Globals block in common.glsl. This pass only reads the
// background and flags, but the shared block still requires the other slots.
const Uniforms = extern struct {
    projection_matrix: [4][4]f32 align(16) = @splat(@splat(0)),
    screen_size: [2]f32 align(8) = @splat(0),
    cell_size: [2]f32 align(8) = @splat(0),
    grid_size: u32 = 0,
    grid_padding: [4]f32 align(16) = @splat(0),
    padding_extend: u32 = 0,
    min_contrast: f32 = 0,
    cursor_pos: u32 = 0xffffffff,
    cursor_color: u32 = 0,
    bg_color: u32,
    flags: u32 = 0,
};
comptime {
    std.debug.assert(@offsetOf(Uniforms, "bg_color") == 128);
    std.debug.assert(@sizeOf(Uniforms) == 144);
}

fn compile(gl: Gl, kind: c_uint, source: [*:0]const u8) !c_uint {
    const shader = gl.glCreateShader(kind);
    if (shader == 0) return error.ShaderCreationFailed;
    errdefer gl.glDeleteShader(shader);
    gl.glShaderSource(shader, 1, &source, null);
    gl.glCompileShader(shader);
    var status: c_int = 0;
    gl.glGetShaderiv(shader, 0x8b81, &status); // GL_COMPILE_STATUS
    if (status == 0) {
        var buffer: [2048]u8 = undefined;
        var len: c_int = 0;
        gl.glGetShaderInfoLog(shader, buffer.len, &len, &buffer);
        std.log.warn("Ghostty shader: {s}", .{buffer[0..@intCast(len)]});
        return error.ShaderCompilationFailed;
    }
    return shader;
}

pub const Layout = struct {
    cell_width: c_int,
    cell_height: c_int,
    padding_x: c_int,
    padding_y: c_int,
    scale: c_int,
    focused: bool,
};

pub const Renderer = struct {
    alloc: std.mem.Allocator,
    lib: std.DynLib,
    egl: Egl,
    gl: Gl,
    display: Handle,
    config: Handle,
    context: Handle,
    pbuffer: Handle,
    extent: [2]c_int = .{ 1, 1 },
    program: c_uint,
    cells_program: c_uint,
    text_program: c_uint,
    texture: c_uint,
    uploaded: usize = 0,
    font: FontAtlas,

    /// All methods must run on the same thread, with no other EGL context current.
    pub fn init(alloc: std.mem.Allocator) !Renderer {
        var lib = try std.DynLib.open("libEGL.so.1");
        errdefer lib.close();
        var egl: Egl = undefined;
        inline for (@typeInfo(Egl).@"struct".field_names, @typeInfo(Egl).@"struct".field_types) |name, T| {
            @field(egl, name) = lib.lookup(T, name) orelse return error.MissingEglProcedure;
        }
        const display = egl.eglGetPlatformDisplay(0x31dd, null, null) orelse return error.NoHeadlessDisplay; // EGL_PLATFORM_SURFACELESS_MESA
        if (egl.eglInitialize(display, null, null) == 0) return error.NoHeadlessDisplay;
        errdefer _ = egl.eglTerminate(display);
        if (egl.eglBindAPI(0x30a2) == 0) return error.OpenGlNotAvailable; // EGL_OPENGL_API
        const none = 0x3038;
        var config: Handle = null;
        var config_count: c_int = 0;
        const config_attrs = [_]c_int{ 0x3033, 1, 0x3040, 8, 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, none };
        if (egl.eglChooseConfig(display, &config_attrs, &config, 1, &config_count) == 0 or config_count != 1) return error.NoPbufferConfig;
        const pbuffer = egl.eglCreatePbufferSurface(display, config, &.{ 0x3057, 1, 0x3056, 1, none }) orelse return error.PbufferCreationFailed;
        errdefer _ = egl.eglDestroySurface(display, pbuffer);
        const context = egl.eglCreateContext(display, config, null, &.{ 0x3098, 4, 0x30fb, 3, 0x30fd, 1, none }) orelse return error.OpenGlContextCreationFailed;
        errdefer _ = egl.eglDestroyContext(display, context);
        if (egl.eglMakeCurrent(display, pbuffer, pbuffer, context) == 0) return error.MakeCurrentFailed;
        defer _ = egl.eglMakeCurrent(display, null, null, null);

        var gl: Gl = undefined;
        inline for (@typeInfo(Gl).@"struct".field_names) |name| {
            @field(gl, name) = @ptrCast(egl.eglGetProcAddress(name) orelse return error.MissingGlProcedure);
        }
        const vs = try compile(gl, 0x8b31, vertex);
        defer gl.glDeleteShader(vs);
        const program = try link(gl, vs, fragment_expanded);
        const cells_program = try link(gl, vs, cells_fragment);
        const text_vs = try compile(gl, 0x8b31, text_vertex);
        defer gl.glDeleteShader(text_vs);
        const text_program = try link(gl, text_vs, text_fragment);
        const font = try FontAtlas.init(alloc);
        var texture: c_uint = 0;
        gl.glGenTextures(1, &texture);
        return .{ .alloc = alloc, .lib = lib, .egl = egl, .gl = gl, .display = display, .config = config, .context = context, .pbuffer = pbuffer, .program = program, .cells_program = cells_program, .text_program = text_program, .texture = texture, .font = font };
    }

    pub fn deinit(self: *Renderer) void {
        self.font.deinit();
        _ = self.egl.eglDestroyContext(self.display, self.context);
        _ = self.egl.eglDestroySurface(self.display, self.pbuffer);
        _ = self.egl.eglTerminate(self.display);
        self.lib.close();
    }

    /// Produce caller-owned top-down premultiplied RGBA pixels.
    pub fn render(self: *Renderer, alloc: std.mem.Allocator, state: *const vt.RenderState, width: c_int, height: c_int, layout: ?Layout) ![]u8 {
        if (width <= 0 or height <= 0 or state.cols == 0 or state.rows == 0) return error.InvalidFrameSize;
        if (layout) |l| if (l.cell_width <= 0 or l.cell_height <= 0 or l.scale <= 0) return error.InvalidFrameSize;
        const len = try std.math.mul(usize, try std.math.mul(usize, @intCast(width), @intCast(height)), 4);
        const egl = self.egl;
        const display = self.display;
        if (!std.meta.eql(self.extent, [2]c_int{ width, height })) {
            const next = egl.eglCreatePbufferSurface(display, self.config, &.{ 0x3057, width, 0x3056, height, 0x3038 }) orelse return error.PbufferCreationFailed;
            _ = egl.eglDestroySurface(display, self.pbuffer);
            self.pbuffer = next;
            self.extent = .{ width, height };
        }
        if (egl.eglMakeCurrent(display, self.pbuffer, self.pbuffer, self.context) == 0) return error.MakeCurrentFailed;
        defer _ = egl.eglMakeCurrent(display, null, null, null);
        const gl = self.gl;
        var vao: c_uint = 0;
        gl.glGenVertexArrays(1, &vao);
        defer gl.glDeleteVertexArrays(1, &vao);
        gl.glBindVertexArray(vao);
        const color = state.colors.background;
        var uniforms: Uniforms = .{
            .bg_color = pack(color),
            .cell_size = .{
                @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(state.cols)),
                @as(f32, @floatFromInt(height)) / @as(f32, @floatFromInt(state.rows)),
            },
            .grid_size = @as(u32, state.cols) | (@as(u32, state.rows) << 16),
        };
        if (layout) |l| {
            const w: f32 = @floatFromInt(width);
            const h: f32 = @floatFromInt(height);
            uniforms.cell_size = .{ @floatFromInt(l.cell_width), @floatFromInt(l.cell_height) };
            uniforms.grid_padding = .{ @floatFromInt(l.padding_y), 0, 0, @floatFromInt(l.padding_x) };
            uniforms.projection_matrix = .{
                .{ 2 / w, 0, 0, 0 },                                                                    .{ 0, -2 / h, 0, 0 }, .{ 0, 0, 1, 0 },
                .{ -1 + 2 * uniforms.grid_padding[3] / w, 1 - 2 * uniforms.grid_padding[0] / h, 0, 1 },
            };
        }
        var ubo: c_uint = 0;
        gl.glGenBuffers(1, &ubo);
        defer gl.glDeleteBuffers(1, &ubo);
        const uniform_buffer = 0x8a11;
        gl.glBindBuffer(uniform_buffer, ubo);
        gl.glBufferData(uniform_buffer, @sizeOf(Uniforms), &uniforms, 0x88e4);
        gl.glBindBufferBase(uniform_buffer, 1, ubo);
        const cursor_style = if (layout) |l| cursor.style(state, .{ .focused = l.focused, .blink_visible = true }) else null;
        const grid = try alloc.alloc(u32, @as(usize, state.rows) * @as(usize, state.cols));
        defer alloc.free(grid);
        @memset(grid, pack(color));
        for (state.row_data.items(.cells), 0..) |row, y| {
            if (y >= state.rows) break;
            for (0..@min(row.len, state.cols)) |x| {
                const cell = row.get(x);
                const style: vt.Style = if (cell.raw.hasStyling()) cell.style else .{};
                const block_cursor = cursor_style == .block and if (state.cursor.viewport) |v| v.x == x and v.y == y else false;
                const bg = if (block_cursor) state.colors.cursor orelse state.colors.foreground else if (style.flags.inverse)
                    style.fg(.{ .default = state.colors.foreground, .palette = &state.colors.palette })
                else
                    style.bg(&cell.raw, &state.colors.palette) orelse color;
                grid[y * state.cols + x] = pack(bg);
            }
        }
        var ssbo: c_uint = 0;
        gl.glGenBuffers(1, &ssbo);
        defer gl.glDeleteBuffers(1, &ssbo);
        const storage_buffer = 0x90d2;
        gl.glBindBuffer(storage_buffer, ssbo);
        gl.glBufferData(storage_buffer, @intCast(grid.len * @sizeOf(u32)), grid.ptr, 0x88e4);
        gl.glBindBufferBase(storage_buffer, 1, ssbo);

        gl.glViewport(0, 0, width, height);
        gl.glUseProgram(self.program);
        gl.glDrawArrays(4, 0, 3); // GL_TRIANGLES
        gl.glEnable(0x0be2); // GL_BLEND
        gl.glBlendFunc(1, 0x0303); // premultiplied alpha
        gl.glUseProgram(self.cells_program);
        gl.glDrawArrays(4, 0, 3);
        if (layout) |l| try drawText(self, alloc, state, width, height, l);

        const rgba = try alloc.alloc(u8, len);
        errdefer alloc.free(rgba);
        gl.glReadPixels(0, 0, width, height, 0x1908, 0x1401, rgba.ptr);
        if (gl.glGetError() != 0) return error.OpenGlDrawFailed;
        const stride = @as(usize, @intCast(width)) * 4;
        for (0..@as(usize, @intCast(height)) / 2) |y| {
            const top = rgba[y * stride ..][0..stride];
            const bottom = rgba[rgba.len - (y + 1) * stride ..][0..stride];
            for (top, bottom) |*a, *b| std.mem.swap(u8, a, b);
        }
        return rgba;
    }
};

const Glyph = extern struct {
    position: [2]u32,
    size: [2]u32,
    bearings: [2]i32,
    grid: [2]u32,
    color: [4]u32,
    atlas: u32 = 0,
    flags: u32 = 0,
};

fn drawText(self: *Renderer, alloc: std.mem.Allocator, state: *const vt.RenderState, width: c_int, height: c_int, l: Layout) !void {
    const gl = self.gl;
    const cols = @min(@as(c_int, state.cols), @divTrunc(@max(0, width - l.padding_x) + l.cell_width - 1, l.cell_width));
    const rows = @min(@as(c_int, state.rows), @divTrunc(@max(0, height - l.padding_y) + l.cell_height - 1, l.cell_height));
    if (cols == 0 or rows == 0) return;
    var glyphs: std.ArrayList(Glyph) = .empty;
    defer glyphs.deinit(alloc);
    const font_size: u32 = @intCast(14 * l.scale);
    const cursor_style = cursor.style(state, .{ .focused = l.focused, .blink_visible = true });
    for (state.row_data.items(.cells), 0..) |row, y| {
        if (y >= rows) break;
        for (0..@min(row.len, @as(usize, @intCast(cols)))) |x| {
            const cell = row.get(x);
            const style: vt.Style = if (cell.raw.hasStyling()) cell.style else .{};
            const cp = cell.raw.codepoint();
            const coords: [2]u32 = .{ @intCast(x), @intCast(y) };
            const here = if (state.cursor.viewport) |v| v.x == x and v.y == y else false;
            const shape = if (here) cursor_style else null;
            if (cp == 0 and shape == null and style.flags.underline == .none and !style.flags.strikethrough) continue;
            const fg = if (shape == .block) state.colors.background else if (style.flags.inverse)
                style.bg(&cell.raw, &state.colors.palette) orelse state.colors.background
            else
                style.fg(.{ .default = state.colors.foreground, .palette = &state.colors.palette });
            const alpha: u32 = if (style.flags.faint) 140 else 255;
            if (cp != 0 and cp != ' ' and !style.flags.invisible) {
                const face: u32 = @as(u32, @intFromBool(style.flags.bold)) | (@as(u32, @intFromBool(style.flags.italic)) << 1);
                const rest = if (cell.raw.content_tag == .codepoint_grapheme) cell.grapheme else &.{};
                var cp_storage: [32]u32 = undefined;
                const cps = if (rest.len < cp_storage.len) cp_storage[0 .. rest.len + 1] else try alloc.alloc(u32, rest.len + 1);
                defer if (rest.len >= cp_storage.len) alloc.free(cps);
                cps[0] = cp;
                for (rest, cps[1..]) |point, *out| out.* = point;
                var shaped: [128]FontAtlas.Shaped = undefined;
                var pen: i32 = 0;
                for (self.font.shape(face, font_size, cps, &shaped)) |entry| {
                    if (try self.font.glyph(face, font_size, entry.id)) |g| {
                        try glyphs.append(alloc, .{
                            .position = .{ g.region.x, g.region.y },
                            .size = .{ g.region.width, g.region.height },
                            .bearings = .{ g.left + @divTrunc(pen + entry.offset_x, 64), l.cell_height - 14 * l.scale + g.top + @divTrunc(entry.offset_y, 64) },
                            .grid = coords,
                            .color = .{ fg.r, fg.g, fg.b, alpha },
                        });
                    }
                    pen += entry.advance_x;
                }
            }
            if (shape) |s| {
                const c = state.colors.cursor orelse state.colors.foreground;
                const w: u32 = @intCast(if (s == .bar) l.scale else l.cell_width);
                const h: u32 = @intCast(if (s == .underline) l.scale else l.cell_height);
                if (s != .block) try appendMask(self, alloc, &glyphs, coords, w, h, if (s == .bar or s == .underline) 0 else @intCast(l.scale), if (s == .underline) l.scale else l.cell_height, c, 255);
            }
            if (!style.flags.invisible and style.flags.underline != .none)
                try appendMask(self, alloc, &glyphs, coords, @intCast(l.cell_width), @intCast(l.scale), 0, 2 * l.scale, fg, alpha);
            if (!style.flags.invisible and style.flags.strikethrough)
                try appendMask(self, alloc, &glyphs, coords, @intCast(l.cell_width), @intCast(l.scale), 0, @divTrunc(l.cell_height, 2), fg, alpha);
        }
    }
    if (glyphs.items.len == 0) return;
    const rect_texture = 0x84f5;
    gl.glBindTexture(rect_texture, self.texture);
    const modified = self.font.atlas.modified.load(.monotonic);
    if (self.uploaded != modified) {
        gl.glTexParameteri(rect_texture, 0x2800, 0x2600);
        gl.glTexParameteri(rect_texture, 0x2801, 0x2600);
        gl.glPixelStorei(0x0cf5, 1);
        const size: c_int = @intCast(self.font.atlas.size);
        gl.glTexImage2D(rect_texture, 0, 0x8229, size, size, 0, 0x1903, 0x1401, self.font.atlas.data.ptr);
        self.uploaded = modified;
    }
    gl.glUseProgram(self.text_program);
    var instances: c_uint = 0;
    gl.glGenBuffers(1, &instances);
    defer gl.glDeleteBuffers(1, &instances);
    gl.glBindBuffer(0x8892, instances);
    gl.glBufferData(0x8892, @intCast(glyphs.items.len * @sizeOf(Glyph)), glyphs.items.ptr, 0x88e0);
    inline for (.{ "position", "size", "bearings", "grid", "color", "atlas", "flags" }, .{ 2, 2, 2, 2, 4, 1, 1 }, 0..) |field, channels, i| {
        const offset = @offsetOf(Glyph, field);
        gl.glEnableVertexAttribArray(i);
        gl.glVertexAttribIPointer(i, channels, if (i == 2) 0x1404 else 0x1405, @sizeOf(Glyph), if (offset == 0) null else @ptrFromInt(offset));
        gl.glVertexAttribDivisor(i, 1);
    }
    gl.glDrawArraysInstanced(5, 0, 4, @intCast(glyphs.items.len));
}

fn appendMask(self: *Renderer, alloc: std.mem.Allocator, glyphs: *std.ArrayList(Glyph), coords: [2]u32, width: u32, height: u32, border: u32, bearing: i32, color: vt.color.RGB, alpha: u32) !void {
    const region = try self.font.mask(width, height, border);
    try glyphs.append(alloc, .{
        .position = .{ region.x, region.y },
        .size = .{ width, height },
        .bearings = .{ 0, bearing },
        .grid = coords,
        .color = .{ color.r, color.g, color.b, alpha },
    });
}

fn pack(color: vt.color.RGB) u32 {
    return @as(u32, color.r) | (@as(u32, color.g) << 8) | (@as(u32, color.b) << 16) | 0xff000000;
}

fn link(gl: Gl, vs: c_uint, source: [:0]const u8) !c_uint {
    const fs = try compile(gl, 0x8b30, source);
    defer gl.glDeleteShader(fs);
    const program = gl.glCreateProgram();
    if (program == 0) return error.ProgramCreationFailed;
    errdefer gl.glDeleteProgram(program);
    gl.glAttachShader(program, vs);
    gl.glAttachShader(program, fs);
    gl.glLinkProgram(program);
    var linked: c_int = 0;
    gl.glGetProgramiv(program, 0x8b82, &linked);
    if (linked == 0) return error.ProgramLinkFailed;
    return program;
}
