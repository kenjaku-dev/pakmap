//! Flagship libvaxis main screen renderer for pakmap TUI:
//! - Layered surface header bar with clean tab pills & live theme/version tags
//! - Focused command search bar with real cursor & placeholder
//! - Optional inline lens filter strip
//! - Adaptive split workspace: streaming Results list (with tinted repo pills,
//!   left accent selection bar, & Scrollbar) + Rich Inspector pane (with OSC 8 URLs)
//! - Staged progress strip + width-aware keycap footer + auto-fading Toast
const std = @import("std");
const vaxis = @import("vaxis");
const model = @import("../model.zig");
const version_mod = @import("../version.zig");
const keys = @import("keys.zig");
const theme_mod = @import("theme.zig");
const Theme = theme_mod.Theme;
const w = @import("vx_widgets.zig");
const vx_overlays = @import("vx_overlays.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;

pub const PREVIEW_MIN_W: u16 = 110;

pub const LayoutRect = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,

    pub fn right(self: LayoutRect) u16 {
        return self.x +| self.width;
    }

    pub fn bottom(self: LayoutRect) u16 {
        return self.y +| self.height;
    }
};

pub const FrameRegions = struct {
    tabs: ?LayoutRect,
    search: LayoutRect,
    filter: ?LayoutRect,
    results: LayoutRect,
    list: LayoutRect,
    inspector: ?LayoutRect,
    status: LayoutRect,
    footer: LayoutRect,
};

pub const RowDensity = enum { compact, comfortable, wide };

pub fn resolveRowDensity(setting: []const u8, width: u16, height: u16) RowDensity {
    if (std.mem.eql(u8, setting, "compact")) return .compact;
    if (std.mem.eql(u8, setting, "comfortable")) return .comfortable;
    if (std.mem.eql(u8, setting, "wide")) return .wide;
    if (width < 70 or height < 20) return .compact;
    if (width >= 120) return .wide;
    return .comfortable;
}

pub fn computeRegions(
    width: u16,
    height: u16,
    show_tabs: bool,
    search_h_cfg: u16,
    results_min: u16,
    show_filter: bool,
    preview_enabled: bool,
) FrameRegions {
    var y: u16 = 0;
    var tabs_h: u16 = if (show_tabs) 1 else 0;
    var srch_h: u16 = @max(search_h_cfg, 3);
    var filt_h: u16 = if (show_filter) 1 else 0;
    var stat_h: u16 = 1;
    var foot_h: u16 = 1;

    var fixed: u32 = @as(u32, tabs_h) + srch_h + filt_h + stat_h + foot_h;
    const min_srch: u16 = if (height >= 7) 3 else 1;
    if (fixed + results_min > height and srch_h > min_srch) {
        const excess: u32 = (fixed + results_min) - height;
        const shrink: u16 = @intCast(@min(excess, srch_h - min_srch));
        srch_h -= shrink;
        fixed -= shrink;
    }

    var res_h: u16 = 0;
    if (fixed <= height) {
        res_h = @intCast(height - fixed);
    } else {
        var rem: u16 = height;
        tabs_h = @min(tabs_h, rem);
        rem -= tabs_h;
        srch_h = @min(srch_h, rem);
        rem -= srch_h;
        filt_h = @min(filt_h, rem);
        rem -= filt_h;
        stat_h = @min(stat_h, rem);
        rem -= stat_h;
        foot_h = @min(foot_h, rem);
        rem -= foot_h;
        res_h = rem;
    }

    const tabs_r: ?LayoutRect = if (show_tabs and tabs_h > 0) blk: {
        const r: LayoutRect = .{ .x = 0, .y = y, .width = width, .height = tabs_h };
        y += tabs_h;
        break :blk r;
    } else null;

    const search_r: LayoutRect = .{ .x = 0, .y = y, .width = width, .height = srch_h };
    y += srch_h;

    const filter_r: ?LayoutRect = if (show_filter and filt_h > 0) blk: {
        const r: LayoutRect = .{ .x = 0, .y = y, .width = width, .height = filt_h };
        y += filt_h;
        break :blk r;
    } else null;

    const results_r: LayoutRect = .{ .x = 0, .y = y, .width = width, .height = res_h };
    y += res_h;

    const status_r: LayoutRect = .{ .x = 0, .y = y, .width = width, .height = stat_h };
    y += stat_h;

    const footer_r: LayoutRect = .{ .x = 0, .y = y, .width = width, .height = foot_h };

    var list_r = results_r;
    var insp_r: ?LayoutRect = null;
    if (preview_enabled and width >= PREVIEW_MIN_W and res_h >= 4) {
        const list_w: u16 = @intCast((@as(u32, width) * 58) / 100);
        list_r = .{ .x = 0, .y = results_r.y, .width = list_w, .height = res_h };
        insp_r = .{ .x = list_w, .y = results_r.y, .width = width -| list_w, .height = res_h };
    }

    return .{
        .tabs = tabs_r,
        .search = search_r,
        .filter = filter_r,
        .results = results_r,
        .list = list_r,
        .inspector = insp_r,
        .status = status_r,
        .footer = footer_r,
    };
}

