//! Core domain model shared across CLI, search engines, updates, info, and RPC.
//! Field names and semantics mirror `src/model.rs` 1:1 for wire/JSON parity.
const std = @import("std");
const c_alpm = @import("c_alpm");

/// Search source filter shared across CLI, TUI, config, and library callers.
pub const Source = enum {
    aur,
    repo,
    flatpak,
    all,

    pub fn parse(s: []const u8) ?Source {
        if (std.ascii.eqlIgnoreCase(s, "aur")) return .aur;
        if (std.ascii.eqlIgnoreCase(s, "repo")) return .repo;
        if (std.ascii.eqlIgnoreCase(s, "flatpak")) return .flatpak;
        if (std.ascii.eqlIgnoreCase(s, "all")) return .all;
        return null;
    }

    pub fn asStr(self: Source) []const u8 {
        return @tagName(self);
    }
};

/// AUR RPC v5 `by=` search field.
pub const AurBy = enum {
    name,
    name_desc,
    maintainer,
    depends,
    makedepends,
    optdepends,
    checkdepends,

    pub fn parse(s: []const u8) ?AurBy {
        if (std.ascii.eqlIgnoreCase(s, "name")) return .name;
        if (std.ascii.eqlIgnoreCase(s, "name-desc")) return .name_desc;
        if (std.ascii.eqlIgnoreCase(s, "maintainer")) return .maintainer;
        if (std.ascii.eqlIgnoreCase(s, "depends")) return .depends;
        if (std.ascii.eqlIgnoreCase(s, "makedepends")) return .makedepends;
        if (std.ascii.eqlIgnoreCase(s, "optdepends")) return .optdepends;
        if (std.ascii.eqlIgnoreCase(s, "checkdepends")) return .checkdepends;
        return null;
    }

    pub fn asStr(self: AurBy) []const u8 {
        return switch (self) {
            .name => "name",
            .name_desc => "name-desc",
            .maintainer => "maintainer",
            .depends => "depends",
            .makedepends => "makedepends",
            .optdepends => "optdepends",
            .checkdepends => "checkdepends",
        };
    }
};

/// Result sort order shared across CLI (`--sort`) and library callers.
pub const SortOrder = enum {
    relevance,
    name,
    votes,
    popularity,
    version,

    pub fn parse(s: []const u8) ?SortOrder {
        if (std.ascii.eqlIgnoreCase(s, "relevance")) return .relevance;
        if (std.ascii.eqlIgnoreCase(s, "name")) return .name;
        if (std.ascii.eqlIgnoreCase(s, "votes")) return .votes;
        if (std.ascii.eqlIgnoreCase(s, "popularity")) return .popularity;
        if (std.ascii.eqlIgnoreCase(s, "version")) return .version;
        return null;
    }
};

pub const Badges = struct {
    items: [3][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const Badges) []const []const u8 {
        return self.items[0..self.len];
    }
};

/// Canonical package representation — JSON field names match `src/model.rs::Package` 1:1.
pub const Package = struct {
    name: []u8,
    version: []u8,
    description: ?[]u8 = null,
    repo: []u8,
    arch: ?[]u8 = null,
    url: ?[]u8 = null,
    installed: bool = false,
    votes: ?i32 = null,
    popularity: ?f64 = null,
    out_of_date: ?i64 = null,
    maintainer: ?[]u8 = null,
    /// Alias for `votes` kept for backwards compat with older JSON; always equals `votes`.
    num_votes: ?i32 = null,
    last_modified: ?i64 = null,
    depends: ?[][]u8 = null,
    optdepends: ?[][]u8 = null,
    required_by: ?[][]u8 = null,
    optional_for: ?[][]u8 = null,
    reason: ?[]u8 = null,
    orphan: bool = false,

    pub fn minimal(
        allocator: std.mem.Allocator,
        name: []const u8,
        version: []const u8,
        repo: []const u8,
    ) !Package {
        const dup_name = try allocator.dupe(u8, name);
        errdefer allocator.free(dup_name);
        const dup_ver = try allocator.dupe(u8, version);
        errdefer allocator.free(dup_ver);
        const dup_repo = try allocator.dupe(u8, repo);
        return .{
            .name = dup_name,
            .version = dup_ver,
            .repo = dup_repo,
        };
    }

    pub fn clone(self: Package, allocator: std.mem.Allocator) !Package {
        var out = try Package.minimal(allocator, self.name, self.version, self.repo);
        errdefer out.deinit(allocator);
        out.description = try dupeOptStr(allocator, self.description);
        out.arch = try dupeOptStr(allocator, self.arch);
        out.url = try dupeOptStr(allocator, self.url);
        out.installed = self.installed;
        out.votes = self.votes;
        out.popularity = self.popularity;
        out.out_of_date = self.out_of_date;
        out.maintainer = try dupeOptStr(allocator, self.maintainer);
        out.num_votes = self.num_votes;
        out.last_modified = self.last_modified;
        out.depends = try dupeOptStrList(allocator, self.depends);
        out.optdepends = try dupeOptStrList(allocator, self.optdepends);
        out.required_by = try dupeOptStrList(allocator, self.required_by);
        out.optional_for = try dupeOptStrList(allocator, self.optional_for);
        out.reason = try dupeOptStr(allocator, self.reason);
        out.orphan = self.orphan;
        return out;
    }

    pub fn deinit(self: *Package, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.version);
        if (self.description) |s| allocator.free(s);
        allocator.free(self.repo);
        if (self.arch) |s| allocator.free(s);
        if (self.url) |s| allocator.free(s);
        if (self.maintainer) |s| allocator.free(s);
        freeOptStrList(allocator, self.depends);
        freeOptStrList(allocator, self.optdepends);
        freeOptStrList(allocator, self.required_by);
        freeOptStrList(allocator, self.optional_for);
        if (self.reason) |s| allocator.free(s);
        self.* = undefined;
    }

    pub fn shortDesc(self: Package) []const u8 {
        return self.description orelse "-";
    }

    /// Safety badges for list UI: `[OOD]`, `[ORPHAN]`, `[UNMAINTAINED]`.
    pub fn badges(self: Package) Badges {
        var b: Badges = .{};
        if (self.out_of_date != null) {
            b.items[b.len] = "[OOD]";
            b.len += 1;
        }
        if (self.orphan) {
            b.items[b.len] = "[ORPHAN]";
            b.len += 1;
        }
        const no_maintainer = if (self.maintainer) |m|
            std.mem.trim(u8, m, " \t\r\n").len == 0
        else
            true;
        if (no_maintainer and std.mem.eql(u8, self.repo, "aur")) {
            b.items[b.len] = "[UNMAINTAINED]";
            b.len += 1;
        }
        return b;
    }
};

