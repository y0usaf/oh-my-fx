const std = @import("std");
const vercel = @import("vercel/vercel.zig");

pub const question_limit_ms: i64 = 15 * 60 * 1000;

pub const step_copy = "copy";
pub const step_create_project = "create project";
const step_write = "write";

pub const Caller = enum { main, sub_agent };

pub const Channel = enum { form, none };

pub const Intent = struct {
    team: ?[]const u8 = null,
    project: ?[]const u8 = null,
};

pub const Login = union(enum) {
    none,
    expired,
    present,
    rejected,
    user: []const u8,
};

pub const Consent = enum { missing, matches };

pub const RemoteState = struct {
    user_id: []const u8,
    matches_intent: bool,
    consent: Consent,
};

pub const Config = union(enum) {
    absent,
    remote: RemoteState,
};

pub const Arrival = struct {
    caller: Caller,
    channel: Channel,
    login: Login,
    config: Config,
};

pub const Mark = enum { none, declined, no_answer };

pub const Owner = struct {
    user_id: []const u8,
};

pub const CopyPrompt = struct {
    owner: Owner,
    team: vercel.Team,
    project: ?vercel.Project,
    asked_at_ms: i64,
};

pub const Creating = struct {
    owner: Owner,
    team: vercel.Team,
};

pub const Chosen = struct {
    owner: Owner,
    team: vercel.Team,
    project: vercel.Project,
};

pub const State = union(enum) {
    idle: Mark,
    discovering: Owner,
    copy_prompt: CopyPrompt,
    creating: Creating,
    writing: Chosen,
    writing_canceled: Chosen,
};

pub const Answer = union(enum) {
    yes,
    no,
    dismissed,
    invalid,
};

pub const WriteResult = union(enum) {
    written,
    kept,
    config_changed,
    invalid: []const u8,
    failed: Reason,
    canceled,
};

pub const Discovered = struct {
    team: vercel.Team,
    project: ?vercel.Project,
    now_ms: i64,
};

pub const TeamMissing = struct {
    setting_slug: ?[]const u8 = null,
    available: []const vercel.Team = &.{},
};

pub const ProjectMissing = struct {
    team: vercel.Team,
    name: []const u8,
};

pub const Destination = struct {
    team: vercel.Team,
    project: vercel.Project,
    user_id: []const u8,
};

pub const Reason = union(enum) {
    api: vercel.Failure.Reason,
    bad_answer,
    write_failed,
    write_lock_busy,
    prompt_failed,
};

pub const StepFailure = struct {
    step: []const u8,
    reason: Reason,
};

pub const Refusal = union(enum) {
    no_login,
    login_expired,
    sub_agent,
    no_channel,
    declined,
    no_answer,
    config_changed,
    config_invalid: []const u8,
    workspace_unresolved: []const u8,
    no_team: TeamMissing,
    project_not_found: ProjectMissing,
    project_create_failed: vercel.Failure,
    setup_failed: StepFailure,
};

pub const CopyAsk = struct {
    team: vercel.Team,
    project_name: []const u8,
};

pub const Event = union(enum) {
    arrival: Arrival,
    discovered: Discovered,
    discover_refused: Refusal,
    project_created: vercel.Project,
    rest_failed: vercel.Failure,
    rest_rejected,
    answered: Answer,
    tick: i64,
    write_done: WriteResult,
    owner_canceled,
    waiter_canceled,
    prompt_failed,
    terminal_hung_up,
    new_turn,
};

pub const Decision = union(enum) {
    none,
    wait,
    ready,
    need_user,
    discover: Owner,
    ask_copy: CopyAsk,
    create_project: vercel.Team,
    write: Destination,
    refuse: Refusal,
    canceled,
    hung_up,
};

pub const Transition = struct {
    state: State,
    decision: Decision,
};

pub const initial: State = .{ .idle = .none };

pub fn step(state: State, event: Event) Transition {
    switch (event) {
        .arrival => |arrival| return arrive(state, arrival),
        .waiter_canceled => return stay(state, .canceled),
        .new_turn => return newTurn(state),
        else => {},
    }
    return switch (state) {
        .idle => |mark| stay(.{ .idle = mark }, .none),
        .discovering => |owner| discovering(owner, event),
        .copy_prompt => |prompt| copyPrompt(prompt, event),
        .creating => |state_creating| creating(state_creating, event),
        .writing => |chosen| writing(chosen, event),
        .writing_canceled => |chosen| writingCanceled(chosen, event),
    };
}

fn arrive(state: State, arrival: Arrival) Transition {
    const known: ?[]const u8 = switch (arrival.login) {
        .none => return refuse(state, .no_login),
        .expired, .rejected => return refuse(state, .login_expired),
        .present => null,
        .user => |id| id,
    };
    switch (arrival.config) {
        .absent => {},
        .remote => |remote| {
            const user = known orelse return needUser(state);
            if (std.mem.eql(u8, remote.user_id, user) and remote.matches_intent and remote.consent == .matches) {
                return stay(state, .ready);
            }
        },
    }
    if (arrival.caller == .sub_agent) return refuse(state, .sub_agent);
    if (arrival.channel == .none) return refuse(state, .no_channel);
    return switch (state) {
        .idle => |mark| startSetup(mark, known),
        else => stay(state, .wait),
    };
}

