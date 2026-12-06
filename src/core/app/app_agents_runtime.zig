const std = @import("std");
const builtin = @import("builtin");
const agents = @import("../agents/agents.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const wait_card = @import("../agent/wait_card.zig");
const composer_stash = @import("../input/composer_stash.zig");
const image_attachments = @import("../images/image_attachments.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_agent_runtime = @import("app_agent_runtime.zig");
const ui_render = @import("../../ui/render.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const approval_ui = @import("../../ui/footer/approval_ui.zig");
const program_status = @import("../../ui/terminal/program_status.zig");
const agents_menu_presentation = @import("../../ui/footer/agents_menu_presentation.zig");
const session_mod = @import("../session/session.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const app_process_runtime = @import("app_process_runtime.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const provider_runtime = @import("provider_runtime.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const profiles = @import("../profiles/profiles.zig");
const worker_status = @import("../output/worker_status.zig");
const subagent_execution = @import("../subagent/execution.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_authority = @import("../subagent/authority.zig");
const subagent_reports = @import("../subagent/reports.zig");
const subagent_delivery_test_controls = @import("../subagent/delivery_test_controls.zig");
const subagent_child_state = @import("../subagent/child_state.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const permission_request = @import("../permissions/permission_request.zig");
const io_mod = @import("../shared/io.zig");
const testing_event = @import("../shared/testing_event.zig");
const testing_threads = @import("../shared/testing_threads.zig");
const activity_status = @import("../output/activity_status.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const shared_theme = @import("../shared/theme.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const ascii_case = @import("../shared/ascii_case.zig");
const types = @import("../shared/types.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");

const Allocator = std.mem.Allocator;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const AssistantPacer = assistant_pacer.AssistantPacer;

pub const ScreenSlot = struct {
    transcript: transcript_runtime.TranscriptSlot = .{},
    pacer: AssistantPacer = .{},
    draft: composer_stash.State = .{},
    fast_mode: bool = false,

    pub fn deinit(self: *ScreenSlot, alloc: Allocator) void {
        TranscriptRuntime.deinitSlot(&self.transcript, alloc);
        self.pacer.deinit(alloc);
        self.draft.deinit(alloc);
        self.* = undefined;
    }
};

pub const ChildAgent = struct {
    id: []u8,
    agent: agents.Agent = .{},
    screen: ScreenSlot = .{},
    bound: subagent_execution.HostedRelease = .{},
    view_built: bool = false,
    session_attached: bool = false,
    saved_reply_at_ms: i64 = 0,
    parent_host: ?*subagent_tool_host.Runtime = null,
    name: []u8 = &.{},
    profile: []u8 = &.{},
    purpose: []u8 = &.{},
    approval_asked: u64 = 0,
    question_asked: u64 = 0,
    wait_asked: u64 = 0,
    last_end: LastEnd = .done,
    status_record: program_status.SubagentRecord = .{},
    status_slot: bool = false,
    label_buf: [160]u8 = undefined,

    pub fn displayName(self: *const ChildAgent) []const u8 {
        return if (self.name.len > 0) self.name else self.id;
    }

    fn footerLabel(self: *ChildAgent) []const u8 {
        if (self.workGoing()) return self.displayName();
        return std.mem.print(&self.label_buf, "{s} · {s}", .{ self.displayName(), @tagName(self.last_end) }) catch self.displayName();
    }

    fn workGoing(self: *ChildAgent) bool {
        if (self.agent.child_run) |*run| if (run.inFlight()) return true;
        return turnInFlight(&self.agent) or self.agent.worker.hasPendingEvents();
    }

    fn hasUnapplied(self: *ChildAgent, pacer: *AssistantPacer, worker: WorkerRead) bool {
        return worker.eventsPending(&self.agent) or pacer.hasPending() or pacer.hasTail();
    }
};

const ListedAgent = struct { agent: ?*ChildAgent };

const LastEnd = enum {
    done,
    failed,
    stopped,

    fn of(outcome: ?subagent_child_state.Outcome) LastEnd {
        return switch (outcome orelse return .done) {
            .completed => .done,
            .failed => .failed,
            .cancelled, .interrupted, .lost => .stopped,
        };
    }
};

fn workOutcome(handed_off: bool, outcome: types.TurnPresentationOutcome) subagent_child_state.Outcome {
    return switch (outcome) {
        .completed => .completed,
        .failed => .failed,
        .interrupted => if (handed_off) .completed else .cancelled,
        .paused => .cancelled,
    };
}

fn completionOf(outcome: subagent_child_state.Outcome) agents.ChildRunCompletion.Outcome {
    return switch (outcome) {
        .completed => .completed,
        .failed => .failed,
        .cancelled, .interrupted, .lost => .cancelled,
    };
}

pub const CloseKey = enum { backspace, delete };

pub const AgentsMenu = struct {
    open: bool = false,
    selected: usize = 0,
    window_start: usize = 0,
    highlight: Highlight = .on_screen,
    origin: Highlight = .on_screen,
    close_armed: ?ListedAgent = null,
    edit_run: ?CloseKey = null,
    draft: ?composer_stash.State = null,
    rows: std.ArrayList(render_input.AgentsMenuRow) = .empty,
    names: std.ArrayList(u8) = .empty,
    activities: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *AgentsMenu, alloc: Allocator) void {
        self.rows.deinit(alloc);
        self.names.deinit(alloc);
        self.activities.deinit(alloc);
        if (self.draft) |*draft| draft.deinit(alloc);
        self.* = .{};
    }

    pub const Highlight = union(enum) {
        on_screen,
        agent: ?*ChildAgent,
    };
};

const instance_name_bytes = 24;
const activity_bytes = 32;

const InstanceState = enum {
    needs_approval,
    has_question,
    needs_you,
    waiting,
    working,
    finished,
    idle,
    failed,
    stopped,

    pub fn label(self: InstanceState) []const u8 {
        return switch (self) {
            .needs_approval => "needs approval",
            .has_question => "has a question",
            .needs_you => "needs you",
            .waiting => "waiting",
            .working => "working",
            .finished => "finished",
            .idle => "idle",
            .failed => "failed",
            .stopped => "stopped",
        };
    }

    fn urgency(self: InstanceState) Urgency {
        return switch (self) {
            .needs_approval, .has_question, .needs_you, .waiting => .attention,
            .working => .working,
            .finished, .idle, .failed, .stopped => .idle,
        };
    }

    fn tone(self: InstanceState) render_input.AgentStateTone {
        return switch (self) {
            .needs_approval, .has_question, .needs_you => .needs_user,
            .waiting, .working, .finished => .active,
            .idle, .failed, .stopped => .idle,
        };
    }
};

const Urgency = enum(u2) {
    attention,
    working,
    idle,

    fn atLeast(self: Urgency, other: Urgency) Urgency {
        return if (@backingInt(other) < @backingInt(self)) other else self;
    }
};

pub const Busiest = enum { needs_approval, has_question, needs_you, working, idle };

pub const BusyAgent = struct { name: []const u8, doing: Busiest };

pub const TraceRow = struct {
    id: []const u8,
    name: []const u8,
    profile: []const u8,
    title: []const u8,
    state: []const u8,
    model: []const u8,
    effort: []const u8,
    status: []const u8,
    host: ?*subagent_tool_host.Runtime,
};

fn busyAs(state: InstanceState) ?Busiest {
    return switch (state) {
        .needs_approval => .needs_approval,
        .has_question => .has_question,
        .needs_you => .needs_you,
        .waiting => .working,
        .working => .working,
        .finished, .idle, .failed, .stopped => null,
    };
}

fn waitsForUserAs(state: InstanceState) ?Busiest {
    const busy = busyAs(state) orelse return null;
    return if (busy == .working) null else busy;
}

fn moreUrgent(a: InstanceState, b: InstanceState) InstanceState {
    return if (@backingInt(a) <= @backingInt(b)) a else b;
}

fn instanceState(agent: *agents.Agent, request_waits: bool, last_end: LastEnd, worker: WorkerRead) InstanceState {
    if (agent.approval_prompt.isActive()) return .needs_approval;
    if (agent.question_prompt.isActive()) return .has_question;
    if (request_waits) return .needs_you;
    if (worker.inFlight(agent)) return .working;
    if (agent.finished_unseen) return .finished;
    return switch (last_end) {
        .done => .idle,
        .failed => .failed,
        .stopped => .stopped,
    };
}

fn turnInFlight(agent: *agents.Agent) bool {
    return agent.worker.isProcessing() or agent.worker.queuedPromptCount() > 0;
}

const WorkerRead = union(enum) {
    live,
    snapshot: *const worker_runtime.StateSnapshot,

    fn inFlight(self: WorkerRead, agent: *agents.Agent) bool {
        return switch (self) {
            .live => turnInFlight(agent),
            .snapshot => |state| state.processing or state.queued_count > 0,
        };
    }

    fn eventsPending(self: WorkerRead, agent: *agents.Agent) bool {
        return switch (self) {
            .live => agent.worker.hasPendingEvents(),
            .snapshot => |state| state.pending_event_count > 0,
        };
    }
};

fn parentMayResend(need: @FieldType(types.RouteRecoveryStatus, "need")) bool {
    return switch (need orelse return false) {
        .rejected => true,
        .sign_in, .quota, .daily_limit, .content_filter, .too_long => false,
    };
}

const message_dropped_for_restart_notice = "a message from {s} came while fx waits to restart and was not delivered";

const FastModeFakeApp = struct {
    main_agent: agents.Agent = .{},
    main_screen: ScreenSlot = .{},
    fast_mode: bool = false,
    screen_owner: ?*agents.Agent = null,
    child_agents: struct { items: []const *ChildAgent = &.{} } = .{},
    instances: struct { first_open: bool = true } = .{},
};

test "a closed first instance reads no fast mode from the instance on show" {
    var shown: agents.Agent = .{};
    var app: FastModeFakeApp = .{
        .fast_mode = true,
        .main_screen = .{ .fast_mode = true },
        .screen_owner = &shown,
        .instances = .{ .first_open = false },
    };

    try std.testing.expect(!Runtime(FastModeFakeApp).fastModeOf(&app, &app.main_agent));
    try std.testing.expect(Runtime(FastModeFakeApp).fastModeOf(&app, &shown));
    Runtime(FastModeFakeApp).setFastModeFor(&app, &app.main_agent, false);
    try std.testing.expect(app.main_screen.fast_mode);
    try std.testing.expect(app.fast_mode);
}

test "the notice for a message dropped while fx waits to restart never says fx restarts" {
    const NoticeApp = struct {
        alloc: std.mem.Allocator,
        topic: std.ArrayList(u8) = .empty,
        body: std.ArrayList(u8) = .empty,
        count: usize = 0,

        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.count += 1;
            try self.topic.appendSlice(self.alloc, notice.topic);
            try self.body.appendSlice(self.alloc, notice.body);
        }
    };
    var app = NoticeApp{ .alloc = std.testing.allocator };
    defer app.topic.deinit(std.testing.allocator);
    defer app.body.deinit(std.testing.allocator);

    try Runtime(NoticeApp).noteMessageDroppedForRestart(&app, "app", 12);
    try std.testing.expectEqual(@as(usize, 1), app.count);
    try std.testing.expectEqualStrings("update", app.topic.items);
    try std.testing.expectEqualStrings("a message from app came while fx waits to restart and was not delivered", app.body.items);
    try std.testing.expect(std.mem.find(u8, app.body.items, "restarts without") == null);
}

test "a subagent's parent may send again only a refused request" {
    try std.testing.expect(parentMayResend(.rejected));
    for ([_]@FieldType(types.RouteRecoveryStatus, "need"){ null, .sign_in, .quota, .daily_limit, .content_filter, .too_long }) |need| {
        try std.testing.expect(!parentMayResend(need));
    }
}

test "a subagent's last work reads as done, failed, or stopped, as its parent's report words it" {
    const Outcome = subagent_child_state.Outcome;
    try std.testing.expectEqual(LastEnd.done, LastEnd.of(null));
    try std.testing.expectEqual(LastEnd.done, LastEnd.of(Outcome.completed));
    try std.testing.expectEqual(LastEnd.failed, LastEnd.of(Outcome.failed));
    for ([_]Outcome{ .cancelled, .interrupted, .lost }) |outcome| {
        try std.testing.expectEqual(LastEnd.stopped, LastEnd.of(outcome));
    }
    try std.testing.expectEqualStrings("done", @tagName(LastEnd.done));
    try std.testing.expectEqualStrings("failed", @tagName(LastEnd.failed));
    try std.testing.expectEqualStrings("stopped", @tagName(LastEnd.stopped));
}

test "a turn's end becomes its work's outcome in one place, which the row and the parent's work both take" {
    const Ended = types.TurnPresentationOutcome;
    const Outcome = subagent_child_state.Outcome;
    const Case = struct { ended: Ended, handed_off: bool, outcome: Outcome, mark: LastEnd };
    const cases = [_]Case{
        .{ .ended = .completed, .handed_off = false, .outcome = .completed, .mark = .done },
        .{ .ended = .completed, .handed_off = true, .outcome = .completed, .mark = .done },
        .{ .ended = .failed, .handed_off = false, .outcome = .failed, .mark = .failed },
        .{ .ended = .failed, .handed_off = true, .outcome = .failed, .mark = .failed },
        .{ .ended = .interrupted, .handed_off = false, .outcome = .cancelled, .mark = .stopped },
        .{ .ended = .interrupted, .handed_off = true, .outcome = .completed, .mark = .done },
        .{ .ended = .paused, .handed_off = false, .outcome = .cancelled, .mark = .stopped },
        .{ .ended = .paused, .handed_off = true, .outcome = .cancelled, .mark = .stopped },
    };
    for (cases) |case| {
        const outcome = workOutcome(case.handed_off, case.ended);
        try std.testing.expectEqual(case.outcome, outcome);
        try std.testing.expectEqual(case.mark, LastEnd.of(outcome));
        try std.testing.expectEqualStrings(@tagName(outcome), @tagName(completionOf(outcome)));
        try std.testing.expectEqual(case.ended == .failed, outcome == .failed);
    }
    try std.testing.expectEqual(std.enums.values(Ended).len * 2, cases.len);
    const Work = agents.ChildRunCompletion.Outcome;
    try std.testing.expectEqual(Work.completed, completionOf(.completed));
    try std.testing.expectEqual(Work.failed, completionOf(.failed));
    for ([_]Outcome{ .cancelled, .interrupted, .lost }) |outcome| {
        try std.testing.expectEqual(Work.cancelled, completionOf(outcome));
    }
}

test "a failed or stopped row asks no more of the user than an idle one and sorts with it" {
    try std.testing.expectEqualStrings("failed", InstanceState.failed.label());
    try std.testing.expectEqualStrings("stopped", InstanceState.stopped.label());
    for ([_]InstanceState{ .failed, .stopped }) |state| {
        try std.testing.expectEqual(InstanceState.idle.urgency(), state.urgency());
        try std.testing.expectEqual(InstanceState.idle.tone(), state.tone());
        try std.testing.expect(busyAs(state) == null);
        try std.testing.expectEqual(InstanceState.idle, moreUrgent(.idle, state));
        try std.testing.expectEqual(InstanceState.working, moreUrgent(state, .working));
    }
}

test "an agent's state says how its last turn ended only when nothing else claims the row" {
    var agent: agents.Agent = .{};
    try std.testing.expectEqual(InstanceState.idle, instanceState(&agent, false, .done, .live));
    try std.testing.expectEqual(InstanceState.failed, instanceState(&agent, false, .failed, .live));
    try std.testing.expectEqual(InstanceState.stopped, instanceState(&agent, false, .stopped, .live));
    try std.testing.expectEqual(InstanceState.needs_you, instanceState(&agent, true, .failed, .live));
    agent.worker.worker_processing = true;
    try std.testing.expectEqual(InstanceState.working, instanceState(&agent, false, .failed, .live));
    try std.testing.expectEqual(InstanceState.working, instanceState(&agent, false, .stopped, .live));
    agent.worker.worker_processing = false;
    try std.testing.expectEqual(InstanceState.failed, instanceState(&agent, false, .failed, .live));
}

test "a subagent's footer name says how its last turn ended once no turn is going" {
    var id = "writer-id".*;
    var child: ChildAgent = .{ .id = &id };
    try std.testing.expectEqualStrings("writer-id · done", child.footerLabel());
    child.last_end = .failed;
    try std.testing.expectEqualStrings("writer-id · failed", child.footerLabel());
    child.last_end = .stopped;
    try std.testing.expectEqualStrings("writer-id · stopped", child.footerLabel());
    child.agent.worker.worker_processing = true;
    try std.testing.expectEqualStrings("writer-id", child.footerLabel());
}

test "wait card: the note reason names the kind and never the item" {
    try std.testing.expect(questionNoteReason(.agent_question, false) == null);
    try std.testing.expectEqualStrings("Out of credits", questionNoteReason(.route_recovery, false).?);
    try std.testing.expectEqualStrings("an MCP server asks for input", questionNoteReason(.mcp_elicitation, false).?);
    try std.testing.expectEqualStrings("an MCP server asks to sign in", questionNoteReason(.mcp_elicitation, true).?);
    for ([_]worker_runtime.QuestionPromptSource{ .route_recovery, .mcp_elicitation }) |source| {
        for ([_]bool{ false, true }) |sign_in| {
            const reason = questionNoteReason(source, sign_in) orelse continue;
            for ([_][]const u8{ "http", "://", "=", "?" }) |carried| {
                try std.testing.expect(std.mem.find(u8, reason, carried) == null);
            }
        }
    }
}

test "wait card: a shown wait sorts first and leaves the busy state alone" {
    try std.testing.expectEqual(Urgency.attention, InstanceState.waiting.urgency());
    try std.testing.expectEqual(InstanceState.needs_you, moreUrgent(.needs_you, .waiting));
    try std.testing.expectEqual(InstanceState.waiting, moreUrgent(.waiting, .working));
    try std.testing.expectEqualStrings("waiting", InstanceState.waiting.label());
    try std.testing.expectEqual(Busiest.working, busyAs(.waiting).?);
}

const handoff_alloc = std.heap.c_allocator;

pub const Handoffs = struct {
    mutex: std.Io.Mutex = .init,
    closed: bool = false,
    posts: std.ArrayList(*Post) = .empty,
    reports: std.ArrayList(*ReportPost) = .empty,

    pub fn deinit(self: *Handoffs) void {
        self.posts.deinit(handoff_alloc);
        self.reports.deinit(handoff_alloc);
        self.* = .{};
    }
};

pub const ReportPost = struct {
    host: *subagent_tool_host.Runtime,
    kind: enum { report, message },
    from_owner: bool = false,
    agent: []u8,
    child_id: []u8,
    work_id: []u8,
    outcome: subagent_child_state.Outcome = .completed,
    text: []u8,
    dropped: usize = 0,
    end: subagent_child_state.EndFacts = .{},
    idle: bool = false,
    typed_lines: [][]u8 = &.{},
    started_by: ?subagent_reports.StartedBy = null,

    fn create(host: *subagent_tool_host.Runtime, delivery: subagent_tool_host.Delivery, started_by: ?subagent_reports.StartedBy) !*ReportPost {
        const post = try handoff_alloc.create(ReportPost);
        errdefer handoff_alloc.destroy(post);
        const agent, const child_id, const work_id, const text = switch (delivery) {
            .report => |report| .{ report.agent, report.child_id, report.work_id, report.output },
            .message => |message| .{ message.agent, message.child_id, "", message.text },
        };
        const owned_agent = try handoff_alloc.dupe(u8, agent);
        errdefer handoff_alloc.free(owned_agent);
        const owned_child = try handoff_alloc.dupe(u8, child_id);
        errdefer handoff_alloc.free(owned_child);
        const owned_work = try handoff_alloc.dupe(u8, work_id);
        errdefer handoff_alloc.free(owned_work);
        post.* = .{
            .host = host,
            .kind = if (delivery == .report) .report else .message,
            .from_owner = delivery == .message and delivery.message.to == .owners_parent,
            .agent = owned_agent,
            .child_id = owned_child,
            .work_id = owned_work,
            .outcome = if (delivery == .report) delivery.report.outcome else .completed,
            .text = try handoff_alloc.dupe(u8, text),
            .dropped = if (delivery == .report) delivery.report.dropped else 0,
            .end = if (delivery == .report) delivery.report.end else .{},
            .idle = delivery == .report and delivery.report.idle,
            .started_by = if (delivery == .message) started_by else null,
        };
        if (delivery == .message) {
            errdefer handoff_alloc.free(post.text);
            const typed = delivery.message.user_typed;
            const lines = try handoff_alloc.alloc([]u8, typed.len);
            var copied: usize = 0;
            errdefer {
                for (lines[0..copied]) |line| handoff_alloc.free(line);
                handoff_alloc.free(lines);
            }
            for (typed) |line| {
                lines[copied] = try handoff_alloc.dupe(u8, line);
                copied += 1;
            }
            post.typed_lines = lines;
        }
        return post;
    }

    fn destroy(self: *ReportPost) void {
        handoff_alloc.free(self.agent);
        handoff_alloc.free(self.child_id);
        handoff_alloc.free(self.work_id);
        handoff_alloc.free(self.text);
        for (self.typed_lines) |line| handoff_alloc.free(line);
        handoff_alloc.free(self.typed_lines);
        handoff_alloc.destroy(self);
    }
};

test "a message's hand-off keeps its own copy of what the user typed, and who started its turn" {
    var host: subagent_tool_host.Runtime = undefined;
    var first = "tell main hi".*;
    var second = "and bye".*;
    const lines = [_][]const u8{ &first, &second };
    const post = try ReportPost.create(&host, .{ .message = .{ .to = .owner, .agent = "reviewer", .child_id = "c1", .text = "hi", .user_typed = &lines } }, .user);
    defer post.destroy();
    @memset(&first, 'x');
    @memset(&second, 'x');
    try std.testing.expectEqual(@as(usize, 2), post.typed_lines.len);
    try std.testing.expectEqualStrings("tell main hi", post.typed_lines[0]);
    try std.testing.expectEqualStrings("and bye", post.typed_lines[1]);
    try std.testing.expectEqual(@as(?subagent_reports.StartedBy, .user), post.started_by);
}

test "a report's hand-off keeps the count a user's stop dropped, and who started and stopped its work" {
    var host: subagent_tool_host.Runtime = undefined;
    const end: subagent_child_state.EndFacts = .{ .started_by = .user, .cause = .user_stop };
    const post = try ReportPost.create(&host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = "w1", .outcome = .cancelled, .output = "", .dropped = 2, .end = end } }, .user);
    defer post.destroy();
    try std.testing.expectEqual(@as(usize, 2), post.dropped);
    try std.testing.expectEqual(subagent_child_state.Outcome.cancelled, post.outcome);
    try std.testing.expectEqual(end, post.end);
    try std.testing.expect(!post.idle);
    try std.testing.expect(post.started_by == null);
    const idle = try ReportPost.create(&host, .{ .report = .{ .agent = "reviewer", .child_id = "c1", .work_id = "w2", .outcome = .completed, .output = "done", .idle = true } }, null);
    defer idle.destroy();
    try std.testing.expect(idle.idle);
}

pub fn postDelivery(handoffs: *Handoffs, host: *subagent_tool_host.Runtime, delivery: subagent_tool_host.Delivery, started_by: ?subagent_reports.StartedBy) subagent_tool_host.PostReportError!void {
    const post = try ReportPost.create(host, delivery, started_by);
    handoffs.mutex.lockUncancelable(io_mod.getIo());
    defer handoffs.mutex.unlock(io_mod.getIo());
    if (handoffs.closed) {
        post.destroy();
        return error.AgentGone;
    }
    handoffs.reports.append(handoff_alloc, post) catch {
        post.destroy();
        return error.OutOfMemory;
    };
}

pub const Post = struct {
    turn: *subagent_execution.TurnContext,
    run: ?agents.ChildRun = null,
    message: []const u8 = "",
    continues_yielded: bool = false,
    state: std.atomic.Value(State) = .init(.posted),
    held: bool = false,

    settled: std.Io.Event = .unset,

    pub const State = enum(u8) { posted, taken, failed, restarting, closed };

    pub fn settle(self: *Post, state: State) void {
        self.settled.set(io_mod.getIo());
        self.state.store(state, .release);
    }
};

pub const PostError = error{ OutOfMemory, Cancelled, Failed, ReceiverRestarting };

pub fn postAndWait(handoffs: *Handoffs, post: *Post, cancel: *std.atomic.Value(bool)) PostError!void {
    {
        handoffs.mutex.lockUncancelable(io_mod.getIo());
        defer handoffs.mutex.unlock(io_mod.getIo());
        if (handoffs.closed or cancel.load(.seq_cst)) return error.Cancelled;
        try handoffs.posts.append(handoff_alloc, post);
    }
    while (true) {
        switch (post.state.load(.acquire)) {
            .taken => return,
            .failed => return error.Failed,
            .restarting => return error.ReceiverRestarting,
            .closed => return error.Cancelled,
            .posted => {},
        }
        if (cancel.load(.seq_cst) and withdraw(handoffs, post)) return error.Cancelled;
        post.settled.waitTimeout(io_mod.getIo(), wake_check) catch {};
    }
}

const wake_check: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

const release_timeout_ms: i64 = 5_000;

pub var test_release_timeout_ms: if (builtin.is_test) ?i64 else void = if (builtin.is_test) null else {};

fn releaseTimeoutMs() i64 {
    if (builtin.is_test) return test_release_timeout_ms orelse release_timeout_ms;
    return release_timeout_ms;
}

fn withdraw(handoffs: *Handoffs, post: *Post) bool {
    handoffs.mutex.lockUncancelable(io_mod.getIo());
    defer handoffs.mutex.unlock(io_mod.getIo());
    for (handoffs.posts.items, 0..) |item, index| if (item == post) {
        _ = handoffs.posts.orderedRemove(index);
        return true;
    };
    return false;
}

pub fn waitForCompletion(
    completion: *agents.ChildRunCompletion,
    cancel: *std.atomic.Value(bool),
    worker: *worker_runtime.WorkerRuntime,
) agents.ChildRunCompletion.Outcome {
    while (true) {
        if (completion.result()) |outcome| return outcome;
        if (cancel.load(.seq_cst)) worker.requestTurnCancel();
        completion.done.waitTimeout(io_mod.getIo(), wake_check) catch {};
    }
}

fn orderByListing(children: []*ChildAgent, listing: anytype) void {
    var next: usize = 0;
    for (listing) |entry| {
        for (children[next..], next..) |child, index| {
            if (!std.mem.eql(u8, child.id, entry.id)) continue;
            std.mem.rotate(*ChildAgent, children[next .. index + 1], index - next);
            next += 1;
            break;
        }
    }
}

pub fn appOf(comptime App: type, agent: *@FieldType(App, "main_agent")) *App {
    if (comptime agents.hasAgentField(App, "app")) {
        if (agent.app) |owner| return @ptrCast(@alignCast(owner));
    }
    return @alignCast(@fieldParentPtr("main_agent", agent));
}

pub const SubagentWait = struct {
    label: []const u8 = "",
    since_ms: i64 = 0,
};

const OrderEntry = struct {
    role: agents.Role,
    root: usize = 0,
    parent: ?usize = null,
    urgency: Urgency = .idle,
    reply_at_ms: i64 = 0,
};

fn raiseParents(entries: []OrderEntry) void {
    for (entries) |entry| {
        var parent = entry.parent;
        while (parent) |position| : (parent = entries[position - 1].parent) {
            entries[position - 1].urgency = entries[position - 1].urgency.atLeast(entry.urgency);
        }
    }
}

fn latestReplyAt(history: []const types.HistoryTurn) i64 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        switch (history[index]) {
            .assistant => |entry| {
                if (entry.assistant.len == 0) continue;
                if (entry.execution.turn_summary) |summary| {
                    if (summary.completed_at_ms > 0) return summary.completed_at_ms;
                }
            },
            .interrupted, .compacted_summary => {},
        }
    }
    return 0;
}

fn newestTurnEndedAt(history: []const types.HistoryTurn) i64 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const summary = types.historyTurnSummary(history[index]) orelse switch (history[index]) {
            .compacted_summary => continue,
            .assistant, .interrupted => return 0,
        };
        return summary.completed_at_ms;
    }
    return 0;
}

