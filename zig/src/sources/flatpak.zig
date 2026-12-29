//! Flatpak backend: list installed (JSON + TSV fallback), direct local AppStream
//! XML search (fast path) + bounded `flatpak search --json` fallback, install/remove/
//! update/unused-cleanup without sudo, 4-way parallel update probes, and TTL memos.
//! Mirrors `src/sources/flatpak.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const model = @import("../model.zig");
const process = @import("../process.zig");
const regex = @import("../regex.zig");
const timing = @import("../timing.zig");
const updates = @import("../updates.zig");

/// Single owner of the missing-binary hint (mirrors `flatpak_missing_bail` drift-pin).
pub const flatpak_missing_msg: []const u8 = "flatpak not found — install flatpak to manage flatpak apps";

pub const max_appstream_bytes: u64 = 256 * 1024 * 1024;
const list_memo_ttl_secs: i64 = 60;
const updates_memo_ttl_secs: i64 = 300;

pub const FlatpakError = error{
    FlatpakNotFound,
    InvalidAppId,
    ReadonlyEnabled,
    RemoteNotFound,
    NotInstalled,
    InvalidRegex,
    CommandFailed,
    SpawnFailed,
    OutOfMemory,
};

const FlatpakListRow = struct {
    application_id: ?[]const u8 = null,
    version: ?[]const u8 = null,
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    arch: ?[]const u8 = null,
};

const FlatpakSearchRow = struct {
    application_id: ?[]const u8 = null,
    version: ?[]const u8 = null,
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    remotes: ?[]const u8 = null,
};

// ---- Process-level TTL memos (freed cleanly on overwrite & invalidate) -----

var list_memo_mu: Io.Mutex = .init;
var list_memo_at_ns: ?i96 = null;
var list_memo_items: std.ArrayList(model.Package) = .empty;

var updates_memo_mu: Io.Mutex = .init;
var updates_memo_at_ns: ?i96 = null;
var updates_memo_items: std.ArrayList(updates.PkgUpdate) = .empty;

const memo_alloc = std.heap.c_allocator;

fn clonePackages(allocator: std.mem.Allocator, src: []const model.Package) !std.ArrayList(model.Package) {
    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);
    try out.ensureTotalCapacity(allocator, src.len);
    for (src) |p| try out.append(allocator, try p.clone(allocator));
    return out;
}

fn cloneUpdate(allocator: std.mem.Allocator, u: updates.PkgUpdate) !updates.PkgUpdate {
    const name = try allocator.dupe(u8, u.name);
    errdefer allocator.free(name);
    const old_v = try allocator.dupe(u8, u.old_version);
    errdefer allocator.free(old_v);
    const new_v = try allocator.dupe(u8, u.new_version);
    errdefer allocator.free(new_v);
    const repo = try allocator.dupe(u8, u.repo);
    return .{
        .name = name,
        .old_version = old_v,
        .new_version = new_v,
        .repo = repo,
        .out_of_date = u.out_of_date,
    };
}

fn cloneUpdates(allocator: std.mem.Allocator, src: []const updates.PkgUpdate) !std.ArrayList(updates.PkgUpdate) {
    var out: std.ArrayList(updates.PkgUpdate) = .empty;
    errdefer updates.deinitUpdates(allocator, &out);
    try out.ensureTotalCapacity(allocator, src.len);
    for (src) |u| try out.append(allocator, try cloneUpdate(allocator, u));
    return out;
}

pub fn invalidateFlatpakListMemo(io: Io) void {
    list_memo_mu.lockUncancelable(io);
    defer list_memo_mu.unlock(io);
    model.deinitPackages(memo_alloc, &list_memo_items);
    list_memo_items = .empty;
    list_memo_at_ns = null;
}

pub fn invalidateFlatpakMemo(io: Io) void {
    updates_memo_mu.lockUncancelable(io);
    defer updates_memo_mu.unlock(io);
    updates.deinitUpdates(memo_alloc, &updates_memo_items);
    updates_memo_items = .empty;
    updates_memo_at_ns = null;
}

fn listMemoGet(allocator: std.mem.Allocator, io: Io) !?std.ArrayList(model.Package) {
    list_memo_mu.lockUncancelable(io);
    defer list_memo_mu.unlock(io);
    const at = list_memo_at_ns orelse return null;
    const elapsed_s = @divFloor(Io.Clock.awake.now(io).nanoseconds - at, std.time.ns_per_s);
    if (elapsed_s >= 0 and elapsed_s < list_memo_ttl_secs) {
        return try clonePackages(allocator, list_memo_items.items);
    }
    return null;
}

fn listMemoStore(io: Io, fresh: []const model.Package) void {
    const cloned = clonePackages(memo_alloc, fresh) catch return;
    list_memo_mu.lockUncancelable(io);
    defer list_memo_mu.unlock(io);
    model.deinitPackages(memo_alloc, &list_memo_items);
    list_memo_items = cloned;
    list_memo_at_ns = Io.Clock.awake.now(io).nanoseconds;
}

fn updatesMemoGet(allocator: std.mem.Allocator, io: Io) !?std.ArrayList(updates.PkgUpdate) {
    updates_memo_mu.lockUncancelable(io);
    defer updates_memo_mu.unlock(io);
    const at = updates_memo_at_ns orelse return null;
    const elapsed_s = @divFloor(Io.Clock.awake.now(io).nanoseconds - at, std.time.ns_per_s);
    if (elapsed_s >= 0 and elapsed_s < updates_memo_ttl_secs) {
        return try cloneUpdates(allocator, updates_memo_items.items);
    }
    return null;
}

