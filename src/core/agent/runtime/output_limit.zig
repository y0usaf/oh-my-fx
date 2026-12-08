pub const max_notes_in_a_row: usize = 2;

pub const Reply = struct {
    earlier_cuts: usize,
    complete_calls: usize,
    complete_calls_admitted: bool,
    cut_calls: usize,
    text: bool,
    provider_executed: bool,
    step_left: bool,
};

pub const Action = enum {
    run_complete_calls,
    ask_smaller_steps,
    continue_text,
    act_now,
    end_turn,
};

pub fn decide(reply: Reply) Action {
    if (reply.provider_executed) return .end_turn;
    if (reply.earlier_cuts >= max_notes_in_a_row) return .end_turn;
    const tool_cut = reply.complete_calls > 0 or reply.cut_calls > 0;
    if (reply.complete_calls > 0 and reply.complete_calls_admitted) return .run_complete_calls;
    if (!reply.step_left) return .end_turn;
    if (tool_cut) return .ask_smaller_steps;
    return if (reply.text) .continue_text else .act_now;
}
