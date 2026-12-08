const std = @import("std");
const build_options = @import("build_options");
const profile_paths = @import("../shared/profile_paths.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const doctor_runtime = @import("../cli/doctor_runtime.zig");
const io_mod = @import("../shared/io.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const mode_contract = @import("../modes/mode_contract.zig");
const host_target = @import("../hosts/target.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const permissions = @import("../permissions/permissions.zig");
const session_codec = @import("../session/session_codec.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const session_json = @import("../session/session_json.zig");
const compactor = @import("../compactor/compactor.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const session_store = @import("../session/session_store.zig");
const session_list_text = @import("session_list_text.zig");
const usage = @import("../../usage/usage.zig");
const local_time = @import("../shared/local_time.zig");
const text_utils = @import("../shared/text_utils.zig");
const display_width = @import("../shared/display_width.zig");
const types = @import("../shared/types.zig");
const update_notes = @import("../upgrade/update_notes.zig");
const update_target = @import("../upgrade/update_target.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const settings_entries = @import("../config/settings_entries.zig");
const settings_keys = @import("../config/settings_keys.zig");
const folder_trust = @import("../hooks_host/hooks_host.zig").folder_trust;

const Allocator = std.mem.Allocator;

fn providerDisplayName(provider: *const model_provider.ProviderId) []const u8 {
    return if (provider.* == .configured) provider.label() else provider_catalog.label(provider.*);
}

fn permissionModeLabel(mode: types.PermissionMode) []const u8 {
    return permissions.permissionModeLabel(mode);
}

pub const OutputFormat = enum {
    text,
    json,
};

const OmitStr = struct { v: ?[]const u8 };
const EmptyNullStr = struct { v: []const u8 };
const RawJson = struct { v: ?[]const u8 };
const OptU64Null = struct { v: ?u64 };
const OptU64Omit = struct { v: ?u64 };
const OptI64Null = struct { v: ?i64 };
const NzU64 = struct { v: u64 };
const TrueOnly = struct { v: bool };
const SecondsMs = struct { v: u32 };
const SafeStr = struct { v: []const u8 };
const OmitSafeStr = struct { v: ?[]const u8 };
const PathSafe = struct { v: []const u8 };

fn strVal(v: []const u8) []const u8 {
    return v;
}
fn optStr(v: ?[]const u8) ?[]const u8 {
    return v;
}
fn omitStr(v: ?[]const u8) OmitStr {
    return .{ .v = v };
}
fn emptyNullStr(v: []const u8) EmptyNullStr {
    return .{ .v = v };
}
fn rawJson(v: ?[]const u8) RawJson {
    return .{ .v = v };
}
fn u64Val(v: u64) u64 {
    return v;
}
fn optU64Omit(v: ?u64) OptU64Omit {
    return .{ .v = v };
}
fn optI64Null(v: ?i64) OptI64Null {
    return .{ .v = v };
}
fn nzU64(v: u64) NzU64 {
    return .{ .v = v };
}
fn trueOnly(v: bool) TrueOnly {
    return .{ .v = v };
}
fn secondsMs(v: u32) SecondsMs {
    return .{ .v = v };
}
fn safeStr(v: []const u8) SafeStr {
    return .{ .v = v };
}
fn omitSafeStr(v: ?[]const u8) OmitSafeStr {
    return .{ .v = v };
}
fn pathSafe(v: []const u8) PathSafe {
    return .{ .v = v };
}

noinline fn writeDecU64(w: *std.Io.Writer, value: u64) !void {
    var buf: [24]u8 = undefined;
    var n = value;
    var i: usize = buf.len;
    while (true) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
    try w.writeAll(buf[i..]);
}

noinline fn writeDecI64(w: *std.Io.Writer, value: i64) !void {
    if (value < 0) {
        try w.writeByte('-');
        try writeDecU64(w, @as(u64, @intCast(-@as(i128, value))));
        return;
    }
    try writeDecU64(w, @intCast(value));
}

noinline fn writeBool(w: *std.Io.Writer, value: bool) !void {
    try w.writeAll(if (value) "true" else "false");
}

noinline fn writeSafe(w: *std.Io.Writer, value: []const u8) !void {
    try w.print("{f}", .{text_utils.terminalSafe(value)});
}

noinline fn writeJsonStr(w: *std.Io.Writer, value: []const u8, stringify: bool) !void {
    if (stringify) {
        var jw: std.json.Stringify = .{ .writer = w };
        try jw.write(value);
        return;
    }
    try text_utils.writeJsonCompact(value, w);
}

noinline fn writeStrArrayJson(w: *std.Io.Writer, items: []const []const u8, stringify: bool) !void {
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonStr(w, item, stringify);
    }
    try w.writeByte(']');
}

const FieldKind = enum(u8) {
    str,
    opt_str_null,
    omit_str,
    empty_null_str,
    raw_json,
    json_val,
    u8,
    u16,
    u32,
    u64,
    i64,
    f64,
    opt_u64_null,
    opt_u64_omit,
    opt_i64_null,
    nz_u64,
    boolean,
    true_only,
    seconds_ms,
    str_list,
    opt_str_list_null,
    safe_str,
    omit_safe_str,
    path_safe,
};

fn fieldKindFor(comptime T: type) FieldKind {
    return switch (T) {
        []const u8, []u8, [:0]const u8 => .str,
        ?[]const u8, ?[]u8, ?[:0]const u8 => .opt_str_null,
        OmitStr => .omit_str,
        EmptyNullStr => .empty_null_str,
        RawJson => .raw_json,
        std.json.Value => .json_val,
        u8 => .u8,
        u16 => .u16,
        u32 => .u32,
        u64 => .u64,
        usize => if (@sizeOf(usize) == 8) .u64 else .u32,
        i64 => .i64,
        f64 => .f64,
        OptU64Null => .opt_u64_null,
        OptU64Omit => .opt_u64_omit,
        OptI64Null => .opt_i64_null,
        NzU64 => .nz_u64,
        bool => .boolean,
        TrueOnly => .true_only,
        SecondsMs => .seconds_ms,
        []const []const u8 => .str_list,
        ?[]const []const u8 => .opt_str_list_null,
        SafeStr => .safe_str,
        OmitSafeStr => .omit_safe_str,
        PathSafe => .path_safe,
        else => @compileError("unsupported output_contracts field type: " ++ @typeName(T)),
    };
}

fn fieldStream(comptime Row: type) []const u8 {
    const info = @typeInfo(Row).@"struct";
    comptime var total: usize = 0;
    inline for (info.field_names) |fname| total += 4 + fname.len;
    comptime var out: [total]u8 = undefined;
    comptime var pos: usize = 0;
    inline for (info.field_names, info.field_types) |fname, ftype| {
        const off: u16 = @intCast(@offsetOf(Row, fname));
        out[pos] = @backingInt(fieldKindFor(ftype));
        out[pos + 1] = @truncate(off);
        out[pos + 2] = @truncate(off >> 8);
        out[pos + 3] = @intCast(fname.len);
        @memcpy(out[pos + 4 ..][0..fname.len], fname);
        pos += 4 + fname.len;
    }
    const final = out;
    return &final;
}

const JsonOut = struct {
    w: *std.Io.Writer,
    first: bool = true,
    stringify_strings: bool = false,

    noinline fn key(self: *JsonOut, name: []const u8) !void {
        if (!self.first) try self.w.writeByte(',');
        self.first = false;
        try self.w.writeByte('"');
        try self.w.writeAll(name);
        try self.w.writeAll("\":");
    }

    noinline fn beginObj(self: *JsonOut) !void {
        try self.w.writeByte('{');
        self.first = true;
    }

    noinline fn endObj(self: *JsonOut) !void {
        try self.w.writeByte('}');
        self.first = false;
    }

    noinline fn beginArrayField(self: *JsonOut, name: []const u8) !void {
        try self.key(name);
        try self.w.writeByte('[');
    }

    noinline fn endArray(self: *JsonOut) !void {
        try self.w.writeByte(']');
        self.first = false;
    }

    noinline fn emit(self: *JsonOut, stream: []const u8, base: [*]const u8) !void {
        var pos: usize = 0;
        while (pos < stream.len) {
            const kind: FieldKind = @fromBackingInt(@intCast(stream[pos]));
            const off: usize = @as(usize, stream[pos + 1]) | (@as(usize, stream[pos + 2]) << 8);
            const nlen: usize = stream[pos + 3];
            const n = stream[pos + 4 ..][0..nlen];
            pos += 4 + nlen;
            const p = base + off;
            switch (kind) {
                .str => {
                    try self.key(n);
                    try writeJsonStr(self.w, @as(*align(1) const []const u8, @ptrCast(p)).*, self.stringify_strings);
                },
                .opt_str_null => {
                    try self.key(n);
                    if (@as(*align(1) const ?[]const u8, @ptrCast(p)).*) |v|
                        try writeJsonStr(self.w, v, self.stringify_strings)
                    else
                        try self.w.writeAll("null");
                },
                .omit_str => if (@as(*align(1) const OmitStr, @ptrCast(p)).v) |v| {
                    try self.key(n);
                    try writeJsonStr(self.w, v, self.stringify_strings);
                },
                .empty_null_str => {
                    try self.key(n);
                    const v = @as(*align(1) const EmptyNullStr, @ptrCast(p)).v;
                    if (v.len == 0) try self.w.writeAll("null") else try writeJsonStr(self.w, v, self.stringify_strings);
                },
                .raw_json => {
                    try self.key(n);
                    if (@as(*align(1) const RawJson, @ptrCast(p)).v) |v| try self.w.writeAll(v) else try self.w.writeAll("null");
                },
                .json_val => {
                    try self.key(n);
                    try text_utils.writeJsonCompact(@as(*align(1) const std.json.Value, @ptrCast(p)).*, self.w);
                },
                .u8 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u8, @ptrCast(p)).*);
                },
                .u16 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u16, @ptrCast(p)).*);
                },
                .u32 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u32, @ptrCast(p)).*);
                },
                .u64 => {
                    try self.key(n);
                    try writeDecU64(self.w, @as(*align(1) const u64, @ptrCast(p)).*);
                },
                .i64 => {
                    try self.key(n);
                    try writeDecI64(self.w, @as(*align(1) const i64, @ptrCast(p)).*);
                },
                .f64 => {
                    try self.key(n);
                    try self.w.print("{d}", .{@as(*align(1) const f64, @ptrCast(p)).*});
                },
                .opt_u64_null => {
                    try self.key(n);
                    if (@as(*align(1) const OptU64Null, @ptrCast(p)).v) |v| try writeDecU64(self.w, v) else try self.w.writeAll("null");
                },
                .opt_u64_omit => if (@as(*align(1) const OptU64Omit, @ptrCast(p)).v) |v| {
                    try self.key(n);
                    try writeDecU64(self.w, v);
                },
                .opt_i64_null => {
                    try self.key(n);
                    if (@as(*align(1) const OptI64Null, @ptrCast(p)).v) |v| try writeDecI64(self.w, v) else try self.w.writeAll("null");
                },
                .nz_u64 => {
                    const v = @as(*align(1) const NzU64, @ptrCast(p)).v;
                    if (v != 0) {
                        try self.key(n);
                        try writeDecU64(self.w, v);
                    }
                },
                .boolean => {
                    try self.key(n);
                    try writeBool(self.w, @as(*align(1) const bool, @ptrCast(p)).*);
                },
                .true_only => if (@as(*align(1) const TrueOnly, @ptrCast(p)).v) {
                    try self.key(n);
                    try self.w.writeAll("true");
                },
                .seconds_ms => {
                    try self.key(n);
                    try writeSeconds(self.w, @as(*align(1) const SecondsMs, @ptrCast(p)).v);
                },
                .str_list => {
                    try self.key(n);
                    try writeStrArrayJson(self.w, @as(*align(1) const []const []const u8, @ptrCast(p)).*, self.stringify_strings);
                },
                .opt_str_list_null => {
                    try self.key(n);
                    if (@as(*align(1) const ?[]const []const u8, @ptrCast(p)).*) |items|
                        try writeStrArrayJson(self.w, items, self.stringify_strings)
                    else
                        try self.w.writeAll("null");
                },
                .safe_str, .omit_safe_str, .path_safe => unreachable,
            }
        }
    }

    noinline fn emitObj(self: *JsonOut, stream: []const u8, base: [*]const u8) !void {
        try self.beginObj();
        try self.emit(stream, base);
        try self.endObj();
    }

    inline fn fields(self: *JsonOut, row: anytype) !void {
        return self.emit(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn obj(self: *JsonOut, row: anytype) !void {
        return self.emitObj(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }
};

noinline fn emitKv(w: *std.Io.Writer, alloc: Allocator, prefix: []const u8, sep: []const u8, stream: []const u8, base: [*]const u8) !void {
    var pos: usize = 0;
    while (pos < stream.len) {
        const kind: FieldKind = @fromBackingInt(@intCast(stream[pos]));
        const off: usize = @as(usize, stream[pos + 1]) | (@as(usize, stream[pos + 2]) << 8);
        const nlen: usize = stream[pos + 3];
        const n = stream[pos + 4 ..][0..nlen];
        pos += 4 + nlen;
        const p = base + off;
        switch (kind) {
            .str => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try w.writeAll(@as(*align(1) const []const u8, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .safe_str => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSafe(w, @as(*align(1) const SafeStr, @ptrCast(p)).v);
                try w.writeByte('\n');
            },
            .omit_str => if (@as(*align(1) const OmitStr, @ptrCast(p)).v) |v| {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try w.writeAll(v);
                try w.writeByte('\n');
            },
            .omit_safe_str => if (@as(*align(1) const OmitSafeStr, @ptrCast(p)).v) |v| {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSafe(w, v);
                try w.writeByte('\n');
            },
            .path_safe => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSafePath(alloc, w, @as(*align(1) const PathSafe, @ptrCast(p)).v);
                try w.writeByte('\n');
            },
            .u64 => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeDecU64(w, @as(*align(1) const u64, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .i64 => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeDecI64(w, @as(*align(1) const i64, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .opt_u64_omit => if (@as(*align(1) const OptU64Omit, @ptrCast(p)).v) |v| {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeDecU64(w, v);
                try w.writeByte('\n');
            },
            .boolean => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeBool(w, @as(*align(1) const bool, @ptrCast(p)).*);
                try w.writeByte('\n');
            },
            .true_only => if (@as(*align(1) const TrueOnly, @ptrCast(p)).v) {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try w.writeAll("true\n");
            },
            .seconds_ms => {
                try w.writeAll(prefix);
                try w.writeAll(n);
                try w.writeAll(sep);
                try writeSeconds(w, @as(*align(1) const SecondsMs, @ptrCast(p)).v);
                try w.writeByte('\n');
            },
            else => unreachable,
        }
    }
}

inline fn writeKv(w: *std.Io.Writer, alloc: Allocator, prefix: []const u8, sep: []const u8, row: anytype) !void {
    return emitKv(w, alloc, prefix, sep, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
}

pub const usage_exit_code: u8 = 2;

pub const HookStatus = enum { trusted, waiting, changed, disabled };

pub const HookRow = struct {
    id: []const u8,
    event: []const u8,
    matcher: ?[]const u8,
    command: []const u8,
    layer: []const u8,
    file: []const u8,
    status: HookStatus,
};

pub const HookProblem = struct {
    file: []const u8,
    where: []const u8,
    message: []const u8,
};

pub const HookListSnapshot = struct {
    enabled: bool,
    workspace: []const u8,
    trust_refused: bool,
    hooks: []const HookRow = &.{},
    problems: []const HookProblem = &.{},
    checked_files: []const []const u8 = &.{},

    pub fn render(self: HookListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("hook_list"),
            .enabled = self.enabled,
            .workspace = self.workspace,
            .trust_refused = self.trust_refused,
        });
        try j.beginArrayField("hooks");
        for (self.hooks, 0..) |hook, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try writeHookRowFields(&j, hook);
            try j.endObj();
        }
        try j.endArray();
        try j.beginArrayField("problems");
        for (self.problems, 0..) |problem, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(.{
                .file = problem.file,
                .where = problem.where,
                .message = problem.message,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookListSnapshot, alloc: Allocator) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try w.writeAll("Hooks for ");
        try writeSafe(w, self.workspace);
        if (!self.enabled) try w.writeAll(" (experimental.hooks is off: no hook runs)");
        try w.writeByte('\n');
        if (self.hooks.len == 0) {
            try w.writeAll("No hooks for this workspace.\nfx reads hook files from:\n");
            for (self.checked_files) |file| {
                try w.writeAll("  ");
                try writeSafePath(alloc, w, file);
                try w.writeByte('\n');
            }
        } else {
            try writeHookTable(arena_state.allocator(), w, self.hooks);
            try w.writeByte('\n');
            try writeHookSummary(w, self.hooks, self.trust_refused);
        }
        if (self.trust_refused) try w.writeAll("\nThe trust file was refused, so no hook runs. See the problems below.\n");
        if (self.problems.len > 0) {
            try w.writeAll("\nProblems:\n");
            for (self.problems) |problem| {
                try w.writeAll("  ");
                try writeSafePath(alloc, w, problem.file);
                if (problem.where.len > 0) {
                    try w.writeAll(" (");
                    try writeSafe(w, problem.where);
                    try w.writeByte(')');
                }
                try w.writeAll(": ");
                try writeSafe(w, problem.message);
                try w.writeByte('\n');
            }
        }
        return try out.toOwnedSlice();
    }
};

pub const HookShowSnapshot = struct {
    hook: HookRow,
    hook_type: []const u8 = "command",
    timeout_ms: u32,
    on_failure: []const u8,

    pub fn render(self: HookShowSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("hook_show") });
        try j.key("hook");
        try j.beginObj();
        try writeHookRowFields(&j, self.hook);
        try j.fields(.{
            .type = self.hook_type,
            .timeout_seconds = secondsMs(self.timeout_ms),
            .on_failure = self.on_failure,
            .named_files = rawJson("[]"),
            .named_files_dropped = u64Val(0),
        });
        try j.endObj();
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeKv(&out.writer, alloc, "", ": ", .{
            .id = safeStr(self.hook.id),
            .event = self.hook.event,
            .matcher = safeStr(self.hook.matcher orelse "none"),
            .command = safeStr(self.hook.command),
            .layer = self.hook.layer,
            .file = pathSafe(self.hook.file),
            .status = hookStatusText(self.hook),
            .type = self.hook_type,
            .timeout_seconds = secondsMs(self.timeout_ms),
            .on_failure = self.on_failure,
        });
        return try out.toOwnedSlice();
    }
};

pub const HookLogEntry = struct {
    time_ms: i64,
    event: []const u8,
    match: ?[]const u8,
    surface: []const u8,
    session_id: ?[]const u8,
    ran: usize,
    decision: []const u8,
    decided_by: ?[]const u8,
    reason: ?[]const u8,
    notices: usize,
};

pub const HookLogSnapshot = struct {
    file: []const u8,
    entries: []const HookLogEntry = &.{},
    skipped_lines: usize = 0,

    pub fn render(self: HookLogSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookLogSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("hook_log"), .file = self.file });
        try j.beginArrayField("entries");
        for (self.entries, 0..) |entry, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(entry);
        }
        try j.endArray();
        try j.fields(.{ .skipped_lines = self.skipped_lines });
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookLogSnapshot, alloc: Allocator) ![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (self.entries.len == 0) {
            try w.writeAll("No hook has run yet.\nLog: ");
            try writeSafePath(alloc, w, self.file);
            try w.writeByte('\n');
        } else {
            try writeHookLogTable(arena_state.allocator(), w, self.entries);
        }
        if (self.skipped_lines > 0) {
            try writeDecU64(w, self.skipped_lines);
            try w.writeAll(if (self.skipped_lines == 1) " line could not be read.\n" else " lines could not be read.\n");
        }
        return try out.toOwnedSlice();
    }
};

