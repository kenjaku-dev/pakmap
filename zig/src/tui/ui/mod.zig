//! TUI single drawing entry point: chrome < body < settings modal < popups.
//! Mirrors `src/tui/ui/mod.rs` 1:1.
const std = @import("std");
const buffer = @import("../buffer.zig");
const app_mod = @import("../app.zig");
const App = app_mod.App;

pub const layout = @import("layout.zig");
pub const chrome = @import("chrome.zig");
pub const body = @import("body.zig");
pub const overlays = @import("overlays.zig");
pub const settings_overlay = @import("settings_overlay.zig");

pub fn draw(allocator: std.mem.Allocator, buf: *buffer.Buffer, app: *App) !void {
    const area = buf.area;
    app.frame_area = area;
    const pal = app.palette();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const floor = layout.floorRequired(app.config.tui);
    if (!layout.floorOk(area, floor)) {
        try chrome.drawFloorWarning(arena, buf, area, pal, floor.w, floor.h);
        return;
    }

    const reg = layout.regions(
        area,
        app.config.tui.show_tabs,
        @max(app.config.tui.layout_search, 2),
        @max(app.config.tui.layout_results_min, 4),
        app.filter_draft != null,
    );

    if (reg.tabs) |tabs| chrome.drawTabs(buf, app, tabs);
    try body.drawSearch(arena, buf, app, reg.search);
    if (reg.filter) |fa| try chrome.drawFilterLine(arena, buf, app, fa);
    try body.drawResults(arena, buf, app, reg.results);
    try chrome.drawStatus(arena, buf, app, reg.status);
    try chrome.drawHelp(arena, buf, app, reg.help);

    if (app.settings != null) {
        try settings_overlay.drawSettingsModal(arena, buf, app, area);
    }

    switch (app.popup) {
        .none => {},
        .info => |pkg| try overlays.drawInfoPopup(arena, buf, pkg, area, app),
        .confirm => |pkg| try overlays.drawConfirmPopup(arena, buf, pkg, area, app),
        .confirm_remove => |pkg| try overlays.drawConfirmRemovePopup(arena, buf, pkg, area, app),
        .confirm_refresh => try overlays.drawConfirmRefreshPopup(arena, buf, area, app),
        .confirm_upgrade => try overlays.drawConfirmUpgradePopup(arena, buf, area, app),
        .confirm_upgrade_one => |u| try overlays.drawConfirmUpgradeOnePopup(arena, buf, u.pkg, u.old_version, area, app),
        .confirm_clean => |c| try overlays.drawConfirmCleanPopup(arena, buf, c.files, c.bytes, c.flatpak, c.clones, area, app),
        .help => try overlays.drawHelpPopup(arena, buf, area, app),
        .message => |msg| try overlays.drawMessagePopup(arena, buf, msg, area, app),
        .op_log => try overlays.drawOpLogPopup(arena, buf, area, app),
        .history => try overlays.drawHistoryPopup(arena, buf, area, app),
        .command_palette => try overlays.drawCommandPalette(arena, buf, area, app),
    }
}
