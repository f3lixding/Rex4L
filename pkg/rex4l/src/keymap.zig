const std = @import("std");
const commands = @import("command.zig");

pub const Matcher = struct {
    mode: []const u8 = "",
    once: bool = false,
    prefix: []const Chord = &.{},
    repeat: ?struct { until_us: i64, action: std.meta.Tag(commands.Command) } = null,

    const repeat_interval_us = 500 * std.time.us_per_ms;

    pub const Result = union(enum) { pass, consumed, command: commands.Command };

    // Match the produced character rather than assuming ':' lives on Shift+;
    // in every keyboard layout. An explicit binding always wins.
    pub fn pressKey(self: *Matcher, bindings: []const Binding, chord: Chord, codepoint: u32) Result {
        return self.pressKeyForOs(@import("builtin").os.tag, bindings, chord, codepoint);
    }

    pub fn pressTimedKey(self: *Matcher, bindings: []const Binding, chord: Chord, codepoint: u32, now_us: i64) Result {
        if (self.repeat) |active| {
            if (now_us < active.until_us) {
                const result = self.match(bindings, chord);
                if (result == .command and result.command == active.action) {
                    self.startRepeat(result.command, now_us);
                    return result;
                }
                if (result == .command and result.command == .input_cancel) return .consumed;
                if (result == .consumed and self.prefix.len != 0) return result;
            }
            // A non-repeatable key (or an expired deadline) returns to normal
            // input. Process this key again without the leader active.
            self.* = .{};
        }

        const leader = self.once and eql(u8, self.mode, "tmux");
        const result = self.pressKey(bindings, chord, codepoint);
        if (leader and result == .command) switch (result.command) {
            .pane_resize, .pane_cycle_width => self.startRepeat(result.command, now_us),
            else => {},
        };
        return result;
    }

    fn startRepeat(self: *Matcher, cmd: commands.Command, now_us: i64) void {
        self.* = .{ .mode = "tmux", .once = true, .repeat = .{ .until_us = now_us + repeat_interval_us, .action = std.meta.activeTag(cmd) } };
    }

    fn pressKeyForOs(self: *Matcher, comptime os: std.Target.Os.Tag, bindings: []const Binding, chord: Chord, codepoint: u32) Result {
        const leader = self.prefix.len == 0 and eql(u8, self.mode, "tmux");
        const normal = self.prefix.len == 0 and self.mode.len == 0;
        const result = self.press(bindings, chord);
        if (result != .pass or chord.alt) return result;
        const zoom_modifier = if (os == .linux) chord.ctrl and !chord.super else chord.super and !chord.ctrl;
        if (normal and zoom_modifier and chord.key == .character) {
            const scope: commands.FontScope = if (chord.shift) .all else .active;
            // Use the base key: Shift+= produces '+' and Shift+- produces '_'.
            switch (chord.key.character) {
                '=', '+' => return .{ .command = .{ .font_increase = scope } },
                '-' => return .{ .command = .{ .font_decrease = scope } },
                else => {},
            }
        }
        if (chord.super) return .pass;
        if (normal and chord.ctrl and !chord.shift and chord.key == .character and chord.key.character == 'b') {
            for (bindings) |b| {
                if (b.command == .input_enter_mode and eql(u8, b.command.input_enter_mode, "tmux")) return .pass;
            }
            self.* = .{ .mode = "tmux", .once = true };
            return .consumed;
        }
        if (!leader) return .pass;
        if (chord.ctrl) {
            if (chord.shift or chord.key != .character) return .pass;
            return .{ .command = switch (chord.key.character) {
                'u' => .{ .layout_cycle = .next },
                'y' => .layout_center,
                else => return .pass,
            } };
        }
        if (codepoint == ':') return .{ .command = .palette_open };
        if (chord.shift) return .pass;
        return .{ .command = switch (codepoint) {
            'q' => .pane_pick,
            's' => .session_pick,
            'w' => .window_pick,
            '0'...'9' => .{ .window_select = .{ .index = windowDigitIndex(codepoint - '0') } },
            'h' => .{ .pane_focus = .left },
            'j' => .{ .pane_focus = .down },
            'k' => .{ .pane_focus = .up },
            'l' => .{ .pane_focus = .right },
            else => return .pass,
        } };
    }

    pub fn press(self: *Matcher, bindings: []const Binding, chord: Chord) Result {
        const result = self.match(bindings, chord);
        if (result == .command and result.command == .input_cancel) {
            self.* = .{};
            return .consumed;
        }
        return result;
    }

    // Menus own their lifetime and handle input_cancel by closing the widget.
    pub fn match(self: *Matcher, bindings: []const Binding, chord: Chord) Result {
        const prefix = self.prefix;
        self.prefix = &.{};

        next: for (bindings) |b| {
            if (!eql(u8, self.mode, b.mode) or b.keys.len <= prefix.len) continue;
            if (!std.meta.eql(chord, b.keys[prefix.len])) continue;

            for (prefix, b.keys[0..prefix.len]) |a, key| {
                if (!std.meta.eql(a, key)) continue :next;
            }

            if (b.keys.len > prefix.len + 1) {
                if (self.repeat) |active| {
                    if (b.command != active.action) continue;
                }
                self.prefix = b.keys[0 .. prefix.len + 1];
                return .consumed;
            }

            if (self.once) self.* = .{};

            switch (b.command) {
                .input_enter_mode => |mode| self.* = .{ .mode = mode, .once = b.once },
                else => return .{ .command = b.command },
            }

            return .consumed;
        }

        if (self.once) self.* = .{};

        return .pass;
    }
};

