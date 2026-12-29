//! Pure TUI geometry, responsive breakpoints, and char-boundary-safe truncation vocabulary.
//! Mirrors `src/tui/ui/layout.rs` 1:1.
const std = @import("std");
const config = @import("../../config.zig");
const buffer = @import("../buffer.zig");
const Rect = buffer.Rect;

pub const PREVIEW_MIN_W: u16 = 120;
pub const POPUP_MIN_W: u16 = 20;
pub const POPUP_MIN_H: u16 = 3;
pub const POPUP_MAX_W: u16 = 100;

pub const Floor = struct { w: u16, h: u16 };

pub fn floorRequired(cfg: config.TuiConfig) Floor {
    return .{
        .w = @max(cfg.floor_width, 40),
        .h = @max(cfg.floor_height, 10),
    };
}

pub fn floorOk(area: Rect, floor: Floor) bool {
    return area.width >= floor.w and area.height >= floor.h;
}

pub const Regions = struct {
    tabs: ?Rect,
    search: Rect,
    filter: ?Rect,
    results: Rect,
    status: Rect,
    help: Rect,
};

/// Pure vertical frame split matching ratatui Layout::Vertical with
/// [tabs(1)?, search(search_h), filter(1)?, results(Min(results_min)), status(1), help(1)].
pub fn regions(
    area: Rect,
    show_tabs: bool,
    search_h: u16,
    results_min: u16,
    show_filter: bool,
) Regions {
    const total = area.height;
    var y = area.y;

    var tabs_h: u16 = if (show_tabs) 1 else 0;
    var srch_h: u16 = search_h;
    var filt_h: u16 = if (show_filter) 1 else 0;
    var stat_h: u16 = 1;
    var help_h: u16 = 1;

    // Fit fixed heights within `total`, respecting `results_min` without ever collapsing
    // a bordered 3-row search box (inner height = 1) when the viewport has >= 7 rows.
    var fixed: u32 = @as(u32, tabs_h) + srch_h + filt_h + stat_h + help_h;
    const min_srch: u16 = if (total >= 7 and search_h >= 3) 3 else 1;
    if (fixed + results_min > total and srch_h > min_srch) {
        const excess: u32 = (fixed + results_min) - total;
        const shrink: u16 = @intCast(@min(excess, srch_h - min_srch));
        srch_h -= shrink;
        fixed -= shrink;
    }
    var res_h: u16 = 0;
    if (fixed <= total) {
        res_h = @intCast(total - fixed);
    } else {
        // Shrink bottom-up / proportionally on degenerate tiny areas (< 6 rows)
        var rem: u16 = total;
        tabs_h = @min(tabs_h, rem);
        rem -= tabs_h;
        srch_h = @min(srch_h, rem);
        rem -= srch_h;
        filt_h = @min(filt_h, rem);
        rem -= filt_h;
        stat_h = @min(stat_h, rem);
        rem -= stat_h;
        help_h = @min(help_h, rem);
        rem -= help_h;
        res_h = rem;
        fixed = total;
    }

    const tabs_rect: ?Rect = if (show_tabs) blk: {
        const r: Rect = .{ .x = area.x, .y = y, .width = area.width, .height = tabs_h };
        y += tabs_h;
        break :blk r;
    } else null;

    const search_rect: Rect = .{ .x = area.x, .y = y, .width = area.width, .height = srch_h };
    y += srch_h;

    const filter_rect: ?Rect = if (show_filter) blk: {
        const r: Rect = .{ .x = area.x, .y = y, .width = area.width, .height = filt_h };
        y += filt_h;
        break :blk r;
    } else null;

    const results_rect: Rect = .{ .x = area.x, .y = y, .width = area.width, .height = res_h };
    y += res_h;

    const status_rect: Rect = .{ .x = area.x, .y = y, .width = area.width, .height = stat_h };
    y += stat_h;

    const help_rect: Rect = .{ .x = area.x, .y = y, .width = area.width, .height = help_h };

    return .{
        .tabs = tabs_rect,
        .search = search_rect,
        .filter = filter_rect,
        .results = results_rect,
        .status = status_rect,
        .help = help_rect,
    };
}

pub const PreviewSplit = struct {
    list: Rect,
    preview: ?Rect,
};