fn switchOrder(entries: []const OrderEntry, out: []usize) void {
    std.debug.assert(out.len == entries.len + 1);
    var next: usize = 0;
    out[next] = 0;
    next += 1;
    appendGroup(entries, 0, out, &next);
    var ordinal: usize = 0;
    for (entries, 0..) |entry, index| {
        if (entry.role != .instance) continue;
        ordinal += 1;
        out[next] = index + 1;
        next += 1;
        appendGroup(entries, ordinal, out, &next);
    }
    std.debug.assert(next == out.len);
}

fn sortSubagentGroups(entries: []const OrderEntry, order: []usize) void {
    const Context = struct {
        entries: []const OrderEntry,

        fn isSubagent(ctx: @This(), position: usize) bool {
            return position != 0 and ctx.entries[position - 1].role == .subagent;
        }

        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            const left = ctx.entries[a - 1];
            const right = ctx.entries[b - 1];
            if (left.urgency != right.urgency) return @backingInt(left.urgency) < @backingInt(right.urgency);
            return left.urgency == .idle and left.reply_at_ms > right.reply_at_ms;
        }
    };
    const ctx: Context = .{ .entries = entries };
    var start: usize = 0;
    while (start < order.len) {
        var end = start;
        while (end < order.len and ctx.isSubagent(order[end])) end += 1;
        if (end == start) {
            start += 1;
            continue;
        }
        sort_utils.sort(usize, order[start..end], ctx, Context.lessThan);
        start = end;
    }
}

fn nestSubagents(entries: []const OrderEntry, order: []usize, scratch: []usize) void {
    @memcpy(scratch, order);
    var next: usize = 0;
    for (scratch) |position| {
        if (position != 0 and entries[position - 1].parent != null) continue;
        next = placeWithChildren(entries, scratch, position, order, next);
    }
    std.debug.assert(next == order.len);
}

fn placeWithChildren(entries: []const OrderEntry, flat: []const usize, position: usize, out: []usize, next: usize) usize {
    out[next] = position;
    var at = next + 1;
    for (flat) |child| {
        if (child == 0) continue;
        const parent = entries[child - 1].parent orelse continue;
        if (parent == position) at = placeWithChildren(entries, flat, child, out, at);
    }
    return at;
}

fn appendGroup(entries: []const OrderEntry, root: usize, out: []usize, next: *usize) void {
    for (entries, 0..) |entry, index| {
        if (entry.role != .subagent or entry.root != root) continue;
        out[next.*] = index + 1;
        next.* += 1;
    }
}

fn purposeOf(target: ?*const ChildAgent) []const u8 {
    const child = target orelse return "";
    return if (child.agent.role == .subagent) child.purpose else "";
}

fn matchesSearchText(name: []const u8, title: []const u8, purpose: []const u8, search: []const u8) bool {
    return ascii_case.containsIgnoreCase(name, search) or
        ascii_case.containsIgnoreCase(title, search) or
        ascii_case.containsIgnoreCase(purpose, search);
}

pub fn questionNoteReason(source: worker_runtime.QuestionPromptSource, sign_in: bool) ?[]const u8 {
    return switch (source) {
        .agent_question => null,
        .route_recovery => "Out of credits",
        .mcp_elicitation => if (sign_in) "an MCP server asks to sign in" else "an MCP server asks for input",
    };
}

const WorkerEventKind = std.meta.Tag(worker_runtime.WorkerEvent);

const max_dropped_kinds_bytes = 256;

fn joinEventKinds(buf: []u8, kinds: std.EnumSet(WorkerEventKind)) []const u8 {
    var len: usize = 0;
    var it = kinds.iterator();
    while (it.next()) |kind| {
        const name = @tagName(kind);
        const sep: []const u8 = if (len == 0) "" else ",";
        if (len + sep.len + name.len > buf.len) break;
        @memcpy(buf[len..][0..sep.len], sep);
        len += sep.len;
        @memcpy(buf[len..][0..name.len], name);
        len += name.len;
    }
    return buf[0..len];
}

