//! Full system upgrade via `sudo pacman -Syu [--noconfirm]`.
//! Mirrors `src/install/upgrade.rs`.
const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const process = @import("../process.zig");

pub const UpgradeError = error{
    ReadonlyEnabled,
    SpawnFailed,
    PacmanFailed,
};

pub const UpgradeArgs = struct {
    buf: [3][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const UpgradeArgs) []const []const u8 {
        return self.buf[0..self.len];
    }
};

/// Pure arg builder after `sudo`, unit-testable without spawning sudo.
pub fn upgradeCommandArgs(cfg: config.Config, environ_map: ?*const std.process.Environ.Map) UpgradeArgs {
    var out: UpgradeArgs = .{};
    out.buf[0] = "pacman";
    out.buf[1] = "-Syu";
    out.len = 2;
    if (cfg.upgradeNoconfirm(environ_map)) {
        out.buf[2] = "--noconfirm";
        out.len = 3;
    }
    return out;
}

/// Full system upgrade via `sudo pacman -Syu` with inherited stdio.
pub fn upgradeSystem(
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) UpgradeError!void {
    if (cfg.isReadonly()) return error.ReadonlyEnabled;

    const cmd_args = upgradeCommandArgs(cfg, environ_map);
    var argv: [4][]const u8 = undefined;
    argv[0] = "sudo";
    for (cmd_args.slice(), 0..) |a, i| argv[i + 1] = a;

    const st = process.runInteractive(io, argv[0 .. cmd_args.len + 1], null) catch
        return error.SpawnFailed;
    if (!st.success()) return error.PacmanFailed;
}

test "upgradeCommandArgs respects noconfirm and readonly defense-in-depth" {
    const gpa = std.testing.allocator;
    var empty_env = std.process.Environ.Map.init(gpa);
    defer empty_env.deinit();

    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    const a1 = upgradeCommandArgs(cfg, &empty_env);
    try std.testing.expectEqual(@as(usize, 2), a1.len);
    try std.testing.expectEqualStrings("pacman", a1.slice()[0]);
    try std.testing.expectEqualStrings("-Syu", a1.slice()[1]);

    cfg.behavior.upgrade_noconfirm = true;
    const a2 = upgradeCommandArgs(cfg, &empty_env);
    try std.testing.expectEqual(@as(usize, 3), a2.len);
    try std.testing.expectEqualStrings("--noconfirm", a2.slice()[2]);

    cfg.behavior.readonly = true;
    try std.testing.expectError(error.ReadonlyEnabled, upgradeSystem(std.testing.io, cfg, &empty_env));
}
