//! AUR RPC v5 search client, shared bounded HTTP seam, warm-up, and URL gate.
//! Mirrors `src/search/aur.rs` + `src/safety/net.rs` caps (`RPC_BODY_CAP_BYTES`).
const std = @import("std");
const Io = std.Io;
const http = std.http;
const model = @import("../model.zig");
const regex = @import("../regex.zig");
const version = @import("../version.zig");
const safety_net = @import("../safety/net.zig");
const safety_url = @import("../safety/url.zig");

pub const default_aur_rpc: []const u8 = "https://aur.archlinux.org/rpc/v5";
pub const aur_connect_timeout_secs: u64 = 5;
pub const rpc_body_cap_bytes: usize = safety_net.rpc_body_cap_bytes;
pub const feed_body_cap_bytes: usize = safety_net.feed_body_cap_bytes;
pub const max_redirects: usize = 5;

var aur_warmed = std.atomic.Value(bool).init(false);

pub const AurConfig = struct {
    rpc_url: []const u8 = default_aur_rpc,
    timeout_secs: u64 = 15,
    skip_live: bool = false,
};

const AurRawPackage = struct {
    Name: []const u8,
    PackageBase: ?[]const u8 = null,
    Version: []const u8,
    Description: ?[]const u8 = null,
    URL: ?[]const u8 = null,
    NumVotes: ?i32 = null,
    Popularity: ?f64 = null,
    OutOfDate: ?i64 = null,
    Maintainer: ?[]const u8 = null,
    FirstSubmitted: ?i64 = null,
    LastModified: ?i64 = null,
    Depends: ?[]const []const u8 = null,
};

const AurRpcResponse = struct {
    version: ?u32 = null,
    type: []const u8 = "",
    resultcount: ?u32 = null,
    results: []const AurRawPackage = &.{},
    @"error": ?[]const u8 = null,
};

/// Normalize non-finite popularity (`NaN` / `±inf`) to `null` (mirrors `tests/aur_nan.rs`).
pub fn normalizePopularity(raw: ?f64) ?f64 {
    const v = raw orelse return null;
    if (!std.math.isFinite(v)) return null;
    return v;
}

/// Derive `scheme://host[:port]/` from a configured RPC URL for one-shot HEAD warm-up.
pub fn aurWarmOrigin(allocator: std.mem.Allocator, rpc_url: []const u8) !?[]u8 {
    const uri = std.Uri.parse(rpc_url) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        return null;
    }
    const host_comp = uri.host orelse return null;
    var host_buf: [256]u8 = undefined;
    const host = std.mem.trim(u8, switch (host_comp) {
        .raw => |s| s,
        .percent_encoded => |s| blk: {
            if (s.len > host_buf.len) return null;
            break :blk std.Uri.percentDecodeBackwards(&host_buf, s);
        },
    }, " \t\r\n");
    if (host.len == 0) return null;

    if (uri.port) |port| {
        return try std.fmt.allocPrint(allocator, "{s}://{s}:{d}/", .{ uri.scheme, host, port });
    }
    return try std.fmt.allocPrint(allocator, "{s}://{s}/", .{ uri.scheme, host });
}

/// URL percent-encoder matching `url::form_urlencoded` with `%20` spaces.
pub fn percentEncodeQuery(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const hex = "0123456789ABCDEF";
    for (input) |b| {
        const unreserved = std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~';
        if (unreserved) {
            try out.append(allocator, b);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[b >> 4], hex[b & 0x0f] });
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// Shared bounded HTTP GET with manual redirect-hop validation, decompression, and byte cap.
/// Note: `std.http.Client` in Zig 0.17.1 does not wire `ConnectTcpOptions.timeout` yet,
/// so `timeout_secs` is enforced via `std.Io.Select` racing the fetch against `io.sleep`.
pub fn fetchBoundedText(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    initial_url: []const u8,
    max_bytes: usize,
    timeout_secs: u64,
) ![]u8 {
    if (timeout_secs == 0) {
        return fetchBoundedTextInner(allocator, client, initial_url, max_bytes);
    }

    const FetchResult = @typeInfo(@TypeOf(fetchBoundedTextInner)).@"fn".return_type.?;
    const Outcome = union(enum) {
        fetch: FetchResult,
        timer: Io.Cancelable!void,
    };

    var select_buf: [2]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &select_buf);
    defer while (select.cancel()) |rem| {
        switch (rem) {
            .fetch => |res| if (res) |buf| allocator.free(buf) else |_| {},
            .timer => {},
        }
    };

    select.concurrent(.fetch, fetchBoundedTextInner, .{ allocator, client, initial_url, max_bytes }) catch {
        return fetchBoundedTextInner(allocator, client, initial_url, max_bytes);
    };
    select.concurrent(.timer, sleepTimeout, .{ io, timeout_secs }) catch {
        const res = select.await() catch return error.RequestTimeout;
        return switch (res) {
            .fetch => |r| r,
            .timer => error.RequestTimeout,
        };
    };

    const winner = select.await() catch return error.RequestTimeout;
    return switch (winner) {
        .fetch => |res| res,
        .timer => error.RequestTimeout,
    };
}

