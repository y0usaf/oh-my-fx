pub const active_ms: i32 = 8;
pub const focused_ms: i32 = 1;
pub const idle_ms: i32 = 250;
pub const idle_wasm_ms: i32 = 16;

pub const Facts = struct {
    next_iteration_due: bool = false,
    first_frame_pending: bool = false,
    auth_refresh_active: bool = false,
    skills_refresh_active: bool = false,
    transcript_page_work_active: bool = false,
    file_listing_hold_pending: bool = false,
    pending_input_restore_active: bool = false,
    render_pending: bool = false,
    animation_visible: bool = false,
    pacer_pending: bool = false,
    agent_active: bool = false,
    input_pending: bool = false,
    gesture_armed: bool = false,
    resize_pending: bool = false,
    open_ui_waiting: bool = false,

    fn focused(self: Facts) bool {
        return self.first_frame_pending or
            self.auth_refresh_active or
            self.skills_refresh_active or
            self.transcript_page_work_active or
            self.file_listing_hold_pending or
            self.pending_input_restore_active;
    }

    fn active(self: Facts) bool {
        return self.render_pending or
            self.animation_visible or
            self.pacer_pending or
            self.agent_active or
            self.input_pending or
            self.gesture_armed or
            self.resize_pending or
            self.open_ui_waiting;
    }
};

pub fn timeoutMs(facts: Facts) i32 {
    if (facts.next_iteration_due) return 0;
    if (facts.focused()) return @min(active_ms, focused_ms);
    if (facts.active()) return active_ms;
    return idle_ms;
}
