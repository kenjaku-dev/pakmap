//! Exclusive layered semantic theme system for pakmap's libvaxis TUI.
//! Ships 5 curated truecolor presets (`tokyo-night` flagship default, `catppuccin-mocha`,
//! `nord`, `gruvbox-dark`, `high-contrast`) plus a crisp WCAG-safe `mono` (`NO_COLOR`)
//! palette, all using `vaxis.Color` / `vaxis.Style` directly.
const std = @import("std");
const vaxis = @import("vaxis");
const config = @import("../config.zig");

pub const Color = vaxis.Color;
pub const Style = vaxis.Style;

pub const Preset = enum(u8) {
    tokyo_night,
    catppuccin_mocha,
    nord,
    gruvbox_dark,
    high_contrast,

    pub fn label(self: Preset) []const u8 {
        return switch (self) {
            .tokyo_night => "Tokyo Night",
            .catppuccin_mocha => "Catppuccin Mocha",
            .nord => "Nord",
            .gruvbox_dark => "Gruvbox Dark",
            .high_contrast => "High Contrast",
        };
    }

    pub fn next(self: Preset) Preset {
        return switch (self) {
            .tokyo_night => .catppuccin_mocha,
            .catppuccin_mocha => .nord,
            .nord => .gruvbox_dark,
            .gruvbox_dark => .high_contrast,
            .high_contrast => .tokyo_night,
        };
    }

    pub fn parse(name: []const u8) Preset {
        const t = std.mem.trim(u8, name, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(t, "catppuccin") or std.ascii.eqlIgnoreCase(t, "catppuccin-mocha")) return .catppuccin_mocha;
        if (std.ascii.eqlIgnoreCase(t, "nord")) return .nord;
        if (std.ascii.eqlIgnoreCase(t, "gruvbox") or std.ascii.eqlIgnoreCase(t, "gruvbox-dark")) return .gruvbox_dark;
        if (std.ascii.eqlIgnoreCase(t, "high-contrast") or std.ascii.eqlIgnoreCase(t, "high_contrast")) return .high_contrast;
        return .tokyo_night;
    }
};

pub const PillColors = struct {
    fg: Color,
    bg: Color,

    pub fn style(self: PillColors) Style {
        return .{ .fg = self.fg, .bg = self.bg, .bold = true };
    }
};

