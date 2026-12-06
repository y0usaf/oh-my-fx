const std = @import("std");
const builtin = @import("builtin");
const collections = @import("../shared/collections.zig");
const domain = @import("domain.zig");
const profiles = @import("../profiles/profiles.zig");
const started_with_mod = @import("../profiles/started_with.zig");
const reports = @import("reports.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const session_adapter = @import("../session/session_adapter.zig");
const session_codec = @import("../session/session_codec.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_store = @import("../session/session_store.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const json_decode = @import("../shared/json_decode.zig");

const Allocator = std.mem.Allocator;
const schema_version: u64 = 2;
const owner_marker_file = "owner.json";
const legacy_control_file = "control.json";
pub const max_state_bytes: usize = 512 * 1024;
pub const max_children: usize = 256;

const PersistentIdentity = struct {
    agent: []u8,
    instructions: []u8,

    fn deinit(self: *PersistentIdentity, alloc: Allocator) void {
        alloc.free(self.agent);
        if (self.instructions.len > 0) alloc.free(self.instructions);
        self.* = undefined;
    }

    fn clone(self: PersistentIdentity, alloc: Allocator) !PersistentIdentity {
        const agent = try alloc.dupe(u8, self.agent);
        errdefer alloc.free(agent);
        return .{
            .agent = agent,
            .instructions = if (self.instructions.len == 0)
                &.{}
            else
                try alloc.dupe(u8, self.instructions),
        };
    }
};

pub const Kind = union(enum) {
    one_off,
    persistent: PersistentIdentity,
};
pub const Phase = enum { idle, running, awaiting_approval, interrupted, finished };
pub const Outcome = enum { completed, failed, cancelled, interrupted, lost };

pub const Cause = enum { user_stop, fx_quit, user_close };

pub const EndFacts = struct {
    started_by: reports.StartedBy = .parent,
    cause: ?Cause = null,
    unrun_messages: ?usize = null,
};

pub const ActiveWork = struct {
    id: []u8,
    request_fingerprint: [32]u8 = @splat(0),
    message: []u8,
    root_user_intent_context: []u8 = &.{},
    root_user_messages: [][]u8 = &.{},
    root_user_evidence_complete: bool = false,
    permission_mode: types.PermissionMode = .yolo,
    created_at_ms: i64,
    started_by: reports.StartedBy = .parent,
    replaces: ?[]const u8 = null,

    pub fn deinit(self: *ActiveWork, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.message);
        if (self.root_user_intent_context.len > 0) {
            alloc.free(self.root_user_intent_context);
        }
        freeStrings(alloc, self.root_user_messages);
        if (self.replaces) |value| alloc.free(value);
        self.* = undefined;
    }

    pub fn clone(self: ActiveWork, alloc: Allocator) !ActiveWork {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        const message = try alloc.dupe(u8, self.message);
        errdefer alloc.free(message);
        const context = try alloc.dupe(u8, self.root_user_intent_context);
        errdefer alloc.free(context);
        const replaces = if (self.replaces) |value| try alloc.dupe(u8, value) else null;
        errdefer if (replaces) |value| alloc.free(value);
        return .{
            .id = id,
            .request_fingerprint = self.request_fingerprint,
            .message = message,
            .root_user_intent_context = context,
            .root_user_messages = try cloneStrings(alloc, self.root_user_messages),
            .root_user_evidence_complete = self.root_user_evidence_complete,
            .permission_mode = self.permission_mode,
            .created_at_ms = self.created_at_ms,
            .started_by = self.started_by,
            .replaces = replaces,
        };
    }

    pub fn queuedMessage(
        self: ActiveWork,
        alloc: Allocator,
        parent_id: []const u8,
        instructions: []const u8,
    ) !domain.QueuedMessage {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        const source_id = try alloc.dupe(u8, parent_id);
        errdefer alloc.free(source_id);
        const content = try alloc.dupe(u8, self.message);
        errdefer alloc.free(content);
        const overlay: []u8 = if (instructions.len == 0)
            &.{}
        else
            try alloc.dupe(u8, instructions);
        errdefer if (overlay.len > 0) alloc.free(overlay);
        const root_context = try alloc.dupe(u8, self.root_user_intent_context);
        errdefer if (root_context.len > 0) alloc.free(root_context);
        return .{
            .id = id,
            .source_id = source_id,
            .content = content,
            .system_prompt_overlay = overlay,
            .root_user_intent_context = root_context,
            .root_user_messages = try cloneStrings(alloc, self.root_user_messages),
            .root_user_evidence_complete = self.root_user_evidence_complete,
            .created_at_ms = self.created_at_ms,
        };
    }
};

pub const Admission = struct {
    started_by: reports.StartedBy = .parent,
    permission_mode: types.PermissionMode,
    root_user_intent_context: []u8 = &.{},
    root_user_messages: [][]u8 = &.{},
    root_user_evidence_complete: bool = false,

    fn deinit(self: *Admission, alloc: Allocator) void {
        if (self.root_user_intent_context.len > 0) alloc.free(self.root_user_intent_context);
        freeStrings(alloc, self.root_user_messages);
        self.* = undefined;
    }

    fn clone(self: Admission, alloc: Allocator) !Admission {
        const context = try alloc.dupe(u8, self.root_user_intent_context);
        errdefer alloc.free(context);
        return .{
            .started_by = self.started_by,
            .permission_mode = self.permission_mode,
            .root_user_intent_context = context,
            .root_user_messages = try cloneStrings(alloc, self.root_user_messages),
            .root_user_evidence_complete = self.root_user_evidence_complete,
        };
    }
};

pub const Child = struct {
    id: []u8,
    kind: Kind,
    phase: Phase,
    work_generation: u64 = 0,
    active: ?ActiveWork = null,
    last_work_id: ?[]u8 = null,
    last_request_fingerprint: ?[32]u8 = null,
    last_outcome: ?Outcome = null,
    last_failure: ?types.ModelFailureDiagnostic = null,
    last_report_owed: bool = false,
    last_end: EndFacts = .{},
    report_rule: reports.Rule = .final,
    profile: ?[]u8 = null,
    started_with: ?started_with_mod.StartedWith = null,
    purpose: ?[]u8 = null,
    last_admission: ?Admission = null,

    pub fn deinit(self: *Child, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.profile) |name| alloc.free(name);
        if (self.started_with) |started| started_with_mod.free(alloc, started);
        if (self.purpose) |text| alloc.free(text);
        switch (self.kind) {
            .one_off => {},
            .persistent => |*persistent| persistent.deinit(alloc),
        }
        if (self.active) |*active| active.deinit(alloc);
        if (self.last_work_id) |id| alloc.free(id);
        if (self.last_admission) |*admission| admission.deinit(alloc);
        self.* = undefined;
    }

    fn clone(self: Child, alloc: Allocator) !Child {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        var kind = switch (self.kind) {
            .one_off => Kind.one_off,
            .persistent => |persistent| Kind{ .persistent = try persistent.clone(alloc) },
        };
        errdefer switch (kind) {
            .one_off => {},
            .persistent => |*persistent| persistent.deinit(alloc),
        };
        var active = if (self.active) |value| try value.clone(alloc) else null;
        errdefer if (active) |*value| value.deinit(alloc);
        const profile = if (self.profile) |name| try alloc.dupe(u8, name) else null;
        errdefer if (profile) |name| alloc.free(name);
        const started_with = if (self.started_with) |started| try started_with_mod.dupe(alloc, started) else null;
        errdefer if (started_with) |started| started_with_mod.free(alloc, started);
        const purpose = if (self.purpose) |text| try alloc.dupe(u8, text) else null;
        errdefer if (purpose) |text| alloc.free(text);
        var last_admission = if (self.last_admission) |value| try value.clone(alloc) else null;
        errdefer if (last_admission) |*value| value.deinit(alloc);
        return .{
            .id = id,
            .kind = kind,
            .phase = self.phase,
            .profile = profile,
            .started_with = started_with,
            .purpose = purpose,
            .work_generation = self.work_generation,
            .active = active,
            .last_work_id = if (self.last_work_id) |value| try alloc.dupe(u8, value) else null,
            .last_request_fingerprint = self.last_request_fingerprint,
            .last_outcome = self.last_outcome,
            .last_failure = self.last_failure,
            .last_report_owed = self.last_report_owed,
            .last_end = self.last_end,
            .report_rule = self.report_rule,
            .last_admission = last_admission,
        };
    }

    pub fn agentName(self: Child) ?[]const u8 {
        return switch (self.kind) {
            .one_off => null,
            .persistent => |persistent| persistent.agent,
        };
    }

    pub fn instructions(self: Child) []const u8 {
        return switch (self.kind) {
            .one_off => "",
            .persistent => |persistent| persistent.instructions,
        };
    }
};

pub const Registry = struct {
    parent_id: []u8,
    generation: u64 = 0,
    children: []Child = &.{},

    pub fn init(alloc: Allocator, parent_id: []const u8) !Registry {
        domain.validateId(parent_id) catch return error.InvalidParentId;
        return .{ .parent_id = try alloc.dupe(u8, parent_id) };
    }

    pub fn deinit(self: *Registry, alloc: Allocator) void {
        alloc.free(self.parent_id);
        for (self.children) |*child| child.deinit(alloc);
        if (self.children.len > 0) alloc.free(self.children);
        self.* = undefined;
    }

    pub fn clone(self: Registry, alloc: Allocator) !Registry {
        const parent_id = try alloc.dupe(u8, self.parent_id);
        errdefer alloc.free(parent_id);
        const children = try alloc.alloc(Child, self.children.len);
        var built: usize = 0;
        errdefer {
            for (children[0..built]) |*child| child.deinit(alloc);
            alloc.free(children);
        }
        for (self.children) |child| {
            children[built] = try child.clone(alloc);
            built += 1;
        }
        return .{
            .parent_id = parent_id,
            .generation = self.generation,
            .children = children,
        };
    }

    pub fn findById(self: *Registry, child_id: []const u8) ?*Child {
        for (self.children) |*child| {
            if (std.mem.eql(u8, child.id, child_id)) return child;
        }
        return null;
    }

    pub fn setProfile(self: *Registry, alloc: Allocator, child_id: []const u8, name: []const u8) !void {
        if (!profiles.validName(name)) return error.InvalidState;
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.profile != null) return error.InvalidState;
        child.profile = try alloc.dupe(u8, name);
    }

    pub fn setStartedWith(self: *Registry, alloc: Allocator, child_id: []const u8, started: started_with_mod.StartedWith) !void {
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.profile == null or child.started_with != null) return error.InvalidState;
        child.started_with = try started_with_mod.dupe(alloc, started);
    }

    pub fn setPurpose(self: *Registry, alloc: Allocator, child_id: []const u8, text: []const u8) !void {
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.purpose != null) return error.InvalidState;
        if (text.len == 0) return;
        child.purpose = try alloc.dupe(u8, text);
    }

    pub fn setReportRule(self: *Registry, child_id: []const u8, rule: reports.Rule) !void {
        const child = self.findById(child_id) orelse return error.InvalidState;
        if (child.report_rule == rule) return;
        child.report_rule = rule;
        self.generation +|= 1;
    }

    pub fn findPersistent(self: *Registry, agent: []const u8) ?*Child {
        for (self.children) |*child| {
            const name = child.agentName() orelse continue;
            if (std.mem.eql(u8, name, agent)) return child;
        }
        return null;
    }

    pub fn findByOperation(
        self: *Registry,
        operation_id: []const u8,
    ) ?*Child {
        for (self.children) |*child| {
            if (child.active) |active| {
                if (std.mem.eql(u8, active.id, operation_id)) return child;
            }
            if (child.last_work_id) |work_id| {
                if (std.mem.eql(u8, work_id, operation_id)) return child;
            }
        }
        return null;
    }

    pub fn operationFingerprint(child: Child, operation_id: []const u8) ?[32]u8 {
        if (child.active) |active| {
            if (std.mem.eql(u8, active.id, operation_id)) {
                return active.request_fingerprint;
            }
        }
        if (child.last_work_id) |work_id| {
            if (std.mem.eql(u8, work_id, operation_id)) {
                return child.last_request_fingerprint;
            }
        }
        return null;
    }

    pub fn appendOneOff(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        active: ActiveWork,
    ) !void {
        try self.appendChild(alloc, .{
            .id = try alloc.dupe(u8, child_id),
            .kind = .one_off,
            .phase = .running,
            .work_generation = 1,
            .active = try active.clone(alloc),
        });
    }

    pub fn appendPersistent(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        agent: []const u8,
        instructions: []const u8,
        active: ActiveWork,
    ) !void {
        if (!domain.validAgentName(agent) or
            !domain.validInstructions(instructions)) return error.InvalidState;
        if (self.findPersistent(agent) != null) return error.AgentAlreadyExists;
        const owned_agent = try alloc.dupe(u8, agent);
        errdefer alloc.free(owned_agent);
        const owned_instructions: []u8 = if (instructions.len == 0)
            &.{}
        else
            try alloc.dupe(u8, instructions);
        errdefer if (owned_instructions.len > 0) alloc.free(owned_instructions);
        var persistent = PersistentIdentity{
            .agent = owned_agent,
            .instructions = owned_instructions,
        };
        errdefer persistent.deinit(alloc);
        try self.appendChild(alloc, .{
            .id = try alloc.dupe(u8, child_id),
            .kind = .{ .persistent = persistent },
            .phase = .running,
            .work_generation = 1,
            .active = try active.clone(alloc),
        });
    }

    fn appendChild(self: *Registry, alloc: Allocator, child: Child) !void {
        if (self.children.len >= max_children) return error.CapacityExceeded;
        if (self.findById(child.id) != null) return error.ChildAlreadyExists;
        const next = try alloc.alloc(Child, self.children.len + 1);
        @memcpy(next[0..self.children.len], self.children);
        next[self.children.len] = child;
        if (self.children.len > 0) alloc.free(self.children);
        self.children = next;
        self.generation +|= 1;
    }

    pub fn startPersistentWork(
        self: *Registry,
        alloc: Allocator,
        agent: []const u8,
        instructions: ?[]const u8,
        active: ActiveWork,
    ) !*Child {
        if (instructions) |value| {
            if (value.len == 0 or !domain.validInstructions(value)) {
                return error.InvalidState;
            }
        }
        const child = self.findPersistent(agent) orelse return error.ChildNotFound;
        switch (child.phase) {
            .idle, .interrupted => {},
            .running, .awaiting_approval => return error.ChildBusy,
            .finished => return error.ChildNotFound,
        }
        var next_active = try active.clone(alloc);
        errdefer next_active.deinit(alloc);
        const next_instructions: ?[]u8 = if (instructions) |value|
            if (value.len == 0) &.{} else try alloc.dupe(u8, value)
        else
            null;
        errdefer if (next_instructions) |value| {
            if (value.len > 0) alloc.free(value);
        };
        if (instructions != null) switch (child.kind) {
            .one_off => return error.ChildNotFound,
            .persistent => |*persistent| {
                if (persistent.instructions.len > 0) alloc.free(persistent.instructions);
                persistent.instructions = next_instructions.?;
            },
        };
        if (child.active) |*old| old.deinit(alloc);
        child.active = next_active;
        child.phase = .running;
        child.work_generation +|= 1;
        self.generation +|= 1;
        return child;
    }

    pub fn finish(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
        outcome: Outcome,
        failure: ?types.ModelFailureDiagnostic,
    ) !void {
        return self.finishWithReport(alloc, child_id, work_id, outcome, failure, false, .{});
    }

    pub fn finishWithReport(
        self: *Registry,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
        outcome: Outcome,
        failure: ?types.ModelFailureDiagnostic,
        report_owed: bool,
        end: EndFacts,
    ) !void {
        const child = self.findById(child_id) orelse return error.ChildNotFound;
        const active = child.active orelse return error.StaleWork;
        if (!std.mem.eql(u8, active.id, work_id)) return error.StaleWork;
        if (failure != null and outcome != .failed) return error.InvalidState;
        const next_work_id = try alloc.dupe(u8, work_id);
        if (child.last_work_id) |old| alloc.free(old);
        child.last_work_id = next_work_id;
        child.last_request_fingerprint = active.request_fingerprint;
        child.last_outcome = outcome;
        child.last_failure = failure;
        child.last_report_owed = report_owed;
        child.last_end = if (report_owed) end else .{};
        child.active.?.deinit(alloc);
        child.active = null;
        child.phase = switch (child.kind) {
            .one_off => .finished,
            .persistent => .idle,
        };
        self.generation +|= 1;
    }

    pub fn interruptActive(self: *Registry, alloc: Allocator) void {
        var changed = false;
        for (self.children) |*child| {
            if (child.phase != .running and child.phase != .awaiting_approval) continue;
            if (child.active) |active| {
                if (child.last_work_id) |old| alloc.free(old);
                child.last_work_id = alloc.dupe(u8, active.id) catch null;
                child.last_request_fingerprint = active.request_fingerprint;
                child.last_outcome = .interrupted;
                child.last_failure = null;
                child.active.?.deinit(alloc);
                child.active = null;
            }
            child.phase = .interrupted;
            changed = true;
        }
        if (changed) self.generation +|= 1;
    }
};

pub const Lock = struct {
    mutex: *std.Io.Mutex,

    pub fn release(self: *Lock) void {
        self.mutex.unlock(io_mod.getIo());
    }
};

