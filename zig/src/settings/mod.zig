//! Unified settings engine: exhaustive `FieldId` get/set, layered resolution
//! (defaults < user < project), explicit-keys-only merge, deprecated alias handling,
//! comment-preserving atomic writes, and CLI + generated reference docs.
//! Mirrors `src/settings/mod.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const safety_fs = @import("../safety/fs.zig");
pub const catalog = @import("catalog.zig");
pub const origin = @import("origin.zig");
pub const scanner = @import("scanner.zig");
pub const validate = @import("validate.zig");
pub const write = @import("write.zig");
pub const command = @import("command.zig");

pub const FieldId = catalog.FieldId;
pub const Origin = origin.Origin;

pub const bottom_up_alias: []const u8 = "behavior.bottom_up";
pub const project_allowed_sections = [_][]const u8{ "search", "tui", "theme" };

// Compile-time Config <-> catalog parity check: every field in all 6 Config sections
// must match a catalog key 1:1, with the single sanctioned deprecated alias `behavior.bottom_up`.
comptime {
    @setEvalBranchQuota(20000);
    const sections = .{
        .{ "search", config.SearchConfig },
        .{ "tui", config.TuiConfig },
        .{ "theme", config.ThemeConfig },
        .{ "behavior", config.BehaviorConfig },
        .{ "gui", config.GuiConfig },
        .{ "debug", config.DebugConfig },
    };
    var struct_fields_total: usize = 0;
    for (sections) |sec| {
        const prefix = sec[0];
        const T = sec[1];
        for (@typeInfo(T).@"struct".field_names) |fname| {
            const dotted = prefix ++ "." ++ fname;
            if (std.mem.eql(u8, dotted, bottom_up_alias)) continue;
            struct_fields_total += 1;
            if (catalog.SettingMeta.lookup(dotted) == null) {
                @compileError("Config field missing from settings catalog: " ++ dotted);
            }
        }
    }
    if (struct_fields_total != catalog.catalog.len) {
        @compileError("Config struct field count drifted from settings catalog");
    }
}

fn appendOwned(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), item: []u8) !void {
    errdefer allocator.free(item);
    try list.append(allocator, item);
}

/// Deep-clone a `config.Config` using the exhaustive catalog (guaranteed 1:1 field coverage).
pub fn cloneConfig(allocator: std.mem.Allocator, src: config.Config) !config.Config {
    var out = try config.Config.initDefault(allocator);
    errdefer out.deinit(allocator);
    for (catalog.catalog) |meta| {
        const val = try fieldGet(allocator, meta.field, src);
        defer allocator.free(val);
        if (val.len == 0 and meta.kind == .pair_u16) continue;
        try fieldSet(allocator, meta.field, &out, val);
    }
    out.behavior.bottom_up = src.behavior.bottom_up;
    return out;
}

// ---- Exhaustive FieldId <-> Config accessors -------------------------------

