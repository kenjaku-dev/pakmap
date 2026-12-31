//! Isolated desktop host adapter over `webui-dev/pure-zig-webui` (`pakmap-gui`).
//! Serves pre-rendered embedded `gui/dist/` assets with D1 theme override + inline
//! `window.__PAKMAP_BOOT__` snapshot + `webui.js`, persistent warm browser profile
//! (`~/.cache/pakmap/webui-profile`), async background boot maintenance, strict
//! loopback capability tokens, concurrent `pakmap_rpc` dispatch into `gui/service.zig`,
//! JS event push for streaming search/ops/maintenance, and the `PAKMAP_GUI_SMOKE_MS`
//! / `PAKMAP_GUI_FPBUDGET_MS` boot smoke contract.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const webui = @import("webui");
const gui_assets = @import("gui_assets");
const safety_fs = @import("../safety/fs.zig");
const service = @import("service.zig");

const RpcWireCall = struct {
    method: []const u8,
    params: ?service.RpcParams = null,
};

const HostCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    state: *service.GuiState,
    window: webui.Window,
    rendered_index_html: ?[]u8 = null,
    boot_ns: i128,
    profile_enabled: bool = false,
    first_html_logged: std.atomic.Value(bool) = .init(false),
    smoke_ipc_seen: std.atomic.Value(bool) = .init(false),
    smoke_first_ipc_ms: std.atomic.Value(u64) = .init(0),
    push_mutex: Io.Mutex = .init,

    fn logStage(self: *const HostCtx, stage: []const u8) void {
        if (!self.profile_enabled) return;
        const now_ns = Io.Clock.awake.now(self.io).nanoseconds;
        const ms: u64 = if (now_ns > self.boot_ns)
            @intCast(@divTrunc(now_ns - self.boot_ns, std.time.ns_per_ms))
        else
            0;
        std.log.info("[pakmap-gui:profile] +{d}ms {s}", .{ ms, stage });
    }

    fn deinit(self: *HostCtx) void {
        if (self.rendered_index_html) |h| self.allocator.free(h);
    }

    fn emitPush(raw_ctx: ?*anyopaque, event_name: []const u8, payload_json: []const u8) void {
        const self: *HostCtx = @ptrCast(@alignCast(raw_ctx.?));
        self.push_mutex.lockUncancelable(self.io);
        defer self.push_mutex.unlock(self.io);

        // `payload_json` is already valid JSON; pass directly as second argument to __PAKMAP_PUSH__
        const script = std.fmt.allocPrint(
            self.allocator,
            "window.__PAKMAP_PUSH__&&window.__PAKMAP_PUSH__({f},{s});",
            .{ std.json.fmt(event_name, .{}), payload_json },
        ) catch return;
        defer self.allocator.free(script);
        _ = self.window.run(self.io, script) catch {};
    }
};

fn findAsset(path: []const u8) ?gui_assets.Asset {
    const clean = if (path.len == 0 or std.mem.eql(u8, path, "/")) "index.html" else blk: {
        break :blk if (path[0] == '/') path[1..] else path;
    };
    for (gui_assets.files) |asset| {
        if (std.mem.eql(u8, asset.path, clean)) return asset;
    }
    return null;
}

