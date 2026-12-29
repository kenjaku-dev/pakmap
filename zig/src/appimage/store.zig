//! Manifest, advisory flock serialization, staging, rollback-safe commit, and
//! manifest-bound unregister for integrated AppImages.
//! Mirrors `src/appimage/store.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const download = @import("download.zig");
const scratch = @import("scratch.zig");
const safety_fs = @import("../safety/fs.zig");
const safety_url = @import("../safety/url.zig");

const lock_ex: i32 = 2;
const lock_nb: i32 = 4;
const lock_un: i32 = 8;

/// One integrated AppImage. Exact JSON schema matching `src/appimage/store.rs::Entry`.
pub const Entry = struct {
    id: []u8,
    name: []u8,
    sha256: []u8,
    appimage: []u8,
    desktop: []u8,
    icon: ?[]u8 = null,
    source_url: ?[]u8 = null,
    installed_at: u64 = 0,

    pub fn clone(self: Entry, allocator: std.mem.Allocator) !Entry {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const name = try allocator.dupe(u8, self.name);
        errdefer allocator.free(name);
        const sha = try allocator.dupe(u8, self.sha256);
        errdefer allocator.free(sha);
        const appimage = try allocator.dupe(u8, self.appimage);
        errdefer allocator.free(appimage);
        const desktop = try allocator.dupe(u8, self.desktop);
        errdefer allocator.free(desktop);
        const icon: ?[]u8 = if (self.icon) |ic| try allocator.dupe(u8, ic) else null;
        errdefer if (icon) |ic| allocator.free(ic);
        const source_url: ?[]u8 = if (self.source_url) |su| try allocator.dupe(u8, su) else null;
        return .{
            .id = id,
            .name = name,
            .sha256 = sha,
            .appimage = appimage,
            .desktop = desktop,
            .icon = icon,
            .source_url = source_url,
            .installed_at = self.installed_at,
        };
    }

    pub fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
        allocator.free(self.sha256);
        allocator.free(self.appimage);
        allocator.free(self.desktop);
        if (self.icon) |ic| allocator.free(ic);
        if (self.source_url) |su| allocator.free(su);
        self.* = undefined;
    }
};

pub fn deinitEntries(allocator: std.mem.Allocator, list: *std.ArrayList(Entry)) void {
    for (list.items) |*e| e.deinit(allocator);
    list.deinit(allocator);
}

const ManifestJson = struct {
    entries: []const Entry = &.{},
};

pub const Staged = struct {
    file: scratch.TempFile,
    sha256: [64]u8,

    pub fn path(self: *const Staged) []const u8 {
        return self.file.path;
    }

    pub fn deinit(self: *Staged) void {
        self.file.deinit();
    }
};

pub fn appimageRel(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    return try std.fmt.allocPrint(allocator, "{s}.AppImage", .{id});
}

pub fn desktopRel(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    return try std.fmt.allocPrint(allocator, "applications/pakmap-{s}.desktop", .{id});
}

pub fn iconRel(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    return try std.fmt.allocPrint(allocator, "icons/hicolor/256x256/apps/pakmap-{s}.png", .{id});
}

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 48 or id[0] == '.') return false;
    for (id) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-')) return false;
    }
    return true;
}

pub fn safeRel(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/') return false;
    if (std.mem.indexOfAny(u8, rel, "\\\x00") != null) return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

fn hasControlChars(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x20 or b == 0x7f) return true;
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch return true;
        if (i + n > s.len) return true;
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch return true;
        if (cp >= 0x80 and cp <= 0x9f) return true;
        i += n;
    }
    return false;
}

fn utf8CharCount(s: []const u8) usize {
    var view = std.unicode.Utf8View.init(s) catch return s.len;
    var it = view.iterator();
    var count: usize = 0;
    while (it.nextCodepointSlice() != null) count += 1;
    return count;
}

