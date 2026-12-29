//! Private, unpredictably named 0600 staging files with automatic cleanup on drop.
//! Mirrors `src/appimage/scratch.rs` 1:1.
const std = @import("std");
const linux = std.os.linux;

pub const TempFile = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    fd: linux.fd_t,
    armed: bool = true,
    closed: bool = false,

    /// Create a new private 0600 file directly in `dir` with 96 bits of OS randomness.
    pub fn createIn(allocator: std.mem.Allocator, dir: []const u8, prefix: []const u8) !TempFile {
        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            const hex = try randomHex24();
            const leaf = try std.fmt.allocPrint(allocator, ".{s}-{s}", .{ prefix, &hex });
            defer allocator.free(leaf);
            const full = try std.fs.path.join(allocator, &.{ dir, leaf });
            errdefer allocator.free(full);

            const full_z = try allocator.dupeSentinel(u8, full, 0);
            defer allocator.free(full_z);

            const rc = linux.open(
                full_z.ptr,
                .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true },
                0o600,
            );
            const e = linux.errno(rc);
            if (e == .EXIST) {
                allocator.free(full);
                continue;
            }
            if (e != .SUCCESS) return error.StagingCreateFailed;

            const fd: linux.fd_t = @intCast(rc);
            // Enforce exact 0600 regardless of ambient umask (fail closed)
            if (linux.errno(linux.fchmod(fd, 0o600)) != .SUCCESS) {
                _ = linux.close(fd);
                _ = linux.unlink(full_z.ptr);
                return error.StagingCreateFailed;
            }
            return .{
                .allocator = allocator,
                .path = full,
                .fd = fd,
                .armed = true,
                .closed = false,
            };
        }
        return error.StagingCreateFailed;
    }

    pub fn writeAll(self: *TempFile, data: []const u8) !void {
        var written: usize = 0;
        while (written < data.len) {
            const rc = linux.write(self.fd, data.ptr + written, data.len - written);
            const e = linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS) return error.WriteFailed;
            written += rc;
        }
    }

    pub fn setMode(self: *TempFile, mode: linux.mode_t) !void {
        if (linux.errno(linux.fchmod(self.fd, mode)) != .SUCCESS) return error.ChmodFailed;
    }

    /// Atomically move the staging file to `dest` (replacing final component, never following symlink).
    pub fn persist(self: *TempFile, dest: []const u8) !void {
        const src_z = try self.allocator.dupeSentinel(u8, self.path, 0);
        defer self.allocator.free(src_z);
        const dst_z = try self.allocator.dupeSentinel(u8, dest, 0);
        defer self.allocator.free(dst_z);

        if (!self.closed) {
            _ = linux.close(self.fd);
            self.closed = true;
        }
        if (linux.errno(linux.rename(src_z.ptr, dst_z.ptr)) != .SUCCESS) {
            return error.RenameFailed;
        }
        self.armed = false;
    }

    pub fn deinit(self: *TempFile) void {
        if (!self.closed) {
            _ = linux.close(self.fd);
            self.closed = true;
        }
        if (self.armed) {
            if (self.allocator.dupeSentinel(u8, self.path, 0)) |pz| {
                defer self.allocator.free(pz);
                _ = linux.unlink(pz.ptr);
            } else |_| {}
        }
        self.allocator.free(self.path);
        self.* = undefined;
    }
};

fn randomHex24() ![24]u8 {
    var raw: [12]u8 = undefined;
    var filled: usize = 0;
    while (filled < raw.len) {
        const rc = linux.getrandom(raw[filled..].ptr, raw.len - filled, 0);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS or rc == 0) return error.RandomFailed;
        filled += rc;
    }
    const alphabet = "0123456789abcdef";
    var out: [24]u8 = undefined;
    for (raw, 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out;
}

test "TempFile creates 0600 staging file, deletes on drop, and persists atomically" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const safety_fs = @import("../safety/fs.zig");

    const pid = std.c.getpid();
    const ns: u128 = @bitCast(@as(i128, std.Io.Clock.real.now(io).nanoseconds));
    const dir = try std.fmt.allocPrint(gpa, "/tmp/pakmap-scratch-test-{d}-{d}", .{ pid, ns });
    defer {
        const dz = gpa.dupeSentinel(u8, dir, 0) catch unreachable;
        defer gpa.free(dz);
        _ = linux.rmdir(dz.ptr);
        gpa.free(dir);
    }
    try safety_fs.createPrivateDir(gpa, dir);

    // Unpersisted file is removed on deinit
    var dropped_path: []u8 = undefined;
    {
        var tf = try TempFile.createIn(gpa, dir, "stage");
        defer tf.deinit();
        dropped_path = try gpa.dupe(u8, tf.path);
        const st = try std.Io.Dir.cwd().statFile(io, tf.path, .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(u64, 0), st.size);
        try std.testing.expect(std.mem.startsWith(u8, std.fs.path.basename(tf.path), ".stage-"));
    }
    defer gpa.free(dropped_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, dropped_path, .{}));

    // Persisted file survives at dest
    const dest = try std.fs.path.join(gpa, &.{ dir, "final.bin" });
    defer {
        const dz = gpa.dupeSentinel(u8, dest, 0) catch unreachable;
        defer gpa.free(dz);
        _ = linux.unlink(dz.ptr);
        gpa.free(dest);
    }
    {
        var tf = try TempFile.createIn(gpa, dir, "stage");
        defer tf.deinit();
        try tf.writeAll("payload");
        try tf.persist(dest);
    }
    const read_back = try std.Io.Dir.cwd().readFileAlloc(io, dest, gpa, .limited(64));
    defer gpa.free(read_back);
    try std.testing.expectEqualStrings("payload", read_back);
}