pub fn useAscii(app: *const App) bool {
    const t = std.mem.trim(u8, app.config.tui.icons, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "ascii")) return true;
    if (std.ascii.eqlIgnoreCase(t, "unicode")) return false;
    const term_env = if (app.environ_map) |env| (env.get("TERM") orelse "") else "";
    const lc_all = if (app.environ_map) |env| (env.get("LC_ALL") orelse "") else "";
    return app.no_color or
        std.mem.eql(u8, term_env, "linux") or
        std.mem.eql(u8, lc_all, "C") or
        std.mem.eql(u8, lc_all, "POSIX");
}

pub const Glyph = enum { success, warn, err, busy, scroll_up, scroll_down, selected };

pub fn glyph(app: *const App, g: Glyph) []const u8 {
    if (useAscii(app)) {
        return switch (g) {
            .success => "+",
            .warn => "!",
            .err => "x",
            .busy => "~",
            .scroll_up => "^",
            .scroll_down => "v",
            .selected => "> ",
        };
    }
    return switch (g) {
        .success => "✓",
        .warn => "!",
        .err => "✗",
        .busy => "◌",
        .scroll_up => "▲",
        .scroll_down => "▼",
        .selected => "▸ ",
    };
}

const spinner_uni = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
const spinner_ascii = [_][]const u8{ "|", "/", "-", "\\" };

fn pickSpinner(app: *const App, elapsed_ms: u64) []const u8 {
    const step: usize = @intCast(elapsed_ms / 160);
    return if (useAscii(app))
        spinner_ascii[step % spinner_ascii.len]
    else
        spinner_uni[step % spinner_uni.len];
}

/// Render the full pakmap TUI frame into `win`.
/// `arena` MUST outlive `vx.render()` because libvaxis cells borrow grapheme/link slices.
pub fn draw(arena: std.mem.Allocator, win: w.Window, app: *App) !void {
    app.frame_w = win.width;
    app.frame_h = win.height;
    win.hideCursor();

    const th = app.theme();
    const bk = w.BorderKind.parse(app.config.tui.border);
    w.fillBg(win, th.bg_base);

    const floor_w = @max(app.config.tui.floor_width, 40);
    const floor_h = @max(app.config.tui.floor_height, 10);
    if (win.width < floor_w or win.height < floor_h) {
        try drawFloorWarning(arena, win, th, bk, floor_w, floor_h);
        return;
    }

    const reg = computeRegions(
        win.width,
        win.height,
        app.config.tui.show_tabs,
        app.config.tui.layout_search,
        @max(app.config.tui.layout_results_min, 4),
        app.filter_draft != null,
        app.config.tui.preview_pane,
    );

    if (reg.tabs) |r| {
        const sub = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.width, .height = r.height });
        try drawHeaderBar(arena, sub, app, th);
    }
    {
        const sub = win.child(.{ .x_off = reg.search.x, .y_off = reg.search.y, .width = reg.search.width, .height = reg.search.height });
        try drawSearchBar(arena, sub, app, th, bk);
    }
    if (reg.filter) |r| {
        const sub = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.width, .height = r.height });
        try drawFilterStrip(arena, sub, app, th);
    }
    {
        const list_win = win.child(.{ .x_off = reg.list.x, .y_off = reg.list.y, .width = reg.list.width, .height = reg.list.height });
        const insp_win: ?w.Window = if (reg.inspector) |ir|
            win.child(.{ .x_off = ir.x, .y_off = ir.y, .width = ir.width, .height = ir.height })
        else
            null;
        try drawWorkspace(arena, list_win, insp_win, app, th, bk);
    }
    {
        const sub = win.child(.{ .x_off = reg.status.x, .y_off = reg.status.y, .width = reg.status.width, .height = reg.status.height });
        try drawStatusBar(arena, sub, app, th);
    }
    {
        const sub = win.child(.{ .x_off = reg.footer.x, .y_off = reg.footer.y, .width = reg.footer.width, .height = reg.footer.height });
        drawFooterBar(sub, app, th);
    }

    // Transient floating Toast (when no modal/popup is open)
    if (app.settings == null and app.popup == .none) {
        drawToastIfActive(win, app, th, bk);
    }

    // Settings Studio modal
    if (app.settings != null) {
        try vx_overlays.drawSettingsStudio(arena, win, app, th, bk);
    }

    // Foreground popups (Info, Confirm*, Help, Message, OpLog, History, CommandPalette)
    if (app.popup != .none) {
        try vx_overlays.drawPopup(arena, win, app, th, bk);
    }
}

