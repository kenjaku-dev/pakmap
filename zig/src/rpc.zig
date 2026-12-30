//! Headless NDJSON RPC server (`pakmap --rpc`) over stdin/stdout for GUI & tool integration.
//! Delegates all 23 GUI/RPC methods to `gui/service.zig`, streaming `search_stage` and
//! `op_message` events on stdout as NDJSON lines alongside request responses.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const config = @import("config.zig");
const service = @import("gui/service.zig");

const RpcRequest = struct {
    id: ?u64 = null,
    method: []const u8,
    params: ?service.RpcParams = null,
};

fn writeRawStdout(data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.write(linux.STDOUT_FILENO, data.ptr + off, data.len - off);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return error.BrokenPipe;
        off += rc;
    }
}

fn writeJsonLine(allocator: std.mem.Allocator, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    try out.writer.writeByte('\n');
    try writeRawStdout(out.written());
}

fn sendError(allocator: std.mem.Allocator, id: ?u64, code: []const u8, message: []const u8) !void {
    try writeJsonLine(allocator, .{
        .id = id,
        .ok = false,
        .@"error" = .{ .code = code, .message = message },
    });
}

fn readLineAlloc(allocator: std.mem.Allocator, max_bytes: usize) !?[]u8 {
    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(allocator);

    var b: [1]u8 = undefined;
    while (true) {
        const rc = linux.read(linux.STDIN_FILENO, &b, 1);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return error.ReadFailed;
        if (rc == 0) {
            if (line.items.len == 0) return null;
            break;
        }
        if (b[0] == '\n') break;
        if (b[0] == '\r') continue;
        if (line.items.len >= max_bytes) return error.LineTooLong;
        try line.append(allocator, b[0]);
    }
    return try line.toOwnedSlice(allocator);
}

const StdoutSinkCtx = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    req_id: std.atomic.Value(u64) = .init(0),
    has_req_id: std.atomic.Value(bool) = .init(false),

    fn emit(raw_ctx: ?*anyopaque, event_name: []const u8, payload_json: []const u8) void {
        const self: *StdoutSinkCtx = @ptrCast(@alignCast(raw_ctx.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Merge `id` + `event` with `payload_json` (which starts with `{`)
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        out.appendSlice(self.allocator, "{\"id\":") catch return;
        if (self.has_req_id.load(.acquire)) {
            const id_s = std.fmt.allocPrint(self.allocator, "{d}", .{self.req_id.load(.acquire)}) catch return;
            defer self.allocator.free(id_s);
            out.appendSlice(self.allocator, id_s) catch return;
        } else {
            out.appendSlice(self.allocator, "null") catch return;
        }
        out.appendSlice(self.allocator, ",\"event\":\"") catch return;
        out.appendSlice(self.allocator, event_name) catch return;
        out.appendSlice(self.allocator, "\",") catch return;
        if (payload_json.len >= 2 and payload_json[0] == '{') {
            out.appendSlice(self.allocator, payload_json[1..]) catch return;
        } else {
            out.appendSlice(self.allocator, "\"data\":null}") catch return;
        }
        out.append(self.allocator, '\n') catch return;
        writeRawStdout(out.items) catch {};
    }
};

fn writeEnvelopeWithId(allocator: std.mem.Allocator, io: Io, sink: *StdoutSinkCtx, id: ?u64, envelope_json: []const u8) !void {
    sink.mutex.lockUncancelable(io);
    defer sink.mutex.unlock(io);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"id\":");
    if (id) |v| {
        const id_s = try std.fmt.allocPrint(allocator, "{d}", .{v});
        defer allocator.free(id_s);
        try out.appendSlice(allocator, id_s);
    } else {
        try out.appendSlice(allocator, "null");
    }
    try out.append(allocator, ',');
    if (envelope_json.len >= 2 and envelope_json[0] == '{') {
        try out.appendSlice(allocator, envelope_json[1..]);
    } else {
        try out.appendSlice(allocator, "\"ok\":false}");
    }
    try out.append(allocator, '\n');
    try writeRawStdout(out.items);
}

pub fn runServer(
    allocator: std.mem.Allocator,
    io: Io,
    _: config.Config,
    cli_cfg: ?[]const u8,
    environ_map: *const std.process.Environ.Map,
) !void {
    var state = try service.GuiState.init(allocator, io, cli_cfg, environ_map, false);
    defer state.deinit();

    var sink_ctx: StdoutSinkCtx = .{ .allocator = allocator, .io = io };
    const emitter: service.EventEmitter = .{ .emit = StdoutSinkCtx.emit, .ctx = &sink_ctx };

    while (true) {
        const line = (readLineAlloc(allocator, 512 * 1024) catch |e| {
            sendError(allocator, null, "io", @errorName(e)) catch {};
            break;
        }) orelse break;
        defer allocator.free(line);

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0) continue;

        const parsed = std.json.parseFromSlice(RpcRequest, allocator, trimmed, .{ .ignore_unknown_fields = true }) catch {
            sendError(allocator, null, "invalid-json", "malformed JSON request") catch {};
            continue;
        };
        defer parsed.deinit();
        const req = parsed.value;
        const p = req.params orelse service.RpcParams{};

        if (std.mem.eql(u8, req.method, "shutdown")) {
            writeJsonLine(allocator, .{ .id = req.id, .ok = true, .result = .{ .bye = true } }) catch {};
            break;
        }

        if (req.id) |rid| {
            sink_ctx.req_id.store(rid, .release);
            sink_ctx.has_req_id.store(true, .release);
        } else {
            sink_ctx.has_req_id.store(false, .release);
        }

        const resp_json = service.dispatch(allocator, &state, req.method, p, emitter) catch |e| {
            sendError(allocator, req.id, "internal", @errorName(e)) catch {};
            continue;
        };
        defer allocator.free(resp_json);
        try writeEnvelopeWithId(allocator, io, &sink_ctx, req.id, resp_json);
    }
}

test "RpcRequest JSON parses cleanly" {
    const gpa = std.testing.allocator;
    const p = try std.json.parseFromSlice(RpcRequest, gpa, "{\"id\":7,\"method\":\"search\",\"params\":{\"query\":\"firefox\",\"limit\":10}}", .{});
    defer p.deinit();
    try std.testing.expectEqual(@as(u64, 7), p.value.id.?);
    try std.testing.expectEqualStrings("search", p.value.method);
    try std.testing.expectEqualStrings("firefox", p.value.params.?.query.?);
    try std.testing.expectEqual(@as(usize, 10), p.value.params.?.limit.?);
}

test {
    _ = service;
    _ = service.ops;
}