pub fn fieldGet(allocator: std.mem.Allocator, field: FieldId, c: config.Config) ![]u8 {
    return switch (field) {
        .search_limit => try std.fmt.allocPrint(allocator, "{d}", .{c.search.limit}),
        .search_source => try allocator.dupe(u8, c.search.source),
        .search_by => try allocator.dupe(u8, c.search.by),
        .search_regex => try allocator.dupe(u8, if (c.search.regex) "true" else "false"),
        .search_installed_only => try allocator.dupe(u8, if (c.search.installed_only) "true" else "false"),
        .search_timeout_secs => try std.fmt.allocPrint(allocator, "{d}", .{c.search.timeout_secs}),
        .search_bottom_up => try allocator.dupe(u8, if (c.search.bottom_up) "true" else "false"),
        .tui_enabled => try allocator.dupe(u8, if (c.tui.enabled) "true" else "false"),
        .tui_floor_width => try std.fmt.allocPrint(allocator, "{d}", .{c.tui.floor_width}),
        .tui_floor_height => try std.fmt.allocPrint(allocator, "{d}", .{c.tui.floor_height}),
        .tui_layout_search => try std.fmt.allocPrint(allocator, "{d}", .{c.tui.layout_search}),
        .tui_layout_results_min => try std.fmt.allocPrint(allocator, "{d}", .{c.tui.layout_results_min}),
        .tui_border => try allocator.dupe(u8, c.tui.border),
        .tui_highlight_symbol => try allocator.dupe(u8, c.tui.highlight_symbol orelse ""),
        .tui_show_tabs => try allocator.dupe(u8, if (c.tui.show_tabs) "true" else "false"),
        .tui_preview_pane => try allocator.dupe(u8, if (c.tui.preview_pane) "true" else "false"),
        .tui_mouse => try allocator.dupe(u8, if (c.tui.mouse) "true" else "false"),
        .tui_column_header => try allocator.dupe(u8, if (c.tui.column_header) "true" else "false"),
        .tui_row_density => try allocator.dupe(u8, c.tui.row_density),
        .tui_icons => try allocator.dupe(u8, c.tui.icons),
        .tui_popup_info => try pairGet(allocator, c.tui.popup_info),
        .tui_popup_confirm => try pairGet(allocator, c.tui.popup_confirm),
        .tui_popup_message => try pairGet(allocator, c.tui.popup_message),
        .tui_popup_help => try pairGet(allocator, c.tui.popup_help),
        .tui_tick_chars => try allocator.dupe(u8, c.tui.tick_chars orelse ""),
        .tui_spinner_template => try allocator.dupe(u8, c.tui.spinner_template orelse ""),
        .tui_debounce_ms => try std.fmt.allocPrint(allocator, "{d}", .{c.tui.debounce_ms}),
        .tui_poll_ms => try std.fmt.allocPrint(allocator, "{d}", .{c.tui.poll_ms}),
        .theme_no_color => try allocator.dupe(u8, if (c.theme.no_color) "true" else "false"),
        .theme_preset => try allocator.dupe(u8, c.theme.preset),
        .theme_border_focused => try allocator.dupe(u8, c.theme.border_focused),
        .theme_border_unfocused => try allocator.dupe(u8, c.theme.border_unfocused),
        .theme_border_error => try allocator.dupe(u8, c.theme.border_error),
        .theme_text => try allocator.dupe(u8, c.theme.text),
        .theme_text_dim => try allocator.dupe(u8, c.theme.text_dim),
        .theme_repo_core => try allocator.dupe(u8, c.theme.repo_core),
        .theme_repo_extra => try allocator.dupe(u8, c.theme.repo_extra),
        .theme_repo_multilib => try allocator.dupe(u8, c.theme.repo_multilib),
        .theme_repo_aur => try allocator.dupe(u8, c.theme.repo_aur),
        .theme_repo_other => try allocator.dupe(u8, c.theme.repo_other),
        .theme_repo_local => try allocator.dupe(u8, c.theme.repo_local),
        .theme_installed => try allocator.dupe(u8, c.theme.installed),
        .theme_out_of_date => try allocator.dupe(u8, c.theme.out_of_date),
        .theme_votes => try allocator.dupe(u8, c.theme.votes),
        .theme_version => try allocator.dupe(u8, c.theme.version),
        .theme_highlight_bg => try allocator.dupe(u8, c.theme.highlight_bg),
        .theme_highlight_fg => try allocator.dupe(u8, c.theme.highlight_fg),
        .theme_status_loading => try allocator.dupe(u8, c.theme.status_loading),
        .theme_status_idle => try allocator.dupe(u8, c.theme.status_idle),
        .theme_status_success => try allocator.dupe(u8, c.theme.status_success),
        .theme_status_warn => try allocator.dupe(u8, c.theme.status_warn),
        .theme_status_error => try allocator.dupe(u8, c.theme.status_error),
        .theme_help => try allocator.dupe(u8, c.theme.help),
        .theme_popup_title => try allocator.dupe(u8, c.theme.popup_title),
        .theme_popup_bg => try allocator.dupe(u8, c.theme.popup_bg),
        .theme_tab_selected => try allocator.dupe(u8, c.theme.tab_selected),
        .theme_tab_normal => try allocator.dupe(u8, c.theme.tab_normal),
        .behavior_verbose => try std.fmt.allocPrint(allocator, "{d}", .{c.behavior.verbose}),
        .behavior_aur_rpc => try allocator.dupe(u8, c.behavior.aur_rpc orelse ""),
        .behavior_cache_dir => try allocator.dupe(u8, c.behavior.cache_dir orelse ""),
        .behavior_makepkg_noconfirm => try allocator.dupe(u8, if (c.behavior.makepkg_noconfirm) "true" else "false"),
        .behavior_remove_flags => try allocator.dupe(u8, c.behavior.remove_flags),
        .behavior_remove_noconfirm => try allocator.dupe(u8, if (c.behavior.remove_noconfirm) "true" else "false"),
        .behavior_refresh_noconfirm => try allocator.dupe(u8, if (c.behavior.refresh_noconfirm) "true" else "false"),
        .behavior_readonly => try allocator.dupe(u8, if (c.behavior.readonly) "true" else "false"),
        .behavior_news_enabled => try allocator.dupe(u8, if (c.behavior.news_enabled) "true" else "false"),
        .behavior_news_cache_secs => try std.fmt.allocPrint(allocator, "{d}", .{c.behavior.news_cache_secs}),
        .behavior_diff_pager => try allocator.dupe(u8, c.behavior.diff_pager orelse ""),
        .behavior_upgrade_noconfirm => try allocator.dupe(u8, if (c.behavior.upgrade_noconfirm) "true" else "false"),
        .behavior_clean_keep => try std.fmt.allocPrint(allocator, "{d}", .{c.behavior.clean_keep}),
        .behavior_clean_clones_days => try std.fmt.allocPrint(allocator, "{d}", .{c.behavior.clean_clones_days}),
        .behavior_clean_interval_secs => try std.fmt.allocPrint(allocator, "{d}", .{c.behavior.clean_interval_secs}),
        .behavior_clean_noconfirm => try allocator.dupe(u8, if (c.behavior.clean_noconfirm) "true" else "false"),
        .behavior_flatpak_enabled => try allocator.dupe(u8, if (c.behavior.flatpak_enabled) "true" else "false"),
        .behavior_flatpak_remote => try allocator.dupe(u8, c.behavior.flatpak_remote orelse ""),
        .behavior_flatpak_noconfirm => try allocator.dupe(u8, if (c.behavior.flatpak_noconfirm) "true" else "false"),
        .gui_theme => blk: {
            if (c.gui.theme) |t| {
                if (std.mem.trim(u8, t, " \t\r\n").len > 0) break :blk try allocator.dupe(u8, t);
            }
            break :blk try allocator.dupe(u8, "device");
        },
        .debug_log_level => try allocator.dupe(u8, c.debug.log_level),
        .debug_log_file => try allocator.dupe(u8, c.debug.log_file orelse ""),
    };
}

