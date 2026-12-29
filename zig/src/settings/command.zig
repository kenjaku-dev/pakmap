//! `pakmap config ...` CLI subcommand execution + generated `docs/settings.md` reference
//! with byte-for-byte drift-gate unit test. Mirrors `src/settings/command.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const cli_spec = @import("../cli/spec.zig");
const config = @import("../config.zig");
const output = @import("../output.zig");
const safety_fs = @import("../safety/fs.zig");
const settings = @import("mod.zig");
const catalog = @import("catalog.zig");
const origin_mod = @import("origin.zig");
const scanner = @import("scanner.zig");
const validate_mod = @import("validate.zig");
const write_mod = @import("write.zig");

fn eprint(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

fn getEnvVal(environ_map: ?*const std.process.Environ.Map, key: [:0]const u8) ?[]const u8 {
    if (environ_map) |env| return env.get(key);
    const raw = std.c.getenv(key.ptr) orelse return null;
    return std.mem.span(raw);
}

fn projectTrusted(environ_map: ?*const std.process.Environ.Map) bool {
    const v = getEnvVal(environ_map, "PAKMAP_TRUST_PROJECT") orelse return false;
    return std.mem.eql(u8, v, "1");
}

fn resolveUserPath(
    allocator: std.mem.Allocator,
    cli_cfg: ?[]const u8,
    environ_map: ?*const std.process.Environ.Map,
) !?[]u8 {
    if (cli_cfg) |cp| return try allocator.dupe(u8, cp);
    return try config.Config.defaultPath(allocator, environ_map);
}

fn resolveProjectPath(allocator: std.mem.Allocator, io: Io) ![]u8 {
    if (try config.Config.projectPath(allocator, io)) |pp| return pp;
    return try allocator.dupe(u8, "pakmap.toml");
}

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    cmd: cli_spec.ConfigCmd,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    return switch (cmd) {
        .list => |l| runList(allocator, io, l.json, l.origin, l.section, cli_cfg, environ_map),
        .get => |g| runGet(allocator, io, g.key, cli_cfg, environ_map),
        .set => |s| runSet(allocator, io, s.key, s.value, s.target, s.yes, cli_cfg, environ_map),
        .unset => |u| runUnset(allocator, io, u.key, u.target, cli_cfg, environ_map),
        .validate => |v| runValidate(allocator, io, v.json, v.strict, cli_cfg, environ_map),
        .path => runPath(allocator, io, cli_cfg, environ_map),
        .docs => runDocs(allocator),
    };
}

fn runDocs(allocator: std.mem.Allocator) u8 {
    const text = catalog.renderExampleToml(allocator) catch return 1;
    defer allocator.free(text);
    output.writeStdoutOrBrokenPipe(text) catch return 1;
    return 0;
}

fn runPath(
    allocator: std.mem.Allocator,
    io: Io,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    const up = resolveUserPath(allocator, cli_cfg, environ_map) catch return 1;
    defer if (up) |p| allocator.free(p);
    if (up) |p| {
        out.writer.print("{s}\n", .{p}) catch return 1;
    } else {
        out.writer.writeAll("(no config dir)\n") catch return 1;
    }
    if (config.Config.projectPath(allocator, io) catch null) |pp| {
        defer allocator.free(pp);
        out.writer.print("project: {s}\n", .{pp}) catch return 1;
    }
    output.writeStdoutOrBrokenPipe(out.written()) catch {};
    return 0;
}

fn resolveAndWarn(
    allocator: std.mem.Allocator,
    io: Io,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) !settings.Resolved {
    const r = try settings.resolve(allocator, io, cli_cfg, environ_map);
    for (r.warnings.items) |w| eprint(io, "{s}\n", .{w});
    return r;
}

fn truncateCols(allocator: std.mem.Allocator, s: []const u8, max_chars: usize) ![]u8 {
    if (max_chars == 0) return try allocator.dupe(u8, "");
    var view = std.unicode.Utf8View.init(s) catch {
        if (s.len <= max_chars) return try allocator.dupe(u8, s);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, s[0 .. max_chars - 1]);
        try out.appendSlice(allocator, "…");
        return try out.toOwnedSlice(allocator);
    };
    var it = view.iterator();
    var count: usize = 0;
    while (it.nextCodepointSlice() != null) count += 1;
    if (count <= max_chars) return try allocator.dupe(u8, s);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const keep = max_chars - 1;
    var it2 = view.iterator();
    var taken: usize = 0;
    while (it2.nextCodepointSlice()) |slice| {
        if (taken >= keep) break;
        try out.appendSlice(allocator, slice);
        taken += 1;
    }
    try out.appendSlice(allocator, "…");
    return try out.toOwnedSlice(allocator);
}

