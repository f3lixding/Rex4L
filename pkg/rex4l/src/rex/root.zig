//! Public entry point for the Rex client. The WebSocket transport stays internal.
pub const Hosts = @import("Hosts.zig");
pub const Client = @import("Client.zig");
pub const protocol = @import("protocol.zig");
pub const SessionOverview = @import("SessionOverview.zig");
pub const TerminalStream = @import("TerminalStream.zig");

test {
    _ = Hosts;
    _ = Client;
    _ = protocol;
    _ = SessionOverview;
    _ = TerminalStream;
    _ = @import("Websocket.zig");
}
