//! Floating overlays, Command Palette (`Ctrl+P`), Settings Studio (`S`),
//! Info/Help/History/OpLog/Message/Confirm dialogs built on `libvaxis` with
//! backdrop dimming, real scrollbars, OSC 8 hyperlinks, and grapheme-accurate cursors.
const std = @import("std");
const model = @import("../model.zig");
const stats = @import("../stats.zig");
const clean = @import("../install/clean.zig");
const settings_engine = @import("../settings/mod.zig");
const catalog = settings_engine.catalog;
const origin_mod = settings_engine.origin;
const validate_mod = settings_engine.validate;
const keys = @import("keys.zig");
const theme_mod = @import("theme.zig");
const Theme = theme_mod.Theme;
const w = @import("vx_widgets.zig");
const vx_ui = @import("vx_ui.zig");
const settings_modal = @import("settings.zig");
const SettingsModal = settings_modal.SettingsModal;
const app_mod = @import("app.zig");
const App = app_mod.App;

pub const ScrollMetrics = struct {
    max_scroll: u16,
    page_rows: u16,
};

fn centeredRect(win: w.Window, pct_x: u16, content_h: u16, max_w: u16) struct { x: u16, y: u16, w: u16, h: u16 } {
    if (win.width == 0 or win.height == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const pref_w: u16 = @intCast((@as(u32, win.width) * pct_x) / 100);
    const lo_w = @min(@as(u16, 26), win.width);
    const hi_w = @min(@min(@max(win.width -| 4, lo_w), max_w), win.width);
    const pw = std.math.clamp(pref_w, lo_w, hi_w);

    const lo_h = @min(@as(u16, 5), win.height);
    const hi_h = @min(@max(win.height -| 4, lo_h), win.height);
    const ph = std.math.clamp(content_h +| 2, lo_h, hi_h);
    return .{
        .x = (win.width -| pw) / 2,
        .y = (win.height -| ph) / 2,
        .w = pw,
        .h = ph,
    };
}

pub fn popupScrollMetrics(allocator: std.mem.Allocator, app: *const App, width: u16, height: u16) ScrollMetrics {
    if (width < 10 or height < 6) return .{ .max_scroll = 0, .page_rows = 1 };
    const est_lines: u16 = switch (app.popup) {
        .help => 34,
        .info => 20,
        .op_log => @intCast(@max(app.ops_log.items.len, 1) + 2),
        .history => @intCast(@max(app.query_history.items.len, 1) + 3),
        .message => |m| blk: {
            var cnt: u16 = 1;
            for (m) |ch| {
                if (ch == '\n') cnt +|= 1;
            }
            break :blk cnt +| 2;
        },
        else => return .{ .max_scroll = 0, .page_rows = 1 },
    };
    _ = allocator;
    const body_h: u16 = @max(@min(height -| 6, est_lines), 1);
    return .{
        .max_scroll = est_lines -| body_h,
        .page_rows = body_h,
    };
}

pub fn drawPopup(
    arena: std.mem.Allocator,
    win: w.Window,
    app: *const App,
    th: Theme,
    bk: w.BorderKind,
) !void {
    switch (app.popup) {
        .none => {},
        .command_palette => try drawCommandPalette(arena, win, app, th, bk),
        .confirm => |pkg| try drawConfirmInstall(arena, win, pkg, app, th, bk),
        .confirm_upgrade_one => |u| try drawConfirmUpgradeOne(arena, win, u.pkg, u.old_version, app, th, bk),
        .confirm_remove => |pkg| try drawConfirmRemove(arena, win, pkg, app, th, bk),
        .confirm_refresh => try drawConfirmRefresh(arena, win, app, th, bk),
        .confirm_upgrade => try drawConfirmUpgradeAll(arena, win, app, th, bk),
        .confirm_clean => |c| try drawConfirmClean(arena, win, c.files, c.bytes, c.flatpak, c.clones, app, th, bk),
        .info => |pkg| try drawInfoPopup(arena, win, pkg, app, th, bk),
        .help => try drawHelpPopup(arena, win, app, th, bk),
        .message => |msg| try drawMessagePopup(arena, win, msg, app, th, bk),
        .op_log => try drawOpLogPopup(arena, win, app, th, bk),
        .history => |sel| try drawHistoryPopup(arena, win, sel, app, th, bk),
    }
}

fn drawScrollCard(
    arena: std.mem.Allocator,
    win: w.Window,
    title: []const u8,
    border_fg: w.Color,
    pct_x: u16,
    lines: []const w.RichLine,
    scroll: u16,
    app: *const App,
    th: Theme,
    bk: w.BorderKind,
) !void {
    const r = centeredRect(win, pct_x, @intCast(@min(lines.len + 2, 32)), 96);
    if (r.w < 10 or r.h < 4) return;
    if (!th.mono) w.dimBackdrop(win, r.x, r.y, r.w, r.h);

    const card = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.w, .height = r.h });
    const inner = w.drawPanel(card, title, " Esc close ", border_fg, .{ .fg = border_fg, .bg = th.bg_elevated, .bold = true }, th.bg_elevated, bk);
    if (inner.width < 4 or inner.height == 0) return;

    const total_rows = w.countWrappedLines(inner, lines, inner.width -| 3);
    const body_h = inner.height;
    const show_sb = total_rows > body_h and inner.width >= 8;
    const content_w = if (show_sb) inner.width -| 3 else inner.width -| 2;
    const body_win = inner.child(.{ .x_off = 1, .y_off = 0, .width = content_w, .height = body_h });
    const clamped_scroll = @min(scroll, total_rows -| body_h);
    _ = w.drawWrappedLines(body_win, lines, clamped_scroll, th.bg_elevated);
    if (show_sb) {
        w.drawScrollbar(inner, clamped_scroll, total_rows, body_h, th, th.bg_elevated);
    }
    _ = arena;
    _ = app;
}

