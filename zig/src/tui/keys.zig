//! TUI keymap single source of truth: KeyEvent/Event types, declarative `BINDINGS`
//! table across `Popup > Modal > Frame` layers, width-aware generated footer legend,
//! generated `?` help popup lines, and command palette projection.
//! Mirrors `src/tui/keys.rs` 1:1.
const std = @import("std");
const vx_runtime = @import("vx_runtime.zig");

pub const Focus = enum {
    search,
    list,
};

pub const Mode = enum {
    search,
    installed,
    updates,

    pub fn toggle(self: Mode) Mode {
        return switch (self) {
            .search => .installed,
            .installed => .updates,
            .updates => .search,
        };
    }

    pub fn toggleBack(self: Mode) Mode {
        return switch (self) {
            .search => .updates,
            .installed => .search,
            .updates => .installed,
        };
    }

    pub fn tabIndex(self: Mode) usize {
        return switch (self) {
            .search => 0,
            .installed => 1,
            .updates => 2,
        };
    }
};

pub const KeyCode = union(enum) {
    char: u21,
    enter,
    esc,
    backspace,
    delete,
    tab,
    back_tab,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    f: u8,

    pub fn eql(a: KeyCode, b: KeyCode) bool {
        return switch (a) {
            .char => |ca| switch (b) {
                .char => |cb| ca == cb,
                else => false,
            },
            .f => |fa| switch (b) {
                .f => |fb| fa == fb,
                else => false,
            },
            else => @backingInt(a) == @backingInt(b),
        };
    }
};

pub const KeyModifiers = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    _pad: u5 = 0,

    pub const none: KeyModifiers = .{};
};

pub const KeyEvent = struct {
    code: KeyCode,
    modifiers: KeyModifiers = .none,
};

pub const MouseEventKind = enum {
    left_down,
    scroll_up,
    scroll_down,
};

pub const MouseEvent = struct {
    kind: MouseEventKind,
    col: u16,
    row: u16,
};

pub const Event = union(enum) {
    key: KeyEvent,
    mouse: MouseEvent,
    resize: struct { w: u16, h: u16 },
};

pub const Layer = enum {
    popup,
    modal,
    frame,
};

pub const Press = union(enum) {
    key: KeyCode,
    ctrl: KeyCode,
    any,
    char_no_mods,

    pub fn matches(self: Press, ev: KeyEvent) bool {
        return switch (self) {
            .key => |code| switch (code) {
                .char => ev.code.eql(code) and !ev.modifiers.ctrl and !ev.modifiers.alt,
                else => ev.code.eql(code),
            },
            .ctrl => |code| ev.code.eql(code) and ev.modifiers.ctrl,
            .any => true,
            .char_no_mods => (ev.code == .char) and !ev.modifiers.ctrl and !ev.modifiers.alt,
        };
    }
};

pub const ModeMask = struct {
    bits: u8,

    pub const search: ModeMask = .{ .bits = 1 };
    pub const installed: ModeMask = .{ .bits = 2 };
    pub const updates: ModeMask = .{ .bits = 4 };
    pub const installed_updates: ModeMask = .{ .bits = 6 };

    pub fn contains(self: ModeMask, mode: Mode) bool {
        const b: u8 = switch (mode) {
            .search => 1,
            .installed => 2,
            .updates => 4,
        };
        return (self.bits & b) != 0;
    }
};

pub const ModalState = enum {
    editing,
    filtering,
    plain,
};

pub const PopupClass = enum {
    confirm,
    closable,
    help,
    history,
    palette,
};

pub const Guard = union(enum) {
    any,
    search,
    list,
    list_in: ModeMask,
    filter_open,
    editor_on,
    filter_on,
    plain,
    not_editing,
    popup_confirm,
    popup_closable,
    popup_help,
    popup_history,
    popup_palette,
    popup_any,

    pub fn check(self: Guard, ctx: Ctx) bool {
        return switch (self) {
            .any => true,
            .search => ctx.focus == .search,
            .list => ctx.focus == .list,
            .list_in => |m| ctx.focus == .list and m.contains(ctx.mode),
            .filter_open => ctx.filter_open,
            .editor_on => ctx.modal == .editing,
            .filter_on => ctx.modal == .filtering,
            .plain => ctx.modal == .plain,
            .not_editing => ctx.modal != null and ctx.modal.? != .editing,
            .popup_confirm => ctx.popup == .confirm,
            .popup_closable => ctx.popup != null and ctx.popup.? != .confirm,
            .popup_help => ctx.popup == .help,
            .popup_history => ctx.popup == .history,
            .popup_palette => ctx.popup == .palette,
            .popup_any => ctx.popup != null,
        };
    }
};

