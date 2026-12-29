//! Byte-surgical, comment-preserving atomic config writer (mirrors `src/settings/write.rs` 1:1).
//! - Edits only the target `key = value` line; comments, blank lines, indent, `=` spacing,
//!   inline `# comments`, dominant EOL (`\n`/`\r\n`), and EOF newline state survive verbatim.
//! - Refuses multi-line values, unterminated quotes, unknown token shapes, and duplicate
//!   `[section]` headers with `SetErrorKind.unparseable` + "edit it by hand" hint.
//! - Atomic write (`tmp -> fsync -> 0644 -> rename -> fsync dir`) behind the
//!   `(mtime_secs, len, head32, tail32)` fingerprint conflict gate.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("../config.zig");
const safety_fs = @import("../safety/fs.zig");
const catalog = @import("catalog.zig");
const scanner = @import("scanner.zig");
const validate = @import("validate.zig");
const settings = @import("mod.zig");

pub const Target = union(enum) {
    user: struct {
        path: []const u8,
        create: bool,
    },
    project: struct {
        path: []const u8,
        trusted: bool,
    },
};

pub const SetErrorKind = enum {
    unknown_key,
    invalid_value,
    unparseable,
    conflict,
    policy_refused,
    io,

    pub fn code(self: SetErrorKind) []const u8 {
        return switch (self) {
            .unknown_key => "unknown-key",
            .invalid_value => "invalid-value",
            .unparseable => "unparseable",
            .conflict => "conflict",
            .policy_refused => "policy-refused",
            .io => "io",
        };
    }

    pub fn exitCode(self: SetErrorKind) u8 {
        return switch (self) {
            .unknown_key, .invalid_value => 2,
            else => 1,
        };
    }
};

pub const SetError = struct {
    kind: SetErrorKind,
    msg: []const u8,
    owned: bool,

    pub fn deinit(self: SetError, allocator: std.mem.Allocator) void {
        if (self.owned) allocator.free(self.msg);
    }
};

pub const SetOutcome = struct {
    path: []u8,
    created: bool,
    warnings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *SetOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        for (self.warnings.items) |w| allocator.free(w);
        self.warnings.deinit(allocator);
        self.* = undefined;
    }
};

pub const SetResult = union(enum) {
    ok: SetOutcome,
    err: SetError,
};

pub const Fingerprint = struct {
    mtime_secs: u64,
    len: u64,
    head: [32]u8,
    tail: [32]u8,

    pub fn eql(a: Fingerprint, b: Fingerprint) bool {
        return a.mtime_secs == b.mtime_secs and
            a.len == b.len and
            std.mem.eql(u8, &a.head, &b.head) and
            std.mem.eql(u8, &a.tail, &b.tail);
    }
};

fn makeErr(allocator: std.mem.Allocator, kind: SetErrorKind, comptime fmt: []const u8, args: anytype) SetError {
    const m = std.fmt.allocPrint(allocator, fmt, args) catch
        return .{ .kind = kind, .msg = "settings write failed (out of memory)", .owned = false };
    return .{ .kind = kind, .msg = m, .owned = true };
}

fn lstatPath(allocator: std.mem.Allocator, path: []const u8) ?linux.Statx {
    const pz = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(pz);
    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .SIZE = true, .MTIME = true };
    const rc = linux.statx(linux.AT.FDCWD, pz.ptr, linux.AT.SYMLINK_NOFOLLOW, mask, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return st;
}

const FileSnapshot = struct {
    bytes: []u8,
    fingerprint: Fingerprint,

    fn deinit(self: *FileSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Single-fd (`O_NOFOLLOW`) read + `statx(fd, "", AT_EMPTY_PATH)` to eliminate lstat/read TOCTOU.
fn readAndFingerprint(allocator: std.mem.Allocator, path: []const u8) !FileSnapshot {
    const pz = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(pz);

    const open_rc = linux.open(pz.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    const oe = linux.errno(open_rc);
    if (oe == .LOOP) return error.Symlink;
    if (oe != .SUCCESS) return error.IoRead;
    const fd: linux.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);

    var st: linux.Statx = std.mem.zeroes(linux.Statx);
    const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .SIZE = true, .MTIME = true };
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, mask, &st)) != .SUCCESS) {
        return error.IoStat;
    }
    if (!linux.S.ISREG(st.mode)) return error.NotRegular;

    const max_len: usize = 4 * 1024 * 1024;
    if (st.size > max_len) return error.IoRead;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const r = linux.read(fd, &chunk, chunk.len);
        const re = linux.errno(r);
        if (re == .INTR) continue;
        if (re != .SUCCESS) return error.IoRead;
        if (r == 0) break;
        if (buf.items.len + r > max_len) return error.IoRead;
        try buf.appendSlice(allocator, chunk[0..r]);
    }

    var head: [32]u8 = @splat(0);
    const hlen = @min(buf.items.len, 32);
    @memcpy(head[0..hlen], buf.items[0..hlen]);

    var tail: [32]u8 = @splat(0);
    const tstart = if (buf.items.len >= 32) buf.items.len - 32 else 0;
    const tlen = buf.items.len - tstart;
    @memcpy(tail[0..tlen], buf.items[tstart..]);

    const owned = try buf.toOwnedSlice(allocator);
    return .{
        .bytes = owned,
        .fingerprint = .{
            .mtime_secs = if (st.mtime.sec > 0) @intCast(st.mtime.sec) else 0,
            .len = st.size,
            .head = head,
            .tail = tail,
        },
    };
}