fn writePadded(w: *Io.Writer, s: []const u8, width: usize) !void {
    try w.writeAll(s);
    var chars: usize = 0;
    if (std.unicode.Utf8View.init(s)) |v| {
        var it = v.iterator();
        while (it.nextCodepointSlice() != null) chars += 1;
    } else |_| {
        chars = s.len;
    }
    if (chars < width) {
        for (0..width - chars) |_| try w.writeByte(' ');
    }
}

const ListJsonRow = struct {
    key: []const u8,
    value: []const u8,
    group: []const u8,
    origin: []const u8,
    origin_path: ?[]const u8,
    apply: []const u8,
    danger: []const u8,
    desc: []const u8,
};

fn runList(
    allocator: std.mem.Allocator,
    io: Io,
    json: bool,
    expand_origin: bool,
    section: ?[]const u8,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    var r = resolveAndWarn(allocator, io, cli_cfg, environ_map) catch return 1;
    defer r.deinit(allocator);

    var filter_buf: [64]u8 = undefined;
    var filter_impossible = false;
    const filter: ?[]const u8 = if (section) |s| blk: {
        const t = std.mem.trim(u8, s, " \t\r\n");
        if (t.len == 0) break :blk null;
        if (t.len > filter_buf.len) {
            filter_impossible = true;
            break :blk null;
        }
        for (t, 0..) |c, i| filter_buf[i] = std.ascii.toLower(c);
        break :blk filter_buf[0..t.len];
    } else null;

    var owned_vals: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_vals.items) |v| allocator.free(v);
        owned_vals.deinit(allocator);
    }

    var rows: std.ArrayList(ListJsonRow) = .empty;
    defer rows.deinit(allocator);

    if (!filter_impossible) {
        for (catalog.catalog) |meta| {
            if (filter) |f| {
                if (!std.mem.eql(u8, catalog.sectionOf(meta.key), f)) continue;
            }
            const val = settings.fieldGet(allocator, meta.field, r.config) catch return 1;
            owned_vals.append(allocator, val) catch {
                allocator.free(val);
                return 1;
            };
            const orig: origin_mod.Origin = r.originOf(meta.key) orelse
                (if (std.mem.eql(u8, meta.key, "gui.theme")) origin_mod.Origin.device else origin_mod.Origin.default);
            rows.append(allocator, .{
                .key = meta.key,
                .value = val,
                .group = meta.group.asLabel(),
                .origin = orig.asLabel(),
                .origin_path = orig.pathSlice(),
                .apply = meta.apply.asStr(),
                .danger = meta.danger.asStr(),
                .desc = meta.desc,
            }) catch return 1;
        }

        if (filter == null or std.mem.eql(u8, filter.?, "env")) {
            for (catalog.env_rows) |er| {
                const val_slice = if (environ_map.get(er.name)) |v| v else "(unset)";
                rows.append(allocator, .{
                    .key = er.name,
                    .value = val_slice,
                    .group = "Environment",
                    .origin = "env",
                    .origin_path = null,
                    .apply = "immediate",
                    .danger = "-",
                    .desc = er.desc,
                }) catch return 1;
            }
        }
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    if (json) {
        std.json.Stringify.value(rows.items, .{ .whitespace = .indent_2 }, &out.writer) catch return 1;
        out.writer.writeByte('\n') catch return 1;
        output.writeStdoutOrBrokenPipe(out.written()) catch {};
        return 0;
    }

    out.writer.print("{s:<24} {s:<20} {s:<16} {s:<13} {s}\n", .{ "KEY", "VALUE", "ORIGIN", "APPLY", "DANGER" }) catch return 1;
    for (rows.items) |row| {
        const k_trunc = truncateCols(allocator, row.key, 24) catch return 1;
        defer allocator.free(k_trunc);
        const v_trunc = truncateCols(allocator, row.value, 20) catch return 1;
        defer allocator.free(v_trunc);

        const origin_str = if (!expand_origin)
            allocator.dupe(u8, row.origin) catch return 1
        else if (row.origin_path) |op|
            std.fmt.allocPrint(allocator, "{s} ({s})", .{ row.origin, op }) catch return 1
        else
            allocator.dupe(u8, row.origin) catch return 1;
        defer allocator.free(origin_str);

        const o_col = if (expand_origin)
            allocator.dupe(u8, origin_str) catch return 1
        else
            truncateCols(allocator, origin_str, 16) catch return 1;
        defer allocator.free(o_col);

        const danger_col = if (row.danger.len == 0) "-" else row.danger;

        writePadded(&out.writer, k_trunc, 24) catch return 1;
        out.writer.writeByte(' ') catch return 1;
        writePadded(&out.writer, v_trunc, 20) catch return 1;
        out.writer.writeByte(' ') catch return 1;
        writePadded(&out.writer, o_col, 16) catch return 1;
        out.writer.writeByte(' ') catch return 1;
        writePadded(&out.writer, row.apply, 13) catch return 1;
        out.writer.print(" {s}\n", .{danger_col}) catch return 1;
    }
    output.writeStdoutOrBrokenPipe(out.written()) catch {};
    return 0;
}

