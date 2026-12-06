const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const mods_mod = if (build_options.libfx) struct {} else @import("../mods/mods.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const elicitation = @import("../mcp/elicitation.zig");
const workspace_config = @import("../mcp/workspace_config.zig");
const mcp_host = @import("../mcp_host/host.zig");
const mcp_config = @import("../mcp_host/config.zig");
const catalog_state = @import("../mcp/catalog_state.zig");
const mcp_verbs = @import("../mcp_host/verbs.zig");
const mcp_menu = @import("../mcp_host/menu.zig");
const login_words = @import("../mcp_host/login_words.zig");
const config_file = @import("../mcp_host/config_file.zig");
const config_runtime = @import("../config/config_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const editor_state = @import("../input/editor_state.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const mod_registry = @import("../mods/registry.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const testing_pid = @import("../shared/testing_pid.zig");

const Allocator = std.mem.Allocator;

fn typedLoginServer(arena: Allocator, args: []const []const u8) Allocator.Error!?[]const u8 {
    return switch (try mcp_verbs.parse(arena, .shell, args)) {
        .command => |command| switch (command) {
            .login => |login| login.name,
            else => null,
        },
        .usage, .moved => null,
    };
}

fn configStamp(alloc: Allocator, home: ?[]const u8, workspace_root: []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    if (home) |dir| stampFile(alloc, &h, readProfileConfig(alloc, dir));
    stampFile(alloc, &h, workspace_config.readFile(alloc, workspace_root));
    if (home) |dir| {
        if (config_runtime.loadProjectMcpChoicesFromHome(alloc, dir, workspace_root)) |loaded| {
            var load = loaded;
            defer load.deinit(alloc);
            h.update(&.{ 1, @intFromBool(load.choices.enable_all) });
            for ([_][]const []u8{ load.choices.approved, load.choices.rejected }) |names| {
                h.update(std.mem.asBytes(&names.len));
                for (names) |name| stampBytes(&h, name);
            }
        } else |err| stampError(&h, err);
        if (comptime !build_options.libfx) {
            if (profile_paths.modsDir(alloc, dir)) |mods_dir| {
                defer alloc.free(mods_dir);
                const mods_stamp = mods_mod.mod_pins.computeStamp(io_mod.getIo(), mods_dir);
                h.update(std.mem.asBytes(&mods_stamp));
            } else |err| stampError(&h, err);
        }
    }
    return h.final();
}

fn readProfileConfig(alloc: Allocator, home: []const u8) anyerror!?[]u8 {
    const path = try profile_paths.mcpConfigPath(alloc, home);
    defer alloc.free(path);
    return config_file.read(alloc, path);
}

fn stampFile(alloc: Allocator, h: *std.hash.Wyhash, read: anyerror!?[]u8) void {
    const text = read catch |err| return stampError(h, err);
    const bytes = text orelse return h.update(&.{0});
    defer alloc.free(bytes);
    h.update(&.{1});
    stampBytes(h, bytes);
}

fn stampBytes(h: *std.hash.Wyhash, bytes: []const u8) void {
    h.update(std.mem.asBytes(&bytes.len));
    h.update(bytes);
}

fn stampError(h: *std.hash.Wyhash, err: anyerror) void {
    h.update(&.{2});
    stampBytes(h, @errorName(err));
}

pub const State = struct {
    host: ?*mcp_host.Host = null,
    host_mutex: std.Io.Mutex = .init,
    host_load: ?mcp_host.LoadFn = null,
    host_questions: elicitation.Capabilities = .{},
    host_sink: ?*HostSink = null,
    host_completion: []const mod_registry.ArgumentCompletion = &.{},
    host_completion_arena: ?std.heap.ArenaAllocator = null,
    host_completion_at_ms: i64 = 0,
    host_reload_requested: std.atomic.Value(bool) = .init(false),
    host_config_stamp: ?u64 = null,
    host_menu: mcp_menu.State = .{},
    host_menu_rows: []const mcp_menu.Row = &.{},
    host_menu_notes: usize = 0,
    host_menu_arena: ?std.heap.ArenaAllocator = null,
    host_menu_at_ms: i64 = 0,
    host_menu_tools: mcp_menu.Tools = .loading,
    host_menu_sign_in: ?[]u8 = null,
    host_status_buf: [120]u8 = undefined,
    host_status_len: usize = 0,
    host_status_at_ms: i64 = 0,
    host_started_ms: i64 = 0,
    host_status_seen: ?mcp_menu.Seen = null,
    host_status_dismiss_requested: bool = false,
    host_menu_tools_arena: ?std.heap.ArenaAllocator = null,
    host_menu_load: usize = 0,
    host_menu_loaded: ?MenuLoadedAs = null,
    host_verbs: std.atomic.Value(usize) = .init(0),
    host_closing: std.atomic.Value(bool) = .init(false),
    process_exiting: std.atomic.Value(bool) = .init(false),
    trust_line_checked: bool = false,

    pub fn loadHost(
        self: *State,
        load: mcp_host.LoadFn,
        alloc: Allocator,
        home: ?[]const u8,
        workspace_root: []const u8,
        registry: tool_dispatch.Registry,
        questions: elicitation.Capabilities,
    ) !void {
        self.host_load = load;
        self.host_questions = questions;
        if (self.host_sink == null) {
            const sink = try std.heap.c_allocator.create(HostSink);
            sink.* = .{};
            self.host_sink = sink;
        }
        self.host_config_stamp = configStamp(alloc, home, workspace_root);
        self.replaceHost(try load(alloc, workspace_root, registry, .{ .questions = questions, .notify = self.host_sink.?.notify(), .slash_commands = true }));
    }

    pub const RefreshCheck = enum {
        requested,
        files,
    };

    pub fn refreshHost(
        self: *State,
        alloc: Allocator,
        home: ?[]const u8,
        workspace_root: []const u8,
        registry: tool_dispatch.Registry,
        check: RefreshCheck,
    ) bool {
        if (self.host_load == null) return false;
        const requested = self.takeHostReload();
        if (!requested and check == .requested) return false;
        const stamp = configStamp(alloc, home, workspace_root);
        if (!requested) if (self.host_config_stamp) |last| if (last == stamp) return false;
        self.host_config_stamp = stamp;
        debug_trace.logf("mcp", "MCP config loaded again reason={s}", .{if (requested) "mcp_command" else "config_files_changed"});
        self.reloadHost(alloc, workspace_root, registry) catch |err| {
            debug_trace.logf("mcp", "MCP reload failed err={s}", .{@errorName(err)});
            const sink = self.host_sink orelse return true;
            sink.push(std.heap.c_allocator.print("The MCP config changed, but fx couldn't load it: {s}. Your current servers are still active.", .{mcp_verbs.describe(err)}) catch return true, true);
        };
        return true;
    }

    fn reloadHost(self: *State, alloc: Allocator, workspace_root: []const u8, registry: tool_dispatch.Registry) !void {
        const load = self.host_load orelse return;
        const sink = self.host_sink orelse return;
        const lease = self.leaseHost();
        defer if (lease) |l| l.deinit();
        const current = if (lease) |l| l.host else null;
        const next = try load(alloc, workspace_root, registry, .{ .questions = self.host_questions, .notify = sink.notify(), .slash_commands = true, .reuse = current });
        if (next != current) self.replaceHost(next);
        self.startHostServers();
    }

    pub fn hostStatusText(self: *const State) []const u8 {
        return self.host_status_buf[0..self.host_status_len];
    }

    pub fn refreshHostStatus(self: *State, now_ms: i64) bool {
        if (self.host_status_at_ms != 0 and now_ms - self.host_status_at_ms < 250) return false;
        self.host_status_at_ms = now_ms;
        var next: [120]u8 = undefined;
        const text = self.hostStatusLine(&next, now_ms);
        if (std.mem.eql(u8, text, self.hostStatusText())) return false;
        @memcpy(self.host_status_buf[0..text.len], text);
        self.host_status_len = text.len;
        return true;
    }

    fn hostStatusLine(self: *State, buf: []u8, now_ms: i64) []const u8 {
        const sink = self.host_sink orelse return "";
        const lease = self.leaseHost() orelse return "";
        defer lease.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const statuses = lease.host.runtime.statusesNow(a) catch return "";
        sink.mutex.lockUncancelable(io_mod.getIo());
        const news: ?[]const u8 = if (sink.news) |text|
            (if (now_ms - sink.news_at_ms < mcp_menu.news_ms) a.dupe(u8, text) catch null else null)
        else
            null;
        const signing_in: ?[]const u8 = if (sink.sign_in) |waiting|
            a.dupe(u8, waiting[0 .. std.mem.findScalar(u8, waiting, 0) orelse waiting.len]) catch null
        else
            null;
        sink.mutex.unlock(io_mod.getIo());
        if (self.host_started_ms != 0 and !mcp_menu.startupSettled(statuses, now_ms - self.host_started_ms))
            return mcp_menu.statusLine(buf, &.{}, signing_in, news, 0);
        if (self.host_status_dismiss_requested) {
            var seen: mcp_menu.Seen = .{};
            seen.record(statuses);
            self.host_status_seen = seen;
            self.host_status_dismiss_requested = false;
        }
        if (self.host_status_seen) |*seen| {
            const fresh = a.alloc(std.meta.Elem(@TypeOf(statuses)), statuses.len) catch return "";
            return mcp_menu.statusLine(buf, mcp_menu.unseen(statuses, seen, fresh), signing_in, news, 0);
        }
        return mcp_menu.statusLine(buf, statuses, signing_in, news, lease.host.notes.len);
    }

    pub fn dismissHostStatus(self: *State) void {
        self.host_status_dismiss_requested = true;
        self.host_status_at_ms = 0;
    }

    pub fn startHostServers(self: *State) void {
        const lease = self.leaseHost() orelse return;
        defer lease.deinit();
        self.host_started_ms = io_mod.milliTimestamp();
        for (lease.host.runtime.servers()) |s| lease.host.runtime.prepare(s.name) catch |err| {
            debug_trace.logf("mcp", "MCP servers not started in the background server={s} err={s}", .{ s.name, @errorName(err) });
            return;
        };
    }

    pub const HostLease = struct {
        state: *State,
        host: *mcp_host.Host,

        pub fn deinit(l: HostLease) void {
            l.state.releaseHost(l.host);
        }
    };

    pub fn leaseHost(self: *State) ?HostLease {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        defer self.host_mutex.unlock(io_mod.getIo());
        const h = self.host orelse return null;
        h.leases += 1;
        return .{ .state = self, .host = h };
    }

    pub fn toolIdentity(self: *State, alloc: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        const lease = self.leaseHost() orelse return null;
        defer lease.deinit();
        return lease.host.catalog.toolIdentity(alloc, name);
    }

    pub fn hostStatuses(self: *State, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        const lease = self.leaseHost() orelse return null;
        defer lease.deinit();
        return try lease.host.runtime.statuses(alloc);
    }

    pub fn hostStatusesNow(self: *State, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        const lease = self.leaseHost() orelse return null;
        defer lease.deinit();
        return try lease.host.runtime.statusesNow(alloc);
    }

    fn releaseHost(self: *State, h: *mcp_host.Host) void {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        h.leases -= 1;
        const last = h.retired and h.leases == 0;
        self.host_mutex.unlock(io_mod.getIo());
        if (last) h.stop();
    }

    fn replaceHost(self: *State, next: ?*mcp_host.Host) void {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        const old = self.host;
        if (old) |h| h.retire();
        self.host = next;
        const unused = if (old) |h| unused: {
            h.retired = true;
            break :unused h.leases == 0;
        } else false;
        self.host_mutex.unlock(io_mod.getIo());
        if (next != null) self.host_started_ms = io_mod.milliTimestamp();
        if (unused) old.?.stop();
    }

    fn destroyHost(self: *State) void {
        self.host_closing.store(true, .release);
        if (self.process_exiting.load(.acquire)) {
            mcp_host.signalServersForExit();
            return;
        }
        self.closeHostMenu();
        var waited: usize = 0;
        while (self.host_verbs.load(.acquire) > 0 and waited < 500) : (waited += 1) io_mod.sleep(10 * std.time.ns_per_ms);
        if (self.host_verbs.load(.acquire) > 0) debug_trace.logf("mcp", "MCP commands still running at exit count={d}", .{self.host_verbs.load(.acquire)});
        self.replaceHost(null);
        mcp_host.waitRetired();
        if (self.host_completion_arena) |*arena| arena.deinit();
        self.host_completion_arena = null;
        self.host_completion = &.{};
        if (self.host_sink) |sink| {
            sink.deinit();
            std.heap.c_allocator.destroy(sink);
            self.host_sink = null;
        }
    }

    pub const HostNotice = struct { text: []u8, warning: bool };

    pub const HostSink = struct {
        mutex: std.Io.Mutex = .init,
        notices: std.ArrayList(HostNotice) = .empty,
        typed: std.ArrayList([]u8) = .empty,
        news: ?[]u8 = null,
        news_at_ms: i64 = 0,
        menu_job: ?*MenuToolsJob = null,
        menu_tools: ?MenuTools = null,
        sign_in: ?[]u8 = null,
        sign_in_when_loaded: ?[]u8 = null,

        fn deinit(sink: *HostSink) void {
            if (sink.menu_tools) |*done| done.arena.deinit();
            if (sink.sign_in) |waiting| std.heap.c_allocator.free(waiting);
            if (sink.sign_in_when_loaded) |name| std.heap.c_allocator.free(name);
            for (sink.notices.items) |n| std.heap.c_allocator.free(n.text);
            sink.notices.deinit(std.heap.c_allocator);
            for (sink.typed.items) |name| std.heap.c_allocator.free(name);
            sink.typed.deinit(std.heap.c_allocator);
            if (sink.news) |text| std.heap.c_allocator.free(text);
        }

        fn notify(sink: *HostSink) mcp_host.Notify {
            return .{ .context = sink, .notice = onNotice };
        }

        fn onNotice(context: *anyopaque, notice: mcp_host.Notice) void {
            const sink: *HostSink = @ptrCast(@alignCast(context));
            const a = std.heap.c_allocator;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const aa = arena.allocator();
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            switch (notice) {
                .authorize => |n| {
                    sink.waitForSignIn(n.server, n.url);
                    if (!sink.isTyped(n.server)) return;
                    sink.pushLocked(signInText(a, aa, n.server, n.url) catch return, false);
                },
                .signed_in => |server| {
                    sink.endSignIn(server);
                    sink.report(server, a.print("Signed in to {s}.", .{safeText(aa, server, 160)}) catch return, false);
                },
                .signed_in_unchecked => |server| {
                    sink.endSignIn(server);
                    sink.report(server, a.print("Signed in to {s}, but fx couldn't check the login with it.", .{safeText(aa, server, 160)}) catch return, false);
                },
                .sign_in_failed => |n| {
                    sink.endSignIn(n.server);
                    sink.report(n.server, a.print("Couldn't sign in to {s}: {s}.", .{ safeText(aa, n.server, 160), safeText(aa, n.reason, login_words.max_failure_bytes) }) catch return, true);
                },
                .needs_login => {},
                .not_saved => |n| {
                    const server = safeText(aa, n.server, 160);
                    const text = a.print("Couldn't save {s}'s new login: {s}. It keeps working here, but after a restart {s} needs a login again.", .{ server, safeText(aa, n.reason, 240), server }) catch return;
                    sink.pushLocked(text, true);
                },
            }
        }

        fn report(sink: *HostSink, server: []const u8, text: []u8, warning: bool) void {
            if (sink.untype(server)) return sink.pushLocked(text, warning);
            if (sink.news) |old| std.heap.c_allocator.free(old);
            sink.news = text;
            sink.news_at_ms = io_mod.milliTimestamp();
        }

        fn markTyped(sink: *HostSink, server: []const u8) void {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.isTyped(server)) return;
            const a = std.heap.c_allocator;
            const name = a.dupe(u8, server) catch return;
            sink.typed.append(a, name) catch a.free(name);
        }

        fn isTyped(sink: *const HostSink, server: []const u8) bool {
            for (sink.typed.items) |name| if (std.mem.eql(u8, name, server)) return true;
            return false;
        }

        fn untype(sink: *HostSink, server: []const u8) bool {
            for (sink.typed.items, 0..) |name, i| if (std.mem.eql(u8, name, server)) {
                std.heap.c_allocator.free(sink.typed.swapRemove(i));
                return true;
            };
            return false;
        }

        fn waitForSignIn(sink: *HostSink, server: []const u8, url: []const u8) void {
            const a = std.heap.c_allocator;
            const next = std.mem.concat(a, u8, &.{ server, "\x00", url }) catch null;
            if (sink.sign_in) |old| a.free(old);
            sink.sign_in = next;
        }

        fn endSignIn(sink: *HostSink, server: []const u8) void {
            const waiting = sink.sign_in orelse return;
            const end = std.mem.findScalar(u8, waiting, 0) orelse waiting.len;
            if (!std.mem.eql(u8, waiting[0..end], server)) return;
            std.heap.c_allocator.free(waiting);
            sink.sign_in = null;
        }

        fn keepSignInWhenLoaded(sink: *HostSink, name: []u8) void {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.sign_in_when_loaded == null) {
                sink.sign_in_when_loaded = name;
                return;
            }
            debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=another server was added", .{name});
            std.heap.c_allocator.free(name);
        }

        fn push(sink: *HostSink, text: []u8, warning: bool) void {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            sink.pushLocked(text, warning);
        }

        fn pushLocked(sink: *HostSink, text: []u8, warning: bool) void {
            sink.notices.append(std.heap.c_allocator, .{ .text = text, .warning = warning }) catch {
                debug_trace.logf("mcp", "MCP notice dropped: out of memory", .{});
                std.heap.c_allocator.free(text);
            };
        }

        fn safeText(arena: Allocator, raw: []const u8, max: usize) []const u8 {
            return (text_utils.encodeTerminalSafeInline(arena, raw, max) catch return "?").bytes;
        }

        fn signInText(alloc: Allocator, arena: Allocator, server: []const u8, url: []const u8) ![]u8 {
            const name = safeText(arena, server, 160);
            if (text_utils.isLinkTarget(url))
                return alloc.print("Sign in to {s} in your browser. Didn't open? \x1b]8;id=fx-mcp-sign-in;{s}\x1b\\" ++ mcp_menu.sign_in_link_label ++ "\x1b]8;;\x1b\\.", .{ name, url });
            return alloc.print("Sign in to {s} in your browser. If it didn't open, go to:\n  {s}", .{ name, safeText(arena, url, 16 * 1024) });
        }
    };

    pub fn addHostWarning(self: *State, text: []const u8) void {
        const sink = self.host_sink orelse {
            debug_trace.logf("mcp", "MCP warning dropped: no host sink", .{});
            return;
        };
        const copy = std.heap.c_allocator.dupe(u8, text) catch {
            debug_trace.logf("mcp", "MCP warning dropped: out of memory", .{});
            return;
        };
        sink.push(copy, true);
    }

    pub fn takeHostNotices(self: *State) []HostNotice {
        const sink = self.host_sink orelse return &.{};
        sink.mutex.lockUncancelable(io_mod.getIo());
        defer sink.mutex.unlock(io_mod.getIo());
        return sink.notices.toOwnedSlice(std.heap.c_allocator) catch &.{};
    }

    const verb_completions = [_]mod_registry.ArgumentCompletion{
        .{ .full = "/mcp list", .description = "configured servers" },
        .{ .full = "/mcp show", .description = "connect to a server and list its tools" },
        .{ .full = "/mcp add", .description = "add a server" },
        .{ .full = "/mcp remove", .description = "remove a server and its login" },
        .{ .full = "/mcp login", .description = "sign in to an HTTP server" },
        .{ .full = "/mcp logout", .description = "sign out of an HTTP server" },
        .{ .full = "/mcp approve", .description = "approve a project server" },
        .{ .full = "/mcp reject", .description = "reject a project server" },
    };

    pub fn refreshCompletion(self: *State) void {
        if (self.host_sink == null) return;
        const now = io_mod.milliTimestamp();
        if (self.host_completion.len > 0 and now - self.host_completion_at_ms < 500) return;
        self.host_completion_at_ms = now;
        var next: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        const entries = self.buildCompletion(next.allocator()) catch {
            next.deinit();
            return;
        };
        if (self.host_completion_arena) |*old| old.deinit();
        self.host_completion_arena = next;
        self.host_completion = entries;
    }

    fn buildCompletion(self: *State, a: Allocator) ![]const mod_registry.ArgumentCompletion {
        const lease = self.leaseHost() orelse return completionsFor(a, &.{});
        defer lease.deinit();
        return completionsFor(a, try lease.host.runtime.statusesNow(a));
    }

    fn completionsFor(a: Allocator, statuses: []const mcp_host.Status) ![]const mod_registry.ArgumentCompletion {
        var out: std.ArrayList(mod_registry.ArgumentCompletion) = .empty;
        try out.appendSlice(a, &verb_completions);
        for (statuses) |status| {
            if (!mcp_verbs.isValidServerName(status.name)) continue;
            const description = try mcp_verbs.runStatusText(a, status);
            const applies = [_]struct { verb: []const u8, ok: bool }{
                .{ .verb = "show", .ok = true },
                .{ .verb = "remove", .ok = true },
                .{ .verb = "login", .ok = status.transport != .stdio },
                .{ .verb = "logout", .ok = status.transport != .stdio },
                .{ .verb = "approve", .ok = status.source == .workspace },
                .{ .verb = "reject", .ok = status.source == .workspace },
            };
            for (applies) |verb| if (verb.ok) try out.append(a, .{
                .full = try a.print("/mcp {s} {s}", .{ verb.verb, status.name }),
                .description = description,
            });
        }
        return out.items;
    }

    pub fn takeHostReload(self: *State) bool {
        return self.host_reload_requested.swap(false, .acq_rel);
    }

    pub fn requestHostReload(self: *State) void {
        self.host_reload_requested.store(true, .release);
    }

    pub fn runVerbs(self: *State, home: []const u8, workspace_root: []const u8, rest: []const u8) !void {
        const a = std.heap.c_allocator;
        var argv = command_lex.tokenize_argv(a, rest) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                const sink = self.host_sink orelse return;
                sink.push(try a.dupe(u8, "/mcp: that command line has an unmatched quote or a character fx doesn't take here."), true);
                return;
            },
        };
        defer argv.deinit(a);
        const args = try a.alloc([]const u8, argv.tokens.len);
        defer a.free(args);
        for (argv.tokens, args) |t, *arg| arg.* = t.value;
        if (self.host_sink) |sink| {
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            if (try typedLoginServer(arena.allocator(), args)) |server| sink.markTyped(server);
        }
        try self.startVerbs(home, workspace_root, args, .transcript);
    }

    const VerbReport = enum { transcript, warnings_only };

    fn startVerbs(self: *State, home: []const u8, workspace_root: []const u8, args: []const []const u8, report: VerbReport) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        const a = std.heap.c_allocator;
        const job = try a.create(VerbJob);
        errdefer a.destroy(job);
        job.* = .{ .state = self, .report = report };
        errdefer job.free();
        const owned = try a.alloc([]const u8, args.len);
        @memset(owned, "");
        job.args = owned;
        for (args, owned) |arg, *copy| copy.* = try a.dupe(u8, arg);
        job.home = try a.dupe(u8, home);
        job.workspace_root = try a.dupe(u8, workspace_root);
        _ = self.host_verbs.fetchAdd(1, .acq_rel);
        errdefer _ = self.host_verbs.fetchSub(1, .acq_rel);
        const thread = try std.Thread.spawn(.{}, VerbJob.run, .{job});
        thread.detach();
    }

    const VerbJob = struct {
        state: *State,
        report: VerbReport,
        args: []const []const u8 = &.{},
        home: []const u8 = "",
        workspace_root: []const u8 = "",

        fn free(job: *VerbJob) void {
            const a = std.heap.c_allocator;
            for (job.args) |arg| a.free(arg);
            a.free(job.args);
            a.free(job.home);
            a.free(job.workspace_root);
        }

        fn run(job: *VerbJob) void {
            const a = std.heap.c_allocator;
            const self = job.state;
            const args = job.args;
            defer {
                job.free();
                a.destroy(job);
                _ = self.host_verbs.fetchSub(1, .acq_rel);
            }
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var err: std.Io.Writer.Allocating = .init(a);
            defer err.deinit();
            _ = mcp_verbs.run(.{
                .gpa = a,
                .out = &out.writer,
                .err = &err.writer,
                .surface = .shell,
                .home = job.home,
                .workspace_root = job.workspace_root,
                .hosts = .{ .context = self, .get = getHost, .release = putHost, .changed = configChanged, .sign_in_when_loaded = signInWhenLoaded },
                .cancel = &self.host_closing,
            }, args);
            const sink = self.host_sink orelse return;
            for ([_]*std.Io.Writer.Allocating{ &out, &err }, [_]bool{ false, true }) |w, warning| {
                if (!warning and job.report == .warnings_only) continue;
                const text = std.mem.trimEnd(u8, w.written(), "\n");
                if (text.len == 0) continue;
                sink.push(a.dupe(u8, text) catch continue, warning);
            }
        }

        fn getHost(context: *anyopaque, _: ?mcp_host.Notify) anyerror!?*mcp_host.Host {
            const self: *State = @ptrCast(@alignCast(context));
            return if (self.leaseHost()) |l| l.host else null;
        }

        fn putHost(context: *anyopaque, h: *mcp_host.Host) void {
            const self: *State = @ptrCast(@alignCast(context));
            self.releaseHost(h);
        }

        fn configChanged(context: *anyopaque) void {
            const self: *State = @ptrCast(@alignCast(context));
            self.host_reload_requested.store(true, .release);
        }

        fn signInWhenLoaded(context: *anyopaque, name: []const u8) void {
            const self: *State = @ptrCast(@alignCast(context));
            const sink = self.host_sink orelse return;
            const copy = std.heap.c_allocator.dupe(u8, name) catch {
                debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=out of memory", .{name});
                return;
            };
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.sign_in_when_loaded) |old| {
                debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=another server was added", .{old});
                std.heap.c_allocator.free(old);
            }
            sink.sign_in_when_loaded = copy;
        }
    };

    pub fn signInAfterAdd(self: *State) void {
        const sink = self.host_sink orelse return;
        const name = take: {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            const name = sink.sign_in_when_loaded orelse return;
            sink.sign_in_when_loaded = null;
            break :take name;
        };
        var keep = false;
        defer if (keep) sink.keepSignInWhenLoaded(name) else std.heap.c_allocator.free(name);
        if (self.host_reload_requested.load(.acquire)) {
            keep = true;
            return;
        }
        const lease = self.leaseHost() orelse return debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=no MCP host", .{name});
        defer lease.deinit();
        var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer arena.deinit();
        const statuses = lease.host.runtime.statusesNow(arena.allocator()) catch return debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=out of memory", .{name});
        const status = for (statuses) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return debug_trace.logf("mcp", "MCP sign-in after add dropped server={s} reason=not in the loaded config", .{name});
        if (!status.needs_login) {
            keep = status.state == .idle or status.state == .connecting or status.state == .retrying;
            if (!keep) debug_trace.logf("mcp", "MCP sign-in after add not needed server={s} state={s}", .{ name, @tagName(status.state) });
            return;
        }
        sink.markTyped(name);
        lease.host.runtime.login(name, mcp_verbs.canOpenBrowser()) catch |err| {
            debug_trace.logf("mcp", "MCP sign-in after add failed server={s} err={s}", .{ name, @errorName(err) });
            sink.mutex.lockUncancelable(io_mod.getIo());
            _ = sink.untype(name);
            sink.mutex.unlock(io_mod.getIo());
            sink.push(std.heap.c_allocator.print("Couldn't start signing in to {s}. Try /mcp login {s}.", .{ name, name }) catch return, true);
        };
    }

    pub fn hostMenuActive(self: *const State) bool {
        return self.host_menu.active;
    }

    pub fn hostMenuOnList(self: *const State) bool {
        return self.host_menu.screen == .list;
    }

    pub fn openHostMenu(self: *State) void {
        self.closeHostMenu();
        mcp_menu.open(&self.host_menu);
        _ = self.refreshHostMenu("");
    }

    pub fn swapHostMenuFilter(self: *State, was: mcp_menu.Screen, alloc: Allocator, composer: *editor_state.State) Allocator.Error!void {
        if (!self.host_menu.active) return;
        if (was == .list and self.host_menu.screen == .server) {
            self.host_menu.keepListFilter(composer.input.items);
            composer.clearRetainingCapacity();
        } else if (was != .list and self.host_menu.screen == .list) {
            try composer.setText(alloc, self.host_menu.listFilter());
        }
    }

    pub fn hostMenuFilterChanged(self: *State, filter: []const u8) void {
        if (!self.host_menu.active or self.host_menu.screen != .server) return;
        const view = mcp_menu.viewOf(&self.host_menu, self.host_menu_rows, filter, self.host_menu_tools, &.{});
        mcp_menu.filterChanged(&self.host_menu, view, filter.len > 0);
    }

    pub fn closeHostMenu(self: *State) void {
        self.stopMenuTools();
        self.host_menu = .{};
        if (self.host_menu_arena) |*arena| arena.deinit();
        self.host_menu_arena = null;
        self.host_menu_rows = &.{};
        self.host_menu_notes = 0;
        self.host_menu_at_ms = 0;
        if (self.host_menu_sign_in) |waiting| std.heap.c_allocator.free(waiting);
        self.host_menu_sign_in = null;
    }

    pub fn hostMenuSignInUrl(self: *const State) ?[]const u8 {
        if (self.host_menu.screen == .list) return null;
        const waiting = self.host_menu_sign_in orelse return null;
        const end = std.mem.findScalar(u8, waiting, 0) orelse return null;
        if (!std.mem.eql(u8, waiting[0..end], self.host_menu.selectedName())) return null;
        return waiting[end + 1 ..];
    }

    fn takeSignIn(self: *State) bool {
        const sink = self.host_sink orelse return false;
        sink.mutex.lockUncancelable(io_mod.getIo());
        defer sink.mutex.unlock(io_mod.getIo());
        const now = sink.sign_in;
        const had = self.host_menu_sign_in;
        if (now == null and had == null) return false;
        if (now != null and had != null and std.mem.eql(u8, now.?, had.?)) return false;
        const a = std.heap.c_allocator;
        if (had) |old| a.free(old);
        self.host_menu_sign_in = if (now) |w| a.dupe(u8, w) catch null else null;
        return true;
    }

    pub fn hostMenuKey(self: *State, key: mcp_menu.Key, filter: []const u8, home: []const u8, workspace_root: []const u8) !void {
        const buf = try std.heap.c_allocator.alloc(mcp_menu.Row, self.host_menu_rows.len);
        defer std.heap.c_allocator.free(buf);
        const view = mcp_menu.viewOf(&self.host_menu, self.host_menu_rows, filter, self.host_menu_tools, buf);
        switch (mcp_menu.press(&self.host_menu, view, key)) {
            .none => {},
            .close => self.closeHostMenu(),
            .open => |name| try self.startMenuTools(name),
            .back => self.stopMenuTools(),
            .run => |run| {
                if (self.host_menu.screen == .list) self.stopMenuTools();
                try self.startVerbs(home, workspace_root, &.{ run.choice.verb(), run.server }, .warnings_only);
                self.host_menu_at_ms = 0;
            },
        }
    }

    pub fn refreshHostMenu(self: *State, filter: []const u8) bool {
        if (!self.host_menu.active) return false;
        var changed = false;
        const now = io_mod.milliTimestamp();
        if (now - self.host_menu_at_ms >= 250) {
            changed = true;
            self.host_menu_at_ms = now;
            var next: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
            if (self.buildMenuRows(next.allocator())) |rows| {
                if (self.host_menu_arena) |*old| old.deinit();
                self.host_menu_arena = next;
                self.host_menu_rows = rows;
            } else |err| {
                next.deinit();
                debug_trace.logf("mcp", "MCP menu kept its old rows err={s}", .{@errorName(err)});
            }
        }
        if (self.takeMenuTools()) changed = true;
        if (self.takeSignIn()) changed = true;
        const view = mcp_menu.viewOf(&self.host_menu, self.host_menu_rows, filter, self.host_menu_tools, &.{});
        if (mcp_menu.settle(&self.host_menu, view) == .back) {
            self.stopMenuTools();
            return true;
        }
        const open = view.open orelse return changed;
        if (self.host_menu_tools == .ready or self.host_menu_tools == .loading) return changed;
        if (open.status.needs_login or (open.status.state != .ready and open.status.state != .idle)) return changed;
        if (self.host_menu_loaded) |was| if (std.meta.eql(was, MenuLoadedAs.of(open))) return changed;
        self.startMenuTools(open.status.name) catch |err|
            debug_trace.logf("mcp", "MCP menu tools reload failed err={s}", .{@errorName(err)});
        return true;
    }

    fn buildMenuRows(self: *State, a: Allocator) ![]const mcp_menu.Row {
        const lease = self.leaseHost() orelse {
            self.host_menu_notes = 0;
            return &.{};
        };
        defer lease.deinit();
        const statuses = try lease.host.runtime.statusesNow(a);
        const rows = try a.alloc(mcp_menu.Row, statuses.len);
        for (statuses, lease.host.runtime.servers(), rows) |status, server, *row| row.* = .{
            .status = status,
            .target = if (server.url orelse server.command) |target| try a.dupe(u8, target) else null,
        };
        self.host_menu_notes = lease.host.notes.len;
        return rows;
    }

    pub const MenuTools = struct { load: usize, arena: std.heap.ArenaAllocator, tools: mcp_menu.Tools };

    const MenuLoadedAs = struct {
        state: @import("../mcp_host/runtime.zig").State,
        needs_login: bool,
        signed_in: bool,

        fn of(row: mcp_menu.Row) MenuLoadedAs {
            return .{ .state = row.status.state, .needs_login = row.status.needs_login, .signed_in = row.status.signed_in };
        }
    };

    fn startMenuTools(self: *State, name: []const u8) !void {
        if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
        self.stopMenuTools();
        self.host_menu_load +%= 1;
        const open = for (self.host_menu_rows) |row| {
            if (std.mem.eql(u8, row.status.name, name)) break row;
        } else null;
        self.host_menu_loaded = if (open) |row| MenuLoadedAs.of(row) else null;
        const sink = self.host_sink orelse return;
        const a = std.heap.c_allocator;
        const job = try a.create(MenuToolsJob);
        errdefer a.destroy(job);
        job.* = .{ .state = self, .load = self.host_menu_load, .name = try a.dupe(u8, name) };
        errdefer a.free(job.name);
        _ = self.host_verbs.fetchAdd(1, .acq_rel);
        errdefer _ = self.host_verbs.fetchSub(1, .acq_rel);
        sink.mutex.lockUncancelable(io_mod.getIo());
        sink.menu_job = job;
        sink.mutex.unlock(io_mod.getIo());
        const thread = std.Thread.spawn(.{}, MenuToolsJob.run, .{job}) catch |err| {
            sink.mutex.lockUncancelable(io_mod.getIo());
            sink.menu_job = null;
            sink.mutex.unlock(io_mod.getIo());
            return err;
        };
        thread.detach();
    }

    fn stopMenuTools(self: *State) void {
        if (self.host_sink) |sink| {
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.menu_job) |job| job.cancel.store(true, .release);
            sink.menu_job = null;
            if (sink.menu_tools) |*done| done.arena.deinit();
            sink.menu_tools = null;
        }
        if (self.host_menu_tools_arena) |*arena| arena.deinit();
        self.host_menu_tools_arena = null;
        self.host_menu_tools = .loading;
    }

    fn takeMenuTools(self: *State) bool {
        const sink = self.host_sink orelse return false;
        sink.mutex.lockUncancelable(io_mod.getIo());
        const done = sink.menu_tools orelse {
            sink.mutex.unlock(io_mod.getIo());
            return false;
        };
        sink.menu_tools = null;
        sink.mutex.unlock(io_mod.getIo());
        if (done.load != self.host_menu_load) {
            done.arena.deinit();
            return false;
        }
        if (self.host_menu_tools_arena) |*old| old.deinit();
        self.host_menu_tools_arena = done.arena;
        self.host_menu_tools = done.tools;
        return true;
    }

    const MenuToolsJob = struct {
        state: *State,
        load: usize,
        name: []const u8,
        cancel: std.atomic.Value(bool) = .init(false),

        fn run(job: *MenuToolsJob) void {
            const a = std.heap.c_allocator;
            const self = job.state;
            defer {
                a.free(job.name);
                a.destroy(job);
                _ = self.host_verbs.fetchSub(1, .acq_rel);
            }
            var arena: std.heap.ArenaAllocator = .init(a);
            const tools = job.list(arena.allocator()) catch |err| switch (err) {
                error.OutOfMemory => mcp_menu.Tools{ .failed = "fx ran out of memory" },
                else => mcp_menu.Tools{ .failed = "the server stopped answering" },
            };
            const sink = self.host_sink orelse return arena.deinit();
            sink.mutex.lockUncancelable(io_mod.getIo());
            defer sink.mutex.unlock(io_mod.getIo());
            if (sink.menu_job != job) return arena.deinit();
            sink.menu_job = null;
            if (sink.menu_tools) |*old| old.arena.deinit();
            sink.menu_tools = .{ .load = job.load, .arena = arena, .tools = tools };
        }

        fn list(job: *MenuToolsJob, arena: Allocator) !mcp_menu.Tools {
            const lease = job.state.leaseHost() orelse return .{ .failed = "MCP isn't running" };
            defer lease.deinit();
            return switch (try lease.host.runtime.tools(arena, job.name, &job.cancel)) {
                .tools => |found| blk: {
                    const out = try arena.alloc(mcp_menu.Tool, found.len);
                    for (found, out) |t, *o| o.* = .{ .name = t.name, .description = (try mcp_verbs.toolDescription(arena, t.raw)) orelse "" };
                    break :blk .{ .ready = out };
                },
                .needs_login => .needs_login,
                .failed => |reason| .{ .failed = reason },
                .unknown_server => .{ .failed = "it's no longer configured" },
            };
        }
    };

    pub fn wire(self: *State, tc: *tool_runtime.Context) void {
        if (!self.hasHost()) return;
        mcp_host.Catalog.wireVia(State, self, tc);
    }

    fn hasHost(self: *State) bool {
        self.host_mutex.lockUncancelable(io_mod.getIo());
        defer self.host_mutex.unlock(io_mod.getIo());
        return self.host != null;
    }

    pub fn acquireCatalog(self: *State) ?*mcp_host.Catalog {
        const lease = self.leaseHost() orelse return null;
        return &lease.host.catalog;
    }

    pub fn releaseCatalog(self: *State, catalog: *mcp_host.Catalog) void {
        const host_of_catalog: *mcp_host.Host = @fieldParentPtr("catalog", catalog);
        self.releaseHost(host_of_catalog);
    }

    pub fn snapshotToolNames(
        self: *State,
        alloc: Allocator,
    ) ![][]u8 {
        if (self.leaseHost()) |l| {
            defer l.deinit();
            return l.host.catalog.snapshotToolNames(alloc);
        }
        return alloc.alloc([]u8, 0);
    }

    pub fn snapshotAccessView(
        self: *State,
        alloc: Allocator,
        owner_id: []const u8,
        parent_id: []const u8,
    ) !?mcp_access.View {
        if (self.leaseHost()) |l| {
            defer l.deinit();
            return try l.host.catalog.snapshotAccessView(alloc, owner_id, parent_id);
        }
        return null;
    }

    pub fn serverNames(self: *State, alloc: Allocator) ![]const []const u8 {
        const l = self.leaseHost() orelse return &.{};
        defer l.deinit();
        return l.host.catalog.serverNames(alloc);
    }

    pub fn deinitForProcessExit(self: *State) void {
        self.process_exiting.store(true, .release);
        self.destroyHost();
    }

    pub fn deinit(self: *State) void {
        self.destroyHost();
        self.* = .{};
    }

    pub fn takeStartupTrustNotice(self: *State, alloc: Allocator, workspace_root: []const u8) Allocator.Error!?[]const u8 {
        if (self.trust_line_checked) return null;
        const lease = self.leaseHost() orelse {
            if (self.host_load != null) self.trust_line_checked = true;
            return null;
        };
        defer lease.deinit();
        self.trust_line_checked = true;
        const servers = lease.host.runtime.servers();
        if (!needsTrustLine(servers)) return null;
        var paths = try resolveTrustPaths(alloc);
        defer paths.deinit(alloc);
        if (trustRefusal(workspace_root, paths.home, paths.profile_root, servers) != null) return null;
        return startup_trust_notice;
    }
};

