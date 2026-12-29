//! Human-readable (ANSI-styled, display-sanitized) and machine-readable (`--json`)
//! output formatters + BrokenPipe-safe stdout writer.
//! Mirrors `src/output.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const model = @import("model.zig");
const updates_mod = @import("updates.zig");
const stats_mod = @import("stats.zig");
const clean_mod = @import("install/clean.zig");
const safety_text = @import("safety/text.zig");

const ansi = struct {
    const reset = "\x1b[0m";
    const bold = "\x1b[1m";
    const dim = "\x1b[2m";
    const red = "\x1b[31m";
    const green = "\x1b[32m";
    const yellow = "\x1b[33m";
    const blue = "\x1b[34m";
    const cyan = "\x1b[36m";
    const white = "\x1b[37m";
    const bright_green = "\x1b[92m";
    const bright_magenta = "\x1b[95m";
    const bright_cyan = "\x1b[96m";
};

/// Resolve whether ANSI color sequences should be emitted on stdout/stderr.
/// Respects `--no-color`, `NO_COLOR` env var, and TTY status (matching `colored` crate).
pub fn shouldColor(
    io: Io,
    no_color: bool,
    environ_map: ?*const std.process.Environ.Map,
) bool {
    if (no_color) return false;
    if (environ_map) |env| {
        if (env.get("NO_COLOR") != null) return false;
    } else if (std.c.getenv("NO_COLOR") != null) {
        return false;
    }
    return Io.File.stdout().isTty(io) catch false;
}

/// Write `bytes` to stdout treating EPIPE (closed reader like `| head`) as success.
pub fn writeStdoutOrBrokenPipe(bytes: []const u8) !void {
    const fd = Io.File.stdout().handle;
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + written, bytes.len - written);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e == .PIPE) return;
        if (e != .SUCCESS) return error.StdoutWriteFailed;
        written += rc;
    }
}

fn writeJsonPrettyStdout(allocator: std.mem.Allocator, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer);
    try out.writer.writeByte('\n');
    try writeStdoutOrBrokenPipe(out.written());
}

/// Emit pretty `{"error": "..."}` envelope to stderr (keeps stdout pure under `--json`).
pub fn printJsonError(allocator: std.mem.Allocator, io: Io, msg: []const u8) void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(.{ .@"error" = msg }, .{ .whitespace = .indent_2 }, &out.writer) catch {
        var buf: [512]u8 = undefined;
        var w: Io.File.Writer = .init(.stderr(), io, &buf);
        w.interface.print("{{\"error\":\"{s}\"}}\n", .{msg}) catch {};
        w.interface.flush() catch {};
        return;
    };
    out.writer.writeByte('\n') catch {};
    var buf: [1024]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.writeAll(out.written()) catch {};
    w.interface.flush() catch {};
}

/// Combine enabled sources into one owned list, sorting globally when `sort != .relevance`.
pub fn collectSortedPackages(
    allocator: std.mem.Allocator,
    repo_packages: []const model.Package,
    aur_packages: []const model.Package,
    flatpak_packages: []const model.Package,
    source: model.Source,
    sort: model.SortOrder,
    bottom_up: bool,
) !std.ArrayList(model.Package) {
    var all: std.ArrayList(model.Package) = .empty;
    errdefer model.deinitPackages(allocator, &all);

    if (source == .repo or source == .all) {
        for (repo_packages) |p| try all.append(allocator, try p.clone(allocator));
    }
    if (source == .aur or source == .all) {
        for (aur_packages) |p| try all.append(allocator, try p.clone(allocator));
    }
    if (source == .flatpak or source == .all) {
        for (flatpak_packages) |p| try all.append(allocator, try p.clone(allocator));
    }
    if (sort != .relevance) {
        model.sortPackages(all.items, sort);
        if (bottom_up) std.mem.reverse(model.Package, all.items);
    }
    return all;
}

fn writeStyled(w: *Io.Writer, use_color: bool, code: []const u8, text: []const u8) !void {
    if (use_color) {
        try w.writeAll(code);
        try w.writeAll(text);
        try w.writeAll(ansi.reset);
    } else {
        try w.writeAll(text);
    }
}