fn drawFloorWarning(arena: std.mem.Allocator, win: w.Window, th: Theme, bk: w.BorderKind, fw: u16, fh: u16) !void {
    const inner = w.drawPanel(win, " pakmap ", null, th.border_danger, .{ .fg = th.danger, .bg = th.bg_panel, .bold = true }, th.bg_panel, bk);
    if (inner.width == 0 or inner.height == 0) return;
    const msg = try std.fmt.allocPrint(arena, "Terminal too small — need >={d}x{d}", .{ fw, fh });
    const lines = [_]w.RichLine{.{ .segments = &.{.{ .text = msg, .style = .{ .fg = th.danger, .bg = th.bg_panel, .bold = true } }} }};
    _ = w.drawWrappedLines(inner, &lines, 0, th.bg_panel);
}

fn drawHeaderBar(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme) !void {
    w.fillRow(win, 0, .{ .bg = th.bg_panel });
    const ascii = useAscii(app);
    var x: u16 = 1;

    // Brand mark
    const brand = if (ascii) "* pakmap" else "◆ pakmap";
    const br = win.printSegment(.{
        .text = brand,
        .style = .{ .fg = th.accent, .bg = th.bg_panel, .bold = true },
    }, .{ .col_offset = x, .row_offset = 0, .wrap = .none });
    x = br.col +| 2;

    // Tab pills
    const labels = [3][]const u8{
        if (ascii) "1 Search" else "Search",
        if (ascii) "2 Installed" else "Installed",
        if (ascii) "3 Updates" else "Updates",
    };
    const active = app.mode.tabIndex();
    for (labels, 0..) |lbl, idx| {
        const st = if (idx == active) th.tabActiveStyle() else th.tabInactiveStyle();
        x = w.drawPill(win, x, 0, lbl, st);
        x +|= 1;
    }

    // Right metadata: readonly badge + theme preset + version (only if room remains)
    const ver_tag = try std.fmt.allocPrint(
        arena,
        "{s}{s} · v{s}",
        .{
            if (app.readonly) "[RO] " else "",
            th.preset.label(),
            version_mod.pakmap_version,
        },
    );
    const vw: u16 = @intCast(@min(w.gwidth(ver_tag), win.width));
    if (win.width > vw + 2 and win.width - 1 - vw > x + 2) {
        _ = win.printSegment(.{
            .text = ver_tag,
            .style = .{ .fg = th.text_muted, .bg = th.bg_panel },
        }, .{ .col_offset = win.width - 1 - vw, .row_offset = 0, .wrap = .none });
    }
}

fn drawSearchBar(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const focused = app.focus == .search and app.settings == null and app.popup == .none and app.filter_draft == null;
    const title: []const u8 = switch (app.mode) {
        .search => " Search ",
        .installed => " Filter Installed ",
        .updates => " Filter Updates ",
    };
    const hint: []const u8 = if (focused) " Enter run · Esc list " else " / focus ";
    const border_fg = if (focused) th.border_focus else th.border_idle;
    const title_st: w.Style = .{
        .fg = if (focused) th.accent else th.text_muted,
        .bg = th.bg_panel,
        .bold = focused,
    };
    const inner = w.drawPanel(win, title, hint, border_fg, title_st, th.bg_panel, bk);
    if (inner.width < 3 or inner.height == 0) return;

    const prompt = if (useAscii(app)) "> " else "❯ ";
    const prompt_w: u16 = @intCast(w.gwidth(prompt));
    _ = inner.printSegment(.{
        .text = prompt,
        .style = .{ .fg = if (focused) th.accent else th.text_muted, .bg = th.bg_panel, .bold = focused },
    }, .{ .col_offset = 1, .row_offset = 0, .wrap = .none });

    const val = app.input.value();
    const avail: usize = @intCast(inner.width -| (prompt_w + 3));

    if (val.len == 0 and !focused) {
        const placeholder: []const u8 = switch (app.mode) {
            .search => "Type a package name and press Enter (e.g. firefox, neovim)...",
            .installed => "Filter installed packages (o: orphans only)...",
            .updates => "Filter pending updates (U: upgrade all)...",
        };
        const fit_ph = try w.fitText(arena, placeholder, avail);
        _ = inner.printSegment(.{
            .text = fit_ph,
            .style = .{ .fg = th.text_muted, .bg = th.bg_panel, .italic = true },
        }, .{ .col_offset = 1 + prompt_w, .row_offset = 0, .wrap = .none });
        return;
    }

    const input_w = w.gwidth(val);
    const display = try w.tailText(arena, val, avail);
    const disp_w = w.gwidth(display);
    _ = inner.printSegment(.{
        .text = display,
        .style = .{ .fg = th.text_bright, .bg = th.bg_panel },
    }, .{ .col_offset = 1 + prompt_w, .row_offset = 0, .wrap = .none });

    if (focused) {
        const cur_off = w.tailCursorCol(input_w, disp_w, app.input.visualCursor(), avail);
        const cx = @min(1 + prompt_w + cur_off, inner.width -| 1);
        inner.showCursor(cx, 0);
    }
}

