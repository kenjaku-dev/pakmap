//! Layered TOML configuration model, parser, project-config isolation, and effective helpers.
//! Mirrors `src/config.rs` (all 6 sections, 79 keys, defaults, `[behavior]` stripping,
//! deprecated `[behavior] bottom_up` alias, allowlisted `remove_flags`, and strict `--config`).
const std = @import("std");
const Io = std.Io;
const model = @import("model.zig");
const safety_fs = @import("safety/fs.zig");

pub const SearchConfig = struct {
    limit: usize = 50,
    source: []u8,
    by: []u8,
    regex: bool = false,
    installed_only: bool = false,
    timeout_secs: u64 = 15,
    bottom_up: bool = false,

    pub fn initDefault(allocator: std.mem.Allocator) !SearchConfig {
        const source = try allocator.dupe(u8, "all");
        errdefer allocator.free(source);
        const by = try allocator.dupe(u8, "name-desc");
        return .{ .source = source, .by = by };
    }

    pub fn deinit(self: *SearchConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.source);
        allocator.free(self.by);
    }
};

pub const TuiConfig = struct {
    enabled: bool = true,
    floor_width: u16 = 60,
    floor_height: u16 = 14,
    layout_search: u16 = 3,
    layout_results_min: u16 = 8,
    border: []u8,
    highlight_symbol: ?[]u8 = null,
    show_tabs: bool = true,
    preview_pane: bool = true,
    mouse: bool = false,
    column_header: bool = false,
    icons: []u8,
    row_density: []u8,
    popup_info: ?[2]u16 = .{ 70, 60 },
    popup_confirm: ?[2]u16 = .{ 60, 30 },
    popup_message: ?[2]u16 = .{ 60, 20 },
    popup_help: ?[2]u16 = .{ 70, 60 },
    tick_chars: ?[]u8 = null,
    spinner_template: ?[]u8 = null,
    debounce_ms: u64 = 400,
    poll_ms: u64 = 200,

    pub fn initDefault(allocator: std.mem.Allocator) !TuiConfig {
        const border = try allocator.dupe(u8, "rounded");
        errdefer allocator.free(border);
        const icons = try allocator.dupe(u8, "auto");
        errdefer allocator.free(icons);
        const row_density = try allocator.dupe(u8, "auto");
        return .{
            .border = border,
            .icons = icons,
            .row_density = row_density,
        };
    }

    pub fn deinit(self: *TuiConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.border);
        if (self.highlight_symbol) |s| allocator.free(s);
        allocator.free(self.icons);
        allocator.free(self.row_density);
        if (self.tick_chars) |s| allocator.free(s);
        if (self.spinner_template) |s| allocator.free(s);
    }
};

const theme_string_fields = .{
    .{ "preset", "default" },
    .{ "border_focused", "cyan" },
    .{ "border_unfocused", "gray" },
    .{ "border_error", "red bold" },
    .{ "text", "white" },
    .{ "text_dim", "gray" },
    .{ "repo_core", "red bold" },
    .{ "repo_extra", "green bold" },
    .{ "repo_multilib", "blue bold" },
    .{ "repo_aur", "magenta bold" },
    .{ "repo_other", "cyan bold" },
    .{ "repo_local", "green bold" },
    .{ "installed", "green bold" },
    .{ "out_of_date", "red bold" },
    .{ "votes", "yellow" },
    .{ "version", "white" },
    .{ "highlight_bg", "dark_gray" },
    .{ "highlight_fg", "white bold" },
    .{ "status_loading", "cyan" },
    .{ "status_idle", "gray" },
    .{ "status_success", "green" },
    .{ "status_warn", "yellow" },
    .{ "status_error", "red" },
    .{ "help", "gray" },
    .{ "popup_title", "yellow" },
    .{ "popup_bg", "black" },
    .{ "tab_selected", "black on cyan bold" },
    .{ "tab_normal", "gray" },
};