fn writeHookLogTable(arena: Allocator, w: *std.Io.Writer, entries: []const HookLogEntry) !void {
    const header = [_][]const u8{ "TIME", "EVENT", "MATCH", "RAN", "DECISION", "BY" };
    const cells = try arena.alloc([6][]const u8, entries.len + 1);
    cells[0] = header;
    for (entries, 1..) |entry, row| {
        var time_buf: [19]u8 = undefined;
        cells[row] = .{
            try arena.dupe(u8, formatLogTime(&time_buf, entry.time_ms)),
            try safeCell(arena, entry.event),
            try safeCell(arena, entry.match orelse "-"),
            try arena.print("{d}", .{entry.ran}),
            try safeCell(arena, entry.decision),
            try safeCell(arena, entry.decided_by orelse "-"),
        };
    }
    var widths: [6]usize = @splat(0);
    for (cells) |row| for (row, 0..) |cell, column| {
        widths[column] = @max(widths[column], cell.len);
    };
    for (cells, 0..) |row, index| {
        for (row, 0..) |cell, column| {
            try w.writeAll(cell);
            if (column + 1 == row.len) break;
            for (0..widths[column] - cell.len + 2) |_| try w.writeByte(' ');
        }
        try w.writeByte('\n');
        if (index > 0) {
            if (entries[index - 1].reason) |reason| try w.print("  reason: {f}\n", .{text_utils.terminalSafe(reason)});
        }
    }
}

fn formatLogTime(buf: *[19]u8, ms: i64) []const u8 {
    const reading = local_time.local(ms) orelse return "unknown";
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        reading.year,
        reading.month.numeric(),
        reading.day,
        reading.hour,
        reading.minute,
        reading.second,
    }) catch "unknown";
}

pub const HookNoticeRow = struct {
    kind: []const u8,
    hook_id: []const u8,
    text: []const u8,
};

pub const HookTestSnapshot = struct {
    event: []const u8,
    match: ?[]const u8 = null,
    ran: usize,
    trust_refused: bool,
    skipped_waiting: usize = 0,
    decision: []const u8,
    reason: ?[]const u8 = null,
    decided_by: ?[]const u8 = null,
    updated_input: ?[]const u8 = null,
    updated_input_is_json: bool = false,
    additional_context: ?[]const u8 = null,
    continue_reason: ?[]const u8 = null,
    stop_reason: ?[]const u8 = null,
    updated_output: ?[]const u8 = null,
    retry: bool = false,
    notices: []const HookNoticeRow = &.{},

    pub fn render(self: HookTestSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookTestSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("hook_test"),
            .event = self.event,
            .ran = self.ran,
            .decision = self.decision,
            .reason = self.reason,
            .decided_by = self.decided_by,
        });
        try j.key("updated_input");
        if (self.updated_input) |text| {
            if (self.updated_input_is_json) try j.w.writeAll(text) else try text_utils.writeJsonCompact(text, j.w);
        } else {
            try j.w.writeAll("null");
        }
        try j.fields(.{
            .additional_context = self.additional_context,
            .continue_reason = self.continue_reason,
            .stop_reason = self.stop_reason,
            .updated_output = self.updated_output,
            .retry = self.retry,
        });
        try j.beginArrayField("notices");
        for (self.notices, 0..) |notice, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(notice);
        }
        try j.endArray();
        try j.fields(.{
            .trust_refused = self.trust_refused,
            .skipped_waiting = self.skipped_waiting,
        });
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookTestSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (self.ran == 0) {
            try w.writeAll("No hook matched ");
            try w.writeAll(self.event);
            if (self.match) |value| {
                try w.writeAll(" for \"");
                try writeSafe(w, value);
                try w.writeByte('"');
            }
            try w.writeAll(".\n");
            if (self.trust_refused) try w.writeAll("The trust file was refused, so no hook runs.\n");
            try writeSkippedWaiting(w, self.skipped_waiting);
            return try out.toOwnedSlice();
        }
        try w.writeAll("Ran ");
        try writeDecU64(w, self.ran);
        try w.writeAll(if (self.ran == 1) " hook for " else " hooks for ");
        try w.writeAll(self.event);
        try w.writeAll(".\n");
        try writeSkippedWaiting(w, self.skipped_waiting);
        try writeKv(w, alloc, "", ": ", .{
            .decision = self.decision,
            .reason = omitSafeStr(self.reason),
            .decided_by = omitSafeStr(self.decided_by),
            .updated_input = omitSafeStr(self.updated_input),
            .additional_context = omitSafeStr(self.additional_context),
            .continue_reason = omitSafeStr(self.continue_reason),
            .stop_reason = omitSafeStr(self.stop_reason),
            .updated_output = omitSafeStr(self.updated_output),
            .retry = trueOnly(self.retry),
        });
        for (self.notices) |notice| {
            try w.writeAll("notice: ");
            try w.writeAll(notice.kind);
            try w.writeAll(" from ");
            try writeSafe(w, notice.hook_id);
            try w.writeAll(": ");
            try writeSafe(w, notice.text);
            try w.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }
};

noinline fn writeSkippedWaiting(writer: *std.Io.Writer, count: usize) !void {
    if (count == 0) return;
    try writer.writeAll("Skipped ");
    try writeDecU64(writer, count);
    try writer.writeAll(if (count == 1) " waiting hook: fx's own agent runs only trusted hooks.\n" else " waiting hooks: fx's own agent runs only trusted hooks.\n");
}

pub const HookTrustSnapshot = struct {
    trusted: []const []const u8,
    file: []const u8,
    folder: []const u8,
    files: []const folder_trust.ListedFile = &.{},
    mcp: bool = false,

    pub fn render(self: HookTrustSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookTrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("hook_trust"),
            .trusted = self.trusted,
            .file = self.file,
            .folder = self.folder,
        });
        try j.beginArrayField("files");
        for (self.files, 0..) |file, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try j.fields(.{ .path = file.hook_file.path });
            try j.beginArrayField("hooks");
            for (file.hooks, 0..) |hook, hook_index| {
                if (hook_index > 0) try j.w.writeByte(',');
                try j.obj(.{
                    .id = hook.id,
                    .event = hook.event,
                    .matcher = emptyNullStr(hook.matcher),
                    .command = hook.command,
                });
            }
            try j.endArray();
            try j.endObj();
        }
        try j.endArray();
        try j.fields(.{ .mcp = self.mcp });
        try j.endObj();
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookTrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (self.files.len == 0 and !self.mcp) {
            try w.writeAll("No hooks in this folder wait for trust: ");
            try writeSafePath(alloc, w, self.folder);
            try w.writeAll("\n");
            return try out.toOwnedSlice();
        }
        try w.writeAll("Trusted this folder: ");
        try writeSafePath(alloc, w, self.folder);
        try w.writeByte('\n');
        try folder_trust.writeListing(w, self.files);
        if (self.mcp) try w.writeAll("Trusted the servers in .mcp.json.\n");
        try w.writeAll("Saved to ");
        try writeSafePath(alloc, w, self.file);
        try w.writeAll(".\n");
        return try out.toOwnedSlice();
    }
};

pub const HookUntrustSnapshot = struct {
    folder: []const u8,
    removed: bool,
    mcp: bool = false,
    file: []const u8,

    pub fn render(self: HookUntrustSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookUntrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.obj(.{
            .kind = strVal("hook_untrust"),
            .folder = self.folder,
            .removed = self.removed,
            .mcp = self.mcp,
            .file = self.file,
        });
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookUntrustSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        if (!self.removed) {
            try w.writeAll("This folder was not trusted: ");
            try writeSafePath(alloc, w, self.folder);
            try w.writeAll(".\n");
            return try out.toOwnedSlice();
        }
        if (self.mcp) {
            try w.writeAll("Removed the trust of this folder: its hooks and the servers in .mcp.json. They wait for trust again in ");
            try writeSafePath(alloc, w, self.folder);
            try w.writeAll(". Saved to ");
            try writeSafePath(alloc, w, self.file);
            try w.writeAll(".\n");
            return try out.toOwnedSlice();
        }
        try w.writeAll("Removed the trust of this folder: ");
        try writeSafePath(alloc, w, self.folder);
        try w.writeAll(". Its hooks wait for trust again. Saved to ");
        try writeSafePath(alloc, w, self.file);
        try w.writeAll(".\n");
        return try out.toOwnedSlice();
    }
};

pub const HookStateSnapshot = struct {
    id: []const u8,
    disabled: bool,
    file: []const u8,

    pub fn render(self: HookStateSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderJson(self: HookStateSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.obj(.{
            .kind = strVal("hook_state"),
            .id = self.id,
            .disabled = self.disabled,
            .file = self.file,
        });
        return try out.toOwnedSlice();
    }

    fn renderText(self: HookStateSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll(if (self.disabled) "Disabled hook " else "Enabled hook ");
        try writeSafe(w, self.id);
        try w.writeAll(" for this workspace. Saved to ");
        try writeSafePath(alloc, w, self.file);
        try w.writeAll(".\n");
        return try out.toOwnedSlice();
    }
};

noinline fn writeHookRowFields(j: *JsonOut, hook: HookRow) !void {
    try j.fields(.{
        .id = hook.id,
        .event = hook.event,
        .matcher = hook.matcher,
        .command = hook.command,
        .layer = hook.layer,
        .file = hook.file,
        .status = @tagName(hook.status),
    });
}

fn hookStatusText(hook: HookRow) []const u8 {
    return switch (hook.status) {
        .trusted => "runs",
        .waiting => "waits for trust",
        .changed => "changed",
        .disabled => "disabled",
    };
}

fn writeHookTable(arena: Allocator, w: *std.Io.Writer, hooks: []const HookRow) !void {
    const header = [_][]const u8{ "ID", "EVENT", "MATCHER", "STATUS", "FILE" };
    const cells = try arena.alloc([5][]const u8, hooks.len + 1);
    cells[0] = header;
    for (hooks, 1..) |hook, row| {
        cells[row] = .{
            try safeCell(arena, hook.id),
            hook.event,
            try safeCell(arena, hook.matcher orelse "-"),
            hookStatusText(hook),
            try safeCell(arena, try displayPath(arena, hook.file)),
        };
    }
    var widths: [5]usize = @splat(0);
    for (cells) |row| for (row, 0..) |cell, column| {
        widths[column] = @max(widths[column], cell.len);
    };
    for (cells) |row| {
        for (row, 0..) |cell, column| {
            try w.writeAll(cell);
            if (column + 1 == row.len) break;
            for (0..widths[column] - cell.len + 2) |_| try w.writeByte(' ');
        }
        try w.writeByte('\n');
    }
}

fn writeHookSummary(w: *std.Io.Writer, hooks: []const HookRow, trust_refused: bool) !void {
    var trusted: usize = 0;
    var waiting: usize = 0;
    var changed: usize = 0;
    var disabled: usize = 0;
    for (hooks) |hook| switch (hook.status) {
        .trusted => trusted += 1,
        .waiting => waiting += 1,
        .changed => changed += 1,
        .disabled => disabled += 1,
    };
    try writeDecU64(w, hooks.len);
    try w.writeAll(if (hooks.len == 1) " hook: " else " hooks: ");
    try writeDecU64(w, trusted);
    try w.writeAll(" running, ");
    try writeDecU64(w, waiting);
    try w.writeAll(" waiting for trust");
    if (changed > 0) {
        try w.writeAll(", ");
        try writeDecU64(w, changed);
        try w.writeAll(" changed");
    }
    if (disabled > 0) {
        try w.writeAll(", ");
        try writeDecU64(w, disabled);
        try w.writeAll(" disabled");
    }
    try w.writeByte('.');
    if (!trust_refused and (waiting > 0 or changed > 0)) try w.writeAll(" Run fx hook trust to trust them.");
    try w.writeByte('\n');
}

fn displayPath(arena: Allocator, path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try profile_paths.writeDisplayText(&out.writer, path);
    return try out.toOwnedSlice();
}

fn safeCell(arena: Allocator, text: []const u8) ![]u8 {
    return arena.print("{f}", .{text_utils.terminalSafe(text)});
}

noinline fn writeSafePath(alloc: Allocator, writer: *std.Io.Writer, path: []const u8) !void {
    var display: std.Io.Writer.Allocating = .init(alloc);
    defer display.deinit();
    try profile_paths.writeDisplayText(&display.writer, path);
    try writeSafe(writer, display.written());
}

noinline fn writeSeconds(writer: *std.Io.Writer, ms: u32) std.Io.Writer.Error!void {
    try writeDecU64(writer, ms / 1000);
    const fraction = ms % 1000;
    if (fraction == 0) return;
    var digits: [3]u8 = .{
        '0' + @as(u8, @intCast(fraction / 100)),
        '0' + @as(u8, @intCast(fraction / 10 % 10)),
        '0' + @as(u8, @intCast(fraction % 10)),
    };
    var len: usize = digits.len;
    while (digits[len - 1] == '0') len -= 1;
    try writer.writeByte('.');
    try writer.writeAll(digits[0..len]);
}

pub const terminal_hung_up_exit_code: u8 = if (host_target.is_wasm)
    1
else
    128 + @as(u8, @intCast(@backingInt(std.posix.SIG.HUP)));

pub const CommandFailureSnapshot = struct {
    kind: []const u8,
    message: []const u8,
    code: []const u8,

    pub fn renderJson(self: CommandFailureSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.obj(.{
            .kind = self.kind,
            .@"error" = self.message,
            .code = self.code,
        });
        return try out.toOwnedSlice();
    }
};

pub const UsageSnapshot = struct {
    snapshot: *const usage.Snapshot,
    period: usage.Period = .month,

    pub fn render(
        self: UsageSnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        if (s.scope == .codex) return self.renderCodexText(alloc);
        if (s.scope == .grok) return self.renderGrokText(alloc);
        const v = s.of(self.period);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.print("Usage ({s}, UTC) from AI Gateway", .{v.period.label()});
        if (v.fetched_at_ms) |ms| try writeLocalClock(&out.writer, ", updated ", ms);
        try out.writer.writeByte('\n');
        switch (s.status) {
            .ready, .fetching => {},
            .failed => |f| try writeUsageFailure(&out.writer, f, "AI Gateway"),
            .unavailable => |u| try out.writer.print("{s}\n", .{switch (u) {
                .no_gateway_sign_in => "Usage needs an AI Gateway sign-in: run fx login or set an API key.",
                .no_team => "Usage needs a team: run fx login and pick one.",
                .unsupported_provider => "Usage isn't shown for this provider yet; it reads AI Gateway.",
                .refresh_needed => "The sign-in needs a refresh: send a message in fx, then run fx usage again.",
            }}),
        }
        if (v.budget) |b| {
            try out.writer.print("Budget        ${d:.2} of ${d:.2}{s}\n", .{ b.spent, b.limit, switch (b.period) {
                .daily => " today",
                .weekly => " this week",
                .monthly => " this month",
                .none => "",
            } });
        }
        const t = v.totals;
        try out.writer.print("Spend         ${d:.4}\nRequests      {d}\n", .{ t.total_cost, t.request_count });
        try out.writer.print(
            "Tokens        {d} (input {d} · output {d} · cache read {d} · cache write {d} · reasoning {d})\n",
            .{ t.totalTokens(), t.input_tokens, t.output_tokens, t.cache_read_tokens, t.cache_write_tokens, t.reasoning_tokens },
        );
        if (v.models.len > 0) {
            try out.writer.writeAll("\nBy model\n");
            for (v.models) |model| {
                try out.writer.writeAll("- ");
                try writeTerminalSafe(&out.writer, alloc, model.model);
                try out.writer.print("  ${d:.4}  {d} requests  {d} tokens\n", .{
                    model.totals.total_cost,
                    model.totals.request_count,
                    model.totals.totalTokens(),
                });
            }
        }
        return try out.toOwnedSlice();
    }

    fn renderCodexText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        const profile: ?usage.codex.Profile = if (s.codex_usage) |u| u.profile else null;
        try out.writer.writeAll("Codex usage from ChatGPT");
        if (profile) |p| if (p.name) |name| {
            try out.writer.writeAll(" for ");
            try writeTerminalSafe(&out.writer, alloc, name);
        };
        if (s.fetchedAtMs()) |ms| try writeLocalClock(&out.writer, ", updated ", ms);
        try out.writer.writeByte('\n');
        switch (s.status) {
            .ready => {},
            .fetching => if (s.codex_usage == null) try out.writer.writeAll("Fetching usage from ChatGPT.\n"),
            .failed => |f| try writeUsageFailure(&out.writer, f, "ChatGPT"),
            .unavailable => {},
        }
        const u = s.codex_usage orelse return try out.toOwnedSlice();
        if (profile) |p| try writeCodexProfileText(&out.writer, alloc, s, p);
        if (s.codexBreakdown() != null) try writeCodexSharesText(&out.writer, alloc, s, self.period);
        try out.writer.writeAll("Plan          ");
        try writeTerminalSafe(&out.writer, alloc, u.plan);
        try out.writer.writeAll("\nCredits       ");
        if (u.credits) |c| {
            if (c.unlimited) {
                try out.writer.writeAll("unlimited");
            } else if (c.balance) |b| {
                try writeTerminalSafe(&out.writer, alloc, b);
            } else {
                try out.writer.writeAll(if (c.has_credits) "yes" else "none");
            }
        } else try out.writer.writeAll("-");
        try out.writer.print("\nSpend limit   {s}\n", .{if (u.spend_limit_reached) "reached" else "not reached"});
        if (!u.hasWindows()) {
            try out.writer.writeAll("Limits        none on this plan\n");
            return try out.toOwnedSlice();
        }
        try out.writer.writeAll("\nLimits\n");
        for (u.limits) |limit| {
            for ([_]?usage.codex.Window{ limit.primary, limit.secondary }) |maybe| {
                const w = maybe orelse continue;
                try out.writer.writeAll("- ");
                try writeTerminalSafe(&out.writer, alloc, limit.name);
                try out.writer.print(" ({d}h window): {d:.0}% used", .{ @divFloor(w.window_seconds, 3600), w.used_percent });
                if (w.resets_at_ms) |at| try writeLocalClock(&out.writer, ", resets ", at);
                try out.writer.writeByte('\n');
            }
        }
        return try out.toOwnedSlice();
    }

    fn renderGrokText(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.writeAll("Grok usage from xAI");
        if (s.fetchedAtMs()) |ms| try writeLocalClock(&out.writer, ", updated ", ms);
        try out.writer.writeByte('\n');
        switch (s.status) {
            .ready => {},
            .fetching => if (s.grok_usage == null) try out.writer.writeAll("Fetching usage from Grok.\n"),
            .failed => |f| try writeUsageFailure(&out.writer, f, "Grok"),
            .unavailable => {},
        }
        const u = s.grok_usage orelse return try out.toOwnedSlice();
        try out.writer.writeAll("Plan          ");
        if (u.plan()) |plan| try writeTerminalSafe(&out.writer, alloc, plan) else try out.writer.writeAll("-");
        try out.writer.writeByte('\n');
        if (u.settings) |settings| if (settings.usage_url) |url| {
            try out.writer.writeAll("Usage page    ");
            try writeTerminalSafe(&out.writer, alloc, url);
            try out.writer.writeAll(" (managed by your team)\n");
        };
        if (!u.hasBilling()) {
            try out.writer.writeAll("Billing       none reported for this plan\n");
            return try out.toOwnedSlice();
        }
        if (u.used_percent) |used| {
            try out.writer.print("Used          {d:.0}% of the {s} allowance", .{ @floor(used), if (u.period) |p| @tagName(p) else "plan's" });
            if (u.resets_at_ms) |at| {
                try out.writer.writeAll(", resets ");
                if (local_time.local(at)) |reading| {
                    var date_buf: [24]u8 = undefined;
                    try out.writer.print("{s} ", .{formatDate(&date_buf, &reading)});
                    try writeClock(&out.writer, &reading);
                } else try out.writer.writeAll("unknown");
            }
            try out.writer.writeByte('\n');
        }
        for (u.products, 0..) |product, i| {
            try out.writer.writeAll(if (i == 0) "By product    " else ", ");
            try writeTerminalSafe(&out.writer, alloc, product.name);
            try out.writer.print(" {d:.1}%", .{product.used_percent});
        }
        if (u.products.len > 0) try out.writer.writeByte('\n');
        try out.writer.writeAll("Credits       ");
        if ((u.prepaid_cents orelse 1) == 0) try out.writer.writeAll("none") else try writeOptionalCents(&out.writer, u.prepaid_cents);
        try out.writer.writeAll("\nPay as you go ");
        const turned_off = if (u.settings) |settings| (if (settings.on_demand_enabled) |on| !on else false) else false;
        if (turned_off or (u.on_demand_cap_cents orelse 0) == 0) {
            try out.writer.writeAll("off");
        } else {
            try writeOptionalCents(&out.writer, u.on_demand_used_cents orelse 0);
            try out.writer.writeAll(" of ");
            try writeOptionalCents(&out.writer, u.on_demand_cap_cents);
            try out.writer.writeAll(" this month");
        }
        try out.writer.writeByte('\n');
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: UsageSnapshot, alloc: Allocator) ![]u8 {
        const s = self.snapshot;
        const v = s.of(self.period);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("usage"),
            .schema_version = u64Val(2),
            .source = strVal(switch (s.scope orelse .member) {
                .codex => "chatgpt",
                .grok => "grok",
                .member, .api_key => "ai_gateway",
            }),
            .period = v.period.label(),
            .status = @tagName(s.status),
            .reason = optStr(switch (s.status) {
                .failed => |f| @tagName(f),
                .unavailable => |u| @tagName(u),
                .ready, .fetching => null,
            }),
            .fetched_at_ms = optI64Null(s.fetchedAtMsFor(self.period)),
        });
        try j.key("budget");
        if (v.budget) |b| {
            try j.obj(.{
                .limit = b.limit,
                .spent = b.spent,
                .period = @tagName(b.period),
            });
        } else {
            try j.w.writeAll("null");
        }
        try j.key("totals");
        try writeUsageTotalsJson(&j, v.totals);
        try j.beginArrayField("models");
        for (v.models, 0..) |model, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try j.fields(.{ .model = model.model });
            try j.key("totals");
            try writeUsageTotalsJson(&j, model.totals);
            try j.endObj();
        }
        try j.endArray();
        try j.key("codex");
        try text_utils.writeJsonCompact(s.codex_usage, j.w);
        try j.key("grok");
        try text_utils.writeJsonCompact(s.grok_usage, j.w);
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