fn updatesMemoStore(io: Io, fresh: []const updates.PkgUpdate) void {
    const cloned = cloneUpdates(memo_alloc, fresh) catch return;
    updates_memo_mu.lockUncancelable(io);
    defer updates_memo_mu.unlock(io);
    updates.deinitUpdates(memo_alloc, &updates_memo_items);
    updates_memo_items = cloned;
    updates_memo_at_ns = Io.Clock.awake.now(io).nanoseconds;
}

// ---- Tool & remote probing -------------------------------------------------

pub fn hasFlatpak(
    allocator: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) bool {
    return process.hasTool(allocator, "flatpak", environ_map);
}

fn runFlatpak(
    allocator: std.mem.Allocator,
    io: Io,
    args: []const []const u8,
    timeout_ms: u64,
) ?[]u8 {
    var argv_buf: [8][]const u8 = undefined;
    if (args.len + 1 > argv_buf.len) return null;
    argv_buf[0] = "flatpak";
    for (args, 0..) |a, i| argv_buf[i + 1] = a;

    var out = process.outputBounded(allocator, io, argv_buf[0 .. args.len + 1], timeout_ms) orelse return null;
    defer out.deinit(allocator);
    if (!out.status.success()) return null;
    return allocator.dupe(u8, out.stdout) catch null;
}

pub fn parseRemoteList(allocator: std.mem.Allocator, output: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const first_col = if (std.mem.indexOfScalar(u8, line, '\t')) |t| line[0..t] else line;
        const trimmed = std.mem.trim(u8, first_col, " \t\r");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "Name")) continue;
        try out.append(allocator, try allocator.dupe(u8, trimmed));
    }
    return out;
}

pub fn flatpakRemoteExists(
    allocator: std.mem.Allocator,
    io: Io,
    raw_remote: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) bool {
    const remote = std.mem.trim(u8, raw_remote, " \t\r\n");
    if (remote.len == 0 or !hasFlatpak(allocator, environ_map)) return false;
    const out = runFlatpak(allocator, io, &.{ "remote-list", "--columns=name" }, 10_000) orelse return false;
    defer allocator.free(out);
    var remotes = parseRemoteList(allocator, out) catch return false;
    defer {
        for (remotes.items) |r| allocator.free(r);
        remotes.deinit(allocator);
    }
    for (remotes.items) |r| {
        if (std.mem.eql(u8, r, remote)) return true;
    }
    return false;
}

// ---- Installed list (JSON + TSV fallback + memo) ---------------------------

