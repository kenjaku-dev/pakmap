//! Headless virtual cell grid, Unicode display width, widgets (Block, Paragraph,
//! List, Tabs, Clear), and exact ratatui-compatible FNV-1a golden dump.
//! Zero external dependencies; renders both to headless golden tests and to `term.zig`.
const std = @import("std");
const style_mod = @import("style.zig");
const Color = style_mod.Color;
const Modifier = style_mod.Modifier;
const Style = style_mod.Style;
const BorderType = style_mod.BorderType;

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,

    pub fn right(self: Rect) u16 {
        return self.x +| self.width;
    }

    pub fn bottom(self: Rect) u16 {
        return self.y +| self.height;
    }

    pub fn inner1(self: Rect) Rect {
        if (self.width < 2 or self.height < 2) return .{ .x = self.x, .y = self.y, .width = 0, .height = 0 };
        return .{
            .x = self.x + 1,
            .y = self.y + 1,
            .width = self.width - 2,
            .height = self.height - 2,
        };
    }

    pub fn intersection(a: Rect, b: Rect) Rect {
        const x1 = @max(a.x, b.x);
        const y1 = @max(a.y, b.y);
        const x2 = @min(a.right(), b.right());
        const y2 = @min(a.bottom(), b.bottom());
        if (x2 <= x1 or y2 <= y1) return .{ .x = x1, .y = y1, .width = 0, .height = 0 };
        return .{ .x = x1, .y = y1, .width = x2 - x1, .height = y2 - y1 };
    }
};

pub const Alignment = enum {
    left,
    center,
    right,
};

pub const Span = struct {
    content: []const u8,
    style: Style = .default,
};

pub const Line = struct {
    spans: []const Span,
    style: Style = .default,
};

pub const ListState = struct {
    offset: usize = 0,
    selected_idx: ?usize = null,

    pub fn selected(self: ListState) ?usize {
        return self.selected_idx;
    }

    pub fn select(self: *ListState, idx: ?usize) void {
        self.selected_idx = idx;
        if (idx == null) self.offset = 0;
    }
};