pub const Store = struct {
    children: *V2Children,
    parent_id: []const u8,

    pub fn acquireLock(self: Store) Lock {
        self.children.lock.lockUncancelable(io_mod.getIo());
        return .{ .mutex = &self.children.lock };
    }

    pub fn load(self: Store, alloc: Allocator) !Registry {
        return self.children.load(alloc);
    }

    pub fn save(self: Store, alloc: Allocator, registry: Registry) !void {
        if (!std.mem.eql(u8, registry.parent_id, self.parent_id)) {
            return error.InvalidParentId;
        }
        return self.children.save(alloc, registry);
    }

    pub fn waitForChange(self: Store, deadline: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!void {
        return self.children.changed.waitTimeout(io_mod.getIo(), &self.children.lock, deadline);
    }

    pub fn close(self: Store, child_id: []const u8, work_id: []const u8) !void {
        return self.children.close(child_id, work_id);
    }

    pub fn closedName(self: Store, alloc: Allocator, child_id: []const u8) !?[]u8 {
        return self.children.closedName(alloc, child_id);
    }

    pub fn takeUnread(self: Store, alloc: Allocator) ![]Unread {
        return self.children.takeUnread(alloc);
    }
};

pub const V2Children = struct {
    alloc: Allocator,
    parent: *session_adapter.Session,
    workspace: []const u8,
    lock: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    state: std.Io.Mutex = .init,
    registry: ?Registry = null,
    unread: std.ArrayList(Unread) = .empty,
    seeds: collections.StringArrayMap(ChildSeed) = .empty,

    pub const ChildSeed = struct {
        preferences: session_codec.DurableSessionPreferences,
        language: types.ConversationLanguage,
    };

    pub fn init(alloc: Allocator, parent: *session_adapter.Session, workspace: []const u8) V2Children {
        return .{ .alloc = alloc, .parent = parent, .workspace = workspace };
    }

    pub fn deinit(self: *V2Children) void {
        if (self.registry) |*registry| registry.deinit(self.alloc);
        for (self.unread.items) |child| child.deinit(self.alloc);
        self.unread.deinit(self.alloc);
        for (self.seeds.keys(), self.seeds.values()) |key, seed| {
            self.alloc.free(key);
            self.alloc.free(seed.preferences.model);
        }
        self.seeds.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn setSeed(self: *V2Children, child_id: []const u8, seed: ChildSeed, keep_existing: bool) !void {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        if (keep_existing and self.seeds.contains(child_id)) return;
        var owned = seed;
        owned.preferences.model = try self.alloc.dupe(u8, seed.preferences.model);
        errdefer self.alloc.free(owned.preferences.model);
        if (self.seeds.getPtr(child_id)) |existing| {
            self.alloc.free(existing.preferences.model);
            existing.* = owned;
            return;
        }
        const key = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(key);
        try self.seeds.put(self.alloc, key, owned);
    }

    pub fn seedFor(self: *V2Children, alloc: Allocator, child_id: []const u8) !?ChildSeed {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const seed = self.seeds.get(child_id) orelse return null;
        var copy = seed;
        copy.preferences.model = try alloc.dupe(u8, seed.preferences.model);
        return copy;
    }

    fn load(self: *V2Children, alloc: Allocator) !Registry {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        return (try self.currentLocked()).clone(alloc);
    }

    fn save(self: *V2Children, alloc: Allocator, next: Registry) !void {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const current = try self.currentLocked();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const lines = try planLines(arena.allocator(), current.*, next);
        var copy = try next.clone(self.alloc);
        errdefer copy.deinit(self.alloc);
        try self.parent.appendChildLines(lines);
        current.deinit(self.alloc);
        self.registry = copy;
        self.changed.broadcast(io_mod.getIo());
    }

    fn close(self: *V2Children, child_id: []const u8, work_id: []const u8) !void {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const current = try self.currentLocked();
        const index = for (current.children, 0..) |child, i| {
            if (std.mem.eql(u8, child.id, child_id)) break i;
        } else return error.ChildUnavailable;
        if (current.children[index].active != null) return error.ChildBusy;
        const kept: []Child = if (current.children.len == 1) &.{} else try self.alloc.alloc(Child, current.children.len - 1);
        errdefer if (kept.len > 0) self.alloc.free(kept);
        {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const lines = try closeLines(arena.allocator(), current.children[index], work_id);
            try self.parent.appendChildLines(&lines);
        }
        var next: usize = 0;
        for (current.children, 0..) |*child, i| {
            if (i == index) {
                child.deinit(self.alloc);
                continue;
            }
            kept[next] = child.*;
            next += 1;
        }
        self.alloc.free(current.children);
        current.children = kept;
        self.changed.broadcast(io_mod.getIo());
    }

    fn closedName(self: *V2Children, alloc: Allocator, child_id: []const u8) !?[]u8 {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        const children = try self.parent.children(alloc);
        defer session_adapter.freeChildren(alloc, children);
        for (children) |entry| {
            if (std.mem.eql(u8, entry.id, child_id)) return foldedClosedName(alloc, entry);
        }
        return null;
    }

    fn currentLocked(self: *V2Children) !*Registry {
        if (self.registry == null) {
            const children = try self.parent.children(self.alloc);
            defer session_adapter.freeChildren(self.alloc, children);
            var unread: std.ArrayList(Unread) = .empty;
            defer {
                for (unread.items) |child| child.deinit(self.alloc);
                unread.deinit(self.alloc);
            }
            const registry = try registryFromChildren(self.alloc, self.parent.id(), children, &unread);
            self.registry = registry;
            std.mem.swap(std.ArrayList(Unread), &self.unread, &unread);
        }
        return &self.registry.?;
    }

    fn takeUnread(self: *V2Children, alloc: Allocator) ![]Unread {
        self.state.lockUncancelable(io_mod.getIo());
        defer self.state.unlock(io_mod.getIo());
        _ = try self.currentLocked();
        const taken = try alloc.alloc(Unread, self.unread.items.len);
        var built: usize = 0;
        errdefer {
            for (taken[0..built]) |child| child.deinit(alloc);
            alloc.free(taken);
        }
        for (self.unread.items) |child| {
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            taken[built] = .{ .id = id, .agent = if (child.agent) |name| try alloc.dupe(u8, name) else null };
            built += 1;
        }
        for (self.unread.items) |child| child.deinit(self.alloc);
        self.unread.clearRetainingCapacity();
        return taken;
    }
};

pub const TestParent = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    store: session_adapter.Store,
    parent: *session_adapter.Session,
    children: V2Children,
    model: [10]u8 = "test-model".*,

    pub fn init(self: *TestParent, alloc: Allocator) !void {
        self.* = .{ .alloc = alloc, .tmp = std.testing.tmpDir(.{}), .home = undefined, .store = undefined, .parent = undefined, .children = undefined };
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.store = try session_adapter.Store.open(alloc, self.home);
        errdefer self.store.deinit(alloc);
        self.parent = try session_adapter.Session.create(alloc, &self.store, self.home, .ask, self.seed(""));
        errdefer self.parent.close();
        try self.parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
        self.children = V2Children.init(alloc, self.parent, self.home);
    }

    pub fn deinit(self: *TestParent) void {
        self.children.deinit();
        self.parent.close();
        self.store.deinit(self.alloc);
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }

    pub fn seed(self: *TestParent, instructions: []const u8) session_adapter.Seed {
        return .{
            .preferences = .{ .model = &self.model, .effort = .auto, .fast_mode = false },
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
            .instructions = instructions,
        };
    }

    pub fn stateStore(self: *TestParent) Store {
        return .{ .children = &self.children, .parent_id = self.parent.id() };
    }

    pub fn openChild(self: *TestParent, child_id: []const u8, history: []const types.HistoryTurn) !*session_adapter.Session {
        try self.parent.appendChildLines(&.{.{ .spawned = .{ .child = child_id, .work_id = "test-work", .data = "{\"kind\":\"persistent\"}" } }});
        const child = try session_adapter.Session.openChild(self.alloc, &self.store, self.parent.id(), child_id, self.home, self.seed(""));
        errdefer child.close();
        for (history) |turn| try child.commitTurn(turn, types.ConversationLanguage.default());
        return child;
    }
};

const SpawnData = struct {
    agent: ?json_decode.Text = null,
    fingerprint: json_decode.Text,
    profile: ?json_decode.Text = null,
    report: ?json_decode.Text = null,
    by: ?json_decode.Text = null,
    purpose: ?[]const u8 = null,
    replaces: ?json_decode.Text = null,
    permission_mode: ?json_decode.Text = null,
    root_user_intent_context: ?[]const u8 = null,
    root_user_messages: ?[]const []const u8 = null,
    root_user_evidence_complete: ?bool = null,
};

fn spawnData(arena: Allocator, agent: ?[]const u8, fingerprint: []const u8, profile: ?[]const u8, rule: ?reports.Rule, by: reports.StartedBy, purpose: ?[]const u8, started: ?started_with_mod.StartedWith, work: ?ActiveWork) ![]const u8 {
    const base = try stringifyAlloc(arena, .{
        .agent = agent,
        .fingerprint = fingerprint,
        .profile = profile,
        .report = if (rule) |value| @tagName(value) else null,
        .by = if (by == .parent) null else @tagName(by),
        .purpose = purpose,
    });
    const block: ?[]const u8 = if (started) |value| block: {
        const text = try started_with_mod.encode(arena, value);
        if (started_with_mod.fits(text)) break :block text;
        debug_trace.logf("subagent", "saved profile left out of a spawn line profile={s} bytes={d} limit={d}", .{ profile orelse "", text.len, started_with_mod.max_bytes });
        break :block null;
    } else null;
    var line: []const u8 = undefined;
    for (std.enums.values(AdmissionPart)) |part| {
        line = try withBlock(arena, try withMembers(arena, base, try workMembers(arena, work, part)), block);
        if (line.len <= session_adapter.max_child_data_bytes) {
            if (part != .whole) debug_trace.logf("subagent", "admission cut from a spawn line kept={s} bytes={d} limit={d}", .{ @tagName(part), line.len, session_adapter.max_child_data_bytes });
            return line;
        }
    }
    return line;
}

const AdmissionPart = enum { whole, without_root_requests, replaces_only };

fn workMembers(arena: Allocator, work: ?ActiveWork, part: AdmissionPart) ![]const u8 {
    const saved = work orelse return "{}";
    const replaces = nonEmptyText(saved.replaces);
    if (part == .replaces_only) return stringifyOmittingNulls(arena, .{ .replaces = replaces });
    const whole = part == .whole;
    return stringifyOmittingNulls(arena, .{
        .replaces = replaces,
        .permission_mode = @tagName(saved.permission_mode),
        .root_user_intent_context = nonEmptyText(saved.root_user_intent_context),
        .root_user_messages = if (!whole or saved.root_user_messages.len == 0) null else saved.root_user_messages,
        .root_user_evidence_complete = saved.root_user_evidence_complete and (whole or saved.root_user_messages.len == 0),
    });
}

fn withBlock(arena: Allocator, json: []const u8, block: ?[]const u8) ![]const u8 {
    const text = block orelse return json;
    return std.mem.concat(arena, u8, &.{ json[0 .. json.len - 1], ",\"" ++ started_with_mod.key ++ "\":", text, "}" });
}

fn nonEmptyText(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

fn withMembers(arena: Allocator, json: []const u8, members: []const u8) ![]const u8 {
    if (std.mem.eql(u8, members, "{}")) return json;
    return std.mem.concat(arena, u8, &.{ json[0 .. json.len - 1], ",", members[1 .. members.len - 1], "}" });
}

fn stringifyOmittingNulls(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

pub const purpose_max_bytes: usize = 100;
const purpose_ellipsis = "…";

const PurposeCut = struct {
    line: []const u8,
    cut: bool = false,
};

fn purposeCut(text: []const u8) PurposeCut {
    var start: usize = 0;
    while (start < text.len) {
        var end = start;
        while (end < text.len and !purposeControl(text[end])) end += 1;
        const line = std.mem.trim(u8, text[start..end], " ");
        if (line.len > 0) {
            if (!std.unicode.utf8ValidateSlice(line)) return .{ .line = "" };
            if (line.len <= purpose_max_bytes) return .{ .line = line };
            const cut = text_utils.utf8BackwardBoundary(line, purpose_max_bytes - purpose_ellipsis.len);
            return .{ .line = std.mem.trimEnd(u8, line[0..cut], " "), .cut = true };
        }
        start = end + 1;
    }
    return .{ .line = "" };
}

fn purposeControl(byte: u8) bool {
    return byte < 0x20 or byte == 0x7f;
}

fn savedPurpose(text: []const u8) bool {
    return text.len > 0 and std.mem.eql(u8, purposeCut(text).line, text);
}

pub fn purposeOf(alloc: Allocator, instructions: ?[]const u8, task: []const u8) !?[]u8 {
    const given = purposeCut(instructions orelse "");
    const chosen = if (given.line.len > 0) given else purposeCut(task);
    if (chosen.line.len == 0) return null;
    if (!chosen.cut) return try alloc.dupe(u8, chosen.line);
    return try std.mem.concat(alloc, u8, &.{ chosen.line, purpose_ellipsis });
}

test "a purpose is the first line with anything on it, cut on a character boundary" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("Review src/stats.js.", purposeCut("\n  \nReview src/stats.js.  \nThen report.").line);
    try std.testing.expectEqualStrings("Build", purposeCut("Build\tthe fix").line);
    try std.testing.expectEqualStrings("", purposeCut(" \n\r\n").line);
    try std.testing.expectEqualStrings("", purposeCut("bad \xff byte").line);
    const long = text_utils.repeat("é", 60);
    const cut = purposeCut(long);
    try std.testing.expect(cut.cut);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.line));
    try std.testing.expect(cut.line.len <= purpose_max_bytes - purpose_ellipsis.len);

    const from_instructions = (try purposeOf(alloc, "You build the parser fix.\nUse small commits.", "Build it.")).?;
    defer alloc.free(from_instructions);
    try std.testing.expectEqualStrings("You build the parser fix.", from_instructions);
    const from_task = (try purposeOf(alloc, "  ", "Review src/stats.js and report every bug.\nMore.")).?;
    defer alloc.free(from_task);
    try std.testing.expectEqualStrings("Review src/stats.js and report every bug.", from_task);
    const ellipsed = (try purposeOf(alloc, null, text_utils.repeat("x", 150))).?;
    defer alloc.free(ellipsed);
    try std.testing.expectEqualStrings(text_utils.repeat("x", 97) ++ "…", ellipsed);
    try std.testing.expect(try purposeOf(alloc, null, "\n") == null);
}

const fuzz_purpose_bytes = 512;

fn fuzzPurpose(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [fuzz_purpose_bytes]u8 = undefined;
    const text = buffer[0..smith.slice(&buffer)];
    const cut = purposeCut(text);
    try std.testing.expect(cut.line.len <= purpose_max_bytes);
    if (cut.cut) try std.testing.expect(cut.line.len <= purpose_max_bytes - purpose_ellipsis.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.line));
    for (cut.line) |byte| try std.testing.expect(!purposeControl(byte));
    if (cut.line.len > 0) try std.testing.expect(std.mem.find(u8, text, cut.line) != null);
    const owned = try purposeOf(std.testing.allocator, null, text);
    defer if (owned) |value| std.testing.allocator.free(value);
    if (owned) |value| {
        try std.testing.expect(value.len <= purpose_max_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(value));
    } else try std.testing.expectEqual(@as(usize, 0), cut.line.len);
}

test "a purpose stays one short line of whole characters for fuzzed text" {
    try std.testing.fuzz({}, fuzzPurpose, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "Review src/stats.js and report every bug.\nMore.",
            "\n\n   \t\x1b[31mred\x1b[0m",
            text_utils.repeat("é", 70),
            text_utils.repeat("\xf0\x9f\x98\x80", 40),
            "bad \xc3 byte",
        }) ++ @import("fuzz_corpus").subagent_purpose.*),
    });
}

test "every saved input of the subagent_purpose fuzz target starts with the length of bytes that fit its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_purpose, fuzz_purpose_bytes);
}

const child_data_parse_bytes = 3 * session_adapter.max_child_data_bytes;

const ChildDataBuffer = [child_data_parse_bytes]u8;

const TextFrom = enum { string, string_or_bytes };

fn parseChildData(comptime Wire: type, comptime text: TextFrom, buf: *ChildDataBuffer, bytes: []const u8) ?Wire {
    if (!childDataFits(bytes)) return null;
    var fba = std.heap.FixedBufferAllocator.init(buf);
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const parsed = switch (text) {
        .string => json_decode.text_only.parseFromSliceLeaky(Wire, fba.allocator(), bytes, options),
        .string_or_bytes => json_decode.parseFromSliceLeaky(Wire, fba.allocator(), bytes, options),
    };
    return parsed catch |err| switch (err) {
        error.OutOfMemory => {
            if (builtin.is_test) std.debug.panic("child data of {d} bytes needs more than {d} bytes of parse memory", .{ bytes.len, child_data_parse_bytes });
            debug_trace.logf("subagent", "child data refused bytes={d}: its parse needs more than {d} bytes", .{ bytes.len, child_data_parse_bytes });
            return null;
        },
        else => null,
    };
}

fn childDataFits(bytes: []const u8) bool {
    return bytes.len <= session_adapter.max_child_data_bytes;
}

pub fn spawnStartedBy(data: ?[]const u8) reports.StartedBy {
    const bytes = data orelse return .parent;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { by: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return .parent;
    return endFactsOf(wire.by, null).started_by;
}

pub fn spawnNamesRule(data: ?[]const u8) bool {
    const bytes = data orelse return false;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { report: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return false;
    return wire.report != null;
}

pub fn spawnReplaces(data: ?[]const u8, work_id: []const u8) bool {
    const bytes = data orelse return false;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { replaces: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return false;
    const replaces = wire.replaces orelse return false;
    return std.mem.eql(u8, replaces, work_id);
}

pub fn finishOwesFlag(data: ?[]const u8) ?bool {
    const bytes = data orelse return null;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { report: ?bool = null };
    const wire = parseChildData(Wire, .string_or_bytes, &buf, bytes) orelse return false;
    return wire.report orelse false;
}

pub const FinishOwed = struct {
    owed: bool,
    end: EndFacts,
};

pub fn finishOwed(data: ?[]const u8, outcome: session_adapter.ChildOutcome, started_by: ?reports.StartedBy) FinishOwed {
    const repaired = outcome == .interrupted or outcome == .lost;
    var end = finishEndFacts(data);
    if (data == null) if (started_by) |by| {
        end.started_by = by;
    };
    return .{ .owed = finishOwesFlag(data) orelse (started_by != null and repaired), .end = end };
}

const FinishData = struct {
    failure: ?[]const u8 = null,
    report: ?bool = null,
    by: ?json_decode.Text = null,
    cause: ?json_decode.Text = null,
    unrun: ?usize = null,
    closed: ?bool = null,
};

pub fn foldedClosed(entry: session_adapter.Child) bool {
    if (entry.open) return false;
    const bytes = entry.finish_data orelse return false;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { closed: ?bool = null };
    const wire = parseChildData(Wire, .string_or_bytes, &buf, bytes) orelse return false;
    return wire.closed orelse false;
}

pub fn foldedName(arena: Allocator, entry: session_adapter.Child) Allocator.Error!?[]const u8 {
    const bytes = entry.spawn_data orelse return null;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { agent: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return null;
    const name = wire.agent orelse return null;
    return if (domain.validAgentName(name)) try arena.dupe(u8, name) else null;
}

fn foldedClosedName(alloc: Allocator, entry: session_adapter.Child) Allocator.Error!?[]u8 {
    if (!foldedClosed(entry)) return null;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const name = (try foldedName(scratch.allocator(), entry)) orelse return null;
    return try alloc.dupe(u8, name);
}

test "a folded child's name is its spawn's agent, when it is an agent name" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w"), .open = false, .outcome = .ok, .spawn_data = null, .finish_data = null, .seq = 1 };
    try std.testing.expectEqual(@as(?[]const u8, null), try foldedName(arena, entry));
    entry.spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"ab\"}");
    try std.testing.expectEqualStrings("reviewer", (try foldedName(arena, entry)).?);
    for ([_][]const u8{ "{\"fingerprint\":\"ab\"}", "{\"agent\":\"Bad Name\"}", "{\"agent\":\"a\\u001b[31m\"}", "not json", "{\"agent\":7}", "{\"agent\":[114,101,118,105,101,119,101,114]}" }) |data| {
        entry.spawn_data = @constCast(data);
        try std.testing.expectEqual(@as(?[]const u8, null), try foldedName(arena, entry));
    }
}

test "FXC-2206: foldedName returns OutOfMemory when its copy of the name runs out, and null on malformed JSON" {
    const alloc = testing_allocator.no_resize;
    const entry: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = @constCast("w"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"ab\"}"),
        .finish_data = null,
        .seq = 1,
    };

    var fail_index: usize = 0;
    var saw_oom = false;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var arena_state = std.heap.ArenaAllocator.init(failing.allocator());
        defer arena_state.deinit();
        const res: anyerror!?[]const u8 = foldedName(arena_state.allocator(), entry);
        if (res) |maybe_name| {
            if (maybe_name) |name| {
                try std.testing.expectEqualStrings("reviewer", name);
                break;
            }
            return error.TestUnexpectedResult;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
    }
    try std.testing.expect(saw_oom);

    var ok_arena = std.heap.ArenaAllocator.init(alloc);
    defer ok_arena.deinit();
    var bad_entry = entry;
    bad_entry.spawn_data = @constCast("not json");
    const bad_res: anyerror!?[]const u8 = foldedName(ok_arena.allocator(), bad_entry);
    try std.testing.expectEqual(@as(?[]const u8, null), try bad_res);
}

fn closeLines(arena: Allocator, child: Child, work_id: []const u8) ![2]session_adapter.ChildLine {
    const fingerprint = try arena.dupe(u8, &std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower));
    return .{
        .{ .spawned = .{
            .child = child.id,
            .work_id = work_id,
            .data = try spawnData(arena, child.agentName(), fingerprint, child.profile, null, .parent, null, child.started_with, null),
        } },
        .{ .finished = .{ .child = child.id, .work_id = work_id, .outcome = .ok, .data = "{\"closed\":true}" } },
    };
}

fn textOf(value: ?json_decode.Text) ?[]const u8 {
    return if (value) |text| text.text else null;
}

fn endFactsOf(by: ?[]const u8, cause: ?[]const u8) EndFacts {
    return .{
        .started_by = if (by) |name| std.meta.stringToEnum(reports.StartedBy, name) orelse .parent else .parent,
        .cause = if (cause) |name| std.meta.stringToEnum(Cause, name) else null,
    };
}

pub fn finishEndFacts(data: ?[]const u8) EndFacts {
    const bytes = data orelse return .{};
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { by: ?[]const u8 = null, cause: ?[]const u8 = null, unrun: ?usize = null };
    const wire = parseChildData(Wire, .string, &buf, bytes) orelse return .{};
    var end = endFactsOf(wire.by, wire.cause);
    end.unrun_messages = wire.unrun;
    return end;
}

pub fn finishFailure(data: ?[]const u8) ?types.ModelFailureDiagnostic {
    const bytes = data orelse return null;
    var buf: ChildDataBuffer = undefined;
    const Wire = struct { failure: ?[]const u8 = null };
    const wire = parseChildData(Wire, .string_or_bytes, &buf, bytes) orelse return null;
    return types.ModelFailureDiagnostic.init(wire.failure orelse return null);
}

pub fn copyableAtFork(entry: session_adapter.Child) bool {
    if (!entry.open and entry.outcome == .lost) return false;
    return !foldedClosed(entry);
}

pub fn forkCopy(arena: Allocator, entry: session_adapter.Child) !session_adapter.Session.ChildCopy {
    const outcome: session_adapter.ChildOutcome = if (entry.open) .cancelled else entry.outcome orelse .cancelled;
    const read: ?types.ModelFailureDiagnostic = if (outcome == .failed) finishFailure(entry.finish_data) else null;
    const failure: ?[]const u8 = if (read) |*diagnostic| try arena.dupe(u8, diagnostic.view()) else null;
    var data: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(FinishData{ .failure = failure, .report = false }, .{ .emit_null_optional_fields = false }, &data.writer) catch return error.OutOfMemory;
    return .{
        .id = entry.id,
        .work_id = entry.work_id,
        .outcome = outcome,
        .spawn_data = entry.spawn_data,
        .finish_data = data.written(),
    };
}

