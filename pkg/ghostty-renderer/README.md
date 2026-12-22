# Ghostty renderer for Rex panes

`PaneRenderer.zig` hosts Ghostty's generic renderer with its Linux OpenGL backend. Each view owns a persistent renderer and borrows its Rex replica's `Terminal` for `updateFrame`. `drawFrame` exports an RGBA memory target; GTK presents it as a `GdkTexture`. There is no Ghostty app surface, local PTY, or subprocess. The host shares Ghostty’s `SharedGridSet` and EGL device; the renderer owns shaping, glyph caching, shader programs and frame resources. Pane resize messages use the actual grid's device-pixel cell metrics.

`core_build.zig` uses the full Ghostty dependency build for its font, OpenGL and other libraries. It assembles the pinned `src` tree with local renderer adaptations in the build cache rather than modifying `zig-pkg`. The app and renderer import terminal types from that same module. The local adaptations let GTK pull completed frames synchronously instead of delivering notifications via a Ghostty surface mailbox and let the GTK thread switch EGL contexts between panes.

Source: [Ghostty](https://github.com/ghostty-org/ghostty), revision `573c4a21e02311ae87844af26b6a7a179f82858e`. See `LICENSE` (MIT) and upstream notices. `BackgroundPass.zig`, `FontAtlas.zig`, and `font_bridge.c` are earlier experiments and are not compiled.

On macOS, the software renderer is still the default. Use `zig build run -Dmacos-renderer=metal` to try the opt-in Ghostty Metal backend. It renders to offscreen IOSurfaces and copies completed Display P3 pixels into GTK memory textures; this first path waits synchronously for the GPU. It requires GTK 4.16 or later and Xcode with the Metal Toolchain component. `zig build test-ghostty-metal -Dghostty-metal-smoke=true` tests the offscreen Metal renderer without GTK or a Rex server.

Run `zig build test-ghostty-gpu` with EGL available. It exercises the same renderer as a live pane, checks foreground and background pixels, cursor changes, cache reuse and a resized target. The GTK host uses memory readback rather than DMA-BUF presentation. It currently requests visible cursor blink phase when rendering; it does not drive Ghostty's animation thread.
