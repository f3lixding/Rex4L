const std = @import("std");

fn findCompile(step: *std.Build.Step) ?*std.Build.Step.Compile {
    for (step.dependencies.items) |source| if (source.cast(std.Build.Step.Compile)) |compile| return compile;
    return null;
}

/// Reuse the SDK, font libraries and embedded shader library configured by
/// Ghostty's full test build. No Ghostty application is built or launched.
pub fn metalCore(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const dep = b.dependency("ghostty", .{
        .target = target,
        .optimize = optimize,
        .@"emit-lib-vt" = false,
        .@"emit-test-exe" = true,
        .@"app-runtime" = .none,
        .@"emit-xcframework" = false,
        .@"emit-macos-app" = false,
        .@"emit-docs" = false,
        .simd = false,
        .sentry = false,
    });
    const test_step = dep.builder.top_level_steps.get("test").?;
    const module = for (test_step.step.dependencies.items) |step| {
        if (step.cast(std.Build.Step.InstallArtifact) == null) continue;
        const compile = findCompile(step) orelse continue;
        if (std.mem.eql(u8, compile.name, "ghostty-test")) break compile.root_module;
    } else @panic("missing Ghostty full test build module");
    const tree = b.addWriteFiles();
    const overrides = &.{ "renderer/generic.zig", "renderer/Options.zig", "renderer/Metal.zig" };
    _ = tree.addCopyDirectory(dep.path("src"), "", .{ .exclude_extensions = overrides });
    inline for (overrides.*) |path| _ = tree.addCopyFile(b.path("upstream/" ++ path), path);
    module.root_source_file = tree.addCopyFile(b.path("PaneRenderer.zig"), "PaneRenderer.zig");
    module.resolved_target = target;
    module.optimize = optimize;
    module.linkFramework("Metal", .{});
    return module;
}

pub fn addMetalSmoke(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, module: *std.Build.Module) *std.Build.Module {
    const smoke = b.addExecutable(.{
        .name = "ghostty-metal-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("metal_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ghostty-core", .module = module }},
        }),
    });
    smoke.bundle_ubsan_rt = true;
    b.step("test-ghostty-metal", "Verify offscreen Ghostty rendering on Metal").dependOn(&b.addRunArtifact(smoke).step);
    return smoke.root_module;
}

/// Upstream only publishes the VT module. Reuse the dependency setup of its
/// Linux library, but compile our pane entrypoint rather than the embedded app.
pub fn core(b: *std.Build, dep: *std.Build.Dependency) *std.Build.Module {
    const library = for (dep.builder.getInstallStep().dependencies.items) |step| {
        const file = step.cast(std.Build.Step.InstallFile) orelse continue;
        if (!std.mem.eql(u8, file.dest_rel_path, "ghostty-internal.so")) continue;
        break findCompile(&file.step) orelse @panic("Ghostty library compile step missing");
    } else @panic("missing Linux Ghostty library module");
    const module = library.root_module;
    // Ghostty's OpenGL dependency defaults to the build host. Translate EGL
    // for the target instead: EGLNativeDisplayType differs on macOS and Linux.
    const target = module.resolved_target.?;
    if (target.result.os.tag != b.graph.host.result.os.tag) {
        if (dep.builder.lazyDependency("opengl", .{ .target = target, .optimize = module.optimize.? })) |gl|
            module.addImport("opengl", gl.module("opengl"));
    }
    module.addIncludePath(dep.path("vendor/glad/include"));
    inline for (.{ "gl.c", "glad_egl.c" }) |src| module.addCSourceFile(.{ .file = dep.path("vendor/glad/src/" ++ src) });
    module.linkSystemLibrary("egl", .{ .use_pkg_config = .force });
    const tree = b.addWriteFiles();
    _ = tree.addCopyDirectory(dep.path("src"), "", .{ .exclude_extensions = &.{ "renderer/generic.zig", "renderer/OpenGL.zig", "renderer/Options.zig", "renderer/opengl/Frame.zig" } });
    inline for (.{ "renderer/generic.zig", "renderer/OpenGL.zig", "renderer/Options.zig", "renderer/opengl/Frame.zig" }) |path| {
        _ = tree.addCopyFile(b.path("upstream/" ++ path), path);
    }
    module.root_source_file = tree.addCopyFile(b.path("PaneRenderer.zig"), "PaneRenderer.zig");
    return module;
}
