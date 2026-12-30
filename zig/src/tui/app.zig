//! Core TUI App state machine, non-blocking staged search/installed/updates workers,
//! action dispatcher, mouse support, and main render/event loop.
//! Mirrors `src/tui/app.rs` 1:1 with clean modular separation.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const model = @import("../model.zig");
const config = @import("../config.zig");
const cli_spec = @import("../cli/spec.zig");
const safety_text = @import("../safety/text.zig");
const repo_search = @import("../search/repo.zig");
const aur_search = @import("../search/aur.zig");
const orphans_mod = @import("../orphans.zig");
const updates_mod = @import("../updates.zig");
const sources = @import("../sources/mod.zig");
const news_mod = @import("../news.zig");
const clean_mod = @import("../install/clean.zig");
const settings_engine = @import("../settings/mod.zig");
const theme_mod = @import("theme.zig");
const input_mod = @import("input.zig");
const keys = @import("keys.zig");
const lens = @import("lens.zig");
const vx_runtime = @import("vx_runtime.zig");
const settings_modal = @import("settings.zig");
const ops = @import("ops.zig");
const vx_ui = @import("vx_ui.zig");
const vx_overlays = @import("vx_overlays.zig");

pub const ListState = struct {
    offset: usize = 0,
    selected_idx: ?usize = null,

    pub fn selected(self: ListState) ?usize {
        return self.selected_idx;
    }

    pub fn select(self: *ListState, idx: ?usize) void {
        self.selected_idx = idx;
        if (idx == null) self.offset = 0;
    }
};

pub const StatusKind = enum { info, success, warn, err };
pub const Focus = keys.Focus;
pub const Mode = keys.Mode;
pub const SortCycle = lens.SortCycle;

pub const OpEntry = struct {
    elapsed: []u8,
    action: []u8,
    target: []u8,
    result: []u8,
    duration: []u8,

    pub fn deinit(self: *OpEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.elapsed);
        allocator.free(self.action);
        allocator.free(self.target);
        allocator.free(self.result);
        allocator.free(self.duration);
    }
};

pub const SearchStage = enum { repo, aur, flatpak, done };

pub const LegView = struct {
    arrived: bool = false,
    count: usize = 0,
    err: ?[]u8 = null,

    pub fn deinit(self: *LegView, allocator: std.mem.Allocator) void {
        if (self.err) |e| allocator.free(e);
        self.err = null;
    }
};

pub const StagedLegs = struct {
    query: []u8,
    planned: [3]bool,
    legs: [3]LegView = .{ .{}, .{}, .{} },
    started_ns: i128,

    pub fn init(allocator: std.mem.Allocator, io: Io, query: []const u8, planned: [3]bool) !StagedLegs {
        return .{
            .query = try allocator.dupe(u8, query),
            .planned = planned,
            .started_ns = Io.Clock.awake.now(io).nanoseconds,
        };
    }

    pub fn deinit(self: *StagedLegs, allocator: std.mem.Allocator) void {
        allocator.free(self.query);
        for (&self.legs) |*l| l.deinit(allocator);
    }

    pub fn applyLeg(self: *StagedLegs, allocator: std.mem.Allocator, stage: SearchStage, count: usize, err_msg: ?[]const u8) void {
        const slot: usize = switch (stage) {
            .repo => 0,
            .aur => 1,
            .flatpak => 2,
            .done => return,
        };
        self.legs[slot].deinit(allocator);
        self.legs[slot] = .{
            .arrived = true,
            .count = count,
            .err = if (err_msg) |m| allocator.dupe(u8, m) catch null else null,
        };
    }
};

pub const Popup = union(enum) {
    none,
    info: model.Package,
    confirm: model.Package,
    confirm_remove: model.Package,
    confirm_refresh,
    confirm_upgrade,
    confirm_upgrade_one: struct { pkg: model.Package, old_version: []u8 },
    confirm_clean: struct {
        files: usize,
        bytes: u64,
        flatpak: bool,
        clones: clean_mod.ClonePlan,
    },
    help,
    message: []u8,
    op_log,
    history: usize,
    command_palette: struct {
        query: std.ArrayList(u8) = .empty,
        selected: usize = 0,
    },

    pub fn deinit(self: *Popup, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .info, .confirm, .confirm_remove => |*p| p.deinit(allocator),
            .confirm_upgrade_one => |*u| {
                u.pkg.deinit(allocator);
                allocator.free(u.old_version);
            },
            .message => |m| allocator.free(m),
            .command_palette => |*cp| cp.query.deinit(allocator),
            else => {},
        }
        self.* = .none;
    }

    pub fn class(self: *const Popup) ?keys.PopupClass {
        return switch (self.*) {
            .none => null,
            .confirm, .confirm_remove, .confirm_refresh, .confirm_upgrade, .confirm_upgrade_one, .confirm_clean => .confirm,
            .help => .help,
            .history => .history,
            .command_palette => .palette,
            else => .closable,
        };
    }
};

pub const SearchMsg = struct {
    search_id: u64,
    stage: SearchStage,
    query: []u8,
    packages: std.ArrayList(model.Package),
    err_msg: ?[]u8 = null,

    pub fn deinit(self: *SearchMsg, allocator: std.mem.Allocator) void {
        allocator.free(self.query);
        model.deinitPackages(allocator, &self.packages);
        if (self.err_msg) |e| allocator.free(e);
    }
};

/// Refcounted thread-safe search inbox shared between worker threads and the TUI
/// poll loop. Keeps itself alive until both `App` and every spawned worker have
/// released their reference, eliminating use-after-free on `App.deinit()`.
pub const SearchInbox = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    msgs: std.ArrayList(SearchMsg) = .empty,
    active_id: std.atomic.Value(u64) = .init(0),
    closed: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(usize) = .init(1),
    news_gen: std.atomic.Value(u64) = .init(0),
    news_done: bool = false,
    news_done_gen: u64 = 0,
    news_warn: ?[]u8 = null,

    pub fn create(allocator: std.mem.Allocator, io: Io) !*SearchInbox {
        const self = try allocator.create(SearchInbox);
        self.* = .{
            .allocator = allocator,
            .io = io,
        };
        return self;
    }

    pub fn acquire(self: *SearchInbox) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *SearchInbox) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            const a = self.allocator;
            for (self.msgs.items) |*m| m.deinit(a);
            self.msgs.deinit(a);
            if (self.news_warn) |w| a.free(w);
            a.destroy(self);
        }
    }

    pub fn close(self: *SearchInbox) void {
        self.active_id.store(std.math.maxInt(u64), .release);
        self.news_gen.store(std.math.maxInt(u64), .release);
        self.closed.store(true, .release);
        self.mutex.lockUncancelable(self.io);
        for (self.msgs.items) |*m| m.deinit(self.allocator);
        self.msgs.clearRetainingCapacity();
        if (self.news_warn) |w| {
            self.allocator.free(w);
            self.news_warn = null;
        }
        self.news_done = false;
        self.mutex.unlock(self.io);
    }

    pub fn setNewsResult(self: *SearchInbox, gen: u64, warn_text: ?[]u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed.load(.acquire) or self.news_gen.load(.acquire) != gen) {
            if (warn_text) |w| self.allocator.free(w);
            return;
        }
        if (self.news_warn) |old| self.allocator.free(old);
        self.news_warn = warn_text;
        self.news_done_gen = gen;
        self.news_done = true;
    }

    pub fn takeNewsResult(self: *SearchInbox, gen: u64) ?struct { warn: ?[]u8 } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.news_done or self.news_done_gen != gen) return null;
        const w = self.news_warn;
        self.news_warn = null;
        self.news_done = false;
        return .{ .warn = w };
    }

    pub fn isActive(self: *const SearchInbox, search_id: u64) bool {
        return !self.closed.load(.acquire) and self.active_id.load(.acquire) == search_id;
    }

    pub fn waitWorkers(self: *const SearchInbox) void {
        while (self.refs.load(.acquire) > 1) {
            std.Thread.yield() catch {};
        }
    }

    pub fn push(self: *SearchInbox, msg: SearchMsg) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed.load(.acquire) or self.active_id.load(.acquire) != msg.search_id) {
            var tmp = msg;
            tmp.deinit(self.allocator);
            return;
        }
        self.msgs.append(self.allocator, msg) catch {
            var tmp = msg;
            tmp.deinit(self.allocator);
        };
    }

    pub fn drain(self: *SearchInbox, out: *std.ArrayList(SearchMsg)) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        out.appendSlice(self.allocator, self.msgs.items) catch {
            for (self.msgs.items) |*m| m.deinit(self.allocator);
        };
        self.msgs.clearRetainingCapacity();
    }
};

/// Bounded 32-entry FIFO result cache matching Rust `App.search_cache`.
pub const SearchCache = struct {
    pub const Entry = struct {
        key: []u8,
        packages: std.ArrayList(model.Package),

        pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
            allocator.free(self.key);
            model.deinitPackages(allocator, &self.packages);
        }
    };

    pub const max_entries: usize = 32;
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *SearchCache, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.entries.deinit(allocator);
    }

    pub fn clear(self: *SearchCache, allocator: std.mem.Allocator) void {
        for (self.entries.items) |*e| e.deinit(allocator);
        self.entries.clearRetainingCapacity();
    }

    pub fn getClone(self: *const SearchCache, allocator: std.mem.Allocator, key: []const u8) ?std.ArrayList(model.Package) {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.key, key)) {
                var out: std.ArrayList(model.Package) = .empty;
                out.ensureTotalCapacity(allocator, e.packages.items.len) catch return null;
                for (e.packages.items) |p| {
                    const dup = p.clone(allocator) catch {
                        model.deinitPackages(allocator, &out);
                        return null;
                    };
                    out.appendAssumeCapacity(dup);
                }
                return out;
            }
        }
        return null;
    }

    pub fn putClone(self: *SearchCache, allocator: std.mem.Allocator, key: []const u8, pkgs: []const model.Package) void {
        // Remove existing entry for same key
        for (self.entries.items, 0..) |*e, idx| {
            if (std.mem.eql(u8, e.key, key)) {
                var old = self.entries.orderedRemove(idx);
                old.deinit(allocator);
                break;
            }
        }
        const kdup = allocator.dupe(u8, key) catch return;
        var cloned: std.ArrayList(model.Package) = .empty;
        cloned.ensureTotalCapacity(allocator, pkgs.len) catch {
            allocator.free(kdup);
            return;
        };
        for (pkgs) |p| {
            const dp = p.clone(allocator) catch {
                allocator.free(kdup);
                model.deinitPackages(allocator, &cloned);
                return;
            };
            cloned.appendAssumeCapacity(dp);
        }
        self.entries.append(allocator, .{ .key = kdup, .packages = cloned }) catch {
            allocator.free(kdup);
            model.deinitPackages(allocator, &cloned);
            return;
        };
        while (self.entries.items.len > max_entries) {
            var ev = self.entries.orderedRemove(0);
            ev.deinit(allocator);
        }
    }
};