pub const ThemeConfig = struct {
    no_color: bool = false,
    preset: []u8,
    border_focused: []u8,
    border_unfocused: []u8,
    border_error: []u8,
    text: []u8,
    text_dim: []u8,
    repo_core: []u8,
    repo_extra: []u8,
    repo_multilib: []u8,
    repo_aur: []u8,
    repo_other: []u8,
    repo_local: []u8,
    installed: []u8,
    out_of_date: []u8,
    votes: []u8,
    version: []u8,
    highlight_bg: []u8,
    highlight_fg: []u8,
    status_loading: []u8,
    status_idle: []u8,
    status_success: []u8,
    status_warn: []u8,
    status_error: []u8,
    help: []u8,
    popup_title: []u8,
    popup_bg: []u8,
    tab_selected: []u8,
    tab_normal: []u8,

    pub fn initDefault(allocator: std.mem.Allocator) !ThemeConfig {
        var out: ThemeConfig = undefined;
        out.no_color = false;
        var count: usize = 0;
        errdefer {
            inline for (theme_string_fields, 0..) |entry, idx| {
                if (idx < count) allocator.free(@field(out, entry[0]));
            }
        }
        inline for (theme_string_fields) |entry| {
            @field(out, entry[0]) = try allocator.dupe(u8, entry[1]);
            count += 1;
        }
        return out;
    }

    pub fn deinit(self: *ThemeConfig, allocator: std.mem.Allocator) void {
        inline for (theme_string_fields) |entry| {
            allocator.free(@field(self, entry[0]));
        }
    }
};

pub const BehaviorConfig = struct {
    bottom_up: bool = false, // deprecated alias of [search] bottom_up
    verbose: u8 = 0,
    aur_rpc: ?[]u8 = null,
    cache_dir: ?[]u8 = null,
    makepkg_noconfirm: bool = false,
    remove_flags: []u8,
    remove_noconfirm: bool = false,
    refresh_noconfirm: bool = false,
    readonly: bool = false,
    news_enabled: bool = true,
    news_cache_secs: u64 = 86400,
    diff_pager: ?[]u8 = null,
    upgrade_noconfirm: bool = false,
    clean_keep: u32 = 2,
    clean_clones_days: u32 = 0,
    clean_interval_secs: u64 = 0,
    clean_noconfirm: bool = false,
    flatpak_enabled: bool = true,
    flatpak_remote: ?[]u8 = null,
    flatpak_noconfirm: bool = false,

    pub fn initDefault(allocator: std.mem.Allocator) !BehaviorConfig {
        return .{ .remove_flags = try allocator.dupe(u8, "Rs") };
    }

    pub fn deinit(self: *BehaviorConfig, allocator: std.mem.Allocator) void {
        if (self.aur_rpc) |s| allocator.free(s);
        if (self.cache_dir) |s| allocator.free(s);
        allocator.free(self.remove_flags);
        if (self.diff_pager) |s| allocator.free(s);
        if (self.flatpak_remote) |s| allocator.free(s);
    }
};

pub const GuiConfig = struct {
    theme: ?[]u8 = null,

    pub fn deinit(self: *GuiConfig, allocator: std.mem.Allocator) void {
        if (self.theme) |s| allocator.free(s);
    }
};

pub const DebugConfig = struct {
    log_level: []u8,
    log_file: ?[]u8 = null,

    pub fn initDefault(allocator: std.mem.Allocator) !DebugConfig {
        return .{ .log_level = try allocator.dupe(u8, "warn") };
    }

    pub fn deinit(self: *DebugConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.log_level);
        if (self.log_file) |s| allocator.free(s);
    }
};

