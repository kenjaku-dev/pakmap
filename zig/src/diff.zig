//! PKGBUILD cache path resolution, traversal guard, pure LCS line diff, and pager planning.
//! Mirrors `src/diff.rs`.
const std = @import("std");
const Io = std.Io;
const process = @import("process.zig");
const safety_fs = @import("safety/fs.zig");
const safety_names = @import("safety/names.zig");
const safety_text = @import("safety/text.zig");

/// Resolve pakmap cache base directory: custom > $XDG_CACHE_HOME/pakmap > $HOME/.cache/pakmap > /tmp/pakmap-<uid>.
pub fn cacheBase(
    allocator: std.mem.Allocator,
    custom_cache_dir: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    if (custom_cache_dir) |d| {
        const trimmed = std.mem.trim(u8, d, " \t\r\n");
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }
    if (environ_map) |env| {
        if (env.get("XDG_CACHE_HOME")) |xdg| {
            if (xdg.len > 0) return try std.fs.path.join(allocator, &.{ xdg, "pakmap" });
        }
        if (env.get("HOME")) |home| {
            if (home.len > 0) return try std.fs.path.join(allocator, &.{ home, ".cache", "pakmap" });
        }
    }
    return try safety_fs.perUserCacheFallback(allocator, environ_map);
}

/// Traversal-safe clone directory for a single validated package name.
pub fn cloneDirFor(
    allocator: std.mem.Allocator,
    base_dir: []const u8,
    name: []const u8,
) !?[]u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    safety_names.validatePackageName(trimmed) catch return null;
    return try std.fs.path.join(allocator, &.{ base_dir, trimmed });
}

