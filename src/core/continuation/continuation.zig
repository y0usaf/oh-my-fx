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