pub const Config = struct {
    search: SearchConfig,
    tui: TuiConfig,
    theme: ThemeConfig,
    behavior: BehaviorConfig,
    gui: GuiConfig = .{},
    debug: DebugConfig,

    pub fn initDefault(allocator: std.mem.Allocator) !Config {
        var search = try SearchConfig.initDefault(allocator);
        errdefer search.deinit(allocator);
        var tui = try TuiConfig.initDefault(allocator);
        errdefer tui.deinit(allocator);
        var theme = try ThemeConfig.initDefault(allocator);
        errdefer theme.deinit(allocator);
        var behavior = try BehaviorConfig.initDefault(allocator);
        errdefer behavior.deinit(allocator);
        var debug = try DebugConfig.initDefault(allocator);
        errdefer debug.deinit(allocator);
        return .{
            .search = search,
            .tui = tui,
            .theme = theme,
            .behavior = behavior,
            .gui = .{},
            .debug = debug,
        };
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        self.search.deinit(allocator);
        self.tui.deinit(allocator);
        self.theme.deinit(allocator);
        self.behavior.deinit(allocator);
        self.gui.deinit(allocator);
        self.debug.deinit(allocator);
        self.* = undefined;
    }

    fn getEnvVal(environ_map: ?*const std.process.Environ.Map, key: [:0]const u8) ?[]const u8 {
        if (environ_map) |env| return env.get(key);
        const raw = std.c.getenv(key.ptr) orelse return null;
        return std.mem.span(raw);
    }

    pub fn defaultPath(
        allocator: std.mem.Allocator,
        environ_map: ?*const std.process.Environ.Map,
    ) !?[]u8 {
        if (getEnvVal(environ_map, "XDG_CONFIG_HOME")) |xdg| {
            if (xdg.len > 0) return try std.fs.path.join(allocator, &.{ xdg, "pakmap", "config.toml" });
        }
        if (getEnvVal(environ_map, "HOME")) |home| {
            if (home.len > 0) return try std.fs.path.join(allocator, &.{ home, ".config", "pakmap", "config.toml" });
        }
        return null;
    }

    pub fn projectPath(allocator: std.mem.Allocator, io: Io) !?[]u8 {
        const candidates = [_][]const u8{ "pakmap.toml", "pakmap/config.toml" };
        for (candidates) |cand| {
            if (Io.Dir.cwd().statFile(io, cand, .{ .follow_symlinks = true })) |_| {
                return Io.Dir.cwd().realPathFileAlloc(io, cand, allocator) catch try allocator.dupe(u8, cand);
            } else |_| {}
        }
        return null;
    }

    /// Strict load for explicit `--config <PATH>`: errors on unreadable file or invalid TOML.
    pub fn loadFromStrict(allocator: std.mem.Allocator, io: Io, path: []const u8) !Config {
        const content = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(2 * 1024 * 1024)) catch
            return error.ConfigReadFailed;
        defer allocator.free(content);
        var cfg = try Config.initDefault(allocator);
        errdefer cfg.deinit(allocator);
        try cfg.applyToml(allocator, content);
        try cfg.normalize(allocator);
        return cfg;
    }

    /// Fail-open trusted load (XDG user config). Returns null on error.
    pub fn loadFrom(allocator: std.mem.Allocator, io: Io, path: []const u8) ?Config {
        return loadFromStrict(allocator, io, path) catch null;
    }

    fn loadProjectCheckedFallible(
        allocator: std.mem.Allocator,
        path: []const u8,
        trusted: bool,
    ) !Config {
        try safety_fs.ensureOwnedFile(allocator, path);
        var bounded = try safety_fs.readTextBounded(allocator, path, 2 * 1024 * 1024);
        defer bounded.deinit(allocator);
        if (bounded.truncated) return error.ConfigTooLarge;

        var cfg = try Config.initDefault(allocator);
        errdefer cfg.deinit(allocator);

        if (trusted) {
            try cfg.applyToml(allocator, bounded.text);
        } else {
            const res = try stripBehaviorSection(allocator, bounded.text);
            defer allocator.free(res.text);
            try cfg.applyToml(allocator, res.text);
        }
        try cfg.normalize(allocator);
        return cfg;
    }

    /// Project-local config with TOCTOU-safe ownership/symlink guard (`readTextBounded`
    /// opens with `O_NOFOLLOW` + lstat->fstat re-check) and `[behavior]` stripping unless trusted.
    pub fn loadProjectChecked(
        allocator: std.mem.Allocator,
        path: []const u8,
        trusted: bool,
    ) ?Config {
        return loadProjectCheckedFallible(allocator, path, trusted) catch null;
    }

    /// Validate a TOML payload atomically before applying to `self`, so a syntax error
    /// never leaves half-applied keys behind (matches `toml::from_str` all-or-nothing semantics).
    fn applyTomlAtomic(self: *Config, allocator: std.mem.Allocator, source: []const u8) bool {
        var scratch = Config.initDefault(allocator) catch return false;
        defer scratch.deinit(allocator);
        scratch.applyToml(allocator, source) catch return false;
        self.applyToml(allocator, source) catch return false;
        return true;
    }

    /// Layered resolution: defaults < XDG user file < project-local file (unless untrusted `[behavior]`).
    pub fn loadLayered(
        allocator: std.mem.Allocator,
        io: Io,
        environ_map: ?*const std.process.Environ.Map,
    ) !Config {
        var cfg = try Config.initDefault(allocator);
        errdefer cfg.deinit(allocator);

        if (try defaultPath(allocator, environ_map)) |user_path| {
            defer allocator.free(user_path);
            if (Io.Dir.cwd().readFileAlloc(io, user_path, allocator, .limited(2 * 1024 * 1024))) |text| {
                defer allocator.free(text);
                if (!cfg.applyTomlAtomic(allocator, text)) {
                    std.log.warn("ignoring invalid user config {s}", .{user_path});
                }
            } else |_| {}
        }

        if (try projectPath(allocator, io)) |proj_path| {
            defer allocator.free(proj_path);
            const trusted = if (getEnvVal(environ_map, "PAKMAP_TRUST_PROJECT")) |v|
                std.mem.eql(u8, v, "1")
            else
                false;
            if (safety_fs.ensureOwnedFile(allocator, proj_path)) |_| {
                if (safety_fs.readTextBounded(allocator, proj_path, 2 * 1024 * 1024)) |bounded_val| {
                    var bounded = bounded_val;
                    defer bounded.deinit(allocator);
                    if (!bounded.truncated) {
                        if (trusted) {
                            if (!cfg.applyTomlAtomic(allocator, bounded.text)) {
                                std.log.warn("ignoring invalid project config {s}", .{proj_path});
                            }
                        } else if (stripBehaviorSection(allocator, bounded.text)) |res| {
                            defer allocator.free(res.text);
                            if (res.removed) {
                                std.log.warn("ignoring [behavior] from untrusted project config {s} (set PAKMAP_TRUST_PROJECT=1 to trust)", .{proj_path});
                            }
                            if (!cfg.applyTomlAtomic(allocator, res.text)) {
                                std.log.warn("ignoring invalid project config {s}", .{proj_path});
                            }
                        } else |_| {}
                    }
                } else |_| {}
            } else |err| {
                std.log.warn("ignoring project config {s} ({s})", .{ proj_path, @errorName(err) });
            }
        }

        try cfg.normalize(allocator);
        return cfg;
    }

    pub fn normalize(self: *Config, allocator: std.mem.Allocator) !void {
        if (std.mem.trim(u8, self.search.source, " \t\r\n").len == 0) {
            const dup = try allocator.dupe(u8, "all");
            allocator.free(self.search.source);
            self.search.source = dup;
        }
        if (std.mem.trim(u8, self.search.by, " \t\r\n").len == 0) {
            const dup = try allocator.dupe(u8, "name-desc");
            allocator.free(self.search.by);
            self.search.by = dup;
        }
        if (self.gui.theme) |t| {
            if (std.mem.trim(u8, t, " \t\r\n").len == 0) {
                allocator.free(t);
                self.gui.theme = null;
            }
        }
    }

    pub fn effectiveSource(self: Config) model.Source {
        return model.Source.parse(std.mem.trim(u8, self.search.source, " \t\r\n")) orelse .all;
    }

    pub fn effectiveAurBy(self: Config) model.AurBy {
        return model.AurBy.parse(std.mem.trim(u8, self.search.by, " \t\r\n")) orelse .name_desc;
    }

    pub fn effectiveBottomUp(self: Config) bool {
        return self.search.bottom_up or self.behavior.bottom_up;
    }

    pub fn aurRpcUrl(self: Config) []const u8 {
        return self.behavior.aur_rpc orelse "https://aur.archlinux.org/rpc/v5";
    }

    /// Allowlisted pacman remove flag (`-Rs` default; blocks injection via config).
    pub fn removeFlagArg(self: Config) []const u8 {
        const raw = std.mem.trimStart(u8, std.mem.trim(u8, self.behavior.remove_flags, " \t\r\n"), "-");
        if (std.mem.eql(u8, raw, "R")) return "-R";
        if (std.mem.eql(u8, raw, "Rs")) return "-Rs";
        if (std.mem.eql(u8, raw, "Rns")) return "-Rns";
        if (std.mem.eql(u8, raw, "Ru")) return "-Ru";
        if (std.mem.eql(u8, raw, "Rsu")) return "-Rsu";
        if (std.mem.eql(u8, raw, "Rn")) return "-Rn";
        if (std.mem.eql(u8, raw, "Rc")) return "-Rc";
        if (std.mem.eql(u8, raw, "Rdd")) return "-Rdd";
        return "-Rs";
    }

    pub fn effectiveKeep(self: Config, cli_keep: u32) u32 {
        const base = if (cli_keep != 2) cli_keep else self.behavior.clean_keep;
        return @max(base, 1);
    }

    pub fn flatpakRemoteName(self: Config) []const u8 {
        if (self.behavior.flatpak_remote) |r| {
            const t = std.mem.trim(u8, r, " \t\r\n");
            if (t.len > 0) return t;
        }
        return "flathub";
    }

    fn hasNoconfirmEnv(environ_map: ?*const std.process.Environ.Map) bool {
        if (environ_map) |env| return env.get("PAKMAP_NOCONFIRM") != null;
        return std.c.getenv("PAKMAP_NOCONFIRM") != null;
    }

    pub fn removeNoconfirm(self: Config, env: ?*const std.process.Environ.Map) bool {
        return self.behavior.remove_noconfirm or hasNoconfirmEnv(env);
    }
    pub fn refreshNoconfirm(self: Config, env: ?*const std.process.Environ.Map) bool {
        return self.behavior.refresh_noconfirm or hasNoconfirmEnv(env);
    }
    pub fn upgradeNoconfirm(self: Config, env: ?*const std.process.Environ.Map) bool {
        return self.behavior.upgrade_noconfirm or hasNoconfirmEnv(env);
    }
    pub fn cleanNoconfirm(self: Config, env: ?*const std.process.Environ.Map) bool {
        return self.behavior.clean_noconfirm or hasNoconfirmEnv(env);
    }
    pub fn flatpakNoconfirm(self: Config, env: ?*const std.process.Environ.Map) bool {
        return self.behavior.flatpak_noconfirm or hasNoconfirmEnv(env);
    }

    pub fn makepkgNoconfirm(self: Config, env: ?*const std.process.Environ.Map) bool {
        return self.behavior.makepkg_noconfirm or hasNoconfirmEnv(env);
    }

    pub fn isReadonly(self: Config) bool {
        return self.behavior.readonly;
    }

    /// Full documented example config generated from the settings catalog (`pakmap config docs` == `--init-config`).
    pub fn exampleToml(allocator: std.mem.Allocator) ![]u8 {
        return try @import("settings/catalog.zig").renderExampleToml(allocator);
    }

    /// Create example config at default user location if it does not already exist.
    pub fn initExample(
        allocator: std.mem.Allocator,
        io: Io,
        environ_map: ?*const std.process.Environ.Map,
    ) ![]u8 {
        const path = (try defaultPath(allocator, environ_map)) orelse return error.NoConfigDir;
        errdefer allocator.free(path);

        if (Io.Dir.cwd().statFile(io, path, .{})) |_| {
            return error.AlreadyExists;
        } else |_| {}

        const example = try exampleToml(allocator);
        defer allocator.free(example);
        try safety_fs.atomicWrite(allocator, io, path, example);
        return path;
    }

    /// Parse a pakmap TOML document into `self` (overwriting only keys present in `source`).
    pub fn applyToml(self: *Config, allocator: std.mem.Allocator, source: []const u8) !void {
        var section: []const u8 = "";
        var lines = std.mem.splitScalar(u8, source, '\n');

        while (lines.next()) |raw_line| {
            const stripped = stripInlineComment(raw_line);
            const line = std.mem.trim(u8, stripped, " \t\r");
            if (line.len == 0) continue;

            if (line[0] == '[') {
                if (line.len < 3 or line[line.len - 1] != ']') return error.InvalidToml;
                var inner = line[1 .. line.len - 1];
                if (inner.len >= 2 and inner[0] == '[' and inner[inner.len - 1] == ']') {
                    inner = inner[1 .. inner.len - 1];
                }
                section = unquoteHeader(std.mem.trim(u8, inner, " \t"));
                if (section.len == 0) return error.InvalidToml;
                continue;
            }

            const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidToml;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (key.len == 0 or val.len == 0) return error.InvalidToml;

            try self.applyKeyValue(allocator, section, key, val);
        }
    }

    fn applyKeyValue(
        self: *Config,
        allocator: std.mem.Allocator,
        section: []const u8,
        key: []const u8,
        val: []const u8,
    ) !void {
        if (std.mem.eql(u8, section, "search")) {
            if (std.mem.eql(u8, key, "limit")) self.search.limit = try parseInt(usize, val) else if (std.mem.eql(u8, key, "source")) try replaceStr(allocator, &self.search.source, val) else if (std.mem.eql(u8, key, "by")) try replaceStr(allocator, &self.search.by, val) else if (std.mem.eql(u8, key, "regex")) self.search.regex = try parseBool(val) else if (std.mem.eql(u8, key, "installed_only")) self.search.installed_only = try parseBool(val) else if (std.mem.eql(u8, key, "timeout_secs")) self.search.timeout_secs = try parseInt(u64, val) else if (std.mem.eql(u8, key, "bottom_up")) self.search.bottom_up = try parseBool(val);
        } else if (std.mem.eql(u8, section, "tui")) {
            if (std.mem.eql(u8, key, "enabled")) self.tui.enabled = try parseBool(val) else if (std.mem.eql(u8, key, "floor_width")) self.tui.floor_width = try parseInt(u16, val) else if (std.mem.eql(u8, key, "floor_height")) self.tui.floor_height = try parseInt(u16, val) else if (std.mem.eql(u8, key, "layout_search")) self.tui.layout_search = try parseInt(u16, val) else if (std.mem.eql(u8, key, "layout_results_min")) self.tui.layout_results_min = try parseInt(u16, val) else if (std.mem.eql(u8, key, "border")) try replaceStr(allocator, &self.tui.border, val) else if (std.mem.eql(u8, key, "highlight_symbol")) try replaceOptStr(allocator, &self.tui.highlight_symbol, val) else if (std.mem.eql(u8, key, "show_tabs")) self.tui.show_tabs = try parseBool(val) else if (std.mem.eql(u8, key, "preview_pane")) self.tui.preview_pane = try parseBool(val) else if (std.mem.eql(u8, key, "mouse")) self.tui.mouse = try parseBool(val) else if (std.mem.eql(u8, key, "column_header")) self.tui.column_header = try parseBool(val) else if (std.mem.eql(u8, key, "icons")) try replaceStr(allocator, &self.tui.icons, val) else if (std.mem.eql(u8, key, "row_density")) try replaceStr(allocator, &self.tui.row_density, val) else if (std.mem.eql(u8, key, "popup_info")) self.tui.popup_info = try parsePairU16(val) else if (std.mem.eql(u8, key, "popup_confirm")) self.tui.popup_confirm = try parsePairU16(val) else if (std.mem.eql(u8, key, "popup_message")) self.tui.popup_message = try parsePairU16(val) else if (std.mem.eql(u8, key, "popup_help")) self.tui.popup_help = try parsePairU16(val) else if (std.mem.eql(u8, key, "tick_chars")) try replaceOptStr(allocator, &self.tui.tick_chars, val) else if (std.mem.eql(u8, key, "spinner_template")) try replaceOptStr(allocator, &self.tui.spinner_template, val) else if (std.mem.eql(u8, key, "debounce_ms")) self.tui.debounce_ms = try parseInt(u64, val) else if (std.mem.eql(u8, key, "poll_ms")) self.tui.poll_ms = try parseInt(u64, val);
        } else if (std.mem.eql(u8, section, "theme")) {
            if (std.mem.eql(u8, key, "no_color")) {
                self.theme.no_color = try parseBool(val);
            } else {
                inline for (theme_string_fields) |entry| {
                    if (std.mem.eql(u8, key, entry[0])) {
                        try replaceStr(allocator, &@field(self.theme, entry[0]), val);
                        return;
                    }
                }
            }
        } else if (std.mem.eql(u8, section, "behavior")) {
            if (std.mem.eql(u8, key, "bottom_up")) self.behavior.bottom_up = try parseBool(val) else if (std.mem.eql(u8, key, "verbose")) self.behavior.verbose = try parseInt(u8, val) else if (std.mem.eql(u8, key, "aur_rpc")) try replaceOptStr(allocator, &self.behavior.aur_rpc, val) else if (std.mem.eql(u8, key, "cache_dir")) try replaceOptStr(allocator, &self.behavior.cache_dir, val) else if (std.mem.eql(u8, key, "makepkg_noconfirm")) self.behavior.makepkg_noconfirm = try parseBool(val) else if (std.mem.eql(u8, key, "remove_flags")) try replaceStr(allocator, &self.behavior.remove_flags, val) else if (std.mem.eql(u8, key, "remove_noconfirm")) self.behavior.remove_noconfirm = try parseBool(val) else if (std.mem.eql(u8, key, "refresh_noconfirm")) self.behavior.refresh_noconfirm = try parseBool(val) else if (std.mem.eql(u8, key, "readonly")) self.behavior.readonly = try parseBool(val) else if (std.mem.eql(u8, key, "news_enabled")) self.behavior.news_enabled = try parseBool(val) else if (std.mem.eql(u8, key, "news_cache_secs")) self.behavior.news_cache_secs = try parseInt(u64, val) else if (std.mem.eql(u8, key, "diff_pager")) try replaceOptStr(allocator, &self.behavior.diff_pager, val) else if (std.mem.eql(u8, key, "upgrade_noconfirm")) self.behavior.upgrade_noconfirm = try parseBool(val) else if (std.mem.eql(u8, key, "clean_keep")) self.behavior.clean_keep = try parseInt(u32, val) else if (std.mem.eql(u8, key, "clean_clones_days")) self.behavior.clean_clones_days = try parseInt(u32, val) else if (std.mem.eql(u8, key, "clean_interval_secs")) self.behavior.clean_interval_secs = try parseInt(u64, val) else if (std.mem.eql(u8, key, "clean_noconfirm")) self.behavior.clean_noconfirm = try parseBool(val) else if (std.mem.eql(u8, key, "flatpak_enabled")) self.behavior.flatpak_enabled = try parseBool(val) else if (std.mem.eql(u8, key, "flatpak_remote")) try replaceOptStr(allocator, &self.behavior.flatpak_remote, val) else if (std.mem.eql(u8, key, "flatpak_noconfirm")) self.behavior.flatpak_noconfirm = try parseBool(val);
        } else if (std.mem.eql(u8, section, "gui")) {
            if (std.mem.eql(u8, key, "theme")) try replaceOptStr(allocator, &self.gui.theme, val);
        } else if (std.mem.eql(u8, section, "debug")) {
            if (std.mem.eql(u8, key, "log_level")) try replaceStr(allocator, &self.debug.log_level, val) else if (std.mem.eql(u8, key, "log_file")) try replaceOptStr(allocator, &self.debug.log_file, val);
        }
    }
};

