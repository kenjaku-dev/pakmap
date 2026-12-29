//! Shared external-URL gate (mirrors `src/safety/url.rs` + `gui/src/lib/urlGateCases.json`).
//!
//! Policy:
//! - non-empty, <= 2048 UTF-8 bytes, valid UTF-8
//! - no control characters (checked pre-parse — WHATWG strips TAB/CR/LF)
//! - scheme: `https` anywhere, or `http` strictly on loopback (`localhost`, valid `127.x.y.z`, `::1`, `[::1]`)
//! - no embedded credentials (`user@` / `user:pass@`)
//! - non-empty valid host (strict bracketed IPv6 check; no forbidden host chars like space or `<`)
//! - WHATWG special-scheme slash normalization (`https:host`, `https:\\host`, `https:///host`)
const std = @import("std");

pub const url_max_bytes: usize = 2048;

pub const UrlError = error{
    Empty,
    TooLong,
    ControlChars,
    NotParseable,
    BadScheme,
    Credentials,
    NoHost,
};

fn isValidIpv4Loopback(host: []const u8) bool {
    var it = std.mem.splitScalar(u8, host, '.');
    var count: usize = 0;
    while (it.next()) |part| : (count += 1) {
        if (part.len == 0 or part.len > 3) return false;
        const val = std.fmt.parseInt(u8, part, 10) catch return false;
        if (count == 0 and val != 127) return false;
    }
    return count == 4;
}

pub fn isLoopbackHost(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")) return true;
    return isValidIpv4Loopback(host);
}

fn hasControlCharsOrInvalidUtf8(raw: []const u8) bool {
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b < 0x20 or b == 0x7f) return true;
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return true;
        if (i + seq_len > raw.len) return true;
        const cp = std.unicode.utf8Decode(raw[i .. i + seq_len]) catch return true;
        if (cp >= 0x80 and cp <= 0x9f) return true;
        i += seq_len;
    }
    return false;
}

fn isForbiddenHostChar(c: u8) bool {
    return switch (c) {
        0x00...0x20, '#', '%', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '|', 0x7f => true,
        else => false,
    };
}

fn isValidBracketedIpv6(inner: []const u8) bool {
    if (inner.len < 2) return false;
    var has_colon = false;
    for (inner) |ch| {
        if (ch == ':') {
            has_colon = true;
            continue;
        }
        if (std.ascii.isHex(ch) or ch == '.') continue;
        return false;
    }
    return has_colon;
}

/// Validate `raw` according to the shared external-URL policy and return lowercased host.
pub fn validateExternalUrl(allocator: std.mem.Allocator, raw: []const u8) (UrlError || std.mem.Allocator.Error)![]u8 {
    if (raw.len == 0) return error.Empty;
    if (raw.len > url_max_bytes) return error.TooLong;
    if (hasControlCharsOrInvalidUtf8(raw)) return error.ControlChars;

    // Parse scheme (`[A-Za-z][A-Za-z0-9+.-]*:`)
    const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return error.NotParseable;
    if (colon == 0 or !std.ascii.isAlphabetic(raw[0])) return error.NotParseable;
    const scheme = raw[0..colon];
    for (scheme[1..]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) {
            return error.NotParseable;
        }
    }

    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
    const is_http = std.ascii.eqlIgnoreCase(scheme, "http");
    if (!is_https and !is_http) return error.BadScheme;

    // WHATWG special-scheme normalization: skip leading `/` and `\` after `scheme:`
    var rest = raw[colon + 1 ..];
    while (rest.len > 0 and (rest[0] == '/' or rest[0] == '\\')) {
        rest = rest[1..];
    }

    // Authority ends at first `/`, `\`, `?`, or `#`
    const auth_end = std.mem.indexOfAny(u8, rest, "/\\?#") orelse rest.len;
    const authority = rest[0..auth_end];
    if (authority.len == 0) return error.NoHost;

    // Embedded credentials: any `@` inside authority (e.g. `user@host`, `user:pass@host`)
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        if (at > 0) return error.Credentials;
        return validateHostAndScheme(allocator, authority[1..], is_http);
    }

    return validateHostAndScheme(allocator, authority, is_http);
}

