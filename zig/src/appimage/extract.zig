//! Read metadata out of an AppImage with `unsquashfs -lls` / `-cat` — never by executing it.
//! Mirrors `src/appimage/extract.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const process = @import("../process.zig");

pub const desktop_cap: u64 = 64 * 1024;
pub const icon_cap: u64 = 4 * 1024 * 1024;
const list_timeout_ms: u64 = 120 * 1000;
const cat_timeout_ms: u64 = 60 * 1000;

pub const Extracted = struct {
    desktop: []u8,
    icon: ?[]u8 = null,

    pub fn deinit(self: *Extracted, allocator: std.mem.Allocator) void {
        allocator.free(self.desktop);
        if (self.icon) |ic| allocator.free(ic);
        self.* = undefined;
    }
};

pub const ExtractOutcome = union(enum) {
    ok: Extracted,
    err: struct {
        msg: []const u8,
        owned: bool,
    },

    pub fn deinit(self: *ExtractOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |*e| e.deinit(allocator),
            .err => |e| if (e.owned) allocator.free(e.msg),
        }
    }
};

pub const Listed = struct {
    kind: u8,
    path: []u8,
    size: u64,
    target: ?[]u8 = null,

    pub fn deinit(self: *Listed, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.target) |t| allocator.free(t);
    }
};

fn deinitListed(allocator: std.mem.Allocator, list: *std.ArrayList(Listed)) void {
    for (list.items) |*item| item.deinit(allocator);
    list.deinit(allocator);
}

fn fail(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ExtractOutcome {
    const m = std.fmt.allocPrint(allocator, fmt, args) catch
        return .{ .err = .{ .msg = "unsquashfs extract failed (out of memory)", .owned = false } };
    return .{ .err = .{ .msg = m, .owned = true } };
}

fn stderrTail(allocator: std.mem.Allocator, stderr: []const u8) ![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, stderr, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0) try lines.append(allocator, t);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var count: usize = 0;
    var idx = lines.items.len;
    while (idx > 0 and count < 3) : (count += 1) {
        idx -= 1;
        if (count > 0) try out.appendSlice(allocator, " | ");
        try out.appendSlice(allocator, lines.items[idx]);
    }
    return try out.toOwnedSlice(allocator);
}

/// Safe relative archive path: no leading `/` or `-`, no `\`, no NUL, no control chars,
/// no glob metacharacters (`*`, `?`, `[`), and no `.` or `..` components.
pub fn safeArchivePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or path[0] == '-') return false;
    for (path) |b| {
        if (b < 0x20 or b == 0x7f or b == '\\' or b == '*' or b == '?' or b == '[') return false;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Resolve a relative symlink target inside the archive without escaping it.
pub fn resolveLink(allocator: std.mem.Allocator, target: []const u8) !?[]u8 {
    if (target.len == 0 or target[0] == '/') return null;
    for (target) |b| {
        if (b < 0x20 or b == 0x7f or b == '\\' or b == '*' or b == '?' or b == '[') return null;
    }
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);

    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (parts.items.len == 0) return null;
            _ = parts.pop();
        } else {
            try parts.append(allocator, part);
        }
    }
    if (parts.items.len == 0) return null;
    if (parts.items[0][0] == '-') return null;
    return try std.mem.join(allocator, "/", parts.items);
}

fn isModeChar(c: u8) bool {
    return switch (c) {
        '-', 'd', 'l', 'b', 'c', 'p', 's' => true,
        else => false,
    };
}

fn isDateToken(tok: []const u8) bool {
    // YYYY-MM-DD
    if (tok.len != 10 or tok[4] != '-' or tok[7] != '-') return false;
    for ([_]usize{ 0, 1, 2, 3, 5, 6, 8, 9 }) |idx| {
        if (!std.ascii.isDigit(tok[idx])) return false;
    }
    return true;
}

