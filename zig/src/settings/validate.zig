//! Per-key validation, single-source numeric clamps, and Levenshtein<=2 nearest-key suggestion.
//! Mirrors `src/settings/validate.rs` 1:1.
const std = @import("std");
const catalog = @import("catalog.zig");

const remove_flag_allow = [_][]const u8{ "R", "Rs", "Rns", "Ru", "Rsu", "Rn", "Rc", "Rdd" };
const diff_pager_values = [_]catalog.EnumVal{
    .{ .name = "auto", .desc = "auto-detect" },
    .{ .name = "bat", .desc = "bat" },
    .{ .name = "less", .desc = "less" },
    .{ .name = "cat", .desc = "cat" },
};

pub const Clamp = struct {
    min: u64,
    max: u64,
};

/// Single source of truth for numeric clamps (used by validator and docs generator).
pub fn numericClamp(key: []const u8) ?Clamp {
    if (std.mem.eql(u8, key, "tui.debounce_ms")) return .{ .min = 50, .max = 5000 };
    if (std.mem.eql(u8, key, "tui.poll_ms")) return .{ .min = 50, .max = 1000 };
    if (std.mem.eql(u8, key, "search.timeout_secs")) return .{ .min = 3, .max = 30 };
    if (std.mem.eql(u8, key, "behavior.verbose")) return .{ .min = 0, .max = 255 };
    if (std.mem.eql(u8, key, "behavior.clean_clones_days")) return .{ .min = 0, .max = 3650 };
    if (std.mem.eql(u8, key, "behavior.clean_interval_secs")) return .{ .min = 0, .max = 31_536_000 };
    return null;
}

/// Validate `raw` for `meta`. Returns `null` when valid, or an owned diagnostic reason.
pub fn validate(allocator: std.mem.Allocator, meta: *const catalog.SettingMeta, raw: []const u8) !?[]u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");

    const kind_reason: ?[]u8 = switch (meta.kind) {
        .bool => if (std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "false"))
            null
        else
            try allocator.dupe(u8, "must be true or false"),
        .u16 => try integerCheck(allocator, t, std.math.maxInt(u16)),
        .u32 => blk: {
            const v = std.fmt.parseInt(u32, t, 10) catch
                break :blk try allocator.dupe(u8, "expected a non-negative number");
            break :blk if (v >= 1) null else try allocator.dupe(u8, "expected at least 1");
        },
        .u64 => try integerCheck(allocator, t, std.math.maxInt(u64)),
        .usize => try integerCheck(allocator, t, std.math.maxInt(usize)),
        .@"enum" => |vals| try enumReason(allocator, vals, t),
        .style, .text, .opt_text => null,
        .pair_u16 => try pairCheck(allocator, t),
    };
    if (kind_reason) |r| return r;
    return try keySpecificCheck(allocator, meta, t);
}

fn integerCheck(allocator: std.mem.Allocator, t: []const u8, max: u64) !?[]u8 {
    const v = std.fmt.parseInt(u64, t, 10) catch |e| switch (e) {
        error.Overflow => return try allocator.dupe(u8, "value too large for this setting"),
        error.InvalidCharacter => return try allocator.dupe(u8, "expected a non-negative number"),
    };
    if (v <= max) return null;
    return try allocator.dupe(u8, "value too large for this setting");
}

fn pairCheck(allocator: std.mem.Allocator, t: []const u8) !?[]u8 {
    var it = std.mem.splitScalar(u8, t, ',');
    const a = it.next() orelse return try allocator.dupe(u8, "expected two comma-separated numbers (cols,rows)");
    const b = it.next() orelse return try allocator.dupe(u8, "expected two comma-separated numbers (cols,rows)");
    if (it.next() != null) return try allocator.dupe(u8, "expected two comma-separated numbers (cols,rows)");
    _ = std.fmt.parseInt(u16, std.mem.trim(u8, a, " \t"), 10) catch
        return try allocator.dupe(u8, "expected two comma-separated u16 values");
    _ = std.fmt.parseInt(u16, std.mem.trim(u8, b, " \t"), 10) catch
        return try allocator.dupe(u8, "expected two comma-separated u16 values");
    return null;
}

fn enumReason(allocator: std.mem.Allocator, vals: []const catalog.EnumVal, t: []const u8) !?[]u8 {
    for (vals) |v| {
        if (std.mem.eql(u8, v.name, t)) return null;
    }
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "expected one of [");
    for (vals, 0..) |v, i| {
        if (i > 0) try buf.append(allocator, '|');
        try buf.appendSlice(allocator, v.name);
    }
    try buf.append(allocator, ']');
    return try buf.toOwnedSlice(allocator);
}

fn uintRangeCheck(allocator: std.mem.Allocator, t: []const u8, min: u64, max: u64) !?[]u8 {
    const v = std.fmt.parseInt(u64, t, 10) catch
        return try allocator.dupe(u8, "expected a non-negative number");
    if (v >= min and v <= max) return null;
    return try std.fmt.allocPrint(allocator, "expected {d}..={d}", .{ min, max });
}

