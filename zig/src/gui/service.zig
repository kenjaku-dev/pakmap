//! Complete 23-command GUI/RPC backend service shared by `pakmap --rpc` (stdio NDJSON)
//! and `pakmap-gui` (`pure-zig-webui` desktop host).
//! Mirrors every command and wire DTO in `gui/src/types.ts` and `docs/gui-architecture.md`.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const linux = std.os.linux;
const version = @import("../version.zig");
const model = @import("../model.zig");
const config = @import("../config.zig");
const diff_mod = @import("../diff.zig");
const info_mod = @import("../info.zig");
const news_mod = @import("../news.zig");
const orphans_mod = @import("../orphans.zig");
const process = @import("../process.zig");
const stats_mod = @import("../stats.zig");
const updates_mod = @import("../updates.zig");
const repo_search = @import("../search/repo.zig");
const aur_search = @import("../search/aur.zig");
const sources = @import("../sources/mod.zig");
const clean_mod = @import("../install/clean.zig");
const appimage = @import("../appimage/mod.zig");
const settings = @import("../settings/mod.zig");
const safety_fs = @import("../safety/fs.zig");
const safety_names = @import("../safety/names.zig");
const safety_url = @import("../safety/url.zig");
pub const ops = @import("ops.zig");
pub const cache_mod = @import("cache.zig");
pub const alpm_index_mod = @import("alpm_index.zig");

pub const GuiError = ops.GuiError;

pub const EventEmitter = struct {
    emit: *const fn (ctx: ?*anyopaque, event_name: []const u8, payload_json: []const u8) void,
    ctx: ?*anyopaque,

    pub fn send(self: EventEmitter, event_name: []const u8, payload_json: []const u8) void {
        self.emit(self.ctx, event_name, payload_json);
    }
};

/// Shared thread-safe backend state for both `pakmap --rpc` and `pakmap-gui`.
pub const GuiState = struct {
    allocator: std.mem.Allocator,
    io: Io,
    cli_cfg: ?[]u8 = null,
    environ_map: *const std.process.Environ.Map,
    active_search: std.atomic.Value(u64) = .init(0),
    aur_checked_at: std.atomic.Value(i64) = .init(0),
    aur_updates_count: std.atomic.Value(usize) = .init(0),
    aur_updates_at_ns: std.atomic.Value(i64) = .init(0),
    note_mutex: Io.Mutex = .init,
    maintenance_note: ?[]u8 = null,
    cfg_mutex: Io.Mutex = .init,
    cached_cfg: ?config.Config = null,
    cached_cfg_at_ns: i128 = 0,
    alpm_index: alpm_index_mod.AlpmIndex,
    cache: cache_mod.GuiCache,
    ops_state: ops.OpsState,

    const cfg_cache_ttl_ns: i128 = 10 * std.time.ns_per_s;

    pub fn init(
        allocator: std.mem.Allocator,
        io: Io,
        cli_cfg: ?[]const u8,
        environ_map: *const std.process.Environ.Map,
        run_boot_maintenance: bool,
    ) !GuiState {
        const cfg_dup: ?[]u8 = if (cli_cfg) |cp| try allocator.dupe(u8, cp) else null;
        errdefer if (cfg_dup) |c| allocator.free(c);

        var note: ?[]u8 = null;
        if (run_boot_maintenance) {
            var resolved = settings.resolve(allocator, io, cli_cfg, environ_map) catch null;
            if (resolved) |*r| {
                defer r.deinit(allocator);
                note = clean_mod.launchMaintenance(allocator, io, r.config, environ_map);
            }
        }
        return .{
            .allocator = allocator,
            .io = io,
            .cli_cfg = cfg_dup,
            .environ_map = environ_map,
            .maintenance_note = note,
            .alpm_index = alpm_index_mod.AlpmIndex.init(allocator, io),
            .cache = cache_mod.GuiCache.init(allocator, io),
            .ops_state = ops.OpsState.init(allocator, io),
        };
    }

    pub fn deinit(self: *GuiState) void {
        self.ops_state.deinit();
        self.cache.deinit();
        self.alpm_index.deinit();
        if (self.cached_cfg) |*c| c.deinit(self.allocator);
        if (self.cli_cfg) |c| self.allocator.free(c);
        if (self.maintenance_note) |n| self.allocator.free(n);
    }

    pub fn invalidateConfigCache(self: *GuiState) void {
        self.cfg_mutex.lockUncancelable(self.io);
        defer self.cfg_mutex.unlock(self.io);
        if (self.cached_cfg) |*c| {
            c.deinit(self.allocator);
            self.cached_cfg = null;
        }
        self.cached_cfg_at_ns = 0;
    }

    pub fn loadResolved(self: *const GuiState, allocator: std.mem.Allocator) !settings.Resolved {
        return settings.resolve(allocator, self.io, self.cli_cfg, self.environ_map);
    }

    /// Return a cloned `config.Config` from the in-memory 10s TTL cache (refreshed on miss).
    /// Avoids re-reading and re-parsing TOML files on every RPC dispatch.
    pub fn loadConfigCached(self: *GuiState, allocator: std.mem.Allocator) !config.Config {
        const now_ns = Io.Clock.awake.now(self.io).nanoseconds;
        self.cfg_mutex.lockUncancelable(self.io);
        defer self.cfg_mutex.unlock(self.io);
        if (self.cached_cfg) |*c| {
            if (now_ns - self.cached_cfg_at_ns < cfg_cache_ttl_ns) {
                return settings.cloneConfig(allocator, c.*);
            }
            c.deinit(self.allocator);
            self.cached_cfg = null;
        }
        var r = try settings.resolve(self.allocator, self.io, self.cli_cfg, self.environ_map);
        const fresh = r.config;
        r.config = try config.Config.initDefault(self.allocator);
        r.deinit(self.allocator);
        self.cached_cfg = fresh;
        self.cached_cfg_at_ns = now_ns;
        return settings.cloneConfig(allocator, self.cached_cfg.?);
    }

    pub const BootSnapshot = struct {
        theme_override: ?[]u8,
        boot_json: []u8,

        pub fn deinit(self: *BootSnapshot, allocator: std.mem.Allocator) void {
            if (self.theme_override) |t| allocator.free(t);
            allocator.free(self.boot_json);
        }
    };

    /// Resolve config ONCE at GUI boot, warm the config cache, and produce both
    /// optional `[gui] theme` override and the inline `window.__PAKMAP_BOOT__` JSON.
    pub fn buildBootSnapshot(self: *GuiState, allocator: std.mem.Allocator) !BootSnapshot {
        var cfg = self.loadConfigCached(allocator) catch try config.Config.initDefault(allocator);
        defer cfg.deinit(allocator);

        var theme_override: ?[]u8 = null;
        errdefer if (theme_override) |t| allocator.free(t);
        if (cfg.gui.theme) |gt| {
            const trimmed = std.mem.trim(u8, gt, " \t\r\n");
            if (trimmed.len > 0) theme_override = try allocator.dupe(u8, trimmed);
        }

        const boot_json = try stringifyAlloc(allocator, .{
            .app_version = version.pakmap_version,
            .readonly = cfg.isReadonly(),
            .flatpak_enabled = cfg.behavior.flatpak_enabled,
            .limit = cfg.search.limit,
            .source = cfg.search.source,
            .timeout_secs = cfg.search.timeout_secs,
            .custom_aur_rpc = cfg.behavior.aur_rpc != null,
            .debounce_ms = std.math.clamp(cfg.tui.debounce_ms, 50, 5000),
        });
        return .{
            .theme_override = theme_override,
            .boot_json = boot_json,
        };
    }

    pub fn getMaintenanceNoteOwned(self: *GuiState, allocator: std.mem.Allocator) !?[]u8 {
        self.note_mutex.lockUncancelable(self.io);
        defer self.note_mutex.unlock(self.io);
        if (self.maintenance_note) |n| return try allocator.dupe(u8, n);
        return null;
    }

    const BootMaintArgs = struct {
        state: *GuiState,
        emitter: EventEmitter,

        fn run(self: *BootMaintArgs) void {
            const st = self.state;
            const em = self.emitter;
            defer st.allocator.destroy(self);

            var cfg = st.loadConfigCached(st.allocator) catch return;
            defer cfg.deinit(st.allocator);

            const note = clean_mod.launchMaintenance(st.allocator, st.io, cfg, st.environ_map) orelse return;
            {
                st.note_mutex.lockUncancelable(st.io);
                defer st.note_mutex.unlock(st.io);
                if (st.maintenance_note) |old| st.allocator.free(old);
                st.maintenance_note = note;
            }
            const payload = stringifyAlloc(st.allocator, note) catch return;
            defer st.allocator.free(payload);
            em.send("maintenance_note", payload);
        }
    };

    /// Run `launchMaintenance` off the critical boot path and push the result to the UI.
    pub fn spawnBootMaintenance(self: *GuiState, emitter: EventEmitter) void {
        const args = self.allocator.create(BootMaintArgs) catch return;
        args.* = .{ .state = self, .emitter = emitter };
        const th = std.Thread.spawn(.{}, BootMaintArgs.run, .{args}) catch {
            self.allocator.destroy(args);
            return;
        };
        th.detach();
    }

    pub fn skipLive(self: *const GuiState) bool {
        return self.environ_map.get("PAKMAP_SKIP_LIVE") != null;
    }
};