fn drawInfoPopup(arena: std.mem.Allocator, win: w.Window, pkg: model.Package, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const title = try std.fmt.allocPrint(arena, " {s} / {s} ", .{ pkg.repo, pkg.name });
    const lines = try vx_ui.buildInspectorLines(arena, pkg, th, th.bg_elevated);
    try drawScrollCard(arena, win, title, th.border_accent, 74, lines, app.popup_scroll, app, th, bk);
}

fn drawHelpPopup(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const raw_lines = try keys.helpLinesWith(arena, app.debug_note);
    var lines: std.ArrayList(w.RichLine) = .empty;
    for (raw_lines.items) |ln| {
        if (ln.len == 0) {
            try lines.append(arena, .{ .segments = &.{} });
        } else if (std.mem.indexOfScalar(u8, ln, ':')) |colon| {
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = ln[0 .. colon + 1], .style = .{ .fg = th.accent, .bg = th.bg_elevated, .bold = true } },
                .{ .text = ln[colon + 1 ..], .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
            }) });
        } else {
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = ln, .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } },
            }) });
        }
    }
    try drawScrollCard(arena, win, " Keyboard Shortcuts (?) ", th.border_accent, 76, lines.items, app.popup_scroll, app, th, bk);
}

fn drawMessagePopup(arena: std.mem.Allocator, win: w.Window, msg: []const u8, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const is_ok = std.mem.startsWith(u8, msg, "✓") or std.mem.startsWith(u8, msg, "+ ");
    const fg = if (is_ok) th.ok else th.danger;
    var lines: std.ArrayList(w.RichLine) = .empty;
    var it = std.mem.splitScalar(u8, msg, '\n');
    while (it.next()) |ln| {
        try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = ln, .style = .{ .fg = fg, .bg = th.bg_elevated, .bold = true } },
        }) });
    }
    try drawScrollCard(arena, win, if (is_ok) " Done " else " Notice ", fg, 64, lines.items, app.popup_scroll, app, th, bk);
}

fn drawOpLogPopup(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) !void {
    var lines: std.ArrayList(w.RichLine) = .empty;
    if (app.ops_log.items.len == 0) {
        try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = "No operations recorded in this session yet.", .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } },
        }) });
    } else {
        var i = app.ops_log.items.len;
        while (i > 0) {
            i -= 1;
            const e = app.ops_log.items[i];
            try lines.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
                .{ .text = try std.fmt.allocPrint(arena, "{s}  ", .{e.elapsed}), .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } },
                .{ .text = try w.fitText(arena, e.action, 11), .style = .{ .fg = th.accent, .bg = th.bg_elevated, .bold = true } },
                .{ .text = try std.fmt.allocPrint(arena, " {s} — {s} ({s})", .{ e.target, e.result, e.duration }), .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
            }) });
        }
    }
    try drawScrollCard(arena, win, " Operation Log (L) ", th.border_accent, 82, lines.items, app.popup_scroll, app, th, bk);
}

