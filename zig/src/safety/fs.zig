//! Unix filesystem safety: private 0700 dirs, symlink rejection, trusted parent checks,
//! TOCTOU FileIdentity checks, bounded UTF-8 text reads, and atomic 0600 cache writes.
//! Mirrors `src/safety/fs.rs` (CWE-377 + CWE-367).
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const text_safety = @import("text.zig");

/// PKGBUILD read cap shared by bounded readers (256 KiB).
pub const pkgbuild_read_cap: usize = 256 * 1024;

pub const SafetyError = error{
    Symlink,
    NotRegular,
    NotDirectory,
    ForeignOwner,
    UntrustedParent,
    Swapped,
    NoCacheDir,
    NonUtf8,
    IoFailed,
    OutOfMemory,
};

/// (dev_major, dev_minor, ino, size) fingerprint catching file swaps between review and use.
pub const FileIdentity = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,
    size: u64,

    pub fn eql(a: FileIdentity, b: FileIdentity) bool {
        return a.dev_major == b.dev_major and
            a.dev_minor == b.dev_minor and
            a.ino == b.ino and
            a.size == b.size;
    }
};

pub const BoundedText = struct {
    text: []u8,
    truncated: bool,

    pub fn deinit(self: *BoundedText, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        self.* = undefined;
    }
};

fn euid() u32 {
    return std.c.geteuid();
}

const StatResult = union(enum) {
    ok: linux.Statx,
    not_found,
    err,
};

fn statxPath(allocator: std.mem.Allocator, path: []const u8, follow_symlinks: bool) !StatResult {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const flags: u32 = if (follow_symlinks) 0 else linux.AT.SYMLINK_NOFOLLOW;
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .UID = true,
        .INO = true,
        .SIZE = true,
    };
    const rc = linux.statx(linux.AT.FDCWD, path_z.ptr, flags, mask, &st);
    const err = linux.errno(rc);
    return switch (err) {
        .SUCCESS => .{ .ok = st },
        .NOENT, .NOTDIR => .not_found,
        else => .err,
    };
}

fn statxFd(fd: linux.fd_t) ?linux.Statx {
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .UID = true,
        .INO = true,
        .SIZE = true,
    };
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return st;
}

/// Verify an existing dir is a real (non-symlink) directory owned by euid, tightening to 0700
/// via `O_NOFOLLOW | O_DIRECTORY` + `fchmod(fd, 0o700)` to eliminate lstat->chmod TOCTOU.
pub fn ensurePrivateDirAndTighten(allocator: std.mem.Allocator, dir: []const u8) SafetyError!void {
    const st = switch (try statxPath(allocator, dir, false)) {
        .ok => |s| s,
        .not_found, .err => return error.IoFailed,
    };
    if (linux.S.ISLNK(st.mode)) return error.Symlink;
    if (!linux.S.ISDIR(st.mode)) return error.NotDirectory;
    if (st.uid != euid()) return error.ForeignOwner;

    const dir_z = try allocator.dupeSentinel(u8, dir, 0);
    defer allocator.free(dir_z);
    const open_rc = linux.open(
        dir_z.ptr,
        .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
        0,
    );
    const oe = linux.errno(open_rc);
    if (oe == .LOOP) return error.Symlink;
    if (oe == .NOTDIR) return error.NotDirectory;
    if (oe != .SUCCESS) return error.IoFailed;

    const fd: linux.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);

    const fst = statxFd(fd) orelse return error.IoFailed;
    if (fst.uid != euid()) return error.ForeignOwner;
    if ((fst.mode & 0o077) != 0) {
        if (linux.errno(linux.fchmod(fd, 0o700)) != .SUCCESS) {
            return error.IoFailed;
        }
    }
}

