//! TUI style registry: single source of truth for Color, Modifier, Style, BorderType,
//! and ThemeStyles (colored catalog palette + high-contrast preset + monochrome NO_COLOR pair).
//! Mirrors `src/tui/style.rs` 1:1 (D1: no other TUI module constructs styles ad hoc).
const std = @import("std");
const config = @import("../config.zig");

pub const Color = union(enum) {
    reset,
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    gray,
    dark_gray,
    white,
    rgb: [3]u8,
    indexed: u8,

    pub fn eql(a: Color, b: Color) bool {
        return switch (a) {
            .rgb => |ra| switch (b) {
                .rgb => |rb| ra[0] == rb[0] and ra[1] == rb[1] and ra[2] == rb[2],
                else => false,
            },
            .indexed => |ia| switch (b) {
                .indexed => |ib| ia == ib,
                else => false,
            },
            else => @backingInt(a) == @backingInt(b),
        };
    }

    /// Format in ratatui `Color` Debug syntax for golden FNV-1a hashing.
    pub fn writeRatatuiDebug(self: Color, w: anytype) !void {
        switch (self) {
            .reset => try w.writeAll("Reset"),
            .black => try w.writeAll("Black"),
            .red => try w.writeAll("Red"),
            .green => try w.writeAll("Green"),
            .yellow => try w.writeAll("Yellow"),
            .blue => try w.writeAll("Blue"),
            .magenta => try w.writeAll("Magenta"),
            .cyan => try w.writeAll("Cyan"),
            .gray => try w.writeAll("Gray"),
            .dark_gray => try w.writeAll("DarkGray"),
            .white => try w.writeAll("White"),
            .rgb => |c| try w.print("Rgb({d}, {d}, {d})", .{ c[0], c[1], c[2] }),
            .indexed => |idx| try w.print("Indexed({d})", .{idx}),
        }
    }
};

pub const Modifier = packed struct(u8) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underlined: bool = false,
    reversed: bool = false,
    crossed_out: bool = false,
    _pad: u2 = 0,

    pub const none: Modifier = .{};

    pub fn merge(a: Modifier, b: Modifier) Modifier {
        return .{
            .bold = a.bold or b.bold,
            .dim = a.dim or b.dim,
            .italic = a.italic or b.italic,
            .underlined = a.underlined or b.underlined,
            .reversed = a.reversed or b.reversed,
            .crossed_out = a.crossed_out or b.crossed_out,
        };
    }

    pub fn eql(a: Modifier, b: Modifier) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }

    /// Format in ratatui `Modifier` Debug syntax (`NONE` or `BOLD | REVERSED`).
    pub fn writeRatatuiDebug(self: Modifier, w: anytype) !void {
        if (@as(u8, @bitCast(self)) == 0) {
            try w.writeAll("NONE");
            return;
        }
        var first = true;
        const flags = .{
            .{ self.bold, "BOLD" },
            .{ self.dim, "DIM" },
            .{ self.italic, "ITALIC" },
            .{ self.underlined, "UNDERLINED" },
            .{ self.reversed, "REVERSED" },
            .{ self.crossed_out, "CROSSED_OUT" },
        };
        inline for (flags) |f| {
            if (f[0]) {
                if (!first) try w.writeAll(" | ");
                try w.writeAll(f[1]);
                first = false;
            }
        }
    }
};

pub const Style = struct {
    fg: ?Color = null,
    bg: ?Color = null,
    underline_color: ?Color = null,
    modifier: Modifier = .none,

    pub const default: Style = .{};

    pub fn withFg(self: Style, c: Color) Style {
        var out = self;
        out.fg = c;
        return out;
    }

    pub fn withBg(self: Style, c: Color) Style {
        var out = self;
        out.bg = c;
        return out;
    }

    pub fn withModifier(self: Style, m: Modifier) Style {
        var out = self;
        out.modifier = out.modifier.merge(m);
        return out;
    }

    pub fn patch(base: Style, other: Style) Style {
        return .{
            .fg = other.fg orelse base.fg,
            .bg = other.bg orelse base.bg,
            .underline_color = other.underline_color orelse base.underline_color,
            .modifier = base.modifier.merge(other.modifier),
        };
    }

    pub fn eql(a: Style, b: Style) bool {
        const fg_eq = if (a.fg) |fa| (if (b.fg) |fb| fa.eql(fb) else false) else b.fg == null;
        const bg_eq = if (a.bg) |ba| (if (b.bg) |bb| ba.eql(bb) else false) else b.bg == null;
        const ul_eq = if (a.underline_color) |ua| (if (b.underline_color) |ub| ua.eql(ub) else false) else b.underline_color == null;
        return fg_eq and bg_eq and ul_eq and a.modifier.eql(b.modifier);
    }
};

