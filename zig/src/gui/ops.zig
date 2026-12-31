//! Non-interactive GUI operations layer (install / remove / upgrade / clean / refresh
//! + user-scope Flatpak + 3-phase AUR build) with streamed line progress, phase-boundary
//! cancellation, and structured `GuiError` classification.
//! Mirrors `gui/src-tauri/src/ops.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("../config.zig");
const diff_mod = @import("../diff.zig");
const orphans_mod = @import("../orphans.zig");
const process = @import("../process.zig");
const stats_mod = @import("../stats.zig");
const clean_mod = @import("../install/clean.zig");
const safety_fs = @import("../safety/fs.zig");
const safety_names = @import("../safety/names.zig");
const sources = @import("../sources/mod.zig");

pub const GuiError = struct {
    code: []const u8,
    message: []const u8,
    hint: ?[]const u8 = null,
};

pub const OwnedGuiError = struct {
    code: []u8,
    message: []u8,
    hint: ?[]u8 = null,

    pub fn deinit(self: *OwnedGuiError, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        allocator.free(self.message);
        if (self.hint) |h| allocator.free(h);
        self.* = undefined;
    }

    pub fn view(self: *const OwnedGuiError) GuiError {
        return .{ .code = self.code, .message = self.message, .hint = self.hint };
    }

    pub fn make(allocator: std.mem.Allocator, code: []const u8, message: []const u8, hint: ?[]const u8) !OwnedGuiError {
        const c = try allocator.dupe(u8, code);
        errdefer allocator.free(c);
        const m = try allocator.dupe(u8, message);
        errdefer allocator.free(m);
        const h: ?[]u8 = if (hint) |hs| try allocator.dupe(u8, hs) else null;
        return .{ .code = c, .message = m, .hint = h };
    }
};

pub const OpArgs = struct {
    name: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    keep: ?u32 = null,
};

pub const OpRequest = struct {
    kind: []const u8,
    args: ?OpArgs = null,
};

pub const OpProgressMsg = struct {
    kind: []const u8 = "progress",
    op_id: u64,
    phase: []const u8,
    line: []const u8,
};

pub const OpDoneMsg = struct {
    kind: []const u8 = "done",
    op_id: u64,
    ok: bool,
    exit_code: ?i32 = null,
    @"error": ?GuiError = null,
};

pub const EmitFn = *const fn (ctx: ?*anyopaque, json_payload: []const u8) void;

pub const OpSink = struct {
    emit: EmitFn,
    ctx: ?*anyopaque,

    pub fn sendProgress(self: OpSink, allocator: std.mem.Allocator, op_id: u64, phase: []const u8, line: []const u8) void {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        std.json.Stringify.value(OpProgressMsg{
            .op_id = op_id,
            .phase = phase,
            .line = line,
        }, .{}, &out.writer) catch return;
        self.emit(self.ctx, out.written());
    }

    pub fn sendDoneOk(self: OpSink, allocator: std.mem.Allocator, op_id: u64, exit_code: ?i32) void {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        std.json.Stringify.value(OpDoneMsg{
            .op_id = op_id,
            .ok = true,
            .exit_code = exit_code,
            .@"error" = null,
        }, .{}, &out.writer) catch return;
        self.emit(self.ctx, out.written());
    }

    pub fn sendDoneErr(self: OpSink, allocator: std.mem.Allocator, op_id: u64, exit_code: ?i32, err: GuiError) void {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        std.json.Stringify.value(OpDoneMsg{
            .op_id = op_id,
            .ok = false,
            .exit_code = exit_code,
            .@"error" = err,
        }, .{}, &out.writer) catch return;
        self.emit(self.ctx, out.written());
    }
};

/// Refcounted per-operation cancel flag so background op threads never UAF on drop/exit.
pub const CancelFlag = struct {
    canceled: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(usize) = .init(1),

    pub fn create(allocator: std.mem.Allocator) !*CancelFlag {
        const f = try allocator.create(CancelFlag);
        f.* = .{};
        return f;
    }

    pub fn acquire(self: *CancelFlag) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *CancelFlag, allocator: std.mem.Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            allocator.destroy(self);
        }
    }

    pub fn set(self: *CancelFlag) void {
        self.canceled.store(true, .release);
    }

    pub fn isSet(self: *const CancelFlag) bool {
        return self.canceled.load(.acquire);
    }
};