/// Ensure parent is not group/world-writable unless sticky bit (`0o1000`) is set.
pub fn ensureTrustedParent(allocator: std.mem.Allocator, dir: []const u8) SafetyError!void {
    const parent = std.fs.path.dirname(dir) orelse ".";
    const check_path = if (parent.len == 0) "." else parent;

    const st = switch (try statxPath(allocator, check_path, true)) {
        .ok => |s| s,
        .not_found, .err => return error.IoFailed,
    };
    const others_writable = (st.mode & 0o022) != 0;
    const sticky = (st.mode & 0o1000) != 0;
    if (others_writable and !sticky) {
        return error.UntrustedParent;
    }
}

/// Verify `path` is a real (non-symlink) regular file owned by euid.
pub fn ensureOwnedFile(allocator: std.mem.Allocator, path: []const u8) SafetyError!void {
    const st = switch (try statxPath(allocator, path, false)) {
        .ok => |s| s,
        .not_found, .err => return error.IoFailed,
    };
    if (linux.S.ISLNK(st.mode)) return error.Symlink;
    if (!linux.S.ISREG(st.mode)) return error.NotRegular;
    if (st.uid != euid()) return error.ForeignOwner;
}

/// Missing -> ok; existing -> full private-dir check.
pub fn ensurePrivateDirIfExists(allocator: std.mem.Allocator, dir: []const u8) SafetyError!void {
    switch (try statxPath(allocator, dir, false)) {
        .not_found => return,
        .err => return error.IoFailed,
        .ok => return ensurePrivateDirAndTighten(allocator, dir),
    }
}

/// Create `dir` recursively with explicit 0700 mode on every newly created component
/// (regardless of ambient umask), checking parent trust before creating leaf dirs.
pub fn createPrivateDir(allocator: std.mem.Allocator, dir: []const u8) SafetyError!void {
    if (dir.len == 0) return error.IoFailed;

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    const is_abs = dir[0] == '/';
    if (is_abs) try buf.append(allocator, '/');

    var it = std.mem.tokenizeScalar(u8, dir, '/');
    while (it.next()) |comp| {
        if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '/') {
            try buf.append(allocator, '/');
        }
        try buf.appendSlice(allocator, comp);

        const cur = buf.items;
        switch (try statxPath(allocator, cur, false)) {
            .ok => {},
            .not_found => {
                // Verify parent is trusted before creating a new directory inside it
                try ensureTrustedParent(allocator, cur);
                const cur_z = try allocator.dupeSentinel(u8, cur, 0);
                defer allocator.free(cur_z);
                const rc = linux.mkdir(cur_z.ptr, 0o700);
                const e = linux.errno(rc);
                if (e != .SUCCESS and e != .EXIST) return error.IoFailed;
                try ensurePrivateDirAndTighten(allocator, cur);
            },
            .err => return error.IoFailed,
        }
    }

    try ensurePrivateDirAndTighten(allocator, dir);
    try ensureTrustedParent(allocator, dir);
}

fn getEnvVal(environ_map: ?*const std.process.Environ.Map, key: [:0]const u8) ?[]const u8 {
    if (environ_map) |env| return env.get(key);
    const raw = std.c.getenv(key.ptr) orelse return null;
    return std.mem.span(raw);
}

/// HOME/XDG-less fallback: `$TMPDIR/pakmap-euid-<uid>`.
pub fn perUserCacheFallback(
    allocator: std.mem.Allocator,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    const tmp_dir = getEnvVal(environ_map, "TMPDIR") orelse "/tmp";
    const base = if (tmp_dir.len == 0) "/tmp" else tmp_dir;
    const leaf = try std.fmt.allocPrint(allocator, "pakmap-euid-{d}", .{euid()});
    defer allocator.free(leaf);
    return try std.fs.path.join(allocator, &.{ base, leaf });
}