pub fn validEntry(allocator: std.mem.Allocator, entry: Entry) bool {
    if (!validId(entry.id)) return false;
    if (entry.name.len == 0 or utf8CharCount(entry.name) > 256 or hasControlChars(entry.name)) return false;
    if (!download.validHexSha256(entry.sha256)) return false;
    if (!safeRel(entry.appimage) or !safeRel(entry.desktop)) return false;

    const exp_app = appimageRel(allocator, entry.id) catch return false;
    defer allocator.free(exp_app);
    if (!std.mem.eql(u8, entry.appimage, exp_app)) return false;

    const exp_desk = desktopRel(allocator, entry.id) catch return false;
    defer allocator.free(exp_desk);
    if (!std.mem.eql(u8, entry.desktop, exp_desk)) return false;

    if (entry.icon) |ic| {
        if (!safeRel(ic)) return false;
        const exp_ic = iconRel(allocator, entry.id) catch return false;
        defer allocator.free(exp_ic);
        if (!std.mem.eql(u8, ic, exp_ic)) return false;
    }

    if (entry.source_url) |su| {
        if (!std.mem.startsWith(u8, su, "https://")) return false;
        const host = safety_url.validateExternalUrl(allocator, su) catch return false;
        allocator.free(host);
    }
    return true;
}

fn pathExistsNoFollow(allocator: std.mem.Allocator, path: []const u8) bool {
    const pz = allocator.dupeSentinel(u8, path, 0) catch return true;
    defer allocator.free(pz);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(linux.AT.FDCWD, pz.ptr, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
    return linux.errno(rc) == .SUCCESS;
}

fn createDirsMode(allocator: std.mem.Allocator, dir: []const u8, mode: linux.mode_t) !void {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    if (dir[0] == '/') try buf.append(allocator, '/');

    var it = std.mem.tokenizeScalar(u8, dir, '/');
    while (it.next()) |comp| {
        if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '/') try buf.append(allocator, '/');
        try buf.appendSlice(allocator, comp);
        const cz = try allocator.dupeSentinel(u8, buf.items, 0);
        defer allocator.free(cz);
        const e = linux.errno(linux.mkdir(cz.ptr, mode));
        if (e != .SUCCESS and e != .EXIST) return error.MkdirFailed;
    }
    // Verify leaf is actually a directory (catches a regular file blocking dir creation)
    const dz = try allocator.dupeSentinel(u8, dir, 0);
    defer allocator.free(dz);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    if (linux.errno(linux.statx(linux.AT.FDCWD, dz.ptr, 0, .{ .TYPE = true }, &st)) != .SUCCESS or !linux.S.ISDIR(st.mode)) {
        return error.NotDirectory;
    }
}

fn writeFileMode(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8, mode: linux.mode_t) !void {
    const parent = std.fs.path.dirname(path) orelse return error.NoParent;
    try createDirsMode(allocator, parent, 0o755);
    var tf = try scratch.TempFile.createIn(allocator, parent, "tmp");
    defer tf.deinit();
    try tf.writeAll(bytes);
    try tf.setMode(mode);
    try tf.persist(path);
}

fn unlinkPath(allocator: std.mem.Allocator, path: []const u8) enum { ok, not_found, err } {
    const pz = allocator.dupeSentinel(u8, path, 0) catch return .err;
    defer allocator.free(pz);
    const e = linux.errno(linux.unlink(pz.ptr));
    if (e == .SUCCESS) return .ok;
    if (e == .NOENT) return .not_found;
    return .err;
}