pub fn plannedLegs(source: model.Source, installed_only: bool, flatpak_on: bool) [3]bool {
    const repo = (source != .aur and source != .flatpak);
    const aur = (source != .repo and source != .flatpak) and !installed_only;
    return .{ repo, aur, flatpak_on };
}

pub fn upgradeOldVersion(pkg: model.Package) ?[]const u8 {
    const d = pkg.description orelse return null;
    const idx = std.mem.indexOf(u8, d, " -> ") orelse return null;
    const old = std.mem.trim(u8, d[0..idx], " \t");
    return if (old.len == 0) null else old;
}

pub const App = struct {
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map = null,

    input: input_mod.TextInput = .{},
    packages: std.ArrayList(model.Package) = .empty,
    list_state: ListState = .{},
    focus: Focus = .search,
    mode: Mode = .search,
    popup: Popup = .none,
    popup_scroll: u16 = 0,
    frame_w: u16 = 80,
    frame_h: u16 = 24,

    settings: ?settings_modal.SettingsModal = null,
    cli_config: ?[]u8 = null,
    no_color_cli: bool = false,

    is_loading: bool = false,
    status: std.ArrayList(u8) = .empty,
    status_kind: StatusKind = .info,
    status_at_ns: i128 = 0,

    ops_log: std.ArrayList(OpEntry) = .empty,
    query_history: std.ArrayList([]u8) = .empty,
    last_click: ?struct { at_ns: i128, row: usize } = null,

    last_query: []u8,
    last_query_search: []u8,
    last_query_installed: []u8,
    last_query_updates: []u8,

    readonly: bool = false,
    orphans_only: bool = false,
    upgrade_warn: ?[]u8 = null,
    news_checking: bool = false,
    news_gen: u64 = 0,

    limit: usize = 50,
    source: model.Source = .all,
    aur_by: model.AurBy = .name_desc,
    use_regex: bool = false,
    installed_only: bool = false,
    no_color: bool = false,
    should_quit: bool = false,
    needs_search: bool = false,
    last_input_change_ns: i128 = 0,

    config: config.Config,
    theme_preset: theme_mod.Preset = .tokyo_night,

    inbox: *SearchInbox,
    search_id: u64 = 0,
    next_search_id: u64 = 0,
    staged_packages: std.ArrayList(model.Package) = .empty,
    staged_search_id: ?u64 = null,
    legs: ?StagedLegs = null,
    search_cache: SearchCache = .{},

    selected_remembered: ?[]u8 = null,
    filter_draft: ?input_mod.TextInput = null,
    filter_armed: ?[]u8 = null,
    sort: SortCycle = .arrival,

    debug_note: ?[]u8 = null,
    tui_debug: bool = false,
    dirty: bool = true,
    last_draw_ns: i128 = 0,

    pub fn init(allocator: std.mem.Allocator, io: Io, initial_query: []const u8) !App {
        var cfg = try config.Config.initDefault(allocator);
        errdefer cfg.deinit(allocator);
        var inp = try input_mod.TextInput.initWith(allocator, initial_query);
        errdefer inp.deinit(allocator);

        var status: std.ArrayList(u8) = .empty;
        errdefer status.deinit(allocator);
        try status.appendSlice(allocator, "Ready — type a query");

        const lq = try allocator.dupe(u8, "");
        errdefer allocator.free(lq);
        const lqs = try allocator.dupe(u8, "");
        errdefer allocator.free(lqs);
        const lqi = try allocator.dupe(u8, "");
        errdefer allocator.free(lqi);
        const lqu = try allocator.dupe(u8, "");
        errdefer allocator.free(lqu);

        const inbox = try SearchInbox.create(allocator, io);
        errdefer inbox.release();

        const now = Io.Clock.awake.now(io).nanoseconds;
        return .{
            .allocator = allocator,
            .io = io,
            .input = inp,
            .focus = if (initial_query.len == 0) .search else .list,
            .status = status,
            .status_at_ns = now,
            .last_query = lq,
            .last_query_search = lqs,
            .last_query_installed = lqi,
            .last_query_updates = lqu,
            .no_color = std.c.getenv("NO_COLOR") != null,
            .needs_search = initial_query.len > 0,
            .last_input_change_ns = now,
            .theme_preset = theme_mod.Preset.parse(cfg.theme.preset),
            .config = cfg,
            .inbox = inbox,
            .tui_debug = std.c.getenv("PAKMAP_TUI_DEBUG") != null,
            .last_draw_ns = now,
        };
    }

    pub fn initWithConfig(
        allocator: std.mem.Allocator,
        io: Io,
        initial_query: []const u8,
        opts: cli_spec.Cli,
        cfg: config.Config,
        environ_map: *const std.process.Environ.Map,
    ) !App {
        var app = try init(allocator, io, initial_query);
        errdefer app.deinit();

        app.environ_map = environ_map;
        app.limit = opts.limit;
        app.source = opts.source;
        app.aur_by = opts.by;
        app.use_regex = opts.regex;
        app.installed_only = opts.installed_only;
        app.sort = SortCycle.fromSortOrder(opts.sort);
        app.no_color = opts.no_color or cfg.theme.no_color or (environ_map.get("NO_COLOR") != null);
        app.no_color_cli = opts.no_color;
        app.readonly = opts.readonly or cfg.isReadonly();
        if (opts.config_path) |cp| app.cli_config = try allocator.dupe(u8, cp);

        // Copy config via shared settings_modal.cloneConfig (propagates errors)
        const cloned = try settings_modal.cloneConfig(allocator, cfg);
        app.config.deinit(allocator);
        app.config = cloned;
        app.theme_preset = theme_mod.Preset.parse(app.config.theme.preset);
        return app;
    }

    pub fn deinit(self: *App) void {
        const a = self.allocator;
        self.input.deinit(a);
        model.deinitPackages(a, &self.packages);
        self.popup.deinit(a);
        if (self.settings) |*m| m.deinit(a);
        if (self.cli_config) |c| a.free(c);
        self.status.deinit(a);
        for (self.ops_log.items) |*e| e.deinit(a);
        self.ops_log.deinit(a);
        for (self.query_history.items) |q| a.free(q);
        self.query_history.deinit(a);
        a.free(self.last_query);
        a.free(self.last_query_search);
        a.free(self.last_query_installed);
        a.free(self.last_query_updates);
        if (self.upgrade_warn) |w| a.free(w);
        model.deinitPackages(a, &self.staged_packages);
        if (self.legs) |*l| l.deinit(a);
        self.search_cache.deinit(a);
        if (self.selected_remembered) |s| a.free(s);
        if (self.filter_draft) |*fd| fd.deinit(a);
        if (self.filter_armed) |fa| a.free(fa);
        if (self.debug_note) |dn| a.free(dn);
        self.config.deinit(a);
        // Close inbox and release App's reference; last live worker frees it (no UAF)
        self.inbox.close();
        self.inbox.release();
    }

    pub fn theme(self: *const App) theme_mod.Theme {
        return theme_mod.Theme.fromPreset(self.theme_preset, self.no_color);
    }

    pub fn elapsedMsSince(self: *const App, since_ns: i128) u64 {
        const now = Io.Clock.awake.now(self.io).nanoseconds;
        if (now <= since_ns) return 0;
        return @intCast(@divTrunc(now - since_ns, std.time.ns_per_ms));
    }

    pub fn activeFilter(self: *const App) ?[]const u8 {
        if (self.filter_draft) |*fd| {
            return if (fd.value().len > 0) fd.value() else null;
        }
        if (self.filter_armed) |fa| {
            return if (fa.len > 0) fa else null;
        }
        return null;
    }

    pub fn viewIndices(self: *const App, allocator: std.mem.Allocator) !std.ArrayList(usize) {
        return try lens.computeViewIndices(allocator, self.packages.items, self.activeFilter(), self.sort);
    }

    pub fn viewLen(self: *const App) usize {
        var v = self.viewIndices(self.allocator) catch return 0;
        defer v.deinit(self.allocator);
        return v.items.len;
    }

    pub fn selectedPackageClone(self: *const App) ?model.Package {
        const sel = self.list_state.selected() orelse return null;
        var v = self.viewIndices(self.allocator) catch return null;
        defer v.deinit(self.allocator);
        if (sel >= v.items.len) return null;
        return self.packages.items[v.items[sel]].clone(self.allocator) catch null;
    }

    pub fn selectedPackageName(self: *const App) ?[]const u8 {
        const sel = self.list_state.selected() orelse return null;
        var v = self.viewIndices(self.allocator) catch return null;
        defer v.deinit(self.allocator);
        if (sel >= v.items.len) return null;
        return self.packages.items[v.items[sel]].name;
    }

    pub fn setStatus(self: *App, kind: StatusKind, text: []const u8) void {
        self.status.clearRetainingCapacity();
        self.status.appendSlice(self.allocator, text) catch {};
        self.status_kind = kind;
        self.status_at_ns = Io.Clock.awake.now(self.io).nanoseconds;
        self.dirty = true;
    }

    pub fn closePopup(self: *App) void {
        self.popup.deinit(self.allocator);
        self.popup_scroll = 0;
    }

    fn logOpFallible(self: *App, action: []const u8, target: []const u8, result: []const u8, duration: []const u8) !void {
        const secs: u64 = @intCast(@mod(@divFloor(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s), 86_400));
        const elapsed = try std.fmt.allocPrint(self.allocator, "{d:0>2}:{d:0>2}:{d:0>2}", .{ secs / 3600, (secs / 60) % 60, secs % 60 });
        errdefer self.allocator.free(elapsed);
        const dup_action = try self.allocator.dupe(u8, action);
        errdefer self.allocator.free(dup_action);
        const dup_target = try self.allocator.dupe(u8, target);
        errdefer self.allocator.free(dup_target);
        const dup_result = try self.allocator.dupe(u8, result);
        errdefer self.allocator.free(dup_result);
        const dup_duration = try self.allocator.dupe(u8, duration);
        errdefer self.allocator.free(dup_duration);

        try self.ops_log.append(self.allocator, .{
            .elapsed = elapsed,
            .action = dup_action,
            .target = dup_target,
            .result = dup_result,
            .duration = dup_duration,
        });
        while (self.ops_log.items.len > 20) {
            var old = self.ops_log.orderedRemove(0);
            old.deinit(self.allocator);
        }
    }

    pub fn logOp(self: *App, action: []const u8, target: []const u8, result: []const u8, duration: []const u8) void {
        self.logOpFallible(action, target, result, duration) catch {};
    }

    pub fn recordQuery(self: *App, query: []const u8) void {
        const q = std.mem.trim(u8, query, " \t\r\n");
        if (q.len == 0) return;
        if (self.query_history.items.len > 0 and std.mem.eql(u8, self.query_history.items[self.query_history.items.len - 1], q)) return;
        const dup = self.allocator.dupe(u8, q) catch return;
        self.query_history.append(self.allocator, dup) catch {
            self.allocator.free(dup);
            return;
        };
        while (self.query_history.items.len > 20) {
            self.allocator.free(self.query_history.orderedRemove(0));
        }
    }

    fn idleStatus(self: *const App, buf: []u8) []const u8 {
        const ro: []const u8 = if (self.readonly) " [RO]" else "";
        return switch (self.mode) {
            .search => std.fmt.bufPrint(buf, "Ready — type a query{s}", .{ro}) catch "Ready",
            .installed => std.fmt.bufPrint(buf, "Installed — empty filter shows all{s}", .{ro}) catch "Installed",
            .updates => std.fmt.bufPrint(buf, "Updates — empty filter shows all{s}", .{ro}) catch "Updates",
        };
    }

    fn expireStatus(self: *App) bool {
        if (self.status_kind == .success and self.elapsedMsSince(self.status_at_ns) >= 5000) {
            var b: [128]u8 = undefined;
            self.setStatus(.info, self.idleStatus(&b));
            return true;
        }
        return false;
    }

    pub fn shouldFetchResults(self: *const App) bool {
        return self.mode != .search or std.mem.trim(u8, self.input.value(), " \t\r\n").len > 0;
    }

    fn replaceStr(allocator: std.mem.Allocator, slot: *[]u8, val: []const u8) void {
        const dup = allocator.dupe(u8, val) catch return;
        allocator.free(slot.*);
        slot.* = dup;
    }

    pub fn clearQueries(self: *App) void {
        replaceStr(self.allocator, &self.last_query, "");
        replaceStr(self.allocator, &self.last_query_search, "");
        replaceStr(self.allocator, &self.last_query_installed, "");
        replaceStr(self.allocator, &self.last_query_updates, "");
    }

    fn sanitizeSlice(allocator: std.mem.Allocator, slot: *[]u8) void {
        if (safety_text.sanitizeTerminal(allocator, slot.*)) |s| {
            allocator.free(slot.*);
            slot.* = s;
        } else |_| {}
    }

    fn sanitizeOptSlice(allocator: std.mem.Allocator, slot: *?[]u8) void {
        if (slot.*) |v| {
            if (safety_text.sanitizeTerminal(allocator, v)) |s| {
                allocator.free(v);
                slot.* = s;
            } else |_| {}
        }
    }

    fn sanitizeOptList(allocator: std.mem.Allocator, slot: *?[][]u8) void {
        if (slot.*) |list| {
            for (list) |*item| sanitizeSlice(allocator, item);
        }
    }

    fn sanitizePackage(allocator: std.mem.Allocator, p: *model.Package) void {
        sanitizeSlice(allocator, &p.name);
        sanitizeSlice(allocator, &p.version);
        sanitizeSlice(allocator, &p.repo);
        sanitizeOptSlice(allocator, &p.description);
        sanitizeOptSlice(allocator, &p.arch);
        sanitizeOptSlice(allocator, &p.url);
        sanitizeOptSlice(allocator, &p.maintainer);
        sanitizeOptSlice(allocator, &p.reason);
        sanitizeOptList(allocator, &p.depends);
        sanitizeOptList(allocator, &p.optdepends);
        sanitizeOptList(allocator, &p.required_by);
        sanitizeOptList(allocator, &p.optional_for);
    }

    pub fn resyncKeepingRow(self: *App, keep: ?[]const u8) void {
        var v = self.viewIndices(self.allocator) catch return;
        defer v.deinit(self.allocator);
        if (v.items.len == 0) {
            self.list_state.select(null);
        } else {
            var found: ?usize = null;
            if (keep) |name| {
                for (v.items, 0..) |pi, pos| {
                    if (std.mem.eql(u8, self.packages.items[pi].name, name)) {
                        found = pos;
                        break;
                    }
                }
            }
            self.list_state.select(found orelse 0);
        }
        self.dirty = true;
    }

    pub fn resyncAfterViewChange(self: *App) void {
        const keep = if (self.selectedPackageName()) |n| self.allocator.dupe(u8, n) catch null else null;
        defer if (keep) |k| self.allocator.free(k);
        self.resyncKeepingRow(keep);
    }

    fn selectNext(self: *App) void {
        const len = self.viewLen();
        if (len == 0) return;
        const next = if (self.list_state.selected()) |i| (i + 1) % len else 0;
        self.list_state.select(next);
    }

    fn selectPrev(self: *App) void {
        const len = self.viewLen();
        if (len == 0) return;
        const prev = if (self.list_state.selected()) |i| (if (i == 0) len - 1 else i - 1) else 0;
        self.list_state.select(prev);
    }

    fn pageList(self: *App, delta: isize) void {
        const len = self.viewLen();
        if (len == 0) return;
        const reg = vx_ui.computeRegions(
            self.frame_w,
            self.frame_h,
            self.config.tui.show_tabs,
            @max(self.config.tui.layout_search, 2),
            @max(self.config.tui.layout_results_min, 4),
            self.filter_draft != null,
            self.config.tui.preview_pane,
        );
        const density = vx_ui.resolveRowDensity(self.config.tui.row_density, self.frame_w, self.frame_h);
        const inner_h = reg.list.height -| 2;
        const header_rows: u16 = if (self.config.tui.column_header and density == .wide and inner_h > 2) 1 else 0;
        const item_h: u16 = if (density == .compact) 1 else 2;
        const usable_rows = inner_h -| header_rows;
        const page: isize = @max(@as(isize, @intCast(usable_rows / item_h)), 1);
        const cur: isize = @intCast(self.list_state.selected() orelse 0);
        const next: usize = @intCast(std.math.clamp(cur + delta * page, 0, @as(isize, @intCast(len - 1))));
        self.list_state.select(next);
    }

    fn cmpUpdatesPkg(_: void, a: model.Package, b: model.Package) bool {
        const rc = std.ascii.orderIgnoreCase(a.repo, b.repo);
        if (rc != .eq) return rc == .lt;
        return std.ascii.orderIgnoreCase(a.name, b.name) == .lt;
    }

    pub fn applyResults(self: *App, incoming: std.ArrayList(model.Package), query: []const u8) void {
        self.applyResultsWithNote(incoming, query, null);
    }

    pub fn applyResultsWithNote(self: *App, incoming: std.ArrayList(model.Package), query: []const u8, leg_err_note: ?[]const u8) void {
        var pkgs = incoming;
        // Boundary display sanitization (CWE-150) across all rendered Package fields
        for (pkgs.items) |*p| sanitizePackage(self.allocator, p);

        if (self.mode == .updates) {
            if (pkgs.items.len > 1) {
                std.mem.sort(model.Package, pkgs.items, {}, cmpUpdatesPkg);
            }
            if (self.limit > 0 and pkgs.items.len > self.limit) {
                for (pkgs.items[self.limit..]) |*drop| drop.deinit(self.allocator);
                pkgs.items.len = self.limit;
            }
        }

        const keep = if (self.selected_remembered) |rem| blk: {
            self.selected_remembered = null;
            break :blk rem;
        } else if (self.selectedPackageName()) |n|
            self.allocator.dupe(u8, n) catch null
        else
            null;
        defer if (keep) |k| self.allocator.free(k);

        model.deinitPackages(self.allocator, &self.packages);
        self.packages = pkgs;
        self.resyncKeepingRow(keep);
        self.is_loading = false;
        replaceStr(self.allocator, &self.last_query, query);

        const total = self.packages.items.len;
        var sbuf: [256]u8 = undefined;
        const base_s: []const u8 = switch (self.mode) {
            .installed => blk: {
                replaceStr(self.allocator, &self.last_query_installed, query);
                break :blk if (total == 0)
                    (if (query.len == 0)
                        (if (self.orphans_only) "No orphans — system clean" else "No installed packages")
                    else
                        std.fmt.bufPrint(&sbuf, "No installed match for '{s}'", .{query}) catch "No match")
                else if (self.orphans_only)
                    std.fmt.bufPrint(&sbuf, "Orphans {d} (unrequired deps)", .{total}) catch "Orphans"
                else
                    std.fmt.bufPrint(&sbuf, "Installed {d} (local {d})", .{ total, total }) catch "Installed";
            },
            .updates => blk: {
                replaceStr(self.allocator, &self.last_query_updates, query);
                var aur_c: usize = 0;
                var fp_c: usize = 0;
                for (self.packages.items) |p| {
                    if (std.mem.eql(u8, p.repo, "aur")) aur_c += 1 else if (std.mem.eql(u8, p.repo, "flatpak")) fp_c += 1;
                }
                const repo_c = total -| aur_c -| fp_c;
                break :blk if (total == 0)
                    "System up to date"
                else
                    std.fmt.bufPrint(&sbuf, "Updates {d} (repo {d} aur {d} flatpak {d}) — U:upgrade all", .{ total, repo_c, aur_c, fp_c }) catch "Updates";
            },
            .search => blk: {
                replaceStr(self.allocator, &self.last_query_search, query);
                var aur_c: usize = 0;
                var fp_c: usize = 0;
                for (self.packages.items) |p| {
                    if (std.mem.eql(u8, p.repo, "aur")) aur_c += 1 else if (std.mem.eql(u8, p.repo, "flatpak")) fp_c += 1;
                }
                const repo_c = total -| aur_c -| fp_c;
                break :blk if (total == 0)
                    std.fmt.bufPrint(&sbuf, "No results for '{s}'", .{query}) catch "No results"
                else
                    std.fmt.bufPrint(&sbuf, "Found {d} (repo {d} aur {d} flatpak {d})", .{ total, repo_c, aur_c, fp_c }) catch "Found";
            },
        };

        if (leg_err_note) |note| {
            var wbuf: [384]u8 = undefined;
            const full = std.fmt.bufPrint(&wbuf, "{s} — {s} failed; showing the rest", .{ base_s, note }) catch base_s;
            self.setStatus(.warn, full);
        } else {
            self.setStatus(.info, base_s);
        }
    }

    pub fn switchModeTo(self: *App, next: Mode) void {
        switch (self.mode) {
            .search => replaceStr(self.allocator, &self.last_query_search, self.last_query),
            .installed => replaceStr(self.allocator, &self.last_query_installed, self.last_query),
            .updates => replaceStr(self.allocator, &self.last_query_updates, self.last_query),
        }
        if (self.selectedPackageName()) |n| {
            if (self.selected_remembered) |old| self.allocator.free(old);
            self.selected_remembered = self.allocator.dupe(u8, n) catch null;
        }
        self.mode = next;
        switch (self.mode) {
            .search => replaceStr(self.allocator, &self.last_query, self.last_query_search),
            .installed => replaceStr(self.allocator, &self.last_query, self.last_query_installed),
            .updates => replaceStr(self.allocator, &self.last_query, self.last_query_updates),
        }
        model.deinitPackages(self.allocator, &self.packages);
        model.deinitPackages(self.allocator, &self.staged_packages);
        self.staged_search_id = null;
        if (self.legs) |*l| {
            l.deinit(self.allocator);
            self.legs = null;
        }
        self.list_state.select(null);
        self.closePopup();
        var sbuf: [128]u8 = undefined;
        self.setStatus(.info, self.idleStatus(&sbuf));
        if (self.shouldFetchResults()) {
            self.is_loading = true;
            self.triggerSearch();
        } else {
            self.is_loading = false;
        }
        self.needs_search = false;
        self.dirty = true;
    }

    pub fn clearCache(self: *App) void {
        self.search_cache.clear(self.allocator);
    }

    fn cacheKey(self: *const App, query: []const u8) ![]u8 {
        return std.fmt.allocPrint(
            self.allocator,
            "{d}|{s}|{d}|{d}|{d}|{d}|{d}|{d}",
            .{
                @backingInt(self.mode),
                query,
                @intFromBool(self.orphans_only),
                @backingInt(self.source),
                @backingInt(self.aur_by),
                @intFromBool(self.use_regex),
                @intFromBool(self.installed_only),
                self.limit,
            },
        );
    }

    pub fn clearStagedAndLegs(self: *App) void {
        model.deinitPackages(self.allocator, &self.staged_packages);
        self.staged_search_id = null;
        if (self.legs) |*l| {
            l.deinit(self.allocator);
            self.legs = null;
        }
    }

    // ---- Non-blocking parallel background search/installed/updates workers --

    const BatchCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        inbox: *SearchInbox,
        search_id: u64,
        mode: Mode,
        query: []u8,
        limit: usize,
        source: model.Source,
        aur_by: model.AurBy,
        use_regex: bool,
        installed_only: bool,
        orphans_only: bool,
        flatpak_on: bool,
        cfg: config.Config,
        env_owned: ?std.process.Environ.Map,
        aur_rpc: []u8,
        timeout_secs: u64,
        skip_live: bool,
        refs: std.atomic.Value(usize) = .init(1),
        remaining_legs: std.atomic.Value(usize) = .init(0),

        fn acquire(self: *BatchCtx) void {
            _ = self.refs.fetchAdd(1, .monotonic);
        }

        fn release(self: *BatchCtx) void {
            if (self.refs.fetchSub(1, .acq_rel) == 1) {
                const a = self.allocator;
                const inbox = self.inbox;
                a.free(self.query);
                a.free(self.aur_rpc);
                self.cfg.deinit(a);
                if (self.env_owned) |*em| em.deinit();
                a.destroy(self);
                inbox.release();
            }
        }

        fn envPtr(self: *const BatchCtx) ?*const std.process.Environ.Map {
            return if (self.env_owned) |*em| em else null;
        }

        fn finishLeg(self: *BatchCtx) void {
            if (self.remaining_legs.fetchSub(1, .acq_rel) == 1) {
                pushIfActive(self, .done, .empty, null);
            }
        }
    };

    fn cloneEnvMap(allocator: std.mem.Allocator, src: ?*const std.process.Environ.Map) ?std.process.Environ.Map {
        const s = src orelse return null;
        var out = std.process.Environ.Map.init(allocator);
        var it = s.iterator();
        while (it.next()) |e| {
            out.put(e.key_ptr.*, e.value_ptr.*) catch {
                out.deinit();
                return null;
            };
        }
        return out;
    }

    fn installedWorkerMain(ctx: *BatchCtx) void {
        defer ctx.release();
        const a = ctx.allocator;
        const io = ctx.io;
        if (!ctx.inbox.isActive(ctx.search_id)) return;

        var list: std.ArrayList(model.Package) = repo_search.searchLocal(a, io, ctx.query, ctx.limit, ctx.use_regex) catch .empty;
        if (ctx.orphans_only) {
            var orph: std.ArrayList(model.Package) = orphans_mod.listOrphans(a, io) catch .empty;
            defer model.deinitPackages(a, &orph);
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
                    drop.deinit(a);
                } else {
                    list.items[i].orphan = true;
                    i += 1;
                }
            }
        }
        pushIfActive(ctx, .done, list, null);
    }

    fn repoLegMain(ctx: *BatchCtx) void {
        defer {
            ctx.finishLeg();
            ctx.release();
        }
        const a = ctx.allocator;
        const io = ctx.io;
        if (!ctx.inbox.isActive(ctx.search_id)) return;

        if (ctx.mode == .updates) {
            var repo_pkgs: std.ArrayList(model.Package) = .empty;
            var repo_err: ?[]u8 = null;
            if (updates_mod.checkRepoUpdates(a, io)) |u_val| {
                var u = u_val;
                defer updates_mod.deinitUpdates(a, &u);
                appendFilteredUpdates(a, &repo_pkgs, u.items, ctx.query);
            } else |e| {
                repo_err = a.dupe(u8, @errorName(e)) catch null;
            }
            pushIfActive(ctx, .repo, repo_pkgs, repo_err);
        } else {
            var repo_err: ?[]u8 = null;
            const repo_res: std.ArrayList(model.Package) = repo_search.searchRepo(a, io, ctx.query, ctx.limit, ctx.use_regex, ctx.installed_only) catch |e| blk: {
                repo_err = a.dupe(u8, @errorName(e)) catch null;
                break :blk .empty;
            };
            pushIfActive(ctx, .repo, repo_res, repo_err);
        }
    }

    fn aurLegMain(ctx: *BatchCtx) void {
        defer {
            ctx.finishLeg();
            ctx.release();
        }
        const a = ctx.allocator;
        const io = ctx.io;
        if (!ctx.inbox.isActive(ctx.search_id)) return;

        var http_client: http.Client = .{ .allocator = a, .io = io };
        defer http_client.deinit();
        const aur_cfg: aur_search.AurConfig = .{
            .rpc_url = ctx.aur_rpc,
            .timeout_secs = @max(ctx.timeout_secs, 1),
            .skip_live = ctx.skip_live,
        };

        if (ctx.mode == .updates) {
            var aur_pkgs: std.ArrayList(model.Package) = .empty;
            var aur_err: ?[]u8 = null;
            if (updates_mod.checkAurUpdates(a, io, &http_client, aur_cfg)) |rep_val| {
                var rep = rep_val;
                defer rep.deinit(a);
                appendFilteredUpdates(a, &aur_pkgs, rep.updates.items, ctx.query);
            } else |e| {
                aur_err = a.dupe(u8, @errorName(e)) catch null;
            }
            pushIfActive(ctx, .aur, aur_pkgs, aur_err);
        } else {
            var aur_err: ?[]u8 = null;
            const aur_res: std.ArrayList(model.Package) = aur_search.searchAur(
                a,
                io,
                &http_client,
                ctx.query,
                ctx.aur_by,
                ctx.limit,
                ctx.use_regex,
                aur_cfg,
            ) catch |e| blk: {
                aur_err = a.dupe(u8, @errorName(e)) catch null;
                break :blk .empty;
            };
            pushIfActive(ctx, .aur, aur_res, aur_err);
        }
    }

    fn flatpakLegMain(ctx: *BatchCtx) void {
        defer {
            ctx.finishLeg();
            ctx.release();
        }
        const a = ctx.allocator;
        const io = ctx.io;
        if (!ctx.inbox.isActive(ctx.search_id)) return;

        if (ctx.mode == .updates) {
            var fp_pkgs: std.ArrayList(model.Package) = .empty;
            var fp_err: ?[]u8 = null;
            if (sources.checkFlatpakUpdatesCached(a, io, ctx.cfg, ctx.envPtr())) |u_val| {
                var u = u_val;
                defer updates_mod.deinitUpdates(a, &u);
                appendFilteredUpdates(a, &fp_pkgs, u.items, ctx.query);
            } else |e| {
                fp_err = a.dupe(u8, @errorName(e)) catch null;
            }
            pushIfActive(ctx, .flatpak, fp_pkgs, fp_err);
        } else {
            var fp_err: ?[]u8 = null;
            const fp_pkgs: std.ArrayList(model.Package) = sources.searchFlatpakWithConfig(a, io, ctx.query, ctx.limit, ctx.use_regex, ctx.cfg, ctx.envPtr()) catch |e| blk: {
                fp_err = a.dupe(u8, @errorName(e)) catch null;
                break :blk .empty;
            };
            pushIfActive(ctx, .flatpak, fp_pkgs, fp_err);
        }
    }

    fn pushIfActive(ctx: *BatchCtx, stage: SearchStage, pkgs: std.ArrayList(model.Package), err_msg: ?[]u8) void {
        const a = ctx.allocator;
        if (!ctx.inbox.isActive(ctx.search_id)) {
            var p = pkgs;
            model.deinitPackages(a, &p);
            if (err_msg) |e| a.free(e);
            return;
        }
        const qdup = a.dupe(u8, ctx.query) catch {
            var p = pkgs;
            model.deinitPackages(a, &p);
            if (err_msg) |e| a.free(e);
            return;
        };
        ctx.inbox.push(.{
            .search_id = ctx.search_id,
            .stage = stage,
            .query = qdup,
            .packages = pkgs,
            .err_msg = err_msg,
        });
    }

    fn spawnLeg(ctx: *BatchCtx, comptime func: anytype) void {
        ctx.acquire();
        if (std.Thread.spawn(.{}, func, .{ctx})) |th| {
            th.detach();
        } else |_| {
            ctx.finishLeg();
            ctx.release();
        }
    }

    fn appendFilteredUpdates(allocator: std.mem.Allocator, out: *std.ArrayList(model.Package), items: []const updates_mod.PkgUpdate, query: []const u8) void {
        for (items) |u| {
            if (query.len > 0) {
                var matched = false;
                if (query.len <= u.name.len) {
                    var i: usize = 0;
                    while (i + query.len <= u.name.len) : (i += 1) {
                        if (std.ascii.eqlIgnoreCase(u.name[i .. i + query.len], query)) {
                            matched = true;
                            break;
                        }
                    }
                }
                if (!matched) continue;
            }
            var p = model.Package.minimal(allocator, u.name, u.new_version, u.repo) catch continue;
            p.installed = true;
            p.description = std.fmt.allocPrint(allocator, "{s} -> {s}", .{ u.old_version, u.new_version }) catch null;
            p.out_of_date = if (u.out_of_date) 1 else null;
            out.append(allocator, p) catch p.deinit(allocator);
        }
    }

    pub fn triggerSearch(self: *App) void {
        self.clearStagedAndLegs();
        const query = std.mem.trim(u8, self.input.value(), " \t\r\n");

        if (self.mode == .search and query.len == 0) {
            self.is_loading = false;
            model.deinitPackages(self.allocator, &self.packages);
            self.list_state.select(null);
            var b: [128]u8 = undefined;
            self.setStatus(.info, self.idleStatus(&b));
            return;
        }

        // Serve immediately from 32-entry FIFO result cache when available
        if (self.cacheKey(query)) |ck| {
            defer self.allocator.free(ck);
            if (self.search_cache.getClone(self.allocator, ck)) |cached_pkgs| {
                self.next_search_id +%= 1;
                if (self.next_search_id == 0) self.next_search_id = 1;
                self.search_id = self.next_search_id;
                self.inbox.active_id.store(self.search_id, .release);
                if (self.mode == .search) self.recordQuery(query);
                self.applyResults(cached_pkgs, query);
                return;
            }
        } else |_| {}

        self.is_loading = true;
        self.dirty = true;
        self.next_search_id +%= 1;
        if (self.next_search_id == 0) self.next_search_id = 1;
        self.search_id = self.next_search_id;
        self.inbox.active_id.store(self.search_id, .release);

        const fp_on = if (self.mode == .updates)
            self.config.behavior.flatpak_enabled
        else
            (self.source == .flatpak or self.source == .all) and !self.installed_only and self.config.behavior.flatpak_enabled;

        const planned = if (self.mode == .updates)
            plannedLegs(.all, false, fp_on)
        else
            plannedLegs(self.source, self.installed_only, fp_on);

        if (self.mode == .search) {
            self.legs = StagedLegs.init(self.allocator, self.io, query, planned) catch null;
            self.recordQuery(query);
        } else if (self.mode == .updates) {
            self.legs = StagedLegs.init(self.allocator, self.io, query, planned) catch null;
            self.setStatus(.info, "Checking for updates...");
        } else {
            self.setStatus(.info, if (self.orphans_only) "Listing orphans..." else "Listing installed packages...");
        }

        const ctx = self.allocator.create(BatchCtx) catch {
            self.is_loading = false;
            return;
        };
        const q_dup = self.allocator.dupe(u8, query) catch {
            self.allocator.destroy(ctx);
            self.is_loading = false;
            return;
        };
        const rpc_dup = self.allocator.dupe(u8, self.config.aurRpcUrl()) catch {
            self.allocator.free(q_dup);
            self.allocator.destroy(ctx);
            self.is_loading = false;
            return;
        };
        const cfg_clone = settings_modal.cloneConfig(self.allocator, self.config) catch {
            self.allocator.free(rpc_dup);
            self.allocator.free(q_dup);
            self.allocator.destroy(ctx);
            self.is_loading = false;
            return;
        };

        self.inbox.acquire();
        ctx.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .inbox = self.inbox,
            .search_id = self.search_id,
            .mode = self.mode,
            .query = q_dup,
            .limit = self.limit,
            .source = self.source,
            .aur_by = self.aur_by,
            .use_regex = self.use_regex,
            .installed_only = self.installed_only,
            .orphans_only = self.orphans_only,
            .flatpak_on = fp_on,
            .cfg = cfg_clone,
            .env_owned = cloneEnvMap(self.allocator, self.environ_map),
            .aur_rpc = rpc_dup,
            .timeout_secs = self.config.search.timeout_secs,
            .skip_live = if (self.environ_map) |env| env.get("PAKMAP_SKIP_LIVE") != null else std.c.getenv("PAKMAP_SKIP_LIVE") != null,
        };
        defer ctx.release();

        if (self.mode == .installed) {
            ctx.acquire();
            if (std.Thread.spawn(.{}, installedWorkerMain, .{ctx})) |th| {
                th.detach();
            } else |_| {
                ctx.release();
                self.is_loading = false;
            }
            return;
        }

        const total_legs: usize = @as(usize, @intFromBool(planned[0])) +
            @as(usize, @intFromBool(planned[1])) +
            @as(usize, @intFromBool(planned[2]));
        if (total_legs == 0) {
            pushIfActive(ctx, .done, .empty, null);
            return;
        }
        ctx.remaining_legs.store(total_legs, .release);

        if (planned[0]) spawnLeg(ctx, repoLegMain);
        if (planned[1]) spawnLeg(ctx, aurLegMain);
        if (planned[2]) spawnLeg(ctx, flatpakLegMain);
    }

    const NewsWorkerArgs = struct {
        allocator: std.mem.Allocator,
        io: Io,
        inbox: *SearchInbox,
        gen: u64,
        news_enabled: bool,
        timeout_secs: u64,
        skip_live: bool,
    };

    fn newsWorkerMain(args: *NewsWorkerArgs) void {
        const a = args.allocator;
        const io = args.io;
        const inbox = args.inbox;
        const gen = args.gen;
        const enabled = args.news_enabled;
        const timeout_secs = args.timeout_secs;
        const skip_live = args.skip_live;
        a.destroy(args);
        defer inbox.release();

        if (inbox.closed.load(.acquire) or inbox.news_gen.load(.acquire) != gen) return;

        var http_client: http.Client = .{ .allocator = a, .io = io };
        defer http_client.deinit();
        var news: std.ArrayList(news_mod.NewsItem) = news_mod.fetchArchNews(
            a,
            io,
            &http_client,
            enabled,
            timeout_secs,
            skip_live,
        ) catch .empty;
        defer news_mod.deinitNews(a, &news);

        var warn_text: ?[]u8 = null;
        const now_epoch: i64 = @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
        if (news_mod.hasIntervention(news.items, now_epoch, true)) {
            var wb: std.ArrayList(u8) = .empty;
            var count: usize = 0;
            for (news.items) |it| {
                if (!it.needs_action) continue;
                if (count > 0) wb.appendSlice(a, "; ") catch {};
                wb.appendSlice(a, it.title) catch {};
                count += 1;
                if (count >= 2) break;
            }
            warn_text = wb.toOwnedSlice(a) catch null;
        }
        inbox.setNewsResult(gen, warn_text);
    }

    fn formatLegErrors(allocator: std.mem.Allocator, legs: *const StagedLegs) ?[]u8 {
        const labels = [3][]const u8{ "repo", "aur", "flatpak" };
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var count: usize = 0;
        for (0..3) |i| {
            if (!legs.planned[i]) continue;
            if (legs.legs[i].err) |e| {
                if (count > 0) out.appendSlice(allocator, ", ") catch return null;
                const part = std.fmt.allocPrint(allocator, "{s} ({s})", .{ labels[i], e }) catch return null;
                defer allocator.free(part);
                out.appendSlice(allocator, part) catch return null;
                count += 1;
            }
        }
        if (count == 0) {
            out.deinit(allocator);
            return null;
        }
        return out.toOwnedSlice(allocator) catch null;
    }

    pub fn pollSearchResults(self: *App) void {
        if (self.news_checking) {
            if (self.inbox.takeNewsResult(self.news_gen)) |nr| {
                self.news_checking = false;
                if (self.upgrade_warn) |old| self.allocator.free(old);
                self.upgrade_warn = nr.warn;
                self.dirty = true;
            }
        }

        var pending: std.ArrayList(SearchMsg) = .empty;
        defer pending.deinit(self.allocator);
        self.inbox.drain(&pending);

        for (pending.items) |*msg| {
            if (msg.search_id != self.search_id) {
                msg.deinit(self.allocator);
                continue;
            }
            switch (msg.stage) {
                .done => {
                    if (self.tui_debug) {
                        if (self.legs) |*l| {
                            if (self.debug_note) |old| self.allocator.free(old);
                            self.debug_note = std.fmt.allocPrint(self.allocator, "last search observed at {d} ms", .{self.elapsedMsSince(l.started_ns)}) catch null;
                        }
                    }
                    const leg_err_note: ?[]u8 = if (self.legs) |*l| formatLegErrors(self.allocator, l) else null;
                    defer if (leg_err_note) |n| self.allocator.free(n);
                    const had_leg_err = leg_err_note != null;
                    if (self.legs) |*l| {
                        l.deinit(self.allocator);
                        self.legs = null;
                    }
                    const pkgs = if (msg.packages.items.len == 0) blk: {
                        const s = self.staged_packages;
                        self.staged_packages = .empty;
                        break :blk s;
                    } else blk: {
                        const p = msg.packages;
                        msg.packages = .empty;
                        break :blk p;
                    };
                    self.applyResultsWithNote(pkgs, msg.query, leg_err_note);
                    if (!had_leg_err) {
                        if (self.cacheKey(msg.query)) |ck| {
                            defer self.allocator.free(ck);
                            self.search_cache.putClone(self.allocator, ck, self.packages.items);
                        } else |_| {}
                    }
                    msg.deinit(self.allocator);
                },
                .repo, .aur, .flatpak => {
                    const cnt = msg.packages.items.len;
                    for (msg.packages.items) |*p| sanitizePackage(self.allocator, p);
                    if (self.staged_search_id != msg.search_id) {
                        model.deinitPackages(self.allocator, &self.staged_packages);
                        self.staged_packages = msg.packages;
                        msg.packages = .empty;
                        self.staged_search_id = msg.search_id;
                    } else {
                        for (msg.packages.items) |p| {
                            self.staged_packages.append(self.allocator, p) catch {
                                var tmp = p;
                                tmp.deinit(self.allocator);
                            };
                        }
                        msg.packages.clearRetainingCapacity();
                    }
                    if (self.legs) |*l| l.applyLeg(self.allocator, msg.stage, cnt, msg.err_msg);
                    // Stream arrived packages live into the visible list immediately so users
                    // see repo/AUR results in <1s instead of staring at a blank list waiting for Flatpak.
                    if (self.staged_packages.items.len > 0) {
                        var live: std.ArrayList(model.Package) = .empty;
                        var ok = true;
                        live.ensureTotalCapacity(self.allocator, self.staged_packages.items.len) catch {
                            ok = false;
                        };
                        if (ok) {
                            for (self.staged_packages.items) |p| {
                                const cp = p.clone(self.allocator) catch {
                                    ok = false;
                                    break;
                                };
                                live.appendAssumeCapacity(cp);
                            }
                        }
                        if (ok) {
                            if (self.mode == .updates) {
                                if (live.items.len > 1) std.mem.sort(model.Package, live.items, {}, cmpUpdatesPkg);
                                if (self.limit > 0 and live.items.len > self.limit) {
                                    for (live.items[self.limit..]) |*drop| drop.deinit(self.allocator);
                                    live.items.len = self.limit;
                                }
                            }
                            const keep = if (self.selectedPackageName()) |n| self.allocator.dupe(u8, n) catch null else null;
                            defer if (keep) |k| self.allocator.free(k);
                            model.deinitPackages(self.allocator, &self.packages);
                            self.packages = live;
                            self.resyncKeepingRow(keep);
                        } else {
                            model.deinitPackages(self.allocator, &live);
                        }
                    }
                    if (self.mode == .search) {
                        var ibuf: [160]u8 = undefined;
                        const interim = std.fmt.bufPrint(
                            &ibuf,
                            "Searching for '{s}' — {d} found so far...",
                            .{ msg.query, self.staged_packages.items.len },
                        ) catch "Searching...";
                        self.setStatus(.info, interim);
                    }
                    self.dirty = true;
                    msg.deinit(self.allocator);
                },
            }
        }
    }

    // ---- Event & Action Dispatch -------------------------------------------

    pub fn openSettings(self: *App) void {
        var resolved = settings_engine.resolve(self.allocator, self.io, self.cli_config, self.environ_map) catch return;
        defer resolved.deinit(self.allocator);
        if (self.settings) |*old| old.deinit(self.allocator);
        self.settings = settings_modal.SettingsModal.init(
            self.allocator,
            resolved.config,
            resolved.origins.items,
            resolved.user_path,
        ) catch null;
    }

    fn saveSettings(self: *App) void {
        const modal = if (self.settings) |*m| m else return;
        var outcome = modal.commitAll(self.allocator, self.io);
        defer outcome.deinit(self.allocator);
        switch (outcome) {
            .nothing => self.setStatus(.info, "No changes to save"),
            .saved => |s| {
                // Keep live App config in sync with saved settings
                if (settings_modal.cloneConfig(self.allocator, modal.draft)) |fresh_cfg| {
                    self.config.deinit(self.allocator);
                    self.config = fresh_cfg;
                } else |_| {}
                if (s.theme_written > 0) {
                    self.theme_preset = theme_mod.Preset.parse(self.config.theme.preset);
                    self.no_color = self.config.theme.no_color or self.no_color_cli or
                        (if (self.environ_map) |env| env.get("NO_COLOR") != null else std.c.getenv("NO_COLOR") != null);
                }
                self.readonly = self.readonly or self.config.isReadonly();
                var b: [256]u8 = undefined;
                if (s.warnings.items.len > 0) {
                    const msg = std.fmt.bufPrint(
                        &b,
                        "Saved {d} setting(s) with {d} warning(s): {s}",
                        .{ s.written, s.warnings.items.len, s.warnings.items[0] },
                    ) catch "Saved with warnings";
                    self.setStatus(.warn, msg);
                } else {
                    const msg = std.fmt.bufPrint(&b, "Saved {d} setting(s) to user config", .{s.written}) catch "Saved";
                    self.setStatus(.success, msg);
                }
            },
            .failed => |f| {
                self.setStatus(.err, f.err.msg);
                self.popup.deinit(self.allocator);
                self.popup = .{ .message = self.allocator.dupe(u8, f.err.msg) catch return };
            },
        }
    }

    pub fn handleEvent(self: *App, ev: keys.Event, term: ?*vx_runtime.VxTerminal) void {
        switch (ev) {
            .key => |ke| {
                // Global Ctrl+C always exits cleanly from any popup, modal, or inline filter
                if (ke.modifiers.ctrl and ke.code.eql(.{ .char = 'c' })) {
                    self.should_quit = true;
                    return;
                }
                if (self.status_kind == .err) self.status_kind = .info;
                if (self.popup.class()) |pcls| {
                    if (keys.resolve(.popup, keys.Ctx.popupCtx(pcls), ke)) |act| {
                        self.execute(act, ke, term);
                    }
                    self.dirty = true;
                    return;
                }
                if (self.settings) |*m| {
                    const ctx = keys.Ctx.modalCtx(m.editor != null, m.filter_focus);
                    if (keys.resolve(.modal, ctx, ke)) |act| {
                        self.execute(act, ke, term);
                    }
                    self.dirty = true;
                    return;
                }
                const ctx = keys.Ctx.frame(self.mode, self.focus, self.filter_draft != null);
                if (keys.resolve(.frame, ctx, ke)) |act| {
                    self.execute(act, ke, term);
                }
                self.dirty = true;
            },
            .mouse => |me| {
                if (self.config.tui.mouse and self.popup == .none and self.settings == null) {
                    self.handleMouse(me);
                    self.dirty = true;
                }
            },
            .resize => {
                self.dirty = true;
            },
        }
    }

    fn handleMouse(self: *App, me: keys.MouseEvent) void {
        const len = self.viewLen();
        if (len == 0) return;
        switch (me.kind) {
            .scroll_up => {
                const cur = self.list_state.selected() orelse 0;
                self.list_state.select(cur -| 1);
                self.focus = .list;
            },
            .scroll_down => {
                const cur = self.list_state.selected() orelse 0;
                self.list_state.select(@min(cur + 1, len - 1));
                self.focus = .list;
            },
            .left_down => {
                const reg = vx_ui.computeRegions(
                    self.frame_w,
                    self.frame_h,
                    self.config.tui.show_tabs,
                    @max(self.config.tui.layout_search, 2),
                    @max(self.config.tui.layout_results_min, 4),
                    self.filter_draft != null,
                    self.config.tui.preview_pane,
                );
                const list = reg.list;
                if (me.col <= list.x or me.col + 1 >= list.right()) return;
                const density = vx_ui.resolveRowDensity(self.config.tui.row_density, self.frame_w, self.frame_h);
                const inner_h = list.height -| 2;
                const header_rows: u16 = if (self.config.tui.column_header and density == .wide and inner_h > 2) 1 else 0;
                const first_row_y = list.y + 1 + header_rows;
                if (me.row < first_row_y or me.row + 1 >= list.bottom()) return;
                const item_h: usize = if (density == .compact) 1 else 2;
                const row = self.list_state.offset + (@as(usize, me.row - first_row_y) / item_h);
                if (row >= len) return;
                self.list_state.select(row);
                self.focus = .list;
                const now = Io.Clock.awake.now(self.io).nanoseconds;
                if (self.last_click) |lc| {
                    if (lc.row == row and (now - lc.at_ns) < 400 * std.time.ns_per_ms) {
                        if (self.selectedPackageClone()) |pkg| {
                            self.popup.deinit(self.allocator);
                            self.popup = .{ .info = pkg };
                        }
                        self.last_click = null;
                        return;
                    }
                }
                self.last_click = .{ .at_ns = now, .row = row };
            },
        }
    }

    pub fn execute(self: *App, action: keys.Action, ke: keys.KeyEvent, term: ?*vx_runtime.VxTerminal) void {
        switch (action) {
            .close_popup_dismiss => {
                self.closePopup();
                self.news_checking = false;
                self.news_gen +%= 1;
                self.inbox.news_gen.store(self.news_gen, .release);
                if (self.upgrade_warn) |w| {
                    self.allocator.free(w);
                    self.upgrade_warn = null;
                }
            },
            .toggle_help_popup => {
                if (self.popup == .help) self.closePopup();
            },
            .close_popup_simple => self.closePopup(),
            .popup_scroll_up => {
                if (self.popup == .history) {
                    self.popup.history -|= 1;
                } else {
                    self.popup_scroll -|= 1;
                }
            },
            .popup_scroll_down => {
                if (self.popup == .history) {
                    if (self.query_history.items.len > 0) {
                        self.popup.history = @min(self.popup.history + 1, self.query_history.items.len - 1);
                    }
                } else {
                    const m = vx_overlays.popupScrollMetrics(self.allocator, self, self.frame_w, self.frame_h);
                    self.popup_scroll = @min(self.popup_scroll +| 1, m.max_scroll);
                }
            },
            .popup_page_up => {
                const m = vx_overlays.popupScrollMetrics(self.allocator, self, self.frame_w, self.frame_h);
                self.popup_scroll -|= @max(m.page_rows, 1);
            },
            .popup_page_down => {
                const m = vx_overlays.popupScrollMetrics(self.allocator, self, self.frame_w, self.frame_h);
                self.popup_scroll = @min(self.popup_scroll +| @max(m.page_rows, 1), m.max_scroll);
            },
            .popup_scroll_top => {
                if (self.popup == .history) {
                    self.popup.history = 0;
                } else {
                    self.popup_scroll = 0;
                }
            },
            .popup_scroll_bottom => {
                if (self.popup == .history) {
                    self.popup.history = self.query_history.items.len -| 1;
                } else {
                    const m = vx_overlays.popupScrollMetrics(self.allocator, self, self.frame_w, self.frame_h);
                    self.popup_scroll = m.max_scroll;
                }
            },
            .open_op_log => {
                self.popup.deinit(self.allocator);
                self.popup = .op_log;
            },
            .open_history => {
                self.popup.deinit(self.allocator);
                self.popup = .{ .history = 0 };
            },
            .palette_open => {
                self.popup.deinit(self.allocator);
                self.popup = .{ .command_palette = .{} };
            },
            .palette_type => {
                if (ke.code == .char and self.popup == .command_palette) {
                    var tmp: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(ke.code.char, &tmp) catch 0;
                    self.popup.command_palette.query.appendSlice(self.allocator, tmp[0..n]) catch {};
                    self.popup.command_palette.selected = 0;
                }
            },
            .palette_backspace => {
                if (self.popup == .command_palette and self.popup.command_palette.query.items.len > 0) {
                    const items = self.popup.command_palette.query.items;
                    var end = items.len - 1;
                    while (end > 0 and (items[end] & 0xC0) == 0x80) : (end -= 1) {}
                    self.popup.command_palette.query.items.len = end;
                    self.popup.command_palette.selected = 0;
                }
            },
            .palette_move_up, .palette_move_down => {
                if (self.popup == .command_palette) {
                    var cmds = keys.paletteCommands(self.allocator, self.popup.command_palette.query.items) catch return;
                    defer keys.freePaletteCommands(self.allocator, &cmds);
                    if (cmds.items.len > 0) {
                        if (action == .palette_move_up) {
                            self.popup.command_palette.selected -|= 1;
                        } else {
                            self.popup.command_palette.selected = @min(self.popup.command_palette.selected + 1, cmds.items.len - 1);
                        }
                    }
                }
            },
            .palette_execute => {
                if (self.popup == .command_palette) {
                    var cmds = keys.paletteCommands(self.allocator, self.popup.command_palette.query.items) catch return;
                    defer keys.freePaletteCommands(self.allocator, &cmds);
                    const sel = self.popup.command_palette.selected;
                    if (sel < cmds.items.len) {
                        const next_act = cmds.items[sel].action;
                        self.closePopup();
                        self.execute(next_act, ke, term);
                    }
                }
            },
            .history_run => {
                if (self.popup == .history and self.popup.history < self.query_history.items.len) {
                    const picked = self.allocator.dupe(u8, self.query_history.items[self.popup.history]) catch return;
                    defer self.allocator.free(picked);
                    self.closePopup();
                    self.input.setValue(self.allocator, picked) catch {};
                    self.focus = .list;
                    self.triggerSearch();
                }
            },
            .history_delete => {
                if (self.popup == .history and self.popup.history < self.query_history.items.len) {
                    self.allocator.free(self.query_history.orderedRemove(self.popup.history));
                    self.popup.history = @min(self.popup.history, self.query_history.items.len -| 1);
                }
            },
            .confirm_active => {
                const t = term orelse return;
                ops.executeConfirm(self, t);
            },
            // Modal actions
            .modal_cancel_editor => if (self.settings) |*m| m.cancelEdit(self.allocator),
            .modal_clear_filter => if (self.settings) |*m| {
                m.filter.clear();
                m.filter_focus = false;
                m.syncAfterFilter(self.allocator);
            },
            .modal_close => {
                if (self.settings) |*m| {
                    m.deinit(self.allocator);
                    self.settings = null;
                }
            },
            .modal_move_prev => if (self.settings) |*m| m.moveSel(self.allocator, -1),
            .modal_move_next => if (self.settings) |*m| m.moveSel(self.allocator, 1),
            .modal_prev_group => if (self.settings) |*m| m.jumpGroup(self.allocator, -1),
            .modal_next_group => if (self.settings) |*m| m.jumpGroup(self.allocator, 1),
            .modal_filter_focus => if (self.settings) |*m| {
                m.filter_focus = true;
            },
            .modal_commit_editor => if (self.settings) |*m| m.commitEdit(self.allocator),
            .modal_leave_filter => if (self.settings) |*m| {
                m.filter_focus = false;
            },
            .modal_enter_row => if (self.settings) |*m| m.enterSelected(self.allocator),
            .modal_toggle_bool => if (self.settings) |*m| m.boolToggle(self.allocator),
            .modal_reset_row => if (self.settings) |*m| m.resetRow(self.allocator),
            .modal_save => self.saveSettings(),
            .modal_edit_file => {
                const t = term orelse return;
                ops.editSettingsFile(self, t);
            },
            .modal_type_editor => if (self.settings) |*m| {
                if (m.editor) |*ed| _ = ed.buf.handleKey(self.allocator, ke);
            },
            .modal_type_filter => if (self.settings) |*m| {
                _ = m.filter.handleKey(self.allocator, ke);
                m.syncAfterFilter(self.allocator);
            },
            // Frame actions
            .cycle_mode_next => self.switchModeTo(self.mode.toggle()),
            .cycle_mode_prev => self.switchModeTo(self.mode.toggleBack()),
            .open_popup_help => {
                self.popup.deinit(self.allocator);
                self.popup = .help;
            },
            .open_settings => self.openSettings(),
            .confirm_refresh => {
                self.popup.deinit(self.allocator);
                self.popup = .confirm_refresh;
            },
            .quit => self.should_quit = true,
            .toggle_to_list => self.focus = .list,
            .toggle_to_search, .jump_to_search => self.focus = .search,
            .submit_search => {
                self.triggerSearch();
                self.needs_search = false;
                self.focus = .list;
            },
            .confirm_selected => {
                if (self.selectedPackageClone()) |pkg_val| {
                    var pkg = pkg_val;
                    self.popup.deinit(self.allocator);
                    switch (self.mode) {
                        .search => self.popup = .{ .confirm = pkg },
                        .installed => self.popup = .{ .confirm_remove = pkg },
                        .updates => {
                            const old_v = self.allocator.dupe(u8, upgradeOldVersion(pkg) orelse "?") catch {
                                pkg.deinit(self.allocator);
                                return;
                            };
                            self.popup = .{ .confirm_upgrade_one = .{
                                .pkg = pkg,
                                .old_version = old_v,
                            } };
                        },
                    }
                }
            },
            .upgrade_all => {
                if (self.upgrade_warn) |old| {
                    self.allocator.free(old);
                    self.upgrade_warn = null;
                }
                self.popup.deinit(self.allocator);
                self.popup = .confirm_upgrade;

                const skip_live = if (self.environ_map) |env| env.get("PAKMAP_SKIP_LIVE") != null else std.c.getenv("PAKMAP_SKIP_LIVE") != null;
                if (!self.config.behavior.news_enabled or skip_live) {
                    self.news_checking = false;
                    return;
                }
                self.news_gen +%= 1;
                if (self.news_gen == 0) self.news_gen = 1;
                self.inbox.news_gen.store(self.news_gen, .release);
                const nargs = self.allocator.create(NewsWorkerArgs) catch {
                    self.news_checking = false;
                    return;
                };
                self.inbox.acquire();
                nargs.* = .{
                    .allocator = self.allocator,
                    .io = self.io,
                    .inbox = self.inbox,
                    .gen = self.news_gen,
                    .news_enabled = self.config.behavior.news_enabled,
                    .timeout_secs = self.config.search.timeout_secs,
                    .skip_live = skip_live,
                };
                self.news_checking = true;
                if (std.Thread.spawn(.{}, newsWorkerMain, .{nargs})) |th| {
                    th.detach();
                } else |_| {
                    self.allocator.destroy(nargs);
                    self.inbox.release();
                    self.news_checking = false;
                }
            },
            .toggle_orphans => {
                self.orphans_only = !self.orphans_only;
                if (self.selected_remembered) |old| {
                    self.allocator.free(old);
                    self.selected_remembered = null;
                }
                self.list_state.select(null);
                replaceStr(self.allocator, &self.last_query, "");
                self.is_loading = true;
                self.triggerSearch();
            },
            .clean_preview => {
                self.popup.deinit(self.allocator);
                if (self.readonly) {
                    self.popup = .{ .message = self.allocator.dupe(u8, "Readonly mode — clean disabled") catch return };
                } else {
                    const keep = @max(self.config.behavior.clean_keep, 1);
                    if (clean_mod.previewClean(self.allocator, self.io, keep, self.environ_map)) |p| {
                        const clones = clean_mod.scanStaleClones(self.allocator, self.io, self.config, self.environ_map);
                        self.popup = .{ .confirm_clean = .{
                            .files = p.files,
                            .bytes = p.bytes,
                            .flatpak = self.config.behavior.flatpak_enabled and sources.hasFlatpak(self.allocator, self.environ_map),
                            .clones = clones,
                        } };
                    } else |e| {
                        self.popup = .{ .message = std.fmt.allocPrint(self.allocator, "Cache preview: {s}", .{@errorName(e)}) catch return };
                    }
                }
            },
            .remove_selected => {
                if (self.selectedPackageClone()) |pkg| {
                    self.popup.deinit(self.allocator);
                    self.popup = .{ .confirm_remove = pkg };
                }
            },
            .info_selected => {
                if (self.selectedPackageClone()) |pkg| {
                    self.popup.deinit(self.allocator);
                    self.popup = .{ .info = pkg };
                }
            },
            .move_prev => self.selectPrev(),
            .move_next => self.selectNext(),
            .list_top, .list_home => self.list_state.select(if (self.viewLen() == 0) null else 0),
            .list_bottom, .list_end => {
                const len = self.viewLen();
                self.list_state.select(if (len == 0) null else len - 1);
            },
            .list_page_up => self.pageList(-1),
            .list_page_down => self.pageList(1),
            .toggle_filter => {
                if (self.filter_draft) |*fd| {
                    fd.deinit(self.allocator);
                    self.filter_draft = null;
                    if (self.filter_armed) |fa| {
                        self.allocator.free(fa);
                        self.filter_armed = null;
                    }
                } else if (self.filter_armed) |fa| {
                    self.allocator.free(fa);
                    self.filter_armed = null;
                } else {
                    self.filter_draft = .{};
                }
                self.resyncAfterViewChange();
            },
            .filter_cancel => {
                if (self.filter_draft) |*fd| {
                    fd.deinit(self.allocator);
                    self.filter_draft = null;
                }
                if (self.filter_armed) |fa| {
                    self.allocator.free(fa);
                    self.filter_armed = null;
                }
                self.resyncAfterViewChange();
            },
            .filter_commit => {
                if (self.filter_draft) |*fd| {
                    const trimmed = std.mem.trim(u8, fd.value(), " \t\r\n");
                    if (self.filter_armed) |fa| self.allocator.free(fa);
                    self.filter_armed = if (trimmed.len > 0) self.allocator.dupe(u8, trimmed) catch null else null;
                    fd.deinit(self.allocator);
                    self.filter_draft = null;
                }
                self.resyncAfterViewChange();
            },
            .filter_type => {
                if (self.filter_draft) |*fd| {
                    _ = fd.handleKey(self.allocator, ke);
                    self.resyncAfterViewChange();
                }
            },
            .cycle_sort => {
                if (self.is_loading) {
                    self.dirty = true;
                } else {
                    const keep = if (self.selectedPackageName()) |n| self.allocator.dupe(u8, n) catch null else null;
                    defer if (keep) |k| self.allocator.free(k);
                    self.sort = self.sort.next();
                    self.resyncKeepingRow(keep);
                }
            },
            .cycle_theme => {
                self.theme_preset = self.theme_preset.next();
                var b: [128]u8 = undefined;
                if (self.no_color) {
                    self.setStatus(.info, std.fmt.bufPrint(&b, "Theme: {s} (monochrome — NO_COLOR active)", .{self.theme_preset.label()}) catch "Theme changed");
                } else {
                    self.setStatus(.success, std.fmt.bufPrint(&b, "Theme: {s}", .{self.theme_preset.label()}) catch "Theme changed");
                }
            },
            .yank_name => {
                if (self.selectedPackageName()) |name| {
                    if (term) |t| t.copyToClipboard(name);
                    var b: [160]u8 = undefined;
                    self.setStatus(.success, std.fmt.bufPrint(&b, "Copied: {s}", .{name}) catch "Copied");
                }
            },
            .type_forced => {
                _ = self.input.handleKey(self.allocator, ke);
                self.needs_search = true;
                self.last_input_change_ns = Io.Clock.awake.now(self.io).nanoseconds;
                if (self.selected_remembered) |s| {
                    self.allocator.free(s);
                    self.selected_remembered = null;
                }
            },
            .type_search => {
                if (self.input.handleKey(self.allocator, ke)) {
                    self.needs_search = true;
                    self.last_input_change_ns = Io.Clock.awake.now(self.io).nanoseconds;
                    if (self.selected_remembered) |s| {
                        self.allocator.free(s);
                        self.selected_remembered = null;
                    }
                }
            },
            .type_from_list => {
                self.focus = .search;
                if (self.input.handleKey(self.allocator, ke)) {
                    self.needs_search = true;
                    self.last_input_change_ns = Io.Clock.awake.now(self.io).nanoseconds;
                    if (self.selected_remembered) |s| {
                        self.allocator.free(s);
                        self.selected_remembered = null;
                    }
                }
            },
        }
    }

    pub fn run(self: *App, term: *vx_runtime.VxTerminal) !void {
        vx_runtime.installSignalHandlers();

        var frame_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer frame_arena.deinit();

        if (self.needs_search) {
            self.triggerSearch();
            self.needs_search = false;
        }

        while (!self.should_quit) {
            if (vx_runtime.signalQuitRequested() or vx_runtime.stdioDead()) {
                self.should_quit = true;
                break;
            }
            if (self.expireStatus()) self.dirty = true;
            self.pollSearchResults();

            if (self.dirty or self.is_loading) {
                const throttle_ms: u64 = if (self.legs != null) 150 else 500;
                const throttled = !self.dirty and self.elapsedMsSince(self.last_draw_ns) < throttle_ms;
                if (!throttled) {
                    _ = frame_arena.reset(.retain_capacity);
                    const win = term.window();
                    try vx_ui.draw(frame_arena.allocator(), win, self);
                    try term.render();
                    self.last_draw_ns = Io.Clock.awake.now(self.io).nanoseconds;
                    self.dirty = false;
                }
            }

            const base_poll: i32 = @intCast(std.math.clamp(self.config.tui.poll_ms, 50, 1000));
            const poll_ms: i32 = if (self.is_loading or self.news_checking) @min(base_poll, 150) else base_poll;
            if (term.pollEvent(poll_ms)) |ev| {
                self.handleEvent(ev, term);
            }
            self.pollSearchResults();

            if (self.focus == .search and self.needs_search) {
                const debounce_ms = std.math.clamp(self.config.tui.debounce_ms, 50, 5000);
                if (self.elapsedMsSince(self.last_input_change_ns) > debounce_ms) {
                    self.triggerSearch();
                    self.needs_search = false;
                }
            }
        }
    }
};