pub const BorderType = enum {
    plain,
    rounded,
    double,
    thick,

    pub const Glyphs = struct {
        tl: []const u8,
        tr: []const u8,
        bl: []const u8,
        br: []const u8,
        h: []const u8,
        v: []const u8,
    };

    pub fn glyphs(self: BorderType) Glyphs {
        return switch (self) {
            .plain => .{ .tl = "┌", .tr = "┐", .bl = "└", .br = "┘", .h = "─", .v = "│" },
            .rounded => .{ .tl = "╭", .tr = "╮", .bl = "╰", .br = "╯", .h = "─", .v = "│" },
            .double => .{ .tl = "╔", .tr = "╗", .bl = "╚", .br = "╝", .h = "═", .v = "║" },
            .thick => .{ .tl = "┏", .tr = "┓", .bl = "┗", .br = "┛", .h = "━", .v = "┃" },
        };
    }
};

fn eqAsciiLower(s: []const u8, lit: []const u8) bool {
    return std.ascii.eqlIgnoreCase(s, lit);
}

pub fn parseColor(s: []const u8) Color {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (eqAsciiLower(t, "black")) return .black;
    if (eqAsciiLower(t, "red")) return .red;
    if (eqAsciiLower(t, "green")) return .green;
    if (eqAsciiLower(t, "yellow")) return .yellow;
    if (eqAsciiLower(t, "blue")) return .blue;
    if (eqAsciiLower(t, "magenta") or eqAsciiLower(t, "bright_magenta")) return .magenta;
    if (eqAsciiLower(t, "cyan")) return .cyan;
    if (eqAsciiLower(t, "gray") or eqAsciiLower(t, "grey")) return .gray;
    if (eqAsciiLower(t, "dark_gray") or eqAsciiLower(t, "darkgray") or eqAsciiLower(t, "dark-grey")) return .dark_gray;
    if (eqAsciiLower(t, "white")) return .white;
    if (eqAsciiLower(t, "reset")) return .reset;

    if (t.len > 0 and t[0] == '#') {
        const hex = t[1..];
        if (hex.len == 6) {
            if (std.fmt.parseInt(u32, hex, 16)) |v| {
                return .{ .rgb = .{ @intCast((v >> 16) & 0xff), @intCast((v >> 8) & 0xff), @intCast(v & 0xff) } };
            } else |_| {}
        }
        return .reset;
    }
    if (std.fmt.parseInt(u16, t, 10)) |n| {
        if (n <= 255) return .{ .indexed = @intCast(n) };
    } else |_| {}
    return .reset;
}

fn isNamedColor(t: []const u8) bool {
    return eqAsciiLower(t, "black") or eqAsciiLower(t, "red") or eqAsciiLower(t, "green") or
        eqAsciiLower(t, "yellow") or eqAsciiLower(t, "blue") or eqAsciiLower(t, "magenta") or
        eqAsciiLower(t, "bright_magenta") or eqAsciiLower(t, "cyan") or eqAsciiLower(t, "gray") or
        eqAsciiLower(t, "grey") or eqAsciiLower(t, "dark_gray") or eqAsciiLower(t, "darkgray") or
        eqAsciiLower(t, "dark-grey") or eqAsciiLower(t, "white");
}

