//! pakmap-zig CLI binary (Phases 1–3): core domain model, libalpm + AUR RPC v5,
//! safety layer, bounded process runner, layered TOML config, install/remove/upgrade/
//! refresh/clean flows, full CLI parser, ANSI/JSON output, and shell/man generators.
const std = @import("std");
const Io = std.Io;
const http = std.http;

pub const version = @import("version.zig");
pub const model = @import("model.zig");
pub const regex = @import("regex.zig");
pub const safety = @import("safety/mod.zig");
pub const process = @import("process.zig");
pub const config = @import("config.zig");
pub const confirm = @import("confirm.zig");
pub const logging = @import("logging.zig");
pub const timing = @import("timing.zig");
pub const app_error = @import("error.zig");
pub const pacman_conf = @import("alpm/pacman_conf.zig");
pub const alpm = @import("alpm/alpm.zig");
pub const repo_search = @import("search/repo.zig");
pub const aur_search = @import("search/aur.zig");
pub const orphans = @import("orphans.zig");
pub const updates = @import("updates.zig");
pub const info = @import("info.zig");
pub const stats = @import("stats.zig");
pub const news = @import("news.zig");
pub const diff = @import("diff.zig");
pub const install = @import("install/mod.zig");
pub const sources = @import("sources/mod.zig");
pub const appimage = @import("appimage/mod.zig");
pub const settings = @import("settings/mod.zig");
pub const tui = @import("tui/mod.zig");
pub const rpc = @import("rpc.zig");
pub const cli = @import("cli/mod.zig");
pub const output = @import("output.zig");

pub const std_options: std.Options = .{
    .logFn = logging.logFn,
};

fn eprint(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

/// Refuse mutating operations in readonly mode with exit code 2
/// (and pretty `{"error": ...}` JSON envelope on stderr when `json` is true).
fn requireWritable(allocator: std.mem.Allocator, io: Io, readonly: bool, action: []const u8, json: bool) void {
    if (!readonly) return;
    const msg = std.fmt.allocPrint(
        allocator,
        "refusing to {s}: readonly mode is enabled (--readonly / [behavior] readonly)",
        .{action},
    ) catch "refusing action: readonly mode is enabled";
    defer if (!std.mem.eql(u8, msg, "refusing action: readonly mode is enabled")) allocator.free(msg);

    if (json) {
        output.printJsonError(allocator, io, msg);
    } else {
        eprint(io, "{s}\n", .{msg});
    }
    std.process.exit(2);
}

/// Prompt interactively on a TTY, bypass when `noconfirm` is true, or refuse
/// non-interactive runs with exit code 2. Returns `false` if the user declined.
fn confirmOrRefuse(
    allocator: std.mem.Allocator,
    io: Io,
    action: []const u8,
    prompt: []const u8,
    noconfirm: bool,
    json: bool,
    hint: []const u8,
) bool {
    const stdin_tty = Io.File.stdin().isTty(io) catch false;
    if (confirm.shouldConfirm(noconfirm, stdin_tty)) {
        var in_buf: [256]u8 = undefined;
        var in_r: Io.File.Reader = .init(.stdin(), io, &in_buf);
        var err_buf: [512]u8 = undefined;
        var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);

        if (!confirm.confirmPrompt(prompt, &in_r.interface, &err_w.interface)) {
            if (json) {
                output.printJsonError(allocator, io, "cancelled");
            } else {
                eprint(io, "cancelled\n", .{});
            }
            return false;
        }
        return true;
    } else if (!noconfirm) {
        const msg = std.fmt.allocPrint(
            allocator,
            "refusing to {s} without confirmation (no TTY); set PAKMAP_NOCONFIRM=1 {s}",
            .{ action, hint },
        ) catch "refusing action without confirmation (no TTY)";
        defer if (!std.mem.eql(u8, msg, "refusing action without confirmation (no TTY)")) allocator.free(msg);

        if (json) {
            output.printJsonError(allocator, io, msg);
        } else {
            eprint(io, "{s}\n", .{msg});
        }
        std.process.exit(2);
    } else {
        return true;
    }
}

fn mergeConfig(opts: *cli.Cli, cfg: config.Config) void {
    if (!opts.limit_set and cfg.search.limit != 50) opts.limit = cfg.search.limit;
    if (!opts.source_set and cfg.effectiveSource() != .all) opts.source = cfg.effectiveSource();
    if (!opts.by_set and cfg.effectiveAurBy() != .name_desc) opts.by = cfg.effectiveAurBy();
    if (!opts.regex and cfg.search.regex) opts.regex = true;
    if (!opts.installed_only and cfg.search.installed_only) opts.installed_only = true;
    if (!opts.bottom_up and cfg.effectiveBottomUp()) opts.bottom_up = true;
    if (!opts.no_color and cfg.theme.no_color) opts.no_color = true;
}