const Wire = @import("rex/protocol.zig").ClientKeymap;
const eql = std.mem.eql;

pub const Chord = struct {
    pub const Named = enum {
        enter,
        escape,
        tab,
        backspace,
        delete,
        home,
        end,
        page_up,
        page_down,
        insert,
    };

    key: union(enum) { character: u21, named: Named },
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,

    pub fn parse(text: []const u8) ?Chord {
        var chord = Chord{ .key = undefined };
        var rest = text;
        while (rest.len > 1) {
            const i = std.mem.indexOfScalar(u8, rest, '+') orelse break;
            const mod = rest[0..i];
            if (eql(u8, mod, "ctrl")) chord.ctrl = true else if (eql(u8, mod, "shift")) chord.shift = true else if (eql(u8, mod, "alt")) chord.alt = true else if (eql(u8, mod, "super") or eql(u8, mod, "cmd")) chord.super = true else return null;
            rest = rest[i + 1 ..];
        }
        if (eql(u8, rest, "space")) rest = " ";
        // Rex canonicalizes these spellings in client.keymap responses.
        if (eql(u8, rest, "esc")) rest = "escape";
        if (eql(u8, rest, "pageup")) rest = "page_up";
        if (eql(u8, rest, "pagedown")) rest = "page_down";
        if (std.meta.stringToEnum(Named, rest)) |name| {
            chord.key = .{ .named = name };
        } else {
            if (rest.len == 0 or rest.len > 4 or (std.unicode.utf8ByteSequenceLength(rest[0]) catch return null) != rest.len) return null;
            chord.key = .{ .character = std.unicode.utf8Decode(rest) catch return null };
        }
        return chord;
    }
};

fn copyBinding(comptime key: []const u8, comptime cmd: commands.CopyAction) Wire.Binding {
    return .{ .mode = "copy", .keys = &.{key}, .action = "copy." ++ @tagName(cmd) };
}