pub fn parseStyle(s: []const u8) Style {
    var style: Style = .default;
    var tokens: [32][]const u8 = undefined;
    var count: usize = 0;

    var it = std.mem.tokenizeAny(u8, s, " ,+\t\r\n");
    while (it.next()) |tok| {
        if (count < tokens.len) {
            tokens[count] = tok;
            count += 1;
        }
    }

    var i: usize = 0;
    while (i < count) : (i += 1) {
        const t = tokens[i];
        if (eqAsciiLower(t, "none")) {
            continue;
        } else if (eqAsciiLower(t, "reset")) {
            style = .default;
        } else if (eqAsciiLower(t, "bold")) {
            style = style.withModifier(.{ .bold = true });
        } else if (eqAsciiLower(t, "dim")) {
            style = style.withModifier(.{ .dim = true });
        } else if (eqAsciiLower(t, "italic")) {
            style = style.withModifier(.{ .italic = true });
        } else if (eqAsciiLower(t, "underlined") or eqAsciiLower(t, "underline")) {
            style = style.withModifier(.{ .underlined = true });
        } else if (eqAsciiLower(t, "reversed") or eqAsciiLower(t, "reverse") or eqAsciiLower(t, "invert")) {
            style = style.withModifier(.{ .reversed = true });
        } else if (eqAsciiLower(t, "crossedout") or eqAsciiLower(t, "crossed_out")) {
            style = style.withModifier(.{ .crossed_out = true });
        } else if (eqAsciiLower(t, "on")) {
            if (i + 1 < count) {
                i += 1;
                style = style.withBg(parseColor(tokens[i]));
            }
        } else if ((t.len > 3 and eqAsciiLower(t[0..3], "on:")) or (t.len > 3 and eqAsciiLower(t[0..3], "bg:"))) {
            style = style.withBg(parseColor(t[3..]));
        } else if (t.len > 2 and eqAsciiLower(t[0..2], "on")) {
            const c = std.mem.trimStart(u8, t[2..], "_-:");
            if (c.len > 0) style = style.withBg(parseColor(c));
        } else if (isNamedColor(t)) {
            style = style.withFg(parseColor(t));
        } else if (t.len > 0 and t[0] == '#') {
            style = style.withFg(parseColor(t));
        } else if (std.fmt.parseInt(u16, t, 10)) |n| {
            if (n <= 255) style = style.withFg(parseColor(t));
        } else |_| {}
    }
    return style;
}

pub fn borderTypeFromStr(s: []const u8) BorderType {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (eqAsciiLower(t, "plain") or eqAsciiLower(t, "line")) return .plain;
    if (eqAsciiLower(t, "double")) return .double;
    if (eqAsciiLower(t, "thick")) return .thick;
    return .rounded;
}

