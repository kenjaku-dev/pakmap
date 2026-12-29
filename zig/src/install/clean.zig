//! Cache cleaning (`paccache`), AUR clone-cache pruning, launch-time maintenance,
//! and the golden-pinned `--clean --json` report contract.
//! Mirrors `src/install/clean.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("../config.zig");
const process = @import("../process.zig");
const safety_fs = @import("../safety/fs.zig");
const stats = @import("../stats.zig");

pub const CleanPreview = struct {
    files: usize = 0,
    bytes: u64 = 0,
    keep: u32 = 2,
};

pub const ClonePlan = struct {
    dirs: usize = 0,
    bytes: u64 = 0,
    days: u32 = 0,
};

/// Flattened preview section matching `src/install/clean.rs::CleanJsonPreview` (`#[serde(flatten)]`).
pub const CleanJsonPreview = struct {
    files: usize,
    bytes: u64,
    keep: u32,
    clones: ClonePlan,

    pub fn init(preview: CleanPreview, clones: ClonePlan) CleanJsonPreview {
        return .{
            .files = preview.files,
            .bytes = preview.bytes,
            .keep = preview.keep,
            .clones = clones,
        };
    }
};

/// One executed or planned clean stage. Every action always carries all 6 fields
/// (with `null` where not applicable) so JSON consumers see a stable schema.
pub const CleanAction = struct {
    op: []const u8,
    ok: bool,
    files: ?usize = null,
    bytes: ?u64 = null,
    dirs: ?usize = null,
    @"error": ?[]const u8 = null,
};

pub const CleanReport = struct {
    dry_run: bool,
    preview: CleanJsonPreview,
    actions: []const CleanAction,
};

pub const CleanError = error{
    ReadonlyEnabled,
    PaccacheNotFound,
    PaccacheTimeoutOrSpawnFailed,
    PaccacheFailed,
    PruneFailed,
    OutOfMemory,
};

/// Pure `paccache` arg builder after the binary name: `["-d"|"-r", "-k", "<keep.max(1)>", "--nocolor"]`.
pub fn cleanCommandArgs(allocator: std.mem.Allocator, keep: u32, dry_run: bool) ![4][]u8 {
    const op = try allocator.dupe(u8, if (dry_run) "-d" else "-r");
    errdefer allocator.free(op);
    const k_flag = try allocator.dupe(u8, "-k");
    errdefer allocator.free(k_flag);
    const k_val = try std.fmt.allocPrint(allocator, "{d}", .{@max(keep, 1)});
    errdefer allocator.free(k_val);
    const nocolor = try allocator.dupe(u8, "--nocolor");
    return .{ op, k_flag, k_val, nocolor };
}

pub fn freeCleanCommandArgs(allocator: std.mem.Allocator, args: [4][]u8) void {
    for (args) |a| allocator.free(a);
}

pub fn hasPaccache(
    allocator: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) bool {
    return process.hasTool(allocator, "paccache", environ_map);
}

/// Parse a `paccache` size token: `870.63 MiB`, `300 KiB`, `2.0 GiB`, `512 B`.
pub fn parseSizeToken(num: f64, unit: []const u8) ?u64 {
    if (!std.math.isFinite(num) or num < 0.0) return null;
    const mult: f64 = if (std.mem.eql(u8, unit, "B"))
        1.0
    else if (std.mem.eql(u8, unit, "KiB"))
        1024.0
    else if (std.mem.eql(u8, unit, "MiB"))
        1024.0 * 1024.0
    else if (std.mem.eql(u8, unit, "GiB"))
        1024.0 * 1024.0 * 1024.0
    else if (std.mem.eql(u8, unit, "TiB"))
        1024.0 * 1024.0 * 1024.0 * 1024.0
    else
        return null;
    const scaled = num * mult;
    if (!std.math.isFinite(scaled) or scaled < 0.0 or scaled >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) {
        return null;
    }
    return @intFromFloat(scaled);
}

