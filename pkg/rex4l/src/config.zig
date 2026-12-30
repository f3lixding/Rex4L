const std = @import("std");
const themes = @import("theme.zig");
const Config = @This();
const FontConfig = @import("ghostty-renderer").FontConfig;

theme: @import("rex/protocol.zig").TerminalSetTheme.Args = themes.gruvbox_dark,

background: ?[7]u8 = null,
appearance: Appearance = .{},
shell_mode: ?@import("rex/protocol.zig").ShellMode = null,

// Borrow the override only after Config has reached its final address.
pub fn terminalTheme(self: *const Config) @TypeOf(self.theme) {
    var theme = self.theme;
    if (self.background) |*color| theme.background = color;
    return theme;
}

pub const Appearance = struct {
    font: FontConfig = .{},
    session_picker_hidden: bool = false,
    cursor_shader: @import("ui/CursorShader.zig").Effect = .off,
    window_corner_radius: u16 = 0,
    window_decorations: bool = false,
    status_line: StatusLine = .{},
    image_path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    image_len: usize = 0,
    image_opacity: f64 = 1,
    block_opacity: f64 = 1,
    block_background_opacity: f64 = 1,
    border: Border = .{},
    scroll_background: [7]u8 = "#17191f".*,
};

pub const StatusLine = struct {
    pub const Position = enum { top, bottom, left, right };
    position: Position = .bottom,
    thickness: c_int = 34,
    font_size: c_int = 13,
    accent: [7]u8 = "#ffb86c".*,
    background: [7]u8 = "#191a1d".*,
    segment: [7]u8 = "#292b30".*,
    css_path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    css_len: usize = 0,

    pub fn cssFile(self: *const StatusLine) ?[:0]const u8 {
        return if (self.css_len == 0) null else self.css_path[0..self.css_len :0];
    }
};

pub const Border = struct {
    width: c_int = 1,
    color: [7]u8 = "#45484f".*,
    active_width: c_int = 1,
    active_color: [7]u8 = "#ffa500".*,

    pub fn inset(self: Border) c_int {
        return @max(self.width, self.active_width);
    }
};

pub fn load(io: std.Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map) Config {
    var config = loadFile(io, alloc, env) catch |err| blk: {
        std.log.warn("Using default Rex4L preferences: {s}", .{@errorName(err)});
        break :blk Config{};
    };
    if (nonempty(env.get("REX4L_FONT_FAMILY"))) |families| {
        overrideFamilies(&config.appearance.font, families) catch {
            std.log.warn("Ignoring REX4L_FONT_FAMILY: combined font settings exceed 8192 bytes", .{});
        };
    }
    return config;
}

// Build the replacement separately so an oversized override leaves Lua settings intact.
fn overrideFamilies(font: *FontConfig, families: []const u8) !void {
    var next: FontConfig = .{ .size = font.size };
    var out = std.Io.Writer.fixed(&next.data);
    var names = std.mem.splitScalar(u8, families, ',');
    while (names.next()) |name| {
        const family = std.mem.trim(u8, name, " \t");
        if (family.len != 0) try out.print("font-family={s}\x00", .{family});
    }
    if (out.buffered().len == 0) return;
    var entries = font.entries();
    while (entries.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, "font-family=")) try out.print("{s}\x00", .{entry});
    }
    next.len = out.buffered().len;
    font.* = next;
}

