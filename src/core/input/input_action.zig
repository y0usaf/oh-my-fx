const std = @import("std");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const approval_decision = @import("../permissions/approval_decision.zig");

pub const MouseWheel = enum {
    up,
    down,
};

pub const MousePointerKind = enum {
    press,
    drag,
    release,
};

pub const MousePointer = struct {
    kind: MousePointerKind,
    column: u16,
    row: u16,
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

pub const MoveKind = enum {
    character_left,
    character_right,
    word_left,
    word_right,
    line_start,
    line_end,
    draft_start,
    draft_end,
    paragraph_up,
    paragraph_down,
    visual_up,
    visual_down,
    page_up,
    page_down,
};

pub const MoveIntent = struct {
    kind: MoveKind,
    extend_selection: bool = false,
};

pub const ShortcutAction = union(enum) {
    move: MoveIntent,
    select_all,
    copy_selection,
    cut_selection,
    undo,
    redo,
    history_next,
    delete_backward,
    delete_forward,
    delete_word_left,
    delete_whitespace_word_left,
    delete_word_right,
    delete_to_line_start,
    delete_to_line_end,
    yank,
    redraw,
    insert_newline,
};

pub const Action = union(enum) {
    cursor_up,
    cursor_down,
    cursor_left,
    cursor_right,
    word_left,
    word_right,
    home,
    end,
    page_up,
    page_down,
    mouse_wheel: MouseWheel,
    mouse_pointer: MousePointer,
    delete_next,
    delete_word_left,
    delete_word_right,
    delete_to_line_start,
    delete_to_line_end,
    toggle_full_transcript,
    toggle_permission_mode,
    open_all_sessions,
    open_model_catalog,
    cycle_effort,
    open_agent_list,
    insert_newline,
    paste_start,
    paste_end,
    composer_shortcut: ShortcutAction,
    remapped_byte: u8,
    escape,
    ignore,
};

pub const RawTerminalInput = struct {
    byte: u8,
    composer_shortcut: ?ShortcutAction = null,
    approval_action: ?approval_decision.Action = null,
    question_action: ?question_prompt.Action = null,
};

pub const DecodedTerminalAction = struct {
    action: Action,
    composer_shortcut: ?ShortcutAction = null,
    approval_focused_edit: ?approval_decision.DraftAction = null,
    question_action: ?question_prompt.Action = null,
    cancel_pending: bool = false,
};

pub const TerminalInputEvent = union(enum) {
    paste_byte: u8,
    raw: RawTerminalInput,
    action: DecodedTerminalAction,
};

pub const TerminalDecodeContext = struct {
    now_ms: i64,
    paste_active: bool,
    cancel_pending: bool,
    question_freeform_selected: bool = false,
};

pub const TerminalInputIngress = struct {
    event: ?TerminalInputEvent = null,
    chord: ?shortcut_rules.Chord = null,
    interrupts_pending_text: bool = false,
    replay_byte_after_routing: ?u8 = null,

    pub fn setEvent(self: *TerminalInputIngress, event: TerminalInputEvent) void {
        std.debug.assert(self.event == null);
        self.event = event;
    }

    pub fn has_routing_work(self: TerminalInputIngress) bool {
        return self.event != null or
            self.interrupts_pending_text or
            self.replay_byte_after_routing != null;
    }
};

test "TerminalInputIngress reports only effectful routing work" {
    try std.testing.expect(!(TerminalInputIngress{}).has_routing_work());
    try std.testing.expect((TerminalInputIngress{
        .event = .{ .paste_byte = 'x' },
    }).has_routing_work());
    try std.testing.expect((TerminalInputIngress{
        .interrupts_pending_text = true,
    }).has_routing_work());
    try std.testing.expect((TerminalInputIngress{
        .replay_byte_after_routing = 0x1b,
    }).has_routing_work());
}
