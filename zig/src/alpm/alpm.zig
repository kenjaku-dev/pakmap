//! Deep wrapper around `libalpm` (`c_alpm`).
//! Owns initialization, syncdb registration, package extraction, and C memory cleanup.
const std = @import("std");
const c = @import("c_alpm");
const model = @import("../model.zig");
const pacman_conf = @import("pacman_conf.zig");

pub const AlpmHandle = struct {
    raw: *c.alpm_handle_t,

    pub fn open(
        allocator: std.mem.Allocator,
        cfg: *const pacman_conf.PacmanConfig,
        register_sync: bool,
    ) !AlpmHandle {
        const root_dir = if (cfg.root_dir.len == 0) "/" else cfg.root_dir;
        const db_path = if (cfg.db_path.len == 0) "/var/lib/pacman" else cfg.db_path;

        const root_z = try allocator.dupeSentinel(u8, root_dir, 0);
        defer allocator.free(root_z);
        const db_z = try allocator.dupeSentinel(u8, db_path, 0);
        defer allocator.free(db_z);

        var err_no: c.alpm_errno_t = 0;
        const handle = c.alpm_initialize(root_z.ptr, db_z.ptr, &err_no) orelse {
            return error.AlpmInitFailed;
        };
        errdefer _ = c.alpm_release(handle);

        if (register_sync) {
            for (cfg.repos.items) |repo_name| {
                const repo_z = try allocator.dupeSentinel(u8, repo_name, 0);
                defer allocator.free(repo_z);
                // ALPM_SIG_USE_DEFAULT = 1 << 30
                _ = c.alpm_register_syncdb(handle, repo_z.ptr, c.ALPM_SIG_USE_DEFAULT);
            }
        }

        return .{ .raw = handle };
    }

    pub fn deinit(self: *AlpmHandle) void {
        _ = c.alpm_release(self.raw);
        self.* = undefined;
    }

    pub fn localdb(self: AlpmHandle) ?*c.alpm_db_t {
        return c.alpm_get_localdb(self.raw);
    }

    pub fn syncdbs(self: AlpmHandle) ?*c.alpm_list_t {
        return c.alpm_get_syncdbs(self.raw);
    }
};

pub fn pkgToBasic(
    allocator: std.mem.Allocator,
    pkg: *c.alpm_pkg_t,
    repo_name: []const u8,
    installed: bool,
) !model.Package {
    const name_ptr = c.alpm_pkg_get_name(pkg) orelse return error.MissingPkgName;
    const ver_ptr = c.alpm_pkg_get_version(pkg) orelse return error.MissingPkgVersion;

    var out = try model.Package.minimal(
        allocator,
        std.mem.span(name_ptr),
        std.mem.span(ver_ptr),
        repo_name,
    );
    errdefer out.deinit(allocator);

    if (c.alpm_pkg_get_desc(pkg)) |p| {
        out.description = try allocator.dupe(u8, std.mem.span(p));
    }
    if (c.alpm_pkg_get_arch(pkg)) |p| {
        out.arch = try allocator.dupe(u8, std.mem.span(p));
    }
    if (c.alpm_pkg_get_url(pkg)) |p| {
        out.url = try allocator.dupe(u8, std.mem.span(p));
    }
    out.installed = installed;
    return out;
}

/// Extract full localdb package details (depends, optdepends, required_by, optional_for,
/// reason, orphan) — mirrors `src/orphans.rs::package_details` & `list_orphans`.
pub fn pkgToLocalDetails(
    allocator: std.mem.Allocator,
    pkg: *c.alpm_pkg_t,
) !model.Package {
    var out = try pkgToBasic(allocator, pkg, "local", true);
    errdefer out.deinit(allocator);

    const depends = try collectDepends(allocator, c.alpm_pkg_get_depends(pkg));
    errdefer freeOwnedSlice(allocator, depends);
    const optdepends = try collectDepends(allocator, c.alpm_pkg_get_optdepends(pkg));
    errdefer freeOwnedSlice(allocator, optdepends);
    const required_by = try collectComputedStrings(allocator, c.alpm_pkg_compute_requiredby(pkg));
    errdefer freeOwnedSlice(allocator, required_by);
    const optional_for = try collectComputedStrings(allocator, c.alpm_pkg_compute_optionalfor(pkg));
    errdefer freeOwnedSlice(allocator, optional_for);

    const reason_raw = c.alpm_pkg_get_reason(pkg);
    const is_depend = reason_raw == c.ALPM_PKG_REASON_DEPEND;
    const reason_str: []const u8 = if (is_depend) "dependency" else "explicit";

    out.depends = if (depends.len == 0) blk: {
        allocator.free(depends);
        break :blk null;
    } else depends;

    out.optdepends = if (optdepends.len == 0) blk: {
        allocator.free(optdepends);
        break :blk null;
    } else optdepends;

    out.required_by = required_by;
    out.optional_for = optional_for;
    out.reason = try allocator.dupe(u8, reason_str);
    out.orphan = is_depend and required_by.len == 0 and optional_for.len == 0;
    return out;
}

fn freeOwnedSlice(allocator: std.mem.Allocator, list: [][]u8) void {
    for (list) |s| allocator.free(s);
    allocator.free(list);
}

fn collectDepends(allocator: std.mem.Allocator, head: ?*c.alpm_list_t) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| allocator.free(s);
        list.deinit(allocator);
    }
    var node = head;
    while (node) |n| : (node = n.next) {
        const dep: *const c.alpm_depend_t = @ptrCast(@alignCast(n.data orelse continue));
        const raw_str = c.alpm_dep_compute_string(dep) orelse continue;
        defer std.c.free(raw_str);
        try list.append(allocator, try allocator.dupe(u8, std.mem.span(raw_str)));
    }
    return try list.toOwnedSlice(allocator);
}

fn collectComputedStrings(allocator: std.mem.Allocator, head: ?*c.alpm_list_t) ![][]u8 {
    defer if (head) |h| {
        var cur: ?*c.alpm_list_t = h;
        while (cur) |n| : (cur = n.next) {
            if (n.data) |ptr| std.c.free(ptr);
        }
        c.alpm_list_free(h);
    };

    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |s| allocator.free(s);
        list.deinit(allocator);
    }
    var node = head;
    while (node) |n| : (node = n.next) {
        const ptr: [*:0]const u8 = @ptrCast(n.data orelse continue);
        try list.append(allocator, try allocator.dupe(u8, std.mem.span(ptr)));
    }
    return try list.toOwnedSlice(allocator);
}

test "AlpmHandle opens localdb and extracts pacman details without leaks" {
    const gpa = std.testing.allocator;
    var cfg = try pacman_conf.PacmanConfig.loadDefault(gpa, std.testing.io);
    defer cfg.deinit(gpa);

    var handle = try AlpmHandle.open(gpa, &cfg, false);
    defer handle.deinit();

    const ldb = handle.localdb() orelse return error.MissingLocalDb;
    const pkg = c.alpm_db_get_pkg(ldb, "pacman") orelse return error.PacmanNotInstalled;
    var details = try pkgToLocalDetails(gpa, pkg);
    defer details.deinit(gpa);

    try std.testing.expectEqualStrings("pacman", details.name);
    try std.testing.expect(details.installed);
    try std.testing.expect(details.reason != null);
    try std.testing.expect(details.depends != null);
}
