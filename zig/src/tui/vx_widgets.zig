//! Exclusive UI drawing primitives built directly on `vaxis.Window`, `vaxis.gwidth`,
//! `vaxis.widgets.Scrollbar`, and native OSC 8 hyperlinks.
const std = @import("std");
const vaxis = @import("vaxis");
const theme_mod = @import("theme.zig");
const Theme = theme_mod.Theme;

pub const Window = vaxis.Window;
pub const Style = vaxis.Style;
pub const Color = vaxis.Color;
pub const Segment = vaxis.Segment;
pub const Hyperlink = vaxis.Cell.Hyperlink;

pub const BorderKind = enum {
    rounded,
    plain,
    double,
    thick,

    pub fn parse(s: []const u8) BorderKind {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(t, "plain") or std.ascii.eqlIgnoreCase(t, "line")) return .plain;
        if (std.ascii.eqlIgnoreCase(t, "double")) return .double;
        if (std.ascii.eqlIgnoreCase(t, "thick")) return .thick;
        return .rounded;
    }

    pub fn toVaxisGlyphs(self: BorderKind) Window.BorderOptions.Glyphs {
        return switch (self) {
            .rounded => .single_rounded,
            .plain => .single_square,
            .double => .{ .custom = .{ "╔", "═", "╗", "║", "╝", "╚" } },
            .thick => .{ .custom = .{ "┏", "━", "┓", "┃", "┛", "┗" } },
        };
    }
};

pub fn gwidth(s: []const u8) usize {
    return vaxis.gwidth.gwidth(s, .unicode);
}

pub fn fillBg(win: Window, bg: Color) void {
    win.fill(.{ .char = .{ .grapheme = " ", .width = 1 }, .style = .{ .bg = bg } });
}

