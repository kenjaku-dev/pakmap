//! Adversarial stress, layout, theme, OSC 8, and concurrency verification suite
//! for the libvaxis-powered pakmap TUI.
const std = @import("std");
const vaxis = @import("vaxis");
const model = @import("../model.zig");
const config = @import("../config.zig");
const vx_runtime = @import("vx_runtime.zig");
const theme_mod = @import("theme.zig");
const vx_ui = @import("vx_ui.zig");
const settings_modal = @import("settings.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;

fn makeHostilePackages(allocator: std.mem.Allocator) !std.ArrayList(model.Package) {
    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    var p1 = try model.Package.minimal(
        allocator,
        "extremely-long-unbreakable-package-name-for-layout-stress-testing-0123456789",
        "999.999.999-1",
        "cachyos-extra-v3",
    );
    errdefer p1.deinit(allocator);
    p1.description = try allocator.dupe(u8, "حزمة عربية مُشكَّلة بَحْثٌ مع وصف طويل جداً وCJK 日本語パッケージテスト");
    p1.arch = try allocator.dupe(u8, "x86_64");
    p1.url = try allocator.dupe(u8, "https://example.invalid/very/long/url/that/wraps/across/narrow/terminals");
    try out.append(allocator, p1);

    var p2 = try model.Package.minimal(allocator, "aur-pkg", "1.0.0-1", "aur");
    errdefer p2.deinit(allocator);
    p2.votes = 4200;
    p2.popularity = 12.34;
    p2.out_of_date = 1700000000;
    p2.description = try allocator.dupe(u8, "AUR package with badges");
    try out.append(allocator, p2);

    var i: usize = 0;
    while (i < 12) : (i += 1) {
        var nb: [32]u8 = undefined;
        const nm = std.fmt.bufPrint(&nb, "stress-pkg-{d}", .{i}) catch unreachable;
        try out.append(allocator, try model.Package.minimal(allocator, nm, "2.0-1", "extra"));
    }
    return out;
}

test "vaxis stress: viewport resize matrix (0x0..200x60) across densities, themes, inspector, modals, and popups" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const sizes = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 1, .h = 1 },
        .{ .w = 10, .h = 5 },
        .{ .w = 39, .h = 9 },
        .{ .w = 40, .h = 10 },
        .{ .w = 60, .h = 14 },
        .{ .w = 80, .h = 24 },
        .{ .w = 110, .h = 28 },
        .{ .w = 140, .h = 30 },
        .{ .w = 200, .h = 60 },
    };
    const densities = [_][]const u8{ "auto", "compact", "comfortable", "wide" };
    const presets = [_]theme_mod.Preset{ .tokyo_night, .catppuccin_mocha, .nord, .gruvbox_dark, .high_contrast };

    var app = try App.init(gpa, io, "very-long-search-query-بَحْثٌ-日本語-0123456789abcdef");
    defer app.deinit();
    app.packages = try makeHostilePackages(gpa);
    app.list_state.select(0);
    app.recordQuery("firefox");
    app.recordQuery("بَحْثٌ");
    app.logOp("install", "firefox", "+ Installed firefox in 0.2s", "0.2s");

    for (sizes, 0..) |sz, si| {
        var hs = try vx_runtime.HeadlessScreen.init(gpa, sz.w, sz.h);
        defer hs.deinit(gpa);
        app.theme_preset = presets[si % presets.len];

        for (densities) |dens| {
            gpa.free(app.config.tui.row_density);
            app.config.tui.row_density = try gpa.dupe(u8, dens);
            app.config.tui.preview_pane = (sz.w >= vx_ui.PREVIEW_MIN_W);
            app.config.tui.column_header = std.mem.eql(u8, dens, "wide");

            // Frame without popup
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);
            if (hs.screen.cursor_vis) {
                try std.testing.expect(hs.screen.cursor.col < sz.w and hs.screen.cursor.row < sz.h);
            }

            // Command palette with long query & scrolled selection
            app.popup.deinit(gpa);
            app.popup = .{ .command_palette = .{} };
            try app.popup.command_palette.query.appendSlice(gpa, "a");
            app.popup.command_palette.selected = 20;
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);
            if (hs.screen.cursor_vis) {
                try std.testing.expect(hs.screen.cursor.col < sz.w and hs.screen.cursor.row < sz.h);
            }

            // Confirm upgrade while news_checking
            app.popup.deinit(gpa);
            app.popup = .confirm_upgrade;
            app.news_checking = true;
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

            // Confirm clean with real clean_keep
            app.popup.deinit(gpa);
            app.popup = .{ .confirm_clean = .{
                .files = 12,
                .bytes = 1024 * 1024 * 42,
                .flatpak = true,
                .clones = .{ .dirs = 3, .bytes = 1024 * 512, .days = 30 },
            } };
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

            // History, OpLog, Help, Info popups
            app.popup.deinit(gpa);
            app.popup = .{ .history = 1 };
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

            app.popup.deinit(gpa);
            app.popup = .op_log;
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

            app.popup.deinit(gpa);
            app.popup = .help;
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

            app.popup.deinit(gpa);
            app.popup = .{ .info = try app.packages.items[0].clone(gpa) };
            hs.resetFrame();
            try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

            app.popup.deinit(gpa);
        }

        // Settings Studio modal editing a very long value
        var def_cfg = try config.Config.initDefault(gpa);
        defer def_cfg.deinit(gpa);
        if (app.settings) |*old| old.deinit(gpa);
        app.settings = try settings_modal.SettingsModal.init(gpa, def_cfg, &.{}, null);
        app.settings.?.enterSelected(gpa);
        if (app.settings.?.editor) |*ed| {
            try ed.buf.setValue(gpa, "very-long-config-value-that-overflows-narrow-terminal-widths-1234567890");
        }
        hs.resetFrame();
        try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);
        if (hs.screen.cursor_vis) {
            try std.testing.expect(hs.screen.cursor.col < sz.w and hs.screen.cursor.row < sz.h);
        }
        app.settings.?.deinit(gpa);
        app.settings = null;
    }
}