fn isTimeToken(tok: []const u8) bool {
    // HH:MM
    if (tok.len != 5 or tok[2] != ':') return false;
    return std.ascii.isDigit(tok[0]) and std.ascii.isDigit(tok[1]) and
        std.ascii.isDigit(tok[3]) and std.ascii.isDigit(tok[4]);
}

/// Parse `unsquashfs -lls` output without needing regex:
/// `<kind><9 mode chars> <owner> <size> <YYYY-MM-DD> <HH:MM> <root>/<path>[ -> <target>]`
pub fn parseListing(allocator: std.mem.Allocator, stdout: []const u8) !std.ArrayList(Listed) {
    var out: std.ArrayList(Listed) = .empty;
    errdefer deinitListed(allocator, &out);

    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len < 30 or !isModeChar(line[0])) continue;

        var pos: usize = 0;
        const mode = nextTok(line, &pos) orelse continue;
        if (mode.len != 10) continue;
        _ = nextTok(line, &pos) orelse continue; // owner/group
        const size_tok = nextTok(line, &pos) orelse continue;
        const size = std.fmt.parseInt(u64, size_tok, 10) catch continue;
        const date_tok = nextTok(line, &pos) orelse continue;
        if (!isDateToken(date_tok)) continue;
        const time_tok = nextTok(line, &pos) orelse continue;
        if (!isTimeToken(time_tok)) continue;

        // Skip whitespace before raw path (preserving spaces inside filename)
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos >= line.len) continue;
        const rest = line[pos..];

        var raw_path = rest;
        var target_slice: ?[]const u8 = null;
        if (std.mem.lastIndexOf(u8, rest, " -> ")) |arrow| {
            raw_path = rest[0..arrow];
            target_slice = rest[arrow + 4 ..];
        }

        const slash = std.mem.indexOfScalar(u8, raw_path, '/') orelse continue;
        const rel = raw_path[slash + 1 ..];
        if (!safeArchivePath(rel)) continue;

        const path_dup = try allocator.dupe(u8, rel);
        errdefer allocator.free(path_dup);
        const target_dup: ?[]u8 = if (target_slice) |ts| try allocator.dupe(u8, ts) else null;
        errdefer if (target_dup) |td| allocator.free(td);

        try out.append(allocator, .{
            .kind = line[0],
            .path = path_dup,
            .size = size,
            .target = target_dup,
        });
    }
    return out;
}

fn nextTok(line: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) : (pos.* += 1) {}
    if (pos.* >= line.len) return null;
    const start = pos.*;
    while (pos.* < line.len and line[pos.*] != ' ' and line[pos.*] != '\t') : (pos.* += 1) {}
    return line[start..pos.*];
}

pub fn pickDesktop(listed: []const Listed) ?*const Listed {
    var best: ?*const Listed = null;
    for (listed) |*entry| {
        if (entry.kind != '-') continue;
        if (!std.mem.endsWith(u8, entry.path, ".desktop")) continue;
        const has_slash = std.mem.indexOfScalar(u8, entry.path, '/') != null;
        if (has_slash and !std.mem.startsWith(u8, entry.path, "usr/share/applications/")) continue;
        if (best) |cur| {
            if (std.mem.order(u8, entry.path, cur.path) == .lt) best = entry;
        } else {
            best = entry;
        }
    }
    return best;
}

fn listArchive(
    allocator: std.mem.Allocator,
    io: Io,
    image: []const u8,
    offset: []const u8,
    patterns: []const []const u8,
    err_detail: *?[]u8,
) !std.ArrayList(Listed) {
    var argv_buf: [12][]const u8 = undefined;
    if (patterns.len + 5 > argv_buf.len) return error.TooManyPatterns;
    argv_buf[0] = "unsquashfs";
    argv_buf[1] = "-o";
    argv_buf[2] = offset;
    argv_buf[3] = "-lls";
    argv_buf[4] = image;
    for (patterns, 0..) |p, i| argv_buf[5 + i] = p;

    var out = process.outputBounded(allocator, io, argv_buf[0 .. 5 + patterns.len], list_timeout_ms) orelse
        return error.UnsquashfsTimeout;
    defer out.deinit(allocator);
    if (!out.status.success()) {
        err_detail.* = stderrTail(allocator, out.stderr) catch null;
        return error.UnsquashfsListFailed;
    }
    return try parseListing(allocator, out.stdout);
}