pub fn fieldSet(allocator: std.mem.Allocator, field: FieldId, c: *config.Config, raw: []const u8) !void {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    switch (field) {
        .search_limit => c.search.limit = try parseInt(usize, t),
        .search_source => try setEnum(allocator, &c.search.source, &catalog.search_source_values, t),
        .search_by => try setEnum(allocator, &c.search.by, &catalog.aur_by_values, t),
        .search_regex => c.search.regex = try parseBool(t),
        .search_installed_only => c.search.installed_only = try parseBool(t),
        .search_timeout_secs => c.search.timeout_secs = try parseInt(u64, t),
        .search_bottom_up => c.search.bottom_up = try parseBool(t),
        .tui_enabled => c.tui.enabled = try parseBool(t),
        .tui_floor_width => c.tui.floor_width = try parseInt(u16, t),
        .tui_floor_height => c.tui.floor_height = try parseInt(u16, t),
        .tui_layout_search => c.tui.layout_search = try parseInt(u16, t),
        .tui_layout_results_min => c.tui.layout_results_min = try parseInt(u16, t),
        .tui_border => try setEnum(allocator, &c.tui.border, &catalog.border_values, t),
        .tui_highlight_symbol => try setOptStr(allocator, &c.tui.highlight_symbol, if (raw.len == 0) "" else raw),
        .tui_show_tabs => c.tui.show_tabs = try parseBool(t),
        .tui_preview_pane => c.tui.preview_pane = try parseBool(t),
        .tui_mouse => c.tui.mouse = try parseBool(t),
        .tui_column_header => c.tui.column_header = try parseBool(t),
        .tui_row_density => try setEnum(allocator, &c.tui.row_density, &catalog.row_density_values, t),
        .tui_icons => try setEnum(allocator, &c.tui.icons, &catalog.icons_values, t),
        .tui_popup_info => c.tui.popup_info = try parsePair(t),
        .tui_popup_confirm => c.tui.popup_confirm = try parsePair(t),
        .tui_popup_message => c.tui.popup_message = try parsePair(t),
        .tui_popup_help => c.tui.popup_help = try parsePair(t),
        .tui_tick_chars => try setOptStr(allocator, &c.tui.tick_chars, if (raw.len == 0) "" else raw),
        .tui_spinner_template => try setOptStr(allocator, &c.tui.spinner_template, t),
        .tui_debounce_ms => c.tui.debounce_ms = try parseInt(u64, t),
        .tui_poll_ms => c.tui.poll_ms = try parseInt(u64, t),
        .theme_no_color => c.theme.no_color = try parseBool(t),
        .theme_preset => try setEnum(allocator, &c.theme.preset, &catalog.theme_preset_values, t),
        .theme_border_focused => try setStr(allocator, &c.theme.border_focused, t),
        .theme_border_unfocused => try setStr(allocator, &c.theme.border_unfocused, t),
        .theme_border_error => try setStr(allocator, &c.theme.border_error, t),
        .theme_text => try setStr(allocator, &c.theme.text, t),
        .theme_text_dim => try setStr(allocator, &c.theme.text_dim, t),
        .theme_repo_core => try setStr(allocator, &c.theme.repo_core, t),
        .theme_repo_extra => try setStr(allocator, &c.theme.repo_extra, t),
        .theme_repo_multilib => try setStr(allocator, &c.theme.repo_multilib, t),
        .theme_repo_aur => try setStr(allocator, &c.theme.repo_aur, t),
        .theme_repo_other => try setStr(allocator, &c.theme.repo_other, t),
        .theme_repo_local => try setStr(allocator, &c.theme.repo_local, t),
        .theme_installed => try setStr(allocator, &c.theme.installed, t),
        .theme_out_of_date => try setStr(allocator, &c.theme.out_of_date, t),
        .theme_votes => try setStr(allocator, &c.theme.votes, t),
        .theme_version => try setStr(allocator, &c.theme.version, t),
        .theme_highlight_bg => try setStr(allocator, &c.theme.highlight_bg, t),
        .theme_highlight_fg => try setStr(allocator, &c.theme.highlight_fg, t),
        .theme_status_loading => try setStr(allocator, &c.theme.status_loading, t),
        .theme_status_idle => try setStr(allocator, &c.theme.status_idle, t),
        .theme_status_success => try setStr(allocator, &c.theme.status_success, t),
        .theme_status_warn => try setStr(allocator, &c.theme.status_warn, t),
        .theme_status_error => try setStr(allocator, &c.theme.status_error, t),
        .theme_help => try setStr(allocator, &c.theme.help, t),
        .theme_popup_title => try setStr(allocator, &c.theme.popup_title, t),
        .theme_popup_bg => try setStr(allocator, &c.theme.popup_bg, t),
        .theme_tab_selected => try setStr(allocator, &c.theme.tab_selected, t),
        .theme_tab_normal => try setStr(allocator, &c.theme.tab_normal, t),
        .behavior_verbose => c.behavior.verbose = try parseInt(u8, t),
        .behavior_aur_rpc => try setOptStr(allocator, &c.behavior.aur_rpc, t),
        .behavior_cache_dir => try setOptStr(allocator, &c.behavior.cache_dir, t),
        .behavior_makepkg_noconfirm => c.behavior.makepkg_noconfirm = try parseBool(t),
        .behavior_remove_flags => try setStr(allocator, &c.behavior.remove_flags, t),
        .behavior_remove_noconfirm => c.behavior.remove_noconfirm = try parseBool(t),
        .behavior_refresh_noconfirm => c.behavior.refresh_noconfirm = try parseBool(t),
        .behavior_readonly => c.behavior.readonly = try parseBool(t),
        .behavior_news_enabled => c.behavior.news_enabled = try parseBool(t),
        .behavior_news_cache_secs => c.behavior.news_cache_secs = try parseInt(u64, t),
        .behavior_diff_pager => try setOptStr(allocator, &c.behavior.diff_pager, t),
        .behavior_upgrade_noconfirm => c.behavior.upgrade_noconfirm = try parseBool(t),
        .behavior_clean_keep => c.behavior.clean_keep = try parseInt(u32, t),
        .behavior_clean_clones_days => c.behavior.clean_clones_days = try parseInt(u32, t),
        .behavior_clean_interval_secs => c.behavior.clean_interval_secs = try parseInt(u64, t),
        .behavior_clean_noconfirm => c.behavior.clean_noconfirm = try parseBool(t),
        .behavior_flatpak_enabled => c.behavior.flatpak_enabled = try parseBool(t),
        .behavior_flatpak_remote => try setOptStr(allocator, &c.behavior.flatpak_remote, t),
        .behavior_flatpak_noconfirm => c.behavior.flatpak_noconfirm = try parseBool(t),
        .gui_theme => try setOptEnum(allocator, &c.gui.theme, &catalog.theme_values, t),
        .debug_log_level => try setEnum(allocator, &c.debug.log_level, &catalog.log_level_values, t),
        .debug_log_file => try setOptStr(allocator, &c.debug.log_file, t),
    }
}