// Submit defaults to Rex so rex.bind and rex.unbind apply before matching.
const clientDefaults = [_]Wire.Binding{
    .{ .mode = "tmux", .keys = &.{"u"}, .action = "pane.cycle_width" },
    .{ .keys = &.{if (@import("builtin").os.tag == .macos) "super+v" else "ctrl+shift+v"}, .action = "pane.paste" },
    .{ .mode = "tmux", .keys = &.{"t"}, .action = "client.session_picker.toggle" },
    .{ .mode = "tmux", .keys = &.{"ctrl+["}, .action = "client.mode.exit" },
    .{ .mode = "tmux", .keys = &.{"ctrl+c"}, .action = "client.mode.exit" },
    .{ .mode = "tmux", .keys = &.{";"}, .action = "pane.toggle_last" },
    .{ .mode = "tmux", .keys = &.{"b"}, .action = "client.tab.toggle_last" },
    .{ .mode = "tmux", .keys = &.{"ctrl+o"}, .action = "session.toggle_last" },
    .{ .mode = "menu", .keys = &.{"ctrl+["}, .action = "client.mode.exit" },
    .{ .mode = "menu", .keys = &.{"ctrl+c"}, .action = "client.mode.exit" },
    .{ .mode = "menu", .keys = &.{"esc"}, .action = "client.mode.exit" },
    .{ .mode = "tmux", .keys = &.{"["}, .action = "pane.copy_mode.enter" },
    copyBinding("1", .count),
    copyBinding("2", .count),
    copyBinding("3", .count),
    copyBinding("4", .count),
    copyBinding("5", .count),
    copyBinding("6", .count),
    copyBinding("7", .count),
    copyBinding("8", .count),
    copyBinding("9", .count),
    copyBinding("o", .other_end),
    copyBinding("space", .begin),
    copyBinding("h", .left),
    copyBinding("l", .right),
    copyBinding("k", .up),
    copyBinding("j", .down),
    copyBinding("backspace", .left),
    copyBinding("ctrl+h", .left),
    copyBinding("ctrl+b", .page_up),
    copyBinding("ctrl+f", .page_down),
    copyBinding("ctrl+u", .page_up),
    copyBinding("ctrl+d", .page_down),
    copyBinding("pageup", .page_up),
    copyBinding("pagedown", .page_down),
    copyBinding("home", .start),
    copyBinding("end", .end),
    copyBinding("^", .first_nonblank),
    copyBinding("w", .next_word),
    copyBinding("b", .previous_word),
    copyBinding("e", .word_end),
    copyBinding("shift+w", .next_space),
    copyBinding("shift+b", .previous_space),
    copyBinding("shift+e", .space_end),
    copyBinding("shift+h", .viewport_top),
    copyBinding("shift+m", .viewport_middle),
    copyBinding("shift+l", .viewport_bottom),
    copyBinding("z", .center),
    copyBinding("shift+k", .scroll_up),
    copyBinding("shift+j", .scroll_down),
    copyBinding("ctrl+y", .scroll_up),
    copyBinding("ctrl+e", .scroll_down),
    copyBinding("*", .search_word_forward),
    copyBinding("#", .search_word_backward),
    copyBinding("0", .start),
    copyBinding("$", .end),
    copyBinding("g", .top),
    copyBinding("shift+g", .bottom),
    copyBinding("v", .visual),
    copyBinding("shift+v", .line),
    copyBinding("ctrl+v", .block),
    copyBinding("/", .search_forward),
    copyBinding("?", .search_backward),
    copyBinding("n", .next),
    copyBinding("shift+n", .previous),
    copyBinding("enter", .copy),
    copyBinding("y", .copy),
    copyBinding("shift+enter", .copy_keep),
    copyBinding("ctrl+[", .exit),
    copyBinding("ctrl+c", .exit),
    copyBinding("q", .exit),
    copyBinding("esc", .clear),
};

pub const request: Wire.Params = .{ .defaults = &.{.{ .name = "Rex4L", .bindings = &clientDefaults }} };

pub const Binding = struct {
    mode: []const u8,
    keys: []const Chord,
    key_names: []const []const u8 = &.{},
    command: commands.Command,
    once: bool,
};

// Strings borrow the snapshot; chords and the ordered list belong to the arena.
pub fn resolve(arena: std.mem.Allocator, raw: []const Wire.Binding) ![]const Binding {
    var bindings: std.ArrayList(Binding) = .empty;

    next: for (raw) |b| {
        if (b.keys.len == 0) continue;
        const cmd = action(b) orelse continue;
        const keys = try arena.alloc(Chord, b.keys.len);
        for (keys, b.keys) |*key, text| key.* = Chord.parse(text) orelse continue :next;
        const once = arg(b, "once");
        try bindings.append(arena, .{ .keys = keys, .key_names = b.keys, .mode = b.mode, .command = cmd, .once = once == .bool and once.bool });
    }

    return bindings.items;
}

fn arg(b: Wire.Binding, name: []const u8) std.json.Value {
    if (b.args != .object) return .null;
    return b.args.object.get(name) orelse .null;
}

fn windowDigitIndex(digit: usize) usize {
    return if (digit == 0) 9 else digit - 1;
}

test "Rex init.lua can bind the Manage Hosts action" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bindings = try resolve(arena.allocator(), &.{.{ .mode = "tmux", .keys = &.{"m"}, .action = "client.hosts.open" }});
    try std.testing.expectEqual(1, bindings.len);
    try std.testing.expect(bindings[0].command == .hosts_open);
}

