//! UTF-8 single-line text input widget (replaces `tui-input` with zero deps).
//! Tracks character-boundary cursor position and display-column visual cursor.
const std = @import("std");
const vx_runtime = @import("vx_runtime.zig");
const keys = @import("keys.zig");

pub const TextInput = struct {
    buf: std.ArrayList(u8) = .empty,
    /// Byte offset in `buf` (always on a valid UTF-8 codepoint boundary).
    cursor_byte: usize = 0,

    pub fn initWith(allocator: std.mem.Allocator, initial: []const u8) !TextInput {
        var self: TextInput = .{};
        if (initial.len > 0) {
            try self.buf.appendSlice(allocator, initial);
            self.cursor_byte = self.buf.items.len;
        }
        return self;
    }

    pub fn deinit(self: *TextInput, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
        self.* = .{};
    }

    pub fn value(self: *const TextInput) []const u8 {
        return self.buf.items;
    }

    pub fn visualCursor(self: *const TextInput) usize {
        const end = @min(self.cursor_byte, self.buf.items.len);
        return vx_runtime.displayWidth(self.buf.items[0..end]);
    }

    pub fn clear(self: *TextInput) void {
        self.buf.clearRetainingCapacity();
        self.cursor_byte = 0;
    }

    pub fn setValue(self: *TextInput, allocator: std.mem.Allocator, text: []const u8) !void {
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(allocator, text);
        self.cursor_byte = self.buf.items.len;
    }

    pub fn insertCodepoint(self: *TextInput, allocator: std.mem.Allocator, cp: u21) !void {
        var tmp: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &tmp) catch return;
        const pos = @min(self.cursor_byte, self.buf.items.len);
        try self.buf.insertSlice(allocator, pos, tmp[0..len]);
        self.cursor_byte = pos + len;
    }

    pub fn backspace(self: *TextInput) bool {
        if (self.cursor_byte == 0 or self.buf.items.len == 0) return false;
        const prev = prevCharBoundary(self.buf.items, self.cursor_byte);
        const count = self.cursor_byte - prev;
        std.mem.copyForwards(u8, self.buf.items[prev .. self.buf.items.len - count], self.buf.items[self.cursor_byte..]);
        self.buf.items.len -= count;
        self.cursor_byte = prev;
        return true;
    }

    pub fn deleteForward(self: *TextInput) bool {
        if (self.cursor_byte >= self.buf.items.len) return false;
        const next = nextCharBoundary(self.buf.items, self.cursor_byte);
        const count = next - self.cursor_byte;
        std.mem.copyForwards(u8, self.buf.items[self.cursor_byte .. self.buf.items.len - count], self.buf.items[next..]);
        self.buf.items.len -= count;
        return true;
    }

    pub fn moveLeft(self: *TextInput) void {
        if (self.cursor_byte == 0) return;
        self.cursor_byte = prevCharBoundary(self.buf.items, self.cursor_byte);
    }

    pub fn moveRight(self: *TextInput) void {
        if (self.cursor_byte >= self.buf.items.len) return;
        self.cursor_byte = nextCharBoundary(self.buf.items, self.cursor_byte);
    }

    pub fn moveHome(self: *TextInput) void {
        self.cursor_byte = 0;
    }

    pub fn moveEnd(self: *TextInput) void {
        self.cursor_byte = self.buf.items.len;
    }

    pub fn moveWordLeft(self: *TextInput) void {
        var p = self.cursor_byte;
        while (p > 0 and self.buf.items[p - 1] == ' ') p -= 1;
        while (p > 0 and self.buf.items[p - 1] != ' ') p = prevCharBoundary(self.buf.items, p);
        self.cursor_byte = p;
    }

    pub fn moveWordRight(self: *TextInput) void {
        var p = self.cursor_byte;
        const len = self.buf.items.len;
        while (p < len and self.buf.items[p] != ' ') p = nextCharBoundary(self.buf.items, p);
        while (p < len and self.buf.items[p] == ' ') p += 1;
        self.cursor_byte = p;
    }

    pub fn deleteWordBackward(self: *TextInput) bool {
        if (self.cursor_byte == 0) return false;
        var p = self.cursor_byte;
        while (p > 0 and self.buf.items[p - 1] == ' ') p -= 1;
        while (p > 0 and self.buf.items[p - 1] != ' ') p = prevCharBoundary(self.buf.items, p);
        const count = self.cursor_byte - p;
        std.mem.copyForwards(u8, self.buf.items[p .. self.buf.items.len - count], self.buf.items[self.cursor_byte..]);
        self.buf.items.len -= count;
        self.cursor_byte = p;
        return true;
    }

    /// Handle a key event; returns `true` if the buffer content changed.
    pub fn handleKey(self: *TextInput, allocator: std.mem.Allocator, ev: keys.KeyEvent) bool {
        if (ev.modifiers.ctrl) {
            switch (ev.code) {
                .left => {
                    self.moveWordLeft();
                    return false;
                },
                .right => {
                    self.moveWordRight();
                    return false;
                },
                .char => |c| switch (c) {
                    'a', 'A' => self.moveHome(),
                    'e', 'E' => self.moveEnd(),
                    'd', 'D' => return self.deleteForward(),
                    'u', 'U' => {
                        if (self.cursor_byte == 0) return false;
                        const rem = self.buf.items.len - self.cursor_byte;
                        std.mem.copyForwards(u8, self.buf.items[0..rem], self.buf.items[self.cursor_byte..]);
                        self.buf.items.len = rem;
                        self.cursor_byte = 0;
                        return true;
                    },
                    'k', 'K' => {
                        if (self.cursor_byte >= self.buf.items.len) return false;
                        self.buf.items.len = self.cursor_byte;
                        return true;
                    },
                    'w', 'W' => return self.deleteWordBackward(),
                    else => {},
                },
                else => {},
            }
            return false;
        }
        if (ev.modifiers.alt) {
            switch (ev.code) {
                .backspace => return self.deleteWordBackward(),
                .left => {
                    self.moveWordLeft();
                    return false;
                },
                .right => {
                    self.moveWordRight();
                    return false;
                },
                else => return false,
            }
        }

        switch (ev.code) {
            .char => |cp| {
                self.insertCodepoint(allocator, cp) catch return false;
                return true;
            },
            .backspace => return self.backspace(),
            .delete => return self.deleteForward(),
            .left => {
                self.moveLeft();
                return false;
            },
            .right => {
                self.moveRight();
                return false;
            },
            .home => {
                self.moveHome();
                return false;
            },
            .end => {
                self.moveEnd();
                return false;
            },
            else => return false,
        }
    }
};