pub fn listInstalled(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!std.ArrayList(model.Package) {
    if (!hasFlatpak(allocator, environ_map)) return error.FlatpakNotFound;
    const out = runFlatpak(allocator, io, &.{ "list", "--app", "--json" }, process.quick_timeout_ms) orelse
        return .empty;
    defer allocator.free(out);
    return try parseFlatpakListJson(allocator, out);
}

pub fn listInstalledCached(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!std.ArrayList(model.Package) {
    if (try listMemoGet(allocator, io)) |hit| return hit;
    const fresh = try listInstalled(allocator, io, environ_map);
    listMemoStore(io, fresh.items);
    return fresh;
}

pub fn parseFlatpakListJson(allocator: std.mem.Allocator, text: []const u8) !std.ArrayList(model.Package) {
    const parsed = std.json.parseFromSlice([]const FlatpakListRow, allocator, text, .{
        .ignore_unknown_fields = true,
    }) catch return .empty;
    defer parsed.deinit();

    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    for (parsed.value) |r| {
        const raw_id = r.application_id orelse continue;
        const app_id = std.mem.trim(u8, raw_id, " \t\r\n");
        if (app_id.len == 0) continue;

        const base_ver = blk: {
            if (r.version) |v| {
                const tv = std.mem.trim(u8, v, " \t\r\n");
                if (tv.len > 0) break :blk tv;
            }
            break :blk "?";
        };
        const version_str = blk: {
            if (r.branch) |b| {
                const tb = std.mem.trim(u8, b, " \t\r\n");
                if (tb.len > 0 and !std.mem.eql(u8, tb, "stable")) {
                    break :blk try std.fmt.allocPrint(allocator, "{s} ({s})", .{ base_ver, tb });
                }
            }
            break :blk try allocator.dupe(u8, base_ver);
        };
        defer allocator.free(version_str);

        var pkg = try model.Package.minimal(allocator, app_id, version_str, "flatpak");
        errdefer pkg.deinit(allocator);
        pkg.installed = true;
        if (r.name) |n| {
            pkg.description = try allocator.dupe(u8, n);
        } else if (r.description) |d| {
            pkg.description = try allocator.dupe(u8, d);
        }
        if (r.arch) |a| pkg.arch = try allocator.dupe(u8, a);
        if (r.origin) |o| pkg.url = try std.fmt.allocPrint(allocator, "flatpak:{s}", .{o});

        try out.append(allocator, pkg);
    }

    std.mem.sort(model.Package, out.items, {}, struct {
        fn lt(_: void, a: model.Package, b: model.Package) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return out;
}

pub fn parseFlatpakListColumns(allocator: std.mem.Allocator, output: []const u8) !std.ArrayList(model.Package) {
    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "Application")) continue;

        var cols = std.mem.splitScalar(u8, line, '\t');
        const app_id = std.mem.trim(u8, cols.next() orelse "", " \t");
        if (app_id.len == 0) continue;

        const ver_col = std.mem.trim(u8, cols.next() orelse "", " \t");
        const base_ver = if (ver_col.len == 0) "?" else ver_col;
        const branch = std.mem.trim(u8, cols.next() orelse "", " \t");
        const origin = std.mem.trim(u8, cols.next() orelse "", " \t");

        const version_str = if (branch.len > 0 and !std.mem.eql(u8, branch, "stable"))
            try std.fmt.allocPrint(allocator, "{s} ({s})", .{ base_ver, branch })
        else
            try allocator.dupe(u8, base_ver);
        defer allocator.free(version_str);

        var pkg = try model.Package.minimal(allocator, app_id, version_str, "flatpak");
        errdefer pkg.deinit(allocator);
        pkg.installed = true;
        if (origin.len > 0) pkg.url = try std.fmt.allocPrint(allocator, "flatpak:{s}", .{origin});
        try out.append(allocator, pkg);
    }

    std.mem.sort(model.Package, out.items, {}, struct {
        fn lt(_: void, a: model.Package, b: model.Package) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return out;
}

// ---- Validation & arg builders --------------------------------------------

/// Validate a reverse-DNS flatpak application ID (`org.mozilla.firefox`).
pub fn validateAppId(raw: []const u8) error{InvalidAppId}![]const u8 {
    const id = std.mem.trim(u8, raw, " \t\r\n");
    if (id.len == 0) return error.InvalidAppId;
    if (std.mem.indexOfAny(u8, id, "/\\\x00") != null) return error.InvalidAppId;
    if (std.mem.indexOf(u8, id, "..") != null) return error.InvalidAppId;
    if (std.mem.indexOfScalar(u8, id, '.') == null) return error.InvalidAppId;
    if (id[0] == '.' or id[0] == '-' or id[id.len - 1] == '.' or id[id.len - 1] == '-') {
        return error.InvalidAppId;
    }
    for (id) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_')) {
            return error.InvalidAppId;
        }
    }
    return id;
}

pub const ArgList = struct {
    buf: [5][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ArgList) []const []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn installCommandArgs(remote: []const u8, id: []const u8, noconfirm: bool) ArgList {
    var out: ArgList = .{};
    out.buf[0] = "install";
    out.buf[1] = remote;
    out.buf[2] = id;
    out.len = 3;
    if (noconfirm) {
        out.buf[3] = "-y";
        out.len = 4;
    }
    return out;
}

pub fn removeCommandArgs(id: []const u8, noconfirm: bool) ArgList {
    var out: ArgList = .{};
    out.buf[0] = "uninstall";
    out.buf[1] = id;
    out.len = 2;
    if (noconfirm) {
        out.buf[2] = "-y";
        out.len = 3;
    }
    return out;
}

pub fn unusedCommandArgs(noconfirm: bool) ArgList {
    var out: ArgList = .{};
    out.buf[0] = "uninstall";
    out.buf[1] = "--unused";
    out.len = 2;
    if (noconfirm) {
        out.buf[2] = "-y";
        out.len = 3;
    }
    return out;
}

pub fn updateCommandArgs(id: []const u8, noconfirm: bool) ArgList {
    var out: ArgList = .{};
    out.buf[0] = "update";
    out.buf[1] = id;
    out.len = 2;
    if (noconfirm) {
        out.buf[2] = "-y";
        out.len = 3;
    }
    return out;
}

pub fn updateAllCommandArgs(noconfirm: bool) ArgList {
    var out: ArgList = .{};
    out.buf[0] = "update";
    out.len = 1;
    if (noconfirm) {
        out.buf[1] = "-y";
        out.len = 2;
    }
    return out;
}

pub fn isFlatpakInstalled(
    allocator: std.mem.Allocator,
    io: Io,
    raw_id: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) bool {
    if (!hasFlatpak(allocator, environ_map)) return false;
    const id = validateAppId(raw_id) catch return false;
    var out = process.outputBounded(allocator, io, &.{ "flatpak", "info", id }, 10_000) orelse return false;
    defer out.deinit(allocator);
    return out.status.success();
}

fn runFlatpakInherit(io: Io, args: []const []const u8) FlatpakError!void {
    var argv_buf: [6][]const u8 = undefined;
    if (args.len + 1 > argv_buf.len) return error.SpawnFailed;
    argv_buf[0] = "flatpak";
    for (args, 0..) |a, i| argv_buf[i + 1] = a;

    const st = process.runInteractive(io, argv_buf[0 .. args.len + 1], null) catch
        return error.SpawnFailed;
    if (!st.success()) return error.CommandFailed;
}

pub fn installFlatpakPackage(
    allocator: std.mem.Allocator,
    io: Io,
    raw_id: []const u8,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!void {
    const id = try validateAppId(raw_id);
    if (cfg.isReadonly()) return error.ReadonlyEnabled;
    if (!hasFlatpak(allocator, environ_map)) return error.FlatpakNotFound;
    const remote = cfg.flatpakRemoteName();
    if (!flatpakRemoteExists(allocator, io, remote, environ_map)) return error.RemoteNotFound;
    const args = installCommandArgs(remote, id, cfg.flatpakNoconfirm(environ_map));
    try runFlatpakInherit(io, args.slice());
}

pub fn removeFlatpakPackage(
    allocator: std.mem.Allocator,
    io: Io,
    raw_id: []const u8,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!void {
    const id = try validateAppId(raw_id);
    if (cfg.isReadonly()) return error.ReadonlyEnabled;
    if (!hasFlatpak(allocator, environ_map)) return error.FlatpakNotFound;
    if (!isFlatpakInstalled(allocator, io, id, environ_map)) return error.NotInstalled;
    const args = removeCommandArgs(id, cfg.flatpakNoconfirm(environ_map));
    try runFlatpakInherit(io, args.slice());
}

pub fn cleanUnusedFlatpak(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!void {
    if (cfg.isReadonly()) return error.ReadonlyEnabled;
    if (!hasFlatpak(allocator, environ_map)) return error.FlatpakNotFound;
    const args = unusedCommandArgs(cfg.flatpakNoconfirm(environ_map));
    try runFlatpakInherit(io, args.slice());
}

pub fn updateFlatpakPackage(
    allocator: std.mem.Allocator,
    io: Io,
    raw_id: []const u8,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!void {
    const id = try validateAppId(raw_id);
    if (cfg.isReadonly()) return error.ReadonlyEnabled;
    if (!hasFlatpak(allocator, environ_map)) return error.FlatpakNotFound;
    if (!isFlatpakInstalled(allocator, io, id, environ_map)) return error.NotInstalled;
    const args = updateCommandArgs(id, cfg.flatpakNoconfirm(environ_map));
    try runFlatpakInherit(io, args.slice());
}

pub fn updateAllFlatpak(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!void {
    if (cfg.isReadonly()) return error.ReadonlyEnabled;
    if (!cfg.behavior.flatpak_enabled or !hasFlatpak(allocator, environ_map)) return;
    const args = updateAllCommandArgs(cfg.flatpakNoconfirm(environ_map));
    try runFlatpakInherit(io, args.slice());
}

// ---- Search: AppStream direct fast path + `flatpak search --json` fallback -

pub fn parseFlatpakSearchJson(
    allocator: std.mem.Allocator,
    text: []const u8,
    limit: usize,
) !std.ArrayList(model.Package) {
    const parsed = std.json.parseFromSlice([]const FlatpakSearchRow, allocator, text, .{
        .ignore_unknown_fields = true,
    }) catch return .empty;
    defer parsed.deinit();

    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    for (parsed.value) |r| {
        const raw_id = r.application_id orelse continue;
        const app_id = std.mem.trim(u8, raw_id, " \t\r\n");
        if (app_id.len == 0) continue;

        const base_ver = blk: {
            if (r.version) |v| {
                const tv = std.mem.trim(u8, v, " \t\r\n");
                if (tv.len > 0) break :blk tv;
            }
            break :blk "?";
        };
        const version_str = blk: {
            if (r.branch) |b| {
                const tb = std.mem.trim(u8, b, " \t\r\n");
                if (tb.len > 0 and !std.mem.eql(u8, tb, "stable")) {
                    break :blk try std.fmt.allocPrint(allocator, "{s} ({s})", .{ base_ver, tb });
                }
            }
            break :blk try allocator.dupe(u8, base_ver);
        };
        defer allocator.free(version_str);

        var pkg = try model.Package.minimal(allocator, app_id, version_str, "flatpak");
        errdefer pkg.deinit(allocator);
        pkg.installed = false;
        if (r.description) |d| {
            pkg.description = try allocator.dupe(u8, d);
        } else if (r.name) |n| {
            pkg.description = try allocator.dupe(u8, n);
        }
        if (r.remotes) |rem| {
            const tr = std.mem.trim(u8, rem, " \t\r\n");
            if (tr.len > 0) pkg.url = try std.fmt.allocPrint(allocator, "flatpak:{s}", .{tr});
        }

        try out.append(allocator, pkg);
        if (limit != 0 and out.items.len >= limit) break;
    }
    return out;
}

pub fn withinAppstreamCap(bytes: u64) bool {
    return bytes <= max_appstream_bytes;
}

fn getEnvVal(environ_map: ?*const std.process.Environ.Map, key: [:0]const u8) ?[]const u8 {
    if (environ_map) |env| return env.get(key);
    const raw = std.c.getenv(key.ptr) orelse return null;
    return std.mem.span(raw);
}

fn appstreamCacheRoots(
    allocator: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) !std.ArrayList([]u8) {
    var roots: std.ArrayList([]u8) = .empty;
    errdefer {
        for (roots.items) |r| allocator.free(r);
        roots.deinit(allocator);
    }
    if (getEnvVal(environ_map, "PAKMAP_FLATPAK_APPSTREAM_ROOT")) |ov| {
        const trimmed = std.mem.trim(u8, ov, " \t\r\n");
        if (trimmed.len > 0) {
            try roots.append(allocator, try allocator.dupe(u8, trimmed));
            return roots;
        }
    }
    if (getEnvVal(environ_map, "XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/') {
            try roots.append(allocator, try allocator.dupe(u8, xdg));
            try roots.append(allocator, try allocator.dupe(u8, "/var/lib/flatpak"));
            return roots;
        }
    }
    if (getEnvVal(environ_map, "HOME")) |home| {
        if (home.len > 0) {
            try roots.append(allocator, try std.fs.path.join(allocator, &.{ home, ".local", "share" }));
        }
    }
    try roots.append(allocator, try allocator.dupe(u8, "/var/lib/flatpak"));
    return roots;
}

fn isSafeRemoteName(remote: []const u8) bool {
    if (remote.len == 0 or remote[0] == '.') return false;
    if (std.mem.indexOfAny(u8, remote, "/\\\x00") != null) return false;
    if (std.mem.indexOf(u8, remote, "..") != null) return false;
    return true;
}

fn appstreamCacheFiles(
    allocator: std.mem.Allocator,
    io: Io,
    root: []const u8,
    remote: []const u8,
) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    if (!isSafeRemoteName(remote)) return out;

    const remote_dir = try std.fs.path.join(allocator, &.{ root, "appstream", remote });
    defer allocator.free(remote_dir);

    var dir = Io.Dir.openDirAbsolute(io, remote_dir, .{ .iterate = true }) catch return out;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const xml_path = try std.fs.path.join(allocator, &.{ remote_dir, entry.name, "active", "appstream.xml" });
        const st = Io.Dir.cwd().statFile(io, xml_path, .{ .follow_symlinks = true }) catch {
            allocator.free(xml_path);
            continue;
        };
        if (st.kind == .file) {
            try out.append(allocator, xml_path);
        } else {
            allocator.free(xml_path);
        }
    }

    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return out;
}

pub fn appstreamSearch(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    limit: usize,
    remote: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) !?std.ArrayList(model.Package) {
    var roots = try appstreamCacheRoots(allocator, environ_map);
    defer {
        for (roots.items) |r| allocator.free(r);
        roots.deinit(allocator);
    }
    const started = timing.Timer.start(io, "flatpak-appstream");
    const found = try appstreamSearchRoots(allocator, io, query, limit, remote, roots.items);
    started.finish(io, if (found) |f| f.items.len else 0);
    return found;
}

pub fn appstreamSearchRoots(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    limit: usize,
    raw_remote: []const u8,
    roots: []const []const u8,
) !?std.ArrayList(model.Package) {
    const remote = std.mem.trim(u8, raw_remote, " \t\r\n");
    if (remote.len == 0) return null;

    var merged: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &merged);

    var seen = std.StringHashMap(void).init(allocator);
    defer {
        var kit = seen.keyIterator();
        while (kit.next()) |k| allocator.free(k.*);
        seen.deinit();
    }

    var consulted_any = false;
    for (roots) |root| {
        var files = try appstreamCacheFiles(allocator, io, root, remote);
        defer {
            for (files.items) |p| allocator.free(p);
            files.deinit(allocator);
        }
        for (files.items) |file_path| {
            const st = Io.Dir.cwd().statFile(io, file_path, .{ .follow_symlinks = true }) catch continue;
            if (!withinAppstreamCap(st.size)) continue;
            consulted_any = true;
            const text = Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(max_appstream_bytes)) catch continue;
            defer allocator.free(text);

            var pkgs = try parseAppstreamSearch(allocator, text, query, limit, remote);
            defer model.deinitPackages(allocator, &pkgs);

            for (pkgs.items) |pkg| {
                if (!seen.contains(pkg.name)) {
                    const key_dup = try allocator.dupe(u8, pkg.name);
                    var key_owned = true;
                    errdefer if (key_owned) allocator.free(key_dup);
                    try seen.put(key_dup, {});
                    key_owned = false;
                    try merged.append(allocator, try pkg.clone(allocator));
                    if (limit != 0 and merged.items.len >= limit) {
                        return merged;
                    }
                }
            }
        }
    }

    if (consulted_any) return merged;
    merged.deinit(allocator);
    return null;
}

fn containsAsciiCi(hay: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0) return true;
    if (needle_lower.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle_lower.len <= hay.len) : (i += 1) {
        var matched = true;
        for (needle_lower, 0..) |nc, j| {
            if (std.ascii.toLower(hay[i + j]) != nc) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

pub fn parseAppstreamSearch(
    allocator: std.mem.Allocator,
    xml: []const u8,
    query: []const u8,
    limit: usize,
    remote: []const u8,
) !std.ArrayList(model.Package) {
    const trimmed_q = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed_q.len == 0) return .empty;

    const needle_lower = try allocator.alloc(u8, trimmed_q.len);
    defer allocator.free(needle_lower);
    for (trimmed_q, 0..) |ch, i| needle_lower[i] = std.ascii.toLower(ch);

    var out: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &out);

    var cursor: usize = 0;
    while (limit == 0 or out.items.len < limit) {
        const open_rel = std.mem.indexOf(u8, xml[cursor..], "<component") orelse break;
        const body_start = cursor + open_rel + "<component".len;
        const close_rel = std.mem.indexOf(u8, xml[body_start..], "</component>") orelse break;
        const block = xml[body_start .. body_start + close_rel];
        cursor = body_start + close_rel + "</component>".len;

        const raw_id = tagFirstText(block, "id") orelse continue;
        const stripped_id = if (std.mem.endsWith(u8, raw_id, ".desktop"))
            raw_id[0 .. raw_id.len - ".desktop".len]
        else
            raw_id;
        const id = std.mem.trim(u8, stripped_id, " \t\r\n");
        if (id.len == 0) continue;

        const name = std.mem.trim(u8, tagFirstText(block, "name") orelse "", " \t\r\n");
        const summary = std.mem.trim(u8, tagFirstText(block, "summary") orelse "", " \t\r\n");

        var hit = containsAsciiCi(id, needle_lower) or
            containsAsciiCi(name, needle_lower) or
            containsAsciiCi(summary, needle_lower);
        if (!hit) {
            hit = keywordsContainCi(allocator, block, needle_lower);
        }
        if (!hit) continue;

        const ver = releaseVersion(block) orelse "?";
        var pkg = try model.Package.minimal(allocator, id, ver, "flatpak");
        errdefer pkg.deinit(allocator);
        pkg.installed = false;
        if (summary.len > 0) {
            pkg.description = try unescapeXml(allocator, summary);
        } else if (name.len > 0) {
            pkg.description = try unescapeXml(allocator, name);
        }
        pkg.url = try std.fmt.allocPrint(allocator, "flatpak:{s}", .{remote});
        try out.append(allocator, pkg);
    }
    return out;
}

fn tagFirstText(block: []const u8, comptime tag: []const u8) ?[]const u8 {
    const open_tok = "<" ++ tag;
    const close_tok = "</" ++ tag ++ ">";
    const open_at = std.mem.indexOf(u8, block, open_tok) orelse return null;
    const gt_rel = std.mem.indexOfScalar(u8, block[open_at..], '>') orelse return null;
    const rest = block[open_at + gt_rel + 1 ..];
    const close_rel = std.mem.indexOf(u8, rest, close_tok) orelse return null;
    const text = rest[0..close_rel];
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '<') return null;
    return text;
}

fn keywordsContainCi(allocator: std.mem.Allocator, block: []const u8, needle_lower: []const u8) bool {
    var cursor: usize = 0;
    while (std.mem.indexOf(u8, block[cursor..], "<keyword")) |open_rel| {
        const at = cursor + open_rel;
        const gt_rel = std.mem.indexOfScalar(u8, block[at..], '>') orelse break;
        const start = at + gt_rel + 1;
        if (start > block.len) break;
        const close_rel = std.mem.indexOf(u8, block[start..], "</keyword>") orelse break;
        cursor = start + close_rel + "</keyword>".len;
        const kw = std.mem.trim(u8, block[start .. start + close_rel], " \t\r\n");
        if (kw.len == 0) continue;
        if (std.mem.indexOfScalar(u8, kw, '&') != null) {
            const dec = unescapeXml(allocator, kw) catch continue;
            defer allocator.free(dec);
            if (containsAsciiCi(dec, needle_lower)) return true;
        } else {
            if (containsAsciiCi(kw, needle_lower)) return true;
        }
    }
    return false;
}

fn releaseVersion(block: []const u8) ?[]const u8 {
    const rel_at = std.mem.indexOf(u8, block, "<release") orelse return null;
    const after = block[rel_at..];
    const v_at = std.mem.indexOf(u8, after, "version=") orelse return null;
    const post = after[v_at + "version=".len ..];
    const q_at = std.mem.indexOfAny(u8, post, "\"'") orelse return null;
    const rest = post[q_at + 1 ..];
    const end_at = std.mem.indexOfAny(u8, rest, "\"'") orelse return null;
    const v = std.mem.trim(u8, rest[0..end_at], " \t\r\n");
    return if (v.len == 0) null else v;
}

pub fn unescapeXml(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, s, '&') == null) return try allocator.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len);

    var rest = s;
    while (std.mem.indexOfScalar(u8, rest, '&')) |pos| {
        try out.appendSlice(allocator, rest[0..pos]);
        const tail = rest[pos..];
        if (std.mem.startsWith(u8, tail, "&lt;")) {
            try out.append(allocator, '<');
            rest = tail["&lt;".len..];
        } else if (std.mem.startsWith(u8, tail, "&gt;")) {
            try out.append(allocator, '>');
            rest = tail["&gt;".len..];
        } else if (std.mem.startsWith(u8, tail, "&amp;")) {
            try out.append(allocator, '&');
            rest = tail["&amp;".len..];
        } else if (std.mem.startsWith(u8, tail, "&quot;")) {
            try out.append(allocator, '"');
            rest = tail["&quot;".len..];
        } else if (std.mem.startsWith(u8, tail, "&apos;")) {
            try out.append(allocator, '\'');
            rest = tail["&apos;".len..];
        } else if (std.mem.startsWith(u8, tail, "&#39;")) {
            try out.append(allocator, '\'');
            rest = tail["&#39;".len..];
        } else {
            try out.append(allocator, '&');
            rest = tail[1..];
        }
    }
    try out.appendSlice(allocator, rest);
    return try out.toOwnedSlice(allocator);
}

