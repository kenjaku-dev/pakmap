//! Arch Linux RSS news parser, RFC2822 epoch parser, terminal sanitizer, and intervention guard.
//! Mirrors `src/news.rs` + `src/safety/text.rs::sanitize_terminal`.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const aur = @import("search/aur.zig");
const safety_text = @import("safety/text.zig");
const safety_url = @import("safety/url.zig");

pub const feed_url: []const u8 = "https://archlinux.org/feeds/news/";

const intervention_hints = [_][]const u8{
    "manual intervention",
    "action required",
    "requires intervention",
    "requires manual",
};

/// Mirrors `src/news.rs::NewsItem` JSON fields 1:1.
pub const NewsItem = struct {
    title: []u8,
    link: []u8,
    pub_date: ?[]u8 = null,
    pub_epoch: ?i64 = null,
    needs_action: bool = false,

    pub fn deinit(self: *NewsItem, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        allocator.free(self.link);
        if (self.pub_date) |d| allocator.free(d);
        self.* = undefined;
    }
};

pub fn deinitNews(allocator: std.mem.Allocator, list: *std.ArrayList(NewsItem)) void {
    for (list.items) |*item| item.deinit(allocator);
    list.deinit(allocator);
    list.* = .empty;
}

/// Minimal RSS parser: extracts up to 30 `<item>` blocks, sanitizes titles,
/// blanks unsafe links via the shared external-URL gate, and detects intervention hints.
pub fn parseRss(allocator: std.mem.Allocator, xml: []const u8) !std.ArrayList(NewsItem) {
    var out: std.ArrayList(NewsItem) = .empty;
    errdefer deinitNews(allocator, &out);

    var blocks = std.mem.splitSequence(u8, xml, "<item>");
    _ = blocks.next(); // skip header before first <item>

    while (blocks.next()) |block| {
        const end = std.mem.indexOf(u8, block, "</item>") orelse block.len;
        const item = block[0..end];

        const raw_title = tagText(item, "title") orelse "";
        const raw_link = tagText(item, "link") orelse "";
        const raw_pub = tagText(item, "pubDate");
        const raw_desc = tagText(item, "description") orelse "";

        if (std.mem.trim(u8, raw_title, " \t\r\n").len == 0) continue;

        const hay = try std.fmt.allocPrint(allocator, "{s} {s}", .{ raw_title, raw_desc });
        defer allocator.free(hay);
        var needs_action = false;
        for (intervention_hints) |hint| {
            if (containsCaseInsensitive(hay, hint)) {
                needs_action = true;
                break;
            }
        }

        const unescaped = try htmlUnescape(allocator, raw_title);
        defer allocator.free(unescaped);
        const clean_title = try safety_text.sanitizeTerminal(allocator, unescaped);
        errdefer allocator.free(clean_title);

        const clean_link = if (safety_url.validateExternalUrl(allocator, raw_link)) |host| blk: {
            allocator.free(host);
            break :blk try allocator.dupe(u8, raw_link);
        } else |_| try allocator.dupe(u8, "");
        errdefer allocator.free(clean_link);

        const pub_date_dup: ?[]u8 = if (raw_pub) |p| try safety_text.sanitizeTerminal(allocator, p) else null;
        errdefer if (pub_date_dup) |p| allocator.free(p);
        const pub_epoch: ?i64 = if (raw_pub) |p| parseRfc2822Epoch(p) else null;

        try out.append(allocator, .{
            .title = clean_title,
            .link = clean_link,
            .pub_date = pub_date_dup,
            .pub_epoch = pub_epoch,
            .needs_action = needs_action,
        });
        if (out.items.len >= 30) break;
    }

    return out;
}