fn catArchive(
    allocator: std.mem.Allocator,
    io: Io,
    image: []const u8,
    offset: []const u8,
    path: []const u8,
    cap: u64,
    err_detail: *?[]u8,
) ![]u8 {
    if (!safeArchivePath(path)) return error.UnsafeArchivePath;
    var out = process.outputBounded(
        allocator,
        io,
        &.{ "unsquashfs", "-o", offset, "-cat", image, path },
        cat_timeout_ms,
    ) orelse return error.UnsquashfsTimeout;
    defer out.deinit(allocator);
    if (!out.status.success()) {
        err_detail.* = stderrTail(allocator, out.stderr) catch null;
        return error.UnsquashfsCatFailed;
    }
    if (out.stdout.len > cap) return error.EntryTooLarge;
    return try allocator.dupe(u8, out.stdout);
}

fn readIcon(
    allocator: std.mem.Allocator,
    io: Io,
    image: []const u8,
    offset: []const u8,
    listed: []const Listed,
    err_detail: *?[]u8,
) !?[]u8 {
    var dir_icon: ?*const Listed = null;
    for (listed) |*entry| {
        if (std.mem.eql(u8, entry.path, ".DirIcon")) {
            dir_icon = entry;
            break;
        }
    }
    const di = dir_icon orelse return null;

    var resolved_path: []u8 = undefined;
    if (di.kind == '-') {
        if (di.size > icon_cap) return null;
        resolved_path = try allocator.dupe(u8, di.path);
    } else if (di.kind == 'l') {
        const raw_target = di.target orelse return null;
        const target = (try resolveLink(allocator, raw_target)) orelse return null;
        errdefer allocator.free(target);

        var tlist = try listArchive(allocator, io, image, offset, &.{target}, err_detail);
        defer deinitListed(allocator, &tlist);

        var ok_target = false;
        for (tlist.items) |te| {
            if (te.kind == '-' and std.mem.eql(u8, te.path, target) and te.size <= icon_cap) {
                ok_target = true;
                break;
            }
        }
        if (!ok_target) {
            allocator.free(target);
            return null;
        }
        resolved_path = target;
    } else {
        return null;
    }
    defer allocator.free(resolved_path);

    if (!std.mem.eql(u8, resolved_path, ".DirIcon") and !safeArchivePath(resolved_path)) return null;

    var cat_err: ?[]u8 = null;
    defer if (cat_err) |ce| allocator.free(ce);
    const bytes = catArchive(allocator, io, image, offset, resolved_path, icon_cap, &cat_err) catch return null;
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) {
        return bytes;
    }
    allocator.free(bytes);
    return null;
}