fn finishLineData(arena: Allocator, outcome: session_adapter.ChildOutcome, failure: ?[]const u8, report_owed: bool, end: EndFacts) Allocator.Error!?[]const u8 {
    if (try finishData(arena, failure, report_owed, end)) |data| return data;
    if (outcome != .interrupted and outcome != .lost) return null;
    return try arena.dupe(u8, "{\"report\":false}");
}

fn finishData(arena: Allocator, failure: ?[]const u8, report_owed: bool, end: EndFacts) Allocator.Error!?[]const u8 {
    if (failure == null and !report_owed) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(
        FinishData{
            .failure = failure,
            .report = if (report_owed) true else null,
            .by = if (report_owed and end.started_by != .parent) .{ .text = @tagName(end.started_by) } else null,
            .cause = if (!report_owed) null else if (end.cause) |cause| .{ .text = @tagName(cause) } else null,
            .unrun = if (report_owed) end.unrun_messages else null,
        },
        .{ .emit_null_optional_fields = false },
        &out.writer,
    ) catch return error.OutOfMemory;
    return out.written();
}

test "a finish whose work never began saves its failure and how many messages never ran, for a report after a restart" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const end: EndFacts = .{ .unrun_messages = 2 };
    const data = (try finishData(arena, "start_failed: ReceiverRestarting", true, end)).?;
    try std.testing.expectEqual(end, finishEndFacts(data));
    try std.testing.expectEqualStrings("start_failed: ReceiverRestarting", finishFailure(data).?.view());
    try std.testing.expectEqual(@as(?usize, 0), finishEndFacts((try finishData(arena, null, true, .{ .unrun_messages = 0 })).?).unrun_messages);
    try std.testing.expectEqual(@as(?usize, null), finishEndFacts((try finishData(arena, "boom", false, end)).?).unrun_messages);
    try std.testing.expectEqual(@as(?usize, null), finishEndFacts("{\"report\":true}").unrun_messages);
    try std.testing.expect(finishFailure("{\"report\":true}") == null);
    try std.testing.expect(finishFailure(null) == null);
    const longest: [types.ModelFailureDiagnostic.max_bytes]u8 = @splat(0x01);
    const escaped = (try finishData(arena, &longest, true, .{})).?;
    try std.testing.expectEqual(longest.len, finishFailure(escaped).?.view().len);
}

const fuzz_child_data_bytes = session_adapter.max_child_data_bytes;

fn fuzzChildData(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try fuzzChildBytes(arena_state.allocator(), smith);
    try fuzzChildFacts(arena_state.allocator(), smith);
}

fn fuzzChildBytes(arena: Allocator, smith: *std.testing.Smith) !void {
    var finish_buffer: [fuzz_child_data_bytes]u8 = undefined;
    const finish = finish_buffer[0..smith.slice(&finish_buffer)];
    var spawn_buffer: [fuzz_child_data_bytes]u8 = undefined;
    const spawn = spawn_buffer[0..smith.slice(&spawn_buffer)];
    var work_id_buffer: [64]u8 = undefined;
    const work_id = work_id_buffer[0..smith.slice(&work_id_buffer)];
    const open = smith.value(bool);
    const outcomes = std.enums.values(session_adapter.ChildOutcome);
    const outcome_index = smith.index(outcomes.len + 1);

    const end = finishEndFacts(finish);
    const failure = finishFailure(finish);
    const failure_text: ?[]const u8 = if (failure) |*read| read.view() else null;
    const owed = (try finishData(arena, failure_text, true, end)).?;
    try std.testing.expectEqual(end, finishEndFacts(owed));
    try std.testing.expectEqual(@as(?bool, true), finishOwesFlag(owed));
    if (failure_text) |text| {
        try std.testing.expect(text.len <= types.ModelFailureDiagnostic.max_bytes);
        try std.testing.expectEqualStrings(text, finishFailure(owed).?.view());
        const not_owed = (try finishData(arena, text, false, end)).?;
        try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(not_owed));
        try std.testing.expectEqual(EndFacts{}, finishEndFacts(not_owed));
        try std.testing.expectEqualStrings(text, finishFailure(not_owed).?.view());
    } else try std.testing.expect(finishFailure(owed) == null);

    const entry: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = work_id,
        .open = open,
        .outcome = if (outcome_index < outcomes.len) outcomes[outcome_index] else null,
        .spawn_data = if (spawn.len > 0) spawn else null,
        .finish_data = if (finish.len > 0) finish else null,
        .seq = 1,
    };
    const started_by = spawnStartedBy(entry.spawn_data);
    const names_rule = spawnNamesRule(entry.spawn_data);
    const replaces = work_id.len > 0 and spawnReplaces(entry.spawn_data, work_id);
    const name = try foldedName(arena, entry);
    if (name) |text| try std.testing.expect(domain.validAgentName(text));
    const work: ActiveWork = .{ .id = @constCast("w"), .message = @constCast(""), .created_at_ms = 0, .replaces = if (replaces) work_id else null };
    const fingerprint: [64]u8 = @splat('0');
    var respawned = entry;
    respawned.spawn_data = @constCast(try spawnData(arena, name, &fingerprint, null, if (names_rule) .final else null, started_by, null, null, work));
    try std.testing.expectEqual(started_by, spawnStartedBy(respawned.spawn_data));
    try std.testing.expectEqual(names_rule, spawnNamesRule(respawned.spawn_data));
    try std.testing.expectEqual(replaces, work_id.len > 0 and spawnReplaces(respawned.spawn_data, work_id));
    const name_again = try foldedName(arena, respawned);
    try std.testing.expectEqual(name == null, name_again == null);
    if (name) |text| try std.testing.expectEqualStrings(text, name_again.?);

    const closed = foldedClosed(entry);
    const closed_name = try foldedClosedName(std.testing.allocator, entry);
    defer if (closed_name) |text| std.testing.allocator.free(text);
    try expectSameName(if (closed) name else null, closed_name);
    if (closed) try std.testing.expect(!copyableAtFork(entry)) else _ = copyableAtFork(entry);
    const copy = try forkCopy(arena, entry);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(copy.finish_data));
    const copied: session_adapter.Child = .{
        .id = @constCast(copy.id),
        .work_id = @constCast(copy.work_id),
        .open = false,
        .outcome = copy.outcome,
        .spawn_data = if (copy.spawn_data) |data| @constCast(data) else null,
        .finish_data = if (copy.finish_data) |data| @constCast(data) else null,
        .seq = entry.seq,
    };
    try std.testing.expect(!foldedClosed(copied));
    if (copy.outcome == .failed) {
        const source_failure = finishFailure(entry.finish_data);
        const copy_failure = finishFailure(copy.finish_data);
        try std.testing.expectEqual(source_failure == null, copy_failure == null);
        if (source_failure) |*read| try std.testing.expectEqualStrings(read.view(), copy_failure.?.view());
    }
    if (childFromFolded(std.testing.allocator, entry)) |loaded| {
        var child = loaded;
        defer child.deinit(std.testing.allocator);
        var fold: reports.PendingFold = .{};
        defer fold.deinit(arena);
        try fold.step(arena, .{ .spawned = .{ .child = entry.id, .work_id = entry.work_id, .data = entry.spawn_data } });
        try fold.step(arena, .{ .finished = .{ .child = entry.id, .work_id = entry.work_id, .outcome = entry.outcome.?, .data = entry.finish_data } });
        try std.testing.expectEqual(fold.pending.items.len == 1, child.last_report_owed);
        try std.testing.expectEqual(if (child.last_report_owed) fold.pending.items[0].end else EndFacts{}, child.last_end);
        try expectSameFailure(failure_text, child.last_failure);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

fn fuzzChildFacts(arena: Allocator, smith: *std.testing.Smith) !void {
    var name_buffer: [domain.max_agent_name_bytes]u8 = undefined;
    const name_bytes = name_buffer[0..smith.slice(&name_buffer)];
    const name: ?[]u8 = if (domain.validAgentName(name_bytes)) name_bytes else null;
    const rules = std.enums.values(reports.Rule);
    const rule_index = smith.index(rules.len + 1);
    const rule: ?reports.Rule = if (rule_index < rules.len) rules[rule_index] else null;
    const starters = std.enums.values(reports.StartedBy);
    const started_by = starters[smith.index(starters.len)];
    var replaces_buffer: [64]u8 = undefined;
    const replaces_bytes = replaces_buffer[0..smith.slice(&replaces_buffer)];
    const replaces: ?[]u8 = if (replaces_bytes.len > 0 and std.unicode.utf8ValidateSlice(replaces_bytes)) replaces_bytes else null;
    const causes = std.enums.values(Cause);
    const cause_index = smith.index(causes.len + 1);
    const unrun: ?usize = if (smith.value(bool)) smith.value(usize) else null;
    const end: EndFacts = .{ .started_by = started_by, .cause = if (cause_index < causes.len) causes[cause_index] else null, .unrun_messages = unrun };
    var failure_buffer: [types.ModelFailureDiagnostic.max_bytes]u8 = undefined;
    const failure_bytes = failure_buffer[0..smith.slice(&failure_buffer)];
    const owed = smith.value(bool);
    const open = smith.value(bool);
    const outcomes = std.enums.values(session_adapter.ChildOutcome);
    const outcome_index = smith.index(outcomes.len + 1);
    const outcome: ?session_adapter.ChildOutcome = if (outcome_index < outcomes.len) outcomes[outcome_index] else null;
    const failure: ?[]const u8 = if (outcome == .failed and failure_bytes.len > 0) failure_bytes else null;

    const fingerprint: [64]u8 = @splat('0');
    const work: ActiveWork = .{ .id = @constCast("w"), .message = @constCast(""), .created_at_ms = 0, .replaces = replaces };
    const spawn = try spawnData(arena, name, &fingerprint, null, rule, started_by, null, null, work);
    const finish = if (outcome) |ended| try finishLineData(arena, ended, failure, owed, end) else try finishData(arena, failure, owed, end);
    const entry: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = @constCast("w"),
        .open = open,
        .outcome = outcome,
        .spawn_data = @constCast(spawn),
        .finish_data = if (finish) |data| @constCast(data) else null,
        .seq = 1,
    };
    try std.testing.expectEqual(started_by, spawnStartedBy(entry.spawn_data));
    try std.testing.expectEqual(rule != null, spawnNamesRule(entry.spawn_data));
    if (replaces) |id| try std.testing.expect(spawnReplaces(entry.spawn_data, id));
    try std.testing.expect(!spawnReplaces(entry.spawn_data, try std.mem.concat(arena, u8, &.{ replaces orelse "", "x" })));
    try expectSameName(name, try foldedName(arena, entry));
    try std.testing.expectEqual(@as(?bool, if (finish == null) null else owed), finishOwesFlag(entry.finish_data));
    try std.testing.expectEqual(if (owed) end else EndFacts{}, finishEndFacts(entry.finish_data));
    try expectSameFailure(failure, finishFailure(entry.finish_data));
    try std.testing.expect(!foldedClosed(entry));
    try std.testing.expect((try foldedClosedName(arena, entry)) == null);
    try std.testing.expectEqual(open or outcome != .lost, copyableAtFork(entry));
    const copy = try forkCopy(arena, entry);
    const copy_outcome: session_adapter.ChildOutcome = if (open) .cancelled else outcome orelse .cancelled;
    try std.testing.expectEqual(copy_outcome, copy.outcome);
    try expectSameFailure(if (copy_outcome == .failed) failure else null, finishFailure(copy.finish_data));
    if (childFromFolded(std.testing.allocator, entry)) |loaded| {
        var child = loaded;
        defer child.deinit(std.testing.allocator);
        try std.testing.expect(!open and outcome != null);
        try std.testing.expectEqual(owed, child.last_report_owed);
        try std.testing.expectEqual(if (owed) end else EndFacts{}, child.last_end);
        try expectSameFailure(failure, child.last_failure);
        try std.testing.expectEqual(rule orelse .final, child.report_rule);
        try expectSameName(name, child.agentName());
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidState => try std.testing.expect(open or outcome == null),
    }

    if (outcome == .interrupted or outcome == .lost) {
        var repaired = entry;
        repaired.open = false;
        repaired.finish_data = null;
        var child = try childFromFolded(std.testing.allocator, repaired);
        defer child.deinit(std.testing.allocator);
        try std.testing.expectEqual(rule != null, child.last_report_owed);
        try std.testing.expectEqual(if (rule != null) EndFacts{ .started_by = started_by } else EndFacts{}, child.last_end);
    }

    const kind: Kind = if (name) |text| .{ .persistent = .{ .agent = text, .instructions = &.{} } } else .one_off;
    const lines = try closeLines(arena, .{ .id = @constCast("c"), .kind = kind, .phase = .idle }, "w2");
    const closed: session_adapter.Child = .{
        .id = @constCast("c"),
        .work_id = @constCast("w2"),
        .open = false,
        .outcome = lines[1].finished.outcome,
        .spawn_data = @constCast(lines[0].spawned.data.?),
        .finish_data = @constCast(lines[1].finished.data.?),
        .seq = 2,
    };
    try std.testing.expect(foldedClosed(closed));
    try std.testing.expect(!copyableAtFork(closed));
    try expectSameName(name, try foldedClosedName(arena, closed));
    try expectSameName(name, try foldedName(arena, closed));
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy(closed.spawn_data));
    try std.testing.expect(!spawnNamesRule(closed.spawn_data));
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(closed.finish_data));
}

fn expectSameName(expected: ?[]const u8, found: ?[]const u8) !void {
    try std.testing.expectEqual(expected == null, found == null);
    if (expected) |text| try std.testing.expectEqualStrings(text, found.?);
}

fn expectSameFailure(expected: ?[]const u8, found: ?types.ModelFailureDiagnostic) !void {
    try std.testing.expectEqual(expected == null, found == null);
    if (expected) |text| try @import("fuzz_seed").expectEqualEscaped(text, found.?.view());
}

const fuzz_spawn_line = "{\"agent\":\"reviewer\",\"fingerprint\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"profile\":\"main\",\"report\":\"final\",\"by\":\"user\",\"purpose\":\"Review the diff\",\"replaces\":\"w1\",\"permission_mode\":\"auto\"}";

test "every saved child line's data reads without a crash on fuzzed bytes, and what each decoder reads fx writes back the same" {
    try std.testing.fuzz({}, fuzzChildData, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"failure\":\"start_failed: ReceiverRestarting\",\"report\":true,\"unrun\":2}",
            "{\"report\":true,\"by\":\"user\",\"cause\":\"user_stop\"}",
            "{\"report\":true,\"by\":\"child\",\"cause\":\"fx_quit\",\"unrun\":0}",
            "{\"failure\":\"model refused\",\"report\":false}",
            "{\"closed\":true}",
            "{\"by\":[\"user\"],\"cause\":7,\"unrun\":-1}",
            "{\"failure\":\"\\u0000\\n\\\"\",\"unrun\":18446744073709551616}",
            "not json",
        }) ++ @import("fuzz_seed").slicesThen(.{
            "{\"failure\":\"boom\",\"report\":true}",
            "{\"closed\":true}",
            "",
        }, &.{
            &.{ .{ .bytes = fuzz_spawn_line }, .{ .bytes = "w1" }, @import("fuzz_seed").value(bool, false), .{ .int = 1 } },
            &.{ .{ .bytes = fuzz_spawn_line }, .{ .bytes = "w2" }, @import("fuzz_seed").value(bool, true), .{ .int = 5 } },
            &.{ .{ .bytes = "{\"agent\":\"Bad Name\",\"fingerprint\":\"ab\",\"by\":7}" }, .{ .bytes = "" }, @import("fuzz_seed").value(bool, false), .{ .int = 4 } },
        }) ++ fuzz_child_fact_seeds ++ @import("fuzz_corpus").subagent_child_data.*),
    });
}

const fuzz_child_fact_seeds = seeds: {
    const seed = @import("fuzz_seed");
    const no_bytes = [_]seed.Read{ .{ .bytes = "" }, .{ .bytes = "" }, .{ .bytes = "" }, seed.value(bool, false), .{ .int = 0 } };
    break :seeds [_][]const u8{
        seed.encode(&(no_bytes ++ [_]seed.Read{ .{ .bytes = "reviewer" }, .{ .int = 1 }, .{ .int = 2 }, .{ .bytes = "w1" }, .{ .int = 1 }, seed.value(bool, true), seed.value(usize, 3), .{ .bytes = "boom" }, seed.value(bool, true), seed.value(bool, false), .{ .int = 1 } })),
        seed.encode(&(no_bytes ++ [_]seed.Read{ .{ .bytes = "" }, .{ .int = 3 }, .{ .int = 0 }, .{ .bytes = "" }, .{ .int = 3 }, seed.value(bool, false), .{ .bytes = "" }, seed.value(bool, false), seed.value(bool, false), .{ .int = 0 } })),
        seed.encode(&(no_bytes ++ [_]seed.Read{ .{ .bytes = "" }, .{ .int = 0 }, .{ .int = 1 }, .{ .bytes = "\x1d" }, .{ .int = 2 }, seed.value(bool, true), seed.value(usize, 0), .{ .bytes = "" }, seed.value(bool, true), seed.value(bool, false), .{ .int = 4 } })),
    };
};

test "every saved input of the subagent_child_data fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_child_data, fuzz_child_data_bytes);
}

test "every fact seed of the subagent_child_data fuzz target is read to its last byte" {
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzChildData, &fuzz_child_fact_seeds);
}

const Pad = enum {
    escaped_key,
    nesting,
};

fn padChildData(arena: Allocator, data: []const u8, pad: Pad, len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    switch (pad) {
        .escaped_key => {
            const key_bytes = len - data.len - "\"\\n\":0,".len;
            try out.appendSlice(arena, "\"\\n");
            try out.appendNTimes(arena, 'a', key_bytes);
            try out.appendSlice(arena, "\":0,");
        },
        .nesting => {
            const room = len - data.len - "\"x\":,".len;
            try out.appendSlice(arena, "\"x\":");
            try out.appendNTimes(arena, '[', room / 2);
            try out.appendNTimes(arena, ']', room / 2);
            try out.append(arena, ',');
            if (room % 2 == 1) try out.append(arena, ' ');
        },
    }
    try out.appendSlice(arena, data[1..]);
    std.debug.assert(out.items.len == len);
    return out.items;
}

test "each decoder of a child line reads its fact beside the longest unknown key or the deepest nesting that fits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const max = session_adapter.max_child_data_bytes;
    const finish = "{\"failure\":\"boom\",\"report\":true,\"by\":\"user\",\"cause\":\"user_stop\",\"unrun\":2}";
    const end: EndFacts = .{ .started_by = .user, .cause = .user_stop, .unrun_messages = 2 };
    for ([_]Pad{ .escaped_key, .nesting }) |pad| {
        const padded_finish = try padChildData(arena, finish, pad, max);
        const padded_spawn = try padChildData(arena, fuzz_spawn_line, pad, max);
        try std.testing.expectEqual(@as(?bool, true), finishOwesFlag(padded_finish));
        try std.testing.expectEqual(end, finishEndFacts(padded_finish));
        try expectSameFailure("boom", finishFailure(padded_finish));
        try std.testing.expectEqual(reports.StartedBy.user, spawnStartedBy(padded_spawn));
        try std.testing.expect(spawnNamesRule(padded_spawn));
        try std.testing.expect(spawnReplaces(padded_spawn, "w1"));
        const entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = padded_spawn, .finish_data = padded_finish, .seq = 1 };
        try expectSameName("reviewer", try foldedName(arena, entry));
        var child = try childFromFolded(std.testing.allocator, entry);
        defer child.deinit(std.testing.allocator);
        try std.testing.expect(child.last_report_owed);
        try std.testing.expectEqual(end, child.last_end);
        try expectSameFailure("boom", child.last_failure);
        var closed = entry;
        closed.outcome = .ok;
        closed.finish_data = try padChildData(arena, "{\"closed\":true}", pad, max);
        try std.testing.expect(foldedClosed(closed));
    }
}

test "a failure saved as the most byte values that fit reads whole for the child and its reports" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(arena, "{\"failure\":[1");
    for (1..2041) |_| try data.appendSlice(arena, ",1");
    try data.appendSlice(arena, "]}");
    try std.testing.expect(data.items.len <= session_adapter.max_child_data_bytes);
    const expected = types.ModelFailureDiagnostic.init(&(@as([2041]u8, @splat(1))));
    try expectSameFailure(expected.view(), finishFailure(data.items));
    const entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = @constCast(fuzz_spawn_line), .finish_data = data.items, .seq = 1 };
    var child = try childFromFolded(std.testing.allocator, entry);
    defer child.deinit(std.testing.allocator);
    try expectSameFailure(expected.view(), child.last_failure);
}

