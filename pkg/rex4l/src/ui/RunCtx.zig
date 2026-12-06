//! UI-to-app commands. The owner of `ptr` must outlive any UI callback using it.
//! Callbacks queue work without waiting for Rex. If queued work outlives the
//! call, the callback must copy borrowed arguments, including KeyEvent slices.
const RunCtx = @This();
const KeyEvent = @import("../rex/root.zig").protocol.KeyEvent;

/// Local dispatch failures. Rex replies are reported separately.
pub const RunCtxError = error{ OutOfMemory, QueueFull, ShuttingDown, NotReady };

ptr: *anyopaque,
vtable: *const VTable,

pub const OpenMode = enum { subscribe, retire, verify_stream_close, request, take };
pub const VTable = struct {
    open_window: *const fn (*anyopaque, []const u8, []const []const u8, OpenMode) RunCtxError!void,
    resize_pane: *const fn (*anyopaque, []const u8, []const u8, Size) RunCtxError!void,
    send_key: *const fn (ctx: *anyopaque, session_id: []const u8, block_id: []const u8, key: KeyEvent) RunCtxError!void,
};

pub const Size = struct { columns: u16, rows: u16, cell_width_px: u16, cell_height_px: u16 };

pub fn openWindow(self: RunCtx, session_id: []const u8, blocks: []const []const u8, mode: OpenMode) RunCtxError!void {
    return self.vtable.open_window(self.ptr, session_id, blocks, mode);
}

pub fn resizePane(self: RunCtx, session: []const u8, block: []const u8, size: Size) RunCtxError!void {
    return self.vtable.resize_pane(self.ptr, session, block, size);
}

pub fn sendKey(self: RunCtx, session_id: []const u8, block_id: []const u8, key: KeyEvent) RunCtxError!void {
    return self.vtable.send_key(self.ptr, session_id, block_id, key);
}