/// Single terminal cell (stores UTF-8 symbol up to 16 bytes inline — zero per-cell heap allocs).
pub const Cell = struct {
    sym_buf: [16]u8 = .{ ' ', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
    sym_len: u8 = 1,
    fg: Color = .reset,
    bg: Color = .reset,
    underline_color: Color = .reset,
    modifier: Modifier = .none,
    skip: bool = false,

    pub fn symbol(self: *const Cell) []const u8 {
        return self.sym_buf[0..self.sym_len];
    }

    pub fn setSymbol(self: *Cell, s: []const u8) void {
        const n = @min(s.len, self.sym_buf.len);
        if (n == 0) {
            self.sym_buf[0] = ' ';
            self.sym_len = 1;
            return;
        }
        @memcpy(self.sym_buf[0..n], s[0..n]);
        self.sym_len = @intCast(n);
    }

    pub fn applyStyle(self: *Cell, s: Style) void {
        if (s.fg) |c| self.fg = c;
        if (s.bg) |c| self.bg = c;
        if (s.underline_color) |c| self.underline_color = c;
        self.modifier = self.modifier.merge(s.modifier);
    }

    pub fn reset(self: *Cell) void {
        self.* = .{};
    }

    pub fn eql(a: *const Cell, b: *const Cell) bool {
        return a.sym_len == b.sym_len and
            std.mem.eql(u8, a.symbol(), b.symbol()) and
            a.fg.eql(b.fg) and
            a.bg.eql(b.bg) and
            a.underline_color.eql(b.underline_color) and
            a.modifier.eql(b.modifier) and
            a.skip == b.skip;
    }
};

/// Unicode terminal cell width matching Rust `unicode-width` 0.2 for Latin, CJK,
/// box-drawing, arrows, braille, combining marks, and emoji used by pakmap.
pub fn codepointWidth(cp: u21) u8 {
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if (cp < 0x7f) return 1;
    // Combining marks / zero-width joiners / variation selectors + Arabic tashkeel/diacritics
    if ((cp >= 0x0300 and cp <= 0x036f) or
        (cp >= 0x0610 and cp <= 0x061a) or
        (cp >= 0x064b and cp <= 0x065f) or
        cp == 0x0670 or
        (cp >= 0x06d6 and cp <= 0x06dc) or
        (cp >= 0x06df and cp <= 0x06e4) or
        (cp >= 0x06e7 and cp <= 0x06e8) or
        (cp >= 0x06ea and cp <= 0x06ed) or
        (cp >= 0x1ab0 and cp <= 0x1aff) or
        (cp >= 0x1dc0 and cp <= 0x1dff) or
        (cp >= 0x200b and cp <= 0x200f) or
        (cp >= 0x20d0 and cp <= 0x20ff) or
        (cp >= 0xfe00 and cp <= 0xfe0f) or
        (cp >= 0xfe20 and cp <= 0xfe2f))
    {
        return 0;
    }
    // Specific pakmap emoji & wide Unicode blocks
    if (cp == 0x231a or cp == 0x231b or cp == 0x23f3) return 2; // ⌚⌛⏳
    // East Asian Wide / Fullwidth + SMP Emoji
    if ((cp >= 0x1100 and cp <= 0x115f) or
        (cp >= 0x2e80 and cp <= 0x303e) or
        (cp >= 0x3040 and cp <= 0xa4cf) or
        (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe10 and cp <= 0xfe19) or
        (cp >= 0xfe30 and cp <= 0xfe6f) or
        (cp >= 0xff01 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x20000 and cp <= 0x3fffd))
    {
        return 2;
    }
    // Emoji presentation blocks (🔍 U+1F50D, 🎯 U+1F3AF are width 2; 🗑 U+1F5D1 is width 1 in unicode-width!)
    if ((cp >= 0x1f300 and cp <= 0x1f53d) or
        (cp >= 0x1f54b and cp <= 0x1f54e) or
        (cp >= 0x1f550 and cp <= 0x1f567) or
        (cp >= 0x1f5fb and cp <= 0x1f64f) or
        (cp >= 0x1f680 and cp <= 0x1f6c5) or
        (cp >= 0x1f900 and cp <= 0x1f9ff) or
        (cp >= 0x1fa70 and cp <= 0x1faff))
    {
        return 2;
    }
    return 1;
}

pub fn displayWidth(s: []const u8) usize {
    const view = std.unicode.Utf8View.init(s) catch return s.len;
    var it = view.iterator();
    var w: usize = 0;
    while (it.nextCodepoint()) |cp| w += codepointWidth(cp);
    return w;
}

pub const Buffer = struct {
    area: Rect,
    cells: []Cell,
    cursor: ?struct { x: u16, y: u16 } = null,

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) !Buffer {
        const n = @as(usize, width) * @as(usize, height);
        const cells = try allocator.alloc(Cell, n);
        @memset(cells, Cell{});
        return .{
            .area = .{ .x = 0, .y = 0, .width = width, .height = height },
            .cells = cells,
        };
    }

    pub fn deinit(self: *Buffer, allocator: std.mem.Allocator) void {
        allocator.free(self.cells);
        self.* = undefined;
    }

    pub fn resize(self: *Buffer, allocator: std.mem.Allocator, width: u16, height: u16) !void {
        if (self.area.width == width and self.area.height == height) {
            self.reset();
            return;
        }
        allocator.free(self.cells);
        const n = @as(usize, width) * @as(usize, height);
        self.cells = try allocator.alloc(Cell, n);
        self.area = .{ .x = 0, .y = 0, .width = width, .height = height };
        self.reset();
    }

    pub fn reset(self: *Buffer) void {
        @memset(self.cells, Cell{});
        self.cursor = null;
    }

    pub fn cellPtr(self: *Buffer, x: u16, y: u16) ?*Cell {
        if (x < self.area.x or y < self.area.y or x >= self.area.right() or y >= self.area.bottom()) return null;
        const idx = @as(usize, y - self.area.y) * @as(usize, self.area.width) + @as(usize, x - self.area.x);
        return &self.cells[idx];
    }

    pub fn cellConst(self: *const Buffer, x: u16, y: u16) *const Cell {
        const idx = @as(usize, y - self.area.y) * @as(usize, self.area.width) + @as(usize, x - self.area.x);
        return &self.cells[idx];
    }

    pub fn setCursor(self: *Buffer, x: u16, y: u16) void {
        self.cursor = .{ .x = x, .y = y };
    }

    /// Ratatui `Clear` widget: resets every cell in `r` to default blank.
    pub fn clearRect(self: *Buffer, r: Rect) void {
        const clip = self.area.intersection(r);
        var y = clip.y;
        while (y < clip.bottom()) : (y += 1) {
            var x = clip.x;
            while (x < clip.right()) : (x += 1) {
                if (self.cellPtr(x, y)) |c| c.reset();
            }
        }
    }

    /// Dim background cells outside `keep` so centered modals and popups stand out clearly.
    pub fn dimOutside(self: *Buffer, keep: Rect) void {
        var y: u16 = 0;
        while (y < self.area.height) : (y += 1) {
            var x: u16 = 0;
            while (x < self.area.width) : (x += 1) {
                const inside = x >= keep.x and x < keep.right() and y >= keep.y and y < keep.bottom();
                if (!inside) {
                    if (self.cellPtr(x, y)) |c| {
                        c.modifier.dim = true;
                        c.modifier.bold = false;
                        c.modifier.reversed = false;
                    }
                }
            }
        }
    }

    pub fn setStyleRect(self: *Buffer, r: Rect, style: Style) void {
        const clip = self.area.intersection(r);
        var y = clip.y;
        while (y < clip.bottom()) : (y += 1) {
            var x = clip.x;
            while (x < clip.right()) : (x += 1) {
                if (self.cellPtr(x, y)) |c| c.applyStyle(style);
            }
        }
    }

    /// Write UTF-8 text horizontally at `(x, y)` up to `max_w` display columns.
    /// Returns the new x cursor position.
    pub fn setStringN(self: *Buffer, x_start: u16, y: u16, text: []const u8, max_w: u16, style: Style) u16 {
        if (y < self.area.y or y >= self.area.bottom() or max_w == 0) return x_start;
        const limit_x = @min(x_start +| max_w, self.area.right());
        var x = x_start;

        const view = std.unicode.Utf8View.init(text) catch return x;
        var it = view.iterator();
        while (it.nextCodepointSlice()) |slice| {
            const cp = std.unicode.utf8Decode(slice) catch continue;
            const cw: u16 = codepointWidth(cp);
            if (cw == 0) continue;
            if (x +| cw > limit_x) break;
            if (self.cellPtr(x, y)) |c| {
                c.setSymbol(slice);
                c.applyStyle(style);
                c.skip = false;
            }
            if (cw == 2) {
                if (self.cellPtr(x + 1, y)) |c2| {
                    c2.setSymbol(" ");
                    c2.applyStyle(style);
                    c2.skip = true;
                }
            }
            x += cw;
        }
        return x;
    }

    pub fn setSpans(self: *Buffer, x_start: u16, y: u16, spans: []const Span, max_w: u16, base_style: Style) u16 {
        var x = x_start;
        const end_x = x_start +| max_w;
        for (spans) |sp| {
            if (x >= end_x) break;
            const st = base_style.patch(sp.style);
            x = self.setStringN(x, y, sp.content, end_x - x, st);
        }
        return x;
    }

    /// Draw a single-depth framed block (Borders::ALL) with title and styles.
    /// Returns the inner rect.
    pub fn drawBlock(
        self: *Buffer,
        area: Rect,
        border_type: BorderType,
        title: []const u8,
        border_style: Style,
        bg_style: Style,
    ) Rect {
        const clip = self.area.intersection(area);
        if (clip.width == 0 or clip.height == 0) return .{ .x = clip.x, .y = clip.y, .width = 0, .height = 0 };

        self.setStyleRect(clip, bg_style);
        const g = border_type.glyphs();
        const combined_border = bg_style.patch(border_style);

        const x0 = clip.x;
        const y0 = clip.y;
        const x1 = clip.right() - 1;
        const y1 = clip.bottom() - 1;

        // Top & bottom edges
        var x = x0;
        while (x <= x1) : (x += 1) {
            if (self.cellPtr(x, y0)) |c| {
                c.setSymbol(g.h);
                c.applyStyle(combined_border);
            }
            if (y1 > y0) {
                if (self.cellPtr(x, y1)) |c| {
                    c.setSymbol(g.h);
                    c.applyStyle(combined_border);
                }
            }
        }
        // Left & right edges
        var y = y0;
        while (y <= y1) : (y += 1) {
            if (self.cellPtr(x0, y)) |c| {
                c.setSymbol(g.v);
                c.applyStyle(combined_border);
            }
            if (x1 > x0) {
                if (self.cellPtr(x1, y)) |c| {
                    c.setSymbol(g.v);
                    c.applyStyle(combined_border);
                }
            }
        }
        // Corners
        if (self.cellPtr(x0, y0)) |c| c.setSymbol(g.tl);
        if (x1 > x0) if (self.cellPtr(x1, y0)) |c| c.setSymbol(g.tr);
        if (y1 > y0) if (self.cellPtr(x0, y1)) |c| c.setSymbol(g.bl);
        if (x1 > x0 and y1 > y0) if (self.cellPtr(x1, y1)) |c| c.setSymbol(g.br);

        // Title on top edge starting at x0 + 1
        if (title.len > 0 and clip.width > 2) {
            _ = self.setStringN(x0 + 1, y0, title, clip.width - 2, combined_border);
        }

        return clip.inner1();
    }

    /// Ratatui `Tabs` widget: `" " + title + " "` separated by `divider`.
    pub fn drawTabs(
        self: *Buffer,
        area: Rect,
        titles: []const []const u8,
        selected_idx: usize,
        normal_style: Style,
        highlight_style: Style,
        divider: []const u8,
    ) void {
        const clip = self.area.intersection(area);
        if (clip.width == 0 or clip.height == 0) return;
        self.setStyleRect(clip, normal_style);

        var x = clip.x;
        const max_x = clip.right();
        for (titles, 0..) |t, i| {
            if (x >= max_x) break;
            if (i > 0) {
                x = self.setStringN(x, clip.y, divider, max_x - x, normal_style);
                if (x >= max_x) break;
            }
            // padding_left = " "
            x = self.setStringN(x, clip.y, " ", max_x - x, normal_style);
            if (x >= max_x) break;
            const st = if (i == selected_idx) normal_style.patch(highlight_style) else normal_style;
            x = self.setStringN(x, clip.y, t, max_x - x, st);
            if (x >= max_x) break;
            // padding_right = " "
            x = self.setStringN(x, clip.y, " ", max_x - x, normal_style);
        }
    }

    /// Render lines into `area` with optional word wrap (`trim: true`), alignment, and scroll.
    pub fn drawParagraph(
        self: *Buffer,
        allocator: std.mem.Allocator,
        area: Rect,
        lines: []const Line,
        base_style: Style,
        alignment: Alignment,
        wrap: bool,
        scroll_y: u16,
    ) !void {
        const clip = self.area.intersection(area);
        if (clip.width == 0 or clip.height == 0) return;
        self.setStyleRect(clip, base_style);

        if (!wrap) {
            var y: u16 = 0;
            while (y < clip.height) : (y += 1) {
                const li = @as(usize, scroll_y) + @as(usize, y);
                if (li >= lines.len) break;
                const line = lines[li];
                var total_w: usize = 0;
                for (line.spans) |sp| total_w += displayWidth(sp.content);
                const x_off = alignOffset(clip.width, total_w, alignment);
                _ = self.setSpans(clip.x + x_off, clip.y + y, line.spans, clip.width - x_off, base_style.patch(line.style));
            }
            return;
        }

        var wrapped = try wrapLines(allocator, lines, clip.width);
        defer freeWrappedLines(allocator, &wrapped);

        var y: u16 = 0;
        while (y < clip.height) : (y += 1) {
            const li = @as(usize, scroll_y) + @as(usize, y);
            if (li >= wrapped.items.len) break;
            const wl = wrapped.items[li];
            const x_off = alignOffset(clip.width, wl.width, alignment);
            _ = self.setSpans(clip.x + x_off, clip.y + y, wl.spans.items, clip.width - x_off, base_style);
        }
    }

    /// Render a ratatui-compatible `List` widget (multi-line items, highlight symbol + style).
    pub fn drawList(
        self: *Buffer,
        area: Rect,
        items: []const []const Line,
        state: *ListState,
        base_style: Style,
        highlight_style: Style,
        highlight_symbol: []const u8,
    ) void {
        const clip = self.area.intersection(area);
        if (clip.width == 0 or clip.height == 0) return;
        self.setStyleRect(clip, base_style);
        if (items.len == 0) return;

        // Clamp offset so selected item is visible (mirrors ratatui List::get_items_bounds)
        if (state.selected_idx) |sel_raw| {
            const sel = @min(sel_raw, items.len - 1);
            if (sel < state.offset) {
                state.offset = sel;
            } else {
                // Ensure selected item fits within clip.height
                while (state.offset < sel) {
                    var used: usize = 0;
                    for (state.offset..sel + 1) |k| used += @max(items[k].len, 1);
                    if (used <= clip.height) break;
                    state.offset += 1;
                }
            }
        }

        const has_sel = state.selected_idx != null;
        const sym_w: u16 = if (has_sel) @intCast(displayWidth(highlight_symbol)) else 0;

        var y = clip.y;
        var idx = state.offset;
        while (idx < items.len and y < clip.bottom()) : (idx += 1) {
            const item_lines = items[idx];
            const item_h: u16 = @intCast(@max(item_lines.len, 1));
            if (y + item_h > clip.bottom()) break;

            const is_selected = (state.selected_idx != null and state.selected_idx.? == idx);
            const row_base = if (is_selected) base_style.patch(highlight_style) else base_style;

            for (item_lines, 0..) |line, li| {
                const row_rect: Rect = .{ .x = clip.x, .y = y, .width = clip.width, .height = 1 };
                self.setStyleRect(row_rect, row_base);
                var x = clip.x;
                if (has_sel and sym_w > 0) {
                    if (is_selected and li == 0) {
                        x = self.setStringN(x, y, highlight_symbol, clip.width, row_base);
                    } else {
                        // Pad with spaces equal to symbol width
                        var p: u16 = 0;
                        while (p < sym_w and x < clip.right()) : (p += 1) {
                            x = self.setStringN(x, y, " ", clip.right() - x, row_base);
                        }
                    }
                }
                if (x < clip.right()) {
                    const line_base = if (is_selected) row_base else base_style.patch(line.style);
                    // In ratatui, highlight_style patches ON TOP of span styles!
                    for (line.spans) |sp| {
                        if (x >= clip.right()) break;
                        const st = if (is_selected)
                            base_style.patch(line.style).patch(sp.style).patch(highlight_style)
                        else
                            line_base.patch(sp.style);
                        x = self.setStringN(x, y, sp.content, clip.right() - x, st);
                    }
                }
                y += 1;
            }
        }
    }
};