fn drawHistoryPopup(_: std.mem.Allocator, win: w.Window, sel: usize, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const count = app.query_history.items.len;
    const r = centeredRect(win, 64, @intCast(@max(count, 1) + 4), 76);
    if (r.w < 14 or r.h < 5) return;
    if (!th.mono) w.dimBackdrop(win, r.x, r.y, r.w, r.h);

    const card = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.w, .height = r.h });
    const inner = w.drawPanel(card, " Query History (H) ", " Enter run · d del ", th.border_accent, .{ .fg = th.border_accent, .bg = th.bg_elevated, .bold = true }, th.bg_elevated, bk);
    if (inner.width < 4 or inner.height < 2) return;

    if (count == 0) {
        _ = inner.printSegment(.{ .text = "No searches yet in this session.", .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } }, .{ .col_offset = 1, .row_offset = 0, .wrap = .none });
        return;
    }

    const view_h = inner.height;
    const clamped_sel = @min(sel, count - 1);
    const offset = if (clamped_sel >= view_h) clamped_sel + 1 - view_h else 0;
    var y: u16 = 0;
    var idx = offset;
    while (idx < count and y < view_h) : (idx += 1) {
        const is_sel = idx == clamped_sel;
        const bg = if (is_sel) th.bg_highlight else th.bg_elevated;
        w.fillRow(inner, y, .{ .bg = bg, .reverse = is_sel and th.mono });
        const mark = if (is_sel) vx_ui.glyph(app, .selected) else "  ";
        _ = inner.print(&.{
            .{ .text = mark, .style = .{ .fg = th.accent, .bg = bg, .bold = true } },
            .{ .text = app.query_history.items[idx], .style = if (is_sel) th.selectedStyle() else .{ .fg = th.text_primary, .bg = bg } },
        }, .{ .col_offset = 1, .row_offset = y, .wrap = .none });
        y += 1;
    }
    if (count > view_h) w.drawScrollbar(inner, offset, count, view_h, th, th.bg_elevated);
}

fn drawConfirmCard(
    arena: std.mem.Allocator,
    win: w.Window,
    title: []const u8,
    border_fg: w.Color,
    body: []const w.RichLine,
    cmd_line: []const u8,
    extra_note: ?[]const u8,
    th: Theme,
    bk: w.BorderKind,
) !void {
    const extra_h: u16 = if (extra_note != null) 2 else 0;
    const r = centeredRect(win, 64, @intCast(body.len + 5 + extra_h), 78);
    if (r.w < 18 or r.h < 6) return;
    if (!th.mono) w.dimBackdrop(win, r.x, r.y, r.w, r.h);

    const card = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.w, .height = r.h });
    const inner = w.drawPanel(card, title, null, border_fg, .{ .fg = border_fg, .bg = th.bg_elevated, .bold = true }, th.bg_elevated, bk);
    if (inner.width < 6 or inner.height < 4) return;

    var all: std.ArrayList(w.RichLine) = .empty;
    try all.appendSlice(arena, body);
    try all.append(arena, .{ .segments = &.{} });
    try all.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = cmd_line, .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } },
    }) });
    if (extra_note) |note| {
        try all.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = note, .style = .{ .fg = th.warn, .bg = th.bg_elevated } },
        }) });
    }

    const body_win = inner.child(.{ .x_off = 1, .y_off = 0, .width = inner.width -| 2, .height = inner.height -| 2 });
    _ = w.drawWrappedLines(body_win, all.items, 0, th.bg_elevated);

    // Action buttons row
    const by = inner.height - 1;
    var bx: u16 = 1;
    bx = w.drawPill(inner, bx, by, "Y / Enter Confirm", .{ .fg = th.text_on_accent, .bg = border_fg, .bold = true }) +| 2;
    _ = w.drawPill(inner, bx, by, "N / Esc Cancel", .{ .fg = th.text_primary, .bg = th.bg_chip });
}

fn drawConfirmInstall(arena: std.mem.Allocator, win: w.Window, pkg: model.Package, _: *const App, th: Theme, bk: w.BorderKind) !void {
    const body = [_]w.RichLine{.{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = "Install ", .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
        .{ .text = try std.fmt.allocPrint(arena, "{s}/{s} {s}", .{ pkg.repo, pkg.name, pkg.version }), .style = .{ .fg = th.ok, .bg = th.bg_elevated, .bold = true } },
        .{ .text = " ?", .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
    }) }};
    const cmd = if (std.mem.eql(u8, pkg.repo, "aur"))
        "AUR PKGBUILD will be displayed for review before makepkg -si."
    else if (std.mem.eql(u8, pkg.repo, "flatpak"))
        try std.fmt.allocPrint(arena, "Will run: flatpak install {s}", .{pkg.name})
    else
        try std.fmt.allocPrint(arena, "Will run: sudo pacman -S --needed {s} [may prompt password]", .{pkg.name});
    try drawConfirmCard(arena, win, " Confirm Install ", th.ok, &body, cmd, null, th, bk);
}

