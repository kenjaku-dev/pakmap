//! Shared AppImage service — synchronous & blocking, used by CLI and future RPC/GUI bridge.
//! Mirrors `src/appimage/service.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const linux = std.os.linux;
const desktop = @import("desktop.zig");
const download = @import("download.zig");
const elf = @import("elf.zig");
const extract = @import("extract.zig");
const scratch = @import("scratch.zig");
const store_mod = @import("store.zig");

pub const Entry = store_mod.Entry;

pub const Installed = struct {
    entry: Entry,
    downloaded_bytes: u64,

    pub fn deinit(self: *Installed, allocator: std.mem.Allocator) void {
        self.entry.deinit(allocator);
    }
};

pub const ErrMsg = struct {
    msg: []const u8,
    owned: bool,

    pub fn deinit(self: ErrMsg, allocator: std.mem.Allocator) void {
        if (self.owned) allocator.free(self.msg);
    }
};

pub fn Outcome(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: ErrMsg,
    };
}

fn getEnvVal(environ_map: ?*const std.process.Environ.Map, key: [:0]const u8) ?[]const u8 {
    if (environ_map) |env| return env.get(key);
    const raw = std.c.getenv(key.ptr) orelse return null;
    return std.mem.span(raw);
}

/// Resolve XDG data dir matching Rust `dirs::data_dir()` (empty or relative XDG_DATA_HOME falls back to $HOME/.local/share).
fn dataRoot(allocator: std.mem.Allocator, environ_map: ?*const std.process.Environ.Map) ![]u8 {
    if (getEnvVal(environ_map, "XDG_DATA_HOME")) |xdg| {
        if (xdg.len > 0 and xdg[0] == '/') return try allocator.dupe(u8, xdg);
    }
    if (getEnvVal(environ_map, "HOME")) |home| {
        if (home.len > 0) return try std.fs.path.join(allocator, &.{ home, ".local", "share" });
    }
    return error.NoDataDir;
}

fn epochSecs(io: Io) u64 {
    const ns = Io.Clock.real.now(io).nanoseconds;
    if (ns <= 0) return 0;
    return @intCast(@divFloor(ns, std.time.ns_per_s));
}

fn fmtErr(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ErrMsg {
    const m = std.fmt.allocPrint(allocator, fmt, args) catch
        return .{ .msg = "appimage operation failed (out of memory)", .owned = false };
    return .{ .msg = m, .owned = true };
}

fn buildEntry(
    allocator: std.mem.Allocator,
    io: Io,
    parsed: desktop.DesktopEntry,
    sha256_hex: []const u8,
    has_icon: bool,
    source_url: ?[]const u8,
) !Entry {
    const id_dup = try allocator.dupe(u8, parsed.id);
    errdefer allocator.free(id_dup);
    const name_dup = try allocator.dupe(u8, parsed.name);
    errdefer allocator.free(name_dup);
    const sha_dup = try allocator.dupe(u8, sha256_hex);
    errdefer allocator.free(sha_dup);
    const app_rel = try store_mod.appimageRel(allocator, parsed.id);
    errdefer allocator.free(app_rel);
    const desk_rel = try store_mod.desktopRel(allocator, parsed.id);
    errdefer allocator.free(desk_rel);
    const ic_rel: ?[]u8 = if (has_icon) try store_mod.iconRel(allocator, parsed.id) else null;
    errdefer if (ic_rel) |r| allocator.free(r);
    const src_dup: ?[]u8 = if (source_url) |su| try allocator.dupe(u8, su) else null;
    return .{
        .id = id_dup,
        .name = name_dup,
        .sha256 = sha_dup,
        .appimage = app_rel,
        .desktop = desk_rel,
        .icon = ic_rel,
        .source_url = src_dup,
        .installed_at = epochSecs(io),
    };
}

fn integrateStaged(
    allocator: std.mem.Allocator,
    io: Io,
    store: *const store_mod.Store,
    staged: *store_mod.Staged,
    name_override: ?[]const u8,
    source_url: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) Outcome(Entry) {
    const staged_z = allocator.dupeSentinel(u8, staged.path(), 0) catch
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };
    defer allocator.free(staged_z);

    const open_rc = linux.open(staged_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) {
        return .{ .err = fmtErr(allocator, "cannot reopen staged AppImage", .{}) };
    }
    const fd: linux.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);

    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS) {
        return .{ .err = fmtErr(allocator, "cannot stat staged AppImage", .{}) };
    }

    const layout = switch (elf.inspectFd(fd, st.size)) {
        .ok => |l| l,
        .err => |msg| return .{ .err = fmtErr(allocator, "{s}", .{msg}) },
    };

    const ext_res = extract.extract(allocator, io, staged.path(), layout.fs_offset, environ_map);
    var extracted = switch (ext_res) {
        .ok => |e| e,
        .err => |e| return .{ .err = .{ .msg = e.msg, .owned = e.owned } },
    };
    defer extracted.deinit(allocator);

    const parse_res = desktop.parseDesktop(allocator, extracted.desktop, name_override) catch
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };
    var parsed = switch (parse_res) {
        .ok => |d| d,
        .err => |m| return .{ .err = fmtErr(allocator, "{s}", .{m}) },
    };
    defer parsed.deinit(allocator);

    var entry = buildEntry(allocator, io, parsed, &staged.sha256, extracted.icon != null, source_url) catch
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };

    const installed_path = std.fs.path.join(allocator, &.{ store.root, entry.appimage }) catch {
        entry.deinit(allocator);
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };
    };
    defer allocator.free(installed_path);

    const rendered = desktop.rewrite(allocator, parsed, installed_path) catch |e| {
        entry.deinit(allocator);
        return .{ .err = fmtErr(allocator, "desktop rewrite failed ({s})", .{@errorName(e)}) };
    };
    defer allocator.free(rendered);

    store.commit(io, entry, staged, rendered, extracted.icon) catch |e| {
        const err_out = switch (e) {
            error.AlreadyIntegrated => fmtErr(allocator, "{s} is already integrated", .{entry.id}),
            error.UntrackedFileExists => fmtErr(allocator, "refusing to overwrite an untracked file for {s}", .{entry.id}),
            else => fmtErr(allocator, "commit failed for {s} ({s})", .{ entry.id, @errorName(e) }),
        };
        entry.deinit(allocator);
        return .{ .err = err_out };
    };

    return .{ .ok = entry };
}

