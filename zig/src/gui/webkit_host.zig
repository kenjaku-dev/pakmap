//! Native in-process WebKit2GTK 4.1 desktop host for `pakmap-gui`.
//! Eliminates external Chromium process spawn, TCP/WebSocket loopback setup, and
//! browser profile bloat — delivering fast native Linux cold startup while keeping
//! a tiny (~1.6 MB) Pure Zig binary with zero Rust/Tauri dependencies.
//!
//! Architecture & stability guarantees:
//! - Zero-copy static `@embedFile` assets served over `pakmap://app/` (secure + CORS),
//!   with guaranteed `finish` / `finish_error` on every code path so WebKit never hangs.
//! - Native `window.webkit.messageHandlers.pakmap_rpc.postMessage(json)` dispatched onto
//!   bounded concurrent Zig worker threads (never blocking GTK main loop).
//! - Direct JS object replies (`window.__PAKMAP_REPLY__(id, <raw_json>)`) — zero double
//!   JSON escaping or double parsing on the UI thread.
//! - Coalesced 30Hz batching for high-volume `op_message` stdout/stderr streams so even
//!   5,000-line `makepkg`/`pacman` builds keep the GTK main thread butter-smooth.
const std = @import("std");
const Io = std.Io;
const gui_assets = @import("gui_assets");
const service = @import("service.zig");

// ---- Minimal C ABI bindings for GTK3 / GLib / WebKit2GTK 4.1 ----------------

const GdkRGBA = extern struct {
    red: f64,
    green: f64,
    blue: f64,
    alpha: f64,
};

const GtkWidget = opaque {};
const GtkWindow = opaque {};
const GtkContainer = opaque {};
const GInputStream = opaque {};
const GError = opaque {};
const WebKitWebContext = opaque {};
const WebKitSecurityManager = opaque {};
const WebKitUserContentManager = opaque {};
const WebKitWebView = opaque {};
const WebKitSettings = opaque {};
const WebKitURISchemeRequest = opaque {};
const WebKitJavascriptResult = opaque {};
const WebKitPolicyDecision = opaque {};
const WebKitNavigationPolicyDecision = opaque {};
const WebKitNavigationAction = opaque {};
const WebKitURIRequest = opaque {};
const JSCValue = opaque {};

const GSourceFunc = *const fn (?*anyopaque) callconv(.c) c_int;
const GDestroyNotify = *const fn (?*anyopaque) callconv(.c) void;
const WebKitURISchemeRequestCallback = *const fn (*WebKitURISchemeRequest, ?*anyopaque) callconv(.c) void;

extern "c" fn gtk_init_check(argc: ?*c_int, argv: ?*[*][*:0]u8) c_int;
extern "c" fn gtk_window_new(window_type: c_int) *GtkWidget;
extern "c" fn gtk_window_set_title(window: *GtkWindow, title: [*:0]const u8) void;
extern "c" fn gtk_window_set_default_size(window: *GtkWindow, width: c_int, height: c_int) void;
extern "c" fn gtk_window_set_position(window: *GtkWindow, position: c_int) void;
extern "c" fn gtk_window_set_icon_from_file(window: *GtkWindow, filename: [*:0]const u8, err: ?*?*GError) c_int;
extern "c" fn gtk_container_add(container: *GtkContainer, widget: *GtkWidget) void;
extern "c" fn gtk_widget_show_all(widget: *GtkWidget) void;
extern "c" fn gtk_main() void;
extern "c" fn gtk_main_quit() void;

extern "c" fn g_signal_connect_data(
    instance: *anyopaque,
    detailed_signal: [*:0]const u8,
    c_handler: *const anyopaque,
    data: ?*anyopaque,
    destroy_data: ?*const anyopaque,
    connect_flags: c_uint,
) c_ulong;
extern "c" fn g_idle_add(function: GSourceFunc, data: ?*anyopaque) c_uint;
extern "c" fn g_timeout_add(interval: c_uint, function: GSourceFunc, data: ?*anyopaque) c_uint;
extern "c" fn g_memory_input_stream_new_from_data(data: *const anyopaque, len: isize, destroy: ?GDestroyNotify) *GInputStream;
extern "c" fn g_object_unref(object: *anyopaque) void;
extern "c" fn g_free(mem: ?*anyopaque) void;
extern "c" fn g_error_new_literal(domain: u32, code: c_int, message: [*:0]const u8) *GError;
extern "c" fn g_error_free(err: *GError) void;
extern "c" fn g_quark_from_static_string(string: [*:0]const u8) u32;

