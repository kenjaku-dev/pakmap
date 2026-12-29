//! Zero-dependency CLI parser matching `src/cli.rs` semantics:
//! - `subcommand_precedence_over_arg`: `pakmap config ...` / `pakmap appimage ...` win over query
//! - global `--config <PATH>` works anywhere (before or after subcommands)
//! - short flags (`-s`, `-l`, `-x`, `-v`/`-vv`, `-h`, `-V`), `--flag=value`, and `--` separator
//! - clear, actionable diagnostics matching `tests/generators.rs` and `tests/info.rs`
const std = @import("std");
const spec = @import("spec.zig");
const model = @import("../model.zig");

pub const ParseResult = union(enum) {
    ok: spec.Cli,
    err: []u8,

    pub fn deinit(self: *ParseResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => {},
            .err => |msg| allocator.free(msg),
        }
    }
};

fn fail(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ParseResult {
    const msg = std.fmt.allocPrint(allocator, fmt, args) catch
        return .{ .err = allocator.dupe(u8, "error: invalid CLI argument") catch unreachable };
    return .{ .err = msg };
}

fn splitLongArg(arg: []const u8) struct { name: []const u8, eq_val: ?[]const u8 } {
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        return .{ .name = arg[0..eq], .eq_val = arg[eq + 1 ..] };
    }
    return .{ .name = arg, .eq_val = null };
}

fn takeValue(
    args: []const []const u8,
    idx: *usize,
    eq_val: ?[]const u8,
) ?[]const u8 {
    if (eq_val) |v| return v;
    if (idx.* + 1 >= args.len) return null;
    idx.* += 1;
    return args[idx.*];
}

