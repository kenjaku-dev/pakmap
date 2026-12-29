//! TUI Body: search/filter input box, results list with fixed origin chip & density
//! breakpoints (`compact`/`comfortable`/`wide`), optional column header, and desktop
//! split preview pane. Mirrors `src/tui/ui/body.rs` 1:1.
const std = @import("std");
const model = @import("../../model.zig");
const buffer = @import("../buffer.zig");
const Rect = buffer.Rect;
const Span = buffer.Span;
const Line = buffer.Line;
const chrome = @import("chrome.zig");
const layout = @import("layout.zig");
const overlays = @import("overlays.zig");
const app_mod = @import("../app.zig");
const App = app_mod.App;

const CHIP_W: usize = 8;
const NAME_MAX: usize = 40;

pub fn drawSearch(arena: std.mem.Allocator, buf: *buffer.Buffer, app: *const App, area: Rect) !void {
    const pal = app.palette();
    const title: []const u8 = switch (app.mode) {
        .search => " Search ",
        .installed => " Filter installed ",
        .updates => " Filter updates ",
    };
    const border_st = if (app.focus == .search) pal.border_focused else pal.border_unfocused;

    const val = app.input.value();
    const width: usize = @intCast(area.width -| 4);
    const input_w = buffer.displayWidth(val);
    const display = try layout.tail(arena, val, width);
    const disp_w = buffer.displayWidth(display);

    const inner = buf.drawBlock(area, app.border_type, title, border_st, .default);
    const spans = [_]Span{.{ .content = display, .style = pal.text }};
    const lines = [_]Line{.{ .spans = &spans }};
    try buf.drawParagraph(arena, inner, &lines, pal.text, .left, false, 0);

    if (app.focus == .search) {
        const vis = layout.tailCursorOffset(input_w, disp_w, app.input.visualCursor(), width);
        const x = area.x + 1 + @min(@as(u16, @intCast(vis)), area.width -| 3);
        const y = area.y + 1;
        buf.setCursor(x, y);
    }
}

pub fn resultsTitle(arena: std.mem.Allocator, app: *const App, view_len: usize) ![]u8 {
    const mode_tag: []const u8 = switch (app.mode) {
        .search => "",
        .installed => if (app.orphans_only) "orphans " else "installed ",
        .updates => "updates ",
    };
    const loading: []const u8 = if (app.is_loading) chrome.glyph(app, .busy) else "";
    const base = if (app.activeFilter()) |needle|
        try std.fmt.allocPrint(arena, " Results {s}{s} — filter '{s}' {d}/{d} ", .{ mode_tag, loading, needle, view_len, app.packages.items.len })
    else if (app.packages.items.len == 0)
        try std.fmt.allocPrint(arena, " Results {s}{s}  ", .{ mode_tag, loading })
    else
        try std.fmt.allocPrint(
            arena,
            " Results {s}{s} ({d}/{d}) ",
            .{
                mode_tag,
                loading,
                if (app.list_state.selected()) |i| i + 1 else 0,
                app.packages.items.len,
            },
        );

    return switch (app.sort) {
        .arrival => base,
        .name_asc => try std.fmt.allocPrint(arena, "{s}· sort:name ", .{base}),
        .repo_asc => try std.fmt.allocPrint(arena, "{s}· sort:repo ", .{base}),
        .version_desc => try std.fmt.allocPrint(arena, "{s}· sort:version ", .{base}),
        .votes_desc => try std.fmt.allocPrint(arena, "{s}· sort:votes ", .{base}),
    };
}

pub fn originChip(arena: std.mem.Allocator, repo: []const u8) ![]u8 {
    const s = try layout.tail(arena, repo, CHIP_W);
    var w = buffer.displayWidth(s);
    if (w >= CHIP_W) return s;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, s);
    while (w < CHIP_W) : (w += 1) try out.append(arena, ' ');
    return out.items;
}

pub fn nameCap(interior: usize) usize {
    // On narrow terminals (<70 cols) reserve less trailing space so package names stay legible
    // instead of collapsing to 8 characters with half the row blank.
    const ver_reserve: usize = if (interior < 70) 22 else 40;
    const usable = (interior -| (CHIP_W + 1 + 4)) -| ver_reserve;
    return std.math.clamp(usable, 8, NAME_MAX);
}

