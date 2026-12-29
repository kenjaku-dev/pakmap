//! TUI Overlays: centered popups (Info, 6 Confirm dialogs, Help, Message, OpLog,
//! History, CommandPalette) with content-sized rects and scroll indicators.
//! Mirrors `src/tui/ui/overlays.rs` 1:1.
const std = @import("std");
const model = @import("../../model.zig");
const stats = @import("../../stats.zig");
const clean = @import("../../install/clean.zig");
const buffer = @import("../buffer.zig");
const Rect = buffer.Rect;
const Span = buffer.Span;
const Line = buffer.Line;
const style_mod = @import("../style.zig");
const Style = style_mod.Style;
const ThemeStyles = style_mod.ThemeStyles;
const keys = @import("../keys.zig");
const chrome = @import("chrome.zig");
const layout = @import("layout.zig");
const app_mod = @import("../app.zig");
const App = app_mod.App;

fn makeLine(arena: std.mem.Allocator, spans: []const Span) !Line {
    const dup = try arena.dupe(Span, spans);
    return .{ .spans = dup };
}

fn joinCap(arena: std.mem.Allocator, items: []const []const u8, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const n = @min(items.len, max);
    for (items[0..n], 0..) |it, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, it);
    }
    return out.items;
}

pub fn infoLines(arena: std.mem.Allocator, pkg: model.Package, pal: ThemeStyles) ![]Line {
    var lines: std.ArrayList(Line) = .empty;
    const lbl = pal.emphasized(pal.status_loading);

    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "Version: ", .style = lbl },
        .{ .content = pkg.version },
        .{ .content = try std.fmt.allocPrint(arena, "  Arch: {s}", .{pkg.arch orelse "-"}) },
    }));
    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "Repo: ", .style = lbl },
        .{ .content = pkg.repo },
        .{ .content = if (pkg.installed) "  [installed]" else "" },
    }));
    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "URL: ", .style = lbl },
        .{ .content = pkg.url orelse "-" },
    }));
    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "Desc: ", .style = lbl },
        .{ .content = pkg.description orelse "-" },
    }));
    try lines.append(arena, .{ .spans = &.{} });

    const maint = if (pkg.maintainer) |m| try std.fmt.allocPrint(arena, "  Maintainer: {s}", .{m}) else "";
    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "Votes: ", .style = pal.emphasized(pal.votes) },
        .{ .content = try std.fmt.allocPrint(arena, "{d}", .{pkg.votes orelse 0}) },
        .{ .content = try std.fmt.allocPrint(arena, "  Popularity: {d:.2}", .{pkg.popularity orelse 0.0}) },
        .{ .content = maint },
    }));

    const b_res = pkg.badges();
    var bjoin: std.ArrayList(u8) = .empty;
    for (b_res.items[0..b_res.len], 0..) |b, i| {
        if (i > 0) try bjoin.append(arena, ' ');
        try bjoin.appendSlice(arena, b);
    }
    try lines.append(arena, try makeLine(arena, &.{.{ .content = bjoin.items, .style = pal.out_of_date }}));

    const req_by = if (pkg.required_by) |rb|
        (if (rb.len > 0) try std.fmt.allocPrint(arena, "  Required by: {s}", .{try joinCap(arena, rb, 5)}) else "")
    else
        "";
    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "Reason: ", .style = lbl },
        .{ .content = pkg.reason orelse "-" },
        .{ .content = req_by },
    }));

    const deps = if (pkg.depends) |d| try joinCap(arena, d, 5) else "-";
    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "Depends: ", .style = lbl },
        .{ .content = deps },
    }));

    const optdeps = if (pkg.optdepends) |od| try joinCap(arena, od, 3) else "-";
    try lines.append(arena, try makeLine(arena, &.{
        .{ .content = "Optdepends: ", .style = lbl },
        .{ .content = optdeps },
    }));

    return lines.items;
}

const ScrollPopup = struct {
    lines: []Line,
    rect: Rect,
    content_h: u16,
    centered: bool,
};