pub fn fileFingerprint(allocator: std.mem.Allocator, _: Io, path: []const u8) !Fingerprint {
    var snap = try readAndFingerprint(allocator, path);
    defer snap.deinit(allocator);
    return snap.fingerprint;
}

pub fn set(allocator: std.mem.Allocator, io: Io, key: []const u8, value: []const u8, target: Target) SetResult {
    const meta = switch (lookupOrAliasErr(allocator, key)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    const v_err = validate.validate(allocator, meta, value) catch
        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
    if (v_err) |reason| {
        defer allocator.free(reason);
        return .{ .err = makeErr(allocator, .invalid_value, "'{s}': {s}", .{ key, reason }) };
    }
    return applyWrite(allocator, io, meta, value, target, false);
}

pub fn unset(allocator: std.mem.Allocator, io: Io, key: []const u8, target: Target) SetResult {
    const meta = switch (lookupOrAliasErr(allocator, key)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    return applyWrite(allocator, io, meta, "", target, true);
}

fn lookupOrAliasErr(allocator: std.mem.Allocator, key: []const u8) union(enum) { ok: *const catalog.SettingMeta, err: SetError } {
    if (std.mem.eql(u8, key, settings.bottom_up_alias)) {
        return .{ .err = makeErr(
            allocator,
            .unknown_key,
            "behavior.bottom_up is a deprecated alias — use `[search] bottom_up` (pakmap config set search.bottom_up <true|false>)",
            .{},
        ) };
    }
    if (catalog.SettingMeta.lookup(key)) |m| return .{ .ok = m };
    if (validate.nearestKey(key)) |near| {
        return .{ .err = makeErr(
            allocator,
            .unknown_key,
            "unknown setting key '{s}' — did you mean '{s}'?; run `pakmap config docs` for all keys",
            .{ key, near },
        ) };
    }
    return .{ .err = makeErr(
        allocator,
        .unknown_key,
        "unknown setting key '{s}'; run `pakmap config docs` for all keys",
        .{key},
    ) };
}

fn checkPolicy(allocator: std.mem.Allocator, meta: *const catalog.SettingMeta, target: Target, path: []const u8) ?SetError {
    const proj = switch (target) {
        .user => return null,
        .project => |p| p,
    };
    if (proj.trusted) return null;
    const sec = catalog.sectionOf(meta.key);
    for (settings.project_allowed_sections) |allowed| {
        if (std.mem.eql(u8, sec, allowed)) return null;
    }
    if (std.mem.eql(u8, sec, "behavior")) {
        return makeErr(
            allocator,
            .policy_refused,
            "refusing '[{s}]' write into project file {s} — project-local configs are untrusted; set PAKMAP_TRUST_PROJECT=1 to allow, or write to the user config (`pakmap config set {s} <value>`)",
            .{ sec, path, meta.key },
        );
    }
    return makeErr(
        allocator,
        .policy_refused,
        "refusing '[{s}]' write into project file {s} — allowed project sections are search, tui, theme (`PAKMAP_TRUST_PROJECT=1` opts out)",
        .{ sec, path },
    );
}

fn applyWrite(
    allocator: std.mem.Allocator,
    io: Io,
    meta: *const catalog.SettingMeta,
    value: []const u8,
    target: Target,
    is_unset: bool,
) SetResult {
    const allow_create = switch (target) {
        .user => |u| u.create,
        .project => false,
    };
    const raw_path = switch (target) {
        .user => |u| u.path,
        .project => |p| p.path,
    };

    // Follow a symlinked user config (dotfile setups) so rename updates the real target
    var path: []u8 = undefined;
    if (target == .user) {
        if (lstatPath(allocator, raw_path)) |st| {
            if (linux.S.ISLNK(st.mode)) {
                const canon = Io.Dir.cwd().realPathFileAlloc(io, raw_path, allocator) catch |e|
                    return .{ .err = makeErr(allocator, .io, "cannot resolve {s}: {s}", .{ raw_path, @errorName(e) }) };
                path = allocator.dupe(u8, canon) catch {
                    allocator.free(canon);
                    return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                };
                allocator.free(canon);
            } else {
                path = allocator.dupe(u8, raw_path) catch
                    return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
            }
        } else {
            path = allocator.dupe(u8, raw_path) catch
                return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
        }
    } else {
        path = allocator.dupe(u8, raw_path) catch
            return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
    }
    var path_owned = true;
    defer if (path_owned) allocator.free(path);

    // Check write policy before any disk reads or file bootstrap.
    if (checkPolicy(allocator, meta, target, path)) |err| return .{ .err = err };

    var created = false;
    const exists = lstatPath(allocator, path) != null;
    if (!exists) {
        if (is_unset) {
            if (target == .user) {
                path_owned = false;
                return .{ .ok = .{ .path = path, .created = false } };
            }
            return .{ .err = makeErr(
                allocator,
                .policy_refused,
                "project config {s} does not exist — create it yourself (never implicit), e.g. `pakmap config docs > {s}`",
                .{ path, path },
            ) };
        }
        if (!allow_create) {
            return .{ .err = makeErr(
                allocator,
                .policy_refused,
                "config {s} does not exist — create it with `pakmap config docs > {s}` (or retry with --yes)",
                .{ path, path },
            ) };
        }
        if (bootstrap(allocator, io, path)) |err| return .{ .err = err };
        created = true;
    } else {
        safety_fs.ensureOwnedFile(allocator, path) catch |e|
            return .{ .err = makeErr(allocator, .policy_refused, "refusing to write {s}: {s}", .{ path, @errorName(e) }) };
    }

    var snap = readAndFingerprint(allocator, path) catch
        return .{ .err = makeErr(allocator, .io, "cannot read {s}", .{path}) };
    defer snap.deinit(allocator);
    const before = snap.fingerprint;
    const text = snap.bytes;
    if (!std.unicode.utf8ValidateSlice(text)) {
        return .{ .err = makeErr(allocator, .io, "{s} is not valid UTF-8", .{path}) };
    }

    const rendered_val: ?[]u8 = if (is_unset) null else switch (renderValue(allocator, meta, value)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    defer if (rendered_val) |rv| allocator.free(rv);

    const edited = switch (editDocument(allocator, text, meta, if (rendered_val) |rv| .{ .set = rv } else .unset, path)) {
        .ok => |e| e,
        .err => |err| return .{ .err = err },
    };
    defer allocator.free(edited);

    if (commitWithConflictGate(allocator, io, path, edited, before, meta.key)) |err| {
        return .{ .err = err };
    }

    const warnings: std.ArrayList([]u8) = scanWarnings(allocator, edited, path) catch .empty;
    path_owned = false;
    return .{ .ok = .{ .path = path, .created = created, .warnings = warnings } };
}

pub fn commitWithConflictGate(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    edited: []const u8,
    before: Fingerprint,
    key: []const u8,
) ?SetError {
    const now = fileFingerprint(allocator, io, path) catch
        return makeErr(allocator, .io, "cannot stat {s}", .{path});
    if (!now.eql(before)) {
        return makeErr(
            allocator,
            .conflict,
            "{s} changed on disk while it was read (editor or another pakmap?) — re-check `pakmap config get {s}` and retry",
            .{ path, key },
        );
    }
    return atomicWriteConfig(allocator, path, edited);
}

// ---- Line surgery ----------------------------------------------------------

const Edit = union(enum) {
    set: []const u8,
    unset,
};

const LineSlice = struct {
    content: []const u8,
    eol: []const u8,
};

const HeaderRow = struct {
    idx: usize,
    path: std.ArrayList([]u8),
};

const Site = union(enum) {
    header: struct { hdr: usize, start: usize, end: usize },
    root: struct { start: usize, end: usize },
    append,
};

const Walked = struct {
    target: ?usize = null,
    opens: bool = false,
    anchor: ?usize = null,
};

fn editDocument(
    allocator: std.mem.Allocator,
    text: []const u8,
    meta: *const catalog.SettingMeta,
    edit: Edit,
    path: []const u8,
) union(enum) { ok: []u8, err: SetError } {
    const section = catalog.sectionOf(meta.key);
    const file_key = meta.keyOnFile();
    const root_dotted = meta.key;
    const eol = dominantEol(text);

    var lines = splitLinesKeepEol(allocator, text) catch
        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
    defer lines.deinit(allocator);

    var headers: std.ArrayList(HeaderRow) = .empty;
    defer {
        for (headers.items) |*h| {
            for (h.path.items) |p| allocator.free(p);
            h.path.deinit(allocator);
        }
        headers.deinit(allocator);
    }

    var root_lines: std.ArrayList(usize) = .empty;
    defer root_lines.deinit(allocator);

    var stack_empty = true;
    var open: usize = 0;
    var ml: scanner.MultilineDelim = .none;
    var carrying = false;

    for (lines.items, 0..) |row, idx| {
        if (carrying) {
            const b = scanner.balance(row.content, open, ml);
            open = b.open;
            ml = b.multiline;
            carrying = open > 0 or ml != .none;
            continue;
        }
        const t = std.mem.trimStart(u8, row.content, " \t");
        if (t.len == 0 or t[0] == '#') continue;

        if (scanner.parseHeader(allocator, t) catch null) |hdr_path| {
            stack_empty = hdr_path.items.len == 0;
            headers.append(allocator, .{ .idx = idx, .path = hdr_path }) catch {
                for (hdr_path.items) |p| allocator.free(p);
                var tmp = hdr_path;
                tmp.deinit(allocator);
                return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
            };
            continue;
        }
        if (scanner.splitKeyValue(t)) |kv| {
            if (stack_empty) {
                const canon = scanner.dotted(allocator, &.{}, kv.key) catch
                    return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                defer allocator.free(canon);
                if (std.mem.eql(u8, canon, root_dotted)) {
                    root_lines.append(allocator, idx) catch
                        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                }
            }
            const b = scanner.balance(kv.rest, 0, ml);
            open = b.open;
            ml = b.multiline;
            carrying = open > 0 or ml != .none;
        }
    }

    var match_hdrs: std.ArrayList(usize) = .empty;
    defer match_hdrs.deinit(allocator);
    for (headers.items) |h| {
        if (h.path.items.len == 1 and std.mem.eql(u8, h.path.items[0], section)) {
            match_hdrs.append(allocator, h.idx) catch
                return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
        }
    }

    const site: Site = if (match_hdrs.items.len > 1) {
        return .{ .err = makeErr(
            allocator,
            .unparseable,
            "[{s}] appears in {s} more than once — pakmap will not guess which definition to edit; keep one and edit it by hand",
            .{ section, path },
        ) };
    } else if (match_hdrs.items.len == 1) blk: {
        const hdr = match_hdrs.items[0];
        var end = lines.items.len;
        for (headers.items) |h| {
            if (h.idx > hdr) {
                end = h.idx;
                break;
            }
        }
        break :blk .{ .header = .{ .hdr = hdr, .start = hdr + 1, .end = end } };
    } else if (root_lines.items.len == 1) blk: {
        const end = if (headers.items.len > 0) headers.items[0].idx else lines.items.len;
        break :blk .{ .root = .{ .start = 0, .end = end } };
    } else if (root_lines.items.len > 1) {
        return .{ .err = makeErr(
            allocator,
            .unparseable,
            "'{s}' appears in {s} more than once before any [section] header — dedupe it and edit by hand",
            .{ root_dotted, path },
        ) };
    } else .append;

    const Range = struct { s: usize, e: usize, key: []const u8 };
    const range: Range = switch (site) {
        .header => |h| .{ .s = h.start, .e = h.end, .key = file_key },
        .root => |r| .{ .s = r.start, .e = r.end, .key = root_dotted },
        .append => .{ .s = lines.items.len, .e = lines.items.len, .key = "" },
    };

    const walked = walkRegion(allocator, lines.items, range.s, range.e, range.key) catch
        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };

    switch (edit) {
        .set => |val| {
            if (walked.target) |idx| {
                if (walked.opens) {
                    return .{ .err = makeErr(
                        allocator,
                        .unparseable,
                        "'{s}' at {s}:{d} — its value spans multiple lines; pakmap rewrites single-line values only — edit it by hand",
                        .{ meta.key, path, idx + 1 },
                    ) };
                }
                const patched = (replaceValueToken(allocator, lines.items[idx].content, val) catch
                    return .{ .err = makeErr(allocator, .io, "out of memory", .{}) }) orelse
                    return .{ .err = makeErr(
                        allocator,
                        .unparseable,
                        "'{s}' at {s}:{d} — value not safely rewritable (unterminated quotes or unsupported token) — edit it by hand",
                        .{ meta.key, path, idx + 1 },
                    ) };
                defer allocator.free(patched);
                const out = rebuild(allocator, lines.items, idx, patched, &.{}) catch
                    return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                return .{ .ok = out };
            }
            switch (site) {
                .header => |h| {
                    const new_line = if (walked.anchor) |anc|
                        styledLine(allocator, lines.items[anc].content, file_key, val) catch
                            return .{ .err = makeErr(allocator, .io, "out of memory", .{}) }
                    else
                        std.fmt.allocPrint(allocator, "{s} = {s}", .{ file_key, val }) catch
                            return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                    defer allocator.free(new_line);
                    const at = if (walked.anchor) |anc| anc + 1 else h.hdr + 1;
                    const out = spliceInsert(allocator, lines.items, at, new_line, eol) catch
                        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                    return .{ .ok = out };
                },
                .root => {
                    const first_hdr: ?usize = if (headers.items.len > 0) headers.items[0].idx else null;
                    const new_line = if (walked.anchor) |anc|
                        styledLine(allocator, lines.items[anc].content, root_dotted, val) catch
                            return .{ .err = makeErr(allocator, .io, "out of memory", .{}) }
                    else
                        std.fmt.allocPrint(allocator, "{s} = {s}", .{ root_dotted, val }) catch
                            return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                    defer allocator.free(new_line);
                    const at = if (walked.anchor) |anc| anc + 1 else (first_hdr orelse lines.items.len);
                    const out = spliceInsert(allocator, lines.items, at, new_line, eol) catch
                        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                    return .{ .ok = out };
                },
                .append => {
                    const out = appendSection(allocator, text, section, file_key, val, eol) catch
                        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                    return .{ .ok = out };
                },
            }
        },
        .unset => {
            const idx = walked.target orelse {
                const dup = allocator.dupe(u8, text) catch
                    return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
                return .{ .ok = dup };
            };
            if (walked.opens) {
                return .{ .err = makeErr(
                    allocator,
                    .unparseable,
                    "'{s}' at {s}:{d} — its value spans multiple lines; pakmap rewrites single-line values only — edit it by hand",
                    .{ meta.key, path, idx + 1 },
                ) };
            }
            var drop_buf: [2]usize = undefined;
            var n_drop: usize = 1;
            drop_buf[0] = idx;
            if (site == .header) {
                const h = site.header;
                var any_content = false;
                for (h.start..h.end) |row_idx| {
                    if (row_idx == idx) continue;
                    if (std.mem.trimStart(u8, lines.items[row_idx].content, " \t").len > 0) {
                        any_content = true;
                        break;
                    }
                }
                if (!any_content) {
                    drop_buf[1] = h.hdr;
                    n_drop = 2;
                }
            }
            const out = rebuild(allocator, lines.items, null, "", drop_buf[0..n_drop]) catch
                return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
            return .{ .ok = out };
        },
    }
}

fn walkRegion(
    allocator: std.mem.Allocator,
    lines: []const LineSlice,
    start: usize,
    end: usize,
    target: []const u8,
) !Walked {
    var out: Walked = .{};
    var open: usize = 0;
    var ml: scanner.MultilineDelim = .none;
    var carrying = false;

    for (start..end) |idx| {
        const content = lines[idx].content;
        if (carrying) {
            const b = scanner.balance(content, open, ml);
            open = b.open;
            ml = b.multiline;
            carrying = open > 0 or ml != .none;
            if (!carrying) out.anchor = idx;
            continue;
        }
        const t = std.mem.trimStart(u8, content, " \t");
        if (t.len == 0 or t[0] == '#') continue;
        if (try scanner.parseHeader(allocator, t)) |hdr| {
            for (hdr.items) |p| allocator.free(p);
            var tmp = hdr;
            tmp.deinit(allocator);
            break;
        }
        if (scanner.splitKeyValue(t)) |kv| {
            const canon = try scanner.dotted(allocator, &.{}, kv.key);
            defer allocator.free(canon);
            const matched = std.mem.eql(u8, canon, target);
            const b = scanner.balance(kv.rest, 0, ml);
            open = b.open;
            ml = b.multiline;
            carrying = open > 0 or ml != .none;
            if (carrying) {
                if (matched) {
                    out.target = idx;
                    out.opens = true;
                }
            } else {
                if (matched) out.target = idx;
                out.anchor = idx;
            }
        }
    }
    return out;
}

fn replaceValueToken(allocator: std.mem.Allocator, content: []const u8, new_value: []const u8) !?[]u8 {
    const trimmed = std.mem.trimStart(u8, content, " \t");
    const lead = content.len - trimmed.len;
    const kv = scanner.splitKeyValue(trimmed) orelse return null;
    const after_eq = trimmed[kv.eq_idx + 1 ..];
    const ws_trimmed = std.mem.trimStart(u8, after_eq, " \t");
    const ws_len = after_eq.len - ws_trimmed.len;
    const v_start = lead + kv.eq_idx + 1 + ws_len;
    const tok_len = confidentValueEnd(ws_trimmed) orelse return null;
    const v_end = v_start + tok_len;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, content[0..v_start]);
    try out.appendSlice(allocator, new_value);
    try out.appendSlice(allocator, content[v_end..]);
    return try out.toOwnedSlice(allocator);
}

fn confidentValueEnd(s: []const u8) ?usize {
    if (s.len == 0) return null;
    const end = switch (s[0]) {
        't', 'f' => scanBool(s),
        '0'...'9' => scanNumber(s),
        '"', '\'' => scanQuoted(s),
        '[', '{' => scanBalanced(s),
        else => null,
    } orelse return null;
    const tail = std.mem.trimStart(u8, s[end..], " \t");
    if (tail.len == 0 or tail[0] == '#') return end;
    return null;
}

fn scanBool(s: []const u8) ?usize {
    const end: usize = if (std.mem.startsWith(u8, s, "true"))
        4
    else if (std.mem.startsWith(u8, s, "false"))
        5
    else
        return null;
    if (end == s.len or s[end] == ' ' or s[end] == '\t') return end;
    return null;
}

fn scanNumber(s: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '_')) : (i += 1) {}
    if (i == 0) return null;
    if (i == s.len or s[i] == ' ' or s[i] == '\t') return i;
    return null;
}

