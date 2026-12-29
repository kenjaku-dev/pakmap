//! Phase 5 (`break` skill) adversarial stress test suite for the native Zig TUI:
//! - Viewport & resize matrix (0x0 .. 200x60) across every popup, modal, density, header, preview, filter
//! - Pathological/truncated/corrupted CSI/UTF-8 input streams
//! - NO_COLOR / TERM=linux / LC_ALL=C ASCII fidelity & success border check
//! - Rapid triggerSearch -> cancel -> deinit concurrency lifecycle under std.testing.allocator
const std = @import("std");
const model = @import("../model.zig");
const config = @import("../config.zig");
const buffer = @import("buffer.zig");
const term_mod = @import("term.zig");
const settings_modal = @import("settings.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const ui = @import("ui/mod.zig");

fn makeHostilePackages(allocator: std.mem.Allocator) !std.ArrayList(model.Package) {
    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    var p1 = try model.Package.minimal(
        allocator,
        "extremely-long-unbreakable-package-name-for-layout-stress-testing-0123456789",
        "999.999.999-1",
        "chaotic-aur",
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

test "Phase 5 (break): viewport resize matrix across densities, headers, preview, modals, and popups" {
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
        .{ .w = 119, .h = 30 },
        .{ .w = 120, .h = 30 },
        .{ .w = 200, .h = 60 },
    };
    const densities = [_][]const u8{ "auto", "compact", "comfortable", "wide" };

    var app = try App.init(gpa, io, "very-long-search-query-بَحْثٌ-日本語-0123456789abcdef");
    defer app.deinit();
    app.packages = try makeHostilePackages(gpa);
    app.list_state.select(10);
    app.recordQuery("firefox");
    app.recordQuery("بَحْثٌ");
    app.logOp("install", "firefox", "+ Installed firefox in 0.2s", "0.2s");

    for (sizes) |sz| {
        var buf = try buffer.Buffer.init(gpa, sz.w, sz.h);
        defer buf.deinit(gpa);

        for (densities) |dens| {
            gpa.free(app.config.tui.row_density);
            app.config.tui.row_density = try gpa.dupe(u8, dens);
            app.config.tui.preview_pane = (sz.w >= 120);
            app.config.tui.column_header = std.mem.eql(u8, dens, "wide");

            // Frame without popup
            buf.reset();
            try ui.draw(gpa, &buf, &app);
            if (buf.cursor) |cur| {
                try std.testing.expect(cur.x < sz.w and cur.y < sz.h);
            }

            // Command palette with long query & scrolled selection
            app.popup.deinit(gpa);
            app.popup = .{ .command_palette = .{} };
            try app.popup.command_palette.query.appendSlice(gpa, "a");
            app.popup.command_palette.selected = 20;
            buf.reset();
            try ui.draw(gpa, &buf, &app);
            if (buf.cursor) |cur| {
                try std.testing.expect(cur.x < sz.w and cur.y < sz.h);
            }

            // Confirm upgrade while news_checking
            app.popup.deinit(gpa);
            app.popup = .confirm_upgrade;
            app.news_checking = true;
            buf.reset();
            try ui.draw(gpa, &buf, &app);

            // Confirm clean with real clean_keep
            app.popup.deinit(gpa);
            app.popup = .{ .confirm_clean = .{
                .files = 12,
                .bytes = 1024 * 1024 * 42,
                .flatpak = true,
                .clones = .{ .dirs = 3, .bytes = 1024 * 512, .days = 30 },
            } };
            buf.reset();
            try ui.draw(gpa, &buf, &app);

            // History popup with non-zero selection
            app.popup.deinit(gpa);
            app.popup = .{ .history = 1 };
            buf.reset();
            try ui.draw(gpa, &buf, &app);

            // Op log + Help + Info popups
            app.popup.deinit(gpa);
            app.popup = .op_log;
            buf.reset();
            try ui.draw(gpa, &buf, &app);

            app.popup.deinit(gpa);
            app.popup = .help;
            buf.reset();
            try ui.draw(gpa, &buf, &app);

            app.popup.deinit(gpa);
            app.popup = .{ .info = try app.packages.items[0].clone(gpa) };
            buf.reset();
            try ui.draw(gpa, &buf, &app);

            app.popup.deinit(gpa);
        }

        // Settings modal editing a very long value
        var def_cfg = try config.Config.initDefault(gpa);
        defer def_cfg.deinit(gpa);
        if (app.settings) |*old| old.deinit(gpa);
        app.settings = try settings_modal.SettingsModal.init(gpa, def_cfg, &.{}, null);
        app.settings.?.enterSelected(gpa);
        if (app.settings.?.editor) |*ed| {
            try ed.buf.setValue(gpa, "very-long-config-value-that-overflows-narrow-terminal-widths-1234567890");
        }
        buf.reset();
        try ui.draw(gpa, &buf, &app);
        if (buf.cursor) |cur| {
            try std.testing.expect(cur.x < sz.w and cur.y < sz.h);
        }
        app.settings.?.deinit(gpa);
        app.settings = null;
    }
}

test "Phase 5 (break): adversarial input streams never loop or panic" {
    const hostile_inputs = [_][]const u8{
        "\x1b[",
        "\x1b[99999999999999999999999999999999999999999A",
        "\x1b[<bad;mouse;seqM",
        "\xff\xfe\xc0\x80",
        "\x1bO",
        "\x1b\xff",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\x1b[A\x1b[B\x1b[1;5C\x1b[1;5D\x1b[<64;1;1M\x1b[<65;1;1M",
    };

    for (hostile_inputs) |stream| {
        var pos: usize = 0;
        var steps: usize = 0;
        while (pos < stream.len) {
            const res = term_mod.decodeNext(stream[pos..], true);
            try std.testing.expect(!res.incomplete);
            try std.testing.expect(res.consumed >= 1);
            pos += res.consumed;
            steps += 1;
            try std.testing.expect(steps <= stream.len);
        }
        try std.testing.expectEqual(stream.len, pos);
    }
}

test "Phase 5 (break): NO_COLOR + TERM=linux ASCII fidelity and '+' success border" {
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
    try std.testing.expect(ui.chrome.useAscii(&app));

    // Verify '+' success message gets the success (installed) border, not error (out_of_date) border
    var buf = try buffer.Buffer.init(gpa, 80, 24);
    defer buf.deinit(gpa);
    app.popup = .{ .message = try gpa.dupe(u8, "+ Installed firefox in 0.4s") };
    try ui.draw(gpa, &buf, &app);

    // Confirm at least one border cell uses installed style (not out_of_date/red)
    const pal = app.palette();
    var found_ok_border = false;
    for (buf.cells) |cell| {
        if (std.mem.eql(u8, cell.symbol(), "╭") and cell.fg.eql(pal.installed.fg.?)) {
            found_ok_border = true;
            break;
        }
    }
    try std.testing.expect(found_ok_border);
}

test "Phase 5 (break): rapid triggerSearch cancel/deinit lifecycle leaks 0 bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PAKMAP_SKIP_LIVE", "1");

    var app = try App.init(gpa, io, "");
    app.environ_map = &env;
    app.source = .aur; // skip_live=1 makes AUR leg instant with zero disk/network dependency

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

test "UI repair: global Ctrl+C quits from filter/settings/popup, deduplicated categories, 60x14 search box, live streaming" {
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
    const reg = ui.layout.regions(.{ .width = 60, .height = 14 }, true, 3, 8, true);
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