fn alignOffset(area_w: u16, content_w: usize, alignment: Alignment) u16 {
    if (content_w >= area_w) return 0;
    const cw: u16 = @intCast(content_w);
    return switch (alignment) {
        .left => 0,
        // Exact ratatui formula: `area_width / 2 - line_width / 2`
        .center => (area_w / 2) -| (cw / 2),
        .right => area_w - cw,
    };
}

const WrappedLine = struct {
    spans: std.ArrayList(Span) = .empty,
    width: usize = 0,
};

fn freeWrappedLines(allocator: std.mem.Allocator, list: *std.ArrayList(WrappedLine)) void {
    for (list.items) |*wl| wl.spans.deinit(allocator);
    list.deinit(allocator);
}

/// Ratatui-compatible `WordWrapper` (`Wrap { trim: true }`) used both by `drawParagraph`
/// and `wrappedLineCount` so content-sized popups measure identical line counts.
pub fn wrappedLineCount(allocator: std.mem.Allocator, lines: []const Line, width: u16) !u16 {
    if (width == 0) return 0;
    var wrapped = try wrapLines(allocator, lines, width);
    defer freeWrappedLines(allocator, &wrapped);
    return @intCast(@min(wrapped.items.len, std.math.maxInt(u16)));
}

const StyledSeg = struct {
    text: []const u8,
    style: Style,
    is_ws: bool,
    width: usize,
};