pub fn splitPreview(area: Rect, enabled: bool) PreviewSplit {
    if (!enabled or area.width < PREVIEW_MIN_W) {
        return .{ .list = area, .preview = null };
    }
    const raw: u16 = @intCast(@min((@as(u32, area.width) * 62) / 100, std.math.maxInt(u16)));
    const split = std.math.clamp(raw, 1, area.width -| 1);
    return .{
        .list = .{ .x = area.x, .y = area.y, .width = split, .height = area.height },
        .preview = .{ .x = area.x + split, .y = area.y, .width = area.width -| split, .height = area.height },
    };
}

pub fn popupRect(percent_x: u16, percent_y: u16, r: Rect) Rect {
    const pw: u16 = @intCast(@min((@as(u32, r.width) * percent_x) / 100, r.width));
    const ph: u16 = @intCast(@min((@as(u32, r.height) * percent_y) / 100, r.height));
    return .{
        .x = r.x + (r.width -| pw) / 2,
        .y = r.y + (r.height -| ph) / 2,
        .width = pw,
        .height = ph,
    };
}

pub fn popupWidth(percent_x: u16, r: Rect) u16 {
    if (r.width == 0) return 0;
    const pref: u16 = @intCast((@as(u32, r.width) * percent_x) / 100);
    const lo = @min(POPUP_MIN_W, r.width);
    const hi = @min(@min(@max(r.width -| 4, lo), @max(POPUP_MAX_W, lo)), r.width);
    return std.math.clamp(pref, lo, hi);
}

pub fn popupRectFit(percent_x: u16, content_height: u16, r: Rect) Rect {
    const w = popupWidth(percent_x, r);
    if (r.width == 0 or r.height == 0 or w == 0) return .{ .x = r.x, .y = r.y, .width = 0, .height = 0 };
    const lo_h = @min(POPUP_MIN_H, r.height);
    const hi_h = @min(@max(r.height -| 4, lo_h), r.height);
    const h = std.math.clamp(content_height +| 2, lo_h, hi_h);
    return .{
        .x = r.x + (r.width - w) / 2,
        .y = r.y + (r.height - h) / 2,
        .width = w,
        .height = h,
    };
}

pub const RowDensity = enum {
    compact,
    comfortable,
    wide,
};

pub fn resolveRowDensity(setting: []const u8, area: Rect) RowDensity {
    if (std.mem.eql(u8, setting, "compact")) return .compact;
    if (std.mem.eql(u8, setting, "comfortable")) return .comfortable;
    if (std.mem.eql(u8, setting, "wide")) return .wide;
    if (area.width < 70 or area.height < 20) return .compact;
    if (area.width >= 120) return .wide;
    return .comfortable;
}

/// Char-boundary-safe fixed-width fit: truncate to `w` display columns, pad with spaces to `w`.
pub fn fit(allocator: std.mem.Allocator, s: []const u8, w: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var acc: usize = 0;
    if (std.unicode.Utf8View.init(s)) |view| {
        var it = view.iterator();
        while (it.nextCodepointSlice()) |slice| {
            const cp = std.unicode.utf8Decode(slice) catch continue;
            const cw: usize = buffer.codepointWidth(cp);
            if (acc + cw > w) break;
            acc += cw;
            try out.appendSlice(allocator, slice);
        }
    } else |_| {
        const take = @min(s.len, w);
        try out.appendSlice(allocator, s[0..take]);
        acc = take;
    }

    while (acc < w) : (acc += 1) {
        try out.append(allocator, ' ');
    }
    return try out.toOwnedSlice(allocator);
}

/// Tail-truncate one line to `w` display columns (`"..."` + visible tail).
pub fn tail(allocator: std.mem.Allocator, s: []const u8, w: usize) ![]u8 {
    const ellipsis_w: usize = 3;
    const total_w = buffer.displayWidth(s);
    if (total_w <= w) return try allocator.dupe(u8, s);
    if (w == 0) return try allocator.dupe(u8, "");

    const use_ellipsis = w > ellipsis_w;
    const target = if (use_ellipsis) w - ellipsis_w else w;
    var view = std.unicode.Utf8View.init(s) catch return try allocator.dupe(u8, s[s.len -| w..]);

    // Collect codepoint byte starts & widths
    var starts: std.ArrayList(usize) = .empty;
    defer starts.deinit(allocator);
    var widths: std.ArrayList(u8) = .empty;
    defer widths.deinit(allocator);

    var it = view.iterator();
    var byte_pos: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch 0;
        try starts.append(allocator, byte_pos);
        try widths.append(allocator, buffer.codepointWidth(cp));
        byte_pos += slice.len;
    }

    var seen: usize = 0;
    var start_idx: usize = s.len;
    var i: usize = starts.items.len;
    while (i > 0) {
        i -= 1;
        const cw: usize = widths.items[i];
        if (seen + cw > target) break;
        seen += cw;
        start_idx = starts.items[i];
    }

    if (use_ellipsis) {
        return try std.fmt.allocPrint(allocator, "...{s}", .{s[start_idx..]});
    }
    return try allocator.dupe(u8, s[start_idx..]);
}