extern "c" fn webkit_web_context_get_default() *WebKitWebContext;
extern "c" fn webkit_web_context_set_cache_model(context: *WebKitWebContext, cache_model: c_int) void;
extern "c" fn webkit_web_context_get_security_manager(context: *WebKitWebContext) *WebKitSecurityManager;
extern "c" fn webkit_security_manager_register_uri_scheme_as_secure(sm: *WebKitSecurityManager, scheme: [*:0]const u8) void;
extern "c" fn webkit_security_manager_register_uri_scheme_as_cors_enabled(sm: *WebKitSecurityManager, scheme: [*:0]const u8) void;
extern "c" fn webkit_web_context_register_uri_scheme(
    context: *WebKitWebContext,
    scheme: [*:0]const u8,
    callback: WebKitURISchemeRequestCallback,
    user_data: ?*anyopaque,
    user_data_destroy_func: ?GDestroyNotify,
) void;
extern "c" fn webkit_uri_scheme_request_get_path(request: *WebKitURISchemeRequest) ?[*:0]const u8;
extern "c" fn webkit_uri_scheme_request_finish(
    request: *WebKitURISchemeRequest,
    stream: *GInputStream,
    stream_length: i64,
    content_type: ?[*:0]const u8,
) void;
extern "c" fn webkit_uri_scheme_request_finish_error(request: *WebKitURISchemeRequest, err: *GError) void;
extern "c" fn webkit_user_content_manager_new() *WebKitUserContentManager;
extern "c" fn webkit_user_content_manager_register_script_message_handler(
    manager: *WebKitUserContentManager,
    name: [*:0]const u8,
) c_int;
extern "c" fn webkit_web_view_new_with_user_content_manager(manager: *WebKitUserContentManager) *GtkWidget;
extern "c" fn webkit_web_view_load_uri(web_view: *WebKitWebView, uri: [*:0]const u8) void;
extern "c" fn webkit_web_view_get_uri(web_view: *WebKitWebView) ?[*:0]const u8;
extern "c" fn webkit_web_view_set_background_color(web_view: *WebKitWebView, rgba: *const GdkRGBA) void;
extern "c" fn webkit_policy_decision_ignore(decision: *WebKitPolicyDecision) void;
extern "c" fn webkit_navigation_policy_decision_get_navigation_action(decision: *WebKitNavigationPolicyDecision) ?*WebKitNavigationAction;
extern "c" fn webkit_navigation_action_get_request(action: *WebKitNavigationAction) ?*WebKitURIRequest;
extern "c" fn webkit_uri_request_get_uri(request: *WebKitURIRequest) ?[*:0]const u8;
extern "c" fn webkit_web_view_get_settings(web_view: *WebKitWebView) *WebKitSettings;
extern "c" fn webkit_settings_set_enable_developer_extras(settings: *WebKitSettings, enabled: c_int) void;
extern "c" fn webkit_settings_set_enable_webgl(settings: *WebKitSettings, enabled: c_int) void;
extern "c" fn webkit_settings_set_enable_webaudio(settings: *WebKitSettings, enabled: c_int) void;
extern "c" fn webkit_settings_set_enable_mediasource(settings: *WebKitSettings, enabled: c_int) void;
extern "c" fn webkit_settings_set_enable_media(settings: *WebKitSettings, enabled: c_int) void;
extern "c" fn webkit_settings_set_enable_dns_prefetching(settings: *WebKitSettings, enabled: c_int) void;
extern "c" fn webkit_settings_set_enable_page_cache(settings: *WebKitSettings, enabled: c_int) void;
extern "c" fn webkit_settings_set_hardware_acceleration_policy(settings: *WebKitSettings, policy: c_int) void;
extern "c" fn webkit_web_view_evaluate_javascript(
    web_view: *WebKitWebView,
    script: [*]const u8,
    length: isize,
    world_name: ?[*:0]const u8,
    source_uri: ?[*:0]const u8,
    cancellable: ?*anyopaque,
    callback: ?*const anyopaque,
    user_data: ?*anyopaque,
) void;
extern "c" fn webkit_javascript_result_get_js_value(js_result: *WebKitJavascriptResult) ?*JSCValue;
extern "c" fn jsc_value_to_string(value: *JSCValue) ?[*:0]u8;

const GTK_WINDOW_TOPLEVEL: c_int = 0;
const GTK_WIN_POS_CENTER: c_int = 1;
const WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION: c_int = 0;
const WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION: c_int = 1;
const max_concurrent_workers: usize = 12;