pub fn extract(
    allocator: std.mem.Allocator,
    io: Io,
    appimage_path: []const u8,
    fs_offset: u64,
    environ_map: ?*const std.process.Environ.Map,
) ExtractOutcome {
    if (!process.hasTool(allocator, "unsquashfs", environ_map)) {
        return fail(allocator, "unsquashfs is required — install squashfs-tools", .{});
    }
    const canon_z = Io.Dir.cwd().realPathFileAlloc(io, appimage_path, allocator) catch |e|
        return fail(allocator, "cannot resolve AppImage path: {s}", .{@errorName(e)});
    defer allocator.free(canon_z);
    const image: []const u8 = canon_z;

    const offset_str = std.fmt.allocPrint(allocator, "{d}", .{fs_offset}) catch
        return fail(allocator, "out of memory", .{});
    defer allocator.free(offset_str);

    var err_detail: ?[]u8 = null;
    defer if (err_detail) |ed| allocator.free(ed);

    var listed = listArchive(
        allocator,
        io,
        image,
        offset_str,
        &.{ "*.desktop", "usr/share/applications/*.desktop", ".DirIcon" },
        &err_detail,
    ) catch |e| {
        if (err_detail) |ed| {
            if (ed.len > 0) return fail(allocator, "unsquashfs could not list the archive: {s}", .{ed});
        }
        return fail(allocator, "unsquashfs could not list the archive ({s})", .{@errorName(e)});
    };
    defer deinitListed(allocator, &listed);

    const desktop = pickDesktop(listed.items) orelse
        return fail(allocator, "no regular .desktop file found in the AppImage", .{});
    if (desktop.size > desktop_cap) {
        return fail(allocator, "desktop entry is {d} bytes, above the {d} byte cap", .{ desktop.size, desktop_cap });
    }

    const raw_desktop = catArchive(allocator, io, image, offset_str, desktop.path, desktop_cap, &err_detail) catch |e| {
        if (err_detail) |ed| {
            if (ed.len > 0) return fail(allocator, "unsquashfs could not read {s}: {s}", .{ desktop.path, ed });
        }
        return fail(allocator, "unsquashfs could not read {s} ({s})", .{ desktop.path, @errorName(e) });
    };
    if (!std.unicode.utf8ValidateSlice(raw_desktop)) {
        allocator.free(raw_desktop);
        return fail(allocator, "desktop entry is not valid UTF-8", .{});
    }

    const icon = readIcon(allocator, io, image, offset_str, listed.items, &err_detail) catch |e| {
        allocator.free(raw_desktop);
        if (err_detail) |ed| {
            if (ed.len > 0) return fail(allocator, "unsquashfs could not list icon target: {s}", .{ed});
        }
        return fail(allocator, "unsquashfs could not read icon ({s})", .{@errorName(e)});
    };
    return .{ .ok = .{ .desktop = raw_desktop, .icon = icon } };
}

test "parseListing, pickDesktop, and resolveLink enforce archive safety invariants" {
    const gpa = std.testing.allocator;
    const listing =
        \\lrwxrwxrwx root/root                 9 2026-10-29 08:58 squashfs-root/.DirIcon -> Prism.png
        \\lrwxrwxrwx root/root                36 2026-10-29 08:59 squashfs-root/Prism.desktop -> usr/share/applications/Prism.desktop
        \\-rw-r--r-- root/root               231 2026-10-29 08:58 squashfs-root/usr/share/applications/Prism.desktop
        \\-rw-r--r-- root/root             51273 2026-10-29 08:58 squashfs-root/Prism.png
        \\
    ;

    var entries = try parseListing(gpa, listing);
    defer deinitListed(gpa, &entries);
    try std.testing.expectEqual(@as(usize, 4), entries.items.len);
    try std.testing.expectEqualStrings(".DirIcon", entries.items[0].path);
    try std.testing.expectEqualStrings("Prism.png", entries.items[0].target.?);
    try std.testing.expectEqualStrings("usr/share/applications/Prism.desktop", entries.items[2].path);
    try std.testing.expectEqual(@as(u64, 231), entries.items[2].size);

    const picked = pickDesktop(entries.items).?;
    try std.testing.expectEqualStrings("usr/share/applications/Prism.desktop", picked.path);

    const ok1 = (try resolveLink(gpa, "usr/share/icons/app.png")).?;
    defer gpa.free(ok1);
    try std.testing.expectEqualStrings("usr/share/icons/app.png", ok1);

    try std.testing.expect((try resolveLink(gpa, "/etc/passwd")) == null);
    try std.testing.expect((try resolveLink(gpa, "../../etc/passwd")) == null);
    try std.testing.expect((try resolveLink(gpa, "a/../../b")) == null);
    try std.testing.expect((try resolveLink(gpa, "a\\b")) == null);
    try std.testing.expect((try resolveLink(gpa, "*.png")) == null);
    try std.testing.expect((try resolveLink(gpa, "")) == null);
}
