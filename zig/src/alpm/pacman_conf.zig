//! Minimal, faithful `/etc/pacman.conf` parser (replaces Rust `pacmanconf`).
//! Extracts `RootDir`, `DBPath`, `CacheDir`, and ordered repository sections,
//! including `Include =` directives (with wildcard glob support and cycle depth cap).
const std = @import("std");
const Io = std.Io;

pub const PacmanConfig = struct {
    root_dir: []u8,
    db_path: []u8,
    cache_dirs: std.ArrayList([]u8),
    repos: std.ArrayList([]u8),

    pub fn deinit(self: *PacmanConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.root_dir);
        allocator.free(self.db_path);
        for (self.cache_dirs.items) |d| allocator.free(d);
        self.cache_dirs.deinit(allocator);
        for (self.repos.items) |r| allocator.free(r);
        self.repos.deinit(allocator);
        self.* = undefined;
    }

    pub fn loadDefault(allocator: std.mem.Allocator, io: Io) !PacmanConfig {
        return loadFromPath(allocator, io, "/etc/pacman.conf");
    }

    pub fn loadFromPath(allocator: std.mem.Allocator, io: Io, path: []const u8) !PacmanConfig {
        var cfg: PacmanConfig = .{
            .root_dir = try allocator.dupe(u8, "/"),
            .db_path = try allocator.dupe(u8, "/var/lib/pacman"),
            .cache_dirs = .empty,
            .repos = .empty,
        };
        errdefer cfg.deinit(allocator);

        var current_section: Section = .none;
        try parseFile(allocator, io, path, &cfg, &current_section, 0);
        return cfg;
    }

    pub fn parseFromSlice(allocator: std.mem.Allocator, content: []const u8) !PacmanConfig {
        var cfg: PacmanConfig = .{
            .root_dir = try allocator.dupe(u8, "/"),
            .db_path = try allocator.dupe(u8, "/var/lib/pacman"),
            .cache_dirs = .empty,
            .repos = .empty,
        };
        errdefer cfg.deinit(allocator);

        var current_section: Section = .none;
        try parseLines(allocator, null, content, &cfg, &current_section, 0);
        return cfg;
    }
};

const Section = enum {
    none,
    options,
    repo,
};

const max_include_depth: usize = 8;
const max_conf_bytes: usize = 2 * 1024 * 1024;

const ParseError = std.mem.Allocator.Error || Io.Dir.ReadFileAllocError;

fn parseFile(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    cfg: *PacmanConfig,
    section: *Section,
    depth: usize,
) ParseError!void {
    if (depth > max_include_depth) return;
    const content = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_conf_bytes)) catch |err| {
        if (depth == 0) return err;
        return; // missing include is non-fatal like pacman
    };
    defer allocator.free(content);
    try parseLines(allocator, io, content, cfg, section, depth);
}

fn parseLines(
    allocator: std.mem.Allocator,
    maybe_io: ?Io,
    content: []const u8,
    cfg: *PacmanConfig,
    section: *Section,
    depth: usize,
) !void {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        // Strip inline comments (`#`) and trim whitespace
        const no_comment = if (std.mem.indexOfScalar(u8, raw_line, '#')) |idx|
            raw_line[0..idx]
        else
            raw_line;
        const line = std.mem.trim(u8, no_comment, " \t\r");
        if (line.len == 0) continue;

        if (line[0] == '[' and line[line.len - 1] == ']' and line.len >= 3) {
            const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (name.len == 0) continue;
            if (std.mem.eql(u8, name, "options")) {
                section.* = .options;
            } else {
                section.* = .repo;
                // Deduplicate while preserving priority order
                var exists = false;
                for (cfg.repos.items) |existing| {
                    if (std.mem.eql(u8, existing, name)) {
                        exists = true;
                        break;
                    }
                }
                if (!exists) {
                    try cfg.repos.append(allocator, try allocator.dupe(u8, name));
                }
            }
            continue;
        }

        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (key.len == 0 or val.len == 0) continue;

        if (std.mem.eql(u8, key, "Include")) {
            if (maybe_io) |io| {
                try expandInclude(allocator, io, val, cfg, section, depth + 1);
            }
            continue;
        }

        if (section.* == .options) {
            if (std.mem.eql(u8, key, "RootDir")) {
                allocator.free(cfg.root_dir);
                cfg.root_dir = try allocator.dupe(u8, val);
            } else if (std.mem.eql(u8, key, "DBPath")) {
                allocator.free(cfg.db_path);
                cfg.db_path = try allocator.dupe(u8, val);
            } else if (std.mem.eql(u8, key, "CacheDir")) {
                try cfg.cache_dirs.append(allocator, try allocator.dupe(u8, val));
            }
        }
    }
}