/// Resolve the cache base WITHOUT creating it: custom `cache_dir` -> XDG -> per-user temp fallback.
pub fn resolveCacheBase(
    allocator: std.mem.Allocator,
    custom_cache_dir: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    if (custom_cache_dir) |d| {
        const trimmed = std.mem.trim(u8, d, " \t\r\n");
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }
    if (getEnvVal(environ_map, "XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.join(allocator, &.{ xdg, "pakmap" });
    }
    if (getEnvVal(environ_map, "HOME")) |home| {
        if (home.len > 0) return try std.fs.path.join(allocator, &.{ home, ".cache", "pakmap" });
    }
    return try perUserCacheFallback(allocator, environ_map);
}

/// Resolved + verified private 0700 cache base under a trusted parent.
pub fn ensureCacheBase(
    allocator: std.mem.Allocator,
    custom_cache_dir: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) SafetyError![]u8 {
    const base = resolveCacheBase(allocator, custom_cache_dir, environ_map) catch return error.NoCacheDir;
    errdefer allocator.free(base);
    try createPrivateDir(allocator, base);
    return base;
}

/// Identity of `path` when it is a real, non-symlink regular file. `null` if missing.
pub fn tryRegularFileIdentity(allocator: std.mem.Allocator, path: []const u8) SafetyError!?FileIdentity {
    const st = switch (try statxPath(allocator, path, false)) {
        .not_found => return null,
        .err => return error.IoFailed,
        .ok => |s| s,
    };
    if (linux.S.ISLNK(st.mode)) return error.Symlink;
    if (!linux.S.ISREG(st.mode)) return error.NotRegular;
    return .{
        .dev_major = st.dev_major,
        .dev_minor = st.dev_minor,
        .ino = st.ino,
        .size = st.size,
    };
}

/// Re-stat after review; any change, replacement, or deletion returns `error.Swapped`.
pub fn assertUnchanged(allocator: std.mem.Allocator, path: []const u8, expected: FileIdentity) SafetyError!void {
    const now = tryRegularFileIdentity(allocator, path) catch return error.Swapped;
    const actual = now orelse return error.Swapped;
    if (!actual.eql(expected)) return error.Swapped;
}

/// Bounded UTF-8 text read with symlink/device rejection and lstat->open->fstat TOCTOU check.
pub fn readTextBounded(
    allocator: std.mem.Allocator,
    path: []const u8,
    cap: usize,
) SafetyError!BoundedText {
    const lmd = switch (try statxPath(allocator, path, false)) {
        .ok => |s| s,
        .not_found, .err => return error.IoFailed,
    };
    if (linux.S.ISLNK(lmd.mode)) return error.Symlink;
    if (!linux.S.ISREG(lmd.mode)) return error.NotRegular;

    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    const open_rc = linux.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    const oe = linux.errno(open_rc);
    if (oe == .LOOP) return error.Symlink;
    if (oe != .SUCCESS) return error.IoFailed;
    const fd: linux.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);

    const fmd = statxFd(fd) orelse return error.IoFailed;
    if (fmd.dev_major != lmd.dev_major or fmd.dev_minor != lmd.dev_minor or fmd.ino != lmd.ino) {
        return error.Swapped;
    }

    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (bytes.items.len < cap) {
        const want = @min(chunk.len, cap - bytes.items.len);
        const r = linux.read(fd, &chunk, want);
        const re = linux.errno(r);
        if (re == .INTR) continue;
        if (re != .SUCCESS) return error.IoFailed;
        if (r == 0) break;
        try bytes.appendSlice(allocator, chunk[0..r]);
    }

    const truncated = fmd.size > cap;
    // Only salvage a split trailing UTF-8 sequence when we actually truncated at `cap`.
    const candidate = if (truncated) text_safety.trimPartialTail(bytes.items) else bytes.items;
    if (!std.unicode.utf8ValidateSlice(candidate)) return error.NonUtf8;

    const text = try allocator.dupe(u8, candidate);
    bytes.deinit(allocator);
    return .{ .text = text, .truncated = truncated };
}

fn createDirsSimple(allocator: std.mem.Allocator, dir: []const u8) SafetyError!void {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    if (dir[0] == '/') try buf.append(allocator, '/');
    var it = std.mem.tokenizeScalar(u8, dir, '/');
    while (it.next()) |comp| {
        if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '/') {
            try buf.append(allocator, '/');
        }
        try buf.appendSlice(allocator, comp);
        const cz = try allocator.dupeSentinel(u8, buf.items, 0);
        defer allocator.free(cz);
        const e = linux.errno(linux.mkdir(cz.ptr, 0o755));
        if (e != .SUCCESS and e != .EXIST) return error.IoFailed;
    }
}

