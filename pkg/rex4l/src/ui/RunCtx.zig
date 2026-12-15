//! Nonblocking UI-to-app dispatch. The callback copies borrowed arguments.
const RunCtx = @This();
const commands = @import("../command.zig");

pub const RunCtxError = error{ OutOfMemory, QueueFull, ShuttingDown, NotReady, MissingTarget };
pub const OpenMode = commands.OpenMode;
pub const Size = commands.Size;

ptr: *anyopaque,
border: @import("../config.zig").Border = .{},
bindings: []const @import("../keymap.zig").Binding = &.{},
enqueue: *const fn (*anyopaque, commands.Context, commands.Command) RunCtxError!void,

pub fn dispatch(self: RunCtx, context: commands.Context, command: commands.Command) RunCtxError!void {
    return self.enqueue(self.ptr, context, command);
}