/// Tracks operation IDs, single-active-op enforcement, and phase-boundary cancel flags.
pub const OpsState = struct {
    allocator: std.mem.Allocator,
    io: Io,
    next_id: std.atomic.Value(u64) = .init(0),
    active_op: std.atomic.Value(u64) = .init(0),
    mutex: Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct {
        op_id: u64,
        flag: *CancelFlag,
    };

    pub fn init(allocator: std.mem.Allocator, io: Io) OpsState {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *OpsState) void {
        self.mutex.lockUncancelable(self.io);
        for (self.entries.items) |e| {
            e.flag.set();
            e.flag.release(self.allocator);
        }
        self.entries.deinit(self.allocator);
        self.active_op.store(0, .release);
        self.mutex.unlock(self.io);
    }

    pub const AllocatedOp = struct {
        op_id: u64,
        flag: *CancelFlag,
    };

    /// Atomically claim the single active-operation slot (returns `null` if another op is live).
    pub fn tryAllocActiveOp(self: *OpsState) !?AllocatedOp {
        if (self.active_op.cmpxchgStrong(0, std.math.maxInt(u64), .acq_rel, .acquire) != null) {
            return null;
        }
        errdefer self.active_op.store(0, .release);
        const res = try self.allocOp();
        self.active_op.store(res.op_id, .release);
        return res;
    }

    pub fn endActiveOp(self: *OpsState, op_id: u64) void {
        _ = self.active_op.cmpxchgStrong(op_id, 0, .acq_rel, .acquire);
    }

    pub fn allocOp(self: *OpsState) !AllocatedOp {
        const op_id = self.next_id.fetchAdd(1, .monotonic) + 1;
        const flag = try CancelFlag.create(self.allocator);
        errdefer flag.release(self.allocator);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.entries.append(self.allocator, .{ .op_id = op_id, .flag = flag });
        flag.acquire(); // caller receives its own ref
        return .{ .op_id = op_id, .flag = flag };
    }

    pub fn cancel(self: *OpsState, op_id: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items) |e| {
            if (e.op_id == op_id) {
                e.flag.set();
                return true;
            }
        }
        return false;
    }

    pub fn drop(self: *OpsState, op_id: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items, 0..) |e, idx| {
            if (e.op_id == op_id) {
                const removed = self.entries.orderedRemove(idx);
                removed.flag.release(self.allocator);
                return;
            }
        }
    }
};

fn containsLower(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Classify a failed operation from its stderr tail into actionable `GuiError` codes.
/// Mirrors `docs/gui-architecture.md` failure matrix 1:1.
pub fn classifyOpFailure(allocator: std.mem.Allocator, exit_code: ?i32, stderr: []const u8) !OwnedGuiError {
    if (containsLower(stderr, "disapproved") or
        containsLower(stderr, "request dismissed") or
        containsLower(stderr, "not authorized"))
    {
        return OwnedGuiError.make(
            allocator,
            "auth_dismissed",
            "authentication was dismissed or failed",
            "policykit denied the request — retry and answer the polkit dialog",
        );
    }
    if (containsLower(stderr, "database is locked") or
        containsLower(stderr, "unable to lock database"))
    {
        return OwnedGuiError.make(
            allocator,
            "db_locked",
            "pacman database is locked",
            "wait for the running pacman to finish, or remove a stale /var/lib/pacman/db.lck",
        );
    }
    if (containsLower(stderr, "failed to synchronize") or
        containsLower(stderr, "failed to download") or
        containsLower(stderr, "temporary failure") or
        containsLower(stderr, "timed out"))
    {
        return OwnedGuiError.make(
            allocator,
            "network_failure",
            "network failure while running the operation",
            "check connectivity / mirror reachability and retry",
        );
    }
    if (containsLower(stderr, "could not satisfy dependencies") or
        containsLower(stderr, "unresolvable package conflicts"))
    {
        return OwnedGuiError.make(
            allocator,
            "unresolvable_deps",
            "dependency resolution failed",
            "install or update the listed dependencies first, then retry",
        );
    }
    if (containsLower(stderr, "target not found") or
        containsLower(stderr, "was not found"))
    {
        return OwnedGuiError.make(
            allocator,
            "package_not_found",
            "package not found in the configured repositories",
            "check the spelling; the repositories you have synced do not carry it",
        );
    }

    const trimmed = std.mem.trim(u8, stderr, " \t\r\n");
    var last_line: []const u8 = "operation failed";
    if (trimmed.len > 0) {
        var it = std.mem.splitScalar(u8, trimmed, '\n');
        while (it.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len > 0) last_line = t;
        }
    }
    const hint: ?[]u8 = if (exit_code) |c|
        try std.fmt.allocPrint(allocator, "exit code {d} — see the operation journal", .{c})
    else
        null;
    defer if (hint) |h| allocator.free(h);
    return OwnedGuiError.make(allocator, "op_failed", last_line, hint);
}