fn pairGet(allocator: std.mem.Allocator, v: ?[2]u16) ![]u8 {
    if (v) |p| return try std.fmt.allocPrint(allocator, "{d},{d}", .{ p[0], p[1] });
    return try allocator.dupe(u8, "");
}

fn parseBool(t: []const u8) !bool {
    if (std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "1")) return true;
    if (std.mem.eql(u8, t, "false") or std.mem.eql(u8, t, "0")) return false;
    return error.InvalidBool;
}

fn parseInt(comptime T: type, t: []const u8) !T {
    return std.fmt.parseInt(T, t, 10) catch return error.InvalidInt;
}

fn parsePair(t: []const u8) ![2]u16 {
    var s = std.mem.trim(u8, t, " \t");
    if (s.len > 0 and s[0] == '[') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == ']') s = s[0 .. s.len - 1];
    var it = std.mem.splitScalar(u8, s, ',');
    const a_s = std.mem.trim(u8, it.next() orelse return error.InvalidPair, " \t");
    const b_s = std.mem.trim(u8, it.next() orelse return error.InvalidPair, " \t");
    if (it.next() != null) return error.InvalidPair;
    return .{
        std.fmt.parseInt(u16, a_s, 10) catch return error.InvalidPair,
        std.fmt.parseInt(u16, b_s, 10) catch return error.InvalidPair,
    };
}