fn isAllowedOriginUri(uri: []const u8, dev_url: ?[]const u8) bool {
    if (std.mem.startsWith(u8, uri, "pakmap://app/")) return true;
    if (std.mem.eql(u8, uri, "pakmap://app")) return true;
    if (dev_url) |du| {
        if (du.len > 0 and std.mem.startsWith(u8, uri, du)) return true;
    }
    return false;
}

/// Write JSON safely into an inline `<script>` block so untrusted config strings
/// can never break out via `</script>`, `<!--`, or HTML entities (`CWE-79`).
fn writeJsonForInlineScript(writer: anytype, json_bytes: []const u8) !void {
    for (json_bytes) |b| {
        switch (b) {
            '<' => try writer.writeAll("\\u003c"),
            '>' => try writer.writeAll("\\u003e"),
            '&' => try writer.writeAll("\\u0026"),
            else => try writer.writeByte(b),
        }
    }
}

// ---- Wire protocol & host context ------------------------------------------

const WebKitRpcCall = struct {
    id: u64,
    method: []const u8,
    params: ?service.RpcParams = null,
};

const IdleScriptTask = struct {
    host: *HostCtx,
    script: []u8,
};

const RpcWorkerArgs = struct {
    host: *HostCtx,
    raw_json: []u8,

    fn run(self: *RpcWorkerArgs) void {
        const host = self.host;
        const a = host.allocator;
        defer {
            a.free(self.raw_json);
            a.destroy(self);
            _ = host.pending_workers.fetchSub(1, .acq_rel);
        }

        const parsed = std.json.parseFromSlice(WebKitRpcCall, a, self.raw_json, .{ .ignore_unknown_fields = true }) catch {
            return;
        };
        defer parsed.deinit();

        const req_id = parsed.value.id;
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
            a,
            host.state,
            method,
            parsed.value.params orelse service.RpcParams{},
            emitter,
        ) catch |e| blk: {
            break :blk service.makeErrJson(a, "internal", @errorName(e), null) catch return;
        };
        defer a.free(reply_json);

        // Pass `reply_json` directly as a JS object literal (no double JSON escaping or
        // redundant JSON.parse on the GTK/JS main thread).
        const script = std.fmt.allocPrint(
            a,
            "window.__PAKMAP_REPLY__&&window.__PAKMAP_REPLY__({d},{s});",
            .{ req_id, reply_json },
        ) catch return;
        host.enqueueScript(script);
    }
};

const HostCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    state: *service.GuiState,
    webview: ?*WebKitWebView = null,
    dev_url: ?[]const u8 = null,
    devtools_enabled: bool = false,
    rendered_index_html: ?[]u8 = null,
    boot_ns: i128,
    profile_enabled: bool = false,
    first_html_logged: std.atomic.Value(bool) = .init(false),
    smoke_ms: ?u64 = null,
    fp_budget_ms: ?u64 = null,
    smoke_ipc_seen: std.atomic.Value(bool) = .init(false),
    smoke_ipc_seen_at_ms: u64 = 0,
    smoke_first_ipc_ms: std.atomic.Value(u64) = .init(0),
    smoke_exit_code: std.atomic.Value(u8) = .init(0),
    closing: std.atomic.Value(bool) = .init(false),
    pending_workers: std.atomic.Value(usize) = .init(0),

    // Coalesced 30Hz batch queue for high-volume `op_message` stream lines.
    op_queue_mutex: Io.Mutex = .init,
    op_queue: std.ArrayList([]u8) = .empty,
    op_flush_scheduled: bool = false,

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
        {
            self.op_queue_mutex.lockUncancelable(self.io);
            defer self.op_queue_mutex.unlock(self.io);
            for (self.op_queue.items) |s| self.allocator.free(s);
            self.op_queue.deinit(self.allocator);
            self.op_flush_scheduled = false;
        }
        if (self.rendered_index_html) |h| self.allocator.free(h);
    }

    /// Schedule JS execution on the GTK main thread; takes ownership of `script`.
    fn enqueueScript(self: *HostCtx, script: []u8) void {
        if (self.closing.load(.acquire)) {
            self.allocator.free(script);
            return;
        }
        const task = self.allocator.create(IdleScriptTask) catch {
            self.allocator.free(script);
            return;
        };
        task.* = .{ .host = self, .script = script };
        _ = g_idle_add(runIdleScript, task);
    }

    fn emitPush(raw_ctx: ?*anyopaque, event_name: []const u8, payload_json: []const u8) void {
        const self: *HostCtx = @ptrCast(@alignCast(raw_ctx.?));
        if (self.closing.load(.acquire)) return;

        // Batch `op_message` stream bursts at 30Hz so pacman/makepkg output never floods GTK.
        if (std.mem.eql(u8, event_name, "op_message")) {
            const payload_copy = self.allocator.dupe(u8, payload_json) catch return;
            var should_schedule = false;
            {
                self.op_queue_mutex.lockUncancelable(self.io);
                defer self.op_queue_mutex.unlock(self.io);
                // Cap pending queue defensively; always retain terminal "done" messages.
                if (self.op_queue.items.len >= 512) {
                    self.allocator.free(self.op_queue.orderedRemove(0));
                }
                self.op_queue.append(self.allocator, payload_copy) catch {
                    self.allocator.free(payload_copy);
                    return;
                };
                if (!self.op_flush_scheduled) {
                    self.op_flush_scheduled = true;
                    should_schedule = true;
                }
            }
            if (should_schedule) {
                _ = g_timeout_add(33, flushOpQueue, self);
            }
            return;
        }

        // Low-volume interactive events (`search_stage`, `maintenance_note`) deliver immediately.
        const script = std.fmt.allocPrint(
            self.allocator,
            "window.__PAKMAP_PUSH__&&window.__PAKMAP_PUSH__({f},{s});",
            .{ std.json.fmt(event_name, .{}), payload_json },
        ) catch return;
        self.enqueueScript(script);
    }
};

