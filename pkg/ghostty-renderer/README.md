# Ghostty renderer integration

This module currently contains the GTK presentation layer and Ghostty’s cursor-style selection logic. `src/cursor.zig` comes from upstream `src/renderer/cursor.zig` at the same pinned commit, with its terminal import changed to the shared `ghostty-vt` module. It selects cursor styles but does not draw them. `RenderSurface` displays a `GdkTexture` in a custom `GtkWidget.snapshot()` callback. `memoryTexture` adapts Ghostty's CPU frame path and transfers its pixel storage to GTK. These APIs do not turn a terminal into pixels yet, and Rex4L still uses its existing drawing area.

The presentation code is adapted from Ghostty's [`src/apprt/gtk/class/render_surface.zig`](https://github.com/ghostty-org/ghostty/blob/573c4a21e02311ae87844af26b6a7a179f82858e/src/apprt/gtk/class/render_surface.zig) at tag `vt-1.0.2`, commit `573c4a21e02311ae87844af26b6a7a179f82858e`. See [LICENSE](LICENSE). The adapter accepts textures explicitly rather than pulling them from Ghostty's `CoreSurface`. It does not yet include DMA-BUF import, fractional scaling and origin snapping, or the renderer and font code that produce frames.

The top-level build registers this local module and supplies its existing GTK binding modules, so the package and Rex4L share the same Zig GTK types. Run `zig build test` from the repository root.
