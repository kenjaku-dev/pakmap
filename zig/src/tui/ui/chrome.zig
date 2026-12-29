//! TUI Chrome: tab strip, status/staged-legs strip, inline filter line,
//! width-aware help footer, and responsive-floor warning.
//! Mirrors `src/tui/ui/chrome.rs` 1:1.
const std = @import("std");
const buffer = @import("../buffer.zig");
const Rect = buffer.Rect;
const Span = buffer.Span;
const Line = buffer.Line;
const style_mod = @import("../style.zig");
const ThemeStyles = style_mod.ThemeStyles;
const keys = @import("../keys.zig");
const layout = @import("layout.zig");
const app_mod = @import("../app.zig");
const App = app_mod.App;

pub const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
pub const ascii_spinner_frames = [_][]const u8{ "|", "/", "-", "\\" };

pub const Glyph = enum {
    success,
    warn,
    err,
    busy,
    scroll_up,
    scroll_down,
    selected,
};

pub fn asciiIcons(icons: []const u8, no_color: bool, term_env: []const u8, lc_all: []const u8) bool {
    const t = std.mem.trim(u8, icons, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "ascii")) return true;
    if (std.ascii.eqlIgnoreCase(t, "unicode")) return false;
    return no_color or
        std.mem.eql(u8, term_env, "linux") or
        std.mem.eql(u8, lc_all, "C") or
        std.mem.eql(u8, lc_all, "POSIX");
}

pub fn useAscii(app: *const App) bool {
    const term_env = if (app.environ_map) |env|
        (env.get("TERM") orelse "")
    else if (std.c.getenv("TERM")) |p|
        std.mem.span(p)
    else
        "";
    const lc_all = if (app.environ_map) |env|
        (env.get("LC_ALL") orelse "")
    else if (std.c.getenv("LC_ALL")) |p|
        std.mem.span(p)
    else
        "";
    return asciiIcons(app.config.tui.icons, app.no_color, term_env, lc_all);
}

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
        .busy => "⏳",
        .scroll_up => "▲",
        .scroll_down => "▼",
        .selected => "▸ ",
    };
}

fn pickSpinner(app: *const App, elapsed_ms: u64) []const u8 {
    const step: usize = @intCast(elapsed_ms / 240);
    if (useAscii(app)) {
        return ascii_spinner_frames[step % ascii_spinner_frames.len];
    }
    return spinner_frames[step % spinner_frames.len];
}

pub fn legsStatusText(
    arena: std.mem.Allocator,
    legs: *const app_mod.StagedLegs,
    spinner: []const u8,
    mode: keys.Mode,
    err_glyph: []const u8,
) ![]u8 {
    const labels = [3][]const u8{ "repo", "aur", "flatpak" };
    var parts: std.ArrayList(u8) = .empty;
    var first = true;
    for (0..3) |i| {
        if (!legs.planned[i]) continue;
        if (!first) try parts.appendSlice(arena, " · ");
        first = false;
        if (legs.legs[i].arrived) {
            if (legs.legs[i].err != null) {
                try parts.appendSlice(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ labels[i], err_glyph }));
            } else {
                try parts.appendSlice(arena, try std.fmt.allocPrint(arena, "{s} {d}", .{ labels[i], legs.legs[i].count }));
            }
        } else {
            try parts.appendSlice(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ labels[i], spinner }));
        }
    }
    if (mode == .updates) {
        return try std.fmt.allocPrint(arena, "Checking for updates — {s}…", .{parts.items});
    }
    return try std.fmt.allocPrint(arena, "Searching for '{s}' — {s}…", .{ legs.query, parts.items });
}

pub fn drawFloorWarning(
    arena: std.mem.Allocator,
    buf: *buffer.Buffer,
    area: Rect,
    pal: ThemeStyles,
    fw: u16,
    fh: u16,
) !void {
    const inner = buf.drawBlock(area, .plain, " pakmap ", pal.border_error, .default);
    const msg = try std.fmt.allocPrint(
        arena,
        "Terminal too small — need ≥{d}×{d}; resize or lower tui.floor_width/height to render",
        .{ fw, fh },
    );
    const spans = [_]Span{.{ .content = msg, .style = pal.border_error }};
    const lines = [_]Line{.{ .spans = &spans }};
    try buf.drawParagraph(arena, inner, &lines, pal.border_error, .center, true, 0);
}

pub fn drawTabs(buf: *buffer.Buffer, app: *const App, area: Rect) void {
    const pal = app.palette();
    const ascii = useAscii(app);
    const titles_ascii = [_][]const u8{ "[1]Search", "[2]Installed", "[3]Updates" };
    const titles_uni = [_][]const u8{ "🔍 Search (install)", "🗑 Installed (remove)", "⬆ Updates" };
    const titles: []const []const u8 = if (ascii) &titles_ascii else &titles_uni;
    const divider: []const u8 = if (ascii) "|" else " │ ";
    buf.drawTabs(area, titles, app.mode.tabIndex(), pal.tab_normal, pal.tab_selected, divider);
}

pub fn drawStatus(arena: std.mem.Allocator, buf: *buffer.Buffer, app: *const App, area: Rect) !void {
    const pal = app.palette();
    const text: []const u8 = if (app.legs) |*legs| blk: {
        const elapsed_ms = app.elapsedMsSince(legs.started_ns);
        break :blk try legsStatusText(arena, legs, pickSpinner(app, elapsed_ms), app.mode, glyph(app, .err));
    } else app.status.items;

    const st = switch (app.status_kind) {
        .success => pal.status_success,
        .warn => pal.status_warn,
        .err => pal.status_error,
        .info => if (app.is_loading) pal.status_loading else pal.status_idle,
    };
    const spans = [_]Span{.{ .content = text, .style = st }};
    const lines = [_]Line{.{ .spans = &spans }};
    try buf.drawParagraph(arena, area, &lines, .default, .left, false, 0);
}

pub fn drawFilterLine(arena: std.mem.Allocator, buf: *buffer.Buffer, app: *const App, area: Rect) !void {
    const inp = if (app.filter_draft) |*d| d else return;
    const pal = app.palette();
    const prefix = " filter: ";
    const prefix_w = buffer.displayWidth(prefix);
    const avail: usize = @intCast(area.width -| (@as(u16, @intCast(prefix_w)) + 1));
    const val = inp.value();
    const input_w = buffer.displayWidth(val);
    const display = try layout.tail(arena, val, avail);
    const disp_w = buffer.displayWidth(display);
    const vis = layout.tailCursorOffset(input_w, disp_w, inp.visualCursor(), avail);

    const spans = [_]Span{
        .{ .content = prefix, .style = pal.text_dim },
        .{ .content = display, .style = pal.text },
    };
    const lines = [_]Line{.{ .spans = &spans }};
    try buf.drawParagraph(arena, area, &lines, .default, .left, false, 0);

    const x = @min(area.x +| @as(u16, @intCast(prefix_w)) +| @as(u16, @intCast(vis)), area.x +| (area.width -| 1));
    buf.setCursor(x, area.y);
}

pub fn drawHelp(arena: std.mem.Allocator, buf: *buffer.Buffer, app: *const App, area: Rect) !void {
    const pal = app.palette();
    const legend = try keys.footerLegendForWidth(arena, app.mode, app.focus, area.width);
    const spans = [_]Span{.{ .content = legend, .style = pal.help }};
    const lines = [_]Line{.{ .spans = &spans }};
    try buf.drawParagraph(arena, area, &lines, pal.help, .left, false, 0);
}