pub const Theme = struct {
    mono: bool = false,
    preset: Preset = .tokyo_night,

    // Layered surfaces (creates clean visual depth without harsh double-borders)
    bg_base: Color,
    bg_panel: Color,
    bg_elevated: Color,
    bg_highlight: Color,
    bg_chip: Color,

    // Borders
    border_idle: Color,
    border_focus: Color,
    border_accent: Color,
    border_danger: Color,

    // Typography
    text_primary: Color,
    text_bright: Color,
    text_muted: Color,
    text_on_accent: Color,

    // Semantic accents
    accent: Color,
    accent_alt: Color,
    ok: Color,
    warn: Color,
    danger: Color,

    // Curated repository pills (fg + soft tinted bg)
    pill_core: PillColors,
    pill_extra: PillColors,
    pill_multilib: PillColors,
    pill_aur: PillColors,
    pill_flatpak: PillColors,
    pill_cachyos: PillColors,
    pill_local: PillColors,
    pill_other: PillColors,

    fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .rgb = .{ r, g, b } };
    }

    pub fn tokyoNight() Theme {
        return .{
            .preset = .tokyo_night,
            .bg_base = rgb(26, 27, 38), // #1a1b26
            .bg_panel = rgb(31, 35, 53), // #1f2335
            .bg_elevated = rgb(36, 40, 59), // #24283b
            .bg_highlight = rgb(46, 60, 100), // #2e3c64
            .bg_chip = rgb(41, 46, 66), // #292e42
            .border_idle = rgb(65, 72, 104), // #414868
            .border_focus = rgb(122, 162, 247), // #7aa2f7
            .border_accent = rgb(187, 154, 247), // #bb9af7
            .border_danger = rgb(247, 118, 142), // #f7768e
            .text_primary = rgb(192, 202, 245), // #c0caf5
            .text_bright = rgb(232, 238, 255), // #e8eeff
            .text_muted = rgb(138, 148, 184), // #8a94b8 (WCAG > 5.0 on bg_base)
            .text_on_accent = rgb(21, 22, 30), // #15161e
            .accent = rgb(122, 162, 247), // #7aa2f7
            .accent_alt = rgb(125, 207, 255), // #7dcfff
            .ok = rgb(158, 206, 106), // #9ece6a
            .warn = rgb(224, 175, 104), // #e0af68
            .danger = rgb(247, 118, 142), // #f7768e
            .pill_core = .{ .fg = rgb(255, 152, 168), .bg = rgb(58, 34, 44) },
            .pill_extra = .{ .fg = rgb(168, 224, 116), .bg = rgb(36, 51, 38) },
            .pill_multilib = .{ .fg = rgb(144, 182, 255), .bg = rgb(34, 44, 68) },
            .pill_aur = .{ .fg = rgb(206, 176, 255), .bg = rgb(48, 38, 68) },
            .pill_flatpak = .{ .fg = rgb(140, 218, 255), .bg = rgb(30, 50, 64) },
            .pill_cachyos = .{ .fg = rgb(242, 198, 122), .bg = rgb(58, 46, 30) },
            .pill_local = .{ .fg = rgb(126, 228, 210), .bg = rgb(30, 52, 48) },
            .pill_other = .{ .fg = rgb(180, 240, 248), .bg = rgb(34, 50, 56) },
        };
    }

    pub fn catppuccinMocha() Theme {
        return .{
            .preset = .catppuccin_mocha,
            .bg_base = rgb(30, 30, 46), // #1e1e2e
            .bg_panel = rgb(36, 36, 54), // #242436
            .bg_elevated = rgb(42, 43, 64), // #2a2b40
            .bg_highlight = rgb(69, 71, 90), // #45475a
            .bg_chip = rgb(49, 50, 68), // #313244
            .border_idle = rgb(88, 91, 112), // #585b70
            .border_focus = rgb(137, 180, 250), // #89b4fa
            .border_accent = rgb(203, 166, 247), // #cba6f7
            .border_danger = rgb(243, 139, 168), // #f38ba8
            .text_primary = rgb(205, 214, 244), // #cdd6f4
            .text_bright = rgb(238, 242, 255),
            .text_muted = rgb(156, 163, 192), // WCAG > 5.0
            .text_on_accent = rgb(24, 24, 37), // #181825
            .accent = rgb(137, 180, 250), // #89b4fa
            .accent_alt = rgb(148, 226, 213), // #94e2d5
            .ok = rgb(166, 227, 161), // #a6e3a1
            .warn = rgb(249, 226, 175), // #f9e2af
            .danger = rgb(243, 139, 168), // #f38ba8
            .pill_core = .{ .fg = rgb(248, 158, 182), .bg = rgb(62, 36, 48) },
            .pill_extra = .{ .fg = rgb(166, 227, 161), .bg = rgb(36, 56, 42) },
            .pill_multilib = .{ .fg = rgb(152, 192, 255), .bg = rgb(36, 46, 70) },
            .pill_aur = .{ .fg = rgb(212, 178, 252), .bg = rgb(52, 40, 72) },
            .pill_flatpak = .{ .fg = rgb(148, 226, 213), .bg = rgb(32, 54, 56) },
            .pill_cachyos = .{ .fg = rgb(250, 212, 148), .bg = rgb(60, 48, 34) },
            .pill_local = .{ .fg = rgb(148, 226, 213), .bg = rgb(32, 54, 52) },
            .pill_other = .{ .fg = rgb(186, 226, 248), .bg = rgb(36, 50, 62) },
        };
    }

    pub fn nord() Theme {
        return .{
            .preset = .nord,
            .bg_base = rgb(46, 52, 64), // #2e3440
            .bg_panel = rgb(53, 60, 74), // #353c4a
            .bg_elevated = rgb(59, 66, 82), // #3b4252
            .bg_highlight = rgb(67, 76, 94), // #434c5e
            .bg_chip = rgb(62, 70, 86),
            .border_idle = rgb(94, 106, 128),
            .border_focus = rgb(136, 192, 208), // #88c0d0
            .border_accent = rgb(180, 142, 173), // #b48ead
            .border_danger = rgb(216, 114, 124),
            .text_primary = rgb(229, 233, 240), // #e5e9f0
            .text_bright = rgb(244, 247, 252),
            .text_muted = rgb(172, 182, 200),
            .text_on_accent = rgb(36, 41, 51),
            .accent = rgb(136, 192, 208),
            .accent_alt = rgb(143, 188, 187),
            .ok = rgb(163, 190, 140), // #a3be8c
            .warn = rgb(235, 203, 139), // #ebcb8b
            .danger = rgb(224, 122, 132),
            .pill_core = .{ .fg = rgb(240, 152, 160), .bg = rgb(72, 46, 52) },
            .pill_extra = .{ .fg = rgb(174, 204, 150), .bg = rgb(48, 62, 52) },
            .pill_multilib = .{ .fg = rgb(148, 186, 224), .bg = rgb(46, 58, 76) },
            .pill_aur = .{ .fg = rgb(210, 172, 204), .bg = rgb(64, 52, 68) },
            .pill_flatpak = .{ .fg = rgb(148, 208, 220), .bg = rgb(44, 62, 70) },
            .pill_cachyos = .{ .fg = rgb(238, 208, 146), .bg = rgb(68, 60, 44) },
            .pill_local = .{ .fg = rgb(156, 206, 202), .bg = rgb(44, 62, 62) },
            .pill_other = .{ .fg = rgb(186, 212, 228), .bg = rgb(48, 60, 72) },
        };
    }

    pub fn gruvboxDark() Theme {
        return .{
            .preset = .gruvbox_dark,
            .bg_base = rgb(40, 40, 40), // #282828
            .bg_panel = rgb(48, 46, 44),
            .bg_elevated = rgb(60, 56, 54), // #3c3836
            .bg_highlight = rgb(80, 73, 69), // #504945
            .bg_chip = rgb(66, 61, 58),
            .border_idle = rgb(110, 100, 92),
            .border_focus = rgb(250, 189, 47), // #fabd2f
            .border_accent = rgb(211, 134, 155), // #d3869b
            .border_danger = rgb(251, 73, 52), // #fb4934
            .text_primary = rgb(235, 219, 178), // #ebdbb2
            .text_bright = rgb(251, 241, 199), // #fbf1c7
            .text_muted = rgb(178, 166, 146),
            .text_on_accent = rgb(32, 30, 28),
            .accent = rgb(250, 189, 47),
            .accent_alt = rgb(131, 165, 152), // #83a598
            .ok = rgb(184, 187, 38), // #b8bb26
            .warn = rgb(254, 128, 25), // #fe8019
            .danger = rgb(251, 96, 78),
            .pill_core = .{ .fg = rgb(255, 132, 114), .bg = rgb(72, 38, 34) },
            .pill_extra = .{ .fg = rgb(196, 204, 64), .bg = rgb(54, 58, 32) },
            .pill_multilib = .{ .fg = rgb(150, 190, 180), .bg = rgb(40, 56, 54) },
            .pill_aur = .{ .fg = rgb(228, 160, 182), .bg = rgb(68, 44, 56) },
            .pill_flatpak = .{ .fg = rgb(152, 206, 148), .bg = rgb(40, 58, 44) },
            .pill_cachyos = .{ .fg = rgb(252, 198, 72), .bg = rgb(70, 56, 30) },
            .pill_local = .{ .fg = rgb(164, 208, 148), .bg = rgb(42, 58, 42) },
            .pill_other = .{ .fg = rgb(218, 202, 166), .bg = rgb(58, 54, 48) },
        };
    }

    pub fn highContrast() Theme {
        return .{
            .preset = .high_contrast,
            .bg_base = rgb(0, 0, 0),
            .bg_panel = rgb(12, 12, 18),
            .bg_elevated = rgb(18, 18, 26),
            .bg_highlight = rgb(36, 74, 148),
            .bg_chip = rgb(28, 28, 38),
            .border_idle = rgb(168, 174, 196),
            .border_focus = rgb(110, 210, 255),
            .border_accent = rgb(255, 224, 102),
            .border_danger = rgb(255, 112, 132),
            .text_primary = rgb(255, 255, 255),
            .text_bright = rgb(255, 255, 255),
            .text_muted = rgb(206, 212, 232),
            .text_on_accent = rgb(0, 0, 0),
            .accent = rgb(110, 210, 255),
            .accent_alt = rgb(140, 255, 210),
            .ok = rgb(126, 255, 148),
            .warn = rgb(255, 224, 102),
            .danger = rgb(255, 118, 138),
            .pill_core = .{ .fg = rgb(255, 148, 164), .bg = rgb(54, 14, 22) },
            .pill_extra = .{ .fg = rgb(138, 255, 158), .bg = rgb(16, 48, 22) },
            .pill_multilib = .{ .fg = rgb(140, 210, 255), .bg = rgb(16, 38, 64) },
            .pill_aur = .{ .fg = rgb(228, 168, 255), .bg = rgb(44, 20, 64) },
            .pill_flatpak = .{ .fg = rgb(140, 240, 255), .bg = rgb(14, 46, 56) },
            .pill_cachyos = .{ .fg = rgb(255, 224, 110), .bg = rgb(54, 44, 14) },
            .pill_local = .{ .fg = rgb(138, 255, 220), .bg = rgb(14, 48, 40) },
            .pill_other = .{ .fg = rgb(224, 238, 255), .bg = rgb(30, 38, 52) },
        };
    }

    pub fn monochrome() Theme {
        return .{
            .mono = true,
            .preset = .tokyo_night,
            .bg_base = .default,
            .bg_panel = .default,
            .bg_elevated = .default,
            .bg_highlight = .default,
            .bg_chip = .default,
            .border_idle = .default,
            .border_focus = .default,
            .border_accent = .default,
            .border_danger = .default,
            .text_primary = .default,
            .text_bright = .default,
            .text_muted = .default,
            .text_on_accent = .default,
            .accent = .default,
            .accent_alt = .default,
            .ok = .default,
            .warn = .default,
            .danger = .default,
            .pill_core = .{ .fg = .default, .bg = .default },
            .pill_extra = .{ .fg = .default, .bg = .default },
            .pill_multilib = .{ .fg = .default, .bg = .default },
            .pill_aur = .{ .fg = .default, .bg = .default },
            .pill_flatpak = .{ .fg = .default, .bg = .default },
            .pill_cachyos = .{ .fg = .default, .bg = .default },
            .pill_local = .{ .fg = .default, .bg = .default },
            .pill_other = .{ .fg = .default, .bg = .default },
        };
    }

    pub fn fromPreset(p: Preset, no_color: bool) Theme {
        if (no_color) return monochrome();
        return switch (p) {
            .tokyo_night => tokyoNight(),
            .catppuccin_mocha => catppuccinMocha(),
            .nord => nord(),
            .gruvbox_dark => gruvboxDark(),
            .high_contrast => highContrast(),
        };
    }

    pub fn fromConfig(cfg_theme: config.ThemeConfig, no_color: bool) Theme {
        return fromPreset(Preset.parse(cfg_theme.preset), no_color or cfg_theme.no_color);
    }

    pub fn repoPill(self: Theme, repo: []const u8) PillColors {
        if (self.mono) return .{ .fg = .default, .bg = .default };
        if (std.mem.eql(u8, repo, "aur")) return self.pill_aur;
        if (std.mem.eql(u8, repo, "core")) return self.pill_core;
        if (std.mem.eql(u8, repo, "extra")) return self.pill_extra;
        if (std.mem.eql(u8, repo, "multilib")) return self.pill_multilib;
        if (std.mem.eql(u8, repo, "flatpak")) return self.pill_flatpak;
        if (std.mem.eql(u8, repo, "local")) return self.pill_local;
        if (std.mem.startsWith(u8, repo, "cachyos")) return self.pill_cachyos;
        return self.pill_other;
    }

    pub fn selectedStyle(self: Theme) Style {
        if (self.mono) return .{ .reverse = true, .bold = true };
        return .{ .fg = self.text_bright, .bg = self.bg_highlight, .bold = true };
    }

    pub fn selectedDimStyle(self: Theme) Style {
        if (self.mono) return .{ .reverse = true };
        return .{ .fg = self.text_primary, .bg = self.bg_highlight };
    }

    pub fn tabActiveStyle(self: Theme) Style {
        if (self.mono) return .{ .reverse = true, .bold = true };
        return .{ .fg = self.text_on_accent, .bg = self.accent, .bold = true };
    }

    pub fn tabInactiveStyle(self: Theme) Style {
        if (self.mono) return .{};
        return .{ .fg = self.text_muted, .bg = self.bg_chip };
    }

    pub fn keycapStyle(self: Theme) Style {
        if (self.mono) return .{ .bold = true };
        return .{ .fg = self.accent_alt, .bg = self.bg_chip, .bold = true };
    }

    pub fn baseText(self: Theme, bg: Color) Style {
        return .{ .fg = self.text_primary, .bg = bg };
    }

    pub fn mutedText(self: Theme, bg: Color) Style {
        return .{ .fg = self.text_muted, .bg = bg, .dim = self.mono };
    }
};

