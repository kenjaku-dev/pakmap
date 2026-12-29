//! `pakmap appimage ...` CLI dispatch — formatting and exit codes only.
//! Mirrors `src/appimage/command.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const http = std.http;
const cli_spec = @import("../cli/spec.zig");
const output = @import("../output.zig");
const service = @import("service.zig");
const store_mod = @import("store.zig");

fn fail(io: Io, code: []const u8, message: []const u8, hint: ?[]const u8) u8 {
    var buf: [1024]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print("[appimage] ERROR {s}: {s}\n", .{ code, message }) catch {};
    if (hint) |h| {
        w.interface.print("[appimage] hint: {s}\n", .{h}) catch {};
    }
    w.interface.flush() catch {};
    return 1;
}

fn confirmRemove(io: Io, id: []const u8) bool {
    var out_buf: [256]u8 = undefined;
    var out_w: Io.File.Writer = .init(.stdout(), io, &out_buf);
    out_w.interface.print("[appimage] remove '{s}' and all files it created? [y/N] ", .{id}) catch {};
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
    const trimmed = std.mem.trim(u8, line[0..len], " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "y");
}

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    client: *http.Client,
    cmd: cli_spec.AppImageCmd,
    environ_map: *const std.process.Environ.Map,
) u8 {
    switch (cmd) {
        .integrate => |it| {
            switch (service.integrate(allocator, io, it.path, it.name, environ_map)) {
                .ok => |entry_val| {
                    var entry = entry_val;
                    defer entry.deinit(allocator);
                    const text = std.fmt.allocPrint(
                        allocator,
                        "Integrated {s} ({s})\n  sha256: {s}\nRun 'pakmap appimage list' to see managed files.\n",
                        .{ entry.name, entry.id, entry.sha256 },
                    ) catch return 1;
                    defer allocator.free(text);
                    output.writeStdoutOrBrokenPipe(text) catch {};
                    return 0;
                },
                .err => |e| {
                    defer e.deinit(allocator);
                    return fail(io, "appimage_integrate_failed", e.msg, null);
                },
            }
        },
        .install => |ins| {
            switch (service.install(allocator, io, client, ins.url, ins.sha256, ins.allow_unverified, ins.name, environ_map)) {
                .ok => |inst_val| {
                    var inst = inst_val;
                    defer inst.deinit(allocator);
                    const text = std.fmt.allocPrint(
                        allocator,
                        "Installed {s} ({s}) from {s}\n  sha256: {s}\n  downloaded: {d} bytes\n",
                        .{ inst.entry.name, inst.entry.id, ins.url, inst.entry.sha256, inst.downloaded_bytes },
                    ) catch return 1;
                    defer allocator.free(text);
                    output.writeStdoutOrBrokenPipe(text) catch {};
                    return 0;
                },
                .err => |e| {
                    defer e.deinit(allocator);
                    return fail(io, "appimage_install_failed", e.msg, null);
                },
            }
        },
        .list => |ls| {
            switch (service.list(allocator, environ_map)) {
                .ok => |entries_val| {
                    var entries = entries_val;
                    defer store_mod.deinitEntries(allocator, &entries);
                    var out: std.Io.Writer.Allocating = .init(allocator);
                    defer out.deinit();
                    if (ls.json) {
                        std.json.Stringify.value(entries.items, .{ .whitespace = .indent_2 }, &out.writer) catch
                            return fail(io, "appimage_list_failed", "JSON formatting failed", null);
                        out.writer.writeByte('\n') catch {};
                    } else if (entries.items.len == 0) {
                        out.writer.writeAll("No integrated AppImages.\n") catch {};
                    } else {
                        for (entries.items) |e| {
                            out.writer.print("{s:<24} {s}  {s}\n", .{ e.id, e.name, e.sha256 }) catch {};
                        }
                    }
                    output.writeStdoutOrBrokenPipe(out.written()) catch {};
                    return 0;
                },
                .err => |e| {
                    defer e.deinit(allocator);
                    return fail(io, "appimage_list_failed", e.msg, null);
                },
            }
        },
        .remove => |rem| {
            const stdin_tty = Io.File.stdin().isTty(io) catch false;
            if (!rem.yes and !stdin_tty) {
                return fail(
                    io,
                    "appimage_remove_needs_yes",
                    "refusing to remove without confirmation in a non-interactive shell",
                    "pass --yes to confirm",
                );
            }
            if (!rem.yes and !confirmRemove(io, rem.id)) {
                output.writeStdoutOrBrokenPipe("Cancelled.\n") catch {};
                return 0;
            }
            switch (service.remove(allocator, io, rem.id, environ_map)) {
                .ok => {
                    const text = std.fmt.allocPrint(allocator, "Removed {s}.\n", .{rem.id}) catch return 0;
                    defer allocator.free(text);
                    output.writeStdoutOrBrokenPipe(text) catch {};
                    return 0;
                },
                .err => |e| {
                    defer e.deinit(allocator);
                    return fail(io, "appimage_remove_failed", e.msg, null);
                },
            }
        },
    }
}
