const std = @import("std");
const objc = @import("objc");
const Device = @import("renderer/metal/Device.zig");
const Shaders = @import("renderer/metal/shaders.zig").Shaders;

pub fn main(init: std.process.Init) !void {
    const globals = @import("global.zig");
    try globals.init(.{ .tool = init.minimal });
    defer globals.deinit();
    const alloc = init.gpa;
    const pool = objc.AutoreleasePool.init();
    defer pool.deinit();
    const device = try Device.init(alloc, .{});
    defer device.deinit(alloc);
    var shaders = try Shaders.init(alloc, device.device, &.{}, .bgra8unorm_srgb);
    defer shaders.deinit(alloc);
    std.debug.print("Ghostty Metal shader pipelines loaded\n", .{});
}