fn loadFile(io: std.Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !Config {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const path = nonempty(env.get("REX_CONFIG")) orelse blk: {
        const dir = nonempty(env.get("XDG_CONFIG_HOME")) orelse try std.fs.path.join(a, &.{ nonempty(env.get("HOME")) orelse return .{}, ".config" });
        break :blk try std.fs.path.join(a, &.{ dir, "rex", "init.lua" });
    };
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return evaluate(source, path);
}

fn nonempty(value: ?[]const u8) ?[]const u8 {
    return if (value != null and value.?.len != 0) value else null;
}

// Only copied values and static theme data escape the VM. Keep validation
// inside a protected call, including all reads of user-controlled tables.
fn evaluate(source: []const u8, path: []const u8) !Config {
    const L = luaL_newstate() orelse return error.OutOfMemory;
    defer lua_close(L);
    luaL_requiref(L, "_G", luaopen_base, 1);
    luaL_requiref(L, "string", luaopen_string, 1);
    luaL_requiref(L, "table", luaopen_table, 1);
    luaL_requiref(L, "math", luaopen_math, 1);
    luaL_requiref(L, "utf8", luaopen_utf8, 1);
    luaL_requiref(L, "os", luaopen_os, 1);
    lua_settop(L, 0);
    const bootstrap = @embedFile("config.lua");
    if (luaL_loadbufferx(L, bootstrap, bootstrap.len, "@rex4l/config.lua", "t") != 0) return error.InvalidBootstrap;
    _ = lua_pushlstring(L, source.ptr, source.len);
    _ = lua_pushlstring(L, path.ptr, path.len);
    const result_count = 24;
    if (lua_checkstack(L, result_count) == 0) return error.OutOfMemory;
    if (lua_pcallk(L, 2, result_count, 0, 0, null) != 0) {
        if (!@import("builtin").is_test) if (lua_tolstring(L, -1, null)) |msg| std.log.warn("Lua: {s}", .{msg});
        return error.InvalidLuaConfig;
    }
    var len: usize = 0;
    var config: Config = .{};
    if (lua_tolstring(L, 1, &len)) |name| config.theme = themes.named(name[0..len]) orelse return error.UnknownTheme;
    const b = &config.appearance.border;
    const width = lua_tointegerx(L, 2, null);
    if (width != 0) b.width = @intCast(width);
    if (lua_tolstring(L, 3, null)) |color| b.color = color[0..7].*;
    const active_width = lua_tointegerx(L, 4, null);
    if (active_width != 0) b.active_width = @intCast(active_width);
    if (lua_tolstring(L, 5, null)) |color| b.active_color = color[0..7].*;
    if (lua_tolstring(L, 6, null)) |color| config.appearance.scroll_background = color[0..7].*;
    config.appearance.session_picker_hidden = lua_toboolean(L, 7) != 0;
    if (lua_tolstring(L, 8, &len)) |raw| config.appearance.font = try FontConfig.parse(raw[0..len]);
    const status = &config.appearance.status_line;
    if (lua_tolstring(L, 9, &len)) |pos| status.position = std.meta.stringToEnum(StatusLine.Position, pos[0..len]) orelse return error.InvalidLuaConfig;
    const thickness = lua_tointegerx(L, 10, null);
    if (thickness != 0) status.thickness = @intCast(thickness);
    const font_size = lua_tointegerx(L, 11, null);
    if (font_size != 0) status.font_size = @intCast(font_size);
    if (lua_tolstring(L, 12, null)) |color| status.accent = color[0..7].*;
    if (lua_tolstring(L, 13, null)) |color| status.background = color[0..7].*;
    if (lua_tolstring(L, 14, null)) |color| status.segment = color[0..7].*;
    if (lua_tolstring(L, 15, &len)) |file| {
        const name = file[0..len];
        const dir = if (std.fs.path.isAbsolute(name)) null else std.fs.path.dirname(path);
        const css = if (dir) |d|
            try std.fmt.bufPrintSentinel(&status.css_path, "{s}/{s}", .{ d, name }, 0)
        else
            try std.fmt.bufPrintSentinel(&status.css_path, "{s}", .{name}, 0);
        status.css_len = css.len;
    }
    config.appearance.window_decorations = lua_toboolean(L, 16) != 0;
    if (lua_tolstring(L, 17, &len)) |name| {
        config.shell_mode = std.meta.stringToEnum(@import("rex/protocol.zig").ShellMode, name[0..len]) orelse return error.InvalidLuaConfig;
    }
    if (lua_tolstring(L, 18, null)) |color| config.background = color[0..7].*;
    config.appearance.block_opacity = lua_tonumberx(L, 19, null);
    config.appearance.window_corner_radius = @intCast(lua_tointegerx(L, 20, null));
    if (lua_tolstring(L, 21, &len)) |file| {
        const name = file[0..len];
        const dir = if (std.fs.path.isAbsolute(name)) null else std.fs.path.dirname(path);
        const buf = &config.appearance.image_path;
        const image = if (dir) |d|
            try std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ d, name }, 0)
        else
            try std.fmt.bufPrintSentinel(buf, "{s}", .{name}, 0);
        config.appearance.image_len = image.len;
    }
    config.appearance.image_opacity = lua_tonumberx(L, 22, null);
    if (lua_tolstring(L, 23, &len)) |name| {
        config.appearance.cursor_shader = std.meta.stringToEnum(@TypeOf(config.appearance.cursor_shader), name[0..len]) orelse return error.InvalidLuaConfig;
    }
    config.appearance.block_background_opacity = lua_tonumberx(L, 24, null);
    return config;
}