fn writeCodexProfileText(writer: *std.Io.Writer, alloc: Allocator, s: *const usage.Snapshot, p: usage.codex.Profile) !void {
    try writer.writeAll("Tokens        ");
    const periods = [_]struct { value: ?u64, label: []const u8 }{
        .{ .value = s.codexTokens(.today), .label = "today" },
        .{ .value = s.codexTokens(.days_7), .label = "7d" },
        .{ .value = s.codexTokens(.month), .label = "month" },
        .{ .value = p.lifetime_tokens, .label = "lifetime" },
    };
    for (periods, 0..) |period, i| {
        if (i > 0) try writer.writeAll(", ");
        try writeOptionalCount(writer, period.value);
        try writer.print(" {s}", .{period.label});
    }
    try writer.writeAll("\nRecord        peak day ");
    try writeOptionalCount(writer, p.peak_day_tokens);
    try writer.writeAll(" tokens, longest chat ");
    if (p.longest_turn_seconds) |sec| try writer.print("{d}h {d}m", .{ sec / 3600, sec % 3600 / 60 }) else try writer.writeAll("-");
    try writer.writeAll(", streak ");
    try writeOptionalCount(writer, p.streak_days);
    try writer.writeAll(" days (best ");
    try writeOptionalCount(writer, p.best_streak_days);
    try writer.writeAll("), ");
    try writeOptionalCount(writer, p.chats);
    try writer.writeAll(" chats\nHabits        fast mode ");
    if (p.fast_mode_percent) |pct| try writer.print("{d:.0}%", .{pct}) else try writer.writeAll("-");
    try writer.writeAll(", reasoning ");
    if (p.reasoning) |r| try writeTerminalSafe(writer, alloc, r) else try writer.writeAll("-");
    if (p.reasoning_percent) |pct| try writer.print(" ({d:.0}%)", .{pct});
    try writer.writeByte('\n');
}

fn writeCodexSharesText(writer: *std.Io.Writer, alloc: Allocator, s: *const usage.Snapshot, period: usage.Period) !void {
    var buf: [usage.codex.max_shares]usage.codex.Share = undefined;
    inline for (.{ "model", "surface" }) |what| {
        const shares = if (comptime std.mem.eql(u8, what, "model")) s.codexModelShares(period, &buf) else s.codexSurfaceShares(period, &buf);
        try writer.print("Share by {s} ({s}): ", .{ what, period.label() });
        if (shares.len == 0) try writer.writeAll("none");
        for (shares, 0..) |share, i| {
            if (i > 0) try writer.writeAll(", ");
            try writeTerminalSafe(writer, alloc, share.name);
            if (share.speed.len > 0) {
                try writer.writeByte(' ');
                try writeTerminalSafe(writer, alloc, share.speed);
            }
            var share_buf: [8]u8 = undefined;
            try writer.print(" {s}", .{usage.codex.formatShare(&share_buf, share.percent)});
        }
        try writer.writeByte('\n');
    }
}

fn writeOptionalCount(writer: *std.Io.Writer, value: ?u64) !void {
    if (value) |v| try writer.print("{d}", .{v}) else try writer.writeAll("-");
}

fn writeLocalClock(writer: *std.Io.Writer, prefix: []const u8, ms: i64) !void {
    try writer.writeAll(prefix);
    const reading = local_time.local(ms) orelse return writer.writeAll("unknown");
    try writeClock(writer, &reading);
}

fn writeClock(writer: *std.Io.Writer, reading: *const local_time.Reading) !void {
    try writer.print("{d:0>2}:{d:0>2} {s}", .{ reading.hour, reading.minute, reading.zoneName() });
}

fn formatDate(buf: *[24]u8, reading: *const local_time.Reading) []const u8 {
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const month = months[reading.month.numeric() - 1];
    return std.mem.print(buf, "{s} {d}, {d}", .{ month, reading.day, reading.year }) catch "Unknown";
}

fn writeUsageFailure(writer: *std.Io.Writer, failure: usage.Failure, service: []const u8) !void {
    try writer.writeAll("Refresh failed: ");
    switch (failure) {
        .network => try writer.print("couldn't reach {s}", .{service}),
        .refused => try writer.print("{s} refused this sign-in", .{service}),
        .not_available => try writer.writeAll(if (std.mem.eql(u8, service, "AI Gateway"))
            "usage reports aren't available for this team"
        else
            "usage isn't available for this plan"),
        .rate_limited => try writer.writeAll("rate limited, try again shortly"),
        .server => try writer.print("{s} error", .{service}),
        .bad_response => try writer.print("unexpected {s} response", .{service}),
        .cache => try writer.writeAll("couldn't save the usage cache"),
    }
    try writer.writeAll(".\n");
}

fn writeOptionalCents(writer: *std.Io.Writer, value: ?i64) !void {
    const cents: u64 = @intCast(@max(value orelse return writer.writeAll("-"), 0));
    try writer.print("${d}.{d:0>2}", .{ cents / 100, cents % 100 });
}

noinline fn writeUsageTotalsJson(j: *JsonOut, totals: usage.report.Totals) !void {
    try j.obj(.{
        .total_tokens = totals.totalTokens(),
        .input_tokens = totals.input_tokens,
        .output_tokens = totals.output_tokens,
        .cache_read_tokens = totals.cache_read_tokens,
        .cache_write_tokens = totals.cache_write_tokens,
        .reasoning_tokens = totals.reasoning_tokens,
        .request_count = totals.request_count,
        .spend = totals.total_cost,
    });
}

pub fn workspaceErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidWorkspaceArgs => null,
        error.InvalidPath => "path is invalid",
        error.PathNotFound => "directory does not exist",
        error.NotDirectory => "path is not a directory",
        error.UnknownAdditionalDirectory => "directory is not configured as an additional workspace",
        error.PrimaryDirectory => "the primary workspace cannot be added or removed",
        error.TooManyDirectories => "additional directory limit reached",
        error.HomeNotSet => io_mod.no_home_dir_reason,
        error.SettingsStoreUnavailable => "settings are unavailable",
        error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => "settings path is unsafe",
        else => "workspace update failed",
    };
}

pub const ConfigUnknownSetting = struct {
    key: settings_keys.UnknownKey,
    file: []const u8,
    suggestion: ?[]const u8 = null,
};

pub const ConfigSnapshot = struct {
    entries: []const settings_entries.Entry,
    unknown: []const ConfigUnknownSetting = &.{},
    workspace_root: []const u8,
    show_origin: bool = false,
    value_only: bool = false,

    pub fn render(self: ConfigSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderText(self: ConfigSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        for (self.entries) |entry| {
            if (self.show_origin) {
                switch (entry.origin) {
                    .project => try out.writer.writeAll("file:.fx.json"),
                    .global => try out.writer.writeAll(profile_paths.displayText("file:~/.fx/settings.json")),
                    .workspace => {
                        try out.writer.writeAll("workspace:");
                        try writeTerminalSafe(&out.writer, alloc, self.workspace_root);
                    },
                    .env => try out.writer.print("env:{s}", .{entry.variable.?}),
                    .default => try out.writer.writeAll("default"),
                }
                try out.writer.writeByte('\t');
            }
            if (!self.value_only) {
                try writeTerminalSafe(&out.writer, alloc, entry.key);
                try out.writer.writeByte('=');
            }
            try writeConfigValue(&out.writer, alloc, entry.value);
            try out.writer.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }

    fn renderJson(self: ConfigSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("config") });
        try j.beginArrayField("entries");
        for (self.entries, 0..) |entry, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(.{
                .key = entry.key,
                .value = entry.value,
                .origin = @tagName(entry.origin),
                .variable = omitStr(if (entry.origin == .env) entry.variable.? else null),
                .file = omitStr(if (entry.origin != .env and entry.origin != .default)
                    (if (entry.origin == .project) ".fx.json" else profile_paths.displayText("~/.fx/settings.json"))
                else
                    null),
                .workspace = omitStr(if (entry.origin == .workspace) self.workspace_root else null),
            });
        }
        try j.endArray();
        try j.beginArrayField("unknown");
        for (self.unknown, 0..) |unknown, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.beginObj();
            try j.key("key");
            try j.w.writeByte('"');
            if (unknown.key.parent) |parent| {
                try std.json.Stringify.encodeJsonStringChars(parent, .{}, j.w);
                try j.w.writeByte('.');
            }
            try std.json.Stringify.encodeJsonStringChars(unknown.key.name, .{}, j.w);
            try j.w.writeByte('"');
            try j.fields(.{
                .file = unknown.file,
                .workspace = unknown.key.workspace,
                .suggestion = unknown.suggestion,
            });
            try j.endObj();
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const ConfigChangeSnapshot = struct {
    unset: bool,
    key: []const u8,
    value: ?std.json.Value = null,
    changed: bool,

    pub fn render(self: ConfigChangeSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        switch (format) {
            .text => {
                try writeTerminalSafe(&out.writer, alloc, self.key);
                if (self.unset) {
                    try out.writer.writeAll(if (self.changed) profile_paths.displayText(" removed from ~/.fx/settings.json.\n") else profile_paths.displayText(" isn't set in ~/.fx/settings.json.\n"));
                } else {
                    try out.writer.writeAll(if (self.changed) " set to " else " is already ");
                    try writeConfigValue(&out.writer, alloc, self.value orelse .null);
                    try out.writer.writeAll(if (self.changed) profile_paths.displayText(" in ~/.fx/settings.json.\n") else ".\n");
                }
            },
            .json => {
                var j: JsonOut = .{ .w = &out.writer };
                try j.obj(.{
                    .kind = strVal("config"),
                    .action = strVal(if (self.unset) "unset" else "set"),
                    .key = self.key,
                    .value = self.value orelse std.json.Value.null,
                    .changed = self.changed,
                    .file = strVal(profile_paths.displayText("~/.fx/settings.json")),
                });
            },
        }
        return try out.toOwnedSlice();
    }
};

fn writeConfigValue(writer: *std.Io.Writer, alloc: Allocator, value: std.json.Value) !void {
    switch (value) {
        .string => |text| try writeTerminalSafe(writer, alloc, text),
        .number_string => |text| try writeTerminalSafe(writer, alloc, text),
        .bool => |flag| try writer.writeAll(if (flag) "true" else "false"),
        .integer => |number| try writer.print("{d}", .{number}),
        .float => |number| try writer.print("{d}", .{number}),
        .null => try writer.writeAll("null"),
        .array, .object => {
            var json: std.Io.Writer.Allocating = .init(alloc);
            defer json.deinit();
            try text_utils.writeJsonCompact(value, &json.writer);
            try writeTerminalSafe(writer, alloc, json.written());
        },
    }
}

pub const WorkspaceSnapshot = struct {
    primary_directory: []const u8,
    saved_suppressed: bool,
    additional_directories: []const workspace_access.Entry,
    mutation: ?workspace_commands.Mutation = null,

    pub fn fromAccess(primary_directory: []const u8, access: *const workspace_access.WorkspaceAccess) WorkspaceSnapshot {
        return .{
            .primary_directory = primary_directory,
            .saved_suppressed = access.saved_suppressed,
            .additional_directories = access.entries,
        };
    }

    pub fn render(self: WorkspaceSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        return self.renderLines(alloc, "[workspace] ", true);
    }

    pub fn renderInteractiveBody(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        return self.renderLines(alloc, "", false);
    }

    noinline fn renderLines(self: WorkspaceSnapshot, alloc: Allocator, prefix: []const u8, trailing_newline: bool) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try w.writeAll(prefix);
        try w.writeAll("primary=");
        try writeTerminalSafe(w, alloc, self.primary_directory);
        try w.writeByte('\n');
        try w.writeAll(prefix);
        try w.writeAll("saved_suppressed=");
        try writeBool(w, self.saved_suppressed);
        try w.writeAll(" limit=");
        try writeDecU64(w, workspace_access.max_additional_directories);
        try w.writeByte('\n');
        if (self.mutation) |mutation| {
            try w.writeAll(prefix);
            try w.writeAll(mutation.action);
            if (mutation.path) |path| {
                try w.writeByte(' ');
                try writeTerminalSafe(w, alloc, path);
            }
            try w.writeAll(" saved_changed=");
            try writeBool(w, mutation.saved_changed);
            try w.writeAll(" runtime_changed=");
            try writeBool(w, mutation.runtime_changed);
            try w.writeAll(" launch_flag_can_restore=");
            try writeBool(w, mutation.launch_flag_can_restore);
            try w.writeByte('\n');
            if (mutation.launch_flag_can_restore) {
                try w.writeAll(prefix);
                try w.writeAll("warning: repeating --add-dir can restore removed access on the next launch\n");
            }
        }
        try w.writeAll(prefix);
        if (self.additional_directories.len == 0) {
            try w.writeAll(if (trailing_newline) "additional directories: (none)\n" else "additional directories: (none)");
            return try out.toOwnedSlice();
        }
        try w.writeAll("additional directories:\n");
        for (self.additional_directories, 0..) |entry, index| {
            try w.writeAll(" - ");
            try writeTerminalSafe(w, alloc, entry.path);
            try w.writeAll(" saved=");
            try writeBool(w, entry.saved);
            try w.writeAll(" command_line=");
            try writeBool(w, entry.command_line);
            try w.writeAll(" available=");
            try writeBool(w, entry.available);
            try w.writeAll(" active=");
            try writeBool(w, entry.active);
            if (trailing_newline or index + 1 < self.additional_directories.len) try w.writeByte('\n');
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: WorkspaceSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };

        const action = if (self.mutation) |mutation| mutation.action else "list";
        const changed = if (self.mutation) |mutation| mutation.saved_changed or mutation.runtime_changed else false;
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("workspace"),
            .action = action,
            .changed = changed,
            .primary_directory = self.primary_directory,
            .saved_suppressed = self.saved_suppressed,
            .limit = u64Val(workspace_access.max_additional_directories),
        });
        if (self.mutation) |mutation| {
            try j.fields(.{
                .path = omitStr(mutation.path),
                .saved_changed = mutation.saved_changed,
                .runtime_changed = mutation.runtime_changed,
                .launch_flag_can_restore = mutation.launch_flag_can_restore,
            });
        }
        try j.beginArrayField("additional_directories");
        for (self.additional_directories, 0..) |entry, index| {
            if (index > 0) try j.w.writeByte(',');
            try j.obj(.{
                .path = entry.path,
                .saved = entry.saved,
                .command_line = entry.command_line,
                .available = entry.available,
                .active = entry.active,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

fn writeTerminalSafe(writer: *std.Io.Writer, alloc: Allocator, raw: []const u8) !void {
    var encoded = try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    try writer.writeAll(encoded.bytes);
}

fn safeText(alloc: Allocator, raw: []const u8) ![]const u8 {
    return (try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize))).bytes;
}

fn countText(alloc: Allocator, count: usize) ![]const u8 {
    return if (count == 0) "none" else alloc.print("{d}", .{count});
}

fn gatewayProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    const source = auth.active_source orelse return auth.gateway_connected;
    return auth.gateway_connected or (source != .chatgpt_subscription and
        source != .grok_subscription and
        source != .gemini_api_key and
        source != .google_subscription and
        source != .configured);
}