fn drawFilterStrip(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme) !void {
    const inp = if (app.filter_draft) |*d| d else return;
    w.fillRow(win, 0, .{ .bg = th.bg_elevated });
    const x0 = w.drawPill(win, 1, 0, "FILTER", th.tabActiveStyle()) +| 1;
    const avail: usize = @intCast(win.width -| (x0 + 2));
    const val = inp.value();
    const input_w = w.gwidth(val);
    const disp = try w.tailText(arena, val, avail);
    const disp_w = w.gwidth(disp);

    _ = win.printSegment(.{
        .text = disp,
        .style = .{ .fg = th.text_bright, .bg = th.bg_elevated },
    }, .{ .col_offset = x0, .row_offset = 0, .wrap = .none });

    if (app.settings == null and app.popup == .none) {
        const cur_off = w.tailCursorCol(input_w, disp_w, inp.visualCursor(), avail);
        win.showCursor(@min(x0 + cur_off, win.width -| 1), 0);
    }
}

fn sortLabel(sort: app_mod.SortCycle) []const u8 {
    return switch (sort) {
        .arrival => "",
        .name_asc => " · sort:name",
        .repo_asc => " · sort:repo",
        .version_desc => " · sort:ver",
        .votes_desc => " · sort:votes",
    };
}

fn drawWorkspace(
    arena: std.mem.Allocator,
    list_win: w.Window,
    insp_win: ?w.Window,
    app: *App,
    th: Theme,
    bk: w.BorderKind,
) !void {
    const focused = app.focus == .list and app.settings == null and app.popup == .none and app.filter_draft == null;
    const density = resolveRowDensity(app.config.tui.row_density, app.frame_w, app.frame_h);
    const view = try app.viewIndices(arena);

    const mode_lbl: []const u8 = switch (app.mode) {
        .search => " Results ",
        .installed => if (app.orphans_only) " Orphans " else " Installed ",
        .updates => " Updates ",
    };
    const busy_tag: []const u8 = if (app.is_loading) blk: {
        const elapsed = if (app.legs) |l| app.elapsedMsSince(l.started_ns) else 0;
        break :blk try std.fmt.allocPrint(arena, "{s} ", .{pickSpinner(app, elapsed)});
    } else "";
    const left_title = try std.fmt.allocPrint(arena, "{s}{s}", .{ mode_lbl, busy_tag });

    const right_badge: ?[]const u8 = if (app.activeFilter()) |needle|
        try std.fmt.allocPrint(arena, " filter '{s}' {d}/{d}{s} ", .{ needle, view.items.len, app.packages.items.len, sortLabel(app.sort) })
    else if (app.packages.items.len > 0)
        try std.fmt.allocPrint(
            arena,
            " {d}/{d}{s} ",
            .{ if (app.list_state.selected()) |i| i + 1 else 0, app.packages.items.len, sortLabel(app.sort) },
        )
    else
        null;

    const border_fg = if (focused) th.border_focus else th.border_idle;
    const title_st: w.Style = .{
        .fg = if (focused) th.accent else th.text_muted,
        .bg = th.bg_panel,
        .bold = focused,
    };
    const inner = w.drawPanel(list_win, left_title, right_badge, border_fg, title_st, th.bg_panel, bk);

    // Draw split Inspector panel first if visible
    if (insp_win) |iw| {
        const sel_pkg: ?model.Package = if (app.list_state.selected()) |sel_i|
            (if (sel_i < view.items.len) app.packages.items[view.items[sel_i]] else null)
        else
            null;
        try drawInspector(arena, iw, sel_pkg, app, th, bk);
    }

    if (inner.width < 4 or inner.height == 0) return;

    if (app.packages.items.len == 0) {
        const empty_msg: []const u8 = if (app.is_loading) switch (app.mode) {
            .search => "Searching repositories, AUR & Flatpak...",
            .installed => "Scanning local package database...",
            .updates => "Checking for system & AUR updates...",
        } else if (std.mem.trim(u8, app.input.value(), " \t\r\n").len == 0) switch (app.mode) {
            .search => "Type a package name above and press Enter — e.g. firefox",
            .installed => "Installed packages — empty filter shows all (o: orphans)",
            .updates => "System up to date — press F5 to refresh sync DBs",
        } else switch (app.mode) {
            .search => "No packages matched — try fewer words, or press F to filter",
            .installed => "No installed package matches — Esc clears or Tab switches",
            .updates => "System up to date",
        };
        const cy = inner.height / 2;
        const mw: u16 = @intCast(@min(w.gwidth(empty_msg), inner.width));
        const cx = (inner.width -| mw) / 2;
        _ = inner.printSegment(.{
            .text = empty_msg,
            .style = .{ .fg = th.text_muted, .bg = th.bg_panel },
        }, .{ .col_offset = cx, .row_offset = cy, .wrap = .none });
        return;
    }

    if (view.items.len == 0) {
        const msg = try std.fmt.allocPrint(arena, "No lens match for '{s}' — Esc clears, F toggles", .{app.activeFilter() orelse ""});
        const cy = inner.height / 2;
        const mw: u16 = @intCast(@min(w.gwidth(msg), inner.width));
        _ = inner.printSegment(.{
            .text = msg,
            .style = .{ .fg = th.text_muted, .bg = th.bg_panel },
        }, .{ .col_offset = (inner.width -| mw) / 2, .row_offset = cy, .wrap = .none });
        return;
    }

    var start_y: u16 = 0;
    const item_h: u16 = if (density == .compact) 1 else 2;
    const has_header = app.config.tui.column_header and density == .wide and inner.height > 2;
    if (has_header) {
        w.fillRow(inner, 0, .{ .bg = th.bg_chip });
        _ = inner.printSegment(.{
            .text = "  REPO      PACKAGE                          VERSION       SIGNALS",
            .style = .{ .fg = th.text_muted, .bg = th.bg_chip, .bold = true },
        }, .{ .col_offset = 0, .row_offset = 0, .wrap = .none });
        start_y = 1;
    }

    const avail_h = inner.height -| start_y;
    const visible_items: usize = @max(@as(usize, avail_h / item_h), 1);
    const total = view.items.len;

    // Synchronize scroll offset cleanly with selected index (persisted on App!)
    if (app.list_state.selected()) |sel_raw| {
        const sel = @min(sel_raw, total - 1);
        if (sel < app.list_state.offset) {
            app.list_state.offset = sel;
        } else if (sel >= app.list_state.offset + visible_items) {
            app.list_state.offset = sel + 1 - visible_items;
        }
    }
    if (app.list_state.offset >= total) app.list_state.offset = 0;

    const show_sb = total > visible_items and inner.width >= 10;
    const content_w: u16 = if (show_sb) inner.width - 1 else inner.width;
    const ascii = useAscii(app);

    // Adaptive name width so narrow 60x14 terminals still display full package names!
    const chip_col: usize = 9; // " CACHY-E " = 9 cols
    const ver_reserve: usize = if (content_w < 64) 16 else if (content_w < 84) 24 else 30;
    const name_w: usize = std.math.clamp(@as(usize, content_w) -| (3 + chip_col + 1 + ver_reserve), 10, 36);

    var row_y: u16 = start_y;
    var vi: usize = app.list_state.offset;
    while (vi < total and row_y + item_h <= inner.height) : (vi += 1) {
        const pkg = app.packages.items[view.items[vi]];
        const is_sel = (app.list_state.selected() != null and app.list_state.selected().? == vi);
        const row_bg = if (is_sel) th.bg_highlight else th.bg_panel;

        // Fill item rows cleanly
        w.fillRow(inner.child(.{ .x_off = 0, .y_off = row_y, .width = content_w, .height = 1 }), 0, .{ .bg = row_bg, .reverse = is_sel and th.mono });
        if (item_h == 2) {
            w.fillRow(inner.child(.{ .x_off = 0, .y_off = row_y + 1, .width = content_w, .height = 1 }), 0, .{ .bg = row_bg, .reverse = is_sel and th.mono });
        }

        // Left selection accent bar (`▎` / `>`)
        const bar_glyph = if (is_sel) (if (ascii) ">" else "▎") else " ";
        const bar_st: w.Style = if (is_sel)
            (if (th.mono) .{ .reverse = true, .bold = true } else .{ .fg = th.accent, .bg = row_bg, .bold = true })
        else
            .{ .bg = row_bg };
        _ = inner.printSegment(.{ .text = bar_glyph, .style = bar_st }, .{ .col_offset = 0, .row_offset = row_y, .wrap = .none });
        if (item_h == 2) {
            _ = inner.printSegment(.{ .text = bar_glyph, .style = bar_st }, .{ .col_offset = 0, .row_offset = row_y + 1, .wrap = .none });
        }

        // Repo pill
        const r_lbl = try w.fitText(arena, w.repoBadgeLabel(pkg.repo), 7);
        const pill_c = th.repoPill(pkg.repo);
        const pill_st: w.Style = if (th.mono)
            .{ .bold = true, .reverse = is_sel }
        else
            .{ .fg = pill_c.fg, .bg = pill_c.bg, .bold = true };
        var cx = w.drawPill(inner, 2, row_y, r_lbl, pill_st);
        cx +|= 1;

        // Package name
        const name_fit = try w.fitText(arena, pkg.name, name_w);
        const name_st: w.Style = if (is_sel) th.selectedStyle() else .{ .fg = th.text_bright, .bg = row_bg, .bold = true };
        const nr = inner.printSegment(.{ .text = name_fit, .style = name_st }, .{ .col_offset = cx, .row_offset = row_y, .wrap = .none });
        cx = nr.col +| 1;

        // Version
        if (cx < content_w) {
            const ver_st: w.Style = if (th.mono)
                .{ .reverse = is_sel }
            else
                .{ .fg = th.accent_alt, .bg = row_bg };
            const vr = inner.printSegment(.{ .text = pkg.version, .style = ver_st }, .{ .col_offset = cx, .row_offset = row_y, .wrap = .none });
            cx = vr.col +| 1;
        }

        // Inline badges (AUR votes / orphan / installed)
        if (cx + 4 < content_w) {
            if (std.mem.eql(u8, pkg.repo, "aur")) {
                const vtxt = try std.fmt.allocPrint(arena, "+{d}", .{pkg.votes orelse 0});
                const vs: w.Style = if (th.mono) .{ .reverse = is_sel } else .{ .fg = th.warn, .bg = row_bg };
                const r2 = inner.printSegment(.{ .text = vtxt, .style = vs }, .{ .col_offset = cx, .row_offset = row_y, .wrap = .none });
                cx = r2.col +| 1;
            }
            if (pkg.orphan and cx + 8 < content_w) {
                const os: w.Style = if (th.mono) .{ .bold = true, .reverse = is_sel } else .{ .fg = th.danger, .bg = row_bg, .bold = true };
                const r2 = inner.printSegment(.{ .text = "[ORPHAN]", .style = os }, .{ .col_offset = cx, .row_offset = row_y, .wrap = .none });
                cx = r2.col +| 1;
            }
            if (pkg.installed and app.mode == .search and cx + 9 < content_w) {
                const is: w.Style = if (th.mono) .{ .bold = true, .reverse = is_sel } else .{ .fg = th.ok, .bg = row_bg, .bold = true };
                const tag = if (ascii) "[inst]" else "✓ inst";
                _ = inner.printSegment(.{ .text = tag, .style = is }, .{ .col_offset = cx, .row_offset = row_y, .wrap = .none });
            }
        }

        // Second line (description) in comfortable/wide density
        if (item_h == 2) {
            const desc = pkg.description orelse "—";
            const desc_w = @as(usize, content_w) -| 4;
            const desc_fit = try w.fitText(arena, desc, desc_w);
            const desc_st: w.Style = if (is_sel) th.selectedDimStyle() else .{ .fg = th.text_muted, .bg = row_bg };
            _ = inner.printSegment(.{ .text = desc_fit, .style = desc_st }, .{ .col_offset = 3, .row_offset = row_y + 1, .wrap = .none });
        }

        row_y += item_h;
    }

    if (show_sb) {
        const sb_area = inner.child(.{ .x_off = 0, .y_off = start_y, .width = inner.width, .height = avail_h });
        w.drawScrollbar(sb_area, app.list_state.offset, total, visible_items, th, th.bg_panel);
    }
}