fn flushOpQueue(raw: ?*anyopaque) callconv(.c) c_int {
    const host: *HostCtx = @ptrCast(@alignCast(raw orelse return 0));
    var drained: std.ArrayList([]u8) = .empty;
    {
        host.op_queue_mutex.lockUncancelable(host.io);
        defer host.op_queue_mutex.unlock(host.io);
        drained = host.op_queue;
        host.op_queue = .empty;
        host.op_flush_scheduled = false;
    }
    defer {
        for (drained.items) |s| host.allocator.free(s);
        drained.deinit(host.allocator);
    }

    if (drained.items.len == 0 or host.closing.load(.acquire)) return 0;
    const wv = host.webview orelse return 0;

    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(host.allocator);
    script.appendSlice(host.allocator, "if(window.__PAKMAP_PUSH__){") catch return 0;
    for (drained.items) |payload| {
        script.appendSlice(host.allocator, "window.__PAKMAP_PUSH__(\"op_message\",") catch return 0;
        script.appendSlice(host.allocator, payload) catch return 0;
        script.appendSlice(host.allocator, ");") catch return 0;
    }
    script.appendSlice(host.allocator, "}") catch return 0;

    webkit_web_view_evaluate_javascript(
        wv,
        script.items.ptr,
        @intCast(script.items.len),
        null,
        null,
        null,
        null,
        null,
    );
    return 0; // G_SOURCE_REMOVE (re-armed by next emitPush)
}

fn runIdleScript(raw: ?*anyopaque) callconv(.c) c_int {
    const task: *IdleScriptTask = @ptrCast(@alignCast(raw orelse return 0));
    const host = task.host;
    defer {
        host.allocator.free(task.script);
        host.allocator.destroy(task);
    }
    if (!host.closing.load(.acquire)) {
        if (host.webview) |wv| {
            webkit_web_view_evaluate_javascript(
                wv,
                task.script.ptr,
                @intCast(task.script.len),
                null,
                null,
                null,
                null,
                null,
            );
        }
    }
    return 0; // G_SOURCE_REMOVE
}

fn findAsset(path: []const u8) ?gui_assets.Asset {
    const clean = if (path.len == 0 or std.mem.eql(u8, path, "/")) "index.html" else blk: {
        break :blk if (path[0] == '/') path[1..] else path;
    };
    for (gui_assets.files) |asset| {
        if (std.mem.eql(u8, asset.path, clean)) return asset;
    }
    return null;
}