pub fn parse(allocator: std.mem.Allocator, args: []const []const u8) ParseResult {
    var cli: spec.Cli = .{};
    var i: usize = 1;
    var positional_only = false;

    while (i < args.len) : (i += 1) {
        const arg = args[i];

        if (positional_only) {
            if (cli.query == null) {
                cli.query = arg;
            } else {
                return fail(allocator, "error: unexpected argument '{s}'\n\nTry 'pakmap --help' for usage.", .{arg});
            }
            continue;
        }

        if (std.mem.eql(u8, arg, "--")) {
            positional_only = true;
            continue;
        }

        // Subcommand precedence over optional positional search query
        if (cli.query == null and arg.len > 0 and arg[0] != '-') {
            if (std.mem.eql(u8, arg, "config")) {
                return parseConfigSubcommand(allocator, args[i + 1 ..], cli);
            }
            if (std.mem.eql(u8, arg, "appimage")) {
                return parseAppImageSubcommand(allocator, args[i + 1 ..], cli);
            }
            cli.query = arg;
            continue;
        }

        if (std.mem.startsWith(u8, arg, "--")) {
            const parts = splitLongArg(arg);
            const name = parts.name;
            const eq_val = parts.eq_val;

            if (std.mem.eql(u8, name, "--help")) {
                cli.show_help = true;
            } else if (std.mem.eql(u8, name, "--version")) {
                cli.show_version = true;
            } else if (std.mem.eql(u8, name, "--tui")) {
                cli.tui = true;
            } else if (std.mem.eql(u8, name, "--no-tui")) {
                cli.no_tui = true;
            } else if (std.mem.eql(u8, name, "--json")) {
                cli.json = true;
            } else if (std.mem.eql(u8, name, "--regex")) {
                cli.regex = true;
            } else if (std.mem.eql(u8, name, "--installed-only")) {
                cli.installed_only = true;
            } else if (std.mem.eql(u8, name, "--bottom-up")) {
                cli.bottom_up = true;
            } else if (std.mem.eql(u8, name, "--verbose")) {
                cli.verbose +|= 1;
            } else if (std.mem.eql(u8, name, "--no-color")) {
                cli.no_color = true;
            } else if (std.mem.eql(u8, name, "--refresh")) {
                cli.refresh = true;
            } else if (std.mem.eql(u8, name, "--updates")) {
                cli.updates = true;
            } else if (std.mem.eql(u8, name, "--orphans")) {
                cli.orphans = true;
            } else if (std.mem.eql(u8, name, "--stats")) {
                cli.stats = true;
            } else if (std.mem.eql(u8, name, "--upgrade")) {
                cli.upgrade = true;
            } else if (std.mem.eql(u8, name, "--clean")) {
                cli.clean = true;
            } else if (std.mem.eql(u8, name, "--dry-run")) {
                cli.dry_run = true;
            } else if (std.mem.eql(u8, name, "--readonly")) {
                cli.readonly = true;
            } else if (std.mem.eql(u8, name, "--init-config")) {
                cli.init_config = true;
            } else if (std.mem.eql(u8, name, "--show-config")) {
                cli.show_config = true;
            } else if (std.mem.eql(u8, name, "--news")) {
                cli.news = true;
            } else if (std.mem.eql(u8, name, "--rpc")) {
                cli.rpc = true;
            } else if (std.mem.eql(u8, name, "--generate-man")) {
                cli.generate_man = true;
            } else if (std.mem.eql(u8, name, "--config")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
                cli.config_path = v;
            } else if (std.mem.eql(u8, name, "--remove")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--remove <PKG>' but none was supplied", .{});
                cli.remove = v;
            } else if (std.mem.eql(u8, name, "--info")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--info <PKG>' but none was supplied", .{});
                cli.info = v;
            } else if (std.mem.eql(u8, name, "--source")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--source <SOURCE>' but none was supplied", .{});
                cli.source = model.Source.parse(v) orelse
                    return fail(allocator, "error: invalid value '{s}' for '--source <SOURCE>'\n  [possible values: all, repo, aur, flatpak]", .{v});
                cli.source_set = true;
            } else if (std.mem.eql(u8, name, "--by")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--by <BY>' but none was supplied", .{});
                cli.by = model.AurBy.parse(v) orelse
                    return fail(allocator, "error: invalid value '{s}' for '--by <BY>'\n  [possible values: name, name-desc, maintainer, depends, makedepends, optdepends, checkdepends]", .{v});
                cli.by_set = true;
            } else if (std.mem.eql(u8, name, "--sort")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--sort <SORT>' but none was supplied", .{});
                cli.sort = model.SortOrder.parse(v) orelse
                    return fail(allocator, "error: invalid value '{s}' for '--sort <SORT>'\n  [possible values: relevance, name, votes, popularity, version]", .{v});
            } else if (std.mem.eql(u8, name, "--limit")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--limit <LIMIT>' but none was supplied", .{});
                cli.limit = std.fmt.parseInt(usize, v, 10) catch
                    return fail(allocator, "error: invalid value '{s}' for '--limit <LIMIT>': expected a non-negative integer", .{v});
                cli.limit_set = true;
            } else if (std.mem.eql(u8, name, "--keep")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--keep <N>' but none was supplied", .{});
                cli.keep = std.fmt.parseInt(u32, v, 10) catch
                    return fail(allocator, "error: invalid value '{s}' for '--keep <N>': expected a non-negative integer", .{v});
                cli.keep_set = true;
            } else if (std.mem.eql(u8, name, "--generate-completions")) {
                const v = takeValue(args, &i, eq_val) orelse
                    return fail(allocator, "error: a value is required for '--generate-completions <SHELL>' but none was supplied", .{});
                cli.generate_completions = spec.Shell.parse(v) orelse
                    return fail(allocator, "error: invalid value '{s}' for '--generate-completions <SHELL>'\n  [possible values: bash, zsh, fish, powershell, elvish]", .{v});
            } else {
                return fail(allocator, "error: unexpected argument '{s}' found\n\nTry 'pakmap --help' for more information.", .{arg});
            }
            continue;
        }

        if (arg.len >= 2 and arg[0] == '-') {
            // Short flag(s): support `-x`, `-v`, `-vv`, `-s repo`, `-srepo`, `-l 10`, `-l10`, `-h`, `-V`
            var j: usize = 1;
            while (j < arg.len) : (j += 1) {
                const ch = arg[j];
                switch (ch) {
                    'h' => cli.show_help = true,
                    'V' => cli.show_version = true,
                    'x' => cli.regex = true,
                    'v' => cli.verbose +|= 1,
                    's' => {
                        const rest = arg[j + 1 ..];
                        const v = if (rest.len > 0) rest else blk: {
                            if (i + 1 >= args.len) {
                                return fail(allocator, "error: a value is required for '-s <SOURCE>' but none was supplied", .{});
                            }
                            i += 1;
                            break :blk args[i];
                        };
                        cli.source = model.Source.parse(v) orelse
                            return fail(allocator, "error: invalid value '{s}' for '--source <SOURCE>'\n  [possible values: all, repo, aur, flatpak]", .{v});
                        cli.source_set = true;
                        break;
                    },
                    'l' => {
                        const rest = arg[j + 1 ..];
                        const v = if (rest.len > 0) rest else blk: {
                            if (i + 1 >= args.len) {
                                return fail(allocator, "error: a value is required for '-l <LIMIT>' but none was supplied", .{});
                            }
                            i += 1;
                            break :blk args[i];
                        };
                        cli.limit = std.fmt.parseInt(usize, v, 10) catch
                            return fail(allocator, "error: invalid value '{s}' for '--limit <LIMIT>': expected a non-negative integer", .{v});
                        cli.limit_set = true;
                        break;
                    },
                    else => return fail(allocator, "error: unexpected argument '-{c}' found\n\nTry 'pakmap --help' for more information.", .{ch}),
                }
            }
            continue;
        }

        // Positional query (second positional is rejected)
        if (cli.query == null) {
            cli.query = arg;
        } else {
            return fail(allocator, "error: unexpected argument '{s}'\n\nTry 'pakmap --help' for more information.", .{arg});
        }
    }

    return .{ .ok = cli };
}