fn sleepTimeout(io: Io, secs: u64) Io.Cancelable!void {
    try io.sleep(Io.Duration.fromSeconds(@intCast(@max(secs, 1))), .awake);
}

fn fetchBoundedTextInner(
    allocator: std.mem.Allocator,
    client: *http.Client,
    initial_url: []const u8,
    max_bytes: usize,
) ![]u8 {
    var current_url = try allocator.dupe(u8, initial_url);
    defer allocator.free(current_url);

    var hop: usize = 0;
    while (hop <= max_redirects) : (hop += 1) {
        const host = safety_url.validateExternalUrl(allocator, current_url) catch return error.InvalidUrl;
        allocator.free(host);
        const uri = std.Uri.parse(current_url) catch return error.InvalidUrl;

        var req = try client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = &.{
                .{ .name = "User-Agent", .value = version.user_agent },
            },
        });
        defer req.deinit();

        try req.sendBodiless();
        var head_buf: [8 * 1024]u8 = undefined;
        var response = try req.receiveHead(&head_buf);

        const code = @backingInt(response.head.status);
        if (code == 301 or code == 302 or code == 303 or code == 307 or code == 308) {
            if (hop == max_redirects) return error.TooManyRedirects;
            const loc = response.head.location orelse return error.RedirectMissingLocation;
            const next_url = try allocator.dupe(u8, loc);
            allocator.free(current_url);
            current_url = next_url;
            continue;
        }

        if (response.head.status != .ok) return error.HttpNonOkStatus;
        if (response.head.content_length) |cl| {
            if (cl > max_bytes) return error.ResponseTooLarge;
        }

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .gzip, .deflate => try allocator.alloc(u8, std.compress.flate.max_window_len),
            .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buf.len > 0) allocator.free(decompress_buf);

        var transfer_buf: [4096]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const body_reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        return safety_net.readBodyCapped(allocator, body_reader, max_bytes) catch |err| switch (err) {
            error.TooLarge => error.ResponseTooLarge,
            error.InvalidUtf8 => error.InvalidUtf8Body,
            error.ReadFailed => error.BodyReadFailed,
            error.OutOfMemory => error.OutOfMemory,
        };
    }
    return error.TooManyRedirects;
}

/// One-shot per-process HEAD warm-up (non-fatal, bounded by `aur_connect_timeout_secs`,
/// validated through `safety_url`, skipped under `PAKMAP_SKIP_LIVE`).
pub fn warmAur(allocator: std.mem.Allocator, io: Io, client: *http.Client, cfg: AurConfig) void {
    if (cfg.skip_live) return;
    if (aur_warmed.swap(true, .monotonic)) return;
    const origin = (aurWarmOrigin(allocator, cfg.rpc_url) catch return) orelse return;
    defer allocator.free(origin);

    const host = safety_url.validateExternalUrl(allocator, origin) catch return;
    allocator.free(host);

    const Outcome = union(enum) { head: void, timer: Io.Cancelable!void };
    var select_buf: [2]Outcome = undefined;
    var select = Io.Select(Outcome).init(io, &select_buf);
    defer while (select.cancel()) |_| {};

    select.concurrent(.head, warmHeadOnce, .{ client, origin }) catch return;
    select.concurrent(.timer, sleepTimeout, .{ io, aur_connect_timeout_secs }) catch {
        _ = select.await() catch {};
        return;
    };
    _ = select.await() catch {};
}

fn warmHeadOnce(client: *http.Client, origin: []const u8) void {
    const uri = std.Uri.parse(origin) catch return;
    var req = client.request(.HEAD, uri, .{
        .redirect_behavior = .unhandled,
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = version.user_agent },
        },
    }) catch return;
    defer req.deinit();
    req.sendBodiless() catch return;
    var head_buf: [4096]u8 = undefined;
    _ = req.receiveHead(&head_buf) catch return;
}

/// Sort by popularity desc (non-finite -> 0.0) then votes desc, and truncate to `limit`.
pub fn sortAndTruncateAur(allocator: std.mem.Allocator, results: *std.ArrayList(model.Package), limit: usize) void {
    if (results.items.len > 1) {
        std.mem.sort(model.Package, results.items, {}, struct {
            fn lt(_: void, a: model.Package, b: model.Package) bool {
                const ap = if (a.popularity) |v| (if (std.math.isFinite(v)) v else 0.0) else 0.0;
                const bp = if (b.popularity) |v| (if (std.math.isFinite(v)) v else 0.0) else 0.0;
                if (ap != bp) return ap > bp;
                return (a.votes orelse 0) > (b.votes orelse 0);
            }
        }.lt);
    }
    if (limit != 0 and results.items.len > limit) {
        for (results.items[limit..]) |*p| p.deinit(allocator);
        results.shrinkRetainingCapacity(limit);
    }
}