pub const Ctx = struct {
    mode: Mode = .search,
    focus: Focus = .list,
    popup: ?PopupClass = null,
    modal: ?ModalState = null,
    filter_open: bool = false,

    pub fn frame(mode: Mode, focus: Focus, filter_open: bool) Ctx {
        return .{ .mode = mode, .focus = focus, .filter_open = filter_open };
    }

    pub fn modalCtx(editing: bool, filtering: bool) Ctx {
        return .{ .modal = if (editing) .editing else if (filtering) .filtering else .plain };
    }

    pub fn popupCtx(class: PopupClass) Ctx {
        return .{ .popup = class };
    }
};

pub const Action = enum {
    close_popup_dismiss,
    toggle_help_popup,
    confirm_active,
    close_popup_simple,
    popup_scroll_up,
    popup_scroll_down,
    popup_page_up,
    popup_page_down,
    popup_scroll_top,
    popup_scroll_bottom,
    palette_type,
    palette_backspace,
    palette_move_up,
    palette_move_down,
    palette_execute,
    history_run,
    history_delete,
    list_page_up,
    list_page_down,
    list_home,
    list_end,
    open_op_log,
    open_history,
    palette_open,
    modal_cancel_editor,
    modal_clear_filter,
    modal_close,
    modal_move_prev,
    modal_move_next,
    modal_prev_group,
    modal_next_group,
    modal_filter_focus,
    modal_commit_editor,
    modal_leave_filter,
    modal_enter_row,
    modal_toggle_bool,
    modal_reset_row,
    modal_save,
    modal_edit_file,
    modal_type_editor,
    modal_type_filter,
    cycle_mode_next,
    cycle_mode_prev,
    open_popup_help,
    open_settings,
    confirm_refresh,
    quit,
    toggle_to_list,
    toggle_to_search,
    jump_to_search,
    submit_search,
    confirm_selected,
    upgrade_all,
    toggle_orphans,
    clean_preview,
    remove_selected,
    info_selected,
    move_prev,
    move_next,
    type_forced,
    type_search,
    type_from_list,
    toggle_filter,
    filter_cancel,
    filter_commit,
    filter_type,
    cycle_sort,
    cycle_theme,
    yank_name,
    list_top,
    list_bottom,
};

pub const Binding = struct {
    layer: Layer,
    keys: []const Press,
    guard: Guard,
    action: Action,
    hidden: bool = false,
};

fn pk(code: KeyCode) Press {
    return .{ .key = code };
}
fn pc(c: u21) Press {
    return .{ .key = .{ .char = c } };
}
fn pctrl(c: u21) Press {
    return .{ .ctrl = .{ .char = c } };
}

