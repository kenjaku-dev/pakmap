//! The settings catalog: single comptime truth for all 79 canonical Config keys + 5 env knobs.
//! Comptime assertions guarantee 1:1 exhaustive parity between `FieldId` and `catalog`.
//! Mirrors `src/settings/catalog.rs` byte-for-byte.
const std = @import("std");

pub const FieldId = enum {
    search_limit,
    search_source,
    search_by,
    search_regex,
    search_installed_only,
    search_timeout_secs,
    search_bottom_up,
    tui_enabled,
    tui_floor_width,
    tui_floor_height,
    tui_layout_search,
    tui_layout_results_min,
    tui_border,
    tui_highlight_symbol,
    tui_show_tabs,
    tui_preview_pane,
    tui_mouse,
    tui_column_header,
    tui_row_density,
    tui_icons,
    tui_popup_info,
    tui_popup_confirm,
    tui_popup_message,
    tui_popup_help,
    tui_tick_chars,
    tui_spinner_template,
    tui_debounce_ms,
    tui_poll_ms,
    theme_no_color,
    theme_preset,
    theme_border_focused,
    theme_border_unfocused,
    theme_border_error,
    theme_text,
    theme_text_dim,
    theme_repo_core,
    theme_repo_extra,
    theme_repo_multilib,
    theme_repo_aur,
    theme_repo_other,
    theme_repo_local,
    theme_installed,
    theme_out_of_date,
    theme_votes,
    theme_version,
    theme_highlight_bg,
    theme_highlight_fg,
    theme_status_loading,
    theme_status_idle,
    theme_status_success,
    theme_status_warn,
    theme_status_error,
    theme_help,
    theme_popup_title,
    theme_popup_bg,
    theme_tab_selected,
    theme_tab_normal,
    behavior_verbose,
    behavior_aur_rpc,
    behavior_cache_dir,
    behavior_makepkg_noconfirm,
    behavior_remove_flags,
    behavior_remove_noconfirm,
    behavior_refresh_noconfirm,
    behavior_readonly,
    behavior_news_enabled,
    behavior_news_cache_secs,
    behavior_diff_pager,
    behavior_upgrade_noconfirm,
    behavior_clean_keep,
    behavior_clean_clones_days,
    behavior_clean_interval_secs,
    behavior_clean_noconfirm,
    behavior_flatpak_enabled,
    behavior_flatpak_remote,
    behavior_flatpak_noconfirm,
    gui_theme,
    debug_log_level,
    debug_log_file,
};

pub const EnumVal = struct {
    name: []const u8,
    desc: []const u8,
};

pub const Kind = union(enum) {
    bool,
    u16,
    u32,
    u64,
    usize,
    @"enum": []const EnumVal,
    style,
    text,
    opt_text,
    pair_u16,
};

pub const Group = enum {
    search,
    behavior_safety,
    network_cache,
    updates_news,
    flatpak,
    appearance,
    advanced,
    gui,
    debug,
    env_only,

    pub fn asLabel(self: Group) []const u8 {
        return switch (self) {
            .search => "Search",
            .behavior_safety => "Behavior & safety",
            .network_cache => "Network & cache",
            .updates_news => "Updates & news",
            .flatpak => "Flatpak",
            .appearance => "Appearance",
            .advanced => "Advanced",
            .gui => "GUI",
            .debug => "Debug",
            .env_only => "Environment",
        };
    }
};

pub const Danger = enum {
    none,
    caution,
    danger,

    pub fn asStr(self: Danger) []const u8 {
        return switch (self) {
            .none => "",
            .caution => "caution",
            .danger => "danger",
        };
    }
};

pub const Surfaces = struct {
    cli: bool,
    tui: bool,
    gui: bool,
};

pub const Apply = enum {
    immediate,
    next_launch,
    live_preview,

    pub fn asStr(self: Apply) []const u8 {
        return switch (self) {
            .immediate => "immediate",
            .next_launch => "next-launch",
            .live_preview => "live-preview",
        };
    }
};