fn needUser(state: State) Transition {
    return stay(state, .need_user);
}

fn startSetup(mark: Mark, owner: ?[]const u8) Transition {
    return switch (mark) {
        .none => if (owner) |user| .{
            .state = .{ .discovering = .{ .user_id = user } },
            .decision = .{ .discover = .{ .user_id = user } },
        } else needUser(.{ .idle = .none }),
        .declined => refuse(.{ .idle = .declined }, .declined),
        .no_answer => refuse(.{ .idle = .no_answer }, .no_answer),
    };
}

fn newTurn(state: State) Transition {
    return switch (state) {
        .idle => stay(.{ .idle = .none }, .none),
        else => stay(state, .none),
    };
}

fn discovering(owner: Owner, event: Event) Transition {
    return switch (event) {
        .discovered => |found| .{
            .state = .{ .copy_prompt = .{
                .owner = owner,
                .team = found.team,
                .project = found.project,
                .asked_at_ms = found.now_ms,
            } },
            .decision = .{ .ask_copy = .{
                .team = found.team,
                .project_name = if (found.project) |proj| proj.name else vercel.sandbox_project_name,
            } },
        },
        .discover_refused => |refusal| end(refusal),
        .rest_failed => |failure| apiFail(failure),
        .rest_rejected => end(.login_expired),
        .owner_canceled => cancelSetup(),
        else => stay(.{ .discovering = owner }, .none),
    };
}

fn copyPrompt(prompt: CopyPrompt, event: Event) Transition {
    return switch (event) {
        .answered => |answer| switch (answer) {
            .yes => if (prompt.project) |proj|
                startWrite(prompt.owner, prompt.team, proj)
            else
                .{
                    .state = .{ .creating = .{ .owner = prompt.owner, .team = prompt.team } },
                    .decision = .{ .create_project = prompt.team },
                },
            .no, .dismissed => declined(),
            .invalid => fail(step_copy, .bad_answer),
        },
        .tick => |now_ms| if (promptTimedOut(prompt.asked_at_ms, now_ms))
            noAnswer()
        else
            stay(.{ .copy_prompt = prompt }, .none),
        .owner_canceled => cancelSetup(),
        .prompt_failed => fail(step_copy, .prompt_failed),
        .terminal_hung_up => endWith(.none, .hung_up),
        else => stay(.{ .copy_prompt = prompt }, .none),
    };
}

fn creating(state_creating: Creating, event: Event) Transition {
    return switch (event) {
        .project_created => |proj| startWrite(state_creating.owner, state_creating.team, proj),
        .rest_failed => |failure| end(.{ .project_create_failed = failure }),
        .rest_rejected => end(.login_expired),
        .owner_canceled => cancelSetup(),
        else => stay(.{ .creating = state_creating }, .none),
    };
}

fn startWrite(owner: Owner, team: vercel.Team, project: vercel.Project) Transition {
    return .{
        .state = .{ .writing = .{ .owner = owner, .team = team, .project = project } },
        .decision = .{ .write = .{ .team = team, .project = project, .user_id = owner.user_id } },
    };
}

fn writing(chosen: Chosen, event: Event) Transition {
    return switch (event) {
        .write_done => |result| writeResult(result),
        .owner_canceled => stay(.{ .writing_canceled = chosen }, .none),
        else => stay(.{ .writing = chosen }, .none),
    };
}

fn writeResult(result: WriteResult) Transition {
    return switch (result) {
        .written, .kept => endWith(.none, .ready),
        .config_changed => end(.config_changed),
        .invalid => |message| end(.{ .config_invalid = message }),
        .failed => |reason| fail(step_write, reason),
        .canceled => cancelSetup(),
    };
}

fn writingCanceled(chosen: Chosen, event: Event) Transition {
    return switch (event) {
        .write_done => cancelSetup(),
        else => stay(.{ .writing_canceled = chosen }, .none),
    };
}

fn promptTimedOut(asked_at_ms: i64, now_ms: i64) bool {
    return now_ms - asked_at_ms >= question_limit_ms;
}

fn stay(state: State, decision: Decision) Transition {
    return .{ .state = state, .decision = decision };
}

fn refuse(state: State, reason: Refusal) Transition {
    return stay(state, .{ .refuse = reason });
}

fn endWith(mark: Mark, decision: Decision) Transition {
    return .{ .state = .{ .idle = mark }, .decision = decision };
}

fn end(reason: Refusal) Transition {
    return endWith(.none, .{ .refuse = reason });
}

fn fail(step_name: []const u8, reason: Reason) Transition {
    return end(.{ .setup_failed = .{ .step = step_name, .reason = reason } });
}

fn apiFail(failure: vercel.Failure) Transition {
    return fail(failure.step, .{ .api = failure.reason });
}

fn declined() Transition {
    return endWith(.declined, .{ .refuse = .declined });
}

fn noAnswer() Transition {
    return endWith(.no_answer, .{ .refuse = .no_answer });
}

fn cancelSetup() Transition {
    return endWith(.none, .canceled);
}