fn setStr(allocator: std.mem.Allocator, slot: *[]u8, val: []const u8) !void {
    const dup = try allocator.dupe(u8, val);
    allocator.free(slot.*);
    slot.* = dup;
}

fn setOptStr(allocator: std.mem.Allocator, slot: *?[]u8, val: []const u8) !void {
    if (val.len == 0) {
        if (slot.*) |old| allocator.free(old);
        slot.* = null;
        return;
    }
    const dup = try allocator.dupe(u8, val);
    if (slot.*) |old| allocator.free(old);
    slot.* = dup;
}

fn setEnum(allocator: std.mem.Allocator, slot: *[]u8, vals: []const catalog.EnumVal, t: []const u8) !void {
    for (vals) |v| {
        if (std.mem.eql(u8, v.name, t)) {
            return setStr(allocator, slot, t);
        }
    }
    return error.InvalidEnum;
}

fn setOptEnum(allocator: std.mem.Allocator, slot: *?[]u8, vals: []const catalog.EnumVal, t: []const u8) !void {
    for (vals) |v| {
        if (std.mem.eql(u8, v.name, t)) {
            const dup = try allocator.dupe(u8, t);
            if (slot.*) |old| allocator.free(old);
            slot.* = dup;
            return;
        }
    }
    return error.InvalidEnum;
}

// ---- Layered resolver ------------------------------------------------------

pub const OriginEntry = struct {
    key: []u8,
    origin: Origin,

    pub fn deinit(self: *OriginEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        self.origin.deinit(allocator);
    }
};

pub const Resolved = struct {
    config: config.Config,
    origins: std.ArrayList(OriginEntry) = .empty,
    aliases: std.ArrayList([]u8) = .empty,
    warnings: std.ArrayList([]u8) = .empty,
    user_path: ?[]u8 = null,
    project_path: ?[]u8 = null,
    project_trusted: bool = false,

    pub fn deinit(self: *Resolved, allocator: std.mem.Allocator) void {
        self.config.deinit(allocator);
        for (self.origins.items) |*o| o.deinit(allocator);
        self.origins.deinit(allocator);
        for (self.aliases.items) |a| allocator.free(a);
        self.aliases.deinit(allocator);
        for (self.warnings.items) |w| allocator.free(w);
        self.warnings.deinit(allocator);
        if (self.user_path) |p| allocator.free(p);
        if (self.project_path) |p| allocator.free(p);
        self.* = undefined;
    }

    pub fn originOf(self: *const Resolved, key: []const u8) ?Origin {
        for (self.origins.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.origin;
        }
        return null;
    }
};

pub fn resolve(
    allocator: std.mem.Allocator,
    io: Io,
    cli_cfg: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) !Resolved {
    const trusted = blk: {
        const v = if (environ_map) |env| env.get("PAKMAP_TRUST_PROJECT") else if (std.c.getenv("PAKMAP_TRUST_PROJECT")) |p| std.mem.span(p) else null;
        break :blk if (v) |s| std.mem.eql(u8, s, "1") else false;
    };

    var user_owned: ?[]u8 = null;
    defer if (user_owned) |u| allocator.free(u);
    const user_path: ?[]const u8 = if (cli_cfg) |cp| cp else blk: {
        user_owned = try config.Config.defaultPath(allocator, environ_map);
        break :blk user_owned;
    };

    const proj_owned = try config.Config.projectPath(allocator, io);
    defer if (proj_owned) |p| allocator.free(p);

    return try resolveLayers(allocator, io, user_path, proj_owned, trusted);
}

