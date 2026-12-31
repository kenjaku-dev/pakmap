//! Pending update detection across official repos (`libalpm`) and AUR (`/info`).
//! Mirrors `src/updates.rs` including fail-open semantics and JSON schema.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const c = @import("c_alpm");
const model = @import("model.zig");
const pacman_conf = @import("alpm/pacman_conf.zig");
const alpm = @import("alpm/alpm.zig");
const aur = @import("search/aur.zig");

/// Mirrors `src/updates.rs::PkgUpdate` 1:1.
pub const PkgUpdate = struct {
    name: []u8,
    old_version: []u8,
    new_version: []u8,
    repo: []u8,
    out_of_date: bool = false,

    pub fn deinit(self: *PkgUpdate, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.old_version);
        allocator.free(self.new_version);
        allocator.free(self.repo);
        self.* = undefined;
    }
};

pub fn deinitUpdates(allocator: std.mem.Allocator, list: *std.ArrayList(PkgUpdate)) void {
    for (list.items) |*u| u.deinit(allocator);
    list.deinit(allocator);
    list.* = .empty;
}

pub const AurUpdateReport = struct {
    updates: std.ArrayList(PkgUpdate),
    checked_at_epoch: ?u64 = null,
    aur_err: ?[]u8 = null,

    pub fn deinit(self: *AurUpdateReport, allocator: std.mem.Allocator) void {
        deinitUpdates(allocator, &self.updates);
        if (self.aur_err) |e| allocator.free(e);
        self.* = undefined;
    }
};

pub const ForeignPkg = struct {
    name: []u8,
    version: []u8,

    pub fn deinit(self: *ForeignPkg, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
    }
};

pub fn checkRepoUpdates(allocator: std.mem.Allocator, io: Io) !std.ArrayList(PkgUpdate) {
    var cfg = try pacman_conf.PacmanConfig.loadDefault(allocator, io);
    defer cfg.deinit(allocator);
    return checkRepoUpdatesWithConfig(allocator, &cfg);
}