pub const SettingMeta = struct {
    key: []const u8,
    field: FieldId,
    kind: Kind,
    default: []const u8,
    group: Group,
    danger: Danger,
    surfaces: Surfaces,
    apply: Apply,
    desc: []const u8,

    pub fn lookup(key: []const u8) ?*const SettingMeta {
        for (&catalog) |*m| {
            if (std.mem.eql(u8, m.key, key)) return m;
        }
        return null;
    }

    pub fn keyOnFile(self: SettingMeta) []const u8 {
        if (std.mem.indexOfScalar(u8, self.key, '.')) |dot| {
            return self.key[dot + 1 ..];
        }
        return self.key;
    }
};

pub const search_source_values = [_]EnumVal{
    .{ .name = "all", .desc = "official repos + AUR + flatpak" },
    .{ .name = "aur", .desc = "AUR only" },
    .{ .name = "repo", .desc = "official repos only" },
    .{ .name = "flatpak", .desc = "flatpak only" },
};

pub const aur_by_values = [_]EnumVal{
    .{ .name = "name-desc", .desc = "name and description" },
    .{ .name = "name", .desc = "package name" },
    .{ .name = "maintainer", .desc = "AUR maintainer" },
    .{ .name = "depends", .desc = "runtime depends" },
    .{ .name = "makedepends", .desc = "make-time depends" },
    .{ .name = "optdepends", .desc = "optional depends" },
    .{ .name = "checkdepends", .desc = "check-time depends" },
};

pub const border_values = [_]EnumVal{
    .{ .name = "rounded", .desc = "rounded corners" },
    .{ .name = "plain", .desc = "plain lines" },
    .{ .name = "double", .desc = "double lines" },
    .{ .name = "thick", .desc = "thick lines" },
};

pub const icons_values = [_]EnumVal{
    .{ .name = "auto", .desc = "Unicode unless the session looks ASCII-only (NO_COLOR/TERM=linux/LC_ALL=C)" },
    .{ .name = "unicode", .desc = "force the emoji/braille glyph set" },
    .{ .name = "ascii", .desc = "force the plain-ASCII glyph set (no emoji/braille)" },
};

pub const theme_preset_values = [_]EnumVal{
    .{ .name = "default", .desc = "balanced terminal palette (WCAG AA on dark backgrounds)" },
    .{ .name = "high-contrast", .desc = "boosts muted/status/border roles to white and bold for bright rooms" },
};

pub const row_density_values = [_]EnumVal{
    .{ .name = "auto", .desc = "compact below 70x20, wide at >=120 cols (comfortable otherwise)" },
    .{ .name = "comfortable", .desc = "two lines per row: name + version, description under" },
    .{ .name = "compact", .desc = "one line per row — roughly twice as many packages per screen" },
};

pub const theme_values = [_]EnumVal{
    .{ .name = "device", .desc = "the device/webview decides (current behavior)" },
    .{ .name = "system", .desc = "follow the system light/dark setting" },
    .{ .name = "light", .desc = "force light palette" },
    .{ .name = "dark", .desc = "force dark palette" },
};

pub const log_level_values = [_]EnumVal{
    .{ .name = "off", .desc = "no tracing events at all" },
    .{ .name = "error", .desc = "errors only" },
    .{ .name = "warn", .desc = "warnings and errors (today's default)" },
    .{ .name = "info", .desc = "+ timing/perf summaries" },
    .{ .name = "debug", .desc = "+ backend internals" },
    .{ .name = "trace", .desc = "everything (noisy, paths may appear)" },
};

const cli_all: Surfaces = .{ .cli = true, .tui = true, .gui = true };
const tui_gui: Surfaces = .{ .cli = false, .tui = true, .gui = true };

