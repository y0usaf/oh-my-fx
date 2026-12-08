const std = @import("std");
const runtime_lifecycle = @import("../agent/runtime/lifecycle.zig");
const user_hooks = @import("../agent/runtime/user_hooks.zig");
const types = @import("../shared/types.zig");
const setting_change = @import("../config/setting_change.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");

pub const PermissionModeChange = struct {
    old: types.PermissionMode,
    target: types.PermissionMode,
    reset: bool,
    typed: bool,
};

pub const PickerChoice = struct {
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
};

pub const ModelChange = struct {
    from: []const u8,
    to: []const u8,
    announce: bool,
    picker: ?PickerChoice,
};

pub const ModelSwitch = struct {
    from: []const u8,
    to: []const u8,
};

pub const Change = union(enum) {
    permission_mode: PermissionModeChange,
    setting: setting_change.SettingChange,
    model: ModelChange,
    model_switched: ModelSwitch,

    pub const Owner = enum {
        screen,
        pick,
        switched,
    };

    pub fn owner(self: Change) Owner {
        return switch (self) {
            .model => |change| if (change.picker != null) .pick else .screen,
            .setting => |change| if (change.picked != null) .pick else .screen,
            .permission_mode => .screen,
            .model_switched => .switched,
        };
    }

    fn dupe(self: Change, alloc: std.mem.Allocator) !Change {
        return switch (self) {
            .permission_mode => |mode| .{ .permission_mode = mode },
            .setting => |setting| .{ .setting = try dupeSetting(alloc, setting) },
            .model => |change| .{ .model = .{
                .from = try alloc.dupe(u8, change.from),
                .to = try alloc.dupe(u8, change.to),
                .announce = change.announce,
                .picker = change.picker,
            } },
            .model_switched => |switched| .{ .model_switched = .{
                .from = try alloc.dupe(u8, switched.from),
                .to = try alloc.dupe(u8, switched.to),
            } },
        };
    }
};

fn dupeSetting(alloc: std.mem.Allocator, setting: setting_change.SettingChange) !setting_change.SettingChange {
    var copy = setting;
    copy.source = try alloc.dupe(u8, setting.source);
    copy.old_value = try alloc.dupe(u8, setting.old_value);
    copy.new_value = try alloc.dupe(u8, setting.new_value);
    copy.value = try alloc.dupe(u8, setting.value);
    if (setting.picked) |picked| {
        copy.picked = .{
            .model = try alloc.dupe(u8, picked.model),
            .fast_mode = picked.fast_mode,
            .ultrafast_mode = picked.ultrafast_mode,
        };
    }
    return copy;
}

const Pending = struct {
    arena: std.heap.ArenaAllocator,
    change: Change,
    agent_key: ?usize,
    session_id: ?[]const u8,
};