fn wrapLines(allocator: std.mem.Allocator, lines: []const Line, max_w_u16: u16) !std.ArrayList(WrappedLine) {
    const max_w: usize = max_w_u16;
    var out: std.ArrayList(WrappedLine) = .empty;
    errdefer freeWrappedLines(allocator, &out);
    if (max_w == 0) return out;

    for (lines) |line| {
        // Tokenize line spans into whitespace vs non-whitespace runs
        var segs: std.ArrayList(StyledSeg) = .empty;
        defer segs.deinit(allocator);

        for (line.spans) |sp| {
            const st = line.style.patch(sp.style);
            var i: usize = 0;
            while (i < sp.content.len) {
                const start = i;
                const is_ws = (sp.content[i] == ' ' or sp.content[i] == '\t');
                while (i < sp.content.len and ((sp.content[i] == ' ' or sp.content[i] == '\t') == is_ws)) : (i += 1) {}
                const slice = sp.content[start..i];
                try segs.append(allocator, .{
                    .text = slice,
                    .style = st,
                    .is_ws = is_ws,
                    .width = displayWidth(slice),
                });
            }
        }

        if (segs.items.len == 0) {
            try out.append(allocator, .{});
            continue;
        }

        // Group consecutive non-ws segments into atomic words (across span boundaries),
        // then wrap with trim=true semantics.
        var cur: WrappedLine = .{};
        errdefer cur.spans.deinit(allocator);
        var pending_ws: std.ArrayList(StyledSeg) = .empty;
        defer pending_ws.deinit(allocator);
        var pending_ws_w: usize = 0;
        var emitted_any = false;

        var idx: usize = 0;
        while (idx < segs.items.len) {
            if (segs.items[idx].is_ws) {
                if (cur.width > 0) {
                    try pending_ws.append(allocator, segs.items[idx]);
                    pending_ws_w += segs.items[idx].width;
                }
                idx += 1;
                continue;
            }

            // Collect whole word (consecutive non-ws segments)
            const w_start = idx;
            var word_w: usize = 0;
            while (idx < segs.items.len and !segs.items[idx].is_ws) : (idx += 1) {
                word_w += segs.items[idx].width;
            }
            const word_segs = segs.items[w_start..idx];

            if (cur.width > 0 and cur.width + pending_ws_w + word_w > max_w) {
                try out.append(allocator, cur);
                cur = .{};
                pending_ws.clearRetainingCapacity();
                pending_ws_w = 0;
                emitted_any = true;
            }

            if (cur.width > 0 and pending_ws.items.len > 0) {
                for (pending_ws.items) |ws| {
                    try cur.spans.append(allocator, .{ .content = ws.text, .style = ws.style });
                }
                cur.width += pending_ws_w;
                pending_ws.clearRetainingCapacity();
                pending_ws_w = 0;
            }

            // If a single word exceeds max_w, break by codepoint
            if (word_w > max_w) {
                for (word_segs) |seg| {
                    const view = std.unicode.Utf8View.init(seg.text) catch continue;
                    var it = view.iterator();
                    var run_start: usize = 0;
                    var run_end: usize = 0;
                    var run_w: usize = 0;
                    while (it.nextCodepointSlice()) |sl| {
                        const cp = std.unicode.utf8Decode(sl) catch continue;
                        const cw: usize = codepointWidth(cp);
                        if (cur.width + run_w + cw > max_w and (cur.width + run_w) > 0) {
                            if (run_end > run_start) {
                                try cur.spans.append(allocator, .{ .content = seg.text[run_start..run_end], .style = seg.style });
                                cur.width += run_w;
                            }
                            try out.append(allocator, cur);
                            cur = .{};
                            emitted_any = true;
                            run_start = run_end;
                            run_w = 0;
                        }
                        run_end += sl.len;
                        run_w += cw;
                    }
                    if (run_end > run_start) {
                        try cur.spans.append(allocator, .{ .content = seg.text[run_start..run_end], .style = seg.style });
                        cur.width += run_w;
                    }
                }
            } else {
                for (word_segs) |seg| {
                    try cur.spans.append(allocator, .{ .content = seg.text, .style = seg.style });
                }
                cur.width += word_w;
            }
        }

        if (cur.width > 0 or !emitted_any) {
            try out.append(allocator, cur);
        } else {
            cur.spans.deinit(allocator);
        }
    }

    return out;
}