test "Phase 1: SearchInbox refcount prevents UAF on close/release with live worker" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const inbox = try SearchInbox.create(gpa, io);
    inbox.active_id.store(1, .release);

    // Simulate worker holding a reference while App closes and releases
    inbox.acquire();
    const WorkerCtx = struct {
        inbox: *SearchInbox,
        fn run(ctx: *@This()) void {
            defer ctx.inbox.release();
            var i: usize = 0;
            while (i < 64) : (i += 1) {
                if (!ctx.inbox.isActive(1)) break;
                std.Thread.yield() catch {};
            }
            // Pushing after close must cleanly free msg without UAF or leak
            const q = ctx.inbox.allocator.dupe(u8, "late") catch return;
            ctx.inbox.push(.{
                .search_id = 1,
                .stage = .done,
                .query = q,
                .packages = .empty,
            });
        }
    };
    var wctx: WorkerCtx = .{ .inbox = inbox };
    const th = try std.Thread.spawn(.{}, WorkerCtx.run, .{&wctx});
    inbox.close();
    inbox.release();
    th.join();
}

test "Phase 1: sanitizePackage strips ANSI/control escapes from all Package fields" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var app = try App.init(gpa, io, "");
    defer app.deinit();

    var pkg = try model.Package.minimal(gpa, "foo\x1b[31mbar", "1.0\x07", "extra\x1b]0;pwn\x07");
    pkg.description = try gpa.dupe(u8, "desc\x1b[2Jok");
    pkg.url = try gpa.dupe(u8, "https://example.com/\x1b[31mx");
    pkg.maintainer = try gpa.dupe(u8, "bob\x1b[1m");
    const deps = try gpa.alloc([]u8, 1);
    deps[0] = try gpa.dupe(u8, "glibc\x1b[32m");
    pkg.depends = deps;

    var incoming: std.ArrayList(model.Package) = .empty;
    try incoming.append(gpa, pkg);
    app.applyResults(incoming, "foo");

    const p = app.packages.items[0];
    try std.testing.expect(std.mem.indexOfScalar(u8, p.name, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, p.version, 0x07) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, p.repo, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, p.description.?, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, p.url.?, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, p.maintainer.?, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, p.depends.?[0], 0x1b) == null);
}