/// Parse `paccache -d -v` output. Pure & defensive: never errors or panics on drift.
pub fn parseDryrun(output: []const u8, keep: u32) CleanPreview {
    var files: usize = 0;
    var bytes: u64 = 0;
    var in_list = false;

    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, t, "==> Candidate packages:")) {
            in_list = true;
            continue;
        }
        if (std.mem.startsWith(u8, t, "==> finished dry run:")) {
            in_list = false;
            const marker = "disk space saved:";
            if (std.mem.indexOf(u8, t, marker)) |idx| {
                const after = std.mem.trimEnd(u8, std.mem.trim(u8, t[idx + marker.len ..], " \t"), ")");
                var parts = std.mem.tokenizeAny(u8, after, " \t");
                if (parts.next()) |num_tok| {
                    if (parts.next()) |unit_tok| {
                        var norm_buf: [64]u8 = undefined;
                        if (num_tok.len <= norm_buf.len) {
                            for (num_tok, 0..) |ch, i| {
                                norm_buf[i] = if (ch == ',') '.' else ch;
                            }
                            if (std.fmt.parseFloat(f64, norm_buf[0..num_tok.len])) |num| {
                                if (parseSizeToken(num, unit_tok)) |b| {
                                    bytes = b;
                                }
                            } else |_| {}
                        }
                    }
                }
            }
            continue;
        }
        if (in_list and t.len > 0 and !std.mem.startsWith(u8, t, "==>")) {
            files += 1;
        }
    }
    return .{ .files = files, .bytes = bytes, .keep = keep };
}

/// Live preview via bounded `paccache -d -kN --nocolor -v`.
pub fn previewClean(
    allocator: std.mem.Allocator,
    io: Io,
    keep: u32,
    environ_map: ?*const std.process.Environ.Map,
) CleanError!CleanPreview {
    if (!hasPaccache(allocator, environ_map)) return error.PaccacheNotFound;

    const args = try cleanCommandArgs(allocator, keep, true);
    defer freeCleanCommandArgs(allocator, args);

    const argv = [_][]const u8{ "paccache", args[0], args[1], args[2], args[3], "-v" };
    var out = process.outputBounded(allocator, io, &argv, process.network_timeout_ms) orelse
        return error.PaccacheTimeoutOrSpawnFailed;
    defer out.deinit(allocator);

    return parseDryrun(out.stdout, @max(keep, 1));
}

/// Real clean via `sudo [-n] paccache -r -kN --nocolor` inheriting stdio.
pub fn runClean(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    keep: u32,
    environ_map: ?*const std.process.Environ.Map,
) CleanError!void {
    if (cfg.isReadonly()) return error.ReadonlyEnabled;
    if (!hasPaccache(allocator, environ_map)) return error.PaccacheNotFound;

    const args = try cleanCommandArgs(allocator, keep, false);
    defer freeCleanCommandArgs(allocator, args);

    var argv_buf: [7][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "sudo";
    argc += 1;
    if (cfg.cleanNoconfirm(environ_map)) {
        argv_buf[argc] = "-n";
        argc += 1;
    }
    argv_buf[argc] = "paccache";
    argc += 1;
    for (args) |a| {
        argv_buf[argc] = a;
        argc += 1;
    }

    const st = process.runInteractive(io, argv_buf[0..argc], null) catch
        return error.PaccacheTimeoutOrSpawnFailed;
    if (!st.success()) return error.PaccacheFailed;
}

/// AUR package-name shape: lowercase alnum lead (never `.`), then lowercase alnum + `. _ + -`.
pub fn isAurPkgName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!isAurChar(name[0]) or name[0] == '.') return false;
    for (name[1..]) |c| {
        if (!isAurChar(c)) return false;
    }
    return true;
}

fn isAurChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= '0' and c <= '9') or
        c == '.' or c == '_' or c == '+' or c == '-';
}

const StaleClone = struct {
    name: []u8,
    bytes: u64,
};

fn lstatStatx(allocator: std.mem.Allocator, path: []const u8) ?linux.Statx {
    const pz = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(pz);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .MTIME = true };
    const rc = linux.statx(linux.AT.FDCWD, pz.ptr, linux.AT.SYMLINK_NOFOLLOW, mask, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return st;
}

fn nowUnixSecs(io: Io) u64 {
    const ns = Io.Clock.real.now(io).nanoseconds;
    if (ns <= 0) return 0;
    return @intCast(@divFloor(ns, std.time.ns_per_s));
}