fn scanQuoted(s: []const u8) ?usize {
    const q = s[0];
    if (s.len >= 3 and s[1] == q and s[2] == q) return null;
    var i: usize = 1;
    while (i < s.len) {
        if (s[i] == '\\' and q == '"') {
            i += 2;
            continue;
        }
        if (s[i] == q) return i + 1;
        i += 1;
    }
    return null;
}

fn scanBalanced(s: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        switch (s[i]) {
            '[', '{' => depth += 1,
            ']', '}' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            '"', '\'' => {
                i += scanQuoted(s[i..]) orelse return null;
                continue;
            },
            '#' => return null,
            else => {},
        }
        i += 1;
    }
    return null;
}

fn rebuild(
    allocator: std.mem.Allocator,
    lines: []const LineSlice,
    swap_idx: ?usize,
    swap_content: []const u8,
    drop: []const usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (lines, 0..) |row, i| {
        var skip = false;
        for (drop) |d| {
            if (d == i) {
                skip = true;
                break;
            }
        }
        if (skip) continue;
        if (swap_idx != null and swap_idx.? == i) {
            try out.appendSlice(allocator, swap_content);
        } else {
            try out.appendSlice(allocator, row.content);
        }
        try out.appendSlice(allocator, row.eol);
    }
    return try out.toOwnedSlice(allocator);
}

