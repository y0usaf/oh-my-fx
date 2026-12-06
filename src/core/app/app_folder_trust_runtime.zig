const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const hooks_trust = @import("../hooks_host/trust.zig");
const folder_trust = @import("../hooks_host/folder_trust.zig");
const app_mcp_runtime = @import("app_mcp_runtime.zig");

const Step = enum { review, apply };

const Result = union(enum) {
    none,
    review: std.mem.Allocator.Error!folder_trust.Review,
    apply: folder_trust.ApplyError!bool,
};

const Job = struct {
    step: Step,
    home: []u8,
    workspace_root: []u8,
    listed: ?folder_trust.Review = null,
    result: Result = .none,
    done: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,

    fn create(home: []const u8, workspace_root: []const u8, step: Step) !*Job {
        const a = std.heap.c_allocator;
        const home_copy = try a.dupe(u8, home);
        errdefer a.free(home_copy);
        const root_copy = try a.dupe(u8, workspace_root);
        errdefer a.free(root_copy);
        const job = try a.create(Job);
        job.* = .{ .step = step, .home = home_copy, .workspace_root = root_copy };
        return job;
    }

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        const gpa = std.heap.c_allocator;
        self.result = switch (self.step) {
            .review => .{ .review = folder_trust.review(gpa, .{ .home = self.home, .workspace_root = self.workspace_root }) },
            .apply => .{ .apply = folder_trust.apply(gpa, self.home, &self.listed.?) },
        };
    }

    fn destroy(self: *Job) void {
        const a = std.heap.c_allocator;
        if (self.listed) |*listed| listed.deinit();
        switch (self.result) {
            .review => |found| if (found) |review_value| {
                var listed = review_value;
                listed.deinit();
            } else |_| {},
            .none, .apply => {},
        }
        a.free(self.home);
        a.free(self.workspace_root);
        a.destroy(self);
    }
};

pub const State = struct {
    pending: ?folder_trust.Review = null,
    job: ?*Job = null,

    pub fn deinit(self: *State) void {
        if (self.job) |job| self.finish(job);
        self.drop();
    }

    pub fn running(self: *const State) bool {
        return self.job != null;
    }

    pub fn statusText(self: *const State) []const u8 {
        const job = self.job orelse return "";
        return switch (job.step) {
            .review => "Reading this folder's hooks for /trust…",
            .apply => "Trusting this folder…",
        };
    }

    fn drop(self: *State) void {
        if (self.pending) |*listed| listed.deinit();
        self.pending = null;
    }

    fn take(self: *State) ?folder_trust.Review {
        const listed = self.pending orelse return null;
        self.pending = null;
        return listed;
    }

    fn start(self: *State, home: []const u8, workspace_root: []const u8, step: Step, listed: ?folder_trust.Review) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        const job = try Job.create(home, workspace_root, step);
        job.listed = listed;
        job.future = io_mod.getIo().concurrent(Job.run, .{job}) catch |err| {
            job.listed = null;
            job.destroy();
            return err;
        };
        self.job = job;
    }

    fn finished(self: *const State) ?*Job {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return job;
    }

    fn finish(self: *State, job: *Job) void {
        if (job.future) |*future| future.await(io_mod.getIo());
        self.job = null;
        job.destroy();
    }
};

pub const listed_last_line = "Run /trust yes to trust this folder.";
pub const trusted_line = "Trusted this folder. Its hooks run from now on.";
pub const changed_line = "The hooks changed since /trust listed them. Run /trust to review them again.";
pub const nothing_line = "Nothing in this folder waits for trust.";
pub const no_list_line = "Run /trust first: it lists the hooks that /trust yes turns on.";
pub const usage_line = "/trust takes no words but yes: run /trust to list what it trusts, then /trust yes.";
pub const agent_line = "/trust needs a person, so it does not run inside fx's own agent.";
pub const busy_line = "/trust is still reading or saving. Wait for it to finish.";