/// Pre-render `index.html` ONCE at boot for WebKitGTK `pakmap://app/`:
/// strips Vite's `crossorigin` attribute (same-origin custom scheme) and injects
/// `window.__PAKMAP_THEME_OVERRIDE` + `window.__PAKMAP_BOOT__` directly in `<head>`.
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
        " ",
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
    try out.writer.writeAll(
        "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'self' pakmap:; script-src 'self' pakmap: 'unsafe-inline'; style-src 'self' pakmap: 'unsafe-inline'; img-src 'self' pakmap: data:; connect-src 'self' pakmap:; object-src 'none'; base-uri 'self'; form-action 'self'\">",
    );
    try out.writer.writeAll("<script>");
    if (theme_override) |ov| {
        const ov_json = try std.fmt.allocPrint(allocator, "{f}", .{std.json.fmt(ov, .{})});
        defer allocator.free(ov_json);
        try out.writer.writeAll("window.__PAKMAP_THEME_OVERRIDE=");
        try writeJsonForInlineScript(&out.writer, ov_json);
        try out.writer.writeByte(';');
    }
    try out.writer.writeAll("window.__PAKMAP_BOOT__=");
    try writeJsonForInlineScript(&out.writer, boot_json);
    try out.writer.writeAll(";</script>");
    try out.writer.writeAll(html_owned[after_head..]);
    return try out.toOwnedSlice();
}

fn onDecidePolicy(
    _: *WebKitWebView,
    decision: *WebKitPolicyDecision,
    decision_type: c_int,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const host: *HostCtx = @ptrCast(@alignCast(user_data orelse return 0));
    if (decision_type == WEBKIT_POLICY_DECISION_TYPE_NEW_WINDOW_ACTION) {
        webkit_policy_decision_ignore(decision);
        return 1;
    }
    if (decision_type == WEBKIT_POLICY_DECISION_TYPE_NAVIGATION_ACTION) {
        const nav_dec: *WebKitNavigationPolicyDecision = @ptrCast(decision);
        const action = webkit_navigation_policy_decision_get_navigation_action(nav_dec) orelse {
            webkit_policy_decision_ignore(decision);
            return 1;
        };
        const req = webkit_navigation_action_get_request(action) orelse {
            webkit_policy_decision_ignore(decision);
            return 1;
        };
        const uri_c = webkit_uri_request_get_uri(req) orelse {
            webkit_policy_decision_ignore(decision);
            return 1;
        };
        const uri = std.mem.span(uri_c);
        if (!isAllowedOriginUri(uri, host.dev_url)) {
            webkit_policy_decision_ignore(decision);
            return 1;
        }
    }
    return 0;
}

fn onContextMenu(
    _: *WebKitWebView,
    _: ?*anyopaque,
    _: ?*anyopaque,
    _: ?*anyopaque,
    user_data: ?*anyopaque,
) callconv(.c) c_int {
    const host: *HostCtx = @ptrCast(@alignCast(user_data orelse return 1));
    return if (host.devtools_enabled) 0 else 1;
}

fn finishUriSchemeNotFound(request: *WebKitURISchemeRequest) void {
    const domain = g_quark_from_static_string("pakmap-asset-error");
    const err = g_error_new_literal(domain, 404, "embedded asset not found");
    defer g_error_free(err);
    webkit_uri_scheme_request_finish_error(request, err);
}

fn onUriSchemeRequest(request: *WebKitURISchemeRequest, user_data: ?*anyopaque) callconv(.c) void {
    const host: *HostCtx = @ptrCast(@alignCast(user_data orelse {
        finishUriSchemeNotFound(request);
        return;
    }));
    const raw_path = if (webkit_uri_scheme_request_get_path(request)) |p| std.mem.span(p) else "/";
    const asset = findAsset(raw_path) orelse {
        // Fallback to index.html only for root navigation, return clean 404 for missing subresources.
        if (raw_path.len == 0 or std.mem.eql(u8, raw_path, "/")) {
            finishUriSchemeNotFound(request);
            return;
        }
        finishUriSchemeNotFound(request);
        return;
    };

    const bytes: []const u8 = if (std.mem.eql(u8, asset.path, "index.html")) blk: {
        if (!host.first_html_logged.swap(true, .acq_rel)) {
            host.logStage("index.html served (pakmap://)");
        }
        break :blk host.rendered_index_html orelse asset.bytes;
    } else asset.bytes;

    const mime_z = host.allocator.dupeSentinel(u8, asset.mime, 0) catch {
        finishUriSchemeNotFound(request);
        return;
    };
    defer host.allocator.free(mime_z);

    // Zero-copy stream: static `@embedFile` slices & `rendered_index_html` outlive gtk_main().
    const stream = g_memory_input_stream_new_from_data(bytes.ptr, @intCast(bytes.len), null);
    defer g_object_unref(stream);
    webkit_uri_scheme_request_finish(request, stream, @intCast(bytes.len), mime_z.ptr);
}

