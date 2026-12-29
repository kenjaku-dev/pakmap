//! Backend timing helper (P1 perf observability — mirrors `src/timing.rs`).
const std = @import("std");
const Io = std.Io;

/// Calls slower than 2000ms are flagged as slow (warn-level).
pub const slow_ms: u128 = 2000;

pub fn isSlow(ms: u128) bool {
    return ms > slow_ms;
}

pub fn formatMessage(allocator: std.mem.Allocator, backend: []const u8, ms: u128, results: usize) ![]u8 {
    return try std.fmt.allocPrint(allocator, "backend {s} finished in {d}ms ({d} results)", .{ backend, ms, results });
}

pub const Timer = struct {
    backend: []const u8,
    start_ns: i96,

    pub fn start(io: Io, backend: []const u8) Timer {
        return .{
            .backend = backend,
            .start_ns = Io.Clock.awake.now(io).nanoseconds,
        };
    }

    pub fn elapsedMs(self: Timer, io: Io) u128 {
        const diff = Io.Clock.awake.now(io).nanoseconds - self.start_ns;
        if (diff <= 0) return 0;
        return @intCast(@divFloor(diff, std.time.ns_per_ms));
    }

    pub fn finish(self: Timer, io: Io, results: usize) void {
        const ms = self.elapsedMs(io);
        if (isSlow(ms)) {
            std.log.warn("backend {s} finished in {d}ms ({d} results) — over {d}ms budget", .{
                self.backend,
                ms,
                results,
                slow_ms,
            });
        } else {
            std.log.info("backend {s} finished in {d}ms ({d} results)", .{
                self.backend,
                ms,
                results,
            });
        }
    }
};

test "slow threshold and stable message format" {
    const gpa = std.testing.allocator;
    try std.testing.expect(!isSlow(0));
    try std.testing.expect(!isSlow(slow_ms));
    try std.testing.expect(isSlow(slow_ms + 1));

    const msg = try formatMessage(gpa, "aur-search", 123, 50);
    defer gpa.free(msg);
    try std.testing.expectEqualStrings("backend aur-search finished in 123ms (50 results)", msg);
}
