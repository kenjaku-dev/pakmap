//! Shared HTTP body caps (CWE-409 memory exhaustion).
//! Mirrors `src/safety/net.rs` 1:1.
const std = @import("std");
const Io = std.Io;

/// AUR RPC JSON body cap (16 MiB).
pub const rpc_body_cap_bytes: usize = 16 * 1024 * 1024;
/// Arch news RSS feed body cap (4 MiB).
pub const feed_body_cap_bytes: usize = 4 * 1024 * 1024;

pub const BodyError = error{
    TooLarge,
    InvalidUtf8,
    ReadFailed,
    OutOfMemory,
};

/// Read a response body under `cap` bytes DURING streaming, validating UTF-8.
/// Exactly `cap` bytes succeeds; `cap + 1` bytes fails with `error.TooLarge`.
pub fn readBodyCapped(
    allocator: std.mem.Allocator,
    reader: *Io.Reader,
    cap: usize,
) BodyError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch return error.ReadFailed;
        if (n == 0) break;
        if (n > cap - out.items.len) return error.TooLarge;
        try out.appendSlice(allocator, chunk[0..n]);
    }

    if (!std.unicode.utf8ValidateSlice(out.items)) return error.InvalidUtf8;
    return try out.toOwnedSlice(allocator);
}

test "readBodyCapped enforces exact boundary (cap ok, cap+1 refused)" {
    const gpa = std.testing.allocator;

    const exact: [512]u8 = @splat('a');
    var r1 = Io.Reader.fixed(&exact);
    const ok = try readBodyCapped(gpa, &r1, 512);
    defer gpa.free(ok);
    try std.testing.expectEqual(@as(usize, 512), ok.len);

    var r2 = Io.Reader.fixed(&exact);
    try std.testing.expectError(error.TooLarge, readBodyCapped(gpa, &r2, 511));

    var bad_utf8 = Io.Reader.fixed(&[_]u8{ 0xff, 0xfe, 0xfd });
    try std.testing.expectError(error.InvalidUtf8, readBodyCapped(gpa, &bad_utf8, 64));
}
