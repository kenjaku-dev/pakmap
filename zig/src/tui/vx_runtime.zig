//! libvaxis (`v0.6.0`) runtime bridge for pakmap TUI:
//! - Real TTY capability discovery, Kitty Keyboard Protocol, grapheme width (`uucode`),
//!   synchronized output (`?2026h/l`), bracketed paste, SGR mouse, OSC 52 clipboard,
//!   OSC 8 hyperlinks, and SIGWINCH handling via `vaxis.Loop`.
//! - Safe `suspendForShell` / `resumeFromShell` lifecycle around interactive `pacman`/`makepkg`/`$EDITOR`.
//! - Headless `HeadlessWindow` test harness for zero-TTY visual and stress tests.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const vaxis = @import("vaxis");
const logging = @import("../logging.zig");
const keys = @import("keys.zig");

pub const VxEvent = union(enum) {
    key_press: vaxis.Key,
    winsize: vaxis.Winsize,
    mouse: vaxis.Mouse,
    paste_start,
    paste_end,
    focus_in,
    focus_out,
};

var g_signal_quit: std.atomic.Value(bool) = .init(false);

fn quitSignalHandler(_: linux.SIG) callconv(.c) void {
    g_signal_quit.store(true, .release);
}

pub fn installSignalHandlers() void {
    g_signal_quit.store(false, .release);
    const act: linux.Sigaction = .{
        .handler = .{ .handler = quitSignalHandler },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.TERM, &act, null);
    _ = linux.sigaction(.HUP, &act, null);
}

pub fn signalQuitRequested() bool {
    return g_signal_quit.load(.acquire);
}

