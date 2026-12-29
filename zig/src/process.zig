//! Bounded subprocess runner (perf P2 + resilience-failure bulkhead).
//! Mirrors `src/process.rs` 1:1:
//! - `QUICK_TIMEOUT = 15s`, `NETWORK_TIMEOUT = 30s`, `CLONE_TIMEOUT = 300s`
//! - Concurrent drain threads for stdout + stderr so >64 KiB output never deadlocks
//! - `PIPE_CAP_BYTES = 8 MiB` retention cap per stream (draining continues past cap)
//! - `DRAIN_GRACE = 2s`: abandons stalled drainers (e.g. grandchild holding pipe) safely via refcount
//! - Bounded wait with `SIGKILL` + blocking `waitpid` reap on expiry (no zombies)
//! - Pure-Zig `hasTool()` PATH scan (never shells out to external `which`)
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;

pub const quick_timeout_ms: u64 = 15 * 1000;
pub const network_timeout_ms: u64 = 30 * 1000;
pub const clone_timeout_ms: u64 = 300 * 1000;

/// Per-stream retained bytes (8 MiB). Past this cap, draining continues so the
/// child pipe never stalls, while retained bytes stay capped.
pub const pipe_cap_bytes: usize = 8 * 1024 * 1024;

/// Grace period for drain threads after child exit before detaching/abandoning.
pub const drain_grace_ms: u64 = 2 * 1000;

const poll_interval_ns: i64 = 50 * std.time.ns_per_ms;
const drain_chunk_bytes: usize = 32 * 1024;

pub const ExitStatus = struct {
    exit_code: ?u8 = null,
    signal: ?u32 = null,

    pub fn success(self: ExitStatus) bool {
        return self.exit_code != null and self.exit_code.? == 0 and self.signal == null;
    }
};

pub const BoundedOutput = struct {
    status: ExitStatus,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *BoundedOutput, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }
};

/// Pure-Zig PATH scan (no external `which`). Rejects empty names, `/`, and NUL.
pub fn hasTool(
    allocator: std.mem.Allocator,
    name: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) bool {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (std.mem.indexOfAny(u8, trimmed, "/\x00") != null) return false;

    const path_env: []const u8 = if (environ_map) |env|
        (env.get("PATH") orelse return false)
    else
        (std.mem.span(std.c.getenv("PATH") orelse return false));

    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const base = if (dir.len == 0) "." else dir;
        const full = std.fs.path.join(allocator, &.{ base, trimmed }) catch continue;
        defer allocator.free(full);
        if (isExecutableFile(allocator, full)) return true;
    }
    return false;
}

fn isExecutableFile(allocator: std.mem.Allocator, path: []const u8) bool {
    const pz = allocator.dupeSentinel(u8, path, 0) catch return false;
    defer allocator.free(pz);

    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true };
    const rc = linux.statx(linux.AT.FDCWD, pz.ptr, 0, mask, &st);
    if (linux.errno(rc) != .SUCCESS) return false;
    return linux.S.ISREG(st.mode) and (st.mode & 0o111) != 0;
}

fn parseWaitStatus(raw: i32) ExitStatus {
    const u: u32 = @bitCast(raw);
    if ((u & 0x7f) == 0) {
        return .{ .exit_code = @intCast((u >> 8) & 0xff) };
    }
    return .{ .signal = u & 0x7f };
}

fn waitBounded(io: Io, pid: linux.pid_t, timeout_ms: u64) ?ExitStatus {
    const start_ns = Io.Clock.awake.now(io).nanoseconds;
    const budget_ns: i96 = @as(i96, @intCast(timeout_ms)) * std.time.ns_per_ms;

    while (true) {
        var status: i32 = 0;
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        const err = linux.errno(rc);
        if (err == .SUCCESS and rc > 0) {
            return parseWaitStatus(status);
        }
        if (err != .SUCCESS and err != .INTR) {
            return null;
        }

        const elapsed = Io.Clock.awake.now(io).nanoseconds - start_ns;
        if (elapsed >= budget_ns) {
            _ = linux.kill(pid, linux.SIG.KILL);
            var reap_status: i32 = 0;
            while (true) {
                const rrc = linux.waitpid(pid, &reap_status, 0);
                if (linux.errno(rrc) != .INTR) break;
            }
            return null;
        }

        io.sleep(Io.Duration.fromNanoseconds(poll_interval_ns), .awake) catch {};
    }
}

