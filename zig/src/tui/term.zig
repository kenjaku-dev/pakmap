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

fn signalHandler(_: linux.SIG) callconv(.c) void {
    g_signal_quit.store(true, .release);
}

pub fn installSignalHandlers() void {
    g_signal_quit.store(false, .release);
    const act: linux.Sigaction = .{
        .handler = .{ .handler = signalHandler },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.TERM, &act, null);
    _ = linux.sigaction(.INT, &act, null);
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
        drainInput();
    }

    pub fn resumeFromShell(self: *Terminal) !void {
        self.enterRawAndAltScreen() catch |e| {
            self.leaveRawAndAltScreen();
            return e;
        };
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

        // Synchronized update + hide cursor during paint
        try w.writeAll("\x1b[?25l");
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
                if (!self.force_full and bc.eql(fc)) continue;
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
                try w.writeAll(bc.symbol());
                const cw: u16 = @intCast(@max(buffer.displayWidth(bc.symbol()), 1));
                last_x = x +| cw;
                last_y = y;
            }
        }

        try w.writeAll("\x1b[0m");
        if (self.back.cursor) |cur| {
            try w.print("\x1b[{d};{d}H\x1b[?25h", .{ cur.y + 1, cur.x + 1 });
        }

        writeAllFd(linux.STDOUT_FILENO, self.out_buf.written());

        // Copy back -> front
        @memcpy(self.front.cells, self.back.cells);
        self.front.cursor = self.back.cursor;
        self.force_full = false;
    }

    /// Wait up to `timeout_ms` for an input event (or return null on timeout).
    pub fn pollEvent(self: *Terminal, timeout_ms: i32) ?keys.Event {
        _ = self;
        var pfd = [1]linux.pollfd{.{
            .fd = linux.STDIN_FILENO,
            .events = linux.POLL.IN,
            .revents = 0,
        }};
        const rc = linux.poll(&pfd, 1, timeout_ms);
        if (linux.errno(rc) != .SUCCESS or rc <= 0) return null;
        if ((pfd[0].revents & linux.POLL.IN) == 0) return null;

        var buf: [64]u8 = undefined;
        const n_rc = linux.read(linux.STDIN_FILENO, &buf, buf.len);
        if (linux.errno(n_rc) != .SUCCESS or n_rc == 0) return null;
        return decodeInput(buf[0..n_rc]);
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

/// Pure ANSI/UTF-8/CSI/SGR-mouse byte decoder (unit-testable without a TTY).
pub fn decodeInput(bytes: []const u8) ?keys.Event {
    if (bytes.len == 0) return null;
    const b0 = bytes[0];

    if (b0 == 0x1b) {
        if (bytes.len == 1) return .{ .key = .{ .code = .esc } };
        if (bytes[1] == '[') return decodeCsi(bytes[2..]);
        if (bytes[1] == 'O' and bytes.len >= 3) {
            return switch (bytes[2]) {
                'A' => .{ .key = .{ .code = .up } },
                'B' => .{ .key = .{ .code = .down } },
                'C' => .{ .key = .{ .code = .right } },
                'D' => .{ .key = .{ .code = .left } },
                'H' => .{ .key = .{ .code = .home } },
                'F' => .{ .key = .{ .code = .end } },
                else => null,
            };
        }
        // Alt+<char>
        if (bytes[1] >= 0x20 and bytes[1] < 0x7f) {
            return .{ .key = .{ .code = .{ .char = bytes[1] }, .modifiers = .{ .alt = true } } };
        }
        return .{ .key = .{ .code = .esc } };
    }

    return switch (b0) {
        '\r', '\n' => .{ .key = .{ .code = .enter } },
        '\t' => .{ .key = .{ .code = .tab } },
        0x7f, 0x08 => .{ .key = .{ .code = .backspace } },
        0x01...0x07, 0x0b, 0x0c, 0x0e...0x1a => .{ .key = .{
            .code = .{ .char = @as(u21, 'a' + (b0 - 1)) },
            .modifiers = .{ .ctrl = true },
        } },
        else => blk: {
            const len = std.unicode.utf8ByteSequenceLength(b0) catch break :blk null;
            if (len > bytes.len) break :blk null;
            const cp = std.unicode.utf8Decode(bytes[0..len]) catch break :blk null;
            break :blk .{ .key = .{ .code = .{ .char = cp } } };
        },
    };
}

fn decodeCsi(rest: []const u8) ?keys.Event {
    if (rest.len == 0) return .{ .key = .{ .code = .esc } };

    // SGR mouse: `<btn;col;rowM` or `<btn;col;rowm`
    if (rest[0] == '<') {
        const last = rest[rest.len - 1];
        if (last != 'M' and last != 'm') return null;
        if (last == 'm') return null; // ignore release
        var it = std.mem.splitScalar(u8, rest[1 .. rest.len - 1], ';');
        const btn = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
        const col = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
        const row = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
        const kind: keys.MouseEventKind = switch (btn) {
            0 => .left_down,
            64 => .scroll_up,
            65 => .scroll_down,
            else => return null,
        };
        return .{ .mouse = .{ .kind = kind, .col = col -| 1, .row = row -| 1 } };
    }

    const fin = rest[rest.len - 1];
    return switch (fin) {
        'A' => .{ .key = .{ .code = .up } },
        'B' => .{ .key = .{ .code = .down } },
        'C' => .{ .key = .{ .code = .right } },
        'D' => .{ .key = .{ .code = .left } },
        'H' => .{ .key = .{ .code = .home } },
        'F' => .{ .key = .{ .code = .end } },
        'Z' => .{ .key = .{ .code = .back_tab } },
        '~' => blk: {
            const num_s = rest[0 .. rest.len - 1];
            const semi = std.mem.indexOfScalar(u8, num_s, ';') orelse num_s.len;
            const n = std.fmt.parseInt(u16, num_s[0..semi], 10) catch break :blk null;
            break :blk switch (n) {
                1, 7 => .{ .key = .{ .code = .home } },
                3 => .{ .key = .{ .code = .delete } },
                4, 8 => .{ .key = .{ .code = .end } },
                5 => .{ .key = .{ .code = .page_up } },
                6 => .{ .key = .{ .code = .page_down } },
                15 => .{ .key = .{ .code = .{ .f = 5 } } },
                else => null,
            };
        },
        else => null,
    };
}

test "decodeInput handles ASCII, UTF-8, Ctrl, CSI arrows, F5, BackTab, and SGR mouse" {
    try std.testing.expectEqual(keys.KeyCode.esc, decodeInput("\x1b").?.key.code);
    try std.testing.expectEqual(keys.KeyCode.up, decodeInput("\x1b[A").?.key.code);
    try std.testing.expectEqual(keys.KeyCode.back_tab, decodeInput("\x1b[Z").?.key.code);
    try std.testing.expectEqual(keys.KeyCode.page_down, decodeInput("\x1b[6~").?.key.code);
    try std.testing.expectEqual(keys.KeyCode{ .f = 5 }, decodeInput("\x1b[15~").?.key.code);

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
