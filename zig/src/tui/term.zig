//! Native Linux POSIX terminal backend for the TUI:
//! - Termios raw mode, alternate screen (`?1049h/l`), cursor show/hide, optional SGR mouse (`?1000h/?1006h`)
//! - Diff-based ANSI SGR presenter (`present`) over `buffer.Buffer`
//! - Non-blocking `poll(2)` + CSI/SS3/UTF-8/SGR-mouse input decoder
//! - `suspendAndRun` with guaranteed cleanup, pending-input drain, and reentry
//! - SIGTERM/SIGINT/SIGHUP atomic flag + `stdioDead` orphan check
const std = @import("std");
const linux = std.os.linux;
const style_mod = @import("style.zig");
const Color = style_mod.Color;
const Modifier = style_mod.Modifier;
const logging = @import("../logging.zig");
const buffer = @import("buffer.zig");
const keys = @import("keys.zig");

const TIOCGWINSZ: u32 = 0x5413;
const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

var g_signal_quit: std.atomic.Value(bool) = .init(false);
var g_signal_resize: std.atomic.Value(bool) = .init(false);

fn signalHandler(_: linux.SIG) callconv(.c) void {
    g_signal_quit.store(true, .release);
}

fn winchHandler(_: linux.SIG) callconv(.c) void {
    g_signal_resize.store(true, .release);
}

pub fn installSignalHandlers() void {
    g_signal_quit.store(false, .release);
    g_signal_resize.store(false, .release);
    const act: linux.Sigaction = .{
        .handler = .{ .handler = signalHandler },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.TERM, &act, null);
    _ = linux.sigaction(.INT, &act, null);
    _ = linux.sigaction(.HUP, &act, null);

    const wact: linux.Sigaction = .{
        .handler = .{ .handler = winchHandler },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.WINCH, &wact, null);
}

pub fn signalQuitRequested() bool {
    return g_signal_quit.load(.acquire);
}

pub fn takeResizeSignal() bool {
    return g_signal_resize.swap(false, .acq_rel);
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

fn writeAllFd(fd: linux.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data.ptr + off, data.len - off);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return;
        off += rc;
    }
}

