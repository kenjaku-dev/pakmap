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

fn foldCodepoint(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    // Latin-1 Supplement uppercase (À-Ö, Ø-Þ)
    if ((cp >= 0x00C0 and cp <= 0x00D6) or (cp >= 0x00D8 and cp <= 0x00DE)) return cp + 32;
    // Cyrillic uppercase (А-Я)
    if (cp >= 0x0410 and cp <= 0x042F) return cp + 32;
    // Greek uppercase (Α-Ρ, Σ-Ω)
    if ((cp >= 0x0391 and cp <= 0x03A1) or (cp >= 0x03A3 and cp <= 0x03A9)) return cp + 32;
    return cp;
}

pub fn containsCi(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    // Fast ASCII path when needle is pure ASCII
    var ascii_needle = true;
    for (needle) |b| {
        if (b >= 0x80) {
            ascii_needle = false;
            break;
        }
    }
    if (ascii_needle) {
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    // UTF-8 codepoint case-folding path (Latin-1/Cyrillic/Greek/CJK/Arabic)
    var n_cps: [128]u21 = undefined;
    var n_len: usize = 0;
    const n_view = std.unicode.Utf8View.init(needle) catch return std.mem.indexOf(u8, haystack, needle) != null;
    var n_it = n_view.iterator();
    while (n_it.nextCodepoint()) |cp| {
        if (n_len >= n_cps.len) return std.mem.indexOf(u8, haystack, needle) != null;
        n_cps[n_len] = foldCodepoint(cp);
        n_len += 1;
    }
    if (n_len == 0) return true;

    const h_view = std.unicode.Utf8View.init(haystack) catch return std.mem.indexOf(u8, haystack, needle) != null;
    var h_it = h_view.iterator();
    var pos: usize = 0;
    while (h_it.nextCodepointSlice()) |slice| {
        const first_cp = foldCodepoint(std.unicode.utf8Decode(slice) catch 0);
        if (first_cp == n_cps[0]) {
            var sub_it = (std.unicode.Utf8View.init(haystack[pos..]) catch break).iterator();
            var k: usize = 0;
            while (k < n_len) : (k += 1) {
                const hcp = sub_it.nextCodepoint() orelse break;
                if (foldCodepoint(hcp) != n_cps[k]) break;
            }
            if (k == n_len) return true;
        }
        pos += slice.len;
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
            var buf_a: [512]u8 = undefined;
            var buf_b: [512]u8 = undefined;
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

    // Phase 3: Unicode case-folding (Latin-1 / Cyrillic) & CJK/Arabic match
    try std.testing.expect(containsCi("Über-tool", "über"));
    try std.testing.expect(containsCi("Пакет-1", "пакет"));
    try std.testing.expect(containsCi("حزمة-اختبار", "اختبار"));
}