test "the dropped event kinds join in declaration order and leave out a name that does not fit" {
    var kinds: std.EnumSet(WorkerEventKind) = .empty;
    kinds.insert(.restore_failed_prompt);
    kinds.insert(.append_agent_message);
    var buf: [max_dropped_kinds_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("append_agent_message,restore_failed_prompt", joinEventKinds(&buf, kinds));
    var small: ["append_agent_message,".len + 4]u8 = undefined;
    try std.testing.expectEqualStrings("append_agent_message", joinEventKinds(&small, kinds));
    try std.testing.expectEqualStrings("", joinEventKinds(&buf, .empty));
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn visit(
            app: *App,
            child: *ChildAgent,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            try visitScreen(app, &child.agent, &child.screen, context, body);
        }

        fn visitScreen(
            app: *App,
            agent: *agents.Agent,
            screen: *ScreenSlot,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            const previous = app.screen_owner;
            app.screen_owner = agent;
            app.shell.swapSlot(&screen.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &screen.pacer);
            std.mem.swap(bool, &app.fast_mode, &screen.fast_mode);
            defer {
                std.mem.swap(bool, &app.fast_mode, &screen.fast_mode);
                std.mem.swap(AssistantPacer, &app.pacer, &screen.pacer);
                app.shell.swapSlot(&screen.transcript);
                app.screen_owner = previous;
            }
            try body(context, app, agent);
        }

        pub fn withAgentDraft(
            app: *App,
            agent: *const anyopaque,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, ?*composer_stash.State) anyerror!void,
        ) !bool {
            if (agent == @as(*const anyopaque, agents.screenAgentOf(app))) {
                try body(context, app, null);
                return true;
            }
            if (comptime !@hasField(App, "screen_owner")) return false;
            const Target = struct { agent: *agents.Agent, screen: *ScreenSlot };
            const target: Target = if (agent == @as(*const anyopaque, &app.main_agent) and firstOpen(app))
                .{ .agent = &app.main_agent, .screen = &app.main_screen }
            else for (app.child_agents.items) |child| {
                if (agent == @as(*const anyopaque, &child.agent)) break .{ .agent = &child.agent, .screen = &child.screen };
            } else return false;
            const Visit = struct {
                context: @TypeOf(context),
                draft: *composer_stash.State,

                fn run(self: @This(), visited: *App, _: *agents.Agent) anyerror!void {
                    try body(self.context, visited, self.draft);
                }
            };
            try visitScreen(app, target.agent, target.screen, Visit{ .context = context, .draft = &target.screen.draft }, Visit.run);
            return true;
        }

        pub fn hasPendingWork(child: *ChildAgent) bool {
            return child.hasUnapplied(&child.screen.pacer, .live);
        }

        pub fn tickChildren(
            app: *App,
            context: anytype,
            comptime body: fn (@TypeOf(context), *App, *agents.Agent) anyerror!void,
        ) !void {
            const handoff_pending = app.shell.sessionScrollbackHandoffPending();
            var deferred: usize = 0;
            if (!firstOpen(app)) {
                handOnClosedFirstCues(app);
            } else if (app.agent_on_screen != null and
                (app.main_agent.worker.hasPendingEvents() or app.main_screen.pacer.hasPending() or
                    app.main_screen.pacer.hasTail() or approvalOutOfDate(&app.main_agent, false) or
                    mcpCallWaits(&app.main_agent)))
            {
                if (handoff_pending) deferred += 1 else try visitScreen(app, &app.main_agent, &app.main_screen, context, body);
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                if (!hasPendingWork(child) and !approvalOutOfDate(&child.agent, app.approval_lender == child) and !mcpCallWaits(&child.agent)) continue;
                if (handoff_pending) {
                    deferred += 1;
                    continue;
                }
                try visit(app, child, context, body);
            }
            if (deferred > 0) debug_trace.eventf("host", "hidden_tick_deferred", .{}, "reason=scrollback_handoff_pending agents={d}", .{deferred});
        }

        fn handOnClosedFirstCues(app: *App) void {
            if (!app.main_agent.worker.hasPendingEvents()) return;
            const alloc = std.heap.c_allocator;
            var events = app.main_agent.worker.takeEvents();
            defer events.deinit(alloc);
            var dropped: usize = 0;
            var dropped_kinds: std.EnumSet(WorkerEventKind) = .empty;
            for (events.items) |event| {
                switch (event) {
                    .notification => |notification| if (comptime @hasDecl(App, "queueNotification")) app.queueNotification(notification),
                    else => {
                        dropped += 1;
                        dropped_kinds.insert(std.meta.activeTag(event));
                    },
                }
                worker_runtime.freeWorkerEvent(alloc, event);
            }
            if (dropped == 0) return;
            var kinds_buf: [max_dropped_kinds_bytes]u8 = undefined;
            debug_trace.eventf("host", "closed_first_event_dropped", .{}, "count={d} kinds={s} reason=first_instance_closed", .{
                dropped,
                joinEventKinds(&kinds_buf, dropped_kinds),
            });
        }

        pub fn retintHiddenScreens(app: *App, from: shared_theme.Theme, to: shared_theme.Theme) void {
            if (app.shell.sessionScrollbackHandoffPending()) {
                debug_trace.logf("theme", "hidden_retint_skipped reason=scrollback_handoff_pending kept=old_colors", .{});
                return;
            }
            const Themes = struct {
                from: shared_theme.Theme,
                to: shared_theme.Theme,

                fn retint(themes: @This(), visited: *App, agent: *agents.Agent) anyerror!void {
                    _ = agent;
                    try visited.shell.retintEntriesForTheme(visited.alloc, themes.from, themes.to);
                    try visited.pacer.retintForTheme(visited.alloc, themes.from, themes.to);
                }
            };
            const themes = Themes{ .from = from, .to = to };
            if (app.agent_on_screen != null and firstOpen(app)) {
                visitScreen(app, &app.main_agent, &app.main_screen, themes, Themes.retint) catch |err| {
                    debug_trace.logf("theme", "hidden_retint_failed agent=main err={s} kept=old_colors", .{@errorName(err)});
                };
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                visit(app, child, themes, Themes.retint) catch |err| {
                    debug_trace.logf("theme", "hidden_retint_failed agent={s} err={s} kept=old_colors", .{ child.id, @errorName(err) });
                };
            }
        }

        pub fn redrawHiddenTranscripts(app: *App) void {
            if (app.shell.sessionScrollbackHandoffPending()) {
                debug_trace.logf("theme", "hidden_redraw_skipped reason=scrollback_handoff_pending kept=cached_rows", .{});
                return;
            }
            const Mark = struct {
                fn mark(_: void, visited: *App, agent: *agents.Agent) anyerror!void {
                    _ = agent;
                    try visited.shell.redrawEntriesInActiveStyles(visited.alloc);
                    visited.shell.markTranscriptContentDirty();
                }
            };
            if (app.agent_on_screen != null and firstOpen(app)) {
                visitScreen(app, &app.main_agent, &app.main_screen, {}, Mark.mark) catch |err| {
                    debug_trace.logf("theme", "hidden_redraw_failed agent=main err={s} kept=cached_rows", .{@errorName(err)});
                };
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                visit(app, child, {}, Mark.mark) catch |err| {
                    debug_trace.logf("theme", "hidden_redraw_failed agent={s} err={s} kept=cached_rows", .{ child.id, @errorName(err) });
                };
            }
        }

        fn mcpCallWaits(agent: *agents.Agent) bool {
            if (comptime !agents.hasAgentField(App, "mcp_call")) return false;
            return agent.mcp_call.hasPending();
        }

        fn approvalOutOfDate(agent: *agents.Agent, lent: bool) bool {
            const prompt = &agent.approval_prompt;
            const shown = lent or (prompt.isActive() and prompt.rule_management == null);
            return agent.worker.awaitsPermissionDecision() != shown;
        }

        pub fn prepareOwnTurn(app: *App, agent: *AppAgent) !bool {
            const child = app.agent_on_screen orelse return false;
            if (child.agent.role == .instance) return false;
            if (child.agent.worker_thread == null) _ = try ensureChild(app, child.id);
            if (!child.session_attached) try attachSession(app, agent, child);
            const admitted = child.agent.child_run == null or !turnGoing(app, child);
            if (admitted) try admitOwnTurn(app, child);
            debug_trace.eventf("host", "input_routed", .{}, "agent={s}", .{child.id});
            return admitted;
        }

        pub fn openOwnTurnWork(app: *App) void {
            const child = app.agent_on_screen orelse return;
            const run = if (child.agent.child_run) |*value| value else return;
            if (run.inFlight() or run.turn_work_id.len > 0) return;
            const host = hostOf(app, child) orelse return;
            if (host.beginUserWork(app.alloc, child.id, &child.agent.worker)) |work_id| run.turn_work_id = work_id;
        }

        fn admitOwnTurn(app: *App, child: *ChildAgent) !void {
            const host = hostOf(app, child) orelse return error.SubagentHostUnavailable;
            var admitted = try host.admitUserTurn(app.alloc, child.id, app_permission_runtime.Runtime(App).livePermissionSnapshot(app, &child.agent).mode);
            defer admitted.deinit(app.alloc);
            var run = try app_agent_runtime.Runtime(App).prepareOwnTurnRun(app, child.id, host.authorityResolver(), admitted.instructions, admitted.admission);
            errdefer run.deinit(app.alloc);
            if (child.agent.child_run) |*previous| endUserWork(app.alloc, host, previous, .cancelled, "");
            try installChildRun(app, child, run);
            debug_trace.eventf("host", "own_turn_admitted", .{}, "agent={s} model={s} permission_mode={s}", .{
                child.id,
                child.agent.child_run.?.admission.model,
                @tagName(child.agent.child_run.?.admission.permission_mode),
            });
        }

        fn instanceOnScreen(app: *App) ?*AppAgent {
            const on_screen = app.agent_on_screen orelse return &app.main_agent;
            return if (on_screen.agent.role == .instance) &on_screen.agent else null;
        }

        pub const PromptKind = enum { approval, question, wait };

        pub fn notePromptAsked(app: *App, agent: *const agents.Agent, kind: PromptKind) void {
            const child = for (app.child_agents.items) |child| {
                if (&child.agent == agent) break child;
            } else return;
            app.prompt_order += 1;
            switch (kind) {
                .approval => child.approval_asked = app.prompt_order,
                .question => child.question_asked = app.prompt_order,
                .wait => child.wait_asked = app.prompt_order,
            }
        }

        pub fn lendPrompt(app: *App) void {
            if (app.approval_lender != null or app.question_lender != null or app.wait_card_lender != null) return;
            if (alternateScreenOwned(app)) return;
            const borrower = instanceOnScreen(app) orelse return;
            if (viewPickerHoldsItem(app)) return;
            if (viewHookHoldsPick(app, borrower)) return;
            if (borrower.approval_prompt.isActive() or borrower.question_prompt.isActive() or borrower.wait_card_prompt.isActive()) return;
            var oldest: ?struct { child: *ChildAgent, kind: PromptKind, asked: u64 } = null;
            for (app.child_agents.items) |child| {
                if (!lendsTo(app, child, borrower)) continue;
                const approval = &child.agent.approval_prompt;
                if (approval.isActive() and approval.rule_management == null and !parentRoutedApproval(child)) {
                    if (oldest == null or child.approval_asked < oldest.?.asked) oldest = .{ .child = child, .kind = .approval, .asked = child.approval_asked };
                }
                if (child.agent.question_prompt.isActive()) {
                    if (oldest == null or child.question_asked < oldest.?.asked) oldest = .{ .child = child, .kind = .question, .asked = child.question_asked };
                }
                if (childWaitsForCard(app, child)) {
                    if (oldest == null or child.wait_asked < oldest.?.asked) oldest = .{ .child = child, .kind = .wait, .asked = child.wait_asked };
                }
            }
            const lent = oldest orelse return;
            switch (lent.kind) {
                .approval => lendApproval(app, borrower, lent.child),
                .question => lendQuestion(app, borrower, lent.child),
                .wait => lendWaitCard(app, borrower, lent.child),
            }
            app.shell.render_requests.request(.modal);
        }

        fn lendQuestion(app: *App, borrower: *AppAgent, child: *ChildAgent) void {
            std.mem.swap(question_prompt.QuestionPrompt, &borrower.question_prompt, &child.agent.question_prompt);
            borrower.question_prompt.asker = child.displayName();
            app.question_lender = child;
            debug_trace.eventf("host", "question_lent", .{}, "agent={s}", .{child.id});
        }

        pub fn returnQuestion(app: *App) ?*ChildAgent {
            const child = app.question_lender orelse return null;
            const borrower = rootInstance(app, child);
            borrower.question_prompt.asker = "";
            std.mem.swap(question_prompt.QuestionPrompt, &borrower.question_prompt, &child.agent.question_prompt);
            app.question_lender = null;
            app.shell.render_requests.request(.modal);
            return child;
        }

        pub fn settleLentQuestion(app: *App) void {
            const child = app.question_lender orelse return;
            if (child.agent.worker.hasPendingQuestionBatch()) return;
            _ = returnQuestion(app);
            child.agent.question_prompt.discard(app.alloc, "owner_cleared");
        }

        pub fn answerLentQuestion(app: *App, comptime body: fn (*App, *AppAgent) anyerror!void) !bool {
            const child = returnQuestion(app) orelse return false;
            const Answer = struct {
                fn run(_: void, a: *App, lender: *agents.Agent) anyerror!void {
                    try body(a, lender);
                }
            };
            try visit(app, child, {}, Answer.run);
            return true;
        }

        pub fn agentNameOf(app: *App, agent: *const AppAgent) []const u8 {
            const child = hostedOf(app, agent) orelse return "";
            return child.displayName();
        }

        fn childWaitsForCard(app: *App, child: *ChildAgent) bool {
            if (app.approval_lender == child or app.question_lender == child) return false;
            if (child.agent.question_prompt.isActive()) return false;
            if (!child.agent.worker.isProcessing()) return false;
            if (modelPickerOpenFor(app, child)) return false;
            if (child.agent.worker.hasPendingModelPicker()) return false;
            return requestWaitsForUser(app, child);
        }

        fn modelPickerHolds(app: *App) bool {
            if (comptime !@hasField(App, "input_runtime")) return false;
            const input = &app.input_runtime;
            return input.picker.activeModelPickerQuery(&input.edit_state) != null;
        }

        fn viewPickerHoldsItem(app: *App) bool {
            if (comptime !@hasField(App, "model_choice_target")) return false;
            if (app.model_choice_target == null) return false;
            return modelPickerHolds(app);
        }

        fn viewHookHoldsPick(app: *App, borrower: *const AppAgent) bool {
            if (comptime !@hasField(App, "hook_gate")) return false;
            const key = app.hook_gate.heldPickAgent() orelse return false;
            const agent = openAgentAt(app, key) orelse return false;
            if (agent == borrower) return true;
            const child = hostedOf(app, agent) orelse return false;
            return lendsTo(app, child, borrower);
        }

        fn modelPickerOpenFor(app: *App, child: *const ChildAgent) bool {
            if (comptime !@hasField(App, "model_choice_target")) return false;
            if (app.model_choice_target != &child.agent) return false;
            return modelPickerHolds(app);
        }

        fn waitStatusOf(app: *App, child: *ChildAgent) ?types.RouteRecoveryStatus {
            return switch (screenOf(app, child).transcript.notebook.worker_status) {
                .route_recovery => |status| if (status.status.kind == .need_user) status.status else null,
                else => null,
            };
        }

        fn lendWaitCard(app: *App, borrower: *AppAgent, child: *ChildAgent) void {
            if (child.wait_asked == 0) return;
            const status = waitStatusOf(app, child) orelse return;
            _ = borrower.wait_card_prompt.sync(child.wait_asked, status, child.displayName());
            app.wait_card_lender = child;
            debug_trace.eventf("host", "wait_card_lent", .{}, "agent={s}", .{child.id});
        }

        pub fn returnWaitCard(app: *App) ?*ChildAgent {
            const child = app.wait_card_lender orelse return null;
            rootInstance(app, child).wait_card_prompt.clear();
            app.wait_card_lender = null;
            app.shell.render_requests.request(.modal);
            return child;
        }

        pub fn settleLentWaitCard(app: *App) void {
            const child = app.wait_card_lender orelse return;
            if (!viewKeepsWaitCard(app, child)) {
                _ = returnWaitCard(app);
                return;
            }
            const borrower = rootInstance(app, child);
            const status = waitStatusOf(app, child) orelse {
                _ = returnWaitCard(app);
                return;
            };
            if (borrower.wait_card_prompt.sync(child.wait_asked, status, child.displayName())) {
                app.shell.render_requests.request(.modal);
            }
        }

        fn viewKeepsWaitCard(app: *App, child: *ChildAgent) bool {
            if (alternateScreenOwned(app)) return false;
            if (viewPickerHoldsItem(app)) return false;
            const borrower = rootInstance(app, child);
            if (viewHookHoldsPick(app, borrower)) return false;
            if (instanceOnScreen(app) != borrower) return false;
            if (borrower.approval_prompt.isActive() or borrower.question_prompt.isActive()) return false;
            if (borrower.wait_card_prompt.asked != child.wait_asked) return false;
            return childWaitsForCard(app, child);
        }

        pub fn settleModelChoiceTarget(app: *App) void {
            if (comptime !@hasField(App, "model_choice_target")) return;
            if (app.model_choice_target == null) return;
            if (modelPickerHolds(app)) return;
            app.model_choice_target = null;
            if (comptime @hasField(App, "input_runtime")) _ = app.input_runtime.giveBackModelPickerDraftOf(app.alloc, .agent_choice);
            debug_trace.eventf("host", "model_picker_target_cleared", .{}, "", .{});
        }

        pub fn viewShows(app: *App, child: *const ChildAgent) bool {
            if (app.approval_lender == child or app.question_lender == child or app.wait_card_lender == child) return true;
            return modelPickerOpenFor(app, child);
        }

        pub fn waitCardFor(app: *const App, agent: *const AppAgent) ?*const wait_card.WaitCardPrompt {
            if (comptime agents.hasAgentField(App, "wait_card_prompt")) {
                if (alternateScreenOwned(app)) return null;
                if (!agent.wait_card_prompt.isActive()) return null;
                return &agent.wait_card_prompt;
            }
            return null;
        }

        pub fn agentWaitsForSignIn(app: *App, agent: *AppAgent) bool {
            if (agent == agents.screenAgentOf(app)) {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
                return app.shell.worker_status_state().waitsForSignIn();
            }
            const slot = hiddenSlotOf(app, agent) orelse return false;
            return slot.transcript.notebook.worker_status.waitsForSignIn();
        }

        pub fn fastModeOf(app: *App, agent: *const AppAgent) bool {
            if (comptime !@hasField(App, "fast_mode")) return false;
            if (agent == agents.screenAgentOf(app)) return app.fast_mode;
            const slot = hiddenSlotOf(app, agent) orelse {
                if (comptime @hasField(App, "main_screen")) {
                    if (agent == &app.main_agent) return false;
                }
                return app.fast_mode;
            };
            return slot.fast_mode;
        }

        pub fn setFastModeFor(app: *App, agent: *AppAgent, enabled: bool) void {
            if (comptime !@hasField(App, "fast_mode")) return;
            if (agent == agents.screenAgentOf(app)) {
                app.fast_mode = enabled;
                return;
            }
            if (hiddenSlotOf(app, agent)) |slot| slot.fast_mode = enabled;
        }

        fn hiddenSlotOf(app: *App, agent: *const AppAgent) ?*ScreenSlot {
            if (comptime @hasField(App, "main_screen")) {
                if (agent == &app.main_agent) return if (firstOpen(app)) &app.main_screen else null;
            }
            const child = hostedOf(app, agent) orelse return null;
            return screenOf(app, child);
        }

        pub fn answerWaitCard(app: *App, choice: wait_card.Choice) !bool {
            const child = returnWaitCard(app) orelse return false;
            if (comptime @hasField(App, "wait_card_enter_guard")) app.wait_card_enter_guard.arm();
            debug_trace.eventf("host", "wait_card_answered", .{}, "agent={s} choice={t}", .{ child.id, choice });
            switch (choice) {
                .retry => try visit(app, child, {}, continueInContext),
                .cancel => try visit(app, child, {}, cancelInContext),
                .sign_in => {
                    if (comptime @hasDecl(App, "beginRecoverySignIn")) try app.beginRecoverySignIn(&child.agent);
                },
                .change_model => {
                    if (comptime @hasDecl(App, "openModelPickerFor")) try app.openModelPickerFor(&child.agent);
                },
                .open_screen => try show(app, child),
                .stop => try closeSubagent(app, child),
            }
            app.shell.render_requests.request(.modal);
            return true;
        }

        fn continueInContext(_: void, _: *App, agent: *AppAgent) anyerror!void {
            if (comptime @hasDecl(@TypeOf(agent.worker), "requestRecoveryContinue")) agent.worker.requestRecoveryContinue();
        }

        fn cancelInContext(_: void, app: *App, agent: *AppAgent) anyerror!void {
            noteUserStop(app, agent);
            agent.worker.requestInteractiveCancel();
            app_worker_runtime.Runtime(App).clearPacer(app, agent, "wait_card_cancel");
        }

        fn alternateScreenOwned(app: anytype) bool {
            const State = @TypeOf(app.*);
            if (comptime !@hasField(State, "terminal")) return false;
            if (comptime !@hasField(@TypeOf(app.terminal), "alternate_screen_owner")) return false;
            return app.terminal.alternate_screen_owner != .none;
        }

        fn lendApproval(app: *App, borrower: *AppAgent, child: *ChildAgent) void {
            if (parentRoutedApproval(child)) return;
            std.mem.swap(@TypeOf(child.agent.approval_prompt), &borrower.approval_prompt, &child.agent.approval_prompt);
            app.approval_lender = child;
            debug_trace.eventf("host", "approval_lent", .{}, "agent={s}", .{child.id});
        }

        pub fn returnApproval(app: *App) ?*ChildAgent {
            const child = app.approval_lender orelse return null;
            const borrower = rootInstance(app, child);
            std.mem.swap(@TypeOf(child.agent.approval_prompt), &borrower.approval_prompt, &child.agent.approval_prompt);
            app.approval_lender = null;
            app.shell.render_requests.request(.modal);
            return child;
        }

        pub fn keepLentApproval(app: *App, agent: *AppAgent, pending: ?permission_request.PermissionRequest) bool {
            const lender = app.approval_lender orelse return false;
            const borrower = rootInstance(app, lender);
            if (agent == borrower) {
                if (pending == null) return true;
            } else if (agent == &lender.agent) {
                if (borrower.approval_prompt.request) |lent| {
                    if (pending) |request| if (request.id == lent.id) return true;
                }
            } else return false;
            _ = returnApproval(app);
            return false;
        }

        pub fn lentApproval(app: *App, agent: *AppAgent) ?*ChildAgent {
            const lender = app.approval_lender orelse return null;
            if (agent != rootInstance(app, lender)) return null;
            return lender;
        }

        pub fn approvalWorker(app: *App, agent: *AppAgent) *@TypeOf(agent.worker) {
            const lender = lentApproval(app, agent) orelse return &agent.worker;
            return &lender.agent.worker;
        }

        pub fn answerLentApproval(app: *App, agent: *AppAgent, comptime body: fn (*App, *AppAgent) anyerror!void) !bool {
            if (lentApproval(app, agent) == null) return false;
            const child = returnApproval(app).?;
            const Answer = struct {
                fn run(_: void, a: *App, lender: *agents.Agent) anyerror!void {
                    try body(a, lender);
                }
            };
            try visit(app, child, {}, Answer.run);
            return true;
        }

        pub fn hasAnotherAgent(app: *App) bool {
            listRestoredSubagents(app);
            return openAgentCount(app) > 1;
        }

        pub fn listRestoredSubagents(app: *App) void {
            syncChildList(app) catch |err| {
                debug_trace.logf("host", "child list sync failed err={s}", .{@errorName(err)});
            };
        }

        fn openAgentCount(app: *App) usize {
            return @as(usize, if (firstOpen(app)) 1 else 0) + app.child_agents.items.len;
        }

        fn syncChildList(app: *App) !void {
            var hosts: std.ArrayList(*subagent_tool_host.Runtime) = .empty;
            defer hosts.deinit(app.alloc);
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| try hosts.append(app.alloc, host);
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                for (app.child_agents.items) |hosted| {
                    if (hosted.agent.role != .instance) continue;
                    if (hosted.agent.session_persistence.subagent_host) |host| try hosts.append(app.alloc, host);
                }
            }
            const Listed = struct { id: []const u8 };
            var order: std.ArrayList(Listed) = .empty;
            defer order.deinit(app.alloc);
            var listings: std.ArrayList([]subagent_tool_host.Runtime.ChildListing) = .empty;
            defer {
                for (listings.items) |listing| subagent_tool_host.Runtime.freeChildListing(app.alloc, listing);
                listings.deinit(app.alloc);
            }
            for (hosts.items) |host| {
                const listing = try host.listChildren(app.alloc);
                listings.append(app.alloc, listing) catch |err| {
                    subagent_tool_host.Runtime.freeChildListing(app.alloc, listing);
                    return err;
                };
                for (listing) |entry| {
                    const child = findChild(app, entry.id) orelse restored: {
                        const restored_child = try addChild(app, entry.id);
                        restored_child.last_end = LastEnd.of(entry.last_outcome);
                        try showSavedTitle(app, host, restored_child);
                        const history = host.childHistory(app.alloc, entry.id) catch |err| {
                            debug_trace.logf("host", "saved reply time unavailable agent={s} err={s}", .{ entry.id, @errorName(err) });
                            break :restored restored_child;
                        };
                        defer types.freeHistoryTurnSlice(app.alloc, history);
                        restored_child.saved_reply_at_ms = latestReplyAt(history);
                        break :restored restored_child;
                    };
                    if (child.name.len == 0 and entry.name.len > 0) child.name = try app.alloc.dupe(u8, entry.name);
                    if (child.profile.len == 0) child.profile = try app.alloc.dupe(u8, entry.profile);
                    if (child.purpose.len == 0 and entry.purpose.len > 0) child.purpose = try app.alloc.dupe(u8, entry.purpose);
                    if (child.parent_host == null) setParentHost(app, child, host);
                    try order.append(app.alloc, .{ .id = entry.id });
                }
            }
            orderByListing(app.child_agents.items, order.items);
        }

        fn showSavedTitle(app: *App, host: *subagent_tool_host.Runtime, child: *ChildAgent) !void {
            const title = host.childTitle(app.alloc, child.id) catch |err| {
                debug_trace.logf("host", "saved title unavailable agent={s} err={s}", .{ child.id, @errorName(err) });
                return;
            } orelse return;
            defer app.alloc.free(title);
            try app_session_runtime.Runtime(App).setCachedSessionTitle(app, &child.agent, title);
        }

        pub fn switchList(app: *App, out: *std.ArrayList(?*ChildAgent)) !void {
            const start = out.items.len;
            try fullSwitchList(app, out);
            if (!menuActive(app)) return;
            const menu = &app.instances.agents_menu;
            const search = searchText(app);
            if (search.len > 0) {
                var kept = start;
                for (out.items[start..]) |target| {
                    if (!matchesSearch(app, target, search)) continue;
                    out.items[kept] = target;
                    kept += 1;
                }
                out.shrinkRetainingCapacity(kept);
            }
            const listed = out.items[start..];
            const at = switch (menu.highlight) {
                .on_screen => null,
                .agent => |agent| positionIn(listed, agent),
            };
            if (at) |position| {
                menu.selected = position;
            } else if (positionIn(listed, app.agent_on_screen)) |position| {
                menu.highlight = .on_screen;
                menu.selected = position;
            } else {
                menu.highlight = if (listed.len > 0) .{ .agent = listed[0] } else .on_screen;
                menu.selected = 0;
            }
        }

        fn fullSwitchList(app: *App, out: *std.ArrayList(?*ChildAgent)) !void {
            const hosted = app.child_agents.items;
            const entries = try app.alloc.alloc(OrderEntry, hosted.len);
            defer app.alloc.free(entries);
            for (hosted, entries) |child, *entry| entry.* = .{
                .role = child.agent.role,
                .root = if (child.agent.role == .subagent) instanceOrdinal(app, rootInstance(app, child)) else 0,
                .parent = if (parentSubagent(app, child)) |parent| (if (std.mem.findScalar(*ChildAgent, hosted, parent)) |index| index + 1 else null) else null,
                .urgency = stateOf(app, child).urgency(),
                .reply_at_ms = @max(child.saved_reply_at_ms, latestReplyAt(child.agent.session.agent.history.items)),
            };
            raiseParents(entries);
            const order = try app.alloc.alloc(usize, 2 * (hosted.len + 1));
            defer app.alloc.free(order);
            const switch_order = order[0 .. hosted.len + 1];
            switchOrder(entries, switch_order);
            sortSubagentGroups(entries, switch_order);
            nestSubagents(entries, switch_order, order[hosted.len + 1 ..]);
            try out.ensureUnusedCapacity(app.alloc, switch_order.len);
            for (switch_order) |position| {
                if (position == 0 and !firstOpen(app)) continue;
                out.appendAssumeCapacity(if (position == 0) null else hosted[position - 1]);
            }
        }

        fn searchText(app: *App) []const u8 {
            if (!menuActive(app)) return "";
            return app.input_runtime.edit_state.input.items;
        }

        fn rowAbove(app: *App, target: ?*ChildAgent) !?ListedAgent {
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try fullSwitchList(app, &order);
            const at = positionIn(order.items, target) orelse return null;
            if (at == 0) return null;
            return .{ .agent = order.items[at - 1] };
        }

        fn matchesSearch(app: *App, target: ?*ChildAgent, search: []const u8) bool {
            var buf: [instance_name_bytes]u8 = undefined;
            return matchesSearchText(noteName(app, target, &buf), targetAgent(app, target).session_title.items, purposeOf(target), search);
        }

        pub fn noteName(app: *App, child: ?*ChildAgent, buf: []u8) []const u8 {
            if (child) |value| if (value.agent.role == .subagent) return value.displayName();
            if (openInstanceCount(app) <= 1) return "main";
            const number = instanceNumber(app, child) orelse return "fx";
            return std.mem.print(buf, "fx {d}", .{number}) catch "fx";
        }

        pub fn instanceNumber(app: *App, child: ?*ChildAgent) ?usize {
            var number: usize = 0;
            if (firstOpen(app)) {
                number += 1;
                if (child == null) return number;
            }
            for (app.child_agents.items) |value| {
                if (value.agent.role != .instance) continue;
                number += 1;
                if (value == child) return number;
            }
            return null;
        }

        pub const Home = struct { name: []const u8, key: []const u8 };

        pub fn homeOfScreen(app: *App, name_buf: []u8) ?Home {
            const child = app.agent_on_screen orelse return null;
            if (child.agent.role != .subagent) return null;
            return .{ .name = noteName(app, screenInstance(app), name_buf), .key = switchKey(app) };
        }

        fn screenInstance(app: *App) ?*ChildAgent {
            const child = app.agent_on_screen orelse return null;
            if (child.agent.role != .subagent) return child;
            const root = rootInstance(app, child);
            if (root == &app.main_agent) return null;
            for (app.child_agents.items) |entry| if (&entry.agent == root) return entry;
            return null;
        }

        pub fn waitingNote(app: *App, buf: []u8) []const u8 {
            var first: ?*ChildAgent = null;
            var found = false;
            var state: InstanceState = .needs_approval;
            var count: usize = 0;
            if (app.agent_on_screen != null and firstOpen(app)) {
                const main_waiting = if (app.main_agent.approval_prompt.request) |request|
                    request.origin == .active_session
                else
                    false;
                const asks = app.main_agent.question_prompt.isActive();
                if (main_waiting or asks or requestWaitsForUser(app, null)) {
                    found = true;
                    state = if (main_waiting) .needs_approval else if (asks) .has_question else .needs_you;
                    count += 1;
                }
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                if (viewShows(app, child)) continue;
                const approval = child.agent.approval_prompt.isActive() and !parentRoutedApproval(child);
                const asks = child.agent.question_prompt.isActive();
                if (!approval and !asks and !requestWaitsForUser(app, child)) continue;
                if (!found) {
                    first = child;
                    found = true;
                    state = if (approval) .needs_approval else if (asks) .has_question else .needs_you;
                }
                count += 1;
            }
            if (!found) return finishedNote(app, buf);
            if (count > 1) return std.mem.print(buf, "{d} agents require attention", .{count}) catch "";
            var name_buf: [32]u8 = undefined;
            return std.mem.print(buf, "{s} {s}", .{ noteName(app, first, &name_buf), state.label() }) catch "";
        }

        pub fn switchKey(app: *App) []const u8 {
            return if (composerIdle(app)) "↓" else "ctrl+x";
        }

        pub fn composerIdle(app: *App) bool {
            if (comptime !@hasField(App, "input_runtime")) return true;
            const input = &app.input_runtime;
            if (input.edit_state.input.items.len > 0) return false;
            if (input.entities.pasted_blocks.items.len > 0) return false;
            if (agents.screenAgentOf(app).pending_images.items.len > 0) return false;
            return input.composer_history.activeIndex() == null;
        }

        fn positionIn(order: []const ?*ChildAgent, agent: ?*ChildAgent) ?usize {
            for (order, 0..) |value, index| if (value == agent) return index;
            return null;
        }

        pub fn anyWorkGoing(app: *App) bool {
            if (app.main_agent.worker.isProcessing() or app.main_agent.worker.queuedPromptCount() > 0) return true;
            for (app.child_agents.items) |child| if (child.workGoing()) return true;
            return false;
        }

        pub fn busiest(app: *App) Busiest {
            var most: InstanceState = .idle;
            if (firstOpen(app)) most = moreUrgent(most, stateOf(app, null));
            for (app.child_agents.items) |child| {
                most = moreUrgent(most, stateOf(app, child));
            }
            return busyAs(most) orelse .idle;
        }

        pub fn takeBeganWork(app: *App) bool {
            var began = false;
            if (firstOpen(app)) began = app.main_agent.worker.takeBeganWork() or began;
            for (app.child_agents.items) |child| {
                began = child.agent.worker.takeBeganWork() or began;
            }
            return began;
        }

        pub fn needsUserElsewhere(app: *App, buf: []u8) ?BusyAgent {
            if (app.agent_on_screen != null and firstOpen(app)) {
                if (waitsForUserAs(stateOf(app, null))) |doing| {
                    return .{ .name = noteName(app, null, buf), .doing = doing };
                }
            }
            for (app.child_agents.items) |child| {
                if (child == app.agent_on_screen) continue;
                if (waitsForUserAs(stateOf(app, child))) |doing| {
                    return .{ .name = noteName(app, child, buf), .doing = doing };
                }
            }
            return null;
        }

        pub fn queuedWorkElsewhere(app: *App, buf: []u8) ?[]const u8 {
            if (app.agent_on_screen != null and firstOpen(app) and app.main_agent.worker.queuedPromptCount() > 0) {
                return noteName(app, null, buf);
            }
            for (app.child_agents.items) |child| {
                if (child != app.agent_on_screen and child.agent.worker.queuedPromptCount() > 0) return noteName(app, child, buf);
                if (hostOf(app, child)) |host| if (host.hasWaitingMessage(child.id)) return noteName(app, child, buf);
            }
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| if (host.waitingMessageAgent(buf)) |name| return name;
            for (app.child_agents.items) |child| {
                if (child.parent_host) |host| if (host.waitingMessageAgent(buf)) |name| return name;
                if (comptime agents.hasAgentField(App, "session_persistence")) {
                    if (child.agent.session_persistence.subagent_host) |host| if (host.waitingMessageAgent(buf)) |name| return name;
                }
            }
            return null;
        }

        pub fn restartWaits(app: *App) bool {
            return app.restart_phase.waits();
        }

        pub fn shareRestartPhase(app: *App, agent: *AppAgent) void {
            if (comptime !@hasField(App, "restart_phase")) return;
            agent.worker.restart_phase = &app.restart_phase;
        }

        pub fn requestYields(app: *App) void {
            app.restart_phase.ask();
            yieldStepOnRestartAgents(app, .request);
        }

        pub fn releaseYields(app: *App) void {
            yieldStepOnRestartAgents(app, .release);
        }

        pub fn cancelYields(app: *App) void {
            if (!app.restart_phase.takeBack()) return;
            yieldStepOnRestartAgents(app, .cancel);
        }

        const YieldStep = enum { request, release, cancel };

        fn yieldStepOnRestartAgents(app: *App, comptime step: YieldStep) void {
            yieldStep(&app.main_agent.worker, step);
            for (app.child_agents.items) |child| yieldStep(&child.agent.worker, step);
        }

        fn yieldStep(worker: anytype, comptime step: YieldStep) void {
            switch (step) {
                .request => worker.noteRestartAsked(),
                .release => worker.releaseYield(),
                .cancel => worker.noteRestartCancelled(),
            }
        }

        pub fn anyTurnRunning(app: *App) bool {
            return anyTurnBusy(app, false);
        }

        pub fn anyTurnProcessing(app: *App) bool {
            if (app.main_agent.worker.isProcessing()) return true;
            for (app.child_agents.items) |child| {
                if (child.agent.worker.isProcessing()) return true;
            }
            return false;
        }

        pub fn anyTurnUnheld(app: *App) bool {
            return anyTurnBusy(app, true);
        }

        fn anyTurnBusy(app: *App, comptime held_counts_as_stopped: bool) bool {
            if (workerBusy(&app.main_agent.worker, held_counts_as_stopped)) return true;
            for (app.child_agents.items) |child| {
                const worker = &child.agent.worker;
                if (workerBusy(worker, held_counts_as_stopped)) return true;
            }
            return deliveriesPending(app, null) or anyStartInFlight(app);
        }

        fn anyStartInFlight(app: *App) bool {
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| if (host.startInFlight()) return true;
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                for (app.child_agents.items) |child| {
                    if (child.agent.session_persistence.subagent_host) |host| if (host.startInFlight()) return true;
                }
            }
            return false;
        }

        fn workerBusy(worker: anytype, comptime held_counts_as_stopped: bool) bool {
            const runs = if (held_counts_as_stopped) worker.turnActivity() == .running else worker.isProcessing();
            return runs or worker.hasPendingEvents();
        }

        fn deliveriesPending(app: *App, host: ?*subagent_tool_host.Runtime) bool {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            if (app.child_handoffs.posts.items.len > 0) return true;
            const wanted = host orelse return app.child_handoffs.reports.items.len > 0;
            for (app.child_handoffs.reports.items) |report| {
                if (report.host == wanted) return true;
            }
            return false;
        }

        pub fn logHeldWork(app: *App) void {
            if (!debug_trace.isScopeEnabled("upgrade")) return;
            var name_buf: [32]u8 = undefined;
            const main_queued = app.main_agent.worker.queuedPromptCount();
            if (firstOpen(app) and main_queued > 0) {
                debug_trace.logf("upgrade", "event=held_work_dropped agent={s} prompts={d} reason=upgrade_restart", .{ noteName(app, null, &name_buf), main_queued });
            }
            for (app.child_agents.items) |child| {
                const queued = child.agent.worker.queuedPromptCount();
                if (queued == 0) continue;
                debug_trace.logf("upgrade", "event=held_work_dropped agent={s} prompts={d} reason=upgrade_restart", .{ noteName(app, child, &name_buf), queued });
            }
        }

        fn targetAgent(app: *App, target: ?*ChildAgent) *AppAgent {
            return if (target) |child| &child.agent else &app.main_agent;
        }

        pub fn noteFinishedTurns(app: *App) void {
            var changed = false;
            if (firstOpen(app)) changed = noteFinished(&app.main_agent, app.agent_on_screen == null) or changed;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                changed = noteFinished(&child.agent, child == app.agent_on_screen) or changed;
            }
            if (changed) app.shell.render_requests.request(.footer);
        }

        fn noteFinished(agent: *AppAgent, on_screen: bool) bool {
            const going = turnInFlight(agent);
            const finished = if (on_screen) false else agent.finished_unseen or (agent.was_working and !going);
            const changed = going != agent.was_working or finished != agent.finished_unseen;
            agent.was_working = going;
            agent.finished_unseen = finished;
            return changed;
        }

        pub fn workingNote(app: *App, buf: []u8) []const u8 {
            var count: usize = 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent or child == app.agent_on_screen) continue;
                if (stateOf(app, child) == .working) count += 1;
            }
            if (count == 0) return "";
            return std.mem.print(buf, "{d} subagent{s} working", .{ count, if (count == 1) "" else "s" }) catch "";
        }

        pub fn subagentWaitCount(app: *App) usize {
            const screen = agents.screenAgentOf(app);
            if (screen.stream.active) return 0;
            var count: usize = 0;
            for (app.child_agents.items) |child| {
                if (ownSubagentWorking(app, screen, child)) count += 1;
            }
            return count;
        }

        fn ownSubagentWorking(app: *App, owner: @TypeOf(agents.screenAgentOf(app)), child: *ChildAgent) bool {
            return child.agent.role == .subagent and
                ownerOf(app, hostOf(app, child)) == owner and
                (turnInFlight(&child.agent) or resultPending(app, child));
        }

        pub fn screenSubagentsWorking(app: *App) bool {
            const screen = agents.screenAgentOf(app);
            if (hostBusy(app, app_session_runtime.Runtime(App).ownSubagentHost(screen))) return true;
            for (app.child_agents.items) |child| {
                const busy = turnInFlight(&child.agent) or resultPending(app, child) or
                    hostBusy(app, app_session_runtime.Runtime(App).ownSubagentHost(&child.agent));
                if (busy and subagentBelow(app, screen, child)) return true;
            }
            return false;
        }

        pub fn reportSubagentStatus(app: *App) void {
            if (comptime !@hasDecl(App, "writeProgramStatus")) return;
            var slots: usize = program_status.max_subagent_records;
            for (app.child_agents.items) |child| {
                child.status_slot = child.agent.role == .subagent and slots > 0 and subagentWaits(app, child);
                if (child.status_slot) slots -= 1;
            }
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent or child.status_slot or slots == 0 or !subagentWorking(app, child)) continue;
                child.status_slot = true;
                slots -= 1;
            }
            var buffer: program_status.SubagentReportBuffer = undefined;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent or child.status_slot) continue;
                const report = child.status_record.clear(&buffer, child.id) orelse continue;
                debug_trace.logf("program_status", "subagent report agent={s} activity=cleared", .{child.id});
                app.writeProgramStatus(report);
            }
            for (app.child_agents.items) |child| {
                if (!child.status_slot) continue;
                var message: program_status.MessageBuilder = .{};
                const activity = subagentActivity(app, child, &message);
                const report = child.status_record.update(&buffer, child.id, child.displayName(), activity) orelse continue;
                debug_trace.logf("program_status", "subagent report agent={s} activity={s}", .{ child.id, @tagName(activity) });
                app.writeProgramStatus(report);
            }
        }

        pub fn invalidateSubagentStatus(app: *App) void {
            for (app.child_agents.items) |child| child.status_record.invalidate();
        }

        fn subagentActivity(app: *App, child: *ChildAgent, message: *program_status.MessageBuilder) program_status.Activity {
            if (subagentWaitsOnApproval(app, child)) {
                const request = subagentApproval(app, child).request.?.view();
                return .{ .blocked = .{ .kind = .permission, .message = approval_ui.programStatusMessage(request, message) } };
            }
            if (subagentQuestion(app, child).projection()) |projection| {
                return .{ .blocked = .{ .kind = .question, .message = program_status.questionMessage(projection, message) } };
            }
            return if (subagentWorking(app, child)) .working else .settled;
        }

        fn subagentWaits(app: *App, child: *ChildAgent) bool {
            return subagentWaitsOnApproval(app, child) or subagentQuestion(app, child).isActive();
        }

        fn subagentWaitsOnApproval(app: *App, child: *ChildAgent) bool {
            return subagentApproval(app, child).isActive() and !parentRoutedApproval(child);
        }

        fn subagentWorking(app: *App, child: *ChildAgent) bool {
            return child.workGoing() or resultPending(app, child);
        }

        fn subagentApproval(app: *App, child: *ChildAgent) *approval_prompt.ApprovalPrompt {
            return if (app.approval_lender == child) &rootInstance(app, child).approval_prompt else &child.agent.approval_prompt;
        }

        fn subagentQuestion(app: *App, child: *ChildAgent) *question_prompt.QuestionPrompt {
            return if (app.question_lender == child) &rootInstance(app, child).question_prompt else &child.agent.question_prompt;
        }

        fn hostBusy(app: *App, host: ?*subagent_tool_host.Runtime) bool {
            const own = host orelse return false;
            return !own.quiet() or deliveriesPending(app, own);
        }

        fn subagentBelow(app: *App, owner: *const AppAgent, child: *ChildAgent) bool {
            var current = child;
            for (0..app.child_agents.items.len) |_| {
                if (current.agent.role != .subagent) return false;
                const parent = ownerOf(app, hostOf(app, current)) orelse return false;
                if (parent == owner) return true;
                current = hostedOf(app, parent) orelse return false;
            }
            return false;
        }

        pub fn screenWorkGoing(app: *App) bool {
            return turnInFlight(agents.screenAgentOf(app)) or screenSubagentsWorking(app);
        }

        pub fn subagentWaitStatus(app: *App) SubagentWait {
            const count = subagentWaitCount(app);
            if (count == 0) return .{};
            const screen = agents.screenAgentOf(app);
            const now_ms = io_mod.milliTimestamp();
            const ended_at = newestTurnEndedAt(screen.session.agent.history.items);
            const since_ms: i64 = if (ended_at > 0 and ended_at <= now_ms) ended_at else 0;
            var out: std.Io.Writer = .fixed(&app.instances.subagent_wait_buf);
            out.print("• waiting on {d} subagent{s}", .{ count, if (count == 1) "" else "s" }) catch return .{};
            if (since_ms > 0) {
                out.writeAll(" (") catch return .{};
                activity_status.writeElapsed(&out, @divTrunc(now_ms - since_ms, activity_status.activity_clock_ms_per_second)) catch return .{};
                out.writeByte(')') catch return .{};
            }
            out.print(" · {s} to view", .{switchKey(app)}) catch return .{};
            return .{ .label = out.buffered(), .since_ms = since_ms };
        }

        pub fn finishedNote(app: *App, buf: []u8) []const u8 {
            if (openInstanceCount(app) <= 1) return "";
            var first: ?*ChildAgent = null;
            var found = false;
            var count: usize = 0;
            if (firstOpen(app) and app.agent_on_screen != null and app.main_agent.finished_unseen) {
                found = true;
                count += 1;
            }
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance or child == app.agent_on_screen or !child.agent.finished_unseen) continue;
                if (!found) first = child;
                found = true;
                count += 1;
            }
            if (!found) return "";
            var name_buf: [32]u8 = undefined;
            const name = noteName(app, first, &name_buf);
            return if (count > 1)
                std.mem.print(buf, "{s} and {d} more finished", .{ name, count - 1 }) catch ""
            else
                std.mem.print(buf, "{s} finished", .{name}) catch "";
        }

        pub fn menuActive(app: *const App) bool {
            if (comptime !@hasField(App, "instances")) return false;
            return app.instances.agents_menu.open;
        }

        pub fn anyStashedDraft(app: *const App) bool {
            if (comptime @hasField(App, "instances")) {
                if (app.instances.agents_menu.draft) |*draft| {
                    if (draft.holdsInput()) return true;
                }
            }
            if (comptime @hasField(App, "main_screen")) {
                if (app.main_screen.draft.holdsInput()) return true;
            }
            if (comptime @hasField(App, "child_agents")) {
                for (app.child_agents.items) |child| {
                    if (comptime @hasField(@TypeOf(child.*), "screen")) {
                        if (child.screen.draft.holdsInput()) return true;
                    }
                }
            }
            return false;
        }

        pub fn openMenu(app: *App) !void {
            if (comptime !@hasField(App, "instances")) return;
            listRestoredSubagents(app);
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            const menu = &app.instances.agents_menu;
            menu.selected = positionIn(order.items, app.agent_on_screen) orelse 0;
            menu.window_start = 0;
            menu.highlight = .{ .agent = app.agent_on_screen };
            menu.origin = .{ .agent = app.agent_on_screen };
            menu.close_armed = null;
            menu.edit_run = null;
            setDraftAside(app);
            menu.open = true;
            debug_trace.eventf("host", "agents_menu_opened", .{}, "agents={d} position={d} agent={s}", .{
                order.items.len,
                menu.selected + 1,
                nameOf(app.agent_on_screen),
            });
            app.shell.render_requests.request(.footer);
        }

        pub fn closeMenu(app: *App) bool {
            if (!menuActive(app)) return false;
            endMenu(app);
            debug_trace.eventf("host", "agents_menu_closed", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        fn endMenu(app: *App) void {
            const menu = &app.instances.agents_menu;
            menu.open = false;
            menu.highlight = .on_screen;
            menu.origin = .on_screen;
            menu.close_armed = null;
            menu.edit_run = null;
            putDraftBack(app);
            app.shell.render_requests.request(.footer);
        }

        fn setDraftAside(app: *App) void {
            const menu = &app.instances.agents_menu;
            if (menu.draft != null) return;
            menu.draft = composer_stash.State.capture(app.input_runtime.composerStashView());
        }

        fn putDraftBack(app: *App) void {
            const menu = &app.instances.agents_menu;
            if (menu.draft) |*draft| {
                const search_bytes = app.input_runtime.edit_state.input.items.len;
                if (search_bytes > 0) debug_trace.logf("host", "agent list search dropped bytes={d}", .{search_bytes});
                app.input_runtime.inputResetState().clearCurrent(app.alloc);
                draft.restore(app.alloc, app.input_runtime.composerStashView());
                menu.draft = null;
            }
        }

        pub fn searchChanged(app: *App) void {
            if (!menuActive(app)) return;
            const menu = &app.instances.agents_menu;
            menu.close_armed = null;
            menu.window_start = 0;
            previewHighlight(app) catch |err| {
                debug_trace.logf("host", "agent list search preview failed err={s}; keeping agent={s}", .{ @errorName(err), nameOf(app.agent_on_screen) });
            };
            debug_trace.eventf("host", "agents_menu_search", .{}, "bytes={d} agent={s}", .{ searchText(app).len, nameOf(app.agent_on_screen) });
            app.shell.render_requests.request(.footer);
        }

        fn previewHighlight(app: *App) !void {
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            if (order.items.len == 0) return;
            const menu = &app.instances.agents_menu;
            const target = order.items[@min(menu.selected, order.items.len - 1)];
            menu.highlight = .{ .agent = target };
            if (target != app.agent_on_screen) try show(app, target);
        }

        pub fn backMenu(app: *App) !bool {
            if (!menuActive(app)) return false;
            const origin = app.instances.agents_menu.origin;
            endMenu(app);
            switch (origin) {
                .agent => |agent| {
                    var order: std.ArrayList(?*ChildAgent) = .empty;
                    defer order.deinit(app.alloc);
                    try switchList(app, &order);
                    if (positionIn(order.items, agent) != null) {
                        try show(app, agent);
                    } else {
                        debug_trace.logf("host", "agents menu origin closed; keeping agent={s}", .{nameOf(app.agent_on_screen)});
                    }
                },
                .on_screen => debug_trace.logf("host", "agents menu origin closed; keeping agent={s}", .{nameOf(app.agent_on_screen)}),
            }
            debug_trace.eventf("host", "agents_menu_back", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        pub fn moveMenu(app: *App, delta: i32, row_budget: u16) !bool {
            if (!menuActive(app)) return false;
            disarmClose(app);
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            if (order.items.len == 0) return true;
            const menu = &app.instances.agents_menu;
            menu.window_start = agents_menu_presentation.windowStart(menuProjection(app), row_budget);
            const current = @min(menu.selected, order.items.len - 1);
            if (delta < 0 and current == 0) {
                endMenu(app);
                debug_trace.eventf("host", "agents_menu_closed", .{}, "agent={s} reason=first_row", .{nameOf(app.agent_on_screen)});
                return true;
            }
            const last: i64 = @intCast(order.items.len - 1);
            menu.selected = @intCast(std.math.clamp(@as(i64, @intCast(current)) + delta, 0, last));
            const target = order.items[menu.selected];
            menu.highlight = .{ .agent = target };
            if (target != app.agent_on_screen) try show(app, target);
            menu.window_start = agents_menu_presentation.windowStart(menuProjection(app), row_budget);
            app.shell.render_requests.request(.footer);
            debug_trace.eventf("host", "agents_menu_previewed", .{}, "position={d} agent={s}", .{ menu.selected + 1, nameOf(target) });
            return true;
        }

        pub fn submitMenu(app: *App) !bool {
            if (!menuActive(app)) return false;
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            const selected = app.instances.agents_menu.selected;
            endMenu(app);
            if (order.items.len > 0) {
                const chosen = order.items[@min(selected, order.items.len - 1)];
                if (chosen != app.agent_on_screen) try show(app, chosen);
            }
            debug_trace.eventf("host", "agents_menu_chosen", .{}, "agent={s}", .{nameOf(app.agent_on_screen)});
            return true;
        }

        pub fn menuProjection(app: *App) render_input.AgentsMenuProjection {
            if (!menuActive(app)) return .{};
            const menu = &app.instances.agents_menu;
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            switchList(app, &order) catch return .{};
            menu.rows.clearRetainingCapacity();
            menu.rows.ensureTotalCapacity(app.alloc, order.items.len) catch return .{};
            menu.names.clearRetainingCapacity();
            menu.names.ensureTotalCapacity(app.alloc, order.items.len * instance_name_bytes) catch return .{};
            menu.activities.clearRetainingCapacity();
            menu.activities.ensureTotalCapacity(app.alloc, order.items.len * activity_bytes) catch return .{};
            const now_ms = io_mod.milliTimestamp();
            for (order.items) |target| {
                const agent = targetAgent(app, target);
                const subagent: ?*ChildAgent = if (target) |child| (if (child.agent.role == .subagent) child else null) else null;
                const model = provider_runtime.modelOf(app, agent);
                const state = stateOf(app, target);
                const name = noteName(app, target, menu.names.addManyAsArrayAssumeCapacity(instance_name_bytes));
                const activity_state = rowActivityState(subagent, state, now_ms, menu.activities.addManyAsArrayAssumeCapacity(activity_bytes));
                menu.rows.appendAssumeCapacity(.{
                    .name = name,
                    .subagent = subagent != null,
                    .nested = if (subagent) |child| searchText(app).len == 0 and parentSubagent(app, child) != null else false,
                    .title = agent.session_title.items,
                    .purpose = purposeOf(target),
                    .profile = listedProfile(if (subagent) |child| child.profile else agent.profile.profile.name),
                    .state = activity_state orelse state.label(),
                    .state_tone = state.tone(),
                    .model = model,
                    .effort = effortLabel(app, agent, model),
                });
            }
            if (menu.selected >= menu.rows.items.len) menu.selected = menu.rows.items.len -| 1;
            if (order.items.len == 0) return .{ .rows = menu.rows.items, .search = searchText(app) };
            const chosen = order.items[@min(menu.selected, order.items.len - 1)];
            const closable = deleteCloses(app, chosen);
            return .{
                .rows = menu.rows.items,
                .selected = menu.selected,
                .window_start = menu.window_start,
                .selected_closable = closable,
                .selected_instance = isInstance(chosen),
                .close_armed = closable and armedFor(menu, chosen),
                .search = searchText(app),
            };
        }

        fn listedProfile(name: []const u8) []const u8 {
            return if (std.mem.eql(u8, name, profiles.main_name)) "" else name;
        }

        pub fn noteKeyPress(app: *App, pressed: ?CloseKey) void {
            if (comptime !@hasField(App, "instances")) return;
            const menu = &app.instances.agents_menu;
            const run = menu.edit_run orelse return;
            if (pressed == run) return;
            menu.edit_run = null;
        }

        pub fn noteSearchEditKey(app: *App, key: CloseKey) void {
            if (comptime !@hasField(App, "instances")) return;
            app.instances.agents_menu.edit_run = key;
        }

        pub fn pressCloseKey(app: *App, key: CloseKey) !bool {
            if (!menuActive(app)) return false;
            if (app.instances.agents_menu.edit_run == key) {
                debug_trace.eventf("host", "agents_menu_close_ignored", .{}, "key={s} reason=search_run", .{@tagName(key)});
                return true;
            }
            var order: std.ArrayList(?*ChildAgent) = .empty;
            defer order.deinit(app.alloc);
            try switchList(app, &order);
            if (order.items.len == 0) return true;
            const menu = &app.instances.agents_menu;
            const target = order.items[@min(menu.selected, order.items.len - 1)];
            if (!deleteCloses(app, target)) return true;
            if (!armedFor(menu, target)) {
                menu.close_armed = .{ .agent = target };
                debug_trace.eventf("host", "agents_menu_close_armed", .{}, "agent={s}", .{if (target) |child| child.id else "first"});
                app.shell.render_requests.request(.footer);
                return true;
            }
            menu.close_armed = null;
            if (isInstance(target)) {
                try closeInstanceFromMenu(app, target);
            } else {
                try closeSubagent(app, target.?);
            }
            return true;
        }

        fn isInstance(target: ?*ChildAgent) bool {
            const child = target orelse return true;
            return child.agent.role != .subagent;
        }

        fn deleteCloses(app: *App, target: ?*ChildAgent) bool {
            return !isInstance(target) or openInstanceCount(app) > 1;
        }

        fn armedFor(menu: *const AgentsMenu, target: ?*ChildAgent) bool {
            const armed = menu.close_armed orelse return false;
            return armed.agent == target;
        }

        fn closeInstanceFromMenu(app: *App, target: ?*ChildAgent) !void {
            const menu = &app.instances.agents_menu;
            if (target) |child| try closeInstance(app, child) else try closeFirstInstance(app);
            if (menuActive(app)) {
                var order: std.ArrayList(?*ChildAgent) = .empty;
                defer order.deinit(app.alloc);
                try switchList(app, &order);
                menu.window_start = @min(menu.window_start, menu.selected);
                app.shell.render_requests.request(.footer);
            }
        }

        pub fn disarmClose(app: *App) void {
            if (comptime !@hasField(App, "instances")) return;
            const menu = &app.instances.agents_menu;
            if (menu.close_armed == null) return;
            menu.close_armed = null;
            debug_trace.eventf("host", "agents_menu_close_disarmed", .{}, "reason=key", .{});
            app.shell.render_requests.request(.footer);
        }

        fn closeSubagent(app: *App, child: *ChildAgent) !void {
            const host = hostOf(app, child) orelse {
                debug_trace.logf("host", "close dropped agent={s} reason=no_host", .{child.id});
                return;
            };
            const id = try app.alloc.dupe(u8, child.id);
            defer app.alloc.free(id);
            const closed = host.closeChild(id, .user) catch |err| switch (err) {
                error.CloseNotSaved => {
                    debug_trace.logf("host", "close not saved agent={s}", .{id});
                    return;
                },
                else => return err,
            };
            if (closed == null) {
                debug_trace.logf("host", "close found no child agent={s}", .{id});
                return;
            }
            _ = try dropClosedSubagents(app);
        }

        pub fn dropClosedSubagents(app: *App) !bool {
            if (app.shell.sessionScrollbackHandoffPending()) {
                if (anyClosedWaiting(app)) debug_trace.eventf("host", "closed_drop_deferred", .{}, "reason=scrollback_handoff_pending", .{});
                return false;
            }
            var dropped = false;
            while (try takeAnyClosed(app)) |ids| {
                defer {
                    for (ids) |id| app.alloc.free(id);
                    app.alloc.free(ids);
                }
                for (ids) |id| if (findChild(app, id)) |child| {
                    try closeBranch(app, child);
                    dropped = true;
                };
            }
            return dropped;
        }

        fn anyClosedWaiting(app: *App) bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (firstOpen(app)) if (app.main_agent.session_persistence.subagent_host) |host| if (host.hasClosed()) return true;
            for (app.child_agents.items) |child| if (child.agent.session_persistence.subagent_host) |host| if (host.hasClosed()) return true;
            return false;
        }

        fn takeAnyClosed(app: *App) !?[][]u8 {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            if (firstOpen(app)) if (app.main_agent.session_persistence.subagent_host) |host| {
                const ids = try host.takeClosed(app.alloc);
                if (ids.len > 0) return ids;
            };
            for (app.child_agents.items) |child| if (child.agent.session_persistence.subagent_host) |host| {
                const ids = try host.takeClosed(app.alloc);
                if (ids.len > 0) return ids;
            };
            return null;
        }

        fn descendsFrom(app: *App, entry: *const ChildAgent, ancestor: *const ChildAgent) bool {
            var current = entry;
            while (current.agent.role == .subagent) {
                const owner = ownerOf(app, hostOf(app, current)) orelse return false;
                const hosted = hostedOf(app, owner) orelse return false;
                if (hosted == ancestor) return true;
                current = hosted;
            }
            return false;
        }

        fn inBranch(branch: []const *ChildAgent, value: ?*ChildAgent) bool {
            const wanted = value orelse return false;
            return std.mem.findScalar(*ChildAgent, branch, wanted) != null;
        }

        fn closeBranch(app: *App, child: *ChildAgent) !void {
            var branch: std.ArrayList(*ChildAgent) = .empty;
            defer branch.deinit(app.alloc);
            try branch.append(app.alloc, child);
            for (app.child_agents.items) |entry| {
                if (entry != child and descendsFrom(app, entry, child)) try branch.append(app.alloc, entry);
            }
            const parent: ?*ChildAgent = if (ownerOf(app, hostOf(app, child))) |owner| hostedOf(app, owner) else null;
            if (inBranch(branch.items, app.agent_on_screen)) {
                const above = try rowAbove(app, child);
                try show(app, if (above) |row| row.agent else parent);
            }
            const menu = &app.instances.agents_menu;
            stopSet(app, branch.items, null);
            debug_trace.eventf("host", "subagent_closed", .{}, "agent={s} subagents={d}", .{ child.id, branch.items.len - 1 });
            dropSet(app, branch.items);
            if (menuActive(app)) {
                var order: std.ArrayList(?*ChildAgent) = .empty;
                defer order.deinit(app.alloc);
                try switchList(app, &order);
                menu.window_start = @min(menu.window_start, menu.selected);
                app.shell.render_requests.request(.footer);
            }
        }

        fn stopSet(app: *App, set: []const *ChildAgent, first_host: ?*subagent_tool_host.Runtime) void {
            const menu = &app.instances.agents_menu;
            if (menu.close_armed) |armed| if (inBranch(set, armed.agent)) {
                menu.close_armed = null;
                debug_trace.eventf("host", "agents_menu_close_disarmed", .{}, "reason=closed", .{});
            };
            if (inBranch(set, app.approval_lender)) _ = returnApproval(app);
            if (inBranch(set, app.question_lender)) _ = returnQuestion(app);
            if (inBranch(set, app.wait_card_lender)) _ = returnWaitCard(app);
            if (comptime @hasField(App, "model_choice_target")) {
                if (app.model_choice_target) |target| {
                    for (set) |entry| {
                        if (target != &entry.agent) continue;
                        app.model_choice_target = null;
                        if (comptime @hasField(App, "input_runtime")) _ = app.input_runtime.giveBackModelPickerDraftOf(app.alloc, .agent_choice);
                        break;
                    }
                }
            }
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (first_host) |host| host.closeTree();
                for (set) |entry| if (entry.agent.session_persistence.subagent_host) |host| host.closeTree();
            }
            for (set) |entry| {
                entry.agent.worker.requestCancel();
                entry.agent.worker.requestShutdown();
                if (comptime agents.hasAgentField(App, "mcp_call")) entry.agent.mcp_call.end();
                entry.agent.managed_executions.shutdown();
            }
            for (set) |entry| {
                if (entry.agent.worker_thread) |thread| thread.join();
                entry.agent.worker_thread = null;
                if (entry.agent.child_run) |*run| {
                    finishRun(run, .cancelled);
                    if (hostOf(app, entry)) |host| endUserWork(app.alloc, host, run, .cancelled, "");
                }
            }
        }

        fn dropSet(app: *App, set: []const *ChildAgent) void {
            var index = set.len;
            while (index > 0) {
                index -= 1;
                dropHosted(app, set[index]);
            }
        }

        fn effortLabel(app: *App, agent: *const AppAgent, model: []const u8) []const u8 {
            if (agent.effort.isDefault()) return "";
            const capabilities = model_capabilities.resolveForApp(App, app, model);
            return model_capabilities.effectiveEffortLabel(capabilities, &agent.effort);
        }

        pub fn pollSessionTitles(app: *App) !bool {
            const SessionRuntime = app_session_runtime.Runtime(App);
            var changed = false;
            if (firstOpen(app)) changed = try SessionRuntime.pollSessionTitleGeneration(app, &app.main_agent);
            for (app.child_agents.items) |child| {
                if (try SessionRuntime.pollSessionTitleGeneration(app, &child.agent)) changed = true;
            }
            return changed;
        }

        pub fn firstOpen(app: anytype) bool {
            if (comptime !@hasField(App, "instances")) return true;
            return app.instances.first_open;
        }

        pub fn firstInstance(app: anytype) ?*AppAgent {
            if (firstOpen(app)) return &app.main_agent;
            for (app.child_agents.items) |child| if (child.agent.role == .instance) return &child.agent;
            return null;
        }

        pub fn openInstanceCount(app: *App) usize {
            var count: usize = if (firstOpen(app)) 1 else 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role == .instance) count += 1;
            }
            return count;
        }

        fn instanceOrdinal(app: *App, agent: *const AppAgent) usize {
            var ordinal: usize = 0;
            for (app.child_agents.items) |child| {
                if (child.agent.role != .instance) continue;
                ordinal += 1;
                if (&child.agent == agent) return ordinal;
            }
            return 0;
        }

        pub fn footerIndicator(app: *App) []const u8 {
            if (openAgentCount(app) <= 1) return "";
            var name_buf: [32]u8 = undefined;
            const name = footerName(app, &name_buf);
            const key = switchKey(app);
            const separator = if (composerIdle(app)) " " else " · ";
            return std.mem.print(&app.instances.label_buf, "{s}{s}{s}", .{ name, separator, key }) catch key;
        }

        fn footerName(app: *App, buf: []u8) []const u8 {
            if (app.agent_on_screen) |child| if (child.agent.role == .subagent) return child.footerLabel();
            const total = openInstanceCount(app);
            if (total <= 1) return "main";
            const position = instanceNumber(app, app.agent_on_screen) orelse 1;
            return std.mem.print(buf, "fx {d}/{d}", .{ position, total }) catch "fx";
        }

        pub fn rootInstance(app: *App, child: *const ChildAgent) *AppAgent {
            var current = child;
            while (true) {
                const owner = ownerOf(app, hostOf(app, current)) orelse return &app.main_agent;
                if (owner == &app.main_agent) return owner;
                const hosted = hostedOf(app, owner) orelse return &app.main_agent;
                if (hosted.agent.role == .instance) return owner;
                current = hosted;
            }
        }

        fn parentSubagent(app: *App, child: *const ChildAgent) ?*ChildAgent {
            const owner = ownerOf(app, hostOf(app, child)) orelse return null;
            const hosted = hostedOf(app, owner) orelse return null;
            return if (hosted.agent.role == .subagent) hosted else null;
        }

        fn ownerOf(app: *App, host: ?*subagent_tool_host.Runtime) ?*AppAgent {
            const wanted = host orelse return null;
            if (app_session_runtime.Runtime(App).ownSubagentHost(&app.main_agent) == wanted) return &app.main_agent;
            for (app.child_agents.items) |child| {
                if (app_session_runtime.Runtime(App).ownSubagentHost(&child.agent) == wanted) return &child.agent;
            }
            return null;
        }

        pub fn withdrawAnsweredApproval(app: *App, agent: *AppAgent) void {
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            _ = host.withdrawAnsweredApproval(child.id);
        }

        fn hostedOf(app: *App, agent: *const AppAgent) ?*ChildAgent {
            for (app.child_agents.items) |child| if (&child.agent == agent) return child;
            return null;
        }

        fn parentRoutedApproval(child: *const ChildAgent) bool {
            const run = if (child.agent.child_run) |*value| value else return false;
            if (child.agent.approval_prompt.any_time) return false;
            return run.turn != null and run.startedByParent();
        }

        fn lendsTo(app: *App, child: *const ChildAgent, borrower: *const AppAgent) bool {
            return child.agent.role == .subagent and rootInstance(app, child) == borrower;
        }

        pub fn show(app: *App, target: ?*ChildAgent) !void {
            const from = app.agent_on_screen;
            if (from == target) return;
            if (comptime @hasDecl(App, "closeQueryMenus")) app.closeQueryMenus(if (from) |child| &child.agent else &app.main_agent, "agent_switched");
            if (comptime @hasDecl(App, "dropHeldModelQueryForScreenChange")) app.dropHeldModelQueryForScreenChange();
            attach(app, target);
            if (target) |child| {
                if (!child.session_attached) attachSession(app, agents.screenAgentOf(app), child) catch |err| {
                    debug_trace.logf("host", "session not opened on show agent={s} err={s}", .{ child.id, @errorName(err) });
                };
                if (!child.view_built) buildSavedView(app, agents.screenAgentOf(app), child);
            }
            debug_trace.eventf("host", "agent_switched", .{}, "agent={s} from={s}", .{ nameOf(target), nameOf(from) });
            app_session_runtime.Runtime(App).syncTerminalTitle(app, agents.screenAgentOf(app));
            try app.shell.requestTerminalReset(&app.metrics);
            app.shell.render_requests.request(.footer);
            debug_trace.eventf("host", "screen_reprinted", .{}, "agent={s} entries={d}", .{
                nameOf(target),
                app.shell.notebook.entries.items.len,
            });
        }

        fn buildView(app: *App, agent: *AppAgent, history: []const types.HistoryTurn) !void {
            if (history.len > 0) return app_session_runtime.Runtime(App).rebuildChildView(app, agent, history);
            const welcome = try ui_render.welcomeMessage(app.alloc);
            defer app.alloc.free(welcome);
            try app.writeTranscriptClassified(welcome, true, .welcome);
        }

        fn buildSavedView(app: *App, agent: *AppAgent, child: *ChildAgent) void {
            child.view_built = true;
            if (child.agent.role == .instance) {
                const instance_history = child.agent.session.agent.history.items;
                buildView(app, agent, instance_history) catch |err| {
                    debug_trace.logf("host", "instance view failed agent={s} err={s}", .{ child.id, @errorName(err) });
                };
                if (instance_history.len == 0) app_session_runtime.Runtime(App).writeSessionsUnsavedNotice(app, &child.agent) catch |err| {
                    debug_trace.logf("host", "instance unsaved notice failed agent={s} err={s}", .{ child.id, @errorName(err) });
                };
                return;
            }
            const host = hostOf(app, child) orelse return;
            const history = host.childHistory(app.alloc, child.id) catch |err| {
                debug_trace.logf("host", "saved view unavailable agent={s} err={s}", .{ child.id, @errorName(err) });
                return;
            };
            defer types.freeHistoryTurnSlice(app.alloc, history);
            buildView(app, agent, history) catch |err| {
                debug_trace.logf("host", "saved view failed agent={s} err={s}", .{ child.id, @errorName(err) });
                return;
            };
            debug_trace.eventf("host", "agent_view_rebuilt", .{}, "agent={s} turns={d}", .{ child.id, history.len });
        }

        fn attach(app: *App, target: ?*ChildAgent) void {
            _ = returnQuestion(app);
            _ = returnApproval(app);
            _ = returnWaitCard(app);
            const leaving = screenOf(app, app.agent_on_screen);
            const arriving = screenOf(app, target);
            if (leaving == arriving) return;
            const searching = menuActive(app);
            var search: composer_stash.State = if (searching) composer_stash.State.capture(app.input_runtime.composerStashView()) else .{};
            if (searching) putDraftBack(app);
            leaving.draft = composer_stash.State.capture(app.input_runtime.composerStashView());
            app.shell.swapSlot(&leaving.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &leaving.pacer);
            std.mem.swap(bool, &app.fast_mode, &leaving.fast_mode);
            app.shell.swapSlot(&arriving.transcript);
            std.mem.swap(AssistantPacer, &app.pacer, &arriving.pacer);
            std.mem.swap(bool, &app.fast_mode, &arriving.fast_mode);
            arriving.draft.restore(app.alloc, app.input_runtime.composerStashView());
            if (searching) {
                setDraftAside(app);
                search.restore(app.alloc, app.input_runtime.composerStashView());
            }
            app.agent_on_screen = target;
            app.screen_owner = if (target) |child| &child.agent else null;
        }

        fn turnGoing(app: *App, child: *ChildAgent) bool {
            return child.workGoing() or pacerOf(app, child).hasPending();
        }

        fn runHoldReason(app: *App, child: *ChildAgent) ?[]const u8 {
            if (turnGoing(app, child)) return "turn_going";
            if (app.shell.sessionScrollbackHandoffPending()) return "scrollback_handoff_pending";
            return null;
        }

        fn pacerOf(app: *App, child: *ChildAgent) *AssistantPacer {
            return if (app.agent_on_screen == child) &app.pacer else &child.screen.pacer;
        }

        pub fn traceRows(app: *App, alloc: Allocator, out: *std.ArrayList(TraceRow), crash_report: bool) !void {
            for (app.child_agents.items) |child| {
                const agent = &child.agent;
                if (agent.role != .subagent) continue;
                const model = provider_runtime.modelOf(app, agent);
                try out.append(alloc, .{
                    .id = child.id,
                    .name = child.name,
                    .profile = if (child.profile.len > 0) child.profile else profiles.main_name,
                    .title = agent.session_title.items,
                    .state = try traceState(app, child, alloc, crash_report),
                    .model = model,
                    .effort = effortLabel(app, agent, model),
                    .status = try statusText(app, child, alloc),
                    .host = child.parent_host,
                });
            }
        }

        fn traceState(app: *App, child: *ChildAgent, alloc: Allocator, crash_report: bool) ![]const u8 {
            if (!crash_report) return @tagName(stateOf(app, child));
            const worker = (try child.agent.worker.trySnapshotState(alloc)) orelse return "unavailable";
            defer worker.deinit(alloc);
            return @tagName(stateRead(app, child, .{ .snapshot = &worker }));
        }

        fn statusText(app: *App, target: ?*ChildAgent, alloc: Allocator) ![]const u8 {
            const state: *const worker_status.State = if (target == app.agent_on_screen) blk: {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return "";
                break :blk app.shell.worker_status_state();
            } else &screenOf(app, target).transcript.notebook.worker_status;
            const projection = state.projection() orelse return "";
            return switch (projection) {
                .turn_thinking => |row| try alloc.dupe(u8, row.label),
                .none, .tool_slot => "",
            };
        }

        pub fn hiddenDraftOf(app: *App, agent: *agents.Agent) ?*composer_stash.State {
            const on_screen: *agents.Agent = if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
            if (agent == on_screen) return null;
            if (agent == &app.main_agent) return if (firstOpen(app)) &app.main_screen.draft else null;
            for (app.child_agents.items) |child| {
                if (&child.agent == agent) return &child.screen.draft;
            }
            return null;
        }

        fn screenOf(app: *App, child: ?*ChildAgent) *ScreenSlot {
            return if (child) |value| &value.screen else &app.main_screen;
        }

        fn rowActivityState(subagent: ?*ChildAgent, state: InstanceState, now_ms: i64, buf: *[activity_bytes]u8) ?[]const u8 {
            if (state != .working) return null;
            const child = subagent orelse return null;
            const seconds = activity_status.turnSeconds(child.agent.stream, now_ms) orelse return null;
            var writer = std.Io.Writer.fixed(buf);
            writer.print("{s} ", .{state.label()}) catch return null;
            activity_status.writeElapsed(&writer, seconds) catch return null;
            return writer.buffered();
        }

        fn resultPending(app: *App, child: *ChildAgent) bool {
            return child.hasUnapplied(pacerOf(app, child), .live);
        }

        fn stateOf(app: *App, target: ?*ChildAgent) InstanceState {
            return stateRead(app, target, .live);
        }

        fn stateRead(app: *App, target: ?*ChildAgent, worker: WorkerRead) InstanceState {
            if (target) |child| {
                if (app.approval_lender == child) return .needs_approval;
                if (app.question_lender == child) return .has_question;
                if (viewShows(app, child)) return .waiting;
                if (parentRoutedApproval(child) and child.agent.approval_prompt.isActive()) return .working;
            }
            const last_end: LastEnd = if (target) |child| (if (child.agent.role == .subagent) child.last_end else .done) else .done;
            const state = instanceState(targetAgent(app, target), requestWaitsForUser(app, target), last_end, worker);
            const child = target orelse return state;
            if (child.agent.role != .subagent) return state;
            return switch (state) {
                .idle, .finished, .failed, .stopped => if (child.hasUnapplied(pacerOf(app, child), worker)) .working else state,
                .working, .waiting, .needs_approval, .has_question, .needs_you => state,
            };
        }

        fn requestWaitsForUser(app: *App, target: ?*ChildAgent) bool {
            if (comptime @hasField(App, "hook_gate")) {
                if (app.hook_gate.holdsPickFor(@intFromPtr(targetAgent(app, target)))) return false;
            }
            if (target == app.agent_on_screen) {
                if (comptime !@hasDecl(@TypeOf(app.shell), "worker_status_state")) return false;
                return app.shell.worker_status_state().waitsForUser();
            }
            return screenOf(app, target).transcript.notebook.worker_status.waitsForUser();
        }

        pub fn agentRequestWaitsForUser(app: *App, agent: *AppAgent) bool {
            const child = hostedOf(app, agent) orelse return false;
            return requestWaitsForUser(app, child);
        }

        fn nameOf(child: ?*ChildAgent) []const u8 {
            return if (child) |value| value.id else "main";
        }

        pub fn shutdownChildren(app: *App) void {
            noteQuitting(app);
            releaseScreenForShutdown(app);
            attach(app, null);
            closeHandoffs(app);
            for (app.child_agents.items) |child| {
                child.agent.worker.requestShutdown();
                if (comptime agents.hasAgentField(App, "mcp_call")) child.agent.mcp_call.end();
                child.agent.managed_executions.shutdown();
            }
            for (app.child_agents.items) |child| _ = child.bound.waitReleased(releaseTimeoutMs());
            var index = app.child_agents.items.len;
            while (index > 0) {
                index -= 1;
                const child = app.child_agents.items[index];
                const kept = child.bound.held();
                const closed = if (kept) visit(app, child, {}, closeInContext) else visit(app, child, {}, shutdownInContext);
                closed catch |err| {
                    app_session_runtime.Runtime(App).recordShutdownFailure(firstInstance(app) orelse &app.main_agent, err);
                };
                if (kept) noteKept(child, "shutdown");
            }
        }

        fn releaseScreenForShutdown(app: *App) void {
            app.shell.cancelSessionScrollbackHandoff("shutdown");
        }

        fn noteKept(child: *const ChildAgent, at: []const u8) void {
            debug_trace.logf(
                "host",
                "child_release_timeout child={s} at={s} kept=agent,worker reason=slot_thread_holds_worker finished_prompts=settled session=closed",
                .{ child.id, at },
            );
        }

        pub fn stopChildren(app: *App, comptime mode: enum { cooperative, force }) void {
            noteQuitting(app);
            releaseScreenForShutdown(app);
            attach(app, null);
            closeHandoffs(app);
            for (app.child_agents.items) |child| {
                child.agent.worker.requestCancel();
                child.agent.worker.requestShutdown();
                if (comptime agents.hasAgentField(App, "mcp_call")) child.agent.mcp_call.end();
                switch (mode) {
                    .cooperative => child.agent.managed_executions.shutdown(),
                    .force => child.agent.managed_executions.terminateForProcessExit(),
                }
            }
            for (app.child_agents.items) |child| {
                if (child.agent.worker_thread) |thread| thread.join();
                child.agent.worker_thread = null;
                if (child.agent.child_run) |*run| finishRun(run, .cancelled);
            }
        }

        fn closeHandoffs(app: *App) void {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            app.child_handoffs.closed = true;
            for (app.child_handoffs.posts.items) |post| post.settle(.closed);
            app.child_handoffs.posts.clearRetainingCapacity();
            for (app.child_handoffs.reports.items) |post| {
                debug_trace.eventf("host", "child_delivery_dropped", .{}, "child={s} work_id={s} reason=shutdown", .{ post.child_id, post.work_id });
                post.destroy();
            }
            app.child_handoffs.reports.clearRetainingCapacity();
        }

        fn deliverReports(app: *App) void {
            while (oldestReport(app)) |post| {
                if (subagent_delivery_test_controls.deferred(post.child_id)) return;
                deliverReport(app, post) catch |err| {
                    debug_trace.eventf("host", "child_delivery_dropped", .{}, "child={s} work_id={s} kind={s} reason={s}", .{ post.child_id, post.work_id, @tagName(post.kind), @errorName(err) });
                };
                removeDelivered(app, post);
            }
        }

        fn oldestReport(app: *App) ?*ReportPost {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            if (app.child_handoffs.closed or app.child_handoffs.reports.items.len == 0) return null;
            return app.child_handoffs.reports.items[0];
        }

        fn removeDelivered(app: *App, post: *ReportPost) void {
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            std.debug.assert(app.child_handoffs.reports.items[0] == post);
            _ = app.child_handoffs.reports.orderedRemove(0);
            post.destroy();
        }

        pub fn handoffMailWaiting(app: *App, agent: *AppAgent) bool {
            const Waiting = struct { host: *subagent_tool_host.Runtime, from_owner: bool };
            var waiting: std.ArrayList(Waiting) = .empty;
            defer waiting.deinit(handoff_alloc);
            {
                app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
                defer app.child_handoffs.mutex.unlock(io_mod.getIo());
                if (app.child_handoffs.closed) return false;
                for (app.child_handoffs.reports.items) |post| {
                    waiting.append(handoff_alloc, .{ .host = post.host, .from_owner = post.from_owner }) catch return false;
                }
            }
            if (waiting.items.len == 0) return false;
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            for (waiting.items) |entry| {
                if (receiverOf(app, entry.host, entry.from_owner) == agent) return true;
            }
            return false;
        }

        pub fn hostMailWaiting(app: *App, host: *subagent_tool_host.Runtime) bool {
            const owner = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                break :blk ownerOf(app, host) orelse return false;
            };
            return handoffMailWaiting(app, owner);
        }

        fn receiverOf(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool) ?*AppAgent {
            const owner = ownerOf(app, host) orelse return null;
            if (!from_owner) return owner;
            const child = hostedOf(app, owner) orelse return null;
            return ownerOf(app, hostOf(app, child));
        }

        pub fn reserveMessagePlace(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool) subagent_tool_host.PostReportError!void {
            const receiver = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                break :blk receiverOf(app, host, from_owner) orelse return error.AgentGone;
            };
            if (receiver.worker.stopsForRestart()) return error.ReceiverRestarting;
            if (!receiver.worker.reserveAgentMessage()) return error.QueueFull;
        }

        pub fn releaseMessagePlace(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool) void {
            const receiver = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                break :blk receiverOf(app, host, from_owner) orelse return;
            };
            receiver.worker.releaseAgentMessage();
        }

        pub fn messageStartedBy(app: *App, host: *subagent_tool_host.Runtime, from_owner: bool, child_id: []const u8) ?subagent_reports.StartedBy {
            if (!from_owner) return host.turnStartedBy(child_id);
            const sender_host, const sender = blk: {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                const owner = ownerOf(app, host) orelse return null;
                const child = hostedOf(app, owner) orelse return null;
                break :blk .{ hostOf(app, child) orelse return null, child };
            };
            return sender_host.turnStartedBy(sender.id);
        }

        fn deliverReport(app: *App, post: *ReportPost) !void {
            const message = post.kind == .message;
            const target = receiverOf(app, post.host, message and post.from_owner) orelse return error.AgentGone;
            const owner_child: ?*ChildAgent = if (message and post.from_owner) blk: {
                const owner = ownerOf(app, post.host) orelse return error.AgentGone;
                break :blk hostedOf(app, owner) orelse return error.AgentGone;
            } else null;
            const sender = if (owner_child) |child| (if (child.name.len > 0) child.name else child.id) else post.agent;
            const limit = target.worker.effectiveAgentTurnSettings().max_tool_result_bytes;
            const text = switch (post.kind) {
                .report => try subagent_reports.message(app.alloc, .{
                    .agent = sender,
                    .child_id = post.child_id,
                    .work_id = post.work_id,
                    .outcome = post.outcome,
                    .output = post.text,
                    .dropped = post.dropped,
                    .end = post.end,
                    .idle = post.idle,
                }, limit),
                .message => subagent_reports.messageText(app.alloc, sender, post.child_id, post.text, limit, post.started_by, post.typed_lines) catch |err| {
                    target.worker.releaseAgentMessage();
                    return err;
                },
            };
            defer app.alloc.free(text);
            app.postAgentMessage(target, text, .child, if (message) .message else .report) catch |err| {
                if (err == error.ReceiverRestarting) try noteMessageDroppedForRestart(app, sender, text.len);
                return err;
            };
            debug_trace.eventf("host", "child_delivery_posted", .{}, "child={s} work_id={s} kind={s}", .{ post.child_id, post.work_id, @tagName(post.kind) });
        }

        fn noteMessageDroppedForRestart(app: *App, sender: []const u8, bytes: usize) !void {
            debug_trace.logf("upgrade", "event=held_work_dropped kind=message bytes={d} reason=upgrade_restart", .{bytes});
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            const body = try app.alloc.print(message_dropped_for_restart_notice, .{sender});
            defer app.alloc.free(body);
            try app.writeDomainNotice(.{ .topic = "update", .tone = .neutral, .body = body }, true);
        }

        pub fn takePosts(app: *App) void {
            startHeldContinues(app);
            deliverReports(app);
            var posts: std.ArrayList(*Post) = .empty;
            {
                app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
                defer app.child_handoffs.mutex.unlock(io_mod.getIo());
                if (app.child_handoffs.closed) return;
                std.mem.swap(std.ArrayList(*Post), &posts, &app.child_handoffs.posts);
            }
            defer posts.deinit(handoff_alloc);
            var held: std.ArrayList(*Post) = .empty;
            defer held.deinit(handoff_alloc);
            for (posts.items) |post| {
                if (post.run != null) if (findChild(app, post.turn.child_id orelse "")) |child| if (runHoldReason(app, child)) |reason| {
                    held.append(handoff_alloc, post) catch {
                        debug_trace.eventf("host", "child_handoff_failed", .{}, "agent={s} kind=run reason=OutOfMemory", .{child.id});
                        post.settle(.failed);
                        continue;
                    };
                    if (!post.held) debug_trace.eventf("host", "child_run_held", .{}, "agent={s} reason={s}", .{ child.id, reason });
                    post.held = true;
                    continue;
                };
                const kind = if (post.run == null) "bind" else "run";
                const taken = if (post.run == null) bindPost(app, post) else startPost(app, post);
                if (taken) |_| {
                    post.settle(.taken);
                } else |err| {
                    debug_trace.eventf("host", "child_handoff_failed", .{}, "agent={s} kind={s} reason={s}", .{ post.turn.child_id orelse "", kind, @errorName(err) });
                    post.settle(switch (err) {
                        error.Cancelled => .closed,
                        error.ReceiverRestarting => .restarting,
                        else => .failed,
                    });
                }
            }
            if (held.items.len == 0) return;
            app.child_handoffs.mutex.lockUncancelable(io_mod.getIo());
            defer app.child_handoffs.mutex.unlock(io_mod.getIo());
            if (app.child_handoffs.closed) {
                for (held.items) |post| post.settle(.closed);
            } else app.child_handoffs.posts.insertSlice(handoff_alloc, 0, held.items) catch {
                for (held.items) |post| post.settle(.failed);
            };
        }

        fn setParentHost(app: *App, child: *ChildAgent, host: *subagent_tool_host.Runtime) void {
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            child.parent_host = host;
            if (child.agent.root_instance == null) child.agent.root_instance = rootInstance(app, child);
        }

        fn startHeldContinues(app: *App) void {
            if (comptime !runtime_profile.allows(App, .auto_upgrade)) return;
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| host.startHeldContinues();
            for (app.child_agents.items) |child| {
                const host = child.agent.session_persistence.subagent_host orelse continue;
                host.startHeldContinues();
            }
        }

        fn noteQuitting(app: *App) void {
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| host.noteQuitting();
            for (app.child_agents.items) |child| {
                const host = child.agent.session_persistence.subagent_host orelse continue;
                host.noteQuitting();
            }
        }

        fn hostWithResolver(app: *App, resolver: *subagent_authority.Resolver) ?*subagent_tool_host.Runtime {
            if (app_session_runtime.Runtime(App).subagentHost(app)) |host| if (host.authorityResolver() == resolver) return host;
            for (app.child_agents.items) |child| {
                const host = child.agent.session_persistence.subagent_host orelse continue;
                if (host.authorityResolver() == resolver) return host;
            }
            return null;
        }

        fn hostOf(app: *App, child: *const ChildAgent) ?*subagent_tool_host.Runtime {
            return child.parent_host orelse app_session_runtime.Runtime(App).subagentHost(app);
        }

        fn bindPost(app: *App, post: *Post) !void {
            const child = try ensureChild(app, post.turn.child_id orelse return error.ChildNotAttached);
            if (post.turn.live_authority) |resolver| if (hostWithResolver(app, resolver)) |host| setParentHost(app, child, host);
            child.bound.hold();
            post.turn.hosted_worker = &child.agent.worker;
            post.turn.hosted_release = &child.bound;
        }

        fn startPost(app: *App, post: *Post) !void {
            const child = findChild(app, post.turn.child_id orelse return error.ChildNotAttached) orelse
                return error.ChildNotAttached;
            if (child.agent.child_run) |*run| if (run.inFlight()) return error.ChildBusy;
            if (child.name.len == 0) if (post.turn.child_name) |name| {
                child.name = try app.alloc.dupe(u8, name);
            };
            if (child.purpose.len == 0) if (post.turn.child_purpose) |purpose| {
                child.purpose = try app.alloc.dupe(u8, purpose);
            };
            if (!post.turn.hostedTurnBegins()) {
                debug_trace.logf("host", "child run refused agent={s} work_id={s}: its stop came first, so its turn does not begin and the stop counted its messages", .{ child.id, post.run.?.work_id });
                return error.Cancelled;
            }
            try installChildRun(app, child, post.run.?);
            post.run = null;
            const start: Start = .{ .post = post, .child = child };
            visit(app, child, start, startInContext) catch |err| {
                finishRun(&child.agent.child_run.?, .failed);
                return err;
            };
            post.turn.hostedTurnTaken();
            debug_trace.eventf("host", "child_run_started", .{}, "agent={s} work_id={s}", .{ child.id, child.agent.child_run.?.work_id });
        }

        const Start = struct { post: *Post, child: *ChildAgent };

        fn attachSession(app: *App, agent: *AppAgent, child: *ChildAgent) !void {
            if (comptime app_process_runtime.cooperativeHost(App)) return error.SubagentHostUnavailable;
            const host = hostOf(app, child) orelse return error.SubagentHostUnavailable;
            const session = try host.openChildSession(child.id);
            try app_session_runtime.Runtime(App).attachChildV2Session(app, agent, session);
            child.session_attached = true;
            debug_trace.eventf("host", "child_session_opened", .{}, "agent={s} turns={d}", .{ child.id, agent.session.agent.history.items.len });
        }

        pub fn buildFirstRunView(app: *App, agent: *agents.Agent, child: *ChildAgent) !void {
            const history = agent.session.agent.history.items;
            try buildView(app, agent, history);
            child.view_built = true;
            debug_trace.eventf("host", "agent_view_rebuilt", .{}, "agent={s} turns={d}", .{ child.id, history.len });
        }

        fn startInContext(start: Start, app: *App, agent: *agents.Agent) anyerror!void {
            const post = start.post;
            if (!start.child.session_attached) try attachSession(app, agent, start.child);
            if (!start.child.view_built) try buildFirstRunView(app, agent, start.child);
            agent.prompt_work_id = start.child.agent.child_run.?.work_id;
            defer agent.prompt_work_id = null;
            if (comptime runtime_profile.allows(App, .auto_upgrade)) {
                if (post.continues_yielded) {
                    try continueChildYieldedTurn(app, agent, start.child);
                    return;
                }
            }
            if (!try app.enqueueParentMessage(agent, post.message)) return error.PromptNotAdmitted;
        }

        fn continueChildYieldedTurn(app: *App, agent: *agents.Agent, child: *ChildAgent) !void {
            const SessionRuntime = app_session_runtime.Runtime(App);
            const work_id = child.agent.child_run.?.work_id;
            const v2 = agent.session_persistence.v2 orelse {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=continue_failed", .{ child.id, work_id });
                return error.YieldedTurnMissing;
            };
            SessionRuntime.noteInterruptedRequest(agent, v2);
            const resumed = agent.session_persistence.pending_request_resume;
            const yielded = agent.session_persistence.pending_resume_yielded;
            agent.session_persistence.pending_request_resume = null;
            agent.session_persistence.pending_resume_yielded = false;
            if (!yielded or resumed == null) {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=continue_failed", .{ child.id, work_id });
                return error.YieldedTurnMissing;
            }
            SessionRuntime.continueStoppedTurn(app, agent, resumed.?, .yielded) catch |err| {
                debug_trace.eventf("host", "child_continue_failed", .{}, "agent={s} work_id={s} reason=continue_failed err={s}", .{ child.id, work_id, @errorName(err) });
                return err;
            };
        }

        fn ensureChild(app: *App, id: []const u8) !*ChildAgent {
            const child = findChild(app, id) orelse try addChild(app, id);
            if (child.agent.worker_thread == null) {
                try app_process_runtime.Runtime(App).startAgentWorkerThread(app, &child.agent);
                debug_trace.eventf("host", "agent_started", .{}, "agent={s}", .{id});
            }
            return child;
        }

        fn takeScreenId(app: *App) u64 {
            if (comptime !@hasField(App, "next_screen_id")) return 0;
            const id = app.next_screen_id;
            app.next_screen_id += 1;
            return id;
        }

        fn addChild(app: *App, id: []const u8) !*ChildAgent {
            const child = try app.alloc.create(ChildAgent);
            errdefer app.alloc.destroy(child);
            child.* = .{ .id = try app.alloc.dupe(u8, id), .agent = .{ .app = @ptrCast(app), .role = .subagent, .screen_id = takeScreenId(app) } };
            errdefer app.alloc.free(child.id);
            shareRestartPhase(app, &child.agent);
            {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                try app.child_agents.append(app.alloc, child);
            }
            debug_trace.eventf("host", "agent_registered", .{}, "agent={s} parent=main", .{child.id});
            child.agent.worker.trace_agent = child.id;
            child.agent.worker.trace_registered = true;
            child.agent.worker.hands_back_leftover_feedback = true;
            return child;
        }

        pub fn addInstance(app: *App) !*ChildAgent {
            const child = try app.alloc.create(ChildAgent);
            errdefer app.alloc.destroy(child);
            child.* = .{ .id = try app.alloc.dupe(u8, "instance"), .agent = .{ .app = @ptrCast(app), .role = .instance, .screen_id = takeScreenId(app) } };
            errdefer app.alloc.free(child.id);
            shareRestartPhase(app, &child.agent);
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
            try app.child_agents.append(app.alloc, child);
            return child;
        }

        pub fn nameInstance(app: *App, child: *ChildAgent, session_id: ?[]const u8) !void {
            const id = try app.alloc.dupe(u8, session_id orelse "instance");
            app.alloc.free(child.id);
            child.id = id;
            child.agent.worker.trace_agent = child.id;
            child.agent.worker.trace_registered = true;
            debug_trace.eventf("host", "agent_registered", .{}, "agent={s} parent=host", .{child.id});
        }

        pub fn closeInstance(app: *App, child: *ChildAgent) !void {
            try closeTree(app, &child.agent, child, nextInstanceAfter(app, child), child.id);
            dropResumeHandoffOnClose(&child.agent, child.id);
            dropHosted(app, child);
        }

        pub fn closeFirstInstance(app: *App) !void {
            const next = instanceAfterFirst(app) orelse return error.LastInstance;
            const first = &app.main_agent;
            try closeTree(app, first, null, next, "first");
            dropResumeHandoffOnClose(first, "first");
            if (comptime @hasDecl(App, "clearMonitorRecord")) app.clearMonitorRecord();
            visitScreen(app, first, &app.main_screen, {}, shutdownInContext) catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(&next.agent, err);
            };
            app.main_screen.deinit(app.alloc);
            app.main_screen = .{};
            app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
            app.instances.first_open = false;
            app.permission_state.authority_mutex.unlock(io_mod.getIo());
            forgetAgent(app, first);
        }

        fn dropResumeHandoffOnClose(agent: *AppAgent, name: []const u8) void {
            const intent = agent.session_persistence.resume_handoff_intent;
            if (intent == .none) return;
            debug_trace.logf("host", "resume_handoff_dropped reason=instance_closed instance={s} intent={s}", .{ name, @tagName(intent) });
            agent.session_persistence.resume_handoff_intent = .none;
        }

        pub fn liftResumeIntent(app: *App) void {
            for (app.child_agents.items) |child| {
                if (child.agent.role != .subagent) continue;
                const intent = child.agent.session_persistence.resume_handoff_intent;
                if (intent == .none) continue;
                child.agent.session_persistence.resume_handoff_intent = .none;
                rootInstance(app, child).session_persistence.resume_handoff_intent = intent;
            }
            var holder: ?*AppAgent = null;
            var saved: ?*AppAgent = null;
            if (firstOpen(app)) noteResumeCandidate(&app.main_agent, &holder, &saved);
            for (app.child_agents.items) |child| {
                if (child.agent.role == .instance) noteResumeCandidate(&child.agent, &holder, &saved);
            }
            const from = holder orelse return;
            const to = saved orelse return;
            if (from == to or app_session_runtime.Runtime(App).savedSessionId(from) != null) return;
            const intent = from.session_persistence.resume_handoff_intent;
            from.session_persistence.resume_handoff_intent = .none;
            to.session_persistence.resume_handoff_intent = intent;
            debug_trace.logf("host", "resume_intent_moved reason=unsaved_instance intent={s}", .{@tagName(intent)});
        }

        fn noteResumeCandidate(agent: *AppAgent, holder: *?*AppAgent, saved: *?*AppAgent) void {
            if (holder.* == null and agent.session_persistence.resume_handoff_intent != .none) holder.* = agent;
            if (saved.* == null and app_session_runtime.Runtime(App).savedSessionId(agent) != null) saved.* = agent;
        }

        fn closeTree(app: *App, root: *AppAgent, hosted: ?*ChildAgent, next: ?*ChildAgent, label: []const u8) !void {
            var tree: std.ArrayList(*ChildAgent) = .empty;
            defer tree.deinit(app.alloc);
            for (app.child_agents.items) |entry| {
                if (entry.agent.role == .subagent and rootInstance(app, entry) == root) try tree.append(app.alloc, entry);
            }
            const on_screen = app.agent_on_screen;
            if (on_screen == hosted or inBranch(tree.items, on_screen)) {
                const above = try rowAbove(app, hosted);
                try show(app, if (above) |row| row.agent else next);
            }
            const root_host: ?*subagent_tool_host.Runtime = if (comptime agents.hasAgentField(App, "session_persistence")) root.session_persistence.subagent_host else null;
            stopSet(app, tree.items, root_host);
            root.worker.requestCancel();
            debug_trace.eventf("host", "instance_closed", .{}, "agent={s} subagents={d}", .{ label, tree.items.len });
            dropSet(app, tree.items);
        }

        pub fn stopSubagentsForSwitch(app: *App, root: *AppAgent) !usize {
            var tree: std.ArrayList(*ChildAgent) = .empty;
            defer tree.deinit(app.alloc);
            var working: usize = 0;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role != .subagent or rootInstance(app, entry) != root) continue;
                try tree.append(app.alloc, entry);
                if (entry.agent.child_run) |*run| {
                    if (run.inFlight()) working += 1;
                }
            }
            if (tree.items.len == 0) return 0;
            const hosted = hostedOf(app, root);
            if (inBranch(tree.items, app.agent_on_screen)) try show(app, hosted);
            const root_host: ?*subagent_tool_host.Runtime = if (comptime agents.hasAgentField(App, "session_persistence")) root.session_persistence.subagent_host else null;
            stopSet(app, tree.items, root_host);
            debug_trace.eventf("host", "switch_stopped_subagents", .{}, "subagents={d} working={d}", .{ tree.items.len, working });
            dropSet(app, tree.items);
            return working;
        }

        fn nextInstanceAfter(app: *App, child: *const ChildAgent) ?*ChildAgent {
            var seen = false;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role != .instance) continue;
                if (seen) return entry;
                if (entry == child) seen = true;
            }
            if (firstOpen(app)) return null;
            for (app.child_agents.items) |entry| {
                if (entry.agent.role == .instance and entry != child) return entry;
            }
            return null;
        }

        fn instanceAfterFirst(app: *App) ?*ChildAgent {
            for (app.child_agents.items) |entry| if (entry.agent.role == .instance) return entry;
            return null;
        }

        fn forgetAgent(app: *App, agent: *AppAgent) void {
            if (comptime @hasField(App, "clipboard_read")) app.clipboard_read.forget(agent);
            if (comptime @hasField(App, "hook_gate")) app.hook_gate.forgetAgent(@intFromPtr(agent));
        }

        pub fn openAgentAt(app: *App, key: usize) ?*AppAgent {
            if (firstOpen(app) and key == @intFromPtr(&app.main_agent)) return &app.main_agent;
            for (app.child_agents.items) |child| {
                if (@intFromPtr(&child.agent) == key) return &child.agent;
            }
            return null;
        }

        pub fn dropHosted(app: *App, child: *ChildAgent) void {
            child.agent.worker.requestShutdown();
            if (comptime agents.hasAgentField(App, "mcp_call")) child.agent.mcp_call.end();
            child.agent.managed_executions.shutdown();
            const released = child.bound.waitReleased(releaseTimeoutMs());
            const closed = if (released) visit(app, child, {}, shutdownInContext) else visit(app, child, {}, closeInContext);
            closed catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(firstInstance(app) orelse &app.main_agent, err);
            };
            if (!released) noteKept(child, "drop");
            if (comptime @hasDecl(App, "writeProgramStatus")) {
                var buffer: program_status.SubagentReportBuffer = undefined;
                if (child.status_record.clear(&buffer, child.id)) |report| app.writeProgramStatus(report);
            }
            {
                app.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
                defer app.permission_state.authority_mutex.unlock(io_mod.getIo());
                for (app.child_agents.items, 0..) |entry, index| if (entry == child) {
                    _ = app.child_agents.orderedRemove(index);
                    break;
                };
            }
            if (comptime @hasField(App, "instances")) {
                const menu = &app.instances.agents_menu;
                if (menu.highlight == .agent and menu.highlight.agent == child) menu.highlight = .on_screen;
                if (menu.origin == .agent and menu.origin.agent == child) menu.origin = .on_screen;
            }
            forgetAgent(app, &child.agent);
            if (!released) return;
            child.screen.deinit(app.alloc);
            if (child.name.len > 0) app.alloc.free(child.name);
            if (child.profile.len > 0) app.alloc.free(child.profile);
            if (child.purpose.len > 0) app.alloc.free(child.purpose);
            app.alloc.free(child.id);
            app.alloc.destroy(child);
        }

        pub fn findChild(app: *App, id: []const u8) ?*ChildAgent {
            for (app.child_agents.items) |child| if (std.mem.eql(u8, child.id, id)) return child;
            return null;
        }

        fn runInFlight(app: *App, agent: *AppAgent) ?*agents.ChildRun {
            if (comptime !@hasField(App, "screen_owner")) return null;
            if (agent == &app.main_agent) return null;
            const run = if (agent.child_run) |*value| value else return null;
            return if (run.inFlight()) run else null;
        }

        pub fn commitChildTurn(app: *App, agent: *AppAgent, finished: types.FinishedPrompt) void {
            if (comptime !@hasField(App, "screen_owner")) return;
            if (agent.role != .subagent) return;
            const run = if (agent.child_run) |*value| value else return;
            const saved_work = session_mod.historyTurnWorkId(finished.turn);
            debug_trace.eventf("host", "child_turn_saved", .{}, "agent={s} work_id={s}", .{ run.child_id, saved_work orelse "none" });
            if (saved_work == null and run.turn_work_id.len > 0) {
                const host = hostOf(app, hostedOf(app, agent) orelse return) orelse return;
                const reply = switch (finished.turn) {
                    .assistant => |value| value.assistant,
                    .interrupted => |value| value.assistant orelse "",
                    .compacted_summary => "",
                };
                endAndFollowUserWork(app.alloc, host, run, &agent.worker, workOutcome(run.handed_off, finished.terminal_outcome orelse .completed), reply);
                return;
            }
            if (!run.inFlight()) return;
            if (!std.mem.eql(u8, saved_work orelse return, run.work_id)) return;
            const outcome = finished.terminal_outcome orelse .completed;
            debug_trace.eventf("host", "child_turn_committed", .{}, "agent={s} work_id={s} outcome={s}", .{ run.child_id, run.work_id, @tagName(outcome) });
            endRun(run, outcome);
        }

        pub fn noteUserStop(app: *App, agent: *AppAgent) void {
            const run = runInFlight(app, agent) orelse userWorkRun(app, agent) orelse return;
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            const drop = agent.worker.dropAgentMessages(std.heap.c_allocator);
            host.userStopped(run.child_id, drop.from_parent);
        }

        pub fn noteChildTurnBegun(app: *App, agent: *AppAgent, author: types.MessageAuthor) void {
            if (runInFlight(app, agent) != null or userWorkRun(app, agent) != null) return;
            const child = hostedOf(app, agent) orelse return;
            if (child.agent.role != .subagent) return;
            const run = if (child.agent.child_run) |*value| value else return;
            const started_by: subagent_reports.StartedBy = switch (author) {
                .user => .user,
                .child => .child,
                else => return,
            };
            const host = hostOf(app, child) orelse return;
            if (host.beginTurnWork(app.alloc, child.id, started_by, &child.agent.worker)) |work_id| run.turn_work_id = work_id;
        }

        pub fn noteChildTurnFinished(app: *App, agent: *AppAgent, finished: types.TurnFinished) void {
            noteLastEnd(app, agent, finished);
            const run = runInFlight(app, agent) orelse userWorkRun(app, agent) orelse return;
            run.ended_as = finished.outcome;
            if (run.failure == null) run.failure = types.turnFailureFor(finished);
            if (finished.outcome == .interrupted and agent.worker.handedOff(finished.turn_id)) {
                run.handed_off = true;
                debug_trace.eventf("host", "child_turn_handed_off", .{}, "agent={s} work_id={s} turn_id={d}", .{ run.child_id, run.work_id, finished.turn_id });
            }
        }

        pub fn settleChildRuns(app: *App) void {
            for (app.child_agents.items) |child| {
                const run = if (child.agent.child_run) |*value| value else continue;
                const outcome = run.ended_as orelse continue;
                if (hasPendingWork(child) or child.agent.worker.isProcessing()) continue;
                if (run.turn_work_id.len > 0) {
                    const host = hostOf(app, child) orelse continue;
                    endAndFollowUserWork(app.alloc, host, run, &child.agent.worker, workOutcome(run.handed_off, outcome), "");
                    continue;
                }
                if (!run.inFlight()) continue;
                endRun(run, outcome);
            }
        }

        fn userWorkRun(app: *App, agent: *AppAgent) ?*agents.ChildRun {
            if (agent == &app.main_agent) return null;
            const run = if (agent.child_run) |*value| value else return null;
            return if (run.turn_work_id.len > 0) run else null;
        }

        fn noteLastEnd(app: *App, agent: *AppAgent, finished: types.TurnFinished) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            const handed_off = finished.outcome == .interrupted and agent.worker.handedOff(finished.turn_id);
            child.last_end = LastEnd.of(workOutcome(handed_off, finished.outcome));
        }

        fn endAndFollowUserWork(alloc: std.mem.Allocator, host: *subagent_tool_host.Runtime, run: *agents.ChildRun, worker: *worker_runtime.WorkerRuntime, outcome: subagent_child_state.Outcome, reply: []const u8) void {
            const handed_off = run.handed_off;
            endUserWork(alloc, host, run, outcome, reply);
            if (handed_off) if (host.beginUserWork(alloc, run.child_id, worker)) |work_id| {
                run.turn_work_id = work_id;
            };
        }

        fn endUserWork(alloc: std.mem.Allocator, host: *subagent_tool_host.Runtime, run: *agents.ChildRun, outcome: subagent_child_state.Outcome, reply: []const u8) void {
            if (run.turn_work_id.len == 0) return;
            const work_id = run.turn_work_id;
            run.turn_work_id = &.{};
            run.ended_as = null;
            run.handed_off = false;
            defer alloc.free(work_id);
            debug_trace.eventf("host", "user_work_ended", .{}, "agent={s} work_id={s} outcome={s}", .{ run.child_id, work_id, @tagName(outcome) });
            host.endUserWork(run.child_id, work_id, outcome, reply);
        }

        pub fn noteChildWaiting(app: *App, agent: *AppAgent, status: types.RouteRecoveryStatus) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            notePromptAsked(app, agent, .wait);
            const host = hostOf(app, child) orelse return;
            const first = if (agent.child_run) |*run| first: {
                run.waits +|= 1;
                break :first run.waits == 1;
            } else false;
            const resend = first and parentMayResend(status.need);
            agent.worker.parent_may_continue.store(resend, .seq_cst);
            const text = status.text.slice();
            host.noteChildWaiting(child.id, child.displayName(), if (std.mem.find(u8, text, " \u{b7} ")) |at| text[0..at] else text, resend);
        }

        pub fn noteChildQuestionPrompt(app: *App, agent: *AppAgent, source: worker_runtime.QuestionPromptSource) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            const reason = questionNoteReason(source, agentWaitsForSignIn(app, agent)) orelse return;
            host.noteChildNeedsUser(child.id, child.displayName(), reason);
        }

        pub fn noteChildToolLifecycle(app: *App, agent: *AppAgent, lifecycle: types.ToolLifecycleEvent) void {
            if (agent.role != .subagent) return;
            const child = hostedOf(app, agent) orelse return;
            const host = hostOf(app, child) orelse return;
            switch (lifecycle) {
                .authoritative_started => |started| {
                    var arena_state = std.heap.ArenaAllocator.init(app.alloc);
                    defer arena_state.deinit();
                    const arena = arena_state.allocator();
                    const call: types.ToolCall = .{
                        .id = started.id.call_id,
                        .name = started.tool_name,
                        .arguments_json = started.arguments_json orelse "{}",
                    };
                    const label = if (comptime @hasDecl(App, "toolRegistry") and @hasDecl(App, "resolveToolActionDisplayTarget")) label: {
                        const target = app.resolveToolActionDisplayTarget(agent, arena, call) catch null;
                        break :label tool_presentation.formatPlainAction(arena, .{
                            .tool_registry = app.toolRegistry(agent),
                            .call = call,
                            .display_target = target,
                        }) catch started.tool_name;
                    } else started.tool_name;
                    host.noteChildCall(child.id, started.id.call_id, label);
                },
                .terminal => |terminal| {
                    host.noteChildCall(child.id, terminal.id.call_id, null);
                    const memory = terminal.result_memory orelse return;
                    const crossing = memory.quiet_crossing orelse return;
                    host.noteChildQuiet(child.id, child.displayName(), crossing);
                },
                .provisional, .progress, .turn_finished => {},
            }
        }

        pub fn noteChildFailure(app: *App, agent: *AppAgent, status: types.RouteRecoveryStatus) void {
            if (status.kind != .terminal_provider_error) return;
            const run = runInFlight(app, agent) orelse return;
            run.failure = status.diagnostic orelse return;
        }

        fn finishRun(run: *agents.ChildRun, outcome: agents.ChildRunCompletion.Outcome) void {
            if (!run.inFlight()) return;
            debug_trace.eventf("host", "child_run_ended", .{}, "agent={s} work_id={s} outcome={s}", .{ run.child_id, run.work_id, @tagName(outcome) });
            run.finish(outcome);
        }

        fn endRun(run: *agents.ChildRun, outcome: types.TurnPresentationOutcome) void {
            const ended = workOutcome(run.handed_off, outcome);
            if (ended == .failed) {
                if (run.turn) |turn| if (turn.failureDiagnostic() == null) {
                    turn.failure_diagnostic = run.failure orelse
                        types.ModelFailureDiagnostic.init("agent_turn_failed");
                };
            }
            finishRun(run, completionOf(ended));
        }

        pub fn installChildRun(app: *App, child: *ChildAgent, run: agents.ChildRun) !void {
            const settings = try worker_runtime.AgentTurnSettings.forChild(
                std.heap.c_allocator,
                (firstInstance(app) orelse &app.main_agent).worker.agent_turn_settings,
                .{
                    .effort = run.admission.effort,
                    .fast_mode = child.agent.worker.agent_turn_settings.fast_mode,
                    .ultrafast_allowed = run.admission.ultrafast_mode,
                },
            );
            child.agent.worker.adoptTurnSettings(std.heap.c_allocator, settings);
            if (child.agent.child_run) |*previous| previous.deinit(app.alloc);
            var owned = run;
            if (owned.subagent_id == 0) owned.subagent_id = debug_trace.nextSubagentId();
            setProgramIdentity(app, child, &owned);
            child.agent.child_run = owned;
        }

        fn setProgramIdentity(app: *App, child: *const ChildAgent, run: *agents.ChildRun) void {
            const chat = app_session_runtime.Runtime(App).activeSessionId(rootInstance(app, child)) orelse "";
            const chat_copy = app.alloc.dupe(u8, chat) catch {
                debug_trace.logf("host", "subagent run without program identity agent={s} err=OutOfMemory: its programs name no chat", .{child.id});
                return;
            };
            const path = agentPath(app, child) catch {
                app.alloc.free(chat_copy);
                debug_trace.logf("host", "subagent run without program identity agent={s} err=OutOfMemory: its programs name no chat", .{child.id});
                return;
            } orelse blk: {
                debug_trace.logf("host", "subagent run without agent path agent={s}: a subagent in its tree has no name, so its programs name only the chat", .{child.id});
                break :blk @as([]u8, &.{});
            };
            app.alloc.free(run.program_chat_id);
            app.alloc.free(run.program_agent_path);
            run.program_chat_id = chat_copy;
            run.program_agent_path = path;
        }

        fn agentPath(app: *App, child: *const ChildAgent) Allocator.Error!?[]u8 {
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(app.alloc);
            var current: ?*const ChildAgent = child;
            while (current) |agent| : (current = parentSubagent(app, agent)) {
                if (agent.name.len == 0) return null;
                try names.append(app.alloc, agent.name);
            }
            std.mem.reverse([]const u8, names.items);
            return try std.mem.join(app.alloc, "/", names.items);
        }

        fn finalizeInstancePersistence(app: *App, agent: *agents.Agent) void {
            const Session = app_session_runtime.Runtime(App);
            if (comptime @hasField(App, "instances")) {
                if (agent.role == .instance and agent.session_persistence.resume_handoff_intent != .none) {
                    const handoff = Session.finalizePersistenceWithResumeHandoff(app, agent);
                    if (app.instances.exit_handoff == null) {
                        app.instances.exit_handoff = handoff;
                    } else if (handoff) |value| {
                        var owned = value;
                        owned.deinit(app.alloc);
                    }
                    return;
                }
            }
            Session.finalizePersistence(app, agent);
        }

        fn shutdownInContext(context: void, app: *App, agent: *agents.Agent) anyerror!void {
            try closeInContext(context, app, agent);
            try freeInContext(context, app, agent);
        }

        fn closeInContext(_: void, app: *App, agent: *agents.Agent) anyerror!void {
            agent.worker.requestShutdown();
            if (comptime agents.hasAgentField(App, "mcp_call")) agent.mcp_call.end();
            agent.managed_executions.shutdown();
            if (agent.worker_thread) |thread| thread.join();
            agent.worker_thread = null;
            agent.session.closeCacheWarmer();
            app_worker_runtime.Runtime(App).settleFinishedPromptsForShutdown(app, agent) catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(agent, err);
            };
            finalizeInstancePersistence(app, agent);
        }

        fn freeInContext(_: void, app: *App, agent: *agents.Agent) anyerror!void {
            agent.managed_executions.deinit();
            if (comptime agents.hasAgentField(App, "monitors")) agent.monitors.deinit();
            agent.worker.deinit(std.heap.c_allocator);
            image_attachments.discardImageSnapshots(app.alloc, agent.pending_images.items);
            for (agent.pending_images.items) |image| types.freeImageAttachment(app.alloc, image);
            agent.pending_images.deinit(app.alloc);
            agent.session_title.deinit(app.alloc);
            app_session_runtime.Runtime(App).deinitPersistence(app, agent);
            agent.session.deinit(app.alloc);
            agent.approval_prompt.deinit(app.alloc);
            agent.question_prompt.deinit(app.alloc);
            app_permission_runtime.Runtime(App).deinitSessionGrants(app, agent);
            agent.change_tracker.deinit(std.heap.c_allocator);
            for (agent.diff_entries.items) |*entry| entry.deinit(std.heap.c_allocator);
            agent.diff_entries.deinit(std.heap.c_allocator);
            agent.context_snapshot.deinit(app.alloc);
            if (agent.child_run) |*run| run.deinit(app.alloc);
            agent.profile.deinit();
            agent.* = .{};
        }

        pub fn deinitChildren(app: *App) void {
            _ = returnWaitCard(app);
            _ = returnQuestion(app);
            _ = returnApproval(app);
            for (app.child_agents.items) |child| {
                if (child.bound.held()) {
                    debug_trace.logf("host", "child_kept child={s} at=deinit reason=slot_thread_holds_worker", .{child.id});
                    continue;
                }
                child.screen.deinit(app.alloc);
                if (child.name.len > 0) app.alloc.free(child.name);
                if (child.profile.len > 0) app.alloc.free(child.profile);
                if (child.purpose.len > 0) app.alloc.free(child.purpose);
                app.alloc.free(child.id);
                app.alloc.destroy(child);
            }
            app.child_agents.deinit(app.alloc);
            app.child_agents = .empty;
            app.main_screen.deinit(app.alloc);
            app.main_screen = .{};
            app.child_handoffs.deinit();
        }
    };
}