pub const startup_trust_notice = "This repo contains .mcp.json – it's ignored until you trust this folder. Run /trust.";

pub const TrustRefusal = enum { special_folder, no_servers };

pub fn trustRefusal(
    workspace_root: []const u8,
    home: ?[]const u8,
    profile_root: ?[]const u8,
    servers: []const mcp_config.Server,
) ?TrustRefusal {
    const ws = trimTrailingSlashes(workspace_root);
    if (std.mem.eql(u8, ws, "/")) return .special_folder;
    if (home) |h| {
        if (isStrictParent(ws, trimTrailingSlashes(h))) return .special_folder;
    }
    if (profile_root) |p| {
        if (isSameOrInside(trimTrailingSlashes(p), ws)) return .special_folder;
    }
    for (servers) |s| {
        if (s.source == .workspace) return null;
    }
    return .no_servers;
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    if (path.len == 0) return "";
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

fn isSameOrInside(root: []const u8, candidate: []const u8) bool {
    if (root.len == 0 or candidate.len == 0) return false;
    if (std.mem.eql(u8, root, "/")) return candidate[0] == '/';
    if (std.mem.eql(u8, root, candidate)) return true;
    return candidate.len > root.len and
        std.mem.startsWith(u8, candidate, root) and
        candidate[root.len] == '/';
}

fn isStrictParent(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return false;
    return isSameOrInside(parent, child);
}

const TrustPaths = struct {
    home: ?[]u8 = null,
    profile_root: ?[]u8 = null,

    fn deinit(self: TrustPaths, alloc: Allocator) void {
        if (self.home) |h| alloc.free(h);
        if (self.profile_root) |p| alloc.free(p);
    }
};

fn realpathOrFallback(alloc: Allocator, path: []const u8) Allocator.Error![]u8 {
    return io_mod.realpathAlloc(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => alloc.dupe(u8, path),
    };
}

fn resolveTrustPaths(alloc: Allocator) Allocator.Error!TrustPaths {
    const home = if (io_mod.homeDir()) |h| try realpathOrFallback(alloc, h) else null;
    errdefer if (home) |h| alloc.free(h);

    const raw_profile = (try profile_paths.activeRoot(alloc, home)) orelse {
        return .{ .home = home, .profile_root = null };
    };
    defer alloc.free(raw_profile);

    const profile_root = io_mod.realpathAlloc(alloc, raw_profile) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => blk: {
            const real_parent = try realpathOrFallback(alloc, profile_paths.rootParent(home orelse ""));
            defer alloc.free(real_parent);
            break :blk try std.Io.Dir.path.join(alloc, &.{ real_parent, profile_paths.rootName() });
        },
    };
    return .{ .home = home, .profile_root = profile_root };
}