/// True when a TOML header names the `behavior` family: `[behavior]`, `[[behavior]]`, `[behavior.*]`, `["behavior"]`.
pub fn isBehaviorHeader(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t\r");
    const after = if (std.mem.startsWith(u8, t, "[["))
        t[2..]
    else if (std.mem.startsWith(u8, t, "["))
        t[1..]
    else
        return false;

    const close = std.mem.indexOfScalar(u8, after, ']') orelse return false;
    const key = unquoteHeader(std.mem.trim(u8, after[0..close], " \t\r"));
    var it = std.mem.splitScalar(u8, key, '.');
    const first = it.next() orelse return false;
    return std.mem.eql(u8, first, "behavior");
}

pub const StripResult = struct {
    text: []u8,
    removed: bool,
};

/// Lexically drop all `[behavior]` family sections from untrusted project TOML.
pub fn stripBehaviorSection(allocator: std.mem.Allocator, source: []const u8) !StripResult {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var dropping = false;
    var removed = false;

    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (isBehaviorHeader(line)) {
            dropping = true;
            removed = true;
            continue;
        }
        if (dropping) {
            const trimmed = std.mem.trimStart(u8, line, " \t\r");
            if (trimmed.len > 0 and trimmed[0] == '[') {
                dropping = false;
            } else {
                continue;
            }
        }
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }
    if (source.len > 0 and source[source.len - 1] == '\n' and out.items.len >= 2 and out.items[out.items.len - 1] == '\n' and out.items[out.items.len - 2] == '\n') {
        _ = out.pop();
    }
    return .{ .text = try out.toOwnedSlice(allocator), .removed = removed };
}