fn drawConfirmUpgradeOne(arena: std.mem.Allocator, win: w.Window, pkg: model.Package, old_ver: []const u8, _: *const App, th: Theme, bk: w.BorderKind) !void {
    const body = [_]w.RichLine{.{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = "Upgrade ", .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
        .{ .text = try std.fmt.allocPrint(arena, "{s}/{s}  {s} → {s}", .{ pkg.repo, pkg.name, old_ver, pkg.version }), .style = .{ .fg = th.accent_alt, .bg = th.bg_elevated, .bold = true } },
    }) }};
    const cmd = if (std.mem.eql(u8, pkg.repo, "aur"))
        "AUR PKGBUILD will be displayed before rebuild."
    else if (std.mem.eql(u8, pkg.repo, "flatpak"))
        try std.fmt.allocPrint(arena, "Will run: flatpak update {s}", .{pkg.name})
    else
        try std.fmt.allocPrint(arena, "Will run: sudo pacman -S {s} [may prompt password]", .{pkg.name});
    try drawConfirmCard(arena, win, " Confirm Upgrade ", th.accent, &body, cmd, null, th, bk);
}

fn drawConfirmRemove(arena: std.mem.Allocator, win: w.Window, pkg: model.Package, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const body = [_]w.RichLine{.{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = "Remove ", .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
        .{ .text = try std.fmt.allocPrint(arena, "{s}/{s} {s}", .{ pkg.repo, pkg.name, pkg.version }), .style = .{ .fg = th.danger, .bg = th.bg_elevated, .bold = true } },
        .{ .text = " ?", .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
    }) }};
    const flag = app.config.removeFlagArg();
    const cmd = if (std.mem.eql(u8, pkg.repo, "flatpak"))
        (if (app.config.flatpakNoconfirm(app.environ_map))
            try std.fmt.allocPrint(arena, "Will run: flatpak uninstall {s} -y", .{pkg.name})
        else
            try std.fmt.allocPrint(arena, "Will run: flatpak uninstall {s}", .{pkg.name}))
    else if (app.config.removeNoconfirm(app.environ_map))
        try std.fmt.allocPrint(arena, "Will run: sudo pacman {s} {s} --noconfirm", .{ flag, pkg.name })
    else
        try std.fmt.allocPrint(arena, "Will run: sudo pacman {s} {s} [may prompt password]", .{ flag, pkg.name });
    try drawConfirmCard(arena, win, " Confirm Remove ", th.border_danger, &body, cmd, "Check Required By (i) before removing libraries.", th, bk);
}

fn drawConfirmRefresh(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const body = [_]w.RichLine{.{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = "Refresh pacman sync databases?", .style = .{ .fg = th.text_bright, .bg = th.bg_elevated, .bold = true } },
    }) }};
    const cmd = if (app.config.refreshNoconfirm(app.environ_map))
        "Will run: sudo pacman -Sy --noconfirm"
    else
        "Will run: sudo pacman -Sy [may prompt password]";
    try drawConfirmCard(arena, win, " Confirm Refresh ", th.accent, &body, cmd, null, th, bk);
}

fn drawConfirmUpgradeAll(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) !void {
    var body: std.ArrayList(w.RichLine) = .empty;
    try body.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = "Upgrade full system (pacman + Flatpak)?", .style = .{ .fg = th.text_bright, .bg = th.bg_elevated, .bold = true } },
    }) });
    const note: ?[]const u8 = if (app.upgrade_warn) |uw|
        try std.fmt.allocPrint(arena, "Arch news warning: {s}", .{uw})
    else if (app.news_checking)
        "Checking Arch Linux news for manual interventions..."
    else
        null;
    const pac_nc = app.config.upgradeNoconfirm(app.environ_map);
    const fp_nc = app.config.flatpakNoconfirm(app.environ_map);
    const cmd = try std.fmt.allocPrint(
        arena,
        "Will run: sudo pacman -Syu{s} + flatpak update{s}",
        .{ if (pac_nc) " --noconfirm" else "", if (fp_nc) " -y" else "" },
    );
    try drawConfirmCard(arena, win, " Confirm Full Upgrade ", th.warn, body.items, cmd, note, th, bk);
}