pub fn searchFlatpakWithConfig(
    allocator: std.mem.Allocator,
    io: Io,
    query: []const u8,
    limit: usize,
    use_regex: bool,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) FlatpakError!std.ArrayList(model.Package) {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (!cfg.behavior.flatpak_enabled or !hasFlatpak(allocator, environ_map) or trimmed.len == 0) {
        return .empty;
    }

    var re_opt: ?regex.Regex = null;
    defer if (re_opt) |*r| r.deinit();
    if (use_regex) {
        re_opt = regex.Regex.compileCaseInsensitive(trimmed) catch return error.InvalidRegex;
    }

    var pkgs: std.ArrayList(model.Package) = if (try appstreamSearch(allocator, io, trimmed, limit, cfg.flatpakRemoteName(), environ_map)) |fast|
        fast
    else blk: {
        const timeout_ms = @max(cfg.search.timeout_secs, 1) * 1000;
        const out = runFlatpak(allocator, io, &.{ "search", "--json", "--", trimmed }, timeout_ms) orelse return .empty;
        defer allocator.free(out);
        break :blk try parseFlatpakSearchJson(allocator, out, limit);
    };
    errdefer model.deinitPackages(allocator, &pkgs);

    if (re_opt) |*re| {
        var filtered: std.ArrayList(model.Package) = .empty;
        errdefer model.deinitPackages(allocator, &filtered);
        for (pkgs.items) |*p| {
            const matched = re.isMatch(p.name) or (if (p.description) |d| re.isMatch(d) else false);
            if (matched) {
                try filtered.append(allocator, try p.clone(allocator));
                if (limit != 0 and filtered.items.len >= limit) break;
            }
        }
        model.deinitPackages(allocator, &pkgs);
        pkgs = filtered;
    }

    return pkgs;
}