pub fn resolveLayers(
    allocator: std.mem.Allocator,
    io: Io,
    user: ?[]const u8,
    project: ?[]const u8,
    trusted: bool,
) !Resolved {
    var cfg = try config.Config.initDefault(allocator);
    errdefer cfg.deinit(allocator);

    var origins_map = std.StringHashMap(Origin).init(allocator);
    defer {
        var it = origins_map.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(allocator);
        }
        origins_map.deinit();
    }

    var aliases: std.ArrayList([]u8) = .empty;
    errdefer {
        for (aliases.items) |a| allocator.free(a);
        aliases.deinit(allocator);
    }
    var warnings: std.ArrayList([]u8) = .empty;
    errdefer {
        for (warnings.items) |w| allocator.free(w);
        warnings.deinit(allocator);
    }

    const user_path_dup: ?[]u8 = if (user) |u| try allocator.dupe(u8, u) else null;
    errdefer if (user_path_dup) |u| allocator.free(u);
    var proj_path_dup: ?[]u8 = null;
    errdefer if (proj_path_dup) |p| allocator.free(p);

    if (user) |up| {
        const user_exists = if (Io.Dir.cwd().statFile(io, up, .{})) |_| true else |_| false;
        if (user_exists) {
            if (Io.Dir.cwd().readFileAlloc(io, up, allocator, .limited(4 * 1024 * 1024))) |text| {
                defer allocator.free(text);
                var layer = try config.Config.initDefault(allocator);
                defer layer.deinit(allocator);
                if (layer.applyToml(allocator, text)) |_| {
                    try layer.normalize(allocator);
                    try applyLayer(allocator, &cfg, layer, text, up, true, true, &origins_map, &aliases, &warnings);
                } else |e| {
                    try appendOwned(allocator, &warnings, try std.fmt.allocPrint(allocator, "warn: invalid config {s}: {s}", .{ up, @errorName(e) }));
                }
            } else |e| {
                try appendOwned(allocator, &warnings, try std.fmt.allocPrint(allocator, "warn: cannot read {s}: {s}", .{ up, @errorName(e) }));
            }
        }
    }

    if (project) |pp| {
        const proj_exists = if (Io.Dir.cwd().statFile(io, pp, .{ .follow_symlinks = false })) |_| true else |_| false;
        if (proj_exists) {
            if (safety_fs.ensureOwnedFile(allocator, pp)) |_| {
                if (safety_fs.readTextBounded(allocator, pp, 4 * 1024 * 1024)) |bounded_val| {
                    var bounded = bounded_val;
                    defer bounded.deinit(allocator);
                    if (bounded.truncated) {
                        try appendOwned(allocator, &warnings, try std.fmt.allocPrint(allocator, "warn: cannot read {s}: file too large", .{pp}));
                    } else {
                        proj_path_dup = try allocator.dupe(u8, pp);

                        var stripped_owned: ?[]u8 = null;
                        defer if (stripped_owned) |so| allocator.free(so);
                        const eff_text = if (trusted) bounded.text else blk: {
                            const res = try config.stripBehaviorSection(allocator, bounded.text);
                            stripped_owned = res.text;
                            if (res.removed) {
                                try appendOwned(allocator, &warnings, try std.fmt.allocPrint(
                                    allocator,
                                    "note: ignoring [behavior] from {s} (project-local config is untrusted; set PAKMAP_TRUST_PROJECT=1 to trust this directory's file)",
                                    .{pp},
                                ));
                            }
                            break :blk res.text;
                        };

                        var layer = try config.Config.initDefault(allocator);
                        defer layer.deinit(allocator);
                        if (layer.applyToml(allocator, eff_text)) |_| {
                            try layer.normalize(allocator);
                            try applyLayer(allocator, &cfg, layer, bounded.text, pp, false, trusted, &origins_map, &aliases, &warnings);
                        } else |e| {
                            try appendOwned(allocator, &warnings, try std.fmt.allocPrint(allocator, "warn: invalid config {s}: {s}", .{ pp, @errorName(e) }));
                        }
                    }
                } else |e| {
                    try appendOwned(allocator, &warnings, try std.fmt.allocPrint(allocator, "warn: cannot read {s}: {s}", .{ pp, @errorName(e) }));
                }
            } else |e| {
                try appendOwned(allocator, &warnings, try std.fmt.allocPrint(allocator, "warn: ignoring project config {s}: {s}", .{ pp, @errorName(e) }));
            }
        }
    }

    // Order origins in catalog order
    var ordered: std.ArrayList(OriginEntry) = .empty;
    errdefer {
        for (ordered.items) |*o| o.deinit(allocator);
        ordered.deinit(allocator);
    }
    for (catalog.catalog) |meta| {
        if (origins_map.fetchRemove(meta.key)) |kv| {
            var entry: OriginEntry = .{ .key = @constCast(kv.key), .origin = kv.value };
            errdefer entry.deinit(allocator);
            try ordered.append(allocator, entry);
        }
    }

    return .{
        .config = cfg,
        .origins = ordered,
        .aliases = aliases,
        .warnings = warnings,
        .user_path = user_path_dup,
        .project_path = proj_path_dup,
        .project_trusted = trusted,
    };
}