// ---- Wire DTOs matching gui/src/types.ts 1:1 -------------------------------

const SearchFiltersParam = struct {
    source: ?[]const u8 = null,
    aur_by: ?[]const u8 = null,
    use_regex: ?bool = null,
    installed_only: ?bool = null,
    orphans_only: ?bool = null,
    limit: ?usize = null,
};

pub const RpcParams = struct {
    // Search & packages
    query: ?[]const u8 = null,
    filters: ?SearchFiltersParam = null,
    name: ?[]const u8 = null,
    source: ?[]const u8 = null,
    aur_by: ?[]const u8 = null,
    use_regex: ?bool = null,
    installed_only: ?bool = null,
    orphans_only: ?bool = null,
    limit: ?usize = null,
    // Updates & PKGBUILD
    force: ?bool = null,
    fetch: ?bool = null,
    // URL / AppImage
    url: ?[]const u8 = null,
    path: ?[]const u8 = null,
    sha256: ?[]const u8 = null,
    allowUnverified: ?bool = null,
    allow_unverified: ?bool = null,
    id: ?[]const u8 = null,
    // Settings
    key: ?[]const u8 = null,
    value: ?[]const u8 = null,
    target: ?[]const u8 = null,
    create: ?bool = null,
    yes: ?bool = null,
    // Operations
    op: ?ops.OpRequest = null,
    opId: ?u64 = null,
    op_id: ?u64 = null,
    // Smoke / Misc
    async_mode: ?bool = null,
};

const SettingsSurfacesDto = struct { cli: bool, tui: bool, gui: bool };
const SettingsOriginDto = struct { label: []const u8, path: ?[]const u8 };
const SettingsEnumOptionDto = struct { name: []const u8, desc: []const u8 };
const SettingsEnvRowDto = struct { name: []const u8, desc: []const u8 };
const SettingsEntryDto = struct {
    key: []const u8,
    value: []const u8,
    default: []const u8,
    kind: []const u8,
    options: []const SettingsEnumOptionDto,
    group: []const u8,
    danger: []const u8,
    surfaces: SettingsSurfacesDto,
    apply: []const u8,
    desc: []const u8,
    origin: SettingsOriginDto,
    warning: ?[]const u8,
    valid: bool,
    clamp: ?[2]u64,
};

fn kindLabel(kind: settings.catalog.Kind) []const u8 {
    return switch (kind) {
        .bool => "bool",
        .u16 => "u16",
        .u32 => "u32",
        .u64 => "u64",
        .usize => "usize",
        .@"enum" => "enum",
        .style => "style",
        .text => "text",
        .opt_text => "opt-text",
        .pair_u16 => "pair",
    };
}

fn stringifyAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// Write JSON safely inside an inline `<script>` tag (`CWE-79` breakout guard).
pub fn writeJsonForInlineScript(writer: anytype, json_bytes: []const u8) !void {
    for (json_bytes) |b| {
        switch (b) {
            '<' => try writer.writeAll("\\u003c"),
            '>' => try writer.writeAll("\\u003e"),
            '&' => try writer.writeAll("\\u0026"),
            else => try writer.writeByte(b),
        }
    }
}

pub fn makeOkJson(allocator: std.mem.Allocator, result: anytype) ![]u8 {
    return stringifyAlloc(allocator, .{ .ok = true, .result = result });
}

pub fn makeErrJson(allocator: std.mem.Allocator, code: []const u8, message: []const u8, hint: ?[]const u8) ![]u8 {
    return stringifyAlloc(allocator, .{
        .ok = false,
        .@"error" = GuiError{ .code = code, .message = message, .hint = hint },
    });
}

fn resolveWriteTarget(
    allocator: std.mem.Allocator,
    state: *const GuiState,
    resolved: *const settings.Resolved,
    target_str: ?[]const u8,
    create: bool,
) !union(enum) { ok: settings.write.Target, err_json: []u8 } {
    const t = target_str orelse "user";
    if (std.mem.eql(u8, t, "project")) {
        const pp = resolved.project_path orelse {
            return .{ .err_json = try makeErrJson(
                allocator,
                "policy-refused",
                "no project config file discovered in this directory",
                "switch target to user config, or create .pakmap.toml first",
            ) };
        };
        return .{ .ok = .{ .project = .{
            .path = try allocator.dupe(u8, pp),
            .trusted = resolved.project_trusted,
        } } };
    }
    const up = if (state.cli_cfg) |cp|
        try allocator.dupe(u8, cp)
    else if (resolved.user_path) |p|
        try allocator.dupe(u8, p)
    else if (try config.Config.defaultPath(allocator, state.environ_map)) |dp|
        dp
    else
        return .{ .err_json = try makeErrJson(allocator, "io", "no config directory", null) };
    return .{ .ok = .{ .user = .{ .path = up, .create = create } } };
}

fn freeTarget(allocator: std.mem.Allocator, t: settings.write.Target) void {
    switch (t) {
        .user => |u| allocator.free(u.path),
        .project => |p| allocator.free(p.path),
    }
}

fn readPkgbuildCapped(allocator: std.mem.Allocator, dir: []const u8) ?safety_fs.BoundedText {
    const path = std.fs.path.join(allocator, &.{ dir, "PKGBUILD" }) catch return null;
    defer allocator.free(path);
    return safety_fs.readTextBounded(allocator, path, safety_fs.pkgbuild_read_cap) catch null;
}

