const std = @import("std");

pub const Stop = enum {
    interrupted,
    yielded,
};

pub const Answer = enum {
    recorded,
    may_have_partly_run,
};

pub const Recorded = enum { recorded, unrecorded };

pub fn answer(recorded: Recorded) Answer {
    return switch (recorded) {
        .recorded => .recorded,
        .unrecorded => .may_have_partly_run,
    };
}

pub const Notice = enum {
    none,
    resumed,
};

pub const Told = enum { told, untold };

pub fn notice(stop: Stop, told: Told) Notice {
    if (told == .told) return .none;
    return switch (stop) {
        .interrupted => .resumed,
        .yielded => .none,
    };
}

pub const resume_notice = "Resuming from unexpected session interruption.";

pub const unfinished_call_output = "fx stopped while this tool was running, so it may have partly run. Check its effects before running it again.";

test "continuation: a recorded call keeps its result and any other may have partly run" {
    try std.testing.expectEqual(Answer.recorded, answer(.recorded));
    try std.testing.expectEqual(Answer.may_have_partly_run, answer(.unrecorded));
}

test "continuation: an interrupted turn reads the resume notice once" {
    try std.testing.expectEqual(Notice.resumed, notice(.interrupted, .untold));
    try std.testing.expectEqual(Notice.none, notice(.interrupted, .told));
}

test "continuation: a yielded turn reads no notice" {
    try std.testing.expectEqual(Notice.none, notice(.yielded, .untold));
    try std.testing.expectEqual(Notice.none, notice(.yielded, .told));
}

test "continuation: the texts the model reads are pinned byte for byte" {
    try std.testing.expectEqualStrings("Resuming from unexpected session interruption.", resume_notice);
    try std.testing.expectEqualStrings(
        "fx stopped while this tool was running, so it may have partly run. Check its effects before running it again.",
        unfinished_call_output,
    );
}