fn buildScrollPopup(arena: std.mem.Allocator, app: *const App, area: Rect) !?ScrollPopup {
    const pal = app.palette();
    var lines_list: std.ArrayList(Line) = .empty;
    var pct_x: u16 = 70;
    var centered = false;

    switch (app.popup) {
        .info => |pkg| {
            const base = try infoLines(arena, pkg, pal);
            try lines_list.appendSlice(arena, base);
            try lines_list.append(arena, .{ .spans = &.{} });
            try lines_list.append(arena, try makeLine(arena, &.{.{ .content = "Press Esc/q/Enter to close", .style = pal.text_dim }}));
            pct_x = (app.config.tui.popup_info orelse [2]u16{ 70, 60 })[0];
        },
        .help => {
            const hl = try keys.helpLinesWith(arena, app.debug_note);
            for (hl.items) |l| {
                try lines_list.append(arena, try makeLine(arena, &.{.{ .content = l }}));
            }
            pct_x = (app.config.tui.popup_help orelse [2]u16{ 70, 60 })[0];
        },
        .message => |msg| {
            var it = std.mem.splitScalar(u8, msg, '\n');
            while (it.next()) |ln| {
                try lines_list.append(arena, try makeLine(arena, &.{.{ .content = ln }}));
            }
            pct_x = (app.config.tui.popup_message orelse [2]u16{ 60, 20 })[0];
            centered = true;
        },
        .op_log => {
            try lines_list.append(arena, try makeLine(arena, &.{.{ .content = " Operation log — memory only, last 20 ", .style = pal.text_dim }}));
            if (app.ops_log.items.len == 0) {
                try lines_list.append(arena, try makeLine(arena, &.{.{ .content = "No operations yet" }}));
            } else {
                var i = app.ops_log.items.len;
                while (i > 0) {
                    i -= 1;
                    const e = app.ops_log.items[i];
                    try lines_list.append(arena, try makeLine(arena, &.{
                        .{ .content = try std.fmt.allocPrint(arena, "{s} ", .{e.elapsed}), .style = pal.text_dim },
                        .{ .content = try layout.fit(arena, e.action, 12), .style = pal.installed },
                        .{ .content = try std.fmt.allocPrint(arena, "{s} — {s} ({s})", .{ e.target, e.result, e.duration }) },
                    }));
                }
            }
            pct_x = 80;
        },
        .history => |sel| {
            try lines_list.append(arena, try makeLine(arena, &.{.{ .content = " Query history — this session only ", .style = pal.text_dim }}));
            if (app.query_history.items.len == 0) {
                try lines_list.append(arena, try makeLine(arena, &.{.{ .content = "No searches yet" }}));
            }
            for (app.query_history.items, 0..) |q, i| {
                const mark = if (i == sel) chrome.glyph(app, .selected) else "  ";
                try lines_list.append(arena, try makeLine(arena, &.{.{
                    .content = try std.fmt.allocPrint(arena, "{s}{s}", .{ mark, q }),
                    .style = if (i == sel) pal.highlight else pal.text,
                }}));
            }
            try lines_list.append(arena, try makeLine(arena, &.{.{ .content = "Enter: rerun  d: delete  Esc: close" }}));
            pct_x = 70;
        },
        else => return null,
    }

    const inner_w = layout.popupWidth(pct_x, area) -| 2;
    const content_h = try buffer.wrappedLineCount(arena, lines_list.items, inner_w);
    const rect = layout.popupRectFit(pct_x, content_h, area);
    return .{
        .lines = lines_list.items,
        .rect = rect,
        .content_h = content_h,
        .centered = centered,
    };
}

pub const ScrollMetrics = struct {
    max_scroll: u16,
    page_rows: u16,
};

pub fn popupScrollMetrics(allocator: std.mem.Allocator, app: *const App, area: Rect) ScrollMetrics {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const sp = (buildScrollPopup(arena_state.allocator(), app, area) catch return .{ .max_scroll = 0, .page_rows = 0 }) orelse
        return .{ .max_scroll = 0, .page_rows = 0 };
    const inner_h = sp.rect.height -| 2;
    if (sp.content_h <= inner_h) return .{ .max_scroll = 0, .page_rows = inner_h };
    const body_h = inner_h -| 1;
    return .{ .max_scroll = sp.content_h -| body_h, .page_rows = body_h };
}