fn scanDetail(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
    out_stale: *std.ArrayList(StaleClone),
) ?[]u8 {
    const base = safety_fs.resolveCacheBase(allocator, cfg.behavior.cache_dir, environ_map) catch return null;
    const days = cfg.behavior.clean_clones_days;
    if (days == 0) return base;

    var dir = Io.Dir.openDirAbsolute(io, base, .{ .iterate = true }) catch return base;
    defer dir.close(io);

    const now_s = nowUnixSecs(io);
    const threshold_s: u64 = @as(u64, days) * 86_400;

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (!isAurPkgName(entry.name)) continue;
        const full = std.fs.path.join(allocator, &.{ base, entry.name }) catch continue;
        defer allocator.free(full);

        const st = lstatStatx(allocator, full) orelse continue;
        if (linux.S.ISLNK(st.mode) or !linux.S.ISDIR(st.mode)) continue;

        const mtime_s: u64 = if (st.mtime.sec > 0) @intCast(st.mtime.sec) else 0;
        const age_s: u64 = if (now_s >= mtime_s) now_s - mtime_s else 0;
        if (age_s < threshold_s) continue;

        const dup_name = allocator.dupe(u8, entry.name) catch continue;
        const sz = stats.dirSizeRecursive(allocator, io, full, 0);
        out_stale.append(allocator, .{ .name = dup_name, .bytes = sz }) catch {
            allocator.free(dup_name);
            continue;
        };
    }
    return base;
}

/// Preview scan: count & bytes of AUR clone dirs older than `behavior.clean_clones_days`.
pub fn scanStaleClones(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) ClonePlan {
    var stale: std.ArrayList(StaleClone) = .empty;
    defer {
        for (stale.items) |s| allocator.free(s.name);
        stale.deinit(allocator);
    }
    if (scanDetail(allocator, io, cfg, environ_map, &stale)) |base| {
        allocator.free(base);
    }
    var total: u64 = 0;
    for (stale.items) |s| total +|= s.bytes;
    return .{
        .dirs = stale.items.len,
        .bytes = total,
        .days = cfg.behavior.clean_clones_days,
    };
}

/// Remove a directory tree without following symlinks.
fn removeDirTreeNoFollow(allocator: std.mem.Allocator, io: Io, path: []const u8) bool {
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return false;
    var ok = true;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const sub = std.fs.path.join(allocator, &.{ path, entry.name }) catch {
            ok = false;
            continue;
        };
        defer allocator.free(sub);
        const st = lstatStatx(allocator, sub) orelse continue;
        if (linux.S.ISDIR(st.mode) and !linux.S.ISLNK(st.mode)) {
            if (!removeDirTreeNoFollow(allocator, io, sub)) ok = false;
        } else {
            const sub_z = allocator.dupeSentinel(u8, sub, 0) catch {
                ok = false;
                continue;
            };
            defer allocator.free(sub_z);
            if (linux.errno(linux.unlink(sub_z.ptr)) != .SUCCESS) ok = false;
        }
    }
    dir.close(io);
    const pz = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(pz);
    if (linux.errno(linux.rmdir(pz.ptr)) != .SUCCESS) ok = false;
    return ok;
}

/// Remove stale AUR clone dirs (user-owned, never sudo). Re-verifies lstat at delete time.
pub fn pruneStaleClones(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) CleanError!ClonePlan {
    if (cfg.isReadonly()) return error.ReadonlyEnabled;

    var stale: std.ArrayList(StaleClone) = .empty;
    defer {
        for (stale.items) |s| allocator.free(s.name);
        stale.deinit(allocator);
    }
    const base = scanDetail(allocator, io, cfg, environ_map, &stale) orelse
        return .{ .days = cfg.behavior.clean_clones_days };
    defer allocator.free(base);

    var removed: ClonePlan = .{ .days = cfg.behavior.clean_clones_days };
    for (stale.items) |c| {
        const full = try std.fs.path.join(allocator, &.{ base, c.name });
        defer allocator.free(full);

        const st = lstatStatx(allocator, full) orelse continue;
        if (linux.S.ISLNK(st.mode) or !linux.S.ISDIR(st.mode)) continue;

        if (!removeDirTreeNoFollow(allocator, io, full)) return error.PruneFailed;
        removed.dirs += 1;
        removed.bytes +|= c.bytes;
    }
    return removed;
}

// ---- Launch-time maintenance ----------------------------------------------