fn chatGptProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    return auth.chatgpt_connected or auth.active_source == .chatgpt_subscription;
}

fn grokProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    return auth.grok_connected or auth.active_source == .grok_subscription;
}

fn googleProviderConnected(auth: auth_runtime.StatusSnapshot) bool {
    return auth.google_connected or auth.active_source == .google_subscription or auth.active_source == .gemini_api_key;
}

fn writeConnectedProvidersText(writer: *std.Io.Writer, auth: auth_runtime.StatusSnapshot) !void {
    var wrote_provider = false;
    if (gatewayProviderConnected(auth)) {
        try writer.writeAll("Vercel AI Gateway");
        wrote_provider = true;
    }
    if (chatGptProviderConnected(auth)) {
        if (wrote_provider) try writer.writeAll(", Codex");
        if (!wrote_provider) try writer.writeAll("Codex");
        wrote_provider = true;
    }
    if (grokProviderConnected(auth)) {
        if (wrote_provider) try writer.writeAll(", Grok");
        if (!wrote_provider) try writer.writeAll("Grok");
        wrote_provider = true;
    }
    if (googleProviderConnected(auth)) {
        if (wrote_provider) try writer.writeAll(", Google");
        if (!wrote_provider) try writer.writeAll("Google");
        wrote_provider = true;
    }
    if (!wrote_provider) try writer.writeAll("none");
}

pub const McpServerResult = struct {
    name: []const u8,
    connection: Connection,
    authentication: Authentication,

    pub const Connection = enum { not_checked, ready, failed, timed_out };
    pub const Authentication = enum { not_checked, ok, needs_login };
};

pub const McpLocalSnapshot = struct {
    servers: []const mcp_health.ConfiguredServerSnapshot = &.{},
    configuration_issues: []const mcp_health.ConfigurationIssue = &.{},
    inspection_error: ?[]const u8 = null,
    connection_check: enum { not_checked, checked } = .not_checked,
    results: []const McpServerResult = &.{},

    fn resultFor(self: McpLocalSnapshot, name: []const u8) McpServerResult {
        for (self.results) |result| if (std.mem.eql(u8, result.name, name)) return result;
        return .{ .name = name, .connection = .not_checked, .authentication = .not_checked };
    }

    fn writeText(self: McpLocalSnapshot, writer: *std.Io.Writer, alloc: Allocator, prefix: []const u8) !void {
        try writer.writeByte('[');
        try writer.writeAll(prefix);
        try writer.writeAll("] mcp_connection_check=");
        try writer.writeAll(@tagName(self.connection_check));
        try writer.writeAll("\n[");
        try writer.writeAll(prefix);
        try writer.writeAll("] mcp_servers=");
        try writeDecU64(writer, self.servers.len);
        try writer.writeAll(" mcp_configuration_issues=");
        try writeDecU64(writer, self.configuration_issues.len);
        try writer.writeByte('\n');
        for (self.servers) |server| {
            const result = self.resultFor(server.configured_name);
            try writer.writeByte('[');
            try writer.writeAll(prefix);
            try writer.writeAll("] mcp_server=");
            try writeTerminalSafe(writer, alloc, server.configured_name);
            try writer.writeAll(" source=");
            try writer.writeAll(@tagName(server.source));
            try writer.writeAll(" scope=");
            try writer.writeAll(@tagName(server.scope));
            try writer.writeAll(" admission=");
            try writer.writeAll(if (server.workspace_admission) |admission| @tagName(admission) else "not_applicable");
            try writer.writeAll(" transport=");
            try writer.writeAll(@tagName(server.transport));
            try writer.writeAll(" connection=");
            try writer.writeAll(@tagName(result.connection));
            try writer.writeAll(" authentication=");
            try writer.writeAll(@tagName(result.authentication));
            try writer.writeByte('\n');
        }
        for (self.configuration_issues) |issue| {
            try writer.writeByte('[');
            try writer.writeAll(prefix);
            try writer.writeAll("] mcp_configuration_issue=");
            try writeTerminalSafe(writer, alloc, issue.message);
            try writer.writeByte('\n');
        }
        if (self.inspection_error) |error_name| {
            try writer.writeByte('[');
            try writer.writeAll(prefix);
            try writer.writeAll("] mcp_inspection_error=");
            try writer.writeAll(error_name);
            try writer.writeByte('\n');
        }
    }

    fn writeJson(self: McpLocalSnapshot, writer: *std.Io.Writer) !void {
        var j: JsonOut = .{ .w = writer };
        try j.beginObj();
        try j.fields(.{ .connection_check = @tagName(self.connection_check) });
        try j.beginArrayField("servers");
        for (self.servers, 0..) |server, index| {
            if (index > 0) try j.w.writeByte(',');
            const result = self.resultFor(server.configured_name);
            var sj: JsonOut = .{ .w = j.w, .stringify_strings = true };
            try sj.obj(.{
                .name = server.configured_name,
                .source = @tagName(server.source),
                .scope = @tagName(server.scope),
                .admission = optStr(if (server.workspace_admission) |a| @tagName(a) else null),
                .required = server.required,
                .transport = @tagName(server.transport),
                .connection = @tagName(result.connection),
                .authentication = @tagName(result.authentication),
            });
        }
        try j.endArray();
        try j.beginArrayField("configuration_issues");
        for (self.configuration_issues, 0..) |issue, index| {
            if (index > 0) try j.w.writeByte(',');
            try text_utils.writeJsonCompact(issue.message, j.w);
        }
        try j.endArray();
        try j.fields(.{ .inspection_error = self.inspection_error });
        try j.endObj();
    }
};

pub const HooksSummary = struct {
    enabled: bool,
    count: usize,
    trusted: usize,
    waiting: usize,
    changed: usize = 0,
    disabled: usize,
    trust_refused: bool,
    problems: []const HookProblem,
};

pub const HooksStatus = union(enum) {
    not_checked,
    unavailable,
    summary: HooksSummary,
};

noinline fn writeHooksText(writer: *std.Io.Writer, hooks: HooksStatus) !void {
    switch (hooks) {
        .not_checked => {},
        .unavailable => try writer.writeAll("[status] hooks=unavailable\n"),
        .summary => |summary| {
            if (!summary.enabled) return writer.writeAll("[status] hooks=off (experimental.hooks)\n");
            try writer.writeAll("[status] hooks=");
            try writeDecU64(writer, summary.count);
            try writer.writeAll(" (");
            try writeDecU64(writer, summary.trusted);
            try writer.writeAll(" trusted, ");
            try writeDecU64(writer, summary.waiting);
            try writer.writeAll(" waiting for trust");
            if (summary.changed > 0) {
                try writer.writeAll(", ");
                try writeDecU64(writer, summary.changed);
                try writer.writeAll(" changed");
            }
            if (summary.disabled > 0) {
                try writer.writeAll(", ");
                try writeDecU64(writer, summary.disabled);
                try writer.writeAll(" disabled");
            }
            if (summary.problems.len > 0) {
                try writer.writeAll(", ");
                try writeDecU64(writer, summary.problems.len);
                try writer.writeAll(if (summary.problems.len == 1) " problem" else " problems");
            }
            if (summary.trust_refused) try writer.writeAll("; the trust file was refused");
            try writer.writeAll(")\n");
        },
    }
}

pub const ModProviderView = struct {
    name: []const u8,
    protocol: []const u8,
    base_url: []const u8,
    command: ?[]const []const u8 = null,
    sends: []const ModProviderSend = &.{},
};

pub const ModProviderSend = struct {
    env: []const u8,
    header: []const u8,
};

pub const ModProfileView = struct {
    name: []const u8,
    permission_mode_ignored: bool = false,
};

pub const ModMcpHeader = struct {
    name: []const u8,
    env: ?[]const u8 = null,
};

pub const ModMcpView = struct {
    name: []const u8,
    transport: []const u8,
    command: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    url: ?[]const u8 = null,
    variables: []const []const u8 = &.{},
    headers: []const ModMcpHeader = &.{},
};

pub const ModAssetsView = struct {
    skills: []const []const u8 = &.{},
    skills_more: usize = 0,
    profiles: []const ModProfileView = &.{},
    profiles_more: usize = 0,
    themes: []const []const u8 = &.{},
    themes_more: usize = 0,
    mcp: []const ModMcpView = &.{},
};

pub const max_mod_preview_assets: usize = 32;

pub const ModEntrySnapshot = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    status: []const u8,
    on: bool,
    source: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    commit: ?[]const u8 = null,
    pinned: bool = false,
    path: ?[]const u8 = null,
    err: ?[]const u8 = null,
};

pub const ModListSnapshot = struct {
    mods: []const ModEntrySnapshot,
    over_limit: bool = false,
    empty_hint: []const u8 = "fx mod",

    pub fn render(self: ModListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.mods.len == 0) {
            try out.writer.print("No mods installed. Add one with: {s} add <folder|url>\n", .{self.empty_hint});
            return try out.toOwnedSlice();
        }

        const headers = [_][]const u8{ "NAME", "VERSION", "STATUS", "SOURCE" };
        const rows = try alloc.alloc([4][]const u8, self.mods.len);
        defer alloc.free(rows);
        var widths: [3]usize = .{ headers[0].len, headers[1].len, headers[2].len };

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        for (self.mods, rows) |entry, *row| {
            const safe_name = (try text_utils.encodeTerminalSafeInline(arena, entry.name, 128)).bytes;
            const safe_ver = if (entry.version) |v| (try text_utils.encodeTerminalSafeInline(arena, v, 64)).bytes else "-";
            const safe_src = if (entry.source) |s| (try text_utils.encodeTerminalSafeInline(arena, s, 240)).bytes else "-";
            row.* = .{ safe_name, safe_ver, entry.status, safe_src };
            for (0..3) |k| widths[k] = @max(widths[k], text_utils.terminalSafeVisibleWidth(row[k]));
        }

        try writeAlignedRow(&out.writer, headers, widths);
        for (rows, self.mods) |row, entry| {
            try writeAlignedRow(&out.writer, row, widths);
            if (entry.err) |msg| {
                const safe_msg = (try text_utils.encodeTerminalSafeInline(arena, msg, 240)).bytes;
                try out.writer.print("  error: {s}\n", .{safe_msg});
            }
        }
        if (self.over_limit) {
            try out.writer.writeAll("More than 32 mods are installed; extra mods were skipped.\n");
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("mod_list"),
            .count = self.mods.len,
            .over_limit = self.over_limit,
        });
        try j.beginArrayField("mods");
        for (self.mods, 0..) |entry, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.obj(.{
                .name = entry.name,
                .version = entry.version,
                .status = entry.status,
                .on = entry.on,
                .source = entry.source,
                .ref = entry.ref,
                .commit = entry.commit,
                .pinned = entry.pinned,
                .path = entry.path,
                .@"error" = entry.err,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const ModShowSnapshot = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    status: []const u8,
    on: bool,
    description: []const u8 = "",
    source: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    commit: ?[]const u8 = null,
    pinned: bool = false,
    path: ?[]const u8 = null,
    err: ?[]const u8 = null,
    providers: []const ModProviderView = &.{},
    assets: ModAssetsView = .{},

    pub fn render(self: ModShowSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = &out.writer;

        try writeSafeInline(w, arena, self.name, 128);
        try w.writeAll("\n  status       ");
        try w.writeAll(self.status);
        try w.writeByte('\n');
        if (self.version) |v| try writeModKvLine(w, arena, "  version      ", v, 128);
        if (std.mem.trim(u8, self.description, &std.ascii.whitespace).len > 0) try writeModKvLine(w, arena, "  description  ", self.description, 512);
        if (self.source) |s| try writeModKvLine(w, arena, "  source       ", s, 1024);
        if (self.ref) |r| try writeModKvLine(w, arena, "  ref          ", r, 256);
        if (self.commit) |c| try writeModKvLine(w, arena, "  commit       ", c, 64);
        if (self.path) |p| try writeModKvLine(w, arena, "  path         ", p, 1024);
        if (self.err) |e| try writeModKvLine(w, arena, "  error        ", e, 256);
        try writeModProvidersText(w, arena, self.providers);
        try writeModAssetsText(w, arena, self.assets);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModShowSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("mod_show"),
            .name = self.name,
            .version = self.version,
            .status = self.status,
            .on = self.on,
            .description = self.description,
            .source = self.source,
            .ref = self.ref,
            .commit = self.commit,
            .pinned = self.pinned,
            .path = self.path,
            .@"error" = self.err,
        });
        try writeModProvidersJson(&j, self.providers);
        try writeModAssetsJson(&j, self.assets);
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const ModInstallPreviewSnapshot = struct {
    name: []const u8,
    version: []const u8,
    description: []const u8 = "",
    source: []const u8,
    commit: ?[]const u8 = null,
    providers: []const ModProviderView = &.{},
    assets: ModAssetsView = .{},

    pub fn render(self: ModInstallPreviewSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModInstallPreviewSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = &out.writer;

        try w.writeAll("Mod: ");
        try writeSafeInline(w, arena, self.name, 128);
        try w.writeAll(" (");
        try writeSafeInline(w, arena, self.version, 64);
        try w.writeAll(")\n");
        try writeModKvLine(w, arena, "  source       ", self.source, 1024);
        if (self.commit) |c| try writeModKvLine(w, arena, "  commit       ", c, 64);
        if (std.mem.trim(u8, self.description, &std.ascii.whitespace).len > 0) try writeModKvLine(w, arena, "  description  ", self.description, 512);
        try writeModProvidersText(w, arena, self.providers);
        try writeModAssetsText(w, arena, self.assets);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModInstallPreviewSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer, .stringify_strings = true };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("mod_preview"),
            .name = self.name,
            .version = self.version,
            .description = self.description,
            .source = self.source,
            .commit = self.commit,
        });
        try writeModProvidersJson(&j, self.providers);
        try writeModAssetsJson(&j, self.assets);
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

noinline fn writeSafeInline(w: *std.Io.Writer, arena: Allocator, value: []const u8, max_len: usize) !void {
    try w.writeAll((try text_utils.encodeTerminalSafeInline(arena, value, max_len)).bytes);
}

noinline fn writeModKvLine(w: *std.Io.Writer, arena: Allocator, label: []const u8, value: []const u8, max_len: usize) !void {
    try w.writeAll(label);
    try writeSafeInline(w, arena, value, max_len);
    try w.writeByte('\n');
}

noinline fn writeModCountHeader(w: *std.Io.Writer, label: []const u8, count: usize) !void {
    try w.writeAll(label);
    try writeDecU64(w, count);
    try w.writeByte('\n');
}

noinline fn writeAndMoreLine(w: *std.Io.Writer, prefix: []const u8, count: usize, suffix: []const u8) !void {
    try w.writeAll(prefix);
    try writeDecU64(w, count);
    try w.writeAll(suffix);
}

fn writeAlignedRow(w: *std.Io.Writer, row: [4][]const u8, widths: [3]usize) !void {
    for (0..3) |k| {
        try w.writeAll(row[k]);
        try w.splatByteAll(' ', widths[k] - text_utils.terminalSafeVisibleWidth(row[k]) + 2);
    }
    try w.writeAll(row[3]);
    try w.writeByte('\n');
}