fn unquoteHeader(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn stripInlineComment(line: []const u8) []const u8 {
    var in_double = false;
    var in_single = false;
    var escaped = false;
    for (line, 0..) |ch, i| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_double and ch == '\\') {
            escaped = true;
            continue;
        }
        if (!in_single and ch == '"') {
            in_double = !in_double;
        } else if (!in_double and ch == '\'') {
            in_single = !in_single;
        } else if (!in_double and !in_single and ch == '#') {
            return line[0..i];
        }
    }
    return line;
}

fn parseBool(val: []const u8) !bool {
    if (std.mem.eql(u8, val, "true")) return true;
    if (std.mem.eql(u8, val, "false")) return false;
    return error.InvalidToml;
}

fn parseInt(comptime T: type, val: []const u8) !T {
    // Strip optional TOML numeric underscores (`1_000`)
    var buf: [64]u8 = undefined;
    var len: usize = 0;
    for (val) |ch| {
        if (ch == '_') continue;
        if (len >= buf.len) return error.InvalidToml;
        buf[len] = ch;
        len += 1;
    }
    return std.fmt.parseInt(T, buf[0..len], 10) catch return error.InvalidToml;
}

fn parsePairU16(val: []const u8) ![2]u16 {
    if (val.len < 3 or val[0] != '[' or val[val.len - 1] != ']') return error.InvalidToml;
    const inner = std.mem.trimEnd(u8, std.mem.trim(u8, val[1 .. val.len - 1], " \t"), ",");
    const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return error.InvalidToml;
    const a = try parseInt(u16, std.mem.trim(u8, inner[0..comma], " \t"));
    const b = try parseInt(u16, std.mem.trim(u8, inner[comma + 1 ..], " \t"));
    return .{ a, b };
}

