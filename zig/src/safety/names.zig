//! Central package-name validation (CWE-88 hardening).
//! Mirrors `src/safety/names.rs` 1:1.
const std = @import("std");

pub const name_max: usize = 200;

pub const NameError = error{
    Empty,
    Padding,
    TooLong,
    BadStart,
    BadChar,
    Traversal,
};

/// Validate one untrusted package/object name.
/// Rules: non-empty; no surrounding whitespace; <= 200 bytes; no `..`;
/// first char ASCII alphanumeric; rest ASCII alnum or `@ . _ + -`.
pub fn validatePackageName(raw: []const u8) NameError!void {
    if (raw.len == 0) return error.Empty;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0) return error.Empty;
    if (trimmed.len != raw.len) return error.Padding;
    if (trimmed.len > name_max) return error.TooLong;
    if (std.mem.indexOf(u8, trimmed, "..") != null) return error.Traversal;

    if (!std.ascii.isAlphanumeric(trimmed[0])) return error.BadStart;
    for (trimmed) |b| {
        const ok = std.ascii.isAlphanumeric(b) or
            b == '@' or b == '.' or b == '_' or b == '+' or b == '-';
        if (!ok) return error.BadChar;
    }
}

/// Prefix package targets with POSIX `--` option terminator so crafted names
/// can never be parsed as pacman flags. Empty input returns empty slice.
pub fn terminatedTargets(
    allocator: std.mem.Allocator,
    targets: []const []const u8,
) ![]const []const u8 {
    if (targets.len == 0) return &.{};
    var out = try allocator.alloc([]const u8, targets.len + 1);
    out[0] = "--";
    for (targets, 0..) |t, i| {
        out[i + 1] = t;
    }
    return out;
}

test "real-world package names pass" {
    const valid = [_][]const u8{
        "htop",
        "0ad",
        "libsigc++",
        "python-orjson",
        "linux-zen-headers",
        "org.gnome.Builder",
        "a",
        "x1_2.3+4-5",
        "gtk_2",
        "foo-bar-2",
    };
    for (valid) |ok| {
        try validatePackageName(ok);
    }
}

test "dangerous package names fail with expected error" {
    const bad = [_][]const u8{
        "-Syu",
        "--noconfirm",
        "-",
        ".hidden",
        "..",
        "../evil",
        "a/b",
        "a\\b",
        "two..dots",
        "nul\x00name",
        "foo bar",
        "extra\tpadding",
        " foo",
        "foo ",
        "  ",
        "",
        "çok",
        "foo:bar",
        "foo;$PATH",
        "foo`x`",
    };
    for (bad) |name| {
        try std.testing.expect(std.meta.isError(validatePackageName(name)));
    }
    const long_name: [name_max + 1]u8 = @splat('x');
    try std.testing.expectError(error.TooLong, validatePackageName(&long_name));
}

test "terminatedTargets inserts -- and skips empty list" {
    const gpa = std.testing.allocator;
    const empty = try terminatedTargets(gpa, &.{});
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const args = try terminatedTargets(gpa, &.{ "foo", "-Syu" });
    defer gpa.free(args);
    try std.testing.expectEqual(@as(usize, 3), args.len);
    try std.testing.expectEqualStrings("--", args[0]);
    try std.testing.expectEqualStrings("foo", args[1]);
    try std.testing.expectEqualStrings("-Syu", args[2]);
}