/// Poll-driven pipe drainer: reads concurrently while child runs, respects `PIPE_CAP_BYTES`
/// (continues draining past cap so child never stalls), and exits cleanly within <=50ms when
/// `abort` is set after `DRAIN_GRACE` (even if a grandchild still holds the write end open).
const DrainState = struct {
    allocator: std.mem.Allocator,
    fd: linux.fd_t,
    buf: std.ArrayList(u8) = .empty,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    abort: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *DrainState) void {
        defer {
            _ = linux.close(self.fd);
            self.done.store(true, .release);
        }
        var chunk: [drain_chunk_bytes]u8 = undefined;
        while (!self.abort.load(.acquire)) {
            var pfd = [_]linux.pollfd{.{
                .fd = self.fd,
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            const prc = linux.poll(&pfd, 1, 50);
            const perr = linux.errno(prc);
            if (perr == .INTR) continue;
            if (perr != .SUCCESS) break;
            if (prc == 0) continue; // 50ms timeout: re-check abort flag

            if ((pfd[0].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) {
                const rc = linux.read(self.fd, &chunk, chunk.len);
                const err = linux.errno(rc);
                if (err == .INTR) continue;
                if (err != .SUCCESS or rc == 0) break;

                if (self.buf.items.len < pipe_cap_bytes) {
                    const keep = @min(rc, pipe_cap_bytes - self.buf.items.len);
                    self.buf.appendSlice(self.allocator, chunk[0..keep]) catch {};
                }
            } else if ((pfd[0].revents & linux.POLL.NVAL) != 0) {
                break;
            }
        }
    }
};

fn awaitDrainerWithGrace(io: Io, maybe_thread: ?std.Thread, drain: *DrainState, deadline_ns: i96) void {
    const thread = maybe_thread orelse return;
    while (!drain.done.load(.acquire)) {
        if (Io.Clock.awake.now(io).nanoseconds >= deadline_ns) {
            drain.abort.store(true, .release);
            break;
        }
        io.sleep(Io.Duration.fromNanoseconds(10 * std.time.ns_per_ms), .awake) catch break;
    }
    thread.join();
}

/// Captured-output bounded spawn with stdin ignored. Returns `null` on spawn failure or timeout.
pub fn outputBounded(
    allocator: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    timeout_ms: u64,
) ?BoundedOutput {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return null;

    const out_fd = child.stdout.?.handle;
    const err_fd = child.stderr.?.handle;
    child.stdout = null;
    child.stderr = null;

    const pid = child.id orelse {
        _ = linux.close(out_fd);
        _ = linux.close(err_fd);
        return null;
    };

    var out_state: DrainState = .{ .allocator = allocator, .fd = out_fd };
    var err_state: DrainState = .{ .allocator = allocator, .fd = err_fd };

    const out_thread = std.Thread.spawn(.{}, DrainState.run, .{&out_state}) catch null;
    if (out_thread == null) _ = linux.close(out_fd);
    const err_thread = std.Thread.spawn(.{}, DrainState.run, .{&err_state}) catch null;
    if (err_thread == null) _ = linux.close(err_fd);

    const status = waitBounded(io, pid, timeout_ms);
    child.id = null;

    const deadline_ns = Io.Clock.awake.now(io).nanoseconds + (@as(i96, drain_grace_ms) * std.time.ns_per_ms);
    awaitDrainerWithGrace(io, out_thread, &out_state, deadline_ns);
    awaitDrainerWithGrace(io, err_thread, &err_state, deadline_ns);

    if (status) |st| {
        const stdout_slice = out_state.buf.toOwnedSlice(allocator) catch {
            out_state.buf.deinit(allocator);
            err_state.buf.deinit(allocator);
            return null;
        };
        const stderr_slice = err_state.buf.toOwnedSlice(allocator) catch {
            allocator.free(stdout_slice);
            err_state.buf.deinit(allocator);
            return null;
        };
        return .{
            .status = st,
            .stdout = stdout_slice,
            .stderr = stderr_slice,
        };
    }

    out_state.buf.deinit(allocator);
    err_state.buf.deinit(allocator);
    return null;
}

/// Inherited-stdio bounded spawn (user sees progress/prompts). Returns `null` on spawn failure/timeout.
pub fn statusInheritBounded(
    io: Io,
    argv: []const []const u8,
    timeout_ms: u64,
) ?ExitStatus {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return null;
    const pid = child.id orelse return null;
    const st = waitBounded(io, pid, timeout_ms);
    child.id = null;
    return st;
}

/// Silent bounded spawn returning only exit status (`git fetch --quiet`, `flatpak info`).
pub fn statusNullBounded(
    io: Io,
    argv: []const []const u8,
    timeout_ms: u64,
) ?ExitStatus {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return null;
    const pid = child.id orelse return null;
    const st = waitBounded(io, pid, timeout_ms);
    child.id = null;
    return st;
}

/// Unbounded interactive command with inherited stdio (for `sudo pacman`, `makepkg -si`,
/// `sudo paccache -r`, `namcap`, `shellcheck`). Optional `cwd_path` changes child directory.
pub fn runInteractive(
    io: Io,
    argv: []const []const u8,
    cwd_path: ?[]const u8,
) !ExitStatus {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return error.SpawnFailed;

    const term = child.wait(io) catch return error.WaitFailed;
    return switch (term) {
        .exited => |code| .{ .exit_code = code },
        .signal => |sig| .{ .signal = @backingInt(sig) },
        .stopped => |sig| .{ .signal = @backingInt(sig) },
        .unknown => .{},
    };
}

test "outputBounded handles true, false, missing binary, and stdout capture" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ok = outputBounded(gpa, io, &.{"true"}, 5000).?;
    defer ok.deinit(gpa);
    try std.testing.expect(ok.status.success());

    var fail = outputBounded(gpa, io, &.{"false"}, 5000).?;
    defer fail.deinit(gpa);
    try std.testing.expect(!fail.status.success());

    try std.testing.expect(outputBounded(gpa, io, &.{"definitely-not-a-binary-xyz"}, 5000) == null);
    try std.testing.expect(statusNullBounded(io, &.{"definitely-not-a-binary-xyz"}, 5000) == null);

    var echoed = outputBounded(gpa, io, &.{ "echo", "hello-pakmap" }, 5000).?;
    defer echoed.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, echoed.stdout, "hello-pakmap") != null);
}

