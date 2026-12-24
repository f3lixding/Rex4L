//! Rex control WebSocket messages for attaching to one existing terminal.
//! Method payloads follow `rex api describe`; the control envelope follows
//! https://github.com/a10y/rexrs/blob/main/src/protocol.rs.
//! This is not from Superlogical because at the time of writing they did not
//! publish anything officially.
//! Socket I/O and the binary terminal data stream belong in separate modules.
const std = @import("std");

pub const control_path = "/api/control";
pub const control_subprotocol = "rex.control.v1";
pub const data_path = "/api/data";
pub const terminal_subprotocol = "rex.data.terminal.v1";

/// Advertise only revisions the caller actually supports (14 for the first client).
pub const Hello = struct {
    type: []const u8 = "hello",
    api_revision: u32,
    api_min_revision: u32,
    client: ClientInfo = .{},
};

pub const ClientInfo = struct {
    kind: enum { app, cli, agent, other } = .app,
    platform: []const u8 = "linux",
    name: []const u8 = "Rex4L",
    version: ?[]const u8 = null,
    label: ?[]const u8 = null,
};

pub const Welcome = struct {
    protocol: []const u8,
    limits: struct { max_message_bytes: usize },
    api_revision: u32 = 0,
    api_server_revision: u32 = 0,
    api_min_revision: u32 = 0,
    features: ?[]const []const u8 = null,
    client: ?struct {
        id: []const u8,
        // Treat as a credential; don't log it.
        reconnect_token: []const u8,
        resumed: bool = false,
    } = null,
};

pub const Response = struct {
    id: []const u8,
    seq: u64 = 0,
    payload: ?std.json.Value = null,
    @"error": ?ApiError = null,

    /// The parsed result may borrow strings from this message. Release it
    /// before releasing the incoming message and its backing arena.
    pub fn parseResult(self: Response, comptime Method: type, alloc: std.mem.Allocator) !std.json.Parsed(Method.Result) {
        if (self.@"error" != null) return error.RexRejectedRequest;
        const payload = self.payload orelse return error.MissingResult;
        return std.json.parseFromValue(Method.Result, alloc, payload, .{ .ignore_unknown_fields = true });
    }
};

pub const ApiError = struct {
    code: []const u8,
    message: []const u8 = "",
    status: u16 = 0,
};

pub const Event = struct {
    seq: u64,
    payload: struct {
        type: []const u8,
        payload: ?std.json.Value = null,
        session_id: ?[]const u8 = null,
    },
};

pub const LayoutEvent = union(enum) {
    ignore,
    refresh,
    closed: struct { session: []const u8, block: []const u8 },

    pub fn classify(event: Event) LayoutEvent {
        const outer = event.payload;
        var name = outer.type;
        var payload = outer.payload;
        var session = outer.session_id;
        if (std.mem.eql(u8, name, "session_event")) {
            const wrapper = payload orelse return .ignore;
            session = stringField(wrapper, "session_id") orelse return .ignore;
            const inner = wrapper.object.get("event") orelse return .ignore;
            name = stringField(inner, "type") orelse return .ignore;
            payload = inner.object.get("payload");
        }
        if (std.mem.eql(u8, name, "block_closed")) return .{ .closed = .{ .session = session orelse return .refresh, .block = stringField(payload orelse return .refresh, "block_id") orelse return .refresh } };
        if (std.mem.eql(u8, name, "block_created") or std.mem.startsWith(u8, name, "session_")) return .refresh;
        return .ignore;
    }
    fn stringField(value: std.json.Value, field: []const u8) ?[]const u8 {
        if (value != .object) return null;
        const item = value.object.get(field) orelse return null;
        return if (item == .string) item.string else null;
    }
};

test "layout listener handles wrapped block_closed without refreshing for terminal activity" {
    const alloc = std.testing.allocator;
    const closed = try decodeIncoming(alloc,
        \\{"type":"event","seq":1,"payload":{"type":"session_event","payload":{"session_id":"s","event":{"type":"block_closed","payload":{"block_id":"b"}}}}}
    );
    defer closed.deinit();
    const key = LayoutEvent.classify(closed.value.event).closed;
    try std.testing.expectEqualStrings("s", key.session);
    try std.testing.expectEqualStrings("b", key.block);
    try std.testing.expect(LayoutEvent.classify(.{ .seq = 2, .payload = .{ .type = "session_view_changed" } }) == .refresh);
    try std.testing.expect(LayoutEvent.classify(.{ .seq = 3, .payload = .{ .type = "block_event" } }) == .ignore);
}

