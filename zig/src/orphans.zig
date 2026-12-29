//! Orphan detection (`pacman -Qdt` via libalpm) and local package dependency details.
//! Mirrors `src/orphans.rs`.
const std = @import("std");
const Io = std.Io;
const c = @import("c_alpm");
const model = @import("model.zig");
const pacman_conf = @import("alpm/pacman_conf.zig");
const alpm = @import("alpm/alpm.zig");
const process = @import("process.zig");

pub fn listOrphans(allocator: std.mem.Allocator, io: Io) !std.ArrayList(model.Package) {
    var cfg = try pacman_conf.PacmanConfig.loadDefault(allocator, io);
    defer cfg.deinit(allocator);
    return listOrphansWithConfig(allocator, &cfg);
}

pub fn listOrphansWithConfig(
    allocator: std.mem.Allocator,
    cfg: *const pacman_conf.PacmanConfig,
) !std.ArrayList(model.Package) {
    var handle = try alpm.AlpmHandle.open(allocator, cfg, false);
    defer handle.deinit();

    const localdb = handle.localdb() orelse return error.AlpmLocalDbMissing;
    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    var pkg_node: ?*c.alpm_list_t = c.alpm_db_get_pkgcache(localdb);
    while (pkg_node) |pn| : (pkg_node = pn.next) {
        const pkg: *c.alpm_pkg_t = @ptrCast(pn.data orelse continue);
        if (c.alpm_pkg_get_reason(pkg) != c.ALPM_PKG_REASON_DEPEND) continue;

        var details = try alpm.pkgToLocalDetails(allocator, pkg);
        errdefer details.deinit(allocator);
        if (!details.orphan) {
            details.deinit(allocator);
            continue;
        }
        try out.append(allocator, details);
    }

    std.mem.sort(model.Package, out.items, {}, struct {
        fn lt(_: void, a: model.Package, b: model.Package) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);

    return out;
}

/// Fallback when libalpm is unavailable — parses `pacman -Qdt`.
pub fn listOrphansFallback(allocator: std.mem.Allocator, io: Io) !std.ArrayList(model.Package) {
    var run_res = process.outputBounded(allocator, io, &.{ "pacman", "-Qdt" }, process.quick_timeout_ms) orelse
        return .empty;
    defer run_res.deinit(allocator);

    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    if (!run_res.status.success()) return out;

    var lines = std.mem.splitScalar(u8, run_res.stdout, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const sp = std.mem.indexOfScalar(u8, trimmed, ' ');
        const name = if (sp) |i| trimmed[0..i] else trimmed;
        const ver = if (sp) |i| std.mem.trim(u8, trimmed[i + 1 ..], " \t") else "";
        if (name.len == 0) continue;

        var p = try model.Package.minimal(allocator, name, ver, "local");
        errdefer p.deinit(allocator);
        p.installed = true;
        p.reason = try allocator.dupe(u8, "dependency");
        p.orphan = true;
        try out.append(allocator, p);
    }

    std.mem.sort(model.Package, out.items, {}, struct {
        fn lt(_: void, a: model.Package, b: model.Package) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);

    return out;
}

/// Full dependency details for an installed package from localdb.
pub fn packageDetails(allocator: std.mem.Allocator, io: Io, name: []const u8) !?model.Package {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return null;

    var cfg = pacman_conf.PacmanConfig.loadDefault(allocator, io) catch return null;
    defer cfg.deinit(allocator);

    var handle = alpm.AlpmHandle.open(allocator, &cfg, false) catch return null;
    defer handle.deinit();

    const localdb = handle.localdb() orelse return null;
    const name_z = try allocator.dupeSentinel(u8, trimmed, 0);
    defer allocator.free(name_z);

    const pkg = c.alpm_db_get_pkg(localdb, name_z.ptr) orelse return null;
    return try alpm.pkgToLocalDetails(allocator, pkg);
}

test "listOrphans and packageDetails run cleanly without leaks" {
    const gpa = std.testing.allocator;
    var orphans = try listOrphans(gpa, std.testing.io);
    defer model.deinitPackages(gpa, &orphans);

    const missing = try packageDetails(gpa, std.testing.io, "definitely-not-a-real-pkg-xyz-123");
    try std.testing.expect(missing == null);

    var pacman_pkg = (try packageDetails(gpa, std.testing.io, "pacman")) orelse return error.ExpectedPacman;
    defer pacman_pkg.deinit(gpa);
    try std.testing.expectEqualStrings("pacman", pacman_pkg.name);
}