test "a slot thread's hand-off returns once the main loop takes it" {
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var post = Post{ .turn = undefined };
    var stopping = std.atomic.Value(bool).init(false);
    const Loop = struct {
        fn take(box: *Handoffs, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                box.mutex.lockUncancelable(io_mod.getIo());
                if (box.posts.pop()) |taken| {
                    taken.settle(.taken);
                    box.mutex.unlock(io_mod.getIo());
                    return;
                }
                box.mutex.unlock(io_mod.getIo());
                io_mod.sleep(std.time.ns_per_ms);
            }
        }
    };
    {
        const thread = try std.Thread.spawn(.{}, Loop.take, .{ &handoffs, &stopping });
        defer thread.join();
        errdefer stopping.store(true, .release);
        try postAndWait(&handoffs, &post, &cancel);
    }
    try std.testing.expectEqual(Post.State.taken, post.state.load(.acquire));
}

test "a hand-off withdrawn on cancel, or posted after shutdown, never reaches the main loop" {
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    var post = Post{ .turn = undefined };
    try std.testing.expectError(error.Cancelled, postAndWait(&handoffs, &post, &cancel));
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.items.len);

    handoffs.closed = true;
    cancel.store(false, .seq_cst);
    try std.testing.expectError(error.Cancelled, postAndWait(&handoffs, &post, &cancel));
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.items.len);
}