fn action(b: Wire.Binding) ?commands.Command {
    const a = b.action;
    if (eql(u8, b.mode, "copy")) {
        if (eql(u8, a, "pane.copy_mode.exit")) return .{ .copy_mode_action = .exit };
        if (eql(u8, a, "pane.copy")) return .{ .copy_mode_action = .copy_keep };
        if (!std.mem.startsWith(u8, a, "copy.")) return null;
        return .{ .copy_mode_action = std.meta.stringToEnum(commands.CopyAction, a["copy.".len..]) orelse return null };
    }
    const simple = std.StaticStringMap(commands.Command).initComptime([_]struct { []const u8, commands.Command }{
        .{ "client.mode.exit", .input_cancel },              .{ "client.tab.new", .window_new },                          .{ "client.tab.close", .window_close },
        .{ "client.tab.next", .{ .window_select = .next } }, .{ "client.tab.previous", .{ .window_select = .previous } }, .{ "session.switch", .session_pick },
        .{ "pane.balance", .layout_equalize },               .{ "pane.zoom", .pane_toggle_zoom },                         .{ "pane.close", .pane_close },
        .{ "pane.focus_next", .{ .pane_select = .next } },   .{ "pane.copy", .clipboard_copy },                           .{ "pane.copy_mode.enter", .copy_mode_enter },
    });
    if (simple.get(a)) |cmd| return cmd;
    if (eql(u8, a, "client.hosts.open")) return .hosts_open;
    if (eql(u8, a, "client.palette.toggle")) return .palette_open;
    if (eql(u8, a, "client.session_picker.toggle")) return .session_picker_toggle;
    if (eql(u8, a, "client.tab.rename")) return .prompt_window_rename;
    if (eql(u8, a, "session.rename")) return .prompt_session_rename;
    if (eql(u8, a, "pane.toggle_last")) return .pane_toggle_last;
    if (eql(u8, a, "pane.pick")) return .pane_pick;
    if (eql(u8, a, "layout.center")) return .layout_center;
    if (eql(u8, a, "pane.cycle_width")) return .pane_cycle_width;
    if (eql(u8, a, "layout.toggle")) return .{ .layout_cycle = .next };
    if (eql(u8, a, "pane.focus_previous")) return .{ .pane_select = .previous };
    if (eql(u8, a, "pane.paste")) return .clipboard_paste;
    if (eql(u8, a, "pane.rename")) return .prompt_pane_rename;
    if (eql(u8, a, "session.new")) return .session_new;
    if (eql(u8, a, "session.next")) return .{ .session_select = .next };
    if (eql(u8, a, "session.previous")) return .{ .session_select = .previous };
    if (eql(u8, a, "client.tab.toggle_last")) return .{ .window_select = .recent };
    if (eql(u8, a, "session.toggle_last")) return .session_toggle_last;
    if (eql(u8, a, "pane.focus") or eql(u8, a, "pane.move")) {
        const dir = arg(b, "direction");
        if (dir != .string) return null;
        const d = std.meta.stringToEnum(commands.Direction, dir.string) orelse return null;
        return if (eql(u8, a, "pane.focus")) .{ .pane_focus = d } else .{ .pane_move = d };
    }
    inline for ([_]commands.Direction{ .left, .right, .up, .down }) |d| {
        const field = .{ .name = @tagName(d) };
        if (eql(u8, a, "pane.focus." ++ field.name)) return .{ .pane_focus = d };
        if (eql(u8, a, "pane.move." ++ field.name)) return .{ .pane_move = d };
        if (eql(u8, a, "pane.split." ++ field.name)) return .{ .pane_split = .{ .direction = d } };
    }
    if (eql(u8, a, "pane.split")) {
        const dir = arg(b, "direction");
        if (dir != .string) return null;
        return .{ .pane_split = .{ .direction = std.meta.stringToEnum(commands.Direction, dir.string) orelse return null } };
    }
    if (eql(u8, a, "pane.resize")) {
        const dir = arg(b, "direction");
        const amount = arg(b, "amount");
        if (dir != .string) return null;
        return .{ .pane_resize = .{ .direction = std.meta.stringToEnum(commands.Direction, dir.string) orelse return null, .cells = switch (amount) {
            .null => null,
            .integer => |n| std.math.cast(u16, n) orelse return null,
            else => return null,
        } } };
    }
    if (eql(u8, a, "client.tab.goto")) {
        const index = arg(b, "index");
        if (index != .integer) return null;
        const i = std.math.cast(usize, index.integer) orelse return null;
        // Rex configs often pass the leader digit through as the goto index.
        // Keep unrelated shortcuts and deliberately different targets literal.
        const passthrough = i < 10 and eql(u8, b.mode, "tmux") and b.keys.len == 1 and
            b.keys[0].len == 1 and b.keys[0][0] == '0' + i;
        return .{ .window_select = .{ .index = if (passthrough) windowDigitIndex(i) else i } };
    }
    if (eql(u8, a, "client.mode.enter")) {
        const name = arg(b, "name");
        if (name == .string) return .{ .input_enter_mode = name.string };
    }
    if (eql(u8, a, "pane.send_key")) {
        const key = arg(b, "key");
        if (key == .string) return .{ .input_send_key = key.string };
    }
    return null;
}