pub fn needsTrustLine(servers: []const mcp_config.Server) bool {
    for (servers) |s| {
        if (s.source == .workspace and s.held == .waiting_for_approval) return true;
    }
    return false;
}

pub fn trustFolder(app: anytype) !void {
    _ = app.refreshMcpHostFromFiles(app.screenAgent());
    const refusal = blk: {
        const lease = app.mcp.leaseHost();
        defer if (lease) |l| l.deinit();
        const servers: []const mcp_config.Server = if (lease) |l| l.host.runtime.servers() else &.{};
        var paths = try resolveTrustPaths(app.alloc);
        defer paths.deinit(app.alloc);
        break :blk trustRefusal(app.workspace_root, paths.home, paths.profile_root, servers);
    };
    if (refusal) |r| {
        try writeTrustRefusal(app, r);
        return;
    }
    try trustFolderWithAttempt(app, config_runtime.attemptProjectMcpMutation(app.alloc, app.workspace_root, .approve_all));
}

pub fn writeTrustRefusal(app: anytype, refusal: TrustRefusal) !void {
    try app.writeDomainNotice(.{
        .topic = "mcp",
        .tone = .neutral,
        .body = switch (refusal) {
            .special_folder => "fx doesn't trust this folder as a whole. Approve one server with /mcp approve NAME.",
            .no_servers => "This folder's .mcp.json has no servers to trust.",
        },
    }, true);
}