test "a run the agent's worker refused for fx's restart hears that cause, not a failure" {
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var post = Post{ .turn = undefined };
    post.settle(.restarting);
    try std.testing.expectError(error.ReceiverRestarting, postAndWait(&handoffs, &post, &cancel));
}

test "a hand-off whose cancel is already set is never queued for the main loop" {
    var handoffs: Handoffs = .{};
    defer handoffs.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    var post = Post{ .turn = undefined };
    try std.testing.expectError(error.Cancelled, postAndWait(&handoffs, &post, &cancel));
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.items.len);
    try std.testing.expectEqual(@as(usize, 0), handoffs.posts.capacity);
}

fn cancelBesideQuestion(starter: *testing_threads.Starter) !void {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    var completion: agents.ChildRunCompletion = .{};
    var cancel = std.atomic.Value(bool).init(false);
    const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
    const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};

    const Side = struct {
        fn ask(
            runtime: *worker_runtime.WorkerRuntime,
            batch: []const types.QuestionBatchEntry,
            answered: *std.atomic.Value(bool),
            returned: *std.Io.Event,
        ) void {
            defer returned.set(io_mod.getIo());
            const answers = (runtime.requestQuestionBatchAnswerBlocking(std.testing.allocator, batch) catch return) orelse return;
            for (answers) |answer| std.testing.allocator.free(answer);
            std.testing.allocator.free(answers);
            answered.store(true, .release);
        }

        fn wait(
            done: *agents.ChildRunCompletion,
            flag: *std.atomic.Value(bool),
            runtime: *worker_runtime.WorkerRuntime,
            outcome: *agents.ChildRunCompletion.Outcome,
        ) void {
            outcome.* = waitForCompletion(done, flag, runtime);
        }

        fn questionOpens(runtime: *worker_runtime.WorkerRuntime) bool {
            for (0..2000) |_| {
                var snapshot = runtime.snapshotPendingQuestionBatch(std.testing.allocator) catch return false;
                if (snapshot) |*batch| {
                    batch.deinit(std.testing.allocator);
                    return true;
                }
                io_mod.sleep(1 * std.time.ns_per_ms);
            }
            return false;
        }
    };

    var answered = std.atomic.Value(bool).init(false);
    var returned: std.Io.Event = .unset;
    var outcome: agents.ChildRunCompletion.Outcome = .completed;
    var opened = false;
    var ended = false;
    {
        const asker = try starter.spawn(Side.ask, .{ &worker, &entries, &answered, &returned });
        defer asker.join();
        errdefer worker.requestStop();
        const waiter = try starter.spawn(Side.wait, .{ &completion, &cancel, &worker, &outcome });
        defer waiter.join();
        opened = Side.questionOpens(&worker);
        cancel.store(true, .seq_cst);
        ended = opened and testing_event.setInTime(&returned);
        if (!ended) worker.requestStop();
        completion.finish(.cancelled);
    }
    try std.testing.expect(opened);
    try std.testing.expect(ended);
    try std.testing.expect(!answered.load(.acquire));
    try std.testing.expectEqual(agents.ChildRunCompletion.Outcome.cancelled, outcome);
}

