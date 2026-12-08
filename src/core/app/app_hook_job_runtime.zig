const std = @import("std");
const builtin = @import("builtin");
const hook_verbs = @import("../cli/hook_verbs.zig");
const io_mod = @import("../shared/io.zig");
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
