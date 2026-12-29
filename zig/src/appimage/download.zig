//! Bounded HTTPS download and streaming SHA-256 verification for AppImages.
//! Mirrors `src/appimage/download.rs`:
//! - Hard 1 GiB cap (`max_bytes`) streamed straight to fd (never buffered whole)
//! - Mandatory SHA-256 unless `allow_unverified` is explicitly set
//! - HTTPS only (no plaintext initial URL or redirect)
//! - Manual redirect loop (max 5 hops) re-validating every hop through `safety.url`
//!   and refusing private/loopback/LAN hosts unless origin was loopback.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const linux = std.os.linux;
const Sha256 = std.crypto.hash.sha2.Sha256;
const safety_url = @import("../safety/url.zig");
const version = @import("../version.zig");

pub const max_bytes: u64 = 1024 * 1024 * 1024;
const chunk_size: usize = 64 * 1024;
const max_redirects: usize = 5;
const download_timeout_secs: u64 = 900;

pub const DownloadOutcome = union(enum) {
    ok: struct {
        sha256: [64]u8,
        bytes: u64,
    },
    err: struct {
        msg: []const u8,
        owned: bool,
    },

    pub fn deinit(self: *DownloadOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => {},
            .err => |e| if (e.owned) allocator.free(e.msg),
        }
    }
};

pub fn validHexSha256(value: []const u8) bool {
    if (value.len != 64) return false;
    for (value) |b| {
        if (!std.ascii.isHex(b)) return false;
    }
    return true;
}