/// Compute screen-column cursor offset inside a `tail()`-truncated single-line input.
pub fn tailCursorOffset(input_w: usize, disp_w: usize, cursor_vis: usize, max_w: usize) usize {
    if (input_w <= max_w) return @min(cursor_vis, disp_w);
    if (max_w <= 3) {
        const hidden = input_w -| disp_w;
        return @min(cursor_vis -| hidden, disp_w);
    }
    const tail_w = disp_w -| 3;
    const hidden = input_w -| tail_w;
    if (cursor_vis <= hidden) return @min(@as(usize, 3), disp_w);
    return @min(3 + (cursor_vis - hidden), disp_w);
}

fn inBounds(r: Rect, area: Rect) bool {
    return r.x + r.width <= area.width and r.y + r.height <= area.height;
}

fn overlaps(a: Rect, b: Rect) bool {
    return a.x < b.x + b.width and b.x < a.x + a.width and a.y < b.y + b.height and b.y < a.y + a.height;
}

test "layout stress matrix, preview split, content popups, row density, and fit/tail" {
    const gpa = std.testing.allocator;
    const cols = [_]u16{ 0, 10, 40, 60, 80, 120, 200 };
    const rows = [_]u16{ 0, 10, 14, 24, 50 };
    for (cols) |w| {
        for (rows) |h| {
            const area: Rect = .{ .x = 0, .y = 0, .width = w, .height = h };
            for ([_]bool{ true, false }) |show_tabs| {
                for ([_]bool{ true, false }) |show_filter| {
                    const reg = regions(area, show_tabs, 3, 4, show_filter);
                    try std.testing.expect(inBounds(reg.search, area));
                    try std.testing.expect(inBounds(reg.results, area));
                    try std.testing.expect(inBounds(reg.status, area));
                    try std.testing.expect(inBounds(reg.help, area));
                    try std.testing.expect(!overlaps(reg.search, reg.results));
                    try std.testing.expect(!overlaps(reg.results, reg.status));
                    try std.testing.expect(!overlaps(reg.status, reg.help));
                }
            }
            const pf = popupRectFit(70, h, area);
            try std.testing.expect(inBounds(pf, area));
        }
    }

    // Row density breakpoints
    try std.testing.expectEqual(RowDensity.compact, resolveRowDensity("auto", .{ .width = 60, .height = 14 }));
    try std.testing.expectEqual(RowDensity.comfortable, resolveRowDensity("auto", .{ .width = 80, .height = 24 }));
    try std.testing.expectEqual(RowDensity.wide, resolveRowDensity("auto", .{ .width = 120, .height = 30 }));
    try std.testing.expectEqual(RowDensity.compact, resolveRowDensity("compact", .{ .width = 200, .height = 60 }));
    try std.testing.expectEqual(RowDensity.wide, resolveRowDensity("wide", .{ .width = 60, .height = 14 }));

    // Preview split threshold
    const sp_below = splitPreview(.{ .width = 119, .height = 20 }, true);
    try std.testing.expect(sp_below.preview == null);
    const sp_at = splitPreview(.{ .width = 120, .height = 20 }, true);
    try std.testing.expect(sp_at.preview != null);
    try std.testing.expectEqual(@as(u16, 120), sp_at.list.width + sp_at.preview.?.width);

    // fit & tail (including w <= 3 edge cases & cursor math)
    const f1 = try fit(gpa, "abcde", 4);
    defer gpa.free(f1);
    try std.testing.expectEqualStrings("abcd", f1);

    const t1 = try tail(gpa, "abcdef", 5);
    defer gpa.free(t1);
    try std.testing.expectEqualStrings("...ef", t1);

    const t2 = try tail(gpa, "chaotic-aur", 8);
    defer gpa.free(t2);
    try std.testing.expectEqualStrings("...c-aur", t2);

    const t3 = try tail(gpa, "abcdef", 2);
    defer gpa.free(t3);
    try std.testing.expectEqualStrings("ef", t3);

    try std.testing.expectEqual(@as(usize, 5), tailCursorOffset(10, 5, 10, 5));
    try std.testing.expectEqual(@as(usize, 3), tailCursorOffset(10, 5, 2, 5));
}