fn containsCaseInsensitive(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn tagText(block: []const u8, comptime tag: []const u8) ?[]const u8 {
    const open = "<" ++ tag ++ ">";
    const close = "</" ++ tag ++ ">";
    const start_idx = std.mem.indexOf(u8, block, open) orelse return null;
    const after = start_idx + open.len;
    const end_rel = std.mem.indexOf(u8, block[after..], close) orelse return null;
    return std.mem.trim(u8, block[after .. after + end_rel], " \t\r\n");
}

fn htmlUnescape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const replacements = .{
        .{ "&amp;", "&" },
        .{ "&lt;", "<" },
        .{ "&gt;", ">" },
        .{ "&quot;", "\"" },
        .{ "&#39;", "'" },
        .{ "<![CDATA[", "" },
        .{ "]]>", "" },
    };
    var cur = try allocator.dupe(u8, input);
    errdefer allocator.free(cur);
    inline for (replacements) |pair| {
        const next = try std.mem.replaceOwned(u8, allocator, cur, pair[0], pair[1]);
        allocator.free(cur);
        cur = next;
    }
    const trimmed = std.mem.trim(u8, cur, " \t\r\n");
    const out = try allocator.dupe(u8, trimmed);
    allocator.free(cur);
    return out;
}

/// True when any item needs manual action (within 7 days if `recent_only`; unparseable dates fail-closed).
pub fn hasIntervention(items: []const NewsItem, now_epoch: i64, recent_only: bool) bool {
    for (items) |item| {
        if (!item.needs_action) continue;
        if (!recent_only) return true;
        const ep = item.pub_epoch orelse if (item.pub_date) |pd| parseRfc2822Epoch(pd) else null;
        if (ep) |e| {
            if (now_epoch - e < 7 * 86400) return true;
        } else {
            return true; // fail-closed for safety
        }
    }
    return false;
}

/// Parse RFC2822 dates (`Mon, 01 Jan 2026 00:00:00 +0000`) to Unix epoch seconds.
pub fn parseRfc2822Epoch(input: []const u8) ?i64 {
    var s = std.mem.trim(u8, input, " \t\r\n");
    if (std.mem.indexOf(u8, s, ", ")) |comma| {
        s = std.mem.trim(u8, s[comma + 2 ..], " \t\r\n");
    }

    var parts = std.mem.tokenizeAny(u8, s, " \t");
    const day_s = parts.next() orelse return null;
    const mon_s = parts.next() orelse return null;
    const year_s = parts.next() orelse return null;
    const time_s = parts.next() orelse return null;
    const tz_s = parts.next() orelse return null;
    if (parts.next() != null) return null;

    const day = std.fmt.parseInt(i64, day_s, 10) catch return null;
    if (day < 1 or day > 31) return null;
    const month: i64 = parseMonth(mon_s) orelse return null;
    const year = std.fmt.parseInt(i64, year_s, 10) catch return null;
    if (year < 1970 or year > 9999) return null;

    var t_it = std.mem.splitScalar(u8, time_s, ':');
    const hh_s = t_it.next() orelse return null;
    const mm_s = t_it.next() orelse return null;
    const ss_s = t_it.next() orelse return null;
    if (t_it.next() != null) return null;

    const hh = std.fmt.parseInt(i64, hh_s, 10) catch return null;
    const mm = std.fmt.parseInt(i64, mm_s, 10) catch return null;
    const ss = std.fmt.parseInt(i64, ss_s, 10) catch return null;
    if (hh < 0 or hh >= 24 or mm < 0 or mm >= 60 or ss < 0 or ss >= 61) return null;

    const tz_secs = parseTzOffset(tz_s) orelse return null;

    // Howard Hinnant civil-from-days inverse
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = @mod(y, 400);
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + hh * 3600 + mm * 60 + ss - tz_secs;
}

fn parseMonth(m: []const u8) ?i64 {
    if (std.mem.eql(u8, m, "Jan")) return 1;
    if (std.mem.eql(u8, m, "Feb")) return 2;
    if (std.mem.eql(u8, m, "Mar")) return 3;
    if (std.mem.eql(u8, m, "Apr")) return 4;
    if (std.mem.eql(u8, m, "May")) return 5;
    if (std.mem.eql(u8, m, "Jun")) return 6;
    if (std.mem.eql(u8, m, "Jul")) return 7;
    if (std.mem.eql(u8, m, "Aug")) return 8;
    if (std.mem.eql(u8, m, "Sep")) return 9;
    if (std.mem.eql(u8, m, "Oct")) return 10;
    if (std.mem.eql(u8, m, "Nov")) return 11;
    if (std.mem.eql(u8, m, "Dec")) return 12;
    return null;
}

