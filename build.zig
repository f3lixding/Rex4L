const std = @import("std");
const ghostty_renderer = @import("pkg/ghostty-renderer/build.zig");

pub fn build(b: *std.Build) void {
    const run_target = b.option([]const u8, "run-target", "target to run");

    var default_target: std.Target.Query = .{};
    // See flake for this ENV
    if (b.graph.environ_map.get("REX4L_DYNAMIC_LINKER")) |loader_path| {
        // A Nix sandbox has no system loader for Zig to inspect. Specify
        // glibc for native dependencies and for host tools such as framegen.
        default_target.dynamic_linker = .init(loader_path);
        if (b.graph.environ_map.get("ZIG_LIBC") != null) {
            default_target.abi = .gnu;
            b.graph.host = b.resolveTargetQuery(default_target);
        }
    }
    const target = b.standardTargetOptions(.{
        .default_target = default_target,
    });

    const optimize = b.standardOptimizeOption(.{});
    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize, .@"emit-lib-vt" = false, .@"app-runtime" = .none, .@"emit-docs" = false, .simd = false });
    const vt = @import("pkg/ghostty-renderer/core_build.zig").core(b, ghostty);
    const render_module = ghostty_renderer.addModule(b, target, optimize, bindings, vt);
    const gpu_smoke = b.addExecutable(.{
        .name = "ghostty-gpu-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pkg/ghostty-renderer/gpu_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ghostty-renderer", .module = render_module },
                .{ .name = "ghostty-vt", .module = vt },
                .{ .name = "gobject", .module = bindings.module("gobject2") },
            },
        }),
    });
    b.step("test-ghostty-gpu", "Render and validate a Ghostty background frame using EGL").dependOn(&b.addRunArtifact(gpu_smoke).step);

    const tutorial_run = registerTutorialTargets(
        b,
        run_target,
        bindings,
        .{ .target = target, .optimize = optimize },
    ) catch |err| std.debug.panic("could not register GTK tutorials: {s}", .{@errorName(err)});

    const app = b.dependency("rex4l_app", .{ .target = target, .optimize = optimize });
    const mod = app.module("Rex4L");
    // Preserve the workspace's public module for downstream consumers.
    b.modules.put(b.allocator, "Rex4L", mod) catch @panic("OOM");
    addGTKToModule(mod, bindings);
    mod.addImport("ghostty-renderer", render_module);
    mod.addImport("ghostty-vt", vt);

    const main = app.module("main");
    // Dependency target arguments omit the workspace's custom ELF interpreter.
    main.resolved_target = target;
    if (b.graph.environ_map.get("REX4L_DYNAMIC_LINKER")) |loader| {
        if (std.fs.path.dirname(loader)) |dir| main.addRPath(.{ .cwd_relative = dir });
    }
    main.addImport("ghostty-core", vt);
    const exe = b.addExecutable(.{
        .name = "Rex4L",
        .root_module = main,
        // Zig 0.17's LLVM backend segfaults compiling this executable in fast mode.
        .use_llvm = if (optimize == .fast and target.result.cpu.arch == .x86_64) false else null,
    });

    b.installArtifact(exe);
    b.installFile("pkg/ghostty-renderer/LICENSE", "share/licenses/Rex4L/Ghostty-LICENSE");

    const run_step = b.step("run", "Run the app or the selected GTK tutorial");
    if (tutorial_run) |step| {
        run_step.dependOn(step);
    } else {
        const run_cmd = b.addRunArtifact(exe);
        run_step.dependOn(&run_cmd.step);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();
    }

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = render_module })).step);
}

fn addGTKToModule(mod: *std.Build.Module, gobject: *std.Build.Dependency) void {
    const gtk_imports = .{
        .{ "gtk", "gtk4" },
        .{ "cairo", "cairo1" },
        .{ "gdk", "gdk4" },
        .{ "glib", "glib2" },
        .{ "gio", "gio2" },
        .{ "gobject", "gobject2" },
    };
    inline for (gtk_imports) |import| {
        const name, const module = import;
        mod.addImport(name, gobject.module(module));
    }
}

fn registerTutorialTargets(
    b: *std.Build,
    run_target: ?[]const u8,
    bindings: *std.Build.Dependency,
    opts: struct { optimize: std.builtin.Optimize, target: std.Build.ResolvedTarget },
) !?*std.Build.Step {
    const io = b.graph.io;
    const tutorials_dir = "pkg/rex4l/src/gtk_tutorials";
    b.dependOnDirectoryContents(b.path(tutorials_dir));
    const dir = try b.root.openDir(io, tutorials_dir, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(b.allocator);
    defer walker.deinit();

    var selected: ?*std.Build.Step = null;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ tutorials_dir, entry.path })));
            continue;
        }
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const name = b.dupe(std.fs.path.stem(entry.basename));
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.pathJoin(&.{ tutorials_dir, entry.path })),
                .target = opts.target,
                .optimize = opts.optimize,
            }),
        });
        addGTKToModule(exe.root_module, bindings);

        const run_cmd = b.addRunArtifact(exe);
        run_cmd.addPassthruArgs();
        const step = b.step(b.fmt("run-{s}", .{name}), b.fmt("Run the {s} GTK tutorial", .{name}));
        step.dependOn(&run_cmd.step);

        if (run_target) |requested| {
            if (std.mem.eql(u8, requested, name)) selected = step;
        }
    }

    return selected;
}
