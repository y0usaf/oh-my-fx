const std = @import("std");
const builtin = @import("builtin");
const hook_verbs = @import("../cli/hook_verbs.zig");
const io_mod = @import("../shared/io.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const testing_listener = @import("../shared/testing_listener.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");

const status_max = 96;

const cancelable_verb = "test";

pub const Output = struct {
    out: []const u8,
    err: []const u8,
    cancelled: bool,
};

const Job = struct {
    cancelable: bool,
    hooks_enabled: bool,
    agent_is_fx: bool,
    home: ?[]u8,
    workspace_root: []u8,
    words: []const [:0]const u8,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,

    fn create(a: std.mem.Allocator, home: ?[]const u8, workspace_root: []const u8, hooks_enabled: bool, agent_is_fx: bool, words: []const [:0]const u8) !*Job {
        const words_copy = try copyWords(a, words);
        errdefer freeWords(a, words_copy);
        const home_copy: ?[]u8 = if (home) |text| try a.dupe(u8, text) else null;
        errdefer if (home_copy) |text| a.free(text);
        const root_copy = try a.dupe(u8, workspace_root);
        errdefer a.free(root_copy);
        const job = try a.create(Job);
        job.* = .{
            .cancelable = words.len > 0 and std.mem.eql(u8, words[0], cancelable_verb),
            .hooks_enabled = hooks_enabled,
            .agent_is_fx = agent_is_fx,
            .home = home_copy,
            .workspace_root = root_copy,
            .words = words_copy,
            .out = .init(a),
            .err = .init(a),
        };
        return job;
    }

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        _ = hook_verbs.run(.{
            .gpa = std.heap.c_allocator,
            .out = &self.out.writer,
            .err = &self.err.writer,
            .home = self.home,
            .workspace_root = self.workspace_root,
            .hooks_enabled = self.hooks_enabled,
            .agent_is_fx = self.agent_is_fx,
            .cancel = &self.cancel,
        }, self.words);
    }

    fn destroy(self: *Job) void {
        const a = std.heap.c_allocator;
        self.out.deinit();
        self.err.deinit();
        if (self.home) |text| a.free(text);
        a.free(self.workspace_root);
        freeWords(a, self.words);
        a.destroy(self);
    }
};

fn copyWords(a: std.mem.Allocator, words: []const [:0]const u8) ![]const [:0]const u8 {
    const copy = try a.alloc([:0]const u8, words.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |word| a.free(word);
        a.free(copy);
    }
    for (words, copy) |word, *slot| {
        const text = try a.allocSentinel(u8, word.len, 0);
        @memcpy(text, word);
        slot.* = text;
        made += 1;
    }
    return copy;
}

fn freeWords(a: std.mem.Allocator, words: []const [:0]const u8) void {
    for (words) |word| a.free(word);
    a.free(words);
}

test "copyWords frees what it copied when an allocation fails" {
    const words: []const [:0]const u8 = &.{ "one", "two", "three" };
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        copyWordsThenFree,
        .{words},
    );
}

fn copyWordsThenFree(a: std.mem.Allocator, words: []const [:0]const u8) !void {
    const copy = try copyWords(a, words);
    freeWords(a, copy);
}

fn verbNameOf(words: []const [:0]const u8) []const u8 {
    if (words.len == 0) return "list";
    for (hook_verbs.verb_words) |name| {
        if (std.mem.eql(u8, words[0], name)) return name;
    }
    return "";
}