fn runGet(
    allocator: std.mem.Allocator,
    io: Io,
    key: []const u8,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    if (std.mem.eql(u8, key, settings.bottom_up_alias)) {
        var r = resolveAndWarn(allocator, io, cli_cfg, environ_map) catch return 1;
        defer r.deinit(allocator);
        eprint(io, "note: [behavior] bottom_up is a deprecated alias of [search] bottom_up\n", .{});
        output.writeStdoutOrBrokenPipe(if (r.config.search.bottom_up) "true\n" else "false\n") catch {};
        return 0;
    }
    const meta = catalog.SettingMeta.lookup(key) orelse {
        if (validate_mod.nearestKey(key)) |near| {
            eprint(io, "unknown setting key '{s}' — did you mean '{s}'?; run `pakmap config docs` for all keys\n", .{ key, near });
        } else {
            eprint(io, "unknown setting key '{s}'; run `pakmap config docs` for all keys\n", .{key});
        }
        return 2;
    };
    var r = resolveAndWarn(allocator, io, cli_cfg, environ_map) catch return 1;
    defer r.deinit(allocator);
    const val = settings.fieldGet(allocator, meta.field, r.config) catch return 1;
    defer allocator.free(val);
    const line = std.fmt.allocPrint(allocator, "{s}\n", .{val}) catch return 1;
    defer allocator.free(line);
    output.writeStdoutOrBrokenPipe(line) catch {};
    return 0;
}

fn confirmCreateUser(io: Io, path: []const u8) bool {
    var out_buf: [512]u8 = undefined;
    var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
    out_w.interface.print("Create {s} from the documented example template? [y/N] ", .{path}) catch {};
    out_w.interface.flush() catch {};

    var in_buf: [256]u8 = undefined;
    var in_r: Io.File.Reader = .init(.stdin(), io, &in_buf);
    var line: [64]u8 = undefined;
    var len: usize = 0;
    while (true) {
        var b: [1]u8 = undefined;
        const n = in_r.interface.readSliceShort(&b) catch return false;
        if (n == 0 or b[0] == '\n') break;
        if (len < line.len) {
            line[len] = b[0];
            len += 1;
        }
    }
    const ans = std.mem.trim(u8, line[0..len], " \t\r\n");
    return std.ascii.eqlIgnoreCase(ans, "y") or std.ascii.eqlIgnoreCase(ans, "yes");
}

fn runSet(
    allocator: std.mem.Allocator,
    io: Io,
    key: []const u8,
    value: []const u8,
    which: cli_spec.ConfigTarget,
    yes: bool,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    var target_path: []u8 = undefined;
    var target: write_mod.Target = undefined;

    switch (which) {
        .user => {
            const up = (resolveUserPath(allocator, cli_cfg, environ_map) catch return 1) orelse {
                eprint(io, "settings set: no config directory\n", .{});
                return 1;
            };
            target_path = up;
            const exists = if (Io.Dir.cwd().statFile(io, up, .{})) |_| true else |_| false;
            var create = yes or exists;
            if (!create and (Io.File.stdin().isTty(io) catch false)) {
                if (confirmCreateUser(io, up)) {
                    create = true;
                } else {
                    allocator.free(target_path);
                    eprint(io, "cancelled\n", .{});
                    return 1;
                }
            }
            target = .{ .user = .{ .path = target_path, .create = create } };
        },
        .project => {
            target_path = resolveProjectPath(allocator, io) catch return 1;
            target = .{ .project = .{ .path = target_path, .trusted = projectTrusted(environ_map) } };
        },
    }
    defer allocator.free(target_path);

    var res = write_mod.set(allocator, io, key, value, target);
    switch (res) {
        .ok => |*o| {
            defer o.deinit(allocator);
            if (o.created) {
                eprint(io, "Created {s} from the documented example template\n", .{o.path});
            }
            const line = std.fmt.allocPrint(allocator, "Set {s} = {s} in {s}\n", .{ key, value, o.path }) catch return 0;
            defer allocator.free(line);
            output.writeStdoutOrBrokenPipe(line) catch {};
            for (o.warnings.items) |w| eprint(io, "{s}\n", .{w});
            return 0;
        },
        .err => |e| {
            defer e.deinit(allocator);
            eprint(io, "settings set: {s}\n", .{e.msg});
            return e.kind.exitCode();
        },
    }
}