const StreamResult = struct {
    ok: bool,
    exit_code: ?i32,
    stderr_tail: []u8,

    fn deinit(self: *StreamResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stderr_tail);
        self.* = undefined;
    }
};

const PipeReaderCtx = struct {
    allocator: std.mem.Allocator,
    fd: linux.fd_t,
    op_id: u64,
    phase: []const u8,
    sink: OpSink,
    keep_tail: bool,
    tail_lines: std.ArrayList([]u8) = .empty,

    fn run(self: *PipeReaderCtx) void {
        defer _ = linux.close(self.fd);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        var buf: [4096]u8 = undefined;

        while (true) {
            const rc = linux.read(self.fd, &buf, buf.len);
            const e = linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS or rc == 0) break;

            for (buf[0..rc]) |b| {
                if (b == '\r') continue;
                if (b == '\n') {
                    self.flushLine(line.items);
                    line.clearRetainingCapacity();
                } else if (line.items.len < 8192) {
                    line.append(self.allocator, b) catch {};
                }
            }
        }
        if (line.items.len > 0) self.flushLine(line.items);
    }

    fn flushLine(self: *PipeReaderCtx, text: []const u8) void {
        self.sink.sendProgress(self.allocator, self.op_id, self.phase, text);
        if (self.keep_tail) {
            const dup = self.allocator.dupe(u8, text) catch return;
            self.tail_lines.append(self.allocator, dup) catch {
                self.allocator.free(dup);
                return;
            };
            while (self.tail_lines.items.len > 40) {
                self.allocator.free(self.tail_lines.orderedRemove(0));
            }
        }
    }

    fn takeTail(self: *PipeReaderCtx) []u8 {
        var joined: std.ArrayList(u8) = .empty;
        for (self.tail_lines.items, 0..) |l, i| {
            if (i > 0) joined.append(self.allocator, '\n') catch {};
            joined.appendSlice(self.allocator, l) catch {};
            self.allocator.free(l);
        }
        self.tail_lines.deinit(self.allocator);
        return joined.toOwnedSlice(self.allocator) catch &.{};
    }
};

fn spawnStreamedOnce(
    allocator: std.mem.Allocator,
    io: Io,
    argv: []const []const u8,
    cwd_path: ?[]const u8,
    op_id: u64,
    phase: []const u8,
    sink: OpSink,
) !StreamResult {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return error.SpawnFailed;

    const out_fd = child.stdout.?.handle;
    const err_fd = child.stderr.?.handle;
    child.stdout = null;
    child.stderr = null;
    const pid = child.id orelse {
        _ = linux.close(out_fd);
        _ = linux.close(err_fd);
        return error.SpawnFailed;
    };

    var out_ctx: PipeReaderCtx = .{
        .allocator = allocator,
        .fd = out_fd,
        .op_id = op_id,
        .phase = phase,
        .sink = sink,
        .keep_tail = false,
    };
    var err_ctx: PipeReaderCtx = .{
        .allocator = allocator,
        .fd = err_fd,
        .op_id = op_id,
        .phase = phase,
        .sink = sink,
        .keep_tail = true,
    };

    const out_th = std.Thread.spawn(.{}, PipeReaderCtx.run, .{&out_ctx}) catch null;
    if (out_th == null) _ = linux.close(out_fd);
    const err_th = std.Thread.spawn(.{}, PipeReaderCtx.run, .{&err_ctx}) catch null;
    if (err_th == null) _ = linux.close(err_fd);

    var raw_status: i32 = 0;
    while (true) {
        const wrc = linux.waitpid(pid, &raw_status, 0);
        if (linux.errno(wrc) != .INTR) break;
    }
    child.id = null;

    if (out_th) |t| t.join();
    if (err_th) |t| t.join();

    const u: u32 = @bitCast(raw_status);
    const exited = (u & 0x7f) == 0;
    const code: ?i32 = if (exited) @intCast((u >> 8) & 0xff) else null;
    const ok = exited and code != null and code.? == 0;
    const tail = err_ctx.takeTail();
    return .{ .ok = ok, .exit_code = code, .stderr_tail = tail };
}

