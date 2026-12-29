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
const term_mod = @import("term.zig");
const chrome = @import("ui/chrome.zig");

fn refuseReadonly(app: *App, action: []const u8) void {
    const msg = std.fmt.allocPrint(app.allocator, "Readonly mode — {s} disabled", .{action}) catch return;
    app.popup.deinit(app.allocator);
    app.popup = .{ .message = msg };
    var sb: [128]u8 = undefined;
    app.setStatus(.warn, std.fmt.bufPrint(&sb, "Refused {s}: readonly mode", .{action}) catch "Refused: readonly");
}

fn formatDuration(allocator: std.mem.Allocator, ms: u64) []u8 {
    const secs = @as(f64, @floatFromInt(ms)) / 1000.0;
    return std.fmt.allocPrint(allocator, "{d:.1}s", .{secs}) catch allocator.dupe(u8, "0.0s") catch "";
}

fn recordOutcome(app: *App, kind: app_mod.StatusKind, action: []const u8, target: []const u8, text: []const u8, dur: []const u8) void {
    app.logOp(action, target, text, dur);
    app.setStatus(kind, text);
    app.popup.deinit(app.allocator);
    app.popup = .{ .message = app.allocator.dupe(u8, text) catch return };
}

fn resetQueriesAndRefresh(app: *App, invalidate_fp_list: bool) void {
    const a = app.allocator;
    a.free(app.last_query);
    app.last_query = a.dupe(u8, "") catch "";
    a.free(app.last_query_search);
    app.last_query_search = a.dupe(u8, "") catch "";
    a.free(app.last_query_installed);
    app.last_query_installed = a.dupe(u8, "") catch "";
    a.free(app.last_query_updates);
    app.last_query_updates = a.dupe(u8, "") catch "";
    app.clearStagedAndLegs();
    sources.invalidateFlatpakMemo(app.io);
    if (invalidate_fp_list) sources.invalidateFlatpakListMemo(app.io);
    app.dirty = true;
    if (app.shouldFetchResults()) {
        app.is_loading = true;
        app.triggerSearch();
    }
}