pub fn trustFolderWithAttempt(app: anytype, attempt_value: config_runtime.CommitAttempt) !void {
    var attempt = attempt_value;
    defer attempt.deinit(app.alloc);
    switch (attempt) {
        .failure => |f| {
            debug_trace.logf("mcp", "MCP trust folder failed reason={s}", .{@errorName(f.err)});
            const message = try app.alloc.print(
                "Couldn't trust this folder: {s}. Check that {s} is writable, then run /trust again.",
                .{ mcp_verbs.describe(f.err), profile_paths.displayText("~/.fx/settings.json") },
            );
            defer app.alloc.free(message);
            try app.writeDomainNotice(.{ .topic = "mcp", .tone = .warning, .body = message }, true);
            return;
        },
        .outcome => {},
    }
    app.mcp.host_reload_requested.store(true, .release);
    if (comptime @hasDecl(@TypeOf(app.*), "applyMcpHostReload")) {
        app.applyMcpHostReload(app.screenAgent());
    }
    try app.writeDomainNotice(.{
        .topic = "mcp",
        .tone = .neutral,
        .body = "Trusted this folder. fx starts the servers in its .mcp.json now, and servers added later when fx next starts.",
    }, true);
}

const fake_server = @import("../mcp_host/fake_server.zig");

const sh_line = "#!/bin/sh\n";