test "the cancel a run's wait repeats ends the question that run waits on" {
    var starter: testing_threads.Starter = .{};
    try cancelBesideQuestion(&starter);
}

test "a waiter that cannot start still ends the asker's question" {
    var starter: testing_threads.Starter = .{ .fail_at = 1 };
    try std.testing.expectError(error.SystemResources, cancelBesideQuestion(&starter));
}

test "the switch list follows the registry's start order, with an unlisted agent kept after it" {
    const ids = [_][]u8{ @constCast("new"), @constCast("second"), @constCast("first"), @constCast("stray") };
    var agents_storage: [4]ChildAgent = undefined;
    var children: [4]*ChildAgent = undefined;
    for (&agents_storage, &children, ids) |*agent, *slot, id| {
        agent.* = .{ .id = id };
        slot.* = agent;
    }
    const Entry = struct { id: []const u8 };
    const listing = [_]Entry{ .{ .id = "first" }, .{ .id = "second" }, .{ .id = "new" } };
    orderByListing(&children, &listing);
    var order: [4][]const u8 = undefined;
    for (children, &order) |child, *name| name.* = child.id;
    try std.testing.expectEqualDeep([4][]const u8{ "first", "second", "new", "stray" }, order);
}

fn expectSwitchOrder(entries: []const OrderEntry, order: []const usize) !void {
    try std.testing.expectEqual(entries.len + 1, order.len);
    var seen = try std.testing.allocator.alloc(bool, order.len);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);
    for (order) |position| {
        try std.testing.expect(position < order.len);
        try std.testing.expect(!seen[position]);
        seen[position] = true;
    }
    try std.testing.expectEqual(@as(usize, 0), order[0]);
    var group: usize = 0;
    var last_instance: ?usize = null;
    var last_in_group: ?usize = null;
    for (order[1..]) |position| {
        const index = position - 1;
        switch (entries[index].role) {
            .instance => {
                if (last_instance) |previous| try std.testing.expect(previous < index);
                last_instance = index;
                group += 1;
                last_in_group = null;
            },
            .subagent => {
                try std.testing.expectEqual(group, entries[index].root);
                if (last_in_group) |previous| try std.testing.expect(previous < index);
                last_in_group = index;
            },
        }
    }
}