pub const Incoming = union(enum) {
    welcome: Welcome,
    response: Response,
    event: Event,
    unknown: []const u8,
};

/// Parse one WebSocket text message. All borrowed data lives until `deinit`.
pub fn decodeIncoming(alloc: std.mem.Allocator, text: []const u8) !std.json.Parsed(Incoming) {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();

    if (parsed.value != .object) return error.InvalidEnvelope;
    const kind = parsed.value.object.get("type") orelse return error.InvalidEnvelope;
    if (kind != .string) return error.InvalidEnvelope;

    const arena = parsed.arena.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

    const value: Incoming = if (std.mem.eql(u8, kind.string, "welcome"))
        .{ .welcome = try std.json.parseFromValueLeaky(Welcome, arena, parsed.value, options) }
    else if (std.mem.eql(u8, kind.string, "response"))
        .{ .response = try std.json.parseFromValueLeaky(Response, arena, parsed.value, options) }
    else if (std.mem.eql(u8, kind.string, "event"))
        .{ .event = try std.json.parseFromValueLeaky(Event, arena, parsed.value, options) }
    else
        .{ .unknown = kind.string };

    return .{ .arena = parsed.arena, .value = value };
}

/// Returns JSON owned by the caller. Missing optional fields are omitted.
pub fn encodeHello(alloc: std.mem.Allocator, hello: Hello) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, hello, .{ .emit_null_optional_fields = false });
}

/// Returns JSON owned by the caller. The caller tracks request IDs and replies.
pub fn encodeRequest(alloc: std.mem.Allocator, comptime Method: type, id: []const u8, payload: Method.Params) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{
        .type = @as([]const u8, "request"),
        .id = id,
        .method = Method.name,
        .payload = payload,
    }, .{ .emit_null_optional_fields = false });
}

pub const ServerVersion = struct {
    pub const name = "server.version";
    pub const Params = struct {};
    pub const Result = struct {
        rex_version: []const u8,
        platform: []const u8,
        dirty: bool,
        commit: ?[]const u8 = null,
        built_at: ?[]const u8 = null,
        api_revision: u32 = 0,
        api_min_revision: u32 = 0,
    };
};

pub const SessionList = struct {
    pub const name = "session.list";
    pub const Params = struct {};
    pub const Result = struct { sessions: ?[]const Session };
    pub const Session = struct { session_id: []const u8, label: []const u8 };
};

/// Subscribe to server-wide session events and authorize session queries without joining a session.
pub const SessionAttachAll = struct {
    pub const name = "session.attach_all";
    pub const Params = struct { event_scope: enum { session, all } };
    pub const Result = SessionList.Result;
};

pub const SessionOwnBlock = struct {
    pub const name = "session.own_block";
    pub const Params = struct {
        session_id: []const u8,
        block_ids: []const []const u8,
        mode: enum { request, take },
    };
    pub const Result = struct {
        blocks: ?[]const Block,
    };
    pub const Block = struct {
        block_id: ?[]const u8,
        owner: ?[]const u8 = null,
    };
};

const SessionParams = struct { session_id: []const u8 };

pub const SessionAttach = struct {
    pub const name = "session.attach";
    pub const Params = SessionParams;
    pub const Result = struct { client_id: []const u8, view: View };
};

pub const SessionDetach = struct {
    pub const name = "session.detach";
    pub const Params = SessionParams;
    pub const Result = struct {};
};

pub const SessionView = struct {
    pub const name = "session.view";
    pub const Params = SessionParams;
    pub const Result = View;
};