pub const State = struct {
    job: ?*Job = null,
    status_buf: [status_max]u8 = undefined,
    status_len: usize = 0,

    pub fn start(self: *State, home: ?[]const u8, workspace_root: []const u8, hooks_enabled: bool, words: []const [:0]const u8) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        if (self.job != null) return error.HookJobBusy;
        const agent_is_fx = hooks_host.trust.refusedForAgent(io_mod.getenv("AI_AGENT"));
        const job = try Job.create(std.heap.c_allocator, home, workspace_root, hooks_enabled, agent_is_fx, words);
        errdefer job.destroy();
        job.future = try io_mod.getIo().concurrent(Job.run, .{job});
        self.job = job;
        self.setStatus(words, job.cancelable);
    }

    fn setStatus(self: *State, words: []const [:0]const u8, can_cancel: bool) void {
        const name = verbNameOf(words);
        const text = if (name.len == 0)
            std.mem.print(&self.status_buf, "Running /hook…", .{}) catch self.status_buf[0..0]
        else if (can_cancel)
            std.mem.print(&self.status_buf, "Running /hook {s}… Esc twice stops it", .{name}) catch self.status_buf[0..0]
        else
            std.mem.print(&self.status_buf, "Running /hook {s}…", .{name}) catch self.status_buf[0..0];
        self.status_len = text.len;
    }

    pub fn running(self: *const State) bool {
        return self.job != null;
    }

    pub fn cancelable(self: *const State) bool {
        const job = self.job orelse return false;
        if (job.done.load(.acquire)) return false;
        return job.cancelable;
    }

    pub fn cancel(self: *State) bool {
        const job = self.job orelse return false;
        if (!job.cancelable) return false;
        if (job.done.load(.acquire)) return false;
        job.cancel.store(true, .seq_cst);
        return true;
    }

    pub fn statusText(self: *const State) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn finished(self: *const State) ?Output {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return .{
            .out = job.out.written(),
            .err = job.err.written(),
            .cancelled = job.cancel.load(.seq_cst),
        };
    }

    pub fn finish(self: *State) void {
        const job = self.job orelse return;
        if (job.future) |*future| future.await(io_mod.getIo());
        self.job = null;
        self.status_len = 0;
        job.destroy();
    }

    pub fn deinit(self: *State) void {
        const job = self.job orelse return;
        job.cancel.store(true, .seq_cst);
        self.finish();
    }
};

const testing = std.testing;

fn waitFinished(state: *State) !Output {
    const job = state.job orelse return error.JobDidNotFinish;
    if (!testing_listener.waitFor(&job.done, 5000)) return error.JobDidNotFinish;
    return state.finished() orelse error.JobDidNotFinish;
}

fn writeProfileHook(alloc: std.mem.Allocator, dir: std.Io.Dir, home: []const u8, text: []const u8) !void {
    try dir.createDirPath(io_mod.getIo(), ".fx");
    const file_path = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
    defer alloc.free(file_path);
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

test "a /hook job keeps its output for the tick, and the working line shows while it runs" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try writeProfileHook(alloc, tmp.dir, home, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"job-hook\",\"command\":\"exit 0\"}]}]}}");

    var state: State = .{};
    defer state.deinit();
    const list_words = [_][:0]const u8{"list"};
    try state.start(home, home, false, &list_words);
    try testing.expect(state.running());
    try testing.expect(!state.cancelable());
    try testing.expectEqualStrings("Running /hook list…", state.statusText());

    const output = try waitFinished(&state);
    try testing.expect(std.mem.find(u8, output.out, "job-hook") != null);
    try testing.expect(!output.cancelled);
    state.finish();
    try testing.expect(!state.running());
    try testing.expectEqualStrings("", state.statusText());
}

test "a second /hook job is refused while one runs, and Esc twice stops only a test" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try writeProfileHook(alloc, tmp.dir, home, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"slow-hook\",\"command\":\"exec sleep 30\"}]}]}}");

    var state: State = .{};
    defer state.deinit();
    const test_words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    try state.start(home, home, false, &test_words);
    try testing.expect(state.cancelable());
    try testing.expectEqualStrings("Running /hook test… Esc twice stops it", state.statusText());

    const list_words = [_][:0]const u8{"list"};
    try testing.expectError(error.HookJobBusy, state.start(home, home, false, &list_words));
    try testing.expect(state.cancel());
    const output = try waitFinished(&state);
    try testing.expect(output.cancelled);
    state.finish();
}

test "a cancelled /hook test prints no result, even for a hook set to block on failure" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var pid_signal = try hooks_host.test_signal.Signal.create(alloc, home, "hook.pid");
    defer pid_signal.deinit(alloc);
    const command = try std.mem.concat(alloc, u8, &.{ "echo $$ > '", pid_signal.path, "'; exec sleep 30" });
    defer alloc.free(command);
    const text = try std.mem.concat(alloc, u8, &.{
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"slow-block\",\"command\":\"",
        command,
        "\",\"on_failure\":\"block\"}]}]}}",
    });
    defer alloc.free(text);
    try writeProfileHook(alloc, tmp.dir, home, text);

    var state: State = .{};
    defer state.deinit();
    const test_words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    try state.start(home, home, false, &test_words);
    var line: [64]u8 = undefined;
    const started = pid_signal.waitLine(&line, 5000);
    try testing.expect(state.cancel());
    _ = try started;
    const output = try waitFinished(&state);
    try testing.expect(output.cancelled);
    try testing.expectEqualStrings("", output.out);
    try testing.expect(std.mem.find(u8, output.err, "set to block on failure") == null);
    state.finish();
}

