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
const style_mod = @import("style.zig");
const buffer = @import("buffer.zig");
const input_mod = @import("input.zig");
const keys = @import("keys.zig");
const lens = @import("lens.zig");
const osc52 = @import("osc52.zig");
const term_mod = @import("term.zig");
const settings_modal = @import("settings.zig");
const ops = @import("ops.zig");
const ui = @import("ui/mod.zig");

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

/// Thread-safe search inbox shared between worker threads and the TUI poll loop.
pub const SearchInbox = struct {
    mutex: Io.Mutex = .init,
    msgs: std.ArrayList(SearchMsg) = .empty,
    active_id: std.atomic.Value(u64) = .init(0),

    pub fn push(self: *SearchInbox, allocator: std.mem.Allocator, io: Io, msg: SearchMsg) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.msgs.append(allocator, msg) catch {
            var tmp = msg;
            tmp.deinit(allocator);
        };
    }

    pub fn drain(self: *SearchInbox, allocator: std.mem.Allocator, io: Io, out: *std.ArrayList(SearchMsg)) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        out.appendSlice(allocator, self.msgs.items) catch {
            for (self.msgs.items) |*m| m.deinit(allocator);
        };
        self.msgs.clearRetainingCapacity();
    }

    pub fn deinit(self: *SearchInbox, allocator: std.mem.Allocator, io: Io) void {
        self.mutex.lockUncancelable(io);
        for (self.msgs.items) |*m| m.deinit(allocator);
        self.msgs.deinit(allocator);
        self.mutex.unlock(io);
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
    list_state: buffer.ListState = .{},
    focus: Focus = .search,
    mode: Mode = .search,
    popup: Popup = .none,
    popup_scroll: u16 = 0,
    frame_area: buffer.Rect = .{},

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
    styles: style_mod.ThemeStyles,
    styles_mono: style_mod.ThemeStyles,
    border_type: style_mod.BorderType,

    inbox: *SearchInbox,
    search_id: u64 = 0,
    next_search_id: u64 = 0,
    staged_packages: std.ArrayList(model.Package) = .empty,
    staged_search_id: ?u64 = null,
    legs: ?StagedLegs = null,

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

        const inbox = try allocator.create(SearchInbox);
        inbox.* = .{};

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
            .styles = style_mod.ThemeStyles.colored(cfg.theme),
            .styles_mono = style_mod.ThemeStyles.monochrome(),
            .border_type = style_mod.borderTypeFromStr(cfg.tui.border),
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

        // Copy config via catalog round-trip
        var cloned = try config.Config.initDefault(allocator);
        errdefer cloned.deinit(allocator);
        for (settings_engine.catalog.catalog) |meta| {
            const v = try settings_engine.fieldGet(allocator, meta.field, cfg);
            defer allocator.free(v);
            if (v.len == 0 and meta.kind == .pair_u16) continue;
            settings_engine.fieldSet(allocator, meta.field, &cloned, v) catch {};
        }
        cloned.behavior.bottom_up = cfg.behavior.bottom_up;
        app.config.deinit(allocator);
        app.config = cloned;
        app.styles = style_mod.ThemeStyles.colored(app.config.theme);
        app.border_type = style_mod.borderTypeFromStr(app.config.tui.border);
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
        if (self.selected_remembered) |s| a.free(s);
        if (self.filter_draft) |*fd| fd.deinit(a);
        if (self.filter_armed) |fa| a.free(fa);
        if (self.debug_note) |dn| a.free(dn);
        self.config.deinit(a);
        // Mark any in-flight search stale before freeing inbox if idle
        self.inbox.active_id.store(std.math.maxInt(u64), .release);
        self.inbox.deinit(a, self.io);
        a.destroy(self.inbox);
    }

    pub fn palette(self: *const App) style_mod.ThemeStyles {
        return if (self.no_color) self.styles_mono else self.styles;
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

    pub fn logOp(self: *App, action: []const u8, target: []const u8, result: []const u8, duration: []const u8) void {
        const secs: u64 = @intCast(@mod(@divFloor(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s), 86_400));
        const elapsed = std.fmt.allocPrint(self.allocator, "{d:0>2}:{d:0>2}:{d:0>2}", .{ secs / 3600, (secs / 60) % 60, secs % 60 }) catch return;
        const entry: OpEntry = .{
            .elapsed = elapsed,
            .action = self.allocator.dupe(u8, action) catch {
                self.allocator.free(elapsed);
                return;
            },
            .target = self.allocator.dupe(u8, target) catch return,
            .result = self.allocator.dupe(u8, result) catch return,
            .duration = self.allocator.dupe(u8, duration) catch return,
        };
        self.ops_log.append(self.allocator, entry) catch {
            var tmp = entry;
            tmp.deinit(self.allocator);
            return;
        };
        while (self.ops_log.items.len > 20) {
            var old = self.ops_log.orderedRemove(0);
            old.deinit(self.allocator);
        }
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
        const reg = ui.layout.regions(
            self.frame_area,
            self.config.tui.show_tabs,
            @max(self.config.tui.layout_search, 2),
            @max(self.config.tui.layout_results_min, 4),
            self.filter_draft != null,
        );
        const page: isize = @max(@as(isize, reg.results.height -| 2), 1);
        const cur: isize = @intCast(self.list_state.selected() orelse 0);
        const next: usize = @intCast(std.math.clamp(cur + delta * page, 0, @as(isize, @intCast(len - 1))));
        self.list_state.select(next);
    }

    pub fn applyResults(self: *App, incoming: std.ArrayList(model.Package), query: []const u8) void {
        const pkgs = incoming;
        // Boundary display sanitization (CWE-150)
        for (pkgs.items) |*p| {
            if (safety_text.sanitizeTerminal(self.allocator, p.name)) |s| {
                self.allocator.free(p.name);
                p.name = s;
            } else |_| {}
            if (safety_text.sanitizeTerminal(self.allocator, p.version)) |s| {
                self.allocator.free(p.version);
                p.version = s;
            } else |_| {}
            if (p.description) |d| {
                if (safety_text.sanitizeTerminal(self.allocator, d)) |s| {
                    self.allocator.free(d);
                    p.description = s;
                } else |_| {}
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
        switch (self.mode) {
            .installed => {
                replaceStr(self.allocator, &self.last_query_installed, query);
                const s = if (total == 0)
                    (if (query.len == 0)
                        (if (self.orphans_only) "No orphans — system clean" else "No installed packages")
                    else
                        std.fmt.bufPrint(&sbuf, "No installed match for '{s}'", .{query}) catch "No match")
                else if (self.orphans_only)
                    std.fmt.bufPrint(&sbuf, "Orphans {d} (unrequired deps)", .{total}) catch "Orphans"
                else
                    std.fmt.bufPrint(&sbuf, "Installed {d} (local {d})", .{ total, total }) catch "Installed";
                self.setStatus(.info, s);
            },
            .updates => {
                replaceStr(self.allocator, &self.last_query_updates, query);
                var aur_c: usize = 0;
                var fp_c: usize = 0;
                for (self.packages.items) |p| {
                    if (std.mem.eql(u8, p.repo, "aur")) aur_c += 1 else if (std.mem.eql(u8, p.repo, "flatpak")) fp_c += 1;
                }
                const repo_c = total -| aur_c -| fp_c;
                const s = if (total == 0)
                    "System up to date"
                else
                    std.fmt.bufPrint(&sbuf, "Updates {d} (repo {d} aur {d} flatpak {d}) — U:upgrade all", .{ total, repo_c, aur_c, fp_c }) catch "Updates";
                self.setStatus(.info, s);
            },
            .search => {
                replaceStr(self.allocator, &self.last_query_search, query);
                var aur_c: usize = 0;
                var fp_c: usize = 0;
                for (self.packages.items) |p| {
                    if (std.mem.eql(u8, p.repo, "aur")) aur_c += 1 else if (std.mem.eql(u8, p.repo, "flatpak")) fp_c += 1;
                }
                const repo_c = total -| aur_c -| fp_c;
                const s = if (total == 0)
                    std.fmt.bufPrint(&sbuf, "No results for '{s}'", .{query}) catch "No results"
                else
                    std.fmt.bufPrint(&sbuf, "Found {d} (repo {d} aur {d} flatpak {d})", .{ total, repo_c, aur_c, fp_c }) catch "Found";
                self.setStatus(.info, s);
            },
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

    pub fn clearStagedAndLegs(self: *App) void {
        model.deinitPackages(self.allocator, &self.staged_packages);
        self.staged_search_id = null;
        if (self.legs) |*l| {
            l.deinit(self.allocator);
            self.legs = null;
        }
    }

    // ---- Non-blocking background search/installed/updates workers -----------

    const WorkerArgs = struct {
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
        aur_rpc: []u8,
        timeout_secs: u64,
        skip_live: bool,
    };

    fn freeWorkerArgs(args: *WorkerArgs) void {
        const a = args.allocator;
        a.free(args.query);
        a.free(args.aur_rpc);
        a.destroy(args);
    }

    fn workerMain(args: *WorkerArgs) void {
        defer freeWorkerArgs(args);
        const a = args.allocator;
        const io = args.io;

        if (args.inbox.active_id.load(.acquire) != args.search_id) return;

        switch (args.mode) {
            .installed => {
                var list: std.ArrayList(model.Package) = repo_search.searchLocal(a, io, args.query, args.limit, args.use_regex) catch .empty;
                if (args.orphans_only) {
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
                if (args.inbox.active_id.load(.acquire) != args.search_id) {
                    model.deinitPackages(a, &list);
                    return;
                }
                args.inbox.push(a, io, .{
                    .search_id = args.search_id,
                    .stage = .done,
                    .query = a.dupe(u8, args.query) catch {
                        model.deinitPackages(a, &list);
                        return;
                    },
                    .packages = list,
                });
            },
            .updates => {
                var http_client: http.Client = .{ .allocator = a, .io = io };
                defer http_client.deinit();
                const aur_cfg: aur_search.AurConfig = .{
                    .rpc_url = args.aur_rpc,
                    .timeout_secs = @max(args.timeout_secs, 1),
                    .skip_live = args.skip_live,
                };

                // Repo updates
                var repo_pkgs: std.ArrayList(model.Package) = .empty;
                if (updates_mod.checkRepoUpdates(a, io)) |u_val| {
                    var u = u_val;
                    defer updates_mod.deinitUpdates(a, &u);
                    appendFilteredUpdates(a, &repo_pkgs, u.items, args.query);
                } else |_| {}
                pushIfActive(args, .repo, repo_pkgs, null);

                // AUR updates
                var aur_pkgs: std.ArrayList(model.Package) = .empty;
                if (updates_mod.checkAurUpdates(a, io, &http_client, aur_cfg)) |rep_val| {
                    var rep = rep_val;
                    defer rep.deinit(a);
                    appendFilteredUpdates(a, &aur_pkgs, rep.updates.items, args.query);
                } else |_| {}
                pushIfActive(args, .aur, aur_pkgs, null);

                // Flatpak updates
                if (args.flatpak_on) {
                    var fp_pkgs: std.ArrayList(model.Package) = .empty;
                    var dummy_cfg = config.Config.initDefault(a) catch null;
                    defer if (dummy_cfg) |*dc| dc.deinit(a);
                    if (dummy_cfg) |dc| {
                        var u: std.ArrayList(updates_mod.PkgUpdate) = sources.checkFlatpakUpdatesCached(a, io, dc, null) catch .empty;
                        defer updates_mod.deinitUpdates(a, &u);
                        appendFilteredUpdates(a, &fp_pkgs, u.items, args.query);
                    }
                    pushIfActive(args, .flatpak, fp_pkgs, null);
                }

                pushIfActive(args, .done, .empty, null);
            },
            .search => {
                const planned = plannedLegs(args.source, args.installed_only, args.flatpak_on);
                var http_client: http.Client = .{ .allocator = a, .io = io };
                defer http_client.deinit();
                const aur_cfg: aur_search.AurConfig = .{
                    .rpc_url = args.aur_rpc,
                    .timeout_secs = @max(args.timeout_secs, 1),
                    .skip_live = args.skip_live,
                };

                if (planned[0]) {
                    var repo_err: ?[]u8 = null;
                    const repo_res: std.ArrayList(model.Package) = repo_search.searchRepo(a, io, args.query, args.limit, args.use_regex, args.installed_only) catch |e| blk: {
                        repo_err = a.dupe(u8, @errorName(e)) catch null;
                        break :blk .empty;
                    };
                    pushIfActive(args, .repo, repo_res, repo_err);
                }
                if (planned[1]) {
                    var aur_err: ?[]u8 = null;
                    const aur_res: std.ArrayList(model.Package) = aur_search.searchAur(
                        a,
                        io,
                        &http_client,
                        args.query,
                        args.aur_by,
                        args.limit,
                        args.use_regex,
                        aur_cfg,
                    ) catch |e| blk: {
                        aur_err = a.dupe(u8, @errorName(e)) catch null;
                        break :blk .empty;
                    };
                    pushIfActive(args, .aur, aur_res, aur_err);
                }
                if (planned[2]) {
                    var fp_pkgs: std.ArrayList(model.Package) = .empty;
                    var dummy_cfg = config.Config.initDefault(a) catch null;
                    defer if (dummy_cfg) |*dc| dc.deinit(a);
                    if (dummy_cfg) |dc| {
                        fp_pkgs = sources.searchFlatpakWithConfig(a, io, args.query, args.limit, args.use_regex, dc, null) catch .empty;
                    }
                    pushIfActive(args, .flatpak, fp_pkgs, null);
                }
                pushIfActive(args, .done, .empty, null);
            },
        }
    }

    fn pushIfActive(args: *WorkerArgs, stage: SearchStage, pkgs: std.ArrayList(model.Package), err_msg: ?[]u8) void {
        const a = args.allocator;
        if (args.inbox.active_id.load(.acquire) != args.search_id) {
            var p = pkgs;
            model.deinitPackages(a, &p);
            if (err_msg) |e| a.free(e);
            return;
        }
        const qdup = a.dupe(u8, args.query) catch {
            var p = pkgs;
            model.deinitPackages(a, &p);
            if (err_msg) |e| a.free(e);
            return;
        };
        args.inbox.push(a, args.io, .{
            .search_id = args.search_id,
            .stage = stage,
            .query = qdup,
            .packages = pkgs,
            .err_msg = err_msg,
        });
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

        self.is_loading = true;
        self.dirty = true;
        self.next_search_id +%= 1;
        if (self.next_search_id == 0) self.next_search_id = 1;
        self.search_id = self.next_search_id;
        self.inbox.active_id.store(self.search_id, .release);

        const fp_on = (self.source == .flatpak or self.source == .all) and !self.installed_only and self.config.behavior.flatpak_enabled;
        if (self.mode == .search) {
            self.legs = StagedLegs.init(self.allocator, self.io, query, plannedLegs(self.source, self.installed_only, fp_on)) catch null;
            self.recordQuery(query);
        } else if (self.mode == .updates) {
            self.legs = StagedLegs.init(self.allocator, self.io, query, plannedLegs(.all, false, self.config.behavior.flatpak_enabled)) catch null;
            self.setStatus(.info, "Checking for updates...");
        } else {
            self.setStatus(.info, if (self.orphans_only) "Listing orphans..." else "Listing installed packages...");
        }

        const wargs = self.allocator.create(WorkerArgs) catch return;
        wargs.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .inbox = self.inbox,
            .search_id = self.search_id,
            .mode = self.mode,
            .query = self.allocator.dupe(u8, query) catch {
                self.allocator.destroy(wargs);
                return;
            },
            .limit = self.limit,
            .source = self.source,
            .aur_by = self.aur_by,
            .use_regex = self.use_regex,
            .installed_only = self.installed_only,
            .orphans_only = self.orphans_only,
            .flatpak_on = if (self.mode == .updates) self.config.behavior.flatpak_enabled else fp_on,
            .aur_rpc = self.allocator.dupe(u8, self.config.aurRpcUrl()) catch {
                self.allocator.free(wargs.query);
                self.allocator.destroy(wargs);
                return;
            },
            .timeout_secs = self.config.search.timeout_secs,
            .skip_live = if (self.environ_map) |env| env.get("PAKMAP_SKIP_LIVE") != null else std.c.getenv("PAKMAP_SKIP_LIVE") != null,
        };
        if (std.Thread.spawn(.{}, workerMain, .{wargs})) |th| {
            th.detach();
        } else |_| {
            freeWorkerArgs(wargs);
            self.is_loading = false;
        }
    }

    pub fn pollSearchResults(self: *App) void {
        var pending: std.ArrayList(SearchMsg) = .empty;
        defer pending.deinit(self.allocator);
        self.inbox.drain(self.allocator, self.io, &pending);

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
                    self.applyResults(pkgs, msg.query);
                    msg.deinit(self.allocator);
                },
                .repo, .aur, .flatpak => {
                    const cnt = msg.packages.items.len;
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
                if (s.theme_written > 0) {
                    // Live-apply theme keys; honor one-way no_color
                    self.styles = style_mod.ThemeStyles.colored(modal.draft.theme);
                    if (modal.draft.theme.no_color) self.no_color = true;
                }
                var b: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&b, "Saved {d} setting(s) to user config", .{s.written}) catch "Saved";
                self.setStatus(.success, msg);
            },
            .failed => |f| {
                self.setStatus(.err, f.err.msg);
                self.popup.deinit(self.allocator);
                self.popup = .{ .message = self.allocator.dupe(u8, f.err.msg) catch return };
            },
        }
    }

    pub fn handleEvent(self: *App, ev: keys.Event, term: ?*term_mod.Terminal) void {
        switch (ev) {
            .key => |ke| {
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
                const reg = ui.layout.regions(
                    self.frame_area,
                    self.config.tui.show_tabs,
                    @max(self.config.tui.layout_search, 2),
                    @max(self.config.tui.layout_results_min, 4),
                    self.filter_draft != null,
                );
                const list = reg.results;
                if (me.row <= list.y or me.row >= list.bottom()) return;
                const row = @as(usize, me.row - list.y - 1) + self.list_state.offset;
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

    pub fn execute(self: *App, action: keys.Action, ke: keys.KeyEvent, term: ?*term_mod.Terminal) void {
        switch (action) {
            .close_popup_dismiss => {
                self.closePopup();
                if (self.upgrade_warn) |w| {
                    self.allocator.free(w);
                    self.upgrade_warn = null;
                }
            },
            .toggle_help_popup => {
                if (self.popup == .help) self.closePopup();
            },
            .close_popup_simple => self.closePopup(),
            .popup_scroll_up => self.popup_scroll -|= 1,
            .popup_scroll_down => {
                const m = ui.overlays.popupScrollMetrics(self.allocator, self, self.frame_area);
                self.popup_scroll = @min(self.popup_scroll +| 1, m.max_scroll);
            },
            .popup_page_up => {
                const m = ui.overlays.popupScrollMetrics(self.allocator, self, self.frame_area);
                self.popup_scroll -|= @max(m.page_rows, 1);
            },
            .popup_page_down => {
                const m = ui.overlays.popupScrollMetrics(self.allocator, self, self.frame_area);
                self.popup_scroll = @min(self.popup_scroll +| @max(m.page_rows, 1), m.max_scroll);
            },
            .popup_scroll_top => self.popup_scroll = 0,
            .popup_scroll_bottom => {
                const m = ui.overlays.popupScrollMetrics(self.allocator, self, self.frame_area);
                self.popup_scroll = m.max_scroll;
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
                    _ = self.popup.command_palette.query.pop();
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
                if (self.selectedPackageClone()) |pkg| {
                    self.popup.deinit(self.allocator);
                    self.popup = switch (self.mode) {
                        .search => .{ .confirm = pkg },
                        .installed => .{ .confirm_remove = pkg },
                        .updates => .{ .confirm_upgrade_one = .{
                            .pkg = pkg,
                            .old_version = self.allocator.dupe(u8, upgradeOldVersion(pkg) orelse "?") catch return,
                        } },
                    };
                }
            },
            .upgrade_all => {
                if (self.upgrade_warn) |old| {
                    self.allocator.free(old);
                    self.upgrade_warn = null;
                }
                var http_client: http.Client = .{ .allocator = self.allocator, .io = self.io };
                defer http_client.deinit();
                const skip_live = if (self.environ_map) |env| env.get("PAKMAP_SKIP_LIVE") != null else std.c.getenv("PAKMAP_SKIP_LIVE") != null;
                var news: std.ArrayList(news_mod.NewsItem) = news_mod.fetchArchNews(
                    self.allocator,
                    self.io,
                    &http_client,
                    self.config.behavior.news_enabled,
                    self.config.search.timeout_secs,
                    skip_live,
                ) catch .empty;
                defer news_mod.deinitNews(self.allocator, &news);
                const now_epoch: i64 = @intCast(@divFloor(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
                if (news_mod.hasIntervention(news.items, now_epoch, true)) {
                    var wb: std.ArrayList(u8) = .empty;
                    var count: usize = 0;
                    for (news.items) |it| {
                        if (!it.needs_action) continue;
                        if (count > 0) wb.appendSlice(self.allocator, "; ") catch {};
                        wb.appendSlice(self.allocator, it.title) catch {};
                        count += 1;
                        if (count >= 2) break;
                    }
                    self.upgrade_warn = wb.toOwnedSlice(self.allocator) catch null;
                }
                self.popup.deinit(self.allocator);
                self.popup = .confirm_upgrade;
            },
            .toggle_orphans => {
                self.orphans_only = !self.orphans_only;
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
            .yank_name => {
                if (self.selectedPackageName()) |name| {
                    if (osc52.osc52CopySeq(self.allocator, name)) |seq| {
                        defer self.allocator.free(seq);
                        osc52.writeOsc52(seq);
                    } else |_| {}
                    var b: [160]u8 = undefined;
                    self.setStatus(.info, std.fmt.bufPrint(&b, "copied: {s}", .{name}) catch "copied");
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

    pub fn run(self: *App, term: *term_mod.Terminal) !void {
        term_mod.installSignalHandlers();

        if (self.needs_search) {
            self.triggerSearch();
            self.needs_search = false;
        }

        while (!self.should_quit) {
            if (term_mod.signalQuitRequested() or term_mod.stdioDead()) {
                self.should_quit = true;
                break;
            }
            if (self.expireStatus()) self.dirty = true;
            self.pollSearchResults();

            if (self.dirty or self.is_loading) {
                const throttle_ms: u64 = if (self.legs != null) 150 else 500;
                const throttled = !self.dirty and self.elapsedMsSince(self.last_draw_ns) < throttle_ms;
                if (!throttled) {
                    const frame_buf = try term.beginFrame();
                    try ui.draw(self.allocator, frame_buf, self);
                    try term.present();
                    self.last_draw_ns = Io.Clock.awake.now(self.io).nanoseconds;
                    self.dirty = false;
                }
            }

            const poll_ms: i32 = @intCast(std.math.clamp(self.config.tui.poll_ms, 50, 1000));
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