/// Atomic 0600 file write: ensures parent exists, creates unique 0600 temp file (`O_CREAT|O_EXCL`),
/// writes, `fchmod(0o600)`, renames atomically, and cleans up on error.
pub fn atomicWrite(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    contents: []const u8,
) SafetyError!void {
    const parent = std.fs.path.dirname(path) orelse return error.IoFailed;
    const stem = std.fs.path.basename(path);
    if (parent.len == 0 or stem.len == 0) return error.IoFailed;

    try createDirsSimple(allocator, parent);

    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    const pid = std.c.getpid();
    const nanos: u128 = @bitCast(@as(i128, Io.Clock.real.now(io).nanoseconds));

    var attempt: u8 = 0;
    while (attempt < 4) : (attempt += 1) {
        const tmp_name = try std.fmt.allocPrint(allocator, ".{s}.tmp.{d}.{d}.{d}", .{ stem, pid, nanos, attempt });
        defer allocator.free(tmp_name);
        const tmp_path = try std.fs.path.join(allocator, &.{ parent, tmp_name });
        defer allocator.free(tmp_path);
        const tmp_z = try allocator.dupeSentinel(u8, tmp_path, 0);
        defer allocator.free(tmp_z);

        const open_rc = linux.open(
            tmp_z.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
            0o600,
        );
        const oe = linux.errno(open_rc);
        if (oe == .EXIST) continue;
        if (oe != .SUCCESS) return error.IoFailed;

        const fd: linux.fd_t = @intCast(open_rc);
        var closed = false;
        errdefer {
            if (!closed) _ = linux.close(fd);
            _ = linux.unlink(tmp_z.ptr);
        }

        var written: usize = 0;
        while (written < contents.len) {
            const w = linux.write(fd, contents.ptr + written, contents.len - written);
            const we = linux.errno(w);
            if (we == .INTR) continue;
            if (we != .SUCCESS) return error.IoFailed;
            written += w;
        }
        if (linux.errno(linux.fchmod(fd, 0o600)) != .SUCCESS) return error.IoFailed;
        _ = linux.close(fd);
        closed = true;

        if (linux.errno(linux.rename(tmp_z.ptr, path_z.ptr)) != .SUCCESS) {
            _ = linux.unlink(tmp_z.ptr);
            return error.IoFailed;
        }
        return;
    }
    return error.IoFailed;
}

fn makeTempDir(allocator: std.mem.Allocator, io: Io, tag: []const u8) ![]u8 {
    const pid = std.c.getpid();
    const ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(io).nanoseconds));
    const p = try std.fmt.allocPrint(allocator, "/tmp/pakmap-zig-test-{s}-{d}-{d}", .{ tag, pid, ns });
    const pz = try allocator.dupeSentinel(u8, p, 0);
    defer allocator.free(pz);
    if (linux.errno(linux.mkdir(pz.ptr, 0o700)) != .SUCCESS) {
        allocator.free(p);
        return error.IoFailed;
    }
    _ = linux.chmod(pz.ptr, 0o700);
    return p;
}

fn removeTreeBestEffort(allocator: std.mem.Allocator, io: Io, path: []const u8) void {
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const sub = std.fs.path.join(allocator, &.{ path, entry.name }) catch continue;
        defer allocator.free(sub);
        if (entry.kind == .directory) {
            removeTreeBestEffort(allocator, io, sub);
        } else {
            const sub_z = allocator.dupeSentinel(u8, sub, 0) catch continue;
            defer allocator.free(sub_z);
            _ = linux.unlink(sub_z.ptr);
        }
    }
    dir.close(io);
    const pz = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(pz);
    _ = linux.rmdir(pz.ptr);
}