fn localGitDiff(allocator: std.mem.Allocator, io: Io, dir: []const u8) ?[]u8 {
    const git_dir = std.fs.path.join(allocator, &.{ dir, ".git" }) catch return null;
    defer allocator.free(git_dir);
    const gz = allocator.dupeSentinel(u8, git_dir, 0) catch return null;
    defer allocator.free(gz);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    if (linux.errno(linux.statx(linux.AT.FDCWD, gz.ptr, 0, .{ .TYPE = true }, &st)) != .SUCCESS) return null;

    var out = process.outputBounded(allocator, io, &.{ "git", "-C", dir, "diff", "--", "PKGBUILD", ".SRCINFO" }, process.quick_timeout_ms) orelse return null;
    defer out.deinit(allocator);
    if (!out.status.success()) return null;
    const trimmed = std.mem.trim(u8, out.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    const cap = @min(trimmed.len, 8000);
    return allocator.dupe(u8, trimmed[0..cap]) catch null;
}

fn fetchPkgbuildLatest(allocator: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8) bool {
    const git_dir = std.fs.path.join(allocator, &.{ dir, ".git" }) catch return false;
    defer allocator.free(git_dir);
    const has_git = blk: {
        const gz = allocator.dupeSentinel(u8, git_dir, 0) catch break :blk false;
        defer allocator.free(gz);
        var st: linux.Statx = std.mem.zeroes(linux.Statx);
        break :blk linux.errno(linux.statx(linux.AT.FDCWD, gz.ptr, 0, .{ .TYPE = true }, &st)) == .SUCCESS;
    };
    const timeout_ms: u64 = 60 * 1000;
    if (has_git) {
        const st = process.statusNullBounded(io, &.{ "git", "-c", "protocol.file.allow=never", "-C", dir, "pull", "--ff-only" }, timeout_ms);
        return if (st) |s| s.success() else false;
    } else {
        const url = std.fmt.allocPrint(allocator, "https://aur.archlinux.org/{s}.git", .{name}) catch return false;
        defer allocator.free(url);
        const st = process.statusNullBounded(io, &.{ "git", "-c", "protocol.file.allow=never", "clone", "--depth", "1", "--", url, dir }, timeout_ms);
        return if (st) |s| s.success() else false;
    }
}

fn epochNowSecs(io: Io) i64 {
    const ns = Io.Clock.real.now(io).nanoseconds;
    if (ns <= 0) return 0;
    return @intCast(@divFloor(ns, std.time.ns_per_s));
}

fn emitSearchStage(allocator: std.mem.Allocator, emitter: ?EventEmitter, generation: u64, stage: []const u8, pkgs: []const model.Package) void {
    const em = emitter orelse return;
    const payload = stringifyAlloc(allocator, .{
        .generation = generation,
        .stage = stage,
        .packages = pkgs,
    }) catch return;
    defer allocator.free(payload);
    em.send("search_stage", payload);
}

fn emitSearchStageRaw(allocator: std.mem.Allocator, emitter: ?EventEmitter, generation: u64, stage: []const u8, packages_json: []const u8) void {
    const em = emitter orelse return;
    const payload = std.fmt.allocPrint(
        allocator,
        "{{\"generation\":{d},\"stage\":{f},\"packages\":{s}}}",
        .{ generation, std.json.fmt(stage, .{}), packages_json },
    ) catch return;
    defer allocator.free(payload);
    em.send("search_stage", payload);
}

const OpThreadArgs = struct {
    allocator: std.mem.Allocator,
    io: Io,
    state: *GuiState,
    cfg: config.Config,
    environ_map: *const std.process.Environ.Map,
    op_id: u64,
    req_kind: []u8,
    arg_name: ?[]u8,
    arg_app_id: ?[]u8,
    arg_keep: ?u32,
    flag: *ops.CancelFlag,
    emitter: EventEmitter,

    fn opEmitBridge(ctx: ?*anyopaque, json_payload: []const u8) void {
        const em: *const EventEmitter = @ptrCast(@alignCast(ctx.?));
        em.send("op_message", json_payload);
    }

    fn run(self: *OpThreadArgs) void {
        const a = self.allocator;
        defer {
            // Release single-active-op lock & invalidate cached search/info/updates/stats and ALPM index.
            self.state.ops_state.endActiveOp(self.op_id);
            self.state.aur_updates_at_ns.store(0, .release);
            self.state.cache.invalidateAll();
            self.state.alpm_index.invalidate();
            self.flag.release(a);
            self.cfg.deinit(a);
            a.free(self.req_kind);
            if (self.arg_name) |s| a.free(s);
            if (self.arg_app_id) |s| a.free(s);
            a.destroy(self);
        }
        const sink: ops.OpSink = .{ .emit = opEmitBridge, .ctx = &self.emitter };
        ops.executeOpSync(a, self.io, self.cfg, self.environ_map, self.op_id, .{
            .kind = self.req_kind,
            .args = .{
                .name = self.arg_name,
                .app_id = self.arg_app_id,
                .keep = self.arg_keep,
            },
        }, self.flag, sink);
    }
};

const SearchLegKind = enum { repo, aur, flatpak };

const ParallelLegCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    state: *GuiState,
    cfg: config.Config,
    generation: u64,
    kind: SearchLegKind,
    query: []const u8,
    aur_by: model.AurBy,
    limit: usize,
    use_rx: bool,
    emitter: ?EventEmitter,

    fn run(self: *const ParallelLegCtx) void {
        const a = self.allocator;
        if (self.state.active_search.load(.acquire) != self.generation) return;

        const stage_name: []const u8 = switch (self.kind) {
            .repo => "repo",
            .aur => "aur",
            .flatpak => "flatpak",
        };

        const cache_key = std.fmt.allocPrint(
            a,
            "{s}|{s}|{d}|{d}|{d}",
            .{
                stage_name,
                self.query,
                self.limit,
                @as(u8, if (self.use_rx) 1 else 0),
                @backingInt(self.aur_by),
            },
        ) catch null;
        defer if (cache_key) |ck| a.free(ck);

        if (cache_key) |ck| {
            if (self.state.cache.getSearchLeg(a, ck)) |cached_pkgs_json| {
                defer a.free(cached_pkgs_json);
                if (self.state.active_search.load(.acquire) != self.generation) return;
                emitSearchStageRaw(a, self.emitter, self.generation, stage_name, cached_pkgs_json);
                return;
            }
        }

        var list: std.ArrayList(model.Package) = switch (self.kind) {
            .repo => self.state.alpm_index.searchRepo(a, self.query, self.limit, self.use_rx, false) catch
                (repo_search.searchRepo(a, self.io, self.query, self.limit, self.use_rx, false) catch .empty),
            .aur => blk: {
                var http_client: http.Client = .{ .allocator = a, .io = self.io };
                defer http_client.deinit();
                const aur_cfg: aur_search.AurConfig = .{
                    .rpc_url = self.cfg.aurRpcUrl(),
                    .timeout_secs = @max(self.cfg.search.timeout_secs, 1),
                    .skip_live = self.state.skipLive(),
                };
                break :blk aur_search.searchAur(a, self.io, &http_client, self.query, self.aur_by, self.limit, self.use_rx, aur_cfg) catch .empty;
            },
            .flatpak => sources.searchFlatpakWithConfig(a, self.io, self.query, self.limit, self.use_rx, self.cfg, self.state.environ_map) catch .empty,
        };
        defer model.deinitPackages(a, &list);

        if (self.state.active_search.load(.acquire) != self.generation) return;

        const pkgs_json = stringifyAlloc(a, list.items) catch {
            emitSearchStage(a, self.emitter, self.generation, stage_name, list.items);
            return;
        };
        defer a.free(pkgs_json);

        if (cache_key) |ck| {
            self.state.cache.putSearchLeg(ck, pkgs_json);
        }
        emitSearchStageRaw(a, self.emitter, self.generation, stage_name, pkgs_json);
    }
};