/// Server snapshot of a session's windows, layers, blocks, and layout.
pub const View = struct {
    revision: u64,
    session_id: ?[]const u8,
    active_window_id: ?[]const u8 = null,
    label: []const u8 = "",
    windows: ?[]const Window = null,

    pub const Window = struct {
        window_id: ?[]const u8,
        label: []const u8 = "",
        focused_block_id: ?[]const u8 = null,
        zoomed_block_id: ?[]const u8 = null,
        layers: ?[]const Layer = null,
    };

    pub const Layer = struct {
        layer_id: ?[]const u8 = null,
        kind: ?[]const u8 = null,
        bounds: ?[4]f64 = null,
        state: ?[]const u8 = null,
        layout: ?LayoutNode = null,
        blocks: ?[]const Block = null,
    };

    pub const LayoutNode = struct {
        rect: [4]f64,
        block_id: ?[]const u8 = null,
        split: ?*const Split = null,
    };

    pub const Split = struct {
        split_id: ?[]const u8 = null,
        direction: enum { horizontal, vertical },
        ratio: f64,
        before: LayoutNode,
        after: LayoutNode,
    };

    pub const Block = struct {
        block_id: ?[]const u8,
        creator_name: []const u8 = "",
        label: ?[]const u8 = null,
        flavor: ?[]const u8 = null,
        host_id: ?[]const u8 = null,
        owner: ?[]const u8 = null,
    };
};

pub const DataConnect = struct {
    pub const name = "data.connect";
    pub const Params = struct {
        session_id: []const u8,
        block_id: []const u8,
        data_ref_id: []const u8 = "terminal",
        subprotocol: []const u8 = terminal_subprotocol,
    };
    pub const Result = struct {
        // Single-use credential for the data WebSocket; don't log it.
        ticket: []const u8,
        expires_in_ms: u32,
    };
};

pub const TerminalProcess = struct {
    pub const name = "com.superlogical.terminal.process";
    pub const Params = struct { session_id: []const u8, block_id: []const u8, args: struct {} = .{} };
    const Process = struct { cwd: ?[]const u8 = null };
    pub const Result = struct {
        foreground: ?Process = null,
        child: ?Process = null,

        pub fn directory(self: @This()) ?[]const u8 {
            for ([_]?Process{ self.foreground, self.child }) |process| {
                const cwd = (process orelse continue).cwd orelse continue;
                if (cwd.len != 0) return cwd;
            }
            return null;
        }
    };
};

pub const ShellMode = enum { vi, emacs };

pub const ShellLayout = struct {
    block: struct {
        flavor: []const u8 = "com.superlogical.terminal.shell",
        options: ?struct {
            cwd: ?[]const u8,
            env: ?struct { REX4L_SHELL_MODE: []const u8 },
        } = null,
    } = .{},

    pub fn init(cwd: ?[]const u8, mode: ?ShellMode) ShellLayout {
        if (cwd == null and mode == null) return .{};
        return .{ .block = .{ .options = .{
            .cwd = cwd,
            .env = if (mode) |m| .{ .REX4L_SHELL_MODE = @tagName(m) } else null,
        } } };
    }
};

pub const NewWindow = struct {
    pub const name = "session.new_window";
    pub const Params = struct { session_id: []const u8, layout: ShellLayout = .{}, focus: bool = true };
    pub const Result = struct { window_id: []const u8 };
};

pub const NewSession = struct {
    pub const name = "session.create";
    pub const Params = struct {
        initial_windows: [1]struct { layout: ShellLayout = .{} } = .{.{}},
    };
    pub const Result = struct { initial_windows: []const NewWindow.Result };
};

pub const SessionNewSplit = struct {
    pub const name = "session.new_split";
    pub const Params = struct {
        session_id: []const u8,
        anchor_id: []const u8,
        direction: enum { horizontal, vertical },
        side: enum { before, after },
        ratio: ?f64 = null,
        layout: ShellLayout = .{},
        focus: bool = true,
    };
    pub const Result = struct {};
};

test "split creates a focused shell beside an explicit block and refreshes layout" {
    const alloc = std.testing.allocator;
    const request = try encodeRequest(alloc, SessionNewSplit, "1", .{ .session_id = "s", .anchor_id = "b", .direction = .horizontal, .side = .after });
    defer alloc.free(request);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"layout\":{\"block\":{\"flavor\":\"com.superlogical.terminal.shell\"}},\"focus\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, request, "ratio") == null);
    try std.testing.expect(LayoutEvent.classify(.{ .seq = 1, .payload = .{ .type = "block_created" } }) == .refresh);
}

pub const TerminalSetTheme = struct {
    pub const name = "com.superlogical.terminal.set_theme";
    pub const Args = struct {
        background: []const u8,
        foreground: []const u8,
        cursor: []const u8,
        scheme: enum { light, dark },
        palette: [16][]const u8,
    };
    pub const Params = struct {
        session_id: []const u8,
        block_id: []const u8,
        args: Args,
    };
    pub const Result = struct {};
};