fn expandInclude(
    allocator: std.mem.Allocator,
    io: Io,
    pattern: []const u8,
    cfg: *PacmanConfig,
    section: *Section,
    depth: usize,
) !void {
    if (std.mem.indexOfAny(u8, pattern, "*?") == null) {
        try parseFile(allocator, io, pattern, cfg, section, depth);
        return;
    }

    const dir_path = std.fs.path.dirname(pattern) orelse ".";
    const base_pat = std.fs.path.basename(pattern);

    var dir = Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var matches: std.ArrayList([]u8) = .empty;
    defer {
        for (matches.items) |m| allocator.free(m);
        matches.deinit(allocator);
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (globMatch(base_pat, entry.name)) {
            const full = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
            try matches.append(allocator, full);
        }
    }

    std.mem.sort([]u8, matches.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);

    for (matches.items) |m| {
        try parseFile(allocator, io, m, cfg, section, depth);
    }
}

pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_p = pi;
            star_t = ti;
            pi += 1;
        } else if (star_p) |sp| {
            pi = sp + 1;
            star_t += 1;
            ti = star_t;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '*') : (pi += 1) {}
    return pi == pattern.len;
}

test "PacmanConfig parses options and ordered repositories" {
    const gpa = std.testing.allocator;
    const sample =
        \\# Sample pacman.conf
        \\[options]
        \\RootDir = /mnt/arch
        \\DBPath = /mnt/arch/var/lib/pacman
        \\CacheDir = /var/cache/pacman/pkg
        \\
        \\[cachyos-v3]
        \\Include = /etc/pacman.d/cachyos-v3-mirrorlist
        \\
        \\[core]
        \\Include = /etc/pacman.d/mirrorlist
        \\
        \\[extra]
        \\Include = /etc/pacman.d/mirrorlist
    ;
    var cfg = try PacmanConfig.parseFromSlice(gpa, sample);
    defer cfg.deinit(gpa);

    try std.testing.expectEqualStrings("/mnt/arch", cfg.root_dir);
    try std.testing.expectEqualStrings("/mnt/arch/var/lib/pacman", cfg.db_path);
    try std.testing.expectEqual(@as(usize, 1), cfg.cache_dirs.items.len);
    try std.testing.expectEqual(@as(usize, 3), cfg.repos.items.len);
    try std.testing.expectEqualStrings("cachyos-v3", cfg.repos.items[0]);
    try std.testing.expectEqualStrings("core", cfg.repos.items[1]);
    try std.testing.expectEqualStrings("extra", cfg.repos.items[2]);
}

test "globMatch handles wildcards cleanly" {
    try std.testing.expect(globMatch("*.conf", "custom.conf"));
    try std.testing.expect(!globMatch("*.conf", "custom.txt"));
    try std.testing.expect(globMatch("repo-?.d", "repo-1.d"));
}

test "loadDefault reads host /etc/pacman.conf" {
    const gpa = std.testing.allocator;
    var cfg = try PacmanConfig.loadDefault(gpa, std.testing.io);
    defer cfg.deinit(gpa);
    try std.testing.expect(cfg.repos.items.len > 0);
}
