//! Interactive TUI subsystem entry point (`pakmap --tui` / bare TTY launch).
//! Mirrors `src/tui/mod.rs` 1:1 with native POSIX termios/ANSI rendering and
//! zero external dependencies.
const std = @import("std");
const Io = std.Io;
const cli_spec = @import("../cli/spec.zig");
const config = @import("../config.zig");
const logging = @import("../logging.zig");
const clean_mod = @import("../install/clean.zig");

pub const style = @import("style.zig");
pub const buffer = @import("buffer.zig");
pub const input = @import("input.zig");
pub const osc52 = @import("osc52.zig");
pub const keys = @import("keys.zig");
pub const lens = @import("lens.zig");
pub const term = @import("term.zig");
pub const settings = @import("settings.zig");
pub const ops = @import("ops.zig");
pub const ui = @import("ui/mod.zig");
pub const app = @import("app.zig");
pub const golden_test = @import("golden_test.zig");
pub const stress_test = @import("stress_test.zig");

pub fn runWithConfig(
    allocator: std.mem.Allocator,
    io: Io,
    initial_query: []const u8,
    opts: cli_spec.Cli,
    cfg: config.Config,
    environ_map: *const std.process.Environ.Map,
) !void {
    // Silence stderr logging while the alternate screen owns the TTY (route to debug.log_file if set)
    var log_sink = logging.initTuiLogging(
        allocator,
        cfg.debug.log_level,
        cfg.debug.log_file,
        opts.verbose,
        environ_map.get("PAKMAP_LOG") orelse environ_map.get("RUST_LOG"),
    );
    defer if (log_sink) |*s| s.deinit(allocator);
    logging.setTuiActive(true, if (log_sink) |s| s.fd else null);
    defer logging.setTuiActive(false, null);

    // Launch maintenance runs before alternate screen (user-owned dirs, never fatal)
    const maint_note = clean_mod.launchMaintenance(allocator, io, cfg, environ_map);
    defer if (maint_note) |n| allocator.free(n);

    var state = try app.App.initWithConfig(allocator, io, initial_query, opts, cfg, environ_map);
    defer state.deinit();

    var terminal = try term.Terminal.init(allocator, cfg.tui.mouse);
    defer terminal.deinit();

    if (maint_note) |note| {
        const joined = std.fmt.allocPrint(allocator, "{s} — {s}", .{ state.status.items, note }) catch null;
        if (joined) |j| {
            defer allocator.free(j);
            state.setStatus(.info, j);
        }
    }

    try state.run(&terminal);
}

test {
    _ = style;
    _ = buffer;
    _ = input;
    _ = osc52;
    _ = keys;
    _ = lens;
    _ = term;
    _ = settings;
    _ = ops;
    _ = app;
    _ = ui.layout;
    _ = golden_test;
    _ = stress_test;
}