fn drawScrollable(
    arena: std.mem.Allocator,
    buf: *buffer.Buffer,
    app: *const App,
    area: Rect,
    title: []const u8,
    border_style: Style,
) !void {
    const pal = app.palette();
    const sp = (try buildScrollPopup(arena, app, area)) orelse return;
    if (!app.no_color) buf.dimOutside(sp.rect);
    buf.clearRect(sp.rect);
    const inner = buf.drawBlock(sp.rect, app.border_type, title, border_style, pal.popup_bg);

    const inner_h = sp.rect.height -| 2;
    const max_scroll: u16 = if (sp.content_h <= inner_h) 0 else sp.content_h -| (inner_h -| 1);
    const body_h: u16 = if (sp.content_h <= inner_h) inner_h else inner_h -| 1;
    const scroll = @min(app.popup_scroll, max_scroll);
    const align_mode: buffer.Alignment = if (sp.centered) .center else .left;

    if (max_scroll > 0 and inner.height > 1) {
        const body_rect: Rect = .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = @min(body_h, inner.height - 1) };
        try buf.drawParagraph(arena, body_rect, sp.lines, pal.text, align_mode, true, scroll);
        const page_rows = @max(body_rect.height, 1);
        const pages = @max((sp.content_h + page_rows - 1) / page_rows, 1);
        const page = scroll / page_rows + 1;
        const note = try std.fmt.allocPrint(
            arena,
            " {s} {d}/{d} {s} ",
            .{ chrome.glyph(app, .scroll_up), page, pages, chrome.glyph(app, .scroll_down) },
        );
        const n_spans = [_]Span{.{ .content = note, .style = pal.text_dim }};
        const n_lines = [_]Line{.{ .spans = &n_spans }};
        const row_rect: Rect = .{ .x = inner.x, .y = inner.y + body_rect.height, .width = inner.width, .height = 1 };
        try buf.drawParagraph(arena, row_rect, &n_lines, .default, .right, false, 0);
    } else {
        try buf.drawParagraph(arena, inner, sp.lines, pal.text, align_mode, true, scroll);
    }
}

pub fn drawInfoPopup(arena: std.mem.Allocator, buf: *buffer.Buffer, pkg: model.Package, area: Rect, app: *const App) !void {
    const title = try std.fmt.allocPrint(arena, " {s} / {s} ", .{ pkg.repo, pkg.name });
    try drawScrollable(arena, buf, app, area, title, app.palette().popup_title);
}

pub fn drawHelpPopup(arena: std.mem.Allocator, buf: *buffer.Buffer, area: Rect, app: *const App) !void {
    try drawScrollable(arena, buf, app, area, " Help (?) ", app.palette().popup_title);
}

pub fn drawMessagePopup(arena: std.mem.Allocator, buf: *buffer.Buffer, msg: []const u8, area: Rect, app: *const App) !void {
    const is_ok = std.mem.startsWith(u8, msg, "✓") or std.mem.startsWith(u8, msg, "+ ");
    const border = app.palette().messageBorder(is_ok);
    try drawScrollable(arena, buf, app, area, " Message ", border);
}

pub fn drawOpLogPopup(arena: std.mem.Allocator, buf: *buffer.Buffer, area: Rect, app: *const App) !void {
    try drawScrollable(arena, buf, app, area, " Operations log ", app.palette().popup_title);
}

pub fn drawHistoryPopup(arena: std.mem.Allocator, buf: *buffer.Buffer, area: Rect, app: *const App) !void {
    try drawScrollable(arena, buf, app, area, " Query history ", app.palette().popup_title);
}

