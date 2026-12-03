const std = @import("std");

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

test "a cut reply runs its complete calls, asks for smaller steps or the rest, and ends on the third in a row" {
    const Case = struct { earlier: usize, complete: usize, admitted: bool = true, cut: usize, text: bool = false, provider: bool = false, step_left: bool = true, expected: Action };
    const cases = [_]Case{
        .{ .earlier = 0, .complete = 0, .cut = 0, .text = true, .expected = .continue_text },
        .{ .earlier = 1, .complete = 0, .cut = 0, .text = true, .expected = .continue_text },
        .{ .earlier = 0, .complete = 0, .cut = 0, .expected = .act_now },
        .{ .earlier = 1, .complete = 0, .cut = 0, .expected = .act_now },
        .{ .earlier = 2, .complete = 0, .cut = 0, .text = true, .expected = .end_turn },
        .{ .earlier = 2, .complete = 0, .cut = 0, .expected = .end_turn },
        .{ .earlier = 0, .complete = 0, .cut = 0, .text = true, .step_left = false, .expected = .end_turn },
        .{ .earlier = 0, .complete = 0, .cut = 0, .step_left = false, .expected = .end_turn },
        .{ .earlier = 0, .complete = 0, .cut = 0, .text = true, .provider = true, .expected = .end_turn },
        .{ .earlier = 0, .complete = 3, .cut = 1, .expected = .run_complete_calls },
        .{ .earlier = 1, .complete = 1, .cut = 0, .step_left = false, .expected = .run_complete_calls },
        .{ .earlier = 0, .complete = 0, .cut = 1, .expected = .ask_smaller_steps },
        .{ .earlier = 0, .complete = 0, .cut = 1, .text = true, .expected = .ask_smaller_steps },
        .{ .earlier = 1, .complete = 0, .cut = 1, .expected = .ask_smaller_steps },
        .{ .earlier = 0, .complete = 2, .admitted = false, .cut = 0, .expected = .ask_smaller_steps },
        .{ .earlier = 0, .complete = 2, .admitted = false, .cut = 1, .step_left = false, .expected = .end_turn },
        .{ .earlier = 0, .complete = 0, .cut = 1, .step_left = false, .expected = .end_turn },
        .{ .earlier = 2, .complete = 4, .cut = 1, .expected = .end_turn },
        .{ .earlier = 2, .complete = 0, .cut = 1, .expected = .end_turn },
        .{ .earlier = 0, .complete = 1, .cut = 0, .provider = true, .expected = .end_turn },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, decide(.{
        .earlier_cuts = case.earlier,
        .complete_calls = case.complete,
        .complete_calls_admitted = case.admitted,
        .cut_calls = case.cut,
        .text = case.text,
        .provider_executed = case.provider,
        .step_left = case.step_left,
    }));
}