const swap_script = blk: {
    if (!std.mem.startsWith(u8, fake_server.script, sh_line)) @compileError("the fake server script no longer starts with a shell line");
    break :blk sh_line ++ "printf '%s' \"$$\" > \"$0.pid\"\n" ++ fake_server.script[sh_line.len..] ++ "printf x >> \"$0.gone\"\n";
};

const swap_poll_ms = 10;
const swap_ready_limit_ms = 10_000;
const swap_watch_ms = 800;
const swap_stop_limit_ms = 30_000;
const swap_killed_limit_ms = 10_000;

fn swapHostConfigs(f: *const fake_server.Fixture) [1]mcp_contract.McpServerConfig {
    return .{.{ .name = "fake", .command = f.server }};
}

fn startedSwapHost(f: *fake_server.Fixture) !*mcp_host.Host {
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server", .data = swap_script, .flags = .{ .permissions = .executable_file } });
    const configs = swapHostConfigs(f);
    const h = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &f.inherited, f.options(), .{});
    errdefer h.destroy();
    try h.runtime.prepare("fake");
    var waited: usize = 0;
    while (waited < swap_ready_limit_ms) : (waited += swap_poll_ms) {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const statuses = try h.runtime.statuses(arena.allocator());
        if (statuses.len == 1 and statuses[0].state == .ready) return h;
        io_mod.sleep(swap_poll_ms * std.time.ns_per_ms);
    }
    return error.TestServerNeverReady;
}