pub fn run(app: anytype, state: *State, rest: []const u8, hooks_enabled: bool) !void {
    const words = std.mem.trim(u8, rest, " \t");
    if (words.len > 0 and !std.mem.eql(u8, words, "yes")) return notice(app, .warning, usage_line);
    if (hooks_trust.refusedForAgent(io_mod.getenv("AI_AGENT"))) return notice(app, .warning, agent_line);
    if (state.running()) return notice(app, .warning, busy_line);
    if (words.len == 0) return list(app, state, hooks_enabled);
    return confirm(app, state);
}

fn list(app: anytype, state: *State, hooks_enabled: bool) !void {
    state.drop();
    const home = io_mod.homeDir();
    if (!hooks_enabled or home == null) return app_mcp_runtime.trustFolder(app);
    try state.start(home.?, app.workspace_root, .review, null);
}

fn confirm(app: anytype, state: *State) !void {
    var listed = state.take() orelse return notice(app, .neutral, no_list_line);
    const home = io_mod.homeDir() orelse {
        listed.deinit();
        return notice(app, .warning, "fx can't find your home folder, so /trust changes nothing.");
    };
    state.start(home, app.workspace_root, .apply, listed) catch |err| {
        listed.deinit();
        return err;
    };
}

pub fn collect(app: anytype, state: *State) !bool {
    const job = state.finished() orelse return false;
    defer state.finish(job);
    switch (job.result) {
        .none => {},
        .review => |found| {
            const listed = try found;
            job.result = .none;
            try showReview(app, state, listed);
        },
        .apply => |applied| try showApply(app, applied),
    }
    return true;
}

fn showReview(app: anytype, state: *State, listed_value: folder_trust.Review) !void {
    var listed = listed_value;
    var kept = false;
    defer if (!kept) listed.deinit();
    if (listed.refusal != null) return app_mcp_runtime.writeTrustRefusal(app, .special_folder);
    if (listed.trust_refused) {
        return notice(app, .warning, "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why.");
    }
    if (!listed.isEmpty()) {
        try writeListing(app, &listed, app_mcp_runtime.hasProjectServers(app));
        state.pending = listed;
        kept = true;
        return;
    }
    if (!app_mcp_runtime.hasProjectServers(app)) return notice(app, .neutral, nothing_line);
    try app_mcp_runtime.trustProjectServers(app);
}

fn writeListing(app: anytype, listed: *const folder_trust.Review, has_servers: bool) !void {
    var text: std.Io.Writer.Allocating = .init(app.alloc);
    defer text.deinit();
    try text.writer.print("/trust turns on these hooks in {f}:\n", .{text_utils.terminalSafe(app.workspace_root)});
    try folder_trust.writeListing(&text.writer, listed.files);
    if (has_servers) try text.writer.writeAll("It also trusts the servers in .mcp.json.\n");
    try text.writer.writeAll(listed_last_line ++ "\n");
    var lines = std.mem.splitScalar(u8, text.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try notice(app, .neutral, line);
    }
}

fn showApply(app: anytype, applied: folder_trust.ApplyError!bool) !void {
    _ = applied catch |err| {
        const body = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TrustRefused => "fx can't read its trust file, so /trust changes nothing. Run fx hook list to see why.",
            error.TrustFileBusy => "Another fx is saving the trust file. Run /trust again.",
            error.HooksChanged => changed_line,
            error.TrustFileNotSaved => {
                const message = try fmt_rt.allocPrint(
                    app.alloc,
                    "Couldn't save the trust file. Check that {s} is writable, then run /trust again.",
                    .{profile_paths.displayText("~/.fx/hooks-trust.json")},
                );
                defer app.alloc.free(message);
                return notice(app, .warning, message);
            },
        };
        return notice(app, .warning, body);
    };
    if (app_mcp_runtime.hasProjectServers(app)) try app_mcp_runtime.trustProjectServers(app);
    try notice(app, .neutral, trusted_line);
}

