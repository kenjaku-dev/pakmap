//! Deep, bounded, thread-safe in-memory response cache for `pakmap-gui` (`GuiState`).
//! Caches pre-serialized JSON slices for:
//!   - search leg payloads (32 entries, 120s TTL)
//!   - package_info envelopes (64 entries, 300s TTL)
//!   - get_updates envelope (single slot, 300s TTL; bypassed by `force: true`)
//!   - get_stats envelope (single slot, 60s TTL)
//! All entries are cleared atomically by `invalidateAll()` after mutating ops or settings writes.
const std = @import("std");
const Io = std.Io;

const BoundedSlot = struct {
    key: []u8,
    value: []u8,
    stored_at_ns: i128,

    fn deinit(self: *BoundedSlot, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
        allocator.free(self.value);
    }
};

fn BoundedMap(comptime max_entries: usize, comptime ttl_secs: i128) type {
    return struct {
        const Self = @This();
        const ttl_ns: i128 = ttl_secs * std.time.ns_per_s;

        entries: std.ArrayList(BoundedSlot) = .empty,

        fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (self.entries.items) |*e| e.deinit(allocator);
            self.entries.deinit(allocator);
        }

        fn clear(self: *Self, allocator: std.mem.Allocator) void {
            for (self.entries.items) |*e| e.deinit(allocator);
            self.entries.clearRetainingCapacity();
        }

        fn get(self: *Self, allocator: std.mem.Allocator, key: []const u8, now_ns: i128) !?[]u8 {
            var i: usize = 0;
            while (i < self.entries.items.len) {
                const e = &self.entries.items[i];
                if (now_ns - e.stored_at_ns >= ttl_ns) {
                    var dropped = self.entries.orderedRemove(i);
                    dropped.deinit(allocator);
                    continue;
                }
                if (std.mem.eql(u8, e.key, key)) {
                    // Promote to most-recently-used (back of list)
                    const copy = try allocator.dupe(u8, e.value);
                    const hit = self.entries.orderedRemove(i);
                    self.entries.appendAssumeCapacity(hit);
                    return copy;
                }
                i += 1;
            }
            return null;
        }

        fn put(self: *Self, allocator: std.mem.Allocator, key: []const u8, value: []const u8, now_ns: i128) !void {
            // Update in-place if key already exists
            for (self.entries.items, 0..) |*e, idx| {
                if (std.mem.eql(u8, e.key, key)) {
                    const new_val = try allocator.dupe(u8, value);
                    allocator.free(e.value);
                    e.value = new_val;
                    e.stored_at_ns = now_ns;
                    const moved = self.entries.orderedRemove(idx);
                    self.entries.appendAssumeCapacity(moved);
                    return;
                }
            }
            if (self.entries.items.len >= max_entries) {
                var oldest = self.entries.orderedRemove(0);
                oldest.deinit(allocator);
            }
            const kdup = try allocator.dupe(u8, key);
            errdefer allocator.free(kdup);
            const vdup = try allocator.dupe(u8, value);
            errdefer allocator.free(vdup);
            try self.entries.append(allocator, .{
                .key = kdup,
                .value = vdup,
                .stored_at_ns = now_ns,
            });
        }
    };
}

const SingleSlot = struct {
    value: ?[]u8 = null,
    stored_at_ns: i128 = 0,

    fn deinit(self: *SingleSlot, allocator: std.mem.Allocator) void {
        if (self.value) |v| allocator.free(v);
        self.value = null;
        self.stored_at_ns = 0;
    }

    fn get(self: *SingleSlot, allocator: std.mem.Allocator, now_ns: i128, ttl_ns: i128) !?[]u8 {
        const v = self.value orelse return null;
        if (now_ns - self.stored_at_ns >= ttl_ns) {
            allocator.free(v);
            self.value = null;
            self.stored_at_ns = 0;
            return null;
        }
        return try allocator.dupe(u8, v);
    }

    fn put(self: *SingleSlot, allocator: std.mem.Allocator, value: []const u8, now_ns: i128) !void {
        const vdup = try allocator.dupe(u8, value);
        if (self.value) |old| allocator.free(old);
        self.value = vdup;
        self.stored_at_ns = now_ns;
    }
};