/// Pre-render `index.html` ONCE at boot so serving `/` does zero allocations/scanning:
/// rewrites Vite's bare `crossorigin` to `crossorigin="use-credentials"`, injects
/// `window.__PAKMAP_THEME_OVERRIDE` (when set), `window.__PAKMAP_BOOT__` (eliminating
/// startup IPC waterfalls), and `<script src="webui.js"></script>`.
fn prebuildIndexHtml(
    allocator: std.mem.Allocator,
    theme_override: ?[]const u8,
    boot_json: []const u8,
) !?[]u8 {
    const asset = findAsset("index.html") orelse return null;

    const html_owned = try std.mem.replaceOwned(
        u8,
        allocator,
        asset.bytes,
        " crossorigin ",
        " crossorigin=\"use-credentials\" ",
    );
    defer allocator.free(html_owned);

    const head_open_idx = std.mem.indexOf(u8, html_owned, "<head>");
    const head_close_idx = std.mem.indexOf(u8, html_owned, "</head>");
    if (head_open_idx == null or head_close_idx == null or head_open_idx.? >= head_close_idx.?) {
        return try allocator.dupe(u8, html_owned);
    }

    const after_head = head_open_idx.? + "<head>".len;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    try out.writer.writeAll(html_owned[0..after_head]);
    try out.writer.writeAll("<script>");
    if (theme_override) |ov| {
        const ov_json = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(ov, .{})});
        defer allocator.free(ov_json);
        try out.writer.writeAll("window.__PAKMAP_THEME_OVERRIDE=");
        for (ov_json) |b| switch (b) {
            '<' => try out.writer.writeAll("\\u003c"),
            '>' => try out.writer.writeAll("\\u003e"),
            '&' => try out.writer.writeAll("\\u0026"),
            else => try out.writer.writeByte(b),
        };
        try out.writer.writeByte(';');
    }
    try out.writer.writeAll("window.__PAKMAP_BOOT__=");
    for (boot_json) |b| switch (b) {
        '<' => try out.writer.writeAll("\\u003c"),
        '>' => try out.writer.writeAll("\\u003e"),
        '&' => try out.writer.writeAll("\\u0026"),
        else => try out.writer.writeByte(b),
    };
    try out.writer.writeAll(";</script>");
    try out.writer.writeAll("<script src=\"webui.js\"></script>");
    try out.writer.writeAll(html_owned[after_head..]);
    return try out.toOwnedSlice();
}

/// Resolve and privately initialize `~/.cache/pakmap/webui-profile` so subsequent
/// launches reuse warm browser SQLite/V8/shader caches instead of cold-initializing
/// a brand-new ephemeral profile on every start.
fn resolvePersistentProfileDir(
    allocator: std.mem.Allocator,
    environ_map: *const std.process.Environ.Map,
) ?[]u8 {
    if (environ_map.get("PAKMAP_GUI_EPHEMERAL_PROFILE") != null) return null;
    const base: []const u8 = if (environ_map.get("XDG_CACHE_HOME")) |xdg| blk: {
        const t = std.mem.trim(u8, xdg, " \t\r\n");
        if (t.len > 0) break :blk t;
        break :blk "";
    } else "";

    const pakmap_cache = if (base.len > 0)
        std.fs.path.join(allocator, &.{ base, "pakmap" }) catch return null
    else blk: {
        const home = environ_map.get("HOME") orelse return null;
        if (home.len == 0) return null;
        break :blk std.fs.path.join(allocator, &.{ home, ".cache", "pakmap" }) catch return null;
    };
    defer allocator.free(pakmap_cache);

    safety_fs.createPrivateDir(allocator, pakmap_cache) catch return null;
    const profile_dir = std.fs.path.join(allocator, &.{ pakmap_cache, "webui-profile" }) catch return null;
    safety_fs.createPrivateDir(allocator, profile_dir) catch {
        allocator.free(profile_dir);
        return null;
    };
    return profile_dir;
}

fn serveEmbeddedAsset(
    path: []const u8,
    _: *const webui.Request,
    response: *webui.Response,
    user_data: ?*anyopaque,
) anyerror!void {
    const host: *HostCtx = @ptrCast(@alignCast(user_data.?));
    const asset = findAsset(path) orelse {
        response.status = .not_found;
        return;
    };

    response.status = .ok;
    try response.setHeader("Content-Type", asset.mime);
    try response.setHeader("X-Content-Type-Options", "nosniff");

    if (std.mem.eql(u8, asset.path, "index.html")) {
        if (!host.first_html_logged.swap(true, .acq_rel)) {
            host.logStage("index.html served");
        }
        try response.setHeader("Cache-Control", "no-store");
        try response.setHeader(
            "Content-Security-Policy",
            "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: https:; connect-src 'self' ws: wss:; frame-ancestors 'none'; base-uri 'self'",
        );
        if (host.rendered_index_html) |pre| {
            try response.write(pre);
            return;
        }
        try response.write(asset.bytes);
        return;
    }

    try response.setHeader("Cache-Control", "public, max-age=31536000, immutable");
    try response.write(asset.bytes);
}

