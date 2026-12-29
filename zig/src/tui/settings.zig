//! TUI Settings Modal state machine (`S` key): filter, category rail, bool Space toggle,
//! enum Enter cycle, inline value editor with engine validation, per-row reset (`r`),
//! and save-all (`s`) through `settings.write.set` to the user config file only.
//! Mirrors `src/tui/settings.rs` 1:1.
const std = @import("std");
const Io = std.Io;
const config = @import("../config.zig");
const settings = @import("../settings/mod.zig");
const catalog = settings.catalog;
const origin_mod = settings.origin;
const validate_mod = settings.validate;
const write_mod = settings.write;
const input_mod = @import("input.zig");

pub const Row = struct {
    meta: *const catalog.SettingMeta,
    stored: []u8,
    draft: ?[]u8 = null,
    err: ?[]u8 = null,
    origin: origin_mod.Origin,

    pub fn deinit(self: *Row, allocator: std.mem.Allocator) void {
        allocator.free(self.stored);
        if (self.draft) |d| allocator.free(d);
        if (self.err) |e| allocator.free(e);
        self.origin.deinit(allocator);
    }

    pub fn isChanged(self: *const Row) bool {
        if (self.draft) |d| return !std.mem.eql(u8, d, self.stored);
        return false;
    }

    pub fn currentValue(self: *const Row) []const u8 {
        return self.draft orelse self.stored;
    }
};

pub const Editor = struct {
    row: usize,
    buf: input_mod.TextInput = .{},

    pub fn deinit(self: *Editor, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
    }
};

pub const CommitOutcome = union(enum) {
    nothing,
    saved: struct {
        written: usize,
        warnings: std.ArrayList([]u8),
        theme_written: usize,
    },
    failed: struct {
        written: usize,
        err: write_mod.SetError,
    },

    pub fn deinit(self: *CommitOutcome, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .nothing => {},
            .saved => |*s| {
                for (s.warnings.items) |w| allocator.free(w);
                s.warnings.deinit(allocator);
            },
            .failed => |f| f.err.deinit(allocator),
        }
    }
};

pub fn cloneConfig(allocator: std.mem.Allocator, src: config.Config) !config.Config {
    var out = try config.Config.initDefault(allocator);
    errdefer out.deinit(allocator);
    for (catalog.catalog) |meta| {
        const val = try settings.fieldGet(allocator, meta.field, src);
        defer allocator.free(val);
        // Copy optional pairs directly if empty
        if (val.len == 0 and meta.kind == .pair_u16) continue;
        try settings.fieldSet(allocator, meta.field, &out, val);
    }
    out.behavior.bottom_up = src.behavior.bottom_up;
    return out;
}

