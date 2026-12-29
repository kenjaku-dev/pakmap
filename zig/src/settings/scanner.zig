//! Lexical TOML key scanner (mirrors `src/settings/scanner.rs` 1:1).
//! Reports explicit `key =` lines with 1-based line numbers; fails open on garbage.
//! Also exports `parseHeader`, `splitKeyValue`, `balance`, and `dotted` for `write.zig`.
const std = @import("std");

pub const Found = struct {
    key: []u8,
    line_no: usize,
};

pub const Scan = struct {
    keys: std.ArrayList(Found) = .empty,

    pub fn deinit(self: *Scan, allocator: std.mem.Allocator) void {
        for (self.keys.items) |f| allocator.free(f.key);
        self.keys.deinit(allocator);
        self.* = .{};
    }
};

pub const MultilineDelim = enum {
    none,
    double_triple, // """
    single_triple, // '''

    pub fn str(self: MultilineDelim) []const u8 {
        return switch (self) {
            .none => "",
            .double_triple => "\"\"\"",
            .single_triple => "'''",
        };
    }
};

pub const BalanceResult = struct {
    open: usize,
    multiline: MultilineDelim,
};

pub fn scan(allocator: std.mem.Allocator, source: []const u8) !Scan {
    var out: Scan = .{};
    errdefer out.deinit(allocator);

    var section: std.ArrayList([]u8) = .empty;
    defer {
        for (section.items) |s| allocator.free(s);
        section.deinit(allocator);
    }

    var open_brackets: usize = 0;
    var multiline: MultilineDelim = .none;
    var key_line_continues = false;

    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        // Rust `str::lines()` drops a trailing empty element after final `\n`
        if (lines.index == null and line.len == 0 and source.len > 0 and source[source.len - 1] == '\n') break;
        line_no += 1;

        if (key_line_continues) {
            const b = balance(line, open_brackets, multiline);
            open_brackets = b.open;
            multiline = b.multiline;
            key_line_continues = open_brackets > 0 or multiline != .none;
            continue;
        }

        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') {
            open_brackets = 0;
            continue;
        }
        if (startsHeader(trimmed)) {
            open_brackets = 0;
            if (try parseHeader(allocator, trimmed)) |path| {
                for (section.items) |s| allocator.free(s);
                section.deinit(allocator);
                section = path;
            }
            continue;
        }
        if (splitKeyValue(trimmed)) |kv| {
            const full = try dotted(allocator, section.items, kv.key);
            errdefer allocator.free(full);
            try out.keys.append(allocator, .{ .key = full, .line_no = line_no });
            const b = balance(kv.rest, 0, multiline);
            open_brackets = b.open;
            multiline = b.multiline;
            key_line_continues = open_brackets > 0 or multiline != .none;
        }
    }
    return out;
}

fn startsHeader(line: []const u8) bool {
    return line.len > 0 and line[0] == '[';
}

/// Header -> dotted section path (`[x]`, `[x.y]`, `[[x]]`, `["x.y"]`).
pub fn parseHeader(allocator: std.mem.Allocator, line: []const u8) !?std.ArrayList([]u8) {
    const t = std.mem.trim(u8, line, " \t\r");
    var body: []const u8 = undefined;
    if (std.mem.startsWith(u8, t, "[[")) {
        if (!std.mem.endsWith(u8, t, "]]") or t.len < 4) return null;
        body = t[2 .. t.len - 2];
    } else {
        if (t.len < 2 or t[0] != '[' or t[t.len - 1] != ']') return null;
        body = t[1 .. t.len - 1];
    }
    return try splitDotted(allocator, body);
}