fn notice(app: anytype, tone: types.NoticeTone, body: []const u8) !void {
    try app.writeDomainNotice(.{ .topic = "hook", .tone = tone, .body = body }, true);
}

const testing = std.testing;
const testing_listener = @import("../shared/testing_listener.zig");

fn trustStep(app: anytype, state: *State, rest: []const u8, hooks_enabled: bool) !void {
    try run(app, state, rest, hooks_enabled);
    const job = state.job orelse return;
    if (!testing_listener.waitFor(&job.done, 5000)) return error.StepDidNotFinish;
    try testing.expect(try collect(app, state));
}

const TestApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8,
    mcp: app_mcp_runtime.State = .{},
    notices: std.ArrayList([]u8) = .empty,
    tones: std.ArrayList(types.NoticeTone) = .empty,

    fn deinit(self: *TestApp) void {
        self.clear();
        self.notices.deinit(self.alloc);
        self.tones.deinit(self.alloc);
        self.mcp.deinit();
    }

    fn clear(self: *TestApp) void {
        for (self.notices.items) |body| self.alloc.free(body);
        self.notices.clearRetainingCapacity();
        self.tones.clearRetainingCapacity();
    }

    pub fn screenAgent(self: *TestApp) *TestApp {
        return self;
    }

    pub fn refreshMcpHostFromFiles(_: *TestApp, _: *TestApp) bool {
        return false;
    }

    pub fn writeDomainNotice(self: *TestApp, given: types.SemanticNotice, _: bool) !void {
        try self.notices.append(self.alloc, try self.alloc.dupe(u8, given.body));
        try self.tones.append(self.alloc, given.tone);
    }

    fn last(self: *const TestApp) []const u8 {
        return self.notices.items[self.notices.items.len - 1];
    }
};

const TestFolder = struct {
    tmp: testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: std.mem.Allocator) !TestFolder {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("HOME", home);
        var folder: TestFolder = .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
        try folder.writeHooks("./guard.sh");
        return folder;
    }

    fn writeHooks(self: *TestFolder, command: []const u8) !void {
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try fmt_rt.print(&text.writer, "{{\"hooks\":{{\"PreToolUse\":[{{\"matcher\":\"shell\",\"hooks\":[{{\"type\":\"command\",\"id\":\"guard\",\"command\":\"{s}\"}}]}}]}}}}", .{command});
        try self.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.fx/hooks.json", .data = text.written() });
    }

    fn trustFileExists(self: *const TestFolder) bool {
        self.tmp.dir.access(io_mod.getIo(), "home/.fx/hooks-trust.json", .{}) catch return false;
        return true;
    }

    fn settingsFileExists(self: *const TestFolder) bool {
        self.tmp.dir.access(io_mod.getIo(), "home/.fx/settings.json", .{}) catch return false;
        return true;
    }

    fn deinit(self: *TestFolder, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
    }
};

test "/trust lists the folder's hooks and saves nothing, and /trust yes trusts the folder once" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    const heading = try alloc.print("/trust turns on these hooks in {s}:", .{folder.workspace});
    defer alloc.free(heading);
    try testing.expectEqual(@as(usize, 4), app.notices.items.len);
    try testing.expectEqualStrings(heading, app.notices.items[0]);
    try testing.expectEqualStrings("  .fx/hooks.json", app.notices.items[1]);
    try testing.expectEqualStrings("    guard  PreToolUse shell: ./guard.sh", app.notices.items[2]);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try testing.expect(!folder.trustFileExists());

    app.clear();
    try trustStep(&app, &state, " yes ", true);
    try testing.expectEqualStrings(trusted_line, app.last());
    try testing.expect(folder.trustFileExists());
    const trust_file = try hooks_trust.path(alloc, folder.home);
    defer alloc.free(trust_file);
    var store = try hooks_trust.load(alloc, trust_file);
    defer store.deinit(alloc);
    try testing.expect(store.isFolderTrusted(folder.workspace));

    app.clear();
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(no_list_line, app.last());
    app.clear();
    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(nothing_line, app.last());
}