fn runUnset(
    allocator: std.mem.Allocator,
    io: Io,
    key: []const u8,
    which: cli_spec.ConfigTarget,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    var target_path: []u8 = undefined;
    var target: write_mod.Target = undefined;

    switch (which) {
        .user => {
            const up = (resolveUserPath(allocator, cli_cfg, environ_map) catch return 1) orelse {
                eprint(io, "settings unset: no config directory\n", .{});
                return 1;
            };
            target_path = up;
            target = .{ .user = .{ .path = target_path, .create = false } };
        },
        .project => {
            target_path = resolveProjectPath(allocator, io) catch return 1;
            target = .{ .project = .{ .path = target_path, .trusted = projectTrusted(environ_map) } };
        },
    }
    defer allocator.free(target_path);

    var res = write_mod.unset(allocator, io, key, target);
    switch (res) {
        .ok => |*o| {
            defer o.deinit(allocator);
            for (o.warnings.items) |w| eprint(io, "{s}\n", .{w});
            const line = std.fmt.allocPrint(allocator, "Unset {s} in {s} (back to default)\n", .{ key, o.path }) catch return 0;
            defer allocator.free(line);
            output.writeStdoutOrBrokenPipe(line) catch {};
            return 0;
        },
        .err => |e| {
            defer e.deinit(allocator);
            eprint(io, "settings unset: {s}\n", .{e.msg});
            return e.kind.exitCode();
        },
    }
}

const FindingJson = struct {
    kind: []const u8,
    key: ?[]const u8,
    path: []const u8,
    line: ?usize,
    message: []const u8,
    suggestion: ?[]const u8,
};

fn runValidate(
    allocator: std.mem.Allocator,
    io: Io,
    json: bool,
    strict: bool,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) u8 {
    var owned_strings: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_strings.items) |s| allocator.free(s);
        owned_strings.deinit(allocator);
    }
    var findings: std.ArrayList(FindingJson) = .empty;
    defer findings.deinit(allocator);
    var human: std.ArrayList([]const u8) = .empty;
    defer human.deinit(allocator);

    const up = resolveUserPath(allocator, cli_cfg, environ_map) catch return 1;
    defer if (up) |p| allocator.free(p);
    if (up) |p| {
        if (Io.Dir.cwd().statFile(io, p, .{})) |_| {
            findingsForFile(allocator, io, p, false, &owned_strings, &human, &findings) catch return 1;
        } else |_| {}
    }

    if (config.Config.projectPath(allocator, io) catch null) |pp| {
        defer allocator.free(pp);
        findingsForFile(allocator, io, pp, true, &owned_strings, &human, &findings) catch return 1;
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    if (json) {
        const doc = .{ .findings = findings.items, .count = findings.items.len };
        std.json.Stringify.value(doc, .{ .whitespace = .indent_2 }, &out.writer) catch return 1;
        out.writer.writeByte('\n') catch return 1;
    } else if (findings.items.len == 0) {
        out.writer.writeAll("OK: no findings\n") catch return 1;
    } else {
        for (human.items) |line| {
            out.writer.print("{s}\n", .{line}) catch return 1;
        }
        out.writer.print("{d} findings\n", .{findings.items.len}) catch return 1;
    }
    output.writeStdoutOrBrokenPipe(out.written()) catch {};

    return if (strict and findings.items.len > 0) 1 else 0;
}

