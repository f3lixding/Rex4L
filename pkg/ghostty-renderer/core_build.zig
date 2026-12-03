const std = @import("std");

fn findCompile(step: *std.Build.Step) ?*std.Build.Step.Compile {
    for (step.dependencies.items) |source| if (source.cast(std.Build.Step.Compile)) |compile| return compile;
    return null;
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
    module.addIncludePath(dep.path("vendor/glad/include"));
    inline for (.{ "gl.c", "glad_egl.c" }) |src| module.addCSourceFile(.{ .file = dep.path("vendor/glad/src/" ++ src) });
    module.linkSystemLibrary("egl", .{ .use_pkg_config = .force });
    const tree = b.addWriteFiles();
    _ = tree.addCopyDirectory(dep.path("src"), "", .{ .exclude_extensions = &.{ "renderer/generic.zig", "renderer/OpenGL.zig", "renderer/Options.zig", "renderer/opengl/Frame.zig" } });
    inline for (.{ "renderer/generic.zig", "renderer/OpenGL.zig", "renderer/Options.zig", "renderer/opengl/Frame.zig" }) |path| {
        _ = tree.addCopyFile(b.path("pkg/ghostty-renderer/upstream/" ++ path), path);
    }
    module.root_source_file = tree.addCopyFile(b.path("pkg/ghostty-renderer/PaneRenderer.zig"), "PaneRenderer.zig");
    return module;
}