pub fn fillRow(win: Window, y: u16, style: Style) void {
    if (y >= win.height) return;
    var x: u16 = 0;
    while (x < win.width) : (x += 1) {
        win.writeCell(x, y, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
    }
}

/// Dim background cells outside `(keep_x, keep_y, keep_w, keep_h)` for modal focus separation.
pub fn dimBackdrop(win: Window, keep_x: u16, keep_y: u16, keep_w: u16, keep_h: u16) void {
    var y: u16 = 0;
    while (y < win.height) : (y += 1) {
        var x: u16 = 0;
        while (x < win.width) : (x += 1) {
            const inside = x >= keep_x and x < keep_x +| keep_w and y >= keep_y and y < keep_y +| keep_h;
            if (!inside) {
                if (win.readCell(x, y)) |cell| {
                    var c = cell;
                    c.style.dim = true;
                    c.style.bold = false;
                    c.style.reverse = false;
                    win.writeCell(x, y, c);
                }
            }
        }
    }
}

/// Draw a bordered panel with layered background, crisp left title, and optional right badge.
/// Returns the inner content `Window`.
pub fn drawPanel(
    win: Window,
    title: []const u8,
    right_badge: ?[]const u8,
    border_fg: Color,
    title_style: Style,
    bg: Color,
    border_kind: BorderKind,
) Window {
    fillBg(win, bg);
    const inner = win.child(.{
        .x_off = 0,
        .y_off = 0,
        .width = win.width,
        .height = win.height,
        .border = .{
            .where = .all,
            .glyphs = border_kind.toVaxisGlyphs(),
            .style = .{ .fg = border_fg, .bg = bg },
        },
    });
    if (win.width > 4 and win.height >= 2) {
        if (title.len > 0) {
            var st = title_style;
            if (st.bg == .default) st.bg = bg;
            _ = win.printSegment(.{ .text = title, .style = st }, .{
                .col_offset = 2,
                .row_offset = 0,
                .wrap = .none,
            });
        }
        if (right_badge) |rb| {
            const rw: u16 = @intCast(@min(gwidth(rb), win.width -| 4));
            const title_end: u16 = 2 +| @as(u16, @intCast(@min(gwidth(title), win.width))) +| 2;
            if (rw > 0 and win.width > rw + 2 and win.width - 2 - rw >= title_end) {
                _ = win.printSegment(.{ .text = rb, .style = .{ .fg = border_fg, .bg = bg } }, .{
                    .col_offset = win.width - 2 - rw,
                    .row_offset = 0,
                    .wrap = .none,
                });
            }
        }
    }
    return inner;
}

/// Draw a padded pill badge (` text `) and return the next column `x`.
pub fn drawPill(win: Window, x: u16, y: u16, text: []const u8, style: Style) u16 {
    if (x >= win.width or y >= win.height) return x;
    const segs = [_]Segment{
        .{ .text = " ", .style = style },
        .{ .text = text, .style = style },
        .{ .text = " ", .style = style },
    };
    const res = win.print(&segs, .{ .col_offset = x, .row_offset = y, .wrap = .none });
    return res.col;
}

/// Draw a `[key] label` keycap pair and return the next column `x`.
pub fn drawKeycap(win: Window, x: u16, y: u16, key_txt: []const u8, label: []const u8, th: Theme, bg: Color) u16 {
    if (x >= win.width or y >= win.height) return x;
    const ks = th.keycapStyle();
    const ls: Style = .{ .fg = th.text_muted, .bg = bg };
    const segs = [_]Segment{
        .{ .text = " ", .style = ks },
        .{ .text = key_txt, .style = ks },
        .{ .text = " ", .style = ks },
        .{ .text = " ", .style = .{ .bg = bg } },
        .{ .text = label, .style = ls },
        .{ .text = "  ", .style = .{ .bg = bg } },
    };
    const res = win.print(&segs, .{ .col_offset = x, .row_offset = y, .wrap = .none });
    return res.col;
}

/// Render a sleek vertical scrollbar along the rightmost column of `win`.
pub fn drawScrollbar(win: Window, top: usize, total: usize, view_size: usize, th: Theme, bg: Color) void {
    if (win.width < 2 or win.height < 2 or total <= view_size or view_size == 0) return;
    const sb_win = win.child(.{
        .x_off = win.width - 1,
        .y_off = 0,
        .width = 1,
        .height = win.height,
    });
    // Subtle track
    var y: u16 = 0;
    while (y < sb_win.height) : (y += 1) {
        sb_win.writeCell(0, y, .{
            .char = .{ .grapheme = "│", .width = 1 },
            .style = .{ .fg = th.border_idle, .bg = bg, .dim = true },
        });
    }
    const sb: vaxis.widgets.Scrollbar = .{
        .character = .{ .grapheme = "┃", .width = 1 },
        .style = .{ .fg = th.accent, .bg = bg, .bold = true },
        .top = @min(top, total -| view_size),
        .total = total,
        .view_size = view_size,
    };
    sb.draw(sb_win);
}

/// Smart human-readable repository pill label (never ugly `...ra-v3`).
pub fn repoBadgeLabel(repo: []const u8) []const u8 {
    if (std.mem.eql(u8, repo, "core")) return "CORE";
    if (std.mem.eql(u8, repo, "extra")) return "EXTRA";
    if (std.mem.eql(u8, repo, "multilib")) return "MULTI";
    if (std.mem.eql(u8, repo, "aur")) return "AUR";
    if (std.mem.eql(u8, repo, "flatpak")) return "FLTPK";
    if (std.mem.eql(u8, repo, "local")) return "LOCAL";
    if (std.mem.eql(u8, repo, "chaotic-aur")) return "CHAOT";
    if (std.mem.startsWith(u8, repo, "cachyos-extra")) return "CACHY-E";
    if (std.mem.startsWith(u8, repo, "cachyos-core")) return "CACHY-C";
    if (std.mem.startsWith(u8, repo, "cachyos")) return "CACHY";
    return repo;
}

/// Grapheme-safe fixed-width fit: truncate with `…` if wider than `w`, else pad with spaces.
pub fn fitText(allocator: std.mem.Allocator, s: []const u8, w: usize) ![]u8 {
    if (w == 0) return try allocator.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const total_w = gwidth(s);
    if (total_w <= w) {
        try out.appendSlice(allocator, s);
        var pad = w - total_w;
        while (pad > 0) : (pad -= 1) try out.append(allocator, ' ');
        return try out.toOwnedSlice(allocator);
    }

    const ellipsis = w >= 2;
    const limit = if (ellipsis) w - 1 else w;
    var acc: usize = 0;
    var it = vaxis.unicode.graphemeIterator(s);
    while (it.next()) |g| {
        const bytes = g.bytes(s);
        const gw = gwidth(bytes);
        if (acc + gw > limit) break;
        try out.appendSlice(allocator, bytes);
        acc += gw;
    }
    if (ellipsis) {
        try out.appendSlice(allocator, "…");
        acc += 1;
    }
    while (acc < w) : (acc += 1) try out.append(allocator, ' ');
    return try out.toOwnedSlice(allocator);
}

/// Grapheme-safe left-truncation (`…` + visible tail) for single-line text inputs.
pub fn tailText(allocator: std.mem.Allocator, s: []const u8, w: usize) ![]u8 {
    if (w == 0) return try allocator.dupe(u8, "");
    const total_w = gwidth(s);
    if (total_w <= w) return try allocator.dupe(u8, s);

    const use_ellipsis = w >= 2;
    const target = if (use_ellipsis) w - 1 else w;

    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(allocator);
    var widths: std.ArrayList(u16) = .empty;
    defer widths.deinit(allocator);

    var it = vaxis.unicode.graphemeIterator(s);
    while (it.next()) |g| {
        try starts.append(allocator, g.start);
        try widths.append(allocator, @intCast(gwidth(g.bytes(s))));
    }

    var seen: usize = 0;
    var start_idx: usize = s.len;
    var i: usize = starts.items.len;
    while (i > 0) {
        i -= 1;
        const gw: usize = widths.items[i];
        if (seen + gw > target) break;
        seen += gw;
        start_idx = starts.items[i];
    }

    if (use_ellipsis) {
        return try std.fmt.allocPrint(allocator, "…{s}", .{s[start_idx..]});
    }
    return try allocator.dupe(u8, s[start_idx..]);
}

/// Compute screen cursor column inside a `tailText`-truncated single-line input.
pub fn tailCursorCol(input_w: usize, disp_w: usize, cursor_vis: usize, max_w: usize) u16 {
    if (max_w == 0) return 0;
    if (input_w <= max_w) return @intCast(@min(cursor_vis, disp_w));
    if (max_w < 2) return @intCast(@min(cursor_vis -| (input_w -| disp_w), disp_w));
    const tail_w = disp_w -| 1;
    const hidden = input_w -| tail_w;
    if (cursor_vis <= hidden) return @intCast(@min(@as(usize, 1), disp_w));
    return @intCast(@min(1 + (cursor_vis - hidden), disp_w));
}

pub const RichLine = struct {
    segments: []const Segment,
};

/// Count total wrapped lines for `lines` inside width `w`.
pub fn countWrappedLines(win: Window, lines: []const RichLine, width: u16) u16 {
    if (width == 0) return 0;
    const measure_win = win.child(.{ .x_off = 0, .y_off = 0, .width = width, .height = 1 });
    var total: u16 = 0;
    for (lines) |ln| {
        if (ln.segments.len == 0) {
            total +|= 1;
            continue;
        }
        const r = measure_win.print(ln.segments, .{ .wrap = .word, .commit = false });
        total +|= r.row + 1;
    }
    return total;
}

/// Print scrollable word-wrapped rich lines (preserving OSC 8 hyperlinks and styles).
pub fn drawWrappedLines(win: Window, lines: []const RichLine, scroll_y: u16, bg: Color) u16 {
    if (win.width == 0 or win.height == 0) return 0;
    fillBg(win, bg);
    var logical_row: u16 = 0;
    for (lines) |ln| {
        if (ln.segments.len == 0) {
            logical_row +|= 1;
            continue;
        }
        const m = win.print(ln.segments, .{ .wrap = .word, .commit = false });
        const line_rows: u16 = m.row + 1;
        if (logical_row + line_rows > scroll_y and logical_row < scroll_y + win.height) {
            const screen_row = logical_row -| scroll_y;
            if (logical_row >= scroll_y) {
                _ = win.print(ln.segments, .{
                    .row_offset = screen_row,
                    .wrap = .word,
                    .commit = true,
                });
            }
        }
        logical_row +|= line_rows;
    }
    return logical_row;
}

test "Phase 2: vx_widgets fitText, tailText, repoBadgeLabel, and drawPanel" {
    const gpa = std.testing.allocator;
    const f1 = try fitText(gpa, "firefox-esr-bin", 10);
    defer gpa.free(f1);
    try std.testing.expectEqual(@as(usize, 10), gwidth(f1));
    try std.testing.expect(std.mem.endsWith(u8, f1, "…"));

    const t1 = try tailText(gpa, "abcdefghij", 6);
    defer gpa.free(t1);
    try std.testing.expectEqualStrings("…fghij", t1);
    try std.testing.expectEqual(@as(u16, 6), tailCursorCol(10, 6, 10, 6));
    try std.testing.expectEqual(@as(u16, 1), tailCursorCol(10, 6, 2, 6));

    try std.testing.expectEqualStrings("CACHY-E", repoBadgeLabel("cachyos-extra-v3"));
    try std.testing.expectEqualStrings("AUR", repoBadgeLabel("aur"));
    try std.testing.expectEqualStrings("FLTPK", repoBadgeLabel("flatpak"));
}