fn keepStr(allocator: std.mem.Allocator, pool: *std.ArrayList([]u8), s: []u8) ![]const u8 {
    errdefer allocator.free(s);
    try pool.append(allocator, s);
    return s;
}

fn rawValueAt(allocator: std.mem.Allocator, text: []const u8, line_no: usize) !?[]u8 {
    if (line_no == 0) return null;
    var idx: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        idx += 1;
        if (idx != line_no) continue;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return null;
        const t = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (t.len >= 2 and (t[0] == '"' or t[0] == '\'')) {
            const q = t[0];
            if (std.mem.indexOfScalar(u8, t[1..], q)) |end| {
                return try allocator.dupe(u8, t[1 .. 1 + end]);
            }
        }
        const cut = std.mem.indexOfScalar(u8, t, '#') orelse t.len;
        const trimmed = std.mem.trim(u8, t[0..cut], " \t");
        if (trimmed.len == 0) return null;
        const val = std.mem.trim(u8, trimmed, "[]");
        return try allocator.dupe(u8, val);
    }
    return null;
}

fn findingsForFile(
    allocator: std.mem.Allocator,
    io: Io,
    path: []const u8,
    is_project: bool,
    pool: *std.ArrayList([]u8),
    human: *std.ArrayList([]const u8),
    findings: *std.ArrayList(FindingJson),
) !void {
    const path_kept = try keepStr(allocator, pool, try allocator.dupe(u8, path));
    const text = blk: {
        if (is_project) {
            safety_fs.ensureOwnedFile(allocator, path) catch |e| {
                const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(allocator, "warn: cannot read {s}: {s}", .{ path, @errorName(e) }));
                try human.append(allocator, msg);
                try findings.append(allocator, .{ .kind = "io", .key = null, .path = path_kept, .line = null, .message = msg, .suggestion = null });
                return;
            };
            var bounded = safety_fs.readTextBounded(allocator, path, 4 * 1024 * 1024) catch |e| {
                const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(allocator, "warn: cannot read {s}: {s}", .{ path, @errorName(e) }));
                try human.append(allocator, msg);
                try findings.append(allocator, .{ .kind = "io", .key = null, .path = path_kept, .line = null, .message = msg, .suggestion = null });
                return;
            };
            if (bounded.truncated) {
                bounded.deinit(allocator);
                const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(allocator, "warn: cannot read {s}: file too large", .{path}));
                try human.append(allocator, msg);
                try findings.append(allocator, .{ .kind = "io", .key = null, .path = path_kept, .line = null, .message = msg, .suggestion = null });
                return;
            }
            break :blk bounded.text;
        }
        break :blk Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch {
            const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(allocator, "warn: cannot read {s}", .{path}));
            try human.append(allocator, msg);
            try findings.append(allocator, .{ .kind = "io", .key = null, .path = path_kept, .line = null, .message = msg, .suggestion = null });
            return;
        };
    };
    defer allocator.free(text);
    if (!std.unicode.utf8ValidateSlice(text)) {
        const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(allocator, "warn: cannot read {s}: invalid UTF-8", .{path}));
        try human.append(allocator, msg);
        try findings.append(allocator, .{ .kind = "io", .key = null, .path = path_kept, .line = null, .message = msg, .suggestion = null });
        return;
    }

    var probe = try config.Config.initDefault(allocator);
    defer probe.deinit(allocator);
    if (probe.applyToml(allocator, text)) |_| {} else |e| {
        const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(allocator, "invalid config {s}: {s}", .{ path, @errorName(e) }));
        try human.append(allocator, msg);
        try findings.append(allocator, .{ .kind = "unparseable", .key = null, .path = path_kept, .line = null, .message = msg, .suggestion = null });
        return;
    }

    var sc = try scanner.scan(allocator, text);
    defer sc.deinit(allocator);
    for (sc.keys.items) |found| {
        const key_kept = try keepStr(allocator, pool, try allocator.dupe(u8, found.key));
        if (std.mem.eql(u8, found.key, settings.bottom_up_alias)) {
            const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(
                allocator,
                "{s}:{d} [behavior] bottom_up is a deprecated alias of [search] bottom_up",
                .{ path, found.line_no },
            ));
            try human.append(allocator, msg);
            try findings.append(allocator, .{
                .kind = "alias",
                .key = key_kept,
                .path = path_kept,
                .line = found.line_no,
                .message = msg,
                .suggestion = "search.bottom_up",
            });
            continue;
        }
        if (catalog.SettingMeta.lookup(found.key)) |meta| {
            if (try rawValueAt(allocator, text, found.line_no)) |raw| {
                defer allocator.free(raw);
                if (try validate_mod.validate(allocator, meta, raw)) |reason| {
                    defer allocator.free(reason);
                    const quoted_raw = try write_mod.tomlBasicString(allocator, raw);
                    defer allocator.free(quoted_raw);
                    const msg = try keepStr(allocator, pool, try std.fmt.allocPrint(
                        allocator,
                        "{s}:{d} '{s}' = {s} — {s}",
                        .{ path, found.line_no, found.key, quoted_raw, reason },
                    ));
                    try human.append(allocator, msg);
                    try findings.append(allocator, .{
                        .kind = "invalid-value",
                        .key = key_kept,
                        .path = path_kept,
                        .line = found.line_no,
                        .message = msg,
                        .suggestion = null,
                    });
                }
            }
        } else {
            const sugg = validate_mod.nearestKey(found.key);
            const msg = if (sugg) |s|
                try keepStr(allocator, pool, try std.fmt.allocPrint(
                    allocator,
                    "{s}:{d} '{s}' is not a pakmap setting; did you mean '{s}'?",
                    .{ path, found.line_no, found.key, s },
                ))
            else
                try keepStr(allocator, pool, try std.fmt.allocPrint(
                    allocator,
                    "{s}:{d} '{s}' is not a pakmap setting",
                    .{ path, found.line_no, found.key },
                ));
            try human.append(allocator, msg);
            try findings.append(allocator, .{
                .kind = "unknown-key",
                .key = key_kept,
                .path = path_kept,
                .line = found.line_no,
                .message = msg,
                .suggestion = sugg,
            });
        }
    }
}