pub const ThemeStyles = struct {
    mono: bool,
    border_focused: Style,
    border_unfocused: Style,
    border_error: Style,
    text: Style,
    text_dim: Style,
    repo_core: Style,
    repo_extra: Style,
    repo_multilib: Style,
    repo_aur: Style,
    repo_other: Style,
    repo_local: Style,
    installed: Style,
    out_of_date: Style,
    votes: Style,
    version: Style,
    highlight: Style,
    status_loading: Style,
    status_idle: Style,
    status_success: Style,
    status_warn: Style,
    status_error: Style,
    help: Style,
    popup_title: Style,
    popup_bg: Style,
    tab_selected: Style,
    tab_normal: Style,

    fn role(hc: bool, val: []const u8, def: []const u8, hc_val: []const u8) Style {
        if (hc and std.mem.eql(u8, val, def)) return parseStyle(hc_val);
        return parseStyle(val);
    }

    pub fn colored(t: config.ThemeConfig) ThemeStyles {
        const hc = eqAsciiLower(t.preset, "high-contrast");
        const hl_bg = parseColor(t.highlight_bg);
        const fg_style = parseStyle(t.highlight_fg);
        var hl = Style.default.withBg(hl_bg);
        if (fg_style.fg) |c| hl = hl.withFg(c);
        hl = hl.withModifier(fg_style.modifier);

        return .{
            .mono = false,
            .border_focused = parseStyle(t.border_focused),
            .border_unfocused = role(hc, t.border_unfocused, "gray", "white"),
            .border_error = parseStyle(t.border_error),
            .text = role(hc, t.text, "white", "white bold"),
            .text_dim = role(hc, t.text_dim, "gray", "white"),
            .repo_core = parseStyle(t.repo_core),
            .repo_extra = parseStyle(t.repo_extra),
            .repo_multilib = parseStyle(t.repo_multilib),
            .repo_aur = parseStyle(t.repo_aur),
            .repo_other = parseStyle(t.repo_other),
            .repo_local = parseStyle(t.repo_local),
            .installed = parseStyle(t.installed),
            .out_of_date = parseStyle(t.out_of_date),
            .votes = parseStyle(t.votes),
            .version = parseStyle(t.version),
            .highlight = hl,
            .status_loading = parseStyle(t.status_loading),
            .status_idle = role(hc, t.status_idle, "gray", "white"),
            .status_success = role(hc, t.status_success, "green", "green bold"),
            .status_warn = role(hc, t.status_warn, "yellow", "yellow bold"),
            .status_error = role(hc, t.status_error, "red", "red bold"),
            .help = role(hc, t.help, "gray", "white"),
            .popup_title = parseStyle(t.popup_title),
            .popup_bg = parseStyle(t.popup_bg),
            .tab_selected = parseStyle(t.tab_selected),
            .tab_normal = role(hc, t.tab_normal, "gray", "white"),
        };
    }

    pub fn monochrome() ThemeStyles {
        const bold = Style.default.withModifier(.{ .bold = true });
        const rev = Style.default.withModifier(.{ .reversed = true });
        const tab_sel = Style.default.withModifier(.{ .reversed = true, .bold = true });
        return .{
            .mono = true,
            .border_focused = .default,
            .border_unfocused = .default,
            .border_error = bold,
            .text = .default,
            .text_dim = .default,
            .repo_core = bold,
            .repo_extra = bold,
            .repo_multilib = bold,
            .repo_aur = bold,
            .repo_other = bold,
            .repo_local = bold,
            .installed = bold,
            .out_of_date = bold,
            .votes = .default,
            .version = .default,
            .highlight = rev,
            .status_loading = .default,
            .status_idle = .default,
            .status_success = bold,
            .status_warn = bold,
            .status_error = bold,
            .help = .default,
            .popup_title = .default,
            .popup_bg = .default,
            .tab_selected = tab_sel,
            .tab_normal = .default,
        };
    }

    pub fn emphasized(_: ThemeStyles, base: Style) Style {
        return base.withModifier(.{ .bold = true });
    }

    pub fn previewBanner(self: ThemeStyles) Style {
        return if (self.mono) self.emphasized(self.text) else self.text;
    }

    pub fn draftChanged(_: ThemeStyles) Style {
        return Style.default.withModifier(.{ .reversed = true });
    }

    pub fn dangerBorder(self: ThemeStyles) Style {
        return if (self.mono) .default else self.out_of_date;
    }

    pub fn messageBorder(self: ThemeStyles, ok: bool) Style {
        if (self.mono) return .default;
        return if (ok) self.installed else self.out_of_date;
    }
};

