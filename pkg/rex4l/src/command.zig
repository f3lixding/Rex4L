//! App commands shared by GTK, bindings, the palette, and scripts. Not Rex wire methods.
const std = @import("std");

pub const Direction = enum { left, right, up, down };
pub const Step = enum { next, previous };
const SessionKey = @import("SessionKey.zig");
pub const SessionTarget = union(enum) { next, previous, last, id: SessionKey };
pub const Target = union(enum) { next, previous, last, id: []const u8 };
pub const WindowTarget = union(enum) { next, previous, last, recent, id: []const u8, index: usize };

/// Capture the origin before crossing threads. Global actions need no origin.
pub const Context = struct {
    session_id: ?SessionKey = null,
    window_id: ?[]const u8 = null,
    block_id: ?[]const u8 = null,
    other_block_id: ?[]const u8 = null,
    columns: u32 = 0,
    rows: u32 = 0,
};

pub const OpenMode = enum { subscribe, retire, verify_stream_close, request, take };
pub const WindowRequest = struct { blocks: []const []const u8, mode: OpenMode };
pub const FontScope = enum { active, all };
pub const Size = struct { columns: u16, rows: u16, cell_width_px: u16, cell_height_px: u16 };

pub const CopyAction = enum {
    count,
    other_end,
    clear,
    begin,
    first_nonblank,
    next_word,
    previous_word,
    word_end,
    next_space,
    previous_space,
    space_end,
    viewport_top,
    viewport_middle,
    viewport_bottom,
    center,
    scroll_up,
    scroll_down,
    search_word_forward,
    search_word_backward,
    left,
    right,
    up,
    down,
    page_up,
    page_down,
    start,
    end,
    top,
    bottom,
    visual,
    line,
    block,
    search_forward,
    search_backward,
    next,
    previous,
    copy,
    copy_keep,
    exit,
    ignore,
};

pub const Command = union(enum) {
    send_key: @import("rex/protocol.zig").KeyEvent,
    send_mouse: @import("rex/protocol.zig").BlockMouse.Payload,
    send_wheel: @import("rex/protocol.zig").BlockWheel.Payload,
    resize_terminal: Size,
    open_window: WindowRequest,
    check_connections,
    hosts_open,
    hosts_list,
    hosts_add: @import("rex/Hosts.zig").Add,
    hosts_remove: []const u8,
    session_new_on_host: []const u8,

    pane_focus: Direction,
    pane_select: Target,
    pane_toggle_last,
    pane_move: Direction,
    pane_swap: Direction,
    pane_resize: struct { direction: Direction, cells: ?u16 = null },
    pane_split: struct { direction: Direction, ratio: ?f64 = null },
    pane_toggle_zoom,
    pane_close,
    pane_pick,
    pane_rename: []const u8,
    pane_break_to_window,
    pane_join_window: []const u8,
    pane_take_ownership,

    layout_equalize,
    layout_cycle: Step,
    layout_center,
    pane_cycle_width,
    layout_apply: []const u8,
    layout_rotate: enum { clockwise, counterclockwise },
    layout_toggle_split_axis,

    window_select: WindowTarget,
    window_new,
    prompt_window_rename,
    prompt_session_rename,
    prompt_pane_rename,
    window_rename: []const u8,
    window_close,
    window_move: enum { left, right },
    window_pick,
    window_move_to_session: SessionKey,
    window_toggle_synchronized_input,

    session_select: SessionTarget,
    session_toggle_last,
    session_new,
    session_rename: []const u8,
    session_detach,
    session_pick,
    session_close,

    session_picker_toggle,
    session_picker_focus,
    session_picker_select: Step,
    session_picker_activate,
    session_picker_toggle_session,
    terminal_focus,
    palette_open,
    config_reload,
    scroll_lines: i32,
    scroll_pages: i32,
    scroll_top,
    scroll_bottom,
    copy_mode_enter,
    copy_mode_action: CopyAction,
    copy_mode_exit,
    selection_start,
    selection_clear,
    clipboard_copy,
    clipboard_paste,
    search_open,
    search_next,
    search_previous,
    search_close,
    input_send_prefix,
    input_send_key: []const u8,
    input_send_text: []const u8,
    input_enter_mode: []const u8,
    input_cancel,
    app_toggle_fullscreen,
    app_quit,
    font_increase: FontScope,
    font_decrease: FontScope,
    font_reset,

    /// First handler, not necessarily the only one (e.g. paste reads GTK first).
    pub fn destination(self: Command) enum { ui, rex } {
        return switch (self) {
            .send_key,
            .send_mouse,
            .send_wheel,
            .resize_terminal,
            .open_window,
            .check_connections,
            .hosts_list,
            .hosts_add,
            .hosts_remove,
            .session_new_on_host,
            .pane_move,
            .pane_swap,
            .pane_resize,
            .pane_split,
            .pane_toggle_zoom,
            .pane_close,
            .pane_rename,
            .pane_break_to_window,
            .pane_join_window,
            .pane_take_ownership,
            .layout_equalize,
            .layout_apply,
            .layout_rotate,
            .layout_toggle_split_axis,
            .window_new,
            .window_rename,
            .window_close,
            .window_move,
            .window_move_to_session,
            .session_new,
            .session_rename,
            .session_detach,
            .session_close,
            .input_send_key,
            .input_send_text,
            => .rex,

            .prompt_window_rename,
            .prompt_session_rename,
            .prompt_pane_rename,
            .layout_cycle,
            .layout_center,
            .pane_cycle_width,
            .pane_focus,
            .pane_select,
            .pane_toggle_last,
            .pane_pick,
            .window_select,
            .window_pick,
            .window_toggle_synchronized_input,
            .session_select,
            .session_toggle_last,
            .session_pick,
            .session_picker_toggle,
            .session_picker_focus,
            .session_picker_select,
            .session_picker_activate,
            .session_picker_toggle_session,
            .terminal_focus,
            .hosts_open,
            .palette_open,
            .config_reload,
            .scroll_lines,
            .scroll_pages,
            .scroll_top,
            .scroll_bottom,
            .copy_mode_enter,
            .copy_mode_action,
            .copy_mode_exit,
            .selection_start,
            .selection_clear,
            .clipboard_copy,
            .clipboard_paste,
            .search_open,
            .search_next,
            .search_previous,
            .search_close,
            .input_send_prefix,
            .input_enter_mode,
            .input_cancel,
            .app_toggle_fullscreen,
            .app_quit,
            .font_increase,
            .font_decrease,
            .font_reset,
            => .ui,
        };
    }
};