fn randomEntries(random: std.Random, buf: []OrderEntry) []OrderEntry {
    const len = random.uintAtMost(usize, buf.len);
    var instances: usize = 0;
    for (buf[0..len]) |*entry| {
        if (random.boolean()) {
            entry.* = .{ .role = .instance };
            instances += 1;
        } else entry.* = .{ .role = .subagent, .root = random.uintAtMost(usize, instances) };
    }
    return buf[0..len];
}

test "the switch order lists instances in launch order, each with its own subagents" {
    const entries = [_]OrderEntry{
        .{ .role = .subagent, .root = 0 },
        .{ .role = .instance },
        .{ .role = .subagent, .root = 1 },
        .{ .role = .subagent, .root = 0 },
        .{ .role = .instance },
        .{ .role = .subagent, .root = 2 },
    };
    var order: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 2, 3, 5, 6 }, &order);
    try expectSwitchOrder(&entries, &order);
}

test "the switch order holds for random hosts" {
    var prng = std.Random.DefaultPrng.init(0x5eed_4057);
    var buf: [24]OrderEntry = undefined;
    var order: [buf.len + 1]usize = undefined;
    for (0..10_000) |_| {
        const entries = randomEntries(prng.random(), &buf);
        switchOrder(entries, order[0 .. entries.len + 1]);
        try expectSwitchOrder(entries, order[0 .. entries.len + 1]);
    }
}

