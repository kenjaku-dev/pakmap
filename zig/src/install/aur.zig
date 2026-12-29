//! AUR package installation via `git clone`/`pull` + bounded sanitized PKGBUILD review
//! + TOCTOU identity check + `makepkg -si`. Mirrors `src/install/aur.rs`.
const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const diff = @import("../diff.zig");
const model = @import("../model.zig");
const process = @import("../process.zig");
const safety_fs = @import("../safety/fs.zig");
const safety_names = @import("../safety/names.zig");
const safety_text = @import("../safety/text.zig");

pub const AurInstallError = error{
    RunningAsRoot,
    EmptyPackageName,
    InvalidPackageName,
    CacheDirRejected,
    CloneDirRejected,
    GitCloneFailed,
    PkgbuildRejected,
    PkgbuildChanged,
    MakepkgSpawnFailed,
    MakepkgFailed,
    OutOfMemory,
};

fn stderrPrint(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

/// Install an AUR package: refuses root, validates package name, ensures private 0700
/// cache/clone dirs, clones/pulls bounded, shows diff + sanitized bounded PKGBUILD in pager,
/// optionally runs namcap/shellcheck, verifies PKGBUILD identity (CWE-367), and runs `makepkg -si`.
pub fn installAurPackage(
    allocator: std.mem.Allocator,
    io: Io,
    pkg: model.Package,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
) AurInstallError!void {
    // Safety: makepkg must never run as root
    if (std.c.geteuid() == 0) return error.RunningAsRoot;

    const name = std.mem.trim(u8, pkg.name, " \t\r\n");
    if (name.len == 0) return error.EmptyPackageName;
    safety_names.validatePackageName(name) catch return error.InvalidPackageName;

    const cache_base = safety_fs.ensureCacheBase(allocator, cfg.behavior.cache_dir, environ_map) catch
        return error.CacheDirRejected;
    defer allocator.free(cache_base);

    const clone_dir = try std.fs.path.join(allocator, &.{ cache_base, name });
    defer allocator.free(clone_dir);

    safety_fs.ensurePrivateDirIfExists(allocator, clone_dir) catch return error.CloneDirRejected;

    const clone_exists = blk: {
        if (Io.Dir.cwd().statFile(io, clone_dir, .{ .follow_symlinks = false })) |_| {
            break :blk true;
        } else |_| {
            break :blk false;
        }
    };

    if (clone_exists) {
        stderrPrint(io, "Updating existing clone {s} ...\n", .{clone_dir});
        const pulled = if (process.statusInheritBounded(
            io,
            &.{ "git", "-C", clone_dir, "pull", "--ff-only" },
            process.clone_timeout_ms,
        )) |st| st.success() else false;
        if (!pulled) {
            stderrPrint(io, "git pull failed, continuing with existing clone...\n", .{});
        }
    } else {
        const url = try std.fmt.allocPrint(allocator, "https://aur.archlinux.org/{s}.git", .{name});
        defer allocator.free(url);
        stderrPrint(io, "Cloning {s} ...\n", .{url});
        const cloned = if (process.statusInheritBounded(
            io,
            &.{ "git", "clone", "--", url, clone_dir },
            process.clone_timeout_ms,
        )) |st| st.success() else false;
        if (!cloned) return error.GitCloneFailed;
    }

    // Show cached vs pulled diff first (paru/yay review pattern)
    if (diff.gitDiffCached(allocator, io, cache_base, name) catch null) |d| {
        defer allocator.free(d);
        stderrPrint(io, "\n--- PKGBUILD diff (cached vs pulled) ---\n", .{});
        diff.showInPager(allocator, io, d, cfg.behavior.diff_pager, null, environ_map);
        stderrPrint(io, "--- end diff ---\n\n", .{});
    }

    // Capture PKGBUILD identity before review, then display bounded sanitized content
    const pkgbuild = try std.fs.path.join(allocator, &.{ clone_dir, "PKGBUILD" });
    defer allocator.free(pkgbuild);

    const review_identity = safety_fs.tryRegularFileIdentity(allocator, pkgbuild) catch
        return error.PkgbuildRejected;

    if (review_identity != null) {
        stderrPrint(io, "\n--- PKGBUILD: {s} ---\n", .{pkgbuild});
        var bounded = safety_fs.readTextBounded(allocator, pkgbuild, safety_fs.pkgbuild_read_cap) catch
            return error.PkgbuildRejected;
        defer bounded.deinit(allocator);

        const shown = try safety_text.sanitizeTerminal(allocator, bounded.text);
        defer allocator.free(shown);
        diff.showInPager(allocator, io, shown, cfg.behavior.diff_pager, "sh", environ_map);

        if (bounded.truncated) {
            stderrPrint(
                io,
                "[PKGBUILD review shows the first 256 KiB — full file: https://aur.archlinux.org/packages/{s}]\n",
                .{name},
            );
        }
        stderrPrint(io, "--- end PKGBUILD ---\n\n", .{});

        if (process.hasTool(allocator, "namcap", environ_map)) {
            stderrPrint(io, "Running namcap audit...\n", .{});
            _ = process.runInteractive(io, &.{ "namcap", pkgbuild }, null) catch {};
        }
        if (process.hasTool(allocator, "shellcheck", environ_map)) {
            stderrPrint(io, "Running shellcheck...\n", .{});
            _ = process.runInteractive(
                io,
                &.{ "shellcheck", "--shell=bash", "--exclude=SC2034,SC2154,SC2164", pkgbuild },
                null,
            ) catch {};
        }
    } else {
        stderrPrint(io, "Warning: PKGBUILD not found in {s}\n", .{clone_dir});
    }

    // CWE-367 part 2: re-verify identity right before running makepkg
    if (review_identity) |id| {
        safety_fs.assertUnchanged(allocator, pkgbuild, id) catch return error.PkgbuildChanged;
    }

    const noconfirm = cfg.makepkgNoconfirm(environ_map);
    stderrPrint(
        io,
        "\nBuilding and installing {s} with makepkg -si{s} ...\n",
        .{ name, if (noconfirm) " --noconfirm" else "" },
    );

    const argv: []const []const u8 = if (noconfirm)
        &.{ "makepkg", "-si", "--noconfirm" }
    else
        &.{ "makepkg", "-si" };

    const st = process.runInteractive(io, argv, clone_dir) catch return error.MakepkgSpawnFailed;
    if (!st.success()) return error.MakepkgFailed;

    stderrPrint(io, "\n✓ AUR package {s} installed\n", .{name});
}

test "option-shaped and traversal names rejected before clone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    const bad_names = [_][]const u8{
        "-Syu",
        "--needed",
        "-s",
        ".hidden",
        "../evil",
        "a/b",
        "two..dots",
        "",
    };
    for (bad_names) |bad| {
        var p = try model.Package.minimal(gpa, bad, "1.0", "aur");
        defer p.deinit(gpa);
        const res = installAurPackage(gpa, io, p, cfg, null);
        try std.testing.expect(std.meta.isError(res));
    }
}