/// Queue entries own all strings, including IDs borrowed from GTK rows.
pub const QueuedCommand = struct {
    arena: std.heap.ArenaAllocator,
    context: Context,
    command: Command,

    pub fn init(alloc: std.mem.Allocator, context: Context, command: Command) !QueuedCommand {
        switch (command) {
            .send_key, .send_mouse, .send_wheel, .resize_terminal, .pane_split => if (context.session_id == null or context.block_id == null) return error.MissingTarget,
            .open_window => if (context.session_id == null) return error.MissingTarget,
            else => {},
        }

        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();

        const a = arena.allocator();

        var origin = context;
        if (context.session_id) |key| origin.session_id = try key.dupe(a);
        inline for (.{ "window_id", "block_id", "other_block_id" }) |field| {
            if (@field(context, field)) |id| @field(origin, field) = try a.dupe(u8, id);
        }

        var owned = command;
        switch (owned) {
            inline .send_mouse, .send_wheel => |*input| input.mods = try a.dupe(u8, input.mods),
            .send_key => |*key| {
                inline for (.{ "key", "text", "mods", "consumed_mods" }) |field| {
                    @field(key, field) = try a.dupe(u8, @field(key, field));
                }
            },

            .open_window => |*window| {
                const blocks = try a.alloc([]const u8, window.blocks.len);
                for (blocks, window.blocks) |*id, block| id.* = try a.dupe(u8, block);
                window.blocks = blocks;
            },

            .hosts_add => |*input| {
                input.name = try a.dupe(u8, input.name);
                input.url = try a.dupe(u8, input.url);
            },
            .window_move_to_session => |*key| key.* = try key.dupe(a),
            .session_select => |*target| {
                if (target.* == .id) target.id = try target.id.dupe(a);
            },
            inline .pane_select, .window_select => |*target| {
                if (target.* == .id) target.id = try a.dupe(u8, target.id);
            },

            inline else => |*value| {
                if (@TypeOf(value.*) == []const u8) value.* = try a.dupe(u8, value.*);
            },
        }

        return .{ .arena = arena, .context = origin, .command = owned };
    }

    pub fn deinit(self: *QueuedCommand) void {
        self.arena.deinit();
    }
};