test "the switch order holds for fuzzed hosts" {
    try std.testing.fuzz({}, fuzzSwitchOrder, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").switch_order.*),
    });
}

fn fuzzSwitchOrder(_: void, smith: *std.testing.Smith) !void {
    var buf: [24]OrderEntry = undefined;
    var len: usize = 0;
    var instances: usize = 0;
    while (len < buf.len and !smith.eos()) : (len += 1) {
        if (smith.boolWeighted(1, 1)) {
            buf[len] = .{ .role = .instance };
            instances += 1;
        } else buf[len] = .{ .role = .subagent, .root = smith.valueRangeAtMost(u8, 0, @intCast(instances)) };
    }
    var order: [buf.len + 1]usize = undefined;
    switchOrder(buf[0..len], order[0 .. len + 1]);
    try expectSwitchOrder(buf[0..len], order[0 .. len + 1]);
}

test "an instance's subagents waiting for the user come first, then the working ones, in the order they started, and the instance stays above them" {
    const entries = [_]OrderEntry{
        .{ .role = .subagent },
        .{ .role = .instance, .urgency = .working },
        .{ .role = .subagent, .root = 1, .urgency = .working },
        .{ .role = .subagent, .urgency = .working },
        .{ .role = .subagent, .urgency = .attention },
    };
    var order: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 5, 2, 3 }, &order);
    sortSubagentGroups(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 5, 4, 1, 2, 3 }, &order);
}

test "a subagent whose own subagent waits for the user moves up with it, above working and idle ones" {
    var entries = [_]OrderEntry{
        .{ .role = .subagent, .urgency = .working },
        .{ .role = .subagent, .reply_at_ms = 5 },
        .{ .role = .subagent, .parent = 2, .urgency = .attention },
    };
    raiseParents(&entries);
    try std.testing.expectEqual(Urgency.attention, entries[1].urgency);
    var order: [entries.len + 1]usize = undefined;
    var scratch: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    sortSubagentGroups(&entries, &order);
    nestSubagents(&entries, &order, &scratch);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 3, 1 }, &order);
}

test "an instance's other subagents sort by latest reply, ties keep their order, and each instance sorts its own" {
    const entries = [_]OrderEntry{
        .{ .role = .subagent, .reply_at_ms = 100 },
        .{ .role = .subagent, .urgency = .working, .reply_at_ms = 1 },
        .{ .role = .subagent, .reply_at_ms = 300 },
        .{ .role = .subagent, .urgency = .working, .reply_at_ms = 900 },
        .{ .role = .subagent, .reply_at_ms = 300 },
        .{ .role = .subagent },
        .{ .role = .instance, .reply_at_ms = 999 },
        .{ .role = .subagent, .root = 1, .reply_at_ms = 50 },
        .{ .role = .subagent, .root = 1, .urgency = .working },
    };
    var order: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    sortSubagentGroups(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2, 4, 3, 5, 1, 6, 7, 9, 8 }, &order);
}

test "sorting subagents keeps every instance in place and every subagent under its own instance" {
    var prng = std.Random.DefaultPrng.init(0x5eed_50f7);
    const random = prng.random();
    var buf: [24]OrderEntry = undefined;
    var order: [buf.len + 1]usize = undefined;
    var sorted: [buf.len + 1]usize = undefined;
    for (0..10_000) |_| {
        const entries = randomEntries(random, &buf);
        for (entries) |*entry| {
            entry.urgency = random.enumValue(Urgency);
            entry.reply_at_ms = random.uintAtMost(u8, 3);
        }
        const len = entries.len + 1;
        switchOrder(entries, order[0..len]);
        @memcpy(sorted[0..len], order[0..len]);
        sortSubagentGroups(entries, sorted[0..len]);
        var group_start: usize = 0;
        for (order[0..len], sorted[0..len], 0..) |before, after, index| {
            const instance = before == 0 or entries[before - 1].role == .instance;
            if (instance) {
                try std.testing.expectEqual(before, after);
                group_start = index + 1;
                continue;
            }
            try std.testing.expectEqual(entries[before - 1].root, entries[after - 1].root);
            try std.testing.expect(std.mem.findScalar(usize, sorted[group_start..len], before) != null);
            if (index == group_start) continue;
            const above = entries[sorted[index - 1] - 1];
            const here = entries[after - 1];
            try std.testing.expect(@backingInt(above.urgency) <= @backingInt(here.urgency));
            if (above.urgency == .idle) try std.testing.expect(above.reply_at_ms >= here.reply_at_ms);
        }
    }
}

test "a subagent's own subagents come right under it, in their sorted order" {
    const entries = [_]OrderEntry{
        .{ .role = .subagent, .urgency = .working },
        .{ .role = .subagent, .parent = 1, .reply_at_ms = 5 },
        .{ .role = .subagent, .reply_at_ms = 9 },
        .{ .role = .subagent, .parent = 1, .urgency = .working },
    };
    var order: [entries.len + 1]usize = undefined;
    var scratch: [entries.len + 1]usize = undefined;
    switchOrder(&entries, &order);
    sortSubagentGroups(&entries, &order);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 3, 2 }, &order);
    nestSubagents(&entries, &order, &scratch);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 2, 3 }, &order);
}

test "nesting keeps every agent and instance in place, and puts each subagent's own right under it, for random hosts" {
    var prng = std.Random.DefaultPrng.init(0x5eed_7e57);
    const random = prng.random();
    var buf: [24]OrderEntry = undefined;
    var sorted: [buf.len + 1]usize = undefined;
    var order: [buf.len + 1]usize = undefined;
    var scratch: [buf.len + 1]usize = undefined;
    for (0..10_000) |_| {
        const entries = randomEntries(random, &buf);
        for (entries, 0..) |*entry, index| {
            entry.urgency = random.enumValue(Urgency);
            entry.reply_at_ms = random.uintAtMost(u8, 3);
            if (entry.role != .subagent or index == 0 or random.boolean()) continue;
            const candidate = random.uintLessThan(usize, index);
            const parent = entries[candidate];
            if (parent.role == .subagent and parent.root == entry.root and parent.parent == null) entry.parent = candidate + 1;
        }
        const len = entries.len + 1;
        switchOrder(entries, sorted[0..len]);
        sortSubagentGroups(entries, sorted[0..len]);
        @memcpy(order[0..len], sorted[0..len]);
        nestSubagents(entries, order[0..len], scratch[0..len]);
        for (sorted[0..len], order[0..len]) |before, after| {
            try std.testing.expect(std.mem.findScalar(usize, order[0..len], before) != null);
            if (before == 0 or entries[before - 1].role == .instance) try std.testing.expectEqual(before, after);
        }
        for (order[0..len], 0..) |position, at| {
            if (position == 0) continue;
            const parent = entries[position - 1].parent orelse continue;
            var back = at - 1;
            while (order[back] != parent) : (back -= 1) {
                try std.testing.expectEqual(@as(?usize, parent), entries[order[back] - 1].parent);
            }
        }
    }
}

test "latest reply timestamp ignores interrupted turns and empty or untimed replies" {
    const user: types.UserTurn = .{ .text = @constCast("task") };
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = user, .assistant = @constCast("older"), .execution = .{ .turn_summary = .{ .completed_at_ms = 100 } } } },
        .{ .assistant = .{ .user = user, .assistant = @constCast("newest reply"), .execution = .{ .turn_summary = .{ .completed_at_ms = 200 } } } },
        .{ .interrupted = .{ .user = user, .assistant = @constCast("stopped"), .execution = .{ .turn_summary = .{ .completed_at_ms = 900 } } } },
        .{ .assistant = .{ .user = user, .assistant = @constCast(""), .execution = .{ .turn_summary = .{ .completed_at_ms = 1000 } } } },
        .{ .assistant = .{ .user = user, .assistant = @constCast("no timestamp") } },
    };
    try std.testing.expectEqual(@as(i64, 200), latestReplyAt(&history));
    try std.testing.expectEqual(@as(i64, 0), latestReplyAt(&.{}));
    try std.testing.expectEqual(@as(i64, 0), latestReplyAt(history[2..]));
}

test "the newest turn's end time never falls back to an older turn" {
    const user: types.UserTurn = .{ .text = @constCast("task") };
    const compacted: types.HistoryTurn = .{ .compacted_summary = .{ .summary = @constCast("earlier"), .removed_turn_count = 1, .compaction_count = 1 } };
    const replied: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("reply"), .execution = .{ .turn_summary = .{ .completed_at_ms = 200 } } } };
    const tool_only: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast(""), .execution = .{ .turn_summary = .{ .completed_at_ms = 300 } } } };
    const stopped: types.HistoryTurn = .{ .interrupted = .{ .user = user } };
    const failed: types.HistoryTurn = .{ .interrupted = .{ .user = user, .terminal_reason = .failed } };
    const untimed: types.HistoryTurn = .{ .assistant = .{ .user = user, .assistant = @constCast("old session") } };

    try std.testing.expectEqual(@as(i64, 200), newestTurnEndedAt(&.{replied}));
    try std.testing.expectEqual(@as(i64, 300), newestTurnEndedAt(&.{ replied, tool_only }));
    try std.testing.expectEqual(@as(i64, 200), newestTurnEndedAt(&.{ replied, compacted }));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{ replied, stopped }));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{ replied, failed }));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{ replied, untimed }));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{compacted}));
    try std.testing.expectEqual(@as(i64, 0), newestTurnEndedAt(&.{}));
}

test "only a subagent has a purpose to show, and the list's search reads it with the name and the title" {
    var id = "sub".*;
    var purpose = "You audit the zebra crossing logic.".*;
    var subagent: ChildAgent = .{ .id = &id, .agent = .{ .role = .subagent }, .purpose = &purpose };
    var instance: ChildAgent = .{ .id = &id, .agent = .{ .role = .instance }, .purpose = &purpose };
    try std.testing.expectEqualStrings(&purpose, purposeOf(&subagent));
    try std.testing.expectEqualStrings("", purposeOf(null));
    try std.testing.expectEqualStrings("", purposeOf(&instance));
    subagent.purpose = &.{};
    try std.testing.expectEqualStrings("", purposeOf(&subagent));

    const text = "You audit the zebra crossing logic.";
    try std.testing.expect(matchesSearchText("auditor", "", text, "zebra"));
    try std.testing.expect(matchesSearchText("auditor", "", text, "ZEBRA"));
    try std.testing.expect(matchesSearchText("auditor", "Review the parser", text, "zebra"));
    try std.testing.expect(matchesSearchText("auditor", "Review the parser", text, "AUDITOR"));
    try std.testing.expect(matchesSearchText("auditor", "Review the parser", text, "parser"));
    try std.testing.expect(!matchesSearchText("auditor", "Review the parser", text, "giraffe"));
    try std.testing.expect(!matchesSearchText("auditor", "", "", "zebra"));
}
