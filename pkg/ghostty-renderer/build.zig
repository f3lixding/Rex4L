const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize, .@"emit-lib-vt" = false, .@"app-runtime" = .none, .@"emit-docs" = false, .simd = false });
    const core = @import("core_build.zig").core(b, ghostty);

    b.modules.put(b.allocator, "ghostty-core", core) catch @panic("OOM");

    const presentation = b.addModule("ghostty-renderer", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ghostty-vt", .module = core },
            .{ .name = "gtk", .module = bindings.module("gtk4") },
            .{ .name = "gdk", .module = bindings.module("gdk4") },
            .{ .name = "glib", .module = bindings.module("glib2") },
            .{ .name = "gobject", .module = bindings.module("gobject2") },
        },
    });

    const smoke = b.addExecutable(.{
        .name = "ghostty-gpu-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("gpu_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ghostty-vt", .module = core }},
        }),
    });

    b.step("test-ghostty-gpu", "Validate Ghostty rendering using EGL").dependOn(&b.addRunArtifact(smoke).step);
    b.step("test", "Run renderer tests").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = presentation })).step);
}
