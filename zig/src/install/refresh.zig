//! Pacman sync database refresh via `sudo pacman -Sy [--noconfirm]`.
//! Mirrors `src/install/refresh.rs`.
const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const process = @import("../process.zig");

pub const RefreshError = error{
    ReadonlyEnabled,
    SpawnFailed,
    PacmanFailed,
};

pub const RefreshArgs = struct {
    buf: [3][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const RefreshArgs) []const []const u8 {
        return self.buf[0..self.len];
    }
};

/// Pure arg builder after `sudo`, unit-testable without spawning sudo.
pub fn refreshCommandArgs(cfg: config.Config, environ_map: ?*const std.process.Environ.Map) RefreshArgs {
    var out: RefreshArgs = .{};
    out.buf[0] = "pacman";
    out.buf[1] = "-Sy";
    out.len = 2;
    if (cfg.refreshNoconfirm(environ_map)) {
        out.buf[2] = "--noconfirm";
        out.len = 3;
    }
    return out;
}

/// Refresh pacman sync databases via `sudo pacman -Sy` with inherited stdio.
pub fn refreshSyncDb(
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) RefreshError!void {
    if (cfg.isReadonly()) return error.ReadonlyEnabled;

    const cmd_args = refreshCommandArgs(cfg, environ_map);
    var argv: [4][]const u8 = undefined;
    argv[0] = "sudo";
    for (cmd_args.slice(), 0..) |a, i| argv[i + 1] = a;

    const st = process.runInteractive(io, argv[0 .. cmd_args.len + 1], null) catch
        return error.SpawnFailed;
    if (!st.success()) return error.PacmanFailed;
}

test "refreshCommandArgs respects noconfirm and readonly defense-in-depth" {
    const gpa = std.testing.allocator;
    var empty_env = std.process.Environ.Map.init(gpa);
    defer empty_env.deinit();

    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    const a1 = refreshCommandArgs(cfg, &empty_env);
    try std.testing.expectEqual(@as(usize, 2), a1.len);
    try std.testing.expectEqualStrings("-Sy", a1.slice()[1]);

    cfg.behavior.refresh_noconfirm = true;
    const a2 = refreshCommandArgs(cfg, &empty_env);
    try std.testing.expectEqual(@as(usize, 3), a2.len);
    try std.testing.expectEqualStrings("--noconfirm", a2.slice()[2]);

    cfg.behavior.readonly = true;
    try std.testing.expectError(error.ReadonlyEnabled, refreshSyncDb(std.testing.io, cfg, &empty_env));
}