fn rpcCallHandler(call: *webui.Call, user_data: ?*anyopaque) !void {
    const host: *HostCtx = @ptrCast(@alignCast(user_data.?));
    const raw = call.string(0) catch {
        const err_j = try service.makeErrJson(host.allocator, "invalid-params", "missing JSON RPC argument", null);
        defer host.allocator.free(err_j);
        try call.reply(err_j);
        return;
    };

    const parsed = std.json.parseFromSlice(RpcWireCall, host.allocator, raw, .{ .ignore_unknown_fields = true }) catch {
        const err_j = try service.makeErrJson(host.allocator, "invalid-json", "malformed RPC payload", null);
        defer host.allocator.free(err_j);
        try call.reply(err_j);
        return;
    };
    defer parsed.deinit();

    const method = parsed.value.method;
    if (std.mem.eql(u8, method, "get_config_flags") and !host.smoke_ipc_seen.load(.acquire)) {
        const now_ns = Io.Clock.awake.now(host.io).nanoseconds;
        const elapsed_ms: u64 = if (now_ns > host.boot_ns)
            @intCast(@divTrunc(now_ns - host.boot_ns, std.time.ns_per_ms))
        else
            0;
        host.smoke_first_ipc_ms.store(elapsed_ms, .release);
        host.smoke_ipc_seen.store(true, .release);
        host.logStage("first IPC (get_config_flags)");
    }

    const emitter: service.EventEmitter = .{ .emit = HostCtx.emitPush, .ctx = host };
    const reply_json = service.dispatch(
        host.allocator,
        host.state,
        method,
        parsed.value.params orelse service.RpcParams{},
        emitter,
    ) catch |e| {
        const err_j = try service.makeErrJson(host.allocator, "internal", @errorName(e), null);
        defer host.allocator.free(err_j);
        try call.reply(err_j);
        return;
    };
    defer host.allocator.free(reply_json);
    try call.reply(reply_json);
}

const SmokeTimerArgs = struct {
    io: Io,
    running: *webui.Running,
    host: *HostCtx,
    smoke_ms: u64,
    fp_budget_ms: ?u64,
    exit_code: *std.atomic.Value(u8),

    fn run(self: *SmokeTimerArgs) void {
        const deadline_ns = Io.Clock.awake.now(self.io).nanoseconds + (@as(i128, self.smoke_ms) * std.time.ns_per_ms);
        while (Io.Clock.awake.now(self.io).nanoseconds < deadline_ns) {
            if (self.host.smoke_ipc_seen.load(.acquire)) {
                // Allow a short grace period for mount effects to settle, then exit cleanly.
                self.io.sleep(Io.Duration.fromMilliseconds(250), .awake) catch {};
                break;
            }
            self.io.sleep(Io.Duration.fromMilliseconds(50), .awake) catch break;
        }

        if (!self.host.smoke_ipc_seen.load(.acquire)) {
            std.log.err("pakmap-gui smoke: timeout ({d}ms) with no get_config_flags IPC", .{self.smoke_ms});
            self.exit_code.store(3, .release);
        } else if (self.fp_budget_ms) |budget| {
            const first_ms = self.host.smoke_first_ipc_ms.load(.acquire);
            std.log.info("pakmap-gui smoke: first IPC in {d}ms (budget {d}ms)", .{ first_ms, budget });
            if (first_ms > budget) {
                self.exit_code.store(4, .release);
            } else {
                self.exit_code.store(0, .release);
            }
        } else {
            const first_ms = self.host.smoke_first_ipc_ms.load(.acquire);
            std.log.info("pakmap-gui smoke: first IPC in {d}ms", .{first_ms});
            self.exit_code.store(0, .release);
        }
        self.running.requestExit();
    }
};

fn parseEnvU64(environ_map: *const std.process.Environ.Map, key: []const u8) ?u64 {
    const raw = environ_map.get(key) orelse return null;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return null;
    return std.fmt.parseInt(u64, t, 10) catch null;
}