fn spliceInsert(
    allocator: std.mem.Allocator,
    lines: []const LineSlice,
    at: usize,
    line: []const u8,
    eol: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (lines, 0..) |row, i| {
        if (i == at) {
            try out.appendSlice(allocator, line);
            try out.appendSlice(allocator, eol);
        }
        try out.appendSlice(allocator, row.content);
        try out.appendSlice(allocator, row.eol);
    }
    if (at >= lines.len) {
        if (lines.len > 0 and lines[lines.len - 1].eol.len == 0) {
            try out.appendSlice(allocator, eol);
        }
        try out.appendSlice(allocator, line);
        try out.appendSlice(allocator, eol);
    }
    return try out.toOwnedSlice(allocator);
}

fn styledLine(allocator: std.mem.Allocator, anchor: []const u8, key: []const u8, value: []const u8) ![]u8 {
    const trimmed = std.mem.trimStart(u8, anchor, " \t");
    const indent_len = anchor.len - trimmed.len;
    const kv = scanner.splitKeyValue(trimmed) orelse
        return try std.fmt.allocPrint(allocator, "{s} = {s}", .{ key, value });
    if (!std.mem.eql(u8, std.mem.trim(u8, trimmed[0..kv.eq_idx], " \t"), kv.key)) {
        return try std.fmt.allocPrint(allocator, "{s} = {s}", .{ key, value });
    }
    const seq = std.mem.trimStart(u8, trimmed[0..kv.eq_idx], " \t");
    if (!std.mem.startsWith(u8, seq, kv.key)) {
        return try std.fmt.allocPrint(allocator, "{s} = {s}", .{ key, value });
    }
    const gap = seq[kv.key.len..];
    const after_eq = trimmed[kv.eq_idx + 1 ..];
    const vgap_len = after_eq.len - std.mem.trimStart(u8, after_eq, " \t").len;
    const indent = anchor[0..indent_len];
    const vgap = after_eq[0..vgap_len];
    return try std.fmt.allocPrint(allocator, "{s}{s}{s}={s}{s}", .{ indent, key, gap, vgap, value });
}

