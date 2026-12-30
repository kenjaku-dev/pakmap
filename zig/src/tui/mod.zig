//! Interactive TUI subsystem entry point (`pakmap --tui` / bare TTY launch).
//! Powered by `libvaxis` (`v0.6.0`) with layered truecolor themes, split Inspector
//! with OSC 8 hyperlinks, Settings Studio, Command Palette, and real Unicode grapheme rendering.
const std = @import("std");
const Io = std.Io;
const cli_spec = @import("../cli/spec.zig");
const config = @import("../config.zig");
const logging = @import("../logging.zig");
const clean_mod = @import("../install/clean.zig");

pub const vx_runtime = @import("vx_runtime.zig");
pub const theme = @import("theme.zig");
pub const vx_widgets = @import("vx_widgets.zig");
pub const vx_ui = @import("vx_ui.zig");
pub const vx_overlays = @import("vx_overlays.zig");
pub const input = @import("input.zig");
pub const keys = @import("keys.zig");
pub const lens = @import("lens.zig");
pub const settings = @import("settings.zig");
pub const ops = @import("ops.zig");
pub const app = @import("app.zig");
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

    const terminal = try vx_runtime.VxTerminal.create(allocator, io, environ_map, cfg.tui.mouse);
    defer terminal.destroy();

    if (maint_note) |note| {
        const joined = std.fmt.allocPrint(allocator, "{s} — {s}", .{ state.status.items, note }) catch null;
        if (joined) |j| {
            defer allocator.free(j);
            state.setStatus(.info, j);
        }
    }

    try state.run(terminal);
}

test {
    _ = vx_runtime;
    _ = theme;
    _ = vx_widgets;
    _ = vx_ui;
    _ = vx_overlays;
    _ = input;
    _ = keys;
    _ = lens;
    _ = settings;
    _ = ops;
    _ = app;
    _ = stress_test;
}