// ---- Updates (remote-info + 4-way parallel probe + TTL memo) ---------------

pub fn parseRemoteInfoVersion(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, t, "Version:")) {
            const v = std.mem.trim(u8, t["Version:".len..], " \t");
            if (v.len > 0) return v;
        }
    }
    return null;
}

fn remoteVersion(
    allocator: std.mem.Allocator,
    io: Io,
    app_id: []const u8,
    origin: []const u8,
    scope: []const u8,
    timeout_ms: u64,
) ?[]u8 {
    var out = process.outputBounded(
        allocator,
        io,
        &.{ "flatpak", "remote-info", scope, origin, app_id },
        timeout_ms,
    ) orelse return null;
    defer out.deinit(allocator);
    if (!out.status.success()) return null;
    const v = parseRemoteInfoVersion(out.stdout) orelse return null;
    return allocator.dupe(u8, v) catch null;
}

fn checkOneAppAlloc(
    allocator: std.mem.Allocator,
    io: Io,
    pkg: model.Package,
    timeout_ms: u64,
) !?updates.PkgUpdate {
    const local_raw = if (std.mem.indexOf(u8, pkg.version, " (")) |idx| pkg.version[0..idx] else pkg.version;
    const local = std.mem.trim(u8, local_raw, " \t\r\n");
    if (local.len == 0 or std.mem.eql(u8, local, "?")) return null;

    const origin = blk: {
        if (pkg.url) |u| {
            if (std.mem.startsWith(u8, u, "flatpak:")) break :blk u["flatpak:".len..];
        }
        break :blk "flathub";
    };

    const remote = remoteVersion(allocator, io, pkg.name, origin, "--system", timeout_ms) orelse
        remoteVersion(allocator, io, pkg.name, origin, "--user", timeout_ms) orelse return null;
    defer allocator.free(remote);

    const rv = std.mem.trim(u8, remote, " \t\r\n");
    if (rv.len == 0 or std.mem.eql(u8, rv, local)) return null;

    const name = try allocator.dupe(u8, pkg.name);
    errdefer allocator.free(name);
    const old_v = try allocator.dupe(u8, local);
    errdefer allocator.free(old_v);
    const new_v = try allocator.dupe(u8, rv);
    errdefer allocator.free(new_v);
    const repo = try allocator.dupe(u8, "flatpak");
    return .{
        .name = name,
        .old_version = old_v,
        .new_version = new_v,
        .repo = repo,
        .out_of_date = false,
    };
}