test "zoom uses Ctrl on Linux and Command on macOS, with Shift for all panes" {
    inline for (.{ std.Target.Os.Tag.linux, std.Target.Os.Tag.macos }) |os| {
        const mod = if (os == .linux) "ctrl+" else "cmd+";
        const other = if (os == .linux) "super+-" else "ctrl+-";
        var matcher: Matcher = .{};
        const minus = Chord.parse(mod ++ "-").?;
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, Chord.parse(mod ++ "=").?, '=').command.font_increase == .active);
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, Chord.parse(mod ++ "+").?, '+').command.font_increase == .active);
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, minus, '-').command.font_decrease == .active);
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, Chord.parse("shift+" ++ mod ++ "=").?, '+').command.font_increase == .all);
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, Chord.parse("shift+" ++ mod ++ "-").?, '_').command.font_decrease == .all);
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, Chord.parse(other).?, '-') == .pass);
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, Chord.parse("ctrl+super+-").?, '-') == .pass);
        const override = Binding{ .mode = "", .keys = &.{minus}, .command = .window_new, .once = false };
        try std.testing.expect(matcher.pressKeyForOs(os, &.{override}, minus, '-').command == .window_new);
        matcher = .{ .mode = "tmux", .once = true };
        try std.testing.expect(matcher.pressKeyForOs(os, &.{}, minus, '-') == .pass);
    }
}

test "leader semicolon resolves to last pane and can be reassigned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const defaults = try resolve(arena.allocator(), request.defaults[0].bindings);
    var matcher: Matcher = .{ .mode = "tmux", .once = true };
    try std.testing.expect(matcher.pressKey(defaults, Chord.parse(";").?, ';').command == .pane_toggle_last);
    const custom = try resolve(arena.allocator(), &.{.{ .keys = &.{"ctrl+p"}, .action = "pane.toggle_last" }});
    try std.testing.expect(matcher.pressKey(custom, Chord.parse("ctrl+p").?, 'p').command == .pane_toggle_last);
}

test "session picker toggle respects defaults, removal, reassignment and leader sequences" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const defaults = try resolve(arena.allocator(), request.defaults[0].bindings);
    const custom = try resolve(arena.allocator(), &.{
        .{ .keys = &.{"ctrl+t"}, .action = "client.tab.new" },
        .{ .mode = "tmux", .keys = &.{ "g", "t" }, .action = "client.session_picker.toggle" },
    });
    var matcher: Matcher = .{};
    const ctrl_t = Chord.parse("ctrl+t").?;
    const t = Chord.parse("t").?;
    try std.testing.expect(matcher.pressKey(defaults, ctrl_t, 't') == .pass);
    try std.testing.expect(matcher.pressKey(defaults, t, 't') == .pass);
    try std.testing.expect(matcher.pressKey(defaults, Chord.parse("ctrl+b").?, 'b') == .consumed);
    try std.testing.expect(matcher.pressKey(defaults, t, 't').command == .session_picker_toggle);
    try std.testing.expect(matcher.pressKey(defaults, t, 't') == .pass);
    try std.testing.expect(matcher.pressKey(custom, ctrl_t, 't').command == .window_new);
    try std.testing.expect(matcher.pressKey(custom, Chord.parse("ctrl+b").?, 'b') == .consumed);
    try std.testing.expect(matcher.pressKey(custom, Chord.parse("g").?, 'g') == .consumed);
    try std.testing.expect(matcher.pressKey(custom, Chord.parse("t").?, 't').command == .session_picker_toggle);
}

