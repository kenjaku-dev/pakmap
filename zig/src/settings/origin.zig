//! Origins: where an effective setting value came from, and the layer model.
//! Layer order: defaults < user file < project file (allowed sections only) < env < CLI flags.
//! Mirrors `src/settings/origin.rs` 1:1.
const std = @import("std");

pub const Layer = enum {
    default,
    user,
    project,
    env,
    cli,
};

pub const Origin = union(enum) {
    default,
    user_file: []u8,
    project_file: []u8,
    env,
    cli,
    device,

    pub fn clone(self: Origin, allocator: std.mem.Allocator) !Origin {
        return switch (self) {
            .default => .default,
            .user_file => |p| .{ .user_file = try allocator.dupe(u8, p) },
            .project_file => |p| .{ .project_file = try allocator.dupe(u8, p) },
            .env => .env,
            .cli => .cli,
            .device => .device,
        };
    }

    pub fn deinit(self: *Origin, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .user_file => |p| allocator.free(p),
            .project_file => |p| allocator.free(p),
            else => {},
        }
        self.* = .default;
    }

    pub fn asLabel(self: Origin) []const u8 {
        return switch (self) {
            .default => "default",
            .user_file => "user",
            .project_file => "project",
            .env => "env",
            .cli => "cli",
            .device => "device",
        };
    }

    pub fn pathSlice(self: Origin) ?[]const u8 {
        return switch (self) {
            .user_file => |p| p,
            .project_file => |p| p,
            else => null,
        };
    }

    /// Human column string for `config list` (`short == true` prints compact label;
    /// `short == false` includes file path for user/project origins).
    pub fn render(self: Origin, allocator: std.mem.Allocator, short: bool) ![]u8 {
        return switch (self) {
            .user_file => |p| if (short)
                try allocator.dupe(u8, "user")
            else
                try std.fmt.allocPrint(allocator, "user ({s})", .{p}),
            .project_file => |p| if (short)
                try allocator.dupe(u8, "project")
            else
                try std.fmt.allocPrint(allocator, "project ({s})", .{p}),
            else => try allocator.dupe(u8, self.asLabel()),
        };
    }

    pub fn eql(a: Origin, b: Origin) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .user_file => |p| std.mem.eql(u8, p, b.user_file),
            .project_file => |p| std.mem.eql(u8, p, b.project_file),
            else => true,
        };
    }
};

test "Origin labels and rendering match Rust" {
    const gpa = std.testing.allocator;
    var u: Origin = .{ .user_file = try gpa.dupe(u8, "/tmp/c.toml") };
    defer u.deinit(gpa);
    try std.testing.expectEqualStrings("user", u.asLabel());
    const short_s = try u.render(gpa, true);
    defer gpa.free(short_s);
    try std.testing.expectEqualStrings("user", short_s);
    const full_s = try u.render(gpa, false);
    defer gpa.free(full_s);
    try std.testing.expectEqualStrings("user (/tmp/c.toml)", full_s);
}