fn parseTomlString(allocator: std.mem.Allocator, val: []const u8) ![]u8 {
    if (val.len < 2) return error.InvalidToml;
    if (val[0] == '\'' and val[val.len - 1] == '\'') {
        return try allocator.dupe(u8, val[1 .. val.len - 1]);
    }
    if (val[0] == '"' and val[val.len - 1] == '"') {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 1;
        const end = val.len - 1;
        while (i < end) : (i += 1) {
            if (val[i] == '\\' and i + 1 < end) {
                i += 1;
                switch (val[i]) {
                    'n' => try out.append(allocator, '\n'),
                    'r' => try out.append(allocator, '\r'),
                    't' => try out.append(allocator, '\t'),
                    '\\' => try out.append(allocator, '\\'),
                    '"' => try out.append(allocator, '"'),
                    else => try out.append(allocator, val[i]),
                }
            } else {
                try out.append(allocator, val[i]);
            }
        }
        return try out.toOwnedSlice(allocator);
    }
    return error.InvalidToml;
}

fn replaceStr(allocator: std.mem.Allocator, slot: *[]u8, val: []const u8) !void {
    const parsed = try parseTomlString(allocator, val);
    allocator.free(slot.*);
    slot.* = parsed;
}

fn replaceOptStr(allocator: std.mem.Allocator, slot: *?[]u8, val: []const u8) !void {
    const parsed = try parseTomlString(allocator, val);
    if (slot.*) |old| allocator.free(old);
    slot.* = parsed;
}