test "vaxis visual: Inspector OSC 8 URL hyperlinks, clean repo pills, and Ctrl+T live theme cycle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var app = try App.init(gpa, io, "test");
    defer app.deinit();
    app.packages = try makeHostilePackages(gpa);
    app.list_state.select(0);
    app.focus = .list;
    app.config.tui.preview_pane = true;

    var hs = try vx_runtime.HeadlessScreen.init(gpa, 140, 28);
    defer hs.deinit(gpa);
    hs.resetFrame();
    try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

    const dump = try hs.dumpText(gpa);
    defer gpa.free(dump);
    // cachyos-extra-v3 must render as clean CACHY-E pill, never truncated "...ra-v3"
    try std.testing.expect(std.mem.indexOf(u8, dump, "CACHY-E") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "Version") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "Tokyo Night") != null);

    // Verify OSC 8 hyperlink attached to Inspector URL cells
    var found_osc8 = false;
    for (hs.screen.buf) |cell| {
        if (std.mem.startsWith(u8, cell.link.uri, "https://example.invalid/")) {
            found_osc8 = true;
            break;
        }
    }
    try std.testing.expect(found_osc8);

    // Ctrl+T cycles live theme preset
    const before = app.theme_preset;
    app.handleEvent(.{ .key = .{ .code = .{ .char = 't' }, .modifiers = .{ .ctrl = true } } }, null);
    try std.testing.expect(app.theme_preset != before);
    try std.testing.expect(std.mem.indexOf(u8, app.status.items, "Theme: ") != null);
}