pub const bindings = [_]Binding{
    // ---- Popup layer ----
    .{ .layer = .popup, .keys = &.{pk(.esc)}, .guard = .popup_palette, .action = .close_popup_dismiss },
    .{ .layer = .popup, .keys = &.{pk(.enter)}, .guard = .popup_palette, .action = .palette_execute },
    .{ .layer = .popup, .keys = &.{pk(.backspace)}, .guard = .popup_palette, .action = .palette_backspace },
    .{ .layer = .popup, .keys = &.{ pk(.up), pctrl('k') }, .guard = .popup_palette, .action = .palette_move_up },
    .{ .layer = .popup, .keys = &.{ pk(.down), pctrl('j') }, .guard = .popup_palette, .action = .palette_move_down },
    .{ .layer = .popup, .keys = &.{.char_no_mods}, .guard = .popup_palette, .action = .palette_type },
    .{ .layer = .popup, .keys = &.{pk(.enter)}, .guard = .popup_history, .action = .history_run },
    .{ .layer = .popup, .keys = &.{pc('d')}, .guard = .popup_history, .action = .history_delete },
    .{ .layer = .popup, .keys = &.{ pk(.esc), pc('q') }, .guard = .popup_any, .action = .close_popup_dismiss },
    .{ .layer = .popup, .keys = &.{ pc('j'), pk(.down) }, .guard = .popup_any, .action = .popup_scroll_down },
    .{ .layer = .popup, .keys = &.{ pc('k'), pk(.up) }, .guard = .popup_any, .action = .popup_scroll_up },
    .{ .layer = .popup, .keys = &.{pk(.page_down)}, .guard = .popup_any, .action = .popup_page_down },
    .{ .layer = .popup, .keys = &.{pk(.page_up)}, .guard = .popup_any, .action = .popup_page_up },
    .{ .layer = .popup, .keys = &.{pc('g')}, .guard = .popup_any, .action = .popup_scroll_top },
    .{ .layer = .popup, .keys = &.{pc('G')}, .guard = .popup_any, .action = .popup_scroll_bottom },
    .{ .layer = .popup, .keys = &.{pc('?')}, .guard = .popup_help, .action = .toggle_help_popup },
    .{ .layer = .popup, .keys = &.{pk(.enter)}, .guard = .popup_confirm, .action = .confirm_active },
    .{ .layer = .popup, .keys = &.{pk(.enter)}, .guard = .popup_closable, .action = .close_popup_simple },
    .{ .layer = .popup, .keys = &.{ pc('y'), pc('Y') }, .guard = .popup_confirm, .action = .confirm_active },
    .{ .layer = .popup, .keys = &.{ pc('n'), pc('N') }, .guard = .popup_any, .action = .close_popup_simple },

    // ---- Modal layer (settings) ----
    .{ .layer = .modal, .keys = &.{pk(.esc)}, .guard = .editor_on, .action = .modal_cancel_editor },
    .{ .layer = .modal, .keys = &.{pk(.esc)}, .guard = .filter_on, .action = .modal_clear_filter },
    .{ .layer = .modal, .keys = &.{pk(.esc)}, .guard = .plain, .action = .modal_close },
    .{ .layer = .modal, .keys = &.{pc('S')}, .guard = .plain, .action = .modal_close },
    .{ .layer = .modal, .keys = &.{ pk(.up), pc('k') }, .guard = .not_editing, .action = .modal_move_prev },
    .{ .layer = .modal, .keys = &.{ pk(.down), pc('j') }, .guard = .not_editing, .action = .modal_move_next },
    .{ .layer = .modal, .keys = &.{ pk(.left), pc('h') }, .guard = .plain, .action = .modal_prev_group },
    .{ .layer = .modal, .keys = &.{ pk(.right), pc('l') }, .guard = .plain, .action = .modal_next_group },
    .{ .layer = .modal, .keys = &.{pc('/')}, .guard = .not_editing, .action = .modal_filter_focus },
    .{ .layer = .modal, .keys = &.{pk(.enter)}, .guard = .editor_on, .action = .modal_commit_editor },
    .{ .layer = .modal, .keys = &.{pk(.enter)}, .guard = .filter_on, .action = .modal_leave_filter },
    .{ .layer = .modal, .keys = &.{pk(.enter)}, .guard = .plain, .action = .modal_enter_row },
    .{ .layer = .modal, .keys = &.{pc(' ')}, .guard = .plain, .action = .modal_toggle_bool },
    .{ .layer = .modal, .keys = &.{pc('r')}, .guard = .plain, .action = .modal_reset_row },
    .{ .layer = .modal, .keys = &.{pc('s')}, .guard = .plain, .action = .modal_save },
    .{ .layer = .modal, .keys = &.{pc('e')}, .guard = .plain, .action = .modal_edit_file },
    .{ .layer = .modal, .keys = &.{.any}, .guard = .editor_on, .action = .modal_type_editor, .hidden = true },
    .{ .layer = .modal, .keys = &.{.any}, .guard = .filter_on, .action = .modal_type_filter, .hidden = true },

    // ---- Frame layer ----
    .{ .layer = .frame, .keys = &.{pk(.esc)}, .guard = .filter_open, .action = .filter_cancel, .hidden = true },
    .{ .layer = .frame, .keys = &.{pk(.enter)}, .guard = .filter_open, .action = .filter_commit, .hidden = true },
    .{ .layer = .frame, .keys = &.{.any}, .guard = .filter_open, .action = .filter_type, .hidden = true },
    .{ .layer = .frame, .keys = &.{pk(.tab)}, .guard = .any, .action = .cycle_mode_next },
    .{ .layer = .frame, .keys = &.{pk(.back_tab)}, .guard = .any, .action = .cycle_mode_prev },
    .{ .layer = .frame, .keys = &.{pc('?')}, .guard = .list, .action = .open_popup_help },
    .{ .layer = .frame, .keys = &.{pc('S')}, .guard = .list, .action = .open_settings },
    .{ .layer = .frame, .keys = &.{pc('F')}, .guard = .list, .action = .toggle_filter },
    .{ .layer = .frame, .keys = &.{pc('T')}, .guard = .list, .action = .cycle_sort },
    .{ .layer = .frame, .keys = &.{pc('y')}, .guard = .list, .action = .yank_name },
    .{ .layer = .frame, .keys = &.{pc('g')}, .guard = .list, .action = .list_top },
    .{ .layer = .frame, .keys = &.{pc('G')}, .guard = .list, .action = .list_bottom },
    .{ .layer = .frame, .keys = &.{pk(.page_down)}, .guard = .list, .action = .list_page_down },
    .{ .layer = .frame, .keys = &.{pk(.page_up)}, .guard = .list, .action = .list_page_up },
    .{ .layer = .frame, .keys = &.{pk(.end)}, .guard = .list, .action = .list_end },
    .{ .layer = .frame, .keys = &.{pk(.home)}, .guard = .list, .action = .list_home },
    .{ .layer = .frame, .keys = &.{pc('L')}, .guard = .list, .action = .open_op_log },
    .{ .layer = .frame, .keys = &.{pc('H')}, .guard = .list, .action = .open_history },
    .{ .layer = .frame, .keys = &.{pctrl('p')}, .guard = .any, .action = .palette_open },
    .{ .layer = .frame, .keys = &.{pctrl('t')}, .guard = .any, .action = .cycle_theme },
    .{ .layer = .frame, .keys = &.{ pc('r'), pc('R') }, .guard = .list, .action = .confirm_refresh },
    .{ .layer = .frame, .keys = &.{pk(.{ .f = 5 })}, .guard = .any, .action = .confirm_refresh },
    .{ .layer = .frame, .keys = &.{ pctrl('r'), pctrl('R') }, .guard = .any, .action = .confirm_refresh },
    .{ .layer = .frame, .keys = &.{pc('q')}, .guard = .list, .action = .quit },
    .{ .layer = .frame, .keys = &.{pctrl('c')}, .guard = .any, .action = .quit },
    .{ .layer = .frame, .keys = &.{pk(.esc)}, .guard = .search, .action = .toggle_to_list },
    .{ .layer = .frame, .keys = &.{pk(.esc)}, .guard = .list, .action = .toggle_to_search },
    .{ .layer = .frame, .keys = &.{pc('/')}, .guard = .any, .action = .jump_to_search },
    .{ .layer = .frame, .keys = &.{pk(.enter)}, .guard = .search, .action = .submit_search },
    .{ .layer = .frame, .keys = &.{pk(.enter)}, .guard = .list, .action = .confirm_selected },
    .{ .layer = .frame, .keys = &.{pc('U')}, .guard = .{ .list_in = ModeMask.updates }, .action = .upgrade_all },
    .{ .layer = .frame, .keys = &.{ pc('o'), pc('O') }, .guard = .{ .list_in = ModeMask.installed }, .action = .toggle_orphans },
    .{ .layer = .frame, .keys = &.{ pc('c'), pc('C') }, .guard = .{ .list_in = ModeMask.installed_updates }, .action = .clean_preview },
    .{ .layer = .frame, .keys = &.{ pk(.delete), pk(.backspace) }, .guard = .{ .list_in = ModeMask.installed }, .action = .remove_selected, .hidden = true },
    .{ .layer = .frame, .keys = &.{ pc('d'), pc('D'), pc('x'), pc('X') }, .guard = .{ .list_in = ModeMask.installed }, .action = .remove_selected },
    .{ .layer = .frame, .keys = &.{ pc('i'), pc('I') }, .guard = .list, .action = .info_selected },
    .{ .layer = .frame, .keys = &.{ pc('i'), pc('I') }, .guard = .search, .action = .type_forced },
    .{ .layer = .frame, .keys = &.{ pk(.up), pc('k') }, .guard = .list, .action = .move_prev },
    .{ .layer = .frame, .keys = &.{ pk(.up), pc('k') }, .guard = .search, .action = .type_forced },
    .{ .layer = .frame, .keys = &.{ pk(.down), pc('j') }, .guard = .list, .action = .move_next },
    .{ .layer = .frame, .keys = &.{ pk(.down), pc('j') }, .guard = .search, .action = .type_forced },
    .{ .layer = .frame, .keys = &.{.any}, .guard = .search, .action = .type_search, .hidden = true },
    .{ .layer = .frame, .keys = &.{.char_no_mods}, .guard = .list, .action = .type_from_list, .hidden = true },
};