fn drawInspector(
    arena: std.mem.Allocator,
    win: w.Window,
    maybe_pkg: ?model.Package,
    app: *const App,
    th: Theme,
    bk: w.BorderKind,
) !void {
    if (maybe_pkg == null) {
        const inner = w.drawPanel(win, " Inspector ", null, th.border_idle, .{ .fg = th.text_muted, .bg = th.bg_elevated }, th.bg_elevated, bk);
        if (inner.width > 12 and inner.height > 2) {
            const msg = "Select a package to inspect";
            const cx = (inner.width -| @as(u16, @intCast(w.gwidth(msg)))) / 2;
            _ = inner.printSegment(.{ .text = msg, .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } }, .{ .col_offset = cx, .row_offset = inner.height / 2, .wrap = .none });
        }
        return;
    }

    const pkg = maybe_pkg.?;
    const title = try std.fmt.allocPrint(arena, " {s} ", .{pkg.name});
    const rbadge = try std.fmt.allocPrint(arena, " {s} ", .{pkg.repo});
    const inner = w.drawPanel(win, title, rbadge, th.border_idle, .{ .fg = th.accent, .bg = th.bg_elevated, .bold = true }, th.bg_elevated, bk);
    if (inner.width < 10 or inner.height < 4) return;

    const pad_win = inner.child(.{ .x_off = 1, .y_off = 0, .width = inner.width -| 2, .height = inner.height -| 1 });
    const lines = try buildInspectorLines(arena, pkg, th, th.bg_elevated);
    _ = w.drawWrappedLines(pad_win, lines, 0, th.bg_elevated);

    // Quick-action hint bar on the bottom row of Inspector
    if (inner.height >= 3) {
        const ay = inner.height - 1;
        w.fillRow(inner, ay, .{ .bg = th.bg_elevated });
        var ax: u16 = 1;
        const primary = switch (app.mode) {
            .search => "install",
            .installed => "remove",
            .updates => "upgrade",
        };
        ax = w.drawKeycap(inner, ax, ay, "Enter", primary, th, th.bg_elevated);
        ax = w.drawKeycap(inner, ax, ay, "i", "full", th, th.bg_elevated);
        _ = w.drawKeycap(inner, ax, ay, "y", "copy", th, th.bg_elevated);
    }
}

