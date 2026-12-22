# Temporary plan: use Ghostty’s Metal renderer on macOS

**Goal:** Keep held-key scrolling responsive when a terminal application shifts or redraws the entire page. Reuse Ghostty’s generic renderer, shaping cache, glyph atlas and Metal backend rather than building a parallel Pango cache. Keep Rex sessions, terminal replicas, input and GTK layout unchanged.

**Starting point:** `pkg/ghostty-renderer/build.zig.zon` pins Ghostty at `573c4a21e02311ae87844af26b6a7a179f82858e`. Linux uses the generic renderer with OpenGL/EGL. macOS imports only `ghostty-vt` and paints with `pkg/rex4l/src/ui/MacPane.zig`. Ghostty’s `src/renderer/Metal.zig` normally attaches an `IOSurfaceLayer` to a native view. The integration must present individual panes inside GTK without taking over the window’s native layer.

**Migration rule:** Keep the software path available until Phase 4 passes. Make each phase independently testable. Use the pinned source and small, documented adaptations in `pkg/ghostty-renderer/`; never edit `zig-pkg/`. Do not change Linux rendering behavior to accommodate Metal.

## Phase 1 — Compile Ghostty’s Metal renderer

- [x] Record the working toolchain and baseline: Zig 0.17.0, Xcode 27.3 with its Metal Toolchain component, and passing `zig build` / `zig build test` on macOS. The reproducible software baseline is `zig build bench-mac-pane -Doptimize=ReleaseFast`: on the reference Mac, 150×50 at 2×, typing measured 0.71 ms median and scrolling down measured 18.86 ms median / 20.05 ms p95, excluding GTK presentation.
- [ ] Verify shader loading from the finished app bundle. The standalone smoke test reuses pinned Ghostty’s SDK, CoreText, Objective-C bindings and embedded `ghostty_metallib`. Run `zig build test-ghostty-metal -Dghostty-metal-smoke=true`. If `xcrun -sdk macosx metal -v` fails, complete Xcode’s first-launch setup and install the Metal Toolchain with `xcodebuild -downloadComponent MetalToolchain`.
- [x] Add `-Dmacos-renderer=metal`, retaining `software` as the default. Wire it through the root build, `pkg/rex4l/build.zig` and `pkg/ghostty-renderer/build.zig`.
- [ ] Split the Linux-only library lookup and EGL setup out of the shared work in `pkg/ghostty-renderer/core_build.zig`. Build the Metal variant from the same Ghostty source as the VT state so the renderer and app share terminal types. Review the local `upstream/renderer/` adaptations for OpenGL-only assumptions.
- [ ] Compile and link a minimal macOS target that actually instantiates the renderer and loads its shaders; an unused Zig import is not sufficient.

**Exit:** The Metal target builds and links on macOS. Existing software builds and tests still pass. Verify Linux builds on Linux or in CI.

## Phase 2 — Render and verify an offscreen pane

- [ ] Generalize `pkg/ghostty-renderer/PaneRenderer.zig` around the existing host and pane lifecycle. Share font grids where supported, keep renderer state alive across frames and expose cell metrics, copy-mode state and resize without exposing graphics APIs to the UI.
- [x] Adapt Ghostty’s Metal initialization, sizing and presentation to use a pane-sized offscreen target rather than a native view. Preserve the upstream generic renderer, text shaping, glyph caching and shaders.
- [x] Establish a correctness-first readback: wait for GPU completion, then copy strided IOSurface data into owned, tightly packed top-down Display P3 BGRA pixels. The consumer never holds a swap-chain target. Asynchronous submission and GTK texture ownership remain Phase 3 work.
- [x] Add a macOS GPU smoke test, analogous to `pkg/ghostty-renderer/gpu_smoke.zig`, runnable without GTK or a Rex server. Render known VT input, check foreground/background pixels and cursor changes, then exercise repeated frames, scrolling, resize and teardown. Verify cache reuse with counters or instrumentation.

**Exit:** The smoke test passes on real Metal hardware. Repeated frames update correctly, and holding a prior frame across redraw or resize does not corrupt it. Missing hardware is reported as untested, not a pass.

## Phase 3 — Present Metal frames in GTK

