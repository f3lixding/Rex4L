# Rex4L

Linux and macOS client for the Rex multiplexer, built with Zig and GTK4.

## Development

```sh
nix develop
zig build
zig build run
```

## Native macOS development

Install the Xcode command line tools (`xcode-select --install`), Zig 0.17.0, and the Homebrew dependencies:

```sh
brew install gtk4 pkgconf lua
zig build
zig build test
zig build run
```

Start the local Rex server first (`rex server start`). The app uses `$XDG_RUNTIME_DIR/rex/server.sock` when set, otherwise on macOS it uses `~/Library/Application Support/rex/server.sock`. Set `REX4L_SOCKET` to override either default. The macOS build uses Ghostty's terminal emulator with a Cairo software renderer; Linux continues to use the Ghostty EGL renderer. The `test-ghostty-gpu` smoke test is Linux-only.

## Command palette

In a terminal, enter the `tmux` mode (typically `Ctrl+B`), then press `:`. Type to filter commands, move with `↑`/`↓` or `Ctrl+P`/`Ctrl+N`, and press Enter to run or Esc to dismiss. For example, search for `new session` and press Enter to create a session. This is an action picker, not a tmux command interpreter.

An explicit `tmux` binding takes precedence over the colon shortcut. To open the palette with a different shortcut, bind `client.palette.toggle` in Rex's `init.lua`.

## Status line

The bottom line shows the local `user@machine`, the active session name and its first four windows in server order. `*` marks the active window when it is among those four. `+N` counts additional windows.

Press the Rex leader (default **Ctrl+B**), release it, then press **w**, or click the window list. The full list opens directly above the line. Scroll with the mouse or move with **j/k** or **↓/↑**. Click a window or press **Enter** to switch. **Esc** closes the list without switching. Explicit Rex bindings take precedence.

## SessionPicker

Press **Ctrl+T** (no leader) to hide or show the session and window list, or choose **Toggle SessionPicker** in the command palette. Explicit terminal bindings take precedence.

The SessionPicker starts visible. To start hidden, add this to your Rex `init.lua`:

```lua
if rex4l then rex4l.session_picker_hidden = true end
```

Toggling affects only the current window and does not change the startup preference.

## Scrolling view

Press your Rex leader (default **Ctrl+B**), release it, then press:

- **u** — toggle between tiled and scrolling views with an animated transition.
- **h / j / k / l** — focus left / down / up / right. In scrolling view, left/right follow column order and up/down follow the original tiled neighbors.
- **y** — center the focused block in scrolling view.

Explicit key bindings take precedence. The command palette also offers **Toggle Scrolling View**.

Scrolling view gives each block a full-height column, initially half the terminal area's width. On entry the focused block is centered, even at the ends of the strip. The view scrolls only as far as needed to reveal the block. A block wider than the viewport aligns to the left edge.

Use **Move Pane Left/Right** to reorder columns, **Resize Pane Left/Right** to narrow or widen one, and **Balance Panes** to reset widths. Column order and widths are cached per Rex window in memory, independently of the server's tiled arrangement. Switching views or windows does not reset them. Closing Rex4L clears the cache.

## Terminal theme and block borders

Rex4L reads the shared Rex configuration at startup: `REX_CONFIG`, then `$XDG_CONFIG_HOME/rex/init.lua`, otherwise `~/.config/rex/init.lua`. Add a guarded preference so the Rex server skips it:

```lua
if rex4l then
    rex4l.theme = "Gruvbox Light"
    rex4l.set_scroll_background("#17191f") -- space behind scrolling columns
    rex4l.set_border {
        width = 1,
        color = "#d0d0d0",
        active_width = 3,
        active_color = "#ffa500",
    }
end
```

The example shows the default borders. `active_` settings apply to the focused block. All border options are optional. Widths are whole pixels from 1 to 32, and colors use `#RRGGBB`.

Available themes are `Gruvbox Dark` (default) and `Gruvbox Light`. Restart Rex4L to apply changes. Missing or invalid configuration falls back to the default.