fn parseConfigSubcommand(
    allocator: std.mem.Allocator,
    rest: []const []const u8,
    base_cli: spec.Cli,
) ParseResult {
    var cli = base_cli;
    if (rest.len == 0 or std.mem.eql(u8, rest[0], "--help") or std.mem.eql(u8, rest[0], "-h")) {
        cli.show_help = true;
        return .{ .ok = cli };
    }
    const action = rest[0];
    const tail = rest[1..];

    if (std.mem.eql(u8, action, "path")) {
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const p = splitLongArg(tail[i]);
            if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap config path'", .{tail[i]});
            }
        }
        cli.command = .{ .config = .path };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "docs")) {
        cli.command = .{ .config = .docs };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "list")) {
        var json = false;
        var origin = false;
        var section: ?[]const u8 = null;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--origin") or std.mem.eql(u8, a, "-o")) {
                origin = true;
            } else if (std.mem.eql(u8, p.name, "--section")) {
                section = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--section <S>' but none was supplied", .{});
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap config list'", .{a});
            }
        }
        cli.command = .{ .config = .{ .list = .{ .json = json, .origin = origin, .section = section } } };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "get")) {
        var key: ?[]const u8 = null;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else if (key == null and (a.len == 0 or a[0] != '-')) {
                key = a;
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap config get'", .{a});
            }
        }
        const k = key orelse return fail(allocator, "error: the following required arguments were not provided: <KEY>", .{});
        cli.command = .{ .config = .{ .get = .{ .key = k } } };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "set")) {
        var key: ?[]const u8 = null;
        var value: ?[]const u8 = null;
        var target: spec.ConfigTarget = .user;
        var yes = false;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, a, "--yes")) {
                yes = true;
            } else if (std.mem.eql(u8, p.name, "--target")) {
                const v = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--target <user|project>' but none was supplied", .{});
                target = spec.ConfigTarget.parse(v) orelse
                    return fail(allocator, "error: invalid value '{s}' for '--target <user|project>'\n  [possible values: user, project]", .{v});
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else if (key == null) {
                key = a;
            } else if (value == null) {
                value = a;
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap config set'", .{a});
            }
        }
        const k = key orelse return fail(allocator, "error: the following required arguments were not provided: <KEY> <VALUE>", .{});
        const v = value orelse return fail(allocator, "error: the following required arguments were not provided: <VALUE>", .{});
        cli.command = .{ .config = .{ .set = .{ .key = k, .value = v, .target = target, .yes = yes } } };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "unset")) {
        var key: ?[]const u8 = null;
        var target: spec.ConfigTarget = .user;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, p.name, "--target")) {
                const v = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--target <user|project>' but none was supplied", .{});
                target = spec.ConfigTarget.parse(v) orelse
                    return fail(allocator, "error: invalid value '{s}' for '--target <user|project>'\n  [possible values: user, project]", .{v});
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else if (key == null and (a.len == 0 or a[0] != '-')) {
                key = a;
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap config unset'", .{a});
            }
        }
        const k = key orelse return fail(allocator, "error: the following required arguments were not provided: <KEY>", .{});
        cli.command = .{ .config = .{ .unset = .{ .key = k, .target = target } } };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "validate")) {
        var json = false;
        var strict = false;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, a, "--strict")) {
                strict = true;
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap config validate'", .{a});
            }
        }
        cli.command = .{ .config = .{ .validate = .{ .json = json, .strict = strict } } };
        return .{ .ok = cli };
    }

    return fail(allocator, "error: unrecognized subcommand '{s}' for 'pakmap config'\n  [possible values: list, get, set, unset, validate, path, docs]", .{action});
}

