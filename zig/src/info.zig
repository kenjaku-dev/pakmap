//! `--info PKG` exact-name resolver across installed localdb -> syncdbs -> AUR -> Flatpak.
//! Mirrors `src/info.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const config = @import("config.zig");
const model = @import("model.zig");
const orphans = @import("orphans.zig");
const repo = @import("search/repo.zig");
const aur = @import("search/aur.zig");
const flatpak = @import("sources/flatpak.zig");

/// Case-insensitive exact match, plus dot-leaf match for reverse-DNS IDs (`org.mozilla.firefox`).
pub fn isExact(pkg_name: []const u8, query: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(pkg_name, query)) return true;
    if (std.mem.lastIndexOfScalar(u8, pkg_name, '.')) |dot| {
        const leaf = pkg_name[dot + 1 ..];
        if (std.ascii.eqlIgnoreCase(leaf, query)) return true;
    }
    return false;
}

pub fn resolveInfo(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    name: []const u8,
    aur_cfg: aur.AurConfig,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) !model.Package {
    const query = std.mem.trim(u8, name, " \t\r\n");
    if (query.len == 0) return error.EmptyPackageName;

    // 1. Installed localdb (full dependency details)
    if (try orphans.packageDetails(allocator, io, query)) |pkg| {
        return pkg;
    }

    // 2. Sync DBs (limit=0 so exact match is never truncated away)
    if (repo.searchRepo(allocator, io, query, 0, false, false)) |res_val| {
        var res = res_val;
        defer model.deinitPackages(allocator, &res);
        for (res.items) |pkg| {
            if (isExact(pkg.name, query)) {
                return try pkg.clone(allocator);
            }
        }
    } else |_| {}

    // 3. AUR exact by=name (limit=0)
    if (aur.searchAur(allocator, io, client, query, .name, 0, false, aur_cfg)) |res_val| {
        var res = res_val;
        defer model.deinitPackages(allocator, &res);
        for (res.items) |pkg| {
            if (isExact(pkg.name, query)) {
                return try pkg.clone(allocator);
            }
        }
    } else |_| {}

    // 4. Flatpak (fail-open; AppStream cache lookup is local)
    if (flatpak.searchFlatpakWithConfig(allocator, io, query, 0, false, cfg, environ_map)) |res_val| {
        var res = res_val;
        defer model.deinitPackages(allocator, &res);
        for (res.items) |pkg| {
            if (isExact(pkg.name, query)) {
                return try pkg.clone(allocator);
            }
        }
    } else |_| {}

    return error.PackageNotFound;
}

test "isExact handles case-insensitivity and reverse-DNS leaf names" {
    try std.testing.expect(isExact("pacman", "PACMAN"));
    try std.testing.expect(isExact("Pacman", "pacman"));
    try std.testing.expect(!isExact("pacman-contrib", "pacman"));
    try std.testing.expect(isExact("org.mozilla.firefox", "firefox"));
    try std.testing.expect(isExact("org.mozilla.firefox", "FIREFOX"));
    try std.testing.expect(!isExact("org.mozilla.firefox", "moz"));
}

test "resolveInfo resolves installed pacman from localdb" {
    const gpa = std.testing.allocator;
    var client: http.Client = .{ .allocator = gpa, .io = std.testing.io };
    defer client.deinit();
    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    var pkg = try resolveInfo(gpa, std.testing.io, &client, "pacman", .{ .skip_live = true }, cfg, null);
    defer pkg.deinit(gpa);
    try std.testing.expectEqualStrings("pacman", pkg.name);
    try std.testing.expect(pkg.installed);
}