fn writeModProvidersText(w: *std.Io.Writer, arena: Allocator, providers: []const ModProviderView) !void {
    if (providers.len == 0) return;
    try writeModCountHeader(w, "  providers    ", providers.len);
    for (providers) |p| {
        try w.writeAll("    ");
        try writeSafeInline(w, arena, p.name, 128);
        try w.writeAll("  ");
        try w.writeAll(p.protocol);
        try w.writeAll("  ");
        try writeSafeInline(w, arena, p.base_url, 1024);
        try w.writeByte('\n');
        if (p.command) |argv| {
            try w.writeAll("      runs");
            for (argv) |arg| {
                try w.writeByte(' ');
                try writeSafeInline(w, arena, arg, 1024);
            }
            try w.writeByte('\n');
        }
        for (p.sends) |send| {
            try w.writeAll("      sends $");
            try writeSafeInline(w, arena, send.env, 128);
            try w.writeAll(" in header ");
            try writeSafeInline(w, arena, send.header, 128);
            try w.writeByte('\n');
        }
    }
}

noinline fn writeModProvidersJson(j: *JsonOut, providers: []const ModProviderView) !void {
    try j.beginArrayField("providers");
    for (providers, 0..) |p, i| {
        if (i > 0) try j.w.writeByte(',');
        try j.beginObj();
        try j.fields(.{
            .name = p.name,
            .protocol = p.protocol,
            .base_url = p.base_url,
            .command = p.command,
        });
        try j.beginArrayField("sends");
        for (p.sends, 0..) |send, si| {
            if (si > 0) try j.w.writeByte(',');
            try j.obj(send);
        }
        try j.endArray();
        try j.endObj();
    }
    try j.endArray();
}

fn writeModAssetsText(w: *std.Io.Writer, arena: Allocator, assets: ModAssetsView) !void {
    try writeModAssetNameList(w, arena, "  skills       ", assets.skills, assets.skills_more);
    const profile_total = assets.profiles.len + assets.profiles_more;
    if (profile_total > 0) {
        try writeModCountHeader(w, "  profiles     ", profile_total);
        const shown = @min(assets.profiles.len, max_mod_preview_assets);
        for (assets.profiles[0..shown]) |profile| {
            try w.writeAll("    ");
            try writeSafeInline(w, arena, profile.name, 128);
            if (profile.permission_mode_ignored) try w.writeAll("  (fx ignores its permission_mode)");
            try w.writeByte('\n');
        }
        if (profile_total > shown) try writeAndMoreLine(w, "    and ", profile_total - shown, " more\n");
    }
    try writeModAssetNameList(w, arena, "  themes       ", assets.themes, assets.themes_more);
    try writeModMcpText(w, arena, assets.mcp);
}

fn writeModMcpText(w: *std.Io.Writer, arena: Allocator, servers: []const ModMcpView) !void {
    if (servers.len == 0) return;
    try writeModCountHeader(w, "  mcp          ", servers.len);
    const shown = @min(servers.len, max_mod_preview_assets);
    for (servers[0..shown]) |server| {
        try w.writeAll("    ");
        try writeSafeInline(w, arena, server.name, 128);
        try w.writeAll("  ");
        try w.writeAll(server.transport);
        try w.writeAll("  ");
        if (server.command) |command| {
            try writeSafeInline(w, arena, command, 1024);
            for (server.args) |arg| {
                try w.writeByte(' ');
                try writeSafeInline(w, arena, arg, 1024);
            }
        } else if (server.url) |url| {
            try writeSafeInline(w, arena, url, 1024);
        }
        try w.writeByte('\n');
        if (server.variables.len > 0) {
            try w.writeAll("      uses ");
            const names = @min(server.variables.len, max_mod_preview_assets);
            for (server.variables[0..names], 0..) |name, index| {
                if (index > 0) try w.writeAll(", ");
                try w.writeByte('$');
                try writeSafeInline(w, arena, name, 128);
            }
            if (server.variables.len > names) try writeAndMoreLine(w, ", and ", server.variables.len - names, " more");
            try w.writeByte('\n');
        }
        const headers = @min(server.headers.len, max_mod_preview_assets);
        for (server.headers[0..headers]) |header| {
            try w.writeAll("      header ");
            try writeSafeInline(w, arena, header.name, 128);
            if (header.env) |env| {
                try w.writeAll(" from $");
                try writeSafeInline(w, arena, env, 128);
            }
            try w.writeByte('\n');
        }
        if (server.headers.len > headers) try writeAndMoreLine(w, "      and ", server.headers.len - headers, " more headers\n");
    }
    if (servers.len > shown) try writeAndMoreLine(w, "    and ", servers.len - shown, " more\n");
}

fn writeModAssetNameList(w: *std.Io.Writer, arena: Allocator, label: []const u8, items: []const []const u8, more: usize) !void {
    const total = items.len + more;
    if (total == 0) return;
    try writeModCountHeader(w, label, total);
    const shown = @min(items.len, max_mod_preview_assets);
    for (items[0..shown]) |item| {
        try writeModKvLine(w, arena, "    ", item, 128);
    }
    if (total > shown) try writeAndMoreLine(w, "    and ", total - shown, " more\n");
}

noinline fn writeModAssetsJson(j: *JsonOut, assets: ModAssetsView) !void {
    try j.fields(.{
        .skills = assets.skills,
        .skills_more_count = assets.skills_more,
    });
    try j.beginArrayField("profiles");
    for (assets.profiles, 0..) |profile, i| {
        if (i > 0) try j.w.writeByte(',');
        try j.obj(profile);
    }
    try j.endArray();
    try j.fields(.{
        .profiles_more_count = assets.profiles_more,
        .themes = assets.themes,
        .themes_more_count = assets.themes_more,
    });
    try writeModMcpJson(j, assets.mcp);
}

noinline fn writeModMcpJson(j: *JsonOut, servers: []const ModMcpView) !void {
    try j.beginArrayField("mcp");
    for (servers, 0..) |server, i| {
        if (i > 0) try j.w.writeByte(',');
        try j.beginObj();
        try j.fields(.{
            .name = server.name,
            .transport = server.transport,
            .command = server.command,
            .args = server.args,
            .url = server.url,
            .variables = server.variables,
        });
        try j.beginArrayField("headers");
        for (server.headers, 0..) |header, hi| {
            if (hi > 0) try j.w.writeByte(',');
            try j.obj(header);
        }
        try j.endArray();
        try j.endObj();
    }
    try j.endArray();
}

pub const StatusSnapshot = struct {
    model: []const u8,
    model_origin: ?[]const u8 = null,
    effort: ?types.ReasoningEffort = null,
    provider_endpoint: ?[]const u8 = null,
    provider: model_provider.ProviderId = .gateway,
    update_channel: []const u8 = "stable",
    build_channel: []const u8 = "stable",
    build_revision: []const u8 = "",
    auth: auth_runtime.StatusSnapshot = .{},
    auth_help: ?[]const u8 = null,
    mcp: ?McpLocalSnapshot = null,
    mcp_config_error: ?[]const u8 = null,
    mcp_config_warning: ?mcp_contract.ProfileConfigWarning = null,
    permission_mode: types.PermissionMode,
    modes: ?SessionModes = null,
    commands: []const SessionCommand = &.{},
    workspace_root: []const u8,
    session: ?ShellSession = null,
    settings_error: ?[]const u8 = null,
    fx_home: ?[]const u8 = null,
    history_turns: usize,
    session_permission_grants: usize,
    agent_step_limit: usize,
    ultrafast_requested: bool = false,
    hooks: HooksStatus = .not_checked,

    pub const SessionModes = struct {
        current: []const u8,
        all: []const mode_contract.ModeSpec,
    };

    pub const SessionCommand = struct {
        name: []const u8,
        description: []const u8,
    };

    pub const native_acp_commands = [_]SessionCommand{
        .{ .name = "compact", .description = capitalized(command_specs.compact_description) },
    };

    fn capitalized(comptime text: []const u8) []const u8 {
        comptime {
            var out = text[0..text.len].*;
            out[0] = std.ascii.toUpper(out[0]);
            const final = out;
            return &final;
        }
    }

    pub const ShellSession = union(enum) {
        unavailable,
        open: struct {
            id: []const u8,
            saved: bool,
        },
    };

    pub fn panelRows(self: StatusSnapshot, alloc: Allocator) ![]PanelRow {
        var rows: std.ArrayList(PanelRow) = .empty;
        if (self.session) |session| try rows.append(alloc, .{ .label = "Session", .value = switch (session) {
            .unavailable => "none · this shell can't save sessions",
            .open => |open| try alloc.print("{s} · {s}", .{
                try safeText(alloc, open.id),
                if (open.saved) "saved" else "not saved yet",
            }),
        } });
        try rows.append(alloc, .{ .label = "Model", .value = try safeText(alloc, self.model) });
        if (self.provider != .gateway) {
            try rows.append(alloc, .{ .label = "Provider", .value = try safeText(alloc, providerDisplayName(&self.provider)) });
        }
        if (self.provider_endpoint) |endpoint| {
            try rows.append(alloc, .{ .label = "Endpoint", .value = try safeText(alloc, endpoint) });
        }
        if (self.provider != .gateway) {
            var connections: std.Io.Writer.Allocating = .init(alloc);
            try self.writeConnections(&connections.writer);
            try rows.append(alloc, .{ .label = "Connected", .value = try safeText(alloc, connections.written()) });
        }
        if (self.settings_error) |error_name| {
            try rows.append(alloc, .{ .label = "Settings", .value = try alloc.print("couldn't be read: {s}", .{error_name}) });
        } else {
            var auth: std.Io.Writer.Allocating = .init(alloc);
            try writeTerminalSafe(&auth.writer, alloc, self.auth.activeSourceLabel());
            if (self.auth.expired) try auth.writer.writeAll(" · expired");
            if (self.auth.refreshable()) try auth.writer.writeAll(" · refreshable");
            try rows.append(alloc, .{ .label = "Auth", .value = auth.written() });
            if (self.auth_help) |help| try rows.append(alloc, .{ .label = "Auth help", .value = try safeText(alloc, help) });
            if (self.auth.team) |team| try rows.append(alloc, .{ .label = "Team", .value = try safeText(alloc, team) });
        }
        try rows.append(alloc, .{ .label = "Permissions", .value = permissions.permissionModeDisplayLabel(self.permission_mode) });
        try rows.append(alloc, .{ .label = "Workspace", .value = try safeText(alloc, self.workspace_root) });
        try rows.append(alloc, .{ .label = "Turns", .value = try alloc.print("{d}", .{self.history_turns}) });
        try rows.append(alloc, .{ .label = "Session grants", .value = try alloc.print("{d}", .{self.session_permission_grants}) });
        try rows.append(alloc, .{
            .label = "Step limit",
            .value = if (self.agent_step_limit == 0) "unlimited" else try alloc.print("{d}", .{self.agent_step_limit}),
        });
        try rows.append(alloc, .{ .label = "Ultrafast", .value = if (self.ultrafast_requested) "requested" else "not requested" });
        try rows.append(alloc, .{ .label = "Updates", .value = try safeText(alloc, self.update_channel) });
        try rows.append(alloc, .{
            .label = "Build",
            .value = if (self.build_revision.len > 0)
                try alloc.print("{s} · {s}", .{ try safeText(alloc, self.build_channel), try safeText(alloc, self.build_revision) })
            else
                try safeText(alloc, self.build_channel),
        });
        return rows.toOwnedSlice(alloc);
    }

    pub fn render(self: StatusSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try writeKv(w, alloc, "[status] ", "=", .{
            .model = safeStr(self.model),
            .model_origin = omitStr(self.model_origin),
            .effort = omitStr(if (self.effort) |*e| e.label() else null),
            .model_source = omitSafeStr(if (self.provider != .gateway) providerDisplayName(&self.provider) else null),
            .provider_endpoint = omitSafeStr(self.provider_endpoint),
            .update_channel = self.update_channel,
            .build_channel = self.build_channel,
            .build_revision = omitStr(if (self.build_revision.len > 0) self.build_revision else null),
            .mcp_config_error = omitStr(self.mcp_config_error),
        });
        if (self.mcp_config_warning) |warning| {
            try w.writeAll("[status] mcp_config_warning=");
            try w.writeAll(@tagName(warning.cause));
            if (warning.key()) |key| {
                try w.writeAll(" key=");
                try writeTerminalSafe(w, alloc, key);
            }
            try w.writeAll(" additional_matches=");
            try writeDecU64(w, warning.additional_matches);
            try w.writeByte('\n');
        }
        var connections: std.Io.Writer.Allocating = .init(alloc);
        defer connections.deinit();
        if (self.provider != .gateway) try self.writeConnections(&connections.writer);
        try writeKv(w, alloc, "[status] ", "=", .{
            .auth = safeStr(self.auth.activeSourceLabel()),
            .connected_providers = omitSafeStr(if (self.provider != .gateway) connections.written() else null),
            .auth_refreshable = self.auth.refreshable(),
            .auth_expired = trueOnly(self.auth.expired),
            .auth_help = omitSafeStr(self.auth_help),
            .team = omitSafeStr(self.auth.team),
            .permission_mode = permissions.permissionModeDisplayLabel(self.permission_mode),
            .workspace = safeStr(self.workspace_root),
        });
        try writeHooksText(w, self.hooks);
        try writeKv(w, alloc, "[status] ", "=", .{
            .fx_home = omitSafeStr(self.fx_home),
            .history_turns = self.history_turns,
            .session_permission_grants = self.session_permission_grants,
            .agent_step_limit = self.agent_step_limit,
            .ultrafast_requested = self.ultrafast_requested,
        });
        if (self.mcp) |mcp| try mcp.writeText(w, alloc, "status");
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: StatusSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    fn writeConnections(self: StatusSnapshot, writer: *std.Io.Writer) !void {
        if (self.provider == .configured and self.auth.active_source == .configured) {
            try writer.writeAll(self.provider.label());
            if (!gatewayProviderConnected(self.auth) and
                !chatGptProviderConnected(self.auth) and
                !grokProviderConnected(self.auth) and
                !googleProviderConnected(self.auth)) return;
            try writer.writeAll(", ");
        }
        try writeConnectedProvidersText(writer, self.auth);
    }

    pub fn writeJson(self: StatusSnapshot, writer: *std.Io.Writer) !void {
        var j: JsonOut = .{ .w = writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("status"),
            .model = self.model,
            .model_origin = omitStr(self.model_origin),
            .effort = omitStr(if (self.effort) |*e| e.label() else null),
            .model_source = omitStr(if (self.provider != .gateway) providerDisplayName(&self.provider) else null),
            .provider_endpoint = omitStr(self.provider_endpoint),
            .update_channel = self.update_channel,
            .build_channel = self.build_channel,
            .build_revision = self.build_revision,
            .mcp_config_error = omitStr(self.mcp_config_error),
        });
        if (self.mcp_config_warning) |warning| {
            try j.key("mcp_config_warning");
            try j.obj(.{
                .cause = @tagName(warning.cause),
                .key = warning.key(),
                .additional_matches = warning.additional_matches,
            });
        }
        try j.fields(.{ .auth = self.auth.activeSourceLabel() });
        if (self.provider != .gateway) {
            try j.beginArrayField("connected_providers");
            var wrote_provider = false;
            const addProv = struct {
                fn put(jw: *std.Io.Writer, wrote: *bool, label: []const u8) !void {
                    if (wrote.*) try jw.writeByte(',');
                    try text_utils.writeJsonCompact(label, jw);
                    wrote.* = true;
                }
            }.put;
            if (self.provider == .configured and self.auth.active_source == .configured) try addProv(j.w, &wrote_provider, self.provider.label());
            if (gatewayProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "vercel-ai-gateway");
            if (chatGptProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "codex");
            if (grokProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "grok");
            if (googleProviderConnected(self.auth)) try addProv(j.w, &wrote_provider, "google");
            try j.endArray();
        }
        try j.fields(.{
            .auth_refreshable = self.auth.refreshable(),
            .auth_expired = trueOnly(self.auth.expired),
            .auth_help = omitStr(self.auth_help),
            .team = omitStr(self.auth.team),
            .permission_mode = permissionModeLabel(self.permission_mode),
        });
        if (self.modes) |modes| {
            try j.fields(.{ .mode = modes.current });
            try j.beginArrayField("modes");
            for (modes.all, 0..) |mode, index| {
                if (index > 0) try j.w.writeByte(',');
                try j.obj(.{
                    .id = mode.id,
                    .name = mode.name,
                    .description = mode.description,
                });
            }
            try j.endArray();
        }
        if (self.commands.len > 0) {
            try j.key("commands");
            try std.json.Stringify.value(self.commands, .{}, j.w);
        }
        try j.fields(.{
            .workspace = self.workspace_root,
            .fx_home = omitStr(self.fx_home),
            .history_turns = self.history_turns,
            .session_permission_grants = self.session_permission_grants,
            .agent_step_limit = self.agent_step_limit,
            .ultrafast_requested = self.ultrafast_requested,
        });
        if (self.mcp) |mcp| {
            try j.key("mcp");
            try mcp.writeJson(j.w);
        }
        switch (self.hooks) {
            .not_checked => {},
            .unavailable => {
                try j.key("hooks");
                try j.w.writeAll("null");
            },
            .summary => |summary| {
                try j.key("hooks");
                try j.obj(.{
                    .enabled = summary.enabled,
                    .count = summary.count,
                    .trusted = summary.trusted,
                    .waiting = summary.waiting,
                    .changed = summary.changed,
                    .disabled = summary.disabled,
                    .problems = summary.problems.len,
                    .trust_refused = summary.trust_refused,
                });
            },
        }
        try j.endObj();
    }
};

pub const PanelRow = struct {
    label: []const u8,
    value: []const u8,
    item: bool = false,
};

