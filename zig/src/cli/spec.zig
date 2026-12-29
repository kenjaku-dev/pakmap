//! Single source of truth for pakmap CLI options, enums, and subcommands.
//! Drives `--help`, shell completions (`bash|zsh|fish|powershell|elvish`), and `pakmap(1)` man page.
//! Mirrors `src/cli.rs`.
const std = @import("std");
const model = @import("../model.zig");

pub const Shell = enum {
    bash,
    zsh,
    fish,
    powershell,
    elvish,

    pub fn parse(s: []const u8) ?Shell {
        if (std.ascii.eqlIgnoreCase(s, "bash")) return .bash;
        if (std.ascii.eqlIgnoreCase(s, "zsh")) return .zsh;
        if (std.ascii.eqlIgnoreCase(s, "fish")) return .fish;
        if (std.ascii.eqlIgnoreCase(s, "powershell")) return .powershell;
        if (std.ascii.eqlIgnoreCase(s, "elvish")) return .elvish;
        return null;
    }

    pub fn asStr(self: Shell) []const u8 {
        return switch (self) {
            .bash => "bash",
            .zsh => "zsh",
            .fish => "fish",
            .powershell => "powershell",
            .elvish => "elvish",
        };
    }
};

pub const ConfigTarget = enum {
    user,
    project,

    pub fn parse(s: []const u8) ?ConfigTarget {
        if (std.ascii.eqlIgnoreCase(s, "user")) return .user;
        if (std.ascii.eqlIgnoreCase(s, "project")) return .project;
        return null;
    }
};

pub const ConfigCmd = union(enum) {
    list: struct {
        json: bool = false,
        origin: bool = false,
        section: ?[]const u8 = null,
    },
    get: struct {
        key: []const u8,
    },
    set: struct {
        key: []const u8,
        value: []const u8,
        target: ConfigTarget = .user,
        yes: bool = false,
    },
    unset: struct {
        key: []const u8,
        target: ConfigTarget = .user,
    },
    validate: struct {
        json: bool = false,
        strict: bool = false,
    },
    path,
    docs,
};

pub const AppImageCmd = union(enum) {
    install: struct {
        url: []const u8,
        sha256: ?[]const u8 = null,
        allow_unverified: bool = false,
        name: ?[]const u8 = null,
    },
    integrate: struct {
        path: []const u8,
        name: ?[]const u8 = null,
    },
    list: struct {
        json: bool = false,
    },
    remove: struct {
        id: []const u8,
        yes: bool = false,
    },
};

pub const Command = union(enum) {
    config: ConfigCmd,
    appimage: AppImageCmd,
};

pub const Cli = struct {
    query: ?[]const u8 = null,
    tui: bool = false,
    no_tui: bool = false,
    source: model.Source = .all,
    source_set: bool = false,
    by: model.AurBy = .name_desc,
    by_set: bool = false,
    limit: usize = 50,
    limit_set: bool = false,
    sort: model.SortOrder = .relevance,
    json: bool = false,
    regex: bool = false,
    installed_only: bool = false,
    bottom_up: bool = false,
    verbose: u8 = 0,
    no_color: bool = false,
    config_path: ?[]const u8 = null,
    remove: ?[]const u8 = null,
    info: ?[]const u8 = null,
    refresh: bool = false,
    updates: bool = false,
    orphans: bool = false,
    stats: bool = false,
    upgrade: bool = false,
    clean: bool = false,
    keep: u32 = 2,
    keep_set: bool = false,
    dry_run: bool = false,
    readonly: bool = false,
    init_config: bool = false,
    show_config: bool = false,
    news: bool = false,
    rpc: bool = false,
    generate_completions: ?Shell = null,
    generate_man: bool = false,
    show_help: bool = false,
    show_version: bool = false,
    command: ?Command = null,
};

pub const OptionSpec = struct {
    short: ?u8 = null,
    long: []const u8,
    value_name: ?[]const u8 = null,
    choices: []const []const u8 = &.{},
    help: []const u8,
};

pub const SubcommandSpec = struct {
    name: []const u8,
    about: []const u8,
    subactions: []const []const u8,
};