pub const GuiCache = struct {
    allocator: std.mem.Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    search_legs: BoundedMap(32, 120) = .{},
    pkg_info: BoundedMap(64, 300) = .{},
    updates: SingleSlot = .{},
    stats: SingleSlot = .{},

    const updates_ttl_ns: i128 = 300 * std.time.ns_per_s;
    const stats_ttl_ns: i128 = 60 * std.time.ns_per_s;

    pub fn init(allocator: std.mem.Allocator, io: Io) GuiCache {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *GuiCache) void {
        self.search_legs.deinit(self.allocator);
        self.pkg_info.deinit(self.allocator);
        self.updates.deinit(self.allocator);
        self.stats.deinit(self.allocator);
    }

    fn nowNs(self: *const GuiCache) i128 {
        return Io.Clock.awake.now(self.io).nanoseconds;
    }

    pub fn getSearchLeg(self: *GuiCache, allocator: std.mem.Allocator, key: []const u8) ?[]u8 {
        return self.getSearchLegAt(allocator, key, self.nowNs());
    }

    pub fn getSearchLegAt(self: *GuiCache, allocator: std.mem.Allocator, key: []const u8, now_ns: i128) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.search_legs.get(allocator, key, now_ns) catch null;
    }

    pub fn putSearchLeg(self: *GuiCache, key: []const u8, packages_json: []const u8) void {
        self.putSearchLegAt(key, packages_json, self.nowNs());
    }

    pub fn putSearchLegAt(self: *GuiCache, key: []const u8, packages_json: []const u8, now_ns: i128) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_legs.put(self.allocator, key, packages_json, now_ns) catch {};
    }

    pub fn getPkgInfo(self: *GuiCache, allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
        return self.getPkgInfoAt(allocator, name, self.nowNs());
    }

    pub fn getPkgInfoAt(self: *GuiCache, allocator: std.mem.Allocator, name: []const u8, now_ns: i128) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.pkg_info.get(allocator, name, now_ns) catch null;
    }

    pub fn putPkgInfo(self: *GuiCache, name: []const u8, envelope_json: []const u8) void {
        self.putPkgInfoAt(name, envelope_json, self.nowNs());
    }

    pub fn putPkgInfoAt(self: *GuiCache, name: []const u8, envelope_json: []const u8, now_ns: i128) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.pkg_info.put(self.allocator, name, envelope_json, now_ns) catch {};
    }

    pub fn getUpdates(self: *GuiCache, allocator: std.mem.Allocator) ?[]u8 {
        return self.getUpdatesAt(allocator, self.nowNs());
    }

    pub fn getUpdatesAt(self: *GuiCache, allocator: std.mem.Allocator, now_ns: i128) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.updates.get(allocator, now_ns, updates_ttl_ns) catch null;
    }

    pub fn putUpdates(self: *GuiCache, envelope_json: []const u8) void {
        self.putUpdatesAt(envelope_json, self.nowNs());
    }

    pub fn putUpdatesAt(self: *GuiCache, envelope_json: []const u8, now_ns: i128) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.updates.put(self.allocator, envelope_json, now_ns) catch {};
    }

    pub fn getStats(self: *GuiCache, allocator: std.mem.Allocator) ?[]u8 {
        return self.getStatsAt(allocator, self.nowNs());
    }

    pub fn getStatsAt(self: *GuiCache, allocator: std.mem.Allocator, now_ns: i128) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.stats.get(allocator, now_ns, stats_ttl_ns) catch null;
    }

    pub fn putStats(self: *GuiCache, envelope_json: []const u8) void {
        self.putStatsAt(envelope_json, self.nowNs());
    }

    pub fn putStatsAt(self: *GuiCache, envelope_json: []const u8, now_ns: i128) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stats.put(self.allocator, envelope_json, now_ns) catch {};
    }

    pub fn invalidateUpdatesAndStats(self: *GuiCache) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.updates.deinit(self.allocator);
        self.stats.deinit(self.allocator);
    }

    pub fn invalidateAll(self: *GuiCache) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_legs.clear(self.allocator);
        self.pkg_info.clear(self.allocator);
        self.updates.deinit(self.allocator);
        self.stats.deinit(self.allocator);
    }
};

test "gui.cache: LRU hit/eviction, TTL expiry, and invalidateAll with zero leaks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var cache = GuiCache.init(gpa, io);
    defer cache.deinit();

    const t0: i128 = 1_000 * std.time.ns_per_s;
    cache.putSearchLegAt("repo|firefox|50|0", "[{\"name\":\"firefox\"}]", t0);
    const hit = cache.getSearchLegAt(gpa, "repo|firefox|50|0", t0 + 10 * std.time.ns_per_s);
    try std.testing.expect(hit != null);
    defer gpa.free(hit.?);
    try std.testing.expectEqualStrings("[{\"name\":\"firefox\"}]", hit.?);

    // Past 120s TTL -> miss
    const expired = cache.getSearchLegAt(gpa, "repo|firefox|50|0", t0 + 121 * std.time.ns_per_s);
    try std.testing.expect(expired == null);

    // Eviction beyond 32 entries
    var i: usize = 0;
    while (i < 40) : (i += 1) {
        var buf: [32]u8 = undefined;
        const k = try std.fmt.bufPrint(&buf, "k-{d}", .{i});
        cache.putSearchLegAt(k, "[]", t0);
    }
    try std.testing.expect(cache.getSearchLegAt(gpa, "k-0", t0) == null);
    const newest = cache.getSearchLegAt(gpa, "k-39", t0);
    try std.testing.expect(newest != null);
    gpa.free(newest.?);

    // Updates & stats slots + invalidateAll
    cache.putUpdatesAt("{\"ok\":true}", t0);
    cache.putStatsAt("{\"ok\":true}", t0);
    cache.putPkgInfoAt("firefox", "{\"ok\":true}", t0);
    cache.invalidateAll();
    try std.testing.expect(cache.getUpdatesAt(gpa, t0) == null);
    try std.testing.expect(cache.getStatsAt(gpa, t0) == null);
    try std.testing.expect(cache.getPkgInfoAt(gpa, "firefox", t0) == null);
}