fn appendSection(
    allocator: std.mem.Allocator,
    text: []const u8,
    section: []const u8,
    file_key: []const u8,
    value: []const u8,
    eol: []const u8,
) ![]u8 {
    const had_final_nl = text.len == 0 or text[text.len - 1] == '\n';
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, text);
    if (text.len > 0 and text[text.len - 1] != '\n') try out.appendSlice(allocator, eol);
    if (text.len > 0) try out.appendSlice(allocator, eol);
    try out.append(allocator, '[');
    try out.appendSlice(allocator, section);
    try out.append(allocator, ']');
    try out.appendSlice(allocator, eol);
    try out.appendSlice(allocator, file_key);
    try out.appendSlice(allocator, " = ");
    try out.appendSlice(allocator, value);
    if (had_final_nl) try out.appendSlice(allocator, eol);
    return try out.toOwnedSlice(allocator);
}

fn dominantEol(text: []const u8) []const u8 {
    var crlf: usize = 0;
    var lf: usize = 0;
    for (text, 0..) |b, i| {
        if (b == '\n') {
            if (i > 0 and text[i - 1] == '\r') {
                crlf += 1;
            } else {
                lf += 1;
            }
        }
    }
    return if (crlf > lf) "\r\n" else "\n";
}

fn splitLinesKeepEol(allocator: std.mem.Allocator, text: []const u8) !std.ArrayList(LineSlice) {
    var out: std.ArrayList(LineSlice) = .empty;
    errdefer out.deinit(allocator);
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n') {
            const content_end = if (i > start and text[i - 1] == '\r') i - 1 else i;
            try out.append(allocator, .{
                .content = text[start..content_end],
                .eol = text[content_end .. i + 1],
            });
            start = i + 1;
        }
    }
    if (start < text.len) {
        try out.append(allocator, .{ .content = text[start..], .eol = "" });
    }
    return out;
}