test "block background opacity is independent of whole-pane and image opacity" {
    try std.testing.expectEqual(1.0, (try evaluate("", "init.lua")).appearance.block_background_opacity);
    const a = (try evaluate("rex4l.block_background_opacity=.5; rex4l.block_opacity=.9; rex4l.background_image_opacity=.2", "init.lua")).appearance;
    try std.testing.expectEqual(0.5, a.block_background_opacity);
    try std.testing.expectEqual(0.9, a.block_opacity);
    try std.testing.expectEqual(0.2, a.image_opacity);
    try std.testing.expectEqual(0.0, (try evaluate("rex4l.block_background_opacity=0", "init.lua")).appearance.block_background_opacity);
    for ([_][]const u8{ "-0.1", "1.1", "false", "'0.5'" }) |value| {
        var buf: [64]u8 = undefined;
        try std.testing.expectError(error.InvalidLuaConfig, evaluate(try std.fmt.bufPrint(&buf, "rex4l.block_background_opacity={s}", .{value}), "init.lua"));
    }
}

test "cursor shader presets" {
    try std.testing.expectEqual(.ring, (try evaluate("rex4l.cursor_shader='ring'", "init.lua")).appearance.cursor_shader);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.cursor_shader='invalid'", "init.lua"));
}

extern fn lua_checkstack(*State, c_int) c_int;

test "background picture paths are relative to the Lua config" {
    const a = (try evaluate("rex4l.background_image='art.png'; rex4l.background_image_opacity=.4", "/cfg/init.lua")).appearance;
    try std.testing.expectEqualStrings("/cfg/art.png", a.image_path[0..a.image_len :0]);
    try std.testing.expectEqual(0.4, a.image_opacity);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.background_image_opacity=-1", "init.lua"));
}

test "window corner radius is in logical pixels" {
    try std.testing.expectEqual(12, (try evaluate("rex4l.window_corner_radius=12", "init.lua")).appearance.window_corner_radius);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.window_corner_radius=-1", "init.lua"));
}

extern fn lua_tonumberx(*State, c_int, ?*c_int) f64;

test "block opacity accepts transparent and fractional values" {
    try std.testing.expectEqual(0.0, (try evaluate("rex4l.block_opacity=0", "init.lua")).appearance.block_opacity);
    try std.testing.expectEqual(0.75, (try evaluate("rex4l.block_opacity=.75", "init.lua")).appearance.block_opacity);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.block_opacity=1.1", "init.lua"));
}

test "terminal background overrides only the theme background" {
    const c = try evaluate("rex4l.background = '#102030'", "init.lua");
    try std.testing.expectEqualStrings("#102030", c.terminalTheme().background);
    try std.testing.expectEqualStrings(c.theme.foreground, c.terminalTheme().foreground);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.background = '#xyz'", "init.lua"));
}