test "Esc does not cancel a /hook test that already finished, so its result keeps its meaning" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try writeProfileHook(alloc, tmp.dir, home, "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"quick-hook\",\"command\":\"exit 0\"}]}]}}");

    var state: State = .{};
    defer state.deinit();
    const test_words = [_][:0]const u8{ "test", "PreToolUse", "--match", "shell" };
    try state.start(home, home, false, &test_words);
    const output = try waitFinished(&state);
    try testing.expect(!output.cancelled);
    try testing.expect(!state.cancelable());
    try testing.expect(!state.cancel());
    try testing.expect(!state.finished().?.cancelled);
    try testing.expect(std.mem.find(u8, state.finished().?.out, "Ran 1 hook") != null);
    state.finish();
}

test "a /hook job inside fx's own agent refuses trust, enable, and disable, and all three run outside it" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const trust_words = [_][:0]const u8{"trust"};
    const disable_words = [_][:0]const u8{ "disable", "guard" };
    const enable_words = [_][:0]const u8{ "enable", "guard" };

    var agent_env = std.process.Environ.Map.init(alloc);
    defer agent_env.deinit();
    try agent_env.put("AI_AGENT", "fx");
    io_mod.setEnvironMap(&agent_env);
    defer io_mod.resetEnvironForTest();
    {
        var state: State = .{};
        defer state.deinit();
        try state.start(home, home, false, &trust_words);
        const output = try waitFinished(&state);
        try testing.expect(std.mem.find(u8, output.out, "needs a person") != null or std.mem.find(u8, output.err, "needs a person") != null);
        state.finish();
    }
    for ([_][]const [:0]const u8{ &disable_words, &enable_words }) |words| {
        var state: State = .{};
        defer state.deinit();
        try state.start(home, home, false, words);
        const output = try waitFinished(&state);
        try testing.expect(std.mem.find(u8, output.out, "needs a person") != null or std.mem.find(u8, output.err, "needs a person") != null);
        state.finish();
    }

    var person_env = std.process.Environ.Map.init(alloc);
    defer person_env.deinit();
    io_mod.setEnvironMap(&person_env);
    for ([_][]const [:0]const u8{ &trust_words, &disable_words, &enable_words }) |words| {
        var state: State = .{};
        defer state.deinit();
        try state.start(home, home, false, words);
        const output = try waitFinished(&state);
        try testing.expect(std.mem.find(u8, output.out, "needs a person") == null);
        try testing.expect(std.mem.find(u8, output.err, "needs a person") == null);
        state.finish();
    }
}

test "cancel does nothing to a /hook job that Esc cannot stop" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try writeProfileHook(alloc, tmp.dir, home, "{}");

    var state: State = .{};
    defer state.deinit();
    const trust_words = [_][:0]const u8{ "trust", "nope" };
    try state.start(home, home, false, &trust_words);
    try testing.expect(!state.cancelable());
    try testing.expect(!state.cancel());
    const output = try waitFinished(&state);
    try testing.expect(!output.cancelled);
    state.finish();
}

test "/hook untrust after a plain /hook trust takes back the .mcp.json servers too, with no error" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "workspace/.fx/hooks.json",
        .data = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"g\",\"command\":\"true\"}]}]}}",
    });
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    for ([_][:0]const u8{ "trust", "untrust" }) |verb| {
        var state: State = .{};
        defer state.deinit();
        const words = [_][:0]const u8{verb};
        try state.start(home, workspace, true, &words);
        const output = try waitFinished(&state);
        try testing.expectEqualStrings("", output.err);
        if (std.mem.eql(u8, verb, "untrust")) {
            try testing.expect(std.mem.find(u8, output.out, "its hooks and the servers in .mcp.json") != null);
        }
        state.finish();
    }
}
