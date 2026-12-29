//! Headless NDJSON RPC server (`pakmap --rpc`) over stdin/stdout for GUI & tool integration.
//! Reads one JSON request object per line on stdin and writes one JSON response/event line
//! per message on stdout (matching the IPC contract in `docs/gui-architecture.md`).
const std = @import("std");
const Io = std.Io;
const http = std.http;
const linux = std.os.linux;
const version = @import("version.zig");
const model = @import("model.zig");
const config = @import("config.zig");
const repo_search = @import("search/repo.zig");
const aur_search = @import("search/aur.zig");
const info_mod = @import("info.zig");
const updates_mod = @import("updates.zig");
const news_mod = @import("news.zig");
const stats_mod = @import("stats.zig");
const sources = @import("sources/mod.zig");
const appimage = @import("appimage/mod.zig");
const settings = @import("settings/mod.zig");

const RpcParams = struct {
    query: ?[]const u8 = null,
    name: ?[]const u8 = null,
    source: ?[]const u8 = null,
    aur_by: ?[]const u8 = null,
    use_regex: ?bool = null,
    installed_only: ?bool = null,
    orphans_only: ?bool = null,
    limit: ?usize = null,
    key: ?[]const u8 = null,
    value: ?[]const u8 = null,
    target: ?[]const u8 = null,
    yes: ?bool = null,
};

const RpcRequest = struct {
    id: ?u64 = null,
    method: []const u8,
    params: ?RpcParams = null,
};

fn writeJsonLine(allocator: std.mem.Allocator, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    try out.writer.writeByte('\n');
    const data = out.written();
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(linux.STDOUT_FILENO, data.ptr + off, data.len - off);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return error.BrokenPipe;
        off += rc;
    }
}

fn sendError(allocator: std.mem.Allocator, id: ?u64, code: []const u8, message: []const u8) !void {
    try writeJsonLine(allocator, .{
        .id = id,
        .ok = false,
        .@"error" = .{ .code = code, .message = message },
    });
}

fn readLineAlloc(allocator: std.mem.Allocator, max_bytes: usize) !?[]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);

    var b: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(linux.STDIN_FILENO, &b, 1);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return error.ReadFailed;
        if (rc == 0) {
            if (line.items.len == 0) return null;
            break;
        }
        if (b[0] == '\n') break;
        if (b[0] == '\r') continue;
        if (line.items.len >= max_bytes) return error.LineTooLong;
        try line.append(allocator, b[0]);
    }
    return try line.toOwnedSlice(allocator);
}