fn validateHostAndScheme(
    allocator: std.mem.Allocator,
    host_port: []const u8,
    is_http: bool,
) (UrlError || std.mem.Allocator.Error)![]u8 {
    if (host_port.len == 0) return error.NoHost;

    var host: []const u8 = undefined;
    if (host_port[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host_port, ']') orelse return error.NotParseable;
        const inner = host_port[1..close];
        if (!isValidBracketedIpv6(inner)) return error.NotParseable;
        host = host_port[0 .. close + 1];
        const after = host_port[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return error.NotParseable;
            if (after.len > 1) {
                _ = std.fmt.parseInt(u16, after[1..], 10) catch return error.NotParseable;
            }
        }
    } else {
        if (std.mem.indexOfScalar(u8, host_port, ':')) |colon| {
            host = host_port[0..colon];
            const port_str = host_port[colon + 1 ..];
            if (port_str.len > 0) {
                _ = std.fmt.parseInt(u16, port_str, 10) catch return error.NotParseable;
            }
        } else {
            host = host_port;
        }
        if (host.len == 0) return error.NoHost;
        for (host) |ch| {
            if (isForbiddenHostChar(ch)) return error.NotParseable;
        }
    }

    if (is_http and !isLoopbackHost(host)) return error.BadScheme;

    const out = try allocator.alloc(u8, host.len);
    for (host, 0..) |ch, i| out[i] = std.ascii.toLower(ch);
    return out;
}

test "https and loopback http pass; 127.evil.com and malformed IPv6 reject" {
    const gpa = std.testing.allocator;
    const h1 = try validateExternalUrl(gpa, "https://MOZILLA.ORG/en-US/firefox/");
    defer gpa.free(h1);
    try std.testing.expectEqualStrings("mozilla.org", h1);

    // Must NOT bypass HTTPS via prefix-only 127.* domain!
    try std.testing.expectError(error.BadScheme, validateExternalUrl(gpa, "http://127.evil.com/"));
    try std.testing.expectError(error.BadScheme, validateExternalUrl(gpa, "http://127.0.0.999/"));
    // Malformed bracketed IPv6 must reject!
    try std.testing.expectError(error.NotParseable, validateExternalUrl(gpa, "https://[]/"));
    try std.testing.expectError(error.NotParseable, validateExternalUrl(gpa, "https://[bad host]/"));
    try std.testing.expectError(error.NotParseable, validateExternalUrl(gpa, "https://[notipv6]/"));

    const loopbacks = [_][]const u8{
        "http://localhost:8080/",
        "http://127.0.0.1:3000/x",
        "http://127.0.0.2/",
        "http://LOCALHOST/",
        "http://[::1]:4444/",
    };
    for (loopbacks) |u| {
        const h = try validateExternalUrl(gpa, u);
        gpa.free(h);
    }
}

test "shared fixture urlGateCases.json passes 100% in Zig oracle" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const GateCase = struct {
        url: []const u8,
        expect: []const u8,
        why: []const u8,
    };
    const GateFixture = struct {
        version: u32,
        cases: []const GateCase,
    };

    const json_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "../gui/src/lib/urlGateCases.json",
        gpa,
        .limited(256 * 1024),
    );
    defer gpa.free(json_bytes);

    const parsed = try std.json.parseFromSlice(GateFixture, gpa, json_bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u32, 1), parsed.value.version);
    try std.testing.expect(parsed.value.cases.len >= 25);

    for (parsed.value.cases) |case| {
        if (validateExternalUrl(gpa, case.url)) |host| {
            defer gpa.free(host);
            try std.testing.expectEqualStrings("accept", case.expect);
        } else |_| {
            try std.testing.expectEqualStrings("reject", case.expect);
        }
    }
}