fn parseAppImageSubcommand(
    allocator: std.mem.Allocator,
    rest: []const []const u8,
    base_cli: spec.Cli,
) ParseResult {
    var cli = base_cli;
    if (rest.len == 0 or std.mem.eql(u8, rest[0], "--help") or std.mem.eql(u8, rest[0], "-h")) {
        cli.show_help = true;
        return .{ .ok = cli };
    }
    const action = rest[0];
    const tail = rest[1..];

    if (std.mem.eql(u8, action, "list")) {
        var json = false;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, a, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap appimage list'", .{a});
            }
        }
        cli.command = .{ .appimage = .{ .list = .{ .json = json } } };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "install")) {
        var url: ?[]const u8 = null;
        var sha256: ?[]const u8 = null;
        var allow_unverified = false;
        var name: ?[]const u8 = null;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, a, "--allow-unverified")) {
                allow_unverified = true;
            } else if (std.mem.eql(u8, p.name, "--sha256")) {
                sha256 = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--sha256 <HEX>' but none was supplied", .{});
            } else if (std.mem.eql(u8, p.name, "--name")) {
                name = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--name <ID>' but none was supplied", .{});
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else if (url == null and (a.len == 0 or a[0] != '-')) {
                url = a;
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap appimage install'", .{a});
            }
        }
        const u = url orelse return fail(allocator, "error: the following required arguments were not provided: <URL>", .{});
        cli.command = .{ .appimage = .{ .install = .{ .url = u, .sha256 = sha256, .allow_unverified = allow_unverified, .name = name } } };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "integrate")) {
        var path: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, p.name, "--name")) {
                name = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--name <ID>' but none was supplied", .{});
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else if (path == null and (a.len == 0 or a[0] != '-')) {
                path = a;
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap appimage integrate'", .{a});
            }
        }
        const pth = path orelse return fail(allocator, "error: the following required arguments were not provided: <PATH>", .{});
        cli.command = .{ .appimage = .{ .integrate = .{ .path = pth, .name = name } } };
        return .{ .ok = cli };
    }

    if (std.mem.eql(u8, action, "remove")) {
        var id: ?[]const u8 = null;
        var yes = false;
        var i: usize = 0;
        while (i < tail.len) : (i += 1) {
            const a = tail[i];
            const p = splitLongArg(a);
            if (std.mem.eql(u8, a, "--yes")) {
                yes = true;
            } else if (std.mem.eql(u8, p.name, "--config")) {
                cli.config_path = takeValue(tail, &i, p.eq_val) orelse
                    return fail(allocator, "error: a value is required for '--config <PATH>' but none was supplied", .{});
            } else if (id == null and (a.len == 0 or a[0] != '-')) {
                id = a;
            } else {
                return fail(allocator, "error: unexpected argument '{s}' for 'pakmap appimage remove'", .{a});
            }
        }
        const target_id = id orelse return fail(allocator, "error: the following required arguments were not provided: <ID>", .{});
        cli.command = .{ .appimage = .{ .remove = .{ .id = target_id, .yes = yes } } };
        return .{ .ok = cli };
    }

    return fail(allocator, "error: unrecognized subcommand '{s}' for 'pakmap appimage'\n  [possible values: install, integrate, list, remove]", .{action});
}

test "parser handles search, short flags, subcommand precedence, global --config, and error messages" {
    const gpa = std.testing.allocator;

    // Basic search with short flags
    {
        const argv = [_][]const u8{ "pakmap", "firefox", "-s", "repo", "-l", "15", "-x", "-vv", "--sort=votes", "--json" };
        var res = parse(gpa, &argv);
        defer res.deinit(gpa);
        const c = res.ok;
        try std.testing.expectEqualStrings("firefox", c.query.?);
        try std.testing.expectEqual(model.Source.repo, c.source);
        try std.testing.expectEqual(@as(usize, 15), c.limit);
        try std.testing.expect(c.regex);
        try std.testing.expectEqual(@as(u8, 2), c.verbose);
        try std.testing.expectEqual(model.SortOrder.votes, c.sort);
        try std.testing.expect(c.json);
    }

    // Subcommand precedence over query + global --config after subcommand
    {
        const argv = [_][]const u8{ "pakmap", "config", "get", "search.limit", "--config", "/tmp/c.toml" };
        var res = parse(gpa, &argv);
        defer res.deinit(gpa);
        const c = res.ok;
        try std.testing.expect(c.query == null);
        try std.testing.expectEqualStrings("/tmp/c.toml", c.config_path.?);
        try std.testing.expectEqualStrings("search.limit", c.command.?.config.get.key);
    }

    // Missing value for --info mentions "required"
    {
        const argv = [_][]const u8{ "pakmap", "--info" };
        var res = parse(gpa, &argv);
        defer res.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, res.err, "required") != null);
    }

    // Unknown shell mentions "invalid value"
    {
        const argv = [_][]const u8{ "pakmap", "--generate-completions", "tcsh" };
        var res = parse(gpa, &argv);
        defer res.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, res.err, "invalid value") != null);
    }
}