pub fn list(
    allocator: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) Outcome(std.ArrayList(Entry)) {
    const root = dataRoot(allocator, environ_map) catch
        return .{ .err = fmtErr(allocator, "no XDG data directory (set XDG_DATA_HOME)", .{}) };
    defer allocator.free(root);

    var store = store_mod.Store.init(allocator, root) catch
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };
    defer store.deinit();

    const entries = store.list() catch |e|
        return .{ .err = fmtErr(allocator, "cannot read manifest ({s})", .{@errorName(e)}) };
    return .{ .ok = entries };
}

pub fn integrate(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    name_override: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) Outcome(Entry) {
    const root = dataRoot(allocator, environ_map) catch
        return .{ .err = fmtErr(allocator, "no XDG data directory (set XDG_DATA_HOME)", .{}) };
    defer allocator.free(root);

    var store = store_mod.Store.init(allocator, root) catch
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };
    defer store.deinit();

    var staged = store.stageCopy(path) catch |e| {
        const msg: []const u8 = switch (e) {
            error.NotRegularFile => "AppImage source is not a regular file",
            error.SourceTooLarge => "AppImage is larger than the 1 GiB cap",
            error.CannotOpenSource => "cannot open AppImage",
            error.CannotStatSource => "cannot stat AppImage",
            else => @errorName(e),
        };
        return .{ .err = fmtErr(allocator, "{s}", .{msg}) };
    };
    defer staged.deinit();

    return integrateStaged(allocator, io, &store, &staged, name_override, null, environ_map);
}

pub fn install(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    url: []const u8,
    expected_sha256: ?[]const u8,
    allow_unverified: bool,
    name_override: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) Outcome(Installed) {
    const root = dataRoot(allocator, environ_map) catch
        return .{ .err = fmtErr(allocator, "no XDG data directory (set XDG_DATA_HOME)", .{}) };
    defer allocator.free(root);

    var store = store_mod.Store.init(allocator, root) catch
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };
    defer store.deinit();

    store.ensureRoot() catch |e|
        return .{ .err = fmtErr(allocator, "cannot prepare {s} ({s})", .{ store.root, @errorName(e) }) };

    var temp = scratch.TempFile.createIn(allocator, store.root, "download") catch |e|
        return .{ .err = fmtErr(allocator, "cannot create staging file in {s} ({s})", .{ store.root, @errorName(e) }) };

    const dl = download.downloadInto(allocator, io, client, url, temp.fd, expected_sha256, allow_unverified);
    const ok_dl = switch (dl) {
        .ok => |d| d,
        .err => |e| {
            temp.deinit();
            return .{ .err = .{ .msg = e.msg, .owned = e.owned } };
        },
    };

    var staged = store_mod.Store.adopt(temp, ok_dl.sha256);
    defer staged.deinit();

    const int_res = integrateStaged(allocator, io, &store, &staged, name_override, url, environ_map);
    return switch (int_res) {
        .ok => |entry| .{ .ok = .{ .entry = entry, .downloaded_bytes = ok_dl.bytes } },
        .err => |e| .{ .err = e },
    };
}

pub fn remove(
    allocator: std.mem.Allocator,
    io: Io,
    id: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) Outcome(void) {
    const root = dataRoot(allocator, environ_map) catch
        return .{ .err = fmtErr(allocator, "no XDG data directory (set XDG_DATA_HOME)", .{}) };
    defer allocator.free(root);

    var store = store_mod.Store.init(allocator, root) catch
        return .{ .err = fmtErr(allocator, "out of memory", .{}) };
    defer store.deinit();

    var entry = store.unregister(io, id) catch |e| {
        const err_out = switch (e) {
            error.NotIntegrated => fmtErr(allocator, "{s} is not integrated", .{id}),
            error.UnsafeIdentifier => fmtErr(allocator, "unsafe identifier", .{}),
            error.RemoveIncomplete => fmtErr(allocator, "cannot remove every file for {s}; manifest kept", .{id}),
            else => fmtErr(allocator, "remove failed for {s} ({s})", .{ id, @errorName(e) }),
        };
        return .{ .err = err_out };
    };
    entry.deinit(allocator);
    return .{ .ok = {} };
}