test "Phase 2: SearchCache stores up to 32 FIFO entries, hits on repeat, and clears cleanly" {
    const gpa = std.testing.allocator;
    var cache: SearchCache = .{};
    defer cache.deinit(gpa);

    var p1 = try model.Package.minimal(gpa, "ripgrep", "14.1.0-1", "extra");
    defer p1.deinit(gpa);
    cache.putClone(gpa, "k1", &.{p1});

    var hit = cache.getClone(gpa, "k1").?;
    defer model.deinitPackages(gpa, &hit);
    try std.testing.expectEqual(@as(usize, 1), hit.items.len);
    try std.testing.expectEqualStrings("ripgrep", hit.items[0].name);

    // Fill past max_entries (32) to verify FIFO eviction
    var i: usize = 0;
    while (i < SearchCache.max_entries + 4) : (i += 1) {
        var kb: [32]u8 = undefined;
        const ks = std.fmt.bufPrint(&kb, "entry-{d}", .{i}) catch unreachable;
        cache.putClone(gpa, ks, &.{p1});
    }
    try std.testing.expectEqual(SearchCache.max_entries, cache.entries.items.len);
    try std.testing.expect(cache.getClone(gpa, "k1") == null);

    cache.clear(gpa);
    try std.testing.expectEqual(@as(usize, 0), cache.entries.items.len);
}