test "a work that crash repair closed owes its report for the child as for the parent's reports" {
    const lines = [_]struct { outcome: session_adapter.ChildOutcome, spawn: []const u8, owed: bool }{
        .{ .outcome = .interrupted, .spawn = fuzz_spawn_line, .owed = true },
        .{ .outcome = .lost, .spawn = fuzz_spawn_line, .owed = true },
        .{ .outcome = .ok, .spawn = fuzz_spawn_line, .owed = false },
        .{ .outcome = .interrupted, .spawn = "{\"agent\":\"reviewer\",\"fingerprint\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"by\":\"user\"}", .owed = false },
    };
    for (lines) |line| {
        const entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = line.outcome, .spawn_data = @constCast(line.spawn), .finish_data = null, .seq = 1 };
        var child = try childFromFolded(std.testing.allocator, entry);
        defer child.deinit(std.testing.allocator);
        var fold: reports.PendingFold = .{};
        defer fold.deinit(std.testing.allocator);
        try fold.step(std.testing.allocator, .{ .spawned = .{ .child = "c", .work_id = "w2", .data = line.spawn } });
        try fold.step(std.testing.allocator, .{ .finished = .{ .child = "c", .work_id = "w2", .outcome = line.outcome, .data = null } });
        try std.testing.expectEqual(line.owed, child.last_report_owed);
        try std.testing.expectEqual(@as(usize, @intFromBool(line.owed)), fold.pending.items.len);
        if (line.owed) {
            try std.testing.expectEqual(reports.StartedBy.user, child.last_end.started_by);
            try std.testing.expectEqual(child.last_end, fold.pending.items[0].end);
        }
    }
}

test "every reader of a child line refuses data longer than the session keeps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const too_long = session_adapter.max_child_data_bytes + 1;
    const finish = try padChildData(arena, "{\"failure\":\"boom\",\"report\":true,\"by\":\"user\",\"unrun\":2}", .escaped_key, too_long);
    const spawn = try padChildData(arena, fuzz_spawn_line, .escaped_key, too_long);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(finish));
    try std.testing.expectEqual(EndFacts{}, finishEndFacts(finish));
    try std.testing.expect(finishFailure(finish) == null);
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy(spawn));
    try std.testing.expect(!spawnNamesRule(spawn));
    try std.testing.expect(!spawnReplaces(spawn, "w1"));
    const closed = try padChildData(arena, "{\"closed\":true}", .escaped_key, too_long);
    try std.testing.expect(!foldedClosed(.{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .ok, .spawn_data = null, .finish_data = closed, .seq = 1 }));
    const fits = "{\"failure\":\"boom\",\"report\":true}";
    var entry: session_adapter.Child = .{ .id = @constCast("c"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = spawn, .finish_data = @constCast(fits), .seq = 1 };
    try std.testing.expectEqual(@as(?[]const u8, null), try foldedName(arena, entry));
    try std.testing.expectError(error.InvalidState, childFromFolded(std.testing.allocator, entry));
    entry.spawn_data = @constCast(fuzz_spawn_line);
    entry.finish_data = finish;
    try std.testing.expectError(error.InvalidState, childFromFolded(std.testing.allocator, entry));
}

test "a finish that owes a report saves who started its work and why it was cancelled" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const end: EndFacts = .{ .started_by = .user, .cause = .fx_quit };
    try std.testing.expectEqual(end, finishEndFacts((try finishData(arena, null, true, end)).?));
    try std.testing.expect((try finishData(arena, null, false, end)) == null);
    try std.testing.expectEqual(EndFacts{}, finishEndFacts((try finishData(arena, "boom", false, end)).?));
    try std.testing.expect(std.mem.find(u8, (try finishData(arena, null, true, .{})).?, "by") == null);
    try std.testing.expectEqual(EndFacts{}, finishEndFacts("{\"report\":true}"));
    try std.testing.expectEqual(EndFacts{}, finishEndFacts("{\"report\":true,\"by\":\"robot\",\"cause\":\"meteor\"}"));
    try std.testing.expectEqual(EndFacts{}, finishEndFacts(null));
}

test "a completed work the user closed keeps its cause through the session log" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const end: EndFacts = .{ .cause = .user_close };
    const back = finishEndFacts((try finishData(arena, null, true, end)).?);
    try std.testing.expectEqual(end, back);
    try std.testing.expectEqual(@as(?Cause, .user_close), back.cause);
}

test "a fork's copy of a child owes no report, keeps a failure, and ends open work as cancelled (D97)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spawn = @constCast("{\"agent\":\"helper\",\"fingerprint\":\"ab\",\"report\":\"final\"}");
    var entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = spawn,
        .finish_data = @constCast("{\"report\":true,\"by\":\"user\"}"),
        .seq = 9,
    };
    var copy = try forkCopy(arena, entry);
    try std.testing.expectEqualStrings("kid", copy.id);
    try std.testing.expectEqualStrings("w1", copy.work_id);
    try std.testing.expectEqual(session_adapter.ChildOutcome.ok, copy.outcome);
    try std.testing.expectEqualStrings(spawn, copy.spawn_data.?);
    try std.testing.expectEqualStrings("{\"report\":false}", copy.finish_data.?);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(copy.finish_data));

    entry.outcome = .failed;
    entry.finish_data = @constCast("{\"failure\":\"model refused\",\"report\":true}");
    copy = try forkCopy(arena, entry);
    try std.testing.expectEqualStrings("{\"failure\":\"model refused\",\"report\":false}", copy.finish_data.?);

    entry.outcome = .interrupted;
    entry.finish_data = null;
    copy = try forkCopy(arena, entry);
    try std.testing.expectEqual(session_adapter.ChildOutcome.interrupted, copy.outcome);
    try std.testing.expectEqual(@as(?bool, false), finishOwesFlag(copy.finish_data));

    entry.open = true;
    entry.outcome = null;
    copy = try forkCopy(arena, entry);
    try std.testing.expectEqual(session_adapter.ChildOutcome.cancelled, copy.outcome);
    try std.testing.expectEqualStrings("{\"report\":false}", copy.finish_data.?);
}

test "forkCopy returns OutOfMemory instead of dropping failure when finish_data parse runs out of memory" {
    const chunk64 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const long_failure = chunk64 ++ chunk64 ++ chunk64 ++ chunk64 ++ chunk64 ++
        chunk64 ++ chunk64 ++ chunk64 ++ chunk64 ++ chunk64;
    const entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = null,
        .finish_data = @constCast("{\"failure\":\"\\n" ++ long_failure ++ "\",\"report\":true}"),
        .seq = 9,
    };
    var buf: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    try std.testing.expectError(error.OutOfMemory, forkCopy(fba.allocator(), entry));
}

test "a fork's copy keeps the failure its source's reports read, beside a field this fx cannot read" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var entry: session_adapter.Child = .{ .id = @constCast("kid"), .work_id = @constCast("w1"), .open = false, .outcome = .failed, .spawn_data = null, .finish_data = null, .seq = 9 };
    for ([_][]const u8{
        "{\"failure\":\"boom\",\"unrun\":18446744073709551616}",
        "{\"failure\":\"boom\",\"by\":7,\"report\":true}",
        "{\"failure\":\"boom\",\"closed\":\"yes\"}",
    }) |data| {
        entry.finish_data = @constCast(data);
        try std.testing.expectEqualStrings("boom", finishFailure(entry.finish_data).?.view());
        const copy = try forkCopy(arena_state.allocator(), entry);
        try std.testing.expectEqualStrings("{\"failure\":\"boom\",\"report\":false}", copy.finish_data.?);
    }
}

test "forkCopy keeps empty FinishData for malformed finish_data JSON" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = null,
        .finish_data = @constCast("{not json"),
        .seq = 9,
    };
    const copy = try forkCopy(arena_state.allocator(), entry);
    try std.testing.expectEqualStrings("{\"report\":false}", copy.finish_data.?);
}

test "a fork offers every child but one closed for good (D97)" {
    var entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .cancelled,
        .spawn_data = null,
        .finish_data = null,
        .seq = 3,
    };
    try std.testing.expect(copyableAtFork(entry));
    entry.finish_data = @constCast("{\"closed\":true}");
    try std.testing.expect(!copyableAtFork(entry));
    entry.open = true;
    try std.testing.expect(copyableAtFork(entry));
    entry.open = false;
    entry.outcome = .lost;
    entry.finish_data = null;
    try std.testing.expect(!copyableAtFork(entry));
}

test "a spawn saves who started a work its parent didn't" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]reports.StartedBy{ .user, .child, .parent }) |by| {
        try std.testing.expectEqual(by, spawnStartedBy(try spawnData(arena, "reviewer", "ab", null, .final, by, null, null, null)));
    }
    try std.testing.expect(std.mem.find(u8, try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, null), "\"by\":\"") == null);
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy("{\"fingerprint\":\"ab\",\"report\":\"final\"}"));
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy("{\"by\":\"robot\"}"));
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy(null));
    try std.testing.expectEqual(reports.StartedBy.parent, spawnStartedBy("{\"by\":[117,115,101,114]}"));
    try std.testing.expectEqual(reports.StartedBy.parent, finishEndFacts("{\"by\":[117,115,101,114]}").started_by);
}

test "a spawn line saves a work's admission and what it continues, and a folded child keeps it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages = [_][]u8{ @constCast("fix the bug"), @constCast("then review") };
    const work: ActiveWork = .{
        .id = @constCast("work-2"),
        .message = @constCast("review"),
        .root_user_intent_context = @constCast("ship it"),
        .root_user_messages = &messages,
        .root_user_evidence_complete = true,
        .permission_mode = .ask,
        .created_at_ms = 1,
        .started_by = .user,
        .replaces = "work-1",
    };
    const line = try spawnData(arena, "reviewer", text_utils.repeat("ab", 32), null, .final, .user, null, null, work);
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, arena, line, .{});
    try std.testing.expectEqualStrings("work-1", spawn.replaces.?.text);
    try std.testing.expectEqualStrings("ask", spawn.permission_mode.?.text);
    try std.testing.expectEqualStrings("ship it", spawn.root_user_intent_context.?);
    try std.testing.expectEqual(@as(usize, 2), spawn.root_user_messages.?.len);
    try std.testing.expectEqualStrings("then review", spawn.root_user_messages.?[1]);
    try std.testing.expect(spawn.root_user_evidence_complete.?);

    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-2"),
        .open = false,
        .outcome = .cancelled,
        .spawn_data = @constCast(line),
        .finish_data = @constCast("{\"report\":true,\"by\":\"user\",\"cause\":\"fx_quit\"}"),
        .seq = 3,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    const admission = child.last_admission.?;
    try std.testing.expectEqual(reports.StartedBy.user, admission.started_by);
    try std.testing.expectEqual(types.PermissionMode.ask, admission.permission_mode);
    try std.testing.expectEqualStrings("ship it", admission.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 2), admission.root_user_messages.len);
    try std.testing.expectEqualStrings("fix the bug", admission.root_user_messages[0]);
    try std.testing.expect(admission.root_user_evidence_complete);
}

test "a spawn line fx writes with the user's words that are not UTF-8 folds back with the same words" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages = [_][]u8{ @constCast("caf\xc3"), @constCast("then review") };
    const work: ActiveWork = .{
        .id = @constCast("work-2"),
        .message = @constCast("review"),
        .root_user_intent_context = @constCast("ship \xff it"),
        .root_user_messages = &messages,
        .root_user_evidence_complete = true,
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    const line = try spawnData(arena, "reviewer", text_utils.repeat("ab", 32), null, .final, .parent, null, null, work);
    try std.testing.expect(std.mem.find(u8, line, "\"root_user_messages\":[[99,97,102,195],\"then review\"]") != null);
    try std.testing.expect(std.mem.find(u8, line, "\"root_user_intent_context\":[115,104,105,112,32,255,32,105,116]") != null);
    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-2"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(line),
        .finish_data = null,
        .seq = 2,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    const admission = child.last_admission.?;
    try std.testing.expectEqual(types.PermissionMode.ask, admission.permission_mode);
    try std.testing.expectEqualStrings("ship \xff it", admission.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 2), admission.root_user_messages.len);
    try std.testing.expectEqualStrings("caf\xc3", admission.root_user_messages[0]);
    try std.testing.expectEqualStrings("then review", admission.root_user_messages[1]);
    try std.testing.expect(admission.root_user_evidence_complete);
}

test "a spawn line from before the admission was saved parses with the new fields null" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const fingerprint = text_utils.repeat("ab", 32);
    const old_line = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":null,\"report\":\"final\",\"by\":\"user\"}";
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, arena_state.allocator(), old_line, .{});
    try std.testing.expect(spawn.replaces == null);
    try std.testing.expect(spawn.permission_mode == null);
    try std.testing.expect(spawn.root_user_intent_context == null);
    try std.testing.expect(spawn.root_user_messages == null);
    try std.testing.expect(spawn.root_user_evidence_complete == null);

    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(old_line),
        .finish_data = null,
        .seq = 1,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expect(child.last_admission == null);
}

test "a spawn line with a permission mode this fx does not know parses and folds with no admission" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const fingerprint = text_utils.repeat("ab", 32);
    const line = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":null,\"report\":\"final\",\"by\":\"user\",\"permission_mode\":\"some_future_mode\",\"root_user_evidence_complete\":true}";
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, arena_state.allocator(), line, .{});
    try std.testing.expectEqualStrings("some_future_mode", spawn.permission_mode.?.text);

    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(line),
        .finish_data = null,
        .seq = 1,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    try std.testing.expect(child.last_admission == null);
}

test "a spawn line that would not fit the session leaves out the root requests, then the admission, and keeps the profile" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools: [58][]const u8 = @splat("a_tool_name_long_enough_to_fill_the_block_0123");
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &tools };
    try std.testing.expect(started_with_mod.fits(try started_with_mod.encode(arena, started)));
    const fingerprint = text_utils.repeat("ab", 32);
    var requests = [_][]u8{ try arena.dupe(u8, "first request"), try arena.dupe(u8, "second request") };
    const long_context = try arena.alloc(u8, 1024);
    @memset(long_context, 'c');
    var work: ActiveWork = .{ .id = @constCast("work-2"), .message = @constCast("m"), .root_user_intent_context = long_context, .root_user_messages = &requests, .root_user_evidence_complete = true, .permission_mode = .ask, .created_at_ms = 1, .replaces = "work-1" };

    const bare = try spawnData(arena, "reviewer", fingerprint, "reviewer", .final, .parent, null, started, work);
    try std.testing.expect(bare.len <= session_adapter.max_child_data_bytes);
    const bare_spawn = try json_decode.parseFromSliceLeaky(SpawnData, arena, bare, .{ .ignore_unknown_fields = true });
    try std.testing.expect(std.mem.find(u8, bare, "\"" ++ started_with_mod.key ++ "\":") != null);
    try std.testing.expectEqualStrings("work-1", bare_spawn.replaces.?.text);
    try std.testing.expect(bare_spawn.permission_mode == null);
    try std.testing.expect(bare_spawn.root_user_intent_context == null);

    const long_requests = try arena.alloc(u8, 1200);
    @memset(long_requests, 'r');
    requests[1] = long_requests;
    work.root_user_intent_context = @constCast("ship it");
    const without_requests = try spawnData(arena, "reviewer", fingerprint, "reviewer", .final, .parent, null, started, work);
    try std.testing.expect(without_requests.len <= session_adapter.max_child_data_bytes);
    const cut = try json_decode.parseFromSliceLeaky(SpawnData, arena, without_requests, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("ask", cut.permission_mode.?.text);
    try std.testing.expectEqualStrings("ship it", cut.root_user_intent_context.?);
    try std.testing.expect(cut.root_user_messages == null);
    try std.testing.expect(!cut.root_user_evidence_complete.?);

    const whole = try json_decode.parseFromSliceLeaky(SpawnData, arena, try spawnData(arena, "reviewer", fingerprint, null, .final, .parent, null, null, work), .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(@as(usize, 2), whole.root_user_messages.?.len);
    try std.testing.expect(whole.root_user_evidence_complete.?);
}

test "a spawn line with more root requests than fx admits folds with no admission" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const requests: [domain.max_admission_items + 1][]const u8 = @splat("again");
    const line = try stringifyOmittingNulls(arena, .{
        .agent = "reviewer",
        .fingerprint = text_utils.repeat("ab", 32),
        .report = "final",
        .permission_mode = "ask",
        .root_user_messages = &requests,
    });
    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .cancelled,
        .spawn_data = @constCast(line),
        .finish_data = null,
        .seq = 1,
    };
    var child = try childFromFolded(alloc, folded);
    defer child.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    try std.testing.expect(child.last_admission == null);
}

test "a spawn line names the work it replaces, and only that work" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const work: ActiveWork = .{ .id = @constCast("work-2"), .message = @constCast("m"), .created_at_ms = 1, .replaces = "work-1" };
    const line = try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, work);
    try std.testing.expect(spawnReplaces(line, "work-1"));
    try std.testing.expect(!spawnReplaces(line, "work-2"));
    try std.testing.expect(!spawnReplaces(null, "work-1"));
    try std.testing.expect(!spawnReplaces("not json", "work-1"));
}

test "a spawn line names the work it replaces when the work's id is text JSON escapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint: [64]u8 = @splat('0');
    const quotes: [1900]u8 = @splat('"');
    for ([_][]const u8{ "\x1d", "a\"b\\c", &quotes }) |id| {
        const work: ActiveWork = .{ .id = @constCast("w"), .message = @constCast(""), .created_at_ms = 0, .replaces = id };
        const line = try spawnData(arena, "reviewer", &fingerprint, "main", .final, .user, null, null, work);
        try std.testing.expect(line.len <= session_adapter.max_child_data_bytes);
        try std.testing.expect(spawnReplaces(line, id));
        try std.testing.expect(!spawnReplaces(line, "w"));
    }
}

test "a work without the admission fields writes its spawn line as before" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, null);
    try std.testing.expectEqualStrings("{\"agent\":\"reviewer\",\"fingerprint\":\"ab\",\"profile\":null,\"report\":\"final\",\"by\":null,\"purpose\":null}", plain);

    const bare: ActiveWork = .{ .id = @constCast("work-1"), .message = @constCast("review"), .created_at_ms = 1 };
    const line = try spawnData(arena, "reviewer", "ab", null, .final, .parent, null, null, bare);
    try std.testing.expect(std.mem.find(u8, line, "\"permission_mode\":\"yolo\"") != null);
    try std.testing.expect(std.mem.find(u8, line, "\"root_user_evidence_complete\":false") != null);
    for ([_][]const u8{ "replaces", "root_user_intent_context", "root_user_messages" }) |key| {
        try std.testing.expect(std.mem.find(u8, line, key) == null);
    }
}

fn savedStartedWith(alloc: Allocator, scratch: Allocator, entry: session_adapter.Child, profile: ?[]const u8) !?started_with_mod.StartedWith {
    const spawn = entry.spawn_data orelse return null;
    switch (try started_with_mod.read(scratch, spawn)) {
        .none => return null,
        .invalid => {
            debug_trace.logf("subagent", "saved profile ignored child={s} profile={s} reason=unreadable", .{ entry.id, profile orelse "" });
            return null;
        },
        .started => |started| {
            if (profile == null) {
                debug_trace.logf("subagent", "saved profile ignored child={s} reason=no_profile_named", .{entry.id});
                return null;
            }
            return try started_with_mod.dupe(alloc, started);
        },
    }
}

pub const Unread = struct {
    id: []u8,
    agent: ?[]u8,

    pub fn deinit(self: Unread, alloc: Allocator) void {
        alloc.free(self.id);
        if (self.agent) |name| alloc.free(name);
    }
};

pub fn freeUnread(alloc: Allocator, unread: []const Unread) void {
    for (unread) |child| child.deinit(alloc);
    alloc.free(unread);
}

fn registryFromChildren(alloc: Allocator, parent_id: []const u8, folded: []const session_adapter.Child, unread: *std.ArrayList(Unread)) !Registry {
    var registry = try Registry.init(alloc, parent_id);
    errdefer registry.deinit(alloc);
    var open: usize = 0;
    var generation: u64 = 0;
    for (folded) |entry| {
        if (!foldedClosed(entry)) open += 1;
        generation = @max(generation, entry.seq);
    }
    registry.generation = generation;
    if (open == 0) return registry;
    var children: std.ArrayList(Child) = try .initCapacity(alloc, @min(open, max_children));
    errdefer {
        for (children.items) |*child| child.deinit(alloc);
        children.deinit(alloc);
    }
    for (folded) |entry| {
        if (foldedClosed(entry)) continue;
        if (entry.open) return error.InvalidState;
        var child = childFromFolded(alloc, entry) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try leaveOut(alloc, unread, entry, err);
                continue;
            },
        };
        if (children.items.len == max_children) {
            child.deinit(alloc);
            return error.StateTooLarge;
        }
        children.appendAssumeCapacity(child);
    }
    registry.children = try children.toOwnedSlice(alloc);
    return registry;
}