fn getEnvVal(environ_map: ?*const std.process.Environ.Map, key: [:0]const u8) ?[]const u8 {
    if (environ_map) |env| return env.get(key);
    const raw = std.c.getenv(key.ptr) orelse return null;
    return std.mem.span(raw);
}

fn resolveDataDir(
    allocator: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) ?[]u8 {
    if (getEnvVal(environ_map, "XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0) return allocator.dupe(u8, xdg) catch null;
    }
    if (getEnvVal(environ_map, "HOME")) |home| {
        if (home.len > 0) return std.fs.path.join(allocator, &.{ home, ".local", "share" }) catch null;
    }
    return null;
}

/// Launch-time maintenance entry point for TUI/GUI boot. Returns owned status note or null.
pub fn launchMaintenance(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) ?[]u8 {
    const dir = resolveDataDir(allocator, environ_map) orelse return null;
    defer allocator.free(dir);
    return launchMaintenanceIn(allocator, io, cfg, dir, environ_map);
}

/// Hermetic explicit-data-dir seam: stamp lives at `<data_dir>/pakmap/last-clone-prune.stamp`.
pub fn launchMaintenanceIn(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    data_dir: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) ?[]u8 {
    const stamp = std.fs.path.join(allocator, &.{ data_dir, "pakmap", "last-clone-prune.stamp" }) catch return null;
    defer allocator.free(stamp);
    return launchMaintenanceStamp(allocator, io, cfg, stamp, nowUnixSecs(io), environ_map);
}

/// Offline-testable core with injected stamp path + clock.
pub fn launchMaintenanceStamp(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    stamp_path: []const u8,
    now_s: u64,
    environ_map: ?*const std.process.Environ.Map,
) ?[]u8 {
    if (cfg.behavior.clean_interval_secs == 0 or cfg.behavior.clean_clones_days == 0) {
        return null;
    }
    if (!maintenanceDue(cfg.behavior.clean_interval_secs, readStamp(allocator, io, stamp_path), now_s)) {
        return null;
    }
    const plan = pruneStaleClones(allocator, io, cfg, environ_map) catch return null;
    writeStamp(allocator, io, stamp_path, now_s);
    if (plan.dirs == 0) return null;

    const size_s = stats.humanBytes(allocator, plan.bytes) catch return null;
    defer allocator.free(size_s);
    return std.fmt.allocPrint(allocator, "Pruned {d} AUR clone dirs ({s})", .{ plan.dirs, size_s }) catch null;
}

fn maintenanceDue(secs: u64, last: ?u64, now_s: u64) bool {
    const prev = last orelse return true;
    return (if (now_s >= prev) now_s - prev else 0) >= secs;
}

fn readStamp(allocator: std.mem.Allocator, io: Io, path: []const u8) ?u64 {
    const raw = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64)) catch return null;
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.fmt.parseInt(u64, trimmed, 10) catch null;
}

fn writeStamp(allocator: std.mem.Allocator, io: Io, path: []const u8, now_s: u64) void {
    const text = std.fmt.allocPrint(allocator, "{d}\n", .{now_s}) catch return;
    defer allocator.free(text);
    safety_fs.atomicWrite(allocator, io, path, text) catch {};
}

// ---- Unit tests -----------------------------------------------------------

fn backdateDir(allocator: std.mem.Allocator, path: []const u8, seconds_ago: i64) !void {
    const pz = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(pz);
    const now_s: i64 = @intCast(nowUnixSecs(std.testing.io));
    const target: isize = @intCast(@max(now_s - seconds_ago, 1));
    const times = [2]linux.timespec{
        .{ .sec = target, .nsec = 0 },
        .{ .sec = target, .nsec = 0 },
    };
    const rc = linux.utimensat(linux.AT.FDCWD, pz.ptr, &times, linux.AT.SYMLINK_NOFOLLOW);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
}

fn makeTestDir(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    const pid = std.c.getpid();
    const ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(std.testing.io).nanoseconds));
    const p = try std.fmt.allocPrint(allocator, "/tmp/pakmap-clean-test-{s}-{d}-{d}", .{ tag, pid, ns });
    try safety_fs.createPrivateDir(allocator, p);
    return p;
}