pub fn checkRepoUpdatesWithConfig(
    allocator: std.mem.Allocator,
    cfg: *const pacman_conf.PacmanConfig,
) !std.ArrayList(PkgUpdate) {
    var handle = try alpm.AlpmHandle.open(allocator, cfg, true);
    defer handle.deinit();

    const syncdbs = handle.syncdbs();
    if (syncdbs == null) return .empty;
    const localdb = handle.localdb() orelse return .empty;

    var out: std.ArrayList(PkgUpdate) = .empty;
    errdefer deinitUpdates(allocator, &out);

    var pkg_node: ?*c.alpm_list_t = c.alpm_db_get_pkgcache(localdb);
    while (pkg_node) |pn| : (pkg_node = pn.next) {
        const pkg: *c.alpm_pkg_t = @ptrCast(pn.data orelse continue);
        const name_ptr = c.alpm_pkg_get_name(pkg) orelse continue;
        const local_ver_ptr = c.alpm_pkg_get_version(pkg) orelse continue;

        // First syncdb hit wins (repo priority order)
        var db_node = syncdbs;
        while (db_node) |dn| : (db_node = dn.next) {
            const db: *c.alpm_db_t = @ptrCast(dn.data orelse continue);
            const sync_pkg = c.alpm_db_get_pkg(db, name_ptr) orelse continue;
            const sync_ver_ptr = c.alpm_pkg_get_version(sync_pkg) orelse break;

            if (c.alpm_pkg_vercmp(sync_ver_ptr, local_ver_ptr) > 0) {
                const db_name_ptr = c.alpm_db_get_name(db) orelse break;
                const dup_name = try allocator.dupe(u8, std.mem.span(name_ptr));
                errdefer allocator.free(dup_name);
                const dup_old = try allocator.dupe(u8, std.mem.span(local_ver_ptr));
                errdefer allocator.free(dup_old);
                const dup_new = try allocator.dupe(u8, std.mem.span(sync_ver_ptr));
                errdefer allocator.free(dup_new);
                const dup_repo = try allocator.dupe(u8, std.mem.span(db_name_ptr));
                errdefer allocator.free(dup_repo);

                try out.append(allocator, .{
                    .name = dup_name,
                    .old_version = dup_old,
                    .new_version = dup_new,
                    .repo = dup_repo,
                    .out_of_date = false,
                });
            }
            break;
        }
    }

    std.mem.sort(PkgUpdate, out.items, {}, struct {
        fn lt(_: void, a: PkgUpdate, b: PkgUpdate) bool {
            const ro = std.mem.order(u8, a.repo, b.repo);
            if (ro != .eq) return ro == .lt;
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);

    return out;
}

/// Installed packages absent from every configured syncdb = AUR / foreign packages.
pub fn foreignPackages(allocator: std.mem.Allocator, io: Io) !std.ArrayList(ForeignPkg) {
    var cfg = try pacman_conf.PacmanConfig.loadDefault(allocator, io);
    defer cfg.deinit(allocator);

    var handle = try alpm.AlpmHandle.open(allocator, &cfg, true);
    defer handle.deinit();

    const syncdbs = handle.syncdbs();
    const localdb = handle.localdb() orelse return .empty;

    var out: std.ArrayList(ForeignPkg) = .empty;
    errdefer {
        for (out.items) |*f| f.deinit(allocator);
        out.deinit(allocator);
    }

    var pkg_node: ?*c.alpm_list_t = c.alpm_db_get_pkgcache(localdb);
    while (pkg_node) |pn| : (pkg_node = pn.next) {
        const pkg: *c.alpm_pkg_t = @ptrCast(pn.data orelse continue);
        const name_ptr = c.alpm_pkg_get_name(pkg) orelse continue;
        const ver_ptr = c.alpm_pkg_get_version(pkg) orelse continue;

        var in_sync = false;
        var db_node = syncdbs;
        while (db_node) |dn| : (db_node = dn.next) {
            const db: *c.alpm_db_t = @ptrCast(dn.data orelse continue);
            if (c.alpm_db_get_pkg(db, name_ptr) != null) {
                in_sync = true;
                break;
            }
        }
        if (!in_sync) {
            const dup_name = try allocator.dupe(u8, std.mem.span(name_ptr));
            errdefer allocator.free(dup_name);
            const dup_ver = try allocator.dupe(u8, std.mem.span(ver_ptr));
            try out.append(allocator, .{ .name = dup_name, .version = dup_ver });
        }
    }

    return out;
}

pub fn buildAurInfoUrl(allocator: std.mem.Allocator, rpc: []const u8, chunk: []const ForeignPkg) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const trimmed_rpc = std.mem.trimEnd(u8, rpc, "/");
    try out.appendSlice(allocator, trimmed_rpc);
    try out.appendSlice(allocator, "/info?");

    for (chunk, 0..) |pkg, i| {
        if (i > 0) try out.append(allocator, '&');
        try out.appendSlice(allocator, "arg[]=");
        const enc = try aur.percentEncodeQuery(allocator, pkg.name);
        defer allocator.free(enc);
        try out.appendSlice(allocator, enc);
    }
    return try out.toOwnedSlice(allocator);
}

const AurInfoItem = struct {
    Name: []const u8,
    Version: []const u8,
    OutOfDate: ?i64 = null,
};

const AurInfoResponse = struct {
    results: []const AurInfoItem = &.{},
};

pub fn parseAurInfoUpdates(
    allocator: std.mem.Allocator,
    chunk: []const ForeignPkg,
    json_text: []const u8,
    out: *std.ArrayList(PkgUpdate),
) !void {
    const parsed = try std.json.parseFromSlice(AurInfoResponse, allocator, json_text, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var remote_map = std.StringHashMap(AurInfoItem).init(allocator);
    defer remote_map.deinit();
    for (parsed.value.results) |item| {
        try remote_map.put(item.Name, item);
    }

    for (chunk) |local| {
        const remote = remote_map.get(local.name) orelse continue;
        if (model.vercmpSlice(remote.Version, local.version) == .gt) {
            const dup_name = try allocator.dupe(u8, local.name);
            errdefer allocator.free(dup_name);
            const dup_old = try allocator.dupe(u8, local.version);
            errdefer allocator.free(dup_old);
            const dup_new = try allocator.dupe(u8, remote.Version);
            errdefer allocator.free(dup_new);
            const dup_repo = try allocator.dupe(u8, "aur");
            errdefer allocator.free(dup_repo);

            try out.append(allocator, .{
                .name = dup_name,
                .old_version = dup_old,
                .new_version = dup_new,
                .repo = dup_repo,
                .out_of_date = remote.OutOfDate != null,
            });
        }
    }
}

/// Fail-open AUR updates check batched at 50 packages per RPC `/info` call.
pub fn checkAurUpdates(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    cfg: aur.AurConfig,
) !AurUpdateReport {
    if (cfg.skip_live) {
        return checkAurUpdatesForForeigns(allocator, io, client, &.{}, cfg);
    }
    var foreign = foreignPackages(allocator, io) catch {
        return checkAurUpdatesForForeigns(allocator, io, client, &.{}, cfg);
    };
    defer {
        for (foreign.items) |*f| f.deinit(allocator);
        foreign.deinit(allocator);
    }
    return checkAurUpdatesForForeigns(allocator, io, client, foreign.items, cfg);
}

/// Fail-open AUR updates check over an already-collected foreign package list
/// (avoids opening libalpm + decompressing sync DBs a second time).
pub fn checkAurUpdatesForForeigns(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    foreign: []const ForeignPkg,
    cfg: aur.AurConfig,
) !AurUpdateReport {
    const now_ns = Io.Clock.real.now(io).nanoseconds;
    const now_epoch: ?u64 = if (now_ns >= 0) @intCast(@divFloor(now_ns, std.time.ns_per_s)) else null;

    var report: AurUpdateReport = .{
        .updates = .empty,
        .checked_at_epoch = now_epoch,
        .aur_err = null,
    };
    errdefer report.deinit(allocator);

    if (cfg.skip_live or foreign.len == 0) return report;

    const batch_size: usize = 50;
    var offset: usize = 0;
    while (offset < foreign.len) : (offset += batch_size) {
        const end = @min(offset + batch_size, foreign.len);
        const chunk = foreign[offset..end];

        const url = try buildAurInfoUrl(allocator, cfg.rpc_url, chunk);
        defer allocator.free(url);

        const body = aur.fetchBoundedText(allocator, io, client, url, aur.rpc_body_cap_bytes, cfg.timeout_secs) catch |err| {
            report.aur_err = switch (err) {
                error.HttpNonOkStatus => try allocator.dupe(u8, "AUR RPC returned HTTP error"),
                error.ResponseTooLarge, error.BodyReadFailed => try allocator.dupe(u8, "AUR RPC payload too large or unreadable"),
                else => try allocator.dupe(u8, "AUR RPC unreachable (offline?)"),
            };
            break;
        };
        defer allocator.free(body);

        parseAurInfoUpdates(allocator, chunk, body, &report.updates) catch {
            report.aur_err = try allocator.dupe(u8, "AUR RPC returned a malformed payload");
            break;
        };
    }

    std.mem.sort(PkgUpdate, report.updates.items, {}, struct {
        fn lt(_: void, a: PkgUpdate, b: PkgUpdate) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);

    return report;
}

test "checkRepoUpdates succeeds without leaks" {
    const gpa = std.testing.allocator;
    var list = try checkRepoUpdates(gpa, std.testing.io);
    defer deinitUpdates(gpa, &list);
}

test "parseAurInfoUpdates detects newer versions and out_of_date" {
    const gpa = std.testing.allocator;
    var chunk = [_]ForeignPkg{
        .{ .name = try gpa.dupe(u8, "yay"), .version = try gpa.dupe(u8, "12.0.0-1") },
        .{ .name = try gpa.dupe(u8, "paru"), .version = try gpa.dupe(u8, "2.0.4-1") },
    };
    defer for (&chunk) |*f| f.deinit(gpa);

    const payload =
        \\{"results":[
        \\  {"Name":"yay","Version":"12.4.2-1","OutOfDate":1700000000},
        \\  {"Name":"paru","Version":"2.0.4-1","OutOfDate":null}
        \\]}
    ;
    var out: std.ArrayList(PkgUpdate) = .empty;
    defer deinitUpdates(gpa, &out);

    try parseAurInfoUpdates(gpa, &chunk, payload, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("yay", out.items[0].name);
    try std.testing.expectEqualStrings("12.0.0-1", out.items[0].old_version);
    try std.testing.expectEqualStrings("12.4.2-1", out.items[0].new_version);
    try std.testing.expect(out.items[0].out_of_date);
}