pub const Terminal = struct {
    allocator: std.mem.Allocator,
    orig_termios: linux.termios,
    termios_saved: bool = false,
    mouse: bool = false,
    front: buffer.Buffer,
    back: buffer.Buffer,
    force_full: bool = true,
    out_buf: std.Io.Writer.Allocating,
    in_buf: [256]u8 = undefined,
    in_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, mouse: bool) !Terminal {
        var orig: linux.termios = std.mem.zeroes(linux.termios);
        if (linux.errno(linux.tcgetattr(linux.STDIN_FILENO, &orig)) != .SUCCESS) {
            return error.NotATty;
        }
        const sz = querySize();
        var front = try buffer.Buffer.init(allocator, sz.w, sz.h);
        errdefer front.deinit(allocator);
        var back = try buffer.Buffer.init(allocator, sz.w, sz.h);
        errdefer back.deinit(allocator);

        var self: Terminal = .{
            .allocator = allocator,
            .orig_termios = orig,
            .termios_saved = true,
            .mouse = mouse,
            .front = front,
            .back = back,
            .force_full = true,
            .out_buf = .init(allocator),
        };
        try self.enterRawAndAltScreen();
        return self;
    }

    pub fn deinit(self: *Terminal) void {
        self.leaveRawAndAltScreen();
        self.front.deinit(self.allocator);
        self.back.deinit(self.allocator);
        self.out_buf.deinit();
    }

    pub fn querySize() struct { w: u16, h: u16 } {
        var ws: Winsize = std.mem.zeroes(Winsize);
        if (linux.errno(linux.ioctl(linux.STDOUT_FILENO, TIOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS and ws.ws_col > 0 and ws.ws_row > 0) {
            return .{ .w = ws.ws_col, .h = ws.ws_row };
        }
        ws = std.mem.zeroes(Winsize);
        if (linux.errno(linux.ioctl(linux.STDIN_FILENO, TIOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS and ws.ws_col > 0 and ws.ws_row > 0) {
            return .{ .w = ws.ws_col, .h = ws.ws_row };
        }
        return .{ .w = 80, .h = 24 };
    }

    pub fn enterRawAndAltScreen(self: *Terminal) !void {
        var raw = self.orig_termios;
        raw.iflag.IGNBRK = false;
        raw.iflag.BRKINT = false;
        raw.iflag.PARMRK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.INLCR = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cflag.CSIZE = .CS8;
        raw.cflag.PARENB = false;
        raw.cc[@backingInt(linux.V.MIN)] = 0;
        raw.cc[@backingInt(linux.V.TIME)] = 0;

        if (linux.errno(linux.tcsetattr(linux.STDIN_FILENO, .FLUSH, &raw)) != .SUCCESS) {
            return error.RawModeFailed;
        }
        // Enter alternate screen + hide cursor + clear
        writeAllFd(linux.STDOUT_FILENO, "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H");
        if (self.mouse) {
            writeAllFd(linux.STDOUT_FILENO, "\x1b[?1000h\x1b[?1006h");
        }
        self.force_full = true;
    }

    pub fn leaveRawAndAltScreen(self: *Terminal) void {
        // Always disable mouse capture, show cursor, reset SGR, leave alternate screen
        writeAllFd(linux.STDOUT_FILENO, "\x1b[?1006l\x1b[?1000l\x1b[0m\x1b[?25h\x1b[?1049l");
        if (self.termios_saved) {
            _ = linux.tcsetattr(linux.STDIN_FILENO, .FLUSH, &self.orig_termios);
        }
    }

    pub fn drainInput() void {
        var pfd = [1]linux.pollfd{.{ .fd = linux.STDIN_FILENO, .events = linux.POLL.IN, .revents = 0 }};
        var junk: [256]u8 = undefined;
        while (true) {
            const rc = linux.poll(&pfd, 1, 0);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            const r = linux.read(linux.STDIN_FILENO, &junk, junk.len);
            if (linux.errno(r) != .SUCCESS or r == 0) break;
        }
    }

    /// Suspend raw mode + altscreen, execute `ctx.run()`, drain input, and re-enter TUI cleanly.
    pub fn suspendForShell(self: *Terminal) void {
        self.leaveRawAndAltScreen();
        logging.setTuiPaused(true);
        self.in_len = 0;
        drainInput();
    }

    pub fn resumeFromShell(self: *Terminal) !void {
        logging.setTuiPaused(false);
        self.enterRawAndAltScreen() catch |e| {
            self.leaveRawAndAltScreen();
            logging.setTuiPaused(true);
            return e;
        };
        self.in_len = 0;
        drainInput();
        self.force_full = true;
    }

    /// Resize buffers if terminal dimensions changed, prepare clean back buffer for drawing.
    pub fn beginFrame(self: *Terminal) !*buffer.Buffer {
        const sz = querySize();
        if (self.back.area.width != sz.w or self.back.area.height != sz.h) {
            try self.back.resize(self.allocator, sz.w, sz.h);
            try self.front.resize(self.allocator, sz.w, sz.h);
            self.force_full = true;
        } else {
            self.back.reset();
        }
        return &self.back;
    }

    /// Diff `back` vs `front` and emit minimal ANSI escape stream to stdout.
    pub fn present(self: *Terminal) !void {
        self.out_buf.clearRetainingCapacity();
        const w = &self.out_buf.writer;

        // Synchronized update (?2026h/l) + hide cursor during paint to eliminate flicker
        try w.writeAll("\x1b[?2026h\x1b[?25l");
        if (self.force_full) {
            try w.writeAll("\x1b[0m\x1b[2J");
        }

        var cur_fg: Color = .reset;
        var cur_bg: Color = .reset;
        var cur_mod: Modifier = .none;
        var last_x: u16 = std.math.maxInt(u16);
        var last_y: u16 = std.math.maxInt(u16);

        var y: u16 = 0;
        while (y < self.back.area.height) : (y += 1) {
            var x: u16 = 0;
            while (x < self.back.area.width) : (x += 1) {
                const bc = self.back.cellConst(x, y);
                const fc = self.front.cellConst(x, y);
                const right_skip_changed = (x + 1 < self.back.area.width) and
                    (self.back.cellConst(x + 1, y).skip != self.front.cellConst(x + 1, y).skip);
                if (!self.force_full and bc.eql(fc) and !right_skip_changed) continue;
                if (bc.skip) continue;

                if (y != last_y or x != last_x) {
                    try w.print("\x1b[{d};{d}H", .{ y + 1, x + 1 });
                }
                if (!bc.fg.eql(cur_fg) or !bc.bg.eql(cur_bg) or !bc.modifier.eql(cur_mod)) {
                    try writeSgr(w, bc.fg, bc.bg, bc.modifier);
                    cur_fg = bc.fg;
                    cur_bg = bc.bg;
                    cur_mod = bc.modifier;
                }
                const sym = bc.symbol();
                try w.writeAll(sym);
                const cw: u16 = @intCast(@max(buffer.displayWidth(sym), 1));
                // Force explicit CUP on the next cell after any non-ASCII/emoji/wide glyph
                // so terminal wcwidth differences never shift borders or duplicate glyphs.
                if (sym.len > 1 or cw != 1) {
                    last_x = std.math.maxInt(u16);
                } else {
                    last_x = x +| cw;
                }
                last_y = y;
            }
        }

        try w.writeAll("\x1b[0m");
        if (self.back.cursor) |cur| {
            try w.print("\x1b[{d};{d}H\x1b[?25h", .{ cur.y + 1, cur.x + 1 });
        }
        try w.writeAll("\x1b[?2026l");

        writeAllFd(linux.STDOUT_FILENO, self.out_buf.written());

        // Copy back -> front
        @memcpy(self.front.cells, self.back.cells);
        self.front.cursor = self.back.cursor;
        self.force_full = false;
    }

    fn consumeBytes(self: *Terminal, count: usize) void {
        if (count == 0) return;
        const drop = @min(count, self.in_len);
        const rem = self.in_len - drop;
        if (rem > 0) {
            std.mem.copyForwards(u8, self.in_buf[0..rem], self.in_buf[drop..self.in_len]);
        }
        self.in_len = rem;
    }

    fn readMore(self: *Terminal, wait_ms: i32) bool {
        if (self.in_len >= self.in_buf.len) return false;
        var pfd = [1]linux.pollfd{.{
            .fd = linux.STDIN_FILENO,
            .events = linux.POLL.IN,
            .revents = 0,
        }};
        const rc = linux.poll(&pfd, 1, wait_ms);
        if (linux.errno(rc) != .SUCCESS or rc <= 0) return false;
        if ((pfd[0].revents & linux.POLL.IN) == 0) return false;

        const n_rc = linux.read(linux.STDIN_FILENO, self.in_buf[self.in_len..].ptr, self.in_buf.len - self.in_len);
        if (linux.errno(n_rc) != .SUCCESS or n_rc == 0) return false;
        self.in_len += n_rc;
        return true;
    }

    /// Wait up to `timeout_ms` for an input or resize event (preserving unread
    /// bytes in `in_buf` across calls so fast typing/paste/split UTF-8 never drops).
    pub fn pollEvent(self: *Terminal, timeout_ms: i32) ?keys.Event {
        if (takeResizeSignal()) {
            const sz = querySize();
            return .{ .resize = .{ .w = sz.w, .h = sz.h } };
        }

        while (true) {
            if (self.in_len > 0) {
                const res = decodeNext(self.in_buf[0..self.in_len], false);
                if (res.incomplete) {
                    if (self.readMore(25)) continue;
                    const fin = decodeNext(self.in_buf[0..self.in_len], true);
                    self.consumeBytes(@max(fin.consumed, 1));
                    if (fin.event) |ev| return ev;
                    continue;
                }
                self.consumeBytes(@max(res.consumed, 1));
                if (res.event) |ev| return ev;
                continue;
            }

            if (!self.readMore(timeout_ms)) {
                if (takeResizeSignal()) {
                    const sz = querySize();
                    return .{ .resize = .{ .w = sz.w, .h = sz.h } };
                }
                return null;
            }
        }
    }
};

fn writeSgr(w: anytype, fg: Color, bg: Color, mod: Modifier) !void {
    try w.writeAll("\x1b[0");
    if (mod.bold) try w.writeAll(";1");
    if (mod.dim) try w.writeAll(";2");
    if (mod.italic) try w.writeAll(";3");
    if (mod.underlined) try w.writeAll(";4");
    if (mod.reversed) try w.writeAll(";7");
    if (mod.crossed_out) try w.writeAll(";9");

    switch (fg) {
        .reset => {},
        .black => try w.writeAll(";30"),
        .red => try w.writeAll(";31"),
        .green => try w.writeAll(";32"),
        .yellow => try w.writeAll(";33"),
        .blue => try w.writeAll(";34"),
        .magenta => try w.writeAll(";35"),
        .cyan => try w.writeAll(";36"),
        .gray => try w.writeAll(";37"),
        .dark_gray => try w.writeAll(";90"),
        .white => try w.writeAll(";97"),
        .indexed => |i| try w.print(";38;5;{d}", .{i}),
        .rgb => |c| try w.print(";38;2;{d};{d};{d}", .{ c[0], c[1], c[2] }),
    }
    switch (bg) {
        .reset => {},
        .black => try w.writeAll(";40"),
        .red => try w.writeAll(";41"),
        .green => try w.writeAll(";42"),
        .yellow => try w.writeAll(";43"),
        .blue => try w.writeAll(";44"),
        .magenta => try w.writeAll(";45"),
        .cyan => try w.writeAll(";46"),
        .gray => try w.writeAll(";47"),
        .dark_gray => try w.writeAll(";100"),
        .white => try w.writeAll(";107"),
        .indexed => |i| try w.print(";48;5;{d}", .{i}),
        .rgb => |c| try w.print(";48;2;{d};{d};{d}", .{ c[0], c[1], c[2] }),
    }
    try w.writeByte('m');
}

pub const DecodeResult = struct {
    event: ?keys.Event = null,
    consumed: usize = 0,
    incomplete: bool = false,
};

fn parseCsiModifiers(code: u16) keys.KeyModifiers {
    if (code <= 1) return .none;
    const bits = code - 1;
    return .{
        .shift = (bits & 1) != 0,
        .alt = (bits & 2) != 0,
        .ctrl = (bits & 4) != 0,
    };
}

/// Streaming ANSI/UTF-8/CSI/SS3/SGR-mouse byte decoder (unit-testable without a TTY).
pub fn decodeNext(bytes: []const u8, final: bool) DecodeResult {
    if (bytes.len == 0) return .{};
    const b0 = bytes[0];

    if (b0 == 0x1b) {
        if (bytes.len == 1) {
            if (!final) return .{ .incomplete = true };
            return .{ .event = .{ .key = .{ .code = .esc } }, .consumed = 1 };
        }
        const b1 = bytes[1];
        if (b1 == '[') return decodeCsiNext(bytes, final);
        if (b1 == 'O') {
            if (bytes.len < 3) {
                if (!final) return .{ .incomplete = true };
                return .{ .event = .{ .key = .{ .code = .esc } }, .consumed = 1 };
            }
            const ev: ?keys.Event = switch (bytes[2]) {
                'A' => .{ .key = .{ .code = .up } },
                'B' => .{ .key = .{ .code = .down } },
                'C' => .{ .key = .{ .code = .right } },
                'D' => .{ .key = .{ .code = .left } },
                'H' => .{ .key = .{ .code = .home } },
                'F' => .{ .key = .{ .code = .end } },
                'P' => .{ .key = .{ .code = .{ .f = 1 } } },
                'Q' => .{ .key = .{ .code = .{ .f = 2 } } },
                'R' => .{ .key = .{ .code = .{ .f = 3 } } },
                'S' => .{ .key = .{ .code = .{ .f = 4 } } },
                else => null,
            };
            return .{ .event = ev, .consumed = 3 };
        }
        if (b1 == 0x7f or b1 == 0x08) {
            return .{ .event = .{ .key = .{ .code = .backspace, .modifiers = .{ .alt = true } } }, .consumed = 2 };
        }
        // Any other byte after ESC is treated as lone ESC (consuming only 0x1b) so
        // rapid `Esc` followed by `?`, `S`, `q`, `j`, `k` never gets swallowed as unbound Alt+<char>.
        return .{ .event = .{ .key = .{ .code = .esc } }, .consumed = 1 };
    }

    return switch (b0) {
        0x00 => .{ .event = .{ .key = .{ .code = .{ .char = ' ' }, .modifiers = .{ .ctrl = true } } }, .consumed = 1 },
        '\r', '\n' => .{ .event = .{ .key = .{ .code = .enter } }, .consumed = 1 },
        '\t' => .{ .event = .{ .key = .{ .code = .tab } }, .consumed = 1 },
        0x7f, 0x08 => .{ .event = .{ .key = .{ .code = .backspace } }, .consumed = 1 },
        0x1f => .{ .event = .{ .key = .{ .code = .{ .char = '/' }, .modifiers = .{ .ctrl = true } } }, .consumed = 1 },
        0x01...0x07, 0x0b, 0x0c, 0x0e...0x1a => .{ .event = .{ .key = .{
            .code = .{ .char = @as(u21, 'a' + (b0 - 1)) },
            .modifiers = .{ .ctrl = true },
        } }, .consumed = 1 },
        else => blk: {
            const len = std.unicode.utf8ByteSequenceLength(b0) catch break :blk .{ .event = null, .consumed = 1 };
            if (len > bytes.len) {
                if (!final) break :blk .{ .incomplete = true };
                break :blk .{ .event = null, .consumed = 1 };
            }
            const cp = std.unicode.utf8Decode(bytes[0..len]) catch break :blk .{ .event = null, .consumed = 1 };
            break :blk .{ .event = .{ .key = .{ .code = .{ .char = cp } } }, .consumed = len };
        },
    };
}

fn decodeCsiNext(bytes: []const u8, final: bool) DecodeResult {
    if (bytes.len < 3) {
        if (!final) return .{ .incomplete = true };
        return .{ .event = .{ .key = .{ .code = .esc } }, .consumed = 1 };
    }
    var end_idx: ?usize = null;
    var i: usize = 2;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] >= 0x40 and bytes[i] <= 0x7e) {
            end_idx = i;
            break;
        }
        if (i - 2 >= 32) return .{ .event = null, .consumed = i + 1 };
    }
    const fin_pos = end_idx orelse {
        if (!final) return .{ .incomplete = true };
        return .{ .event = null, .consumed = bytes.len };
    };
    const consumed = fin_pos + 1;
    const rest = bytes[2..consumed];

    if (rest[0] == '<') {
        const last = rest[rest.len - 1];
        if (last != 'M' and last != 'm') return .{ .event = null, .consumed = consumed };
        if (last == 'm') return .{ .event = null, .consumed = consumed };
        var it = std.mem.splitScalar(u8, rest[1 .. rest.len - 1], ';');
        const btn = std.fmt.parseInt(u16, it.next() orelse return .{ .event = null, .consumed = consumed }, 10) catch return .{ .event = null, .consumed = consumed };
        const col = std.fmt.parseInt(u16, it.next() orelse return .{ .event = null, .consumed = consumed }, 10) catch return .{ .event = null, .consumed = consumed };
        const row = std.fmt.parseInt(u16, it.next() orelse return .{ .event = null, .consumed = consumed }, 10) catch return .{ .event = null, .consumed = consumed };
        const kind: keys.MouseEventKind = switch (btn) {
            0 => .left_down,
            64 => .scroll_up,
            65 => .scroll_down,
            else => return .{ .event = null, .consumed = consumed },
        };
        return .{ .event = .{ .mouse = .{ .kind = kind, .col = col -| 1, .row = row -| 1 } }, .consumed = consumed };
    }

    const fin = rest[rest.len - 1];
    const params = rest[0 .. rest.len - 1];
    var mods: keys.KeyModifiers = .none;
    if (std.mem.indexOfScalar(u8, params, ';')) |semi| {
        const mod_s = params[semi + 1 ..];
        const mod_end = std.mem.indexOfScalar(u8, mod_s, ';') orelse mod_s.len;
        if (std.fmt.parseInt(u16, mod_s[0..mod_end], 10)) |mc| {
            mods = parseCsiModifiers(mc);
        } else |_| {}
    }

    const ev: ?keys.Event = switch (fin) {
        'A' => .{ .key = .{ .code = .up, .modifiers = mods } },
        'B' => .{ .key = .{ .code = .down, .modifiers = mods } },
        'C' => .{ .key = .{ .code = .right, .modifiers = mods } },
        'D' => .{ .key = .{ .code = .left, .modifiers = mods } },
        'H' => .{ .key = .{ .code = .home, .modifiers = mods } },
        'F' => .{ .key = .{ .code = .end, .modifiers = mods } },
        'P' => .{ .key = .{ .code = .{ .f = 1 }, .modifiers = mods } },
        'Q' => .{ .key = .{ .code = .{ .f = 2 }, .modifiers = mods } },
        'R' => .{ .key = .{ .code = .{ .f = 3 }, .modifiers = mods } },
        'S' => .{ .key = .{ .code = .{ .f = 4 }, .modifiers = mods } },
        'Z' => .{ .key = .{ .code = .back_tab, .modifiers = mods } },
        '~' => blk: {
            const semi = std.mem.indexOfScalar(u8, params, ';') orelse params.len;
            const n = std.fmt.parseInt(u16, params[0..semi], 10) catch break :blk null;
            const code: keys.KeyCode = switch (n) {
                1, 7 => .home,
                3 => .delete,
                4, 8 => .end,
                5 => .page_up,
                6 => .page_down,
                11 => .{ .f = 1 },
                12 => .{ .f = 2 },
                13 => .{ .f = 3 },
                14 => .{ .f = 4 },
                15 => .{ .f = 5 },
                17 => .{ .f = 6 },
                18 => .{ .f = 7 },
                19 => .{ .f = 8 },
                20 => .{ .f = 9 },
                21 => .{ .f = 10 },
                23 => .{ .f = 11 },
                24 => .{ .f = 12 },
                else => break :blk null,
            };
            break :blk .{ .key = .{ .code = code, .modifiers = mods } };
        },
        else => null,
    };
    return .{ .event = ev, .consumed = consumed };
}

