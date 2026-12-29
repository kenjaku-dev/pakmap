//! Deep wrapper over `libpcre2-8` for case-insensitive UTF-8 regex matching
//! (matches Rust `regex` constructs such as `\d`, `\s`, `(?:...)`, and lazy `*?`).
const std = @import("std");
const pcre2 = @import("c_pcre2");

pub const Regex = struct {
    code: *pcre2.pcre2_code_8,

    pub fn compileCaseInsensitive(pattern: []const u8) !Regex {
        var err_code: c_int = 0;
        var err_offset: pcre2.PCRE2_SIZE = 0;
        const code = pcre2.pcre2_compile_8(
            pattern.ptr,
            pattern.len,
            pcre2.PCRE2_CASELESS | pcre2.PCRE2_UTF,
            &err_code,
            &err_offset,
            null,
        ) orelse return error.InvalidRegex;
        return .{ .code = code };
    }

    pub fn deinit(self: *Regex) void {
        pcre2.pcre2_code_free_8(self.code);
        self.* = undefined;
    }

    pub fn isMatch(self: Regex, subject: []const u8) bool {
        const match_data = pcre2.pcre2_match_data_create_from_pattern_8(self.code, null) orelse
            return false;
        defer pcre2.pcre2_match_data_free_8(match_data);

        const rc = pcre2.pcre2_match_8(
            self.code,
            subject.ptr,
            subject.len,
            0,
            0,
            match_data,
            null,
        );
        return rc >= 0;
    }
};

test "Regex compiles and matches Rust-compatible patterns" {
    var re = try Regex.compileCaseInsensitive("(?:neo)?vim-\\d+\\.\\d+");
    defer re.deinit();

    try std.testing.expect(re.isMatch("Neovim-0.11"));
    try std.testing.expect(re.isMatch("vim-9.1"));
    try std.testing.expect(!re.isMatch("emacs-29.4"));
    try std.testing.expectError(error.InvalidRegex, Regex.compileCaseInsensitive("([unclosed"));
}