pub fn splitDotted(allocator: std.mem.Allocator, body: []const u8) !std.ArrayList([]u8) {
    var parts: std.ArrayList([]u8) = .empty;
    errdefer {
        for (parts.items) |p| allocator.free(p);
        parts.deinit(allocator);
    }

    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(allocator);
    var quote: ?u8 = null;

    for (body) |ch| {
        if (quote) |q| {
            if (ch == q) {
                quote = null;
            } else {
                try cur.append(allocator, ch);
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '.') {
            if (std.mem.trim(u8, cur.items, " \t").len > 0) {
                const dup = try allocator.dupe(u8, cur.items);
                errdefer allocator.free(dup);
                try parts.append(allocator, dup);
            }
            cur.clearRetainingCapacity();
        } else {
            try cur.append(allocator, ch);
        }
    }
    if (std.mem.trim(u8, cur.items, " \t").len > 0) {
        const dup = try allocator.dupe(u8, cur.items);
        errdefer allocator.free(dup);
        try parts.append(allocator, dup);
    }
    return parts;
}

pub const SplitKv = struct {
    key: []const u8,
    rest: []const u8,
    eq_idx: usize,
};

pub fn splitKeyValue(line: []const u8) ?SplitKv {
    var quote: ?u8 = null;
    var eq_opt: ?usize = null;
    for (line, 0..) |ch, i| {
        if (quote) |q| {
            if (ch == q) quote = null;
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        } else if (ch == '=') {
            eq_opt = i;
            break;
        }
    }
    const eq = eq_opt orelse return null;
    if (std.mem.indexOfScalar(u8, line[0..eq], '#') != null) return null;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    if (key.len == 0 or !isTomlKey(key)) return null;
    return .{
        .key = key,
        .rest = std.mem.trim(u8, line[eq + 1 ..], " \t"),
        .eq_idx = eq,
    };
}

fn isTomlKey(key: []const u8) bool {
    var comps: usize = 0;
    var comp_start: usize = 0;
    var quote: ?u8 = null;

    var i: usize = 0;
    while (i <= key.len) : (i += 1) {
        const is_end = (i == key.len);
        const ch: u8 = if (is_end) '.' else key[i];
        if (quote) |q| {
            if (!is_end and ch == q) quote = null;
            continue;
        }
        if (is_end or ch == '.') {
            const comp = key[comp_start..i];
            if (!compOk(comp)) return false;
            comps += 1;
            comp_start = i + 1;
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
        }
    }
    return comps > 0;
}

fn compOk(comp: []const u8) bool {
    if (comp.len == 0) return false;
    if (comp[0] == '"' or comp[0] == '\'') return true;
    for (comp) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

pub fn balance(chunk: []const u8, open: usize, multiline: MultilineDelim) BalanceResult {
    if (multiline != .none) {
        const delim = multiline.str();
        if (std.mem.indexOf(u8, chunk, delim)) |pos| {
            const after = chunk[pos + delim.len ..];
            return balanceRest(after, open);
        }
        return .{ .open = open, .multiline = multiline };
    }
    return balanceRest(chunk, open);
}

fn balanceRest(chunk: []const u8, initial_open: usize) BalanceResult {
    var open = initial_open;
    var i: usize = 0;
    while (i < chunk.len) {
        if (chunk[i] == '#' and open == 0) return .{ .open = open, .multiline = .none };
        if (chunk[i] == '[' or chunk[i] == '{') {
            open += 1;
            i += 1;
            continue;
        }
        if (chunk[i] == ']' or chunk[i] == '}') {
            if (open > 0) open -= 1;
            i += 1;
            continue;
        }
        if (chunk[i] == '"' or chunk[i] == '\'') {
            const q = chunk[i];
            if (i + 2 < chunk.len and chunk[i + 1] == q and chunk[i + 2] == q) {
                const delim: MultilineDelim = if (q == '"') .double_triple else .single_triple;
                if (std.mem.indexOf(u8, chunk[i + 3 ..], delim.str())) |rel| {
                    i = i + 3 + rel + 3;
                    continue;
                }
                return .{ .open = open, .multiline = delim };
            }
            var j = i + 1;
            while (j < chunk.len) {
                if (chunk[j] == '\\' and q == '"') {
                    j += 2;
                    continue;
                }
                if (chunk[j] == q) break;
                j += 1;
            }
            i = if (j < chunk.len) j + 1 else chunk.len;
            continue;
        }
        i += 1;
    }
    return .{ .open = open, .multiline = .none };
}

pub fn dotted(allocator: std.mem.Allocator, section: []const []const u8, key: []const u8) ![]u8 {
    var key_parts = try splitDotted(allocator, key);
    defer {
        for (key_parts.items) |p| allocator.free(p);
        key_parts.deinit(allocator);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var first = true;
    for (section) |s| {
        if (!first) try out.append(allocator, '.');
        try out.appendSlice(allocator, s);
        first = false;
    }
    for (key_parts.items) |kp| {
        if (!first) try out.append(allocator, '.');
        try out.appendSlice(allocator, kp);
        first = false;
    }
    return try out.toOwnedSlice(allocator);
}

test "scanner handles inline arrays, comments, quoted headers, multiline values, and garbage" {
    const gpa = std.testing.allocator;

    {
        var s = try scan(gpa, "[tui]\npopup_info = [70, 60]\npopup = { a = 1, b = 2 }\n");
        defer s.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), s.keys.items.len);
        try std.testing.expectEqualStrings("tui.popup_info", s.keys.items[0].key);
        try std.testing.expectEqualStrings("tui.popup", s.keys.items[1].key);
    }
    {
        var s = try scan(gpa, "[search]\n# limit = 5 (comment)\nlimit = 7 # also = comment\n");
        defer s.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), s.keys.items.len);
        try std.testing.expectEqualStrings("search.limit", s.keys.items[0].key);
        try std.testing.expectEqual(@as(usize, 3), s.keys.items[0].line_no);
    }
    {
        const multi =
            \\[tui]
            \\popup_info = [
            \\  70,
            \\  60,
            \\]
            \\tick_chars = """
            \\multi"""
            \\debounce_ms = 400
            \\[x]
            \\empty_string = ""
            \\[x.close]
            \\y = 3
            \\
        ;
        var s = try scan(gpa, multi);
        defer s.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 5), s.keys.items.len);
        try std.testing.expectEqualStrings("x.close.y", s.keys.items[4].key);
    }
    {
        var g = try scan(gpa, "this is not toml ((( ==");
        defer g.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), g.keys.items.len);
    }
    {
        // Array-of-tables header `[[behavior]]` and `#` inside quoted strings
        var s = try scan(gpa, "[[behavior]]\naur_rpc = \"https://a#b[c\"\nreadonly = true\n");
        defer s.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), s.keys.items.len);
        try std.testing.expectEqualStrings("behavior.aur_rpc", s.keys.items[0].key);
        try std.testing.expectEqualStrings("behavior.readonly", s.keys.items[1].key);
    }
}
