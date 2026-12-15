const std = @import("std");
const themes = @import("theme.zig");
const Config = @This();

theme: @import("rex/protocol.zig").TerminalSetTheme.Args = themes.gruvbox_dark,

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

// Only static theme data escapes the VM. Keep script execution and validation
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
    if (lua_pcallk(L, 2, 1, 0, 0, null) != 0) {
        if (!@import("builtin").is_test) if (lua_tolstring(L, -1, null)) |msg| std.log.warn("Lua: {s}", .{msg});
        return error.InvalidLuaConfig;
    }
    var len: usize = 0;
    const name = lua_tolstring(L, -1, &len) orelse return .{};
    return .{ .theme = themes.named(name[0..len]) orelse return error.UnknownTheme };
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
extern fn lua_tolstring(*State, c_int, ?*usize) ?[*:0]const u8;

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