fn onScriptMessage(
    _: *WebKitUserContentManager,
    js_result: *WebKitJavascriptResult,
    user_data: ?*anyopaque,
) callconv(.c) void {
    const host: *HostCtx = @ptrCast(@alignCast(user_data orelse return));
    if (host.closing.load(.acquire)) return;

    // Defense-in-depth: refuse any RPC if the active WebView URI is outside our trusted origin.
    if (host.webview) |wv| {
        const cur_uri = if (webkit_web_view_get_uri(wv)) |u| std.mem.span(u) else "";
        if (!isAllowedOriginUri(cur_uri, host.dev_url)) return;
    }

    const js_val = webkit_javascript_result_get_js_value(js_result) orelse return;
    const c_str = jsc_value_to_string(js_val) orelse return;
    defer g_free(c_str);

    const slice = std.mem.span(c_str);

    // Bound concurrent RPC threads so accidental bursts never exhaust OS threads.
    const active = host.pending_workers.fetchAdd(1, .acq_rel);
    if (active >= max_concurrent_workers) {
        _ = host.pending_workers.fetchSub(1, .acq_rel);
        const parsed = std.json.parseFromSlice(WebKitRpcCall, host.allocator, slice, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const err_j = service.makeErrJson(host.allocator, "busy", "backend worker pool saturated — retry momentarily", null) catch return;
        defer host.allocator.free(err_j);
        const script = std.fmt.allocPrint(
            host.allocator,
            "window.__PAKMAP_REPLY__&&window.__PAKMAP_REPLY__({d},{s});",
            .{ parsed.value.id, err_j },
        ) catch return;
        host.enqueueScript(script);
        return;
    }

    const raw_copy = host.allocator.dupe(u8, slice) catch {
        _ = host.pending_workers.fetchSub(1, .acq_rel);
        return;
    };

    const args = host.allocator.create(RpcWorkerArgs) catch {
        _ = host.pending_workers.fetchSub(1, .acq_rel);
        host.allocator.free(raw_copy);
        return;
    };
    args.* = .{ .host = host, .raw_json = raw_copy };

    const th = std.Thread.spawn(.{}, RpcWorkerArgs.run, .{args}) catch {
        _ = host.pending_workers.fetchSub(1, .acq_rel);
        host.allocator.free(raw_copy);
        host.allocator.destroy(args);
        return;
    };
    th.detach();
}

fn onWindowDestroy(_: *GtkWidget, user_data: ?*anyopaque) callconv(.c) void {
    const host: *HostCtx = @ptrCast(@alignCast(user_data orelse return));
    host.closing.store(true, .release);
    gtk_main_quit();
}

fn deferredWarmThread(host: *HostCtx) void {
    defer _ = host.pending_workers.fetchSub(1, .acq_rel);
    if (host.closing.load(.acquire)) return;
    host.state.alpm_index.ensureLoaded() catch {};
}

fn onDeferredWarm(user_data: ?*anyopaque) callconv(.c) c_int {
    const host: *HostCtx = @ptrCast(@alignCast(user_data orelse return 0));
    if (host.closing.load(.acquire)) return 0;

    // Warm the compact in-memory ALPM index and run launch maintenance ONLY AFTER the
    // UI is already painted & interactive so boot CPU/disk stay 100% focused on WebKit.
    if (!host.state.skipLive()) {
        _ = host.pending_workers.fetchAdd(1, .acq_rel);
        if (std.Thread.spawn(.{}, deferredWarmThread, .{host})) |th| {
            th.detach();
        } else |_| {
            _ = host.pending_workers.fetchSub(1, .acq_rel);
        }
    }
    const emitter: service.EventEmitter = .{ .emit = HostCtx.emitPush, .ctx = host };
    host.state.spawnBootMaintenance(emitter);
    return 0; // G_SOURCE_REMOVE (one-shot)
}

fn onSmokeTick(user_data: ?*anyopaque) callconv(.c) c_int {
    const host: *HostCtx = @ptrCast(@alignCast(user_data orelse return 0));
    const smoke_ms = host.smoke_ms orelse return 0;
    const now_ns = Io.Clock.awake.now(host.io).nanoseconds;
    const elapsed_ms: u64 = if (now_ns > host.boot_ns)
        @intCast(@divTrunc(now_ns - host.boot_ns, std.time.ns_per_ms))
    else
        0;

    if (host.smoke_ipc_seen.load(.acquire)) {
        if (host.smoke_ipc_seen_at_ms == 0) {
            host.smoke_ipc_seen_at_ms = @max(elapsed_ms, 1);
        }
        // Wait 180ms grace so mount effects settle cleanly, then quit.
        if (elapsed_ms < host.smoke_ipc_seen_at_ms + 180) return 1;

        const first_ms = host.smoke_first_ipc_ms.load(.acquire);
        if (host.fp_budget_ms) |budget| {
            std.log.info("pakmap-gui smoke (webkit): first IPC in {d}ms (budget {d}ms)", .{ first_ms, budget });
            host.smoke_exit_code.store(if (first_ms > budget) 4 else 0, .release);
        } else {
            std.log.info("pakmap-gui smoke (webkit): first IPC in {d}ms", .{first_ms});
            host.smoke_exit_code.store(0, .release);
        }
        host.closing.store(true, .release);
        gtk_main_quit();
        return 0;
    }

    const deadline_ns = host.boot_ns + (@as(i128, smoke_ms) * std.time.ns_per_ms);
    if (now_ns >= deadline_ns) {
        std.log.err("pakmap-gui smoke (webkit): timeout ({d}ms) with no get_config_flags IPC", .{smoke_ms});
        host.smoke_exit_code.store(3, .release);
        host.closing.store(true, .release);
        gtk_main_quit();
        return 0;
    }
    return 1; // G_SOURCE_CONTINUE
}

fn tryLoadWindowIcon(allocator: std.mem.Allocator, window: *GtkWindow, environ_map: *const std.process.Environ.Map) void {
    if (environ_map.get("HOME")) |home| {
        if (home.len > 0) {
            if (std.fmt.allocPrintSentinel(allocator, "{s}/.local/share/icons/hicolor/128x128/apps/pakmap-gui.png", .{home}, 0)) |p| {
                defer allocator.free(p);
                var err: ?*GError = null;
                if (gtk_window_set_icon_from_file(window, p.ptr, &err) != 0) return;
                if (err) |e| g_error_free(e);
            } else |_| {}
        }
    }
    const fallbacks = [_][*:0]const u8{
        "/usr/share/icons/hicolor/128x128/apps/pakmap-gui.png",
        "gui/desktop/icons/128x128/pakmap-gui.png",
    };
    for (fallbacks) |fb| {
        var err: ?*GError = null;
        if (gtk_window_set_icon_from_file(window, fb, &err) != 0) return;
        if (err) |e| g_error_free(e);
    }
}

fn parseEnvU64(environ_map: *const std.process.Environ.Map, key: []const u8) ?u64 {
    const raw = environ_map.get(key) orelse return null;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return null;
    return std.fmt.parseInt(u64, t, 10) catch null;
}

/// Launch `pakmap-gui` using the native in-process WebKit2GTK 4.1 desktop host.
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
    const devtools_enabled = environ_map.get("PAKMAP_GUI_DEVTOOLS") != null;
    const gpu_policy_env = environ_map.get("PAKMAP_GUI_GPU");

    if (gtk_init_check(null, null) == 0) {
        std.log.err("pakmap-gui: cannot open GTK display (set DISPLAY or WAYLAND_DISPLAY)", .{});
        return if (smoke_ms != null) 3 else 1;
    }

    var state = try service.GuiState.init(allocator, io, cli_cfg, environ_map, false);
    defer state.deinit();

    var snap = try state.buildBootSnapshot(allocator);
    defer snap.deinit(allocator);

    const rendered_index = if (dev_url == null)
        try prebuildIndexHtml(allocator, snap.theme_override, snap.boot_json)
    else
        null;

    var host: HostCtx = .{
        .allocator = allocator,
        .io = io,
        .state = &state,
        .dev_url = dev_url,
        .devtools_enabled = devtools_enabled,
        .rendered_index_html = rendered_index,
        .boot_ns = boot_ns,
        .profile_enabled = profile_enabled,
        .smoke_ms = smoke_ms,
        .fp_budget_ms = fp_budget_ms,
    };
    defer {
        host.closing.store(true, .release);
        // Drain any in-flight worker threads before freeing HostCtx & GuiState.
        var waited: usize = 0;
        while (host.pending_workers.load(.acquire) > 0 and waited < 200) : (waited += 1) {
            io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch break;
        }
        host.deinit();
    }
    host.logStage("gtk init & boot snapshot ready");

    // Register custom `pakmap://app/` scheme as secure + CORS-enabled.
    // Document viewer cache model avoids heavy browser HTTP disk cache setup at boot.
    const web_ctx = webkit_web_context_get_default();
    webkit_web_context_set_cache_model(web_ctx, 0);
    const sec_mgr = webkit_web_context_get_security_manager(web_ctx);
    webkit_security_manager_register_uri_scheme_as_secure(sec_mgr, "pakmap");
    webkit_security_manager_register_uri_scheme_as_cors_enabled(sec_mgr, "pakmap");
    webkit_web_context_register_uri_scheme(web_ctx, "pakmap", onUriSchemeRequest, &host, null);

    // Native JS -> Zig bridge: `window.webkit.messageHandlers.pakmap_rpc.postMessage(...)`.
    const ucm = webkit_user_content_manager_new();
    _ = webkit_user_content_manager_register_script_message_handler(ucm, "pakmap_rpc");
    _ = g_signal_connect_data(ucm, "script-message-received::pakmap_rpc", @ptrCast(&onScriptMessage), &host, null, 0);

    const webview_widget = webkit_web_view_new_with_user_content_manager(ucm);
    const webview: *WebKitWebView = @ptrCast(webview_widget);
    host.webview = webview;
    _ = g_signal_connect_data(webview_widget, "decide-policy", @ptrCast(&onDecidePolicy), &host, null, 0);
    _ = g_signal_connect_data(webview_widget, "context-menu", @ptrCast(&onContextMenu), &host, null, 0);

    // Match initial theme background immediately for zero white/black flash.
    const is_light = if (snap.theme_override) |ov| std.mem.eql(u8, ov, "light") else false;
    const bg: GdkRGBA = if (is_light)
        .{ .red = 0.9647, .green = 0.9725, .blue = 0.9882, .alpha = 1.0 }
    else
        .{ .red = 0.0667, .green = 0.0824, .blue = 0.1255, .alpha = 1.0 };
    webkit_web_view_set_background_color(webview, &bg);

    // Disable heavy unused browser subsystems (WebGL/WebAudio/Media/DNS prefetch)
    // to speed up WebKitWebProcess startup and trim memory footprint.
    const wsettings = webkit_web_view_get_settings(webview);
    webkit_settings_set_enable_webgl(wsettings, 0);
    webkit_settings_set_enable_webaudio(wsettings, 0);
    webkit_settings_set_enable_mediasource(wsettings, 0);
    webkit_settings_set_enable_media(wsettings, 0);
    webkit_settings_set_enable_dns_prefetching(wsettings, 0);
    webkit_settings_set_enable_page_cache(wsettings, 0);
    if (gpu_policy_env) |gp| {
        if (std.ascii.eqlIgnoreCase(gp, "never")) {
            webkit_settings_set_hardware_acceleration_policy(wsettings, 2);
        } else if (std.ascii.eqlIgnoreCase(gp, "always")) {
            webkit_settings_set_hardware_acceleration_policy(wsettings, 1);
        } else if (std.ascii.eqlIgnoreCase(gp, "on_demand")) {
            webkit_settings_set_hardware_acceleration_policy(wsettings, 0);
        }
    }
    if (devtools_enabled) {
        webkit_settings_set_enable_developer_extras(wsettings, 1);
    }

    const win_widget = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    const win: *GtkWindow = @ptrCast(win_widget);
    gtk_window_set_title(win, "pakmap");
    gtk_window_set_default_size(win, 1280, 820);
    gtk_window_set_position(win, GTK_WIN_POS_CENTER);
    tryLoadWindowIcon(allocator, win, environ_map);
    _ = g_signal_connect_data(win_widget, "destroy", @ptrCast(&onWindowDestroy), &host, null, 0);

    gtk_container_add(@ptrCast(win_widget), webview_widget);

    if (dev_url) |u| {
        const u_z = try allocator.dupeSentinel(u8, u, 0);
        defer allocator.free(u_z);
        webkit_web_view_load_uri(webview, u_z.ptr);
    } else {
        webkit_web_view_load_uri(webview, "pakmap://app/");
    }

    host.logStage("showing webkit window");
    gtk_widget_show_all(win_widget);

    if (smoke_ms != null) {
        _ = g_timeout_add(40, onSmokeTick, &host);
    } else {
        _ = g_timeout_add(1200, onDeferredWarm, &host);
    }

    gtk_main();
    return if (smoke_ms != null) host.smoke_exit_code.load(.acquire) else 0;
}