fn epochDate(arena: std.mem.Allocator, secs: i64) ![]u8 {
    const z = @divFloor(secs, 86_400) + 719_468;
    const era = @divTrunc(if (z >= 0) z else z - 146_096, 146_097);
    const doe = z - era * 146_097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36_524) - @divTrunc(doe, 146_096), 365);
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const day = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const month = mp + @as(i64, if (mp < 10) 3 else -9);
    if (month <= 2) year += 1;
    return try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        @as(u64, @intCast(@max(year, 0))),
        @as(u64, @intCast(@max(month, 0))),
        @as(u64, @intCast(@max(day, 0))),
    });
}

fn wideMeta(arena: std.mem.Allocator, pkg: model.Package) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (pkg.arch) |a| try out.appendSlice(arena, a);
    if (pkg.last_modified) |ts| {
        if (out.items.len > 0) try out.appendSlice(arena, " · ");
        try out.appendSlice(arena, "upd ");
        try out.appendSlice(arena, try epochDate(arena, ts));
    }
    return out.items;
}

pub fn drawResults(arena: std.mem.Allocator, buf: *buffer.Buffer, app: *App, area: Rect) !void {
    const pal = app.palette();
    const density = layout.resolveRowDensity(app.config.tui.row_density, buf.area);
    const view = try app.viewIndices(arena);
    const title = try resultsTitle(arena, app, view.items.len);
    const border_st = if (app.focus == .list) pal.border_focused else pal.border_unfocused;

    if (app.packages.items.len == 0) {
        const text: []const u8 = if (app.is_loading) switch (app.mode) {
            .search => "Searching...",
            .installed => "Listing installed...",
            .updates => "Checking for updates...",
        } else if (std.mem.trim(u8, app.input.value(), " \t\r\n").len == 0) switch (app.mode) {
            .search => "Type a package name above and press Enter — e.g. firefox",
            .installed => "Installed — empty filter shows all (o: orphans)",
            .updates => "Updates — empty shows all (U: upgrade all)",
        } else switch (app.mode) {
            .search => "No results — try fewer words, or F to filter the current list",
            .installed => "No installed match — clear the filter or Tab to Updates",
            .updates => "System up to date",
        };
        const inner = buf.drawBlock(area, app.border_type, title, border_st, .default);
        const spans = [_]Span{.{ .content = text, .style = pal.text_dim }};
        const lines = [_]Line{.{ .spans = &spans }};
        try buf.drawParagraph(arena, inner, &lines, pal.text_dim, .center, true, 0);
        return;
    }

    const split = layout.splitPreview(area, app.config.tui.preview_pane);
    const list_area = split.list;
    const preview_area = split.preview;
    const interior: usize = @intCast(list_area.width -| 2);

    if (preview_area) |pane| {
        if (app.list_state.selected()) |sel_i| {
            if (sel_i < view.items.len) {
                try drawPreview(arena, buf, app.packages.items[view.items[sel_i]], pane, app);
            }
        }
    }

    if (view.items.len == 0) {
        const text = if (app.is_loading)
            "Checking the lens against the arriving generation..."
        else
            try std.fmt.allocPrint(arena, "No filter matches '{s}' — Esc clears, F toggles the lens", .{app.activeFilter() orelse ""});
        const inner = buf.drawBlock(area, app.border_type, title, border_st, .default);
        const spans = [_]Span{.{ .content = text, .style = pal.text_dim }};
        const lines = [_]Line{.{ .spans = &spans }};
        try buf.drawParagraph(arena, inner, &lines, pal.text_dim, .center, true, 0);
        return;
    }

    const items = try arena.alloc([]const Line, view.items.len);
    for (view.items, 0..) |pkg_i, row_idx| {
        const pkg = app.packages.items[pkg_i];
        const repo_st = if (std.mem.eql(u8, pkg.repo, "aur"))
            pal.repo_aur
        else if (std.mem.eql(u8, pkg.repo, "core"))
            pal.repo_core
        else if (std.mem.eql(u8, pkg.repo, "extra"))
            pal.repo_extra
        else if (std.mem.eql(u8, pkg.repo, "multilib"))
            pal.repo_multilib
        else if (std.mem.eql(u8, pkg.repo, "local"))
            pal.repo_local
        else
            pal.repo_other;

        const chip = try originChip(arena, pkg.repo);
        const name_fit = try layout.fit(arena, pkg.name, nameCap(interior));
        const ver_s = try std.fmt.allocPrint(arena, " {s}", .{pkg.version});

        var first_spans: std.ArrayList(Span) = .empty;
        try first_spans.append(arena, .{ .content = chip, .style = repo_st });
        try first_spans.append(arena, .{ .content = " " });
        try first_spans.append(arena, .{ .content = name_fit, .style = pal.text });
        try first_spans.append(arena, .{ .content = ver_s, .style = pal.version });

        if (std.mem.eql(u8, pkg.repo, "aur")) {
            var tags: std.ArrayList(u8) = .empty;
            const votes = pkg.votes orelse 0;
            const pop = pkg.popularity orelse 0.0;
            try tags.appendSlice(arena, try std.fmt.allocPrint(arena, " (+{d} {d:.2})", .{ votes, pop }));
            const b = pkg.badges();
            for (b.items[0..b.len]) |badge| {
                try tags.append(arena, ' ');
                try tags.appendSlice(arena, badge);
            }
            try first_spans.append(arena, .{ .content = tags.items, .style = pal.votes });
        } else if (pkg.orphan) {
            try first_spans.append(arena, .{ .content = " [ORPHAN]", .style = pal.out_of_date });
        }

        if (pkg.installed and app.mode == .search) {
            try first_spans.append(arena, .{ .content = " [installed]", .style = pal.installed });
        }

        if (density == .compact) {
            const ls = try arena.alloc(Line, 1);
            ls[0] = .{ .spans = first_spans.items };
            items[row_idx] = ls;
        } else {
            const meta = if (density == .wide and preview_area == null)
                try wideMeta(arena, pkg)
            else
                "";
            const desc = pkg.description orelse "-";
            const second_text = if (meta.len == 0)
                try std.fmt.allocPrint(arena, "  {s}", .{try layout.fit(arena, desc, interior -| 2)})
            else blk: {
                const mw = @min(@as(usize, 24), interior / 3);
                const dw = interior -| (2 + mw + 3);
                break :blk try std.fmt.allocPrint(
                    arena,
                    "  {s} · {s}",
                    .{ try layout.fit(arena, meta, mw), try layout.fit(arena, desc, dw) },
                );
            };
            const s2 = try arena.alloc(Span, 1);
            s2[0] = .{ .content = second_text, .style = pal.text_dim };
            const ls = try arena.alloc(Line, 2);
            ls[0] = .{ .spans = first_spans.items };
            ls[1] = .{ .spans = s2 };
            items[row_idx] = ls;
        }
    }

    const marker = app.config.tui.highlight_symbol orelse chrome.glyph(app, .selected);
    var state = app.list_state;
    const inner = buf.drawBlock(list_area, app.border_type, title, border_st, .default);

    if (app.config.tui.column_header and density == .wide and inner.height > 0) {
        const hdr_spans = [_]Span{
            .{ .content = try layout.fit(arena, "repo", CHIP_W), .style = pal.text_dim },
            .{ .content = " " },
            .{ .content = try layout.fit(arena, "name", nameCap(interior)), .style = pal.text_dim },
            .{ .content = " " },
            .{ .content = try layout.fit(arena, "version", 12), .style = pal.text_dim },
            .{ .content = " signals" },
        };
        const hdr_lines = [_]Line{.{ .spans = &hdr_spans }};
        try buf.drawParagraph(arena, .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = 1 }, &hdr_lines, .default, .left, false, 0);
        const rows_area: Rect = .{ .x = inner.x, .y = inner.y + 1, .width = inner.width, .height = inner.height -| 1 };
        buf.drawList(rows_area, items, &state, .default, pal.highlight, marker);
        app.list_state.offset = state.offset;
        return;
    }

    buf.drawList(inner, items, &state, .default, pal.highlight, marker);
    app.list_state.offset = state.offset;
}

fn drawPreview(arena: std.mem.Allocator, buf: *buffer.Buffer, pkg: model.Package, area: Rect, app: *const App) !void {
    const pal = app.palette();
    const title = try std.fmt.allocPrint(arena, " {s} / {s} ", .{ pkg.repo, pkg.name });
    const inner = buf.drawBlock(area, app.border_type, title, pal.border_unfocused, .default);
    const lines = try overlays.infoLines(arena, pkg, pal);
    try buf.drawParagraph(arena, inner, lines, pal.text, .left, true, 0);
}