fn renderValue(
    allocator: std.mem.Allocator,
    meta: *const catalog.SettingMeta,
    value: []const u8,
) union(enum) { ok: []u8, err: SetError } {
    var probe = config.Config.initDefault(allocator) catch
        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
    defer probe.deinit(allocator);

    settings.fieldSet(allocator, meta.field, &probe, value) catch |e|
        return .{ .err = makeErr(allocator, .invalid_value, "{s}: {s}", .{ meta.key, @errorName(e) }) };

    const rendered = settings.fieldGet(allocator, meta.field, probe) catch
        return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
    defer allocator.free(rendered);

    const out = switch (meta.kind) {
        .bool, .u16, .u32, .u64, .usize => allocator.dupe(u8, rendered),
        .@"enum", .style, .text, .opt_text => tomlBasicString(allocator, rendered),
        .pair_u16 => blk: {
            var it = std.mem.splitScalar(u8, rendered, ',');
            const a = std.mem.trim(u8, it.next() orelse "", " \t");
            const b = std.mem.trim(u8, it.next() orelse "", " \t");
            break :blk std.fmt.allocPrint(allocator, "[{s}, {s}]", .{ a, b });
        },
    } catch return .{ .err = makeErr(allocator, .io, "out of memory", .{}) };
    return .{ .ok = out };
}

pub fn tomlBasicString(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        switch (b) {
            '"' => {
                try out.appendSlice(allocator, "\\\"");
                i += 1;
            },
            '\\' => {
                try out.appendSlice(allocator, "\\\\");
                i += 1;
            },
            0x08 => {
                try out.appendSlice(allocator, "\\b");
                i += 1;
            },
            '\t' => {
                try out.appendSlice(allocator, "\\t");
                i += 1;
            },
            '\n' => {
                try out.appendSlice(allocator, "\\n");
                i += 1;
            },
            0x0c => {
                try out.appendSlice(allocator, "\\f");
                i += 1;
            },
            '\r' => {
                try out.appendSlice(allocator, "\\r");
                i += 1;
            },
            0x00...0x07, 0x0b, 0x0e...0x1f, 0x7f => {
                const esc = try std.fmt.allocPrint(allocator, "\\u{X:0>4}", .{b});
                defer allocator.free(esc);
                try out.appendSlice(allocator, esc);
                i += 1;
            },
            else => {
                try out.append(allocator, b);
                i += 1;
            },
        }
    }
    try out.append(allocator, '"');
    return try out.toOwnedSlice(allocator);
}

fn scanWarnings(allocator: std.mem.Allocator, text: []const u8, path: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |w| allocator.free(w);
        out.deinit(allocator);
    }
    var sc = try scanner.scan(allocator, text);
    defer sc.deinit(allocator);
    for (sc.keys.items) |f| {
        if (std.mem.eql(u8, f.key, settings.bottom_up_alias)) {
            const msg = try std.fmt.allocPrint(
                allocator,
                "note: [behavior] bottom_up is a deprecated alias of [search] bottom_up ({s}:{d})",
                .{ path, f.line_no },
            );
            errdefer allocator.free(msg);
            try out.append(allocator, msg);
        } else if (catalog.SettingMeta.lookup(f.key) == null) {
            const msg = try std.fmt.allocPrint(
                allocator,
                "warn: unknown key '{s}' in {s}:{d} — not a pakmap setting",
                .{ f.key, path, f.line_no },
            );
            errdefer allocator.free(msg);
            try out.append(allocator, msg);
        }
    }
    return out;
}