fn referenceRgb(c: Color) [3]u8 {
    return switch (c) {
        .black => .{ 0, 0, 0 },
        .red => .{ 205, 0, 0 },
        .green => .{ 0, 205, 0 },
        .yellow => .{ 205, 205, 0 },
        .blue => .{ 0, 0, 238 },
        .magenta => .{ 205, 0, 205 },
        .cyan => .{ 0, 205, 205 },
        .gray => .{ 229, 229, 229 },
        .dark_gray => .{ 85, 85, 85 },
        .white => .{ 255, 255, 255 },
        .rgb => |v| v,
        .indexed => |idx| blk: {
            if (idx < 16) {
                const ansi16 = [16][3]u8{
                    .{ 0, 0, 0 },       .{ 205, 0, 0 },   .{ 0, 205, 0 },   .{ 205, 205, 0 },
                    .{ 0, 0, 238 },     .{ 205, 0, 205 }, .{ 0, 205, 205 }, .{ 229, 229, 229 },
                    .{ 127, 127, 127 }, .{ 255, 0, 0 },   .{ 0, 255, 0 },   .{ 255, 255, 0 },
                    .{ 92, 92, 255 },   .{ 255, 0, 255 }, .{ 0, 255, 255 }, .{ 255, 255, 255 },
                };
                break :blk ansi16[idx];
            } else if (idx < 232) {
                const cube = idx - 16;
                const steps = [6]u8{ 0, 95, 135, 175, 215, 255 };
                break :blk .{ steps[cube / 36], steps[(cube / 6) % 6], steps[cube % 6] };
            } else {
                const g: u8 = @intCast(8 + (@as(u16, idx - 232) * 10));
                break :blk .{ g, g, g };
            }
        },
        .reset => .{ 0, 0, 0 },
    };
}

fn srgbLin(v: u8) f64 {
    const f = @as(f64, @floatFromInt(v)) / 255.0;
    return if (f <= 0.03928) f / 12.92 else std.math.pow(f64, (f + 0.055) / 1.055, 2.4);
}

fn contrastRatio(fg: Color, bg: Color) f64 {
    const f = referenceRgb(fg);
    const b = referenceRgb(bg);
    const la = 0.2126 * srgbLin(f[0]) + 0.7152 * srgbLin(f[1]) + 0.0722 * srgbLin(f[2]);
    const lb = 0.2126 * srgbLin(b[0]) + 0.7152 * srgbLin(b[1]) + 0.0722 * srgbLin(b[2]);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

test "parseColor, parseStyle, high-contrast preset, mono fidelity, and WCAG contrast audit" {
    const gpa = std.testing.allocator;

    try std.testing.expect(parseColor("#ff8800").eql(.{ .rgb = .{ 255, 136, 0 } }));
    try std.testing.expect(parseColor("208").eql(.{ .indexed = 208 }));
    try std.testing.expect(parseColor("#xyz").eql(.reset));
    try std.testing.expect(parseColor("256").eql(.reset));

    const st = parseStyle("#ff8800 on #101010 bold");
    try std.testing.expect(st.fg.?.eql(.{ .rgb = .{ 255, 136, 0 } }));
    try std.testing.expect(st.bg.?.eql(.{ .rgb = .{ 16, 16, 16 } }));
    try std.testing.expect(st.modifier.bold);

    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    // WCAG contrast audit against xterm reference black
    try std.testing.expect(contrastRatio(parseStyle(cfg.theme.text).fg.?, .black) >= 4.5);
    try std.testing.expect(contrastRatio(parseStyle(cfg.theme.text_dim).fg.?, .black) >= 4.5);
    try std.testing.expect(contrastRatio(parseStyle(cfg.theme.help).fg.?, .black) >= 3.0);
    try std.testing.expect(contrastRatio(parseStyle(cfg.theme.highlight_fg).fg.?, parseColor(cfg.theme.highlight_bg)) >= 4.5);
    const tab_s = parseStyle(cfg.theme.tab_selected);
    try std.testing.expect(contrastRatio(tab_s.fg.?, tab_s.bg.?) >= 4.5);
    try std.testing.expect(contrastRatio(.dark_gray, .black) < 3.0);

    // Monochrome fidelity
    const m = ThemeStyles.monochrome();
    try std.testing.expect(m.mono);
    try std.testing.expect(m.highlight.modifier.reversed);
    try std.testing.expect(m.tab_selected.modifier.reversed and m.tab_selected.modifier.bold);
    try std.testing.expect(m.text.eql(.default));

    // High-contrast preset overrides defaults only
    gpa.free(cfg.theme.preset);
    cfg.theme.preset = try gpa.dupe(u8, "high-contrast");
    const hc = ThemeStyles.colored(cfg.theme);
    try std.testing.expect(hc.text.modifier.bold and hc.text.fg.?.eql(.white));
    try std.testing.expect(hc.status_success.modifier.bold and hc.status_success.fg.?.eql(.green));
}