pub fn formatDigestHex(digest: [32]u8) [64]u8 {
    const alphabet = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = alphabet[b >> 4];
        out[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return out;
}

/// Stream from a source fd into a destination fd while computing SHA-256 and enforcing `cap`.
pub fn hashFdToFd(src_fd: linux.fd_t, dst_fd: linux.fd_t, cap: u64) !struct { sha256: [64]u8, bytes: u64 } {
    var hasher = Sha256.init(.{});
    var buf: [chunk_size]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const rc = linux.read(src_fd, &buf, buf.len);
        const re = linux.errno(rc);
        if (re == .INTR) continue;
        if (re != .SUCCESS) return error.ReadFailed;
        if (rc == 0) break;

        total = std.math.add(u64, total, rc) catch return error.BodyTooLarge;
        if (total > cap) return error.BodyTooLarge;
        hasher.update(buf[0..rc]);

        var written: usize = 0;
        while (written < rc) {
            const wrc = linux.write(dst_fd, buf[written..rc].ptr, rc - written);
            const we = linux.errno(wrc);
            if (we == .INTR) continue;
            if (we != .SUCCESS) return error.WriteFailed;
            written += wrc;
        }
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{ .sha256 = formatDigestHex(digest), .bytes = total };
}

/// Stream from an `Io.Reader` into a destination fd (or null fd for pure hash tests) under `cap`.
pub fn hashReaderToFd(reader: *Io.Reader, dst_fd: ?linux.fd_t, cap: u64) !struct { sha256: [64]u8, bytes: u64 } {
    var hasher = Sha256.init(.{});
    var buf: [chunk_size]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const n = reader.readSliceShort(&buf) catch return error.ReadFailed;
        if (n == 0) break;

        total = std.math.add(u64, total, n) catch return error.BodyTooLarge;
        if (total > cap) return error.BodyTooLarge;
        hasher.update(buf[0..n]);

        if (dst_fd) |fd| {
            var written: usize = 0;
            while (written < n) {
                const wrc = linux.write(fd, buf[written..n].ptr, n - written);
                const we = linux.errno(wrc);
                if (we == .INTR) continue;
                if (we != .SUCCESS) return error.WriteFailed;
                written += wrc;
            }
        }
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{ .sha256 = formatDigestHex(digest), .bytes = total };
}

// ---- Private / loopback host classification --------------------------------

fn parseIpv4(host: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    var idx: usize = 0;
    while (it.next()) |part| : (idx += 1) {
        if (idx >= 4 or part.len == 0 or part.len > 3) return null;
        out[idx] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    return if (idx == 4) out else null;
}

fn v4IsPrivate(o: [4]u8) bool {
    if (o[0] == 10) return true; // 10/8
    if (o[0] == 172 and o[1] >= 16 and o[1] <= 31) return true; // 172.16/12
    if (o[0] == 192 and o[1] == 168) return true; // 192.168/16
    if (o[0] == 127) return true; // loopback
    if (o[0] == 169 and o[1] == 254) return true; // link-local
    if (o[0] == 0) return true; // unspecified / 0.0.0.0/8
    if (o[0] == 255 and o[1] == 255 and o[2] == 255 and o[3] == 255) return true; // broadcast
    if (o[0] == 100 and o[1] >= 64 and o[1] < 128) return true; // CGNAT 100.64/10
    if (o[0] == 198 and (o[1] == 18 or o[1] == 19)) return true; // benchmarking 198.18/15
    if (o[0] >= 224) return true; // multicast + reserved
    return false;
}

fn parseIpv6(raw: []const u8) ?[8]u16 {
    if (raw.len == 0) return null;
    var segs: [8]u16 = .{ 0, 0, 0, 0, 0, 0, 0, 0 };

    // Handle optional `::` compression
    const dcolon = std.mem.indexOf(u8, raw, "::");
    if (dcolon) |dc| {
        if (std.mem.indexOf(u8, raw[dc + 2 ..], "::") != null) return null;
        const left = raw[0..dc];
        const right = raw[dc + 2 ..];

        var left_count: usize = 0;
        if (left.len > 0) {
            var it = std.mem.splitScalar(u8, left, ':');
            while (it.next()) |p| {
                if (left_count >= 8 or p.len == 0 or p.len > 4) return null;
                segs[left_count] = std.fmt.parseInt(u16, p, 16) catch return null;
                left_count += 1;
            }
        }

        var right_vals: [8]u16 = undefined;
        var right_count: usize = 0;
        if (right.len > 0) {
            var it = std.mem.splitScalar(u8, right, ':');
            while (it.next()) |p| {
                if (std.mem.indexOfScalar(u8, p, '.') != null) {
                    // IPv4-mapped tail (`::ffff:127.0.0.1`)
                    const v4 = parseIpv4(p) orelse return null;
                    if (right_count + 2 > 8) return null;
                    right_vals[right_count] = (@as(u16, v4[0]) << 8) | v4[1];
                    right_vals[right_count + 1] = (@as(u16, v4[2]) << 8) | v4[3];
                    right_count += 2;
                    if (it.next() != null) return null;
                    break;
                }
                if (right_count >= 8 or p.len == 0 or p.len > 4) return null;
                right_vals[right_count] = std.fmt.parseInt(u16, p, 16) catch return null;
                right_count += 1;
            }
        }
        if (left_count + right_count > 7) return null;
        for (0..right_count) |i| {
            segs[8 - right_count + i] = right_vals[i];
        }
        return segs;
    }

    var it = std.mem.splitScalar(u8, raw, ':');
    var idx: usize = 0;
    while (it.next()) |p| {
        if (std.mem.indexOfScalar(u8, p, '.') != null) {
            const v4 = parseIpv4(p) orelse return null;
            if (idx != 6 or it.next() != null) return null;
            segs[6] = (@as(u16, v4[0]) << 8) | v4[1];
            segs[7] = (@as(u16, v4[2]) << 8) | v4[3];
            return segs;
        }
        if (idx >= 8 or p.len == 0 or p.len > 4) return null;
        segs[idx] = std.fmt.parseInt(u16, p, 16) catch return null;
        idx += 1;
    }
    return if (idx == 8) segs else null;
}

fn v6IsPrivate(s: [8]u16) bool {
    const all_zero_prefix = s[0] == 0 and s[1] == 0 and s[2] == 0 and s[3] == 0 and s[4] == 0;
    if (all_zero_prefix and s[5] == 0 and s[6] == 0 and (s[7] == 0 or s[7] == 1)) return true; // :: and ::1
    if ((s[0] & 0xfe00) == 0xfc00) return true; // fc00::/7 ULA
    if ((s[0] & 0xffc0) == 0xfe80) return true; // fe80::/10 link-local
    if ((s[0] & 0xffc0) == 0xfec0) return true; // fec0::/10 deprecated site-local
    if ((s[0] & 0xff00) == 0xff00) return true; // ff00::/8 multicast
    if (all_zero_prefix and s[5] == 0xffff) {
        const v4 = [4]u8{
            @intCast(s[6] >> 8),
            @intCast(s[6] & 0xff),
            @intCast(s[7] >> 8),
            @intCast(s[7] & 0xff),
        };
        return v4IsPrivate(v4);
    }
    return false;
}

pub fn isPrivateHost(raw_host: []const u8) bool {
    var trimmed = raw_host;
    if (trimmed.len >= 2 and trimmed[0] == '[' and trimmed[trimmed.len - 1] == ']') {
        trimmed = trimmed[1 .. trimmed.len - 1];
    }
    // Strip trailing FQDN dot (`localhost.`, `foo.local.`)
    trimmed = std.mem.trimEnd(u8, trimmed, ".");
    var buf: [256]u8 = undefined;
    // Fail closed on empty or overlong hostnames
    if (trimmed.len == 0 or trimmed.len > buf.len) return true;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    const host = buf[0..trimmed.len];

    if (std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "metadata.google.internal")) return true;
    if (std.mem.endsWith(u8, host, ".localhost") or
        std.mem.endsWith(u8, host, ".local") or
        std.mem.endsWith(u8, host, ".internal") or
        std.mem.endsWith(u8, host, ".home.arpa")) return true;

    if (parseIpv4(host)) |v4| return v4IsPrivate(v4);
    if (parseIpv6(host)) |v6| return v6IsPrivate(v6);
    return false;
}

/// Validate a redirect target: HTTPS only, passes shared URL gate, and never
/// crosses into a private/LAN/loopback host (unless loopback origin -> loopback target).
pub fn redirectTargetAllowed(
    allocator: std.mem.Allocator,
    raw_url: []const u8,
    allow_loopback: bool,
) !?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(raw_url, "https://")) {
        return "refusing a plaintext redirect";
    }
    const host = safety_url.validateExternalUrl(allocator, raw_url) catch
        return "rejected redirect URL";
    defer allocator.free(host);

    if (isPrivateHost(host)) {
        const loopback = safety_url.isLoopbackHost(host);
        if (!(allow_loopback and loopback)) {
            return "refusing a redirect to a private or loopback address";
        }
    }
    return null;
}