const ManifestLock = struct {
    fd: linux.fd_t,

    fn deinit(self: *ManifestLock) void {
        _ = linux.flock(self.fd, lock_un);
        _ = linux.close(self.fd);
        self.* = undefined;
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    data: []u8,
    root: []u8,

    pub fn init(allocator: std.mem.Allocator, data_dir: []const u8) !Store {
        const data = try allocator.dupe(u8, data_dir);
        errdefer allocator.free(data);
        const root = try std.fs.path.join(allocator, &.{ data_dir, "pakmap", "appimages" });
        return .{ .allocator = allocator, .data = data, .root = root };
    }

    pub fn deinit(self: *Store) void {
        self.allocator.free(self.data);
        self.allocator.free(self.root);
        self.* = undefined;
    }

    pub fn manifestPath(self: *const Store) ![]u8 {
        return try std.fs.path.join(self.allocator, &.{ self.root, "appimages.json" });
    }

    pub fn ensureRoot(self: *const Store) !void {
        try safety_fs.createPrivateDir(self.allocator, self.root);
    }

    fn acquireLock(self: *const Store, io: Io) !ManifestLock {
        const lock_path = try std.fs.path.join(self.allocator, &.{ self.root, ".lock" });
        defer self.allocator.free(lock_path);
        const lz = try self.allocator.dupeSentinel(u8, lock_path, 0);
        defer self.allocator.free(lz);

        const rc = linux.open(lz.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(rc) != .SUCCESS) return error.LockOpenFailed;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        if (linux.errno(linux.fchmod(fd, 0o600)) != .SUCCESS) return error.LockOpenFailed;

        const deadline_ns = Io.Clock.awake.now(io).nanoseconds + (5 * std.time.ns_per_s);
        while (true) {
            const frc = linux.flock(fd, lock_ex | lock_nb);
            const fe = linux.errno(frc);
            if (fe == .SUCCESS) return .{ .fd = fd };
            if ((fe == .AGAIN or fe == .INTR) and Io.Clock.awake.now(io).nanoseconds < deadline_ns) {
                io.sleep(Io.Duration.fromMilliseconds(50), .awake) catch {};
                continue;
            }
            return error.ManifestBusy;
        }
    }

    pub fn load(self: *const Store) !std.ArrayList(Entry) {
        const mpath = try self.manifestPath();
        defer self.allocator.free(mpath);

        if (!pathExistsNoFollow(self.allocator, mpath)) {
            return .empty;
        }
        var bounded = safety_fs.readTextBounded(self.allocator, mpath, 1024 * 1024) catch
            return error.ManifestReadFailed;
        defer bounded.deinit(self.allocator);
        if (bounded.truncated) return error.ManifestTooLarge;

        const parsed = std.json.parseFromSlice(ManifestJson, self.allocator, bounded.text, .{
            .ignore_unknown_fields = true,
        }) catch return error.CorruptManifest;
        defer parsed.deinit();

        var out: std.ArrayList(Entry) = .empty;
        errdefer deinitEntries(self.allocator, &out);
        for (parsed.value.entries) |e| {
            if (!validEntry(self.allocator, e)) return error.InvalidManifestEntry;
            try out.append(self.allocator, try e.clone(self.allocator));
        }
        return out;
    }

    pub fn list(self: *const Store) !std.ArrayList(Entry) {
        return try self.load();
    }

    fn save(self: *const Store, io: Io, entries: []const Entry) !void {
        try createDirsMode(self.allocator, self.root, 0o700);
        const mpath = try self.manifestPath();
        defer self.allocator.free(mpath);

        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        const doc: ManifestJson = .{ .entries = entries };
        try std.json.Stringify.value(doc, .{ .whitespace = .indent_2 }, &out.writer);
        try out.writer.writeByte('\n');

        try safety_fs.atomicWrite(self.allocator, io, mpath, out.written());
    }

    /// Copy `source` into a private 0600 staging file while hashing it.
    /// Opens with `O_NONBLOCK` so a FIFO never blocks the caller before failing the regular-file check.
    pub fn stageCopy(self: *const Store, source: []const u8) !Staged {
        try self.ensureRoot();
        const sz = try self.allocator.dupeSentinel(u8, source, 0);
        defer self.allocator.free(sz);

        const open_rc = linux.open(sz.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(open_rc) != .SUCCESS) return error.CannotOpenSource;
        const src_fd: linux.fd_t = @intCast(open_rc);
        defer _ = linux.close(src_fd);

        var st: linux.Statx = std.mem.zeroes(linux.Statx);
        const frc = linux.statx(src_fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st);
        if (linux.errno(frc) != .SUCCESS) return error.CannotStatSource;
        if (!linux.S.ISREG(st.mode)) return error.NotRegularFile;
        if (st.size > download.max_bytes) return error.SourceTooLarge;

        var tf = try scratch.TempFile.createIn(self.allocator, self.root, "stage");
        errdefer tf.deinit();

        const hashed = try download.hashFdToFd(src_fd, tf.fd, download.max_bytes);
        return .{ .file = tf, .sha256 = hashed.sha256 };
    }

    pub fn adopt(file: scratch.TempFile, sha256: [64]u8) Staged {
        return .{ .file = file, .sha256 = sha256 };
    }

    /// Commit staged binary, desktop file, optional icon, and manifest under flock.
    /// On any failure, removes every file created during this call.
    pub fn commit(
        self: *const Store,
        io: Io,
        entry: Entry,
        staged: *Staged,
        desktop_text: []const u8,
        icon_bytes: ?[]const u8,
    ) !void {
        if (!validEntry(self.allocator, entry)) return error.InvalidEntry;
        try self.ensureRoot();
        var lock = try self.acquireLock(io);
        defer lock.deinit();

        var entries = try self.load();
        defer deinitEntries(self.allocator, &entries);

        for (entries.items) |existing| {
            if (std.mem.eql(u8, existing.id, entry.id)) return error.AlreadyIntegrated;
        }

        const binary = try std.fs.path.join(self.allocator, &.{ self.root, entry.appimage });
        defer self.allocator.free(binary);
        const desktop_path = try std.fs.path.join(self.allocator, &.{ self.data, entry.desktop });
        defer self.allocator.free(desktop_path);
        const icon_path: ?[]u8 = if (entry.icon) |rel| try std.fs.path.join(self.allocator, &.{ self.data, rel }) else null;
        defer if (icon_path) |p| self.allocator.free(p);

        if (pathExistsNoFollow(self.allocator, binary) or
            pathExistsNoFollow(self.allocator, desktop_path) or
            (if (icon_path) |p| pathExistsNoFollow(self.allocator, p) else false))
        {
            return error.UntrackedFileExists;
        }

        const apps_dir = try std.fs.path.join(self.allocator, &.{ self.data, "applications" });
        defer self.allocator.free(apps_dir);
        try createDirsMode(self.allocator, apps_dir, 0o755);
        if (icon_path) |ip| {
            if (std.fs.path.dirname(ip)) |parent| {
                try createDirsMode(self.allocator, parent, 0o755);
            }
        }

        var created_binary = false;
        var created_desktop = false;
        var created_icon = false;
        errdefer {
            if (created_icon) if (icon_path) |ip| {
                _ = unlinkPath(self.allocator, ip);
            };
            if (created_desktop) _ = unlinkPath(self.allocator, desktop_path);
            if (created_binary) _ = unlinkPath(self.allocator, binary);
        }

        try staged.file.setMode(0o755);
        try staged.file.persist(binary);
        created_binary = true;

        try writeFileMode(self.allocator, desktop_path, desktop_text, 0o644);
        created_desktop = true;

        if (icon_path) |ip| {
            if (icon_bytes) |ib| {
                try writeFileMode(self.allocator, ip, ib, 0o644);
                created_icon = true;
            }
        }

        try entries.append(self.allocator, try entry.clone(self.allocator));
        try self.save(io, entries.items);
    }

    /// Unregister `id` under flock, deleting binary, desktop file, and icon.
    /// Keeps manifest intact if any file removal fails with an error other than ENOENT.
    pub fn unregister(self: *const Store, io: Io, id: []const u8) !Entry {
        if (!validId(id)) return error.UnsafeIdentifier;
        const mpath = try self.manifestPath();
        defer self.allocator.free(mpath);
        if (!pathExistsNoFollow(self.allocator, mpath)) return error.NotIntegrated;

        try self.ensureRoot();
        var lock = try self.acquireLock(io);
        defer lock.deinit();

        var entries = try self.load();
        defer deinitEntries(self.allocator, &entries);

        var found_idx: ?usize = null;
        for (entries.items, 0..) |e, idx| {
            if (std.mem.eql(u8, e.id, id)) {
                found_idx = idx;
                break;
            }
        }
        const idx = found_idx orelse return error.NotIntegrated;
        var entry = try entries.items[idx].clone(self.allocator);
        errdefer entry.deinit(self.allocator);

        const binary = try std.fs.path.join(self.allocator, &.{ self.root, entry.appimage });
        defer self.allocator.free(binary);
        const desktop_path = try std.fs.path.join(self.allocator, &.{ self.data, entry.desktop });
        defer self.allocator.free(desktop_path);
        const icon_path: ?[]u8 = if (entry.icon) |rel| try std.fs.path.join(self.allocator, &.{ self.data, rel }) else null;
        defer if (icon_path) |p| self.allocator.free(p);

        var had_err = false;
        if (unlinkPath(self.allocator, binary) == .err) had_err = true;
        if (unlinkPath(self.allocator, desktop_path) == .err) had_err = true;
        if (icon_path) |ip| {
            if (unlinkPath(self.allocator, ip) == .err) had_err = true;
        }
        if (had_err) return error.RemoveIncomplete;

        var removed = entries.orderedRemove(idx);
        removed.deinit(self.allocator);
        try self.save(io, entries.items);
        return entry;
    }
};

// ---- Unit tests -----------------------------------------------------------

fn removeTree(allocator: std.mem.Allocator, io: Io, path: []const u8) void {
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const sub = std.fs.path.join(allocator, &.{ path, entry.name }) catch continue;
        defer allocator.free(sub);
        if (entry.kind == .directory) {
            removeTree(allocator, io, sub);
        } else {
            _ = unlinkPath(allocator, sub);
        }
    }
    dir.close(io);
    const pz = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(pz);
    _ = linux.rmdir(pz.ptr);
}

