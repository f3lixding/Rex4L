const std = @import("std");
const themes = @import("theme.zig");
const Config = @This();

theme: @import("rex/protocol.zig").TerminalSetTheme.Args = themes.gruvbox_dark,

appearance: Appearance = .{},

pub const Appearance = struct {
    font: @import("Font.zig") = .{},
    session_picker_hidden: bool = false,
    border: Border = .{},
    scroll_background: [7]u8 = "#17191f".*,
};

pub const Border = struct {
    width: c_int = 1,
    color: [7]u8 = "#d0d0d0".*,
    active_width: c_int = 1,
    active_color: [7]u8 = "#ffa500".*,

    pub fn inset(self: Border) c_int {
        return @max(self.width, self.active_width);
    }
};

pub fn load(io: std.Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !Config {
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
    if (lua_pcallk(L, 2, 8, 0, 0, null) != 0) {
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
    if (lua_tolstring(L, 8, &len)) |raw| config.appearance.font = try @import("Font.zig").parse(raw[0..len]);
    return config;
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
        \\rex.bind('tmux/c', function() error('must not run') end)
        \\if rex4l then rex4l.theme = 'Gruvbox ' .. 'Light' end
    , "init.lua");
    try std.testing.expectEqualStrings("#fbf1c7", config.theme.background);
    try std.testing.expectEqualStrings("#282828", (try evaluate("rex.set('foo', true)", "init.lua")).theme.background);
    try std.testing.expectError(error.InvalidLuaConfig, evaluate("rex4l.theme = 4", "init.lua"));
    try std.testing.expectError(error.UnknownTheme, evaluate("rex4l.theme = 'missing'", "init.lua"));
}