// ---- Exact ratatui golden dump (text + FNV-1a cell hash) -------------------

pub const GoldenDump = struct {
    text: []u8,
    hash: u64,

    pub fn deinit(self: *GoldenDump, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        self.* = undefined;
    }
};

fn fnv1aUpdate(hash: u64, data: []const u8) u64 {
    var h = hash;
    for (data) |b| {
        h ^= @as(u64, b);
        h = h *% 0x100_0000_01b3;
    }
    return h;
}

/// Dump `region` of `buf` into trimmed text lines + FNV-1a hash over every cell's
/// symbol + fg/bg/underline_color/modifier (matching `tests/tui_golden.rs`).
pub fn dumpGoldenRegion(allocator: std.mem.Allocator, buf: *const Buffer, region: Rect) !GoldenDump {
    var hash: u64 = 0xcbf2_9ce4_8422_2325;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);

    var enc: std.Io.Writer.Allocating = .init(allocator);
    defer enc.deinit();

    var y = region.y;
    while (y < region.bottom()) : (y += 1) {
        const line_start = text.items.len;
        var x = region.x;
        while (x < region.right()) : (x += 1) {
            const c = buf.cellConst(x, y);
            const sym = c.symbol();

            enc.clearRetainingCapacity();
            try enc.writer.writeByte('"');
            for (sym) |ch| {
                switch (ch) {
                    '"' => try enc.writer.writeAll("\\\""),
                    '\\' => try enc.writer.writeAll("\\\\"),
                    else => try enc.writer.writeByte(ch),
                }
            }
            try enc.writer.writeAll("\"|");
            try c.fg.writeRatatuiDebug(&enc.writer);
            try enc.writer.writeByte('|');
            try c.bg.writeRatatuiDebug(&enc.writer);
            try enc.writer.writeByte('|');
            try c.underline_color.writeRatatuiDebug(&enc.writer);
            try enc.writer.writeByte('|');
            try c.modifier.writeRatatuiDebug(&enc.writer);

            hash = fnv1aUpdate(hash, enc.written());
            try text.appendSlice(allocator, sym);
        }
        // Trim trailing ASCII spaces on each line (matching `line.trim_end()`)
        while (text.items.len > line_start and text.items[text.items.len - 1] == ' ') {
            _ = text.pop();
        }
        try text.append(allocator, '\n');
    }

    return .{ .text = try text.toOwnedSlice(allocator), .hash = hash };
}

pub fn dumpGolden(allocator: std.mem.Allocator, buf: *const Buffer) !GoldenDump {
    return dumpGoldenRegion(allocator, buf, buf.area);
}

test "Buffer block, tabs, paragraph wrap, list highlight, and golden dump" {
    const gpa = std.testing.allocator;
    var buf = try Buffer.init(gpa, 30, 6);
    defer buf.deinit(gpa);

    const inner = buf.drawBlock(buf.area, .rounded, " test ", .default, .default);
    try std.testing.expectEqual(@as(u16, 28), inner.width);
    try std.testing.expectEqual(@as(u16, 4), inner.height);

    const spans = [_]Span{.{ .content = "hello world" }};
    const lines = [_]Line{.{ .spans = &spans }};
    try buf.drawParagraph(gpa, inner, &lines, .default, .center, true, 0);

    var g = try dumpGolden(gpa, &buf);
    defer g.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, g.text, "╭ test ──") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.text, "hello world") != null);
    try std.testing.expect(g.hash != 0);
}
