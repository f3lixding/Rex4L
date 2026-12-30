<h1 align="center">
  <img src="assets/macos/Rex4L.svg" alt="" width="128" height="128"><br>
  Rex4L
</h1>

<p align="center">Linux and macOS client for the Rex multiplexer for people who prefer a minimal, tmux like experience.</p>
<p align="center">Built with Zig and GTK4.</p>

## Rex4L in action

![Rex4L shows letter hints on tiled panes, zooms out to live column previews, searches and copies a line in the shell, then switches sessions](docs/rex4l-pane-tour.gif)

The captions show the action on the left and the Linux shortcut or mouse gesture on the right. When you see **Ctrl+B**, press and release it before the next key.

| In the demo | Try it |
| --- | --- |
| 0:01 · Pick a pane | Press **Ctrl+B**, then **q**. Type the letter on a pane to focus it. |
| 0:04 · Switch Vim tabs | Click a tab in Vim with mouse support enabled. |
| 0:08 · Navigate columns | Press **Ctrl+B**, then **Ctrl+U** for [scrolling view](#scrolling-view). Move with **Shift+wheel** and center the pane with **Ctrl+B**, then **Ctrl+Y**. |
| 0:13 · See all panes live | Press **Ctrl+B**, then **q** to zoom out. Move the highlight with **h/j/k/l**. Focus stays put until you press **Enter**. |
| 0:23 · Search and copy | Press **Ctrl+B**, then **[** for [copy mode](#copy-mode). Start a search with **/**, clear it with **Ctrl+U**, then type a new query and press **Enter**. Select the line with **Shift+V** and copy with **y**. |
| 0:34 · Preview windows | Press **Ctrl+B**, then **w**. Move through the list with **j** and **k**. |
| 0:39 · Arrange session previews | Press **Ctrl+B**, then **s**. Drag a preview, right-click to zoom, or middle-click to reset the grid. |
| 0:50 · Switch back | Press **Ctrl+B**, then **t** to toggle the sidebar, or **Ctrl+B**, then **Ctrl+O** to return to the last session. |

Paste clipboard text into the active pane with **Cmd+V** on macOS or **Ctrl+Shift+V** on Linux. **Ctrl+V** goes to the terminal application.

## Development

```sh
nix develop
zig build
zig build run
```

## Native macOS development

Run `./scripts/build-macos-app.sh` to build the Metal app and install it in `~/Applications`. The script checks for the macOS SDK and uses Homebrew to install missing build dependencies (Zig, pkgconf, GTK 4, and Lua). Install Homebrew first if any of those dependencies are missing.

For manual development builds, install the Xcode command line tools (`xcode-select --install`), Zig 0.17.0, and the Homebrew dependencies:

```sh
brew install gtk4 pkgconf lua
zig build
zig build test
zig build run
```

Start the local Rex server first (`rex server start`). The app uses `$XDG_RUNTIME_DIR/rex/server.sock` when set, otherwise on macOS it uses `~/Library/Application Support/rex/server.sock`. Set `REX4L_SOCKET` to override either default. The macOS build uses Ghostty's terminal emulator with a Cairo software renderer; Linux continues to use the Ghostty EGL renderer. The `test-ghostty-gpu` smoke test is Linux-only.

### Apple Silicon releases

Run **Release macOS (Apple Silicon)** from GitHub Actions to build a test ZIP without publishing it. Pushing a `vMAJOR.MINOR.PATCH` tag runs the same build and publishes `Rex4L-macos-arm64.zip` and its SHA-256 checksum to GitHub Releases. This workflow does not sign or notarize the app. The ZIP is intended for a future Homebrew cask; it does not bundle the Homebrew GTK 4 and Lua runtime libraries.

## Remote Rex hosts over SSH

Open the command palette (**Ctrl+B**, then **:** by default) and choose **Manage Hosts…**. Enter a name and an SSH URL, for example `Studio` and `ssh://alice@studio:2222`, then click **Add Host**. `ssh://studio` also works with an SSH config alias.

Rex4L saves the entry in the **local Rex server's host registry**. It connects automatically, including on subsequent launches. Existing remote sessions appear as `Studio / session name` in the session picker. To create a session on an empty server, select **New Session →** on its connected host row. Closing Rex4L closes the SSH forward, not the remote sessions.

Choose **Remove** beside a host and confirm to forget it, even if it is offline. Rex4L stops reconnecting and removes its sessions from the picker without ending remote work. For hosts declared in `init.lua`, Rex hides the entry without editing your file. To restore a hidden declaration, use `hosts.put` with the original host ID.

You can also declare hosts directly in Rex's `init.lua`, **outside** the `if rex4l then` guard. Don't add the same host both ways. The key binding is optional.

```lua
rex.host { label = "Studio", endpoints = { "ssh://alice@studio:2222" } }
rex.bind("tmux/m", "client.hosts.open")
```

Run `rex config check` and `rex config reload`, then restart Rex4L to pick up the binding or changes to existing hosts. Manage stored entries with `rex hosts` on the local server.

- Use a local Rex server supporting `hosts.list` and `hosts.put`. Rex4L uses the first supported SSH URL per host. Other endpoint types are listed but not connected.
- The remote machine needs a running Rex server with a Unix socket, and `rex` on the noninteractive SSH login's PATH. The SSH server must permit Unix socket forwarding.
- OpenSSH runs without prompts. Verify the host key in a terminal first and load any passphrase-protected key into `ssh-agent`. For example, `ssh -p 2222 alice@studio 'rex --autostart=false server status --json'` should succeed without a prompt. Don't put passwords in URLs.
- Check **Manage Hosts…** for connection status. Failed connections retry automatically without clearing saved session preferences.

## Zsh editing mode

To make vi editing the default in all interactive zsh shells, add this at the end of `~/.zshrc`, after any plugins that change key bindings:

```zsh
bindkey -v
```

Start a new shell. Press **Esc** for command mode and **i** to insert. This is a zsh setting; no Rex4L configuration or individual key bindings are needed. For remote shells, edit `~/.zshrc` on the remote host.

To choose a different mode specifically for shells started by Rex4L, source the optional integration at the end of `~/.zshrc` (adjust the checkout path):

```zsh
source ~/doodle/Rex4L/scripts/rex4l.zsh
```

Then add this to Rex's `init.lua`:

```lua
if rex4l then
    rex4l.shell_mode = "vi"  -- or "emacs"; omit to keep zsh's current mode
end
```

Restart Rex4L and create a session, window or split. Rex4L passes `REX4L_SHELL_MODE` to the new shell, and the script selects the corresponding ZLE keymap. Existing shells are unaffected. For remote sessions, install the script on the shell host.

## Command palette

In a terminal, enter the `tmux` mode (typically `Ctrl+B`), then press `:`. Type to filter commands, move with `↑`/`↓` or `Ctrl+P`/`Ctrl+N`, and press Enter to run or Esc to dismiss. For example, search for `new session` and press Enter to create a session. This is an action picker, not a tmux command interpreter.

An explicit `tmux` binding takes precedence over the colon shortcut. To open the palette with a different shortcut, bind `client.palette.toggle` in Rex's `init.lua`.

## Repeating pane resize

After a leader-bound `pane.resize` action, press a resize key again within **500 ms** without pressing the leader. Each resize restarts the timer. For example, if `Shift+H` is bound to resize left, press **Leader**, then **Shift+H**, **Shift+H**, **Shift+H**. The [scrolling view](#scrolling-view) width shortcut also repeats.

## Copy mode

Press **Leader + [** (normally `Ctrl+B`, then `[`) or choose **Enter Copy Mode** in the palette. The same terminal renderer displays a frozen VT snapshot with the pane's colors, text styles, font, cell spacing and a block cursor. Output continues in the live replica and appears when you exit. The default entry binding is `rex.bind("tmux/[", "pane.copy_mode.enter")`.

| Keys | Action names | Behavior |
| --- | --- | --- |
| `h` `j` `k` `l` | `left` `down` `up` `right` | Move one cell or row |
| `1`–`9`, then `0`–`9` | `count` | Prefix a motion or search with a count (up to 9999) |
| `Ctrl+U` / `Ctrl+D`, `Ctrl+B` / `Ctrl+F`, Page Up / Down | `page_up` / `page_down` | Move one visible page |
| `K` / `J`, `Ctrl+Y` / `Ctrl+E` | `scroll_up` / `scroll_down` | Scroll the viewport, keeping the cursor on its row when possible |
| `H` / `M` / `L`, `z` | `viewport_top` / `viewport_middle` / `viewport_bottom`, `center` | Move to a visible row or center the cursor row |
| `0` / `$`, `^`, `g` / `G` | `start` / `end`, `first_nonblank`, `top` / `bottom` | Jump within a row or to the first / last row |
| `w` / `b` / `e` | `next_word` / `previous_word` / `word_end` | Move between word starts or to a word end |
| `W` / `B` / `E` | `next_space` / `previous_space` / `space_end` | Same motions, treating punctuation as part of the word |
| `v`, `V`, `Ctrl+V` | `visual`, `line`, `block` | Select characters, whole rows or a rectangle, including the cursor cell |
| Space / Esc | `begin` / `clear` | Begin a character selection or clear it without exiting |
| `o` | `other_end` | Swap cursor and anchor without changing the selected cells |
| `*` / `#` | `search_word_forward` / `search_word_backward` | Search for the word under the cursor |
| `/` / `?` | `search_forward` / `search_backward` | Type a case-sensitive literal, then Enter to search or Esc to cancel |
| `n` / `N` | `next` / `previous` | Repeat in the chosen direction or the opposite direction, wrapping at the ends |
| Enter or `y` | `copy` | Copy selection to the system clipboard and exit |
| Shift+Enter | `copy_keep` | Copy without changing selection or leaving copy mode |
| `Ctrl+C`, `q` | `exit` | Return to the live pane without copying |

For example, `10j` moves down ten rows. `2/error` then Enter jumps to the second following `error`. With a previous query, `2/` immediately previews the second match ahead and `2?` the second match behind. Press Enter to accept, type a replacement query, or press Esc to return to the original position. `3n` repeats the current search three times. A standalone `0` still moves to the start of the row.

Move or search to extend a selection. Press the same visual shortcut again to clear it, or switch modes to keep the original anchor. Block copies preserve spaces. Searches operate on individual terminal rows.

Rex4L sends the defaults to `client.keymap` at startup. The server applies `rex.bind` and `rex.unbind` from `init.lua`. Put these **outside** the `if rex4l then` guard. Prefix the action names above with `copy.` and the keys with `copy/`:

```lua
rex.mode("copy")
rex.bind("copy/ctrl+o", "copy.other_end")
rex.bind("copy/shift+y", "copy.copy_keep")
rex.unbind("copy/q")
```

Run `rex config reload` and restart Rex4L to fetch the updated keymap. Rex4L only uses bindings returned by the server. Keep at least one `copy.exit` or `copy.copy` binding so you can leave copy mode.

The pane keeps keyboard focus throughout copy mode, including search. Use Backspace to delete a character or Ctrl+U to clear the search. The shared `css_file` can target the passive `.rex-copy-mode` indicator, its `.dialog-title` and the `.copy-search` label. The renderer highlights selected cells with the configured status line accent.

## Status line

![Status line showing the workbench session with server active, three more windows and dev@studio](docs/status-line.png)

The status line shows the session, its first four windows in server order, and the local `user@machine` at the far end. A gold underline marks the active window. If it's beyond the first four, the underline moves to the `+N` overflow indicator. Narrow strips drop the window numbers to leave more room for names.

Press the Rex leader (default **Ctrl+B**), release it, then press **s** or click the session name to open the session drawer. Hover over a session or move with **j/k** or **↓/↑**. The preview on the right fits every window in that session, including those beyond the four shown on the bar. Previews use the terminal grids Rex4L already receives and do not resize or activate panes.

Drag a window preview to float it over the grid. Right-click cycles 2×, 4×, ½× and normal size. Middle-click resets the visible previews. Click to open a window. At small sizes the preview switches from text to a colored minimap, then to pane outlines. Positions last for the lifetime of the window and do not affect the server layout.

![Session drawer with numbered and lettered window shortcuts](docs/session-preview.png)

Type a thumbnail’s gold label to open that window immediately. The first nine use **1–9** in display order. The rest use short letter sequences, skipping the navigation keys `g`, `j`, `k` and `q`. As you type, nonmatching labels dim. **Backspace** removes the last letter.

You can also click a thumbnail, or click a session name or press **Enter** to switch sessions. **gg** and **G** jump to the first and last rows. **Esc** or **q** cancels.

Press **Leader + 1–9** to select windows **01–09**, or **Leader + 0** for window **10**. This also applies to `tmux/<digit>` bindings that pass the same digit as the `client.tab.goto` index.

**Leader + b** toggles between the two most recently visited windows in this session. To remap it in `init.lua`, use `rex.unbind("tmux/b")` and `rex.bind("tmux/v", "client.tab.toggle_last")`.

**Leader + ;** toggles between the two most recently focused panes in this window. To remap it, use `rex.unbind("tmux/;")` and `rex.bind("tmux/p", "pane.toggle_last")`.

For just the current session's window list, press **Leader+w** or click the windows or grid icon. Explicit Rex bindings take precedence.

Press **Leader**, then **Ctrl+O**, to toggle between the current session and the last session you visited. This returns to the window you left in that session. The command palette action is **Toggle Last Session**, and the Rex binding action is `session.toggle_last`.

### Status line, command palette and session picker appearance

The default pairs a graphite surface with tmux-power gold accents. Icons are drawn by Rex4L and don't require a special font. The command palette and vertical session picker share the strip's colors, font size and CSS file. Configure them in the shared Rex `init.lua` and restart Rex4L. All fields are optional; these are the defaults:

```lua
if rex4l then
    rex4l.set_status_line {
        position = "bottom",     -- top, bottom, left or right
        thickness = 34,          -- logical pixels; height is an alias
        font_size = 13,          -- pixels, independent of terminal zoom
        accent = "#ffb86c",      -- session mark and active window
        background = "#191a1d",  -- strip and window list
        segment = "#292b30",     -- hover and keyboard selection
        -- css_file = "status-line.css",
    }
end
```

`up` and `down` also work for `top` and `bottom`. On the sides the strip rotates, so thickness controls width and no extra space is needed for long names. Thickness is a minimum (12–256 pixels); GTK allows more space if the text requires it. Font size accepts 6–64 pixels. Colors use `#RRGGBB`.

For finer control, set `css_file` to an absolute path or a path relative to `init.lua`. The file is loaded as GTK4 CSS after the built-in rules. Scope selectors to the component you want to change:

- `.rex-status-line` and `.rex-status-list` — strip and drawer, with a position class (`.top`, `.bottom`, `.left` or `.right`).
- `.rex-command-palette` — `.dialog-title`, `.dialog-input`, `.command-palette row:selected`, `.empty`, `.dialog-actions` and `.run`. Use `.rex-palette-backdrop` for the area behind the panel.
- `.rex-session-picker` — vertical sidebar with `.sessions`, `.session title`, `.window`, `.window.active` and `.index`. Only sessions with windows appear in the sidebar.

Use `@rex_surface`, `@rex_raised`, `@rex_gold` and `@rex_ink` for the configured background, segment, accent and automatic text color. See the [built-in rules](pkg/rex4l/src/ui/status-line.css) for all selectors. For example:

```css
.rex-status-line, .rex-status-list { font-family: "JetBrains Mono"; }
.rex-status-line .identity { padding: 0 12px; }
.rex-status-line .session { font-weight: bold; }
.rex-status-line .window.active, .rex-status-list row:selected {
    background: #ffd580;
    color: #121212;
}
.rex-status-line .overflow { color: #ffffff; }
.rex-command-palette .dialog-input { font-family: "JetBrains Mono"; }
.rex-command-palette row:selected, .rex-session-picker .window.active {
    background: alpha(@rex_gold, 0.16);
    box-shadow: inset 3px 0 @rex_gold;
}
```

## Window title bar

The native title bar and window controls are hidden by default. To show them, add this to your Rex `init.lua` and restart Rex4L:

```lua
if rex4l then rex4l.window_decorations = true end
```

Set it to `false` to hide them again. This setting does not affect the Rex4L status line.

## SessionPicker

By default, **Leader + t** (normally `Ctrl+B`, then `t`) shows or hides the session and window list. You can also choose **Toggle SessionPicker** in the command palette. To move the shortcut to **Ctrl+Shift+T**, put these lines in Rex's `init.lua` outside the `if rex4l then` guard:

```lua
rex.unbind("tmux/t")
rex.bind("ctrl+shift+t", "client.session_picker.toggle")
```

Run `rex config reload` and restart Rex4L. The same binding applies in terminals and on the splash screen.

The SessionPicker starts visible. To start hidden, add this to your Rex `init.lua`:

```lua
if rex4l then rex4l.session_picker_hidden = true end
```

Toggling affects only the current window and does not change the startup preference.

## Scrolling view

Apps that request mouse reporting, such as tuicr and fullscreen Pi, receive left, middle and right clicks and wheel events at the pointer's terminal cell. Left-clicking also focuses the pane. In shells without mouse reporting, clicks stay local. Alternate-screen apps with alternate scrolling enabled but no mouse tracking receive Up/Down keys. Otherwise, vertical scrolling browses the pane's local history without changing focus. Typing or pasting returns to the live prompt.

In scrolling view, **Shift+wheel** moves between columns even when an app captures the mouse. Horizontal swipes also move between columns when the app doesn't request mouse reporting.

Press your Rex leader (default **Ctrl+B**), release it, then press:

- **Ctrl+U** — toggle between tiled and scrolling views with an animated transition.
- **h / j / k / l** — focus left / down / up / right. If a pane is zoomed, navigation restores the layout first, even at an edge. In scrolling view, left/right follow column order and up/down follow the original tiled neighbors.
- **Ctrl+Y** — center the focused block in scrolling view.
- **u** — cycle the focused pane’s width through **100% → 75% → 50% → 25% → 100%** of the terminal area. Press **u** again within 500 ms to keep cycling without the leader. Available only in scrolling view as **Cycle Pane Width** (`pane.cycle_width`).
- **q** — show letter hints on panes (`pane.pick`). Type a code to focus its pane, or move the highlight with **h / j / k / l** and press **Enter** to focus. These four letters never appear in codes. Backspace undoes a letter; Escape cancels without changing focus. In scrolling view, the strip zooms out to show all panes as spaced, live previews without resizing their terminals.

Explicit key bindings take precedence. The command palette also offers **Toggle Scrolling View**.

Scrolling view gives each block a full-height column, initially half the terminal area's width. On entry the focused block is centered, even at the ends of the strip. The view scrolls only as far as needed to reveal the block. A block wider than the viewport aligns to the left edge.

Use **Move Pane Left/Right** to reorder columns, **Resize Pane Left/Right** to narrow or widen one, and **Balance Panes** to reset widths. Column order and widths are cached per Rex window in memory, independently of the server's tiled arrangement. Switching views or windows does not reset them. Closing Rex4L clears the cache.

## Terminal theme and block borders

Rex4L reads the shared Rex configuration at startup: `REX_CONFIG`, then `$XDG_CONFIG_HOME/rex/init.lua`, otherwise `~/.config/rex/init.lua`. Add a guarded preference so the Rex server skips it:

```lua
if rex4l then
    rex4l.theme = "Gruvbox Light"
    rex4l.cursor_shader = "glow" -- focused cursor: "off" (default), "glow" or "ring"
    rex4l.window_corner_radius = 12 -- undecorated windows only, 0–256 logical px (default 0)
    rex4l.background_image = "art.png" -- absolute or relative to init.lua, cropped to cover
    rex4l.background_image_opacity = 0.7 -- over scroll background (0–1, default 1)
    rex4l.block_background_opacity = 0.5 -- only the terminal's default background
    rex4l.block_opacity = 1.0 -- entire pane including text, not borders
    rex4l.background = "#fff8dc" -- optional terminal theme override, independent of the scroll area
    rex4l.set_scroll_background("#17191f") -- space behind scrolling columns
    rex4l.set_border {
        width = 1,
        color = "#45484f",
        active_width = 3,
        active_color = "#ffa500",
    }
end
```

All opacity settings range from 0 (transparent) to 1 (opaque, the default). To reveal the wallpaper without fading text, lower `block_background_opacity` and leave `block_opacity` at 1. Explicit terminal background colors, inverse cells, selections and the cursor keep their normal opacity. `block_opacity` applies on top of the rendered pane, so lowering both settings compounds the transparency.

The example shows the default borders. `active_` settings apply to the focused block. All border options are optional. Widths are whole pixels from 1 to 32, and colors use `#RRGGBB`.

Cursor shaders are built-in, CPU-rendered effects on the visible cursor. They do not load Ghostty custom GLSL files.

Available themes are `Gruvbox Dark` (default) and `Gruvbox Light`. Restart Rex4L to apply changes. Missing or invalid configuration falls back to the default.

Rex4L evaluates the file independently using system Lua 5.4+ (`lua` via pkg-config). Calls such as `rex.bind` and `rex.mode` are no-ops; the server still supplies the keymap. Arguments and other top-level code still run. Guard server-only code that uses `require`, file I/O or Rex API return values with `if not rex4l then ... end`.

## Workspace restoration

Rex4L remembers the active and previous sessions, the selected tab in each session, and each tab's focused pane, tiled or scrolling mode, column order, widths, scroll offset and overview position and zoom. On startup it matches IDs against the live Rex server. Closed sessions, tabs and panes are not recreated. Terminal contents are not saved.

Rex4L checks for changes every two seconds and on quit. It writes only changed snapshots to `$XDG_STATE_HOME/rex4l/workspace.json` (default `~/.local/state/rex4l/workspace.json`). An explicit `REX4L_SOCKET` uses a separate `workspace-<hash>.json` file. To reset saved state, quit Rex4L and remove the corresponding file.

## Terminal fonts

Zoom by one point with **Ctrl** on Linux or **Command** on macOS:

| Scope | Linux | macOS |
| --- | --- | --- |
| Active pane | `Ctrl` + `+` / `-` | `Command` + `+` / `-` |
| All panes | `Ctrl` + `Shift` + `+` / `-` | `Command` + `Shift` + `+` / `-` |

Use the unshifted `=` key for the active pane on keyboards where `+` requires Shift. Global zoom preserves individual size differences within the size limits, includes other windows and sessions, and changes the starting size for new panes. Global and per-pane zoom persist across restarts as offsets from the configured size. Zoom does not edit `init.lua`.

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