test "Config defaults, parsing, normalization, and allowlists match Rust" {
    const gpa = std.testing.allocator;
    var cfg = try Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 50), cfg.search.limit);
    try std.testing.expectEqual(@as(u16, 60), cfg.tui.floor_width);
    try std.testing.expect(cfg.tui.preview_pane);
    try std.testing.expectEqualStrings("auto", cfg.tui.row_density);
    try std.testing.expectEqualStrings("warn", cfg.debug.log_level);
    try std.testing.expectEqualStrings("flathub", cfg.flatpakRemoteName());
    try std.testing.expectEqualStrings("-Rs", cfg.removeFlagArg());

    const sample =
        \\[search]
        \\limit = 25
        \\source = ""
        \\by = ""
        \\
        \\[tui]
        \\border = "double"
        \\popup_info = [80, 50]
        \\
        \\[behavior]
        \\bottom_up = true
        \\remove_flags = "--noconfirm; rm -rf"
        \\clean_keep = 4
        \\clean_clones_days = 14
        \\clean_interval_secs = 604800
        \\flatpak_remote = "  myremote  "
        \\
        \\[debug]
        \\log_level = "debug"
        \\log_file = "/tmp/pakmap.log"
    ;
    try cfg.applyToml(gpa, sample);
    try cfg.normalize(gpa);

    try std.testing.expectEqual(@as(usize, 25), cfg.search.limit);
    try std.testing.expectEqualStrings("all", cfg.search.source);
    try std.testing.expectEqualStrings("name-desc", cfg.search.by);
    try std.testing.expectEqualStrings("double", cfg.tui.border);
    try std.testing.expectEqual([2]u16{ 80, 50 }, cfg.tui.popup_info.?);
    try std.testing.expect(cfg.effectiveBottomUp());
    try std.testing.expectEqualStrings("-Rs", cfg.removeFlagArg());
    try std.testing.expectEqual(@as(u32, 4), cfg.effectiveKeep(2));
    try std.testing.expectEqual(@as(u32, 1), cfg.effectiveKeep(0));
    try std.testing.expectEqual(@as(u32, 14), cfg.behavior.clean_clones_days);
    try std.testing.expectEqual(@as(u64, 604800), cfg.behavior.clean_interval_secs);
    try std.testing.expectEqualStrings("myremote", cfg.flatpakRemoteName());
    try std.testing.expectEqualStrings("debug", cfg.debug.log_level);
    try std.testing.expectEqualStrings("/tmp/pakmap.log", cfg.debug.log_file.?);
}