fn errMsg(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) DownloadOutcome {
    const m = std.fmt.allocPrint(allocator, fmt, args) catch
        return .{ .err = .{ .msg = "download failed (out of memory)", .owned = false } };
    return .{ .err = .{ .msg = m, .owned = true } };
}

fn hasValidSchemePrefix(loc: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, loc, ':') orelse return false;
    if (colon == 0 or !std.ascii.isAlphabetic(loc[0])) return false;
    for (loc[1..colon]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.')) return false;
    }
    return true;
}

pub fn resolveRedirectUrl(allocator: std.mem.Allocator, current_url: []const u8, loc: []const u8) ![]u8 {
    if (hasValidSchemePrefix(loc)) {
        return try allocator.dupe(u8, loc);
    }
    const uri = std.Uri.parse(current_url) catch return error.InvalidUrl;
    if (std.mem.startsWith(u8, loc, "//")) {
        return try std.fmt.allocPrint(allocator, "{s}:{s}", .{ uri.scheme, loc });
    }
    const host_comp = uri.host orelse return error.InvalidUrl;
    var host_buf: [256]u8 = undefined;
    const raw_host = switch (host_comp) {
        .raw => |s| s,
        .percent_encoded => |s| blk: {
            if (s.len > host_buf.len) return error.InvalidUrl;
            break :blk std.Uri.percentDecodeBackwards(&host_buf, s);
        },
    };
    // Preserve brackets for IPv6 literal hosts (`::1` -> `[::1]`)
    const needs_brackets = std.mem.indexOfScalar(u8, raw_host, ':') != null and
        !(raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']');
    const host_fmt = if (needs_brackets)
        try std.fmt.allocPrint(allocator, "[{s}]", .{raw_host})
    else
        try allocator.dupe(u8, raw_host);
    defer allocator.free(host_fmt);

    const resolved_path = if (loc.len > 0 and loc[0] == '/')
        try allocator.dupe(u8, loc)
    else blk: {
        const cur_path = switch (uri.path) {
            .raw => |p| p,
            .percent_encoded => |p| p,
        };
        const dir_end = if (std.mem.lastIndexOfScalar(u8, cur_path, '/')) |s| s + 1 else 0;
        const prefix = if (dir_end > 0) cur_path[0..dir_end] else "/";
        break :blk try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, loc });
    };
    defer allocator.free(resolved_path);

    if (uri.port) |p| {
        return try std.fmt.allocPrint(allocator, "{s}://{s}:{d}{s}", .{ uri.scheme, host_fmt, p, resolved_path });
    }
    return try std.fmt.allocPrint(allocator, "{s}://{s}{s}", .{ uri.scheme, host_fmt, resolved_path });
}

fn sleepDownloadTimeout(io: Io, secs: u64) Io.Cancelable!void {
    try io.sleep(Io.Duration.fromSeconds(@intCast(@max(secs, 1))), .awake);
}

