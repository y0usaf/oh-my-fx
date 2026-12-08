const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const cli_flags = @import("../../cli/cli_flags.zig");
const flags = @import("../flags.zig");
const command_specs = @import("../../slash_commands/command_specs.zig");
const io_mod = @import("../../shared/io.zig");
const reply = @import("reply.zig");
const sandbox = @import("sandbox.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const sync = @import("sync.zig");

const Allocator = std.mem.Allocator;

pub const host_key_bytes: usize = 8;
const name_random_bytes: usize = 6;
pub const sweep_age_ms: i64 = 60 * 60 * 1000;
pub const sweep_list_limit: usize = 200;
pub const kept_runs: usize = 20;
pub const runs_dir = "runs";
const max_name_bytes: usize = 256;

pub const Network = union(enum) {
    deny_all,
    allow_all,
    custom: []const []const u8,
};

pub const Parsed = union(enum) {
    policy: Network,
    unknown_argument: []const u8,
};

const network_options = command_specs.packOptions(&.{
    .{ .flag = "--network <mode>", .description = "deny-all, the default, or allow-all" },
    .{ .flag = "--allow-domain <domain>", .description = "a domain the sandbox may reach; repeat for each" },
});

const NetworkFlag = enum { network, allow_domain };

const network_ids = cli_flags.idTable(NetworkFlag, network_options);

pub fn parseNetwork(arena: Allocator, args: []const []const u8) Allocator.Error!Parsed {
    const words = try flags.sentinelWords(arena, args);
    var parser = cli_flags.Parser.init(network_options, words);
    var mode: ?Network = null;
    var domains: std.ArrayList([]const u8) = .empty;
    while (true) {
        const before = parser.index;
        const item = parser.next() catch return .{ .unknown_argument = args[parser.index - 1] };
        const found = item orelse break;
        switch (found) {
            .positional => |word| {
                if (parser.options_ended) return .{ .unknown_argument = "--" };
                return .{ .unknown_argument = word };
            },
            .option => |match| {
                const flag = network_ids[match.index].?;
                const name = cli_flags.flagName(network_options.flag(match.index));
                if (parser.index - before == 1) return .{ .unknown_argument = args[before] };
                const text = match.value.?;
                switch (flag) {
                    .network => {
                        if (mode != null or domains.items.len > 0) return .{ .unknown_argument = name };
                        mode = if (std.mem.eql(u8, text, "deny-all"))
                            Network.deny_all
                        else if (std.mem.eql(u8, text, "allow-all"))
                            Network.allow_all
                        else
                            return .{ .unknown_argument = text };
                    },
                    .allow_domain => {
                        if (mode != null or text.len == 0) return .{ .unknown_argument = name };
                        try domains.append(arena, text);
                    },
                }
            },
        }
    }
    if (parser.options_ended) return .{ .unknown_argument = "--" };
    if (domains.items.len > 0) return .{ .policy = .{ .custom = domains.items } };
    return .{ .policy = mode orelse .deny_all };
}

pub fn body(network: Network) sandbox.NetworkBody {
    return switch (network) {
        .deny_all => .{ .mode = "deny-all" },
        .allow_all => .{ .mode = "allow-all" },
        .custom => |domains| .{ .mode = "custom", .allowedDomains = domains },
    };
}

pub fn hostKey(arena: Allocator, user_id: []const u8, hostname: []const u8) Allocator.Error![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(user_id);
    hasher.update("\n");
    hasher.update(hostname);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return arena.dupe(u8, hex[0..host_key_bytes]);
}

pub fn namePrefix(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    return fmt_rt.allocPrint(arena, "fx-iso-{s}-", .{key});
}

pub fn newSandboxName(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    var bytes: [name_random_bytes]u8 = undefined;
    io_mod.getIo().random(&bytes);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return fmt_rt.allocPrint(arena, "fx-iso-{s}-{s}", .{ key, hex[0..] });
}

pub const Listed = struct {
    name: []const u8,
    created_ms: i64,
    status: ?[]const u8,
};

pub const ListPage = struct {
    items: []const Listed,
    next: ?[]const u8,
};

pub fn parseListPage(arena: Allocator, bytes: []const u8) reply.ParseError!ListPage {
    const object = try reply.objectOf(try reply.parseRoot(arena, bytes));
    const array = switch (object.get("sandboxes") orelse return error.BadReply) {
        .array => |items| items,
        else => return error.BadReply,
    };
    var items: std.ArrayList(Listed) = .empty;
    for (array.items) |value| {
        const entry = try reply.objectOf(value);
        const name = try reply.requiredText(arena, entry.get("name"), max_name_bytes);
        const created_ms = switch (entry.get("createdAt") orelse return error.BadReply) {
            .integer => |ms| ms,
            else => return error.BadReply,
        };
        const status: ?[]const u8 = switch (entry.get("status") orelse .null) {
            .null => null,
            else => try reply.requiredText(arena, entry.get("status"), max_name_bytes),
        };
        try items.append(arena, .{ .name = name, .created_ms = created_ms, .status = status });
    }
    return .{ .items = items.items, .next = try cursorOf(arena, object.get("pagination")) };
}

fn cursorOf(arena: Allocator, pagination: ?std.json.Value) reply.ParseError!?[]const u8 {
    const object = try reply.objectOf(pagination orelse return null);
    return switch (object.get("next") orelse return null) {
        .null => null,
        .integer => |number| try fmt_rt.allocPrint(arena, "{d}", .{number}),
        .string => |text| if (text.len == 0) null else try arena.dupe(u8, text),
        else => return error.BadReply,
    };
}

pub fn shouldDelete(item: Listed, prefix: []const u8, now_ms: i64) bool {
    const status = item.status orelse return false;
    return std.mem.startsWith(u8, item.name, prefix) and
        !std.mem.eql(u8, status, "running") and
        now_ms - item.created_ms > sweep_age_ms;
}

pub fn sweep(arena: Allocator, ctx: *sandbox.Context, prefix: []const u8, now_ms: i64) void {
    var cursor: ?[]const u8 = null;
    var seen: usize = 0;
    while (seen < sweep_list_limit) {
        const response = sandbox.listIsolatedPage(ctx, prefix, cursor) catch |err| {
            debug_trace.logf("remote run", "event=sweep_skipped what=isolated reason=list_failed err={s}", .{@errorName(err)});
            return;
        };
        if (response.status != 200) {
            debug_trace.logf("remote run", "event=sweep_skipped what=isolated reason=list_refused status={d}", .{response.status});
            return;
        }
        const page = parseListPage(arena, response.body) catch |err| {
            debug_trace.logf("remote run", "event=sweep_skipped what=isolated reason=list_unreadable err={s}", .{@errorName(err)});
            return;
        };
        if (page.items.len == 0) return;
        for (page.items) |item| {
            if (seen >= sweep_list_limit) return;
            seen += 1;
            if (shouldDelete(item, prefix, now_ms)) sandbox.deleteSandboxNamed(ctx, item.name) catch |err| debug_trace.logf("remote run", "event=sweep_failed what=isolated_sandbox reason={s}", .{@errorName(err)});
        }
        cursor = page.next orelse return;
    }
}

pub const RunEntry = struct {
    name: []const u8,
    mtime_ms: i64,
};

pub fn runsToDelete(runs: []RunEntry) []RunEntry {
    if (runs.len <= kept_runs) return runs[0..0];
    var index: usize = 1;
    while (index < runs.len) : (index += 1) {
        var at = index;
        while (at > 0 and runs[at - 1].mtime_ms < runs[at].mtime_ms) : (at -= 1) {
            std.mem.swap(RunEntry, &runs[at - 1], &runs[at]);
        }
    }
    return runs[kept_runs..];
}

pub fn pruneRuns(arena: Allocator, state_dir: *io_mod.VerifiedDir) void {
    const io = io_mod.getIo();
    var runs = state_dir.dir.openDir(io, runs_dir, .{ .iterate = true }) catch return;
    defer runs.close(io);
    var found: std.ArrayList(RunEntry) = .empty;
    var entries = runs.iterate();
    while (entries.next(io) catch return) |entry| {
        if (entry.kind != .directory) continue;
        const stat = runs.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        const name = arena.dupe(u8, entry.name) catch return;
        const mtime_ms = @divFloor(sync.mtimeNs(stat), 1_000_000);
        found.append(arena, .{ .name = name, .mtime_ms = mtime_ms }) catch return;
    }
    for (runsToDelete(found.items)) |old| runs.deleteTree(io, old.name) catch {};
}

pub fn openRunFolder(arena: Allocator, state_dir: *io_mod.VerifiedDir, run_id: []const u8) !std.Io.Dir {
    const io = io_mod.getIo();
    const path = try arena.print("{s}/{s}", .{ runs_dir, run_id });
    try state_dir.dir.createDirPath(io, path);
    return state_dir.dir.openDir(io, path, .{ .iterate = true });
}

const testing = std.testing;