fn repoStyle(repo: []const u8, kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "aur")) return ansi.bright_magenta ++ ansi.bold;
    if (std.mem.eql(u8, kind, "flatpak")) return ansi.bright_cyan ++ ansi.bold;
    if (std.mem.eql(u8, repo, "core")) return ansi.red ++ ansi.bold;
    if (std.mem.eql(u8, repo, "extra") or std.mem.eql(u8, repo, "local")) return ansi.green ++ ansi.bold;
    if (std.mem.eql(u8, repo, "multilib")) return ansi.blue ++ ansi.bold;
    if (std.mem.eql(u8, repo, "system") or std.mem.eql(u8, repo, "world") or
        std.mem.eql(u8, repo, "galaxy") or std.mem.eql(u8, repo, "lib32"))
        return ansi.cyan ++ ansi.bold;
    return ansi.yellow ++ ansi.bold;
}

fn renderPackage(
    allocator: std.mem.Allocator,
    w: *Io.Writer,
    pkg: model.Package,
    kind: []const u8,
    use_color: bool,
) !void {
    const safe_repo = try safety_text.sanitizeTerminal(allocator, pkg.repo);
    defer allocator.free(safe_repo);
    const safe_name = try safety_text.sanitizeTerminal(allocator, pkg.name);
    defer allocator.free(safe_name);
    const safe_ver = try safety_text.sanitizeTerminal(allocator, pkg.version);
    defer allocator.free(safe_ver);
    const safe_desc = try safety_text.sanitizeTerminal(allocator, pkg.shortDesc());
    defer allocator.free(safe_desc);

    const repo_part = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ safe_repo, safe_name });
    defer allocator.free(repo_part);

    try writeStyled(w, use_color, repoStyle(pkg.repo, kind), repo_part);
    try w.writeByte(' ');
    try writeStyled(w, use_color, ansi.white, safe_ver);
    try w.writeByte(' ');

    if (std.mem.eql(u8, pkg.repo, "aur")) {
        const votes = pkg.votes orelse 0;
        const pop = pkg.popularity orelse 0.0;
        try w.print(" (+{d} {d:.2})", .{ votes, pop });
        if (pkg.out_of_date != null) {
            try writeStyled(w, use_color, ansi.red ++ ansi.bold, " [OOD]");
        }
        if (pkg.orphan) {
            try writeStyled(w, use_color, ansi.red, " [ORPHAN]");
        }
        const unmaint = if (pkg.maintainer) |m| std.mem.trim(u8, m, " \t\r\n").len == 0 else true;
        if (unmaint) {
            try writeStyled(w, use_color, ansi.yellow, " [UNMAINTAINED]");
        }
    } else if (pkg.orphan) {
        try writeStyled(w, use_color, ansi.red, " [ORPHAN]");
    }

    if (pkg.installed) {
        try writeStyled(w, use_color, ansi.bright_green ++ ansi.bold, " [installed]");
    }
    try w.writeByte('\n');

    try w.writeAll("    ");
    try writeStyled(w, use_color, ansi.dim, safe_desc);
    try w.writeByte('\n');

    if (pkg.required_by) |req| {
        if (req.len > 0) {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(allocator);
            try line.appendSlice(allocator, "Required by: ");
            const take = @min(req.len, 5);
            for (req[0..take], 0..) |r, idx| {
                if (idx > 0) try line.appendSlice(allocator, ", ");
                try line.appendSlice(allocator, r);
            }
            if (req.len > 5) {
                const more = try std.fmt.allocPrint(allocator, " +{d}", .{req.len - 5});
                defer allocator.free(more);
                try line.appendSlice(allocator, more);
            }
            const safe_line = try safety_text.sanitizeTerminal(allocator, line.items);
            defer allocator.free(safe_line);
            try w.writeAll("    ");
            try writeStyled(w, use_color, ansi.dim, safe_line);
            try w.writeByte('\n');
        }
    }

    if (pkg.optdepends) |opt| {
        if (opt.len > 0) {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(allocator);
            try line.appendSlice(allocator, "Optdepends: ");
            const take = @min(opt.len, 3);
            for (opt[0..take], 0..) |o, idx| {
                if (idx > 0) try line.appendSlice(allocator, ", ");
                try line.appendSlice(allocator, o);
            }
            const safe_line = try safety_text.sanitizeTerminal(allocator, line.items);
            defer allocator.free(safe_line);
            try w.writeAll("    ");
            try writeStyled(w, use_color, ansi.dim, safe_line);
            try w.writeByte('\n');
        }
    }
}