pub fn buildInspectorLines(arena: std.mem.Allocator, pkg: model.Package, th: Theme, bg: w.Color) ![]w.RichLine {
    var lines: std.ArrayList(w.RichLine) = .empty;
    const lbl: w.Style = .{ .fg = th.accent, .bg = bg, .bold = true };
    const val: w.Style = .{ .fg = th.text_primary, .bg = bg };
    const muted: w.Style = .{ .fg = th.text_muted, .bg = bg };

    // Version & Status
    const inst_txt: []const u8 = if (pkg.installed) "  ✓ installed" else "";
    const inst_st: w.Style = .{ .fg = th.ok, .bg = bg, .bold = true };
    try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = "Version  ", .style = lbl },
        .{ .text = pkg.version, .style = .{ .fg = th.accent_alt, .bg = bg, .bold = true } },
        .{ .text = inst_txt, .style = inst_st },
    }) });

    if (pkg.arch) |a| {
        try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = "Repo     ", .style = lbl },
            .{ .text = pkg.repo, .style = val },
            .{ .text = "  ·  ", .style = muted },
            .{ .text = a, .style = muted },
        }) });
    } else {
        try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = "Repo     ", .style = lbl },
            .{ .text = pkg.repo, .style = val },
        }) });
    }

    if (pkg.description) |d| {
        try lines.append(arena, .{ .segments = &.{} });
        try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = d, .style = .{ .fg = th.text_bright, .bg = bg } },
        }) });
    }

    if (pkg.url) |u| {
        if (u.len > 0) {
            try lines.append(arena, .{ .segments = &.{} });
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = "URL      ", .style = lbl },
                .{
                    .text = u,
                    .style = .{ .fg = th.accent_alt, .bg = bg, .ul_style = .single },
                    .link = .{ .uri = u },
                },
            }) });
        }
    }

    // AUR-specific signals (votes, popularity, maintainer, badges)
    if (std.mem.eql(u8, pkg.repo, "aur")) {
        try lines.append(arena, .{ .segments = &.{} });
        const stats_s = try std.fmt.allocPrint(arena, "+{d} votes  ·  pop {d:.2}", .{ pkg.votes orelse 0, pkg.popularity orelse 0.0 });
        try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = "AUR      ", .style = lbl },
            .{ .text = stats_s, .style = .{ .fg = th.warn, .bg = bg } },
        }) });
        if (pkg.maintainer) |m| {
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = "Maint    ", .style = lbl },
                .{ .text = m, .style = val },
            }) });
        }
        const b = pkg.badges();
        if (b.len > 0) {
            var bj: std.ArrayList(u8) = .empty;
            for (b.items[0..b.len], 0..) |tag, i| {
                if (i > 0) try bj.append(arena, ' ');
                try bj.appendSlice(arena, tag);
            }
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = "Flags    ", .style = lbl },
                .{ .text = bj.items, .style = .{ .fg = th.danger, .bg = bg, .bold = true } },
            }) });
        }
    }

    if (pkg.reason) |r| {
        try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = "Reason   ", .style = lbl },
            .{ .text = r, .style = val },
        }) });
    }
    if (pkg.depends) |deps| {
        if (deps.len > 0) {
            try lines.append(arena, .{ .segments = &.{} });
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = "Depends  ", .style = lbl },
                .{ .text = try joinCap(arena, deps, 6), .style = val },
            }) });
        }
    }
    if (pkg.optdepends) |ods| {
        if (ods.len > 0) {
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = "Optdeps  ", .style = lbl },
                .{ .text = try joinCap(arena, ods, 4), .style = muted },
            }) });
        }
    }
    if (pkg.required_by) |rbs| {
        if (rbs.len > 0) {
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = "Req By   ", .style = lbl },
                .{ .text = try joinCap(arena, rbs, 6), .style = .{ .fg = th.warn, .bg = bg } },
            }) });
        }
    }

    return lines.items;
}

