//! Official repository & localdb package search (mirrors `src/search/repo.rs`).
//! Deep seam over `alpm` + `libpcre2-8` with `pacman -Ss` / `pacman -Q` fallbacks.
const std = @import("std");
const Io = std.Io;
const c = @import("c_alpm");
const model = @import("../model.zig");
const regex = @import("../regex.zig");
const pacman_conf = @import("../alpm/pacman_conf.zig");
const alpm = @import("../alpm/alpm.zig");
const process = @import("../process.zig");

/// Zero-allocation case-insensitive ASCII substring check.
/// Matches `src/search/repo.rs::contains_ci` fast path.
pub fn containsCi(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn searchRepo(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    limit: usize,
    use_regex: bool,
    installed_only: bool,
) !std.ArrayList(model.Package) {
    var cfg = try pacman_conf.PacmanConfig.loadDefault(allocator, io);
    defer cfg.deinit(allocator);
    return searchRepoWithConfig(allocator, &cfg, query, limit, use_regex, installed_only);
}

pub fn searchRepoWithConfig(
    allocator: std.mem.Allocator,
    cfg: *const pacman_conf.PacmanConfig,
    query: []const u8,
    limit: usize,
    use_regex: bool,
    installed_only: bool,
) !std.ArrayList(model.Package) {
    var handle = try alpm.AlpmHandle.open(allocator, cfg, true);
    defer handle.deinit();

    const localdb = handle.localdb() orelse return error.AlpmLocalDbMissing;
    var compiled_re: ?regex.Regex = if (use_regex) try regex.Regex.compileCaseInsensitive(query) else null;
    defer if (compiled_re) |*r| r.deinit();

    var results: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &results);

    // First-repo-wins deduplication matching `/etc/pacman.conf` syncdb priority order
    // (e.g. `cachyos-extra-v3/firefox` shadows `extra/firefox`).
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    var db_node = handle.syncdbs();
    while (db_node) |dn| : (db_node = dn.next) {
        const db: *c.alpm_db_t = @ptrCast(dn.data orelse continue);
        const db_name_ptr = c.alpm_db_get_name(db) orelse continue;
        const db_name = std.mem.span(db_name_ptr);

        var pkg_node: ?*c.alpm_list_t = c.alpm_db_get_pkgcache(db);
        while (pkg_node) |pn| : (pkg_node = pn.next) {
            const pkg: *c.alpm_pkg_t = @ptrCast(pn.data orelse continue);
            const name_ptr = c.alpm_pkg_get_name(pkg) orelse continue;
            const name = std.mem.span(name_ptr);

            const gop = try seen.getOrPut(name);
            if (gop.found_existing) continue;

            const is_installed = c.alpm_db_get_pkg(localdb, name_ptr) != null;
            if (installed_only and !is_installed) continue;

            const desc_slice: []const u8 = if (c.alpm_pkg_get_desc(pkg)) |p| std.mem.span(p) else "";
            const matched = if (compiled_re) |rx|
                rx.isMatch(name) or rx.isMatch(desc_slice)
            else
                containsCi(name, query) or containsCi(desc_slice, query);

            if (!matched) continue;

            var item = try alpm.pkgToBasic(allocator, pkg, db_name, is_installed);
            errdefer item.deinit(allocator);
            try results.append(allocator, item);
            if (limit != 0 and results.items.len >= limit) break;
        }
        if (limit != 0 and results.items.len >= limit) break;
    }

    // Match Rust repo order: repo ascending, then name ascending
    std.mem.sort(model.Package, results.items, {}, struct {
        fn lt(_: void, a: model.Package, b: model.Package) bool {
            const ro = std.mem.order(u8, a.repo, b.repo);
            if (ro != .eq) return ro == .lt;
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);

    if (limit != 0 and results.items.len > limit) {
        for (results.items[limit..]) |*p| p.deinit(allocator);
        results.shrinkRetainingCapacity(limit);
    }

    return results;
}

pub fn searchLocal(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    limit: usize,
    use_regex: bool,
) !std.ArrayList(model.Package) {
    var cfg = try pacman_conf.PacmanConfig.loadDefault(allocator, io);
    defer cfg.deinit(allocator);
    return searchLocalWithConfig(allocator, &cfg, query, limit, use_regex);
}

pub fn searchLocalWithConfig(
    allocator: std.mem.Allocator,
    cfg: *const pacman_conf.PacmanConfig,
    query: []const u8,
    limit: usize,
    use_regex: bool,
) !std.ArrayList(model.Package) {
    var handle = try alpm.AlpmHandle.open(allocator, cfg, false);
    defer handle.deinit();

    const localdb = handle.localdb() orelse return error.AlpmLocalDbMissing;
    const q = std.mem.trim(u8, query, " \t\r\n");
    var compiled_re: ?regex.Regex = if (use_regex and q.len > 0) try regex.Regex.compileCaseInsensitive(q) else null;
    defer if (compiled_re) |*r| r.deinit();

    var results: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &results);

    var pkg_node: ?*c.alpm_list_t = c.alpm_db_get_pkgcache(localdb);
    while (pkg_node) |pn| : (pkg_node = pn.next) {
        const pkg: *c.alpm_pkg_t = @ptrCast(pn.data orelse continue);
        const name_ptr = c.alpm_pkg_get_name(pkg) orelse continue;
        const name = std.mem.span(name_ptr);

        if (q.len > 0) {
            const desc_slice: []const u8 = if (c.alpm_pkg_get_desc(pkg)) |p| std.mem.span(p) else "";
            const matched = if (compiled_re) |rx|
                rx.isMatch(name) or rx.isMatch(desc_slice)
            else
                containsCi(name, q) or containsCi(desc_slice, q);
            if (!matched) continue;
        }

        var item = try alpm.pkgToBasic(allocator, pkg, "local", true);
        errdefer item.deinit(allocator);
        try results.append(allocator, item);
        if (limit != 0 and results.items.len >= limit) break;
    }

    std.mem.sort(model.Package, results.items, {}, struct {
        fn lt(_: void, a: model.Package, b: model.Package) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);

    if (limit != 0 and results.items.len > limit) {
        for (results.items[limit..]) |*p| p.deinit(allocator);
        results.shrinkRetainingCapacity(limit);
    }

    return results;
}

/// Fallback when libalpm is unavailable — parses `pacman -Q`.
pub fn searchLocalFallback(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    limit: usize,
    use_regex: bool,
) !std.ArrayList(model.Package) {
    const q = std.mem.trim(u8, query, " \t\r\n");
    var compiled_re: ?regex.Regex = if (use_regex and q.len > 0) try regex.Regex.compileCaseInsensitive(q) else null;
    defer if (compiled_re) |*r| r.deinit();

    var run_res = process.outputBounded(allocator, io, &.{ "pacman", "-Q" }, process.quick_timeout_ms) orelse
        return error.PacmanQueryFailed;
    defer run_res.deinit(allocator);

    var results: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &results);

    if (!run_res.status.success()) return results;

    var lines = std.mem.splitScalar(u8, run_res.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const sp = std.mem.indexOfScalar(u8, trimmed, ' ');
        const name = if (sp) |i| trimmed[0..i] else trimmed;
        const ver = if (sp) |i| std.mem.trim(u8, trimmed[i + 1 ..], " \t") else "";
        if (name.len == 0) continue;

        if (q.len > 0) {
            const matched = if (compiled_re) |rx| rx.isMatch(name) else containsCi(name, q);
            if (!matched) continue;
        }

        var item = try model.Package.minimal(allocator, name, ver, "local");
        errdefer item.deinit(allocator);
        item.installed = true;
        try results.append(allocator, item);
        if (limit != 0 and results.items.len >= limit) break;
    }

    std.mem.sort(model.Package, results.items, {}, struct {
        fn lt(_: void, a: model.Package, b: model.Package) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);

    return results;
}

/// Fallback when libalpm fails — parses `pacman -Ss` (handles wrapped descriptions).
pub fn searchRepoFallback(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    limit: usize,
) !std.ArrayList(model.Package) {
    var run_res = process.outputBounded(allocator, io, &.{ "pacman", "-Ss", "--", query }, process.network_timeout_ms) orelse
        return .empty;
    defer run_res.deinit(allocator);

    if (!run_res.status.success()) return .empty;

    return try parsePacmanSsOutput(allocator, run_res.stdout, limit);
}

pub fn parsePacmanSsOutput(
    allocator: std.mem.Allocator,
    stdout: []const u8,
    limit: usize,
) !std.ArrayList(model.Package) {
    var results: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &results);

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    var line_list: std.ArrayList([]const u8) = .empty;
    defer line_list.deinit(allocator);
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |l| try line_list.append(allocator, l);

    var idx: usize = 0;
    while (idx < line_list.items.len) {
        const line = line_list.items[idx];
        idx += 1;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') continue;
        const slash = std.mem.indexOfScalar(u8, line, '/') orelse continue;

        const sp = std.mem.indexOfScalar(u8, line, ' ');
        const repo_name = if (sp) |s| line[0..s] else line;
        const repo = if (slash < repo_name.len) repo_name[0..slash] else "";
        const name = if (slash + 1 <= repo_name.len) repo_name[slash + 1 ..] else repo_name;
        const rest = if (sp) |s| std.mem.trim(u8, line[s + 1 ..], " \t\r") else "";
        var rest_it = std.mem.tokenizeAny(u8, rest, " \t");
        const ver = rest_it.next() orelse "";
        const installed = std.mem.indexOf(u8, line, "[installed") != null;

        var desc_buf: std.ArrayList(u8) = .empty;
        defer desc_buf.deinit(allocator);
        while (idx < line_list.items.len) {
            const peek = line_list.items[idx];
            if (peek.len > 0 and peek[0] != ' ' and peek[0] != '\t' and std.mem.indexOfScalar(u8, peek, '/') != null) {
                break;
            }
            const pt = std.mem.trim(u8, peek, " \t\r");
            idx += 1;
            if (pt.len == 0) continue;
            if (desc_buf.items.len > 0) try desc_buf.append(allocator, ' ');
            try desc_buf.appendSlice(allocator, pt);
        }

        const gop = try seen.getOrPut(name);
        if (gop.found_existing) continue;

        var item = try model.Package.minimal(allocator, name, ver, repo);
        errdefer item.deinit(allocator);
        item.installed = installed;
        if (desc_buf.items.len > 0) {
            item.description = try allocator.dupe(u8, desc_buf.items);
        }
        try results.append(allocator, item);
        if (limit != 0 and results.items.len >= limit) break;
    }

    return results;
}

test "searchRepo and searchLocal find pacman without leaks" {
    const gpa = std.testing.allocator;
    var repo_res = try searchRepo(gpa, std.testing.io, "pacman", 5, false, false);
    defer model.deinitPackages(gpa, &repo_res);
    try std.testing.expect(repo_res.items.len > 0);

    var local_res = try searchLocal(gpa, std.testing.io, "^pacman$", 5, true);
    defer model.deinitPackages(gpa, &local_res);
    try std.testing.expectEqual(@as(usize, 1), local_res.items.len);
    try std.testing.expectEqualStrings("pacman", local_res.items[0].name);
}

test "parsePacmanSsOutput handles multi-line descriptions and deduplicates layered repos" {
    const gpa = std.testing.allocator;
    const sample =
        \\cachyos-extra-v3/firefox 162.0.2-1.1 [installed]
        \\    Fast, Private & Safe
        \\    Web Browser
        \\extra/firefox 162.0.2-1 [installed]
        \\    Fast, Private & Safe Web Browser
        \\core/pacman 7.1.0-1
        \\    A library-based package manager
    ;
    var pkgs = try parsePacmanSsOutput(gpa, sample, 10);
    defer model.deinitPackages(gpa, &pkgs);

    try std.testing.expectEqual(@as(usize, 2), pkgs.items.len);
    try std.testing.expectEqualStrings("firefox", pkgs.items[0].name);
    try std.testing.expectEqualStrings("cachyos-extra-v3", pkgs.items[0].repo);
    try std.testing.expectEqualStrings("162.0.2-1.1", pkgs.items[0].version);
    try std.testing.expect(pkgs.items[0].installed);
    try std.testing.expectEqualStrings("Fast, Private & Safe Web Browser", pkgs.items[0].description.?);
    try std.testing.expectEqualStrings("pacman", pkgs.items[1].name);
    try std.testing.expect(!pkgs.items[1].installed);
}

test "searchLocalFallback lists and filters installed packages" {
    const gpa = std.testing.allocator;
    var res = try searchLocalFallback(gpa, std.testing.io, "^pacman", 10, true);
    defer model.deinitPackages(gpa, &res);
    try std.testing.expect(res.items.len > 0);
    for (res.items) |p| {
        try std.testing.expect(std.mem.startsWith(u8, p.name, "pacman"));
    }
    try std.testing.expectError(error.InvalidRegex, searchLocalFallback(gpa, std.testing.io, "([", 10, true));
}