fn readonlyErr(op: []const u8, buf: []u8) GuiError {
    return .{
        .code = "readonly_mode",
        .message = std.fmt.bufPrint(buf, "refusing {s}: readonly mode is enabled", .{op}) catch "readonly mode is enabled",
        .hint = "set behavior.readonly = false in ~/.config/pakmap/config.toml to allow mutations",
    };
}

fn invalidNameErr(name: []const u8, buf: []u8) GuiError {
    return .{
        .code = "invalid_name",
        .message = std.fmt.bufPrint(buf, "invalid package name: \"{s}\"", .{name}) catch "invalid package name",
        .hint = null,
    };
}

fn canceledErr() GuiError {
    return .{
        .code = "op_canceled",
        .message = "operation canceled before the next phase",
        .hint = "a running transaction is never killed mid-flight, by design",
    };
}

fn pkexecMissingErr() GuiError {
    return .{
        .code = "pkexec_missing",
        .message = "pkexec not found — PolicyKit is required for pacman operations",
        .hint = "install polkit (pacman -S polkit) and run a polkit authentication agent",
    };
}

fn runEscalated(
    allocator: std.mem.Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    cmd_args: []const []const u8,
    op_id: u64,
    phase: []const u8,
    sink: OpSink,
) void {
    if (!process.hasTool(allocator, "pkexec", environ_map)) {
        sink.sendDoneErr(allocator, op_id, null, pkexecMissingErr());
        return;
    }
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    argv.append(allocator, "pkexec") catch {
        sink.sendDoneErr(allocator, op_id, null, .{ .code = "op_failed", .message = "out of memory" });
        return;
    };
    argv.appendSlice(allocator, cmd_args) catch {
        sink.sendDoneErr(allocator, op_id, null, .{ .code = "op_failed", .message = "out of memory" });
        return;
    };
    var res = spawnStreamedOnce(allocator, io, argv.items, null, op_id, phase, sink) catch {
        sink.sendDoneErr(allocator, op_id, null, .{ .code = "op_failed", .message = "failed to spawn pkexec" });
        return;
    };
    defer res.deinit(allocator);
    if (res.ok) {
        sources.invalidateFlatpakMemo(io);
        sink.sendDoneOk(allocator, op_id, res.exit_code);
    } else {
        var ge = classifyOpFailure(allocator, res.exit_code, res.stderr_tail) catch {
            sink.sendDoneErr(allocator, op_id, res.exit_code, .{ .code = "op_failed", .message = "operation failed" });
            return;
        };
        defer ge.deinit(allocator);
        sink.sendDoneErr(allocator, op_id, res.exit_code, ge.view());
    }
}

fn findBuiltPackages(allocator: std.mem.Allocator, io: Io, clone_dir: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    var dir = Io.Dir.openDirAbsolute(io, clone_dir, .{ .iterate = true }) catch return out;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const n = entry.name;
        if (std.mem.endsWith(u8, n, ".pkg.tar.zst") or
            std.mem.endsWith(u8, n, ".pkg.tar.xz") or
            std.mem.endsWith(u8, n, ".pkg.tar.gz"))
        {
            const full = try std.fs.path.join(allocator, &.{ clone_dir, n });
            try out.append(allocator, full);
        }
    }
    return out;
}