fn makeStoreTestDir(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    const pid = std.c.getpid();
    const ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(std.testing.io).nanoseconds));
    const p = try std.fmt.allocPrint(allocator, "/tmp/pakmap-store-test-{s}-{d}-{d}", .{ tag, pid, ns });
    try safety_fs.createPrivateDir(allocator, p);
    return p;
}

fn makeEntry(allocator: std.mem.Allocator, id: []const u8, sha: []const u8, has_icon: bool) !Entry {
    const id_d = try allocator.dupe(u8, id);
    errdefer allocator.free(id_d);
    const name_d = try std.fmt.allocPrint(allocator, "App {s}", .{id});
    errdefer allocator.free(name_d);
    const sha_d = try allocator.dupe(u8, sha);
    errdefer allocator.free(sha_d);
    const app_d = try appimageRel(allocator, id);
    errdefer allocator.free(app_d);
    const desk_d = try desktopRel(allocator, id);
    errdefer allocator.free(desk_d);
    const icon_d: ?[]u8 = if (has_icon) try iconRel(allocator, id) else null;
    return .{
        .id = id_d,
        .name = name_d,
        .sha256 = sha_d,
        .appimage = app_d,
        .desktop = desk_d,
        .icon = icon_d,
        .source_url = null,
        .installed_at = 1,
    };
}