fn swapServerExited(f: *const fake_server.Fixture) bool {
    const path = std.testing.allocator.print("{s}.gone", .{f.server}) catch return false;
    defer std.testing.allocator.free(path);
    var file = std.Io.Dir.openFileAbsolute(std.testing.io, path, .{}) catch return false;
    file.close(std.testing.io);
    return true;
}

fn swapServerStaysUp(f: *const fake_server.Fixture) bool {
    var waited: usize = 0;
    while (waited < swap_watch_ms) : (waited += swap_poll_ms) {
        if (swapServerExited(f)) return false;
        io_mod.sleep(swap_poll_ms * std.time.ns_per_ms);
    }
    return !swapServerExited(f);
}

fn swapServerPid(f: *const fake_server.Fixture) ?std.posix.pid_t {
    const text = f.tmp.dir.readFileAlloc(std.testing.io, "server.pid", std.testing.allocator, .limited(32)) catch return null;
    defer std.testing.allocator.free(text);
    return onePid(text);
}

fn onePid(text: []const u8) ?std.posix.pid_t {
    const pid = std.fmt.parseInt(std.posix.pid_t, text, 10) catch return null;
    return testing_pid.check(pid) catch null;
}

test "a swap test signals only a pid file that names one process" {
    try std.testing.expectEqual(@as(?std.posix.pid_t, 4242), onePid("4242"));
    for ([_][]const u8{ "1", "0", "-1", "-4242", "", "pid", "4242\n" }) |text| {
        try std.testing.expectEqual(@as(?std.posix.pid_t, null), onePid(text));
    }
}

fn killSwapServer(f: *const fake_server.Fixture) bool {
    if (swapServerExited(f)) return false;
    const pid = swapServerPid(f) orelse return false;
    std.posix.kill(pid, .KILL) catch return false;
    return true;
}