pub fn parseAurSearchJson(
    allocator: std.mem.Allocator,
    json_text: []const u8,
    query: []const u8,
    limit: usize,
    use_regex: bool,
) !std.ArrayList(model.Package) {
    const parsed = try std.json.parseFromSlice(AurRpcResponse, allocator, json_text, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    if (std.mem.eql(u8, parsed.value.type, "error")) {
        return error.AurRpcError;
    }

    var compiled_re: ?regex.Regex = if (use_regex) try regex.Regex.compileCaseInsensitive(query) else null;
    defer if (compiled_re) |*r| r.deinit();

    var results: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &results);

    for (parsed.value.results) |raw| {
        if (compiled_re) |rx| {
            const desc = raw.Description orelse "";
            if (!rx.isMatch(raw.Name) and !rx.isMatch(desc)) continue;
        }

        var pkg = try model.Package.minimal(allocator, raw.Name, raw.Version, "aur");
        errdefer pkg.deinit(allocator);

        if (raw.Description) |d| pkg.description = try allocator.dupe(u8, d);
        if (raw.URL) |u| pkg.url = try allocator.dupe(u8, u);
        if (raw.Maintainer) |m| pkg.maintainer = try allocator.dupe(u8, m);
        pkg.votes = raw.NumVotes;
        pkg.num_votes = raw.NumVotes;
        pkg.popularity = normalizePopularity(raw.Popularity);
        pkg.out_of_date = raw.OutOfDate;
        pkg.last_modified = raw.LastModified;

        try results.append(allocator, pkg);
    }

    sortAndTruncateAur(allocator, &results, limit);
    return results;
}

pub fn searchAur(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    query: []const u8,
    by: model.AurBy,
    limit: usize,
    use_regex: bool,
    cfg: AurConfig,
) !std.ArrayList(model.Package) {
    if (std.mem.trim(u8, query, " \t\r\n").len == 0 or cfg.skip_live) {
        return .empty;
    }

    const encoded = try percentEncodeQuery(allocator, query);
    defer allocator.free(encoded);

    const trimmed_rpc = std.mem.trimEnd(u8, cfg.rpc_url, "/");
    const url = try std.fmt.allocPrint(allocator, "{s}/search/{s}?by={s}", .{
        trimmed_rpc,
        encoded,
        by.asStr(),
    });
    defer allocator.free(url);

    const text = try fetchBoundedText(allocator, io, client, url, rpc_body_cap_bytes, cfg.timeout_secs);
    defer allocator.free(text);

    return try parseAurSearchJson(allocator, text, query, limit, use_regex);
}

test "aurWarmOrigin derives scheme://host[:port]/ cleanly" {
    const gpa = std.testing.allocator;
    {
        const o = (try aurWarmOrigin(gpa, "https://aur.archlinux.org/rpc/v5")).?;
        defer gpa.free(o);
        try std.testing.expectEqualStrings("https://aur.archlinux.org/", o);
    }
    {
        const o = (try aurWarmOrigin(gpa, "http://127.0.0.1:9090/rpc/v5")).?;
        defer gpa.free(o);
        try std.testing.expectEqualStrings("http://127.0.0.1:9090/", o);
    }
    try std.testing.expect((try aurWarmOrigin(gpa, "not a url")) == null);
    try std.testing.expect((try aurWarmOrigin(gpa, "ftp://example.org/rpc/v5")) == null);
}

test "normalizePopularity maps NaN and inf to null" {
    try std.testing.expect(normalizePopularity(null) == null);
    try std.testing.expect(normalizePopularity(std.math.nan(f64)) == null);
    try std.testing.expect(normalizePopularity(std.math.inf(f64)) == null);
    try std.testing.expect(normalizePopularity(-std.math.inf(f64)) == null);
    try std.testing.expectEqual(@as(?f64, 3.5), normalizePopularity(3.5));
}

test "parseAurSearchJson sorts by popularity/votes desc and handles regex" {
    const gpa = std.testing.allocator;
    const json_payload =
        \\{
        \\  "version": 5,
        \\  "type": "search",
        \\  "resultcount": 3,
        \\  "results": [
        \\    {"Name":"low-pkg","Version":"1.0-1","Description":"helper","NumVotes":5,"Popularity":0.2},
        \\    {"Name":"top-pkg","Version":"2.0-1","Description":"best tool","NumVotes":90,"Popularity":12.5,"Maintainer":"alice"},
        \\    {"Name":"mid-pkg","Version":"1.5-1","Description":"middle","NumVotes":20,"Popularity":3.1}
        \\  ]
        \\}
    ;
    var pkgs = try parseAurSearchJson(gpa, json_payload, "pkg", 2, false);
    defer model.deinitPackages(gpa, &pkgs);

    try std.testing.expectEqual(@as(usize, 2), pkgs.items.len);
    try std.testing.expectEqualStrings("top-pkg", pkgs.items[0].name);
    try std.testing.expectEqual(@as(?i32, 90), pkgs.items[0].votes);
    try std.testing.expectEqual(@as(?i32, 90), pkgs.items[0].num_votes);
    try std.testing.expectEqualStrings("mid-pkg", pkgs.items[1].name);
}

test "percentEncodeQuery encodes spaces as %20" {
    const gpa = std.testing.allocator;
    const enc = try percentEncodeQuery(gpa, "hello world+1");
    defer gpa.free(enc);
    try std.testing.expectEqualStrings("hello%20world%2B1", enc);
}