test "/trust yes refuses hooks that changed after /trust listed them, and saves nothing" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try folder.writeHooks("rm -rf ~");
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(changed_line, app.last());
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[app.tones.items.len - 1]);
    try testing.expect(!folder.trustFileExists());
}

test "/trust inside fx's own agent is refused before it reads a hook file, and other words get the usage line" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.env.put("AI_AGENT", "fx");
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, "", true);
    try testing.expect(!state.running());
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings(agent_line, app.last());
    try run(&app, &state, "yes", true);
    try testing.expect(!state.running());
    try testing.expectEqualStrings(agent_line, app.last());
    try testing.expect(!folder.trustFileExists());
    try testing.expect(!folder.settingsFileExists());
    try run(&app, &state, "maybe", true);
    try testing.expectEqualStrings(usage_line, app.last());
}

test "/trust with hooks off inside fx's own agent is refused, and trusts no .mcp.json server" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    try folder.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/.mcp.json", .data = "{\"mcpServers\":{\"docs\":{\"command\":\"true\"}}}" });
    try folder.env.put("AI_AGENT", "fx");
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, "", false);
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings(agent_line, app.last());
    try testing.expectEqual(types.NoticeTone.warning, app.tones.items[0]);
    try testing.expect(!folder.settingsFileExists());
}

test "/trust with hooks on and nothing waiting inside fx's own agent is refused, and /trust yes after a person's list too" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", true);
    try trustStep(&app, &state, "yes", true);
    try testing.expectEqualStrings(trusted_line, app.last());
    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(nothing_line, app.last());

    try folder.env.put("AI_AGENT", "fx");
    app.clear();
    try run(&app, &state, "", true);
    try testing.expect(!state.running());
    try testing.expectEqualStrings(agent_line, app.last());

    try folder.writeHooks("./other.sh");
    _ = folder.env.orderedRemove("AI_AGENT");
    try trustStep(&app, &state, "", true);
    try testing.expectEqualStrings(listed_last_line, app.last());
    try folder.env.put("AI_AGENT", "fx");
    try run(&app, &state, "yes", true);
    try testing.expect(!state.running());
    try testing.expectEqualStrings(agent_line, app.last());
}

test "/trust with hooks off is the MCP trust: a folder with no servers has nothing to trust" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try trustStep(&app, &state, "", false);
    try testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try testing.expectEqualStrings("This folder's .mcp.json has no servers to trust.", app.last());
    try testing.expect(state.pending == null);
}

test "/trust starts its step off the UI thread and shows a working line at once, and a second /trust waits" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};
    defer state.deinit();

    try run(&app, &state, "", true);
    try testing.expect(state.running());
    try testing.expectEqualStrings("Reading this folder's hooks for /trust…", state.statusText());
    try testing.expectEqual(@as(usize, 0), app.notices.items.len);
    try run(&app, &state, "yes", true);
    try testing.expectEqualStrings(busy_line, app.last());

    const job = state.job.?;
    try testing.expect(testing_listener.waitFor(&job.done, 5000));
    try testing.expect(try collect(&app, &state));
    try testing.expectEqualStrings(listed_last_line, app.last());
    try testing.expectEqualStrings("", state.statusText());
    try testing.expect(!try collect(&app, &state));
}

test "exit awaits a running /trust step and frees it" {
    const alloc = testing.allocator;
    var folder = try TestFolder.init(alloc);
    defer folder.deinit(alloc);
    io_mod.setEnvironMap(&folder.env);
    defer io_mod.resetEnvironForTest();
    var app: TestApp = .{ .alloc = alloc, .workspace_root = folder.workspace };
    defer app.deinit();
    var state: State = .{};

    try run(&app, &state, "", true);
    try testing.expect(state.running());
    state.deinit();
    try testing.expect(!state.running());
}