test "Phase 3: Updates sort+limit, failed-leg warning note, and async news channel" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var app = try App.init(gpa, io, "");
    defer app.deinit();
    app.mode = .updates;
    app.limit = 2;

    var incoming: std.ArrayList(model.Package) = .empty;
    try incoming.append(gpa, try model.Package.minimal(gpa, "zlib", "1.3-1", "extra"));
    try incoming.append(gpa, try model.Package.minimal(gpa, "bash", "5.2-1", "core"));
    try incoming.append(gpa, try model.Package.minimal(gpa, "alpha", "1.0-1", "aur"));
    app.applyResultsWithNote(incoming, "", "aur (NetworkError)");

    try std.testing.expectEqual(@as(usize, 2), app.packages.items.len);
    try std.testing.expectEqualStrings("alpha", app.packages.items[0].name);
    try std.testing.expectEqualStrings("bash", app.packages.items[1].name);
    try std.testing.expectEqual(StatusKind.warn, app.status_kind);
    try std.testing.expect(std.mem.indexOf(u8, app.status.items, "aur (NetworkError) failed") != null);

    // Async news delivery via SearchInbox
    app.news_gen = 7;
    app.news_checking = true;
    app.inbox.news_gen.store(7, .release);
    app.inbox.setNewsResult(7, try gpa.dupe(u8, "Manual intervention required"));
    app.pollSearchResults();
    try std.testing.expect(!app.news_checking);
    try std.testing.expectEqualStrings("Manual intervention required", app.upgrade_warn.?);
}

