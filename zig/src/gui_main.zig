//! Standalone `pakmap-gui` binary entry point (Pure Zig `0.17.1` + native WebKit2GTK 4.1
//! or optional `-Dgui-backend=webui` fallback via `webui-dev/pure-zig-webui`).
//! Embeds the built `gui/dist/` React frontend and executes every backend operation directly
//! on pakmap's native Zig core (`libalpm`, `libpcre2-8`, AUR, Flatpak, AppImage, 79-key settings).
const std = @import("std");
const linux = std.os.linux;
const version = @import("version.zig");
const gui_opts = @import("gui_build_options");
const host = if (gui_opts.use_webkit) @import("gui/webkit_host.zig") else @import("gui/host.zig");
const backend_label = if (gui_opts.use_webkit) "WebKit2GTK 4.1" else "pure-zig-webui";

/// Custom lock-free stderr logger for `pakmap-gui`.
/// Avoids `std.log.defaultLog` -> `std.Io.Threaded.global_single_threaded`, which
/// holds a raw pointer to glibc's `char **environ` that GTK3/WebKit2GTK mutate via
/// `setenv()`/`unsetenv()`, otherwise causing SIGSEGV on the first background log call.
pub const std_options: std.Options = .{
    .logFn = guiLogFn,
};

fn writeStderr(msg: []const u8) void {
    var off: usize = 0;
    while (off < msg.len) {
        const rc = linux.write(linux.STDERR_FILENO, msg.ptr + off, msg.len - off);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) break;
        off += rc;
    }
}

pub fn guiLogFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buf: [1024]u8 = undefined;
    const prefix = comptime level.asText() ++ (if (scope == .default) ": " else "(" ++ @tagName(scope) ++ "): ");
    const msg = std.fmt.bufPrint(&buf, prefix ++ format ++ "\n", args) catch blk: {
        break :blk std.fmt.bufPrint(&buf, prefix ++ "(log message truncated)\n", .{}) catch return;
    };
    writeStderr(msg);
}

fn writeStdout(msg: []const u8) void {
    var off: usize = 0;
    while (off < msg.len) {
        const rc = linux.write(linux.STDOUT_FILENO, msg.ptr + off, msg.len - off);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) break;
        off += rc;
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const env = init.environ_map;

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args_it.deinit();
    _ = args_it.next(); // argv[0]

    var cli_cfg: ?[]const u8 = null;
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            writeStdout("pakmap-gui " ++ version.pakmap_version ++ "\n");
            return;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            writeStdout(
                "pakmap-gui " ++ version.pakmap_version ++ " — Native Zig + " ++ backend_label ++ " desktop frontend for pakmap\n\n" ++
                    "Usage:\n" ++
                    "  pakmap-gui [--config <path>] [--version] [--help]\n\n" ++
                    "Environment:\n" ++
                    "  PAKMAP_GUI_DEV_URL=<url>     Connect to a running Vite dev server instead of embedded assets\n" ++
                    "  PAKMAP_GUI_PROFILE=1         Log millisecond boot stage timings to stderr\n" ++
                    "  PAKMAP_GUI_DEVTOOLS=1        Enable WebKit Inspector (WebKit backend)\n" ++
                    "  PAKMAP_GUI_SMOKE_MS=<ms>     Headless boot-smoke timeout (exit 0=ok, 3=no-ipc, 4=over-budget)\n" ++
                    "  PAKMAP_GUI_FPBUDGET_MS=<ms>  Max first-IPC budget in ms for smoke mode\n",
            );
            return;
        }
        if (std.mem.eql(u8, arg, "--config")) {
            cli_cfg = args_it.next();
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--config=")) {
            cli_cfg = arg["--config=".len..];
            continue;
        }
    }

    // Eagerly prime `std.Io.Threaded.global_single_threaded` BEFORE GTK/WebKit2GTK
    // can call setenv()/unsetenv() on glibc's `char **environ`, so even an unexpected
    // panic or std.debug path never dereferences a mutated environ pointer.
    {
        var prime_buf: [16]u8 = undefined;
        _ = std.debug.lockStderr(&prime_buf);
        std.debug.unlockStderr();
    }

    // GTK3/GLib/WebKit2GTK mutate glibc's `char **environ` via setenv()/unsetenv(),
    // invalidating the raw environ slice captured by `init.io`. Snapshot an owned,
    // immutable PosixBlock before any GUI library initializes so worker-thread
    // `std.process.spawn` calls never dereference a reallocated/freed environ entry.
    var safe_env_block = try env.createPosixBlock(gpa, .{});
    defer safe_env_block.deinit(gpa);
    var safe_threaded: std.Io.Threaded = .init(gpa, .{
        .environ = .{ .block = safe_env_block },
    });
    defer safe_threaded.deinit();

    const code = try host.runGui(gpa, safe_threaded.io(), cli_cfg, env);
    if (code != 0) std.process.exit(code);
}