pub fn deinitPackages(allocator: std.mem.Allocator, pkgs: *std.ArrayList(Package)) void {
    for (pkgs.items) |*p| p.deinit(allocator);
    pkgs.deinit(allocator);
    pkgs.* = .empty;
}

fn dupeOptStr(allocator: std.mem.Allocator, opt: ?[]const u8) !?[]u8 {
    return if (opt) |s| try allocator.dupe(u8, s) else null;
}

fn dupeOptStrList(allocator: std.mem.Allocator, opt: ?[][]u8) !?[][]u8 {
    const list = opt orelse return null;
    var out = try allocator.alloc([]u8, list.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (list, 0..) |s, i| {
        out[i] = try allocator.dupe(u8, s);
        initialized = i + 1;
    }
    return out;
}

pub fn freeOptStrList(allocator: std.mem.Allocator, opt: ?[][]u8) void {
    const list = opt orelse return;
    for (list) |s| allocator.free(s);
    allocator.free(list);
}

/// Case-insensitive ASCII order with exact-byte tie-breaker (mirrors Rust `cmp_name`).
pub fn cmpNameOrder(a: []const u8, b: []const u8) std.math.Order {
    const min_len = @min(a.len, b.len);
    for (0..min_len) |i| {
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[i]);
        if (ca != cb) return std.math.order(ca, cb);
    }
    if (a.len != b.len) return std.math.order(a.len, b.len);
    return std.mem.order(u8, a, b);
}

/// Compare two version strings using `alpm_pkg_vercmp`.
pub fn vercmpSlice(a: []const u8, b: []const u8) std.math.Order {
    var buf_a: [256]u8 = undefined;
    var buf_b: [256]u8 = undefined;
    if (a.len < buf_a.len and b.len < buf_b.len) {
        @memcpy(buf_a[0..a.len], a);
        buf_a[a.len] = 0;
        @memcpy(buf_b[0..b.len], b);
        buf_b[b.len] = 0;
        const rc = c_alpm.alpm_pkg_vercmp(&buf_a, &buf_b);
        return if (rc < 0) .lt else if (rc > 0) .gt else .eq;
    }
    // Fallback for abnormally long (>255 byte) version strings
    return std.mem.order(u8, a, b);
}

fn finitePopularityOrNegInf(v: ?f64) f64 {
    const x = v orelse return -std.math.inf(f64);
    if (!std.math.isFinite(x)) return -std.math.inf(f64);
    return x;
}

/// Sort a package slice in place according to `order`.
/// Mirrors `src/model.rs::sort_packages` 1:1.
pub fn sortPackages(pkgs: []Package, order: SortOrder) void {
    switch (order) {
        .relevance => return,
        .name => std.mem.sort(Package, pkgs, {}, struct {
            fn lt(_: void, a: Package, b: Package) bool {
                return cmpNameOrder(a.name, b.name) == .lt;
            }
        }.lt),
        .votes => std.mem.sort(Package, pkgs, {}, struct {
            fn lt(_: void, a: Package, b: Package) bool {
                const av = a.votes orelse std.math.minInt(i32);
                const bv = b.votes orelse std.math.minInt(i32);
                if (av != bv) return av > bv;
                return cmpNameOrder(a.name, b.name) == .lt;
            }
        }.lt),
        .popularity => std.mem.sort(Package, pkgs, {}, struct {
            fn lt(_: void, a: Package, b: Package) bool {
                const ap = finitePopularityOrNegInf(a.popularity);
                const bp = finitePopularityOrNegInf(b.popularity);
                if (ap != bp) return ap > bp;
                return cmpNameOrder(a.name, b.name) == .lt;
            }
        }.lt),
        .version => std.mem.sort(Package, pkgs, {}, struct {
            fn lt(_: void, a: Package, b: Package) bool {
                const vo = vercmpSlice(b.version, a.version);
                if (vo != .eq) return vo == .lt;
                return cmpNameOrder(a.name, b.name) == .lt;
            }
        }.lt),
    }
}

