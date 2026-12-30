//! Suspended-TTY package operations and `$EDITOR` launch from the TUI.
//! Every mutating operation enforces `readonly`, hands the real TTY over cleanly,
//! records status + popup + ops_log entry, and refreshes the active view.
//! Mirrors `src/tui/ops.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const model = @import("../model.zig");
const stats = @import("../stats.zig");
const process = @import("../process.zig");
const install = @import("../install/mod.zig");
const sources = @import("../sources/mod.zig");
const updates = @import("../updates.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const vx_runtime = @import("vx_runtime.zig");
const vx_ui = @import("vx_ui.zig");

fn refuseReadonly(app: *App, action: []const u8) void {
    const msg = std.fmt.allocPrint(app.allocator, "Readonly mode — {s} disabled", .{action}) catch return;
    app.popup.deinit(app.allocator);
    app.popup = .{ .message = msg };
    var sb: [128]u8 = undefined;
    app.setStatus(.warn, std.fmt.bufPrint(&sb, "Refused {s}: readonly mode", .{action}) catch "Refused: readonly");
}

fn formatDuration(buf: *[32]u8, ms: u64) []const u8 {
    const secs = @as(f64, @floatFromInt(ms)) / 1000.0;
    return std.fmt.bufPrint(buf, "{d:.1}s", .{secs}) catch "0.0s";
}

fn recordOutcome(app: *App, kind: app_mod.StatusKind, action: []const u8, target: []const u8, text: []const u8, dur: []const u8) void {
    app.logOp(action, target, text, dur);
    app.setStatus(kind, text);
    app.popup.deinit(app.allocator);
    app.popup = .{ .message = app.allocator.dupe(u8, text) catch return };
}

fn resetQueriesAndRefresh(app: *App, invalidate_fp_list: bool) void {
    app.clearQueries();
    app.clearCache();
    app.clearStagedAndLegs();
    sources.invalidateFlatpakMemo(app.io);
    if (invalidate_fp_list) sources.invalidateFlatpakListMemo(app.io);
    app.dirty = true;
    if (app.shouldFetchResults()) {
        app.is_loading = true;
        app.triggerSearch();
    }
}

pub fn executeConfirm(app: *App, term: *vx_runtime.VxTerminal) void {
    switch (app.popup) {
        .confirm => |pkg| {
            var owned = pkg.clone(app.allocator) catch return;
            defer owned.deinit(app.allocator);
            app.closePopup();
            doInstall(app, owned, term);
        },
        .confirm_upgrade_one => |u| {
            var owned = u.pkg.clone(app.allocator) catch return;
            defer owned.deinit(app.allocator);
            app.closePopup();
            doInstall(app, owned, term);
        },
        .confirm_remove => |pkg| {
            var owned = pkg.clone(app.allocator) catch return;
            defer owned.deinit(app.allocator);
            app.closePopup();
            doRemove(app, owned, term);
        },
        .confirm_refresh => {
            app.closePopup();
            doRefresh(app, term);
        },
        .confirm_upgrade => {
            app.closePopup();
            if (app.upgrade_warn) |w| {
                app.allocator.free(w);
                app.upgrade_warn = null;
            }
            doUpgrade(app, term);
        },
        .confirm_clean => |c| {
            const files = c.files;
            const bytes = c.bytes;
            const fp = c.flatpak;
            const clones = c.clones;
            app.closePopup();
            doClean(app, files, bytes, fp, clones, term);
        },
        else => {},
    }
}

fn friendlyError(err: anyerror) []const u8 {
    return switch (err) {
        error.RunningAsRoot => "refusing AUR build as root — run as a normal user",
        error.PacmanFailed => "pacman exited with an error — check terminal output or refresh sync DBs (F5)",
        error.FlatpakNotFound => "flatpak binary not found in PATH — install flatpak first",
        error.RemoteNotFound => "configured flatpak remote not found — check [behavior] flatpak_remote",
        error.NotInstalled => "package is not currently installed",
        error.PaccacheNotFound => "paccache not found — install pacman-contrib",
        error.RawModeFailed, error.NotATty => "failed to restore terminal raw mode",
        error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

fn resumeTerminalOrQuit(app: *App, term: *vx_runtime.VxTerminal) bool {
    term.resumeFromShell() catch |e| {
        app.should_quit = true;
        app.setStatus(.err, friendlyError(e));
        return false;
    };
    return true;
}

/// Split `$VISUAL`/`$EDITOR` command line into argv tokens (supports single/double quotes).
pub fn splitEditorArgs(allocator: std.mem.Allocator, cmd: []const u8, path: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(allocator);
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const ch = cmd[i];
        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            continue;
        }
        if (ch == '\\' and !in_single and i + 1 < cmd.len) {
            i += 1;
            try cur.append(allocator, cmd[i]);
            continue;
        }
        if ((ch == ' ' or ch == '\t') and !in_single and !in_double) {
            if (cur.items.len > 0) {
                try out.append(allocator, try cur.toOwnedSlice(allocator));
            }
            continue;
        }
        try cur.append(allocator, ch);
    }
    if (cur.items.len > 0) {
        try out.append(allocator, try cur.toOwnedSlice(allocator));
    }
    if (out.items.len == 0) {
        try out.append(allocator, try allocator.dupe(u8, "vi"));
    }
    try out.append(allocator, try allocator.dupe(u8, path));
    return out;
}

fn doInstall(app: *App, pkg: model.Package, term: *vx_runtime.VxTerminal) void {
    if (app.readonly) {
        refuseReadonly(app, "install");
        return;
    }
    const is_aur = std.mem.eql(u8, pkg.repo, "aur");
    const is_fp = std.mem.eql(u8, pkg.repo, "flatpak");
    app.setStatus(.info, if (is_fp)
        "Running flatpak — terminal handed over"
    else if (is_aur)
        "Building AUR package — terminal handed over"
    else
        "Running pacman — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const op_res: anyerror!void = blk: {
        if (is_fp) {
            if (pkg.installed) {
                break :blk sources.updateFlatpakPackage(app.allocator, app.io, pkg.name, app.config, app.environ_map);
            }
            break :blk sources.installFlatpakPackage(app.allocator, app.io, pkg.name, app.config, app.environ_map);
        } else if (is_aur) {
            break :blk install.aur.installAurPackage(app.allocator, app.io, pkg, app.config, app.environ_map);
        } else {
            break :blk install.repo.installRepoPackage(app.allocator, app.io, pkg.name);
        }
    };

    if (!resumeTerminalOrQuit(app, term)) return;
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, app.elapsedMsSince(started));

    if (op_res) |_| {
        if (is_fp) {
            sources.invalidateFlatpakMemo(app.io);
            sources.invalidateFlatpakListMemo(app.io);
        }
        const txt = std.fmt.allocPrint(app.allocator, "{s} Installed {s} in {s}", .{ vx_ui.glyph(app, .success), pkg.name, dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "install", pkg.name, txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Failed {s}: {s}", .{ vx_ui.glyph(app, .err), pkg.name, friendlyError(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "install", pkg.name, txt, dur);
    }
    resetQueriesAndRefresh(app, is_fp);
}

fn doRemove(app: *App, pkg: model.Package, term: *vx_runtime.VxTerminal) void {
    if (app.readonly) {
        refuseReadonly(app, "remove");
        return;
    }
    const is_fp = std.mem.eql(u8, pkg.repo, "flatpak");
    app.setStatus(.info, if (is_fp)
        "Running flatpak — terminal handed over"
    else
        "Running pacman — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const op_res: anyerror!void = if (is_fp)
        sources.removeFlatpakPackage(app.allocator, app.io, pkg.name, app.config, app.environ_map)
    else
        install.remove.removePackageWithConfig(app.allocator, app.io, pkg.name, app.config, app.environ_map);

    if (!resumeTerminalOrQuit(app, term)) return;
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, app.elapsedMsSince(started));

    if (op_res) |_| {
        const marker = if (is_fp) "flatpak" else app.config.removeFlagArg();
        if (is_fp) {
            sources.invalidateFlatpakMemo(app.io);
            sources.invalidateFlatpakListMemo(app.io);
        }
        const txt = std.fmt.allocPrint(app.allocator, "{s} Removed {s} ({s}) in {s}", .{ vx_ui.glyph(app, .success), pkg.name, marker, dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "remove", pkg.name, txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Failed {s}: {s}", .{ vx_ui.glyph(app, .err), pkg.name, friendlyError(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "remove", pkg.name, txt, dur);
    }
    resetQueriesAndRefresh(app, is_fp);
}

fn doRefresh(app: *App, term: *vx_runtime.VxTerminal) void {
    if (app.readonly) {
        refuseReadonly(app, "refresh");
        return;
    }
    app.setStatus(.info, "Running pacman — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const op_res = install.refresh.refreshSyncDb(app.io, app.config, app.environ_map);
    if (!resumeTerminalOrQuit(app, term)) return;
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, app.elapsedMsSince(started));

    if (op_res) |_| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Sync databases refreshed in {s}", .{ vx_ui.glyph(app, .success), dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "refresh", "sync databases", txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Refresh failed: {s}", .{ vx_ui.glyph(app, .err), friendlyError(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "refresh", "sync databases", txt, dur);
    }
    resetQueriesAndRefresh(app, false);
}

fn doUpgrade(app: *App, term: *vx_runtime.VxTerminal) void {
    if (app.readonly) {
        refuseReadonly(app, "upgrade");
        return;
    }
    app.setStatus(.info, "Running pacman + flatpak upgrade — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    var fp_err: ?anyerror = null;
    const op_res: anyerror!void = blk: {
        install.upgrade.upgradeSystem(app.io, app.config, app.environ_map) catch |e| break :blk e;
        sources.updateAllFlatpak(app.allocator, app.io, app.config, app.environ_map) catch |e| {
            fp_err = e;
        };
        break :blk {};
    };

    if (!resumeTerminalOrQuit(app, term)) return;
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, app.elapsedMsSince(started));

    if (op_res) |_| {
        if (fp_err) |fe| {
            const txt = std.fmt.allocPrint(
                app.allocator,
                "{s} System upgraded in {s} (flatpak warning: {s})",
                .{ vx_ui.glyph(app, .warn), dur, friendlyError(fe) },
            ) catch return;
            defer app.allocator.free(txt);
            recordOutcome(app, .warn, "upgrade-all", "system", txt, dur);
        } else {
            const txt = std.fmt.allocPrint(app.allocator, "{s} System upgraded in {s}", .{ vx_ui.glyph(app, .success), dur }) catch return;
            defer app.allocator.free(txt);
            recordOutcome(app, .success, "upgrade-all", "system", txt, dur);
        }
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Upgrade failed: {s}", .{ vx_ui.glyph(app, .err), friendlyError(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "upgrade-all", "system", txt, dur);
    }
    resetQueriesAndRefresh(app, true);
}

fn doClean(app: *App, files: usize, bytes: u64, flatpak: bool, clones: install.clean.ClonePlan, term: *vx_runtime.VxTerminal) void {
    if (app.readonly) {
        refuseReadonly(app, "clean");
        return;
    }
    app.setStatus(.info, if (files > 0)
        "Running paccache — terminal handed over"
    else if (flatpak)
        "Cleaning unused flatpak runtimes — terminal handed over"
    else
        "Pruning stale AUR clones — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const keep = @max(app.config.behavior.clean_keep, 1);
    var pruned_clones: usize = 0;
    const op_res: anyerror!void = blk: {
        if (files > 0) {
            install.clean.runClean(app.allocator, app.io, app.config, keep, app.environ_map) catch |e| break :blk e;
        }
        if (flatpak) {
            var fp_cfg = app.config;
            fp_cfg.behavior.flatpak_noconfirm = true;
            sources.cleanUnusedFlatpak(app.allocator, app.io, fp_cfg, app.environ_map) catch |e| break :blk e;
        }
        if (clones.dirs > 0) {
            const p = install.clean.pruneStaleClones(app.allocator, app.io, app.config, app.environ_map) catch |e| break :blk e;
            pruned_clones = p.dirs;
        }
        break :blk {};
    };

    if (!resumeTerminalOrQuit(app, term)) return;
    var dur_buf: [32]u8 = undefined;
    const dur = formatDuration(&dur_buf, app.elapsedMsSince(started));

    var target_buf: [64]u8 = undefined;
    const target = std.fmt.bufPrint(&target_buf, "{d} files", .{files}) catch "cache";
    if (op_res) |_| {
        if (flatpak) sources.invalidateFlatpakListMemo(app.io);
        const size = stats.humanBytes(app.allocator, bytes) catch app.allocator.dupe(u8, "0 B") catch return;
        defer app.allocator.free(size);
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(app.allocator);
        msg.appendSlice(app.allocator, vx_ui.glyph(app, .success)) catch return;
        const base = std.fmt.allocPrint(app.allocator, " Cleaned {d} files ({s})", .{ files, size }) catch return;
        defer app.allocator.free(base);
        msg.appendSlice(app.allocator, base) catch return;
        if (pruned_clones > 0) {
            const cs = std.fmt.allocPrint(app.allocator, " + {d} AUR clone dirs", .{pruned_clones}) catch return;
            defer app.allocator.free(cs);
            msg.appendSlice(app.allocator, cs) catch return;
        }
        if (flatpak) {
            msg.appendSlice(app.allocator, " + flatpak unused") catch return;
        }
        const tail_s = std.fmt.allocPrint(app.allocator, " in {s}", .{dur}) catch return;
        defer app.allocator.free(tail_s);
        msg.appendSlice(app.allocator, tail_s) catch return;
        recordOutcome(app, .success, "clean", target, msg.items, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Clean failed: {s}", .{ vx_ui.glyph(app, .err), friendlyError(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "clean", target, txt, dur);
    }
    resetQueriesAndRefresh(app, false);
}

pub fn editSettingsFile(app: *App, term: *vx_runtime.VxTerminal) void {
    const modal = if (app.settings) |*m| m else return;
    const path = modal.user_path orelse {
        app.setStatus(.err, "No user config path to edit");
        return;
    };
    const editor = if (app.environ_map) |env|
        (env.get("VISUAL") orelse env.get("EDITOR") orelse "vi")
    else if (std.c.getenv("VISUAL")) |p|
        std.mem.span(p)
    else if (std.c.getenv("EDITOR")) |p|
        std.mem.span(p)
    else
        "vi";

    var argv_owned = splitEditorArgs(app.allocator, editor, path) catch {
        app.setStatus(.err, "Out of memory preparing editor command");
        return;
    };
    defer {
        for (argv_owned.items) |s| app.allocator.free(s);
        argv_owned.deinit(app.allocator);
    }
    const argv_slices = app.allocator.alloc([]const u8, argv_owned.items.len) catch {
        app.setStatus(.err, "Out of memory preparing editor command");
        return;
    };
    defer app.allocator.free(argv_slices);
    for (argv_owned.items, 0..) |s, idx| argv_slices[idx] = s;

    term.suspendForShell();
    const run_res = process.runInteractive(app.io, argv_slices, null);
    if (!resumeTerminalOrQuit(app, term)) return;

    if (run_res) |_| {
        app.openSettings();
        app.setStatus(.info, "Reloaded settings from disk");
    } else |err| {
        const msg = std.fmt.allocPrint(app.allocator, "Editor failed ({s}): {s}", .{ argv_slices[0], friendlyError(err) }) catch "Editor failed";
        defer if (!std.mem.eql(u8, msg, "Editor failed")) app.allocator.free(msg);
        app.setStatus(.err, msg);
    }
}

test "Phase 3: splitEditorArgs handles flags, quotes, and fallback" {
    const gpa = std.testing.allocator;
    var a1 = try splitEditorArgs(gpa, "code --wait", "/tmp/config.toml");
    defer {
        for (a1.items) |s| gpa.free(s);
        a1.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 3), a1.items.len);
    try std.testing.expectEqualStrings("code", a1.items[0]);
    try std.testing.expectEqualStrings("--wait", a1.items[1]);
    try std.testing.expectEqualStrings("/tmp/config.toml", a1.items[2]);

    var a2 = try splitEditorArgs(gpa, "nvim -u 'NONE'", "/tmp/c.toml");
    defer {
        for (a2.items) |s| gpa.free(s);
        a2.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 4), a2.items.len);
    try std.testing.expectEqualStrings("NONE", a2.items[2]);

    var a3 = try splitEditorArgs(gpa, "   ", "/tmp/c.toml");
    defer {
        for (a3.items) |s| gpa.free(s);
        a3.deinit(gpa);
    }
    try std.testing.expectEqualStrings("vi", a3.items[0]);
}