fn drawConfirmDialog(
    arena: std.mem.Allocator,
    buf: *buffer.Buffer,
    app: *const App,
    area: Rect,
    title: []const u8,
    title_style: Style,
    body: []const Line,
    run: []const Line,
    compact: bool,
) !void {
    const pal = app.palette();
    const sz = app.config.tui.popup_confirm orelse [2]u16{ 60, 30 };
    const inner_w = layout.popupWidth(sz[0], area) -| 2;

    var text: std.ArrayList(Line) = .empty;
    try text.appendSlice(arena, body);
    try text.append(arena, .{ .spans = &.{} });
    try text.append(arena, try makeLine(arena, &.{
        .{ .content = "Y", .style = pal.installed },
        .{ .content = "/Enter = yes  " },
        .{ .content = "N/Esc", .style = pal.out_of_date },
        .{ .content = " = cancel" },
    }));
    if (!compact) try text.append(arena, .{ .spans = &.{} });
    try text.appendSlice(arena, run);

    const content_h = try buffer.wrappedLineCount(arena, text.items, inner_w);
    const popup_area = layout.popupRectFit(sz[0], content_h, area);
    if (!app.no_color) buf.dimOutside(popup_area);
    buf.clearRect(popup_area);
    const inner = buf.drawBlock(popup_area, app.border_type, title, title_style, pal.popup_bg);
    try buf.drawParagraph(arena, inner, text.items, .default, .center, true, 0);
}

pub fn drawConfirmPopup(arena: std.mem.Allocator, buf: *buffer.Buffer, pkg: model.Package, area: Rect, app: *const App) !void {
    const pal = app.palette();
    const body = [_]Line{try makeLine(arena, &.{
        .{ .content = "Install " },
        .{ .content = try std.fmt.allocPrint(arena, "{s}/{s} {s}", .{ pkg.repo, pkg.name, pkg.version }), .style = pal.installed },
        .{ .content = " ?" },
    })};
    const run_txt = if (std.mem.eql(u8, pkg.repo, "aur"))
        "AUR PKGBUILD will be shown before build."
    else
        try std.fmt.allocPrint(arena, "Will run: sudo pacman -S {s} [needs password]", .{pkg.name});
    const run = [_]Line{try makeLine(arena, &.{.{ .content = run_txt, .style = pal.text_dim }})};
    try drawConfirmDialog(arena, buf, app, area, " Confirm install ", pal.popup_title, &body, &run, false);
}

pub fn drawConfirmUpgradeOnePopup(
    arena: std.mem.Allocator,
    buf: *buffer.Buffer,
    pkg: model.Package,
    old_ver: []const u8,
    area: Rect,
    app: *const App,
) !void {
    const pal = app.palette();
    const body = [_]Line{try makeLine(arena, &.{
        .{ .content = "Upgrade " },
        .{ .content = try std.fmt.allocPrint(arena, "{s}/{s} {s} → {s}", .{ pkg.repo, pkg.name, old_ver, pkg.version }), .style = pal.installed },
        .{ .content = " ?" },
    })};
    const run_txt = if (std.mem.eql(u8, pkg.repo, "aur"))
        "AUR PKGBUILD will be shown before build."
    else if (std.mem.eql(u8, pkg.repo, "flatpak"))
        try std.fmt.allocPrint(arena, "Will run: flatpak update {s}", .{pkg.name})
    else
        try std.fmt.allocPrint(arena, "Will run: sudo pacman -S {s} [needs password]", .{pkg.name});
    const run = [_]Line{try makeLine(arena, &.{.{ .content = run_txt, .style = pal.text_dim }})};
    try drawConfirmDialog(arena, buf, app, area, " Confirm upgrade ", pal.popup_title, &body, &run, false);
}

pub fn drawConfirmRemovePopup(arena: std.mem.Allocator, buf: *buffer.Buffer, pkg: model.Package, area: Rect, app: *const App) !void {
    const pal = app.palette();
    const body = [_]Line{try makeLine(arena, &.{
        .{ .content = "Remove " },
        .{ .content = try std.fmt.allocPrint(arena, "{s}/{s} {s}", .{ pkg.repo, pkg.name, pkg.version }), .style = pal.out_of_date },
        .{ .content = " ?" },
    })};
    const flag = app.config.removeFlagArg();
    const line1 = if (std.mem.eql(u8, pkg.repo, "flatpak"))
        (if (app.config.flatpakNoconfirm(app.environ_map))
            try std.fmt.allocPrint(arena, "Will run: flatpak uninstall {s} -y", .{pkg.name})
        else
            try std.fmt.allocPrint(arena, "Will run: flatpak uninstall {s} [confirm in terminal]", .{pkg.name}))
    else if (app.config.removeNoconfirm(app.environ_map))
        try std.fmt.allocPrint(arena, "Will run: sudo pacman {s} {s} --noconfirm", .{ flag, pkg.name })
    else
        try std.fmt.allocPrint(arena, "Will run: sudo pacman {s} {s} [needs password]", .{ flag, pkg.name });
    const run = [_]Line{
        try makeLine(arena, &.{.{ .content = line1, .style = pal.text_dim }}),
        try makeLine(arena, &.{.{ .content = "Check Required By in info (i) before removing libs.", .style = pal.text_dim }}),
    };
    try drawConfirmDialog(arena, buf, app, area, " Confirm remove ", pal.dangerBorder(), &body, &run, false);
}

