const std = @import("std");
const Rex4L = @import("Rex4L");

pub fn main(init: std.process.Init) !void {
    const socket_path = init.environ_map.get("REX4L_SOCKET") orelse blk: {
        const alloc = init.arena.allocator();

        if (init.environ_map.get("XDG_RUNTIME_DIR")) |runtime_dir|
            break :blk try std.fs.path.join(alloc, &.{ runtime_dir, "rex", "server.sock" });

        if (@import("builtin").os.tag == .macos) {
            if (init.environ_map.get("HOME")) |home|
                break :blk try std.fs.path.join(alloc, &.{ home, "Library", "Application Support", "rex", "server.sock" });
        }
        std.log.err("Set REX4L_SOCKET to the Rex server's Unix socket path", .{});

        return error.MissingRexSocketPath;
    };

    const use_globals = @hasDecl(@import("ghostty-core"), "globals");

    if (use_globals) try @import("ghostty-core").globals.init(.{ .tool = init.minimal });
    defer if (use_globals) @import("ghostty-core").globals.deinit();

    const config = Rex4L.Config.load(init.io, init.gpa, init.environ_map) catch |err| blk: {
        std.log.warn("Using default Rex4L preferences: {s}", .{@errorName(err)});
        break :blk Rex4L.Config{};
    };

    try Rex4L.run(init.io, init.gpa, socket_path, config);
}