fn touchClone(allocator: std.mem.Allocator, io: Io, base: []const u8, name: []const u8, old: bool) !void {
    const dir = try std.fs.path.join(allocator, &.{ base, name });
    defer allocator.free(dir);
    try safety_fs.createPrivateDir(allocator, dir);
    const payload = try std.fs.path.join(allocator, &.{ dir, "payload.bin" });
    defer allocator.free(payload);
    const data: [512]u8 = @splat(7);
    try safety_fs.atomicWrite(allocator, io, payload, &data);
    if (old) try backdateDir(allocator, dir, 90 * 86_400);
}

test "cleanCommandArgs, parseSizeToken, and parseDryrun match Rust" {
    const gpa = std.testing.allocator;
    const a_dry = try cleanCommandArgs(gpa, 2, true);
    defer freeCleanCommandArgs(gpa, a_dry);
    try std.testing.expectEqualStrings("-d", a_dry[0]);
    try std.testing.expectEqualStrings("-k", a_dry[1]);
    try std.testing.expectEqualStrings("2", a_dry[2]);
    try std.testing.expectEqualStrings("--nocolor", a_dry[3]);

    const a_zero = try cleanCommandArgs(gpa, 0, false);
    defer freeCleanCommandArgs(gpa, a_zero);
    try std.testing.expectEqualStrings("-r", a_zero[0]);
    try std.testing.expectEqualStrings("1", a_zero[2]);

    try std.testing.expectEqual(@as(?u64, 512), parseSizeToken(512.0, "B"));
    try std.testing.expectEqual(@as(?u64, 2 * 1024 * 1024 * 1024), parseSizeToken(2.0, "GiB"));
    try std.testing.expect(parseSizeToken(std.math.nan(f64), "MiB") == null);
    try std.testing.expect(parseSizeToken(-1.0, "MiB") == null);
    try std.testing.expect(parseSizeToken(1.0, "XB") == null);

    const out =
        \\==> Candidate packages:
        \\a-1.pkg.tar.zst
        \\a-1.pkg.tar.zst.sig
        \\b-2.pkg.tar.zst
        \\==> finished dry run: 3 candidates (disk space saved: 51.03 MiB)
        \\
    ;
    const p = parseDryrun(out, 2);
    try std.testing.expectEqual(@as(usize, 3), p.files);
    try std.testing.expectEqual(@as(u32, 2), p.keep);
    try std.testing.expect(p.bytes > 50 * 1024 * 1024 and p.bytes < 52 * 1024 * 1024);

    const empty = parseDryrun("==> finished dry run: 0 candidates (disk space saved: 0 B)\n", 2);
    try std.testing.expectEqual(@as(usize, 0), empty.files);
    try std.testing.expectEqual(@as(u64, 0), empty.bytes);

    const garbage = parseDryrun("garbage\n==> weird (disk space saved: lots)\n", 2);
    try std.testing.expectEqual(@as(usize, 0), garbage.files);
    try std.testing.expectEqual(@as(u64, 0), garbage.bytes);
}

test "isAurPkgName accepts only AUR shapes" {
    for ([_][]const u8{ "yay", "python-requests", "0ad", "pkg.name", "pkg_name", "pkg+name" }) |ok| {
        try std.testing.expect(isAurPkgName(ok));
    }
    for ([_][]const u8{ "", ".", "..", ".hidden", "Upper", "a/b", "a b" }) |bad| {
        try std.testing.expect(!isAurPkgName(bad));
    }
}

test "CleanReport JSON shape is golden-pinned 1:1 with Rust" {
    const gpa = std.testing.allocator;
    const actions = [_]CleanAction{
        .{ .op = "paccache", .ok = true, .files = 2, .bytes = 307_712 },
        .{ .op = "clone_prune", .ok = true, .bytes = 7, .dirs = 1 },
    };
    const report: CleanReport = .{
        .dry_run = true,
        .preview = CleanJsonPreview.init(
            .{ .files = 2, .bytes = 307_712, .keep = 3 },
            .{ .dirs = 1, .bytes = 7, .days = 30 },
        ),
        .actions = &actions,
    };

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.json.Stringify.value(report, .{ .whitespace = .indent_2 }, &out.writer);

    const expected =
        \\{
        \\  "dry_run": true,
        \\  "preview": {
        \\    "files": 2,
        \\    "bytes": 307712,
        \\    "keep": 3,
        \\    "clones": {
        \\      "dirs": 1,
        \\      "bytes": 7,
        \\      "days": 30
        \\    }
        \\  },
        \\  "actions": [
        \\    {
        \\      "op": "paccache",
        \\      "ok": true,
        \\      "files": 2,
        \\      "bytes": 307712,
        \\      "dirs": null,
        \\      "error": null
        \\    },
        \\    {
        \\      "op": "clone_prune",
        \\      "ok": true,
        \\      "files": null,
        \\      "bytes": 7,
        \\      "dirs": 1,
        \\      "error": null
        \\    }
        \\  ]
        \\}
    ;
    try std.testing.expectEqualStrings(expected, out.written());
}