pub fn drawConfirmRefreshPopup(arena: std.mem.Allocator, buf: *buffer.Buffer, area: Rect, app: *const App) !void {
    const pal = app.palette();
    const body = [_]Line{try makeLine(arena, &.{.{ .content = "Refresh package databases?" }})};
    const line = if (app.config.refreshNoconfirm(app.environ_map))
        "Will run: sudo pacman -Sy --noconfirm"
    else
        "Will run: sudo pacman -Sy [needs password]";
    const run = [_]Line{try makeLine(arena, &.{.{ .content = line, .style = pal.text_dim }})};
    try drawConfirmDialog(arena, buf, app, area, " Confirm refresh ", pal.popup_title, &body, &run, false);
}

pub fn drawConfirmUpgradePopup(arena: std.mem.Allocator, buf: *buffer.Buffer, area: Rect, app: *const App) !void {
    const pal = app.palette();
    var body: std.ArrayList(Line) = .empty;
    try body.append(arena, try makeLine(arena, &.{.{ .content = "Upgrade full system?" }}));
    if (app.upgrade_warn) |w| {
        if (std.mem.trim(u8, w, " \t\r\n").len > 0) {
            try body.append(arena, .{ .spans = &.{} });
            try body.append(arena, try makeLine(arena, &.{.{
                .content = try std.fmt.allocPrint(arena, "Manual intervention? {s}", .{w}),
                .style = pal.out_of_date,
            }}));
        }
    } else if (app.news_checking) {
        try body.append(arena, .{ .spans = &.{} });
        try body.append(arena, try makeLine(arena, &.{.{
            .content = "Checking Arch news...",
            .style = pal.text_dim,
        }}));
    }
    const pac_nc = app.config.upgradeNoconfirm(app.environ_map);
    const fp_nc = app.config.flatpakNoconfirm(app.environ_map);
    const line = try std.fmt.allocPrint(
        arena,
        "Will run: sudo pacman -Syu{s} + flatpak update{s}{s}",
        .{
            if (pac_nc) " --noconfirm" else "",
            if (fp_nc) " -y" else "",
            if (pac_nc or fp_nc) "" else " [needs password]",
        },
    );
    const run = [_]Line{try makeLine(arena, &.{.{ .content = line, .style = pal.text_dim }})};
    try drawConfirmDialog(arena, buf, app, area, " Confirm upgrade ", pal.popup_title, body.items, &run, false);
}