fn leaveOut(alloc: Allocator, unread: *std.ArrayList(Unread), entry: session_adapter.Child, err: anyerror) Allocator.Error!void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const name = try foldedName(scratch.allocator(), entry);
    debug_trace.logf("subagent", "child left out child={s} agent={s} work_id={s} err={s}: its saved lines are not what fx writes", .{ entry.id, name orelse "", entry.work_id, @errorName(err) });
    try unread.ensureUnusedCapacity(alloc, 1);
    const id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(id);
    const agent = if (name) |text| try alloc.dupe(u8, text) else null;
    unread.appendAssumeCapacity(.{ .id = id, .agent = agent });
}

fn childFromFolded(alloc: Allocator, entry: session_adapter.Child) !Child {
    if (entry.open) return error.InvalidState;
    const outcome = entry.outcome orelse return error.InvalidState;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const spawn_bytes = entry.spawn_data orelse return error.InvalidState;
    if (!childDataFits(spawn_bytes)) return error.InvalidState;
    const spawn = json_decode.parseFromSliceLeaky(SpawnData, sa, spawn_bytes, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidState,
    };
    var finish_buf: ChildDataBuffer = undefined;
    const finish = if (entry.finish_data) |raw|
        parseChildData(FinishData, .string_or_bytes, &finish_buf, raw) orelse return error.InvalidState
    else
        FinishData{};
    const last_outcome = fxOutcome(outcome);
    if (finish.failure != null and last_outcome != .failed) return error.InvalidState;
    const started_by: ?reports.StartedBy = if (spawnNamesRule(entry.spawn_data)) spawnStartedBy(entry.spawn_data) else null;
    const owed = finishOwed(entry.finish_data, outcome, started_by);
    const fingerprint = try parseFingerprint(spawn.fingerprint.text);

    const id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(id);
    const work_id = try alloc.dupe(u8, entry.work_id);
    errdefer alloc.free(work_id);
    var kind: Kind = .one_off;
    if (spawn.agent) |agent| {
        if (!domain.validAgentName(agent.text)) return error.InvalidState;
        kind = .{ .persistent = .{ .agent = try alloc.dupe(u8, agent.text), .instructions = &.{} } };
    }
    errdefer switch (kind) {
        .one_off => {},
        .persistent => |*persistent| persistent.deinit(alloc),
    };
    if (textOf(spawn.profile)) |name| if (!profiles.validName(name)) return error.InvalidState;
    const profile = if (textOf(spawn.profile)) |name| try alloc.dupe(u8, name) else null;
    errdefer if (profile) |name| alloc.free(name);
    const purpose = if (spawn.purpose) |text| if (savedPurpose(text)) try alloc.dupe(u8, text) else null else null;
    errdefer if (purpose) |text| alloc.free(text);
    const started_with = try savedStartedWith(alloc, sa, entry, profile);
    errdefer if (started_with) |started| started_with_mod.free(alloc, started);
    const last_admission = try savedAdmission(alloc, entry.id, spawn);
    errdefer if (last_admission) |*admission| admission.deinit(alloc);
    return .{
        .id = id,
        .kind = kind,
        .profile = profile,
        .started_with = started_with,
        .purpose = purpose,
        .last_admission = last_admission,
        .phase = switch (last_outcome) {
            .interrupted, .lost => .interrupted,
            .completed, .failed, .cancelled => switch (kind) {
                .one_off => .finished,
                .persistent => .idle,
            },
        },
        .work_generation = entry.seq,
        .last_work_id = work_id,
        .last_request_fingerprint = fingerprint,
        .last_outcome = last_outcome,
        .last_failure = finishFailure(entry.finish_data),
        .last_report_owed = owed.owed,
        .last_end = if (owed.owed) owed.end else .{},
        .report_rule = if (textOf(spawn.report)) |name| std.meta.stringToEnum(reports.Rule, name) orelse .final else .final,
    };
}

fn savedAdmission(alloc: Allocator, child_id: []const u8, spawn: SpawnData) !?Admission {
    const mode_name = textOf(spawn.permission_mode) orelse return null;
    const permission_mode = std.meta.stringToEnum(types.PermissionMode, mode_name) orelse {
        debug_trace.logf("subagent", "saved permission mode unknown child={s}", .{child_id});
        return null;
    };
    const messages = spawn.root_user_messages orelse &.{};
    if (messages.len > domain.max_admission_items) {
        debug_trace.logf("subagent", "saved admission left out child={s} root_requests={d} limit={d}", .{ child_id, messages.len, domain.max_admission_items });
        return null;
    }
    const context = try alloc.dupe(u8, spawn.root_user_intent_context orelse "");
    errdefer alloc.free(context);
    const copies = try alloc.alloc([]u8, messages.len);
    var built: usize = 0;
    errdefer {
        for (copies[0..built]) |message| alloc.free(message);
        alloc.free(copies);
    }
    for (messages) |message| {
        copies[built] = try alloc.dupe(u8, message);
        built += 1;
    }
    return .{
        .started_by = endFactsOf(textOf(spawn.by), null).started_by,
        .permission_mode = permission_mode,
        .root_user_intent_context = context,
        .root_user_messages = copies,
        .root_user_evidence_complete = spawn.root_user_evidence_complete orelse false,
    };
}

fn planLines(arena: Allocator, old: Registry, next: Registry) ![]session_adapter.ChildLine {
    var lines: std.ArrayList(session_adapter.ChildLine) = .empty;
    for (old.children) |before| {
        if (findChild(next, before.id) == null) return error.InvalidState;
    }
    for (next.children) |after| {
        const before_work: ?[]const u8 = if (findChild(old, after.id)) |before| activeId(before) else null;
        const after_work = activeId(after);
        if (before_work) |work_id| {
            if (after_work == null or !std.mem.eql(u8, after_work.?, work_id)) {
                const last = after.last_work_id orelse return error.InvalidState;
                if (!std.mem.eql(u8, last, work_id)) return error.InvalidState;
                const outcome = try v2Outcome(after.last_outcome orelse return error.InvalidState);
                try lines.append(arena, .{ .finished = .{
                    .child = after.id,
                    .work_id = work_id,
                    .outcome = outcome,
                    .data = try finishLineData(arena, outcome, if (after.last_failure) |failure| failure.view() else null, after.last_report_owed, after.last_end),
                } });
            }
        }
        if (after_work) |work_id| {
            if (before_work == null or !std.mem.eql(u8, before_work.?, work_id)) {
                const fingerprint = std.fmt.bytesToHex(after.active.?.request_fingerprint, .lower);
                try lines.append(arena, .{ .spawned = .{
                    .child = after.id,
                    .work_id = work_id,
                    .data = try spawnData(arena, after.agentName(), &fingerprint, after.profile, after.report_rule, after.active.?.started_by, after.purpose, after.started_with, after.active),
                } });
            }
        }
    }
    return lines.toOwnedSlice(arena);
}

pub fn v1ImportLines(arena: Allocator, registry: Registry, has_log: []const bool) ![]session_adapter.ChildLine {
    std.debug.assert(has_log.len == registry.children.len);
    var lines: std.ArrayList(session_adapter.ChildLine) = .empty;
    for (registry.children, has_log) |child, logged| {
        const work_id = if (child.active) |active| active.id else child.last_work_id orelse {
            debug_trace.logf("convert", "action=ChildWithoutWork session={s} child={s}", .{ registry.parent_id, child.id });
            continue;
        };
        const fingerprint_bytes = if (child.active) |active| active.request_fingerprint else child.last_request_fingerprint orelse @as([32]u8, @splat(0));
        const fingerprint = try arena.dupe(u8, &std.fmt.bytesToHex(fingerprint_bytes, .lower));
        const outcome: session_adapter.ChildOutcome = if (!logged) .lost else if (child.active != null) .interrupted else switch (child.last_outcome orelse .interrupted) {
            .completed => .ok,
            .failed => .failed,
            .cancelled => .cancelled,
            .interrupted, .lost => .interrupted,
        };
        const failure = if (outcome == .failed) if (child.last_failure) |value| value.view() else null else null;
        try lines.append(arena, .{ .spawned = .{
            .child = child.id,
            .work_id = work_id,
            .data = try spawnData(arena, child.agentName(), fingerprint, null, null, .parent, null, null, null),
        } });
        try lines.append(arena, .{ .finished = .{
            .child = child.id,
            .work_id = work_id,
            .outcome = outcome,
            .data = try finishData(arena, failure, false, .{}),
        } });
    }
    return lines.toOwnedSlice(arena);
}

fn findChild(registry: Registry, child_id: []const u8) ?Child {
    for (registry.children) |child| {
        if (std.mem.eql(u8, child.id, child_id)) return child;
    }
    return null;
}

fn activeId(child: Child) ?[]const u8 {
    return if (child.active) |active| active.id else null;
}

fn stringifyAlloc(arena: Allocator, value: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    text_utils.writeJsonCompact(value, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

pub fn fxOutcome(outcome: session_adapter.ChildOutcome) Outcome {
    return switch (outcome) {
        .ok => .completed,
        .failed => .failed,
        .cancelled => .cancelled,
        .interrupted => .interrupted,
        .lost => .lost,
    };
}

fn v2Outcome(outcome: Outcome) !session_adapter.ChildOutcome {
    return switch (outcome) {
        .completed => .ok,
        .failed => .failed,
        .cancelled => .cancelled,
        .interrupted => .interrupted,
        .lost => error.InvalidState,
    };
}

pub fn isDiscoveredManagedChildSession(
    sessions: session_store.Store,
    alloc: Allocator,
    session_id: []const u8,
    subagent_child: ?bool,
) !bool {
    if (subagent_child == true) return true;
    var capability = sessions.openListedSubagentControlReadOnly(alloc, session_id) catch |err| switch (err) {
        error.SessionNotFound => return false,
        else => return err,
    };
    defer if (capability) |*value| value.deinit();
    if (capability) |*value| {
        if (try capabilityHasManagedChildMarker(alloc, value)) return true;
    }
    if (subagent_child) |identity| return identity;
    return sessions.loadListedLegacyChildIdentity(alloc, session_id) catch |err| switch (err) {
        error.SessionNotFound, error.FileNotFound => false,
        else => return err,
    };
}

pub fn capabilityHasManagedChildMarker(
    alloc: Allocator,
    capability: *session_child_store.SessionChildCapability,
) !bool {
    var owner = capability.openFileReadOnly(
        alloc,
        .subagent_control,
        owner_marker_file,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (owner) |*file| {
        file.deinit();
        return true;
    }

    var legacy = capability.openFileReadOnly(
        alloc,
        .subagent_control,
        legacy_control_file,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (legacy) |*file| {
        defer file.deinit();
        const bytes = try file.readToEnd(alloc, max_state_bytes);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidState;
        if (parsed.value.object.get("parent_id")) |parent| {
            if (parent == .string) return true;
        }
    }
    return false;
}

pub fn parseRegistry(alloc: Allocator, bytes: []const u8, parent_id: []const u8) !Registry {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const root = try object(parsed.value);
    try exactFields(root, &.{ "schema_version", "parent_id", "generation", "children" });
    const version = try unsigned(root, "schema_version");
    if (version != 1 and version != schema_version) return error.UnsupportedSchema;
    const stored_parent = try string(root, "parent_id");
    if (!std.mem.eql(u8, stored_parent, parent_id)) return error.InvalidParentId;
    const values = root.get("children") orelse return error.InvalidState;
    if (values != .array or values.array.items.len > max_children) return error.InvalidState;
    var registry = try Registry.init(alloc, parent_id);
    errdefer registry.deinit(alloc);
    registry.generation = try unsigned(root, "generation");
    const children = try alloc.alloc(Child, values.array.items.len);
    var built: usize = 0;
    var children_owned = true;
    errdefer if (children_owned) {
        for (children[0..built]) |*child| child.deinit(alloc);
        alloc.free(children);
    };
    for (values.array.items) |value| {
        children[built] = try parseChild(alloc, value, version);
        built += 1;
    }
    registry.children = children;
    children_owned = false;
    try validateRegistry(registry);
    return registry;
}

fn parseChild(alloc: Allocator, value: std.json.Value, version: u64) !Child {
    const source = try object(value);
    const fields = [_][]const u8{ "id", "kind", "persistent", "phase", "work_generation", "active", "last_work_id", "last_request_fingerprint", "last_outcome", "last_failure" };
    try exactFields(source, fields[0..if (version == 1) fields.len - 1 else fields.len]);
    const failure: ?types.ModelFailureDiagnostic = if (version == schema_version) blk: {
        const raw = (try optionalString(source, "last_failure")) orelse break :blk null;
        if (raw.len == 0 or raw.len > types.ModelFailureDiagnostic.max_bytes or
            !text_utils.isTerminalSafe(raw)) return error.InvalidState;
        break :blk types.ModelFailureDiagnostic.init(raw);
    } else null;
    const id_value = try string(source, "id");
    domain.validateId(id_value) catch return error.InvalidState;
    const kind_name = try string(source, "kind");
    const phase = std.meta.stringToEnum(Phase, try string(source, "phase")) orelse return error.InvalidState;
    const persistent_value = source.get("persistent") orelse return error.InvalidState;
    var kind = if (std.mem.eql(u8, kind_name, "one_off")) blk: {
        if (persistent_value != .null) return error.InvalidState;
        break :blk Kind.one_off;
    } else if (std.mem.eql(u8, kind_name, "persistent"))
        Kind{ .persistent = try parsePersistent(alloc, persistent_value) }
    else
        return error.InvalidState;
    errdefer switch (kind) {
        .one_off => {},
        .persistent => |*persistent| persistent.deinit(alloc),
    };
    var active = if (source.get("active")) |active_value|
        if (active_value == .null) null else try parseActive(alloc, active_value)
    else
        return error.InvalidState;
    errdefer if (active) |*item| item.deinit(alloc);
    return .{
        .id = try alloc.dupe(u8, id_value),
        .kind = kind,
        .phase = phase,
        .work_generation = try unsigned(source, "work_generation"),
        .active = active,
        .last_work_id = try optionalStringAlloc(alloc, source, "last_work_id"),
        .last_request_fingerprint = if (try optionalString(source, "last_request_fingerprint")) |raw|
            try parseFingerprint(raw)
        else
            null,
        .last_outcome = if (try optionalString(source, "last_outcome")) |raw|
            std.meta.stringToEnum(Outcome, raw) orelse return error.InvalidState
        else
            null,
        .last_failure = failure,
    };
}

fn parsePersistent(alloc: Allocator, value: std.json.Value) !PersistentIdentity {
    const source = try object(value);
    try exactFields(source, &.{ "agent", "instructions" });
    const agent = try string(source, "agent");
    if (!domain.validAgentName(agent)) return error.InvalidState;
    const instructions = try string(source, "instructions");
    if (!domain.validInstructions(instructions)) return error.InvalidState;
    const owned_agent = try alloc.dupe(u8, agent);
    errdefer alloc.free(owned_agent);
    const owned_instructions: []u8 = if (instructions.len == 0)
        &.{}
    else
        try alloc.dupe(u8, instructions);
    return .{
        .agent = owned_agent,
        .instructions = owned_instructions,
    };
}

fn parseActive(alloc: Allocator, value: std.json.Value) !ActiveWork {
    const source = try object(value);
    try exactFields(source, &.{ "id", "request_fingerprint", "message", "root_user_intent_context", "root_user_messages", "root_user_evidence_complete", "permission_mode", "created_at_ms" });
    const messages_value = source.get("root_user_messages") orelse return error.InvalidState;
    if (messages_value != .array or messages_value.array.items.len > domain.max_admission_items) return error.InvalidState;
    const messages = try alloc.alloc([]u8, messages_value.array.items.len);
    var built: usize = 0;
    errdefer {
        for (messages[0..built]) |message| alloc.free(message);
        alloc.free(messages);
    }
    for (messages_value.array.items) |message| {
        if (message != .string) return error.InvalidState;
        messages[built] = try alloc.dupe(u8, message.string);
        built += 1;
    }
    const evidence = source.get("root_user_evidence_complete") orelse return error.InvalidState;
    if (evidence != .bool) return error.InvalidState;
    const created = source.get("created_at_ms") orelse return error.InvalidState;
    if (created != .integer) return error.InvalidState;
    return .{
        .id = try alloc.dupe(u8, try string(source, "id")),
        .request_fingerprint = try parseFingerprint(try string(source, "request_fingerprint")),
        .message = try alloc.dupe(u8, try string(source, "message")),
        .root_user_intent_context = try alloc.dupe(u8, try string(source, "root_user_intent_context")),
        .root_user_messages = messages,
        .root_user_evidence_complete = evidence.bool,
        .permission_mode = std.meta.stringToEnum(
            types.PermissionMode,
            try string(source, "permission_mode"),
        ) orelse return error.InvalidState,
        .created_at_ms = created.integer,
    };
}

fn validateRegistry(registry: Registry) !void {
    for (registry.children, 0..) |child, index| {
        switch (child.kind) {
            .one_off => {},
            .persistent => |persistent| {
                if (!domain.validAgentName(persistent.agent) or
                    !domain.validInstructions(persistent.instructions))
                {
                    return error.InvalidState;
                }
            },
        }
        if ((child.phase == .running or child.phase == .awaiting_approval) != (child.active != null)) return error.InvalidState;
        if (child.last_failure) |*failure| {
            if (child.last_outcome != .failed or child.last_work_id == null or
                failure.view().len == 0 or !text_utils.isTerminalSafe(failure.view())) return error.InvalidState;
        }
        for (registry.children[0..index]) |prior| {
            if (std.mem.eql(u8, prior.id, child.id)) return error.InvalidState;
            if (child.agentName()) |agent| {
                if (prior.agentName()) |prior_agent| {
                    if (std.mem.eql(u8, prior_agent, agent)) return error.InvalidState;
                }
            }
        }
    }
}

fn object(value: std.json.Value) !std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidState;
}

fn exactFields(source: std.json.ObjectMap, allowed: []const []const u8) !void {
    var iterator = source.iterator();
    while (iterator.next()) |entry| {
        for (allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) break;
        } else return error.InvalidState;
    }
    if (source.count() != allowed.len) return error.InvalidState;
}

fn string(source: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return if (value == .string) value.string else error.InvalidState;
}

fn optionalString(source: std.json.ObjectMap, name: []const u8) !?[]const u8 {
    const value = source.get(name) orelse return error.InvalidState;
    return switch (value) {
        .null => null,
        .string => value.string,
        else => error.InvalidState,
    };
}

fn optionalStringAlloc(alloc: Allocator, source: std.json.ObjectMap, name: []const u8) !?[]u8 {
    return if (try optionalString(source, name)) |value| try alloc.dupe(u8, value) else null;
}

fn unsigned(source: std.json.ObjectMap, name: []const u8) !u64 {
    const value = source.get(name) orelse return error.InvalidState;
    if (value != .integer or value.integer < 0) return error.InvalidState;
    return @intCast(value.integer);
}

fn parseFingerprint(raw: []const u8) ![32]u8 {
    if (raw.len != 64) return error.InvalidState;
    var result: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, raw) catch return error.InvalidState;
    return result;
}

fn cloneStrings(alloc: Allocator, source: []const []u8) ![][]u8 {
    const result = try alloc.alloc([]u8, source.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |value| alloc.free(value);
        alloc.free(result);
    }
    for (source) |value| {
        result[built] = try alloc.dupe(u8, value);
        built += 1;
    }
    return result;
}

fn freeStrings(alloc: Allocator, values: [][]u8) void {
    for (values) |value| alloc.free(value);
    if (values.len > 0) alloc.free(values);
}

test "subagent failure state is replaced only by matching work" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const child_id = "01J00000000000000000000001";
    var registry = try Registry.init(alloc, parent_id);
    defer registry.deinit(alloc);
    var active = ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "review"),
        .created_at_ms = 1,
    };
    defer active.deinit(alloc);
    try registry.appendPersistent(alloc, child_id, "reviewer", "", active);
    const failure = types.ModelFailureDiagnostic.init("agent_turn_failed: SessionCommitFailed");
    try std.testing.expectError(error.StaleWork, registry.finish(alloc, child_id, "other", .failed, failure));
    try registry.finish(alloc, child_id, "work-1", .failed, failure);
    try std.testing.expectEqualStrings(failure.view(), registry.children[0].last_failure.?.view());

    alloc.free(active.id);
    active.id = try alloc.dupe(u8, "work-2");
    _ = try registry.startPersistentWork(alloc, "reviewer", null, active);
    try std.testing.expectError(error.StaleWork, registry.finish(alloc, child_id, "work-1", .failed, failure));
    try registry.finish(alloc, child_id, "work-2", .completed, null);
    try std.testing.expect(registry.children[0].last_failure == null);
    registry.children[0].last_failure = failure;
    try std.testing.expectError(error.InvalidState, validateRegistry(registry));
}