pub const source_choices = [_][]const u8{ "all", "repo", "aur", "flatpak" };
pub const aur_by_choices = [_][]const u8{ "name", "name-desc", "maintainer", "depends", "makedepends", "optdepends", "checkdepends" };
pub const sort_choices = [_][]const u8{ "relevance", "name", "votes", "popularity", "version" };
pub const shell_choices = [_][]const u8{ "bash", "zsh", "fish", "powershell", "elvish" };

pub const options = [_]OptionSpec{
    .{ .long = "tui", .help = "Launch interactive TUI (search bar + results + install/info)" },
    .{ .long = "no-tui", .help = "Disable TUI even when no query; respects NO_COLOR and non-TTY" },
    .{ .short = 's', .long = "source", .value_name = "SOURCE", .choices = &source_choices, .help = "Source to search (all, repo, aur, flatpak) [default: all]" },
    .{ .long = "by", .value_name = "BY", .choices = &aur_by_choices, .help = "AUR search by field [default: name-desc]" },
    .{ .short = 'l', .long = "limit", .value_name = "LIMIT", .help = "Limit results per source (0 = no limit) [default: 50]" },
    .{ .long = "sort", .value_name = "SORT", .choices = &sort_choices, .help = "Sort search results (relevance, name, votes, popularity, version)" },
    .{ .long = "json", .help = "Show results as JSON" },
    .{ .short = 'x', .long = "regex", .help = "Use regex matching (libpcre2-8 for repo and AUR)" },
    .{ .long = "installed-only", .help = "Show only installed packages (repo only)" },
    .{ .long = "bottom-up", .help = "Print search results bottom-up (AUR/flatpak first)" },
    .{ .short = 'v', .long = "verbose", .help = "Verbose logs (repeatable: -v, -vv)" },
    .{ .long = "no-color", .help = "Disable colored output" },
    .{ .long = "config", .value_name = "PATH", .help = "Path to config file (default: ~/.config/pakmap/config.toml)" },
    .{ .long = "remove", .value_name = "PKG", .help = "Remove an installed package and exit" },
    .{ .long = "info", .value_name = "PKG", .help = "Show details for one package name and exit" },
    .{ .long = "refresh", .help = "Refresh pacman sync databases (sudo pacman -Sy) and exit" },
    .{ .long = "updates", .help = "List available updates (repo + AUR + flatpak) and exit" },
    .{ .long = "orphans", .help = "List orphan packages and exit" },
    .{ .long = "stats", .help = "Show system package and cache statistics and exit" },
    .{ .long = "upgrade", .help = "Upgrade system (sudo pacman -Syu) with Arch news guard" },
    .{ .long = "clean", .help = "Clean package cache (sudo paccache -r) and stale clones" },
    .{ .long = "keep", .value_name = "N", .help = "Keep N versions when cleaning (min 1) [default: 2]" },
    .{ .long = "dry-run", .help = "Preview only (with --clean): remove nothing" },
    .{ .long = "readonly", .help = "Refuse all mutating operations (safe browse mode)" },
    .{ .long = "rpc", .help = "Run headless NDJSON RPC server on stdin/stdout" },
    .{ .long = "init-config", .help = "Generate example config at default location and exit" },
    .{ .long = "show-config", .help = "Print config path and exit" },
    .{ .long = "generate-completions", .value_name = "SHELL", .choices = &shell_choices, .help = "Generate shell completion script to stdout and exit" },
    .{ .long = "generate-man", .help = "Generate the roff man page to stdout and exit" },
    .{ .short = 'h', .long = "help", .help = "Print help" },
    .{ .short = 'V', .long = "version", .help = "Print version" },
};

pub const subcommands = [_]SubcommandSpec{
    .{
        .name = "config",
        .about = "Settings operations (list/get/set/unset/validate/path/docs)",
        .subactions = &.{ "list", "get", "set", "unset", "validate", "path", "docs" },
    },
    .{
        .name = "appimage",
        .about = "AppImage desktop integration (install/integrate/list/remove)",
        .subactions = &.{ "install", "integrate", "list", "remove" },
    },
};