// ---- Generated reference docs (`docs/settings.md` byte-for-byte parity) ----

fn appendMdCell(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '|' => try out.appendSlice(allocator, "\\|"),
            '\n' => try out.append(allocator, ' '),
            else => try out.append(allocator, ch),
        }
    }
}

fn kindLabel(allocator: std.mem.Allocator, kind: catalog.Kind, key: []const u8) ![]u8 {
    return switch (kind) {
        .bool => try allocator.dupe(u8, "bool"),
        .u16, .u32, .u64, .usize => if (validate_mod.numericClamp(key)) |c|
            try std.fmt.allocPrint(allocator, "number {d}..={d}", .{ c.min, c.max })
        else
            try allocator.dupe(u8, "number"),
        .@"enum" => |vals| blk: {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            try buf.appendSlice(allocator, "enum(");
            for (vals, 0..) |v, i| {
                if (i > 0) try buf.append(allocator, '/');
                try buf.appendSlice(allocator, v.name);
            }
            try buf.append(allocator, ')');
            break :blk try buf.toOwnedSlice(allocator);
        },
        .style => try allocator.dupe(u8, "style string"),
        .text => try allocator.dupe(u8, "text"),
        .opt_text => try allocator.dupe(u8, "text, blank = unset"),
        .pair_u16 => try allocator.dupe(u8, "pair of two numbers (cols,rows), e.g. 70,24"),
    };
}