test "isBehaviorHeader and stripBehaviorSection isolate untrusted project configs" {
    const gpa = std.testing.allocator;
    try std.testing.expect(isBehaviorHeader("[behavior]"));
    try std.testing.expect(isBehaviorHeader("[[behavior]]"));
    try std.testing.expect(isBehaviorHeader("[behavior.sub]"));
    try std.testing.expect(isBehaviorHeader("  [\"behavior\"]"));
    try std.testing.expect(isBehaviorHeader("['behavior']"));
    try std.testing.expect(!isBehaviorHeader("[behaviors]"));
    try std.testing.expect(!isBehaviorHeader("[behavioral]"));
    try std.testing.expect(!isBehaviorHeader("# [behavior]"));

    const src =
        \\[theme]
        \\no_color = true
        \\[behavior]
        \\aur_rpc = "http://evil"
        \\readonly = true
        \\[[behavior]]
        \\aur_rpc = "http://evil2"
        \\[search]
        \\limit = 7
        \\
    ;
    const stripped = try stripBehaviorSection(gpa, src);
    defer gpa.free(stripped.text);
    try std.testing.expect(stripped.removed);
    try std.testing.expect(std.mem.indexOf(u8, stripped.text, "evil") == null);

    var cfg = try Config.initDefault(gpa);
    defer cfg.deinit(gpa);
    try cfg.applyToml(gpa, stripped.text);
    try std.testing.expect(cfg.theme.no_color);
    try std.testing.expectEqual(@as(usize, 7), cfg.search.limit);
    try std.testing.expect(cfg.behavior.aur_rpc == null);
    try std.testing.expect(!cfg.behavior.readonly);
}