fn drawConfirmClean(arena: std.mem.Allocator, win: w.Window, files: usize, bytes: u64, flatpak: bool, clones: clean.ClonePlan, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const size = try stats.humanBytes(arena, bytes);
    const csize = try stats.humanBytes(arena, clones.bytes);
    var body: std.ArrayList(w.RichLine) = .empty;
    try body.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
        .{ .text = "Clean ", .style = .{ .fg = th.text_primary, .bg = th.bg_elevated } },
        .{ .text = try std.fmt.allocPrint(arena, "{d} cached files ({s})", .{ files, size }), .style = .{ .fg = th.ok, .bg = th.bg_elevated, .bold = true } },
    }) });
    if (clones.dirs > 0) {
        try body.append(arena, .{ .segments = try arena.dupe(w.Segment, &.{
            .{ .text = try std.fmt.allocPrint(arena, "+ {d} stale AUR clone dirs ({s}, {d}+ days)", .{ clones.dirs, csize, clones.days }), .style = .{ .fg = th.ok, .bg = th.bg_elevated } },
        }) });
    }
    const keep = @max(app.config.behavior.clean_keep, 1);
    const cmd = if (flatpak)
        try std.fmt.allocPrint(arena, "Will run: sudo paccache -r -k{d} + flatpak uninstall --unused", .{keep})
    else if (app.config.cleanNoconfirm(app.environ_map))
        try std.fmt.allocPrint(arena, "Will run: sudo paccache -r -k{d} --noconfirm", .{keep})
    else
        try std.fmt.allocPrint(arena, "Will run: sudo paccache -r -k{d} [may prompt password]", .{keep});
    try drawConfirmCard(arena, win, " Confirm Cache Clean ", th.accent, body.items, cmd, null, th, bk);
}

fn drawCommandPalette(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const pal_state = switch (app.popup) {
        .command_palette => |p| p,
        else => return,
    };
    const cmds = try keys.paletteCommands(arena, pal_state.query.items);
    const r = centeredRect(win, 66, @intCast(@min(@max(cmds.items.len, 1) + 4, 18)), 78);
    if (r.w < 18 or r.h < 5) return;
    if (!th.mono) w.dimBackdrop(win, r.x, r.y, r.w, r.h);

    const card = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.w, .height = r.h });
    const inner = w.drawPanel(card, " Command Palette ", " Enter run · Esc close ", th.border_accent, .{ .fg = th.border_accent, .bg = th.bg_elevated, .bold = true }, th.bg_elevated, bk);
    if (inner.width < 6 or inner.height < 2) return;

    // Pinned query bar at row 0
    w.fillRow(inner, 0, .{ .bg = th.bg_chip });
    const prompt = if (vx_ui.useAscii(app)) "> " else "❯ ";
    _ = inner.printSegment(.{ .text = prompt, .style = .{ .fg = th.accent, .bg = th.bg_chip, .bold = true } }, .{ .col_offset = 1, .row_offset = 0, .wrap = .none });
    const qval = pal_state.query.items;
    const avail_q: usize = @intCast(inner.width -| 5);
    const qdisp = try w.tailText(arena, qval, avail_q);
    _ = inner.printSegment(.{ .text = qdisp, .style = .{ .fg = th.text_bright, .bg = th.bg_chip } }, .{ .col_offset = 3, .row_offset = 0, .wrap = .none });
    const cur_off = w.tailCursorCol(w.gwidth(qval), w.gwidth(qdisp), w.gwidth(qval), avail_q);
    inner.showCursor(@min(3 + cur_off, inner.width -| 1), 0);

    if (inner.height <= 1) return;
    const list_win = inner.child(.{ .x_off = 0, .y_off = 1, .width = inner.width, .height = inner.height - 1 });
    if (cmds.items.len == 0) {
        _ = list_win.printSegment(.{ .text = "No matching command — Esc closes", .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } }, .{ .col_offset = 1, .row_offset = 0, .wrap = .none });
        return;
    }

    const total = cmds.items.len;
    const view_h = list_win.height;
    const sel = @min(pal_state.selected, total - 1);
    const offset = if (sel >= view_h) sel + 1 - view_h else 0;
    const show_sb = total > view_h and list_win.width >= 10;
    const cw = if (show_sb) list_win.width - 1 else list_win.width;

    var y: u16 = 0;
    var i = offset;
    while (i < total and y < view_h) : (i += 1) {
        const cmd = cmds.items[i];
        const is_sel = i == sel;
        const bg = if (is_sel) th.bg_highlight else th.bg_elevated;
        w.fillRow(list_win.child(.{ .x_off = 0, .y_off = y, .width = cw, .height = 1 }), 0, .{ .bg = bg, .reverse = is_sel and th.mono });
        const mark = if (is_sel) (if (vx_ui.useAscii(app)) ">" else "▎") else " ";
        _ = list_win.printSegment(.{ .text = mark, .style = .{ .fg = th.accent, .bg = bg, .bold = true } }, .{ .col_offset = 0, .row_offset = y, .wrap = .none });
        _ = list_win.printSegment(.{
            .text = cmd.label,
            .style = if (is_sel) th.selectedStyle() else .{ .fg = th.text_primary, .bg = bg },
        }, .{ .col_offset = 2, .row_offset = y, .wrap = .none });
        // Right-aligned keycap
        const kw: u16 = @intCast(@min(w.gwidth(cmd.keys) + 2, cw));
        if (cw > kw + 2) {
            _ = w.drawPill(list_win, cw - 1 - kw, y, cmd.keys, th.keycapStyle());
        }
        y += 1;
    }
    if (show_sb) w.drawScrollbar(list_win, offset, total, view_h, th, th.bg_elevated);
}