pub fn resolve(layer: Layer, ctx: Ctx, ev: KeyEvent) ?Action {
    for (bindings) |b| {
        if (b.layer != layer) continue;
        if (!b.guard.check(ctx)) continue;
        for (b.keys) |p| {
            if (p.matches(ev)) return b.action;
        }
    }
    return null;
}

// ---- Generated footer legend & `?` help lines ------------------------------

const Slot = struct {
    mode: Mode,
    focus: Focus,
    action: Action,
    token: []const u8,
};

const footer_tokens = [_]Slot{
    // Search focus
    .{ .mode = .search, .focus = .search, .action = .submit_search, .token = "Enter:search" },
    .{ .mode = .installed, .focus = .search, .action = .submit_search, .token = "Enter:filter" },
    .{ .mode = .updates, .focus = .search, .action = .submit_search, .token = "Enter:filter" },
    .{ .mode = .installed, .focus = .search, .action = .toggle_orphans, .token = "o:orphans" },
    .{ .mode = .updates, .focus = .search, .action = .upgrade_all, .token = "U:upgrade-all" },
    .{ .mode = .search, .focus = .search, .action = .confirm_refresh, .token = "F5:refresh" },
    .{ .mode = .installed, .focus = .search, .action = .confirm_refresh, .token = "F5:refresh" },
    .{ .mode = .updates, .focus = .search, .action = .confirm_refresh, .token = "F5:refresh" },
    .{ .mode = .search, .focus = .search, .action = .toggle_to_list, .token = "Esc:list" },
    .{ .mode = .installed, .focus = .search, .action = .toggle_to_list, .token = "Esc:list" },
    .{ .mode = .updates, .focus = .search, .action = .toggle_to_list, .token = "Esc:list" },
    .{ .mode = .search, .focus = .search, .action = .cycle_mode_next, .token = "Tab:remover" },
    .{ .mode = .installed, .focus = .search, .action = .cycle_mode_next, .token = "Tab:updates" },
    .{ .mode = .updates, .focus = .search, .action = .cycle_mode_next, .token = "Tab:search" },
    .{ .mode = .search, .focus = .search, .action = .open_popup_help, .token = "?:help" },
    .{ .mode = .installed, .focus = .search, .action = .open_popup_help, .token = "?:help" },
    .{ .mode = .updates, .focus = .search, .action = .open_popup_help, .token = "?:help" },
    .{ .mode = .search, .focus = .search, .action = .quit, .token = "Ctrl+C:quit" },
    .{ .mode = .installed, .focus = .search, .action = .quit, .token = "Ctrl+C:quit" },
    .{ .mode = .updates, .focus = .search, .action = .quit, .token = "Ctrl+C:quit" },
    // List focus
    .{ .mode = .search, .focus = .list, .action = .move_prev, .token = "↑↓/j k:move" },
    .{ .mode = .installed, .focus = .list, .action = .move_prev, .token = "↑↓/j k:move" },
    .{ .mode = .updates, .focus = .list, .action = .move_prev, .token = "↑↓/j k:move" },
    .{ .mode = .installed, .focus = .list, .action = .confirm_selected, .token = "Enter/d:remove" },
    .{ .mode = .search, .focus = .list, .action = .confirm_selected, .token = "Enter:install" },
    .{ .mode = .updates, .focus = .list, .action = .confirm_selected, .token = "Enter:upgrade-one" },
    .{ .mode = .installed, .focus = .list, .action = .toggle_orphans, .token = "o:orphans" },
    .{ .mode = .updates, .focus = .list, .action = .upgrade_all, .token = "U:upgrade-all" },
    .{ .mode = .installed, .focus = .list, .action = .clean_preview, .token = "c:clean" },
    .{ .mode = .updates, .focus = .list, .action = .clean_preview, .token = "c:clean" },
    .{ .mode = .search, .focus = .list, .action = .info_selected, .token = "i:info" },
    .{ .mode = .installed, .focus = .list, .action = .info_selected, .token = "i:info" },
    .{ .mode = .updates, .focus = .list, .action = .info_selected, .token = "i:info" },
    .{ .mode = .search, .focus = .list, .action = .confirm_refresh, .token = "r/F5:refresh" },
    .{ .mode = .search, .focus = .list, .action = .open_settings, .token = "S:settings" },
    .{ .mode = .installed, .focus = .list, .action = .open_settings, .token = "S:settings" },
    .{ .mode = .updates, .focus = .list, .action = .open_settings, .token = "S:settings" },
    .{ .mode = .search, .focus = .list, .action = .toggle_filter, .token = "F:filter" },
    .{ .mode = .installed, .focus = .list, .action = .toggle_filter, .token = "F:filter" },
    .{ .mode = .updates, .focus = .list, .action = .toggle_filter, .token = "F:filter" },
    .{ .mode = .search, .focus = .list, .action = .cycle_sort, .token = "T:sort" },
    .{ .mode = .installed, .focus = .list, .action = .cycle_sort, .token = "T:sort" },
    .{ .mode = .updates, .focus = .list, .action = .cycle_sort, .token = "T:sort" },
    .{ .mode = .search, .focus = .list, .action = .yank_name, .token = "y:yank" },
    .{ .mode = .installed, .focus = .list, .action = .yank_name, .token = "y:yank" },
    .{ .mode = .updates, .focus = .list, .action = .yank_name, .token = "y:yank" },
    .{ .mode = .search, .focus = .list, .action = .list_top, .token = "g/G:top/bot" },
    .{ .mode = .search, .focus = .list, .action = .list_page_down, .token = "PageUp/PageDown:page" },
    .{ .mode = .search, .focus = .list, .action = .list_home, .token = "Home/End:edges" },
    .{ .mode = .search, .focus = .list, .action = .open_op_log, .token = "L:log" },
    .{ .mode = .search, .focus = .list, .action = .open_history, .token = "H:history" },
    .{ .mode = .search, .focus = .list, .action = .palette_open, .token = "Ctrl+P:commands" },
    .{ .mode = .installed, .focus = .list, .action = .list_top, .token = "g/G:top/bot" },
    .{ .mode = .installed, .focus = .list, .action = .list_page_down, .token = "PageUp/PageDown:page" },
    .{ .mode = .installed, .focus = .list, .action = .list_home, .token = "Home/End:edges" },
    .{ .mode = .installed, .focus = .list, .action = .open_op_log, .token = "L:log" },
    .{ .mode = .installed, .focus = .list, .action = .open_history, .token = "H:history" },
    .{ .mode = .installed, .focus = .list, .action = .palette_open, .token = "Ctrl+P:commands" },
    .{ .mode = .updates, .focus = .list, .action = .list_top, .token = "g/G:top/bot" },
    .{ .mode = .updates, .focus = .list, .action = .list_page_down, .token = "PageUp/PageDown:page" },
    .{ .mode = .updates, .focus = .list, .action = .list_home, .token = "Home/End:edges" },
    .{ .mode = .updates, .focus = .list, .action = .open_op_log, .token = "L:log" },
    .{ .mode = .updates, .focus = .list, .action = .open_history, .token = "H:history" },
    .{ .mode = .updates, .focus = .list, .action = .palette_open, .token = "Ctrl+P:commands" },
    .{ .mode = .search, .focus = .list, .action = .cycle_mode_next, .token = "Tab:remover" },
    .{ .mode = .installed, .focus = .list, .action = .cycle_mode_next, .token = "Tab:updates" },
    .{ .mode = .updates, .focus = .list, .action = .cycle_mode_next, .token = "Tab:search" },
    .{ .mode = .search, .focus = .list, .action = .open_popup_help, .token = "?:help" },
    .{ .mode = .installed, .focus = .list, .action = .open_popup_help, .token = "?:help" },
    .{ .mode = .updates, .focus = .list, .action = .open_popup_help, .token = "?:help" },
    .{ .mode = .search, .focus = .list, .action = .quit, .token = "q:quit" },
    .{ .mode = .installed, .focus = .list, .action = .quit, .token = "q:quit" },
    .{ .mode = .updates, .focus = .list, .action = .quit, .token = "q:quit" },
};