test "copy mode obeys server order, sequences, canonical keys and removals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bindings = try resolve(arena.allocator(), &.{
        copyBinding("j", .page_down),
        copyBinding("j", .down),
        .{ .mode = "copy", .keys = &.{ "g", "g" }, .action = "copy.top" },
        copyBinding("esc", .exit),
        copyBinding("pageup", .page_up),
        copyBinding("pagedown", .page_down),
    });
    var matcher: Matcher = .{ .mode = "copy" };
    try std.testing.expect(matcher.press(bindings, Chord.parse("j").?).command.copy_mode_action == .page_down);
    try std.testing.expect(matcher.press(bindings, Chord.parse("q").?) == .pass);
    try std.testing.expect(matcher.press(bindings, Chord.parse("g").?) == .consumed);
    try std.testing.expect(matcher.press(bindings, Chord.parse("g").?).command.copy_mode_action == .top);
    try std.testing.expect(matcher.press(bindings, Chord.parse("escape").?).command.copy_mode_action == .exit);
    try std.testing.expect(matcher.press(bindings, Chord.parse("page_up").?).command.copy_mode_action == .page_up);
    try std.testing.expect(matcher.press(bindings, Chord.parse("page_down").?).command.copy_mode_action == .page_down);
    matcher = .{};
    try std.testing.expect(matcher.press(bindings, Chord.parse("j").?) == .pass);
}

test "leader bracket uses the resolved copy binding without reviving an unbound key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bindings = try resolve(arena.allocator(), request.defaults[0].bindings);
    try std.testing.expectEqual(clientDefaults.len, bindings.len);
    var matcher: Matcher = .{};
    const bracket = Chord.parse("[").?;
    try std.testing.expect(matcher.pressKey(bindings, bracket, '[') == .pass);
    try std.testing.expect(matcher.pressKey(bindings, Chord.parse("ctrl+b").?, 'b') == .consumed);
    try std.testing.expect(matcher.pressKey(bindings, bracket, '[').command == .copy_mode_enter);
    matcher = .{ .mode = "tmux", .once = true };
    try std.testing.expect(matcher.pressKey(&.{}, bracket, '[') == .pass);
    matcher = .{ .mode = "tmux", .once = true };
    const override = Binding{ .mode = "tmux", .keys = &.{bracket}, .command = .pane_close, .once = false };
    try std.testing.expect(matcher.pressKey(&.{override}, bracket, '[').command == .pane_close);
}

test "colon opens the palette only after the tmux leader and respects explicit bindings" {
    const colon = Chord.parse("shift+;").?;
    var matcher = Matcher{};
    try std.testing.expect(matcher.pressKey(&.{}, colon, ':') == .pass);
    matcher = .{ .mode = "tmux", .once = true };
    try std.testing.expect(matcher.pressKey(&.{}, colon, ':').command == .palette_open);
    try std.testing.expect(matcher.mode.len == 0);
    matcher = .{ .mode = "tmux", .once = true };
    const override = Binding{ .mode = "tmux", .keys = &.{colon}, .command = .session_new, .once = false };
    try std.testing.expect(matcher.pressKey(&.{override}, colon, ':').command == .session_new);
}

test "Ctrl+C and Ctrl+[ pass through to the terminal unless the leader was pressed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bindings = try resolve(arena.allocator(), clientDefaults[0..]);
    var matcher: Matcher = .{};
    const leader = Chord.parse("ctrl+b").?;
    for ([_][]const u8{ "ctrl+c", "ctrl+[" }, "c[") |key, cp| {
        const cancel = Chord.parse(key).?;
        try std.testing.expect(matcher.pressKey(bindings, cancel, cp) == .pass);
        try std.testing.expect(matcher.pressKey(bindings, leader, 'b') == .consumed);
        try std.testing.expectEqualStrings("tmux", matcher.mode);
        try std.testing.expect(matcher.pressKey(bindings, cancel, cp) == .consumed);
        try std.testing.expectEqualStrings("", matcher.mode);
    }
}