test "sleep hits timeout fast and reaps child" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const start_ns = Io.Clock.awake.now(io).nanoseconds;
    try std.testing.expect(outputBounded(gpa, io, &.{ "sleep", "30" }, 200) == null);
    const elapsed_ms = @divFloor(Io.Clock.awake.now(io).nanoseconds - start_ns, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < 5000);
}

test "hasTool finds sh and rejects invalid names" {
    const gpa = std.testing.allocator;
    try std.testing.expect(hasTool(gpa, "sh", null));
    try std.testing.expect(!hasTool(gpa, "definitely-not-a-binary-xyz", null));
    try std.testing.expect(!hasTool(gpa, "", null));
    try std.testing.expect(!hasTool(gpa, "   ", null));
    try std.testing.expect(!hasTool(gpa, "a/b", null));
    try std.testing.expect(!hasTool(gpa, "foo\x00bar", null));
}

test "chaos shim: fake executable in custom PATH dir fails open on garbage, exit-1, and hang" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const safety_fs = @import("safety/fs.zig");

    const pid = std.c.getpid();
    const ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(io).nanoseconds));
    const shim_dir = try std.fmt.allocPrint(gpa, "/tmp/pakmap-chaos-{d}-{d}", .{ pid, ns });
    defer gpa.free(shim_dir);
    try safety_fs.createPrivateDir(gpa, shim_dir);

    const shim_path = try std.fs.path.join(gpa, &.{ shim_dir, "fake-tool" });
    defer gpa.free(shim_path);
    const script =
        \\#!/bin/sh
        \\case "$1" in
        \\  garbage) echo "not-valid-anything ###" ; exit 0 ;;
        \\  fail) echo "boom" >&2 ; exit 1 ;;
        \\  hang) sleep 30 ;;
        \\esac
        \\
    ;
    try safety_fs.atomicWrite(gpa, io, shim_path, script);
    const spz = try gpa.dupeSentinel(u8, shim_path, 0);
    defer gpa.free(spz);
    _ = linux.chmod(spz.ptr, 0o700);
    defer {
        _ = linux.unlink(spz.ptr);
        const sdz = gpa.dupeSentinel(u8, shim_dir, 0) catch unreachable;
        defer gpa.free(sdz);
        _ = linux.rmdir(sdz.ptr);
    }

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("PATH", shim_dir);
    try std.testing.expect(hasTool(gpa, "fake-tool", &env_map));
    try std.testing.expect(!hasTool(gpa, "nonexistent-tool", &env_map));

    var g = outputBounded(gpa, io, &.{ shim_path, "garbage" }, 5000).?;
    defer g.deinit(gpa);
    try std.testing.expect(g.status.success());

    var f = outputBounded(gpa, io, &.{ shim_path, "fail" }, 5000).?;
    defer f.deinit(gpa);
    try std.testing.expect(!f.status.success());

    try std.testing.expect(outputBounded(gpa, io, &.{ shim_path, "hang" }, 200) == null);
}

test "big stdout and stderr (>64KiB) drain without deadlock" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var out = outputBounded(
        gpa,
        io,
        &.{ "sh", "-c", "dd if=/dev/zero bs=1024 count=300 2>/dev/null; echo MARK" },
        10_000,
    ).?;
    defer out.deinit(gpa);
    try std.testing.expect(out.status.success());
    try std.testing.expectEqual(@as(usize, 300 * 1024 + 5), out.stdout.len);
    try std.testing.expect(std.mem.endsWith(u8, out.stdout, "MARK\n"));

    var err_out = outputBounded(
        gpa,
        io,
        &.{ "sh", "-c", "head -c 300000 /dev/zero 1>&2; echo ERRMARK 1>&2" },
        10_000,
    ).?;
    defer err_out.deinit(gpa);
    try std.testing.expect(err_out.status.success());
    try std.testing.expectEqual(@as(usize, 300_000 + 8), err_out.stderr.len);
    try std.testing.expect(std.mem.endsWith(u8, err_out.stderr, "ERRMARK\n"));
}

test "runaway 20 MiB stdout is capped at 8 MiB while child still exits 0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var out = outputBounded(
        gpa,
        io,
        &.{ "dd", "if=/dev/zero", "bs=1M", "count=20" },
        30_000,
    ).?;
    defer out.deinit(gpa);
    try std.testing.expect(out.status.success());
    try std.testing.expectEqual(pipe_cap_bytes, out.stdout.len);
}