fn checkOneApp(
    allocator: std.mem.Allocator,
    io: Io,
    pkg: model.Package,
    timeout_ms: u64,
) ?updates.PkgUpdate {
    return checkOneAppAlloc(allocator, io, pkg, timeout_ms) catch null;
}

pub fn checkFlatpakUpdatesWithConfig(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) !std.ArrayList(updates.PkgUpdate) {
    if (!cfg.behavior.flatpak_enabled or !hasFlatpak(allocator, environ_map)) return .empty;
    var installed = listInstalledCached(allocator, io, environ_map) catch return .empty;
    defer model.deinitPackages(allocator, &installed);
    return try checkFlatpakUpdatesFor(allocator, io, installed.items, cfg, environ_map);
}

pub fn checkFlatpakUpdatesFor(
    allocator: std.mem.Allocator,
    io: Io,
    installed: []const model.Package,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) !std.ArrayList(updates.PkgUpdate) {
    if (!cfg.behavior.flatpak_enabled or !hasFlatpak(allocator, environ_map) or installed.len == 0) {
        return .empty;
    }
    const timeout_ms = @max(cfg.search.timeout_secs, 1) * 1000;
    const per_chunk = @max((installed.len + 3) / 4, 1);

    const WorkerCtx = struct {
        allocator: std.mem.Allocator,
        io: Io,
        chunk: []const model.Package,
        timeout_ms: u64,
        out: std.ArrayList(updates.PkgUpdate) = .empty,

        fn run(ctx: *@This()) void {
            for (ctx.chunk) |pkg| {
                if (checkOneApp(ctx.allocator, ctx.io, pkg, ctx.timeout_ms)) |u| {
                    ctx.out.append(ctx.allocator, u) catch {
                        var tmp = u;
                        tmp.deinit(ctx.allocator);
                    };
                }
            }
        }
    };

    var ctxs: [4]WorkerCtx = undefined;
    var threads: [4]?std.Thread = .{ null, null, null, null };
    var n_chunks: usize = 0;

    var start: usize = 0;
    while (start < installed.len and n_chunks < 4) : (n_chunks += 1) {
        const end = @min(start + per_chunk, installed.len);
        ctxs[n_chunks] = .{
            .allocator = allocator,
            .io = io,
            .chunk = installed[start..end],
            .timeout_ms = timeout_ms,
        };
        start = end;
    }

    for (0..n_chunks) |idx| {
        threads[idx] = std.Thread.spawn(.{}, WorkerCtx.run, .{&ctxs[idx]}) catch null;
        if (threads[idx] == null) {
            WorkerCtx.run(&ctxs[idx]);
        }
    }
    for (0..n_chunks) |idx| {
        if (threads[idx]) |t| t.join();
    }

    defer for (0..n_chunks) |idx| {
        updates.deinitUpdates(allocator, &ctxs[idx].out);
    };

    var merged: std.ArrayList(updates.PkgUpdate) = .empty;
    errdefer updates.deinitUpdates(allocator, &merged);
    for (0..n_chunks) |idx| {
        try merged.appendSlice(allocator, ctxs[idx].out.items);
        ctxs[idx].out.deinit(allocator);
        ctxs[idx].out = .empty;
    }

    std.mem.sort(updates.PkgUpdate, merged.items, {}, struct {
        fn lt(_: void, a: updates.PkgUpdate, b: updates.PkgUpdate) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return merged;
}

pub fn checkFlatpakUpdatesCached(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) !std.ArrayList(updates.PkgUpdate) {
    if (try updatesMemoGet(allocator, io)) |hit| return hit;
    const fresh = try checkFlatpakUpdatesWithConfig(allocator, io, cfg, environ_map);
    updatesMemoStore(io, fresh.items);
    return fresh;
}

pub fn checkFlatpakUpdatesCachedFor(
    allocator: std.mem.Allocator,
    io: Io,
    installed: []const model.Package,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) !std.ArrayList(updates.PkgUpdate) {
    if (try updatesMemoGet(allocator, io)) |hit| return hit;
    const fresh = try checkFlatpakUpdatesFor(allocator, io, installed, cfg, environ_map);
    updatesMemoStore(io, fresh.items);
    return fresh;
}

// ---- Unit tests -----------------------------------------------------------

test "parseFlatpakListJson, columns fallback, remotes, and garbage resilience" {
    const gpa = std.testing.allocator;
    const list_json =
        \\[
        \\  {"name":"Firefox","application_id":"org.mozilla.firefox","version":"158.0","branch":"stable","arch":"x86_64","origin":"flathub"},
        \\  {"name":"Nvidia VAAPI driver","application_id":"org.freedesktop.Platform.VAAPI.nvidia","version":"","branch":"26.08","arch":"x86_64","origin":"flathub"},
        \\  {"name":"","version":"1.0"}
        \\]
    ;
    var pkgs = try parseFlatpakListJson(gpa, list_json);
    defer model.deinitPackages(gpa, &pkgs);
    try std.testing.expectEqual(@as(usize, 2), pkgs.items.len);
    try std.testing.expectEqualStrings("org.freedesktop.Platform.VAAPI.nvidia", pkgs.items[0].name);
    try std.testing.expectEqualStrings("? (26.08)", pkgs.items[0].version);
    try std.testing.expectEqualStrings("org.mozilla.firefox", pkgs.items[1].name);
    try std.testing.expectEqualStrings("158.0", pkgs.items[1].version);
    try std.testing.expect(pkgs.items[1].installed);

    var empty1 = try parseFlatpakListJson(gpa, "not json");
    defer model.deinitPackages(gpa, &empty1);
    try std.testing.expectEqual(@as(usize, 0), empty1.items.len);

    var cols = try parseFlatpakListColumns(gpa, "org.mozilla.firefox\t158.0\tstable\tflathub\norg.freedesktop.VAAPI\t\t26.08\tflathub\n");
    defer model.deinitPackages(gpa, &cols);
    try std.testing.expectEqual(@as(usize, 2), cols.items.len);
    try std.testing.expectEqualStrings("? (26.08)", cols.items[0].version);

    var rems = try parseRemoteList(gpa, "Name\nflathub\nfilmcraft-origin\n");
    defer {
        for (rems.items) |r| gpa.free(r);
        rems.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 2), rems.items.len);
    try std.testing.expectEqualStrings("flathub", rems.items[0]);
}

test "validateAppId, command args, readonly refusal, and missing hint pin" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqualStrings("org.cutwire.Drift", try validateAppId("  org.cutwire.Drift  "));
    for ([_][]const u8{ "", "   ", "firefox", "../evil", "a/b", "a\\b", ".leading", "trailing.", "has space", "semi;colon", "foo\x00bar", "a..b" }) |bad| {
        try std.testing.expectError(error.InvalidAppId, validateAppId(bad));
    }

    const ia = installCommandArgs("flathub", "org.mozilla.firefox", true);
    try std.testing.expectEqual(@as(usize, 4), ia.len);
    try std.testing.expectEqualStrings("-y", ia.slice()[3]);

    const ua = unusedCommandArgs(true);
    try std.testing.expectEqualStrings("--unused", ua.slice()[1]);
    try std.testing.expectEqualStrings("-y", ua.slice()[2]);

    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);
    cfg.behavior.readonly = true;
    try std.testing.expectError(error.ReadonlyEnabled, installFlatpakPackage(gpa, io, "org.mozilla.firefox", cfg, null));
    try std.testing.expectError(error.ReadonlyEnabled, removeFlatpakPackage(gpa, io, "org.mozilla.firefox", cfg, null));
    try std.testing.expectError(error.ReadonlyEnabled, cleanUnusedFlatpak(gpa, io, cfg, null));
    try std.testing.expectError(error.ReadonlyEnabled, updateFlatpakPackage(gpa, io, "org.mozilla.firefox", cfg, null));
    try std.testing.expectError(error.ReadonlyEnabled, updateAllFlatpak(gpa, io, cfg, null));

    try std.testing.expectEqualStrings("flatpak not found — install flatpak to manage flatpak apps", flatpak_missing_msg);
}