pub fn drawConfirmCleanPopup(
    arena: std.mem.Allocator,
    buf: *buffer.Buffer,
    files: usize,
    bytes: u64,
    flatpak: bool,
    clones: clean.ClonePlan,
    area: Rect,
    app: *const App,
) !void {
    const pal = app.palette();
    const size = try stats.humanBytes(arena, bytes);
    const csize = try stats.humanBytes(arena, clones.bytes);
    var body: std.ArrayList(Line) = .empty;
    if (files > 0 or clones.dirs == 0) {
        try body.append(arena, try makeLine(arena, &.{
            .{ .content = "Remove " },
            .{ .content = try std.fmt.allocPrint(arena, "{d} cached files ({s})", .{ files, size }), .style = pal.installed },
            .{ .content = " ?" },
        }));
    }
    if (clones.dirs > 0) {
        const q = if (files == 0) " ?" else "";
        try body.append(arena, try makeLine(arena, &.{
            .{ .content = "+ " },
            .{ .content = try std.fmt.allocPrint(arena, "{d} AUR clone dirs ({s}), {d}+ days old{s}", .{ clones.dirs, csize, clones.days, q }), .style = pal.installed },
        }));
    }
    const keep = @max(app.config.behavior.clean_keep, 1);
    const line = if (flatpak)
        try std.fmt.allocPrint(arena, "Will run: paccache -r -k{d} + flatpak --unused", .{keep})
    else if (app.config.cleanNoconfirm(app.environ_map))
        try std.fmt.allocPrint(arena, "Will run: sudo paccache -r -k{d} --noconfirm", .{keep})
    else
        try std.fmt.allocPrint(arena, "Will run: sudo paccache -r -k{d} [needs password]", .{keep});
    const run = [_]Line{try makeLine(arena, &.{.{ .content = line, .style = pal.text_dim }})};
    try drawConfirmDialog(arena, buf, app, area, " Confirm clean ", pal.popup_title, body.items, &run, clones.dirs > 0);
}

pub fn drawCommandPalette(arena: std.mem.Allocator, buf: *buffer.Buffer, area: Rect, app: *const App) !void {
    const pal_state = switch (app.popup) {
        .command_palette => |p| p,
        else => return,
    };
    const pal = app.palette();
    const cmds = try keys.paletteCommands(arena, pal_state.query.items);

    const content_rows: u16 = @intCast(@max(cmds.items.len, 1) + 1);
    const rect = layout.popupRectFit(70, content_rows, area);
    if (!app.no_color) buf.dimOutside(rect);
    buf.clearRect(rect);
    const inner = buf.drawBlock(rect, app.border_type, " Command palette ", pal.popup_title, pal.popup_bg);
    if (inner.width == 0 or inner.height == 0) return;

    // Pinned query prompt line on top (never scrolled off-screen)
    const prompt_prefix = "> ";
    const avail_q: usize = @intCast(inner.width -| 3);
    const q_val = pal_state.query.items;
    const q_disp = try layout.tail(arena, q_val, avail_q);
    const prompt_lines = [_]Line{try makeLine(arena, &.{
        .{ .content = prompt_prefix, .style = pal.text_dim },
        .{ .content = q_disp, .style = pal.text },
    })};
    const prompt_rect: Rect = .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = 1 };
    try buf.drawParagraph(arena, prompt_rect, &prompt_lines, pal.text, .left, false, 0);

    const cur_vis = layout.tailCursorOffset(buffer.displayWidth(q_val), buffer.displayWidth(q_disp), buffer.displayWidth(q_val), avail_q);
    const cur_x = @min(inner.x + 2 + @as(u16, @intCast(cur_vis)), inner.right() -| 1);
    buf.setCursor(cur_x, inner.y);

    if (inner.height <= 1) return;
    const list_rect: Rect = .{ .x = inner.x, .y = inner.y + 1, .width = inner.width, .height = inner.height - 1 };

    if (cmds.items.len == 0) {
        const empty_lines = [_]Line{try makeLine(arena, &.{.{ .content = "No command matches — Esc closes", .style = pal.text_dim }})};
        try buf.drawParagraph(arena, list_rect, &empty_lines, pal.text_dim, .left, true, 0);
        return;
    }

    const label_w: usize = @min(@as(usize, 32), @as(usize, list_rect.width) -| 12);
    const items = try arena.alloc([]const Line, cmds.items.len);
    for (cmds.items, 0..) |cmd, i| {
        const ls = try arena.alloc(Line, 1);
        ls[0] = try makeLine(arena, &.{
            .{ .content = try layout.fit(arena, cmd.label, label_w), .style = pal.text },
            .{ .content = " ", .style = pal.text_dim },
            .{ .content = cmd.keys, .style = pal.text_dim },
        });
        items[i] = ls;
    }
    var state: buffer.ListState = .{ .selected_idx = @min(pal_state.selected, cmds.items.len - 1) };
    buf.drawList(list_rect, items, &state, pal.popup_bg, pal.highlight, chrome.glyph(app, .selected));
}