pub fn decodeInput(bytes: []const u8) ?keys.Event {
    return decodeNext(bytes, true).event;
}

test "decodeInput handles ASCII, UTF-8, Ctrl, CSI arrows, F5, BackTab, and SGR mouse" {
    try std.testing.expectEqual(keys.KeyCode.esc, decodeInput("\x1b").?.key.code);
    try std.testing.expectEqual(keys.KeyCode.up, decodeInput("\x1b[A").?.key.code);
    try std.testing.expectEqual(keys.KeyCode.back_tab, decodeInput("\x1b[Z").?.key.code);
    try std.testing.expectEqual(keys.KeyCode.page_down, decodeInput("\x1b[6~").?.key.code);
    try std.testing.expectEqual(keys.KeyCode{ .f = 5 }, decodeInput("\x1b[15~").?.key.code);
    try std.testing.expectEqual(keys.KeyCode{ .char = '日' }, decodeInput("日").?.key.code);

    const ctrl_c = decodeInput("\x03").?.key;
    try std.testing.expect(ctrl_c.modifiers.ctrl);
    try std.testing.expectEqual(keys.KeyCode{ .char = 'c' }, ctrl_c.code);

    const click = decodeInput("\x1b[<0;10;5M").?.mouse;
    try std.testing.expectEqual(keys.MouseEventKind.left_down, click.kind);
    try std.testing.expectEqual(@as(u16, 9), click.col);
    try std.testing.expectEqual(@as(u16, 4), click.row);

    const wheel = decodeInput("\x1b[<64;1;1M").?.mouse;
    try std.testing.expectEqual(keys.MouseEventKind.scroll_up, wheel.kind);
}

