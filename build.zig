const std = @import("std");

pub fn build(b: *std.Build) void {
    const app = b.dependency("rex4l_app", .{
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .@"run-target" = b.option([]const u8, "run-target", "GTK tutorial to run instead of Rex4L"),
        .@"macos-renderer" = b.option([]const u8, "macos-renderer", "macOS renderer: software (default) or metal") orelse "software",
        .@"ghostty-metal-smoke" = b.option(bool, "ghostty-metal-smoke", "Enable the standalone Ghostty Metal smoke test") orelse false,
    });

    b.modules.put(b.allocator, "Rex4L", app.module("Rex4L")) catch @panic("OOM");
    b.getInstallStep().dependOn(app.builder.getInstallStep());

    var steps = app.builder.top_level_steps.iterator();
    while (steps.next()) |entry| {
        const name = entry.key_ptr.*;
        if (std.mem.eql(u8, name, "install") or std.mem.eql(u8, name, "uninstall")) continue;
        const step = entry.value_ptr.*;
        b.step(name, step.description).dependOn(&step.step);
    }
}