pub const TerminalResize = struct {
    pub const name = "com.superlogical.terminal.resize";
    pub const Params = struct {
        session_id: []const u8,
        block_id: []const u8,
        args: struct {
            columns: u16,
            rows: u16,
            cell_width_px: ?u16 = null,
            cell_height_px: ?u16 = null,
        },
    };
    pub const Result = struct {};
};

pub const ClientKeymap = struct {
    pub const name = "client.keymap";
    pub const Params = struct {
        defaults: []const Layer = &.{},
    };
    pub const Layer = struct {
        name: []const u8,
        bindings: []const Binding,
    };
    pub const Binding = struct {
        keys: []const []const u8,
        mode: []const u8 = "",
        action: []const u8,
        args: std.json.Value = .null,
    };
    pub const Result = struct {
        config: struct { hash: []const u8 },
        bindings: ?[]const Binding = null,
    };
};

/// Rex converts pointer events into the application's requested mouse
/// encoding. Coordinates are zero-based terminal cells, not GTK pixels.
fn BlockInput(comptime kind: []const u8, comptime Data: type) type {
    return struct {
        pub const name = "block.event";
        pub const Payload = Data;
        pub const Params = struct {
            session_id: []const u8,
            block_id: []const u8,
            event: struct { type: []const u8 = kind, payload: Payload },
        };
        pub const Result = struct {};
    };
}

pub const BlockWheel = BlockInput("wheel", struct {
    x: u16,
    y: u16,
    delta_x: i8 = 0,
    delta_y: i8 = 0,
    mods: []const u8 = "",
});

pub const BlockMouse = BlockInput("mouse", struct {
    pub const Button = enum { left, middle, right };
    x: u16,
    y: u16,
    action: enum { press, release },
    button: Button,
    mods: []const u8 = "",
});

pub const ClientKey = struct {
    pub const name = "client.key";
    pub const Params = struct {
        session_id: []const u8,
        block_id: ?[]const u8 = null,
        key: KeyEvent,
        prefix: ?[]const []const u8 = null,
    };
    /// `handled` means a Lua binding consumed the key, not that the PTY echoed it.
    pub const Result = struct { handled: bool };
};

pub const KeyEvent = struct {
    /// Physical key in Rex's snake_case KeyboardEvent notation (e.g. `key_a`).
    key: []const u8,
    mods: []const u8 = "",
    consumed_mods: []const u8 = "",
    text: []const u8 = "",
    unshifted_codepoint: i32 = 0,
    composing: bool = false,
    action: enum { press, release, repeat } = .press,
};

pub const TerminalFormat = struct {
    pub const name = "com.superlogical.terminal.format";
    pub const Params = struct {
        session_id: []const u8,
        block_id: []const u8,
        args: struct {
            format: enum { text, html, vt } = .text,
            trim: bool = true,
        } = .{},
    };
    pub const Result = struct {
        content: []const u8,
        id: ?u64 = null,
        eof: ?bool = null,
        total: ?u64 = null,
    };
};

test "encode control handshake and version request" {
    const alloc = std.testing.allocator;
    const hello = try encodeHello(alloc, .{ .api_revision = 14, .api_min_revision = 14 });
    defer alloc.free(hello);
    try std.testing.expectEqualStrings(
        \\{"type":"hello","api_revision":14,"api_min_revision":14,"client":{"kind":"app","platform":"linux","name":"Rex4L"}}
    , hello);
    const request = try encodeRequest(alloc, ServerVersion, "1", .{});
    defer alloc.free(request);
    try std.testing.expectEqualStrings(
        \\{"type":"request","id":"1","method":"server.version","payload":{}}
    , request);
}