test "remapping leader cancellation to Ctrl+X leaves Ctrl+C available for a user command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Simulate the keymap returned by Rex after a user overrides the defaults.
    const bindings = try resolve(arena.allocator(), &.{
        .{ .mode = "tmux", .keys = &.{"ctrl+x"}, .action = "client.mode.exit" },
        .{ .mode = "tmux", .keys = &.{"ctrl+c"}, .action = "client.tab.new" },
    });
    var matcher: Matcher = .{};
    const leader = Chord.parse("ctrl+b").?;
    try std.testing.expect(matcher.pressKey(bindings, leader, 'b') == .consumed);
    try std.testing.expect(matcher.pressKey(bindings, Chord.parse("ctrl+x").?, 'x') == .consumed);
    try std.testing.expectEqualStrings("", matcher.mode);

    try std.testing.expect(matcher.pressKey(bindings, leader, 'b') == .consumed);
    try std.testing.expect(matcher.pressKey(bindings, Chord.parse("ctrl+c").?, 'c').command == .window_new);

    // The omitted Ctrl+[ binding must not be restored by a hardcoded fallback.
    try std.testing.expect(matcher.pressKey(bindings, leader, 'b') == .consumed);
    try std.testing.expect(matcher.pressKey(bindings, Chord.parse("ctrl+[").?, '[') == .pass);
}

test "leader digits follow status line numbering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ("1234567890", 0..) |key, index| {
        var args: std.json.Value = .{ .object = .empty };
        try args.object.put(arena.allocator(), "index", .{ .integer = key - '0' });
        const configured = action(.{ .mode = "tmux", .keys = &.{&.{key}}, .action = "client.tab.goto", .args = args }).?;
        try std.testing.expectEqual(index, configured.window_select.index);
        var matcher: Matcher = .{ .mode = "tmux", .once = true };
        const result = matcher.pressKey(&.{}, Chord.parse(&.{key}).?, key);
        try std.testing.expectEqual(index, result.command.window_select.index);
    }
}

test "leader defaults are one-shot and respect explicit overrides" {
    var matcher: Matcher = .{};
    const leader = Chord.parse("ctrl+b").?;
    const expected = [_]commands.Command{ .pane_pick, .session_pick, .window_pick, .{ .layout_cycle = .next }, .layout_center, .{ .pane_focus = .left }, .{ .pane_focus = .down }, .{ .pane_focus = .up }, .{ .pane_focus = .right } };
    for ("qswuyhjkl", expected) |key, cmd| {
        var chord = Chord.parse(&.{key}).?;
        if (key == 'u' or key == 'y') {
            try std.testing.expect(matcher.pressKey(&.{}, leader, 'b') == .consumed);
            try std.testing.expect(matcher.pressKey(&.{}, chord, key) == .pass);
            chord.ctrl = true;
        }
        try std.testing.expect(matcher.pressKey(&.{}, chord, key) == .pass);
        try std.testing.expect(matcher.pressKey(&.{}, leader, 'b') == .consumed);
        try std.testing.expect(std.meta.eql(cmd, matcher.pressKey(&.{}, chord, key).command));
        try std.testing.expectEqualStrings("", matcher.mode);
    }
    const u = Chord.parse("ctrl+u").?;
    const override = Binding{ .mode = "tmux", .keys = &.{u}, .command = .session_new, .once = false };
    matcher = .{ .mode = "tmux", .once = true };
    try std.testing.expect(matcher.pressKey(&.{override}, u, 'u').command == .session_new);
}

test "tmux split shortcuts resolve to the requested pane direction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bindings = try resolve(arena.allocator(), &.{
        .{ .mode = "tmux", .keys = &.{"shift+5"}, .action = "pane.split.right" },
        .{ .mode = "tmux", .keys = &.{"-"}, .action = "pane.split.down" },
    });
    var matcher = Matcher{ .mode = "tmux" };
    try std.testing.expectEqual(commands.Direction.right, matcher.press(bindings, Chord.parse("shift+5").?).command.pane_split.direction);
    try std.testing.expectEqual(commands.Direction.down, matcher.press(bindings, Chord.parse("-").?).command.pane_split.direction);
}

test "leader u cycles width and repeats until 500 ms after the last u" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bindings = try resolve(arena.allocator(), &clientDefaults);
    const leader = Chord.parse("ctrl+b").?;
    const u = Chord.parse("u").?;
    var matcher: Matcher = .{};
    try std.testing.expect(matcher.pressTimedKey(bindings, leader, 'b', 0) == .consumed);
    for ([_]i64{ 1, 400_000, 800_000 }) |now| {
        try std.testing.expect(matcher.pressTimedKey(bindings, u, 'u', now).command == .pane_cycle_width);
    }
    try std.testing.expect(matcher.pressTimedKey(bindings, u, 'u', 1_300_000) == .pass);
}