pub const PermissionsSnapshot = struct {
    workspace_root: []const u8,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    rules: types.PermissionRuleSet = .{},
    runtime_grants_available: bool = true,
    saved_rules: ?[]const SavedRule = null,

    pub const SavedRule = struct {
        id: u64,
        decision: []const u8,
        identity: []const u8,
    };

    pub fn render(self: PermissionsSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: PermissionsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        try w.writeAll("[permissions] mode=");
        try w.writeAll(permissions.permissionModeDisplayLabel(self.mode));
        try w.writeByte('\n');
        try writePermissionRulesText(w, self.rules);
        if (self.grants.len == 0) {
            try w.writeAll("[permissions] session grants: (none)\n");
            return try out.toOwnedSlice();
        }

        try w.writeAll("[permissions] session grants:\n");
        for (self.grants) |grant| {
            const display_target = try displayGrantTarget(alloc, self.workspace_root, grant);
            defer alloc.free(display_target);
            try w.writeAll(" - ");
            try writeSafe(w, grant.tool_name);
            try w.writeAll(" -> ");
            try writeSafe(w, display_target);
            try w.writeByte('\n');
        }

        return try out.toOwnedSlice();
    }

    pub fn panelRows(self: PermissionsSnapshot, alloc: Allocator) ![]PanelRow {
        var rows: std.ArrayList(PanelRow) = .empty;
        try rows.append(alloc, .{ .label = "Mode", .value = permissions.permissionModeDisplayLabel(self.mode) });
        try rows.append(alloc, .{ .label = "Configured rules", .value = try countText(alloc, self.rules.rules.len) });
        for (self.rules.rules) |rule| try rows.append(alloc, .{ .label = "", .item = true, .value = try safeText(alloc, try alloc.print(
            "{s} {s} → {s}",
            .{ @tagName(rule.action), rule.permission, rule.pattern },
        )) });
        try rows.append(alloc, .{ .label = "Session grants", .value = try countText(alloc, self.grants.len) });
        for (self.grants) |grant| try rows.append(alloc, .{ .label = "", .item = true, .value = try safeText(alloc, try alloc.print(
            "{s} → {s}",
            .{ grant.tool_name, try displayGrantTarget(alloc, self.workspace_root, grant) },
        )) });
        if (self.saved_rules) |saved| {
            try rows.append(alloc, .{ .label = "Saved rules", .value = try countText(alloc, saved.len) });
            for (saved) |rule| try rows.append(alloc, .{ .label = "", .item = true, .value = try safeText(alloc, try alloc.print(
                "{d} {s} {s}",
                .{ rule.id, rule.decision, rule.identity },
            )) });
        }
        try rows.append(alloc, .{ .label = "Change mode", .value = "/permissions ask, auto, full-access, or reset" });
        try rows.append(alloc, .{ .label = "Remember", .value = "/permissions remember allow|deny <tool-name> <arguments-json>" });
        try rows.append(alloc, .{ .label = "Revoke", .value = "/permissions revoke <rule-id>" });
        return rows.toOwnedSlice(alloc);
    }

    pub fn renderJson(self: PermissionsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("permissions"),
            .mode = permissionModeLabel(self.mode),
            .grant_count = self.grants.len,
            .grant_scope = strVal("session"),
            .runtime_grants_available = self.runtime_grants_available,
            .rules_scope = strVal("persistent_config"),
        });
        try j.key("rules");
        try writePermissionRulesJson(j.w, self.rules);
        try j.beginArrayField("grants");
        for (self.grants, 0..) |grant, i| {
            if (i > 0) try j.w.writeByte(',');
            const display_target = try displayGrantTarget(alloc, self.workspace_root, grant);
            defer alloc.free(display_target);
            try j.obj(.{
                .tool_name = grant.tool_name,
                .target_path = grant.target_path,
                .display_target = display_target,
            });
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const ModelDetail = struct {
    name: ?[]const u8 = null,
    efforts: model_capabilities.ReasoningEffortOptions = .{},
    fast: bool = false,
    ultrafast: bool = false,
};

pub const ConnectionModels = struct {
    name: []const u8,
    mod_name: ?[]const u8,
    ids: []const []const u8,
};

pub const ModelListSnapshot = struct {
    ids: []const []const u8,
    details: []const ModelDetail = &.{},
    provider: model_provider.ProviderId = .gateway,
    limit: ?usize = null,
    private_models_hidden: bool = false,
    public_only_reason: ?credentials.CatalogPublicOnlyReason = null,
    connections: []const ConnectionModels = &.{},

    pub fn render(self: ModelListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        if (self.connections.len == 0) return self.renderActiveText(alloc);

        const active = try self.renderActiveText(alloc);
        defer alloc.free(active);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll(active);
        for (self.connections) |connection| try writeConnectionText(&out.writer, connection);
        try out.writer.writeAll("[models] use one with fx provider <name> or /provider\n");
        return try out.toOwnedSlice();
    }

    fn writeConnectionText(w: *std.Io.Writer, connection: ConnectionModels) !void {
        try w.writeAll("[models] ");
        try writeSafe(w, connection.name);
        if (connection.mod_name) |mod| {
            try w.writeAll(" (mod ");
            try writeSafe(w, mod);
            try w.writeAll("): ");
        } else {
            try w.writeAll(" (settings): ");
        }
        if (connection.ids.len == 0) {
            try w.writeAll("no models declared\n");
        } else {
            try writeDecU64(w, connection.ids.len);
            try w.writeAll(" declared\n");
        }
        for (connection.ids) |id| {
            try w.writeAll(" - ");
            try writeSafe(w, id);
            try w.writeByte('\n');
        }
    }

    fn renderActiveText(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        return self.renderActiveLines(alloc, "[models] ", true);
    }

    pub fn renderInteractiveBody(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        return self.renderActiveLines(alloc, "", false);
    }

    noinline fn renderActiveLines(self: ModelListSnapshot, alloc: Allocator, prefix: []const u8, trailing_newline: bool) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        if (self.ids.len == 0) {
            try w.writeAll(prefix);
            try w.writeAll("no models returned by ");
            try writeSafe(w, self.emptyCatalogProviderName());
            if (self.catalogExplanation()) |explanation| {
                try w.writeByte('\n');
                try w.writeAll(prefix);
                try w.writeAll(explanation);
            }
            if (trailing_newline) try w.writeByte('\n');
            return try out.toOwnedSlice();
        }

        try w.writeAll(prefix);
        try writeDecU64(w, self.ids.len);
        try w.writeAll(" available");
        const shown = self.shownCount();
        for (self.ids[0..shown]) |id| {
            try w.writeAll("\n - ");
            try writeSafe(w, id);
            if (self.provider != .gateway) {
                try w.writeAll(" · ");
                try writeSafe(w, providerDisplayName(&self.provider));
            }
        }
        if (self.ids.len > shown) {
            try w.writeAll("\n ... and ");
            try writeDecU64(w, self.ids.len - shown);
            try w.writeAll(" more");
        }
        if (self.catalogExplanation()) |explanation| {
            try w.writeByte('\n');
            try w.writeAll(prefix);
            try w.writeAll(explanation);
        }
        if (trailing_newline) try w.writeByte('\n');
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: ModelListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };

        const shown = self.shownCount();
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("models"),
            .count = self.ids.len,
            .shown_count = shown,
            .more_count = self.ids.len - shown,
            .private_models_hidden = self.private_models_hidden,
            .ids = self.ids[0..shown],
        });
        const has_details = self.ids.len > 0 and self.details.len == self.ids.len;
        if (self.provider != .gateway or has_details) {
            try j.beginArrayField("models");
            for (self.ids[0..shown], 0..) |id, i| {
                if (i > 0) try j.w.writeByte(',');
                try j.beginObj();
                try j.fields(.{
                    .id = id,
                    .source = omitStr(if (self.provider != .gateway) providerDisplayName(&self.provider) else null),
                });
                if (has_details) try writeModelDetailJson(&j, &self.details[i]);
                try j.endObj();
            }
            try j.endArray();
        }
        if (self.connections.len > 0) try writeConnectionsJson(&j, self.connections);
        try j.endObj();
        return try out.toOwnedSlice();
    }

    noinline fn writeConnectionsJson(j: *JsonOut, connections: []const ConnectionModels) !void {
        try j.beginArrayField("connections");
        for (connections, 0..) |connection, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.obj(.{
                .name = connection.name,
                .source = strVal(if (connection.mod_name == null) "settings" else "mod"),
                .mod = connection.mod_name,
                .ids = connection.ids,
            });
        }
        try j.endArray();
    }

    noinline fn writeModelDetailJson(j: *JsonOut, detail: *const ModelDetail) !void {
        try j.fields(.{ .name = omitStr(detail.name) });
        try j.beginArrayField("efforts");
        for (detail.efforts.slice(), 0..) |effort, i| {
            if (i > 0) try j.w.writeByte(',');
            try text_utils.writeJsonCompact(effort.label(), j.w);
        }
        try j.endArray();
        try j.fields(.{
            .fast = detail.fast,
            .ultrafast = detail.ultrafast,
        });
    }

    fn shownCount(self: ModelListSnapshot) usize {
        return if (self.limit) |value| @min(self.ids.len, value) else self.ids.len;
    }

    fn emptyCatalogProviderName(self: ModelListSnapshot) []const u8 {
        return switch (self.provider) {
            .gateway => "gateway",
            .codex => provider_catalog.label(.codex),
            .grok => provider_catalog.label(.grok),
            .google => provider_catalog.label(.google),
            .configured => "configured provider",
        };
    }

    fn catalogExplanation(self: ModelListSnapshot) ?[]const u8 {
        if (self.provider == .configured) return "Models from settings and, with fetch_models, the server; explicit model IDs need no catalog.";
        if (!self.private_models_hidden) return null;
        const reason = self.public_only_reason orelse return "Using the public model catalog.";
        return switch (reason) {
            .no_credential => "Using the public model catalog; sign in with Vercel or use an AI Gateway API key for team-private models.",
            .fx_login_team_required => "Choose a Vercel team to load its private models.",
            .fx_login_refresh_required => "Vercel sign-in must refresh before team-private models can load.",
            .credential_refresh_required => "The selected sign-in must refresh before authenticated models can load.",
            .credential_refresh_failed => "Vercel sign-in refresh failed; using the public model catalog.",
            .authenticated_credential_rejected => "Your Gateway credential was rejected; using the public model catalog.",
            .chatgpt_subscription => "Codex models require an authenticated Codex catalog.",
            .grok_subscription => "Grok models require an authenticated Grok catalog.",
        };
    }
};

pub const ListStyle = session_list_text.Style;

pub const SessionListSnapshot = struct {
    sessions: []const session_store.SessionSummary,
    has_more: bool = false,
    next_cursor: ?[]const u8 = null,
    skipped_invalid: usize = 0,
    all_workspaces: bool = false,
    style: ListStyle = .{},

    pub fn render(self: SessionListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try session_list_text.writeSaved(&out.writer, alloc, .{
            .sessions = self.sessions,
            .has_more = self.has_more,
            .next_cursor = self.next_cursor,
            .skipped_invalid = self.skipped_invalid,
            .all_workspaces = self.all_workspaces,
        }, self.style);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionListSnapshot, alloc: Allocator) ![]u8 {
        if (self.sessions.len == 0 and self.skipped_invalid == 0) {
            return alloc.dupe(u8, "{\"kind\":\"sessions\",\"count\":0,\"sessions\":[]}");
        }

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("sessions"),
            .count = self.sessions.len,
            .skipped_invalid = nzU64(self.skipped_invalid),
            .has_more = trueOnly(self.has_more),
            .next_cursor = omitStr(if (self.has_more) self.next_cursor orelse "" else null),
        });
        try j.beginArrayField("sessions");
        for (self.sessions, 0..) |entry, i| {
            if (i > 0) try j.w.writeByte(',');
            try j.beginObj();
            try writeSessionSummaryFields(&j, entry);
            try j.endObj();
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const SessionSummarySnapshot = struct {
    summary: session_store.SessionSummary,

    pub fn render(self: SessionSummarySnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionSummarySnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("[session] ");
        try writeSafe(&out.writer, self.summary.id);
        try out.writer.writeByte('\n');
        try writeKv(&out.writer, alloc, "", ": ", .{
            .created_at_ms = self.summary.created_at_ms,
            .updated_at_ms = self.summary.updated_at_ms,
            .language = safeStr(self.summary.conversation_language.view()),
            .history_len = self.summary.history_len,
        });
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionSummarySnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };
        try j.beginObj();
        try j.fields(.{ .kind = strVal("session_summary") });
        try writeSessionSummaryFields(&j, self.summary);
        try j.endObj();
        return out.toOwnedSlice();
    }
};

noinline fn writeSessionSummaryFields(j: *JsonOut, summary: session_store.SessionSummary) !void {
    try j.fields(.{
        .id = summary.id,
        .title = summary.title orelse session_display_metadata.fallback_title,
        .preview = summary.preview,
        .workspace_root = summary.workspace_root,
        .origin_workspace_root = summary.origin_workspace_root,
        .created_at_ms = summary.created_at_ms,
        .updated_at_ms = summary.updated_at_ms,
        .history_len = summary.history_len,
        .conversation_language = summary.conversation_language.view(),
    });
}

pub const SessionDetailSnapshot = struct {
    state: session_codec.DurableSessionState,
    tail: ?usize = null,
    address: ?[]const u8 = null,

    fn firstShown(self: SessionDetailSnapshot) usize {
        const count = self.tail orelse return 0;
        return self.state.history.len - @min(count, self.state.history.len);
    }

    pub fn render(self: SessionDetailSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: SessionDetailSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;

        const state = self.state;
        const first = self.firstShown();
        try w.writeAll("[session] ");
        try writeSafe(w, state.id);
        try w.writeByte('\n');
        try writeKv(w, alloc, "", ": ", .{
            .address = omitSafeStr(self.address),
            .created_at_ms = state.created_at_ms,
            .updated_at_ms = state.updated_at_ms,
            .language = safeStr(state.conversation_language.view()),
            .history_len = state.history.len,
            .first_turn = optU64Omit(if (self.tail != null) first + 1 else null),
        });

        if (state.history.len == 0) {
            try w.writeAll("\n(no history yet)\n");
            return try out.toOwnedSlice();
        }

        for (state.history[first..], first..) |turn, i| {
            try w.writeAll("\n[turn ");
            try writeDecU64(w, i + 1);
            try w.writeAll("]\n");
            try writeSessionHistoryTurnText(w, alloc, turn);
        }

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: SessionDetailSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var j: JsonOut = .{ .w = &out.writer };

        const state = self.state;
        const first = self.firstShown();
        try j.beginObj();
        try j.fields(.{
            .kind = strVal("session_detail"),
            .id = state.id,
            .address = omitStr(self.address),
            .created_at_ms = state.created_at_ms,
            .updated_at_ms = state.updated_at_ms,
            .history_len = state.history.len,
            .first_turn = optU64Omit(if (self.tail != null) first + 1 else null),
            .conversation_language = state.conversation_language.view(),
        });
        try j.beginArrayField("history");
        for (state.history[first..], 0..) |turn, i| {
            if (i > 0) try j.w.writeByte(',');
            try writeSessionHistoryTurnJson(j.w, turn);
        }
        try j.endArray();
        try j.endObj();
        return try out.toOwnedSlice();
    }
};

pub const LiveSessionListSnapshot = struct {
    sessions: []const session_store.LiveSession,
    all_workspaces: bool = false,
    style: ListStyle = .{},

    pub fn render(self: LiveSessionListSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: LiveSessionListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try session_list_text.writeLive(&out.writer, alloc, self.sessions, self.all_workspaces, self.style);
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: LiveSessionListSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("{{\"kind\":\"live_sessions\",\"count\":{d},\"sessions\":[", .{self.sessions.len});
        for (self.sessions, 0..) |entry, i| {
            if (i > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"id\":");
            try text_utils.writeJsonCompact(entry.summary.id, &out.writer);
            try out.writer.writeAll(",\"title\":");
            try text_utils.writeJsonCompact(entry.summary.title orelse session_display_metadata.fallback_title, &out.writer);
            try out.writer.writeAll(",\"workspace_root\":");
            try text_utils.writeJsonCompact(entry.summary.workspace_root, &out.writer);
            try out.writer.writeAll(",\"saved_model\":");
            try text_utils.writeJsonCompact(entry.saved_model, &out.writer);
            try out.writer.print(",\"state\":\"{s}\",\"pid\":", .{@tagName(entry.state)});
            try text_utils.writeJsonCompact(entry.pid, &out.writer);
            try out.writer.print(",\"created_at_ms\":{d},\"updated_at_ms\":{d},\"agents\":", .{ entry.summary.created_at_ms, entry.summary.updated_at_ms });
            try writeLiveAgentsJson(&out.writer, entry.agents);
            try out.writer.writeByte('}');
        }
        try out.writer.writeAll("]}");
        return try out.toOwnedSlice();
    }
};

