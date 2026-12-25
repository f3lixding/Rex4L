//! One workspace per Rex socket. Only the GTK thread touches the model.
const std = @import("std");
const AppState = @import("model/AppState.zig");
const Self = @This();
const limit = 8 * 1024 * 1024;

path: []const u8,
dir: std.Io.Dir = .cwd(),
last_hash: ?u64 = null,
enabled: bool = true,

pub fn workspacePath(a: std.mem.Allocator, xdg: ?[]const u8, home: ?[]const u8, socket: ?[]const u8) ![]const u8 {
    const name = if (socket) |s| try std.fmt.allocPrint(a, "workspace-{x}.json", .{std.hash.Wyhash.hash(0, s)}) else "workspace.json";
    if (xdg) |root| {
        if (std.fs.path.isAbsolute(root)) return std.fs.path.join(a, &.{ root, "rex4l", name });
    }
    const root = home orelse return error.NoStateDirectory;
    if (!std.fs.path.isAbsolute(root)) return error.NoStateDirectory;
    return std.fs.path.join(a, &.{ root, ".local", "state", "rex4l", name });
}

pub fn restore(self: *Self, io: std.Io, state: *AppState, configured_size: f32) !void {
    var arena = std.heap.ArenaAllocator.init(state.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = self.dir.readFileAlloc(io, self.path, a, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    const saved = try AppState.WorkspaceState.decode(a, bytes);
    state.restoreWorkspace(saved, configured_size);
    self.last_hash = std.hash.Wyhash.hash(0, bytes);
}

pub fn save(self: *Self, io: std.Io, state: *const AppState, configured_size: f32) !void {
    if (!self.enabled or !state.loaded) return;
    // Don't replace a good snapshot with a partial server response.
    for (state.sessions.items) |session| if (session.load_failed) return;
    var arena = std.heap.ArenaAllocator.init(state.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const snapshot = try state.captureWorkspace(a, configured_size);
    const bytes = try snapshot.encode(a);
    if (bytes.len > limit) return error.WorkspaceTooLarge;
    const hash = std.hash.Wyhash.hash(0, bytes);
    if (self.last_hash == hash) return;
    var file = try self.dir.createFileAtomic(io, self.path, .{ .make_path = true, .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
    self.last_hash = hash;
}

test "workspace uses XDG state, falls back to HOME and separates socket overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/state/rex4l/workspace.json", try workspacePath(a, "/state", "/home/user", null));
    try std.testing.expectEqualStrings("/home/user/.local/state/rex4l/workspace.json", try workspacePath(a, "", "/home/user", null));
    const first = try workspacePath(a, "/state", null, "/one.sock");
    const second = try workspacePath(a, "/state", null, "/two.sock");
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expectError(error.NoStateDirectory, workspacePath(a, null, null, null));
}