test "parseAppstreamSearch, XML unescape termination, and parseRemoteInfoVersion" {
    const gpa = std.testing.allocator;
    const xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<components version="0.15" origin="flathub">
        \\  <component type="desktop">
        \\    <id>org.mozilla.firefox.desktop</id>
        \\    <name>Firefox</name>
        \\    <summary>Fast, Private &amp; Safe Web Browser</summary>
        \\    <keywords><keyword>browser</keyword><keyword>internet</keyword></keywords>
        \\    <releases>
        \\      <release version="158.0" date="2026-01-01"/>
        \\    </releases>
        \\  </component>
        \\  <component type="desktop">
        \\    <id>org.x.Termui</id>
        \\    <name>TermUI</name>
        \\    <summary>Salt &amp;</summary>
        \\  </component>
        \\</components>
    ;

    var ff = try parseAppstreamSearch(gpa, xml, "FIREFOX", 0, "flathub");
    defer model.deinitPackages(gpa, &ff);
    try std.testing.expectEqual(@as(usize, 1), ff.items.len);
    try std.testing.expectEqualStrings("org.mozilla.firefox", ff.items[0].name);
    try std.testing.expectEqualStrings("158.0", ff.items[0].version);
    try std.testing.expectEqualStrings("Fast, Private & Safe Web Browser", ff.items[0].description.?);
    try std.testing.expectEqualStrings("flatpak:flathub", ff.items[0].url.?);

    var kw = try parseAppstreamSearch(gpa, xml, "browser", 0, "flathub");
    defer model.deinitPackages(gpa, &kw);
    try std.testing.expectEqual(@as(usize, 1), kw.items.len);

    var salt = try parseAppstreamSearch(gpa, xml, "termui", 0, "r");
    defer model.deinitPackages(gpa, &salt);
    try std.testing.expectEqual(@as(usize, 1), salt.items.len);
    try std.testing.expectEqualStrings("?", salt.items[0].version);
    try std.testing.expectEqualStrings("Salt &", salt.items[0].description.?);

    try std.testing.expectEqualStrings("0.8.0", parseRemoteInfoVersion("ID: x\n  Version: 0.8.0\n").?);
    try std.testing.expect(parseRemoteInfoVersion("Version:   \n") == null);
    try std.testing.expect(withinAppstreamCap(max_appstream_bytes));
    try std.testing.expect(!withinAppstreamCap(max_appstream_bytes + 1));
}