fn writeLiveAgentsJson(writer: *std.Io.Writer, agents: []const session_store.LiveAgent) !void {
    try writer.writeByte('[');
    for (agents, 0..) |agent, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try text_utils.writeJsonCompact(agent.name, writer);
        try writer.writeAll(",\"address\":");
        try text_utils.writeJsonCompact(agent.address, writer);
        try writer.writeAll(",\"id\":");
        try text_utils.writeJsonCompact(agent.id, writer);
        try writer.print(",\"state\":\"{s}\",\"agents\":", .{@tagName(agent.state)});
        try writeLiveAgentsJson(writer, agent.agents);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

pub const SessionRecoverySnapshot = struct {
    result: session_store.SessionRecoveryResult,

    pub fn render(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
    ) ![]u8 {
        const result = self.result;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const recovered_id = text_utils.terminalSafe(result.recovered_session_id);
        try out.writer.print("[session recovery] copied {f} to {f}\nhistory_turns: {d}\n", .{
            text_utils.terminalSafe(result.source_session_id),
            recovered_id,
            result.history_len,
        });
        if (result.status == .recovered_with_unverified_artifacts) {
            try out.writer.writeAll("warning: legacy command artifacts could not be authenticated\n");
        }
        if (result.permission_rules_dropped) {
            try out.writer.writeAll("warning: saved permission rules could not be read and were not copied\n");
        }
        try out.writer.print("resume: fx --resume {f}\n", .{recovered_id});
        return try out.toOwnedSlice();
    }

    pub fn renderJson(
        self: SessionRecoverySnapshot,
        alloc: Allocator,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll(
            "{\"kind\":\"session_recovery\",\"source_id\":",
        );
        try text_utils.writeJsonCompact(
            self.result.source_session_id,
            &out.writer,
        );
        try out.writer.writeAll(",\"recovered_id\":");
        try text_utils.writeJsonCompact(
            self.result.recovered_session_id,
            &out.writer,
        );
        try out.writer.writeAll(",\"status\":");
        try text_utils.writeJsonCompact(
            @tagName(self.result.status),
            &out.writer,
        );
        try out.writer.print(
            ",\"history_turns\":{d},\"permission_rules_dropped\":{}",
            .{ self.result.history_len, self.result.permission_rules_dropped },
        );
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

pub const SessionForkSnapshot = struct {
    result: session_store.SessionForkResult,

    pub fn render(
        self: SessionForkSnapshot,
        alloc: Allocator,
        format: OutputFormat,
    ) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(
        self: SessionForkSnapshot,
        alloc: Allocator,
    ) ![]u8 {
        const result = self.result;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const fork_id = text_utils.terminalSafe(result.fork_session_id);
        try out.writer.print("[session fork] copied {f} to {f}\nhistory_turns: {d}\n", .{
            text_utils.terminalSafe(result.source_session_id),
            fork_id,
            result.history_len,
        });
        if (result.copied_agents > 0) {
            try out.writer.print("copied_agents: {d}\n", .{result.copied_agents});
        }
        if (!result.files_complete) {
            try out.writer.writeAll("warning: some side files could not be copied\n");
        }
        try out.writer.print("resume: fx --resume {f}\n", .{fork_id});
        return try out.toOwnedSlice();
    }

    pub fn renderJson(
        self: SessionForkSnapshot,
        alloc: Allocator,
    ) ![]u8 {
        const result = self.result;
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"kind\":\"session_fork\",\"source_id\":");
        try text_utils.writeJsonCompact(result.source_session_id, &out.writer);
        try out.writer.writeAll(",\"fork_id\":");
        try text_utils.writeJsonCompact(result.fork_session_id, &out.writer);
        try out.writer.writeAll(",\"workspace_root\":");
        try text_utils.writeJsonCompact(result.workspace_root, &out.writer);
        try out.writer.print(
            ",\"history_turns\":{d},\"copied_agents\":{d},\"files_complete\":{}}}",
            .{ result.history_len, result.copied_agents, result.files_complete },
        );
        return try out.toOwnedSlice();
    }
};

pub const SessionConvertSnapshot = struct {
    converted: usize,
    busy: usize,
    unreadable: usize,
    skipped: []const Skipped,
    left_out: []const LeftOut = &.{},
    kept: []const Kept = &.{},

    pub const Kept = struct {
        id: []const u8,
        reason: []const u8,
    };

    pub const Skipped = struct {
        id: []const u8,
        code: []const u8,
        reason: ?[]const u8,
    };

    pub const LeftOut = struct {
        id: []const u8,
        member: []const u8,
        file: []const u8,
        cause: []const u8,
        reason: []const u8,
        bytes: u64,
        limit: u64,
    };

    pub fn render(self: SessionConvertSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    fn renderText(self: SessionConvertSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("converted {d}, busy {d}, unreadable {d}\n", .{ self.converted, self.busy, self.unreadable });
        const safe = text_utils.terminalSafeTextLine;
        for (self.skipped) |skipped| {
            if (skipped.reason) |reason| {
                try out.writer.print("{f}: unreadable: {f}\n", .{ safe(skipped.id), safe(reason) });
            } else if (std.mem.eql(u8, skipped.code, "SessionBusy")) {
                try out.writer.print("{f}: busy, open in another fx\n", .{safe(skipped.id)});
            } else try out.writer.print("{f}: unreadable\n", .{safe(skipped.id)});
        }
        for (self.left_out) |left| {
            try out.writer.print("{f}: converted without {f}", .{ safe(left.id), safe(left.file) });
            if (!std.mem.eql(u8, left.member, left.id)) try out.writer.print(" of its subagent {f}", .{safe(left.member)});
            try out.writer.print(" because {f}; ~/.fx/sessions/{f} keeps it\n", .{ safe(left.reason), safe(left.member) });
        }
        for (self.kept) |kept| try out.writer.print("{f}: kept as it is: {f}\n", .{ safe(kept.id), safe(kept.reason) });
        return out.toOwnedSlice();
    }

    fn renderJson(self: SessionConvertSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.print("{{\"kind\":\"sessions_convert\",\"converted\":{d},\"busy\":{d},\"unreadable\":{d}", .{ self.converted, self.busy, self.unreadable });
        if (self.skipped.len > 0) {
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(self.skipped[0].code, &out.writer);
        }
        try out.writer.writeAll(",\"skipped\":[");
        for (self.skipped, 0..) |skipped, index| {
            if (index > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"id\":");
            try text_utils.writeJsonCompact(skipped.id, &out.writer);
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(skipped.code, &out.writer);
            if (skipped.reason) |reason| {
                try out.writer.writeAll(",\"reason\":");
                try text_utils.writeJsonCompact(reason, &out.writer);
            }
            try out.writer.writeByte('}');
        }
        try out.writer.writeAll("],\"left_out\":[");
        for (self.left_out, 0..) |left, index| {
            if (index > 0) try out.writer.writeByte(',');
            try text_utils.writeJsonCompact(left, &out.writer);
        }
        try out.writer.writeAll("],\"kept\":");
        try text_utils.writeJsonCompact(self.kept, &out.writer);
        try out.writer.writeByte('}');
        return out.toOwnedSlice();
    }
};

pub const DoctorSnapshot = struct {
    version: []const u8 = "",
    workspace_root: []const u8,
    model: []const u8,
    provider: model_provider.ProviderId = .gateway,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: types.PermissionMode,
    agent_step_limit: usize,
    checks: []const doctor_runtime.Check,
    mcp: ?McpLocalSnapshot = null,

    pub fn render(self: DoctorSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: DoctorSnapshot, alloc: Allocator) ![]u8 {
        return self.renderTextStyled(alloc, .{});
    }

    pub const TextStyle = struct {
        color: bool = false,
        columns: ?usize = null,
    };

    pub fn renderTextStyled(self: DoctorSnapshot, alloc: Allocator, style: TextStyle) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const w = &out.writer;
        const paint: DoctorPaint = .{ .color = style.color };

        try paint.begin(w, .bold);
        try w.writeAll("fx doctor");
        try paint.end(w);
        if (self.version.len > 0) {
            try w.writeAll("  ");
            try paint.begin(w, .dim);
            try w.writeAll("fx ");
            try writeTerminalSafe(w, alloc, self.version);
            try paint.end(w);
        }
        try w.writeAll("\n\n");

        try writeDoctorField(w, alloc, "Workspace", self.workspace_root, style.columns);
        var value: std.Io.Writer.Allocating = .init(alloc);
        defer value.deinit();
        const v = &value.writer;
        try v.writeAll(self.model);
        if (self.provider != .gateway) try v.print(" via {s}", .{providerDisplayName(&self.provider)});
        try writeDoctorField(w, alloc, "Model", value.written(), style.columns);
        value.clearRetainingCapacity();
        try v.writeAll(self.auth.activeSourceLabel());
        if (self.auth.team) |team| try v.print(" \u{00b7} team {s}", .{team});
        if (self.auth.expired) try v.writeAll(" \u{00b7} expired");
        try writeDoctorField(w, alloc, "Auth", value.written(), style.columns);
        try writeDoctorField(w, alloc, "Permissions", permissions.permissionModeDisplayLabel(self.permission_mode), style.columns);
        try writeDoctorFieldLabel(w, "Step limit");
        if (self.agent_step_limit == 0) try w.writeAll("none\n") else try w.print("{d}\n", .{self.agent_step_limit});
        if (self.mcp) |mcp| {
            value.clearRetainingCapacity();
            try v.print("{d} server{s}", .{ mcp.servers.len, if (mcp.servers.len == 1) "" else "s" });
            if (mcp.configuration_issues.len > 0) try v.print(" \u{00b7} {d} config issue{s}", .{ mcp.configuration_issues.len, if (mcp.configuration_issues.len == 1) "" else "s" });
            if (mcp.inspection_error) |error_name| try v.print(" \u{00b7} could not be read: {s}", .{error_name});
            try writeDoctorField(w, alloc, "MCP", value.written(), style.columns);
        }

        for (std.enums.values(DoctorGroup)) |group| {
            var shown = false;
            for (self.checks) |entry| {
                if (DoctorGroup.of(entry.name) != group) continue;
                if (std.mem.eql(u8, entry.name, "workspace") and entry.status == .ok) continue;
                if (!shown) {
                    try w.writeByte('\n');
                    try paint.begin(w, .bold);
                    try w.writeAll(group.title());
                    try paint.end(w);
                    try w.writeByte('\n');
                    shown = true;
                }
                try w.writeAll("  ");
                try paint.begin(w, switch (entry.status) {
                    .ok => .green,
                    .warn => .yellow,
                    .fail => .red,
                });
                try w.writeAll(doctorStatusMark(entry.status));
                try paint.end(w);
                try w.writeByte(' ');
                try paint.begin(w, .dim);
                try writeTerminalSafe(w, alloc, entry.name);
                try paint.end(w);
                try w.splatByteAll(' ', @max(1, doctor_name_width -| entry.name.len));
                try writeDoctorWrapped(w, alloc, entry.detail, doctor_detail_column, style.columns);
                try w.writeByte('\n');
                if (entry.fix) |fix| {
                    try w.splatByteAll(' ', doctor_detail_column);
                    try paint.begin(w, .dim);
                    try w.writeAll("fix:");
                    try paint.end(w);
                    try w.writeByte(' ');
                    try writeDoctorWrapped(w, alloc, fix, doctor_fix_column, style.columns);
                    try w.writeByte('\n');
                }
            }
        }

        const counts = countDoctorChecks(self.checks);
        try w.writeByte('\n');
        try w.print("{d} ok \u{00b7} ", .{counts.ok});
        if (counts.warn > 0) try paint.begin(w, .yellow);
        try w.print("{d} warning{s}", .{ counts.warn, if (counts.warn == 1) "" else "s" });
        if (counts.warn > 0) try paint.end(w);
        try w.writeAll(" \u{00b7} ");
        if (counts.fail > 0) try paint.begin(w, .red);
        try w.print("{d} failure{s}", .{ counts.fail, if (counts.fail == 1) "" else "s" });
        if (counts.fail > 0) try paint.end(w);
        try w.writeByte('\n');

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: DoctorSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try self.writeJson(&out.writer);
        return try out.toOwnedSlice();
    }

    pub fn writeJson(self: DoctorSnapshot, writer: *std.Io.Writer) !void {
        const counts = countDoctorChecks(self.checks);
        try writer.print(
            "{{\"kind\":\"doctor\",\"ok_count\":{d},\"warn_count\":{d},\"fail_count\":{d}",
            .{ counts.ok, counts.warn, counts.fail },
        );
        if (self.version.len > 0) {
            try writer.writeAll(",\"version\":");
            try text_utils.writeJsonCompact(self.version, writer);
        }
        try writer.writeAll(",\"workspace\":");
        try text_utils.writeJsonCompact(self.workspace_root, writer);
        try writer.writeAll(",\"model\":");
        try text_utils.writeJsonCompact(self.model, writer);
        if (self.provider != .gateway) {
            try writer.writeAll(",\"model_source\":");
            try text_utils.writeJsonCompact(providerDisplayName(&self.provider), writer);
        }
        try writer.writeAll(",\"auth\":");
        try text_utils.writeJsonCompact(self.auth.activeSourceLabel(), writer);
        try writer.print(",\"auth_refreshable\":{}", .{self.auth.refreshable()});
        if (self.auth.expired) try writer.writeAll(",\"auth_expired\":true");
        if (self.auth.team) |team| {
            try writer.writeAll(",\"team\":");
            try text_utils.writeJsonCompact(team, writer);
        }
        try writer.writeAll(",\"permission_mode\":");
        try text_utils.writeJsonCompact(permissionModeLabel(self.permission_mode), writer);
        try writer.print(",\"agent_step_limit\":{d},\"checks\":[", .{self.agent_step_limit});

        for (self.checks, 0..) |entry, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try text_utils.writeJsonCompact(entry.name, writer);
            try writer.writeAll(",\"status\":");
            try text_utils.writeJsonCompact(checkStatusLabel(entry.status), writer);
            try writer.writeAll(",\"detail\":");
            try text_utils.writeJsonCompact(entry.detail, writer);
            if (entry.fix) |fix| {
                try writer.writeAll(",\"fix\":");
                try text_utils.writeJsonCompact(fix, writer);
            }
            try writer.writeByte('}');
        }

        try writer.writeByte(']');
        if (self.mcp) |mcp| {
            try writer.writeAll(",\"mcp\":");
            try mcp.writeJson(writer);
        }
        try writer.writeByte('}');
    }
};

pub const CreditsSnapshot = struct {
    balance: ?[]const u8 = null,
    used: ?[]const u8 = null,
    plan: ?[]const u8 = null,
    token_pass: ?TokenPassCredit = null,
    no_token_pass: bool = false,
    raw_json: ?[]const u8 = null,
    err_message: ?[]const u8 = null,

    pub const TokenPassCredit = struct {
        remaining: ?[]const u8 = null,
        resets_at: ?[]const u8 = null,
    };

    pub fn deinit(self: *CreditsSnapshot, alloc: Allocator) void {
        if (self.balance) |value| alloc.free(value);
        if (self.used) |value| alloc.free(value);
        if (self.plan) |value| alloc.free(value);
        if (self.token_pass) |credit| {
            if (credit.remaining) |value| alloc.free(value);
            if (credit.resets_at) |value| alloc.free(value);
        }
        if (self.err_message) |value| alloc.free(value);
        self.* = undefined;
    }

    fn hasFields(self: CreditsSnapshot) bool {
        return self.balance != null or self.used != null or self.plan != null or self.token_pass != null;
    }

    pub fn render(self: CreditsSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: CreditsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.err_message) |msg| {
            try out.writer.print("[credits] error: {f}\n", .{text_utils.terminalSafe(msg)});
            return try out.toOwnedSlice();
        }

        if (self.balance) |b| {
            try out.writer.print("[credits] balance={f}\n", .{text_utils.terminalSafe(b)});
        }
        if (self.used) |u| {
            try out.writer.print("[credits] used={f}\n", .{text_utils.terminalSafe(u)});
        }
        if (self.plan) |p| {
            try out.writer.print("[credits] plan={f}\n", .{text_utils.terminalSafe(p)});
        }
        if (self.token_pass) |credit| {
            if (credit.remaining) |remaining| try out.writer.print("[credits] token_pass_remaining={f}\n", .{text_utils.terminalSafe(remaining)});
            if (credit.resets_at) |resets_at| try out.writer.print("[credits] token_pass_resets_at={f}\n", .{text_utils.terminalSafe(resets_at)});
        }

        if (!self.hasFields()) {
            if (self.raw_json) |raw| {
                try out.writer.print("[credits] {f}\n", .{text_utils.terminalSafe(raw)});
            } else {
                try out.writer.writeAll("[credits] no data returned by gateway\n");
            }
        }

        return try out.toOwnedSlice();
    }

    pub fn renderInteractiveBody(self: CreditsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.err_message) |msg| return alloc.print("{f}", .{text_utils.terminalSafe(msg)});
        var wrote_field = false;
        if (self.balance) |balance| {
            try out.writer.print("balance={f}", .{text_utils.terminalSafe(balance)});
            wrote_field = true;
        }
        if (self.used) |used| {
            if (wrote_field) try out.writer.writeByte('\n');
            try out.writer.print("used={f}", .{text_utils.terminalSafe(used)});
            wrote_field = true;
        }
        if (self.plan) |plan| {
            if (wrote_field) try out.writer.writeByte('\n');
            try out.writer.print("plan={f}", .{text_utils.terminalSafe(plan)});
            wrote_field = true;
        }
        if (self.token_pass) |credit| {
            if (credit.remaining) |remaining| {
                if (wrote_field) try out.writer.writeByte('\n');
                try out.writer.print("token_pass_remaining={f}", .{text_utils.terminalSafe(remaining)});
                wrote_field = true;
            }
            if (credit.resets_at) |resets_at| {
                if (wrote_field) try out.writer.writeByte('\n');
                try out.writer.print("token_pass_resets_at={f}", .{text_utils.terminalSafe(resets_at)});
                wrote_field = true;
            }
        }
        if (!self.hasFields()) {
            if (self.raw_json) |raw| {
                try out.writer.print("{f}", .{text_utils.terminalSafe(raw)});
            } else {
                try out.writer.writeAll("no data returned by gateway");
            }
        }
        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: CreditsSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.writeAll("{\"kind\":\"credits\"");

        if (self.err_message) |msg| {
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(msg, &out.writer);
            try out.writer.writeByte('}');
            return try out.toOwnedSlice();
        }

        inline for (.{ .{ "balance", self.balance }, .{ "used", self.used }, .{ "plan", self.plan } }) |pair| {
            try out.writer.writeAll(",\"");
            try out.writer.writeAll(pair[0]);
            try out.writer.writeAll("\":");
            if (pair[1]) |val| {
                try text_utils.writeJsonCompact(val, &out.writer);
            } else {
                try out.writer.writeAll("null");
            }
        }
        try out.writer.writeAll(",\"token_pass\":");
        if (self.token_pass) |credit| {
            try text_utils.writeJsonCompact(credit, &out.writer);
        } else {
            try out.writer.writeAll("null");
        }

        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

pub const UpgradeSnapshot = struct {
    current: []const u8,
    latest: []const u8,
    channel: []const u8 = "stable",
    current_channel: []const u8 = "stable",
    current_revision: []const u8 = "",
    latest_revision: []const u8 = "",
    status: Status,
    err_message: ?[]const u8 = null,

    pub const Status = enum {
        upgraded,
        up_to_date,
        failed,

        fn label(self: Status) []const u8 {
            return switch (self) {
                .upgraded => "upgraded",
                .up_to_date => "up_to_date",
                .failed => "failed",
            };
        }
    };

    pub fn render(self: UpgradeSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        return switch (format) {
            .text => self.renderText(alloc),
            .json => self.renderJson(alloc),
        };
    }

    pub fn renderText(self: UpgradeSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        if (self.err_message) |msg| {
            try out.writer.print("error: {s}\n", .{msg});
            return try out.toOwnedSlice();
        }

        switch (self.status) {
            .upgraded => {
                try out.writer.writeAll("upgraded to ");
                if (std.mem.eql(u8, self.channel, "dev") and self.latest_revision.len > 0) {
                    try out.writer.print("dev {s} (", .{shortRevision(self.latest_revision)});
                    try writeVersionWithPrefix(&out.writer, self.latest);
                    try out.writer.writeByte(')');
                } else {
                    try writeVersionWithPrefix(&out.writer, self.latest);
                }
                try out.writer.writeByte('\n');
                const channel = update_target.Channel.parse(self.channel) orelse .stable;
                if (update_notes.destination(
                    channel,
                    self.latest,
                    self.current_revision,
                    self.latest_revision,
                )) |notes| {
                    try update_notes.writeLabel(notes.kind, &out.writer);
                    try out.writer.writeAll(": ");
                    try notes.writeUrl(&out.writer);
                    try out.writer.writeByte('\n');
                }
            },
            .up_to_date => {
                const running_known = self.current_revision.len > 0;
                const revision = if (running_known) self.current_revision else self.latest_revision;
                const version = if (running_known) self.current else self.latest;
                if (std.mem.eql(u8, self.channel, "dev") and revision.len > 0) {
                    try out.writer.print("fx dev {s} is already up to date (", .{shortRevision(revision)});
                    try writeVersionWithPrefix(&out.writer, version);
                } else {
                    try out.writer.writeAll("fx is already up to date (");
                    try writeVersionWithPrefix(&out.writer, if (self.current.len > 0) self.current else self.latest);
                }
                try out.writer.writeAll(")\n");
            },
            .failed => try out.writer.writeAll("upgrade failed\n"),
        }

        return try out.toOwnedSlice();
    }

    pub fn renderJson(self: UpgradeSnapshot, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try out.writer.writeAll("{\"kind\":\"upgrade\"");

        if (self.err_message) |msg| {
            try out.writer.writeAll(",\"error\":");
            try text_utils.writeJsonCompact(msg, &out.writer);
            try out.writer.writeByte('}');
            return try out.toOwnedSlice();
        }

        try out.writer.writeAll(",\"current\":");
        try text_utils.writeJsonCompact(self.current, &out.writer);
        try out.writer.writeAll(",\"latest\":");
        try text_utils.writeJsonCompact(self.latest, &out.writer);
        if (!std.mem.eql(u8, self.channel, "stable") or
            !std.mem.eql(u8, self.current_channel, "stable") or
            self.latest_revision.len > 0)
        {
            try out.writer.writeAll(",\"channel\":");
            try text_utils.writeJsonCompact(self.channel, &out.writer);
            try out.writer.writeAll(",\"current_channel\":");
            try text_utils.writeJsonCompact(self.current_channel, &out.writer);
            try out.writer.writeAll(",\"current_revision\":");
            try text_utils.writeJsonCompact(self.current_revision, &out.writer);
            try out.writer.writeAll(",\"latest_revision\":");
            try text_utils.writeJsonCompact(self.latest_revision, &out.writer);
        }
        try out.writer.writeAll(",\"status\":");
        try text_utils.writeJsonCompact(self.status.label(), &out.writer);
        try out.writer.writeByte('}');
        return try out.toOwnedSlice();
    }
};

fn shortRevision(revision: []const u8) []const u8 {
    return revision[0..@min(revision.len, 12)];
}

fn writeVersionWithPrefix(writer: *std.Io.Writer, version: []const u8) !void {
    if (version.len == 0 or version[0] != 'v') {
        try writer.writeByte('v');
    }
    try writer.writeAll(version);
}

fn displayGrantTarget(alloc: Allocator, workspace_root: []const u8, grant: types.PermissionGrant) ![]u8 {
    if (std.mem.eql(u8, grant.tool_name, "run_command") or std.mem.eql(u8, grant.tool_name, "bash")) {
        return alloc.dupe(u8, grant.target_path);
    }

    if (std.Io.Dir.path.isAbsolute(grant.target_path)) {
        return std.Io.Dir.path.relativeAlloc(alloc, "/", null, workspace_root, grant.target_path) catch alloc.dupe(u8, grant.target_path);
    }

    return alloc.dupe(u8, grant.target_path);
}

fn writePermissionRulesText(writer: *std.Io.Writer, rules: types.PermissionRuleSet) !void {
    if (rules.rules.len == 0) {
        try writer.writeAll("[permissions] configured rules: (none)\n");
        return;
    }

    try writer.writeAll("[permissions] configured rules:\n");
    for (rules.rules) |rule| {
        try writer.print(" - {s} {f} -> {f}\n", .{ @tagName(rule.action), text_utils.terminalSafe(rule.permission), text_utils.terminalSafe(rule.pattern) });
    }
}

fn writePermissionRulesJson(writer: *std.Io.Writer, rules: types.PermissionRuleSet) !void {
    try writer.writeByte('[');
    for (rules.rules, 0..) |rule, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"permission\":");
        try text_utils.writeJsonCompact(rule.permission, writer);
        try writer.writeAll(",\"pattern\":");
        try text_utils.writeJsonCompact(rule.pattern, writer);
        try writer.writeAll(",\"action\":");
        try text_utils.writeJsonCompact(@tagName(rule.action), writer);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

const DoctorCheckCounts = struct {
    ok: usize = 0,
    warn: usize = 0,
    fail: usize = 0,
};

fn countDoctorChecks(checks: []const doctor_runtime.Check) DoctorCheckCounts {
    var counts: DoctorCheckCounts = .{};
    for (checks) |entry| {
        switch (entry.status) {
            .ok => counts.ok += 1,
            .warn => counts.warn += 1,
            .fail => counts.fail += 1,
        }
    }
    return counts;
}

const DoctorGroup = enum {
    install,
    config,
    auth,
    sessions,
    mcp,
    tools,
    other,

    fn of(check_name: []const u8) DoctorGroup {
        const names = [_]struct { []const u8, DoctorGroup }{
            .{ "workspace", .install },
            .{ "install", .install },
            .{ "config", .config },
            .{ "env", .config },
            .{ "hooks", .config },
            .{ "startup", .config },
            .{ "mcp_config", .mcp },
            .{ "auth", .auth },
            .{ "login", .auth },
            .{ "provider", .auth },
            .{ "model", .auth },
            .{ "state", .sessions },
            .{ "session", .sessions },
            .{ "sessions", .sessions },
            .{ "mcp", .mcp },
            .{ "git", .tools },
            .{ "gh", .tools },
            .{ "skills", .tools },
        };
        for (names) |entry| if (std.mem.eql(u8, entry[0], check_name)) return entry[1];
        return .other;
    }

    fn title(group: DoctorGroup) []const u8 {
        return switch (group) {
            .install => "Install",
            .config => "Config",
            .auth => "Auth and model",
            .sessions => "Sessions",
            .mcp => "MCP servers",
            .tools => "Tools",
            .other => "Other",
        };
    }
};

fn doctorStatusMark(status: doctor_runtime.CheckStatus) []const u8 {
    return switch (status) {
        .ok => "\u{2713}",
        .warn => "!",
        .fail => "\u{2717}",
    };
}

const doctor_field_width = 13;
const doctor_name_width = 11;
const doctor_detail_column = 4 + doctor_name_width;
const doctor_fix_column = doctor_detail_column + "fix: ".len;
const doctor_min_wrap_width = 20;

fn writeDoctorWrapped(w: *std.Io.Writer, alloc: Allocator, raw: []const u8, indent: usize, columns: ?usize) !void {
    const width = columns orelse return writeTerminalSafe(w, alloc, raw);
    if (width < indent + doctor_min_wrap_width) return writeTerminalSafe(w, alloc, raw);
    var encoded = try text_utils.encodeTerminalSafe(alloc, raw, std.math.maxInt(usize));
    defer encoded.deinit(alloc);
    var rest = display_width.trimBreakWhitespace(encoded.bytes);
    var first = true;
    while (rest.len > 0) {
        var line = display_width.wrapCutIgnoringAnsi(rest, width - indent);
        if (line.len == 0) line = rest[0..display_width.displayUnitAt(rest, 0).byte_len];
        if (!first) {
            try w.writeByte('\n');
            try w.splatByteAll(' ', indent);
        }
        try w.writeAll(std.mem.trimEnd(u8, line, " \t"));
        rest = display_width.trimBreakWhitespace(rest[line.len..]);
        first = false;
    }
}

fn writeDoctorFieldLabel(w: *std.Io.Writer, label: []const u8) !void {
    try w.writeAll("  ");
    try w.writeAll(label);
    try w.splatByteAll(' ', doctor_field_width -| label.len);
}

fn writeDoctorField(w: *std.Io.Writer, alloc: Allocator, label: []const u8, value: []const u8, columns: ?usize) !void {
    try writeDoctorFieldLabel(w, label);
    try writeDoctorWrapped(w, alloc, value, 2 + doctor_field_width, columns);
    try w.writeByte('\n');
}

const DoctorPaint = struct {
    color: bool,

    const Tone = enum { bold, dim, green, yellow, red };

    fn begin(paint: DoctorPaint, w: *std.Io.Writer, tone: Tone) !void {
        if (!paint.color) return;
        try w.writeAll(switch (tone) {
            .bold => "\x1b[1m",
            .dim => "\x1b[2m",
            .green => "\x1b[32m",
            .yellow => "\x1b[33m",
            .red => "\x1b[31m",
        });
    }

    fn end(paint: DoctorPaint, w: *std.Io.Writer) !void {
        if (paint.color) try w.writeAll("\x1b[0m");
    }
};

fn checkStatusLabel(status: doctor_runtime.CheckStatus) []const u8 {
    return switch (status) {
        .ok => "ok",
        .warn => "warn",
        .fail => "fail",
    };
}

fn writeSessionHistoryTurnText(writer: *std.Io.Writer, alloc: Allocator, turn: types.HistoryTurn) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try writer.print("[compacted] removed_turns={d} compactions={d}\n", .{ entry.removed_turn_count, entry.compaction_count });
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const rendered = compactor.modelText(arena_state.allocator(), entry.summary) catch null;
            try writeTextBlock(writer, alloc, rendered orelse entry.summary);
        },
        .assistant => |entry| {
            try writeSessionUserTurnText(writer, alloc, entry.user);
            try writeSessionExecutionText(writer, alloc, entry.execution);
            try writer.writeAll("[assistant]\n");
            try writeTextBlock(writer, alloc, entry.assistant);
        },
        .interrupted => |entry| {
            try writeSessionUserTurnText(writer, alloc, entry.user);
            try writeSessionExecutionText(writer, alloc, entry.execution);
            if (entry.assistant) |assistant| {
                try writer.writeAll("[assistant]\n");
                try writeTextBlock(writer, alloc, assistant);
            }
            try writer.writeAll("[interrupted]\n");
            if (entry.tool_call) |tool_call| {
                try writer.print("tool_call_id: {f}\n", .{text_utils.terminalSafe(tool_call.id)});
                try writer.print("tool_name: {f}\n", .{text_utils.terminalSafe(tool_call.name)});
            } else {
                try writer.writeAll("tool: (none)\n");
            }
            if (entry.completed_tool_names.len > 0) {
                try writer.writeAll("completed_tools: ");
                for (entry.completed_tool_names, 0..) |name, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.print("{f}", .{text_utils.terminalSafe(name)});
                }
                try writer.writeByte('\n');
            }
        },
    }
}

