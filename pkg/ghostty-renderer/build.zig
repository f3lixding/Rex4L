const std = @import("std");

pub fn addModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.Optimize, bindings: *std.Build.Dependency, vt: *std.Build.Module) *std.Build.Module {
    return b.addModule("ghostty-renderer", .{
        .root_source_file = b.path("pkg/ghostty-renderer/src/RenderSurface.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ghostty-vt", .module = vt },
            .{ .name = "gtk", .module = bindings.module("gtk4") },
            .{ .name = "gdk", .module = bindings.module("gdk4") },
            .{ .name = "glib", .module = bindings.module("glib2") },
            .{ .name = "gobject", .module = bindings.module("gobject2") },
        },
    });
}