pub fn stdioDead() bool {
    var pfd = [1]linux.pollfd{.{
        .fd = linux.STDIN_FILENO,
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    const rc = linux.poll(&pfd, 1, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    return (pfd[0].revents & (linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL)) != 0;
}

/// Measure terminal display width using libvaxis's full Unicode grapheme engine (`uucode`).
pub fn displayWidth(str: []const u8) usize {
    return vaxis.gwidth.gwidth(str, .unicode);
}

/// Translate a `vaxis.Key` into pakmap's unified `keys.Event`.
pub fn translateKey(k: vaxis.Key) ?keys.Event {
    const mods: keys.KeyModifiers = .{
        .shift = k.mods.shift,
        .ctrl = k.mods.ctrl,
        .alt = k.mods.alt,
    };

    // Shift+Tab -> BackTab
    if (k.codepoint == vaxis.Key.tab and k.mods.shift) {
        return .{ .key = .{ .code = .back_tab, .modifiers = .none } };
    }

    const special: ?keys.KeyCode = switch (k.codepoint) {
        vaxis.Key.enter => .enter,
        vaxis.Key.escape => .esc,
        vaxis.Key.backspace => .backspace,
        vaxis.Key.delete => .delete,
        vaxis.Key.tab => .tab,
        vaxis.Key.up => .up,
        vaxis.Key.down => .down,
        vaxis.Key.left => .left,
        vaxis.Key.right => .right,
        vaxis.Key.home => .home,
        vaxis.Key.end => .end,
        vaxis.Key.page_up => .page_up,
        vaxis.Key.page_down => .page_down,
        vaxis.Key.f1 => .{ .f = 1 },
        vaxis.Key.f2 => .{ .f = 2 },
        vaxis.Key.f3 => .{ .f = 3 },
        vaxis.Key.f4 => .{ .f = 4 },
        vaxis.Key.f5 => .{ .f = 5 },
        vaxis.Key.f6 => .{ .f = 6 },
        vaxis.Key.f7 => .{ .f = 7 },
        vaxis.Key.f8 => .{ .f = 8 },
        vaxis.Key.f9 => .{ .f = 9 },
        vaxis.Key.f10 => .{ .f = 10 },
        vaxis.Key.f11 => .{ .f = 11 },
        vaxis.Key.f12 => .{ .f = 12 },
        else => null,
    };
    if (special) |code| {
        return .{ .key = .{ .code = code, .modifiers = mods } };
    }

    // Printable/character key: prefer shifted text when Shift produced an uppercase or symbol
    // (e.g. Shift+'/' -> '?', Shift+'s' -> 'S', Arabic/UTF-8 text) unless Ctrl/Alt is held.
    if (!mods.ctrl and !mods.alt) {
        if (k.text) |txt| {
            if (txt.len > 0) {
                if (std.unicode.Utf8View.init(txt)) |view| {
                    var it = view.iterator();
                    if (it.nextCodepoint()) |cp| {
                        return .{ .key = .{ .code = .{ .char = cp }, .modifiers = .none } };
                    }
                } else |_| {}
            }
        }
        if (k.shifted_codepoint) |scp| {
            if (k.mods.shift and scp >= 0x20 and scp < 0x110000) {
                return .{ .key = .{ .code = .{ .char = scp }, .modifiers = .none } };
            }
        }
    }

    if (k.codepoint >= 0x20 and k.codepoint < 0x110000) {
        return .{ .key = .{ .code = .{ .char = k.codepoint }, .modifiers = mods } };
    }
    return null;
}

/// Translate a `vaxis.Mouse` event into pakmap's `keys.Event`.
pub fn translateMouse(m: vaxis.Mouse) ?keys.Event {
    const col: u16 = if (m.col < 0) 0 else @intCast(m.col);
    const row: u16 = if (m.row < 0) 0 else @intCast(m.row);
    const kind: keys.MouseEventKind = switch (m.button) {
        .left => if (m.type == .press) .left_down else return null,
        .wheel_up => .scroll_up,
        .wheel_down => .scroll_down,
        else => return null,
    };
    return .{ .mouse = .{ .kind = kind, .col = col, .row = row } };
}

fn cloneEnvMap(allocator: std.mem.Allocator, src: ?*const std.process.Environ.Map) !std.process.Environ.Map {
    var out = std.process.Environ.Map.init(allocator);
    errdefer out.deinit();
    if (src) |s| {
        var it = s.iterator();
        while (it.next()) |e| {
            try out.put(e.key_ptr.*, e.value_ptr.*);
        }
    }
    return out;
}

/// Heap-allocated libvaxis terminal host (stable address for `vaxis.Loop` and SIGWINCH).
pub const VxTerminal = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env_copy: std.process.Environ.Map,
    tty_buf: [8192]u8 = undefined,
    tty: vaxis.Tty,
    vx: vaxis.Vaxis,
    loop: vaxis.Loop(VxEvent),
    mouse: bool,
    tty_open: bool = false,
    loop_running: bool = false,
    in_paste: bool = false,

    pub fn create(
        allocator: std.mem.Allocator,
        io: Io,
        environ_map: ?*const std.process.Environ.Map,
        mouse: bool,
    ) !*VxTerminal {
        const self = try allocator.create(VxTerminal);
        errdefer allocator.destroy(self);

        self.allocator = allocator;
        self.io = io;
        self.mouse = mouse;
        self.tty_open = false;
        self.loop_running = false;
        self.in_paste = false;

        self.env_copy = try cloneEnvMap(allocator, environ_map);
        errdefer self.env_copy.deinit();

        self.tty = try vaxis.Tty.init(io, &self.tty_buf);
        self.tty_open = true;
        errdefer {
            if (self.tty_open) {
                self.tty.deinit();
                self.tty_open = false;
            }
        }

        self.vx = try vaxis.init(io, allocator, &self.env_copy, .{});
        errdefer self.vx.deinit(allocator, self.tty.writer());

        self.loop = .init(io, &self.tty, &self.vx);
        try self.loop.start();
        self.loop_running = true;
        errdefer {
            if (self.loop_running) {
                self.loop.stop();
                self.loop_running = false;
            }
        }

        try self.vx.enterAltScreen(self.tty.writer());
        // Query terminal capabilities with a snappy 180ms cap so dumb PTYs/CI boot fast
        self.vx.queryTerminal(self.tty.writer(), Io.Duration.fromMilliseconds(180)) catch {};
        self.vx.setTitle(self.tty.writer(), "pakmap") catch {};
        self.vx.setBracketedPaste(self.tty.writer(), true) catch {};
        if (self.mouse) {
            self.vx.setMouseMode(self.tty.writer(), true) catch {};
        }

        const ws = self.tty.getWinsize() catch vaxis.Winsize{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 };
        try self.vx.resize(allocator, self.tty.writer(), ws);
        return self;
    }

    pub fn destroy(self: *VxTerminal) void {
        if (self.loop_running) {
            self.loop.stop();
            self.loop_running = false;
        }
        if (self.tty_open) {
            self.vx.deinit(self.allocator, self.tty.writer());
            self.tty.deinit();
            self.tty_open = false;
        } else {
            var discard_buf: [64]u8 = undefined;
            var disc = Io.Writer.Discarding.init(&discard_buf);
            self.vx.deinit(self.allocator, &disc.writer);
        }
        self.env_copy.deinit();
        self.allocator.destroy(self);
    }

    pub fn window(self: *VxTerminal) vaxis.Window {
        return self.vx.window();
    }

    pub fn render(self: *VxTerminal) !void {
        if (!self.tty_open) return;
        try self.vx.render(self.tty.writer());
    }

    pub fn setTitle(self: *VxTerminal, title: []const u8) void {
        if (!self.tty_open) return;
        self.vx.setTitle(self.tty.writer(), title) catch {};
    }

    pub fn copyToClipboard(self: *VxTerminal, text: []const u8) void {
        if (!self.tty_open) return;
        self.vx.copyToSystemClipboard(self.tty.writer(), text, self.allocator) catch {};
    }

    pub fn suspendForShell(self: *VxTerminal) void {
        if (self.loop_running) {
            self.loop.stop();
            self.loop_running = false;
        }
        if (self.tty_open) {
            self.vx.resetState(self.tty.writer()) catch {};
            self.tty.deinit();
            self.tty_open = false;
        }
        logging.setTuiPaused(true);
    }

    pub fn resumeFromShell(self: *VxTerminal) !void {
        logging.setTuiPaused(false);
        self.tty = try vaxis.Tty.init(self.io, &self.tty_buf);
        self.tty_open = true;
        errdefer {
            self.tty.deinit();
            self.tty_open = false;
            logging.setTuiPaused(true);
        }

        self.loop = .init(self.io, &self.tty, &self.vx);
        try self.loop.start();
        self.loop_running = true;

        try self.vx.enterAltScreen(self.tty.writer());
        self.vx.enableDetectedFeatures(self.tty.writer()) catch {};
        self.vx.setTitle(self.tty.writer(), "pakmap") catch {};
        self.vx.setBracketedPaste(self.tty.writer(), true) catch {};
        if (self.mouse) {
            self.vx.setMouseMode(self.tty.writer(), true) catch {};
        }

        const ws = self.tty.getWinsize() catch vaxis.Winsize{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 };
        try self.vx.resize(self.allocator, self.tty.writer(), ws);
        self.vx.queueRefresh();
    }

    fn processVxEvent(self: *VxTerminal, ev: VxEvent) ?keys.Event {
        switch (ev) {
            .key_press => |k| return translateKey(k),
            .winsize => |ws| {
                if (self.tty_open) {
                    self.vx.resize(self.allocator, self.tty.writer(), ws) catch {};
                }
                return .{ .resize = .{ .w = ws.cols, .h = ws.rows } };
            },
            .mouse => |m| return translateMouse(self.vx.translateMouse(m)),
            .paste_start => {
                self.in_paste = true;
                return null;
            },
            .paste_end => {
                self.in_paste = false;
                return null;
            },
            .focus_in, .focus_out => return null,
        }
    }

    /// Wait up to `timeout_ms` for the next translated event (non-blocking drain first).
    pub fn pollEvent(self: *VxTerminal, timeout_ms: i32) ?keys.Event {
        const budget_ms: u64 = if (timeout_ms <= 0) 0 else @intCast(timeout_ms);
        const start_ns = Io.Clock.awake.now(self.io).nanoseconds;
        const budget_ns: i128 = @as(i128, budget_ms) * std.time.ns_per_ms;

        while (true) {
            while (self.loop.tryEvent() catch null) |vx_ev| {
                if (self.processVxEvent(vx_ev)) |ev| return ev;
            }
            if (signalQuitRequested() or stdioDead()) return null;
            const elapsed = Io.Clock.awake.now(self.io).nanoseconds - start_ns;
            if (elapsed >= budget_ns) return null;
            const rem_ns = budget_ns - elapsed;
            const slice_ns = @min(rem_ns, 10 * std.time.ns_per_ms);
            self.io.sleep(Io.Duration.fromNanoseconds(@intCast(slice_ns)), .awake) catch return null;
        }
    }
};

/// Headless vaxis Screen + Window wrapper for zero-TTY unit, visual, and stress tests.
/// Owns a frame arena so grapheme/URI slices written into cells remain alive until `resetFrame`/`deinit`.
pub const HeadlessScreen = struct {
    screen: vaxis.Screen,
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) !HeadlessScreen {
        var screen = try vaxis.Screen.init(allocator, .{
            .cols = width,
            .rows = height,
            .x_pixel = 0,
            .y_pixel = 0,
        });
        screen.width_method = .unicode;
        return .{
            .screen = screen,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *HeadlessScreen, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        self.screen.deinit(allocator);
    }

    pub fn resetFrame(self: *HeadlessScreen) void {
        _ = self.arena.reset(.retain_capacity);
        self.screen.clear();
    }

    pub fn frameAllocator(self: *HeadlessScreen) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn window(self: *HeadlessScreen) vaxis.Window {
        return .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = self.screen.width,
            .height = self.screen.height,
            .screen = &self.screen,
        };
    }

    /// Dump trimmed rows of the headless `vaxis.Screen` as plain UTF-8 lines for assertions.
    pub fn dumpText(self: *const HeadlessScreen, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var row: u16 = 0;
        while (row < self.screen.height) : (row += 1) {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(allocator);
            var col: u16 = 0;
            while (col < self.screen.width) : (col += 1) {
                const cell = self.screen.readCell(col, row) orelse continue;
                const g = if (cell.char.grapheme.len == 0) " " else cell.char.grapheme;
                try line.appendSlice(allocator, g);
                if (cell.char.width > 1) {
                    col +|= cell.char.width - 1;
                }
            }
            const trimmed = std.mem.trimEnd(u8, line.items, " ");
            try out.appendSlice(allocator, trimmed);
            try out.append(allocator, '\n');
        }
        return try out.toOwnedSlice(allocator);
    }
};

test "Phase 1 (libvaxis): translateKey, translateMouse, unicode displayWidth, and HeadlessScreen" {
    const gpa = std.testing.allocator;

    // Key translations (Enter, Esc, Ctrl+C, Shift+Tab, F5, shifted '?', Arabic text)
    try std.testing.expectEqual(keys.KeyCode.enter, translateKey(.{ .codepoint = vaxis.Key.enter }).?.key.code);
    try std.testing.expectEqual(keys.KeyCode.esc, translateKey(.{ .codepoint = vaxis.Key.escape }).?.key.code);
    try std.testing.expectEqual(keys.KeyCode.back_tab, translateKey(.{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } }).?.key.code);
    try std.testing.expectEqual(keys.KeyCode{ .f = 5 }, translateKey(.{ .codepoint = vaxis.Key.f5 }).?.key.code);

    const ctrl_c = translateKey(.{ .codepoint = 'c', .mods = .{ .ctrl = true } }).?.key;
    try std.testing.expect(ctrl_c.modifiers.ctrl);
    try std.testing.expectEqual(keys.KeyCode{ .char = 'c' }, ctrl_c.code);

    const qmark = translateKey(.{ .codepoint = '/', .shifted_codepoint = '?', .text = "?", .mods = .{ .shift = true } }).?.key;
    try std.testing.expectEqual(keys.KeyCode{ .char = '?' }, qmark.code);
    try std.testing.expect(!qmark.modifiers.ctrl and !qmark.modifiers.alt);

    const ar = translateKey(.{ .codepoint = 'ب', .text = "ب" }).?.key;
    try std.testing.expectEqual(keys.KeyCode{ .char = 'ب' }, ar.code);

    // Mouse translation
    const click = translateMouse(.{ .col = 12, .row = 5, .button = .left, .mods = .{}, .type = .press }).?.mouse;
    try std.testing.expectEqual(keys.MouseEventKind.left_down, click.kind);
    try std.testing.expectEqual(@as(u16, 12), click.col);
    try std.testing.expectEqual(@as(u16, 5), click.row);

    // Real uucode grapheme width (Arabic tashkeel = 0, CJK = 2)
    try std.testing.expectEqual(@as(usize, 3), displayWidth("بَحْثٌ"));
    try std.testing.expectEqual(@as(usize, 2), displayWidth("日"));

    // Headless vaxis Screen + Window rendering
    var hs = try HeadlessScreen.init(gpa, 30, 5);
    defer hs.deinit(gpa);
    const win = hs.window();
    win.clear();
    const box = win.child(.{ .x_off = 0, .y_off = 0, .width = 30, .height = 5, .border = .{ .where = .all, .glyphs = .single_rounded } });
    _ = box.printSegment(.{ .text = "pakmap vaxis" }, .{});
    const dump = try hs.dumpText(gpa);
    defer gpa.free(dump);
    try std.testing.expect(std.mem.indexOf(u8, dump, "pakmap vaxis") != null);
}