fn joinCap(arena: std.mem.Allocator, items: []const []const u8, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const n = @min(items.len, max);
    for (items[0..n], 0..) |it, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, it);
    }
    if (items.len > max) {
        try out.appendSlice(arena, try std.fmt.allocPrint(arena, " (+{d} more)", .{items.len - max}));
    }
    return out.items;
}

fn drawStatusBar(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme) !void {
    w.fillRow(win, 0, .{ .bg = th.bg_base });
    if (app.legs) |*legs| {
        const elapsed = app.elapsedMsSince(legs.started_ns);
        const sp = pickSpinner(app, elapsed);
        const labels = [3][]const u8{ "repo", "aur", "flatpak" };
        const prefix = if (app.mode == .updates) "Checking updates" else try std.fmt.allocPrint(arena, "Searching '{s}'", .{legs.query});
        var x: u16 = 1;
        const pr = win.printSegment(.{
            .text = prefix,
            .style = .{ .fg = th.accent, .bg = th.bg_base, .bold = true },
        }, .{ .col_offset = x, .row_offset = 0, .wrap = .none });
        x = pr.col +| 2;

        for (0..3) |i| {
            if (!legs.planned[i]) continue;
            const lv = legs.legs[i];
            const txt = if (lv.arrived)
                (if (lv.err != null)
                    try std.fmt.allocPrint(arena, "{s} {s}", .{ labels[i], glyph(app, .err) })
                else
                    try std.fmt.allocPrint(arena, "{s} {s} {d}", .{ labels[i], glyph(app, .success), lv.count }))
            else
                try std.fmt.allocPrint(arena, "{s} {s}", .{ labels[i], sp });
            const st: w.Style = if (!lv.arrived)
                .{ .fg = th.accent_alt, .bg = th.bg_chip }
            else if (lv.err != null)
                .{ .fg = th.danger, .bg = th.bg_chip, .bold = true }
            else
                .{ .fg = th.ok, .bg = th.bg_chip };
            x = w.drawPill(win, x, 0, txt, st) +| 1;
        }
        return;
    }

    const icon = switch (app.status_kind) {
        .success => glyph(app, .success),
        .warn => glyph(app, .warn),
        .err => glyph(app, .err),
        .info => if (useAscii(app)) "*" else "•",
    };
    const st: w.Style = switch (app.status_kind) {
        .success => .{ .fg = th.ok, .bg = th.bg_base, .bold = true },
        .warn => .{ .fg = th.warn, .bg = th.bg_base, .bold = true },
        .err => .{ .fg = th.danger, .bg = th.bg_base, .bold = true },
        .info => .{ .fg = if (app.is_loading) th.accent else th.text_muted, .bg = th.bg_base },
    };
    const segs = [_]w.Segment{
        .{ .text = " ", .style = .{ .bg = th.bg_base } },
        .{ .text = icon, .style = st },
        .{ .text = " ", .style = .{ .bg = th.bg_base } },
        .{ .text = app.status.items, .style = st },
    };
    _ = win.print(&segs, .{ .col_offset = 0, .row_offset = 0, .wrap = .none });
}