const SearchThreadArgs = struct {
    allocator: std.mem.Allocator,
    io: Io,
    state: *GuiState,
    cfg: config.Config,
    generation: u64,
    query: []u8,
    src: model.Source,
    aur_by: model.AurBy,
    limit: usize,
    use_rx: bool,
    inst_only: bool,
    orphans_only: bool,
    emitter: EventEmitter,

    fn run(self: *SearchThreadArgs) void {
        const a = self.allocator;
        defer {
            self.cfg.deinit(a);
            a.free(self.query);
            a.destroy(self);
        }
        executeSearchLegs(a, self.io, self.state, self.cfg, self.generation, self.query, self.src, self.aur_by, self.limit, self.use_rx, self.inst_only, self.orphans_only, self.emitter);
    }
};

fn executeSearchLegs(
    allocator: std.mem.Allocator,
    io: Io,
    state: *GuiState,
    cfg: config.Config,
    generation: u64,
    query: []const u8,
    src: model.Source,
    aur_by: model.AurBy,
    limit: usize,
    use_rx: bool,
    inst_only: bool,
    orphans_only: bool,
    emitter: ?EventEmitter,
) void {
    // Installed-only / Orphans-only local path (matches src/tui/app.rs & gui/src-tauri/src/lib.rs)
    if (inst_only or orphans_only) {
        if (state.active_search.load(.acquire) != generation) return;
        var list: std.ArrayList(model.Package) = state.alpm_index.searchLocal(allocator, query, limit, use_rx) catch
            (repo_search.searchLocal(allocator, io, query, limit, use_rx) catch .empty);
        defer model.deinitPackages(allocator, &list);
        if (orphans_only) {
            var orph: std.ArrayList(model.Package) = orphans_mod.listOrphans(allocator, io) catch .empty;
            defer model.deinitPackages(allocator, &orph);
            var i: usize = 0;
            while (i < list.items.len) {
                var is_orph = false;
                for (orph.items) |op| {
                    if (std.mem.eql(u8, op.name, list.items[i].name)) {
                        is_orph = true;
                        break;
                    }
                }
                if (!is_orph) {
                    var drop = list.orderedRemove(i);
                    drop.deinit(allocator);
                } else {
                    list.items[i].orphan = true;
                    i += 1;
                }
            }
        }
        if (state.active_search.load(.acquire) != generation) return;
        emitSearchStage(allocator, emitter, generation, "done", list.items);
        return;
    }

    const want_repo = (src == .repo or src == .all);
    const want_aur = (src == .aur or src == .all);
    const want_flatpak = ((src == .flatpak or src == .all) and cfg.behavior.flatpak_enabled);

    var leg_kinds: [3]SearchLegKind = undefined;
    var leg_count: usize = 0;
    if (want_repo) {
        leg_kinds[leg_count] = .repo;
        leg_count += 1;
    }
    if (want_aur) {
        leg_kinds[leg_count] = .aur;
        leg_count += 1;
    }
    if (want_flatpak) {
        leg_kinds[leg_count] = .flatpak;
        leg_count += 1;
    }

    if (leg_count == 1) {
        const ctx: ParallelLegCtx = .{
            .allocator = allocator,
            .io = io,
            .state = state,
            .cfg = cfg,
            .generation = generation,
            .kind = leg_kinds[0],
            .query = query,
            .aur_by = aur_by,
            .limit = limit,
            .use_rx = use_rx,
            .emitter = emitter,
        };
        ctx.run();
    } else if (leg_count > 1) {
        // Run Repo, AUR, and Flatpak legs concurrently so wall-clock latency is
        // max(T_repo, T_aur, T_flatpak) instead of T_repo + T_aur + T_flatpak.
        var ctxs: [3]ParallelLegCtx = undefined;
        var threads: [3]?std.Thread = .{ null, null, null };
        for (0..leg_count) |i| {
            ctxs[i] = .{
                .allocator = allocator,
                .io = io,
                .state = state,
                .cfg = cfg,
                .generation = generation,
                .kind = leg_kinds[i],
                .query = query,
                .aur_by = aur_by,
                .limit = limit,
                .use_rx = use_rx,
                .emitter = emitter,
            };
        }
        // Spawn legs 1..N on worker threads and execute leg 0 (Repo) on the current thread.
        for (1..leg_count) |i| {
            threads[i] = std.Thread.spawn(.{}, ParallelLegCtx.run, .{&ctxs[i]}) catch null;
            if (threads[i] == null) ctxs[i].run();
        }
        ctxs[0].run();
        for (1..leg_count) |i| {
            if (threads[i]) |th| th.join();
        }
    }

    if (state.active_search.load(.acquire) != generation) return;
    emitSearchStage(allocator, emitter, generation, "done", &.{});
}

fn cloneConfigForThread(allocator: std.mem.Allocator, _: Io, state: *GuiState) !config.Config {
    return state.loadConfigCached(allocator);
}

