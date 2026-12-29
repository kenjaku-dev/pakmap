//! TUI Settings Overlay (`S` modal): entries column, responsive category rail,
//! live always-colored theme preview strip, and 2-line detail/editor/filter footer.
//! Mirrors `src/tui/ui/settings_overlay.rs` 1:1.
const std = @import("std");
const settings_engine = @import("../../settings/mod.zig");
const catalog = settings_engine.catalog;
const origin_mod = settings_engine.origin;
const validate_mod = settings_engine.validate;
const buffer = @import("../buffer.zig");
const Rect = buffer.Rect;
const Span = buffer.Span;
const Line = buffer.Line;
const style_mod = @import("../style.zig");
const Style = style_mod.Style;
const ThemeStyles = style_mod.ThemeStyles;
const chrome = @import("chrome.zig");
const layout = @import("layout.zig");
const settings_modal = @import("../settings.zig");
const SettingsModal = settings_modal.SettingsModal;
const app_mod = @import("../app.zig");
const App = app_mod.App;

const KEY_COL: usize = 16;
const VALUE_COL: usize = 12;
const RAIL_COL: u16 = 19;

fn keyStyle(pal: ThemeStyles, danger: catalog.Danger) Style {
    return switch (danger) {
        .danger => pal.border_error,
        .caution => pal.out_of_date,
        .none => pal.text,
    };
}

fn originStyle(pal: ThemeStyles, orig: origin_mod.Origin) Style {
    return switch (orig) {
        .user_file => pal.help,
        .project_file => pal.votes,
        else => pal.text_dim,
    };
}

fn editHint(arena: std.mem.Allocator, meta: *const catalog.SettingMeta) ![]const u8 {
    if (validate_mod.numericClamp(meta.key)) |c| {
        return try std.fmt.allocPrint(arena, "range {d}..={d} — Enter applies, Esc cancels", .{ c.min, c.max });
    }
    return switch (meta.kind) {
        .@"enum" => |vals| blk: {
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(arena, "enum — Enter cycles: ");
            for (vals, 0..) |v, i| {
                if (i > 0) try buf.append(arena, '|');
                try buf.appendSlice(arena, v.name);
            }
            break :blk buf.items;
        },
        .pair_u16 => "two numbers (cols,rows), e.g. 70,24 — Enter applies",
        .style => "style words, e.g. 'black on cyan bold' — Enter applies",
        .opt_text => "blank = unset — Enter applies, Esc cancels",
        .bool => "",
        else => "type a value · Enter applies · Esc cancels",
    };
}

