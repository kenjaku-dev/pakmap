//! Package removal via `sudo pacman <flag> [--noconfirm] -- <name>`.
//! Mirrors `src/install/remove.rs`.
const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const process = @import("../process.zig");
const safety_names = @import("../safety/names.zig");

pub const RemoveError = error{
    EmptyPackageName,
    InvalidPackageName,
    NotInstalled,
    SpawnFailed,
    PacmanFailed,
};

/// Remove an installed pacman package using the allowlisted `cfg.removeFlagArg()`.
pub fn removePackageWithConfig(
    allocator: std.mem.Allocator,
    io: Io,
    raw_name: []const u8,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) RemoveError!void {
    const name = std.mem.trim(u8, raw_name, " \t\r\n");
    if (name.len == 0) return error.EmptyPackageName;
    safety_names.validatePackageName(name) catch return error.InvalidPackageName;

    // Must be installed (bounded check)
    const installed = blk: {
        if (process.outputBounded(allocator, io, &.{ "pacman", "-Q", "--", name }, process.quick_timeout_ms)) |out_val| {
            var out = out_val;
            defer out.deinit(allocator);
            break :blk out.status.success();
        }
        break :blk false;
    };
    if (!installed) return error.NotInstalled;

    // Best-effort bounded preview via `pacman -Qi -- <name>`
    _ = process.statusInheritBounded(io, &.{ "pacman", "-Qi", "--", name }, process.quick_timeout_ms);

    const flag = cfg.removeFlagArg();
    const noconfirm = cfg.removeNoconfirm(environ_map);

    var argv_buf: [6][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = "sudo";
    argc += 1;
    argv_buf[argc] = "pacman";
    argc += 1;
    argv_buf[argc] = flag;
    argc += 1;
    if (noconfirm) {
        argv_buf[argc] = "--noconfirm";
        argc += 1;
    }
    argv_buf[argc] = "--";
    argc += 1;
    argv_buf[argc] = name;
    argc += 1;

    const st = process.runInteractive(io, argv_buf[0..argc], null) catch return error.SpawnFailed;
    if (!st.success()) return error.PacmanFailed;
}

test "empty, traversal, and option-shaped names rejected before spawn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    const bad_names = [_][]const u8{
        "",
        "   ",
        "../evil",
        "a/b",
        "a\\b",
        "a..b..c..",
        "..",
        "foo\x00bar",
        "-Syu",
        "--needed",
        "-Rs",
        ".hidden",
        "foo bar",
        "çok",
    };
    for (bad_names) |bad| {
        const res = removePackageWithConfig(gpa, io, bad, cfg, null);
        try std.testing.expect(std.meta.isError(res));
    }
}