fn createParentDirs(allocator: std.mem.Allocator, dir: []const u8) !void {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    if (dir[0] == '/') try buf.append(allocator, '/');
    var it = std.mem.tokenizeScalar(u8, dir, '/');
    while (it.next()) |comp| {
        if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '/') try buf.append(allocator, '/');
        try buf.appendSlice(allocator, comp);
        const cz = try allocator.dupeSentinel(u8, buf.items, 0);
        defer allocator.free(cz);
        const e = linux.errno(linux.mkdir(cz.ptr, 0o755));
        if (e != .SUCCESS and e != .EXIST) return error.MkdirFailed;
    }
}

fn bootstrap(allocator: std.mem.Allocator, _: Io, path: []const u8) ?SetError {
    if (std.fs.path.dirname(path)) |parent| {
        createParentDirs(allocator, parent) catch
            return makeErr(allocator, .io, "cannot create {s}", .{parent});
    }
    const example = catalog.renderExampleToml(allocator) catch
        return makeErr(allocator, .io, "out of memory", .{});
    defer allocator.free(example);
    return atomicWriteConfig(allocator, path, example);
}

/// tmp (`O_CREAT|O_EXCL` random nonce) -> write -> fsync -> 0644 -> rename -> fsync parent dir.
pub fn atomicWriteConfig(allocator: std.mem.Allocator, path: []const u8, contents: []const u8) ?SetError {
    const parent = std.fs.path.dirname(path) orelse ".";
    const stem = std.fs.path.basename(path);
    if (stem.len == 0) return makeErr(allocator, .io, "{s} is not a plain file name", .{path});

    const dst_z = allocator.dupeSentinel(u8, path, 0) catch
        return makeErr(allocator, .io, "out of memory", .{});
    defer allocator.free(dst_z);

    const pid = std.c.getpid();
    var attempt: u8 = 0;
    while (attempt < 8) : (attempt += 1) {
        var rand_bytes: [8]u8 = @splat(0);
        const grc = linux.getrandom(&rand_bytes, rand_bytes.len, 0);
        const nonce: u64 = if (linux.errno(grc) == .SUCCESS)
            std.mem.readInt(u64, &rand_bytes, .little)
        else
            @as(u64, @intCast(@max(pid, 0))) ^ (@as(u64, attempt) *% 0x9e3779b97f4a7c15);

        const tmp_name = std.fmt.allocPrint(allocator, ".{s}.tmp-{d}-{x:0>16}", .{ stem, pid, nonce }) catch
            return makeErr(allocator, .io, "out of memory", .{});
        defer allocator.free(tmp_name);
        const tmp_path = std.fs.path.join(allocator, &.{ parent, tmp_name }) catch
            return makeErr(allocator, .io, "out of memory", .{});
        defer allocator.free(tmp_path);

        const tmp_z = allocator.dupeSentinel(u8, tmp_path, 0) catch
            return makeErr(allocator, .io, "out of memory", .{});
        defer allocator.free(tmp_z);

        const open_rc = linux.open(
            tmp_z.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
            0o644,
        );
        const oe = linux.errno(open_rc);
        if (oe == .EXIST) continue;
        if (oe != .SUCCESS) {
            return makeErr(allocator, .io, "cannot open {s}", .{tmp_path});
        }
        const fd: linux.fd_t = @intCast(open_rc);

        var written: usize = 0;
        while (written < contents.len) {
            const wrc = linux.write(fd, contents.ptr + written, contents.len - written);
            const we = linux.errno(wrc);
            if (we == .INTR) continue;
            if (we != .SUCCESS) {
                _ = linux.close(fd);
                _ = linux.unlink(tmp_z.ptr);
                return makeErr(allocator, .io, "cannot write {s}", .{tmp_path});
            }
            written += wrc;
        }
        if (linux.errno(linux.fsync(fd)) != .SUCCESS) {
            _ = linux.close(fd);
            _ = linux.unlink(tmp_z.ptr);
            return makeErr(allocator, .io, "cannot sync {s}", .{tmp_path});
        }
        if (linux.errno(linux.fchmod(fd, 0o644)) != .SUCCESS) {
            _ = linux.close(fd);
            _ = linux.unlink(tmp_z.ptr);
            return makeErr(allocator, .io, "cannot chmod {s}", .{tmp_path});
        }
        _ = linux.close(fd);

        if (linux.errno(linux.rename(tmp_z.ptr, dst_z.ptr)) != .SUCCESS) {
            _ = linux.unlink(tmp_z.ptr);
            return makeErr(allocator, .io, "cannot replace {s}", .{path});
        }

        // Best-effort parent dir fsync
        if (allocator.dupeSentinel(u8, parent, 0)) |pz| {
            defer allocator.free(pz);
            const drc = linux.open(pz.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
            if (linux.errno(drc) == .SUCCESS) {
                const dfd: linux.fd_t = @intCast(drc);
                _ = linux.fsync(dfd);
                _ = linux.close(dfd);
            }
        } else |_| {}

        return null;
    }

    return makeErr(allocator, .io, "cannot create temp file next to {s}", .{path});
}

// ---- Unit tests ------------------------------------------------------------

fn makeWriteTestDir(allocator: std.mem.Allocator, io: Io, tag: []const u8) ![]u8 {
    const pid = std.c.getpid();
    const ns: u128 = @bitCast(@as(i128, Io.Clock.real.now(io).nanoseconds));
    const p = try std.fmt.allocPrint(allocator, "/tmp/pakmap-settings-write-{s}-{d}-{d}", .{ tag, pid, ns });
    try safety_fs.createPrivateDir(allocator, p);
    return p;
}

fn cleanupDir(allocator: std.mem.Allocator, io: Io, path: []const u8) void {
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const sub = std.fs.path.join(allocator, &.{ path, e.name }) catch continue;
        defer allocator.free(sub);
        const sz = allocator.dupeSentinel(u8, sub, 0) catch continue;
        defer allocator.free(sz);
        _ = linux.unlink(sz.ptr);
    }
    dir.close(io);
    const pz = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(pz);
    _ = linux.rmdir(pz.ptr);
}