pub fn drawSettingsModal(arena: std.mem.Allocator, buf: *buffer.Buffer, app: *const App, area: Rect) !void {
    const s = if (app.settings) |*m| m else return;
    const pal = app.palette();

    const w: u16 = @min(@min(@as(u16, @intCast((@as(u32, area.width) * 94) / 100)), @as(u16, 100)), area.width);
    const h: u16 = @min(@min(@as(u16, @intCast((@as(u32, area.height) * 90) / 100)), @as(u16, 40)), area.height);
    const popup_area: Rect = .{
        .x = area.x + (area.width -| w) / 2,
        .y = area.y + (area.height -| h) / 2,
        .width = w,
        .height = h,
    };

    if (!app.no_color) buf.dimOutside(popup_area);
    buf.clearRect(popup_area);
    const count = s.dirtyCount();
    const title = if (count > 0)
        try std.fmt.allocPrint(arena, " settings *{d} — / filter · Enter edit · Esc discard ", .{count})
    else
        " settings — / filter · Enter edit · Esc discard ";

    const inner = buf.drawBlock(popup_area, app.border_type, title, pal.popup_title, pal.popup_bg);
    if (inner.width < 30 or inner.height < 6) return;

    const show_apply = inner.width >= 70;
    const show_origin = inner.width >= 60;
    const show_rail = inner.width >= 60;
    const compact_h = inner.height < 20;

    const footer_h: u16 = 2;
    const preview_h: u16 = if (compact_h) 0 else 1;
    const top_h: u16 = inner.height -| (footer_h + preview_h);

    const top_rect: Rect = .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = top_h };
    const preview_rect: Rect = .{ .x = inner.x, .y = inner.y + top_h, .width = inner.width, .height = preview_h };
    const detail_rect: Rect = .{ .x = inner.x, .y = inner.y + top_h + preview_h, .width = inner.width, .height = footer_h };

    const entries_rect: Rect = if (show_rail)
        .{ .x = top_rect.x, .y = top_rect.y, .width = top_rect.width -| RAIL_COL, .height = top_rect.height }
    else
        top_rect;
    const rail_rect: Rect = .{
        .x = top_rect.x + entries_rect.width,
        .y = top_rect.y,
        .width = top_rect.width -| entries_rect.width,
        .height = top_rect.height,
    };

    const key_col: usize = if (inner.width >= 74) 24 else KEY_COL;

    // Entries column
    const ids = try s.visible(arena);
    const items = try arena.alloc([]const Line, ids.items.len);
    for (ids.items, 0..) |ri, idx| {
        const row = &s.rows.items[ri];
        const meta = row.meta;
        const cur = row.currentValue();
        const changed = row.isChanged();
        const k_st = keyStyle(pal, meta.danger);
        const val_text = if (meta.kind == .bool)
            try std.fmt.allocPrint(arena, "[{s}]", .{if (std.mem.eql(u8, cur, "true")) "true" else "false"})
        else
            cur;
        const v_st = if (row.err != null)
            pal.border_error
        else if (changed)
            pal.draftChanged()
        else
            pal.text;

        var spans: std.ArrayList(Span) = .empty;
        try spans.append(arena, .{ .content = try layout.fit(arena, meta.key, key_col), .style = k_st });
        try spans.append(arena, .{ .content = " " });
        try spans.append(arena, .{ .content = try layout.fit(arena, val_text, VALUE_COL), .style = v_st });
        if (show_origin) {
            try spans.append(arena, .{
                .content = try std.fmt.allocPrint(arena, " [{s}]{s}", .{ row.origin.asLabel(), if (changed) "*" else "" }),
                .style = originStyle(pal, row.origin),
            });
        }
        if (show_apply and !std.mem.eql(u8, meta.apply.asStr(), "immediate")) {
            try spans.append(arena, .{
                .content = try std.fmt.allocPrint(arena, " {s}", .{meta.apply.asStr()}),
                .style = pal.text_dim,
            });
        }
        const ls = try arena.alloc(Line, 1);
        ls[0] = .{ .spans = spans.items };
        items[idx] = ls;
    }

    var state: buffer.ListState = .{};
    if (ids.items.len > 0) state.select(@min(s.selection, ids.items.len - 1));
    buf.drawList(entries_rect, items, &state, .default, pal.highlight, chrome.glyph(app, .selected));

    // Category rail
    if (show_rail) {
        const rail_inner = buf.drawBlock(rail_rect, app.border_type, " categories ", pal.popup_title, .default);
        const r_items = try arena.alloc([]const Line, s.groups.items.len);
        for (s.groups.items, 0..) |g, gi| {
            const sp = try arena.alloc(Span, 1);
            sp[0] = .{ .content = g.asLabel() };
            const ls = try arena.alloc(Line, 1);
            ls[0] = .{ .spans = sp };
            r_items[gi] = ls;
        }
        var r_state: buffer.ListState = .{};
        if (s.groups.items.len > 0) r_state.select(@min(s.rail_sel, s.groups.items.len - 1));
        buf.drawList(rail_inner, r_items, &r_state, .default, pal.highlight, "");
    }

    // Live always-colored theme preview strip
    if (!compact_h) {
        const t = ThemeStyles.colored(s.draft.theme);
        var p_spans: std.ArrayList(Span) = .empty;
        try p_spans.append(arena, .{ .content = "preview ", .style = t.text_dim });
        if (std.ascii.eqlIgnoreCase(s.draft.theme.preset, "high-contrast")) {
            try p_spans.append(arena, .{ .content = "[high-contrast] ", .style = t.popup_title });
        }
        try p_spans.appendSlice(arena, &.{
            .{ .content = "core ", .style = t.repo_core },
            .{ .content = "extra ", .style = t.repo_extra },
            .{ .content = "multilib ", .style = t.repo_multilib },
            .{ .content = "aur ", .style = t.repo_aur },
            .{ .content = "install ", .style = t.installed },
            .{ .content = "out-of-date ", .style = t.out_of_date },
            .{ .content = "selected ", .style = t.highlight },
            .{ .content = "dim ", .style = t.text_dim },
            .{ .content = "help ", .style = t.help },
            .{ .content = "popup ", .style = t.popup_title },
        });
        const p_lines = [_]Line{.{ .spans = p_spans.items }};
        try buf.drawParagraph(arena, preview_rect, &p_lines, pal.previewBanner(), .left, false, 0);
    }

    // 2-line detail footer
    try drawDetail(arena, buf, pal, s, detail_rect, chrome.glyph(app, .warn), ids.items);
}