/// Execute one operation synchronously on a worker thread, emitting progress lines
/// and exactly one terminal `done` message via `sink`.
pub fn executeOpSync(
    allocator: std.mem.Allocator,
    io: Io,
    cfg: config.Config,
    environ_map: ?*const std.process.Environ.Map,
    op_id: u64,
    req: OpRequest,
    cancel_flag: *const CancelFlag,
    sink: OpSink,
) void {
    var err_buf: [256]u8 = undefined;
    var msg_buf: [256]u8 = undefined;
    const args = req.args orelse OpArgs{};

    if (std.mem.eql(u8, req.kind, "install_repo")) {
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr("install", &err_buf));
        const name = args.name orelse return sink.sendDoneErr(allocator, op_id, null, invalidNameErr("", &err_buf));
        safety_names.validatePackageName(name) catch return sink.sendDoneErr(allocator, op_id, null, invalidNameErr(name, &err_buf));
        sink.sendProgress(allocator, op_id, "prepare", std.fmt.bufPrint(&msg_buf, "installing {s} via pkexec pacman -S --needed --noconfirm", .{name}) catch "installing");
        runEscalated(allocator, io, environ_map, &.{ "pacman", "-S", "--needed", "--noconfirm", "--", name }, op_id, "install", sink);
        return;
    }

    if (std.mem.eql(u8, req.kind, "remove")) {
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr("remove", &err_buf));
        const name = args.name orelse return sink.sendDoneErr(allocator, op_id, null, invalidNameErr("", &err_buf));
        safety_names.validatePackageName(name) catch return sink.sendDoneErr(allocator, op_id, null, invalidNameErr(name, &err_buf));
        sink.sendProgress(allocator, op_id, "prepare", std.fmt.bufPrint(&msg_buf, "removing {s}", .{name}) catch "removing");
        runEscalated(allocator, io, environ_map, &.{ "pacman", "-Rs", "--noconfirm", "--", name }, op_id, "remove", sink);
        return;
    }

    if (std.mem.eql(u8, req.kind, "remove_orphans")) {
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr("remove orphans", &err_buf));
        const model = @import("../model.zig");
        var orphs: std.ArrayList(model.Package) = orphans_mod.listOrphans(allocator, io) catch
            (orphans_mod.listOrphansFallback(allocator, io) catch std.ArrayList(model.Package).empty);
        defer model.deinitPackages(allocator, &orphs);
        if (orphs.items.len == 0) {
            sink.sendProgress(allocator, op_id, "prepare", "no orphans found — nothing to remove");
            return sink.sendDoneOk(allocator, op_id, 0);
        }
        var cmd: std.ArrayList([]const u8) = .empty;
        defer cmd.deinit(allocator);
        cmd.appendSlice(allocator, &.{ "pacman", "-Rns", "--noconfirm", "--" }) catch return;
        for (orphs.items) |p| {
            safety_names.validatePackageName(p.name) catch continue;
            cmd.append(allocator, p.name) catch break;
        }
        if (cmd.items.len <= 4) {
            sink.sendProgress(allocator, op_id, "prepare", "no valid orphan targets to remove");
            return sink.sendDoneOk(allocator, op_id, 0);
        }
        sink.sendProgress(allocator, op_id, "prepare", std.fmt.bufPrint(&msg_buf, "removing {d} orphan(s)", .{cmd.items.len - 4}) catch "removing orphans");
        runEscalated(allocator, io, environ_map, cmd.items, op_id, "remove", sink);
        return;
    }

    if (std.mem.eql(u8, req.kind, "upgrade")) {
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr("upgrade", &err_buf));
        sink.sendProgress(allocator, op_id, "prepare", "full system upgrade: pkexec pacman -Syu --noconfirm");
        runEscalated(allocator, io, environ_map, &.{ "pacman", "-Syu", "--noconfirm" }, op_id, "upgrade", sink);
        return;
    }

    if (std.mem.eql(u8, req.kind, "refresh")) {
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr("refresh", &err_buf));
        sink.sendProgress(allocator, op_id, "prepare", "refreshing sync databases: pkexec pacman -Sy");
        runEscalated(allocator, io, environ_map, &.{ "pacman", "-Sy" }, op_id, "refresh", sink);
        return;
    }

    if (std.mem.eql(u8, req.kind, "clean")) {
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr("clean", &err_buf));
        if (!clean_mod.hasPaccache(allocator, environ_map)) {
            return sink.sendDoneErr(allocator, op_id, null, .{
                .code = "paccache_missing",
                .message = "paccache not found",
                .hint = "install pacman-contrib to clean the package cache",
            });
        }
        if (!process.hasTool(allocator, "pkexec", environ_map)) {
            return sink.sendDoneErr(allocator, op_id, null, pkexecMissingErr());
        }
        const keep: u32 = @max(args.keep orelse cfg.behavior.clean_keep, 1);
        var kbuf: [24]u8 = undefined;
        const kflag = std.fmt.bufPrint(&kbuf, "-k{d}", .{keep}) catch "-k3";
        sink.sendProgress(allocator, op_id, "prepare", std.fmt.bufPrint(&msg_buf, "cleaning cache: pkexec paccache -r {s}", .{kflag}) catch "cleaning cache");
        var res = spawnStreamedOnce(allocator, io, &.{ "pkexec", "paccache", "-r", kflag }, null, op_id, "clean", sink) catch {
            return sink.sendDoneErr(allocator, op_id, null, .{ .code = "op_failed", .message = "failed to spawn pkexec paccache" });
        };
        defer res.deinit(allocator);
        if (!res.ok) {
            var ge = classifyOpFailure(allocator, res.exit_code, res.stderr_tail) catch {
                return sink.sendDoneErr(allocator, op_id, res.exit_code, .{ .code = "op_failed", .message = "clean failed" });
            };
            defer ge.deinit(allocator);
            return sink.sendDoneErr(allocator, op_id, res.exit_code, ge.view());
        }
        if (cfg.behavior.clean_clones_days > 0) {
            sink.sendProgress(allocator, op_id, "clones", std.fmt.bufPrint(&msg_buf, "pruning AUR clone dirs older than {d} days", .{cfg.behavior.clean_clones_days}) catch "pruning clones");
            if (clean_mod.pruneStaleClones(allocator, io, cfg, environ_map)) |pruned| {
                const hb = stats_mod.humanBytes(allocator, pruned.bytes) catch allocator.dupe(u8, "0 B") catch "";
                defer if (hb.len > 0) allocator.free(hb);
                sink.sendProgress(allocator, op_id, "clones", std.fmt.bufPrint(&msg_buf, "pruned {d} clone dirs ({s})", .{ pruned.dirs, hb }) catch "pruned clones");
            } else |_| {
                return sink.sendDoneErr(allocator, op_id, null, .{
                    .code = "clone_prune_failed",
                    .message = "failed to prune stale AUR clone directories",
                    .hint = "check ~/.cache/pakmap permissions — clone dirs are deleted user-scope",
                });
            }
        }
        sink.sendDoneOk(allocator, op_id, res.exit_code);
        return;
    }

    if (std.mem.eql(u8, req.kind, "install_flatpak") or std.mem.eql(u8, req.kind, "remove_flatpak")) {
        const is_inst = std.mem.eql(u8, req.kind, "install_flatpak");
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr(if (is_inst) "flatpak install" else "flatpak remove", &err_buf));
        if (!process.hasTool(allocator, "flatpak", environ_map)) {
            return sink.sendDoneErr(allocator, op_id, null, .{
                .code = "flatpak_missing",
                .message = "flatpak not found",
                .hint = "install the flatpak package, or disable behavior.flatpak_enabled",
            });
        }
        const app_id = args.app_id orelse return sink.sendDoneErr(allocator, op_id, null, invalidNameErr("", &err_buf));
        const valid_id = sources.validateAppId(app_id) catch return sink.sendDoneErr(allocator, op_id, null, invalidNameErr(app_id, &err_buf));
        const verb: []const u8 = if (is_inst) "install" else "remove";
        sink.sendProgress(allocator, op_id, "flatpak", std.fmt.bufPrint(&msg_buf, "flatpak {s} {s} (user scope)", .{ verb, valid_id }) catch "flatpak");
        var res = spawnStreamedOnce(allocator, io, &.{ "flatpak", verb, "--user", "--noninteractive", "--", valid_id }, null, op_id, "flatpak", sink) catch {
            return sink.sendDoneErr(allocator, op_id, null, .{ .code = "op_failed", .message = "failed to spawn flatpak" });
        };
        defer res.deinit(allocator);
        if (res.ok) {
            sources.invalidateFlatpakMemo(io);
            sources.invalidateFlatpakListMemo(io);
            sink.sendDoneOk(allocator, op_id, res.exit_code);
        } else {
            var ge = classifyOpFailure(allocator, res.exit_code, res.stderr_tail) catch {
                return sink.sendDoneErr(allocator, op_id, res.exit_code, .{ .code = "op_failed", .message = "flatpak failed" });
            };
            defer ge.deinit(allocator);
            sink.sendDoneErr(allocator, op_id, res.exit_code, ge.view());
        }
        return;
    }

    if (std.mem.eql(u8, req.kind, "install_aur")) {
        if (cfg.isReadonly()) return sink.sendDoneErr(allocator, op_id, null, readonlyErr("AUR install", &err_buf));
        const name = args.name orelse return sink.sendDoneErr(allocator, op_id, null, invalidNameErr("", &err_buf));
        safety_names.validatePackageName(name) catch return sink.sendDoneErr(allocator, op_id, null, invalidNameErr(name, &err_buf));

        // Phase 1: clone / pull
        if (cancel_flag.isSet()) return sink.sendDoneErr(allocator, op_id, null, canceledErr());
        const base = diff_mod.cacheBase(allocator, cfg.behavior.cache_dir, environ_map) catch {
            return sink.sendDoneErr(allocator, op_id, null, .{
                .code = "aur_clone_failed",
                .message = "could not resolve cache directory for AUR clone",
                .hint = "set behavior.cache_dir in ~/.config/pakmap/config.toml",
            });
        };
        defer allocator.free(base);
        safety_fs.createPrivateDir(allocator, base) catch {};
        const clone_dir = (diff_mod.cloneDirFor(allocator, base, name) catch null) orelse {
            return sink.sendDoneErr(allocator, op_id, null, .{ .code = "aur_clone_failed", .message = "invalid AUR clone directory" });
        };
        defer allocator.free(clone_dir);

        sink.sendProgress(allocator, op_id, "clone", std.fmt.bufPrint(&msg_buf, "preparing clone of {s}", .{name}) catch "cloning");
        safety_fs.ensurePrivateDirIfExists(allocator, clone_dir) catch {
            return sink.sendDoneErr(allocator, op_id, null, .{
                .code = "aur_clone_failed",
                .message = "clone dir rejected (not a private owned directory)",
                .hint = "check behavior.cache_dir permissions",
            });
        };

        const git_dir = std.fs.path.join(allocator, &.{ clone_dir, ".git" }) catch return;
        defer allocator.free(git_dir);
        const has_git = blk: {
            const gz = allocator.dupeSentinel(u8, git_dir, 0) catch break :blk false;
            defer allocator.free(gz);
            var st: linux.Statx = std.mem.zeroes(linux.Statx);
            break :blk linux.errno(linux.statx(linux.AT.FDCWD, gz.ptr, 0, .{ .TYPE = true }, &st)) == .SUCCESS;
        };

        const clone_ok = if (has_git) blk: {
            const st = process.statusNullBounded(io, &.{ "git", "-c", "protocol.file.allow=never", "-C", clone_dir, "pull", "--ff-only" }, process.clone_timeout_ms);
            break :blk if (st) |s| s.success() else false;
        } else blk: {
            const url = std.fmt.allocPrint(allocator, "https://aur.archlinux.org/{s}.git", .{name}) catch break :blk false;
            defer allocator.free(url);
            const st = process.statusNullBounded(io, &.{ "git", "-c", "protocol.file.allow=never", "clone", "--", url, clone_dir }, process.clone_timeout_ms);
            break :blk if (st) |s| s.success() else false;
        };
        if (!clone_ok) {
            return sink.sendDoneErr(allocator, op_id, null, .{
                .code = "aur_clone_failed",
                .message = std.fmt.bufPrint(&msg_buf, "git clone/pull failed for '{s}'", .{name}) catch "git clone/pull failed",
                .hint = "check connectivity to aur.archlinux.org and retry",
            });
        }

        // Remove any stale `.pkg.tar.*` artifacts left over from earlier builds so
        // `pacman -U` only installs packages produced by THIS build.
        if (findBuiltPackages(allocator, io, clone_dir)) |stale_val| {
            var stale = stale_val;
            defer {
                for (stale.items) |p| allocator.free(p);
                stale.deinit(allocator);
            }
            for (stale.items) |old_pkg| {
                const pz = allocator.dupeSentinel(u8, old_pkg, 0) catch continue;
                defer allocator.free(pz);
                _ = linux.unlink(pz.ptr);
            }
        } else |_| {}

        // Phase 2: unprivileged makepkg
        if (cancel_flag.isSet()) return sink.sendDoneErr(allocator, op_id, null, canceledErr());
        sink.sendProgress(allocator, op_id, "build", "makepkg -srf --noconfirm (unprivileged)");
        var build = spawnStreamedOnce(allocator, io, &.{ "makepkg", "-srf", "--noconfirm" }, clone_dir, op_id, "build", sink) catch {
            return sink.sendDoneErr(allocator, op_id, null, .{ .code = "op_failed", .message = "failed to spawn makepkg" });
        };
        defer build.deinit(allocator);
        if (!build.ok) {
            var ge = classifyOpFailure(allocator, build.exit_code, build.stderr_tail) catch {
                return sink.sendDoneErr(allocator, op_id, build.exit_code, .{ .code = "op_failed", .message = "makepkg failed" });
            };
            defer ge.deinit(allocator);
            return sink.sendDoneErr(allocator, op_id, build.exit_code, ge.view());
        }

        var built = findBuiltPackages(allocator, io, clone_dir) catch {
            return sink.sendDoneErr(allocator, op_id, null, .{ .code = "aur_build_empty", .message = "makepkg produced no package file" });
        };
        defer {
            for (built.items) |p| allocator.free(p);
            built.deinit(allocator);
        }
        if (built.items.len == 0) {
            return sink.sendDoneErr(allocator, op_id, null, .{
                .code = "aur_build_empty",
                .message = "makepkg produced no package file",
                .hint = "read the build journal — bad checksums and failing PKGBUILDs are common",
            });
        }

        // Phase 3: escalated pacman -U
        if (cancel_flag.isSet()) return sink.sendDoneErr(allocator, op_id, null, canceledErr());
        var ucmd: std.ArrayList([]const u8) = .empty;
        defer ucmd.deinit(allocator);
        ucmd.appendSlice(allocator, &.{ "pacman", "-U", "--noconfirm", "--" }) catch return;
        for (built.items) |p| ucmd.append(allocator, p) catch return;
        sink.sendProgress(allocator, op_id, "install", "installing built package(s) via pkexec pacman -U --noconfirm");
        runEscalated(allocator, io, environ_map, ucmd.items, op_id, "install", sink);
        return;
    }

    sink.sendDoneErr(allocator, op_id, null, .{
        .code = "unknown_op",
        .message = "unsupported operation kind",
    });
}

