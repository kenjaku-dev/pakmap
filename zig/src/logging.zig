//! Logging directive resolution and file-only TUI log target (mirrors `src/logging.rs`).
//! Layering: `RUST_LOG`/`PAKMAP_LOG` env > `--verbose` ladder > `debug.log_level` (unknown -> warn).
const std = @import("std");
const linux = std.os.linux;

const valid_levels = [_][]const u8{ "off", "error", "warn", "info", "debug", "trace" };

var g_tui_active: std.atomic.Value(bool) = .init(false);
var g_tui_paused: std.atomic.Value(bool) = .init(false);
var g_tui_log_fd: std.atomic.Value(i32) = .init(-1);

pub fn setTuiActive(active: bool, file_fd: ?linux.fd_t) void {
    if (active) {
        g_tui_log_fd.store(if (file_fd) |fd| @intCast(fd) else -1, .release);
        g_tui_paused.store(false, .release);
        g_tui_active.store(true, .release);
    } else {
        g_tui_active.store(false, .release);
        g_tui_paused.store(false, .release);
        g_tui_log_fd.store(-1, .release);
    }
}

pub fn setTuiPaused(paused: bool) void {
    g_tui_paused.store(paused, .release);
}

pub fn isTuiSilenced() bool {
    return g_tui_active.load(.acquire) and !g_tui_paused.load(.acquire);
}

fn writeAllFd(fd: linux.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(fd, data.ptr + off, data.len - off);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return;
        off += rc;
    }
}

/// Custom `std_options.logFn`: routes logs to stderr in CLI mode, and NEVER to stderr
/// while the interactive TUI owns the alternate screen (writes only to `debug.log_file` if set).
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (isTuiSilenced()) {
        const fd = g_tui_log_fd.load(.acquire);
        if (fd < 0) return;
        var buf: [1024]u8 = undefined;
        const prefix = "[" ++ comptime level.asText() ++ "] ";
        const line = std.fmt.bufPrint(&buf, prefix ++ format ++ "\n", args) catch return;
        writeAllFd(@intCast(fd), line);
        return;
    }
    std.log.defaultLog(level, scope, format, args);
}

/// Resolved log directive string: non-blank env wins, else verbose ladder (1=info, 2=debug, 3+=trace),
/// else configured level (unknown fails open to "warn").
pub fn resolveLogDirective(
    allocator: std.mem.Allocator,
    configured: []const u8,
    verbose: u8,
    env_override: ?[]const u8,
) ![]u8 {
    if (env_override) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }
    return switch (verbose) {
        0 => blk: {
            const t = std.mem.trim(u8, configured, " \t\r\n");
            for (valid_levels) |lvl| {
                if (std.mem.eql(u8, t, lvl)) break :blk try allocator.dupe(u8, t);
            }
            break :blk try allocator.dupe(u8, "warn");
        },
        1 => try allocator.dupe(u8, "info"),
        2 => try allocator.dupe(u8, "debug"),
        else => try allocator.dupe(u8, "trace"),
    };
}

/// Open configured log file for appending (`O_NOFOLLOW`, `0o600`). Returns `null` when unset,
/// symlinked, or unwritable (degrades cleanly, never a boot failure).
pub fn openLogFileFd(allocator: std.mem.Allocator, path: ?[]const u8) ?linux.fd_t {
    const raw = path orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;

    const pz = allocator.dupeSentinel(u8, trimmed, 0) catch return null;
    defer allocator.free(pz);

    const rc = linux.open(
        pz.ptr,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .CLOEXEC = true },
        0o600,
    );
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

pub const TuiLogSink = struct {
    fd: linux.fd_t,
    directive: []u8,

    pub fn deinit(self: *TuiLogSink, allocator: std.mem.Allocator) void {
        _ = linux.close(self.fd);
        allocator.free(self.directive);
        self.* = undefined;
    }
};

/// TUI-boot logging: NEVER stderr (the alt screen owns it). Returns a file sink only
/// when `debug.log_file` is set and opens cleanly; best-effort silent otherwise.
pub fn initTuiLogging(
    allocator: std.mem.Allocator,
    log_level: []const u8,
    log_file: ?[]const u8,
    verbose: u8,
    env_override: ?[]const u8,
) ?TuiLogSink {
    const fd = openLogFileFd(allocator, log_file) orelse return null;
    const directive = resolveLogDirective(allocator, log_level, verbose, env_override) catch {
        _ = linux.close(fd);
        return null;
    };
    return .{ .fd = fd, .directive = directive };
}

test "resolveLogDirective honors env > verbose > config > warn fallback" {
    const gpa = std.testing.allocator;

    const r1 = try resolveLogDirective(gpa, "warn", 2, "trace");
    defer gpa.free(r1);
    try std.testing.expectEqualStrings("trace", r1);

    const r2 = try resolveLogDirective(gpa, "debug", 0, "   ");
    defer gpa.free(r2);
    try std.testing.expectEqualStrings("debug", r2);

    const r3 = try resolveLogDirective(gpa, "trace", 1, null);
    defer gpa.free(r3);
    try std.testing.expectEqualStrings("info", r3);

    const r4 = try resolveLogDirective(gpa, "trace", 3, null);
    defer gpa.free(r4);
    try std.testing.expectEqualStrings("trace", r4);

    const r5 = try resolveLogDirective(gpa, "banana", 0, null);
    defer gpa.free(r5);
    try std.testing.expectEqualStrings("warn", r5);

    const r6 = try resolveLogDirective(gpa, "INFO", 0, null);
    defer gpa.free(r6);
    try std.testing.expectEqualStrings("warn", r6);
}

test "openLogFileFd returns null for unset or missing parent and initTuiLogging stays silent" {
    const gpa = std.testing.allocator;
    try std.testing.expect(openLogFileFd(gpa, null) == null);
    try std.testing.expect(openLogFileFd(gpa, "   ") == null);
    try std.testing.expect(openLogFileFd(gpa, "/nonexistent-dir-xyz/pakmap.log") == null);
    try std.testing.expect(initTuiLogging(gpa, "debug", null, 0, null) == null);
}