fn cleanPromptText(
    allocator: std.mem.Allocator,
    preview: install.clean.CleanPreview,
    keep: u32,
    flatpak_clean: bool,
    clones: install.clean.ClonePlan,
) ![]u8 {
    const size = try stats.humanBytes(allocator, preview.bytes);
    defer allocator.free(size);

    const clone_note = if (clones.dirs > 0) blk: {
        const csize = try stats.humanBytes(allocator, clones.bytes);
        defer allocator.free(csize);
        break :blk try std.fmt.allocPrint(
            allocator,
            " — plus {d} AUR clone dirs ({s}) older than {d} days",
            .{ clones.dirs, csize, clones.days },
        );
    } else try allocator.dupe(u8, "");
    defer allocator.free(clone_note);

    const base = if (preview.files == 0) blk: {
        if (clones.dirs > 0) {
            const csize = try stats.humanBytes(allocator, clones.bytes);
            defer allocator.free(csize);
            break :blk try std.fmt.allocPrint(
                allocator,
                "Remove {d} AUR clone dirs ({s}) older than {d} days?",
                .{ clones.dirs, csize, clones.days },
            );
        }
        break :blk try allocator.dupe(u8, "Pacman cache already clean. Remove unused flatpak runtimes?");
    } else if (flatpak_clean)
        try std.fmt.allocPrint(
            allocator,
            "Remove {d} cached files ({s})? [keep {d}] + unused flatpak runtimes",
            .{ preview.files, size, keep },
        )
    else
        try std.fmt.allocPrint(
            allocator,
            "Remove {d} cached files ({s})? [keep {d}]",
            .{ preview.files, size, keep },
        );
    defer allocator.free(base);

    return try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, clone_note });
}

fn actPaccache(files: usize, bytes: u64) install.clean.CleanAction {
    return .{ .op = "paccache", .ok = true, .files = files, .bytes = bytes };
}
fn actFlatpakUnused() install.clean.CleanAction {
    return .{ .op = "flatpak_unused", .ok = true };
}
fn actClonePrune(dirs: usize, bytes: u64) install.clean.CleanAction {
    return .{ .op = "clone_prune", .ok = true, .dirs = dirs, .bytes = bytes };
}
fn actFailed(op: []const u8, err_msg: []const u8) install.clean.CleanAction {
    return .{ .op = op, .ok = false, .@"error" = err_msg };
}

fn cleanReportExit(
    allocator: std.mem.Allocator,
    preview: install.clean.CleanPreview,
    clones: install.clean.ClonePlan,
    actions: []const install.clean.CleanAction,
) noreturn {
    const report: install.clean.CleanReport = .{
        .dry_run = false,
        .preview = install.clean.CleanJsonPreview.init(preview, clones),
        .actions = actions,
    };
    output.printCleanReport(allocator, report) catch {};
    std.process.exit(1);
}

fn flatpakErrMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FlatpakNotFound => sources.flatpak.flatpak_missing_msg,
        error.ReadonlyEnabled => "readonly mode is enabled",
        error.InvalidAppId => "invalid flatpak application id",
        error.RemoteNotFound => "flatpak remote not found — add it or set [behavior] flatpak_remote",
        error.NotInstalled => "flatpak app is not installed",
        else => @errorName(err),
    };
}

fn runCleanUnusedFlatpak(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: *const std.process.Environ.Map,
) !void {
    var cfg_fp = cfg;
    cfg_fp.behavior.flatpak_noconfirm = true;
    try sources.cleanUnusedFlatpak(allocator, io, cfg_fp, environ_map);
}