fn putOrigin(
    allocator: std.mem.Allocator,
    map: *std.StringHashMap(Origin),
    key: []const u8,
    is_user: bool,
    path: []const u8,
) !void {
    var new_origin: Origin = if (is_user)
        .{ .user_file = try allocator.dupe(u8, path) }
    else
        .{ .project_file = try allocator.dupe(u8, path) };
    errdefer new_origin.deinit(allocator);

    if (map.getPtr(key)) |existing| {
        existing.deinit(allocator);
        existing.* = new_origin;
    } else {
        const kdup = try allocator.dupe(u8, key);
        errdefer allocator.free(kdup);
        try map.put(kdup, new_origin);
    }
}

fn applyLayer(
    allocator: std.mem.Allocator,
    cfg: *config.Config,
    layer: config.Config,
    text: []const u8,
    path: []const u8,
    is_user: bool,
    allow_behavior: bool,
    origins_map: *std.StringHashMap(Origin),
    aliases: *std.ArrayList([]u8),
    warnings: *std.ArrayList([]u8),
) !void {
    var sc = try scanner.scan(allocator, text);
    defer sc.deinit(allocator);

    for (sc.keys.items) |found| {
        if (std.mem.eql(u8, found.key, bottom_up_alias)) continue;
        if (!allow_behavior and std.mem.eql(u8, catalog.sectionOf(found.key), "behavior")) continue;

        if (catalog.SettingMeta.lookup(found.key)) |meta| {
            const val = try fieldGet(allocator, meta.field, layer);
            defer allocator.free(val);
            if (fieldSet(allocator, meta.field, cfg, val)) |_| {
                try putOrigin(allocator, origins_map, found.key, is_user, path);
            } else |_| {
                try appendOwned(allocator, warnings, try std.fmt.allocPrint(
                    allocator,
                    "warn: invalid value for '{s}' in {s}:{d} — value ignored",
                    .{ found.key, path, found.line_no },
                ));
            }
        } else {
            try appendOwned(allocator, warnings, try std.fmt.allocPrint(
                allocator,
                "warn: unknown key '{s}' in {s}:{d} — not a pakmap setting",
                .{ found.key, path, found.line_no },
            ));
        }
    }

    // Deprecated alias pass: [behavior].bottom_up -> search.bottom_up
    var has_alias = false;
    var has_search_bu = false;
    for (sc.keys.items) |f| {
        if (std.mem.eql(u8, f.key, bottom_up_alias)) has_alias = true;
        if (std.mem.eql(u8, f.key, "search.bottom_up")) has_search_bu = true;
    }
    if (!has_alias) return;

    if (has_search_bu) {
        for (sc.keys.items) |f| {
            if (std.mem.eql(u8, f.key, bottom_up_alias)) {
                try appendOwned(allocator, warnings, try std.fmt.allocPrint(
                    allocator,
                    "note: ignoring deprecated [behavior] bottom_up in {s}:{d} — [search] bottom_up takes precedence",
                    .{ path, f.line_no },
                ));
            }
        }
        return;
    }
    if (!allow_behavior) return;

    var already_recorded = false;
    for (aliases.items) |a| {
        if (std.mem.eql(u8, a, bottom_up_alias)) {
            already_recorded = true;
            break;
        }
    }
    if (!already_recorded) try appendOwned(allocator, aliases, try allocator.dupe(u8, bottom_up_alias));

    cfg.search.bottom_up = layer.behavior.bottom_up;
    try putOrigin(allocator, origins_map, "search.bottom_up", is_user, path);
    for (sc.keys.items) |f| {
        if (std.mem.eql(u8, f.key, bottom_up_alias)) {
            try appendOwned(allocator, warnings, try std.fmt.allocPrint(
                allocator,
                "note: [behavior] bottom_up is a deprecated alias of [search] bottom_up ({s}:{d}) — update your config",
                .{ path, f.line_no },
            ));
        }
    }
}

