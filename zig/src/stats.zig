//! System health stats (`--stats`): explicit/deps split, orphans, updates, and cache sizes.
//! Mirrors `src/stats.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const c = @import("c_alpm");
const pacman_conf = @import("alpm/pacman_conf.zig");
const alpm = @import("alpm/alpm.zig");
const orphans = @import("orphans.zig");
const updates = @import("updates.zig");
const diff = @import("diff.zig");

/// Mirrors `src/stats.rs::SysStats` JSON fields 1:1.
pub const SysStats = struct {
    explicit: usize = 0,
    dependencies: usize = 0,
    orphans: usize = 0,
    updates_repo: usize = 0,
    updates_aur: usize = 0,
    updates_flatpak: usize = 0,
    flatpak_installed: usize = 0,
    cache_pacman_bytes: u64 = 0,
    cache_pakmap_bytes: u64 = 0,
};

pub fn gatherLocalStats(
    allocator: std.mem.Allocator,
    io: Io,
    custom_cache_dir: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) !SysStats {
    const reasons = countReasons(allocator, io);

    var orphan_count: usize = 0;
    if (orphans.listOrphans(allocator, io)) |list_val| {
        var list = list_val;
        orphan_count = list.items.len;
        @import("model.zig").deinitPackages(allocator, &list);
    } else |_| {
        if (orphans.listOrphansFallback(allocator, io)) |list_val| {
            var list = list_val;
            orphan_count = list.items.len;
            @import("model.zig").deinitPackages(allocator, &list);
        } else |_| {}
    }

    var repo_updates_count: usize = 0;
    if (updates.checkRepoUpdates(allocator, io)) |u_val| {
        var u = u_val;
        repo_updates_count = u.items.len;
        updates.deinitUpdates(allocator, &u);
    } else |_| {}

    const base_cache = try diff.cacheBase(allocator, custom_cache_dir, environ_map);
    defer allocator.free(base_cache);

    return .{
        .explicit = reasons.explicit,
        .dependencies = reasons.dependencies,
        .orphans = orphan_count,
        .updates_repo = repo_updates_count,
        .updates_aur = 0,
        .updates_flatpak = 0,
        .flatpak_installed = 0,
        .cache_pacman_bytes = dirSizeRecursive(allocator, io, "/var/cache/pacman/pkg", 0),
        .cache_pakmap_bytes = dirSizeRecursive(allocator, io, base_cache, 0),
    };
}

fn countReasons(allocator: std.mem.Allocator, io: Io) struct { explicit: usize, dependencies: usize } {
    var cfg = pacman_conf.PacmanConfig.loadDefault(allocator, io) catch return .{ .explicit = 0, .dependencies = 0 };
    defer cfg.deinit(allocator);

    var handle = alpm.AlpmHandle.open(allocator, &cfg, false) catch return .{ .explicit = 0, .dependencies = 0 };
    defer handle.deinit();

    const localdb = handle.localdb() orelse return .{ .explicit = 0, .dependencies = 0 };
    var explicit: usize = 0;
    var deps: usize = 0;

    var node: ?*c.alpm_list_t = c.alpm_db_get_pkgcache(localdb);
    while (node) |n| : (node = n.next) {
        const pkg: *c.alpm_pkg_t = @ptrCast(n.data orelse continue);
        if (c.alpm_pkg_get_reason(pkg) == c.ALPM_PKG_REASON_DEPEND) {
            deps += 1;
        } else {
            explicit += 1;
        }
    }
    return .{ .explicit = explicit, .dependencies = deps };
}

/// Recursive directory size with depth cap 8 and zero symlink following.
pub fn dirSizeRecursive(allocator: std.mem.Allocator, io: Io, path: []const u8, depth: usize) u64 {
    if (depth > 8) return 0;
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);

    var total: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            const sub = std.fs.path.join(allocator, &.{ path, entry.name }) catch continue;
            defer allocator.free(sub);
            total +|= dirSizeRecursive(allocator, io, sub, depth + 1);
        } else if (entry.kind == .file) {
            const st = dir.statFile(io, entry.name, .{}) catch continue;
            total +|= st.size;
        }
    }
    return total;
}

/// Human-readable byte formatting: `"0 B"`, `"512 B"`, `"2.0 KiB"`, `"1.2 MiB"`.
pub fn humanBytes(allocator: std.mem.Allocator, n: u64) ![]u8 {
    const units = [_][]const u8{ "B", "KiB", "MiB", "GiB" };
    var v: f64 = @floatFromInt(n);
    var u: usize = 0;
    while (v >= 1024.0 and u + 1 < units.len) {
        v /= 1024.0;
        u += 1;
    }
    if (u == 0) {
        return try std.fmt.allocPrint(allocator, "{d} {s}", .{ n, units[u] });
    }
    return try std.fmt.allocPrint(allocator, "{d:.1} {s}", .{ v, units[u] });
}

test "humanBytes formats identically to Rust" {
    const gpa = std.testing.allocator;
    const s0 = try humanBytes(gpa, 0);
    defer gpa.free(s0);
    try std.testing.expectEqualStrings("0 B", s0);

    const s1 = try humanBytes(gpa, 512);
    defer gpa.free(s1);
    try std.testing.expectEqualStrings("512 B", s1);

    const s2 = try humanBytes(gpa, 2048);
    defer gpa.free(s2);
    try std.testing.expectEqualStrings("2.0 KiB", s2);
}

test "gatherLocalStats runs on Arch host without leaks" {
    const gpa = std.testing.allocator;
    const s = try gatherLocalStats(gpa, std.testing.io, null, null);
    try std.testing.expect(s.explicit + s.dependencies > 0);
}