pub fn printPackagesSorted(
    allocator: std.mem.Allocator,
    io: Io,
    repo_packages: []const model.Package,
    aur_packages: []const model.Package,
    flatpak_packages: []const model.Package,
    source: model.Source,
    sort: model.SortOrder,
    bottom_up: bool,
    json: bool,
    no_color: bool,
    environ_map: ?*const std.process.Environ.Map,
) !void {
    if (json) {
        var all = try collectSortedPackages(allocator, repo_packages, aur_packages, flatpak_packages, source, sort, bottom_up);
        defer model.deinitPackages(allocator, &all);
        try writeJsonPrettyStdout(allocator, all.items);
        return;
    }

    const use_color = shouldColor(io, no_color, environ_map);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    var err_buf: [512]u8 = undefined;
    var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);

    if (sort != .relevance) {
        var all = try collectSortedPackages(allocator, repo_packages, aur_packages, flatpak_packages, source, sort, bottom_up);
        defer model.deinitPackages(allocator, &all);
        if (all.items.len == 0) {
            try writeStyled(&err_w.interface, use_color, ansi.yellow, "No packages found.");
            try err_w.interface.writeByte('\n');
            try err_w.interface.flush();
            return;
        }
        for (all.items) |pkg| {
            const kind: []const u8 = if (std.mem.eql(u8, pkg.repo, "aur"))
                "aur"
            else if (std.mem.eql(u8, pkg.repo, "flatpak"))
                "flatpak"
            else
                "repo";
            try renderPackage(allocator, &out.writer, pkg, kind, use_color);
        }
        try writeStdoutOrBrokenPipe(out.written());
        try printSummaryLine(&err_w.interface, use_color, all.items.len, repo_packages.len, aur_packages.len, flatpak_packages.len);
        return;
    }

    const Section = struct { kind: []const u8, pkgs: []const model.Package };
    var sections: [3]Section = undefined;
    var n_sec: usize = 0;

    if (bottom_up) {
        if (source == .flatpak or source == .all) {
            sections[n_sec] = .{ .kind = "flatpak", .pkgs = flatpak_packages };
            n_sec += 1;
        }
        if (source == .aur or source == .all) {
            sections[n_sec] = .{ .kind = "aur", .pkgs = aur_packages };
            n_sec += 1;
        }
        if (source == .repo or source == .all) {
            sections[n_sec] = .{ .kind = "repo", .pkgs = repo_packages };
            n_sec += 1;
        }
    } else {
        if (source == .repo or source == .all) {
            sections[n_sec] = .{ .kind = "repo", .pkgs = repo_packages };
            n_sec += 1;
        }
        if (source == .aur or source == .all) {
            sections[n_sec] = .{ .kind = "aur", .pkgs = aur_packages };
            n_sec += 1;
        }
        if (source == .flatpak or source == .all) {
            sections[n_sec] = .{ .kind = "flatpak", .pkgs = flatpak_packages };
            n_sec += 1;
        }
    }

    var total: usize = 0;
    for (sections[0..n_sec]) |sec| total += sec.pkgs.len;
    if (total == 0) {
        try writeStyled(&err_w.interface, use_color, ansi.yellow, "No packages found.");
        try err_w.interface.writeByte('\n');
        try err_w.interface.flush();
        return;
    }

    for (sections[0..n_sec]) |sec| {
        for (sec.pkgs) |pkg| {
            try renderPackage(allocator, &out.writer, pkg, sec.kind, use_color);
        }
    }
    try writeStdoutOrBrokenPipe(out.written());
    try printSummaryLine(&err_w.interface, use_color, total, repo_packages.len, aur_packages.len, flatpak_packages.len);
}

fn printSummaryLine(w: *Io.Writer, use_color: bool, total: usize, n_repo: usize, n_aur: usize, n_fp: usize) !void {
    try w.writeByte('\n');
    try writeStyled(w, use_color, ansi.dim, "Found");
    try w.writeByte(' ');
    if (use_color) try w.writeAll(ansi.bold);
    try w.print("{d}", .{total});
    if (use_color) try w.writeAll(ansi.reset);
    try w.print(" (repo: {d}, aur: {d}, flatpak: {d})\n", .{ n_repo, n_aur, n_fp });
    try w.flush();
}