test "default render parity and set/get roundtrip across all 79 catalog keys" {
    const gpa = std.testing.allocator;
    for (catalog.catalog) |meta| {
        var cfg = try config.Config.initDefault(gpa);
        defer cfg.deinit(gpa);

        // Default must parse cleanly and round-trip verbatim
        try fieldSet(gpa, meta.field, &cfg, meta.default);
        const def_got = try fieldGet(gpa, meta.field, cfg);
        defer gpa.free(def_got);
        try std.testing.expectEqualStrings(meta.default, def_got);

        // Representative non-default value round-trip
        const sample: []const u8 = switch (meta.kind) {
            .bool => "true",
            .u16 => "16",
            .u32 => "7",
            .u64 => "900",
            .usize => "12",
            .@"enum" => |vals| blk: {
                for (vals) |v| {
                    if (!std.mem.eql(u8, v.name, meta.default)) break :blk v.name;
                }
                break :blk meta.default;
            },
            .style => "red bold",
            .text => "value",
            .opt_text => "sample",
            .pair_u16 => "66,22",
        };
        try fieldSet(gpa, meta.field, &cfg, sample);
        const got = try fieldGet(gpa, meta.field, cfg);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(sample, got);
    }
}

test "resolveLayers priority, untrusted project isolation, deprecated alias, and warn-only keys" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const linux = std.os.linux;

    const pid = std.c.getpid();
    const ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(io).nanoseconds));
    const dir = try std.fmt.allocPrint(gpa, "/tmp/pakmap-resolve-test-{d}-{d}", .{ pid, ns });
    defer {
        if (Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true })) |d_val| {
            var d = d_val;
            var it = d.iterate();
            while (it.next(io) catch null) |e| {
                const sub = std.fs.path.join(gpa, &.{ dir, e.name }) catch continue;
                defer gpa.free(sub);
                const sz = gpa.dupeSentinel(u8, sub, 0) catch continue;
                defer gpa.free(sz);
                _ = linux.unlink(sz.ptr);
            }
            d.close(io);
        } else |_| {}
        if (gpa.dupeSentinel(u8, dir, 0)) |dz| {
            defer gpa.free(dz);
            _ = linux.rmdir(dz.ptr);
        } else |_| {}
        gpa.free(dir);
    }
    try safety_fs.createPrivateDir(gpa, dir);

    const user_p = try std.fs.path.join(gpa, &.{ dir, "user.toml" });
    defer gpa.free(user_p);
    const proj_p = try std.fs.path.join(gpa, &.{ dir, "project.toml" });
    defer gpa.free(proj_p);

    // 1. defaults < user < project, plus untrusted [behavior] strip & unknown key warn
    try safety_fs.atomicWrite(gpa, io, user_p, "[search]\nlimit = 20\n[behavior]\nreadonly = false\n[bogus]\nfoo = 1\n");
    try safety_fs.atomicWrite(gpa, io, proj_p, "[search]\nlimit = 10\n[behavior]\nreadonly = true\n");
    {
        var r = try resolveLayers(gpa, io, user_p, proj_p, false);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 10), r.config.search.limit);
        try std.testing.expect(!r.config.behavior.readonly);
        try std.testing.expectEqualStrings("project", r.originOf("search.limit").?.asLabel());
        try std.testing.expectEqualStrings("user", r.originOf("behavior.readonly").?.asLabel());
        try std.testing.expect(r.warnings.items.len >= 2);
    }

    // 2. Deprecated [behavior].bottom_up alias resolves and same-file [search].bottom_up wins
    try safety_fs.atomicWrite(gpa, io, user_p, "[behavior]\nbottom_up = true\n");
    {
        var r = try resolveLayers(gpa, io, user_p, null, false);
        defer r.deinit(gpa);
        try std.testing.expect(r.config.search.bottom_up);
        try std.testing.expectEqual(@as(usize, 1), r.aliases.items.len);
        try std.testing.expectEqualStrings("user", r.originOf("search.bottom_up").?.asLabel());
    }
    try safety_fs.atomicWrite(gpa, io, user_p, "[search]\nbottom_up = false\n[behavior]\nbottom_up = true\n");
    {
        var r = try resolveLayers(gpa, io, user_p, null, false);
        defer r.deinit(gpa);
        try std.testing.expect(!r.config.search.bottom_up);
        try std.testing.expectEqual(@as(usize, 0), r.aliases.items.len);
        try std.testing.expect(r.warnings.items.len >= 1);
    }
}

test {
    _ = catalog;
    _ = origin;
    _ = scanner;
    _ = validate;
    _ = write;
    _ = command;
}
