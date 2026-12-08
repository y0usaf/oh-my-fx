pub const Step = enum { user, setup, generation, marker, push, patch, extend, exec };

pub const Mode = enum { remote, isolated };

pub const Outcome = union(enum) {
    ok,
    cannot_open,
    gone: u16,
    failed: u16,
};

pub const Used = struct {
    repaired: bool = false,
    recovered: bool = false,
};

pub const Refusal = enum {
    folder_missing,
    session_ended,
    not_sent,
    failed,
};

pub const Plan = union(enum) {
    done,
    repair,
    resume_session,
    refuse: Refusal,
};

pub fn statusOutcome(status: u16) Outcome {
    return if (status == 404 or status == 410) .{ .gone = status } else .{ .failed = status };
}

pub fn loginRejected(status: u16) bool {
    return status == 401 or status == 403;
}

pub fn plan(step: Step, mode: Mode, outcome: Outcome, used: Used) Plan {
    return switch (outcome) {
        .ok => .done,
        .cannot_open => if (step == .push and !used.repaired)
            .repair
        else
            .{ .refuse = if (step == .push) .folder_missing else .failed },
        .gone => if (step == .exec)
            (if (mode == .remote and !used.recovered) Plan.resume_session else Plan{ .refuse = .not_sent })
        else if (mode == .isolated or used.recovered)
            .{ .refuse = .session_ended }
        else
            .resume_session,
        .failed => .{ .refuse = .failed },
    };
}