fn writeSessionExecutionText(writer: *std.Io.Writer, alloc: Allocator, execution: types.ExecutionMemory) !void {
    if (execution.isEmpty()) return;

    try writer.writeAll("[execution]\n");
    for (execution.tool_steps) |step| {
        if (step.assistant) |assistant| {
            try writer.writeAll("assistant:\n");
            try writeTextBlock(writer, alloc, assistant);
        }
        for (step.tool_calls) |call| {
            try writer.print("tool_call: {f} {f}\n", .{ text_utils.terminalSafe(call.id), text_utils.terminalSafe(call.name) });
            try writer.writeAll("arguments:\n");
            try writeTextBlock(writer, alloc, call.arguments_json);
        }
        for (step.tool_results) |result| {
            try writer.print(
                "tool_result: {f} {f} {s}\n",
                .{ text_utils.terminalSafe(result.tool_call_id), text_utils.terminalSafe(result.tool_name), @tagName(result.status) },
            );
            try writer.writeAll("output:\n");
            try writeTextBlock(writer, alloc, result.output);
        }
    }
    for (execution.files) |file| {
        try writer.print(
            "file: {s} {s} {f}\n",
            .{ @tagName(file.action), @tagName(file.status), text_utils.terminalSafe(file.path) },
        );
    }
}

fn writeSessionUserTurnText(writer: *std.Io.Writer, alloc: Allocator, user: types.UserTurn) !void {
    try writer.writeAll("[user]\n");
    try writeTextBlock(writer, alloc, user.text);
    if (user.images.len > 0) {
        try writer.print("[images] {d}\n", .{user.images.len});
        for (user.images) |image| {
            try writer.print(" - {f} ({f})\n", .{ text_utils.terminalSafe(image.path), text_utils.terminalSafe(image.media_type) });
        }
    }
}

fn writeTextBlock(writer: *std.Io.Writer, alloc: Allocator, text: []const u8) !void {
    if (text.len == 0) {
        try writer.writeAll("(empty)\n");
        return;
    }

    var safe: std.ArrayList(u8) = .empty;
    defer safe.deinit(alloc);
    try text_utils.appendTerminalSafeText(alloc, &safe, text);
    try writer.writeAll(safe.items);
    if (safe.items.len == 0 or safe.items[safe.items.len - 1] != '\n') try writer.writeByte('\n');
}

fn writeSessionHistoryTurnJson(writer: *std.Io.Writer, turn: types.HistoryTurn) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try writer.writeAll("{\"kind\":\"compacted_summary\",\"summary\":");
            try text_utils.writeJsonCompact(entry.summary, writer);
            try writer.print(",\"removed_turn_count\":{d},\"compaction_count\":{d}", .{ entry.removed_turn_count, entry.compaction_count });
            try writer.writeByte('}');
        },
        .assistant => |entry| {
            try writer.writeAll("{\"kind\":\"assistant\",\"user\":");
            try writeSessionUserTurnJson(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            try text_utils.writeJsonCompact(entry.assistant, writer);
            try writer.writeAll(",\"execution\":");
            try session_json.writeExecutionMemoryJson(writer, entry.execution);
            try writer.writeByte('}');
        },
        .interrupted => |entry| {
            try writer.writeAll("{\"kind\":\"interrupted\",\"user\":");
            try writeSessionUserTurnJson(writer, entry.user);
            try writer.writeAll(",\"assistant\":");
            if (entry.assistant) |assistant| {
                try text_utils.writeJsonCompact(assistant, writer);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"tool_call\":");
            if (entry.tool_call) |tool_call| {
                try writer.writeAll("{\"id\":");
                try text_utils.writeJsonCompact(tool_call.id, writer);
                try writer.writeAll(",\"name\":");
                try text_utils.writeJsonCompact(tool_call.name, writer);
                try writer.writeAll(",\"arguments_json\":");
                try text_utils.writeJsonCompact(tool_call.arguments_json, writer);
                try writer.writeByte('}');
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"completed_tool_names\":[");
            for (entry.completed_tool_names, 0..) |name, i| {
                if (i > 0) try writer.writeByte(',');
                try text_utils.writeJsonCompact(name, writer);
            }
            try writer.writeByte(']');
            if (!entry.execution.isEmpty()) {
                try writer.writeAll(",\"execution\":");
                try session_json.writeExecutionMemoryJson(writer, entry.execution);
            }
            try writer.writeByte('}');
        },
    }
}

fn writeSessionUserTurnJson(writer: *std.Io.Writer, user: types.UserTurn) !void {
    try writer.writeAll("{\"text\":");
    try text_utils.writeJsonCompact(user.text, writer);
    try writer.writeAll(",\"images\":[");

    for (user.images, 0..) |image, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"path\":");
        try text_utils.writeJsonCompact(image.path, writer);
        try writer.writeAll(",\"media_type\":");
        try text_utils.writeJsonCompact(image.media_type, writer);
        try writer.writeByte('}');
    }

    try writer.writeAll("]}");
}

pub const SlackSnapshot = struct {
    action: []const u8,
    installed: bool,
    app_id: ?[]const u8,
    team_id: ?[]const u8,
    bot_user_id: ?[]const u8,
    expires_at_ms: ?i64,
    refresh_expires_at_ms: ?i64,

    pub fn render(self: SlackSnapshot, alloc: Allocator, format: OutputFormat) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        if (format == .json) {
            try text_utils.writeJsonCompact(self, &out.writer);
        } else if (!self.installed) {
            try out.writer.writeAll("No local Slack bot installation. Run fx slack install.\n");
        } else {
            try out.writer.writeAll(if (std.mem.eql(u8, self.action, "install"))
                "fx is now installed in your Slack workspace.\n"
            else
                "Your fx Slack bot credentials are saved on this computer.\n");
            if (self.expires_at_ms) |expiry| {
                if (local_time.local(expiry)) |reading| {
                    var date_buf: [24]u8 = undefined;
                    try out.writer.print("Access expires on {s} at ", .{formatDate(&date_buf, &reading)});
                    try writeClock(&out.writer, &reading);
                    try out.writer.writeAll(".\n");
                } else {
                    try out.writer.writeAll("Access expiration time is unavailable.\n");
                }
                try out.writer.writeAll("Run fx slack refresh to renew locally.\n");
            }
        }
        return out.toOwnedSlice();
    }
};

pub const plain_build_label_bytes: usize = 96;
const dev_revision_bytes: usize = 7;

pub fn writePlainBuildLabel(
    out: []u8,
    channel: update_target.Channel,
    version_text: []const u8,
    revision: []const u8,
) ![]const u8 {
    if (channel != .dev) return std.mem.print(out, "v{s}", .{version_text});
    if (revision.len < dev_revision_bytes or std.mem.eql(u8, revision, "unknown")) {
        return std.mem.print(out, "v{s} [dev]", .{version_text});
    }
    return std.mem.print(out, "v{s}-{s} [dev]", .{
        version_text,
        revision[0..dev_revision_bytes],
    });
}

pub fn oneOffHeaderMessageStyled(alloc: Allocator, color: bool) ![]u8 {
    const channel = update_target.Channel.parse(build_options.update_channel) orelse .stable;
    var label_buf: [plain_build_label_bytes]u8 = undefined;
    const build_label = try writePlainBuildLabel(
        &label_buf,
        channel,
        build_options.app_version,
        build_options.git_commit,
    );
    if (!color) return alloc.print("𝒇x {s}\n", .{build_label});
    return alloc.print("\x1b[1m𝒇x\x1b[0m {s}\n", .{build_label});
}
