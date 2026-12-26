const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bindings = b.dependency("gobject", .{ .target = target, .optimize = optimize });
    const macos = target.result.os.tag == .macos;
    if (macos) {
        var seen: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
        for ([_][]const u8{ "gtk4", "cairo1" }) |name| normalizeMacLibraries(b, bindings.module(name), &seen);
    }
    const choice = b.option([]const u8, "macos-renderer", "macOS renderer: software (default) or metal") orelse "software";
    const metal = std.mem.eql(u8, choice, "metal");
    if (!metal and !std.mem.eql(u8, choice, "software")) @panic("expected -Dmacos-renderer=software or metal");
    const enable_smoke = b.option(bool, "ghostty-metal-smoke", "Enable the standalone Ghostty Metal smoke test") orelse false;
    if ((metal or enable_smoke) and !macos) @panic("the Metal renderer requires a macOS target");

    const cores = @import("core_build.zig");
    const metal_core = if (metal or enable_smoke) cores.metalCore(b, target, optimize) else null;
    const core = if (metal) metal_core.? else blk: {
        const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize, .@"emit-lib-vt" = macos, .@"app-runtime" = .none, .@"emit-docs" = false, .simd = false });
        break :blk if (macos) ghostty.module("ghostty-vt") else cores.core(b, ghostty);
    };

    const font_config = b.createModule(.{
        .root_source_file = b.path("src/FontConfig.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (metal_core) |module| module.addImport("font-config", font_config);
    if (!macos) core.addImport("font-config", font_config);
    if (optimize == .debug) disableSlowVtChecks(b, core);
    b.modules.put(b.allocator, "ghostty-core", core) catch @panic("OOM");

    const presentation = b.addModule("ghostty-renderer", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ghostty-vt", .module = core },
            .{ .name = "font-config", .module = font_config },
            .{ .name = "gtk", .module = bindings.module("gtk4") },
            .{ .name = "gdk", .module = bindings.module("gdk4") },
            .{ .name = "glib", .module = bindings.module("glib2") },
            .{ .name = "gobject", .module = bindings.module("gobject2") },
        },
    });

    if (metal) {
        presentation.addCSourceFile(.{ .file = b.path("src/metal_blit.c") });
        presentation.linkFramework("OpenGL", .{});
    }
    const tests = b.addTest(.{ .root_module = presentation });
    if (metal) tests.bundle_ubsan_rt = true;
    b.step("test", "Run renderer tests").dependOn(&b.addRunArtifact(tests).step);
    if (metal_core) |module| {
        const smoke = cores.addMetalSmoke(b, target, optimize, module);
        const options = b.addOptions();
        options.addOption(bool, "presentation", metal);
        smoke.addOptions("smoke_options", options);
        if (metal) {
            smoke.addImport("presentation", presentation);
            smoke.addImport("gtk", bindings.module("gtk4"));
            smoke.addImport("gdk", bindings.module("gdk4"));
            smoke.addImport("gobject", bindings.module("gobject2"));
        }
    }
    if (macos) return;

    for ([_]bool{ false, true }) |dmabuf| {
        const smoke = b.addExecutable(.{
            .name = if (dmabuf) "ghostty-dmabuf-smoke" else "ghostty-gpu-smoke",
            .root_module = b.createModule(.{
                .root_source_file = b.path("gpu_smoke.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "ghostty-vt", .module = core }},
            }),
        });
        const options = b.addOptions();
        options.addOption(bool, "dmabuf", dmabuf);
        smoke.root_module.addOptions("smoke_options", options);
        if (dmabuf) {
            smoke.root_module.addImport("presentation", presentation);
            smoke.root_module.addImport("gtk", bindings.module("gtk4"));
            smoke.root_module.addImport("gdk", bindings.module("gdk4"));
            smoke.root_module.addImport("gobject", bindings.module("gobject2"));
        }
        const step = if (dmabuf)
            b.step("test-ghostty-dmabuf", "Verify GTK DMA-BUF snapshots against EGL readback")
        else
            b.step("test-ghostty-gpu", "Validate Ghostty rendering using EGL");
        step.dependOn(&b.addRunArtifact(smoke).step);
    }
}

// Ghostty hardcodes slow_runtime_safety in Config.terminalOptions. Keep the
// Debug compiler settings and normal safety checks, but skip the expensive
// screen/page integrity scans during VT updates. Don't edit the dependency.
fn disableSlowVtChecks(b: *std.Build, core: *std.Build.Module) void {
    const upstream = core.import_table.get("terminal_options") orelse @panic("missing Ghostty terminal_options");
    const path = upstream.root_source_file.?;
    const step = b.graph.generated_files.items[@backingInt(path.generated.index)];
    const options = step.cast(std.Build.Step.Options) orelse @panic("unexpected Ghostty terminal_options generator");
    const source = options.contents.items;
    const check = "pub const slow_runtime_safety: bool = true;";
    if (std.mem.count(u8, source, check) != 1) @panic("Ghostty slow_runtime_safety changed; review Debug override");
    const patched = std.mem.replaceOwned(u8, b.allocator, source, check, "pub const slow_runtime_safety: bool = false;") catch @panic("OOM");
    const file = b.addWriteFiles().add("terminal_options.zig", patched);
    core.addImport("terminal_options", b.createModule(.{ .root_source_file = file }));
}

// Zig 0.17's Mach-O linker emits duplicate load commands when multiple
// pkg-config packages expand to the same -l flag. Resolve the flags first so
// Zig can deduplicate the system library names across the module graph.
fn normalizeMacLibraries(b: *std.Build, module: *std.Build.Module, seen: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) void {
    if ((seen.getOrPut(b.allocator, module) catch @panic("OOM")).found_existing) return;
    const items = b.allocator.dupe(std.Build.Module.LinkObject, module.link_objects.items) catch @panic("OOM");
    module.link_objects.clearRetainingCapacity();
    for (items) |item| {
        if (item == .system_lib and item.system_lib.use_pkg_config != .no) {
            const flags = b.run(&.{ "pkg-config", "--libs-only-L", "--libs-only-l", item.system_lib.name });
            var it = std.mem.tokenizeAny(u8, flags, " \t\r\n");
            while (it.next()) |flag| {
                if (std.mem.startsWith(u8, flag, "-L")) module.addLibraryPath(.{ .cwd_relative = flag[2..] });
                if (std.mem.startsWith(u8, flag, "-l")) module.linkSystemLibrary(flag[2..], .{ .use_pkg_config = .no });
            }
        } else module.link_objects.append(b.allocator, item) catch @panic("OOM");
    }
    for (module.import_table.values()) |dep| normalizeMacLibraries(b, dep, seen);
}
