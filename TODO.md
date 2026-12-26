# TODO
## Renderer
- [ ] Go through rex4l changes for integrating ghostty renderer

## Ingress 
- [x] Listen for mouse wheel and trackpad scrolling
- [ ] Implement a work stealing system for ingress workers
- [ ] Performance benchmarks
- [ ] run function fds array optimization

## Session refresh
- [ ] Refresh only affected sessions when events identify them. Keep full discovery for startup, reconnects and ambiguous changes.
- [ ] Reduce sequential `session.view` round trips during full discovery with batching or bounded concurrency.
- [ ] Fingerprint typed session data without serializing the entire overview to pretty-printed JSON.
- [ ] Coalesce bursts of related layout events into one refresh without losing changes that arrive during discovery.
- [ ] Narrow `LayoutEvent.classify` so only relevant `session_*` events trigger discovery.

## Config layer
- [ ] Bind `Leader + /` to show all keyboard shortcuts, searchable by key or action.
- [ ] Live reload `init.lua` on save without disrupting running terminals. Keep the last valid config if reload fails.
- [ ] Mode input window / debounce in size adjustments in normal mode (h/l direction is done, j/k direction is not)
- [ ] Command and shortcut for cycling through preset window sizes in scrolling mode
- [ ] Command and shortcut for overview during scrolling mode
- [ ] Command and shortcut for target navigationw during both modes (maybe it can be combined with the above item)
- [ ] Possibility of command chaining

## Displays
- [ ] Undesired visual change during visual mode
- [ ] Static snapshots

## Session picker
- [ ] Connection to remote sessions
- [ ] Persist state of the remote sessions 

# DONE
- [x] Less intrusive coloring for inactive border color
- [x] Pane content does not fill the block
- [x] Background configuration
- [x] Block opacity configuration
- [x] Application window corner radius
- [x] Customizable backgrounds (picture, opacity)
- [x] Floating, LODs, position-adjustable canvas for windows
- [x] Cursor shaders (built-in glow and ring presets)
- [x] Get a list of support commands
- [x] Copy mode
- [x] Cosmetic changes
- [x] Auto filtering
- [x] Key handling (active selection should have an impact on what gets displayed in the terminal area)
- [x] Scrolling tiles
- [x] Codify config data structure
- [x] Highlight active pane
- [x] Full nerd font support
- [x] Tabs key is not being sent to the vt owned by the server
- [x] Lua scripting layer
- [x] Apply themes upon pane / block creation
- [x] Codify actions
- [x] Emulate cursor
- [x] Add to Emulator such that it is on par with a normal Emulator in terms of display capabilities
- [x] Caching of each window state (and getting rid of generation id for UI to discern display state)
- [x] Go through explanation as to why kitty animation is choppy
- [x] Replace the 16 ms update-queue poll with a GTK wakeup when updates arrive. Keep at most one drain pending, process bounded batches in order, and request one redraw per changed pane. If updates remain, schedule another drain without waiting for a timer.
- [x] Root workspace build.zig
- [x] Fix choppy GIF playback in live panes: schedule redraws from Ghostty’s `animationWake()` deadlines and use DMA-BUF presentation where supported to avoid full-pane GPU readback on the GTK thread. Verify that animations advance without new terminal output and that other panes stay responsive during playback.
- [x] List sessions and windows
- [x] Add a click listener for TerminalView
- [x] Change one thread per pane to multi pane per thread (but like how many panes per thread?)
- [x] Make the terminal view focusable and send basic key events to Rex with `client.key` on the attached control connection. Block on neither the GTK callback nor the GTK main loop; let the returned output update the view instead of echoing locally.
- [x] Verify typing, Backspace, and Enter in the single pane. Close Rex4L and confirm the server session keeps running.
- [x] Use `rex api call session.list` and `rex api call -s Rex4L session.view` to identify a session and a terminal block. Use the active window's `focused_block_id` if it points to a terminal.
- [x] In `pkg/rex4l/src/rex/Client.zig`, open a persistent control WebSocket at `/api/control` (`rex.control.v1`). Call `session.attach` and then `data.connect` on the same connection, with the chosen session and block IDs and `data_ref_id: "terminal"`.
- [x] In `pkg/rex4l/src/rex/TerminalStream.zig`, use the one-time ticket to open `/api/data` (`rex.data.terminal.v1`). Separate the initial Ghostty snapshot, subsequent VT output, and protocol messages. Use [Rex Rune's wire implementation](https://github.com/shuv1337/rex-rune/blob/master/src/wire.rs) as a reference.
- [x] In `pkg/rex4l/src/terminal/Emulator.zig`, add a snapshot-based constructor using `vt.snapshot`. Bind `TerminalStream` to the restored terminal at a stable address and preserve any parser continuation from the snapshot. Feed only decoded live VT output to `feed()`.
- [x] Verify that the pane's existing contents appear on attach and that new output updates the view without polling.