- [ ] Route `pkg/rex4l/src/ui/TerminalView.zig` through the selected backend. Replace assumptions based solely on `macos` with backend-provided metrics and frame metadata. Keep the existing `RenderSurface` widget and GTK pane composition.
- [x] Present completed frames through a `GdkTexture`, tagging Metal’s Display P3 color state and retaining storage until GTK releases it. The opt-in app built and presented a live pane against a disposable local Rex server. Multi-pane lifecycle testing is still pending.
- [x] Bound frames in flight to one per pane. Snapshot the VT on GTK, draw and wait for the GPU on a worker, and publish completed pixels on GTK. Coalesce requests, discard stale results and join jobs before renderer replacement or teardown. In a 35-step `tuicr` probe the median GTK frame preparation time was 1.02 ms, versus 3.79 ms for the old synchronous path. This excludes final presentation and does not measure key-to-display latency.
- [ ] Extend `REX4L_TRACE_FRAMES=1` on macOS to distinguish scheduling delay, CPU preparation, GPU completion, readback and GTK handoff. Do not label texture submission as physical display time.
- [ ] Check whether the supported GTK/GDK version can safely import an `IOSurface` without copying. Pursue that route if supported and measurements justify it; do not require zero-copy for the first working path.

**Exit:** The opt-in app shows live terminals, including multiple panes, at the correct size and orientation. Switching, resizing and closing panes under continuous output produces no stale frames or crashes. The software option still works.

## Phase 4 — Prove responsiveness and feature parity

- [x] Compare both backends with `zig build bench-mac-pane -Doptimize=ReleaseFast -Dmacos-renderer={software,metal}` (run once per backend). On the same Mac with Menlo, 150×50 cells, 2× scale and 2550×1650 pixels, down-scroll measured 19.03/19.45 ms median/p95 in software and 1.99/2.38 ms on Metal. Typing measured 0.71/0.78 ms in software and 2.12/2.49 ms on Metal. These are renderer-only timings (including synchronous GPU completion and readback for Metal), not key-to-display latency. Investigate the increased typing cost before changing defaults.
- [ ] Measure typing, cursor-only movement, single-line scrolling in both directions, scrolling inside a region and full-page redraws. Include a real held-key list test: move the highlight, cross the viewport edge, reverse direction and release. Record median and p95 timings, frame cadence and delay after release. Compare completed frames, not just GPU submission time.
- [ ] Target p95 frame work below 16.7 ms at 60 Hz on the reference workload, with no growing input backlog or typing regression. Check high-refresh displays separately when available. If the target is missed, use traces to locate the cost before switching defaults.
- [ ] Verify font configuration, fallback, icons, combining characters, wide glyphs, colors, decorations, cursor focus, copy-mode selection and frozen viewport, live output after exit, zoom, display scale changes, resize and pane transitions. Compare behavior and geometry rather than requiring identical font rasterization.
- [ ] Test sustained scrolling and repeated pane creation/destruction for retained textures, GPU resources and memory growth. Verify startup and failure behavior on supported macOS versions. Run app tests, Metal smoke tests and the packaged macOS app; run Linux tests and `zig build test-ghostty-gpu` on an EGL-capable host.

**Exit:** Record results and remaining limitations in the change review. Switch the default only after responsiveness and correctness checks pass. Keep software available if a supported configuration still requires it.

## Phase 5 — Switch defaults, retire software and delete this plan

- [ ] Make Metal the macOS default. Verify a clean build, normal launch and packaged launch without special flags. Keep a known-good rollback revision.
- [ ] Port useful `MacPane.zig` regression tests to shared or Metal tests before removing the software renderer, temporary selector and obsolete imports. Remove only dependencies no longer used elsewhere; GTK UI and previews may still need Cairo/Pango.
- [ ] Update `README.md`, `pkg/ghostty-renderer/README.md` and the packaging instructions with supported platforms, build prerequisites, renderer architecture, test commands and any readback limitations. Preserve upstream attribution and document local adaptations.
- [ ] Repeat the final macOS and Linux checks after cleanup. Move any deferred work to `TODO.md` and retain benchmark instructions with the tests.
- [ ] **Last step: delete `METAL_RENDERER_PLAN.md` from the project root.** Include its deletion in the final cleanup change and verify no documentation links point to it.
