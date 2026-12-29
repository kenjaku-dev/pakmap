//! OSC 52 terminal clipboard yank (`y` in TUI list focus): SSH-surviving
//! `\x1b]52;c;<base64>\x07` sequence. Mirrors `src/tui/osc52.rs` 1:1.
const std = @import("std");
const linux = std.os.linux;

pub const MAX_OSC52_RAW_BYTES: usize = 74_994;

pub fn osc52CopySeq(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const capped = name[0..@min(name.len, MAX_OSC52_RAW_BYTES)];
    const enc = std.base64.standard.Encoder;
    const b64_len = enc.calcSize(capped.len);
    const b64 = try allocator.alloc(u8, b64_len);
    defer allocator.free(b64);
    _ = enc.encode(b64, capped);
    return try std.fmt.allocPrint(allocator, "\x1b]52;c;{s}\x07", .{b64});
}

pub fn writeOsc52(seq: []const u8) void {
    var written: usize = 0;
    var retries: usize = 0;
    while (written < seq.len) {
        const rc = linux.write(linux.STDOUT_FILENO, seq.ptr + written, seq.len - written);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e == .AGAIN) {
            if (retries >= 32) return;
            retries += 1;
            std.Thread.yield() catch {};
            continue;
        }
        if (e != .SUCCESS) return;
        written += rc;
        retries = 0;
    }
}

test "osc52CopySeq matches standard base64 envelope" {
    const gpa = std.testing.allocator;
    const seq = try osc52CopySeq(gpa, "firefox");
    defer gpa.free(seq);
    try std.testing.expectEqualStrings("\x1b]52;c;ZmlyZWZveA==\x07", seq);
}