pub const catalog = [_]SettingMeta{
    // ---- [search] ----------------------------------------------------------
    .{ .key = "search.limit", .field = .search_limit, .kind = .usize, .default = "50", .group = .search, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "max results per source; 0 = no limit" },
    .{ .key = "search.source", .field = .search_source, .kind = .{ .@"enum" = &search_source_values }, .default = "all", .group = .search, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "where to search: aur|repo|flatpak|all" },
    .{ .key = "search.by", .field = .search_by, .kind = .{ .@"enum" = &aur_by_values }, .default = "name-desc", .group = .search, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "AUR search field" },
    .{ .key = "search.regex", .field = .search_regex, .kind = .bool, .default = "false", .group = .search, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "treat queries as regex" },
    .{ .key = "search.installed_only", .field = .search_installed_only, .kind = .bool, .default = "false", .group = .search, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "show only installed packages (repo side)" },
    .{ .key = "search.timeout_secs", .field = .search_timeout_secs, .kind = .u64, .default = "15", .group = .search, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "AUR/http timeout seconds (clamped 3..=30)" },
    .{ .key = "search.bottom_up", .field = .search_bottom_up, .kind = .bool, .default = "false", .group = .search, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "print results bottom-up (AUR first); [behavior] bottom_up is a deprecated alias" },

    // ---- [tui] -------------------------------------------------------------
    .{ .key = "tui.enabled", .field = .tui_enabled, .kind = .bool, .default = "true", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "launch the TUI when stdin/stdout are terminals" },
    .{ .key = "tui.floor_width", .field = .tui_floor_width, .kind = .u16, .default = "60", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "minimum terminal width for the TUI (columns)" },
    .{ .key = "tui.floor_height", .field = .tui_floor_height, .kind = .u16, .default = "14", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "minimum terminal height for the TUI (rows)" },
    .{ .key = "tui.layout_search", .field = .tui_layout_search, .kind = .u16, .default = "3", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "search bar height (rows)" },
    .{ .key = "tui.layout_results_min", .field = .tui_layout_results_min, .kind = .u16, .default = "8", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "minimum results height (rows)" },
    .{ .key = "tui.border", .field = .tui_border, .kind = .{ .@"enum" = &border_values }, .default = "rounded", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "panel border style" },
    .{ .key = "tui.highlight_symbol", .field = .tui_highlight_symbol, .kind = .opt_text, .default = "", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "selected-row marker (empty = \"▸ \" default, plain none)" },
    .{ .key = "tui.show_tabs", .field = .tui_show_tabs, .kind = .bool, .default = "true", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "show the Search/Installed tab bar" },
    .{ .key = "tui.preview_pane", .field = .tui_preview_pane, .kind = .bool, .default = "true", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "show a preview pane next to the list (only at >=120 cols; narrower terminals keep the `i` info modal)" },
    .{ .key = "tui.mouse", .field = .tui_mouse, .kind = .bool, .default = "false", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "capture the mouse (wheel scroll, click select, double-click info; Shift selects text in most terminals)" },
    .{ .key = "tui.column_header", .field = .tui_column_header, .kind = .bool, .default = "false", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "show a repo/name/version/signals header in wide rows (never in compact)" },
    .{ .key = "tui.row_density", .field = .tui_row_density, .kind = .{ .@"enum" = &row_density_values }, .default = "auto", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "results row density (auto | comfortable | compact)" },
    .{ .key = "tui.icons", .field = .tui_icons, .kind = .{ .@"enum" = &icons_values }, .default = "auto", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "tab/spinner glyph set (auto|unicode|ascii)" },
    .{ .key = "tui.popup_info", .field = .tui_popup_info, .kind = .pair_u16, .default = "70,60", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "info popup width percent (height follows wrapped content, capped at area-4; second value ignored)" },
    .{ .key = "tui.popup_confirm", .field = .tui_popup_confirm, .kind = .pair_u16, .default = "60,30", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "confirm popup width percent (height follows wrapped content, capped at area-4; second value ignored)" },
    .{ .key = "tui.popup_message", .field = .tui_popup_message, .kind = .pair_u16, .default = "60,20", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "message popup width percent (height follows wrapped content, capped at area-4; second value ignored)" },
    .{ .key = "tui.popup_help", .field = .tui_popup_help, .kind = .pair_u16, .default = "70,60", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "help popup width percent (height follows wrapped content, capped at area-4; second value ignored)" },
    .{ .key = "tui.tick_chars", .field = .tui_tick_chars, .kind = .opt_text, .default = "", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "spinner characters for the CLI progress bar AND the TUI status spinner (empty = braille default)" },
    .{ .key = "tui.spinner_template", .field = .tui_spinner_template, .kind = .opt_text, .default = "", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "CLI progress-bar template only (empty = \"{spinner:.cyan} {msg}\"); the TUI spinner uses tui.tick_chars" },
    .{ .key = "tui.debounce_ms", .field = .tui_debounce_ms, .kind = .u64, .default = "400", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "search-as-you-type debounce ms (clamped 50..=5000)" },
    .{ .key = "tui.poll_ms", .field = .tui_poll_ms, .kind = .u64, .default = "200", .group = .advanced, .danger = .none, .surfaces = tui_gui, .apply = .next_launch, .desc = "event poll interval ms (clamped 50..=1000)" },

    // ---- [theme] -----------------------------------------------------------
    .{ .key = "theme.no_color", .field = .theme_no_color, .kind = .bool, .default = "false", .group = .appearance, .danger = .none, .surfaces = cli_all, .apply = .live_preview, .desc = "disable colored output (mirrors --no-color)" },
    .{ .key = "theme.preset", .field = .theme_preset, .kind = .{ .@"enum" = &theme_preset_values }, .default = "default", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "palette preset (default|high-contrast); explicit role keys override it" },
    .{ .key = "theme.border_focused", .field = .theme_border_focused, .kind = .style, .default = "cyan", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "focused panel border style" },
    .{ .key = "theme.border_unfocused", .field = .theme_border_unfocused, .kind = .style, .default = "gray", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "unfocused panel border style" },
    .{ .key = "theme.border_error", .field = .theme_border_error, .kind = .style, .default = "red bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "error panel border style" },
    .{ .key = "theme.text", .field = .theme_text, .kind = .style, .default = "white", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "regular text style" },
    .{ .key = "theme.text_dim", .field = .theme_text_dim, .kind = .style, .default = "gray", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "dimmed/hint text style" },
    .{ .key = "theme.repo_core", .field = .theme_repo_core, .kind = .style, .default = "red bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "core repo tag style" },
    .{ .key = "theme.repo_extra", .field = .theme_repo_extra, .kind = .style, .default = "green bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "extra repo tag style" },
    .{ .key = "theme.repo_multilib", .field = .theme_repo_multilib, .kind = .style, .default = "blue bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "multilib repo tag style" },
    .{ .key = "theme.repo_aur", .field = .theme_repo_aur, .kind = .style, .default = "magenta bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "AUR tag style" },
    .{ .key = "theme.repo_other", .field = .theme_repo_other, .kind = .style, .default = "cyan bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "other repo tag style" },
    .{ .key = "theme.repo_local", .field = .theme_repo_local, .kind = .style, .default = "green bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "local/pushed repo tag style" },
    .{ .key = "theme.installed", .field = .theme_installed, .kind = .style, .default = "green bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "installed-package marker style" },
    .{ .key = "theme.out_of_date", .field = .theme_out_of_date, .kind = .style, .default = "red bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "out-of-date marker style" },
    .{ .key = "theme.votes", .field = .theme_votes, .kind = .style, .default = "yellow", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "AUR vote count style" },
    .{ .key = "theme.version", .field = .theme_version, .kind = .style, .default = "white", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "version column style" },
    .{ .key = "theme.highlight_bg", .field = .theme_highlight_bg, .kind = .style, .default = "dark_gray", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "selection background" },
    .{ .key = "theme.highlight_fg", .field = .theme_highlight_fg, .kind = .style, .default = "white bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "selection foreground" },
    .{ .key = "theme.status_loading", .field = .theme_status_loading, .kind = .style, .default = "cyan", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "loading status-line style" },
    .{ .key = "theme.status_idle", .field = .theme_status_idle, .kind = .style, .default = "gray", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "idle status-line style" },
    .{ .key = "theme.status_success", .field = .theme_status_success, .kind = .style, .default = "green", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "success status-line style (auto-expires after 5s)" },
    .{ .key = "theme.status_warn", .field = .theme_status_warn, .kind = .style, .default = "yellow", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "warning status-line style" },
    .{ .key = "theme.status_error", .field = .theme_status_error, .kind = .style, .default = "red", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "error status-line style (persists until the next action or Esc)" },
    .{ .key = "theme.help", .field = .theme_help, .kind = .style, .default = "gray", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "help/hint line style" },
    .{ .key = "theme.popup_title", .field = .theme_popup_title, .kind = .style, .default = "yellow", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "popup title style" },
    .{ .key = "theme.popup_bg", .field = .theme_popup_bg, .kind = .style, .default = "black", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "popup background" },
    .{ .key = "theme.tab_selected", .field = .theme_tab_selected, .kind = .style, .default = "black on cyan bold", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "selected tab style" },
    .{ .key = "theme.tab_normal", .field = .theme_tab_normal, .kind = .style, .default = "gray", .group = .appearance, .danger = .none, .surfaces = tui_gui, .apply = .live_preview, .desc = "inactive tab style" },

    // ---- [behavior] --------------------------------------------------------
    .{ .key = "behavior.verbose", .field = .behavior_verbose, .kind = .usize, .default = "0", .group = .advanced, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "verbosity level 0..=2 (mirrors -v counts)" },
    .{ .key = "behavior.aur_rpc", .field = .behavior_aur_rpc, .kind = .opt_text, .default = "", .group = .network_cache, .danger = .danger, .surfaces = cli_all, .apply = .immediate, .desc = "AUR RPC base URL override (http/https; blank = default) — trust only your own file" },
    .{ .key = "behavior.cache_dir", .field = .behavior_cache_dir, .kind = .opt_text, .default = "", .group = .network_cache, .danger = .danger, .surfaces = cli_all, .apply = .next_launch, .desc = "AUR clone/cache dir override (blank = XDG cache) — must be your own dir" },
    .{ .key = "behavior.makepkg_noconfirm", .field = .behavior_makepkg_noconfirm, .kind = .bool, .default = "false", .group = .behavior_safety, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "pass --noconfirm to makepkg builds" },
    .{ .key = "behavior.remove_flags", .field = .behavior_remove_flags, .kind = .text, .default = "Rs", .group = .behavior_safety, .danger = .danger, .surfaces = cli_all, .apply = .immediate, .desc = "pacman remove flags (allowlist R|Rs|Rns|Ru|Rsu|Rn|Rc|Rdd)" },
    .{ .key = "behavior.remove_noconfirm", .field = .behavior_remove_noconfirm, .kind = .bool, .default = "false", .group = .behavior_safety, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "add --noconfirm to package removal" },
    .{ .key = "behavior.refresh_noconfirm", .field = .behavior_refresh_noconfirm, .kind = .bool, .default = "false", .group = .behavior_safety, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "add --noconfirm to database refresh (pacman -Sy)" },
    .{ .key = "behavior.readonly", .field = .behavior_readonly, .kind = .bool, .default = "false", .group = .behavior_safety, .danger = .danger, .surfaces = cli_all, .apply = .immediate, .desc = "refuse install/remove/refresh/upgrade (safe browse mode)" },
    .{ .key = "behavior.news_enabled", .field = .behavior_news_enabled, .kind = .bool, .default = "true", .group = .updates_news, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "Arch-news intervention guard before upgrade" },
    .{ .key = "behavior.news_cache_secs", .field = .behavior_news_cache_secs, .kind = .u64, .default = "86400", .group = .updates_news, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "news cache TTL seconds" },
    .{ .key = "behavior.diff_pager", .field = .behavior_diff_pager, .kind = .opt_text, .default = "", .group = .advanced, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "PKGBUILD diff pager: auto|bat|less|cat (blank = auto)" },
    .{ .key = "behavior.upgrade_noconfirm", .field = .behavior_upgrade_noconfirm, .kind = .bool, .default = "false", .group = .behavior_safety, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "add --noconfirm to system upgrade" },
    .{ .key = "behavior.clean_keep", .field = .behavior_clean_keep, .kind = .u32, .default = "2", .group = .network_cache, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "versions kept per package on cache clean (paccache -k, min 1)" },
    .{ .key = "behavior.clean_clones_days", .field = .behavior_clean_clones_days, .kind = .usize, .default = "0", .group = .network_cache, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "prune AUR clone dirs older than N days on clean (0 = off)" },
    .{ .key = "behavior.clean_interval_secs", .field = .behavior_clean_interval_secs, .kind = .u64, .default = "0", .group = .network_cache, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "prune stale AUR clone dirs at TUI launch after N seconds (0 = off; needs clean_clones_days > 0)" },
    .{ .key = "behavior.clean_noconfirm", .field = .behavior_clean_noconfirm, .kind = .bool, .default = "false", .group = .behavior_safety, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "non-interactive clean (sudo -n, fails fast)" },
    .{ .key = "behavior.flatpak_enabled", .field = .behavior_flatpak_enabled, .kind = .bool, .default = "true", .group = .flatpak, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "enable the flatpak backend (fail-open when binary absent)" },
    .{ .key = "behavior.flatpak_remote", .field = .behavior_flatpak_remote, .kind = .opt_text, .default = "", .group = .flatpak, .danger = .none, .surfaces = cli_all, .apply = .immediate, .desc = "remote for flatpak install/search (blank = flathub)" },
    .{ .key = "behavior.flatpak_noconfirm", .field = .behavior_flatpak_noconfirm, .kind = .bool, .default = "false", .group = .flatpak, .danger = .caution, .surfaces = cli_all, .apply = .immediate, .desc = "pass -y to flatpak install/remove/clean" },

    // ---- [gui] -------------------------------------------------------------
    .{ .key = "gui.theme", .field = .gui_theme, .kind = .{ .@"enum" = &theme_values }, .default = "device", .group = .gui, .danger = .none, .surfaces = .{ .cli = true, .tui = false, .gui = true }, .apply = .next_launch, .desc = "GUI theme: device|system|light|dark (device = current behavior)" },

    // ---- [debug] -----------------------------------------------------------
    .{ .key = "debug.log_level", .field = .debug_log_level, .kind = .{ .@"enum" = &log_level_values }, .default = "warn", .group = .debug, .danger = .none, .surfaces = cli_all, .apply = .next_launch, .desc = "log level when RUST_LOG and --verbose are unset (the CLI default before this key was warn)" },
    .{ .key = "debug.log_file", .field = .debug_log_file, .kind = .opt_text, .default = "", .group = .debug, .danger = .none, .surfaces = cli_all, .apply = .next_launch, .desc = "append logs to this file instead of stderr/stdout — the only way the TUI can log (a file never touches the alt screen)" },
};

pub const EnvRow = struct {
    name: []const u8,
    desc: []const u8,
};

pub const env_rows = [_]EnvRow{
    .{ .name = "PAKMAP_NOCONFIRM", .desc = "set to 1 to skip all confirmations (makepkg/remove/refresh/upgrade/clean/flatpak)" },
    .{ .name = "PAKMAP_TRUST_PROJECT", .desc = "set to 1 to trust ./pakmap.toml wholesale, including [behavior] writes" },
    .{ .name = "PAKMAP_SKIP_LIVE", .desc = "set to 1 to skip live pacman/AUR integration in tests" },
    .{ .name = "PAKMAP_GUI_SMOKE_MS", .desc = "GUI smoke-boot time budget in ms (CI canary)" },
    .{ .name = "PAKMAP_GUI_FPBUDGET_MS", .desc = "GUI first-IPC latency budget in ms (0/unset = no budget)" },
};

// Comptime exhaustiveness & uniqueness invariant: every FieldId appears in `catalog`
// exactly once, and no duplicate keys exist.
comptime {
    @setEvalBranchQuota(20000);
    const field_count = @typeInfo(FieldId).@"enum".field_names.len;
    if (catalog.len != field_count) {
        @compileError("catalog length must equal FieldId variant count");
    }
    var seen_fields: [field_count]bool = @splat(false);
    for (catalog, 0..) |m, i| {
        const idx = @backingInt(m.field);
        if (seen_fields[idx]) @compileError("duplicate FieldId in catalog");
        seen_fields[idx] = true;
        for (catalog[i + 1 ..]) |other| {
            if (std.mem.eql(u8, m.key, other.key)) @compileError("duplicate key in catalog");
        }
    }
}

pub fn sectionOf(key: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, key, '.')) |dot| return key[0..dot];
    return key;
}

fn appendTomlLiteral(allocator: std.mem.Allocator, out: *std.ArrayList(u8), kind: Kind, value: []const u8) !void {
    switch (kind) {
        .bool => try out.appendSlice(allocator, if (std.mem.eql(u8, value, "true")) "true" else "false"),
        .u16, .u32, .u64, .usize => try out.appendSlice(allocator, value),
        .@"enum", .style, .text, .opt_text => {
            try out.append(allocator, '"');
            for (value) |ch| {
                switch (ch) {
                    '"' => try out.appendSlice(allocator, "\\\""),
                    '\\' => try out.appendSlice(allocator, "\\\\"),
                    else => try out.append(allocator, ch),
                }
            }
            try out.append(allocator, '"');
        },
        .pair_u16 => {
            try out.append(allocator, '[');
            var it = std.mem.splitScalar(u8, value, ',');
            var first = true;
            while (it.next()) |p| {
                if (!first) try out.appendSlice(allocator, ", ");
                try out.appendSlice(allocator, std.mem.trim(u8, p, " \t"));
                first = false;
            }
            try out.append(allocator, ']');
        },
    }
}

fn sectionNotes(section: []const u8) []const []const u8 {
    if (std.mem.eql(u8, section, "tui")) {
        return &.{"# numbers are columns/rows; floor_* is the TUI minimum size"};
    }
    if (std.mem.eql(u8, section, "theme")) {
        return &.{"# styles: \"fg [on bg] [modifiers]\", e.g. \"black on cyan bold\""};
    }
    if (std.mem.eql(u8, section, "behavior")) {
        return &.{
            "# PAKMAP_NOCONFIRM=1 in the environment also enables the noconfirm",
            "# flags below (and skips --remove/--refresh) — handy for scripts.",
            "# NOTE: [search] bottom_up is the canonical spelling; an old",
            "# [behavior] bottom_up is still accepted as a deprecated alias.",
        };
    }
    if (std.mem.eql(u8, section, "gui")) {
        return &.{"# applies on next launch; \"device\" keeps today's behavior"};
    }
    return &.{};
}

/// Generate the full documented example TOML from the catalog (byte-identical to Rust).
pub fn renderExampleToml(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator,
        \\# pakmap config — edit and save, changes apply on next launch
        \\# See: https://github.com/kenjaku-dev/pakmap  — all fields optional
        \\
    );

    var current_section: []const u8 = "";
    var head_buf: std.ArrayList(u8) = .empty;
    defer head_buf.deinit(allocator);

    for (catalog) |meta| {
        const sec = sectionOf(meta.key);
        if (!std.mem.eql(u8, sec, current_section)) {
            if (current_section.len > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, "\n[");
            try out.appendSlice(allocator, sec);
            try out.appendSlice(allocator, "]\n");
            for (sectionNotes(sec)) |note| {
                try out.appendSlice(allocator, note);
                try out.append(allocator, '\n');
            }
            current_section = sec;
        }
        head_buf.clearRetainingCapacity();
        try head_buf.appendSlice(allocator, meta.keyOnFile());
        try head_buf.appendSlice(allocator, " = ");
        try appendTomlLiteral(allocator, &head_buf, meta.kind, meta.default);

        try out.appendSlice(allocator, head_buf.items);
        if (head_buf.items.len < 26) {
            try out.appendNTimes(allocator, ' ', 26 - head_buf.items.len);
        }
        try out.appendSlice(allocator, "# ");
        try out.appendSlice(allocator, meta.desc);
        try out.append(allocator, '\n');
    }

    try out.appendSlice(allocator,
        \\
        \\# Environment variables (read-only session knobs, not file keys):
        \\#   PAKMAP_NOCONFIRM, PAKMAP_TRUST_PROJECT, PAKMAP_SKIP_LIVE,
        \\#   PAKMAP_GUI_SMOKE_MS, PAKMAP_GUI_FPBUDGET_MS — see `pakmap config list`.
        \\
    );
    return try out.toOwnedSlice(allocator);
}

test "catalog has 79 unique keys and generated example parses as valid Config" {
    const gpa = std.testing.allocator;
    const config = @import("../config.zig");
    try std.testing.expectEqual(@as(usize, 79), catalog.len);
    try std.testing.expectEqual(@as(usize, 5), env_rows.len);

    const example = try renderExampleToml(gpa);
    defer gpa.free(example);

    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);
    try cfg.applyToml(gpa, example);
}