fn srgbLin(v: u8) f64 {
    const f = @as(f64, @floatFromInt(v)) / 255.0;
    return if (f <= 0.03928) f / 12.92 else std.math.pow(f64, (f + 0.055) / 1.055, 2.4);
}

fn contrastRatio(fg: Color, bg: Color) f64 {
    const f = switch (fg) {
        .rgb => |v| v,
        else => [3]u8{ 255, 255, 255 },
    };
    const b = switch (bg) {
        .rgb => |v| v,
        else => [3]u8{ 0, 0, 0 },
    };
    const la = 0.2126 * srgbLin(f[0]) + 0.7152 * srgbLin(f[1]) + 0.0722 * srgbLin(f[2]);
    const lb = 0.2126 * srgbLin(b[0]) + 0.7152 * srgbLin(b[1]) + 0.0722 * srgbLin(b[2]);
    return (@max(la, lb) + 0.05) / (@min(la, lb) + 0.05);
}

test "Phase 2: all 5 curated presets pass WCAG AA (>= 4.5:1) contrast on primary, muted, accent, and repo pills" {
    const presets = [_]Preset{ .tokyo_night, .catppuccin_mocha, .nord, .gruvbox_dark, .high_contrast };
    for (presets) |p| {
        const th = Theme.fromPreset(p, false);
        try std.testing.expect(contrastRatio(th.text_primary, th.bg_base) >= 4.5);
        try std.testing.expect(contrastRatio(th.text_bright, th.bg_highlight) >= 4.5);
        try std.testing.expect(contrastRatio(th.text_muted, th.bg_base) >= 4.5);
        try std.testing.expect(contrastRatio(th.text_on_accent, th.accent) >= 4.5);
        try std.testing.expect(contrastRatio(th.pill_core.fg, th.pill_core.bg) >= 4.5);
        try std.testing.expect(contrastRatio(th.pill_extra.fg, th.pill_extra.bg) >= 4.5);
        try std.testing.expect(contrastRatio(th.pill_aur.fg, th.pill_aur.bg) >= 4.5);
        try std.testing.expect(contrastRatio(th.pill_flatpak.fg, th.pill_flatpak.bg) >= 4.5);
        try std.testing.expect(contrastRatio(th.pill_cachyos.fg, th.pill_cachyos.bg) >= 4.5);
    }
    const m = Theme.monochrome();
    try std.testing.expect(m.mono);
    try std.testing.expect(m.selectedStyle().reverse);
}