fn footerPriority(a: Action) u8 {
    return switch (a) {
        .confirm_selected, .submit_search => 1,
        .cycle_mode_next, .cycle_mode_prev => 2,
        .open_popup_help => 3,
        .quit => 4,
        .info_selected, .toggle_filter, .open_settings => 5,
        else => 6,
    };
}

fn buildLegendLine(allocator: std.mem.Allocator, toks: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, ' ');
    for (toks, 0..) |t, i| {
        if (i > 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, t);
    }
    try out.append(allocator, ' ');
    return try out.toOwnedSlice(allocator);
}

pub fn footerLegendForWidth(allocator: std.mem.Allocator, mode: Mode, focus: Focus, width: usize) ![]u8 {
    var slots_buf: [32]Slot = undefined;
    var n_slots: usize = 0;
    for (footer_tokens) |s| {
        if (s.mode == mode and s.focus == focus and n_slots < slots_buf.len) {
            slots_buf[n_slots] = s;
            n_slots += 1;
        }
    }
    const slots = slots_buf[0..n_slots];

    var toks_buf: [33][]const u8 = undefined;
    for (slots, 0..) |s, i| toks_buf[i] = s.token;

    const full = try buildLegendLine(allocator, toks_buf[0..n_slots]);
    if (vx_runtime.displayWidth(full) <= width) return full;
    allocator.free(full);

    var kept_buf: [32]usize = undefined;
    var n_kept: usize = n_slots;
    for (0..n_slots) |i| kept_buf[i] = i;

    while (true) {
        for (0..n_kept) |i| toks_buf[i] = slots[kept_buf[i]].token;
        toks_buf[n_kept] = "?:more";
        const cand = try buildLegendLine(allocator, toks_buf[0 .. n_kept + 1]);
        if (vx_runtime.displayWidth(cand) <= width or n_kept == 0) return cand;
        allocator.free(cand);

        // Evict highest (priority, slot_index)
        var best_pos: usize = 0;
        var best_prio: u8 = footerPriority(slots[kept_buf[0]].action);
        var best_slot: usize = kept_buf[0];
        for (1..n_kept) |k| {
            const si = kept_buf[k];
            const pr = footerPriority(slots[si].action);
            if (pr > best_prio or (pr == best_prio and si > best_slot)) {
                best_pos = k;
                best_prio = pr;
                best_slot = si;
            }
        }
        std.mem.copyForwards(usize, kept_buf[best_pos .. n_kept - 1], kept_buf[best_pos + 1 .. n_kept]);
        n_kept -= 1;
    }
}