/// Pure LCS line diff for PKGBUILD review: `- old` / `+ new` / `  unchanged`.
/// Capped at 600 lines per input and `max_lines` output lines.
pub fn renderDiff(
    allocator: std.mem.Allocator,
    old_text: []const u8,
    new_text: []const u8,
    max_lines: usize,
) ![]u8 {
    var a_list: std.ArrayList([]const u8) = .empty;
    defer a_list.deinit(allocator);
    var b_list: std.ArrayList([]const u8) = .empty;
    defer b_list.deinit(allocator);

    if (old_text.len > 0) {
        var it = std.mem.splitScalar(u8, old_text, '\n');
        while (it.next()) |line| {
            if (a_list.items.len >= 600) break;
            try a_list.append(allocator, line);
        }
        if (old_text[old_text.len - 1] == '\n' and a_list.items.len > 0 and a_list.items[a_list.items.len - 1].len == 0) {
            _ = a_list.pop();
        }
    }
    if (new_text.len > 0) {
        var it = std.mem.splitScalar(u8, new_text, '\n');
        while (it.next()) |line| {
            if (b_list.items.len >= 600) break;
            try b_list.append(allocator, line);
        }
        if (new_text[new_text.len - 1] == '\n' and b_list.items.len > 0 and b_list.items[b_list.items.len - 1].len == 0) {
            _ = b_list.pop();
        }
    }

    const a = a_list.items;
    const b = b_list.items;
    const n = a.len;
    const m = b.len;
    const stride = m + 1;

    const dp = try allocator.alloc(usize, (n + 1) * stride);
    defer allocator.free(dp);
    @memset(dp, 0);

    var ri: usize = n;
    while (ri > 0) {
        ri -= 1;
        var rj: usize = m;
        while (rj > 0) {
            rj -= 1;
            if (std.mem.eql(u8, a[ri], b[rj])) {
                dp[ri * stride + rj] = dp[(ri + 1) * stride + (rj + 1)] + 1;
            } else {
                dp[ri * stride + rj] = @max(dp[(ri + 1) * stride + rj], dp[ri * stride + (rj + 1)]);
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var emitted: usize = 0;
    var total_changes: usize = 0;

    var i: usize = 0;
    var j: usize = 0;
    while (i < n and j < m and emitted < max_lines) {
        if (std.mem.eql(u8, a[i], b[j])) {
            if (emitted > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, "  ");
            try out.appendSlice(allocator, a[i]);
            emitted += 1;
            i += 1;
            j += 1;
        } else if (dp[(i + 1) * stride + j] >= dp[i * stride + (j + 1)]) {
            if (emitted > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, "- ");
            try out.appendSlice(allocator, a[i]);
            emitted += 1;
            total_changes += 1;
            i += 1;
        } else {
            if (emitted > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, "+ ");
            try out.appendSlice(allocator, b[j]);
            emitted += 1;
            total_changes += 1;
            j += 1;
        }
    }
    while (i < n and emitted < max_lines) : (i += 1) {
        if (emitted > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, "- ");
        try out.appendSlice(allocator, a[i]);
        emitted += 1;
        total_changes += 1;
    }
    while (j < m and emitted < max_lines) : (j += 1) {
        if (emitted > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, "+ ");
        try out.appendSlice(allocator, b[j]);
        emitted += 1;
        total_changes += 1;
    }

    if (total_changes == 0) {
        out.deinit(allocator);
        return try allocator.dupe(u8, "No PKGBUILD changes.");
    }

    if (emitted >= max_lines) {
        const trailer = try std.fmt.allocPrint(allocator, "\n… truncated (showing {d} lines)", .{max_lines});
        defer allocator.free(trailer);
        try out.appendSlice(allocator, trailer);
    }

    return try out.toOwnedSlice(allocator);
}

/// Bounded `git fetch --quiet origin` inside an existing clone directory.
pub fn fetchUpstream(io: Io, dir_path: []const u8, timeout_secs: u64) bool {
    const st = process.statusNullBounded(
        io,
        &.{ "git", "-C", dir_path, "fetch", "--quiet", "origin" },
        @max(timeout_secs, 1) * 1000,
    ) orelse return false;
    return st.success();
}

/// Run `git diff -- PKGBUILD .SRCINFO` inside an existing clone dir (returns null if no clone/changes).
pub fn gitDiffCached(allocator: std.mem.Allocator, io: Io, base_dir: []const u8, name: []const u8) !?[]u8 {
    const dir_path = (try cloneDirFor(allocator, base_dir, name)) orelse return null;
    defer allocator.free(dir_path);

    const git_dir = try std.fs.path.join(allocator, &.{ dir_path, ".git" });
    defer allocator.free(git_dir);
    _ = Io.Dir.cwd().statFile(io, git_dir, .{}) catch return null;

    _ = fetchUpstream(io, dir_path, 15);

    var res = process.outputBounded(
        allocator,
        io,
        &.{ "git", "-C", dir_path, "diff", "--", "PKGBUILD", ".SRCINFO" },
        process.quick_timeout_ms,
    ) orelse return null;
    defer res.deinit(allocator);

    if (!res.status.success()) return null;
    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try safety_text.errorSnippet(allocator, trimmed, 8000);
}

pub const PagerKind = enum { bat, less, cat };

pub const PagerPlan = struct {
    kind: PagerKind,
    inline_print: bool,
    bat_lang: ?[]const u8 = null,
};

pub fn planPager(pref: ?[]const u8, bat_lang: ?[]const u8, has_bat: bool, has_less: bool) PagerPlan {
    const mode = pref orelse "auto";
    if (std.mem.eql(u8, mode, "cat")) return .{ .kind = .cat, .inline_print = true };
    if (std.mem.eql(u8, mode, "less")) return .{ .kind = .less, .inline_print = false };
    if (std.mem.eql(u8, mode, "bat")) return .{ .kind = .bat, .inline_print = false, .bat_lang = bat_lang };
    if (has_bat) return .{ .kind = .bat, .inline_print = false, .bat_lang = bat_lang };
    if (has_less) return .{ .kind = .less, .inline_print = false };
    return .{ .kind = .cat, .inline_print = true };
}

/// Show `content` through the configured pager — the single spawn site for
/// pager output (clone diff + PKGBUILD review). Spawn failure stays silent
/// and wait is best-effort, matching `src/diff.rs::show_in_pager`.
pub fn showInPager(
    allocator: std.mem.Allocator,
    io: Io,
    content: []const u8,
    diff_pager_pref: ?[]const u8,
    bat_lang: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) void {
    const has_bat = process.hasTool(allocator, "bat", environ_map);
    const has_less = process.hasTool(allocator, "less", environ_map);
    const plan = planPager(diff_pager_pref, bat_lang, has_bat, has_less);

    if (plan.inline_print) {
        var err_buf: [4096]u8 = undefined;
        var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);
        err_w.interface.print("{s}\n", .{content}) catch {};
        err_w.interface.flush() catch {};
        return;
    }

    var argv_buf: [4][]const u8 = undefined;
    var argc: usize = 0;
    var lang_arg: ?[]u8 = null;
    defer if (lang_arg) |la| allocator.free(la);

    switch (plan.kind) {
        .cat => return,
        .less => {
            argv_buf[0] = "less";
            argv_buf[1] = "-R";
            argc = 2;
        },
        .bat => {
            argv_buf[0] = "bat";
            argv_buf[1] = "--style=plain";
            argv_buf[2] = "--color=always";
            argc = 3;
            if (plan.bat_lang) |lang| {
                if (std.fmt.allocPrint(allocator, "--language={s}", .{lang})) |la| {
                    lang_arg = la;
                    argv_buf[3] = la;
                    argc = 4;
                } else |_| {}
            }
        },
    }

    var child = std.process.spawn(io, .{
        .argv = argv_buf[0..argc],
        .stdin = .pipe,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return;

    if (child.stdin) |stdin_file| {
        const fd = stdin_file.handle;
        var written: usize = 0;
        while (written < content.len) {
            const rc = std.os.linux.write(fd, content.ptr + written, content.len - written);
            const e = std.os.linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS) break;
            written += rc;
        }
        stdin_file.close(io);
        child.stdin = null;
    }
    _ = child.wait(io) catch {};
}

test "renderDiff detects changes, identical content, and truncation" {
    const gpa = std.testing.allocator;
    {
        const d = try renderDiff(gpa, "pkgver=1\npkgrel=1\ndepends=(foo)", "pkgver=2\npkgrel=1\ndepends=(foo)", 50);
        defer gpa.free(d);
        try std.testing.expect(std.mem.indexOf(u8, d, "- pkgver=1") != null);
        try std.testing.expect(std.mem.indexOf(u8, d, "+ pkgver=2") != null);
    }
    {
        const d = try renderDiff(gpa, "a\nb", "a\nb", 50);
        defer gpa.free(d);
        try std.testing.expectEqualStrings("No PKGBUILD changes.", d);
    }
    {
        const d = try renderDiff(gpa, "1\n2\n3\n4\n5", "a\nb\nc\nd\ne", 4);
        defer gpa.free(d);
        try std.testing.expect(std.mem.indexOf(u8, d, "truncated") != null);
    }
}

test "cloneDirFor rejects path traversal" {
    const gpa = std.testing.allocator;
    try std.testing.expect((try cloneDirFor(gpa, "/cache", "../evil")) == null);
    try std.testing.expect((try cloneDirFor(gpa, "/cache", "a/b")) == null);
    const ok = (try cloneDirFor(gpa, "/cache", "yay")).?;
    defer gpa.free(ok);
    try std.testing.expectEqualStrings("/cache/yay", ok);
}

test "planPager selects configured or auto pager cleanly" {
    const c_plan = planPager("cat", "sh", true, true);
    try std.testing.expect(c_plan.kind == .cat and c_plan.inline_print);
    const b_plan = planPager("bat", "sh", false, false);
    try std.testing.expect(b_plan.kind == .bat and !b_plan.inline_print);
    try std.testing.expectEqualStrings("sh", b_plan.bat_lang.?);
}