test "Phase 4: mouse hit-testing in comfortable density with offset, UTF-8 palette backspace, Arabic combining width" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Arabic tashkeel combining diacritics have display width 0 (3 base letters: ب ح ث)
    try std.testing.expectEqual(@as(usize, 3), vx_runtime.displayWidth("بَحْثٌ"));

    var app = try App.init(gpa, io, "test");
    defer app.deinit();
    var i: usize = 0;
    while (i < 15) : (i += 1) {
        var nb: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "pkg-{d}", .{i}) catch unreachable;
        try app.packages.append(gpa, try model.Package.minimal(gpa, name, "1.0-1", "extra"));
    }
    app.list_state.select(12);
    app.focus = .list;
    app.config.tui.mouse = true;

    // Render at 80x24 (comfortable = 2 rows/item) so list_state.offset updates from 0
    var hs = try vx_runtime.HeadlessScreen.init(gpa, 80, 24);
    defer hs.deinit(gpa);
    hs.resetFrame();
    try vx_ui.draw(hs.frameAllocator(), hs.window(), &app);
    try std.testing.expect(app.list_state.offset > 0);

    // Clicking row 2 inside results list selects offset + 1 (2 rows per item)
    const reg = vx_ui.computeRegions(80, 24, app.config.tui.show_tabs, 3, 4, false, app.config.tui.preview_pane);
    const click_y = reg.list.y + 1 + 2; // 2nd visible item (rows 2..3)
    const expected = app.list_state.offset + 1;
    app.handleEvent(.{ .mouse = .{ .kind = .left_down, .col = reg.list.x + 5, .row = click_y } }, null);
    try std.testing.expectEqual(expected, app.list_state.selected().?);

    // UTF-8 palette backspace removes entire Arabic codepoint cleanly
    app.handleEvent(.{ .key = .{ .code = .{ .char = 'p' }, .modifiers = .{ .ctrl = true } } }, null);
    app.handleEvent(.{ .key = .{ .code = .{ .char = 'ب' } } }, null);
    app.handleEvent(.{ .key = .{ .code = .{ .char = 'ح' } } }, null);
    app.handleEvent(.{ .key = .{ .code = .backspace } }, null);
    try std.testing.expectEqualStrings("ب", app.popup.command_palette.query.items);
    try std.testing.expect(std.unicode.utf8ValidateSlice(app.popup.command_palette.query.items));
}