pub fn printInfo(
    allocator: std.mem.Allocator,
    io: Io,
    pkg: model.Package,
    json: bool,
    no_color: bool,
    environ_map: ?*const std.process.Environ.Map,
) !void {
    if (json) {
        try writeJsonPrettyStdout(allocator, pkg);
        return;
    }

    const use_color = shouldColor(io, no_color, environ_map);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try renderPackage(allocator, &out.writer, pkg, pkg.repo, use_color);

    if (pkg.url) |u| {
        const trimmed = std.mem.trim(u8, u, " \t\r\n");
        if (trimmed.len > 0) {
            const safe = try safety_text.sanitizeTerminal(allocator, trimmed);
            defer allocator.free(safe);
            const line = try std.fmt.allocPrint(allocator, "URL: {s}", .{safe});
            defer allocator.free(line);
            try out.writer.writeAll("    ");
            try writeStyled(&out.writer, use_color, ansi.dim, line);
            try out.writer.writeByte('\n');
        }
    }
    if (pkg.maintainer) |m| {
        const trimmed = std.mem.trim(u8, m, " \t\r\n");
        if (trimmed.len > 0) {
            const safe = try safety_text.sanitizeTerminal(allocator, trimmed);
            defer allocator.free(safe);
            const line = try std.fmt.allocPrint(allocator, "Maintainer: {s}", .{safe});
            defer allocator.free(line);
            try out.writer.writeAll("    ");
            try writeStyled(&out.writer, use_color, ansi.dim, line);
            try out.writer.writeByte('\n');
        }
    }
    if (pkg.depends) |deps| {
        if (deps.len > 0) {
            const joined = try std.mem.join(allocator, ", ", deps);
            defer allocator.free(joined);
            const safe = try safety_text.sanitizeTerminal(allocator, joined);
            defer allocator.free(safe);
            const line = try std.fmt.allocPrint(allocator, "Depends: {s}", .{safe});
            defer allocator.free(line);
            try out.writer.writeAll("    ");
            try writeStyled(&out.writer, use_color, ansi.dim, line);
            try out.writer.writeByte('\n');
        }
    }
    if (pkg.optional_for) |optfor| {
        if (optfor.len > 0) {
            const joined = try std.mem.join(allocator, ", ", optfor);
            defer allocator.free(joined);
            const safe = try safety_text.sanitizeTerminal(allocator, joined);
            defer allocator.free(safe);
            const line = try std.fmt.allocPrint(allocator, "Optional for: {s}", .{safe});
            defer allocator.free(line);
            try out.writer.writeAll("    ");
            try writeStyled(&out.writer, use_color, ansi.dim, line);
            try out.writer.writeByte('\n');
        }
    }
    if (pkg.reason) |r| {
        if (r.len > 0) {
            const safe = try safety_text.sanitizeTerminal(allocator, r);
            defer allocator.free(safe);
            const line = try std.fmt.allocPrint(allocator, "Install reason: {s}", .{safe});
            defer allocator.free(line);
            try out.writer.writeAll("    ");
            try writeStyled(&out.writer, use_color, ansi.dim, line);
            try out.writer.writeByte('\n');
        }
    }

    try writeStdoutOrBrokenPipe(out.written());
}

pub fn printUpdates(
    allocator: std.mem.Allocator,
    io: Io,
    updates: []const updates_mod.PkgUpdate,
    json: bool,
    no_color: bool,
    environ_map: ?*const std.process.Environ.Map,
) !void {
    if (json) {
        try writeJsonPrettyStdout(allocator, updates);
        return;
    }

    const use_color = shouldColor(io, no_color, environ_map);
    var err_buf: [512]u8 = undefined;
    var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);

    if (updates.len == 0) {
        try writeStyled(&err_w.interface, use_color, ansi.green, "System up to date.");
        try err_w.interface.writeByte('\n');
        try err_w.interface.flush();
        return;
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    for (updates) |u| {
        const s_repo = try safety_text.sanitizeTerminal(allocator, u.repo);
        defer allocator.free(s_repo);
        const s_name = try safety_text.sanitizeTerminal(allocator, u.name);
        defer allocator.free(s_name);
        const s_old = try safety_text.sanitizeTerminal(allocator, u.old_version);
        defer allocator.free(s_old);
        const s_new = try safety_text.sanitizeTerminal(allocator, u.new_version);
        defer allocator.free(s_new);

        const full_name = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ s_repo, s_name });
        defer allocator.free(full_name);

        try writeStyled(&out.writer, use_color, ansi.bold, full_name);
        if (u.out_of_date) try writeStyled(&out.writer, use_color, ansi.red ++ ansi.bold, " [OOD]");
        try out.writer.writeByte(' ');
        try writeStyled(&out.writer, use_color, ansi.dim, s_old);
        try out.writer.writeAll(" -> ");
        try writeStyled(&out.writer, use_color, ansi.green ++ ansi.bold, s_new);
        try out.writer.writeByte('\n');
    }
    try writeStdoutOrBrokenPipe(out.written());

    try err_w.interface.writeByte('\n');
    try writeStyled(&err_w.interface, use_color, ansi.dim, "Updates:");
    try err_w.interface.writeByte(' ');
    if (use_color) try err_w.interface.writeAll(ansi.bold);
    try err_w.interface.print("{d}", .{updates.len});
    if (use_color) try err_w.interface.writeAll(ansi.reset);
    try err_w.interface.writeByte('\n');
    try err_w.interface.flush();
}