/// Download an HTTPS AppImage straight into `dst_fd`, enforcing `max_bytes`,
/// 900s wall-clock budget, redirect policy, decompression, and SHA-256 verification.
pub fn downloadInto(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    url: []const u8,
    dst_fd: linux.fd_t,
    expected: ?[]const u8,
    allow_unverified: bool,
) DownloadOutcome {
    const Outcome = union(enum) {
        dl: DownloadOutcome,
        timer: Io.Cancelable!void,
    };

    var select_buf: [2]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &select_buf);
    defer while (select.cancel()) |rem| {
        switch (rem) {
            .dl => |d| {
                var tmp = d;
                tmp.deinit(allocator);
            },
            .timer => {},
        }
    };

    select.concurrent(.dl, downloadIntoInner, .{ allocator, client, url, dst_fd, expected, allow_unverified }) catch {
        return downloadIntoInner(allocator, client, url, dst_fd, expected, allow_unverified);
    };
    select.concurrent(.timer, sleepDownloadTimeout, .{ io, download_timeout_secs }) catch {
        const res = select.await() catch return errMsg(allocator, "download timed out", .{});
        return switch (res) {
            .dl => |d| d,
            .timer => errMsg(allocator, "download timed out after {d}s", .{download_timeout_secs}),
        };
    };

    const winner = select.await() catch return errMsg(allocator, "download timed out", .{});
    return switch (winner) {
        .dl => |d| d,
        .timer => errMsg(allocator, "download timed out after {d}s", .{download_timeout_secs}),
    };
}

fn downloadIntoInner(
    allocator: std.mem.Allocator,
    client: *http.Client,
    url: []const u8,
    dst_fd: linux.fd_t,
    expected: ?[]const u8,
    allow_unverified: bool,
) DownloadOutcome {
    if (expected) |h| {
        if (!validHexSha256(h)) {
            return errMsg(allocator, "--sha256 must be exactly 64 hex characters", .{});
        }
    } else if (!allow_unverified) {
        return errMsg(allocator, "sha256 is required — pass --sha256 <hex> or --allow-unverified", .{});
    }

    if (!std.ascii.startsWithIgnoreCase(url, "https://")) {
        return errMsg(allocator, "only https URLs are accepted", .{});
    }
    const original_host = safety_url.validateExternalUrl(allocator, url) catch |e|
        return errMsg(allocator, "rejected URL: {s}", .{@errorName(e)});
    defer allocator.free(original_host);
    const allow_loopback = safety_url.isLoopbackHost(original_host);

    var current_url = allocator.dupe(u8, url) catch return errMsg(allocator, "out of memory", .{});
    defer allocator.free(current_url);

    var hop: usize = 0;
    while (hop <= max_redirects) : (hop += 1) {
        const uri = std.Uri.parse(current_url) catch return errMsg(allocator, "invalid URL", .{});
        var req = client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = &.{
                .{ .name = "User-Agent", .value = version.user_agent },
            },
        }) catch |e| return errMsg(allocator, "download failed: {s}", .{@errorName(e)});
        defer req.deinit();

        req.sendBodiless() catch |e| return errMsg(allocator, "download failed: {s}", .{@errorName(e)});
        var head_buf: [8 * 1024]u8 = undefined;
        var response = req.receiveHead(&head_buf) catch |e| return errMsg(allocator, "download failed: {s}", .{@errorName(e)});

        const code = @backingInt(response.head.status);
        if (code == 301 or code == 302 or code == 303 or code == 307 or code == 308) {
            if (hop == max_redirects) return errMsg(allocator, "download failed: too many redirects", .{});
            const loc = response.head.location orelse return errMsg(allocator, "download failed: redirect missing Location", .{});
            const next_url = resolveRedirectUrl(allocator, current_url, loc) catch
                return errMsg(allocator, "download failed: invalid redirect URL", .{});
            if (redirectTargetAllowed(allocator, next_url, allow_loopback) catch "rejected redirect URL") |reason| {
                allocator.free(next_url);
                return errMsg(allocator, "{s}", .{reason});
            }
            allocator.free(current_url);
            current_url = next_url;
            continue;
        }

        if (code < 200 or code >= 300) {
            return errMsg(allocator, "download failed: HTTP {d}", .{code});
        }
        if (response.head.content_length) |cl| {
            if (cl > max_bytes) {
                return errMsg(allocator, "download declares {d} bytes, above the {d} byte cap", .{ cl, max_bytes });
            }
        }

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .gzip, .deflate => allocator.alloc(u8, std.compress.flate.max_window_len) catch
                return errMsg(allocator, "out of memory", .{}),
            .zstd => allocator.alloc(u8, std.compress.zstd.default_window_len) catch
                return errMsg(allocator, "out of memory", .{}),
            .compress => return errMsg(allocator, "unsupported content encoding", .{}),
        };
        defer if (decompress_buf.len > 0) allocator.free(decompress_buf);

        var transfer_buf: [16 * 1024]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const body_reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        const res = hashReaderToFd(body_reader, dst_fd, max_bytes) catch |e| switch (e) {
            error.BodyTooLarge => return errMsg(allocator, "body exceeded the {d} byte cap", .{max_bytes}),
            else => return errMsg(allocator, "download failed: {s}", .{@errorName(e)}),
        };

        if (expected) |exp| {
            if (!std.ascii.eqlIgnoreCase(&res.sha256, exp)) {
                return errMsg(allocator, "sha256 MISMATCH — expected {s}, downloaded {s}; file discarded", .{ exp, &res.sha256 });
            }
        }
        return .{ .ok = .{ .sha256 = res.sha256, .bytes = res.bytes } };
    }
    return errMsg(allocator, "download failed: too many redirects", .{});
}

