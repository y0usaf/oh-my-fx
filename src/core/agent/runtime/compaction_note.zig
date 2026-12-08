const std = @import("std");
const Allocator = std.mem.Allocator;
const stream_provider = @import("../stream_provider.zig");
const text_utils = @import("../../shared/text_utils.zig");

pub const CancelHint = enum {
    escape_key,
    stop_prompt,

    fn sentence(self: CancelHint) []const u8 {
        return switch (self) {
            .escape_key => "Press Esc to cancel.",
            .stop_prompt => "Stop this prompt to cancel.",
        };
    }
};

pub fn manualCompactionNote(alloc: Allocator, route: stream_provider.Provider, model: []const u8, hint: CancelHint) Allocator.Error!?[]u8 {
    if (!route.fromOpenAIOrAnthropic(model)) return null;
    return try alloc.print(
        "Compaction can drop the saved thinking of {f}, so the next reply may miss some context. {s}",
        .{ text_utils.terminalSafe(model), hint.sentence() },
    );
}
