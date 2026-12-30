const std = @import("std");

fn mimeForPath(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".mjs")) return "text/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    if (std.mem.endsWith(u8, path, ".json")) return "application/json; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".woff2")) return "font/woff2";
    if (std.mem.endsWith(u8, path, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

fn generateGuiAssetsModule(b: *std.Build, dist_rel: []const u8) *std.Build.Module {
    const io = b.graph.io;
    const gpa = b.allocator;
    const wf = b.addWriteFiles();

    var code: std.ArrayList(u8) = .empty;
    code.appendSlice(gpa,
        \\//! Auto-generated embedded frontend asset table from `../gui/dist`.
        \\pub const Asset = struct {
        \\    path: []const u8,
        \\    mime: []const u8,
        \\    bytes: []const u8,
        \\};
        \\pub const files = [_]Asset{
        \\
    ) catch @panic("OOM");

    const dir = b.root.root_dir.handle.openDir(io, dist_rel, .{ .iterate = true }) catch |err| {
        std.debug.panic("pakmap-gui requires built frontend in `{s}` (run `pnpm --dir gui build` first): {s}", .{ dist_rel, @errorName(err) });
    };
    defer dir.close(io);

    var walker = dir.walk(gpa) catch @panic("OOM");
    defer walker.deinit();

    var count: usize = 0;
    while (walker.next(io) catch @panic("walk failed")) |entry| {
        if (entry.kind != .file) continue;
        // Copy file into WriteFiles staging tree so `@embedFile` stays inside the module root
        const src_rel = std.fs.path.join(gpa, &.{ dist_rel, entry.path }) catch @panic("OOM");
        const stage_rel = std.fmt.allocPrint(gpa, "dist/{s}", .{entry.path}) catch @panic("OOM");
        _ = wf.addCopyFile(b.path(src_rel), stage_rel);

        // Normalize URL path separators to `/`
        const url_path = gpa.dupe(u8, entry.path) catch @panic("OOM");
        for (url_path) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        const mime = mimeForPath(url_path);
        const line = std.fmt.allocPrint(
            gpa,
            "    .{{ .path = \"{s}\", .mime = \"{s}\", .bytes = @embedFile(\"{s}\") }},\n",
            .{ url_path, mime, stage_rel },
        ) catch @panic("OOM");
        code.appendSlice(gpa, line) catch @panic("OOM");
        count += 1;
    }

    if (count == 0) {
        @panic("pakmap-gui: ../gui/dist contains 0 files — run `pnpm --dir gui build` first");
    }

    code.appendSlice(gpa, "};\n") catch @panic("OOM");
    const assets_file = wf.add("gui_assets.zig", code.items);
    return b.createModule(.{
        .root_source_file = assets_file,
    });
}

pub const GuiBackend = enum { webkit, webui };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const build_gui = b.option(bool, "gui", "Also build the native desktop binary (`pakmap-gui`)") orelse false;
    const gui_backend = b.option(GuiBackend, "gui-backend", "Desktop host backend for pakmap-gui: webkit (default, native WebKit2GTK 4.1) or webui (pure-zig-webui)") orelse .webkit;
    const gui_dist = b.option([]const u8, "gui-dist", "Path to built GUI dist/ relative to zig/ (default: ../gui/dist)") orelse "../gui/dist";

    // C header translations (Zig 0.17.1 TranslateC pipeline)
    const alpm_c = b.addTranslateC(.{
        .root_source_file = b.path("c/alpm.h"),
        .target = target,
        .optimize = optimize,
    });
    const alpm_mod = alpm_c.createModule();
    alpm_mod.linkSystemLibrary("alpm", .{});

    const pcre2_c = b.addTranslateC(.{
        .root_source_file = b.path("c/pcre2.h"),
        .target = target,
        .optimize = optimize,
    });
    const pcre2_mod = pcre2_c.createModule();
    pcre2_mod.linkSystemLibrary("pcre2-8", .{});

    const vaxis_dep = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
    });
    const vaxis_mod = vaxis_dep.module("vaxis");

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c_alpm", .module = alpm_mod },
            .{ .name = "c_pcre2", .module = pcre2_mod },
            .{ .name = "vaxis", .module = vaxis_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "pakmap-zig",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run pakmap-zig");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = root_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run pakmap-zig unit tests");
    test_step.dependOn(&run_tests.step);

    if (build_gui) {
        const assets_mod = generateGuiAssetsModule(b, gui_dist);
        const gui_opts = b.addOptions();
        gui_opts.addOption(bool, "use_webkit", gui_backend == .webkit);

        const gui_mod = b.createModule(.{
            .root_source_file = b.path("src/gui_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "c_alpm", .module = alpm_mod },
                .{ .name = "c_pcre2", .module = pcre2_mod },
                .{ .name = "gui_assets", .module = assets_mod },
                .{ .name = "gui_build_options", .module = gui_opts.createModule() },
            },
        });

        if (gui_backend == .webkit) {
            gui_mod.linkSystemLibrary("webkit2gtk-4.1", .{});
            gui_mod.linkSystemLibrary("javascriptcoregtk-4.1", .{});
            gui_mod.linkSystemLibrary("gtk-3", .{});
            gui_mod.linkSystemLibrary("gobject-2.0", .{});
            gui_mod.linkSystemLibrary("gio-2.0", .{});
            gui_mod.linkSystemLibrary("glib-2.0", .{});
        } else {
            const webui_dep = b.dependency("zig_webui", .{
                .target = target,
                .optimize = optimize,
            });
            gui_mod.addImport("webui", webui_dep.module("webui"));
        }

        const gui_exe = b.addExecutable(.{
            .name = "pakmap-gui",
            .root_module = gui_mod,
        });
        b.installArtifact(gui_exe);

        const run_gui = b.addRunArtifact(gui_exe);
        run_gui.step.dependOn(b.getInstallStep());
        run_gui.addPassthruArgs();
        const gui_step = b.step("run-gui", "Run pakmap-gui");
        gui_step.dependOn(&run_gui.step);
    }
}