test "store roundtrip, symlink refusal, rollback on failure, and concurrent flock commits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(safeRel("applications/pakmap-x.desktop"));
    try std.testing.expect(!safeRel("../escape"));
    try std.testing.expect(!safeRel("/etc/passwd"));
    try std.testing.expect(!safeRel("a\\b"));

    const root = try makeStoreTestDir(gpa, "rt");
    defer {
        removeTree(gpa, io, root);
        gpa.free(root);
    }

    var store = try Store.init(gpa, root);
    defer store.deinit();

    // Missing manifest -> empty list
    {
        var empty = try store.list();
        defer deinitEntries(gpa, &empty);
        try std.testing.expectEqual(@as(usize, 0), empty.items.len);
    }

    // Stage + commit + list + unregister
    const src = try std.fs.path.join(gpa, &.{ root, "src.AppImage" });
    defer gpa.free(src);
    try safety_fs.atomicWrite(gpa, io, src, "fake appimage firefox");

    {
        var staged = try store.stageCopy(src);
        defer staged.deinit();
        var e = try makeEntry(gpa, "firefox", &staged.sha256, true);
        defer e.deinit(gpa);
        try store.commit(io, e, &staged, "Exec=...", "PNGFAKE");
    }

    {
        var listed = try store.list();
        defer deinitEntries(gpa, &listed);
        try std.testing.expectEqual(@as(usize, 1), listed.items.len);
        try std.testing.expectEqualStrings("firefox", listed.items[0].id);
    }

    // Duplicate refused
    {
        var staged = try store.stageCopy(src);
        defer staged.deinit();
        var dup = try makeEntry(gpa, "firefox", &staged.sha256, false);
        defer dup.deinit(gpa);
        try std.testing.expectError(error.AlreadyIntegrated, store.commit(io, dup, &staged, "Exec=...", null));
    }

    var rem = try store.unregister(io, "firefox");
    defer rem.deinit(gpa);
    try std.testing.expectEqualStrings("firefox", rem.id);

    // Planted symlink at destination is refused without touching target
    {
        const victim = try std.fs.path.join(gpa, &.{ root, "victim.txt" });
        defer gpa.free(victim);
        try safety_fs.atomicWrite(gpa, io, victim, "keep me");
        const dest_bin = try std.fs.path.join(gpa, &.{ store.root, "planted.AppImage" });
        defer gpa.free(dest_bin);
        const vz = try gpa.dupeSentinel(u8, victim, 0);
        defer gpa.free(vz);
        const dz = try gpa.dupeSentinel(u8, dest_bin, 0);
        defer gpa.free(dz);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(vz.ptr, dz.ptr)));

        var staged = try store.stageCopy(src);
        defer staged.deinit();
        var e = try makeEntry(gpa, "planted", &staged.sha256, false);
        defer e.deinit(gpa);
        try std.testing.expectError(error.UntrackedFileExists, store.commit(io, e, &staged, "Exec=...", null));
        _ = unlinkPath(gpa, dest_bin);
    }

    // Failed commit rolls back binary & desktop
    {
        const icons_blocker = try std.fs.path.join(gpa, &.{ root, "icons" });
        defer gpa.free(icons_blocker);
        removeTree(gpa, io, icons_blocker);
        try safety_fs.atomicWrite(gpa, io, icons_blocker, "not a directory");
        var staged = try store.stageCopy(src);
        defer staged.deinit();
        var e = try makeEntry(gpa, "rollback", &staged.sha256, true);
        defer e.deinit(gpa);
        try std.testing.expect(std.meta.isError(store.commit(io, e, &staged, "Exec=...", "PNG")));
        const rb_bin = try std.fs.path.join(gpa, &.{ store.root, "rollback.AppImage" });
        defer gpa.free(rb_bin);
        try std.testing.expect(!pathExistsNoFollow(gpa, rb_bin));
        _ = unlinkPath(gpa, icons_blocker);
    }

    // Concurrent commits under flock keep all 4 entries
    {
        const ids = [_][]const u8{ "one", "two", "three", "four" };
        const Ctx = struct {
            allocator: std.mem.Allocator,
            io: Io,
            root_dir: []const u8,
            src_path: []const u8,
            id: []const u8,
            failed: bool = false,

            fn run(ctx: *@This()) void {
                var st = Store.init(ctx.allocator, ctx.root_dir) catch {
                    ctx.failed = true;
                    return;
                };
                defer st.deinit();
                var staged = st.stageCopy(ctx.src_path) catch {
                    ctx.failed = true;
                    return;
                };
                defer staged.deinit();
                var e = makeEntry(ctx.allocator, ctx.id, &staged.sha256, false) catch {
                    ctx.failed = true;
                    return;
                };
                defer e.deinit(ctx.allocator);
                st.commit(ctx.io, e, &staged, "Exec=...", null) catch {
                    ctx.failed = true;
                };
            }
        };
        var ctxs: [4]Ctx = undefined;
        var threads: [4]std.Thread = undefined;
        for (ids, 0..) |id, i| {
            ctxs[i] = .{ .allocator = gpa, .io = io, .root_dir = root, .src_path = src, .id = id };
            threads[i] = try std.Thread.spawn(.{}, Ctx.run, .{&ctxs[i]});
        }
        for (0..4) |i| {
            threads[i].join();
            try std.testing.expect(!ctxs[i].failed);
        }
        var listed = try store.list();
        defer deinitEntries(gpa, &listed);
        try std.testing.expectEqual(@as(usize, 4), listed.items.len);
    }
}