test "leader resize repeats for 500 ms after each resize" {
    const leader = Chord.parse("ctrl+b").?;
    const left = Chord.parse("shift+h").?;
    const right = Chord.parse("shift+l").?;
    const x = Chord.parse("x").?;
    const bindings = [_]Binding{
        .{ .mode = "tmux", .keys = &.{left}, .command = .{ .pane_resize = .{ .direction = .left } }, .once = false },
        .{ .mode = "tmux", .keys = &.{right}, .command = .{ .pane_resize = .{ .direction = .right } }, .once = false },
        .{ .mode = "tmux", .keys = &.{x}, .command = .window_close, .once = false },
    };
    var matcher: Matcher = .{};
    try std.testing.expect(matcher.pressTimedKey(&bindings, leader, 'b', 0) == .consumed);
    try std.testing.expect(matcher.pressTimedKey(&bindings, left, 'H', 1_000_000).command.pane_resize.direction == .left);
    try std.testing.expect(matcher.pressTimedKey(&bindings, left, 'H', 1_400_000).command.pane_resize.direction == .left);
    try std.testing.expect(matcher.pressTimedKey(&bindings, right, 'L', 1_800_000).command.pane_resize.direction == .right);
    try std.testing.expect(matcher.pressTimedKey(&bindings, left, 'H', 2_300_000) == .pass);

    try std.testing.expect(matcher.pressTimedKey(&bindings, leader, 'b', 3_000_000) == .consumed);
    try std.testing.expect(matcher.pressTimedKey(&bindings, left, 'H', 3_100_000).command == .pane_resize);
    try std.testing.expect(matcher.pressTimedKey(&bindings, x, 'x', 3_200_000) == .pass);
    try std.testing.expect(matcher.pressTimedKey(&bindings, left, 'H', 3_300_000) == .pass);
    try std.testing.expect(matcher.pressTimedKey(&bindings, leader, 'b', 3_400_000) == .consumed);
    try std.testing.expect(matcher.pressTimedKey(&bindings, x, 'x', 3_500_000).command == .window_close);
    try std.testing.expect(matcher.pressTimedKey(&bindings, left, 'H', 3_600_000) == .pass);
}

test "resolve server bindings in order, keeping modes and typed arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const raw = try std.json.parseFromSliceLeaky(Wire.Result, alloc,
        \\{"config":{"hash":"test"},"bindings":[{"keys":["ctrl+b"],"action":"client.mode.enter","args":{"name":"tmux","once":true}},
        \\{"keys":["x"],"action":"unknown"},{"mode":"tmux","keys":["shift+h"],"action":"pane.resize","args":{"direction":"left","amount":5}}]}
    , .{});
    const bindings = try resolve(alloc, raw.bindings.?);
    try std.testing.expectEqual(2, bindings.len);
    var matcher = Matcher{};
    const h = Chord.parse("shift+h").?;
    try std.testing.expect(matcher.press(bindings, h) == .pass);
    try std.testing.expect(matcher.press(bindings, Chord.parse("ctrl+b").?) == .consumed);
    try std.testing.expect(matcher.press(bindings, h).command.pane_resize.direction == .left);
    try std.testing.expect(matcher.press(bindings, h) == .pass);
    try std.testing.expect(bindings[0].once and bindings[0].keys[0].ctrl);
    try std.testing.expectEqualStrings(bindings[0].command.input_enter_mode, bindings[1].mode);
    try std.testing.expectEqual(5, bindings[1].command.pane_resize.cells.?);
    try std.testing.expect(Chord.parse("ctrl++").?.key.character == '+');
    try std.testing.expect(Chord.parse("bad+x") == null);
}

test "paste uses the platform shortcut only when bound and leaves Ctrl+V alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bindings = try resolve(arena.allocator(), request.defaults[0].bindings);
    const mac = @import("builtin").os.tag == .macos;
    const paste = Chord.parse(if (mac) "cmd+v" else "ctrl+shift+v").?;
    const cp: u32 = if (mac) 'v' else 'V';
    var matcher = Matcher{};
    try std.testing.expect(matcher.pressKey(bindings, paste, cp).command == .clipboard_paste);
    try std.testing.expect(matcher.pressKey(&.{}, paste, cp) == .pass);
    try std.testing.expect(matcher.pressKey(bindings, Chord.parse("ctrl+v").?, 'v') == .pass);
}