fn parseTzOffset(tz: []const u8) ?i64 {
    if (std.ascii.eqlIgnoreCase(tz, "UT") or std.ascii.eqlIgnoreCase(tz, "GMT") or std.ascii.eqlIgnoreCase(tz, "Z")) {
        return 0;
    }
    if (tz.len != 5) return null;
    const sign: i64 = if (tz[0] == '+') 1 else if (tz[0] == '-') -1 else return null;
    const hh = std.fmt.parseInt(i64, tz[1..3], 10) catch return null;
    const mm = std.fmt.parseInt(i64, tz[3..5], 10) catch return null;
    if (hh > 14 or mm > 59) return null;
    return sign * (hh * 3600 + mm * 60);
}

/// Fail-open live fetch of Arch news RSS.
pub fn fetchArchNews(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    enabled: bool,
    timeout_secs: u64,
    skip_live: bool,
) !std.ArrayList(NewsItem) {
    if (!enabled or skip_live) return .empty;
    const bounded_timeout = @min(@max(timeout_secs, 3), 10);
    const xml = aur.fetchBoundedText(allocator, io, client, feed_url, aur.feed_body_cap_bytes, bounded_timeout) catch return .empty;
    defer allocator.free(xml);
    return try parseRss(allocator, xml);
}

test "parseRfc2822Epoch matches verified vectors" {
    try std.testing.expectEqual(@as(?i64, 1767225600), parseRfc2822Epoch("Mon, 01 Jan 2026 00:00:00 +0000"));
    try std.testing.expectEqual(@as(?i64, 0), parseRfc2822Epoch("Thu, 01 Jan 1970 00:00:00 +0000"));
    try std.testing.expectEqual(@as(?i64, 1692095400), parseRfc2822Epoch("Tue, 15 Aug 2023 12:30:00 +0200"));
    try std.testing.expectEqual(@as(?i64, 1692095400), parseRfc2822Epoch("Tue, 15 Aug 2023 10:30:00 +0000"));
    try std.testing.expect(parseRfc2822Epoch("not a date") == null);
    try std.testing.expect(parseRfc2822Epoch("32 Foo 2026 99:99:99 +0000") == null);
    try std.testing.expect(parseRfc2822Epoch("") == null);
}

test "parseRss detects interventions, sanitizes hostile titles, and blanks unsafe links" {
    const gpa = std.testing.allocator;
    const feed =
        \\<rss><channel>
        \\<item><title>Linux 6.9 requires manual intervention</title><link>https://archlinux.org/news/1</link><pubDate>Mon, 01 Jan 2026 00:00:00 +0000</pubDate><description>Action required</description></item>
        \\<item><title>
    ++ "\x1b[31M\u{202e}fake\u{200d}line" ++
        \\</title><link>javascript:alert(1)</link></item>
        \\<item><title>تحديث النواة</title><link>https://archlinux.org/news/a</link></item>
        \\</channel></rss>
    ;
    var items = try parseRss(gpa, feed);
    defer deinitNews(gpa, &items);

    try std.testing.expectEqual(@as(usize, 3), items.items.len);
    try std.testing.expect(items.items[0].needs_action);
    try std.testing.expectEqualStrings("https://archlinux.org/news/1", items.items[0].link);
    try std.testing.expectEqualStrings("[31Mfakeline", items.items[1].title);
    try std.testing.expectEqualStrings("", items.items[1].link);
    try std.testing.expectEqualStrings("تحديث النواة", items.items[2].title);
    try std.testing.expect(hasIntervention(items.items, 1767225600 + 3600, true));
}
