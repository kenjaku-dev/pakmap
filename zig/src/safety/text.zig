//! UTF-8-safe truncation and terminal-neutral sanitization.
//! Mirrors `src/safety/text.rs` (CWE-248 + CWE-150).
const std = @import("std");

pub const TruncateResult = struct {
    slice: []const u8,
    truncated: bool,
};

/// Byte-cap cut landing on a UTF-8 char boundary. Pure, no panics.
pub fn truncateUtf8(bytes: []const u8, max: usize) TruncateResult {
    if (bytes.len <= max) {
        return .{ .slice = bytes, .truncated = false };
    }
    var cut = max;
    while (cut > 0 and (bytes[cut] & 0xC0) == 0b1000_0000) {
        cut -= 1;
    }
    return .{ .slice = bytes[0..cut], .truncated = true };
}

/// Salvage the largest valid UTF-8 prefix of a byte-cap truncation (up to 3 trailing orphan bytes).
pub fn trimPartialTail(bytes: []const u8) []const u8 {
    if (bytes.len == 0 or std.unicode.utf8ValidateSlice(bytes)) {
        return bytes;
    }
    var skip: usize = 1;
    while (skip <= 3 and skip <= bytes.len) : (skip += 1) {
        const prefix = bytes[0 .. bytes.len - skip];
        if (std.unicode.utf8ValidateSlice(prefix)) {
            return prefix;
        }
    }
    return bytes;
}

/// Keep-list decision for one Unicode scalar value.
pub fn isDisplaySafe(cp: u21) bool {
    if (cp == '\n' or cp == '\t') return true;
    // C0 controls, DEL, C1 controls
    if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) return false;
    // Hidden bidi/format characters (ZWSP..RLM, LRE..RLO, LRI..PDI)
    if (cp >= 0x200B and cp <= 0x200F) return false;
    if (cp >= 0x202A and cp <= 0x202E) return false;
    if (cp >= 0x2066 and cp <= 0x2069) return false;
    return true;
}

/// Neutralize terminal-driving characters for display paths (CWE-150).
/// Survives: `\n`, `\t`, and ordinary Unicode (Arabic, CJK, emoji).
pub fn sanitizeTerminal(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(input[i]) catch {
            // Lossy replacement for invalid UTF-8 byte
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + seq_len > input.len) {
            try out.appendSlice(allocator, "\u{FFFD}");
            break;
        }
        const slice = input[i .. i + seq_len];
        const cp = std.unicode.utf8Decode(slice) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (isDisplaySafe(cp)) {
            try out.appendSlice(allocator, slice);
        }
        i += seq_len;
    }
    return try out.toOwnedSlice(allocator);
}

/// Error-context snippet for messages embedding untrusted data:
/// byte-cap on UTF-8 boundary, then terminal-neutralized.
pub fn errorSnippet(allocator: std.mem.Allocator, input: []const u8, cap: usize) ![]u8 {
    const res = truncateUtf8(input, cap);
    const salvaged = trimPartialTail(res.slice);
    return sanitizeTerminal(allocator, salvaged);
}

test "truncateUtf8 never splits multibyte chars" {
    const text = "حزمة إلغاء delights 示例3️⃣";
    for (0..text.len + 1) |cap| {
        const r = truncateUtf8(text, cap);
        try std.testing.expect(std.unicode.utf8ValidateSlice(r.slice));
        try std.testing.expectEqual(cap < text.len, r.truncated);
        try std.testing.expect(r.slice.len <= cap);
    }
}

test "trimPartialTail salvages split multibyte tail" {
    const text = "الجزء域";
    try std.testing.expectEqualStrings(text, trimPartialTail(text));
    try std.testing.expectEqualStrings(text[0 .. text.len - 3], trimPartialTail(text[0 .. text.len - 1]));
    try std.testing.expectEqualStrings(text[0 .. text.len - 3], trimPartialTail(text[0 .. text.len - 2]));
}

test "sanitizeTerminal preserves Arabic/CJK/emoji and strips ESC/C1/bidi" {
    const gpa = std.testing.allocator;
    const everyday = "حزمة إلغاء 3️⃣ \t Indicates\nok";
    const s1 = try sanitizeTerminal(gpa, everyday);
    defer gpa.free(s1);
    try std.testing.expectEqualStrings(everyday, s1);

    const hostile = "\x1b]52;c;Q0FMTA\x07حز reasonably\x1b[0K\u{202e}we\u{200e}ird\tX";
    const s2 = try sanitizeTerminal(gpa, hostile);
    defer gpa.free(s2);
    try std.testing.expectEqualStrings("]52;c;Q0FMTAحز reasonably[0Kweird\tX", s2);

    const c1 = try sanitizeTerminal(gpa, "a\u{009b}b\x7fc");
    defer gpa.free(c1);
    try std.testing.expectEqualStrings("abc", c1);

    const cr = try sanitizeTerminal(gpa, "a\rb\nc\t");
    defer gpa.free(cr);
    try std.testing.expectEqualStrings("ab\nc\t", cr);
}

test "errorSnippet bounds and neutralizes hostile input" {
    const gpa = std.testing.allocator;
    const chunk = "\x1b]0;Great\x07hello";
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    for (0..50) |_| try big.appendSlice(gpa, chunk);

    const snip = try errorSnippet(gpa, big.items, 120);
    defer gpa.free(snip);
    try std.testing.expect(std.mem.indexOfScalar(u8, snip, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, snip, "hello") != null);
    try std.testing.expect(snip.len <= 120);
}