/// Launch the `pakmap-gui` desktop application powered by `pure-zig-webui`.
/// Returns process exit code (`0` normal/smoke-pass, `3` smoke-no-ipc, `4` smoke-over-budget).
pub fn runGui(
    allocator: std.mem.Allocator,
    io: Io,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) !u8 {
    const boot_ns = Io.Clock.awake.now(io).nanoseconds;
    const smoke_ms = parseEnvU64(environ_map, "PAKMAP_GUI_SMOKE_MS");
    const fp_budget_ms = parseEnvU64(environ_map, "PAKMAP_GUI_FPBUDGET_MS");
    const dev_url = environ_map.get("PAKMAP_GUI_DEV_URL");
    const profile_enabled = environ_map.get("PAKMAP_GUI_PROFILE") != null;

    // Do NOT run synchronous boot maintenance on the critical startup path;
    // it is spawned asynchronously right after the window opens.
    var state = try service.GuiState.init(allocator, io, cli_cfg, environ_map, false);
    defer state.deinit();

    // Pre-warm in-memory ALPM index concurrently with browser window startup.
    const alpm_warm_thread = if (!state.skipLive()) state.alpm_index.spawnWarm() else null;
    defer if (alpm_warm_thread) |th| th.join();

    // Resolve config ONCE at boot, warm the config cache, and pre-render index.html.
    var snap = try state.buildBootSnapshot(allocator);
    defer snap.deinit(allocator);

    const rendered_index = if (dev_url == null)
        try prebuildIndexHtml(allocator, snap.theme_override, snap.boot_json)
    else
        null;

    const profile_dir = if (smoke_ms == null)
        resolvePersistentProfileDir(allocator, environ_map)
    else
        null;
    defer if (profile_dir) |p| allocator.free(p);

    var app = webui.App.init(allocator, .{});
    defer app.deinit();

    var host: HostCtx = .{
        .allocator = allocator,
        .io = io,
        .state = &state,
        .window = undefined,
        .rendered_index_html = rendered_index,
        .boot_ns = boot_ns,
        .profile_enabled = profile_enabled,
    };
    defer host.deinit();
    host.logStage("boot snapshot & html ready");

    const content: webui.Content = if (dev_url) |u|
        .{ .dev_server = u }
    else
        .{ .custom = .{ .handler = serveEmbeddedAsset, .user_data = &host } };

    const window = try app.createWindow(.{
        .content = content,
        .size = .{ .width = 1280, .height = 820 },
        .center = true,
        .hide = smoke_ms != null,
        .profile_directory = profile_dir,
        .event_mode = .concurrent,
    });
    host.window = window;

    try window.bind(io, "pakmap_rpc", rpcCallHandler, &host);

    var running = try app.start(io);
    defer running.stop() catch {};

    var smoke_exit: std.atomic.Value(u8) = .init(0);
    var smoke_thread: ?std.Thread = null;
    var smoke_args: SmokeTimerArgs = undefined;
    if (smoke_ms) |ms| {
        smoke_args = .{
            .io = io,
            .running = &running,
            .host = &host,
            .smoke_ms = ms,
            .fp_budget_ms = fp_budget_ms,
            .exit_code = &smoke_exit,
        };
        smoke_thread = try std.Thread.spawn(.{}, SmokeTimerArgs.run, .{&smoke_args});
    }
    defer if (smoke_thread) |th| th.join();

    const lean_chromium_args = [_][]const u8{
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-extensions",
        "--disable-component-extensions-with-background-pages",
        "--disable-background-networking",
        "--disable-sync",
        "--disable-default-apps",
        "--disable-client-side-phishing-detection",
        "--metrics-recording-only",
        "--disable-features=Translate,OptimizationHints,MediaRouter,InterestFeedContentSuggestions",
    };
    const root_smoke_args = [_][]const u8{
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-extensions",
        "--disable-background-networking",
        "--disable-sync",
        "--no-sandbox",
        "--disable-gpu",
        "--disable-dev-shm-usage",
    };

    host.logStage("spawning browser window");
    const open_res: anyerror!void = blk: {
        // Prefer Chromium-family with lean desktop-app flags (skips Safe Browsing,
        // Optimization Guide ML models, extensions, sync & variations bloat).
        if (webui.bestChromiumBrowser(allocator, io) catch null) |cb| {
            const args: []const []const u8 = if (smoke_ms != null and linux.geteuid() == 0)
                &root_smoke_args
            else
                &lean_chromium_args;
            _ = window.openWithBrowser(&running, .{
                .browser = cb,
                .arguments = args,
            }) catch |e| break :blk e;
            break :blk {};
        }
        window.open(io, &running) catch |e| break :blk e;
    };
    open_res catch |err| {
        std.log.err("pakmap-gui: failed to open desktop window ({s})", .{@errorName(err)});
        if (smoke_ms != null) return 3;
        return err;
    };

    // Launch maintenance runs off the critical startup path and pushes its note when done.
    if (smoke_ms == null) {
        const emitter: service.EventEmitter = .{ .emit = HostCtx.emitPush, .ctx = &host };
        state.spawnBootMaintenance(emitter);
    }

    try running.wait();
    return if (smoke_ms != null) smoke_exit.load(.acquire) else 0;
}