test "createPrivateDir tightens via fchmod, creates 0700 intermediates, rejects untrusted parent & symlinks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(gpa, io, "priv");
    defer {
        removeTreeBestEffort(gpa, io, root);
        gpa.free(root);
    }

    const leaf = try std.fs.path.join(gpa, &.{ root, "pakmap", "appimages" });
    defer gpa.free(leaf);
    try createPrivateDir(gpa, leaf);

    const mid = try std.fs.path.join(gpa, &.{ root, "pakmap" });
    defer gpa.free(mid);
    const st_mid = (try statxPath(gpa, mid, false)).ok;
    const st_leaf = (try statxPath(gpa, leaf, false)).ok;
    try std.testing.expectEqual(@as(u16, 0), st_mid.mode & 0o077);
    try std.testing.expectEqual(@as(u16, 0), st_leaf.mode & 0o077);

    // Hostile 0777 parent without sticky bit is refused BEFORE creating leaf
    const hostile = try std.fs.path.join(gpa, &.{ root, "hostile777" });
    defer gpa.free(hostile);
    const hz = try gpa.dupeSentinel(u8, hostile, 0);
    defer gpa.free(hz);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(hz.ptr, 0o777)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(hz.ptr, 0o777)));
    const under_hostile = try std.fs.path.join(gpa, &.{ hostile, "cache" });
    defer gpa.free(under_hostile);
    try std.testing.expectError(error.UntrustedParent, createPrivateDir(gpa, under_hostile));

    // Symlink leaf is refused
    const link = try std.fs.path.join(gpa, &.{ root, "link_dir" });
    defer gpa.free(link);
    const lz = try gpa.dupeSentinel(u8, link, 0);
    defer gpa.free(lz);
    const mz = try gpa.dupeSentinel(u8, mid, 0);
    defer gpa.free(mz);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(mz.ptr, lz.ptr)));
    try std.testing.expectError(error.Symlink, createPrivateDir(gpa, link));
}

test "identity, bounded read (strict non-truncated UTF-8), and atomicWrite creating missing parent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const root = try makeTempDir(gpa, io, "files");
    defer {
        removeTreeBestEffort(gpa, io, root);
        gpa.free(root);
    }

    // atomicWrite creates missing parent automatically
    const nested = try std.fs.path.join(gpa, &.{ root, "sub", "PKGBUILD" });
    defer gpa.free(nested);
    try atomicWrite(gpa, io, nested, "abc");

    const st = (try statxPath(gpa, nested, false)).ok;
    try std.testing.expectEqual(@as(u16, 0), st.mode & 0o077);

    const id = (try tryRegularFileIdentity(gpa, nested)).?;
    try assertUnchanged(gpa, nested, id);

    try atomicWrite(gpa, io, nested, "much longer replaced content");
    try std.testing.expectError(error.Swapped, assertUnchanged(gpa, nested, id));

    // Invalid UTF-8 in a non-truncated file must error NonUtf8 (never silently trimmed!)
    const corrupt = try std.fs.path.join(gpa, &.{ root, "bad.bin" });
    defer gpa.free(corrupt);
    try atomicWrite(gpa, io, corrupt, "ok\xE5\x9F");
    try std.testing.expectError(error.NonUtf8, readTextBounded(gpa, corrupt, 1024));

    try std.testing.expectError(error.NotRegular, ensureOwnedFile(gpa, "/dev/null"));
    try std.testing.expectError(error.NotRegular, readTextBounded(gpa, "/dev/null", 100));

    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    const line = "مرحبا — مرحبا\n";
    for (0..15000) |_| try big.appendSlice(gpa, line);
    try atomicWrite(gpa, io, nested, big.items);

    var bounded = try readTextBounded(gpa, nested, pkgbuild_read_cap);
    defer bounded.deinit(gpa);
    try std.testing.expect(bounded.truncated);
    try std.testing.expect(bounded.text.len <= pkgbuild_read_cap);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bounded.text));
}