fn editHint(arena: std.mem.Allocator, meta: *const catalog.SettingMeta) ![]const u8 {
    if (validate_mod.numericClamp(meta.key)) |c| {
        return try std.fmt.allocPrint(arena, "range {d}..={d} · Enter applies · Esc cancels", .{ c.min, c.max });
    }
    return switch (meta.kind) {
        .@"enum" => |vals| blk: {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, "Enter cycles: ");
            for (vals, 0..) |v, i| {
                if (i > 0) try out.appendSlice(arena, " | ");
                try out.appendSlice(arena, v.name);
            }
            break :blk out.items;
        },
        .pair_u16 => "cols,rows (e.g. 70,24) · Enter applies",
        .style => "style words (e.g. 'black on cyan bold') · Enter applies",
        .opt_text => "blank = unset · Enter applies · Esc cancels",
        .bool => "Space toggles boolean",
        else => "type value · Enter applies · Esc cancels",
    };
}

pub fn drawSettingsStudio(arena: std.mem.Allocator, win: w.Window, app: *const App, th: Theme, bk: w.BorderKind) !void {
    const s = if (app.settings) |*m| m else return;
    const pw: u16 = @min(@max((@as(u32, win.width) * 94) / 100, @min(@as(u16, 56), win.width)), @min(@as(u16, 110), win.width));
    const ph: u16 = @min(@max((@as(u32, win.height) * 90) / 100, @min(@as(u16, 12), win.height)), @min(@as(u16, 40), win.height));
    const px = (win.width -| pw) / 2;
    const py = (win.height -| ph) / 2;
    if (!th.mono) w.dimBackdrop(win, px, py, pw, ph);

    const card = win.child(.{ .x_off = px, .y_off = py, .width = pw, .height = ph });
    const count = s.dirtyCount();
    const title = if (count > 0)
        try std.fmt.allocPrint(arena, " Settings Studio *{d} ", .{count})
    else
        " Settings Studio ";
    const inner = w.drawPanel(card, title, " / filter · s save · e $EDITOR · Esc close ", th.border_accent, .{ .fg = th.border_accent, .bg = th.bg_elevated, .bold = true }, th.bg_elevated, bk);
    if (inner.width < 30 or inner.height < 6) return;

    const show_rail = inner.width >= 62;
    const show_origin = inner.width >= 60;
    const show_apply = inner.width >= 76;
    const compact_h = inner.height < 18;

    const footer_h: u16 = 2;
    const preview_h: u16 = if (compact_h) 0 else 1;
    const top_h = inner.height -| (footer_h + preview_h);
    const rail_w: u16 = if (show_rail) 21 else 0;
    const entries_w = inner.width -| rail_w;

    const entries_win = inner.child(.{ .x_off = 0, .y_off = 0, .width = entries_w, .height = top_h });
    const ids = try s.visible(arena);

    const key_col: usize = if (entries_w >= 54) 24 else 16;
    const val_col: usize = 12;

    if (ids.items.len > 0 and top_h > 0) {
        const total = ids.items.len;
        const sel = @min(s.selection, total - 1);
        const offset = if (sel >= top_h) sel + 1 - top_h else 0;
        const show_sb = total > top_h and entries_w >= 12;
        const cw = if (show_sb) entries_w - 1 else entries_w;

        var y: u16 = 0;
        var pos = offset;
        while (pos < total and y < top_h) : (pos += 1) {
            const row = &s.rows.items[ids.items[pos]];
            const meta = row.meta;
            const is_sel = pos == sel;
            const bg = if (is_sel) th.bg_highlight else th.bg_elevated;
            w.fillRow(entries_win.child(.{ .x_off = 0, .y_off = y, .width = cw, .height = 1 }), 0, .{ .bg = bg, .reverse = is_sel and th.mono });

            const bar = if (is_sel) (if (vx_ui.useAscii(app)) ">" else "▎") else " ";
            _ = entries_win.printSegment(.{ .text = bar, .style = .{ .fg = th.accent, .bg = bg, .bold = true } }, .{ .col_offset = 0, .row_offset = y, .wrap = .none });

            const k_fg = switch (meta.danger) {
                .danger => th.danger,
                .caution => th.warn,
                .none => if (is_sel) th.text_bright else th.text_primary,
            };
            const kfit = try w.fitText(arena, meta.key, key_col);
            var cx = entries_win.printSegment(.{ .text = kfit, .style = .{ .fg = k_fg, .bg = bg, .bold = is_sel } }, .{ .col_offset = 2, .row_offset = y, .wrap = .none }).col +| 1;

            const cur = row.currentValue();
            const vraw = if (meta.kind == .bool)
                (if (std.mem.eql(u8, cur, "true")) "[true]" else "[false]")
            else
                cur;
            const vfit = try w.fitText(arena, vraw, val_col);
            const v_st: w.Style = if (row.err != null)
                .{ .fg = th.danger, .bg = bg, .bold = true }
            else if (row.isChanged())
                .{ .fg = th.text_on_accent, .bg = th.warn, .bold = true }
            else if (meta.kind == .bool and std.mem.eql(u8, cur, "true"))
                .{ .fg = th.ok, .bg = bg, .bold = true }
            else
                .{ .fg = th.accent_alt, .bg = bg };
            cx = entries_win.printSegment(.{ .text = vfit, .style = v_st }, .{ .col_offset = cx, .row_offset = y, .wrap = .none }).col +| 1;

            if (show_origin and cx + 8 < cw) {
                const orig_txt = try std.fmt.allocPrint(arena, "[{s}]{s}", .{ row.origin.asLabel(), if (row.isChanged()) "*" else "" });
                const orig_fg = switch (row.origin) {
                    .user_file => th.accent,
                    .project_file => th.warn,
                    else => th.text_muted,
                };
                cx = entries_win.printSegment(.{ .text = orig_txt, .style = .{ .fg = orig_fg, .bg = bg } }, .{ .col_offset = cx, .row_offset = y, .wrap = .none }).col +| 1;
            }
            if (show_apply and !std.mem.eql(u8, meta.apply.asStr(), "immediate") and cx + 8 < cw) {
                _ = entries_win.printSegment(.{ .text = meta.apply.asStr(), .style = .{ .fg = th.text_muted, .bg = bg } }, .{ .col_offset = cx, .row_offset = y, .wrap = .none });
            }
            y += 1;
        }
        if (show_sb) w.drawScrollbar(entries_win, offset, total, top_h, th, th.bg_elevated);
    }

    // Deduplicated Categories Rail
    if (show_rail) {
        const rail_win = inner.child(.{ .x_off = entries_w, .y_off = 0, .width = rail_w, .height = top_h });
        const rail_inner = w.drawPanel(rail_win, " Categories ", null, th.border_idle, .{ .fg = th.accent, .bg = th.bg_panel, .bold = true }, th.bg_panel, bk);
        var gy: u16 = 0;
        for (s.groups.items, 0..) |grp, gi| {
            if (gy >= rail_inner.height) break;
            const is_cur = gi == s.rail_sel;
            const bg = if (is_cur) th.bg_highlight else th.bg_panel;
            w.fillRow(rail_inner, gy, .{ .bg = bg, .reverse = is_cur and th.mono });
            const lbl = try w.fitText(arena, grp.asLabel(), rail_inner.width -| 2);
            _ = rail_inner.printSegment(.{
                .text = lbl,
                .style = if (is_cur) th.selectedStyle() else .{ .fg = th.text_muted, .bg = bg },
            }, .{ .col_offset = 1, .row_offset = gy, .wrap = .none });
            gy += 1;
        }
    }

    // Live theme preview strip
    if (!compact_h) {
        const pwin = inner.child(.{ .x_off = 0, .y_off = top_h, .width = inner.width, .height = 1 });
        w.fillRow(pwin, 0, .{ .bg = th.bg_panel });
        var px2: u16 = 1;
        px2 = pwin.printSegment(.{ .text = th.preset.label(), .style = .{ .fg = th.accent, .bg = th.bg_panel, .bold = true } }, .{ .col_offset = px2, .row_offset = 0, .wrap = .none }).col +| 2;
        px2 = w.drawPill(pwin, px2, 0, "CORE", th.pill_core.style()) +| 1;
        px2 = w.drawPill(pwin, px2, 0, "EXTRA", th.pill_extra.style()) +| 1;
        px2 = w.drawPill(pwin, px2, 0, "AUR", th.pill_aur.style()) +| 1;
        px2 = w.drawPill(pwin, px2, 0, "FLTPK", th.pill_flatpak.style()) +| 1;
        _ = w.drawPill(pwin, px2, 0, "CACHY", th.pill_cachyos.style());
    }

    // 2-line Detail / Editor / Filter Footer
    const dwin = inner.child(.{ .x_off = 0, .y_off = top_h + preview_h, .width = inner.width, .height = footer_h });
    w.fillRow(dwin, 0, .{ .bg = th.bg_chip });
    w.fillRow(dwin, 1, .{ .bg = th.bg_elevated });

    if (s.editor) |*ed| {
        const idx = @min(ed.row, s.rows.items.len -| 1);
        const row = &s.rows.items[idx];
        const prefix = try std.fmt.allocPrint(arena, " {s}> ", .{row.meta.key});
        const pref_w: u16 = @intCast(w.gwidth(prefix));
        const avail: usize = @intCast(dwin.width -| (pref_w + 2));
        const txt = ed.buf.value();
        const disp = try w.tailText(arena, txt, avail);
        _ = dwin.print(&.{
            .{ .text = prefix, .style = .{ .fg = th.accent, .bg = th.bg_chip, .bold = true } },
            .{ .text = disp, .style = .{ .fg = th.text_bright, .bg = th.bg_chip } },
        }, .{ .col_offset = 0, .row_offset = 0, .wrap = .none });
        const cur_off = w.tailCursorCol(w.gwidth(txt), w.gwidth(disp), ed.buf.visualCursor(), avail);
        dwin.showCursor(@min(pref_w + cur_off, dwin.width -| 1), 0);

        const l2 = if (row.err) |e| e else try editHint(arena, row.meta);
        const l2_st: w.Style = if (row.err != null) .{ .fg = th.danger, .bg = th.bg_elevated, .bold = true } else .{ .fg = th.text_muted, .bg = th.bg_elevated };
        _ = dwin.printSegment(.{ .text = l2, .style = l2_st }, .{ .col_offset = 1, .row_offset = 1, .wrap = .none });
    } else if (s.filter_focus) {
        const prefix = " filter> ";
        const pref_w: u16 = @intCast(w.gwidth(prefix));
        const avail: usize = @intCast(dwin.width -| (pref_w + 2));
        const txt = s.filter.value();
        const disp = try w.tailText(arena, txt, avail);
        _ = dwin.print(&.{
            .{ .text = prefix, .style = .{ .fg = th.accent, .bg = th.bg_chip, .bold = true } },
            .{ .text = disp, .style = .{ .fg = th.text_bright, .bg = th.bg_chip } },
        }, .{ .col_offset = 0, .row_offset = 0, .wrap = .none });
        const cur_off = w.tailCursorCol(w.gwidth(txt), w.gwidth(disp), s.filter.visualCursor(), avail);
        dwin.showCursor(@min(pref_w + cur_off, dwin.width -| 1), 0);
        const l2 = try std.fmt.allocPrint(arena, "{d}/{d} keys — Enter leaves filter · Esc clears", .{ ids.items.len, s.rows.items.len });
        _ = dwin.printSegment(.{ .text = l2, .style = .{ .fg = th.text_muted, .bg = th.bg_elevated } }, .{ .col_offset = 1, .row_offset = 1, .wrap = .none });
    } else if (s.selection < ids.items.len) {
        const row = &s.rows.items[ids.items[s.selection]];
        const meta = row.meta;
        _ = dwin.print(&.{
            .{ .text = " ", .style = .{ .bg = th.bg_chip } },
            .{ .text = meta.key, .style = .{ .fg = th.accent, .bg = th.bg_chip, .bold = true } },
            .{ .text = try std.fmt.allocPrint(arena, "  [{s}]", .{row.origin.asLabel()}), .style = .{ .fg = th.text_muted, .bg = th.bg_chip } },
        }, .{ .col_offset = 0, .row_offset = 0, .wrap = .none });
        const l2 = if (row.err) |e| e else meta.desc;
        const l2_st: w.Style = if (row.err != null) .{ .fg = th.danger, .bg = th.bg_elevated, .bold = true } else .{ .fg = th.text_muted, .bg = th.bg_elevated };
        _ = dwin.printSegment(.{ .text = l2, .style = l2_st }, .{ .col_offset = 1, .row_offset = 1, .wrap = .none });
    }
}