test "subagent failure codec reads historical absence and rejects invalid detail" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const legacy =
        \\{"schema_version":1,"parent_id":"01J00000000000000000000000","generation":1,"children":[{"id":"01J00000000000000000000001","kind":"one_off","persistent":null,"phase":"finished","work_generation":1,"active":null,"last_work_id":"work-1","last_request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","last_outcome":"failed"}]}
    ;
    var restored = try parseRegistry(alloc, legacy, parent_id);
    defer restored.deinit(alloc);
    try std.testing.expect(restored.children[0].last_failure == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, legacy, .{});
    defer parsed.deinit();
    const record = &parsed.value.object.getPtr("children").?.array.items[0];
    const bad_values = [_]std.json.Value{
        .{ .string = text_utils.repeat("x", types.ModelFailureDiagnostic.max_bytes + 1) },
        .{ .string = "unsafe\x1b[31m" },
        .{ .integer = 7 },
    };
    for (bad_values) |bad| {
        try record.object.put(parsed.arena.allocator(), "last_failure", bad);
        const invalid = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
        defer alloc.free(invalid);
        try std.testing.expectError(error.InvalidState, parseRegistry(alloc, invalid, parent_id));
    }
    parsed.value.object.getPtr("schema_version").?.* = .{ .integer = 99 };
    const future = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
    defer alloc.free(future);
    try std.testing.expectError(error.UnsupportedSchema, parseRegistry(alloc, future, parent_id));
}

test "a registry v1 wrote decodes a child's active work and its last failure" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const saved =
        \\{"schema_version":2,"parent_id":"01J00000000000000000000000","generation":3,"children":[
        \\{"id":"01J00000000000000000000001","kind":"persistent","persistent":{"agent":"reviewer","instructions":"Review carefully."},"phase":"running","work_generation":2,"active":{"id":"work-2","request_fingerprint":"0707070707070707070707070707070707070707070707070707070707070707","message":"review this","root_user_intent_context":"ship it","root_user_messages":["fix the bug","then review"],"root_user_evidence_complete":false,"permission_mode":"auto","created_at_ms":1700000000000},"last_work_id":null,"last_request_fingerprint":null,"last_outcome":null,"last_failure":null},
        \\{"id":"01J00000000000000000000002","kind":"one_off","persistent":null,"phase":"finished","work_generation":1,"active":null,"last_work_id":"work-1","last_request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","last_outcome":"failed","last_failure":"agent_turn_failed: the provider closed the stream"}]}
    ;
    var registry = try parseRegistry(alloc, saved, parent_id);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 3), registry.generation);
    try std.testing.expectEqual(@as(usize, 2), registry.children.len);

    const running = registry.children[0];
    try std.testing.expectEqual(Phase.running, running.phase);
    try std.testing.expectEqualStrings("reviewer", running.kind.persistent.agent);
    try std.testing.expectEqualStrings("Review carefully.", running.kind.persistent.instructions);
    const active = running.active.?;
    try std.testing.expectEqualStrings("work-2", active.id);
    try std.testing.expectEqual(@as([32]u8, @splat(7)), active.request_fingerprint);
    try std.testing.expectEqualStrings("review this", active.message);
    try std.testing.expectEqualStrings("ship it", active.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 2), active.root_user_messages.len);
    try std.testing.expectEqualStrings("then review", active.root_user_messages[1]);
    try std.testing.expect(!active.root_user_evidence_complete);
    try std.testing.expectEqual(types.PermissionMode.auto, active.permission_mode);
    try std.testing.expectEqual(@as(i64, 1700000000000), active.created_at_ms);
    try std.testing.expect(running.last_failure == null);

    const failed = registry.children[1];
    try std.testing.expect(failed.kind == .one_off);
    try std.testing.expect(failed.active == null);
    try std.testing.expectEqualStrings("work-1", failed.last_work_id.?);
    try std.testing.expectEqual(Outcome.failed, failed.last_outcome.?);
    try std.testing.expectEqualStrings("agent_turn_failed: the provider closed the stream", failed.last_failure.?.view());
}

test "interrupted active work clears ownership" {
    const alloc = std.testing.allocator;
    var registry = try Registry.init(alloc, "01J00000000000000000000000");
    defer registry.deinit(alloc);
    var active = ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .request_fingerprint = @as([32]u8, @splat(7)),
        .message = try alloc.dupe(u8, "review this"),
        .created_at_ms = 1,
    };
    defer active.deinit(alloc);
    try registry.appendPersistent(
        alloc,
        "01J00000000000000000000001",
        "reviewer",
        "Review carefully.",
        active,
    );

    registry.interruptActive(alloc);

    const child = registry.children[0];
    try std.testing.expectEqual(Phase.interrupted, child.phase);
    try std.testing.expect(child.active == null);
    try std.testing.expectEqualStrings("work-1", child.last_work_id.?);
    try std.testing.expectEqual(@as([32]u8, @splat(7)), child.last_request_fingerprint.?);
    try std.testing.expectEqual(Outcome.interrupted, child.last_outcome.?);
}

test "invalid registry state returns an error without duplicate cleanup" {
    const alloc = std.testing.allocator;
    const invalid =
        \\{"schema_version":1,"parent_id":"01J00000000000000000000000","generation":1,"children":[{"id":"01J00000000000000000000001","kind":"persistent","persistent":{"agent":"reviewer","instructions":""},"phase":"interrupted","work_generation":1,"active":{"id":"work-1","request_fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","message":"review","root_user_intent_context":"","root_user_messages":[],"root_user_evidence_complete":true,"permission_mode":"auto","created_at_ms":1},"last_work_id":null,"last_request_fingerprint":null,"last_outcome":null}]}
    ;
    try std.testing.expectError(
        error.InvalidState,
        parseRegistry(alloc, invalid, "01J00000000000000000000000"),
    );
}

test "persistent state derives create continue busy and terminal transitions" {
    const alloc = std.testing.allocator;
    var registry = try Registry.init(alloc, "01J00000000000000000000000");
    defer registry.deinit(alloc);
    var first = ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "first"),
        .created_at_ms = 1,
    };
    defer first.deinit(alloc);
    try registry.appendPersistent(
        alloc,
        "01J00000000000000000000001",
        "reviewer",
        "Review carefully.",
        first,
    );
    try std.testing.expectError(
        error.ChildBusy,
        registry.startPersistentWork(
            alloc,
            "reviewer",
            "Must not replace while busy.",
            first,
        ),
    );
    try std.testing.expectEqualStrings(
        "Review carefully.",
        registry.children[0].instructions(),
    );
    try registry.finish(alloc, registry.children[0].id, "work-1", .completed, null);
    var second = ActiveWork{
        .id = try alloc.dupe(u8, "work-2"),
        .message = try alloc.dupe(u8, "second"),
        .created_at_ms = 2,
    };
    defer second.deinit(alloc);
    const child = try registry.startPersistentWork(alloc, "reviewer", null, second);
    try std.testing.expectEqual(Phase.running, child.phase);
    try std.testing.expectEqual(@as(u64, 2), child.work_generation);
    try std.testing.expectEqualStrings("Review carefully.", child.instructions());
    try registry.finish(alloc, child.id, "work-2", .completed, null);
    var third = ActiveWork{
        .id = try alloc.dupe(u8, "work-3"),
        .message = try alloc.dupe(u8, "third"),
        .created_at_ms = 3,
    };
    defer third.deinit(alloc);
    const replaced = try registry.startPersistentWork(
        alloc,
        "reviewer",
        "Audit security only.",
        third,
    );
    try std.testing.expectEqualStrings(
        "Audit security only.",
        replaced.instructions(),
    );
}

fn testWork(alloc: Allocator, id: []const u8, fingerprint_byte: u8) !ActiveWork {
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    return .{
        .id = owned_id,
        .message = try alloc.dupe(u8, "do the work"),
        .request_fingerprint = @as([32]u8, @splat(fingerprint_byte)),
        .created_at_ms = 1,
    };
}

fn advance(alloc: Allocator, old: *Registry, next: Registry) void {
    old.deinit(alloc);
    old.* = next;
}

test "a v2 registry change writes only the child lines it implies (D22)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parent_id = "01J00000000000000000000000";
    const one_off = "01J00000000000000000000001";
    const named = "01J00000000000000000000002";
    var old = try Registry.init(alloc, parent_id);
    defer old.deinit(alloc);

    var next = try old.clone(alloc);
    var first = try testWork(alloc, "work-1", 0xab);
    defer first.deinit(alloc);
    try next.appendOneOff(alloc, one_off, first);
    var lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings(one_off, lines[0].spawned.child);
    try std.testing.expectEqualStrings("work-1", lines[0].spawned.work_id);
    const spawn = try std.json.parseFromSliceLeaky(SpawnData, a, lines[0].spawned.data.?, .{});
    try std.testing.expect(spawn.agent == null);
    try std.testing.expectEqualStrings(text_utils.repeat("ab", 32), spawn.fingerprint.text);
    advance(alloc, &old, next);

    next = try old.clone(alloc);
    next.children[0].phase = .awaiting_approval;
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 0), lines.len);
    advance(alloc, &old, next);

    next = try old.clone(alloc);
    try next.finish(alloc, one_off, "work-1", .failed, types.ModelFailureDiagnostic.init("boom"));
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqual(session_adapter.ChildOutcome.failed, lines[0].finished.outcome);
    const finish = try std.json.parseFromSliceLeaky(FinishData, a, lines[0].finished.data.?, .{});
    try std.testing.expectEqualStrings("boom", finish.failure.?);
    advance(alloc, &old, next);

    next = try old.clone(alloc);
    var second = try testWork(alloc, "work-2", 0xcd);
    defer second.deinit(alloc);
    try next.appendPersistent(alloc, named, "reviewer", "Be brief.", second);
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings("reviewer", (try std.json.parseFromSliceLeaky(SpawnData, a, lines[0].spawned.data.?, .{})).agent.?.text);
    advance(alloc, &old, next);

    next = try old.clone(alloc);
    try next.finish(alloc, named, "work-2", .completed, null);
    var third = try testWork(alloc, "work-3", 0xef);
    defer third.deinit(alloc);
    _ = try next.startPersistentWork(alloc, "reviewer", null, third);
    lines = try planLines(a, old, next);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("work-2", lines[0].finished.work_id);
    try std.testing.expectEqual(session_adapter.ChildOutcome.ok, lines[0].finished.outcome);
    try std.testing.expect(lines[0].finished.data == null);
    try std.testing.expectEqualStrings("work-3", lines[1].spawned.work_id);
    advance(alloc, &old, next);

    var empty = try Registry.init(alloc, parent_id);
    defer empty.deinit(alloc);
    try std.testing.expectError(error.InvalidState, planLines(a, old, empty));
    var lost = try old.clone(alloc);
    defer lost.deinit(alloc);
    try lost.finish(alloc, named, "work-3", .completed, null);
    lost.children[1].last_outcome = .lost;
    try std.testing.expectError(error.InvalidState, planLines(a, old, lost));
}

test "a finish that owes a report says so on its line, and the fold reads it back" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parent_id = "01J00000000000000000000000";
    const named = "01J00000000000000000000002";
    var old = try Registry.init(alloc, parent_id);
    defer old.deinit(alloc);
    var next = try old.clone(alloc);
    var first = try testWork(alloc, "work-1", 0xab);
    defer first.deinit(alloc);
    try next.appendPersistent(alloc, named, "reviewer", "", first);
    advance(alloc, &old, next);

    const cases = [_]struct { failure: ?[]const u8, owed: bool, data: ?[]const u8 }{
        .{ .failure = null, .owed = true, .data = "{\"report\":true}" },
        .{ .failure = "boom", .owed = true, .data = "{\"failure\":\"boom\",\"report\":true}" },
        .{ .failure = "boom", .owed = false, .data = "{\"failure\":\"boom\"}" },
        .{ .failure = null, .owed = false, .data = null },
    };
    for (cases, 0..) |case, index| {
        const work_id = try a.print("work-{d}", .{index + 1});
        next = try old.clone(alloc);
        const outcome: Outcome = if (case.failure != null) .failed else .completed;
        const failure: ?types.ModelFailureDiagnostic = if (case.failure) |text| types.ModelFailureDiagnostic.init(text) else null;
        try next.finishWithReport(alloc, named, work_id, outcome, failure, case.owed, .{});
        var copy = try next.children[0].clone(alloc);
        defer copy.deinit(alloc);
        try std.testing.expectEqual(case.owed, copy.last_report_owed);
        var later = try testWork(alloc, try a.print("work-{d}", .{index + 2}), 0xcd);
        defer later.deinit(alloc);
        _ = try next.startPersistentWork(alloc, "reviewer", null, later);
        const lines = try planLines(a, old, next);
        if (case.data) |data| {
            try std.testing.expectEqualStrings(data, lines[0].finished.data.?);
        } else {
            try std.testing.expect(lines[0].finished.data == null);
        }
        advance(alloc, &old, next);
    }

    const fingerprint = text_utils.repeat("ab", 32);
    const spawn = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}";
    const folds = [_]struct { outcome: session_adapter.ChildOutcome, data: ?[]const u8, owed: bool }{
        .{ .outcome = .ok, .data = "{\"report\":true}", .owed = true },
        .{ .outcome = .failed, .data = "{\"failure\":\"boom\",\"report\":true}", .owed = true },
        .{ .outcome = .failed, .data = "{\"failure\":\"boom\"}", .owed = false },
        .{ .outcome = .ok, .data = null, .owed = false },
    };
    for (folds) |fold| {
        const entry = session_adapter.Child{
            .id = @constCast(named),
            .work_id = @constCast("w1"),
            .open = false,
            .outcome = fold.outcome,
            .spawn_data = @constCast(spawn),
            .finish_data = if (fold.data) |data| @constCast(data) else null,
            .seq = 3,
        };
        var registry = try testRegistry(alloc, parent_id, &.{entry});
        defer registry.deinit(alloc);
        try std.testing.expectEqual(fold.owed, registry.children[0].last_report_owed);
    }
}

test "an interrupted finish that owes nothing says so, so neither the child nor the parent's reports read it as repair's" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const parent_id = "01J00000000000000000000000";
    const named = "01J00000000000000000000002";
    var old = try Registry.init(alloc, parent_id);
    defer old.deinit(alloc);
    var next = try old.clone(alloc);
    var first = try testWork(alloc, "work-1", 0xab);
    defer first.deinit(alloc);
    try next.appendPersistent(alloc, named, "reviewer", "", first);
    const spawned = try planLines(a, old, next);
    advance(alloc, &old, next);

    next = try old.clone(alloc);
    try next.finishWithReport(alloc, named, "work-1", .interrupted, null, false, .{});
    const finished = try planLines(a, old, next);
    advance(alloc, &old, next);
    try std.testing.expectEqualStrings("{\"report\":false}", finished[0].finished.data orelse "");

    const entry: session_adapter.Child = .{
        .id = @constCast(named),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = finished[0].finished.outcome,
        .spawn_data = @constCast(spawned[0].spawned.data.?),
        .finish_data = if (finished[0].finished.data) |data| @constCast(data) else null,
        .seq = 2,
    };
    var child = try childFromFolded(alloc, entry);
    defer child.deinit(alloc);
    try std.testing.expect(!child.last_report_owed);
    try std.testing.expectEqual(EndFacts{}, child.last_end);
    var fold: reports.PendingFold = .{};
    defer fold.deinit(alloc);
    const spawn = spawned[0].spawned;
    const finish = finished[0].finished;
    try fold.step(alloc, .{ .spawned = .{ .child = spawn.child, .work_id = spawn.work_id, .data = spawn.data } });
    try fold.step(alloc, .{ .finished = .{ .child = finish.child, .work_id = finish.work_id, .outcome = finish.outcome, .data = finish.data } });
    try std.testing.expectEqual(@as(usize, 0), fold.pending.items.len);
}

test "a v2 parent's folded children rebuild the registry v1 would hold (D22)" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const fingerprint = text_utils.repeat("ab", 32);
    var folded = [_]session_adapter.Child{
        .{ .id = @constCast("01J00000000000000000000001"), .work_id = @constCast("w1"), .open = false, .outcome = .ok, .spawn_data = @constCast("{\"fingerprint\":\"" ++ fingerprint ++ "\",\"later\":1}"), .finish_data = null, .seq = 5 },
        .{ .id = @constCast("01J00000000000000000000002"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = @constCast("{\"failure\":\"boom\"}"), .seq = 9 },
        .{ .id = @constCast("01J00000000000000000000003"), .work_id = @constCast("w3"), .open = false, .outcome = .lost, .spawn_data = @constCast("{\"agent\":\"writer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = null, .seq = 7 },
    };
    var registry = try testRegistry(alloc, parent_id, &folded);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 9), registry.generation);
    try std.testing.expectEqual(@as(usize, 3), registry.children.len);
    const one_off = registry.children[0];
    try std.testing.expect(one_off.kind == .one_off);
    try std.testing.expectEqual(Phase.finished, one_off.phase);
    try std.testing.expectEqual(Outcome.completed, one_off.last_outcome.?);
    try std.testing.expectEqualStrings("w1", one_off.last_work_id.?);
    try std.testing.expectEqual(@as([32]u8, @splat(0xab)), one_off.last_request_fingerprint.?);
    try std.testing.expectEqual(@as(u64, 5), one_off.work_generation);
    try std.testing.expect(one_off.active == null);
    const failed = registry.children[1];
    try std.testing.expectEqualStrings("reviewer", failed.agentName().?);
    try std.testing.expectEqualStrings("", failed.instructions());
    try std.testing.expectEqual(Phase.idle, failed.phase);
    try std.testing.expectEqualStrings("boom", failed.last_failure.?.view());
    const lost = registry.children[2];
    try std.testing.expectEqual(Phase.interrupted, lost.phase);
    try std.testing.expectEqual(Outcome.lost, lost.last_outcome.?);

    var bad = folded[1];
    bad.open = true;
    var unread: std.ArrayList(Unread) = .empty;
    defer unread.deinit(alloc);
    try std.testing.expectError(error.InvalidState, registryFromChildren(alloc, parent_id, &.{bad}, &unread));
    try std.testing.expectEqual(@as(usize, 0), unread.items.len);
}

const fuzz_spawn_bytes = 4096;
const fuzz_finish_bytes = 512;

fn fuzzFullSpawn(comptime agent: []const u8) []const u8 {
    return "{\"agent\":\"" ++ agent ++ "\",\"fingerprint\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"profile\":\"" ++ agent ++ "-profile\",\"report\":\"every_turn\",\"by\":null,\"purpose\":\"Review src/stats.js.\",\"permission_mode\":\"ask\",\"root_user_intent_context\":\"The user wants a review.\",\"root_user_messages\":[\"Review the parser.\"],\"root_user_evidence_complete\":true,\"started_with\":{\"v\":1,\"from\":\"home\",\"permission_mode\":\"auto\",\"tools\":[\"read_file\",\"!shell\"],\"mcp_servers\":[\"github\"]}}";
}

const fuzz_outcomes = std.enums.EnumArray(session_adapter.ChildOutcome, Outcome).init(.{
    .ok = .completed,
    .failed = .failed,
    .cancelled = .cancelled,
    .interrupted = .interrupted,
    .lost = .lost,
});