// Lua 5.4+ C ABI. No native callbacks or Lua references outlive evaluate().
const State = opaque {};
extern fn luaL_newstate() ?*State;
extern fn lua_close(*State) void;
extern fn luaL_requiref(*State, [*:0]const u8, *const fn (*State) callconv(.c) c_int, c_int) void;
extern fn luaopen_base(*State) c_int;
extern fn luaopen_string(*State) c_int;
extern fn luaopen_table(*State) c_int;
extern fn luaopen_math(*State) c_int;
extern fn luaopen_utf8(*State) c_int;
extern fn luaopen_os(*State) c_int;
extern fn lua_settop(*State, c_int) void;
extern fn luaL_loadbufferx(*State, [*]const u8, usize, [*:0]const u8, [*:0]const u8) c_int;
extern fn lua_pushlstring(*State, [*]const u8, usize) ?[*:0]const u8;
extern fn lua_pcallk(*State, c_int, c_int, c_int, isize, ?*const fn (*State, c_int, isize) callconv(.c) c_int) c_int;
extern fn lua_toboolean(*State, c_int) c_int;
extern fn lua_tointegerx(*State, c_int, ?*c_int) i64;
extern fn lua_tolstring(*State, c_int, ?*usize) ?[*:0]const u8;

test "status line defaults, edge aliases, theme and relative stylesheet" {
    const defaults = (try evaluate("", "init.lua")).appearance.status_line;
    try std.testing.expect(defaults.position == .bottom and defaults.thickness == 34 and defaults.cssFile() == null);
    try std.testing.expectEqualStrings("#ffb86c", &defaults.accent);
    const status = (try evaluate(
        \\rex4l.set_status_line { position='up', height=32, font_size=15, accent='#112233',
        \\  background='#000000', segment='#223344', css_file='style.css' }
    , "/home/me/rex/init.lua")).appearance.status_line;
    try std.testing.expect(status.position == .top and status.thickness == 32 and status.font_size == 15);
    try std.testing.expectEqualStrings("#112233", &status.accent);
    try std.testing.expectEqualStrings("#000000", &status.background);
    try std.testing.expectEqualStrings("#223344", &status.segment);
    try std.testing.expectEqualStrings("/home/me/rex/style.css", status.cssFile().?);
    const side = (try evaluate("rex4l.set_status_line { position='right', thickness=24, css_file='/tmp/theme.css' }", "/rex/init.lua")).appearance.status_line;
    try std.testing.expect(side.position == .right and side.thickness == 24);
    try std.testing.expectEqualStrings("/tmp/theme.css", side.cssFile().?);
    for ([_][]const u8{ "position='middle'", "height=0", "height=22,thickness=24", "font_size=1.5", "segment='red'", "css_file=''", "extra=true" }) |bad| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "rex4l.set_status_line {{{s}}}", .{bad});
        defer std.testing.allocator.free(source);
        try std.testing.expectError(error.InvalidLuaConfig, evaluate(source, "init.lua"));
    }
}

test "family override replaces only primary families and preserves order and size" {
    var cfg = try evaluate("rex4l.set_font {family={'Old','Fallback'}, family_bold='Heavy', size=13.5, feature='ss01=1'}", "init.lua");
    const font = &cfg.appearance.font;
    try overrideFamilies(font, " Mono, , Symbols ");
    try overrideFamilies(font, " , ");
    const oversized: [8192]u8 = @splat('a');
    try std.testing.expectError(error.WriteFailed, overrideFamilies(font, &oversized));
    const names = (try font.joined(std.testing.allocator, "font-family")).?;
    defer std.testing.allocator.free(names);
    try std.testing.expectEqualStrings("Mono,Symbols", names);
    try std.testing.expectEqualStrings("Heavy", font.get("font-family-bold").?);
    try std.testing.expectEqualStrings("ss01=1", font.get("font-feature").?);
    try std.testing.expectEqual(13.5, font.size);
}

test "font environment override works without a Lua configuration" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("REX4L_FONT_FAMILY", "Menlo");
    const config = load(std.testing.io, std.testing.allocator, &env);
    try std.testing.expectEqualStrings("Menlo", config.appearance.font.get("font-family").?);
}