test "gui.ops: classifyOpFailure covers all 6 documented failure classes" {
    const gpa = std.testing.allocator;

    var e1 = try classifyOpFailure(gpa, 126, "Error executing command as another user: Request dismissed");
    defer e1.deinit(gpa);
    try std.testing.expectEqualStrings("auth_dismissed", e1.code);

    var e2 = try classifyOpFailure(gpa, 1, "error: unable to lock database");
    defer e2.deinit(gpa);
    try std.testing.expectEqualStrings("db_locked", e2.code);

    var e3 = try classifyOpFailure(gpa, 1, "error: failed to synchronize all databases");
    defer e3.deinit(gpa);
    try std.testing.expectEqualStrings("network_failure", e3.code);

    var e4 = try classifyOpFailure(gpa, 1, "error: could not satisfy dependencies");
    defer e4.deinit(gpa);
    try std.testing.expectEqualStrings("unresolvable_deps", e4.code);

    var e5 = try classifyOpFailure(gpa, 1, "error: target not found: bogus-pkg");
    defer e5.deinit(gpa);
    try std.testing.expectEqualStrings("package_not_found", e5.code);

    var e6 = try classifyOpFailure(gpa, 42, "something odd happened");
    defer e6.deinit(gpa);
    try std.testing.expectEqualStrings("op_failed", e6.code);
    try std.testing.expectEqualStrings("something odd happened", e6.message);
}

test "gui.ops: OpsState single-active-op lock & alloc/cancel/drop lifecycle leaks 0 bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var st = OpsState.init(gpa, io);
    defer st.deinit();

    const a = (try st.tryAllocActiveOp()) orelse return error.ExpectedOp;
    defer a.flag.release(gpa);
    // Second concurrent mutating op MUST be refused until the first ends.
    try std.testing.expect((try st.tryAllocActiveOp()) == null);
    try std.testing.expect(!a.flag.isSet());
    try std.testing.expect(st.cancel(a.op_id));
    try std.testing.expect(a.flag.isSet());
    try std.testing.expect(!st.cancel(9999));
    st.endActiveOp(a.op_id);
    st.drop(a.op_id);
    try std.testing.expect(!st.cancel(a.op_id));

    // After release, a new operation succeeds cleanly.
    const b = (try st.tryAllocActiveOp()) orelse return error.ExpectedSecondOp;
    defer b.flag.release(gpa);
    st.endActiveOp(b.op_id);
    st.drop(b.op_id);
}