fn runClean(
    allocator: std.mem.Allocator,
    io: Io,
    opts: cli.Cli,
    cfg: config.Config,
    readonly: bool,
    environ_map: *const std.process.Environ.Map,
) !void {
    requireWritable(allocator, io, readonly, "clean", opts.json);
    const keep = cfg.effectiveKeep(opts.keep);
    const preview = install.clean.previewClean(allocator, io, keep, environ_map) catch |err| {
        const reason: []const u8 = switch (err) {
            error.PaccacheNotFound => "paccache not found — install pacman-contrib to clean the cache",
            error.PaccacheTimeoutOrSpawnFailed => "paccache dry run timed out or failed to run",
            else => @errorName(err),
        };
        const msg = std.fmt.allocPrint(allocator, "clean failed: {s}", .{reason}) catch "clean failed";
        defer if (!std.mem.eql(u8, msg, "clean failed")) allocator.free(msg);
        if (opts.json) {
            output.printJsonError(allocator, io, msg);
        } else {
            eprint(io, "{s}\n", .{msg});
        }
        std.process.exit(1);
    };

    const clones = install.clean.scanStaleClones(allocator, io, cfg, environ_map);
    const flatpak_clean = cfg.behavior.flatpak_enabled and sources.hasFlatpak(allocator, environ_map);

    if (opts.dry_run) {
        if (opts.json) {
            var actions_buf: [3]install.clean.CleanAction = undefined;
            var n_act: usize = 0;
            if (preview.files > 0) {
                actions_buf[n_act] = actPaccache(preview.files, preview.bytes);
                n_act += 1;
            }
            if (flatpak_clean) {
                actions_buf[n_act] = actFlatpakUnused();
                n_act += 1;
            }
            if (clones.dirs > 0) {
                actions_buf[n_act] = actClonePrune(clones.dirs, clones.bytes);
                n_act += 1;
            }
            const report: install.clean.CleanReport = .{
                .dry_run = true,
                .preview = install.clean.CleanJsonPreview.init(preview, clones),
                .actions = actions_buf[0..n_act],
            };
            try output.printCleanReport(allocator, report);
            return;
        }
        try output.printClean(allocator, io, preview, true, opts.no_color, environ_map);
        if (flatpak_clean) {
            eprint(io, "+ unused flatpak runtimes (no preview available)\n", .{});
        }
        if (clones.dirs > 0) {
            const csize = try stats.humanBytes(allocator, clones.bytes);
            defer allocator.free(csize);
            eprint(io, "+ AUR clone cache: {d} dirs ({s}) older than {d} days\n", .{ clones.dirs, csize, clones.days });
        }
        return;
    }

    if (opts.json) {
        const prompt = try cleanPromptText(allocator, preview, keep, flatpak_clean, clones);
        defer allocator.free(prompt);
        if (!confirmOrRefuse(allocator, io, "clean", prompt, cfg.cleanNoconfirm(environ_map), true, "for scripts")) {
            return;
        }
        var actions_buf: [3]install.clean.CleanAction = undefined;
        var n_act: usize = 0;
        if (preview.files > 0) {
            install.clean.runClean(allocator, io, cfg, keep, environ_map) catch |err| {
                eprint(io, "clean failed: {s}\n", .{@errorName(err)});
                actions_buf[n_act] = actFailed("paccache", @errorName(err));
                n_act += 1;
                cleanReportExit(allocator, preview, clones, actions_buf[0..n_act]);
            };
            actions_buf[n_act] = actPaccache(preview.files, preview.bytes);
            n_act += 1;
        }
        if (flatpak_clean) {
            runCleanUnusedFlatpak(allocator, io, cfg, environ_map) catch |err| {
                const emsg = flatpakErrMessage(err);
                eprint(io, "flatpak clean failed: {s}\n", .{emsg});
                actions_buf[n_act] = actFailed("flatpak_unused", emsg);
                n_act += 1;
                cleanReportExit(allocator, preview, clones, actions_buf[0..n_act]);
            };
            actions_buf[n_act] = actFlatpakUnused();
            n_act += 1;
        }
        if (clones.dirs > 0) {
            const pruned = install.clean.pruneStaleClones(allocator, io, cfg, environ_map) catch |err| {
                eprint(io, "clone prune failed: {s}\n", .{@errorName(err)});
                actions_buf[n_act] = actFailed("clone_prune", @errorName(err));
                n_act += 1;
                cleanReportExit(allocator, preview, clones, actions_buf[0..n_act]);
            };
            actions_buf[n_act] = actClonePrune(pruned.dirs, pruned.bytes);
            n_act += 1;
        }
        const report: install.clean.CleanReport = .{
            .dry_run = false,
            .preview = install.clean.CleanJsonPreview.init(preview, clones),
            .actions = actions_buf[0..n_act],
        };
        try output.printCleanReport(allocator, report);
        return;
    }

    if (preview.files == 0 and !flatpak_clean and clones.dirs == 0) {
        try output.printClean(allocator, io, preview, true, opts.no_color, environ_map);
        return;
    }
    const prompt = try cleanPromptText(allocator, preview, keep, flatpak_clean, clones);
    defer allocator.free(prompt);
    if (!confirmOrRefuse(allocator, io, "clean", prompt, cfg.cleanNoconfirm(environ_map), false, "for scripts")) {
        return;
    }
    if (preview.files > 0) {
        install.clean.runClean(allocator, io, cfg, keep, environ_map) catch |err| {
            eprint(io, "clean failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        try output.printClean(allocator, io, preview, false, opts.no_color, environ_map);
    }
    if (flatpak_clean) {
        runCleanUnusedFlatpak(allocator, io, cfg, environ_map) catch |err| {
            eprint(io, "flatpak clean failed: {s}\n", .{flatpakErrMessage(err)});
            std.process.exit(1);
        };
        try output.writeStdoutOrBrokenPipe("✓ Removed unused flatpak runtimes\n");
    }
    if (clones.dirs > 0) {
        const pruned = install.clean.pruneStaleClones(allocator, io, cfg, environ_map) catch |err| {
            eprint(io, "clone prune failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        const psize = try stats.humanBytes(allocator, pruned.bytes);
        defer allocator.free(psize);
        const msg = try std.fmt.allocPrint(allocator, "✓ Pruned {d} AUR clone dirs ({s})\n", .{ pruned.dirs, psize });
        defer allocator.free(msg);
        try output.writeStdoutOrBrokenPipe(msg);
    }
}

fn runUpgrade(
    allocator: std.mem.Allocator,
    io: Io,
    http_client: *http.Client,
    cfg: config.Config,
    readonly: bool,
    skip_live: bool,
    environ_map: *const std.process.Environ.Map,
) !void {
    requireWritable(allocator, io, readonly, "upgrade", false);

    // Arch news intervention guard unless PAKMAP_NOCONFIRM is set
    if (environ_map.get("PAKMAP_NOCONFIRM") == null) {
        var items: std.ArrayList(news.NewsItem) = news.fetchArchNews(allocator, io, http_client, cfg.behavior.news_enabled, cfg.search.timeout_secs, skip_live) catch .empty;
        defer news.deinitNews(allocator, &items);

        const now_s: i64 = @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
        if (news.hasIntervention(items.items, now_s, true)) {
            eprint(io, "⚠ Arch news reports manual intervention may be required:\n", .{});
            var shown: usize = 0;
            for (items.items) |item| {
                if (!item.needs_action) continue;
                if (shown >= 3) break;
                shown += 1;
                const safe_title = try safety.text.sanitizeTerminal(allocator, item.title);
                defer allocator.free(safe_title);
                if (item.link.len == 0) {
                    eprint(io, "  • {s} (see https://archlinux.org/news/)\n", .{safe_title});
                } else {
                    eprint(io, "  • {s} ({s})\n", .{ safe_title, item.link });
                }
            }
            eprint(io, "Read https://archlinux.org/news/ before upgrading.\n", .{});
            if (!confirmOrRefuse(allocator, io, "upgrade", "Proceed with system upgrade anyway?", cfg.upgradeNoconfirm(environ_map), false, "to force")) {
                return;
            }
        }
    }

    if (!confirmOrRefuse(allocator, io, "upgrade", "Upgrade system (sudo pacman -Syu + flatpak update)?", cfg.upgradeNoconfirm(environ_map), false, "for scripts")) {
        return;
    }

    install.upgrade.upgradeSystem(io, cfg, environ_map) catch |err| {
        eprint(io, "upgrade failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    sources.invalidateFlatpakMemo(io);
    sources.invalidateFlatpakListMemo(io);
    sources.updateAllFlatpak(allocator, io, cfg, environ_map) catch |err| {
        eprint(io, "warning: flatpak update failed: {s}\n", .{flatpakErrMessage(err)});
    };
    try output.writeStdoutOrBrokenPipe("System upgraded\n");
}

fn runRemove(
    allocator: std.mem.Allocator,
    io: Io,
    raw_name: []const u8,
    cfg: config.Config,
    readonly: bool,
    environ_map: *const std.process.Environ.Map,
) !void {
    requireWritable(allocator, io, readonly, "remove", false);
    const trimmed = std.mem.trim(u8, raw_name, " \t\r\n");
    const is_flatpak = cfg.behavior.flatpak_enabled and
        (if (sources.validateAppId(trimmed)) |_| true else |_| false) and
        sources.isFlatpakInstalled(allocator, io, trimmed, environ_map);
    const noconfirm = cfg.removeNoconfirm(environ_map) or (is_flatpak and cfg.flatpakNoconfirm(environ_map));
    const prompt = if (is_flatpak)
        try std.fmt.allocPrint(allocator, "Remove flatpak '{s}'?", .{trimmed})
    else
        try std.fmt.allocPrint(allocator, "Remove '{s}'?", .{trimmed});
    defer allocator.free(prompt);

    if (!confirmOrRefuse(allocator, io, "remove", prompt, noconfirm, false, "for scripts")) {
        return;
    }
    if (is_flatpak) {
        var cfg_fp = cfg;
        if (noconfirm) cfg_fp.behavior.flatpak_noconfirm = true;
        sources.removeFlatpakPackage(allocator, io, trimmed, cfg_fp, environ_map) catch |err| {
            eprint(io, "remove failed: {s}\n", .{flatpakErrMessage(err)});
            std.process.exit(1);
        };
    } else {
        install.remove.removePackageWithConfig(allocator, io, trimmed, cfg, environ_map) catch |err| {
            eprint(io, "remove failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    }
    sources.invalidateFlatpakMemo(io);
    sources.invalidateFlatpakListMemo(io);
    const msg = try std.fmt.allocPrint(allocator, "Removed {s}\n", .{trimmed});
    defer allocator.free(msg);
    try output.writeStdoutOrBrokenPipe(msg);
}

fn runRefresh(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    readonly: bool,
    environ_map: *const std.process.Environ.Map,
) !void {
    requireWritable(allocator, io, readonly, "refresh", false);
    if (!confirmOrRefuse(allocator, io, "refresh", "Refresh sync databases (sudo pacman -Sy)?", cfg.refreshNoconfirm(environ_map), false, "for scripts")) {
        return;
    }
    install.refresh.refreshSyncDb(io, cfg, environ_map) catch |err| {
        eprint(io, "refresh failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    try output.writeStdoutOrBrokenPipe("Sync databases refreshed\n");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;

    const args = try init.minimal.args.toSlice(arena);
    var parsed = cli.parser.parse(gpa, args);
    defer parsed.deinit(gpa);

    var opts = switch (parsed) {
        .ok => |c| c,
        .err => |msg| {
            eprint(io, "{s}\n", .{msg});
            std.process.exit(2);
        },
    };

    // Early exits (before config load)
    if (opts.show_version) {
        const line = try std.fmt.allocPrint(gpa, "pakmap {s}\n", .{version.pakmap_version});
        defer gpa.free(line);
        try output.writeStdoutOrBrokenPipe(line);
        return;
    }
    if (opts.show_help) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try cli.generators.renderHelp(&out.writer);
        try output.writeStdoutOrBrokenPipe(out.written());
        return;
    }
    if (opts.generate_completions) |shell| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try cli.generators.generateCompletions(shell, &out.writer);
        try output.writeStdoutOrBrokenPipe(out.written());
        return;
    }
    if (opts.generate_man) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try cli.generators.generateMan(&out.writer);
        try output.writeStdoutOrBrokenPipe(out.written());
        return;
    }
    if (opts.init_config) {
        const created = config.Config.initExample(gpa, io, env) catch |err| {
            eprint(io, "init-config: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        defer gpa.free(created);
        const line = try std.fmt.allocPrint(gpa, "Created {s}\n", .{created});
        defer gpa.free(line);
        try output.writeStdoutOrBrokenPipe(line);
        return;
    }
    if (opts.show_config) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        if (opts.config_path) |cp| {
            try out.writer.print("{s}\n", .{cp});
        } else if (try config.Config.defaultPath(gpa, env)) |dp| {
            defer gpa.free(dp);
            try out.writer.print("{s}\n", .{dp});
        } else {
            try out.writer.writeAll("(no config dir)\n");
        }
        if (try config.Config.projectPath(gpa, io)) |pp| {
            defer gpa.free(pp);
            try out.writer.print("project: {s}\n", .{pp});
        }
        try output.writeStdoutOrBrokenPipe(out.written());
        return;
    }

    // Subcommands (`pakmap config ...` / `pakmap appimage ...`)
    if (opts.command) |cmd| {
        switch (cmd) {
            .config => |cc| {
                const code = settings.command.run(gpa, io, cc, opts.config_path, env);
                std.process.exit(code);
            },
            .appimage => |ac| {
                var app_http: http.Client = .{ .allocator = gpa, .io = io };
                defer app_http.deinit();
                const code = appimage.command.run(gpa, io, &app_http, ac, env);
                std.process.exit(code);
            },
        }
    }

    // Load config: explicit --config PATH (strict, exit 2) > unified settings resolver (defaults < user < project)
    var cfg = if (opts.config_path) |cp|
        config.Config.loadFromStrict(gpa, io, cp) catch |err| {
            const msg = switch (err) {
                error.ConfigReadFailed => std.fmt.allocPrint(gpa, "cannot read config '{s}'", .{cp}) catch "cannot read config",
                error.InvalidToml => std.fmt.allocPrint(gpa, "invalid TOML in '{s}'", .{cp}) catch "invalid TOML",
                else => std.fmt.allocPrint(gpa, "cannot read config '{s}' ({s})", .{ cp, @errorName(err) }) catch "cannot read config",
            };
            defer if (!std.mem.eql(u8, msg, "cannot read config") and !std.mem.eql(u8, msg, "invalid TOML")) gpa.free(msg);
            if (opts.json) {
                output.printJsonError(gpa, io, msg);
            } else {
                eprint(io, "error: {s}\n", .{msg});
            }
            std.process.exit(2);
        }
    else blk: {
        var resolved = try settings.resolve(gpa, io, null, env);
        const might_tui = !opts.no_tui and !opts.json and
            (opts.tui or (opts.query == null and !opts.installed_only and !opts.updates and !opts.orphans and !opts.stats and !opts.upgrade and !opts.clean and !opts.refresh and !opts.news and opts.info == null and opts.remove == null and !opts.rpc and opts.command == null));
        if (!might_tui) {
            for (resolved.warnings.items) |w| eprint(io, "{s}\n", .{w});
        }
        const moved = resolved.config;
        // Free metadata only (ownership of `moved` transfers to `cfg`)
        for (resolved.origins.items) |*o| o.deinit(gpa);
        resolved.origins.deinit(gpa);
        for (resolved.aliases.items) |a| gpa.free(a);
        resolved.aliases.deinit(gpa);
        for (resolved.warnings.items) |w| gpa.free(w);
        resolved.warnings.deinit(gpa);
        if (resolved.user_path) |p| gpa.free(p);
        if (resolved.project_path) |p| gpa.free(p);
        break :blk moved;
    };
    defer cfg.deinit(gpa);

    mergeConfig(&opts, cfg);
    const readonly = opts.readonly or cfg.isReadonly();
    const skip_live = env.get("PAKMAP_SKIP_LIVE") != null;

    const aur_cfg: aur_search.AurConfig = .{
        .rpc_url = cfg.aurRpcUrl(),
        .timeout_secs = @max(cfg.search.timeout_secs, 1),
        .skip_live = skip_live,
    };

    var http_client: http.Client = .{ .allocator = gpa, .io = io };
    defer http_client.deinit();

    // Headless NDJSON RPC server (`pakmap --rpc`)
    if (opts.rpc) {
        try rpc.runServer(gpa, io, cfg, opts.config_path, env);
        return;
    }

    // --info <PKG>
    if (opts.info) |pkg_name| {
        var pkg = info.resolveInfo(gpa, io, &http_client, pkg_name, aur_cfg, cfg, env) catch {
            eprint(io, "no package named '{s}' in repo/AUR/flatpak\n", .{pkg_name});
            std.process.exit(1);
        };
        defer pkg.deinit(gpa);
        try output.printInfo(gpa, io, pkg, opts.json, opts.no_color, env);
        return;
    }

    // Explicit --tui launch (requires interactive TTY)
    if (opts.tui and !opts.no_tui and !opts.json) {
        const is_tty = (Io.File.stdout().isTty(io) catch false) and (Io.File.stdin().isTty(io) catch false);
        if (!is_tty) {
            eprint(io, "Error: --tui requires a terminal (TTY).\n", .{});
            eprint(io, "Try: pakmap <query> --no-tui   or   pakmap --help\n", .{});
            eprint(io, "Tip: In headless/CI, use --json or --no-tui\n", .{});
            std.process.exit(1);
        }
        tui.runWithConfig(gpa, io, opts.query orelse "", opts, cfg, env) catch |err| {
            eprint(io, "TUI error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        return;
    }

    // One-shot commands
    if (opts.updates) {
        var all_updates: std.ArrayList(updates.PkgUpdate) = .empty;
        defer updates.deinitUpdates(gpa, &all_updates);

        const RepoUpdCtx = struct {
            allocator: std.mem.Allocator,
            io: Io,
            out: std.ArrayList(updates.PkgUpdate) = .empty,

            fn run(ctx: *@This()) void {
                const t = timing.Timer.start(ctx.io, "repo-updates");
                ctx.out = updates.checkRepoUpdates(ctx.allocator, ctx.io) catch .empty;
                t.finish(ctx.io, ctx.out.items.len);
            }
        };

        const FpUpdCtx = struct {
            allocator: std.mem.Allocator,
            io: Io,
            cfg: config.Config,
            env: *const std.process.Environ.Map,
            out: std.ArrayList(updates.PkgUpdate) = .empty,

            fn run(ctx: *@This()) void {
                const t = timing.Timer.start(ctx.io, "flatpak-updates");
                ctx.out = sources.checkFlatpakUpdatesCached(ctx.allocator, ctx.io, ctx.cfg, ctx.env) catch .empty;
                t.finish(ctx.io, ctx.out.items.len);
            }
        };

        var rctx: RepoUpdCtx = .{ .allocator = gpa, .io = io };
        defer updates.deinitUpdates(gpa, &rctx.out);
        var fctx: FpUpdCtx = .{ .allocator = gpa, .io = io, .cfg = cfg, .env = env };
        defer updates.deinitUpdates(gpa, &fctx.out);

        const t_repo = try std.Thread.spawn(.{}, RepoUpdCtx.run, .{&rctx});
        var repo_joined = false;
        defer if (!repo_joined) t_repo.join();

        const t_fp = try std.Thread.spawn(.{}, FpUpdCtx.run, .{&fctx});
        var fp_joined = false;
        defer if (!fp_joined) t_fp.join();

        const t_aur = timing.Timer.start(io, "aur-updates");
        var aur_rep = try updates.checkAurUpdates(gpa, io, &http_client, aur_cfg);
        defer aur_rep.deinit(gpa);
        t_aur.finish(io, aur_rep.updates.items.len);

        t_repo.join();
        repo_joined = true;
        t_fp.join();
        fp_joined = true;

        try all_updates.appendSlice(gpa, rctx.out.items);
        rctx.out.deinit(gpa);
        rctx.out = .empty;

        try all_updates.appendSlice(gpa, aur_rep.updates.items);
        aur_rep.updates.deinit(gpa);
        aur_rep.updates = .empty;

        try all_updates.appendSlice(gpa, fctx.out.items);
        fctx.out.deinit(gpa);
        fctx.out = .empty;

        std.mem.sort(updates.PkgUpdate, all_updates.items, {}, struct {
            fn lt(_: void, a: updates.PkgUpdate, b: updates.PkgUpdate) bool {
                const ro = std.mem.order(u8, a.repo, b.repo);
                if (ro != .eq) return ro == .lt;
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lt);

        try output.printUpdates(gpa, io, all_updates.items, opts.json, opts.no_color, env);
        return;
    }

    if (opts.orphans) {
        var list = orphans.listOrphans(gpa, io) catch
            try orphans.listOrphansFallback(gpa, io);
        defer model.deinitPackages(gpa, &list);
        try output.printOrphans(gpa, io, list.items, opts.json, opts.no_color, env);
        return;
    }

    if (opts.stats) {
        const LocalStatsCtx = struct {
            allocator: std.mem.Allocator,
            io: Io,
            cache_dir: ?[]const u8,
            env: *const std.process.Environ.Map,
            out: stats.SysStats = .{},

            fn run(ctx: *@This()) void {
                const t = timing.Timer.start(ctx.io, "local-stats");
                ctx.out = stats.gatherLocalStats(ctx.allocator, ctx.io, ctx.cache_dir, ctx.env) catch .{};
                t.finish(ctx.io, ctx.out.explicit +| ctx.out.dependencies);
            }
        };

        const FpStatsCtx = struct {
            allocator: std.mem.Allocator,
            io: Io,
            cfg: config.Config,
            env: *const std.process.Environ.Map,
            installed: usize = 0,
            updates_n: usize = 0,

            fn run(ctx: *@This()) void {
                if (!ctx.cfg.behavior.flatpak_enabled) return;
                const t1 = timing.Timer.start(ctx.io, "flatpak-list");
                var listed: std.ArrayList(model.Package) = sources.listInstalledCached(ctx.allocator, ctx.io, ctx.env) catch .empty;
                defer model.deinitPackages(ctx.allocator, &listed);
                t1.finish(ctx.io, listed.items.len);
                ctx.installed = listed.items.len;

                const t2 = timing.Timer.start(ctx.io, "flatpak-updates");
                var up: std.ArrayList(updates.PkgUpdate) = sources.checkFlatpakUpdatesCachedFor(ctx.allocator, ctx.io, listed.items, ctx.cfg, ctx.env) catch .empty;
                defer updates.deinitUpdates(ctx.allocator, &up);
                t2.finish(ctx.io, up.items.len);
                ctx.updates_n = up.items.len;
            }
        };

        var lctx: LocalStatsCtx = .{ .allocator = gpa, .io = io, .cache_dir = cfg.behavior.cache_dir, .env = env };
        const t_local = try std.Thread.spawn(.{}, LocalStatsCtx.run, .{&lctx});
        var local_joined = false;
        defer if (!local_joined) t_local.join();

        var fpctx: FpStatsCtx = .{ .allocator = gpa, .io = io, .cfg = cfg, .env = env };
        const t_fp = try std.Thread.spawn(.{}, FpStatsCtx.run, .{&fpctx});
        var fp_joined = false;
        defer if (!fp_joined) t_fp.join();

        var aur_rep = try updates.checkAurUpdates(gpa, io, &http_client, aur_cfg);
        defer aur_rep.deinit(gpa);

        t_local.join();
        local_joined = true;
        t_fp.join();
        fp_joined = true;
        var s = lctx.out;
        s.updates_aur = aur_rep.updates.items.len;
        s.flatpak_installed = fpctx.installed;
        s.updates_flatpak = fpctx.updates_n;

        try output.printStats(gpa, io, s, opts.json, opts.no_color, env);
        return;
    }

    if (opts.news) {
        var items = try news.fetchArchNews(gpa, io, &http_client, cfg.behavior.news_enabled, cfg.search.timeout_secs, skip_live);
        defer news.deinitNews(gpa, &items);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        if (opts.json) {
            try std.json.Stringify.value(items.items, .{ .whitespace = .indent_2 }, &out.writer);
            try out.writer.writeByte('\n');
        } else {
            for (items.items) |item| {
                const tag = if (item.needs_action) "[ACTION] " else "";
                try out.writer.print("{s}{s} ({s})\n", .{ tag, item.title, item.link });
            }
        }
        try output.writeStdoutOrBrokenPipe(out.written());
        return;
    }

    if (opts.upgrade) {
        try runUpgrade(gpa, io, &http_client, cfg, readonly, skip_live, env);
        return;
    }
    if (opts.clean) {
        try runClean(gpa, io, opts, cfg, readonly, env);
        return;
    }
    if (opts.remove) |pkg_name| {
        try runRemove(gpa, io, pkg_name, cfg, readonly, env);
        return;
    }
    if (opts.refresh) {
        try runRefresh(gpa, io, cfg, readonly, env);
        return;
    }

    // Search flow (bare `pakmap` on interactive TTY launches TUI when enabled)
    const query = blk: {
        if (opts.query) |q| {
            if (std.mem.trim(u8, q, " \t\r\n").len > 0) break :blk q;
        }
        if (opts.installed_only) break :blk "";
        if (!opts.no_tui and !opts.json and cfg.tui.enabled) {
            const is_tty = (Io.File.stdout().isTty(io) catch false) and (Io.File.stdin().isTty(io) catch false);
            if (is_tty) {
                tui.runWithConfig(gpa, io, "", opts, cfg, env) catch |err| {
                    eprint(io, "TUI error: {s}\n", .{@errorName(err)});
                    std.process.exit(1);
                };
                return;
            }
        }
        eprint(io, "Usage: pakmap <query>  or  pakmap --tui\n", .{});
        eprint(io, "Try 'pakmap --help' for more information.\n", .{});
        std.process.exit(2);
    };

    const want_repo = opts.source == .repo or opts.source == .all;
    const want_aur = (opts.source == .aur or opts.source == .all) and !opts.installed_only;
    const want_flatpak = (opts.source == .flatpak or opts.source == .all) and !opts.installed_only and cfg.behavior.flatpak_enabled;

    if (opts.installed_only and opts.source != .repo and !opts.json) {
        eprint(io, "Note: --installed-only only applies to repo packages, AUR/flatpak results hidden\n", .{});
    }

    var repo_pkgs: std.ArrayList(model.Package) = .empty;
    defer model.deinitPackages(gpa, &repo_pkgs);
    var aur_pkgs: std.ArrayList(model.Package) = .empty;
    defer model.deinitPackages(gpa, &aur_pkgs);
    var flatpak_pkgs: std.ArrayList(model.Package) = .empty;
    defer model.deinitPackages(gpa, &flatpak_pkgs);

    const total_timer = timing.Timer.start(io, "search-total");

    const FpSearchCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        query: []const u8,
        limit: usize,
        use_regex: bool,
        cfg: config.Config,
        env: *const std.process.Environ.Map,
        enabled: bool,
        out: std.ArrayList(model.Package) = .empty,
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            if (!ctx.enabled) return;
            const t = timing.Timer.start(ctx.io, "flatpak-search");
            ctx.out = sources.searchFlatpakWithConfig(
                ctx.allocator,
                ctx.io,
                ctx.query,
                ctx.limit,
                ctx.use_regex,
                ctx.cfg,
                ctx.env,
            ) catch |e| blk: {
                ctx.err = e;
                break :blk .empty;
            };
            t.finish(ctx.io, ctx.out.items.len);
        }
    };

    var fp_ctx: FpSearchCtx = .{
        .allocator = gpa,
        .io = io,
        .query = query,
        .limit = opts.limit,
        .use_regex = opts.regex,
        .cfg = cfg,
        .env = env,
        .enabled = want_flatpak,
    };
    defer model.deinitPackages(gpa, &fp_ctx.out);
    const fp_thread: ?std.Thread = if (want_flatpak)
        try std.Thread.spawn(.{}, FpSearchCtx.run, .{&fp_ctx})
    else
        null;
    var fp_joined = fp_thread == null;
    defer if (!fp_joined) if (fp_thread) |t| t.join();

    if (want_repo and want_aur and !skip_live) {
        const RepoCtx = struct {
            allocator: std.mem.Allocator,
            io: Io,
            query: []const u8,
            limit: usize,
            use_regex: bool,
            installed_only: bool,
            out: std.ArrayList(model.Package) = .empty,
            err: ?anyerror = null,

            fn run(ctx: *@This()) void {
                const t = timing.Timer.start(ctx.io, "repo-search");
                ctx.out = if (ctx.installed_only and ctx.query.len == 0)
                    repo_search.searchLocal(ctx.allocator, ctx.io, "", ctx.limit, ctx.use_regex) catch |e| blk: {
                        ctx.err = e;
                        break :blk .empty;
                    }
                else
                    repo_search.searchRepo(ctx.allocator, ctx.io, ctx.query, ctx.limit, ctx.use_regex, ctx.installed_only) catch |e| blk: {
                        ctx.err = e;
                        break :blk .empty;
                    };
                t.finish(ctx.io, ctx.out.items.len);
            }
        };

        var rctx: RepoCtx = .{
            .allocator = gpa,
            .io = io,
            .query = query,
            .limit = opts.limit,
            .use_regex = opts.regex,
            .installed_only = opts.installed_only,
        };
        const repo_thread = try std.Thread.spawn(.{}, RepoCtx.run, .{&rctx});
        var repo_joined = false;
        defer if (!repo_joined) repo_thread.join();

        aur_search.warmAur(gpa, io, &http_client, aur_cfg);
        const t_aur = timing.Timer.start(io, "aur-search");
        aur_pkgs = aur_search.searchAur(gpa, io, &http_client, query, opts.by, opts.limit, opts.regex, aur_cfg) catch |e| blk: {
            if (opts.json) {
                const msg = std.fmt.allocPrint(gpa, "AUR error: {s}", .{@errorName(e)}) catch "AUR error";
                defer if (!std.mem.eql(u8, msg, "AUR error")) gpa.free(msg);
                output.printJsonError(gpa, io, msg);
            } else {
                eprint(io, "AUR search error: {s}\n", .{@errorName(e)});
            }
            break :blk .empty;
        };
        t_aur.finish(io, aur_pkgs.items.len);

        repo_thread.join();
        repo_joined = true;
        if (rctx.err) |e| {
            if (e == error.InvalidRegex) {
                if (!fp_joined) if (fp_thread) |t| {
                    t.join();
                    fp_joined = true;
                };
                eprint(io, "error: invalid regex pattern\n", .{});
                std.process.exit(1);
            }
            repo_pkgs = if (opts.installed_only and query.len == 0)
                repo_search.searchLocalFallback(gpa, io, "", opts.limit, opts.regex) catch .empty
            else
                repo_search.searchRepoFallback(gpa, io, query, opts.limit) catch .empty;
        } else {
            repo_pkgs = rctx.out;
        }
    } else {
        if (want_repo) {
            const t_repo = timing.Timer.start(io, "repo-search");
            repo_pkgs = if (opts.installed_only and query.len == 0)
                repo_search.searchLocal(gpa, io, "", opts.limit, opts.regex) catch |e| blk: {
                    if (e == error.InvalidRegex) {
                        if (!fp_joined) if (fp_thread) |t| {
                            t.join();
                            fp_joined = true;
                        };
                        eprint(io, "error: invalid regex pattern\n", .{});
                        std.process.exit(1);
                    }
                    break :blk repo_search.searchLocalFallback(gpa, io, "", opts.limit, opts.regex) catch .empty;
                }
            else
                repo_search.searchRepo(gpa, io, query, opts.limit, opts.regex, opts.installed_only) catch |e| blk: {
                    if (e == error.InvalidRegex) {
                        if (!fp_joined) if (fp_thread) |t| {
                            t.join();
                            fp_joined = true;
                        };
                        eprint(io, "error: invalid regex pattern\n", .{});
                        std.process.exit(1);
                    }
                    break :blk repo_search.searchRepoFallback(gpa, io, query, opts.limit) catch .empty;
                };
            t_repo.finish(io, repo_pkgs.items.len);
        }
        if (want_aur) {
            aur_search.warmAur(gpa, io, &http_client, aur_cfg);
            const t_aur = timing.Timer.start(io, "aur-search");
            aur_pkgs = aur_search.searchAur(gpa, io, &http_client, query, opts.by, opts.limit, opts.regex, aur_cfg) catch .empty;
            t_aur.finish(io, aur_pkgs.items.len);
        }
    }

    if (!fp_joined) if (fp_thread) |t| {
        t.join();
        fp_joined = true;
    };
    if (fp_ctx.err) |e| {
        std.log.warn("flatpak search failed ({s})", .{@errorName(e)});
    }
    flatpak_pkgs = fp_ctx.out;
    fp_ctx.out = .empty;

    total_timer.finish(io, repo_pkgs.items.len +| aur_pkgs.items.len +| flatpak_pkgs.items.len);

    try output.printPackagesSorted(
        gpa,
        io,
        repo_pkgs.items,
        aur_pkgs.items,
        flatpak_pkgs.items,
        opts.source,
        opts.sort,
        opts.bottom_up,
        opts.json,
        opts.no_color,
        env,
    );
}

test {
    _ = version;
    _ = model;
    _ = regex;
    _ = safety;
    _ = process;
    _ = config;
    _ = confirm;
    _ = logging;
    _ = timing;
    _ = app_error;
    _ = pacman_conf;
    _ = alpm;
    _ = repo_search;
    _ = aur_search;
    _ = orphans;
    _ = updates;
    _ = info;
    _ = stats;
    _ = news;
    _ = diff;
    _ = install;
    _ = sources;
    _ = appimage;
    _ = settings;
    _ = tui;
    _ = rpc;
    _ = cli;
    _ = output;
}