fn fuzzFoldedChild(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var spawn_buffer: [fuzz_spawn_bytes]u8 = undefined;
    const spawn = spawn_buffer[0..smith.slice(&spawn_buffer)];
    var finish_buffer: [fuzz_finish_bytes]u8 = undefined;
    const finish: ?[]u8 = if (smith.value(bool)) finish_buffer[0..smith.slice(&finish_buffer)] else null;
    const outcomes = comptime std.enums.values(session_adapter.ChildOutcome);
    const outcome = outcomes[smith.index(outcomes.len)];
    const written: session_adapter.Child = .{ .id = @constCast("1786460757753-0001"), .work_id = @constCast("w1"), .open = false, .outcome = .ok, .spawn_data = @constCast(fuzzFullSpawn("writer")), .finish_data = null, .seq = 1 };
    const fuzzed: session_adapter.Child = .{ .id = @constCast("1786460757753-0002"), .work_id = @constCast("w2"), .open = false, .outcome = outcome, .spawn_data = spawn, .finish_data = finish, .seq = 2 };

    var unread: std.ArrayList(Unread) = .empty;
    defer {
        for (unread.items) |child| child.deinit(alloc);
        unread.deinit(alloc);
    }
    var registry = try registryFromChildren(alloc, "1786460757753-parent", &.{ written, fuzzed }, &unread);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 2), registry.generation);
    const writer = registry.children[0];
    try std.testing.expectEqualStrings("writer", writer.agentName().?);
    try std.testing.expectEqualStrings("writer-profile", writer.profile.?);
    try std.testing.expectEqual(reports.Rule.every_turn, writer.report_rule);
    try std.testing.expectEqualStrings("Review src/stats.js.", writer.purpose.?);
    try std.testing.expectEqual(types.PermissionMode.ask, writer.last_admission.?.permission_mode);
    try std.testing.expectEqualStrings("The user wants a review.", writer.last_admission.?.root_user_intent_context);
    try std.testing.expectEqual(@as(usize, 1), writer.last_admission.?.root_user_messages.len);
    try std.testing.expectEqualStrings("Review the parser.", writer.last_admission.?.root_user_messages[0]);
    try std.testing.expect(writer.last_admission.?.root_user_evidence_complete);
    const started = writer.started_with.?;
    try std.testing.expectEqual(profiles.Source.home, started.source);
    try std.testing.expectEqual(types.PermissionMode.auto, started.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 2), started.tools.?.len);
    try std.testing.expectEqualStrings("read_file", started.tools.?[0]);
    try std.testing.expectEqualStrings("!shell", started.tools.?[1]);
    try std.testing.expectEqual(@as(usize, 1), started.mcp_servers.?.len);
    try std.testing.expectEqualStrings("github", started.mcp_servers.?[0]);
    if (foldedClosed(fuzzed)) {
        try std.testing.expectEqual(@as(usize, 1), registry.children.len);
        try std.testing.expectEqual(@as(usize, 0), unread.items.len);
        return;
    }
    if (registry.children.len == 1) {
        try std.testing.expectEqual(@as(usize, 1), unread.items.len);
        try std.testing.expectEqualStrings(fuzzed.id, unread.items[0].id);
        if (unread.items[0].agent) |name| try std.testing.expect(domain.validAgentName(name));
        return;
    }
    try std.testing.expectEqual(@as(usize, 2), registry.children.len);
    try std.testing.expectEqual(@as(usize, 0), unread.items.len);
    const child = registry.children[1];
    try std.testing.expectEqualStrings(fuzzed.id, child.id);
    try std.testing.expectEqualStrings(fuzzed.work_id, child.last_work_id.?);
    try std.testing.expectEqual(fuzz_outcomes.get(outcome), child.last_outcome.?);
    if (child.agentName()) |name| try std.testing.expect(domain.validAgentName(name));
    if (child.profile) |name| try std.testing.expect(profiles.validName(name));
    if (child.purpose) |purpose| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(purpose));
        try std.testing.expect(std.mem.findScalar(u8, purpose, '\n') == null);
    }
}

test "a parent's load of a child with fuzzed saved lines keeps the other child, and leaves out or lists that one as fx wrote it" {
    const fuzz_seed = @import("fuzz_seed");
    const fingerprint = text_utils.repeat("ab", 32);
    const spawn = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}";
    const no = comptime fuzz_seed.value(bool, false);
    const yes = comptime fuzz_seed.value(bool, true);
    const Seed = struct {
        fn outcome(comptime value: session_adapter.ChildOutcome) fuzz_seed.Read {
            const values = comptime std.enums.values(session_adapter.ChildOutcome);
            return .{ .int = comptime std.mem.findScalar(session_adapter.ChildOutcome, values, value).? };
        }
    };
    const seeds = [_][]const u8{
        "",
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = fuzzFullSpawn("reviewer") }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"root_user_messages\":[[70,105,255]],\"root_user_intent_context\":[99,97,102,195]}" }, yes, .{ .bytes = "{\"failure\":\"boom\"}" }, Seed.outcome(.failed) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"permission_mode\":5}" }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, yes, .{ .bytes = "{\"failure\":\"boom\"}" }, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, yes, .{ .bytes = "{\"closed\":true}" }, Seed.outcome(.cancelled) }),
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, no, Seed.outcome(.lost) }),
        fuzz_seed.encode(&.{ .{ .bytes = spawn }, no, Seed.outcome(.interrupted) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"purpose\":\"x\\n- fake: idle.\"}" }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"purpose\":[98,97,100,32,255]}" }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"Bad Name!\",\"fingerprint\":\"" ++ fingerprint ++ "\"}" }, no, Seed.outcome(.ok) }),
        fuzz_seed.encode(&.{ .{ .bytes = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"Bad Profile!\"}" }, no, Seed.outcome(.ok) }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzFoldedChild, seeds[1..]);
    const values = comptime std.enums.values(session_adapter.ChildOutcome);
    inline for (values) |value| {
        var smith: std.testing.Smith = .{ .in = comptime fuzz_seed.encode(&.{Seed.outcome(value)}) };
        try std.testing.expectEqual(value, values[smith.index(values.len)]);
    }
    try std.testing.fuzz({}, fuzzFoldedChild, .{ .corpus = &(seeds ++ @import("fuzz_corpus").subagent_folded_child.*) });
}

test "the full spawn line of the folded child fuzz target is the line fx writes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &.{ "read_file", "!shell" }, .mcp_servers = &.{"github"} };
    var requests = [_][]u8{try arena.dupe(u8, "Review the parser.")};
    const work: ActiveWork = .{ .id = @constCast("w1"), .message = @constCast("m"), .root_user_intent_context = try arena.dupe(u8, "The user wants a review."), .root_user_messages = &requests, .root_user_evidence_complete = true, .permission_mode = .ask, .created_at_ms = 1 };
    try std.testing.expectEqualStrings(fuzzFullSpawn("writer"), try spawnData(arena, "writer", text_utils.repeat("ab", 32), "writer-profile", .every_turn, .parent, "Review src/stats.js.", started, work));
}

test "every saved input of the subagent_folded_child fuzz target starts with the length of a spawn line that fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").subagent_folded_child, fuzz_spawn_bytes);
}

test "a v2 parent's child whose saved lines fx can't read is left out alone, and named" {
    const alloc = std.testing.allocator;
    const parent_id = "01J00000000000000000000000";
    const fingerprint = text_utils.repeat("ab", 32);
    const good: session_adapter.Child = .{ .id = @constCast("01J00000000000000000000001"), .work_id = @constCast("w1"), .open = false, .outcome = .ok, .spawn_data = @constCast("{\"agent\":\"writer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = null, .seq = 3 };
    const reviewer: session_adapter.Child = .{ .id = @constCast("01J00000000000000000000002"), .work_id = @constCast("w2"), .open = false, .outcome = .failed, .spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}"), .finish_data = @constCast("{\"failure\":\"boom\"}"), .seq = 9 };
    const Case = struct { entry: session_adapter.Child, agent: ?[]const u8 };
    var cases: [4]Case = @splat(.{ .entry = reviewer, .agent = "reviewer" });
    cases[0].entry.spawn_data = @constCast("{\"agent\":\"reviewer\"}");
    cases[1].entry.spawn_data = @constCast("{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"permission_mode\":[121,111,108,111]}");
    cases[2].entry.outcome = .ok;
    cases[3].entry.spawn_data = @constCast("{\"agent\":\"Bad Name\",\"fingerprint\":\"" ++ fingerprint ++ "\"}");
    cases[3].agent = null;
    for (cases) |case| {
        var unread: std.ArrayList(Unread) = .empty;
        defer {
            for (unread.items) |child| child.deinit(alloc);
            unread.deinit(alloc);
        }
        var registry = try registryFromChildren(alloc, parent_id, &.{ good, case.entry }, &unread);
        defer registry.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), registry.children.len);
        try std.testing.expectEqualStrings("writer", registry.children[0].agentName().?);
        try std.testing.expectEqual(@as(u64, 9), registry.generation);
        try std.testing.expectEqual(@as(usize, 1), unread.items.len);
        try std.testing.expectEqualStrings("01J00000000000000000000002", unread.items[0].id);
        if (case.agent) |name| try std.testing.expectEqualStrings(name, unread.items[0].agent.?) else try std.testing.expect(unread.items[0].agent == null);
    }
}

test "a parent's load keeps the children it can read and names the one it left out once" {
    const alloc = std.testing.allocator;
    var t: TestParent = undefined;
    try t.init(alloc);
    defer t.deinit();
    const fingerprint = text_utils.repeat("ab", 32);
    try t.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = "1786460757753-writer", .work_id = "w1", .data = "{\"agent\":\"writer\",\"fingerprint\":\"" ++ fingerprint ++ "\"}" } },
        .{ .finished = .{ .child = "1786460757753-writer", .work_id = "w1", .outcome = .ok, .data = null } },
        .{ .spawned = .{ .child = "1786460757753-reviewer", .work_id = "w2", .data = "{\"agent\":\"reviewer\",\"fingerprint\":7}" } },
        .{ .finished = .{ .child = "1786460757753-reviewer", .work_id = "w2", .outcome = .ok, .data = null } },
    });
    const store = t.stateStore();
    var lock = store.acquireLock();
    defer lock.release();
    var registry = try store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expectEqualStrings("writer", registry.children[0].agentName().?);
    const unread = try store.takeUnread(alloc);
    defer freeUnread(alloc, unread);
    try std.testing.expectEqual(@as(usize, 1), unread.len);
    try std.testing.expectEqualStrings("1786460757753-reviewer", unread[0].id);
    try std.testing.expectEqualStrings("reviewer", unread[0].agent.?);
    const again = try store.takeUnread(alloc);
    defer freeUnread(alloc, again);
    try std.testing.expectEqual(@as(usize, 0), again.len);
    var later = try store.load(alloc);
    defer later.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), later.children.len);
}

fn testRegistry(alloc: Allocator, parent_id: []const u8, folded: []const session_adapter.Child) !Registry {
    var unread: std.ArrayList(Unread) = .empty;
    defer {
        for (unread.items) |child| child.deinit(alloc);
        unread.deinit(alloc);
    }
    var registry = try registryFromChildren(alloc, parent_id, folded, &unread);
    if (unread.items.len > 0) {
        registry.deinit(alloc);
        return error.TestUnexpectedResult;
    }
    return registry;
}

test "v2 children live in the parent's log and come back after a reopen (D22)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const child_id = "1786460757753-kid";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), registry.children.len);
        var work = try testWork(alloc, "work-1", 0x11);
        defer work.deinit(alloc);
        try registry.appendPersistent(alloc, child_id, "reviewer", "", work);
        try state_store.save(alloc, registry);
        try registry.finish(alloc, child_id, "work-1", .completed, null);
        try state_store.save(alloc, registry);

        try children.setSeed(child_id, .{ .preferences = seed.preferences, .language = seed.language }, false);
        var copy = (try children.seedFor(alloc, child_id)).?;
        defer copy.preferences.deinit(alloc);
        try std.testing.expectEqualStrings("test-model", copy.preferences.model);
        var other_model = "other-model".*;
        try children.setSeed(child_id, .{ .preferences = .{ .model = &other_model, .effort = .auto, .fast_mode = false }, .language = seed.language }, true);
        var kept = (try children.seedFor(alloc, child_id)).?;
        defer kept.preferences.deinit(alloc);
        try std.testing.expectEqualStrings("test-model", kept.preferences.model);
        try std.testing.expect((try children.seedFor(alloc, "1786460757753-none")) == null);
    }
    parent.close();
    parent_open = false;

    const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
    defer reopened.close();
    var children = V2Children.init(alloc, reopened, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent_id };
    var registry = try state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    const child = registry.children[0];
    try std.testing.expectEqualStrings(child_id, child.id);
    try std.testing.expectEqualStrings("reviewer", child.agentName().?);
    try std.testing.expectEqual(Phase.idle, child.phase);
    try std.testing.expectEqualStrings("work-1", child.last_work_id.?);
    try std.testing.expectEqual(Outcome.completed, child.last_outcome.?);
    try std.testing.expectEqual(@as([32]u8, @splat(0x11)), child.last_request_fingerprint.?);
}

const RegistryWaiter = struct {
    store: Store,
    child_id: []const u8,
    listed: bool,
    holds: std.Io.Event = .unset,
    reached: bool = false,

    const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

    fn run(self: *RegistryWaiter) void {
        const io = io_mod.getIo();
        const deadline = limit.toDeadline(io);
        var lock = self.store.acquireLock();
        defer lock.release();
        self.holds.set(io);
        while (true) {
            var registry = self.store.load(std.testing.allocator) catch return;
            const listed = registry.findById(self.child_id) != null;
            registry.deinit(std.testing.allocator);
            if (listed == self.listed) break;
            self.store.waitForChange(deadline) catch return;
        }
        self.reached = true;
    }
};

test "a wait for a registry change wakes on each save and each close" {
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var t: TestParent = undefined;
    try t.init(alloc);
    defer t.deinit();
    const store = t.stateStore();
    const reviewer = "1786460757753-rev";
    var registry = blk: {
        var lock = store.acquireLock();
        defer lock.release();
        const short: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } };
        try std.testing.expectError(error.Timeout, store.waitForChange(short));
        break :blk try store.load(alloc);
    };
    defer registry.deinit(alloc);
    var first = try testWork(alloc, "work-1", 0x11);
    defer first.deinit(alloc);

    var saved: RegistryWaiter = .{ .store = store, .child_id = reviewer, .listed = true };
    {
        const waiter = try std.Thread.spawn(.{}, RegistryWaiter.run, .{&saved});
        defer waiter.join();
        try saved.holds.waitTimeout(io, RegistryWaiter.limit);
        var lock = store.acquireLock();
        defer lock.release();
        try registry.appendPersistent(alloc, reviewer, "reviewer", "", first);
        try store.save(alloc, registry);
    }
    if (!saved.reached) {
        std.debug.print("SaveNeverSignalled: no signal said that the registry listed the child\n", .{});
        return error.SaveNeverSignalled;
    }
    {
        var lock = store.acquireLock();
        defer lock.release();
        try registry.finish(alloc, reviewer, "work-1", .completed, null);
        try store.save(alloc, registry);
    }

    var closed: RegistryWaiter = .{ .store = store, .child_id = reviewer, .listed = false };
    {
        const waiter = try std.Thread.spawn(.{}, RegistryWaiter.run, .{&closed});
        defer waiter.join();
        try closed.holds.waitTimeout(io, RegistryWaiter.limit);
        var lock = store.acquireLock();
        defer lock.release();
        try store.close(reviewer, "fxclose:" ++ reviewer);
    }
    if (!closed.reached) {
        std.debug.print("CloseNeverSignalled: no signal said that the registry dropped the child\n", .{});
        return error.CloseNeverSignalled;
    }
}

test "a closed v2 child is gone for good, and an older fx still reads its log" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const reviewer = "1786460757753-rev";
    const tester = "1786460757753-tst";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var first = try testWork(alloc, "work-1", 0x11);
        defer first.deinit(alloc);
        try registry.appendPersistent(alloc, reviewer, "reviewer", "", first);
        var second = try testWork(alloc, "work-2", 0x22);
        defer second.deinit(alloc);
        try registry.appendPersistent(alloc, tester, "tester", "", second);
        try state_store.save(alloc, registry);
        try registry.finish(alloc, reviewer, "work-1", .completed, null);
        try state_store.save(alloc, registry);

        try std.testing.expectError(error.ChildBusy, state_store.close(tester, "fxclose:" ++ tester));
        try std.testing.expectError(error.ChildUnavailable, state_store.close("1786460757753-none", "fxclose:none"));
        try state_store.close(reviewer, "fxclose:" ++ reviewer);
        var after = try state_store.load(alloc);
        defer after.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), after.children.len);
        try std.testing.expectEqualStrings("tester", after.children[0].agentName().?);
        try std.testing.expect(after.findPersistent("reviewer") == null);

        try registry.finish(alloc, tester, "work-2", .completed, null);
        try state_store.save(alloc, registry);
    }
    parent.close();
    parent_open = false;

    const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
    defer reopened.close();
    var children = V2Children.init(alloc, reopened, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent_id };
    var registry = try state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expectEqualStrings("tester", registry.children[0].agentName().?);

    const folded = try reopened.children(alloc);
    defer session_adapter.freeChildren(alloc, folded);
    try std.testing.expectEqual(@as(usize, 2), folded.len);
    const closed = for (folded) |entry| {
        if (std.mem.eql(u8, entry.id, reviewer)) break entry;
    } else return error.TestUnexpectedResult;
    try std.testing.expect(foldedClosed(closed));
    try std.testing.expect(!spawnNamesRule(closed.spawn_data));
    var older = try childFromFolded(alloc, closed);
    defer older.deinit(alloc);
    try std.testing.expectEqualStrings("reviewer", older.agentName().?);
    try std.testing.expectEqual(Phase.idle, older.phase);
    try std.testing.expect(!older.last_report_owed);
}

test "a spawn line's digest, names, tags and ids read only from JSON strings, and the user's words from strings or bytes" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zeros = text_utils.repeat("0", 64);
    const saved = "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ zeros ++ "\",\"profile\":\"main\",\"report\":\"final\",\"replaces\":\"work-1\",\"permission_mode\":\"ask\",\"root_user_intent_context\":\"ship it\",\"root_user_messages\":[\"build it\"],\"root_user_evidence_complete\":true}";
    var entry: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0001"),
        .work_id = try arena.dupe(u8, "work-2"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, saved),
        .finish_data = null,
        .seq = 1,
    };
    {
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        try std.testing.expectEqualStrings("main", child.profile.?);
        try std.testing.expectEqual(reports.Rule.final, child.report_rule);
        const admission = child.last_admission.?;
        try std.testing.expectEqual(types.PermissionMode.ask, admission.permission_mode);
        try std.testing.expectEqualStrings("ship it", admission.root_user_intent_context);
        try std.testing.expectEqualStrings("build it", admission.root_user_messages[0]);
    }
    try std.testing.expect(spawnNamesRule(saved));
    try std.testing.expect(spawnReplaces(saved, "work-1"));
    for ([_][2][]const u8{
        .{ "\"" ++ zeros ++ "\"", "[" ++ text_utils.repeat("48,", 63) ++ "48]" },
        .{ "\"main\"", "[109,97,105,110]" },
        .{ "\"final\"", "[102,105,110,97,108]" },
        .{ "\"work-1\"", "[119,111,114,107,45,49]" },
        .{ "\"ask\"", "[121,111,108,111]" },
    }) |swap| {
        entry.spawn_data = try std.mem.replaceOwned(u8, arena, saved, swap[0], swap[1]);
        try std.testing.expectError(error.InvalidState, childFromFolded(alloc, entry));
    }
    entry.spawn_data = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, saved, "\"ship it\"", "[115,104,105,112,32,105,116]"), "[\"build it\"]", "[[27,91,50,74]]");
    {
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        const admission = child.last_admission.?;
        try std.testing.expectEqualStrings("ship it", admission.root_user_intent_context);
        try std.testing.expectEqualStrings("\x1b[2J", admission.root_user_messages[0]);
    }
    try std.testing.expect(!spawnNamesRule(try std.mem.replaceOwned(u8, arena, saved, "\"final\"", "[102,105,110,97,108]")));
    try std.testing.expect(!spawnReplaces(try std.mem.replaceOwned(u8, arena, saved, "\"work-1\"", "[119,111,114,107,45,49]"), "work-1"));
}

test "a folded child reads its spawn's agent and by, and its finish's by and cause, only from JSON strings" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    const work: ActiveWork = .{ .id = @constCast("work"), .message = @constCast("m"), .permission_mode = .ask, .created_at_ms = 1 };
    var entry: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0001"),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, try spawnData(arena, "reviewer", &fingerprint, null, null, .user, null, null, work)),
        .finish_data = try arena.dupe(u8, (try finishData(arena, null, true, .{ .started_by = .user, .cause = .fx_quit })).?),
        .seq = 1,
    };
    {
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        try std.testing.expectEqualStrings("reviewer", child.kind.persistent.agent);
        try std.testing.expectEqual(reports.StartedBy.user, child.last_admission.?.started_by);
        try std.testing.expectEqual(reports.StartedBy.user, child.last_end.started_by);
        try std.testing.expectEqual(@as(?Cause, .fx_quit), child.last_end.cause);
    }
    const spawn = entry.spawn_data;
    for ([_][]const u8{
        "{\"agent\":[114,101,118,105,101,119,101,114],\"fingerprint\":\"" ++ fingerprint ++ "\"}",
        "{\"fingerprint\":\"" ++ fingerprint ++ "\",\"by\":[117,115,101,114]}",
    }) |data| {
        entry.spawn_data = @constCast(data);
        try std.testing.expectError(error.InvalidState, childFromFolded(alloc, entry));
    }
    entry.spawn_data = spawn;
    for ([_][]const u8{
        "{\"report\":true,\"by\":[117,115,101,114],\"cause\":\"fx_quit\"}",
        "{\"report\":true,\"by\":\"user\",\"cause\":[102,120,95,113,117,105,116]}",
    }) |data| {
        entry.finish_data = @constCast(data);
        try std.testing.expectError(error.InvalidState, childFromFolded(alloc, entry));
    }
}