const SwapTest = struct {
    f: fake_server.Fixture,
    state: State,
    old: *mcp_host.Host,
    next: *mcp_host.Host,
    swapped: bool,
    stop_limit_ms: u32,
    kill_limit_ms: u32,
    kills: u32,
    stuck: bool,

    fn init(t: *SwapTest) !void {
        try std.testing.expect(mcp_host.retiredGoneWithin(swap_stop_limit_ms));
        try t.f.init();
        errdefer t.f.deinit();
        t.state = .{};
        t.old = try startedSwapHost(&t.f);
        errdefer t.old.destroy();
        const configs = swapHostConfigs(&t.f);
        t.next = try mcp_host.Host.create(std.testing.allocator, std.testing.io, &configs, &t.f.inherited, t.f.options(), .{});
        t.state.host = t.old;
        t.swapped = false;
        t.stop_limit_ms = swap_stop_limit_ms;
        t.kill_limit_ms = swap_killed_limit_ms;
        t.kills = 0;
        t.stuck = false;
    }

    fn deinit(t: *SwapTest) void {
        switch (t.endHosts()) {
            .gone => {},
            .server_ended => std.debug.panic("a retired host's server was still up after the test, and the test ended it", .{}),
            .server_up => std.debug.panic("a retired host's server was still up after the test", .{}),
        }
        t.f.deinit();
    }

    const Ended = enum {
        gone,
        server_ended,
        server_up,
    };

    fn killServer(t: *SwapTest) bool {
        t.kills += 1;
        return killSwapServer(&t.f);
    }

    fn endHosts(t: *SwapTest) Ended {
        const killed = t.stuck and t.killServer();
        if (!t.swapped) t.next.destroy();
        t.state.replaceHost(null);
        if (mcp_host.retiredGoneWithin(if (t.stuck) t.kill_limit_ms else t.stop_limit_ms)) return .gone;
        if (t.stuck) return if (killed) .server_ended else .server_up;
        return if (t.killServer()) .server_ended else .server_up;
    }

    fn swap(t: *SwapTest) void {
        t.swapped = true;
        t.state.replaceHost(t.next);
    }

    fn expectOldStopped(t: *SwapTest) !void {
        t.stuck = !mcp_host.retiredGoneWithin(t.stop_limit_ms);
        try std.testing.expect(!t.stuck);
        try std.testing.expect(swapServerExited(&t.f));
    }
};

test "a host swap with a lease held keeps the old host until the last release, and the new host takes new leases" {
    var t: SwapTest = undefined;
    try t.init();
    defer t.deinit();
    var lease: ?State.HostLease = null;
    defer if (lease) |l| l.deinit();
    var fresh: ?State.HostLease = null;
    defer if (fresh) |l| l.deinit();

    lease = t.state.leaseHost();
    try std.testing.expect(lease.?.host == t.old);
    t.swap();

    try std.testing.expect(swapServerStaysUp(&t.f));
    try std.testing.expectEqual(@as(usize, 1), t.old.leases);
    try std.testing.expect(t.old.retired);

    fresh = t.state.leaseHost();
    try std.testing.expect(fresh.?.host == t.next);
    fresh.?.deinit();
    fresh = null;
    try std.testing.expectEqual(@as(usize, 0), t.next.leases);
    try std.testing.expectEqual(@as(usize, 1), t.old.leases);

    lease.?.deinit();
    lease = null;
    try t.expectOldStopped();
}

test "a host swap with no lease held stops the old host at once" {
    var t: SwapTest = undefined;
    try t.init();
    defer t.deinit();
    var fresh: ?State.HostLease = null;
    defer if (fresh) |l| l.deinit();

    t.swap();
    try t.expectOldStopped();
    fresh = t.state.leaseHost();
    try std.testing.expect(fresh.?.host == t.next);
}

test "a swap test that found its old server stuck ends it by its process id before it stops the hosts" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    try std.testing.expect(swapServerPid(&t.f) != null);

    t.stuck = true;
    const ended = t.endHosts();
    hosts_ended = true;
    const left_by_itself = swapServerExited(&t.f);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.gone, ended);
    try std.testing.expect(!left_by_itself);
}

test "a swap test whose retired host is not gone in time ends its server by its process id and says so" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    try std.posix.kill(swapServerPid(&t.f) orelse return error.TestServerWroteNoPid, .STOP);
    t.stop_limit_ms = 100;

    const ended = t.endHosts();
    hosts_ended = true;
    const gone = mcp_host.retiredGoneWithin(swap_killed_limit_ms);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.server_ended, ended);
    try std.testing.expect(gone);
}

test "a swap test does not signal the pid file of a server that already left" {
    var f: fake_server.Fixture = undefined;
    try f.init();
    defer f.deinit();
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "/bin/sh", "-c", "read line; exit 7" },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(std.testing.io);
    const pid = child.id orelse return error.TestChildHasNoPid;
    const text = try std.testing.allocator.print("{d}", .{pid});
    defer std.testing.allocator.free(text);
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server.pid", .data = text });
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server.gone", .data = "x" });
    try std.testing.expect(swapServerExited(&f));
    try std.testing.expectEqual(@as(?std.posix.pid_t, pid), swapServerPid(&f));

    try std.testing.expect(!killSwapServer(&f));
    child.stdin.?.close(std.testing.io);
    child.stdin = null;
    const term = try child.wait(std.testing.io);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, term);
}

test "a swap test whose stuck server was ended before the stop says so when its retired host is still not gone" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    var lease: ?State.HostLease = null;
    defer if (lease) |l| l.deinit();
    lease = t.state.leaseHost();
    t.swap();
    try std.testing.expect(swapServerPid(&t.f) != null);
    t.stuck = true;
    t.kill_limit_ms = 100;

    const ended = t.endHosts();
    hosts_ended = true;
    const kills = t.kills;
    lease.?.deinit();
    lease = null;
    const gone = mcp_host.retiredGoneWithin(swap_stop_limit_ms);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.server_ended, ended);
    try std.testing.expectEqual(@as(u32, 1), kills);
    try std.testing.expect(gone);
}

test "a swap test whose retired host is not gone in time and that has no process id to end says its server is up" {
    var t: SwapTest = undefined;
    try t.init();
    var hosts_ended = false;
    errdefer if (!hosts_ended) t.deinit();
    var lease: ?State.HostLease = null;
    defer if (lease) |l| l.deinit();
    lease = t.state.leaseHost();
    t.swap();
    try t.f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server.pid", .data = "not a pid" });
    try std.testing.expectEqual(@as(?std.posix.pid_t, null), swapServerPid(&t.f));
    t.stop_limit_ms = 100;

    const ended = t.endHosts();
    hosts_ended = true;
    const kills = t.kills;
    lease.?.deinit();
    lease = null;
    const gone = mcp_host.retiredGoneWithin(swap_stop_limit_ms);
    const left_by_itself = swapServerExited(&t.f);
    t.f.deinit();
    try std.testing.expectEqual(SwapTest.Ended.server_up, ended);
    try std.testing.expectEqual(@as(u32, 1), kills);
    try std.testing.expect(gone);
    try std.testing.expect(left_by_itself);
}

test "the /mcp completions describe an idle server with a saved login as the menu does: not started" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const statuses = [_]mcp_host.Status{
        .{ .name = "saved", .source = .profile, .transport = .http, .state = .idle, .signed_in = true },
        .{ .name = "fresh", .source = .profile, .transport = .http, .state = .idle },
        .{ .name = "up", .source = .profile, .transport = .http, .state = .ready, .tools = 1, .signed_in = true },
        .{ .name = "proj", .source = .workspace, .transport = .stdio, .state = .idle },
    };
    const entries = try State.completionsFor(a, &statuses);
    var described: usize = 0;
    for (entries) |e| {
        const server = if (std.mem.startsWith(u8, e.full, "/mcp show ")) e.full["/mcp show ".len..] else continue;
        described += 1;
        const want: []const u8 = if (std.mem.eql(u8, server, "up")) "ready, 1 tool" else "not started";
        try std.testing.expectEqualStrings(want, e.description.?);
    }
    try std.testing.expectEqual(statuses.len, described);
    var saved_verbs: usize = 0;
    var proj_login = false;
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.full, " saved")) {
            saved_verbs += 1;
            try std.testing.expectEqualStrings("not started", e.description.?);
        }
        if (std.mem.eql(u8, e.full, "/mcp login proj")) proj_login = true;
    }
    try std.testing.expectEqual(@as(usize, 4), saved_verbs);
    try std.testing.expect(!proj_login);
}

