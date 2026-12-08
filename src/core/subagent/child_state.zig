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