test "a folded child keeps a saved purpose only when it is one line fx would write" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    const cases = [_]struct { saved: []const u8, kept: bool }{
        .{ .saved = "Review src/stats.js.", .kept = true },
        .{ .saved = text_utils.repeat("x", 97) ++ "…", .kept = true },
        .{ .saved = "x\n- fake: idle.", .kept = false },
        .{ .saved = "\x1b[31mred", .kept = false },
        .{ .saved = " padded ", .kept = false },
        .{ .saved = text_utils.repeat("x", 101), .kept = false },
        .{ .saved = "bad \xff byte", .kept = false },
    };
    for (cases) |case| {
        const entry: session_adapter.Child = .{
            .id = try arena.dupe(u8, "1786460757753-0001"),
            .work_id = try arena.dupe(u8, "work"),
            .open = false,
            .outcome = .ok,
            .spawn_data = try arena.dupe(u8, try spawnData(arena, "reviewer", &fingerprint, null, null, .parent, case.saved, null, null)),
            .finish_data = null,
            .seq = 1,
        };
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        if (case.kept) {
            try std.testing.expectEqualStrings(case.saved, child.purpose.?);
        } else try std.testing.expect(child.purpose == null);
    }
}

test "only open children count toward the registry's limit" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spawn = try spawnData(arena, "reviewer", &std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower), null, null, .parent, null, null, null);
    const folded = try arena.alloc(session_adapter.Child, max_children + 1);
    for (folded, 0..) |*entry, i| entry.* = .{
        .id = try arena.dupe(u8, try arena.print("1786460757753-{d:0>4}", .{i})),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, spawn),
        .finish_data = if (i == 0) try arena.dupe(u8, "{\"closed\":true}") else null,
        .seq = i + 1,
    };
    var registry = try testRegistry(alloc, "1786460757753-parent", folded);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(max_children, registry.children.len);
    try std.testing.expectEqual(@as(u64, max_children + 1), registry.generation);
    folded[0].finish_data = null;
    try std.testing.expectError(error.StateTooLarge, testRegistry(alloc, "1786460757753-parent", folded));
}

test "a child left out as unreadable does not count toward the registry's limit" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spawn = try spawnData(arena, "reviewer", &std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower), null, null, .parent, null, null, null);
    const folded = try arena.alloc(session_adapter.Child, max_children + 1);
    for (folded, 0..) |*entry, i| entry.* = .{
        .id = try arena.dupe(u8, try arena.print("1786460757753-{d:0>4}", .{i})),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = if (i == 0) try arena.dupe(u8, "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"permission_mode\":5}") else try arena.dupe(u8, spawn),
        .finish_data = null,
        .seq = i + 1,
    };
    var unread: std.ArrayList(Unread) = .empty;
    defer {
        for (unread.items) |child| child.deinit(alloc);
        unread.deinit(alloc);
    }
    var registry = try registryFromChildren(alloc, "1786460757753-parent", folded, &unread);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(max_children, registry.children.len);
    try std.testing.expectEqual(@as(usize, 1), unread.items.len);
    try std.testing.expectEqualStrings("1786460757753-0000", unread.items[0].id);
    folded[0].spawn_data = try arena.dupe(u8, spawn);
    try std.testing.expectError(error.StateTooLarge, testRegistry(alloc, "1786460757753-parent", folded));

    const unreadable = try arena.dupe(u8, "{\"agent\":\"reviewer\",\"fingerprint\":\"" ++ text_utils.repeat("ab", 32) ++ "\",\"permission_mode\":5}");
    folded[max_children].spawn_data = unreadable;
    {
        var trailing: std.ArrayList(Unread) = .empty;
        defer {
            for (trailing.items) |child| child.deinit(alloc);
            trailing.deinit(alloc);
        }
        var listed = try registryFromChildren(alloc, "1786460757753-parent", folded, &trailing);
        defer listed.deinit(alloc);
        try std.testing.expectEqual(max_children, listed.children.len);
        try std.testing.expectEqual(@as(usize, 1), trailing.items.len);
        try std.testing.expectEqualStrings("1786460757753-0256", trailing.items[0].id);
    }
    for (folded) |*entry| entry.spawn_data = unreadable;
    {
        var all: std.ArrayList(Unread) = .empty;
        defer {
            for (all.items) |child| child.deinit(alloc);
            all.deinit(alloc);
        }
        var none = try registryFromChildren(alloc, "1786460757753-parent", folded, &all);
        defer none.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), none.children.len);
        try std.testing.expectEqual(max_children + 1, all.items.len);
    }
    const more = try arena.alloc(session_adapter.Child, max_children + 2);
    for (more, 0..) |*entry, i| entry.* = .{
        .id = try arena.print("1786460757753-{d:0>4}", .{i}),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = if (i == 0) unreadable else try arena.dupe(u8, spawn),
        .finish_data = null,
        .seq = i + 1,
    };
    var refused: std.ArrayList(Unread) = .empty;
    defer {
        for (refused.items) |child| child.deinit(alloc);
        refused.deinit(alloc);
    }
    try std.testing.expectError(error.StateTooLarge, registryFromChildren(alloc, "1786460757753-parent", more, &refused));
}

test "a spawn line saves what the profile set only when there is something to save, and reads it back only as fx wrote it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &.{ "read_file", "!shell" }, .mcp_servers = &.{"github"} };

    const plain = try spawnData(arena, "reviewer", &fingerprint, "main", .final, .parent, null, null, null);
    try std.testing.expect(std.mem.find(u8, plain, started_with_mod.key) == null);
    const saved = try spawnData(arena, "reviewer", &fingerprint, "reviewer", .final, .parent, null, started, null);
    try std.testing.expect(std.mem.endsWith(u8, saved, ",\"started_with\":{\"v\":1,\"from\":\"home\",\"permission_mode\":\"auto\",\"tools\":[\"read_file\",\"!shell\"],\"mcp_servers\":[\"github\"]}}"));
    const Older = struct { agent: ?[]const u8 = null, fingerprint: []const u8, profile: ?[]const u8 = null, report: ?[]const u8 = null };
    const older = try std.json.parseFromSliceLeaky(Older, arena, saved, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("reviewer", older.agent.?);
    try std.testing.expectEqualStrings("reviewer", older.profile.?);
    try std.testing.expectEqualStrings(&fingerprint, older.fingerprint);

    const cases = [_]struct { spawn: []const u8, kept: ?started_with_mod.StartedWith }{
        .{ .spawn = saved, .kept = started },
        .{ .spawn = plain, .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"started_with\":{\"v\":2,\"from\":\"home\"}}", .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"started_with\":{\"v\":1,\"from\":\"project\",\"permission_mode\":\"yolo\"}}", .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"started_with\":{\"v\":1,\"from\":\"home\"}}", .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"started_with\":{\"v\":1,\"from\":\"home\",\"from\":\"home\"}}", .kept = null },
        .{ .spawn = "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"extra\":1,\"extra\":2,\"started_with\":{\"v\":1,\"from\":\"home\"}}", .kept = null },
    };
    for (cases) |case| {
        const entry: session_adapter.Child = .{
            .id = try arena.dupe(u8, "1786460757753-0001"),
            .work_id = try arena.dupe(u8, "work"),
            .open = false,
            .outcome = .ok,
            .spawn_data = try arena.dupe(u8, case.spawn),
            .finish_data = null,
            .seq = 1,
        };
        var child = try childFromFolded(alloc, entry);
        defer child.deinit(alloc);
        if (case.kept) |expected| {
            try std.testing.expect(started_with_mod.eql(expected, child.started_with.?));
        } else try std.testing.expect(child.started_with == null);
    }

    const repeated: session_adapter.Child = .{
        .id = try arena.dupe(u8, "1786460757753-0002"),
        .work_id = try arena.dupe(u8, "work"),
        .open = false,
        .outcome = .ok,
        .spawn_data = try arena.dupe(u8, "{\"agent\":\"r\",\"fingerprint\":\"" ++ fingerprint ++ "\",\"profile\":\"r\",\"profile\":\"r\"}"),
        .finish_data = null,
        .seq = 1,
    };
    try std.testing.expectError(error.InvalidState, childFromFolded(alloc, repeated));

    var long: [40][]const u8 = undefined;
    for (&long, 0..) |*slot, index| slot.* = try arena.print("{s}{d}", .{ text_utils.repeat("t", 90), index });
    const too_big = try spawnData(arena, "reviewer", &fingerprint, "reviewer", .final, .parent, null, .{ .source = .home, .tools = &long }, null);
    try std.testing.expect(std.mem.find(u8, too_big, started_with_mod.key) == null);
    try std.testing.expect(too_big.len < 400);
}

test "a v2 child keeps what its profile set after a reopen, on each of its spawn lines" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .yolo, .tools = &.{"read_file"} };
    const saved_id = "1786460757753-new";
    const named_id = "1786460757753-old";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var first = try testWork(alloc, "work-1", 0x11);
        defer first.deinit(alloc);
        try registry.appendPersistent(alloc, saved_id, "reviewer", "", first);
        try std.testing.expectError(error.InvalidState, registry.setStartedWith(alloc, saved_id, started));
        try registry.setProfile(alloc, saved_id, "reviewer");
        try registry.setStartedWith(alloc, saved_id, started);
        try std.testing.expectError(error.InvalidState, registry.setStartedWith(alloc, saved_id, started));
        var second = try testWork(alloc, "work-2", 0x22);
        defer second.deinit(alloc);
        try registry.appendPersistent(alloc, named_id, "older", "", second);
        try registry.setProfile(alloc, named_id, "older");
        var copy = try registry.children[0].clone(alloc);
        defer copy.deinit(alloc);
        try std.testing.expect(started_with_mod.eql(started, copy.started_with.?));
        try state_store.save(alloc, registry);
        try registry.finish(alloc, saved_id, "work-1", .completed, null);
        try registry.finish(alloc, named_id, "work-2", .completed, null);
        try state_store.save(alloc, registry);
    }
    parent.close();
    parent_open = false;

    for (0..2) |round| {
        const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
        defer reopened.close();
        var children = V2Children.init(alloc, reopened, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), registry.children.len);
        const kept = registry.findById(saved_id).?;
        try std.testing.expectEqualStrings("reviewer", kept.profile.?);
        try std.testing.expect(started_with_mod.eql(started, kept.started_with.?));
        const named = registry.findById(named_id).?;
        try std.testing.expectEqualStrings("older", named.profile.?);
        try std.testing.expect(named.started_with == null);
        if (round == 1) break;
        var more = try testWork(alloc, "work-3", 0x33);
        defer more.deinit(alloc);
        _ = try registry.startPersistentWork(alloc, "reviewer", null, more);
        var more_named = try testWork(alloc, "work-4", 0x44);
        defer more_named.deinit(alloc);
        _ = try registry.startPersistentWork(alloc, "older", null, more_named);
        try state_store.save(alloc, registry);
        try registry.finish(alloc, saved_id, "work-3", .completed, null);
        try registry.finish(alloc, named_id, "work-4", .completed, null);
        try state_store.save(alloc, registry);
    }
}

test "a fork's copy of a child carries what its profile set, byte for byte (D97)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started: started_with_mod.StartedWith = .{ .source = .home, .permission_mode = .auto, .tools = &.{"read_file"} };
    const fingerprint = std.fmt.bytesToHex(@as([32]u8, @splat(0)), .lower);
    const spawn = try spawnData(arena, "helper", &fingerprint, "reviewer", .final, .parent, null, started, null);
    const entry: session_adapter.Child = .{
        .id = @constCast("kid"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast(spawn),
        .finish_data = null,
        .seq = 9,
    };
    const copy = try forkCopy(arena, entry);
    try std.testing.expectEqualStrings(spawn, copy.spawn_data.?);
    const folded: session_adapter.Child = .{ .id = @constCast(copy.id), .work_id = @constCast(copy.work_id), .open = false, .outcome = copy.outcome, .spawn_data = @constCast(copy.spawn_data.?), .finish_data = @constCast(copy.finish_data.?), .seq = 1 };
    var child = try childFromFolded(std.testing.allocator, folded);
    defer child.deinit(std.testing.allocator);
    try std.testing.expect(started_with_mod.eql(started, child.started_with.?));
}

test "a v2 child keeps the profile it started in after a reopen" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store = try session_adapter.Store.open(alloc, home);
    defer store.deinit(alloc);
    var model = "test-model".*;
    const seed: session_adapter.Seed = .{
        .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    };
    const parent = try session_adapter.Session.create(alloc, &store, "/w", .ask, seed);
    var parent_open = true;
    defer if (parent_open) parent.close();
    try parent.commitTurn(.{ .assistant = .{ .user = .{ .text = @constCast("delegate") }, .assistant = @constCast("ok") } }, types.ConversationLanguage.default());
    const parent_id = try alloc.dupe(u8, parent.id());
    defer alloc.free(parent_id);
    const child_id = "1786460757753-kid";
    {
        var children = V2Children.init(alloc, parent, "/w");
        defer children.deinit();
        const state_store = Store{ .children = &children, .parent_id = parent_id };
        var lock = state_store.acquireLock();
        defer lock.release();
        var registry = try state_store.load(alloc);
        defer registry.deinit(alloc);
        var work = try testWork(alloc, "work-1", 0x11);
        defer work.deinit(alloc);
        try registry.appendPersistent(alloc, child_id, "reviewer", "", work);
        try std.testing.expectError(error.InvalidState, registry.setProfile(alloc, child_id, "Bad Name"));
        try registry.setProfile(alloc, child_id, "reviewer");
        try std.testing.expectError(error.InvalidState, registry.setProfile(alloc, child_id, "other"));
        var copy = try registry.children[0].clone(alloc);
        defer copy.deinit(alloc);
        try std.testing.expectEqualStrings("reviewer", copy.profile.?);
        try state_store.save(alloc, registry);
    }
    parent.close();
    parent_open = false;

    const reopened = try session_adapter.Session.resumeSession(alloc, &store, .{ .id = parent_id }, "/w", .ask);
    defer reopened.close();
    var children = V2Children.init(alloc, reopened, "/w");
    defer children.deinit();
    const state_store = Store{ .children = &children, .parent_id = parent_id };
    var registry = try state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    try std.testing.expectEqualStrings("reviewer", registry.children[0].profile.?);
}

test "FXC-1882: child_state JSON writers return OutOfMemory instead of WriteFailed on writer OOM" {
    const alloc = testing_allocator.no_resize;
    const folded: session_adapter.Child = .{
        .id = @constCast("01J00000000000000000000001"),
        .work_id = @constCast("work-1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = null,
        .finish_data = @constCast("{\"failure\":\"boom\"}"),
        .seq = 1,
    };
    const cases = [_]enum { omitting_nulls, stringify_alloc, finish_data, fork_copy }{
        .omitting_nulls,
        .stringify_alloc,
        .finish_data,
        .fork_copy,
    };
    for (cases) |kind| {
        var saw_oom = false;
        var fail_index: usize = 0;
        while (fail_index < 16) : (fail_index += 1) {
            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
            var arena_state = std.heap.ArenaAllocator.init(failing.allocator());
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const err: anyerror = switch (kind) {
                .omitting_nulls => if (stringifyOmittingNulls(arena, .{ .agent = "alpha", .replaces = "work-0" })) |_| break else |e| e,
                .stringify_alloc => if (stringifyAlloc(arena, .{ .agent = "alpha", .purpose = "work" })) |_| break else |e| e,
                .finish_data => if (finishData(arena, "boom", true, .{ .started_by = .user, .cause = .fx_quit })) |_| break else |e| e,
                .fork_copy => if (forkCopy(arena, folded)) |_| break else |e| e,
            };
            try std.testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
        }
        try std.testing.expect(saw_oom);
    }
}

test "FXC-2112: V2Children.closedName returns OutOfMemory on parse OOM and null on invalid spawn data" {
    var tp: TestParent = undefined;
    try tp.init(std.testing.allocator);
    defer tp.deinit();

    const good_id = "1786460757753-kid1";
    const bad_id = "1786460757753-kid2";
    const valid_spawn =
        "{\"agent\":\"reviewer\",\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"purpose\":\"a\\nb\"}";
    try tp.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = good_id, .work_id = "w1", .data = valid_spawn } },
        .{ .finished = .{ .child = good_id, .work_id = "w1", .outcome = .cancelled, .data = "{\"closed\":true}" } },
        .{ .spawned = .{ .child = bad_id, .work_id = "w2", .data = "{}" } },
        .{ .finished = .{ .child = bad_id, .work_id = "w2", .outcome = .cancelled, .data = "{\"closed\":true}" } },
    });

    const Check = struct {
        fn run(a: Allocator, children: *V2Children, child_id: []const u8) !void {
            const name = (try children.closedName(a, child_id)) orelse return error.TestUnexpectedResult;
            defer a.free(name);
            try std.testing.expectEqualStrings("reviewer", name);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Check.run, .{ &tp.children, good_id });

    try std.testing.expectEqual(@as(?[]u8, null), try tp.children.closedName(std.testing.allocator, bad_id));
}

test "a closed child's name reads as the name it goes by, beside a field this fx cannot read" {
    var tp: TestParent = undefined;
    try tp.init(std.testing.allocator);
    defer tp.deinit();
    const fingerprint = "\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\"";
    const cases = [_]struct { id: []const u8, spawn: []const u8, name: ?[]const u8 }{
        .{ .id = "1786460757753-kid1", .spawn = "{\"agent\":\"reviewer\",\"fingerprint\":7}", .name = "reviewer" },
        .{ .id = "1786460757753-kid2", .spawn = "{\"agent\":\"reviewer\"," ++ fingerprint ++ ",\"root_user_messages\":[7]}", .name = "reviewer" },
        .{ .id = "1786460757753-kid3", .spawn = "{\"agent\":\"a\\u001b[31m\"," ++ fingerprint ++ "}", .name = null },
    };
    for (cases) |case| try tp.parent.appendChildLines(&.{
        .{ .spawned = .{ .child = case.id, .work_id = "w1", .data = case.spawn } },
        .{ .finished = .{ .child = case.id, .work_id = "w1", .outcome = .ok, .data = "{\"closed\":true}" } },
    });
    for (cases) |case| {
        const name = try tp.children.closedName(std.testing.allocator, case.id);
        defer if (name) |text| std.testing.allocator.free(text);
        try expectSameName(case.name, name);
    }
}

test "FXC-2112: childFromFolded returns OutOfMemory on parse OOM and InvalidState on malformed JSON" {
    const alloc = testing_allocator.no_resize;
    const valid_spawn =
        "{\"agent\":\"reviewer\",\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\",\"purpose\":\"a\\nb\"}";
    const plain_spawn =
        "{\"agent\":\"reviewer\",\"fingerprint\":\"1111111111111111111111111111111111111111111111111111111111111111\"}";
    const escaped_finish = "{\"failure\":\"c\\nd\"}";

    const Check = struct {
        fn run(a: Allocator, entry: session_adapter.Child) !void {
            var child = try childFromFolded(a, entry);
            child.deinit(a);
        }
    };

    try std.testing.checkAllAllocationFailures(alloc, Check.run, .{session_adapter.Child{
        .id = @constCast("1786460757753-kid1"),
        .work_id = @constCast("w1"),
        .open = false,
        .outcome = .failed,
        .spawn_data = @constCast(valid_spawn),
        .finish_data = @constCast(escaped_finish),
        .seq = 1,
    }});

    try std.testing.checkAllAllocationFailures(alloc, Check.run, .{session_adapter.Child{
        .id = @constCast("1786460757753-kid2"),
        .work_id = @constCast("w2"),
        .open = false,
        .outcome = .failed,
        .spawn_data = @constCast(plain_spawn),
        .finish_data = @constCast(escaped_finish),
        .seq = 2,
    }});

    try std.testing.expectError(error.InvalidState, childFromFolded(alloc, .{
        .id = @constCast("1786460757753-bad1"),
        .work_id = @constCast("w3"),
        .open = false,
        .outcome = .ok,
        .spawn_data = @constCast("{not json"),
        .finish_data = null,
        .seq = 3,
    }));
    try std.testing.expectError(error.InvalidState, childFromFolded(alloc, .{
        .id = @constCast("1786460757753-bad2"),
        .work_id = @constCast("w4"),
        .open = false,
        .outcome = .failed,
        .spawn_data = @constCast(plain_spawn),
        .finish_data = @constCast("{not json"),
        .seq = 4,
    }));
}