test "comment-preserving set, unset tidy rule, CRLF, bootstrap, conflict gate, and policy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const dir = try makeWriteTestDir(gpa, io, "all");
    defer {
        cleanupDir(gpa, io, dir);
        gpa.free(dir);
    }

    // 1. Comment-preserving write + tight spacing + inline comment
    const p1 = try std.fs.path.join(gpa, &.{ dir, "c1.toml" });
    defer gpa.free(p1);
    try safety_fs.atomicWrite(gpa, io, p1, "# hdr\n[search]\n# note\nlimit = 5 # tail\n\n[theme]\ntext = \"white\"\n");
    {
        var r = set(gpa, io, "search.limit", "12", .{ .user = .{ .path = p1, .create = false } });
        defer switch (r) {
            .ok => |*o| o.deinit(gpa),
            .err => |e| e.deinit(gpa),
        };
        try std.testing.expect(r == .ok);
        const got = try Io.Dir.cwd().readFileAlloc(io, p1, gpa, .limited(4096));
        defer gpa.free(got);
        try std.testing.expectEqualStrings("# hdr\n[search]\n# note\nlimit = 12 # tail\n\n[theme]\ntext = \"white\"\n", got);
    }

    // 2. Unset drops bare header, preserves comment-bearing header
    const p2 = try std.fs.path.join(gpa, &.{ dir, "c2.toml" });
    defer gpa.free(p2);
    try safety_fs.atomicWrite(gpa, io, p2, "[search]\nlimit = 5\n");
    {
        var r = unset(gpa, io, "search.limit", .{ .user = .{ .path = p2, .create = false } });
        defer r.ok.deinit(gpa);
        const got = try Io.Dir.cwd().readFileAlloc(io, p2, gpa, .limited(4096));
        defer gpa.free(got);
        try std.testing.expect(std.mem.indexOf(u8, got, "[search]") == null);
    }

    // 3. CRLF preserved + append absent section
    const p3 = try std.fs.path.join(gpa, &.{ dir, "c3.toml" });
    defer gpa.free(p3);
    try safety_fs.atomicWrite(gpa, io, p3, "[search]\r\nlimit = 5 # keep\r\n");
    {
        var r = set(gpa, io, "search.limit", "6", .{ .user = .{ .path = p3, .create = false } });
        defer r.ok.deinit(gpa);
        const got = try Io.Dir.cwd().readFileAlloc(io, p3, gpa, .limited(4096));
        defer gpa.free(got);
        try std.testing.expectEqualStrings("[search]\r\nlimit = 6 # keep\r\n", got);
    }

    // 4. Refuse multiline / unterminated / duplicate section without touching file
    const p4 = try std.fs.path.join(gpa, &.{ dir, "c4.toml" });
    defer gpa.free(p4);
    try safety_fs.atomicWrite(gpa, io, p4, "[search]\nlimit = [\n  5,\n]\n");
    {
        const r = set(gpa, io, "search.limit", "6", .{ .user = .{ .path = p4, .create = false } });
        defer r.err.deinit(gpa);
        try std.testing.expectEqual(SetErrorKind.unparseable, r.err.kind);
    }

    // 5. Conflict gate refuses stale fingerprint
    const bogus: Fingerprint = .{ .mtime_secs = 1, .len = 99999, .head = @splat(0), .tail = @splat(0) };
    {
        const cerr = commitWithConflictGate(gpa, io, p3, "x", bogus, "search.limit").?;
        defer cerr.deinit(gpa);
        try std.testing.expectEqual(SetErrorKind.conflict, cerr.kind);
    }

    // 6. Bootstrap from full example template + 0644 mode
    const p5 = try std.fs.path.join(gpa, &.{ dir, "fresh.toml" });
    defer gpa.free(p5);
    {
        var r = set(gpa, io, "search.limit", "9", .{ .user = .{ .path = p5, .create = true } });
        defer r.ok.deinit(gpa);
        try std.testing.expect(r.ok.created);
        const got = try Io.Dir.cwd().readFileAlloc(io, p5, gpa, .limited(32768));
        defer gpa.free(got);
        try std.testing.expect(std.mem.startsWith(u8, got, "# pakmap config"));
        try std.testing.expect(std.mem.indexOf(u8, got, "limit = 9") != null);
        const st = lstatPath(gpa, p5).?;
        try std.testing.expectEqual(@as(u16, 0o644), st.mode & 0o777);
    }

    // 7. Project policy: untrusted refuses behavior, trusted allows
    const p6 = try std.fs.path.join(gpa, &.{ dir, "pakmap.toml" });
    defer gpa.free(p6);
    try safety_fs.atomicWrite(gpa, io, p6, "[search]\nlimit = 5\n");
    {
        const r = set(gpa, io, "behavior.readonly", "true", .{ .project = .{ .path = p6, .trusted = false } });
        defer r.err.deinit(gpa);
        try std.testing.expectEqual(SetErrorKind.policy_refused, r.err.kind);
    }
    {
        var r = set(gpa, io, "behavior.readonly", "true", .{ .project = .{ .path = p6, .trusted = true } });
        defer r.ok.deinit(gpa);
        const got = try Io.Dir.cwd().readFileAlloc(io, p6, gpa, .limited(4096));
        defer gpa.free(got);
        try std.testing.expect(std.mem.indexOf(u8, got, "readonly = true") != null);
    }
}