Rex4L evaluates the file independently using system Lua 5.4+ (`lua` via pkg-config). Calls such as `rex.bind` and `rex.mode` are no-ops; the server still supplies the keymap. Arguments and other top-level code still run. Guard server-only code that uses `require`, file I/O or Rex API return values with `if not rex4l then ... end`.

## Terminal fonts

Zoom by one point with **Ctrl** on Linux or **Command** on macOS:

| Scope | Linux | macOS |
| --- | --- | --- |
| Active pane | `Ctrl` + `+` / `-` | `Command` + `+` / `-` |
| All panes | `Ctrl` + `Shift` + `+` / `-` | `Command` + `Shift` + `+` / `-` |

Use the unshifted `=` key for the active pane on keyboards where `+` requires Shift. Global zoom preserves individual size differences within the size limits, includes other windows and sessions, and changes the starting size for new panes. Zoom lasts until Rex4L exits; it does not edit `init.lua`.

Set terminal fonts in the same `init.lua` and restart Rex4L. Use installed family names, not filenames. A list specifies fallbacks in order.

```lua
if rex4l then
    rex4l.set_font {
        family = { "JetBrains Mono", "Symbols Nerd Font Mono" },
        size = 13.5,              -- points
        adjust_cell_width = 1,    -- extra pixels between columns
        adjust_cell_height = "5%",
        adjust_font_baseline = 0, -- positive moves text up
        feature = { "ss01=1", "liga=0" },
    }
end
```

Options follow [Ghostty's configuration](https://ghostty.org/docs/config/reference): omit the `font-` prefix and replace hyphens with underscores. All options are optional. Size accepts 1–128 points (default 10.5 on macOS, 11 on Linux). Adjustments are signed integer pixel deltas or percentage strings, not absolute sizes.

- `family`, `style`, `variation`: append `_bold`, `_italic` or `_bold_italic` for individual faces. Use `false` to disable a style. Example: `variation = "wght=450"`.
- `feature`, `codepoint_map`: like `family` and `variation`, accept a string or a list. Example: `codepoint_map = "U+E000-U+F8FF=Symbols Nerd Font Mono"`.
- `thicken`, `thicken_strength` (0–255) control macOS stroke weight.
- `adjust_cell_width`, `adjust_cell_height`, `adjust_font_baseline`, `adjust_cursor_thickness`, `adjust_cursor_height`, `adjust_icon_height`, and `adjust_{underline,strikethrough,overline}_{position,thickness}` tune grid and decoration metrics.
- Linux uses Ghostty's font engine, including `synthetic_style`, `shaping_break`, `freetype_load_flags` and `adjust_box_thickness`. These four settings do not apply to the macOS Pango renderer. macOS shapes individual graphemes, so features that require multi-cell ligatures have no effect there. Named styles use Pango syntax on macOS.

`REX4L_FONT_FAMILY` overrides the primary family list for one launch. For Nerd Font icons, choose the patched `Mono` variant to keep icons within the terminal cell grid:

```sh
REX4L_FONT_FAMILY='JetBrainsMono Nerd Font Mono' zig build run
```

You can list fallback families separated by commas, for example `JetBrains Mono,Symbols Nerd Font Mono`. Without an override, Rex4L uses Menlo on macOS and Ghostty’s default on Linux. The macOS renderer also tries `Symbols Nerd Font Mono` and `JetBrainsMono Nerd Font Mono` for missing glyphs when those fonts are installed.

## Nix package

```sh
nix build
nix run
```

`zig2nix` generates the dependency expressions used to populate Zig's cache
before the sandboxed build. Dependency fetching happens in separate fixed-output
Nix derivations; the application build does not need network access.

After changing dependencies in `build.zig.zon`, regenerate both files:

```sh
nix develop -c zig2nix zon2lock build.zig.zon
nix develop -c zig2nix zon2nix build.zig.zon2json-lock
```

Commit `build.zig.zon2json-lock` and `build.zig.zon.nix` alongside the manifest.