pub const Taken = struct {
    arena: std.heap.ArenaAllocator,
    change: Change,
    agent_key: ?usize,
    session_id: ?[]const u8,
    result: user_hooks.HookGate.Result,

    pub fn deinit(self: *Taken) void {
        self.result.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const State = struct {
    gate: user_hooks.HookGate = .{ .alloc = std.heap.c_allocator },
    pending: ?Pending = null,

    pub fn begin(
        self: *State,
        lifecycle: runtime_lifecycle.LifecycleContext,
        change: Change,
        agent_key: usize,
        session_id: ?[]const u8,
    ) !bool {
        if (self.pending != null) return error.HookGateBusy;
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const owned = try change.dupe(arena.allocator());
        const copy: ?[]const u8 = if (session_id) |text| try arena.allocator().dupe(u8, text) else null;
        const started = switch (change) {
            .permission_mode => |mode| try user_hooks.beginConfigChange(
                &self.gate,
                lifecycle,
                "permissions",
                "permission_mode",
                mode.old.label(),
                mode.target.label(),
            ),
            .setting => |setting| try user_hooks.beginConfigChange(
                &self.gate,
                lifecycle,
                setting.source,
                @tagName(setting.setting),
                setting.old_value,
                setting.new_value,
            ),
            .model => |model| try user_hooks.beginPreModelSwitch(&self.gate, lifecycle, model.from, model.to),
            .model_switched => |switched| try user_hooks.beginPostModelSwitch(&self.gate, lifecycle, switched.from, switched.to),
        };
        if (!started) {
            arena.deinit();
            return false;
        }
        self.pending = .{ .arena = arena, .change = owned, .agent_key = agent_key, .session_id = copy };
        return true;
    }

    pub fn take(self: *State) ?Taken {
        var result = self.gate.take() orelse return null;
        const pending = self.pending orelse {
            result.deinit();
            return null;
        };
        self.pending = null;
        return .{
            .arena = pending.arena,
            .change = pending.change,
            .agent_key = pending.agent_key,
            .session_id = pending.session_id,
            .result = result,
        };
    }

    pub fn cancel(self: *State) bool {
        if (self.pending == null) return false;
        return self.gate.requestCancel();
    }

    pub fn isPending(self: *const State) bool {
        return self.pending != null;
    }

    pub fn heldPickAgent(self: *const State) ?usize {
        const pending = self.pending orelse return null;
        return if (pending.change.owner() == .pick) pending.agent_key else null;
    }

    pub fn forgetAgent(self: *State, agent_key: usize) void {
        const pending = if (self.pending) |*pending| pending else return;
        if (pending.agent_key != agent_key) return;
        pending.agent_key = null;
        _ = self.gate.requestCancel();
    }

    pub fn holdsPickFor(self: *const State, agent_key: usize) bool {
        return self.heldPickAgent() == agent_key;
    }

    pub fn cancelable(self: *const State) bool {
        return self.pending != null and self.gate.cancelable();
    }

    pub fn statusText(self: *const State) []const u8 {
        const pending = self.pending orelse return "";
        return switch (pending.change) {
            .permission_mode => "Checking hooks for the permission mode… Esc twice stops it",
            .setting => "Checking hooks for the setting change… Esc twice stops it",
            .model => "Checking hooks for the model change… Esc twice stops it",
            .model_switched => "Running the model switch hooks… Esc twice stops them",
        };
    }

    pub fn deinit(self: *State) void {
        self.gate.deinit();
        if (self.pending) |*pending| pending.arena.deinit();
        self.pending = null;
    }
};

pub const Reach = enum {
    agent_closed,
    screen_changed,
    session_changed,

    pub fn droppedNotice(self: Reach, comptime change: []const u8) []const u8 {
        return switch (self) {
            .agent_closed => "The " ++ change ++ " was dropped: its agent closed while its hooks ran.",
            .screen_changed, .session_changed => "The " ++ change ++ " was dropped: the session changed while its hooks ran.",
        };
    }
};

pub fn sameSession(taken: *const Taken, current_session: ?[]const u8) bool {
    const was = taken.session_id orelse return current_session == null;
    const now = current_session orelse return false;
    return std.mem.eql(u8, now, was);
}

const testing = std.testing;

fn trustHooks(alloc: std.mem.Allocator, home: []const u8) !void {
    var listed = try hooks_host.folder_trust.review(alloc, .{ .home = home, .workspace_root = home });
    defer listed.deinit();
    _ = try hooks_host.folder_trust.apply(alloc, home, &listed);
}

const TestHooks = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    env: std.process.Environ.Map,
    runtime: ?runtime_lifecycle.UserHooksRuntime = null,

    fn init(alloc: std.mem.Allocator, text: []const u8) !TestHooks {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(home);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        var hooks: TestHooks = .{ .tmp = tmp, .home = home, .env = env };
        try hooks.tmp.dir.createDirPath(io_mod.getIo(), ".fx");
        const file_path = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
        defer alloc.free(file_path);
        try io_mod.writeFileAtomic(alloc, file_path, text);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        try trustHooks(alloc, home);
        return hooks;
    }

    fn start(self: *TestHooks, alloc: std.mem.Allocator) !void {
        var runtime = try runtime_lifecycle.UserHooksRuntime.init(alloc, .{
            .enabled = true,
            .home = self.home,
            .workspace_root = self.home,
        });
        runtime.native.base_env = &self.env;
        runtime.refresh();
        self.runtime = runtime;
    }

    fn deinit(self: *TestHooks, alloc: std.mem.Allocator) void {
        if (self.runtime) |*runtime| runtime.deinit();
        alloc.free(self.home);
        self.env.deinit();
        self.tmp.cleanup();
    }
};