fn keySpecificCheck(allocator: std.mem.Allocator, meta: *const catalog.SettingMeta, t: []const u8) !?[]u8 {
    if (numericClamp(meta.key)) |c| {
        return try uintRangeCheck(allocator, t, c.min, c.max);
    }
    if (std.mem.eql(u8, meta.key, "behavior.diff_pager")) {
        if (t.len == 0) return null;
        return try enumReason(allocator, &diff_pager_values, t);
    }
    if (std.mem.eql(u8, meta.key, "behavior.remove_flags")) {
        const core = std.mem.trimStart(u8, std.mem.trim(u8, t, " \t"), "-");
        for (remove_flag_allow) |ok| {
            if (std.mem.eql(u8, core, ok)) return null;
        }
        return try allocator.dupe(u8, "allowed values: R|Rs|Rns|Ru|Rsu|Rn|Rc|Rdd");
    }
    if (std.mem.eql(u8, meta.key, "behavior.aur_rpc")) {
        if (t.len == 0 or std.mem.startsWith(u8, t, "http://") or std.mem.startsWith(u8, t, "https://")) {
            return null;
        }
        return try allocator.dupe(u8, "must start with http:// or https:// (blank = default)");
    }
    return null;
}

/// Nearest catalog key within Levenshtein distance <= 2 (catalog-order tie break).
pub fn nearestKey(typo: []const u8) ?[]const u8 {
    var best_key: ?[]const u8 = null;
    var best_dist: usize = 3;
    for (catalog.catalog) |meta| {
        if (levenshtein2(typo, meta.key)) |d| {
            if (d <= 2 and d < best_dist) {
                best_dist = d;
                best_key = meta.key;
            }
        }
    }
    return best_key;
}

fn decodeCodepoints(s: []const u8, out: *[128]u21) ?usize {
    const view = std.unicode.Utf8View.init(s) catch return null;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (n >= out.len) return null;
        out[n] = cp;
        n += 1;
    }
    return n;
}

fn levenshtein2(a: []const u8, b: []const u8) ?usize {
    var a_cp: [128]u21 = undefined;
    var b_cp: [128]u21 = undefined;
    const alen = decodeCodepoints(a, &a_cp) orelse return null;
    const blen = decodeCodepoints(b, &b_cp) orelse return null;
    const diff = if (alen >= blen) alen - blen else blen - alen;
    if (diff > 2) return null;

    var prev: [129]usize = undefined;
    var row: [129]usize = undefined;
    for (0..blen + 1) |j| prev[j] = j;

    for (a_cp[0..alen], 0..) |ca, i| {
        row[0] = i + 1;
        var row_min: usize = row[0];
        for (b_cp[0..blen], 0..) |cb, j| {
            const sub = prev[j] + @as(usize, if (ca != cb) 1 else 0);
            const val = @min(sub, @min(row[j] + 1, prev[j + 1] + 1));
            row[j + 1] = val;
            if (val < row_min) row_min = val;
        }
        if (row_min > 2) return null;
        @memcpy(prev[0 .. blen + 1], row[0 .. blen + 1]);
    }
    return prev[blen];
}

test "validate clamps, enums, allowlists, pairs, and nearestKey suggestions" {
    const gpa = std.testing.allocator;

    const m_deb = catalog.SettingMeta.lookup("tui.debounce_ms").?;
    {
        const err = (try validate(gpa, m_deb, "0")).?;
        defer gpa.free(err);
        try std.testing.expect(std.mem.indexOf(u8, err, "50..=5000") != null);
    }
    try std.testing.expect((try validate(gpa, m_deb, "5000")) == null);

    const m_keep = catalog.SettingMeta.lookup("behavior.clean_keep").?;
    {
        const err = (try validate(gpa, m_keep, "0")).?;
        defer gpa.free(err);
        try std.testing.expect(std.mem.indexOf(u8, err, "at least 1") != null);
    }

    const m_rem = catalog.SettingMeta.lookup("behavior.remove_flags").?;
    try std.testing.expect((try validate(gpa, m_rem, "-Rns")) == null);
    {
        const err = (try validate(gpa, m_rem, "--noconfirm; rm -rf")).?;
        defer gpa.free(err);
        try std.testing.expect(std.mem.indexOf(u8, err, "allowed values") != null);
    }

    try std.testing.expectEqualStrings("search.limit", nearestKey("search.limt").?);
    try std.testing.expectEqualStrings("behavior.readonly", nearestKey("behaviour.readonly").?);
    try std.testing.expectEqualStrings("search.limit", nearestKey("search.limiت").?);
    try std.testing.expect(nearestKey("writeonly") == null);

    // Every clamped catalog key must accept its min/max and reject min-1 / max+1
    var clamped_count: usize = 0;
    for (catalog.catalog) |meta| {
        if (numericClamp(meta.key)) |c| {
            clamped_count += 1;
            const lo_s = try std.fmt.allocPrint(gpa, "{d}", .{c.min});
            defer gpa.free(lo_s);
            try std.testing.expect((try validate(gpa, &meta, lo_s)) == null);

            const hi_s = try std.fmt.allocPrint(gpa, "{d}", .{c.max});
            defer gpa.free(hi_s);
            try std.testing.expect((try validate(gpa, &meta, hi_s)) == null);

            const over_s = try std.fmt.allocPrint(gpa, "{d}", .{c.max + 1});
            defer gpa.free(over_s);
            const over_err = (try validate(gpa, &meta, over_s)).?;
            defer gpa.free(over_err);

            if (c.min > 0) {
                const under_s = try std.fmt.allocPrint(gpa, "{d}", .{c.min - 1});
                defer gpa.free(under_s);
                const under_err = (try validate(gpa, &meta, under_s)).?;
                defer gpa.free(under_err);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 6), clamped_count);
}