test "font options retain family order, fractional points and relative metrics" {
    const cfg = try evaluate("rex4l.set_font {family={'Mono','Symbols'}, size=13.5, adjust_cell_width='-10%', adjust_cell_height=2, feature='ss01=1'}", "init.lua");
    const font = &cfg.appearance.font;
    const families = (try font.joined(std.testing.allocator, "font-family")).?;
    defer std.testing.allocator.free(families);
    try std.testing.expectEqualStrings("Mono,Symbols", families);
    try std.testing.expectEqual(13.5, font.size);
    try std.testing.expectEqual(9, font.adjust("cell-width", 10));
    try std.testing.expectEqual(22, font.adjust("cell-height", 20));
    try std.testing.expectEqualStrings("ss01=1", font.get("font-feature").?);
    for ([_][]const u8{ "size=0", "size='12'", "family={false}", "adjust_cell_width='bad'", "bogus=true" }) |bad| {
        const src = try std.fmt.allocPrint(std.testing.allocator, "rex4l.set_font {{{s}}}", .{bad});
        defer std.testing.allocator.free(src);
        try std.testing.expectError(error.InvalidLuaConfig, evaluate(src, "init.lua"));
    }
}

test "native window decorations are opt-in and require a boolean" {
    try std.testing.expect(!(try evaluate("", "init.lua")).appearance.window_decorations);
    try std.testing.expect((try evaluate("rex4l.window_decorations = true", "init.lua")).appearance.window_decorations);
    try std.testing.expect(!(try evaluate("rex4l.window_decorations = false", "init.lua")).appearance.window_decorations);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.window_decorations = 'false'", "init.lua"));
}

test "session picker starts visible unless explicitly hidden" {
    try std.testing.expect(!(try evaluate("", "init.lua")).appearance.session_picker_hidden);
    try std.testing.expect((try evaluate("rex4l.session_picker_hidden = true", "init.lua")).appearance.session_picker_hidden);
    try std.testing.expect(!(try evaluate("rex4l.session_picker_hidden = false", "init.lua")).appearance.session_picker_hidden);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.session_picker_hidden = 'false'", "init.lua"));
}

test "scroll background is a validated RGB color" {
    const config = try evaluate("rex4l.set_scroll_background('#223344')", "init.lua");
    try std.testing.expectEqualStrings("#223344", &config.appearance.scroll_background);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.set_scroll_background('red')", "init.lua"));
}

test "border overrides survive Lua shutdown without a theme" {
    const config = try evaluate("rex4l.set_border { width=2, color='#abcdef', active_width=4, active_color='#FEDCBA' }", "init.lua");
    try std.testing.expectEqual(Border{ .width = 2, .color = "#abcdef".*, .active_width = 4, .active_color = "#FEDCBA".* }, config.appearance.border);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.set_border {width=1.5}", "init.lua"));
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.set_border {color='bad'}", "init.lua"));
}

test "shared Lua ignores server registrations and reads guarded client preferences" {
    const config = try evaluate(
        \\rex.mode('tmux')
        \\rex.host { label = "Studio", endpoints = { "ssh://alice@studio:2222" } }
        \\rex.bind("tmux/m", "client.hosts.open")
        \\rex.bind('tmux/c', function() error('must not run') end)
        \\if rex4l then rex4l.theme = 'Gruvbox ' .. 'Light' end
    , "init.lua");
    try std.testing.expectEqualStrings("#fbf1c7", config.theme.background);
    try std.testing.expectEqualStrings("#282828", (try evaluate("rex.set('foo', true)", "init.lua")).theme.background);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.theme = 4", "init.lua"));
    try std.testing.expectError(error.UnknownTheme, evaluate("rex4l.theme = 'missing'", "init.lua"));
}

test "shell editing mode is optional and validated" {
    try std.testing.expect((try evaluate("", "init.lua")).shell_mode == null);
    try std.testing.expect((try evaluate("rex4l.shell_mode = 'vi'", "init.lua")).shell_mode == .vi);
    try std.testing.expect((try evaluate("rex4l.shell_mode = 'emacs'", "init.lua")).shell_mode == .emacs);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.shell_mode = true", "init.lua"));
}