test "scanStaleClones, pruneStaleClones, and launchMaintenanceStamp match Rust" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const root = try makeTestDir(gpa, "clones");
    defer {
        _ = removeDirTreeNoFollow(gpa, io, root);
        gpa.free(root);
    }

    try touchClone(gpa, io, root, "old-clone", true);
    try touchClone(gpa, io, root, "fresh-clone", false);
    const news_file = try std.fs.path.join(gpa, &.{ root, "arch-news.json" });
    defer gpa.free(news_file);
    try safety_fs.atomicWrite(gpa, io, news_file, "{}");

    const hidden_dir = try std.fs.path.join(gpa, &.{ root, ".weird" });
    defer gpa.free(hidden_dir);
    try safety_fs.createPrivateDir(gpa, hidden_dir);

    const upper_dir = try std.fs.path.join(gpa, &.{ root, "Upper" });
    defer gpa.free(upper_dir);
    try safety_fs.createPrivateDir(gpa, upper_dir);

    const link_path = try std.fs.path.join(gpa, &.{ root, "linked" });
    defer gpa.free(link_path);
    const old_path = try std.fs.path.join(gpa, &.{ root, "old-clone" });
    defer gpa.free(old_path);
    const lz = try gpa.dupeSentinel(u8, link_path, 0);
    defer gpa.free(lz);
    const oz = try gpa.dupeSentinel(u8, old_path, 0);
    defer gpa.free(oz);
    _ = linux.symlink(oz.ptr, lz.ptr);

    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);
    cfg.behavior.cache_dir = try gpa.dupe(u8, root);
    cfg.behavior.clean_clones_days = 30;

    // Scan finds only old-clone
    const scanned = scanStaleClones(gpa, io, cfg, null);
    try std.testing.expectEqual(@as(usize, 1), scanned.dirs);
    try std.testing.expectEqual(@as(u32, 30), scanned.days);
    try std.testing.expectEqual(@as(u64, 512), scanned.bytes);

    // Zero days = disabled
    cfg.behavior.clean_clones_days = 0;
    try std.testing.expectEqual(@as(usize, 0), scanStaleClones(gpa, io, cfg, null).dirs);
    cfg.behavior.clean_clones_days = 30;

    // Readonly refused
    cfg.behavior.readonly = true;
    try std.testing.expectError(error.ReadonlyEnabled, pruneStaleClones(gpa, io, cfg, null));
    cfg.behavior.readonly = false;

    // Launch maintenance: disabled when interval == 0
    const stamp = try std.fs.path.join(gpa, &.{ root, "prune.stamp" });
    defer gpa.free(stamp);
    try std.testing.expect(launchMaintenanceStamp(gpa, io, cfg, stamp, 1_000_000, null) == null);

    // Fresh stamp skips prune
    cfg.behavior.clean_interval_secs = 3600;
    try safety_fs.atomicWrite(gpa, io, stamp, "999400\n");
    try std.testing.expect(launchMaintenanceStamp(gpa, io, cfg, stamp, 1_000_000, null) == null);

    // Due stamp prunes and updates stamp
    try safety_fs.atomicWrite(gpa, io, stamp, "996399\n");
    const note = launchMaintenanceStamp(gpa, io, cfg, stamp, 1_000_000, null).?;
    defer gpa.free(note);
    try std.testing.expectEqualStrings("Pruned 1 AUR clone dirs (512 B)", note);
    try std.testing.expectEqual(@as(?u64, 1_000_000), readStamp(gpa, io, stamp));

    // Idempotent second prune removes 0
    const p2 = try pruneStaleClones(gpa, io, cfg, null);
    try std.testing.expectEqual(@as(usize, 0), p2.dirs);
}