test "vaxis fidelity: NO_COLOR + TERM=linux ASCII mode and '+' success border" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("TERM", "linux");
    try env.put("LC_ALL", "C");

    var app = try App.init(gpa, io, "");
    defer app.deinit();
    app.environ_map = &env;
    app.no_color = false;
    try std.testing.expect(vx_ui.useAscii(&app));

    var hs = try vx_runtime.HeadlessScreen.init(gpa, 80, 24);
    defer hs.deinit(gpa);
    app.popup = .{ .message = try gpa.dupe(u8, "+ Installed firefox in 0.4s") };
    hs.resetFrame();
    try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);

    const th = app.theme();
    var found_ok_border = false;
    for (hs.screen.buf) |cell| {
        if (std.mem.eql(u8, cell.char.grapheme, "╭") and vaxis.Color.eql(cell.style.fg, th.ok)) {
            found_ok_border = true;
            break;
        }
    }
    try std.testing.expect(found_ok_border);
}

test "vaxis lifecycle: rapid triggerSearch cancel/deinit leaks 0 bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PAKMAP_SKIP_LIVE", "1");

    var app = try App.init(gpa, io, "");
    app.environ_map = &env;
    app.source = .aur;

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var qb: [16]u8 = undefined;
        const q = std.fmt.bufPrint(&qb, "q-{d}", .{i}) catch unreachable;
        try app.input.setValue(gpa, q);
        app.triggerSearch();
        app.pollSearchResults();
    }
    app.inbox.close();
    app.inbox.waitWorkers();
    app.deinit();
}

test "vaxis regression: global Ctrl+C, deduplicated categories, 60x14 search box, live streaming" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Ctrl+C quits from inline filter, settings modal, AND help popup
    inline for ([_]u8{ 0, 1, 2 }) |case| {
        var app = try App.init(gpa, io, "firefox");
        defer app.deinit();
        if (case == 0) {
            app.filter_draft = .{};
        } else if (case == 1) {
            var cfg = try config.Config.initDefault(gpa);
            defer cfg.deinit(gpa);
            app.settings = try settings_modal.SettingsModal.init(gpa, cfg, &.{}, null);
        } else {
            app.popup = .help;
        }
        app.handleEvent(.{ .key = .{ .code = .{ .char = 'c' }, .modifiers = .{ .ctrl = true } } }, null);
        try std.testing.expect(app.should_quit);
    }

    // 2. Settings modal categories rail has ZERO duplicate groups
    {
        var cfg = try config.Config.initDefault(gpa);
        defer cfg.deinit(gpa);
        var modal = try settings_modal.SettingsModal.init(gpa, cfg, &.{}, null);
        defer modal.deinit(gpa);
        for (modal.groups.items, 0..) |g, i| {
            for (modal.groups.items[i + 1 ..]) |g2| {
                try std.testing.expect(g != g2);
            }
        }
    }

    // 3. 60x14 with filter open preserves bordered Search box height == 3
    const reg = vx_ui.computeRegions(60, 14, true, 3, 8, true, false);
    try std.testing.expectEqual(@as(u16, 3), reg.search.height);

    // 4. highlight_symbol preserves trailing space across cloneConfig round-trip
    {
        var cfg = try config.Config.initDefault(gpa);
        defer cfg.deinit(gpa);
        cfg.tui.highlight_symbol = try gpa.dupe(u8, "▸ ");
        var cloned = try settings_modal.cloneConfig(gpa, cfg);
        defer cloned.deinit(gpa);
        try std.testing.expectEqualStrings("▸ ", cloned.tui.highlight_symbol.?);
    }

    // 5. Staged .repo leg streams live into app.packages before .done arrives
    {
        var app = try App.init(gpa, io, "firefox");
        defer app.deinit();
        app.search_id = 1;
        app.inbox.active_id.store(1, .release);
        app.is_loading = true;
        var pkgs: std.ArrayList(model.Package) = .empty;
        try pkgs.append(gpa, try model.Package.minimal(gpa, "firefox", "130.0-1", "extra"));
        app.inbox.push(.{
            .search_id = 1,
            .stage = .repo,
            .query = try gpa.dupe(u8, "firefox"),
            .packages = pkgs,
        });
        app.pollSearchResults();
        try std.testing.expect(app.is_loading);
        try std.testing.expectEqual(@as(usize, 1), app.packages.items.len);
        try std.testing.expectEqualStrings("firefox", app.packages.items[0].name);
    }
}