pub fn printOrphans(
    allocator: std.mem.Allocator,
    io: Io,
    pkgs: []const model.Package,
    json: bool,
    no_color: bool,
    environ_map: ?*const std.process.Environ.Map,
) !void {
    if (json) {
        try writeJsonPrettyStdout(allocator, pkgs);
        return;
    }

    const use_color = shouldColor(io, no_color, environ_map);
    var err_buf: [512]u8 = undefined;
    var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);

    if (pkgs.len == 0) {
        try writeStyled(&err_w.interface, use_color, ansi.green, "No orphans found.");
        try err_w.interface.writeByte('\n');
        try err_w.interface.flush();
        return;
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    for (pkgs) |pkg| {
        const label = try std.fmt.allocPrint(allocator, "local/{s}", .{pkg.name});
        defer allocator.free(label);
        try writeStyled(&out.writer, use_color, ansi.bold, label);
        try out.writer.writeByte(' ');
        try writeStyled(&out.writer, use_color, ansi.dim, pkg.version);
        try out.writer.writeByte('\n');
    }
    try writeStdoutOrBrokenPipe(out.written());

    try err_w.interface.writeByte('\n');
    try writeStyled(&err_w.interface, use_color, ansi.dim, "Orphans:");
    try err_w.interface.writeByte(' ');
    if (use_color) try err_w.interface.writeAll(ansi.bold);
    try err_w.interface.print("{d}", .{pkgs.len});
    if (use_color) try err_w.interface.writeAll(ansi.reset);
    try err_w.interface.writeByte('\n');
    try writeStyled(&err_w.interface, use_color, ansi.dim, "Remove with: pakmap --remove <pkg>  (or Tab remover in TUI)");
    try err_w.interface.writeByte('\n');
    try err_w.interface.flush();
}

pub fn printStats(
    allocator: std.mem.Allocator,
    io: Io,
    st: stats_mod.SysStats,
    json: bool,
    no_color: bool,
    environ_map: ?*const std.process.Environ.Map,
) !void {
    if (json) {
        try writeJsonPrettyStdout(allocator, st);
        return;
    }

    const use_color = shouldColor(io, no_color, environ_map);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    try writeStyled(&out.writer, use_color, ansi.bold, "Explicit:");
    try out.writer.print(" {d}\n", .{st.explicit});
    try writeStyled(&out.writer, use_color, ansi.bold, "Dependencies:");
    try out.writer.print(" {d}\n", .{st.dependencies});
    try writeStyled(&out.writer, use_color, ansi.bold, "Orphans:");
    try out.writer.writeByte(' ');
    const orph_str = try std.fmt.allocPrint(allocator, "{d}", .{st.orphans});
    defer allocator.free(orph_str);
    try writeStyled(&out.writer, use_color, if (st.orphans == 0) ansi.green ++ ansi.bold else ansi.yellow ++ ansi.bold, orph_str);
    try out.writer.writeByte('\n');

    try writeStyled(&out.writer, use_color, ansi.bold, "Repo updates:");
    try out.writer.print(" {d}\n", .{st.updates_repo});
    if (st.updates_aur > 0) {
        try writeStyled(&out.writer, use_color, ansi.bold, "AUR updates:");
        try out.writer.print(" {d}\n", .{st.updates_aur});
    }
    if (st.updates_flatpak > 0) {
        try writeStyled(&out.writer, use_color, ansi.bold, "Flatpak updates:");
        try out.writer.print(" {d}\n", .{st.updates_flatpak});
    }
    if (st.flatpak_installed > 0) {
        try writeStyled(&out.writer, use_color, ansi.bold, "Flatpak apps:");
        try out.writer.print(" {d}\n", .{st.flatpak_installed});
    }

    const pac_sz = try stats_mod.humanBytes(allocator, st.cache_pacman_bytes);
    defer allocator.free(pac_sz);
    const pak_sz = try stats_mod.humanBytes(allocator, st.cache_pakmap_bytes);
    defer allocator.free(pak_sz);

    try writeStyled(&out.writer, use_color, ansi.bold, "Pacman cache:");
    try out.writer.writeByte(' ');
    try writeStyled(&out.writer, use_color, ansi.dim, pac_sz);
    try out.writer.writeByte('\n');

    try writeStyled(&out.writer, use_color, ansi.bold, "pakmap cache:");
    try out.writer.writeByte(' ');
    try writeStyled(&out.writer, use_color, ansi.dim, pak_sz);
    try out.writer.writeByte('\n');

    try writeStdoutOrBrokenPipe(out.written());
}