pub fn runServer(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) !void {
    var http_client: http.Client = .{ .allocator = allocator, .io = io };
    defer http_client.deinit();

    const skip_live = environ_map.get("PAKMAP_SKIP_LIVE") != null;
    const aur_cfg: aur_search.AurConfig = .{
        .rpc_url = cfg.aurRpcUrl(),
        .timeout_secs = @max(cfg.search.timeout_secs, 1),
        .skip_live = skip_live,
    };

    while (true) {
        const line = (readLineAlloc(allocator, 512 * 1024) catch |e| {
            sendError(allocator, null, "io", @errorName(e)) catch {};
            break;
        }) orelse break;
        defer allocator.free(line);

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;

        const parsed = std.json.parseFromSlice(RpcRequest, allocator, trimmed, .{ .ignore_unknown_fields = true }) catch {
            sendError(allocator, null, "invalid-json", "malformed JSON request") catch {};
            continue;
        };
        defer parsed.deinit();
        const req = parsed.value;
        const p = req.params orelse RpcParams{};

        if (std.mem.eql(u8, req.method, "shutdown")) {
            writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = .{ .bye = true } }) catch {};
            break;
        } else if (std.mem.eql(u8, req.method, "ping")) {
            try writeJsonLine(allocator, .{
                .id = req.id,
                .ok = true,
                .result = .{
                    .version = version.pakmap_version,
                    .engine = "zig",
                },
            });
        } else if (std.mem.eql(u8, req.method, "config_summary")) {
            try writeJsonLine(allocator, .{
                .id = req.id,
                .ok = true,
                .result = .{
                    .app_version = version.pakmap_version,
                    .limit = cfg.search.limit,
                    .source = cfg.search.source,
                    .timeout_secs = cfg.search.timeout_secs,
                    .flatpak_enabled = cfg.behavior.flatpak_enabled,
                    .custom_aur_rpc = cfg.behavior.aur_rpc != null,
                    .debounce_ms = std.math.clamp(cfg.tui.debounce_ms, 50, 5000),
                },
            });
        } else if (std.mem.eql(u8, req.method, "search")) {
            const query = p.query orelse "";
            const src = if (p.source) |s| (model.Source.parse(s) orelse .all) else cfg.effectiveSource();
            const aur_by = if (p.aur_by) |b| (model.AurBy.parse(b) orelse .name_desc) else cfg.effectiveAurBy();
            const lim = p.limit orelse cfg.search.limit;
            const use_rx = p.use_regex orelse cfg.search.regex;
            const inst_only = p.installed_only orelse cfg.search.installed_only;

            var total: usize = 0;
            if (src == .repo or src == .all) {
                var rlist: std.ArrayList(model.Package) = repo_search.searchRepo(allocator, io, query, lim, use_rx, inst_only) catch .empty;
                defer model.deinitPackages(allocator, &rlist);
                total += rlist.items.len;
                try writeJsonLine(allocator, .{
                    .id = req.id,
                    .event = "search_stage",
                    .stage = "repo",
                    .packages = rlist.items,
                });
            }
            if ((src == .aur or src == .all) and !inst_only) {
                var alist: std.ArrayList(model.Package) = aur_search.searchAur(allocator, io, &http_client, query, aur_by, lim, use_rx, aur_cfg) catch .empty;
                defer model.deinitPackages(allocator, &alist);
                total += alist.items.len;
                try writeJsonLine(allocator, .{
                    .id = req.id,
                    .event = "search_stage",
                    .stage = "aur",
                    .packages = alist.items,
                });
            }
            if ((src == .flatpak or src == .all) and !inst_only and cfg.behavior.flatpak_enabled) {
                var flist: std.ArrayList(model.Package) = sources.searchFlatpakWithConfig(allocator, io, query, lim, use_rx, cfg, environ_map) catch .empty;
                defer model.deinitPackages(allocator, &flist);
                total += flist.items.len;
                try writeJsonLine(allocator, .{
                    .id = req.id,
                    .event = "search_stage",
                    .stage = "flatpak",
                    .packages = flist.items,
                });
            }
            try writeJsonLine(allocator, .{
                .id = req.id,
                .ok = true,
                .result = .{ .stage = "done", .total = total },
            });
        } else if (std.mem.eql(u8, req.method, "package_info")) {
            const name = p.name orelse {
                try sendError(allocator, req.id, "invalid-params", "missing 'name'");
                continue;
            };
            if (info_mod.resolveInfo(allocator, io, &http_client, name, aur_cfg, cfg, environ_map)) |pkg_val| {
                var pkg = pkg_val;
                defer pkg.deinit(allocator);
                try writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = pkg });
            } else |_| {
                try sendError(allocator, req.id, "not-found", "package not found");
            }
        } else if (std.mem.eql(u8, req.method, "get_updates")) {
            var all: std.ArrayList(updates_mod.PkgUpdate) = .empty;
            defer updates_mod.deinitUpdates(allocator, &all);
            if (updates_mod.checkRepoUpdates(allocator, io)) |r_val| {
                var r = r_val;
                defer r.deinit(allocator);
                for (r.items) |u| all.append(allocator, u) catch {};
            } else |_| {}
            if (updates_mod.checkAurUpdates(allocator, io, &http_client, aur_cfg)) |a_val| {
                var a = a_val;
                defer a.deinit(allocator);
                for (a.updates.items) |u| {
                    const dup_u: updates_mod.PkgUpdate = .{
                        .name = allocator.dupe(u8, u.name) catch continue,
                        .old_version = allocator.dupe(u8, u.old_version) catch continue,
                        .new_version = allocator.dupe(u8, u.new_version) catch continue,
                        .repo = allocator.dupe(u8, u.repo) catch continue,
                        .out_of_date = u.out_of_date,
                    };
                    all.append(allocator, dup_u) catch {};
                }
            } else |_| {}
            if (cfg.behavior.flatpak_enabled) {
                var f: std.ArrayList(updates_mod.PkgUpdate) = sources.checkFlatpakUpdatesCached(allocator, io, cfg, environ_map) catch .empty;
                defer f.deinit(allocator);
                for (f.items) |u| all.append(allocator, u) catch {};
            }
            try writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = all.items });
        } else if (std.mem.eql(u8, req.method, "get_news")) {
            var items: std.ArrayList(news_mod.NewsItem) = news_mod.fetchArchNews(
                allocator,
                io,
                &http_client,
                cfg.behavior.news_enabled,
                cfg.search.timeout_secs,
                skip_live,
            ) catch .empty;
            defer news_mod.deinitNews(allocator, &items);
            try writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = items.items });
        } else if (std.mem.eql(u8, req.method, "get_stats")) {
            var st = stats_mod.gatherLocalStats(allocator, io, cfg.behavior.cache_dir, environ_map) catch stats_mod.SysStats{};
            if (updates_mod.checkAurUpdates(allocator, io, &http_client, aur_cfg)) |rep_val| {
                var rep = rep_val;
                defer rep.deinit(allocator);
                st.updates_aur = rep.updates.items.len;
            } else |_| {}
            if (cfg.behavior.flatpak_enabled) {
                var inst: std.ArrayList(model.Package) = sources.listInstalledCached(allocator, io, environ_map) catch .empty;
                st.flatpak_installed = inst.items.len;
                model.deinitPackages(allocator, &inst);
                var fp_u: std.ArrayList(updates_mod.PkgUpdate) = sources.checkFlatpakUpdatesCached(allocator, io, cfg, environ_map) catch .empty;
                st.updates_flatpak = fp_u.items.len;
                updates_mod.deinitUpdates(allocator, &fp_u);
            }
            try writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = st });
        } else if (std.mem.eql(u8, req.method, "appimage_list")) {
            var res = appimage.service.list(allocator, environ_map);
            switch (res) {
                .ok => |*list| {
                    defer appimage.store.deinitEntries(allocator, list);
                    try writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = list.items });
                },
                .err => |e| {
                    defer e.deinit(allocator);
                    try sendError(allocator, req.id, "io", e.msg);
                },
            }
        } else if (std.mem.eql(u8, req.method, "settings_get")) {
            const key = p.key orelse {
                try sendError(allocator, req.id, "invalid-params", "missing 'key'");
                continue;
            };
            const meta = settings.catalog.SettingMeta.lookup(key) orelse {
                try sendError(allocator, req.id, "unknown-key", "unknown setting key");
                continue;
            };
            var res = settings.resolve(allocator, io, cli_cfg, environ_map) catch {
                try sendError(allocator, req.id, "io", "failed to resolve settings");
                continue;
            };
            defer res.deinit(allocator);
            const val = settings.fieldGet(allocator, meta.field, res.config) catch {
                try sendError(allocator, req.id, "io", "out of memory");
                continue;
            };
            defer allocator.free(val);
            try writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = .{ .key = key, .value = val } });
        } else if (std.mem.eql(u8, req.method, "settings_set")) {
            const key = p.key orelse {
                try sendError(allocator, req.id, "invalid-params", "missing 'key'");
                continue;
            };
            const value = p.value orelse {
                try sendError(allocator, req.id, "invalid-params", "missing 'value'");
                continue;
            };
            const up = (if (cli_cfg) |cp| try allocator.dupe(u8, cp) else try config.Config.defaultPath(allocator, environ_map)) orelse {
                try sendError(allocator, req.id, "io", "no config directory");
                continue;
            };
            defer allocator.free(up);
            var res = settings.write.set(allocator, io, key, value, .{ .user = .{ .path = up, .create = p.yes orelse false } });
            switch (res) {
                .ok => |*o| {
                    defer o.deinit(allocator);
                    try writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = .{ .path = o.path, .created = o.created } });
                },
                .err => |e| {
                    defer e.deinit(allocator);
                    try sendError(allocator, req.id, e.kind.code(), e.msg);
                },
            }
        } else {
            try sendError(allocator, req.id, "unknown-method", "unsupported RPC method");
        }
    }
}

test "RpcRequest JSON parses cleanly" {
    const gpa = std.testing.allocator;
    const p = try std.json.parseFromSlice(RpcRequest, gpa, "{\"id\":7,\"method\":\"search\",\"params\":{\"query\":\"firefox\",\"limit\":10}}", .{});
    defer p.deinit();
    try std.testing.expectEqual(@as(u64, 7), p.value.id.?);
    try std.testing.expectEqualStrings("search", p.value.method);
    try std.testing.expectEqualStrings("firefox", p.value.params.?.query.?);
    try std.testing.expectEqual(@as(usize, 10), p.value.params.?.limit.?);
}