pub const help_sections = [_][]const []const u8{
    &.{
        "Tab / BackTab : cycle Search -> Installed -> Updates",
        "F5 / Ctrl+R   : refresh sync DBs (confirm, anywhere)",
    },
    &.{
        "Search    : type+Enter search, ↑↓ move, Enter install,",
        "              i info+deps, r refresh (list)",
    },
    &.{
        "Installed : filter, Enter/d/x remove, o orphans-only,",
        "              c clean cache, i info, r refresh (list)",
    },
    &.{
        "Updates   : filter, Enter upgrade-one, U upgrade-all,",
        "              c clean cache, i info",
    },
    &.{"Global    : / search, Esc toggle, ? help, q quit (list)"},
    &.{
        "Filter    : F narrows the visible results (list focus) — type",
        "            live, Enter arms it sticky, Esc/F clears, works",
        "            with CJK names; the list never reorders",
    },
    &.{
        "Sort      : T cycles arrival → name → repo → version → votes",
        "            (idle only — while loading it waits: no sort",
        "            flashes into a half-generated list)",
    },
    &.{
        "Rows      : g/G walk to the top/bottom of the current view",
        "            PageUp/PageDown page, Home/End jump to the edges,",
        "            y copies the focused name via OSC 52 (needs a",
        "            cooperating terminal — some panels simply eat it)",
    },
    &.{"Popups    : j/k or PageUp/PageDown scroll long popups, g/G top/bottom"},
    &.{
        "Feedback  : L operation log, H query history, Ctrl+P command palette",
        "            Ctrl+T cycles color theme live (Tokyo Night, Catppuccin, Nord, Gruvbox, HC)",
        "Palette   : type to filter, Backspace edits, j/k select, Enter run,",
        "            Esc closes (every command is an existing key binding)",
    },
    &.{
        "Settings  : S opens the settings modal (list focus) — every",
        "            config key: / filter, Space toggle, Enter edit,",
        "            r reset, s save (user file), e $EDITOR, ←→ categories",
    },
    &.{"Press Esc/q/Enter/? to close"},
};

