//! View lens and sort ring (`SortCycle`) for the TUI results list.
//! Pure projection contract (D2): `App.packages` is never mutated or reordered;
//! the lens returns sorted/filtered indices into `packages`.
//! Mirrors `src/tui/lens.rs` 1:1.
const std = @import("std");
const c = @import("c_alpm");
const model = @import("../model.zig");

pub const SortCycle = enum(u8) {
    arrival,
    name_asc,
    repo_asc,
    version_desc,
    votes_desc,

    pub fn next(self: SortCycle) SortCycle {
        return switch (self) {
            .arrival => .name_asc,
            .name_asc => .repo_asc,
            .repo_asc => .version_desc,
            .version_desc => .votes_desc,
            .votes_desc => .arrival,
        };
    }

    pub fn fromSortOrder(order: model.SortOrder) SortCycle {
        return switch (order) {
            .relevance => .arrival,
            .name => .name_asc,
            .version => .version_desc,
            .votes, .popularity => .votes_desc,
        };
    }
};

fn containsCi(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn cmpAsciiLower(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca != cb) return std.math.order(ca, cb);
    }
    if (a.len != b.len) return std.math.order(a.len, b.len);
    return std.mem.order(u8, a, b);
}

const SortCtx = struct {
    pkgs: []const model.Package,
    cycle: SortCycle,
};

fn lessThan(ctx: SortCtx, l: usize, r: usize) bool {
    const a = ctx.pkgs[l];
    const b = ctx.pkgs[r];
    return switch (ctx.cycle) {
        .arrival => l < r,
        .name_asc => cmpAsciiLower(a.name, b.name) == .lt,
        .repo_asc => blk: {
            const rc = cmpAsciiLower(a.repo, b.repo);
            if (rc != .eq) break :blk rc == .lt;
            break :blk cmpAsciiLower(a.name, b.name) == .lt;
        },
        .version_desc => blk: {
            var buf_a: [128]u8 = undefined;
            var buf_b: [128]u8 = undefined;
            const vc: c_int = if (a.version.len < buf_a.len and b.version.len < buf_b.len) vblk: {
                @memcpy(buf_a[0..a.version.len], a.version);
                buf_a[a.version.len] = 0;
                @memcpy(buf_b[0..b.version.len], b.version);
                buf_b[b.version.len] = 0;
                break :vblk c.alpm_pkg_vercmp(@ptrCast(&buf_b), @ptrCast(&buf_a));
            } else switch (std.mem.order(u8, b.version, a.version)) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            };
            if (vc != 0) break :blk vc < 0;
            break :blk cmpAsciiLower(a.name, b.name) == .lt;
        },
        .votes_desc => blk: {
            const va = a.votes orelse std.math.minInt(i32);
            const vb = b.votes orelse std.math.minInt(i32);
            if (vb != va) break :blk vb < va;
            break :blk cmpAsciiLower(a.name, b.name) == .lt;
        },
    };
}

/// Compute projected indices into `pkgs` after applying `filter` and `sort`.
pub fn computeViewIndices(
    allocator: std.mem.Allocator,
    pkgs: []const model.Package,
    filter: ?[]const u8,
    sort: SortCycle,
) !std.ArrayList(usize) {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(allocator);

    for (pkgs, 0..) |p, i| {
        if (filter) |needle| {
            if (needle.len > 0 and !containsCi(p.name, needle)) continue;
        }
        try out.append(allocator, i);
    }

    if (sort != .arrival and out.items.len > 1) {
        std.mem.sort(usize, out.items, SortCtx{ .pkgs = pkgs, .cycle = sort }, lessThan);
    }
    return out;
}

test "computeViewIndices filters and sorts without mutating source packages" {
    const gpa = std.testing.allocator;
    var p1 = try model.Package.minimal(gpa, "zlib", "1.9-1", "core");
    defer p1.deinit(gpa);
    var p2 = try model.Package.minimal(gpa, "alpha", "1.10-1", "extra");
    defer p2.deinit(gpa);
    var p3 = try model.Package.minimal(gpa, "beta-aur", "1.0-1", "aur");
    defer p3.deinit(gpa);
    p3.votes = 500;

    const pkgs = [_]model.Package{ p1, p2, p3 };

    var by_name = try computeViewIndices(gpa, &pkgs, null, .name_asc);
    defer by_name.deinit(gpa);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, by_name.items);

    var by_ver = try computeViewIndices(gpa, &pkgs, null, .version_desc);
    defer by_ver.deinit(gpa);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0, 2 }, by_ver.items);

    var filtered = try computeViewIndices(gpa, &pkgs, "AU", .arrival);
    defer filtered.deinit(gpa);
    try std.testing.expectEqualSlices(usize, &.{2}, filtered.items);
}