test "badges cover OOD, ORPHAN, and UNMAINTAINED" {
    const gpa = std.testing.allocator;
    var p = try Package.minimal(gpa, "x", "1-1", "aur");
    defer p.deinit(gpa);

    {
        const b = p.badges();
        try std.testing.expectEqual(@as(usize, 1), b.len);
        try std.testing.expectEqualStrings("[UNMAINTAINED]", b.slice()[0]);
    }
    p.out_of_date = 1;
    p.orphan = true;
    p.maintainer = try gpa.dupe(u8, "bob");
    {
        const b = p.badges();
        try std.testing.expectEqual(@as(usize, 2), b.len);
        try std.testing.expectEqualStrings("[OOD]", b.slice()[0]);
        try std.testing.expectEqualStrings("[ORPHAN]", b.slice()[1]);
    }
}

test "sortPackages covers all orders and NaN/vercmp edge cases" {
    const gpa = std.testing.allocator;

    const mk = struct {
        fn call(alloc: std.mem.Allocator, name: []const u8, ver: []const u8, votes: ?i32, pop: ?f64) !Package {
            var p = try Package.minimal(alloc, name, ver, "aur");
            p.votes = votes;
            p.popularity = pop;
            return p;
        }
    }.call;

    const base_specs = .{
        .{ "zeta", "1.9-1", @as(?i32, 10), @as(?f64, 1.5) },
        .{ "Alpha", "1.10-1", @as(?i32, null), @as(?f64, std.math.nan(f64)) },
        .{ "beta", "2.0-1", @as(?i32, 100), @as(?f64, 0.0) },
        .{ "gamma", "1.10-1", @as(?i32, 0), @as(?f64, 4.2) },
    };

    const makeVec = struct {
        fn run(alloc: std.mem.Allocator) ![4]Package {
            var arr: [4]Package = undefined;
            inline for (base_specs, 0..) |spec, i| {
                arr[i] = try mk(alloc, spec[0], spec[1], spec[2], spec[3]);
            }
            return arr;
        }
    }.run;

    // Relevance preserves input order verbatim
    {
        var arr = try makeVec(gpa);
        defer for (&arr) |*p| p.deinit(gpa);
        sortPackages(&arr, .relevance);
        try std.testing.expectEqualStrings("zeta", arr[0].name);
        try std.testing.expectEqualStrings("Alpha", arr[1].name);
        try std.testing.expectEqualStrings("beta", arr[2].name);
        try std.testing.expectEqualStrings("gamma", arr[3].name);
    }

    // Name: case-insensitive ascending
    {
        var arr = try makeVec(gpa);
        defer for (&arr) |*p| p.deinit(gpa);
        sortPackages(&arr, .name);
        try std.testing.expectEqualStrings("Alpha", arr[0].name);
        try std.testing.expectEqualStrings("beta", arr[1].name);
        try std.testing.expectEqualStrings("gamma", arr[2].name);
        try std.testing.expectEqualStrings("zeta", arr[3].name);
    }

    // Votes: descending, 0 above null
    {
        var arr = try makeVec(gpa);
        defer for (&arr) |*p| p.deinit(gpa);
        sortPackages(&arr, .votes);
        try std.testing.expectEqualStrings("beta", arr[0].name);
        try std.testing.expectEqualStrings("zeta", arr[1].name);
        try std.testing.expectEqualStrings("gamma", arr[2].name);
        try std.testing.expectEqualStrings("Alpha", arr[3].name);
    }

    // Popularity: descending finite, NaN/null last
    {
        var arr = try makeVec(gpa);
        defer for (&arr) |*p| p.deinit(gpa);
        sortPackages(&arr, .popularity);
        try std.testing.expectEqualStrings("gamma", arr[0].name);
        try std.testing.expectEqualStrings("zeta", arr[1].name);
        try std.testing.expectEqualStrings("beta", arr[2].name);
        try std.testing.expectEqualStrings("Alpha", arr[3].name);
    }

    // Version: descending via alpm_pkg_vercmp (2.0 > 1.10 > 1.9), name tie-break
    {
        var arr = try makeVec(gpa);
        defer for (&arr) |*p| p.deinit(gpa);
        sortPackages(&arr, .version);
        try std.testing.expectEqualStrings("beta", arr[0].name);
        try std.testing.expectEqualStrings("Alpha", arr[1].name);
        try std.testing.expectEqualStrings("gamma", arr[2].name);
        try std.testing.expectEqualStrings("zeta", arr[3].name);
    }
}
