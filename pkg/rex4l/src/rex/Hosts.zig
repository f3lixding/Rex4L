//! The local server merges hosts.put records with rex.host declarations.
const std = @import("std");
const Client = @import("Client.zig");
const protocol = @import("protocol.zig");

pub const Entry = struct {
    id: []const u8,
    label: []const u8,
    endpoints: ?[]const []const u8,
    source: ?[]const u8 = null,
    host_id: ?[]const u8 = null,

    pub fn sshUrl(self: Entry) ?[]const u8 {
        for (self.endpoints orelse &.{}) |url| {
            validateUrl(url) catch continue;
            return url;
        }
        return null;
    }
};

pub const Add = struct {
    name: []const u8,
    url: []const u8,

    pub fn validate(self: Add) !void {
        if (std.mem.trim(u8, self.name, " \t\r\n").len == 0 or std.mem.indexOfAny(u8, self.name, "\r\n\x00") != null) return error.InvalidHostName;
        try validateUrl(self.url);
    }
};

/// Accept the SSH URL form understood by both Rex and OpenSSH. Never accept
/// passwords, shell fragments, paths or options in a connection destination.
pub fn validateUrl(url: []const u8) !void {
    if (!std.mem.startsWith(u8, url, "ssh://")) return error.InvalidSshUrl;
    const authority = url[6..];
    for (authority) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "@._-:[]+", c) == null) return error.InvalidSshUrl;
    }
    var address = authority;
    if (std.mem.indexOfScalar(u8, authority, '@')) |at| {
        const user = authority[0..at];
        if (user.len == 0 or user[0] == '-' or std.mem.indexOfAny(u8, user, ":[]") != null) return error.InvalidSshUrl;
        address = authority[at + 1 ..];
    }
    if (address.len == 0 or address[0] == '-' or std.mem.indexOfScalar(u8, address, '@') != null) return error.InvalidSshUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidSshUrl;
    if (uri.host == null or uri.port == 0 or address[address.len - 1] == ':') return error.InvalidSshUrl;
}

const List = struct {
    pub const name = "hosts.list";
    pub const Params = struct {};
    pub const Result = struct { hosts: ?[]const Entry };
};

const Put = struct {
    pub const name = "hosts.put";
    pub const Params = struct { host: struct { label: []const u8, endpoints: [1][]const u8 } };
    pub const Result = struct { host: Entry };
};

const Remove = struct {
    pub const name = "hosts.remove";
    pub const Params = struct { id: []const u8 };
    pub const Result = struct { removed: bool };
};

pub const Catalog = std.json.Parsed(List.Result);

fn request(client: *Client, comptime Method: type, params: Method.Params) !std.json.Parsed(Method.Result) {
    const reply = try client.call(Method, params);
    errdefer reply.deinit();
    if (reply.value.@"error") |failure| {
        std.log.warn("Rex {s}: {s}", .{ Method.name, failure.message });
        if (std.mem.eql(u8, failure.code, "conflict")) return error.HostConflict;
        return error.HostRegistryRejected;
    }
    const value = try std.json.parseFromValueLeaky(Method.Result, reply.arena.allocator(), reply.value.payload orelse return error.MissingResult, .{ .ignore_unknown_fields = true });
    return .{ .arena = reply.arena, .value = value };
}

pub fn list(client: *Client) !Catalog {
    return request(client, List, .{});
}

pub fn remove(client: *Client, id: []const u8) !void {
    if (id.len == 0) return error.InvalidHostId;
    const result = try request(client, Remove, .{ .id = id });
    // Already absent is also success. Never kill sessions on the remote server.
    result.deinit();
}

pub fn add(client: *Client, input: Add) !void {
    try input.validate();
    // Omitting id asks Rex to mint a stable ID, never overwrite another host.
    const result = try request(client, Put, .{ .host = .{ .label = input.name, .endpoints = .{input.url} } });
    result.deinit();
}

test "SSH URLs and host labels" {
    for ([_][]const u8{ "ssh://devbox", "ssh://alice@dev.example:2222", "ssh://user@[::1]:22" }) |url| try validateUrl(url);
    for ([_][]const u8{ "", "-oProxyCommand=a", "ssh://", "ssh://-option", "ssh://user:pass@host", "ssh://a@b@c", "ssh://host:0", "ssh://host:70000", "ssh://host/path", "ssh://host;cmd", "ssh://host\n" }) |url| {
        try std.testing.expectError(error.InvalidSshUrl, validateUrl(url));
    }
    try std.testing.expectError(error.InvalidHostName, (Add{ .name = " ", .url = "ssh://box" }).validate());
}

test "hosts.list accepts declared and stored hosts and skips non-SSH endpoints" {
    const a = std.testing.allocator;
    const catalog = try std.json.parseFromSlice(List.Result, a,
        \\{"hash":"test","hosts":[{"id":"host:a","label":"a","endpoints":["a:7297","ssh://a"],"source":"init.lua:3"},{"id":"host:b","label":"b","endpoints":null}]}
    , .{ .ignore_unknown_fields = true });
    defer catalog.deinit();
    try std.testing.expectEqualStrings("ssh://a", catalog.value.hosts.?[0].sshUrl().?);
    try std.testing.expect(catalog.value.hosts.?[1].sshUrl() == null);
    const encoded = try protocol.encodeRequest(a, Put, "1", .{ .host = .{ .label = "work", .endpoints = .{"ssh://box"} } });
    defer a.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "\"host\":{\"label\":\"work\",\"endpoints\":[\"ssh://box\"]}") != null);
}