pub fn executeConfirm(app: *App, term: *term_mod.Terminal) void {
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

fn doInstall(app: *App, pkg: model.Package, term: *term_mod.Terminal) void {
    if (app.readonly) {
        refuseReadonly(app, "install");
        return;
    }
    app.setStatus(.info, "Running pacman — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const is_aur = std.mem.eql(u8, pkg.repo, "aur");
    const is_fp = std.mem.eql(u8, pkg.repo, "flatpak");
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

    term.resumeFromShell() catch {};
    const dur = formatDuration(app.allocator, app.elapsedMsSince(started));
    defer app.allocator.free(dur);

    if (op_res) |_| {
        if (is_fp) {
            sources.invalidateFlatpakMemo(app.io);
            sources.invalidateFlatpakListMemo(app.io);
        }
        const txt = std.fmt.allocPrint(app.allocator, "{s} Installed {s} in {s}", .{ chrome.glyph(app, .success), pkg.name, dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "install", pkg.name, txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Failed {s}: {s}", .{ chrome.glyph(app, .err), pkg.name, @errorName(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "install", pkg.name, txt, dur);
    }
    resetQueriesAndRefresh(app, is_fp);
}

fn doRemove(app: *App, pkg: model.Package, term: *term_mod.Terminal) void {
    if (app.readonly) {
        refuseReadonly(app, "remove");
        return;
    }
    app.setStatus(.info, "Running pacman — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const is_fp = std.mem.eql(u8, pkg.repo, "flatpak");
    const op_res: anyerror!void = if (is_fp)
        sources.removeFlatpakPackage(app.allocator, app.io, pkg.name, app.config, app.environ_map)
    else
        install.remove.removePackageWithConfig(app.allocator, app.io, pkg.name, app.config, app.environ_map);

    term.resumeFromShell() catch {};
    const dur = formatDuration(app.allocator, app.elapsedMsSince(started));
    defer app.allocator.free(dur);

    if (op_res) |_| {
        const marker = if (is_fp) "flatpak" else app.config.removeFlagArg();
        if (is_fp) {
            sources.invalidateFlatpakMemo(app.io);
            sources.invalidateFlatpakListMemo(app.io);
        }
        const txt = std.fmt.allocPrint(app.allocator, "{s} Removed {s} ({s}) in {s}", .{ chrome.glyph(app, .success), pkg.name, marker, dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "remove", pkg.name, txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Failed {s}: {s}", .{ chrome.glyph(app, .err), pkg.name, @errorName(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "remove", pkg.name, txt, dur);
    }
    resetQueriesAndRefresh(app, is_fp);
}

fn doRefresh(app: *App, term: *term_mod.Terminal) void {
    if (app.readonly) {
        refuseReadonly(app, "refresh");
        return;
    }
    app.setStatus(.info, "Running pacman — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const op_res = install.refresh.refreshSyncDb(app.io, app.config, app.environ_map);
    term.resumeFromShell() catch {};
    const dur = formatDuration(app.allocator, app.elapsedMsSince(started));
    defer app.allocator.free(dur);

    if (op_res) |_| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Sync databases refreshed in {s}", .{ chrome.glyph(app, .success), dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "refresh", "sync databases", txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Refresh failed: {s}", .{ chrome.glyph(app, .err), @errorName(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "refresh", "sync databases", txt, dur);
    }
    resetQueriesAndRefresh(app, false);
}

fn doUpgrade(app: *App, term: *term_mod.Terminal) void {
    if (app.readonly) {
        refuseReadonly(app, "upgrade");
        return;
    }
    app.setStatus(.info, "Running pacman — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const op_res = blk: {
        install.upgrade.upgradeSystem(app.io, app.config, app.environ_map) catch |e| break :blk e;
        sources.updateAllFlatpak(app.allocator, app.io, app.config, app.environ_map) catch {};
        break :blk {};
    };

    term.resumeFromShell() catch {};
    const dur = formatDuration(app.allocator, app.elapsedMsSince(started));
    defer app.allocator.free(dur);

    if (op_res) |_| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} System upgraded in {s}", .{ chrome.glyph(app, .success), dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "upgrade-all", "system", txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Upgrade failed: {s}", .{ chrome.glyph(app, .err), @errorName(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "upgrade-all", "system", txt, dur);
    }
    resetQueriesAndRefresh(app, true);
}

fn doClean(app: *App, files: usize, bytes: u64, flatpak: bool, clones: install.clean.ClonePlan, term: *term_mod.Terminal) void {
    if (app.readonly) {
        refuseReadonly(app, "clean");
        return;
    }
    app.setStatus(.info, "Running paccache — terminal handed over");
    const started = Io.Clock.awake.now(app.io).nanoseconds;
    term.suspendForShell();

    const keep = @max(app.config.behavior.clean_keep, 1);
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
            _ = install.clean.pruneStaleClones(app.allocator, app.io, app.config, app.environ_map) catch |e| break :blk e;
        }
        break :blk {};
    };

    term.resumeFromShell() catch {};
    const dur = formatDuration(app.allocator, app.elapsedMsSince(started));
    defer app.allocator.free(dur);

    var target_buf: [64]u8 = undefined;
    const target = std.fmt.bufPrint(&target_buf, "{d} files", .{files}) catch "cache";
    if (op_res) |_| {
        if (flatpak) sources.invalidateFlatpakListMemo(app.io);
        const size = stats.humanBytes(app.allocator, bytes) catch app.allocator.dupe(u8, "0 B") catch return;
        defer app.allocator.free(size);
        const txt = std.fmt.allocPrint(app.allocator, "{s} Cleaned {d} files ({s}) in {s}", .{ chrome.glyph(app, .success), files, size, dur }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .success, "clean", target, txt, dur);
    } else |err| {
        const txt = std.fmt.allocPrint(app.allocator, "{s} Clean failed: {s}", .{ chrome.glyph(app, .err), @errorName(err) }) catch return;
        defer app.allocator.free(txt);
        recordOutcome(app, .err, "clean", target, txt, dur);
    }
    resetQueriesAndRefresh(app, false);
}

pub fn editSettingsFile(app: *App, term: *term_mod.Terminal) void {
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

    term.suspendForShell();
    _ = process.runInteractive(app.io, &.{ editor, path }, null) catch {};
    term.resumeFromShell() catch {};
    app.openSettings();
    app.setStatus(.info, "Reloaded settings from disk");
}