pub fn printCleanReport(allocator: std.mem.Allocator, report: clean_mod.CleanReport) !void {
    try writeJsonPrettyStdout(allocator, report);
}

pub fn printClean(
    allocator: std.mem.Allocator,
    io: Io,
    preview: clean_mod.CleanPreview,
    dry_run: bool,
    no_color: bool,
    environ_map: ?*const std.process.Environ.Map,
) !void {
    const use_color = shouldColor(io, no_color, environ_map);
    var err_buf: [512]u8 = undefined;
    var err_w: Io.File.Writer = .init(.stderr(), io, &err_buf);

    if (preview.files == 0) {
        try writeStyled(&err_w.interface, use_color, ansi.green, "Cache already clean.");
        try err_w.interface.writeByte('\n');
        try err_w.interface.flush();
        return;
    }

    const size = try stats_mod.humanBytes(allocator, preview.bytes);
    defer allocator.free(size);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    if (dry_run) {
        try out.writer.print("Would remove {d} files (", .{preview.files});
        try writeStyled(&out.writer, use_color, ansi.green ++ ansi.bold, size);
        try out.writer.print(") [keep {d}]\n", .{preview.keep});
        try writeStdoutOrBrokenPipe(out.written());

        try writeStyled(&err_w.interface, use_color, ansi.dim, "Preview only — nothing removed. Drop --dry-run to clean.");
        try err_w.interface.writeByte('\n');
        try err_w.interface.flush();
    } else {
        try writeStyled(&out.writer, use_color, ansi.green ++ ansi.bold, "✓ Cleaned");
        try out.writer.print(" {d} files (", .{preview.files});
        try writeStyled(&out.writer, use_color, ansi.green ++ ansi.bold, size);
        try out.writer.writeAll(")\n");
        try writeStdoutOrBrokenPipe(out.written());
    }
}

test "collectSortedPackages sorts globally across all sources and honors bottom_up" {
    const gpa = std.testing.allocator;
    var p_repo = try model.Package.minimal(gpa, "zlib", "1.3-1", "core");
    defer p_repo.deinit(gpa);
    var p_aur = try model.Package.minimal(gpa, "abseil", "2.0-1", "aur");
    defer p_aur.deinit(gpa);
    p_aur.votes = 500;
    p_aur.popularity = 12.5;
    var p_fp = try model.Package.minimal(gpa, "org.mozilla.firefox", "130.0", "flatpak");
    defer p_fp.deinit(gpa);

    const repo = [_]model.Package{p_repo};
    const aur = [_]model.Package{p_aur};
    const fp = [_]model.Package{p_fp};

    {
        var by_votes = try collectSortedPackages(gpa, &repo, &aur, &fp, .all, .votes, false);
        defer model.deinitPackages(gpa, &by_votes);
        try std.testing.expectEqualStrings("abseil", by_votes.items[0].name);
        try std.testing.expectEqualStrings("org.mozilla.firefox", by_votes.items[1].name);
        try std.testing.expectEqualStrings("zlib", by_votes.items[2].name);
    }
    {
        var by_ver = try collectSortedPackages(gpa, &repo, &aur, &fp, .all, .version, false);
        defer model.deinitPackages(gpa, &by_ver);
        try std.testing.expectEqualStrings("org.mozilla.firefox", by_ver.items[0].name);
        try std.testing.expectEqualStrings("abseil", by_ver.items[1].name);
        try std.testing.expectEqualStrings("zlib", by_ver.items[2].name);
    }
    {
        var by_rev = try collectSortedPackages(gpa, &repo, &aur, &fp, .all, .votes, true);
        defer model.deinitPackages(gpa, &by_rev);
        try std.testing.expectEqualStrings("zlib", by_rev.items[0].name);
        try std.testing.expectEqualStrings("org.mozilla.firefox", by_rev.items[1].name);
        try std.testing.expectEqualStrings("abseil", by_rev.items[2].name);
    }
}