test "a typed /mcp login names its server wherever --no-browser goes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { args: []const []const u8, server: ?[]const u8 }{
        .{ .args = &.{ "login", "web" }, .server = "web" },
        .{ .args = &.{ "login", "--no-browser", "web" }, .server = "web" },
        .{ .args = &.{ "login", "web", "--no-browser" }, .server = "web" },
        .{ .args = &.{ "login", "--no-browser" }, .server = null },
        .{ .args = &.{ "login", "web", "docs" }, .server = null },
        .{ .args = &.{ "login", "web", "--json" }, .server = null },
        .{ .args = &.{ "login", "web", "--help" }, .server = null },
        .{ .args = &.{"login"}, .server = null },
        .{ .args = &.{}, .server = null },
        .{ .args = &.{ "logout", "web" }, .server = null },
        .{ .args = &.{ "show", "web" }, .server = null },
    };
    for (cases) |case| {
        const server = try typedLoginServer(arena.allocator(), case.args);
        if (case.server) |want| {
            try std.testing.expectEqualStrings(want, server orelse return error.TestExpectedEqual);
        } else try std.testing.expectEqual(@as(?[]const u8, null), server);
    }
}

test "a typed sign-in prints an address that can't be a link, to copy" {
    var sink: State.HostSink = .{};
    defer sink.deinit();
    const notify = sink.notify();
    sink.markTyped("docs");
    notify.notice(notify.context, .{ .authorize = .{ .server = "docs", .url = "https://a.example/a b\x1b[2J" } });
    try std.testing.expectEqual(@as(usize, 1), sink.notices.items.len);
    const text = sink.notices.items[0].text;
    try std.testing.expect(std.mem.startsWith(u8, text, "Sign in to docs in your browser. If it didn't open, go to:\n  https://a.example/a b"));
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
}

test "a typed sign-in reports in the transcript, any other on the status line" {
    var sink: State.HostSink = .{};
    defer sink.deinit();
    const notify = sink.notify();
    sink.markTyped("docs");
    notify.notice(notify.context, .{ .authorize = .{ .server = "docs", .url = "https://a.example/authorize" } });
    notify.notice(notify.context, .{ .signed_in = "docs" });
    try std.testing.expectEqual(@as(usize, 2), sink.notices.items.len);
    try std.testing.expectEqualStrings(
        "Sign in to docs in your browser. Didn't open? \x1b]8;id=fx-mcp-sign-in;https://a.example/authorize\x1b\\Open the sign-in page\x1b]8;;\x1b\\.",
        sink.notices.items[0].text,
    );
    try std.testing.expectEqualStrings("Signed in to docs.", sink.notices.items[1].text);
    try std.testing.expect(sink.news == null);
    notify.notice(notify.context, .{ .authorize = .{ .server = "docs", .url = "https://a.example/authorize" } });
    try std.testing.expect(sink.sign_in != null);
    notify.notice(notify.context, .{ .sign_in_failed = .{ .server = "docs", .reason = "it said no" } });
    try std.testing.expectEqual(@as(usize, 2), sink.notices.items.len);
    try std.testing.expectEqualStrings("Couldn't sign in to docs: it said no.", sink.news.?);
    try std.testing.expect(sink.sign_in == null);
    notify.notice(notify.context, .{ .needs_login = "docs" });
    try std.testing.expectEqual(@as(usize, 2), sink.notices.items.len);
}

fn writeTestFile(tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| try tmp.dir.createDirPath(io_mod.getIo(), parent);
    var file = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

test "the config stamp follows the MCP config files and project choices, and nothing else" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    const none = configStamp(alloc, home, root);
    try std.testing.expectEqual(none, configStamp(alloc, home, root));
    try writeTestFile(&tmp, "home/.fx/mcp.json", "");
    const blank = configStamp(alloc, home, root);
    try std.testing.expect(blank != none);
    try writeTestFile(&tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    const profile = configStamp(alloc, home, root);
    try std.testing.expect(profile != blank);
    try writeTestFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"p":{"command":"p-server"}}}
    );
    const project = configStamp(alloc, home, root);
    try std.testing.expect(project != profile);

    const unrelated = try alloc.print("{{\"permission_mode\":\"auto\",\"workspaces\":{{\"{s}\":{{\"max_agent_steps\":10}}}}}}", .{root});
    defer alloc.free(unrelated);
    try writeTestFile(&tmp, "home/.fx/settings.json", unrelated);
    try std.testing.expectEqual(project, configStamp(alloc, home, root));

    if (comptime !build_options.libfx) {
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx/mods");
        try tmp.dir.createDirPath(io_mod.getIo(), "src-mod");
        const mods_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.fx/mods");
        defer alloc.free(mods_dir);
        const src_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "src-mod");
        defer alloc.free(src_dir);
        try writeTestFile(&tmp, "src-mod/mod.json", "{\"name\":\"alpha\",\"version\":\"1.0.0\"}");
        try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.add(alloc, mods_dir, "alpha", src_dir));
        const mod_added = configStamp(alloc, home, root);
        try std.testing.expect(mod_added != project);

        try writeTestFile(&tmp, "src-mod/mod.json", "{\"name\":\"alpha\",\"version\":\"2.0.0\"}");
        try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.update(alloc, mods_dir, "alpha", src_dir));
        const mod_updated = configStamp(alloc, home, root);
        try std.testing.expect(mod_updated != mod_added);

        try std.testing.expectEqual(mods_mod.Outcome.ok, try mods_mod.setOn(alloc, mods_dir, "alpha", false));
        const mod_disabled = configStamp(alloc, home, root);
        try std.testing.expect(mod_disabled != mod_updated);
    }

    const approved = try alloc.print("{{\"workspaces\":{{\"{s}\":{{\"" ++ @import("../mcp/project_config.zig").enabled_servers_key ++ "\":[\"p\"]}}}}}}", .{root});
    defer alloc.free(approved);
    try writeTestFile(&tmp, "home/.fx/settings.json", approved);
    var load = try config_runtime.loadProjectMcpChoicesFromHome(alloc, home, root);
    defer load.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), load.choices.approved.len);
    try std.testing.expect(configStamp(alloc, home, root) != project);
}

const TestLoader = struct {
    var loads: usize = 0;
    var fail = false;

    fn load(_: Allocator, _: []const u8, _: tool_dispatch.Registry, _: mcp_host.Extras) anyerror!?*mcp_host.Host {
        loads += 1;
        if (fail) return error.McpConfigInvalidJson;
        return null;
    }
};

test "the host loads again when its config files change outside the session, once per change" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    TestLoader.loads = 0;
    TestLoader.fail = false;
    const registry: tool_dispatch.Registry = .{ .tools = &.{} };
    var state: State = .{};
    defer state.deinit();

    try state.loadHost(TestLoader.load, alloc, home, root, registry, .{});
    try std.testing.expectEqual(@as(usize, 1), TestLoader.loads);
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .files));

    try writeTestFile(&tmp, "home/.fx/mcp.json",
        \\{"mcp":{"linear":{"url":"https://mcp.linear.app/mcp"}}}
    );
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .requested));
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .files));
    try std.testing.expectEqual(@as(usize, 2), TestLoader.loads);
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .files));

    state.host_reload_requested.store(true, .release);
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .requested));
    try std.testing.expectEqual(@as(usize, 3), TestLoader.loads);

    TestLoader.fail = true;
    try writeTestFile(&tmp, "workspace/.mcp.json",
        \\{"mcpServers":{"p":{"command":"p-server"}}}
    );
    try std.testing.expect(state.refreshHost(alloc, home, root, registry, .files));
    try std.testing.expect(!state.refreshHost(alloc, home, root, registry, .files));
    try std.testing.expectEqual(@as(usize, 4), TestLoader.loads);
    const notices = state.takeHostNotices();
    defer {
        for (notices) |n| std.heap.c_allocator.free(n.text);
        std.heap.c_allocator.free(notices);
    }
    try std.testing.expectEqual(@as(usize, 1), notices.len);
    try std.testing.expect(notices[0].warning);
    try std.testing.expectEqualStrings("The MCP config changed, but fx couldn't load it: ~/.fx/mcp.json isn't valid JSON. Your current servers are still active.", notices[0].text);
}
