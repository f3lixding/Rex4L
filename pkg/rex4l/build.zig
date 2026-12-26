const std = @import("std");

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
    const macos_renderer = b.option([]const u8, "macos-renderer", "macOS renderer: software (default) or metal") orelse "software";
    // The upstream test build used as the Metal module template links
    // instrumented C archives even when the Rex4L executable is ReleaseFast.
    const metal = std.mem.eql(u8, macos_renderer, "metal");
    const Renderer = enum { software, metal, opengl };
    const backend: Renderer = if (target.result.os.tag != .macos) .opengl else if (metal) .metal else .software;
    const options = b.addOptions();
    options.addOption(Renderer, "renderer", backend);
    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const renderer = b.dependency("ghostty_renderer", .{
        .target = target,
        .optimize = optimize,
        .@"dynamic-linker" = if (target.query.dynamic_linker) |linker| linker.get() else null,
        .@"macos-renderer" = macos_renderer,
        .@"ghostty-metal-smoke" = b.option(bool, "ghostty-metal-smoke", "Enable the standalone Ghostty Metal smoke test") orelse false,
    });
    const vt = renderer.module("ghostty-core");
    for ([_][]const u8{ "test-ghostty-gpu", "test-ghostty-dmabuf", "test-ghostty-metal" }) |name| {
        if (renderer.builder.top_level_steps.get(name)) |step|
            b.step(name, step.description).dependOn(&step.step);
    }

    const tutorial_run = registerTutorialTargets(
        b,
        run_target,
        bindings,
        .{ .target = target, .optimize = optimize },
    ) catch |err| std.debug.panic("could not register GTK tutorials: {s}", .{@errorName(err)});

    const mod = b.addModule("Rex4L", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    mod.addOptions("build_options", options);
    mod.addAnonymousImport("Rex4L.svg", .{ .root_source_file = b.path("../../assets/macos/Rex4L.svg") });
    mod.link_libc = true;
    mod.linkSystemLibrary("lua", .{ .use_pkg_config = .force });
    addGTKToModule(mod, bindings);
    mod.addImport("ghostty-renderer", renderer.module("ghostty-renderer"));
    mod.addImport("ghostty-vt", vt);

    const main = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize });
    main.addImport("Rex4L", mod);
    if (b.graph.environ_map.get("REX4L_DYNAMIC_LINKER")) |loader| {
        if (std.fs.path.dirname(loader)) |dir| main.addRPath(.{ .cwd_relative = dir });
    }
    main.addImport("ghostty-core", vt);
    const exe = b.addExecutable(.{
        .name = "Rex4L",
        .root_module = main,
        .use_llvm = if (target.result.cpu.arch == .x86_64) switch (optimize) {
            .debug => true, // Avoid misaligned vector stores in the VT rendering path.
            .fast => false, // Zig 0.17's LLVM backend crashes compiling this executable.
            else => null,
        } else null,
    });

    if (metal) exe.bundle_ubsan_rt = true;
    b.installArtifact(exe);
    b.getInstallStep().dependOn(&b.addInstallFile(renderer.path("LICENSE"), "share/licenses/Rex4L/Ghostty-LICENSE").step);

    const run_step = b.step("run", "Run the app or the selected GTK tutorial");
    if (tutorial_run) |step| {
        run_step.dependOn(step);
    } else {
        const run_cmd = b.addRunArtifact(exe);
        run_step.dependOn(&run_cmd.step);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();
    }

    if (target.result.os.tag == .macos) {
        const bench = b.addExecutable(.{
            .name = "bench-mac-pane",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/bench_mac_pane.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        if (metal) bench.bundle_ubsan_rt = true;
        addGTKToModule(bench.root_module, bindings);
        bench.root_module.addImport("ghostty-renderer", renderer.module("ghostty-renderer"));
        bench.root_module.addImport("ghostty-vt", vt);
        b.step("bench-mac-pane", "Measure frame work for the selected macOS renderer").dependOn(&b.addRunArtifact(bench).step);
    }

    const mod_tests = b.addTest(.{
        // The x86_64 debug backend faults on VT vector stores in the emulator test.
        .use_llvm = if (optimize == .debug and target.result.cpu.arch == .x86_64) true else null,
        .root_module = mod,
    });
    if (metal) mod_tests.bundle_ubsan_rt = true;
    const run_mod_tests = b.addRunArtifact(mod_tests);
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    if (metal) exe_tests.bundle_ubsan_rt = true;
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&renderer.builder.top_level_steps.get("test").?.step);
}

fn addGTKToModule(mod: *std.Build.Module, gobject: *std.Build.Dependency) void {
    const gtk_imports = .{
        .{ "gtk", "gtk4" },
        .{ "cairo", "cairo1" },
        .{ "pango", "pango1" },
        .{ "pangocairo", "pangocairo1" },
        .{ "gdk", "gdk4" },
        .{ "gsk", "gsk4" },
        .{ "graphene", "graphene1" },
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
    const tutorials_dir = "src/gtk_tutorials";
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