fn drawDetail(
    arena: std.mem.Allocator,
    buf: *buffer.Buffer,
    pal: ThemeStyles,
    s: *const SettingsModal,
    area: Rect,
    warn: []const u8,
    visible_ids: []const usize,
) !void {
    var l1: std.ArrayList(Span) = .empty;
    var l2: std.ArrayList(Span) = .empty;
    var cursor_info: ?struct { prefix: usize, vis: usize, buf_w: usize, disp_w: usize, avail: usize } = null;

    if (s.editor) |*ed| {
        const idx = @min(ed.row, s.rows.items.len -| 1);
        const row = &s.rows.items[idx];
        const prefix = try std.fmt.allocPrint(arena, "{s}> ", .{row.meta.key});
        const pw = buffer.displayWidth(prefix);
        const avail: usize = @as(usize, area.width) -| (pw + 1);
        const text = ed.buf.value();
        const disp = try layout.tail(arena, text, avail);
        try l1.append(arena, .{ .content = prefix, .style = pal.text_dim });
        try l1.append(arena, .{ .content = disp, .style = pal.text });
        cursor_info = .{
            .prefix = pw,
            .vis = ed.buf.visualCursor(),
            .buf_w = buffer.displayWidth(text),
            .disp_w = buffer.displayWidth(disp),
            .avail = avail,
        };
        if (row.err) |e| {
            try l2.append(arena, .{ .content = try std.fmt.allocPrint(arena, "{s} {s}", .{ warn, e }), .style = pal.border_error });
        } else {
            try l2.append(arena, .{ .content = try editHint(arena, row.meta), .style = pal.text_dim });
        }
    } else if (s.filter_focus) {
        const prefix = "filter> ";
        const pw = buffer.displayWidth(prefix);
        const avail: usize = @as(usize, area.width) -| (pw + 1);
        const text = s.filter.value();
        const disp = try layout.tail(arena, text, avail);
        try l1.append(arena, .{ .content = prefix, .style = pal.text_dim });
        try l1.append(arena, .{ .content = disp, .style = pal.text });
        cursor_info = .{
            .prefix = pw,
            .vis = s.filter.visualCursor(),
            .buf_w = buffer.displayWidth(text),
            .disp_w = buffer.displayWidth(disp),
            .avail = avail,
        };
        try l2.append(arena, .{
            .content = try std.fmt.allocPrint(arena, "{d}/{d} keys — Enter leaves the filter, Esc clears it", .{ visible_ids.len, s.rows.items.len }),
            .style = pal.text_dim,
        });
    } else if (s.selection < visible_ids.len) {
        const row = &s.rows.items[visible_ids[s.selection]];
        const meta = row.meta;
        try l1.append(arena, .{ .content = meta.key, .style = keyStyle(pal, meta.danger) });
        try l1.append(arena, .{
            .content = try std.fmt.allocPrint(arena, " [{s}]", .{row.origin.asLabel()}),
            .style = originStyle(pal, row.origin),
        });
        switch (meta.danger) {
            .danger => try l1.append(arena, .{ .content = " danger", .style = pal.border_error }),
            .caution => try l1.append(arena, .{ .content = " caution", .style = pal.out_of_date }),
            .none => {},
        }
        if (!std.mem.eql(u8, meta.apply.asStr(), "immediate")) {
            try l1.append(arena, .{ .content = try std.fmt.allocPrint(arena, " apply:{s}", .{meta.apply.asStr()}), .style = pal.text_dim });
        }
        if (row.isChanged()) {
            try l1.append(arena, .{
                .content = try std.fmt.allocPrint(arena, "  ({s} → {s})", .{ row.stored, row.currentValue() }),
                .style = pal.text_dim,
            });
        }
        if (row.err) |e| {
            try l2.append(arena, .{ .content = try std.fmt.allocPrint(arena, "{s} {s}", .{ warn, e }), .style = pal.border_error });
        } else {
            try l2.append(arena, .{ .content = meta.desc, .style = pal.text_dim });
        }
    } else {
        try l1.append(arena, .{ .content = "no rows match the filter", .style = pal.text_dim });
    }

    const lines = [_]Line{ .{ .spans = l1.items }, .{ .spans = l2.items } };
    try buf.drawParagraph(arena, area, &lines, .default, .left, false, 0);

    if (cursor_info) |ci| {
        const vis = layout.tailCursorOffset(ci.buf_w, ci.disp_w, ci.vis, ci.avail);
        const x = @min(area.x +| @as(u16, @intCast(ci.prefix)) +| @as(u16, @intCast(vis)), area.right() -| 1);
        buf.setCursor(x, area.y);
    }
}