test "decode welcome, reply, error, and event" {
    const alloc = std.testing.allocator;
    const welcome = try decodeIncoming(alloc,
        \\{"type":"welcome","protocol":"rex.control.v1","api_revision":14,"limits":{"max_message_bytes":1048576},"features":null}
    );
    defer welcome.deinit();
    try std.testing.expectEqual(@as(u32, 14), welcome.value.welcome.api_revision);

    const response = try decodeIncoming(alloc,
        \\{"type":"response","id":"1","payload":{"rex_version":"0.1.0-preview.19","platform":"linux_amd64","dirty":false,"api_revision":14}}
    );
    defer response.deinit();
    const version = try response.value.response.parseResult(ServerVersion, alloc);
    defer version.deinit();
    try std.testing.expectEqualStrings("1", response.value.response.id);
    try std.testing.expectEqualStrings("0.1.0-preview.19", version.value.rex_version);

    const failure = try decodeIncoming(alloc,
        \\{"type":"response","id":"2","error":{"code":"session_not_found","status":404}}
    );
    defer failure.deinit();
    try std.testing.expectEqualStrings("session_not_found", failure.value.response.@"error".?.code);
    try std.testing.expectError(error.RexRejectedRequest, failure.value.response.parseResult(SessionAttach, alloc));

    const event = try decodeIncoming(alloc,
        \\{"type":"event","seq":3,"payload":{"type":"session_view_changed","session_id":"session:abc","payload":{"revision":42}}}
    );
    defer event.deinit();
    try std.testing.expectEqual(@as(u64, 3), event.value.event.seq);
    try std.testing.expectEqualStrings("session_view_changed", event.value.event.payload.type);
}

test "mouse release uses the Rex block.event button names" {
    const request = try encodeRequest(std.testing.allocator, BlockMouse, "5", .{
        .session_id = "s",
        .block_id = "b",
        .event = .{ .payload = .{ .x = 4, .y = 1, .action = .release, .button = .left } },
    });
    defer std.testing.allocator.free(request);
    try std.testing.expectEqualStrings(
        \\{"type":"request","id":"5","method":"block.event","payload":{"session_id":"s","block_id":"b","event":{"type":"mouse","payload":{"x":4,"y":1,"action":"release","button":"left","mods":""}}}}
    , request);
}

test "wheel input targets a block without going through paste or key bindings" {
    const request = try encodeRequest(std.testing.allocator, BlockWheel, "4", .{
        .session_id = "s",
        .block_id = "b",
        .event = .{ .payload = .{ .x = 4, .y = 1, .delta_y = -1 } },
    });
    defer std.testing.allocator.free(request);
    try std.testing.expectEqualStrings(
        \\{"type":"request","id":"4","method":"block.event","payload":{"session_id":"s","block_id":"b","event":{"type":"wheel","payload":{"x":4,"y":1,"delta_x":0,"delta_y":-1,"mods":""}}}}
    , request);
}

test "encode key event with no optional fields" {
    const alloc = std.testing.allocator;
    const request = try encodeRequest(alloc, ClientKey, "3", .{
        .session_id = "session:abc",
        .key = .{ .key = "enter" },
    });
    defer alloc.free(request);
    try std.testing.expectEqualStrings(
        \\{"type":"request","id":"3","method":"client.key","payload":{"session_id":"session:abc","key":{"key":"enter","mods":"","consumed_mods":"","text":"","unshifted_codepoint":0,"composing":false,"action":"press"}}}
    , request);
}

test "new terminal layouts inherit the foreground cwd with a shell fallback" {
    const alloc = std.testing.allocator;
    var process: TerminalProcess.Result = .{ .foreground = .{ .cwd = "/work/my repo" }, .child = .{ .cwd = "/home/me" } };
    const layout = ShellLayout.init(process.directory(), null);
    const split = try encodeRequest(alloc, SessionNewSplit, "1", .{ .session_id = "s", .anchor_id = "b", .direction = .vertical, .side = .after, .layout = layout });
    defer alloc.free(split);
    const window = try encodeRequest(alloc, NewWindow, "2", .{ .session_id = "s", .layout = layout });
    defer alloc.free(window);
    for ([_][]const u8{ split, window }) |request| {
        try std.testing.expect(std.mem.indexOf(u8, request, "\"options\":{\"cwd\":\"/work/my repo\"}") != null);
    }
    process.foreground = .{};
    try std.testing.expectEqualStrings("/home/me", process.directory().?);
    process.child = null;
    try std.testing.expect(ShellLayout.init(process.directory(), null).block.options == null);
}

test "shell editing mode is sent as an environment variable alongside cwd" {
    const layout = ShellLayout.init("/work", .vi);
    const request = try encodeRequest(std.testing.allocator, NewSession, "1", .{ .initial_windows = .{.{ .layout = layout }} });
    defer std.testing.allocator.free(request);
    try std.testing.expect(std.mem.indexOf(u8, request, "\"cwd\":\"/work\",\"env\":{\"REX4L_SHELL_MODE\":\"vi\"}") != null);
}
