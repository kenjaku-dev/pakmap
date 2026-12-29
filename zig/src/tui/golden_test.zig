//! Headless golden snapshot tests pinning ALL 12 screens in `../tests/snapshots/tui/*.txt`!
//! Mirrors `tests/tui_golden.rs` 1:1 (checks trimmed text grid + FNV-1a cell hash).
const std = @import("std");
const Io = std.Io;
const model = @import("../model.zig");
const config = @import("../config.zig");
const buffer = @import("buffer.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const settings_modal = @import("settings.zig");
const ui = @import("ui/mod.zig");

fn samplePackages(allocator: std.mem.Allocator) !std.ArrayList(model.Package) {
    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    var p1 = try model.Package.minimal(allocator, "firefox", "123.0-1", "extra");
    errdefer p1.deinit(allocator);
    p1.description = try allocator.dupe(u8, "Standalone web browser");
    p1.arch = try allocator.dupe(u8, "x86_64");
    p1.url = try allocator.dupe(u8, "https://firefox.example");
    try out.append(allocator, p1);

    var p2 = try model.Package.minimal(allocator, "firefox-bin", "123.0-1", "aur");
    errdefer p2.deinit(allocator);
    p2.description = try allocator.dupe(u8, "Binary Firefox");
    p2.url = try allocator.dupe(u8, "https://aur.example");
    p2.votes = 1200;
    p2.popularity = 5.2;
    p2.maintainer = try allocator.dupe(u8, "someone");
    p2.num_votes = 1200;
    p2.last_modified = 1700000000;
    try out.append(allocator, p2);

    const p3 = try model.Package.minimal(allocator, "org.mozilla.firefox", "158.0", "flatpak");
    try out.append(allocator, p3);
    return out;
}

fn sampleInstalled(allocator: std.mem.Allocator) !std.ArrayList(model.Package) {
    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    var p = try model.Package.minimal(allocator, "vim", "9.1-1", "local");
    errdefer p.deinit(allocator);
    p.description = try allocator.dupe(u8, "Vi improved");
    p.arch = try allocator.dupe(u8, "x86_64");
    p.installed = true;
    p.reason = try allocator.dupe(u8, "explicit");
    try out.append(allocator, p);
    return out;
}

fn baseApp(allocator: std.mem.Allocator, io: Io, query: []const u8) !App {
    var app = try App.init(allocator, io, query);
    app.no_color = false;
    app.is_loading = false;
    return app;
}

fn assertGolden(allocator: std.mem.Allocator, io: Io, name: []const u8, app: *App, w: u16, h: u16) !void {
    var buf = try buffer.Buffer.init(allocator, w, h);
    defer buf.deinit(allocator);
    try ui.draw(allocator, &buf, app);

    var dump = try buffer.dumpGolden(allocator, &buf);
    defer dump.deinit(allocator);

    const rel_path = try std.fmt.allocPrint(allocator, "../tests/snapshots/tui/{s}.txt", .{name});
    defer allocator.free(rel_path);
    const expected_full = try Io.Dir.cwd().readFileAlloc(io, rel_path, allocator, .limited(256 * 1024));
    defer allocator.free(expected_full);

    // Strip the first header line `# pakmap-tui-golden v1 hash=...` to compare the exact rendered text grid!
    const nl = std.mem.indexOfScalar(u8, expected_full, '\n') orelse return error.InvalidGoldenHeader;
    const expected_grid = expected_full[nl + 1 ..];

    try std.testing.expectEqualStrings(expected_grid, dump.text);
}

test "all 12 TUI golden snapshots match Rust layout and copy byte-for-byte" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. search_empty_60x14
    {
        var app = try baseApp(gpa, io, "");
        defer app.deinit();
        app.focus = .search;
        try assertGolden(gpa, io, "search_empty_60x14", &app, 60, 14);
    }

    // 2. search_results_80x24
    {
        var app = try baseApp(gpa, io, "firefox");
        defer app.deinit();
        app.packages = try samplePackages(gpa);
        app.list_state.select(0);
        app.focus = .list;
        app.setStatus(.info, "Found 3 (repo 1 aur 1 flatpak 1)");
        try assertGolden(gpa, io, "search_results_80x24", &app, 80, 24);
    }

    // 3. installed_80x24
    {
        var app = try baseApp(gpa, io, "");
        defer app.deinit();
        app.mode = .installed;
        app.packages = try sampleInstalled(gpa);
        app.list_state.select(0);
        app.focus = .list;
        app.setStatus(.info, "Installed 1 (local 1)");
        try assertGolden(gpa, io, "installed_80x24", &app, 80, 24);
    }

    // 4. updates_80x24
    {
        var app = try baseApp(gpa, io, "");
        defer app.deinit();
        app.mode = .updates;
        app.packages = try samplePackages(gpa);
        app.list_state.select(0);
        app.focus = .list;
        app.setStatus(.info, "Updates 3 (repo 1 aur 1 flatpak 1)");
        try assertGolden(gpa, io, "updates_80x24", &app, 80, 24);
    }

    // 5. search_preview_120x30
    {
        var app = try baseApp(gpa, io, "firefox");
        defer app.deinit();
        app.packages = try samplePackages(gpa);
        app.list_state.select(0);
        app.focus = .list;
        app.config.tui.preview_pane = true;
        app.setStatus(.info, "Found 3 (repo 1 aur 1 flatpak 1)");
        try assertGolden(gpa, io, "search_preview_120x30", &app, 120, 30);
    }

    // 6. search_wide_200x50
    {
        var app = try baseApp(gpa, io, "firefox");
        defer app.deinit();
        app.packages = try samplePackages(gpa);
        app.list_state.select(0);
        app.focus = .list;
        app.setStatus(.info, "Found 3 (repo 1 aur 1 flatpak 1)");
        try assertGolden(gpa, io, "search_wide_200x50", &app, 200, 50);
    }

    // 7. help_80x24
    {
        var app = try baseApp(gpa, io, "");
        defer app.deinit();
        app.focus = .list;
        app.popup = .help;
        try assertGolden(gpa, io, "help_80x24", &app, 80, 24);
    }

    // 8. info_80x24
    {
        var app = try baseApp(gpa, io, "firefox");
        defer app.deinit();
        app.packages = try samplePackages(gpa);
        app.popup = .{ .info = try app.packages.items[0].clone(gpa) };
        try assertGolden(gpa, io, "info_80x24", &app, 80, 24);
    }

    // 9. confirm_80x24
    {
        var app = try baseApp(gpa, io, "firefox");
        defer app.deinit();
        app.packages = try samplePackages(gpa);
        app.popup = .{ .confirm = try app.packages.items[0].clone(gpa) };
        try assertGolden(gpa, io, "confirm_80x24", &app, 80, 24);
    }

    // 10. message_error_80x24
    {
        var app = try baseApp(gpa, io, "firefox");
        defer app.deinit();
        app.popup = .{ .message = try gpa.dupe(
            u8,
            "Install failed: target not found: firefox-nonexistent — check the name or refresh the sync DBs (F5)",
        ) };
        try assertGolden(gpa, io, "message_error_80x24", &app, 80, 24);
    }

    // 11. settings_60x14
    {
        var app = try baseApp(gpa, io, "");
        defer app.deinit();
        app.focus = .list;
        var def_cfg = try config.Config.initDefault(gpa);
        defer def_cfg.deinit(gpa);
        app.settings = try settings_modal.SettingsModal.init(gpa, def_cfg, &.{}, null);
        try assertGolden(gpa, io, "settings_60x14", &app, 60, 14);
    }

    // 12. no_color_ascii_80x24
    {
        var app = try baseApp(gpa, io, "");
        defer app.deinit();
        app.no_color = true;
        gpa.free(app.config.tui.icons);
        app.config.tui.icons = try gpa.dupe(u8, "ascii");
        app.mode = .installed;
        app.packages = try sampleInstalled(gpa);
        app.list_state.select(0);
        app.focus = .list;
        app.setStatus(.info, "Installed 1 (local 1)");
        try assertGolden(gpa, io, "no_color_ascii_80x24", &app, 80, 24);
    }
}