/// Generate the full `docs/settings.md` reference byte-for-byte identical to Rust.
pub fn settingsDoc(allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator,
        \\<!-- generated by src/settings/command.rs::settings_doc — edit the
        \\settings catalog (src/settings/catalog.rs), never this file; a
        \\drift-gate unit test pins the checked-in copy byte-for-byte.
        \\Regenerate: PAKMAP_REGEN_DOCS=1 cargo test --lib settings::command -->
        \\
        \\# pakmap settings reference
        \\
        \\Every reader of pakmap meets the same configuration and the same write rules. One engine (`src/settings/`) resolves defaults < user file < project file, then serves three doors over one catalog:
        \\
        \\- **CLI** — `pakmap config {list,get,set,unset,validate,path,docs}`
        \\- **TUI** — press `S` (settings modal): filter, Space toggles, Enter edits, `r` resets a row, `s` saves, `e` opens `$EDITOR`
        \\- **GUI** — the Settings screen (gear button or `s`)
        \\
        \\All three render origins, apply tags, and danger rows from the tables below; the CLI and the GUI write through the same engine, the TUI writes the user file only.
        \\
        \\## Example config (generated)
        \\
        \\```toml
        \\
    );

    const example = try catalog.renderExampleToml(allocator);
    defer allocator.free(example);
    try out.appendSlice(allocator, example);

    const hdr = try std.fmt.allocPrint(
        allocator,
        "```\n\n## Keys ({d} settings + {d} env knobs)\n\n| Key | Group | Kind | Default | Apply | Danger | Description |\n|---|---|---|---|---|---|---|\n",
        .{ catalog.catalog.len, catalog.env_rows.len },
    );
    defer allocator.free(hdr);
    try out.appendSlice(allocator, hdr);

    for (catalog.catalog) |meta| {
        const kl = try kindLabel(allocator, meta.kind, meta.key);
        defer allocator.free(kl);
        const danger = if (meta.danger.asStr().len == 0) "-" else meta.danger.asStr();

        try out.appendSlice(allocator, "| `");
        try out.appendSlice(allocator, meta.key);
        try out.appendSlice(allocator, "` | ");
        try out.appendSlice(allocator, meta.group.asLabel());
        try out.appendSlice(allocator, " | ");
        try appendMdCell(allocator, &out, kl);
        try out.appendSlice(allocator, " | `");
        if (meta.default.len == 0) {
            try out.appendSlice(allocator, "(unset)");
        } else {
            try appendMdCell(allocator, &out, meta.default);
        }
        try out.appendSlice(allocator, "` | ");
        try out.appendSlice(allocator, meta.apply.asStr());
        try out.appendSlice(allocator, " | ");
        try out.appendSlice(allocator, danger);
        try out.appendSlice(allocator, " | ");
        try appendMdCell(allocator, &out, meta.desc);
        try out.appendSlice(allocator, " |\n");
    }

    try out.appendSlice(allocator,
        \\
        \\Apply: `immediate` takes effect live where the app supports it (the TUI/GUI live-apply `[theme]` keys; `no_color` is one-way — a file can never re-enable color after `--no-color` or `NO_COLOR`), `next-launch` keys apply on relaunch. Env knobs are read-only and apply at process spawn.
        \\
        \\## Environment variables
        \\
        \\| Variable | Description |
        \\|---|---|
        \\
    );

    for (catalog.env_rows) |env| {
        try out.appendSlice(allocator, "| `");
        try out.appendSlice(allocator, env.name);
        try out.appendSlice(allocator, "` | ");
        try appendMdCell(allocator, &out, env.desc);
        try out.appendSlice(allocator, " |\n");
    }

    try out.appendSlice(allocator,
        \\
        \\## Write policy
        \\
        \\- `set`/`unset` write the **user file** by default (`~/.config/pakmap/config.toml`, or `--config <path>` for this session); `--target project` writes `./pakmap.toml` — which is only honored at load for the `search`/`tui`/`theme` sections unless the project layer is trusted (`PAKMAP_TRUST_PROJECT=1`), and project files are never created (only edited in place).
        \\- Nothing is created silently: the user file is created only with `--yes` (or the GUI/TUI affordances that ask).
        \\- Writes are atomic (temp + rename), preserve comments, spacing, and inline `# notes` (lexical line surgery on the target line only), and are guarded by a fingerprint conflict gate that refuses when the file changed on disk meanwhile.
        \\- Value validation is the engine's: per-kind parsing, enum membership in the table order, and numeric clamps — refusals same as the table's constraints.
        \\- `[behavior] bottom_up` is a deprecated alias of `[search] bottom_up`: reads still resolve (the same-file canonical spelling wins), writes are refused with the migration hint.
        \\- Exit codes: `0` ok · `1` refused (policy/conflict/io/unparseable) · `2` usage (unknown key, invalid value).
        \\
    );

    return try out.toOwnedSlice(allocator);
}

test "docs/settings.md matches Zig settingsDoc() byte-for-byte" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const generated = try settingsDoc(gpa);
    defer gpa.free(generated);

    if (std.c.getenv("PAKMAP_REGEN_DOCS")) |v| {
        if (std.mem.eql(u8, std.mem.span(v), "1")) {
            if (write_mod.atomicWriteConfig(gpa, "../docs/settings.md", generated)) |err| {
                defer err.deinit(gpa);
                return error.RegenDocsFailed;
            }
        }
    }

    const on_disk = try Io.Dir.cwd().readFileAlloc(io, "../docs/settings.md", gpa, .limited(256 * 1024));
    defer gpa.free(on_disk);

    try std.testing.expectEqualStrings(on_disk, generated);
}