fn prevCharBoundary(s: []const u8, pos: usize) usize {
    var i = @min(pos, s.len);
    if (i == 0) return 0;
    i -= 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

fn nextCharBoundary(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const len = std.unicode.utf8ByteSequenceLength(s[pos]) catch 1;
    return @min(pos + len, s.len);
}

test "TextInput UTF-8 editing, cursor movement, and Ctrl-U/W" {
    const gpa = std.testing.allocator;
    var inp = try TextInput.initWith(gpa, "fire");
    defer inp.deinit(gpa);

    try inp.insertCodepoint(gpa, 'f');
    try inp.insertCodepoint(gpa, 'o');
    try inp.insertCodepoint(gpa, 'x');
    try std.testing.expectEqualStrings("firefox", inp.value());
    try std.testing.expectEqual(@as(usize, 7), inp.visualCursor());

    inp.moveLeft();
    try std.testing.expect(inp.backspace());
    try std.testing.expectEqualStrings("firefx", inp.value());

    inp.moveEnd();
    try inp.insertCodepoint(gpa, '日');
    try std.testing.expectEqual(@as(usize, 8), inp.visualCursor());
    try std.testing.expect(inp.backspace());
    try std.testing.expectEqualStrings("firefx", inp.value());

    // Ctrl+Left / Ctrl+Right / Ctrl+D / Alt+Backspace
    try inp.setValue(gpa, "arch linux pkg");
    _ = inp.handleKey(gpa, .{ .code = .left, .modifiers = .{ .ctrl = true } });
    try std.testing.expectEqual(@as(usize, 11), inp.visualCursor());
    try std.testing.expect(inp.handleKey(gpa, .{ .code = .{ .char = 'd' }, .modifiers = .{ .ctrl = true } }));
    try std.testing.expectEqualStrings("arch linux kg", inp.value());
    try std.testing.expect(inp.handleKey(gpa, .{ .code = .backspace, .modifiers = .{ .alt = true } }));
    try std.testing.expectEqualStrings("arch kg", inp.value());
}