fn drawFooterBar(win: w.Window, app: *const App, th: Theme) void {
    w.fillRow(win, 0, .{ .bg = th.bg_panel });
    const Hint = struct { k: []const u8, l: []const u8 };

    const search_hints = [_]Hint{
        .{ .k = "Enter", .l = if (app.mode == .search) "search" else "filter" },
        .{ .k = "Esc", .l = "list" },
        .{ .k = "Tab", .l = "mode" },
        .{ .k = "Ctrl+P", .l = "commands" },
        .{ .k = "F5", .l = "refresh" },
        .{ .k = "Ctrl+C", .l = "quit" },
    };
    const list_hints = [_]Hint{
        .{ .k = "Enter", .l = switch (app.mode) {
            .search => "install",
            .installed => "remove",
            .updates => "upgrade",
        } },
        .{ .k = "i", .l = "info" },
        .{ .k = "F", .l = "filter" },
        .{ .k = "T", .l = "sort" },
        .{ .k = "S", .l = "settings" },
        .{ .k = "Ctrl+P", .l = "commands" },
        .{ .k = "Tab", .l = "mode" },
        .{ .k = "?", .l = "help" },
        .{ .k = "q", .l = "quit" },
    };

    const list: []const Hint = if (app.focus == .search) &search_hints else &list_hints;
    var x: u16 = 1;
    for (list) |h| {
        const need: u16 = @intCast(w.gwidth(h.k) + w.gwidth(h.l) + 5);
        if (x + need > win.width) break;
        x = w.drawKeycap(win, x, 0, h.k, h.l, th, th.bg_panel);
    }
}

fn drawToastIfActive(win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) void {
    if (app.status_kind != .success and app.status_kind != .warn) return;
    if (app.elapsedMsSince(app.status_at_ns) >= 4000) return;
    const msg = app.status.items;
    if (msg.len == 0 or win.width < 34 or win.height < 8) return;

    const tw: u16 = @intCast(@min(@max(w.gwidth(msg) + 6, 20), @min(@as(usize, 56), win.width -| 4)));
    const th_h: u16 = 3;
    const tx: u16 = win.width -| tw -| 2;
    const bottom_pad: u16 = if (win.height >= 12) 4 else 2;
    const ty: u16 = win.height -| th_h -| bottom_pad;
    const toast_win = win.child(.{ .x_off = tx, .y_off = ty, .width = tw, .height = th_h });
    const border_fg = if (app.status_kind == .success) th.ok else th.warn;
    const inner = w.drawPanel(toast_win, "", null, border_fg, .{ .fg = border_fg, .bg = th.bg_elevated }, th.bg_elevated, bk);
    if (inner.width > 2 and inner.height >= 1) {
        _ = inner.printSegment(.{
            .text = msg,
            .style = .{ .fg = border_fg, .bg = th.bg_elevated, .bold = true },
        }, .{ .col_offset = 1, .row_offset = 0, .wrap = .none });
    }
}
