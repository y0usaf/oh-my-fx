const std = @import("std");
const build_options = @import("build_options");
const builtin = @import("builtin");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const elicitation = @import("../mcp/elicitation.zig");
const runtime_mod = @import("runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const model = @import("model.zig");

const Allocator = std.mem.Allocator;

pub const Runtime = runtime_mod.Runtime;
pub const owner = @import("owner.zig");
pub const Options = runtime_mod.Options;
pub const idleMs = @import("idle_control.zig").idleMs;
pub const Catalog = model.Catalog;
pub const Notify = runtime_mod.Notify;
pub const Notice = runtime_mod.Notice;
pub const Status = runtime_mod.Status;
pub const signalServersForExit = runtime_mod.signalServersForExit;
pub const waitRetired = runtime_mod.waitRetired;
pub const retiredGoneWithin = runtime_mod.retiredGoneWithin;
pub const menu = @import("menu.zig");
pub const sign_in_events = @import("sign_in_events.zig");

pub const Extras = struct {
    questions: elicitation.Capabilities = .{},
    notify: ?runtime_mod.Notify = null,
    slash_commands: bool = false,
    reuse: ?*Host = null,
};

pub const LoadFn = *const fn (
    gpa: Allocator,
    workspace_root: []const u8,
    builtins: tool_dispatch.Registry,
    extras: Extras,
) anyerror!?*Host;

const DestroyHold = struct {
    host: *const Host,
    io: std.Io,
    reached: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    done: std.Io.Event = .unset,
};

var destroy_hold: if (builtin.is_test) ?*DestroyHold else void = if (builtin.is_test) null else {};

pub const Host = struct {
    gpa: Allocator,
    runtime: Runtime,
    catalog: Catalog,
    notes: []const []const u8 = &.{},
    notes_mutex: std.Io.Mutex = .init,
    leases: usize = 0,
    retired: bool = false,

    pub fn create(
        gpa: Allocator,
        io: std.Io,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        options: Options,
        builtins: tool_dispatch.Registry,
    ) !*Host {
        const h = try gpa.create(Host);
        errdefer gpa.destroy(h);
        h.gpa = gpa;
        h.notes = &.{};
        h.notes_mutex = .init;
        h.leases = 0;
        h.retired = false;
        try h.runtime.start(gpa, io, configs, inherited, options);
        errdefer h.runtime.deinit();
        try h.catalog.init(gpa, io, &h.runtime, builtins);
        return h;
    }

    pub fn destroy(h: *Host) void {
        const gpa = h.gpa;
        freeNotes(gpa, h.notes);
        h.catalog.deinit();
        const was_retired = h.runtime.teardown();
        const hold: ?*DestroyHold = if (builtin.is_test) if (destroy_hold) |d| if (d.host == h) d else null else null else null;
        if (hold) |d| {
            d.reached.set(d.io);
            d.release.waitUncancelable(d.io);
        }
        gpa.destroy(h);
        if (was_retired) runtime_mod.retireEnded();
        if (hold) |d| d.done.set(d.io);
    }

    pub fn reload(
        h: *Host,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        notes: []const []const u8,
    ) !void {
        return h.reloadWithPins(configs, inherited, notes, if (build_options.libfx) .{} else null, if (build_options.libfx) .{} else null);
    }

    pub fn reloadWithPins(
        h: *Host,
        configs: []const mcp_contract.McpServerConfig,
        inherited: *const std.process.Environ.Map,
        notes: []const []const u8,
        mod_pins: runtime_mod.ModPinsArg,
        mods_root: runtime_mod.ModsRootArg,
    ) !void {
        h.notes_mutex.lockUncancelable(h.runtime.io);
        const old = h.notes;
        h.notes = notes;
        h.notes_mutex.unlock(h.runtime.io);
        freeNotes(h.gpa, old);
        try h.catalog.reload(try h.runtime.reloadWithPins(configs, inherited, mod_pins, mods_root));
    }

    fn freeNotes(gpa: Allocator, notes: []const []const u8) void {
        for (notes) |note| gpa.free(note);
        gpa.free(notes);
    }

    pub fn retire(h: *Host) void {
        h.runtime.retire();
    }

    pub fn stop(h: *Host) void {
        h.retire();
        if (comptime builtin.single_threaded) return h.destroy();
        const thread = std.Thread.spawn(.{}, destroy, .{h}) catch |err| {
            debug_trace.logf("mcp", "MCP host stopped in place err={s}", .{@errorName(err)});
            return h.destroy();
        };
        thread.detach();
    }
};

test {
    _ = model;
    _ = runtime_mod;
}

test "a retired host is counted as gone only after it is freed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    const h = try Host.create(alloc, io, &.{}, &env, .{ .client_version = "test", .credentials = .{ .detect = "" } }, .{});
    var hold: DestroyHold = .{ .host = h, .io = io };
    destroy_hold = &hold;
    defer destroy_hold = null;
    var stopped = false;
    defer if (stopped) hold.done.waitUncancelable(io);
    var released = false;
    defer if (!released) hold.release.set(io);

    h.stop();
    stopped = true;
    hold.reached.waitUncancelable(io);
    try std.testing.expect(!retiredGoneWithin(0));

    hold.release.set(io);
    released = true;
    try std.testing.expect(retiredGoneWithin(30_000));
}
