//! Interactive TTY confirmation prompt helper (mirrors `src/confirm.rs`).
const std = @import("std");
const Io = std.Io;

/// True when confirmation is required: noconfirm is off AND stdin is a real TTY.
pub fn shouldConfirm(noconfirm: bool, stdin_tty: bool) bool {
    return !noconfirm and stdin_tty;
}

/// Ask `prompt [y/N]` on `writer`, read one line from `reader`.
/// Accepts `y` or `yes` (case-insensitive); anything else, overflow, or IO error is refusal.
pub fn confirmPrompt(prompt: []const u8, reader: *Io.Reader, writer: *Io.Writer) bool {
    writer.print("{s} [y/N]\n", .{prompt}) catch {};
    writer.flush() catch {};

    var line_buf: [256]u8 = undefined;
    var len: usize = 0;
    var overflow = false;
    while (true) {
        var b: [1]u8 = undefined;
        const n = reader.readSliceShort(&b) catch return false;
        if (n == 0) break;
        if (b[0] == '\n') break;
        if (len < line_buf.len) {
            line_buf[len] = b[0];
            len += 1;
        } else {
            overflow = true;
        }
    }
    if (overflow) return false;
    const trimmed = std.mem.trim(u8, line_buf[0..len], " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes");
}

test "confirmPrompt accepts y/yes and refuses everything else incl. oversized lines" {
    const yes_cases = [_][]const u8{ "y\n", "Y\n", "yes\n", "YES\n", "  y  \n" };
    for (yes_cases) |reply| {
        var r = Io.Reader.fixed(reply);
        var out_buf: [256]u8 = undefined;
        var w = Io.Writer.fixed(&out_buf);
        try std.testing.expect(confirmPrompt("Remove 'foo'?", &r, &w));
    }

    const no_cases = [_][]const u8{ "n\n", "no\n", "\n", "yess\n", "foo\n", "" };
    for (no_cases) |reply| {
        var r = Io.Reader.fixed(reply);
        var out_buf: [256]u8 = undefined;
        var w = Io.Writer.fixed(&out_buf);
        try std.testing.expect(!confirmPrompt("Remove 'foo'?", &r, &w));
    }

    // Oversized line starting with "y" + 300 spaces + "no" must fail closed!
    var huge: [310]u8 = @splat(' ');
    huge[0] = 'y';
    huge[305] = 'x';
    huge[309] = '\n';
    var r = Io.Reader.fixed(&huge);
    var out_buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&out_buf);
    try std.testing.expect(!confirmPrompt("Remove 'foo'?", &r, &w));
}

test "shouldConfirm matrix" {
    try std.testing.expect(shouldConfirm(false, true));
    try std.testing.expect(!shouldConfirm(true, true));
    try std.testing.expect(!shouldConfirm(false, false));
    try std.testing.expect(!shouldConfirm(true, false));
}