pub fn helpLinesWith(allocator: std.mem.Allocator, note: ?[]const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |l| allocator.free(l);
        out.deinit(allocator);
    }
    const last = help_sections.len - 1;
    for (help_sections, 0..) |sec, i| {
        if (i == 1 or i == last) {
            try out.append(allocator, try allocator.dupe(u8, ""));
        }
        for (sec) |line| {
            try out.append(allocator, try allocator.dupe(u8, line));
        }
    }
    if (note) |n| {
        try out.append(allocator, try allocator.dupe(u8, ""));
        try out.append(allocator, try std.fmt.allocPrint(allocator, "Debug: {s}", .{n}));
    }
    return out;
}

pub const PaletteCommand = struct {
    label: []const u8,
    keys: []u8,
    action: Action,
};

pub fn freePaletteCommands(allocator: std.mem.Allocator, list: *std.ArrayList(PaletteCommand)) void {
    for (list.items) |cmd| allocator.free(cmd.keys);
    list.deinit(allocator);
}

fn actionLabel(a: Action) []const u8 {
    return switch (a) {
        .submit_search => "Search",
        .confirm_selected => "Install / remove / upgrade selected",
        .cycle_mode_next, .cycle_mode_prev => "Cycle mode",
        .open_popup_help => "Help",
        .open_settings => "Settings",
        .confirm_refresh => "Refresh databases",
        .quit => "Quit",
        .toggle_to_list, .toggle_to_search => "Toggle focus",
        .jump_to_search => "Focus search",
        .upgrade_all => "Upgrade all",
        .toggle_orphans => "Toggle orphans",
        .clean_preview => "Clean cache",
        .remove_selected => "Remove selected",
        .info_selected => "Package info",
        .move_prev => "Previous row",
        .move_next => "Next row",
        .list_top, .list_home => "First row",
        .list_bottom, .list_end => "Last row",
        .list_page_up => "Page up",
        .list_page_down => "Page down",
        .toggle_filter => "Filter results",
        .filter_cancel => "Clear filter",
        .cycle_sort => "Cycle sort",
        .cycle_theme => "Cycle color theme",
        .yank_name => "Copy package name",
        .open_op_log => "Operation log",
        .open_history => "Query history",
        .palette_open => "Command palette",
        else => @tagName(a),
    };
}

fn appendPressLabel(allocator: std.mem.Allocator, out: *std.ArrayList(u8), p: Press) !void {
    switch (p) {
        .key => |code| switch (code) {
            .char => |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                try out.appendSlice(allocator, buf[0..n]);
            },
            .up => try out.appendSlice(allocator, "Up"),
            .down => try out.appendSlice(allocator, "Down"),
            .left => try out.appendSlice(allocator, "Left"),
            .right => try out.appendSlice(allocator, "Right"),
            .esc => try out.appendSlice(allocator, "Esc"),
            .enter => try out.appendSlice(allocator, "Enter"),
            .tab => try out.appendSlice(allocator, "Tab"),
            .back_tab => try out.appendSlice(allocator, "BackTab"),
            .page_up => try out.appendSlice(allocator, "PageUp"),
            .page_down => try out.appendSlice(allocator, "PageDown"),
            .home => try out.appendSlice(allocator, "Home"),
            .end => try out.appendSlice(allocator, "End"),
            .backspace => try out.appendSlice(allocator, "Backspace"),
            .delete => try out.appendSlice(allocator, "Delete"),
            .f => |n| {
                const s = try std.fmt.allocPrint(allocator, "F{d}", .{n});
                defer allocator.free(s);
                try out.appendSlice(allocator, s);
            },
        },
        .ctrl => |code| switch (code) {
            .char => |cp| {
                const ch: u8 = if (cp < 128) std.ascii.toUpper(@intCast(cp)) else '?';
                const s = try std.fmt.allocPrint(allocator, "Ctrl+{c}", .{ch});
                defer allocator.free(s);
                try out.appendSlice(allocator, s);
            },
            else => try out.appendSlice(allocator, "Ctrl+?"),
        },
        .any => try out.appendSlice(allocator, "any key"),
        .char_no_mods => try out.appendSlice(allocator, "letter"),
    }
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

