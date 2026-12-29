//! Official repo package installation via `sudo pacman -S --needed -- <name>`.
//! Mirrors `src/install/repo.rs`.
const std = @import("std");
const Io = std.Io;
const process = @import("../process.zig");
const safety_names = @import("../safety/names.zig");

pub const RepoInstallError = error{
    EmptyPackageName,
    InvalidPackageName,
    SpawnFailed,
    PacmanFailed,
};

/// Install official repo package via `sudo pacman -S --needed -- <name>` inheriting stdio.
/// Refuses empty, option-shaped (`-Syu`), or traversal names before spawning anything.
pub fn installRepoPackage(
    allocator: std.mem.Allocator,
    io: Io,
    raw_name: []const u8,
) RepoInstallError!void {
    const name = std.mem.trim(u8, raw_name, " \t\r\n");
    if (name.len == 0) return error.EmptyPackageName;
    safety_names.validatePackageName(name) catch return error.InvalidPackageName;

    // Optional info check: bounded pacman -Q -- <name>
    const already = blk: {
        if (process.outputBounded(allocator, io, &.{ "pacman", "-Q", "--", name }, process.quick_timeout_ms)) |out_val| {
            var out = out_val;
            defer out.deinit(allocator);
            break :blk out.status.success();
        }
        break :blk false;
    };
    if (already) {
        var err_buf: [512]u8 = undefined;
        var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);
        err_w.interface.print("Package {s} already installed, reinstalling...\n", .{name}) catch {};
        err_w.interface.flush() catch {};
    }

    const st = process.runInteractive(
        io,
        &.{ "sudo", "pacman", "-S", "--needed", "--", name },
        null,
    ) catch return error.SpawnFailed;

    if (!st.success()) return error.PacmanFailed;
}

test "option-shaped and traversal names rejected before spawn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const bad_names = [_][]const u8{
        "-Syu",
        "--needed",
        "-s",
        ".hidden",
        "../evil",
        "a/b",
        "two..dots",
        "foo bar",
        "",
        "   ",
    };
    for (bad_names) |bad| {
        const res = installRepoPackage(gpa, io, bad);
        try std.testing.expect(std.meta.isError(res));
    }
}

test "real package names pass repo validation gate" {
    const ok_names = [_][]const u8{ "htop", "libsigc++", "0ad", "python-orjson" };
    for (ok_names) |ok| {
        try safety_names.validatePackageName(ok);
    }
}