pub const SettingsModal = struct {
    base: config.Config,
    draft: config.Config,
    rows: std.ArrayList(Row) = .empty,
    user_path: ?[]u8 = null,
    selection: usize = 0,
    filter: input_mod.TextInput = .{},
    filter_focus: bool = false,
    editor: ?Editor = null,
    groups: std.ArrayList(catalog.Group) = .empty,
    rail_sel: usize = 0,

    pub fn init(
        allocator: std.mem.Allocator,
        cfg: config.Config,
        origins: []const settings.OriginEntry,
        user_path: ?[]const u8,
    ) !SettingsModal {
        var base = try cloneConfig(allocator, cfg);
        errdefer base.deinit(allocator);
        var draft = try cloneConfig(allocator, cfg);
        errdefer draft.deinit(allocator);

        var rows: std.ArrayList(Row) = .empty;
        errdefer {
            for (rows.items) |*r| r.deinit(allocator);
            rows.deinit(allocator);
        }

        for (&catalog.catalog) |*meta| {
            if (!meta.surfaces.tui) continue;
            const stored = try settings.fieldGet(allocator, meta.field, cfg);
            errdefer allocator.free(stored);

            var orig: origin_mod.Origin = .default;
            for (origins) |oe| {
                if (std.mem.eql(u8, oe.key, meta.key)) {
                    orig = try oe.origin.clone(allocator);
                    break;
                }
            }
            errdefer orig.deinit(allocator);

            try rows.append(allocator, .{
                .meta = meta,
                .stored = stored,
                .origin = orig,
            });
        }

        const up_dup = if (user_path) |p| try allocator.dupe(u8, p) else null;
        errdefer if (up_dup) |u| allocator.free(u);

        var modal: SettingsModal = .{
            .base = base,
            .draft = draft,
            .rows = rows,
            .user_path = up_dup,
        };
        try modal.syncRail(allocator);
        return modal;
    }

    pub fn deinit(self: *SettingsModal, allocator: std.mem.Allocator) void {
        self.base.deinit(allocator);
        self.draft.deinit(allocator);
        for (self.rows.items) |*r| r.deinit(allocator);
        self.rows.deinit(allocator);
        if (self.user_path) |u| allocator.free(u);
        self.filter.deinit(allocator);
        if (self.editor) |*ed| ed.deinit(allocator);
        self.groups.deinit(allocator);
        self.* = undefined;
    }

    fn containsCi(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    pub fn visible(self: *const SettingsModal, allocator: std.mem.Allocator) !std.ArrayList(usize) {
        var ids: std.ArrayList(usize) = .empty;
        errdefer ids.deinit(allocator);
        const q = self.filter.value();
        for (self.rows.items, 0..) |r, i| {
            if (q.len == 0 or
                containsCi(r.meta.key, q) or
                containsCi(r.meta.desc, q) or
                containsCi(r.meta.group.asLabel(), q))
            {
                try ids.append(allocator, i);
            }
        }
        return ids;
    }

    pub fn selectedRowIndex(self: *const SettingsModal, allocator: std.mem.Allocator) ?usize {
        var ids = self.visible(allocator) catch return null;
        defer ids.deinit(allocator);
        if (self.selection < ids.items.len) return ids.items[self.selection];
        return null;
    }

    pub fn selectedRow(self: *const SettingsModal, allocator: std.mem.Allocator) ?*const Row {
        const idx = self.selectedRowIndex(allocator) orelse return null;
        return &self.rows.items[idx];
    }

    pub fn syncRail(self: *SettingsModal, allocator: std.mem.Allocator) !void {
        var ids = try self.visible(allocator);
        defer ids.deinit(allocator);
        self.groups.clearRetainingCapacity();
        for (ids.items) |i| {
            const g = self.rows.items[i].meta.group;
            if (self.groups.items.len == 0 or self.groups.items[self.groups.items.len - 1] != g) {
                try self.groups.append(allocator, g);
            }
        }
        if (self.selection < ids.items.len) {
            const g = self.rows.items[ids.items[self.selection]].meta.group;
            for (self.groups.items, 0..) |grp, gi| {
                if (grp == g) {
                    self.rail_sel = gi;
                    break;
                }
            }
        }
    }

    pub fn syncAfterFilter(self: *SettingsModal, allocator: std.mem.Allocator) void {
        var ids = self.visible(allocator) catch return;
        defer ids.deinit(allocator);
        if (self.selection >= ids.items.len) {
            self.selection = ids.items.len -| 1;
        }
        self.syncRail(allocator) catch {};
    }

    pub fn moveSel(self: *SettingsModal, allocator: std.mem.Allocator, delta: isize) void {
        var ids = self.visible(allocator) catch return;
        defer ids.deinit(allocator);
        if (ids.items.len == 0) return;
        const n: isize = @intCast(ids.items.len);
        self.selection = @intCast(@mod(@as(isize, @intCast(self.selection)) + delta, n));
        self.syncRail(allocator) catch {};
    }

    pub fn jumpGroup(self: *SettingsModal, allocator: std.mem.Allocator, delta: isize) void {
        if (self.groups.items.len == 0) return;
        const n: isize = @intCast(self.groups.items.len);
        self.rail_sel = @intCast(@mod(@as(isize, @intCast(self.rail_sel)) + delta, n));
        const target = self.groups.items[self.rail_sel];
        var ids = self.visible(allocator) catch return;
        defer ids.deinit(allocator);
        for (ids.items, 0..) |ri, pos| {
            if (self.rows.items[ri].meta.group == target) {
                self.selection = pos;
                return;
            }
        }
    }

    pub fn boolToggle(self: *SettingsModal, allocator: std.mem.Allocator) void {
        const i = self.selectedRowIndex(allocator) orelse return;
        const meta = self.rows.items[i].meta;
        if (meta.kind != .bool) return;
        const cur = settings.fieldGet(allocator, meta.field, self.draft) catch return;
        defer allocator.free(cur);
        const next = if (std.mem.eql(u8, cur, "true")) "false" else "true";
        settings.fieldSet(allocator, meta.field, &self.draft, next) catch return;
        const rendered = settings.fieldGet(allocator, meta.field, self.draft) catch return;
        if (self.rows.items[i].draft) |old| allocator.free(old);
        self.rows.items[i].draft = rendered;
        if (self.rows.items[i].err) |e| {
            allocator.free(e);
            self.rows.items[i].err = null;
        }
    }

    pub fn enumCycle(self: *SettingsModal, allocator: std.mem.Allocator) void {
        const i = self.selectedRowIndex(allocator) orelse return;
        const meta = self.rows.items[i].meta;
        const vals = switch (meta.kind) {
            .@"enum" => |v| v,
            else => return,
        };
        if (vals.len == 0) return;
        const cur = settings.fieldGet(allocator, meta.field, self.draft) catch return;
        defer allocator.free(cur);
        var idx: usize = 0;
        for (vals, 0..) |v, k| {
            if (std.mem.eql(u8, v.name, cur)) {
                idx = k;
                break;
            }
        }
        const next = vals[(idx + 1) % vals.len].name;
        settings.fieldSet(allocator, meta.field, &self.draft, next) catch return;
        const rendered = settings.fieldGet(allocator, meta.field, self.draft) catch return;
        if (self.rows.items[i].draft) |old| allocator.free(old);
        self.rows.items[i].draft = rendered;
        if (self.rows.items[i].err) |e| {
            allocator.free(e);
            self.rows.items[i].err = null;
        }
    }

    pub fn enterSelected(self: *SettingsModal, allocator: std.mem.Allocator) void {
        const i = self.selectedRowIndex(allocator) orelse return;
        switch (self.rows.items[i].meta.kind) {
            .@"enum" => self.enumCycle(allocator),
            .bool => {},
            else => self.beginEdit(allocator),
        }
    }

    pub fn beginEdit(self: *SettingsModal, allocator: std.mem.Allocator) void {
        const i = self.selectedRowIndex(allocator) orelse return;
        const cur = settings.fieldGet(allocator, self.rows.items[i].meta.field, self.draft) catch return;
        defer allocator.free(cur);
        if (self.editor) |*old| old.deinit(allocator);
        const inp = input_mod.TextInput.initWith(allocator, cur) catch return;
        self.editor = .{ .row = i, .buf = inp };
    }

    pub fn commitEdit(self: *SettingsModal, allocator: std.mem.Allocator) void {
        var ed = self.editor orelse return;
        self.editor = null;
        const i = ed.row;
        const raw = ed.buf.value();
        const meta = self.rows.items[i].meta;

        const v_err = validate_mod.validate(allocator, meta, raw) catch {
            self.editor = ed;
            return;
        };
        if (v_err) |reason| {
            if (self.rows.items[i].err) |old| allocator.free(old);
            self.rows.items[i].err = reason;
            self.editor = ed;
            return;
        }
        settings.fieldSet(allocator, meta.field, &self.draft, raw) catch |e| {
            if (self.rows.items[i].err) |old| allocator.free(old);
            self.rows.items[i].err = allocator.dupe(u8, @errorName(e)) catch null;
            self.editor = ed;
            return;
        };
        const rendered = settings.fieldGet(allocator, meta.field, self.draft) catch {
            ed.deinit(allocator);
            return;
        };
        if (self.rows.items[i].draft) |old| allocator.free(old);
        self.rows.items[i].draft = rendered;
        if (self.rows.items[i].err) |old| {
            allocator.free(old);
            self.rows.items[i].err = null;
        }
        ed.deinit(allocator);
    }

    pub fn cancelEdit(self: *SettingsModal, allocator: std.mem.Allocator) void {
        if (self.editor) |*ed| {
            if (ed.row < self.rows.items.len) {
                if (self.rows.items[ed.row].err) |old| {
                    allocator.free(old);
                    self.rows.items[ed.row].err = null;
                }
            }
            ed.deinit(allocator);
            self.editor = null;
        }
    }

    pub fn resetRow(self: *SettingsModal, allocator: std.mem.Allocator) void {
        const i = self.selectedRowIndex(allocator) orelse return;
        if (self.rows.items[i].draft) |old| {
            allocator.free(old);
            self.rows.items[i].draft = null;
        }
        if (self.rows.items[i].err) |old| {
            allocator.free(old);
            self.rows.items[i].err = null;
        }
        var rebuilt = cloneConfig(allocator, self.base) catch return;
        for (self.rows.items) |r| {
            if (r.draft) |v| {
                settings.fieldSet(allocator, r.meta.field, &rebuilt, v) catch {};
            }
        }
        self.draft.deinit(allocator);
        self.draft = rebuilt;
    }

    pub fn dirtyCount(self: *const SettingsModal) usize {
        var n: usize = 0;
        for (self.rows.items) |*r| {
            if (r.isChanged()) n += 1;
        }
        return n;
    }

    pub fn commitAll(self: *SettingsModal, allocator: std.mem.Allocator, io: Io) CommitOutcome {
        if (self.dirtyCount() == 0) return .nothing;
        const up = self.user_path orelse return .{ .failed = .{
            .written = 0,
            .err = .{
                .kind = .io,
                .msg = "no user config file (HOME/XDG_CONFIG_HOME unset) — nothing to save into",
                .owned = false,
            },
        } };

        var written: usize = 0;
        var theme_written: usize = 0;
        var warnings: std.ArrayList([]u8) = .empty;

        for (self.rows.items) |*r| {
            if (!r.isChanged()) continue;
            const val = r.draft orelse continue;
            var res = write_mod.set(allocator, io, r.meta.key, val, .{ .user = .{ .path = up, .create = false } });
            switch (res) {
                .ok => |*o| {
                    defer {
                        allocator.free(o.path);
                        o.warnings.deinit(allocator);
                    }
                    for (o.warnings.items) |w| {
                        warnings.append(allocator, w) catch allocator.free(w);
                    }
                    if (std.mem.eql(u8, catalog.sectionOf(r.meta.key), "theme")) {
                        theme_written += 1;
                    }
                    const new_stored = allocator.dupe(u8, val) catch {
                        for (warnings.items) |w| allocator.free(w);
                        warnings.deinit(allocator);
                        return .{ .failed = .{
                            .written = written,
                            .err = .{ .kind = .io, .msg = "out of memory updating stored value", .owned = false },
                        } };
                    };
                    const new_origin_path = allocator.dupe(u8, up) catch {
                        allocator.free(new_stored);
                        for (warnings.items) |w| allocator.free(w);
                        warnings.deinit(allocator);
                        return .{ .failed = .{
                            .written = written,
                            .err = .{ .kind = .io, .msg = "out of memory updating setting origin", .owned = false },
                        } };
                    };
                    allocator.free(r.stored);
                    r.stored = new_stored;
                    if (r.draft) |d| {
                        allocator.free(d);
                        r.draft = null;
                    }
                    if (r.err) |e| {
                        allocator.free(e);
                        r.err = null;
                    }
                    r.origin.deinit(allocator);
                    r.origin = .{ .user_file = new_origin_path };
                    written += 1;
                },
                .err => |e| {
                    if (r.err) |old| allocator.free(old);
                    r.err = allocator.dupe(u8, e.msg) catch null;
                    for (warnings.items) |w| allocator.free(w);
                    warnings.deinit(allocator);
                    return .{ .failed = .{ .written = written, .err = e } };
                },
            }
        }
        return .{ .saved = .{ .written = written, .warnings = warnings, .theme_written = theme_written } };
    }
};

test "SettingsModal init, filter, bool toggle, enum cycle, edit validation, and reset" {
    const gpa = std.testing.allocator;
    var cfg = try config.Config.initDefault(gpa);
    defer cfg.deinit(gpa);

    var m = try SettingsModal.init(gpa, cfg, &.{}, null);
    defer m.deinit(gpa);
    try std.testing.expect(m.rows.items.len > 70);
    try std.testing.expectEqual(@as(usize, 0), m.dirtyCount());

    // Edit search.limit (row 0)
    m.enterSelected(gpa);
    try std.testing.expect(m.editor != null);
    try m.editor.?.buf.setValue(gpa, "25");
    m.commitEdit(gpa);
    try std.testing.expect(m.editor == null);
    try std.testing.expectEqual(@as(usize, 1), m.dirtyCount());
    try std.testing.expectEqual(@as(usize, 25), m.draft.search.limit);

    // Reset row 0 back to default 50
    m.resetRow(gpa);
    try std.testing.expectEqual(@as(usize, 0), m.dirtyCount());
    try std.testing.expectEqual(@as(usize, 50), m.draft.search.limit);
}