pub fn paletteCommands(allocator: std.mem.Allocator, query: []const u8) !std.ArrayList(PaletteCommand) {
    const needle = std.mem.trim(u8, query, " \t\r\n");
    var seen: std.ArrayList(Action) = .empty;
    defer seen.deinit(allocator);
    var out: std.ArrayList(PaletteCommand) = .empty;
    errdefer freePaletteCommands(allocator, &out);

    for (bindings) |b| {
        if (b.layer != .frame or b.hidden) continue;
        var dup = false;
        for (seen.items) |a| {
            if (a == b.action) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        try seen.append(allocator, b.action);

        const label = actionLabel(b.action);
        var ks: std.ArrayList(u8) = .empty;
        errdefer ks.deinit(allocator);
        for (b.keys, 0..) |p, idx| {
            if (idx > 0) try ks.append(allocator, '/');
            try appendPressLabel(allocator, &ks, p);
        }
        if (needle.len > 0 and !containsCi(label, needle) and !containsCi(ks.items, needle)) {
            ks.deinit(allocator);
            continue;
        }
        const owned_k = try ks.toOwnedSlice(allocator);
        errdefer allocator.free(owned_k);
        try out.append(allocator, .{ .label = label, .keys = owned_k, .action = b.action });
    }
    return out;
}

test "keys resolve layers, width-aware footer legend, and palette derivation" {
    const gpa = std.testing.allocator;

    try std.testing.expectEqual(Action.quit, resolve(.frame, Ctx.frame(.search, .list, false), .{ .code = .{ .char = 'q' } }).?);
    try std.testing.expectEqual(Action.type_search, resolve(.frame, Ctx.frame(.search, .search, false), .{ .code = .{ .char = 'q' } }).?);
    try std.testing.expectEqual(Action.close_popup_dismiss, resolve(.popup, Ctx.popupCtx(.help), .{ .code = .{ .char = 'q' } }).?);
    try std.testing.expectEqual(Action.modal_save, resolve(.modal, Ctx.modalCtx(false, false), .{ .code = .{ .char = 's' } }).?);
    try std.testing.expectEqual(Action.modal_type_editor, resolve(.modal, Ctx.modalCtx(true, false), .{ .code = .{ .char = 's' } }).?);

    const f60 = try footerLegendForWidth(gpa, .search, .search, 60);
    defer gpa.free(f60);
    try std.testing.expectEqualStrings(" Enter:search Tab:remover ?:help Ctrl+C:quit ?:more ", f60);

    const leg80 = try footerLegendForWidth(gpa, .search, .list, 80);
    defer gpa.free(leg80);
    try std.testing.expectEqualStrings(" Enter:install i:info S:settings F:filter Tab:remover ?:help q:quit ?:more ", leg80);

    var pal = try paletteCommands(gpa, "settings");
    defer freePaletteCommands(gpa, &pal);
    try std.testing.expect(pal.items.len >= 1);
    try std.testing.expectEqual(Action.open_settings, pal.items[0].action);

    // Phase 3: typing 'j'/'k' in command palette types into query instead of moving selection;
    // Ctrl+J/Ctrl+K and Up/Down still navigate; Ctrl+Q must not match plain 'q'.
    const pctx = Ctx.popupCtx(.palette);
    try std.testing.expectEqual(Action.palette_type, resolve(.popup, pctx, .{ .code = .{ .char = 'j' } }).?);
    try std.testing.expectEqual(Action.palette_type, resolve(.popup, pctx, .{ .code = .{ .char = 'k' } }).?);
    try std.testing.expectEqual(Action.palette_move_down, resolve(.popup, pctx, .{ .code = .{ .char = 'j' }, .modifiers = .{ .ctrl = true } }).?);
    try std.testing.expectEqual(Action.palette_move_up, resolve(.popup, pctx, .{ .code = .up }).?);
    try std.testing.expect(resolve(.frame, Ctx.frame(.search, .list, false), .{ .code = .{ .char = 'q' }, .modifiers = .{ .ctrl = true } }) == null);
    try std.testing.expect(resolve(.modal, Ctx.modalCtx(false, false), .{ .code = .{ .char = 's' }, .modifiers = .{ .alt = true } }) == null);
}
