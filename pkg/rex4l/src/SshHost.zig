//! One private OpenSSH stream-local forward per host, shared by control and data.
const std = @import("std");
const Host = @import("Host.zig");
const Hosts = @import("rex/Hosts.zig");
const Self = @This();

id: []const u8,
label: []const u8,
url: []const u8,
expected_id: ?[]const u8,
dir: []const u8,
endpoint: Host.Unix,

/// The registry arena owns the immutable fields. Only the discovery task manages SSH.
pub fn init(a: std.mem.Allocator, io: std.Io, entry: Hosts.Entry) !Self {
    const url = entry.sshUrl() orelse return error.InvalidSshUrl;
    var random: [12]u8 = undefined;
    try io.randomSecure(&random);
    const dir = try std.fmt.allocPrint(a, "/tmp/rex4l-{s}", .{std.fmt.bytesToHex(random, .lower)});
    const self: Self = .{
        .id = try a.dupe(u8, entry.id),
        .label = try a.dupe(u8, entry.label),
        .url = try a.dupe(u8, url),
        .expected_id = if (entry.host_id) |id| try a.dupe(u8, id) else null,
        .dir = dir,
        .endpoint = .{ .path = try std.fmt.allocPrint(a, "{s}/rex.sock", .{dir}) },
    };
    try std.Io.Dir.createDirAbsolute(io, dir, .fromMode(0o700));
    return self;
}

pub fn host(self: *const Self) Host {
    return self.endpoint.host(self.id);
}

pub fn deinit(self: *const Self, io: std.Io) void {
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    std.Io.Dir.deleteFileAbsolute(io, self.endpoint.path) catch {};
    std.Io.Dir.deleteDirAbsolute(io, self.dir) catch {};
}

fn socketPath(a: std.mem.Allocator, json: []const u8, expected: ?[]const u8) ![]const u8 {
    const status = try std.json.parseFromSliceLeaky(struct {
        endpoint: []const u8,
        host_id: ?[]const u8 = null,
    }, a, json, .{ .ignore_unknown_fields = true });
    if (expected) |id| {
        if (id.len != 0 and !std.mem.eql(u8, id, status.host_id orelse "")) return error.WrongRexHost;
    }
    if (!std.mem.startsWith(u8, status.endpoint, "unix:///")) return error.NotUnixSocket;
    const path = std.Uri.percentDecodeInPlace(try a.dupe(u8, status.endpoint["unix://".len..]));
    // A colon could change the meaning of OpenSSH's -L specification.
    if (path.len < 2 or std.mem.indexOfAny(u8, path, ":\x00\r\n") != null) return error.InvalidRemoteSocket;
    return path;
}

const options = [_][]const u8{
    "-T",                      "-oBatchMode=yes",    "-oStrictHostKeyChecking=yes",  "-oConnectTimeout=8",
    "-oForwardAgent=no",       "-oControlPath=none", "-oForkAfterAuthentication=no", "-oServerAliveInterval=15",
    "-oServerAliveCountMax=2",
};

pub fn start(self: *const Self, io: std.Io, alloc: std.mem.Allocator) !std.process.Child {
    return self.startWith(io, alloc, "ssh");
}

fn startWith(self: *const Self, io: std.Io, alloc: std.mem.Allocator, ssh: []const u8) !std.process.Child {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // Only the fixed status command is interpreted by the remote login shell.
    const probe = [_][]const u8{ssh} ++ options ++ [_][]const u8{ "-oClearAllForwardings=yes", "--", self.url, "rex --autostart=false server status --json" };
    const result = try std.process.run(a, io, .{
        .argv = &probe,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(16 * 1024),
        .timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } }).toDeadline(io),
    });
    if (!result.term.success()) return error.SshProbeFailed;
    const remote = try socketPath(a, result.stdout, self.expected_id);
    const spec = try std.fmt.allocPrint(a, "{s}:{s}", .{ self.endpoint.path, remote });
    const forward = [_][]const u8{ssh} ++ options ++ [_][]const u8{ "-oExitOnForwardFailure=yes", "-N", "-L", spec, "--", self.url };
    var child = try std.process.spawn(io, .{ .argv = &forward, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    errdefer self.stop(io, &child);
    for (0..200) |_| {
        std.Io.Dir.accessAbsolute(io, self.endpoint.path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(50), .awake);
                continue;
            },
            else => return err,
        };
        return child;
    }
    return error.SshForwardTimeout;
}

pub fn stop(self: *const Self, io: std.Io, child: *std.process.Child) void {
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    child.kill(io);
    std.Io.Dir.deleteFileAbsolute(io, self.endpoint.path) catch {};
}

test "remote Rex socket URI is decoded and checked against known server identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json =
        \\{"endpoint":"unix:///home/me/Application%20Support/rex.sock","host_id":"abc"}
    ;
    try std.testing.expectEqualStrings("/home/me/Application Support/rex.sock", try socketPath(a, json, "abc"));
    try std.testing.expectError(error.WrongRexHost, socketPath(a, json, "other"));
    try std.testing.expectError(error.InvalidRemoteSocket, socketPath(a, "{\"endpoint\":\"unix:///a%3Ab\"}", null));
}

test "SSH probe and forward use separate argument vectors and clean up on stop" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ssh", .flags = .{ .permissions = .fromMode(0o700) }, .data =
        \\#!/bin/sh
        \\while [ "$#" -gt 0 ]; do
        \\  case "$1" in
        \\    -L) shift; spec=$1; [ "${spec#*:}" = '/remote path/rex.sock' ] || exit 1; : > "${spec%%:*}"; exec sleep 30 ;;
        \\    --) [ "$2" = ssh://alice@studio:2222 ] || exit 2; echo '{"endpoint":"unix:///remote%20path/rex.sock"}'; exit 0 ;;
        \\  esac
        \\  shift
        \\done
    });
    const ssh = try tmp.dir.realPathFileAlloc(io, "ssh", a);
    const remote = try init(a, io, .{ .id = "one", .label = "Studio", .endpoints = &.{"ssh://alice@studio:2222"} });
    defer remote.deinit(io);
    var child = try remote.startWith(io, std.testing.allocator, ssh);
    remote.stop(io, &child);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, remote.endpoint.path, .{}));
}