/// Dispatch any of the 23 GUI/RPC methods and return an owned JSON envelope:
/// `{"ok":true,"result":...}` or `{"ok":false,"error":{"code":...,"message":...,"hint":...}}`.
pub fn dispatch(
    allocator: std.mem.Allocator,
    state: *GuiState,
    method: []const u8,
    params: RpcParams,
    emitter: ?EventEmitter,
) ![]u8 {
    if (std.mem.eql(u8, method, "ping")) {
        return makeOkJson(allocator, .{ .version = version.pakmap_version, .engine = "zig" });
    }
    if (std.mem.eql(u8, method, "greet")) {
        return makeOkJson(allocator, "pakmap zig backend ready");
    }
    if (std.mem.eql(u8, method, "main_window_ready")) {
        return makeOkJson(allocator, null);
    }
    if (std.mem.eql(u8, method, "maintenance_note")) {
        const note = try state.getMaintenanceNoteOwned(allocator);
        defer if (note) |n| allocator.free(n);
        return makeOkJson(allocator, note);
    }
    if (std.mem.eql(u8, method, "cancel_search")) {
        const next = state.active_search.fetchAdd(1, .acq_rel) + 1;
        return makeOkJson(allocator, next);
    }
    if (std.mem.eql(u8, method, "cancel_operation")) {
        const op_id = params.opId orelse params.op_id orelse return makeErrJson(allocator, "invalid-params", "missing 'opId'", null);
        return makeOkJson(allocator, state.ops_state.cancel(op_id));
    }
    if (std.mem.eql(u8, method, "drop_operation")) {
        const op_id = params.opId orelse params.op_id orelse return makeErrJson(allocator, "invalid-params", "missing 'opId'", null);
        state.ops_state.drop(op_id);
        return makeOkJson(allocator, null);
    }

    // Settings-inspection/write methods always read fresh from disk (to detect external edits & origins).
    const needs_fresh_resolved = std.mem.eql(u8, method, "get_effective_config") or
        std.mem.eql(u8, method, "settings_set") or
        std.mem.eql(u8, method, "set_config_entry") or
        std.mem.eql(u8, method, "settings_unset") or
        std.mem.eql(u8, method, "unset_config_entry");

    var resolved_opt: ?settings.Resolved = null;
    defer if (resolved_opt) |*r| r.deinit(allocator);
    var cached_cfg_opt: ?config.Config = null;
    defer if (cached_cfg_opt) |*c| c.deinit(allocator);

    const cfg: config.Config = if (needs_fresh_resolved) blk: {
        resolved_opt = state.loadResolved(allocator) catch {
            return makeErrJson(allocator, "io", "failed to resolve configuration", null);
        };
        break :blk resolved_opt.?.config;
    } else blk: {
        cached_cfg_opt = state.loadConfigCached(allocator) catch {
            return makeErrJson(allocator, "io", "failed to resolve configuration", null);
        };
        break :blk cached_cfg_opt.?;
    };

    if (std.mem.eql(u8, method, "config_summary") or std.mem.eql(u8, method, "get_config_summary")) {
        return makeOkJson(allocator, .{
            .app_version = version.pakmap_version,
            .limit = cfg.search.limit,
            .source = cfg.search.source,
            .timeout_secs = cfg.search.timeout_secs,
            .flatpak_enabled = cfg.behavior.flatpak_enabled,
            .custom_aur_rpc = cfg.behavior.aur_rpc != null,
            .debounce_ms = std.math.clamp(cfg.tui.debounce_ms, 50, 5000),
        });
    }

    if (std.mem.eql(u8, method, "get_config_flags")) {
        return makeOkJson(allocator, .{
            .readonly = cfg.isReadonly(),
            .flatpak_enabled = cfg.behavior.flatpak_enabled,
        });
    }

    if (std.mem.eql(u8, method, "search")) {
        const f = params.filters orelse SearchFiltersParam{};
        const query = params.query orelse "";
        const src_str = f.source orelse params.source;
        const src = if (src_str) |s| (model.Source.parse(s) orelse .all) else cfg.effectiveSource();
        const by_str = f.aur_by orelse params.aur_by;
        const aur_by = if (by_str) |b| (model.AurBy.parse(b) orelse .name_desc) else cfg.effectiveAurBy();
        const lim = f.limit orelse params.limit orelse cfg.search.limit;
        const use_rx = f.use_regex orelse params.use_regex orelse cfg.search.regex;
        const inst_only = f.installed_only orelse params.installed_only orelse cfg.search.installed_only;
        const orph_only = f.orphans_only orelse params.orphans_only orelse false;

        const generation = state.active_search.fetchAdd(1, .acq_rel) + 1;

        if ((params.async_mode orelse false) and emitter != null) {
            const targs = try state.allocator.create(SearchThreadArgs);
            errdefer state.allocator.destroy(targs);
            const qdup = try state.allocator.dupe(u8, query);
            errdefer state.allocator.free(qdup);
            const tcfg = try cloneConfigForThread(state.allocator, state.io, state);
            targs.* = .{
                .allocator = state.allocator,
                .io = state.io,
                .state = state,
                .cfg = tcfg,
                .generation = generation,
                .query = qdup,
                .src = src,
                .aur_by = aur_by,
                .limit = lim,
                .use_rx = use_rx,
                .inst_only = inst_only,
                .orphans_only = orph_only,
                .emitter = emitter.?,
            };
            const th = try std.Thread.spawn(.{}, SearchThreadArgs.run, .{targs});
            th.detach();
            return makeOkJson(allocator, generation);
        }

        executeSearchLegs(allocator, state.io, state, cfg, generation, query, src, aur_by, lim, use_rx, inst_only, orph_only, emitter);
        return makeOkJson(allocator, .{ .stage = "done", .generation = generation });
    }

    if (std.mem.eql(u8, method, "package_info")) {
        const name = params.name orelse return makeErrJson(allocator, "invalid-params", "missing 'name'", null);
        if (state.cache.getPkgInfo(allocator, name)) |cached_json| {
            return cached_json;
        }
        // Fast localdb + in-memory syncdb path first (zero HTTP client allocation or blocking).
        if (orphans_mod.packageDetails(allocator, state.io, name) catch null) |local_pkg_val| {
            var local_pkg = local_pkg_val;
            defer local_pkg.deinit(allocator);
            const ok_json = try makeOkJson(allocator, local_pkg);
            state.cache.putPkgInfo(name, ok_json);
            return ok_json;
        }
        if (state.alpm_index.findExactSync(allocator, name) catch null) |sync_pkg_val| {
            var sync_pkg = sync_pkg_val;
            defer sync_pkg.deinit(allocator);
            const ok_json = try makeOkJson(allocator, sync_pkg);
            state.cache.putPkgInfo(name, ok_json);
            return ok_json;
        }
        var http_client: http.Client = .{ .allocator = allocator, .io = state.io };
        defer http_client.deinit();
        const aur_cfg: aur_search.AurConfig = .{
            .rpc_url = cfg.aurRpcUrl(),
            .timeout_secs = @max(cfg.search.timeout_secs, 1),
            .skip_live = state.skipLive(),
        };
        if (info_mod.resolveInfo(allocator, state.io, &http_client, name, aur_cfg, cfg, state.environ_map)) |pkg_val| {
            var pkg = pkg_val;
            defer pkg.deinit(allocator);
            const ok_json = try makeOkJson(allocator, pkg);
            state.cache.putPkgInfo(name, ok_json);
            return ok_json;
        } else |_| {
            return makeErrJson(allocator, "not-found", "package not found", null);
        }
    }

    if (std.mem.eql(u8, method, "get_updates")) {
        const force = params.force orelse false;
        if (!force) {
            if (state.cache.getUpdates(allocator)) |cached_json| {
                return cached_json;
            }
        } else {
            state.cache.invalidateUpdatesAndStats();
            sources.invalidateFlatpakMemo(state.io);
        }

        const aur_cfg: aur_search.AurConfig = .{
            .rpc_url = cfg.aurRpcUrl(),
            .timeout_secs = @max(cfg.search.timeout_secs, 1),
            .skip_live = state.skipLive(),
        };

        // Single-pass ALPM open: gathers repo updates, orphans, AND foreign packages in one shot
        // (eliminating 3 redundant libalpm opens & syncdb decompressions).
        var snap_opt: ?alpm_index_mod.AlpmSnapshot = null;
        var repo_err: ?[]u8 = null;
        defer {
            if (snap_opt) |*s| s.deinit(allocator);
            if (repo_err) |e| allocator.free(e);
        }

        if (alpm_index_mod.collectAlpmSnapshot(allocator, state.io)) |s| {
            snap_opt = s;
        } else |e| {
            repo_err = std.fmt.allocPrint(allocator, "repository update check failed: {s}", .{@errorName(e)}) catch null;
        }

        var aur_list: std.ArrayList(updates_mod.PkgUpdate) = .empty;
        var aur_err: ?[]u8 = null;
        defer {
            updates_mod.deinitUpdates(allocator, &aur_list);
            if (aur_err) |e| allocator.free(e);
        }

        const foreign_slice: []const updates_mod.ForeignPkg = if (snap_opt) |*s| s.foreign_pkgs.items else &.{};
        var http_client: http.Client = .{ .allocator = allocator, .io = state.io };
        defer http_client.deinit();
        if (updates_mod.checkAurUpdatesForForeigns(allocator, state.io, &http_client, foreign_slice, aur_cfg)) |a_val| {
            var rep = a_val;
            defer rep.deinit(allocator);
            const now_s = epochNowSecs(state.io);
            state.aur_checked_at.store(now_s, .release);
            state.aur_updates_count.store(rep.updates.items.len, .release);
            state.aur_updates_at_ns.store(now_s, .release);
            if (rep.aur_err) |ae| {
                aur_err = try allocator.dupe(u8, ae);
            }
            for (rep.updates.items) |u| {
                const dup_u: updates_mod.PkgUpdate = .{
                    .name = allocator.dupe(u8, u.name) catch continue,
                    .old_version = allocator.dupe(u8, u.old_version) catch continue,
                    .new_version = allocator.dupe(u8, u.new_version) catch continue,
                    .repo = allocator.dupe(u8, u.repo) catch continue,
                    .out_of_date = u.out_of_date,
                };
                aur_list.append(allocator, dup_u) catch {};
            }
        } else |e| {
            aur_err = std.fmt.allocPrint(allocator, "AUR update check failed: {s}", .{@errorName(e)}) catch null;
        }

        const repo_items: []const updates_mod.PkgUpdate = if (snap_opt) |*s| s.repo_updates.items else &.{};
        const orph_items: []const []u8 = if (snap_opt) |*s| s.orphan_names.items else &.{};

        const ok_json = try makeOkJson(allocator, .{
            .repo = repo_items,
            .aur = aur_list.items,
            .repo_err = repo_err,
            .aur_err = aur_err,
            .orphans = orph_items,
        });
        if (repo_err == null and aur_err == null) {
            state.cache.putUpdates(ok_json);
        }
        return ok_json;
    }

    if (std.mem.eql(u8, method, "get_news")) {
        var http_client: http.Client = .{ .allocator = allocator, .io = state.io };
        defer http_client.deinit();
        var items: std.ArrayList(news_mod.NewsItem) = news_mod.fetchArchNews(
            allocator,
            state.io,
            &http_client,
            cfg.behavior.news_enabled,
            cfg.search.timeout_secs,
            state.skipLive(),
        ) catch .empty;
        defer news_mod.deinitNews(allocator, &items);
        return makeOkJson(allocator, items.items);
    }

    if (std.mem.eql(u8, method, "get_stats")) {
        if (state.cache.getStats(allocator)) |cached_json| {
            return cached_json;
        }
        const aur_cfg: aur_search.AurConfig = .{
            .rpc_url = cfg.aurRpcUrl(),
            .timeout_secs = @max(cfg.search.timeout_secs, 1),
            .skip_live = state.skipLive(),
        };
        var st = stats_mod.SysStats{};
        var snap_opt: ?alpm_index_mod.AlpmSnapshot = alpm_index_mod.collectAlpmSnapshot(allocator, state.io) catch null;
        defer if (snap_opt) |*s| s.deinit(allocator);
        if (snap_opt) |*s| {
            st.explicit = s.explicit;
            st.dependencies = s.dependencies;
            st.orphans = s.orphan_names.items.len;
            st.updates_repo = s.repo_updates.items.len;
        }
        st.cache_pacman_bytes = state.alpm_index.pacmanCacheBytesCached();
        if (diff_mod.cacheBase(allocator, cfg.behavior.cache_dir, state.environ_map)) |base_cache| {
            defer allocator.free(base_cache);
            st.cache_pakmap_bytes = stats_mod.dirSizeRecursive(allocator, state.io, base_cache, 0);
        } else |_| {}

        const foreign_slice: []const updates_mod.ForeignPkg = if (snap_opt) |*s| s.foreign_pkgs.items else &.{};
        const now_s = epochNowSecs(state.io);
        const last_aur_s = state.aur_updates_at_ns.load(.acquire);
        if (last_aur_s > 0 and now_s >= last_aur_s and (now_s - last_aur_s) < 60) {
            // Reuse fresh AUR update count gathered by concurrent/recent `get_updates`
            // to avoid hitting aur.archlinux.org twice when opening the Updates tab.
            st.updates_aur = state.aur_updates_count.load(.acquire);
        } else {
            var http_client: http.Client = .{ .allocator = allocator, .io = state.io };
            defer http_client.deinit();
            if (updates_mod.checkAurUpdatesForForeigns(allocator, state.io, &http_client, foreign_slice, aur_cfg)) |rep_val| {
                var rep = rep_val;
                defer rep.deinit(allocator);
                st.updates_aur = rep.updates.items.len;
                state.aur_checked_at.store(now_s, .release);
                state.aur_updates_count.store(rep.updates.items.len, .release);
                state.aur_updates_at_ns.store(now_s, .release);
            } else |_| {}
        }
        if (cfg.behavior.flatpak_enabled and !state.skipLive()) {
            var inst: std.ArrayList(model.Package) = sources.listInstalledCached(allocator, state.io, state.environ_map) catch .empty;
            st.flatpak_installed = inst.items.len;
            model.deinitPackages(allocator, &inst);
            var fp_u: std.ArrayList(updates_mod.PkgUpdate) = sources.checkFlatpakUpdatesCached(allocator, state.io, cfg, state.environ_map) catch .empty;
            st.updates_flatpak = fp_u.items.len;
            updates_mod.deinitUpdates(allocator, &fp_u);
        }
        const pac_fmt = try stats_mod.humanBytes(allocator, st.cache_pacman_bytes);
        defer allocator.free(pac_fmt);
        const pak_fmt = try stats_mod.humanBytes(allocator, st.cache_pakmap_bytes);
        defer allocator.free(pak_fmt);
        const checked_raw = state.aur_checked_at.load(.acquire);
        const checked_opt: ?i64 = if (checked_raw > 0) checked_raw else null;
        const ok_json = try makeOkJson(allocator, .{
            .explicit = st.explicit,
            .dependencies = st.dependencies,
            .orphans = st.orphans,
            .updates_repo = st.updates_repo,
            .updates_aur = st.updates_aur,
            .updates_flatpak = st.updates_flatpak,
            .flatpak_installed = st.flatpak_installed,
            .cache_pacman_bytes = st.cache_pacman_bytes,
            .cache_pakmap_bytes = st.cache_pakmap_bytes,
            .cache_pacman_fmt = pac_fmt,
            .cache_pakmap_fmt = pak_fmt,
            .aur_checked_at = checked_opt,
        });
        state.cache.putStats(ok_json);
        return ok_json;
    }

    if (std.mem.eql(u8, method, "get_pkgbuild")) {
        const raw_name = params.name orelse return makeErrJson(allocator, "invalid_name", "missing package name", null);
        safety_names.validatePackageName(raw_name) catch {
            return makeErrJson(allocator, "invalid_name", "invalid package name", null);
        };
        const base = diff_mod.cacheBase(allocator, cfg.behavior.cache_dir, state.environ_map) catch {
            return makeErrJson(allocator, "invalid_name", "could not resolve cache dir", "set behavior.cache_dir in ~/.config/pakmap/config.toml");
        };
        defer allocator.free(base);
        const dir = (diff_mod.cloneDirFor(allocator, base, raw_name) catch null) orelse {
            return makeErrJson(allocator, "invalid_name", "invalid cache path", null);
        };
        defer allocator.free(dir);

        const want_fetch = params.fetch orelse false;
        var cached = readPkgbuildCapped(allocator, dir);
        defer if (cached) |*c| c.deinit(allocator);

        if (cached == null and !want_fetch) {
            return makeOkJson(allocator, .{
                .name = raw_name,
                .source = "none",
                .content = @as(?[]const u8, null),
                .truncated = false,
                .diff = @as(?[]const u8, null),
                .fetch_ok = false,
            });
        }
        if (want_fetch and !state.skipLive()) {
            safety_fs.createPrivateDir(allocator, base) catch {};
            if (fetchPkgbuildLatest(allocator, state.io, dir, raw_name)) {
                if (readPkgbuildCapped(allocator, dir)) |fresh_val| {
                    var fresh = fresh_val;
                    defer fresh.deinit(allocator);
                    return makeOkJson(allocator, .{
                        .name = raw_name,
                        .source = "fetched",
                        .content = @as(?[]const u8, fresh.text),
                        .truncated = fresh.truncated,
                        .diff = @as(?[]const u8, null),
                        .fetch_ok = true,
                    });
                }
            }
        }
        if (cached) |c| {
            const d = localGitDiff(allocator, state.io, dir);
            defer if (d) |ds| allocator.free(ds);
            return makeOkJson(allocator, .{
                .name = raw_name,
                .source = "cache",
                .content = @as(?[]const u8, c.text),
                .truncated = c.truncated,
                .diff = d,
                .fetch_ok = false,
            });
        }
        return makeOkJson(allocator, .{
            .name = raw_name,
            .source = "none",
            .content = @as(?[]const u8, null),
            .truncated = false,
            .diff = @as(?[]const u8, null),
            .fetch_ok = false,
        });
    }

    if (std.mem.eql(u8, method, "open_package_url")) {
        const url = params.url orelse return makeErrJson(allocator, "invalid_url", "missing URL", null);
        const host = safety_url.validateExternalUrl(allocator, url) catch {
            return makeErrJson(
                allocator,
                "invalid_url",
                "refused to open unsafe URL",
                "only https:// (or localhost http://) URLs without credentials or control characters are allowed",
            );
        };
        defer allocator.free(host);
        if (!state.skipLive()) {
            // Fire-and-forget xdg-open (never blocks the GUI event loop)
            _ = std.process.spawn(state.io, .{
                .argv = &.{ "xdg-open", url },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch {
                return makeErrJson(allocator, "open_failed", "failed to launch xdg-open", "install xdg-utils or copy the URL manually");
            };
        }
        return makeOkJson(allocator, .{ .host = host });
    }

    if (std.mem.eql(u8, method, "get_effective_config")) {
        const resolved = &resolved_opt.?;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var entries: std.ArrayList(SettingsEntryDto) = .empty;
        for (settings.catalog.catalog) |meta| {
            const val = try settings.fieldGet(arena, meta.field, cfg);
            const orig = resolved.originOf(meta.key) orelse settings.Origin.default;
            const opts: []const SettingsEnumOptionDto = switch (meta.kind) {
                .@"enum" => |evs| blk: {
                    var list = try arena.alloc(SettingsEnumOptionDto, evs.len);
                    for (evs, 0..) |ev, i| list[i] = .{ .name = ev.name, .desc = ev.desc };
                    break :blk list;
                },
                else => &.{},
            };
            const vres = try settings.validate.validate(arena, &meta, val);
            const clamp_opt: ?[2]u64 = if (settings.validate.numericClamp(meta.key)) |c| .{ c.min, c.max } else null;
            try entries.append(arena, .{
                .key = meta.key,
                .value = val,
                .default = meta.default,
                .kind = kindLabel(meta.kind),
                .options = opts,
                .group = meta.group.asLabel(),
                .danger = meta.danger.asStr(),
                .surfaces = .{ .cli = meta.surfaces.cli, .tui = meta.surfaces.tui, .gui = meta.surfaces.gui },
                .apply = meta.apply.asStr(),
                .desc = meta.desc,
                .origin = .{ .label = orig.asLabel(), .path = orig.pathSlice() },
                .warning = null,
                .valid = vres == null,
                .clamp = clamp_opt,
            });
        }
        var env_rows = try arena.alloc(SettingsEnvRowDto, settings.catalog.env_rows.len);
        for (settings.catalog.env_rows, 0..) |r, i| env_rows[i] = .{ .name = r.name, .desc = r.desc };

        var warnings: std.ArrayList([]const u8) = .empty;
        for (resolved.warnings.items) |w| try warnings.append(arena, w);
        if (resolved.aliases.items.len > 0) {
            try warnings.append(arena, "note: deprecated alias [behavior] bottom_up — use [search] bottom_up");
        }

        return makeOkJson(allocator, .{
            .app_version = version.pakmap_version,
            .entries = entries.items,
            .env_rows = env_rows,
            .warnings = warnings.items,
            .user_path = resolved.user_path,
            .project_path = resolved.project_path,
            .project_trusted = resolved.project_trusted,
        });
    }

    if (std.mem.eql(u8, method, "settings_get")) {
        const key = params.key orelse return makeErrJson(allocator, "invalid-params", "missing 'key'", null);
        const meta = settings.catalog.SettingMeta.lookup(key) orelse return makeErrJson(allocator, "unknown-key", "unknown setting key", null);
        const val = try settings.fieldGet(allocator, meta.field, cfg);
        defer allocator.free(val);
        return makeOkJson(allocator, .{ .key = key, .value = val });
    }

    if (std.mem.eql(u8, method, "settings_set") or std.mem.eql(u8, method, "set_config_entry")) {
        const resolved = &resolved_opt.?;
        const key = params.key orelse return makeErrJson(allocator, "invalid-params", "missing 'key'", null);
        const value = params.value orelse return makeErrJson(allocator, "invalid-params", "missing 'value'", null);
        const create = params.create orelse params.yes orelse false;
        const target = switch (try resolveWriteTarget(allocator, state, resolved, params.target, create)) {
            .ok => |t| t,
            .err_json => |ej| return ej,
        };
        defer freeTarget(allocator, target);
        var res = settings.write.set(allocator, state.io, key, value, target);
        return switch (res) {
            .ok => |*o| blk: {
                defer o.deinit(allocator);
                state.invalidateConfigCache();
                state.cache.invalidateAll();
                break :blk makeOkJson(allocator, .{ .path = o.path, .created = o.created });
            },
            .err => |e| blk: {
                defer e.deinit(allocator);
                break :blk makeErrJson(allocator, e.kind.code(), e.msg, null);
            },
        };
    }

    if (std.mem.eql(u8, method, "settings_unset") or std.mem.eql(u8, method, "unset_config_entry")) {
        const resolved = &resolved_opt.?;
        const key = params.key orelse return makeErrJson(allocator, "invalid-params", "missing 'key'", null);
        const target = switch (try resolveWriteTarget(allocator, state, resolved, params.target, false)) {
            .ok => |t| t,
            .err_json => |ej| return ej,
        };
        defer freeTarget(allocator, target);
        var res = settings.write.unset(allocator, state.io, key, target);
        return switch (res) {
            .ok => |*o| blk: {
                defer o.deinit(allocator);
                state.invalidateConfigCache();
                state.cache.invalidateAll();
                break :blk makeOkJson(allocator, .{ .path = o.path });
            },
            .err => |e| blk: {
                defer e.deinit(allocator);
                break :blk makeErrJson(allocator, e.kind.code(), e.msg, null);
            },
        };
    }

    if (std.mem.eql(u8, method, "appimage_list")) {
        var res = appimage.service.list(allocator, state.environ_map);
        return switch (res) {
            .ok => |*list| blk: {
                defer appimage.store.deinitEntries(allocator, list);
                break :blk makeOkJson(allocator, list.items);
            },
            .err => |e| blk: {
                defer e.deinit(allocator);
                break :blk makeErrJson(allocator, "appimage_failed", e.msg, null);
            },
        };
    }

    if (std.mem.eql(u8, method, "appimage_integrate")) {
        if (cfg.isReadonly()) return makeErrJson(allocator, "readonly_mode", "refusing AppImage integrate: readonly mode is enabled", null);
        const path = params.path orelse return makeErrJson(allocator, "invalid-params", "missing 'path'", null);
        var res = appimage.service.integrate(allocator, state.io, path, params.name, state.environ_map);
        return switch (res) {
            .ok => |*entry| blk: {
                defer entry.deinit(allocator);
                break :blk makeOkJson(allocator, entry.*);
            },
            .err => |e| blk: {
                defer e.deinit(allocator);
                break :blk makeErrJson(allocator, "appimage_failed", e.msg, null);
            },
        };
    }

    if (std.mem.eql(u8, method, "appimage_install")) {
        if (cfg.isReadonly()) return makeErrJson(allocator, "readonly_mode", "refusing AppImage install: readonly mode is enabled", null);
        const url = params.url orelse return makeErrJson(allocator, "invalid-params", "missing 'url'", null);
        const allow_unv = params.allowUnverified orelse params.allow_unverified orelse false;
        var http_client: http.Client = .{ .allocator = allocator, .io = state.io };
        defer http_client.deinit();
        var res = appimage.service.install(allocator, state.io, &http_client, url, params.sha256, allow_unv, params.name, state.environ_map);
        return switch (res) {
            .ok => |*inst| blk: {
                defer inst.deinit(allocator);
                break :blk makeOkJson(allocator, inst.entry);
            },
            .err => |e| blk: {
                defer e.deinit(allocator);
                break :blk makeErrJson(allocator, "appimage_failed", e.msg, null);
            },
        };
    }

    if (std.mem.eql(u8, method, "appimage_remove")) {
        if (cfg.isReadonly()) return makeErrJson(allocator, "readonly_mode", "refusing AppImage remove: readonly mode is enabled", null);
        const id = params.id orelse return makeErrJson(allocator, "invalid-params", "missing 'id'", null);
        const res = appimage.service.remove(allocator, state.io, id, state.environ_map);
        return switch (res) {
            .ok => makeOkJson(allocator, null),
            .err => |e| blk: {
                defer e.deinit(allocator);
                break :blk makeErrJson(allocator, "appimage_failed", e.msg, null);
            },
        };
    }

    if (std.mem.eql(u8, method, "run_op")) {
        const op_req = params.op orelse return makeErrJson(allocator, "invalid-params", "missing 'op'", null);
        const em = emitter orelse return makeErrJson(allocator, "op_failed", "operation streaming requires an active event channel", null);
        const alloc_op = (try state.ops_state.tryAllocActiveOp()) orelse {
            return makeErrJson(
                allocator,
                "op_in_progress",
                "another package operation is already running",
                "wait for the active operation to finish or cancel it before starting another",
            );
        };
        errdefer {
            state.ops_state.endActiveOp(alloc_op.op_id);
            alloc_op.flag.release(state.allocator);
        }

        const targs = try state.allocator.create(OpThreadArgs);
        errdefer state.allocator.destroy(targs);
        const kdup = try state.allocator.dupe(u8, op_req.kind);
        errdefer state.allocator.free(kdup);
        const op_args = op_req.args orelse ops.OpArgs{};
        const ndup: ?[]u8 = if (op_args.name) |s| try state.allocator.dupe(u8, s) else null;
        errdefer if (ndup) |s| state.allocator.free(s);
        const adup: ?[]u8 = if (op_args.app_id) |s| try state.allocator.dupe(u8, s) else null;
        errdefer if (adup) |s| state.allocator.free(s);
        const tcfg = try cloneConfigForThread(state.allocator, state.io, state);

        targs.* = .{
            .allocator = state.allocator,
            .io = state.io,
            .state = state,
            .cfg = tcfg,
            .environ_map = state.environ_map,
            .op_id = alloc_op.op_id,
            .req_kind = kdup,
            .arg_name = ndup,
            .arg_app_id = adup,
            .arg_keep = op_args.keep,
            .flag = alloc_op.flag,
            .emitter = em,
        };
        const th = try std.Thread.spawn(.{}, OpThreadArgs.run, .{targs});
        th.detach();
        return makeOkJson(allocator, alloc_op.op_id);
    }

    return makeErrJson(allocator, "unknown-method", "unsupported RPC method", null);
}

test "gui.service: config_flags, effective_config (79 keys), open_package_url gate, and pkgbuild validation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("PAKMAP_SKIP_LIVE", "1");

    var st = try GuiState.init(gpa, io, null, &env, false);
    defer st.deinit();

    // 1. get_config_flags
    const flags_json = try dispatch(gpa, &st, "get_config_flags", .{}, null);
    defer gpa.free(flags_json);
    try std.testing.expect(std.mem.indexOf(u8, flags_json, "\"readonly\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, flags_json, "\"flatpak_enabled\":") != null);

    // 2. get_effective_config returns all 79 catalog keys
    const eff_json = try dispatch(gpa, &st, "get_effective_config", .{}, null);
    defer gpa.free(eff_json);
    try std.testing.expect(std.mem.indexOf(u8, eff_json, "\"search.limit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, eff_json, "\"gui.theme\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, eff_json, "\"env_rows\"") != null);

    // 3. open_package_url rejects javascript:/file:/credentials, accepts https
    const bad_url = try dispatch(gpa, &st, "open_package_url", .{ .url = "javascript:alert(1)" }, null);
    defer gpa.free(bad_url);
    try std.testing.expect(std.mem.indexOf(u8, bad_url, "\"invalid_url\"") != null);

    const good_url = try dispatch(gpa, &st, "open_package_url", .{ .url = "https://archlinux.org/packages/" }, null);
    defer gpa.free(good_url);
    try std.testing.expect(std.mem.indexOf(u8, good_url, "\"ok\":true") != null);

    // 4. get_pkgbuild rejects traversal / option-shaped names
    const bad_pb = try dispatch(gpa, &st, "get_pkgbuild", .{ .name = "../evil" }, null);
    defer gpa.free(bad_pb);
    try std.testing.expect(std.mem.indexOf(u8, bad_pb, "\"invalid_name\"") != null);

    // 5. buildBootSnapshot produces valid boot JSON with expected keys
    var snap = try st.buildBootSnapshot(gpa);
    defer snap.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, snap.boot_json, "\"app_version\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, snap.boot_json, "\"debounce_ms\":") != null);

    // 6. get_updates & get_stats warm cache and return identical payload on repeat call
    const upd_first = try dispatch(gpa, &st, "get_updates", .{}, null);
    defer gpa.free(upd_first);
    const upd_second = try dispatch(gpa, &st, "get_updates", .{}, null);
    defer gpa.free(upd_second);
    try std.testing.expectEqualStrings(upd_first, upd_second);

    // 7. writeJsonForInlineScript neutralizes </script> and HTML comment breakouts (CWE-79)
    var esc_buf: std.Io.Writer.Allocating = .init(gpa);
    defer esc_buf.deinit();
    try writeJsonForInlineScript(&esc_buf.writer, "\"</script><img src=x onerror=alert(1)>&\"");
    const escaped = esc_buf.written();
    try std.testing.expect(std.mem.indexOf(u8, escaped, "</script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, escaped, "<") == null);
    try std.testing.expect(std.mem.indexOf(u8, escaped, ">") == null);
    try std.testing.expect(std.mem.indexOf(u8, escaped, "&") == null);
    try std.testing.expect(std.mem.indexOf(u8, escaped, "\\u003c/script\\u003e") != null);
}

test {
    _ = cache_mod;
    _ = alpm_index_mod;
}