test "Phase 2: decodeNext streams batched events, split UTF-8, modified CSI, F1-F12, Alt+UTF-8" {
    const stream = "ab\x1b[A\x1b[<0;5;3M\x1b[1;5D";
    var pos: usize = 0;

    const r1 = decodeNext(stream[pos..], false);
    try std.testing.expectEqual(keys.KeyCode{ .char = 'a' }, r1.event.?.key.code);
    pos += r1.consumed;

    const r2 = decodeNext(stream[pos..], false);
    try std.testing.expectEqual(keys.KeyCode{ .char = 'b' }, r2.event.?.key.code);
    pos += r2.consumed;

    const r3 = decodeNext(stream[pos..], false);
    try std.testing.expectEqual(keys.KeyCode.up, r3.event.?.key.code);
    pos += r3.consumed;

    const r4 = decodeNext(stream[pos..], false);
    try std.testing.expectEqual(keys.MouseEventKind.left_down, r4.event.?.mouse.kind);
    pos += r4.consumed;

    const r5 = decodeNext(stream[pos..], false);
    try std.testing.expectEqual(keys.KeyCode.left, r5.event.?.key.code);
    try std.testing.expect(r5.event.?.key.modifiers.ctrl);
    pos += r5.consumed;
    try std.testing.expectEqual(stream.len, pos);

    // Split UTF-8 ("ب" = D8 A8)
    const partial_utf8 = decodeNext(&.{0xD8}, false);
    try std.testing.expect(partial_utf8.incomplete);
    const full_utf8 = decodeNext("ب", false);
    try std.testing.expectEqual(keys.KeyCode{ .char = 'ب' }, full_utf8.event.?.key.code);

    // F1 (SS3) & F12 (CSI), Alt+Backspace, Alt+UTF-8, Ctrl+Space, Ctrl+/
    try std.testing.expectEqual(keys.KeyCode{ .f = 1 }, decodeInput("\x1bOP").?.key.code);
    try std.testing.expectEqual(keys.KeyCode{ .f = 12 }, decodeInput("\x1b[24~").?.key.code);
    const alt_bs = decodeInput("\x1b\x7f").?.key;
    try std.testing.expectEqual(keys.KeyCode.backspace, alt_bs.code);
    try std.testing.expect(alt_bs.modifiers.alt);
    // Rapid Esc + 'S' must decode as Esc (1 byte) followed by 'S', never swallowed as Alt+S
    const esc_s1 = decodeNext("\x1bS", false);
    try std.testing.expectEqual(keys.KeyCode.esc, esc_s1.event.?.key.code);
    try std.testing.expectEqual(@as(usize, 1), esc_s1.consumed);
    const esc_s2 = decodeNext("\x1bS"[esc_s1.consumed..], false);
    try std.testing.expectEqual(keys.KeyCode{ .char = 'S' }, esc_s2.event.?.key.code);
    const ctrl_sp = decodeInput("\x00").?.key;
    try std.testing.expectEqual(keys.KeyCode{ .char = ' ' }, ctrl_sp.code);
    try std.testing.expect(ctrl_sp.modifiers.ctrl);
    const ctrl_sl = decodeInput("\x1f").?.key;
    try std.testing.expectEqual(keys.KeyCode{ .char = '/' }, ctrl_sl.code);
    try std.testing.expect(ctrl_sl.modifiers.ctrl);
}