test "sha256 validation, streaming hash + cap, private hosts, and redirect gate" {
    const gpa = std.testing.allocator;

    const valid64 = "abababababababababababababababababababababababababababababababab";
    try std.testing.expect(validHexSha256(valid64));
    try std.testing.expect(!validHexSha256("abc"));
    var bad_hex: [64]u8 = @splat('a');
    bad_hex[63] = 'z';
    try std.testing.expect(!validHexSha256(&bad_hex));

    // Streaming SHA-256 of "abc"
    {
        var r = Io.Reader.fixed("abc");
        const h = try hashReaderToFd(&r, null, 16);
        try std.testing.expectEqual(@as(u64, 3), h.bytes);
        try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &h.sha256);
    }
    // Cap enforcement
    {
        const hundred: [100]u8 = @splat(7);
        var r = Io.Reader.fixed(&hundred);
        try std.testing.expectError(error.BodyTooLarge, hashReaderToFd(&r, null, 16));
    }

    // Private/loopback hosts
    for ([_][]const u8{
        "localhost",
        "127.0.0.1",
        "10.1.2.3",
        "172.16.0.1",
        "192.168.1.1",
        "169.254.1.1",
        "100.64.0.1",
        "0.0.0.0",
        "224.0.0.1",
        "::1",
        "fc00::1",
        "fe80::1",
        "::ffff:127.0.0.1",
        "foo.local",
        "metadata.google.internal",
    }) |priv| {
        try std.testing.expect(isPrivateHost(priv));
    }
    for ([_][]const u8{ "example.org", "8.8.8.8", "2606:4700:4700::1111" }) |pub_h| {
        try std.testing.expect(!isPrivateHost(pub_h));
    }

    // Redirect policy
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://example.org/a", false)) == null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://127.0.0.1/a", false)) != null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://192.168.1.1/a", false)) != null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://[::1]/a", false)) != null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "http://example.org/a", false)) != null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://u:p@example.org/a", false)) != null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://127.0.0.1:8443/a", true)) == null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://localhost/a", true)) == null);
    try std.testing.expect((try redirectTargetAllowed(gpa, "https://192.168.1.1/a", true)) != null);

    // Hardened private-host edge cases (trailing dot, IPv6 multicast, overlong)
    try std.testing.expect(isPrivateHost("localhost."));
    try std.testing.expect(isPrivateHost("ff02::1"));
    var long_host: [300]u8 = @splat('a');
    try std.testing.expect(isPrivateHost(&long_host));

    // RFC 3986 redirect resolution (scheme-relative, relative file, IPv6 brackets, query with `://`)
    {
        const r1 = try resolveRedirectUrl(gpa, "https://example.org/dl/v1/app.AppImage", "v2.AppImage");
        defer gpa.free(r1);
        try std.testing.expectEqualStrings("https://example.org/dl/v1/v2.AppImage", r1);

        const r2 = try resolveRedirectUrl(gpa, "https://example.org/a", "//cdn.example.org/b");
        defer gpa.free(r2);
        try std.testing.expectEqualStrings("https://cdn.example.org/b", r2);

        const r3 = try resolveRedirectUrl(gpa, "https://[::1]:8443/a", "/next");
        defer gpa.free(r3);
        try std.testing.expectEqualStrings("https://[::1]:8443/next", r3);

        const r4 = try resolveRedirectUrl(gpa, "https://example.org/a", "/r?u=https://other");
        defer gpa.free(r4);
        try std.testing.expectEqualStrings("https://example.org/r?u=https://other", r4);
    }
}
