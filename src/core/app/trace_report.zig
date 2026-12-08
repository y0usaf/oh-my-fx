const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const agents = @import("../agents/agents.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_lifecycle = @import("app_lifecycle.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const local_time = @import("../shared/local_time.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const mcp_tool_result = @import("../mcp/tool_result.zig");
const permissions = @import("../permissions/permissions.zig");
const cli_config = @import("../cli/cli_config.zig");
const config_runtime = @import("../config/config_runtime.zig");
const settings_entries = @import("../config/settings_entries.zig");
const output_contracts = @import("../output/output_contracts.zig");
const git_context = @import("../github/git_context.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const display_width = @import("../shared/display_width.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const types = @import("../shared/types.zig");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const transcript_blocks = @import("../../ui/render_engine/transcript_blocks.zig");

pub const format_version: u32 = 1;

pub const notice_text = "Private diagnostic report. It may include prompts, file paths, command output, and file snippets.";
const tool_args_max_bytes: usize = 1200;
const result_preview_max_bytes: usize = 180;
const pending_items_shown: usize = 3;
const network_problems_shown: usize = 3;
const os_error_problems_shown: usize = 3;
const tool_problems_shown: usize = 5;
const compaction_problems_shown: usize = 3;
const model_catalog_problems_shown: usize = 3;
const sign_in_problems_shown: usize = 3;
const output_limit_problems_shown: usize = 5;
const trace_tail_bytes: usize = 6 * 1024;
const trace_max_lines: usize = 80;

const OptText = struct { v: []const u8 };
const Masked = struct { v: []const u8 };
const MaybeMasked = struct { v: ?[]const u8 };
const OptMasked = struct { v: []const u8 };
const MaskedTool = struct { v: []const u8 };
const OptMaskedTool = struct { v: []const u8 };
const NonZeroU64 = struct { v: u64 };
const TimeMs = struct { v: i64 };
const OptTimeMs = struct { v: ?i64 };
const SourceId = struct { v: u64 };

fn boolVal(v: bool) bool {
    return v;
}
fn textVal(v: []const u8) []const u8 {
    return v;
}
fn maybeText(v: ?[]const u8) ?[]const u8 {
    return v;
}
fn optText(v: []const u8) OptText {
    return .{ .v = v };
}
fn maskedVal(v: []const u8) Masked {
    return .{ .v = v };
}
fn maybeMasked(v: ?[]const u8) MaybeMasked {
    return .{ .v = v };
}
fn optMasked(v: []const u8) OptMasked {
    return .{ .v = v };
}
fn u64Val(v: u64) u64 {
    return v;
}
fn optU64(v: ?u64) ?u64 {
    return v;
}
fn nzU64(v: u64) NonZeroU64 {
    return .{ .v = v };
}
fn optI64(v: ?i64) ?i64 {
    return v;
}
fn timeMs(v: i64) TimeMs {
    return .{ .v = v };
}
fn optTimeMs(v: ?i64) OptTimeMs {
    return .{ .v = v };
}
fn sourceId(v: u64) SourceId {
    return .{ .v = v };
}

const FieldKind = enum(u8) {
    text,
    maybe_text,
    opt_text,
    masked,
    maybe_masked,
    opt_masked,
    masked_tool,
    opt_masked_tool,
    u8,
    u16,
    u32,
    u64,
    opt_u64,
    nz_u64,
    i32,
    i64,
    opt_i64,
    boolean,
    time,
    opt_time,
    source,
    parsed,
};

fn fieldKindFor(comptime T: type) FieldKind {
    return switch (T) {
        []const u8, []u8, [:0]const u8 => .text,
        ?[]const u8, ?[]u8, ?[:0]const u8 => .maybe_text,
        OptText => .opt_text,
        Masked => .masked,
        MaybeMasked => .maybe_masked,
        OptMasked => .opt_masked,
        MaskedTool => .masked_tool,
        OptMaskedTool => .opt_masked_tool,
        u8 => .u8,
        u16 => .u16,
        u32 => .u32,
        u64 => .u64,
        usize => if (@sizeOf(usize) == 8) .u64 else .u32,
        ?u64 => .opt_u64,
        NonZeroU64 => .nz_u64,
        i32 => .i32,
        i64 => .i64,
        ?i64 => .opt_i64,
        bool => .boolean,
        TimeMs => .time,
        OptTimeMs => .opt_time,
        SourceId => .source,
        std.json.Value => .parsed,
        else => @compileError("unsupported trace_report field type: " ++ @typeName(T)),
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

fn joinKey(buf: []u8, prefix: []const u8, suffix: []const u8) []const u8 {
    std.debug.assert(prefix.len + suffix.len <= buf.len);
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..suffix.len], suffix);
    return buf[0 .. prefix.len + suffix.len];
}

const Records = struct {
    out: *std.Io.Writer,
    arena: std.mem.Allocator,
    json: std.json.Stringify,
    count: usize = 0,
    included_crash: ?IncludedCrash = null,

    fn init(out: *std.Io.Writer, arena: std.mem.Allocator) Records {
        return .{ .out = out, .arena = arena, .json = .{ .writer = out } };
    }

    noinline fn begin(self: *Records, record_type: []const u8) !void {
        self.json = .{ .writer = self.out };
        try self.json.beginObject();
        try self.json.objectField("type");
        try self.json.write(record_type);
    }

    noinline fn end(self: *Records) !void {
        try self.json.endObject();
        try self.out.writeByte('\n');
        self.count += 1;
    }

    noinline fn beginObject(self: *Records, name: []const u8) !void {
        try self.json.objectField(name);
        try self.json.beginObject();
    }

    noinline fn endObject(self: *Records) !void {
        try self.json.endObject();
    }

    noinline fn beginArray(self: *Records, name: []const u8) !void {
        try self.json.objectField(name);
        try self.json.beginArray();
    }

    noinline fn endArray(self: *Records) !void {
        try self.json.endArray();
    }

    noinline fn beginItem(self: *Records) !void {
        try self.json.beginObject();
    }

    noinline fn endItem(self: *Records) !void {
        try self.json.endObject();
    }

    noinline fn itemText(self: *Records, value: []const u8) !void {
        try self.json.write(try validUtf8(self.arena, value));
    }

    noinline fn text(self: *Records, name: []const u8, value: []const u8) !void {
        try self.json.objectField(name);
        try self.json.write(try validUtf8(self.arena, value));
    }

    noinline fn masked(self: *Records, name: []const u8, value: []const u8) !void {
        try self.text(name, try text_utils.maskSecretsCutShort(self.arena, value));
    }

    noinline fn optionalText(self: *Records, name: []const u8, value: []const u8) !void {
        if (value.len > 0) try self.text(name, value);
    }

    noinline fn optionalMasked(self: *Records, name: []const u8, value: []const u8) !void {
        if (value.len > 0) try self.masked(name, value);
    }

    noinline fn maskedTool(self: *Records, name: []const u8, value: []const u8) !void {
        try self.text(name, try maskToolText(self.arena, value));
    }

    noinline fn optionalMaskedTool(self: *Records, name: []const u8, value: []const u8) !void {
        if (value.len > 0) try self.maskedTool(name, value);
    }

    noinline fn uint(self: *Records, name: []const u8, value: u64) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    noinline fn int(self: *Records, name: []const u8, value: i64) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    inline fn number(self: *Records, name: []const u8, value: anytype) !void {
        const T = @TypeOf(value);
        const info = @typeInfo(T);
        comptime std.debug.assert(info == .int or info == .comptime_int);
        if (info == .comptime_int) {
            if (value < 0) return self.int(name, @as(i64, value));
            return self.uint(name, @as(u64, value));
        }
        if (info.int.signedness == .signed) return self.int(name, @intCast(value));
        return self.uint(name, @intCast(value));
    }

    noinline fn parsedValue(self: *Records, name: []const u8, value: std.json.Value) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    noinline fn boolean(self: *Records, name: []const u8, value: bool) !void {
        try self.json.objectField(name);
        try self.json.write(value);
    }

    noinline fn time(self: *Records, name: []const u8, ms: i64) !void {
        if (ms <= 0 or ms > local_time.max_timestamp_ms) return;
        var buf: [40]u8 = undefined;
        try self.text(name, try formatUtc(&buf, ms));
        var key_buf: [64]u8 = undefined;
        try self.int(joinKey(&key_buf, name, "_ms"), ms);
    }

    noinline fn source(self: *Records, subagent_id: u64) !void {
        if (subagent_id == 0) return self.text("source", "parent");
        try self.text("source", "subagent");
        try self.uint("subagent_id", subagent_id);
    }

    noinline fn appendBuffer(self: *Records, buffer: *Buffer) !void {
        try self.out.writeAll(buffer.bytes.written());
        self.count += buffer.records.count;
    }

    noinline fn emitDescs(self: *Records, stream: []const u8, base: [*]const u8) !void {
        var pos: usize = 0;
        while (pos < stream.len) {
            const kind: FieldKind = @fromBackingInt(@intCast(stream[pos]));
            const off: usize = @as(usize, stream[pos + 1]) | (@as(usize, stream[pos + 2]) << 8);
            const nlen: usize = stream[pos + 3];
            const n = stream[pos + 4 ..][0..nlen];
            pos += 4 + nlen;
            const p = base + off;
            switch (kind) {
                .text => try self.text(n, @as(*align(1) const []const u8, @ptrCast(p)).*),
                .maybe_text => if (@as(*align(1) const ?[]const u8, @ptrCast(p)).*) |v| try self.text(n, v),
                .opt_text => try self.optionalText(n, @as(*align(1) const OptText, @ptrCast(p)).v),
                .masked => try self.masked(n, @as(*align(1) const Masked, @ptrCast(p)).v),
                .maybe_masked => if (@as(*align(1) const MaybeMasked, @ptrCast(p)).v) |v| try self.masked(n, v),
                .opt_masked => try self.optionalMasked(n, @as(*align(1) const OptMasked, @ptrCast(p)).v),
                .masked_tool => try self.maskedTool(n, @as(*align(1) const MaskedTool, @ptrCast(p)).v),
                .opt_masked_tool => try self.optionalMaskedTool(n, @as(*align(1) const OptMaskedTool, @ptrCast(p)).v),
                .u8 => try self.uint(n, @as(*align(1) const u8, @ptrCast(p)).*),
                .u16 => try self.uint(n, @as(*align(1) const u16, @ptrCast(p)).*),
                .u32 => try self.uint(n, @as(*align(1) const u32, @ptrCast(p)).*),
                .u64 => try self.uint(n, @as(*align(1) const u64, @ptrCast(p)).*),
                .opt_u64 => if (@as(*align(1) const ?u64, @ptrCast(p)).*) |v| try self.uint(n, v),
                .nz_u64 => {
                    const v = @as(*align(1) const NonZeroU64, @ptrCast(p)).v;
                    if (v != 0) try self.uint(n, v);
                },
                .i32 => try self.int(n, @as(*align(1) const i32, @ptrCast(p)).*),
                .i64 => try self.int(n, @as(*align(1) const i64, @ptrCast(p)).*),
                .opt_i64 => if (@as(*align(1) const ?i64, @ptrCast(p)).*) |v| try self.int(n, v),
                .boolean => try self.boolean(n, @as(*align(1) const bool, @ptrCast(p)).*),
                .time => try self.time(n, @as(*align(1) const TimeMs, @ptrCast(p)).v),
                .opt_time => if (@as(*align(1) const OptTimeMs, @ptrCast(p)).v) |v| try self.time(n, v),
                .source => try self.source(@as(*align(1) const SourceId, @ptrCast(p)).v),
                .parsed => try self.parsedValue(n, @as(*align(1) const std.json.Value, @ptrCast(p)).*),
            }
        }
    }

    noinline fn emitRecord(self: *Records, record_type: []const u8, stream: []const u8, base: [*]const u8) !void {
        try self.begin(record_type);
        try self.emitDescs(stream, base);
        try self.end();
    }

    noinline fn emitObject(self: *Records, name: []const u8, stream: []const u8, base: [*]const u8) !void {
        try self.beginObject(name);
        try self.emitDescs(stream, base);
        try self.endObject();
    }

    noinline fn emitItem(self: *Records, stream: []const u8, base: [*]const u8) !void {
        try self.beginItem();
        try self.emitDescs(stream, base);
        try self.endItem();
    }

    noinline fn emitProblem(self: *Records, kind: []const u8, stream: []const u8, base: [*]const u8) !void {
        try beginProblem(self, kind);
        try self.emitDescs(stream, base);
        try self.end();
    }

    inline fn writeFields(self: *Records, row: anytype) !void {
        return self.emitDescs(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeRecord(self: *Records, record_type: []const u8, row: anytype) !void {
        return self.emitRecord(record_type, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeObject(self: *Records, name: []const u8, row: anytype) !void {
        return self.emitObject(name, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeItem(self: *Records, row: anytype) !void {
        return self.emitItem(comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }

    inline fn writeProblem(self: *Records, kind: []const u8, row: anytype) !void {
        return self.emitProblem(kind, comptime fieldStream(@TypeOf(row)), @ptrCast(&row));
    }
};

const Buffer = struct {
    bytes: std.Io.Writer.Allocating,
    records: Records,

    fn create(arena: std.mem.Allocator) !*Buffer {
        const buffer = try arena.create(Buffer);
        buffer.bytes = .init(arena);
        buffer.records = .init(&buffer.bytes.writer, arena);
        return buffer;
    }
};

fn validUtf8(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(value)) return value;
    return text_utils.dupeValidUtf8(arena, value);
}

pub fn formatUtc(buf: []u8, ms: i64) ![]const u8 {
    if (ms < 0 or ms > local_time.max_timestamp_ms) return error.TimestampOutOfRange;
    const secs: u64 = @intCast(@divFloor(ms, 1000));
    const ms_part: u64 = @intCast(@mod(ms, 1000));
    const epoch_secs: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day_seconds = epoch_secs.getDaySeconds();
    const year_day = epoch_secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.mem.print(buf, "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        ms_part,
    });
}

pub fn formatUtcMinute(buf: []u8, ms: i64) ![]const u8 {
    var iso_buf: [40]u8 = undefined;
    const iso = try formatUtc(&iso_buf, ms);
    return std.mem.print(buf, "{s} {s} UTC", .{ iso[0..10], iso[11..16] });
}

pub const IncludedCrash = struct {
    at_ms: i64,
};

const BuiltTrace = struct {
    bytes: []u8,
    crash: ?IncludedCrash,
};

pub fn build(app: anytype) !BuiltTrace {
    return buildReport(app, null);
}

fn buildReport(app: anytype, fatal: ?anyerror) !BuiltTrace {
    const App = @TypeOf(app.*);
    const now_ms = io_mod.milliTimestamp();
    var arena_state = std.heap.ArenaAllocator.init(app.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(app.alloc);
    defer out.deinit();
    var records = Records.init(&out.writer, arena);
    const r = &records;

    const agent = agents.screenAgentOf(app);
    const history = agent.session.agent.history.items;
    const permission_view = app_permission_runtime.Runtime(App).viewOf(app, agent);
    const permission_grants = try grantsForReport(app, agent, arena, fatal != null);
    const shell_view = try arena.create(shell_snapshot.TraceView);
    shell_view.* = shell_snapshot.processOwner().traceView();

    try writeHeader(r, App.app_version, io_mod.milliTimestamp());
    if (fatal) |err| try writeFatalError(r, err);
    try writeSummary(r, app, permissions.permissionModeLabel(permission_view.mode));
    try writeCurrentState(r, app, fatal != null);
    try writeProblems(r, app, fatal != null);
    try writeLastShutdownRead(r, app_lifecycle.readLastShutdownReport(arena));
    if (fatal == null) try writeLastCrashRead(r, readLastCrashReport(arena), now_ms);
    try writeCompaction(r);
    try writeInterruptedTurn(r, history);
    try writeSessionTitle(r, app);
    try writeSubagents(r, app, fatal != null);
    try writeNetwork(r);
    try writeModelCatalog(r, app);
    try writeSignIn(r);
    try writeToolCalls(r, history, shell_view);
    try writePermissions(r, permission_grants);
    try writeAutoReviews(r);
    try writeGit(r, app.workspace_root, fatal != null);
    try writeSettings(r, app.workspace_root);
    try writeSkills(r, app);
    try writeRuntimeContext(r, app, fatal != null);
    try writeMcpSignIns(r, app);
    try writeShell(r, shell_view, shell_resolver.configuredLoginShellInto(try arena.alloc(u8, std.Io.Dir.max_path_bytes)));
    const notebook = &app.shell.notebook;
    const command_lines = try commandLines(arena, notebook);
    var secrets: text_utils.SecretValues = .{};
    var masking: PieceMasking = .{};
    const transcript = try prepareTranscript(r, notebook.entries.items, &command_lines, &secrets, &masking);
    try writeRendererState(r, app, &secrets, &masking);
    try writeRendererEvents(r);
    try writeTranscript(r, transcript);
    if (traceLogPath()) |path| {
        try writeTraceLog(r, path);
    }
    try writeEnd(r);
    return .{ .bytes = try out.toOwnedSlice(), .crash = records.included_crash };
}

fn traceLogPath() ?[]const u8 {
    return debug_trace.activeLogPath();
}

fn writeHeader(r: *Records, fx_version: []const u8, now_ms: i64) !void {
    try r.writeRecord("fx_trace", .{
        .format_version = u64Val(format_version),
        .fx_version = fx_version,
        .git_commit = textVal(build_options.git_commit),
        .update_channel = textVal(build_options.update_channel),
        .written_at = timeMs(now_ms),
        .notice = textVal(notice_text),
    });
}

fn writeFatalError(r: *Records, err: anyerror) !void {
    var words: [128]u8 = undefined;
    try r.writeRecord("fatal_error", .{
        .@"error" = @errorName(err),
        .message = types.plainErrorText(@errorName(err), &words),
        .at = timeMs(io_mod.milliTimestamp()),
    });
}

fn writeEnd(r: *Records) !void {
    try r.writeRecord("end", .{ .records = r.count });
}

fn buildModeName() []const u8 {
    return switch (builtin.optimize) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

fn writeSummary(r: *Records, app: anytype, permission_mode: []const u8) !void {
    try r.writeRecord("summary", .{
        .os = textVal(@tagName(builtin.target.os.tag)),
        .arch = textVal(@tagName(builtin.target.cpu.arch)),
        .build = buildModeName(),
        .model = provider_runtime.model(app),
        .fast_mode = app.fast_mode,
        .permission_mode = permission_mode,
        .workspace = app.workspace_root,
    });
}

fn workerStateForReport(worker: *worker_runtime.WorkerRuntime, alloc: std.mem.Allocator, crash_report: bool) ?worker_runtime.StateSnapshot {
    if (crash_report) return worker.trySnapshotState(alloc) catch null;
    return worker.snapshotState(alloc) catch null;
}

fn pendingQuestionsForReport(worker: *worker_runtime.WorkerRuntime, alloc: std.mem.Allocator, crash_report: bool) ?worker_runtime.PendingQuestionBatchSnapshot {
    if (crash_report) return worker.trySnapshotPendingQuestionBatch(alloc) catch null;
    return worker.snapshotPendingQuestionBatch(alloc) catch null;
}

fn writeWorkerState(r: *Records, worker: *worker_runtime.WorkerRuntime, crash_report: bool) !void {
    if (workerStateForReport(worker, r.arena, crash_report)) |state| {
        defer state.deinit(r.arena);
        try r.writeObject("worker", .{
            .processing = state.processing,
            .queued = state.queued_count,
            .cancel_requested = state.cancel_requested,
            .pending_permission = maybeMasked(if (state.pending_permission_request) |req| req.label else null),
        });
    } else if (crash_report) {
        try r.writeObject("worker", .{ .status = textVal("unavailable") });
    }
    if (pendingQuestionsForReport(worker, r.arena, crash_report)) |questions| {
        defer questions.deinit(r.arena);
        try r.beginObject("pending_questions");
        try r.number("count", questions.entries.len);
        try r.beginArray("questions");
        for (questions.entries[0..@min(questions.entries.len, pending_items_shown)]) |entry| {
            try r.writeItem(.{
                .question = maskedVal(entry.question),
                .options = entry.options.len,
            });
        }
        try r.endArray();
        try r.endObject();
    }
}

noinline fn writeCurrentState(r: *Records, app: anytype, crash_report: bool) !void {
    const App = @TypeOf(app.*);
    const agent = agents.screenAgentOf(app);
    try r.begin("current_state");
    if (comptime agents.hasAgentField(App, "session_persistence")) {
        const Sessions = app_session_runtime.Runtime(App);
        if (Sessions.activeSessionId(agent)) |id| try r.text("session_id", id);
        if (try Sessions.activeSessionDisplayPath(agent, r.arena)) |dir| try r.text("session_dir", dir);
    }
    if (comptime @hasField(App, "agent_step_limit")) try r.number("agent_step_limit", app.agent_step_limit);
    if (comptime agents.hasAgentField(App, "effort")) try r.text("effort", agent.effort.label());
    if (comptime agents.hasAgentField(App, "total_input_tokens") and agents.hasAgentField(App, "total_output_tokens")) {
        try r.number("input_tokens", agents.loadTotal(&agent.total_input_tokens));
        try r.number("output_tokens", agents.loadTotal(&agent.total_output_tokens));
    }
    if (comptime agents.hasAgentField(App, "total_web_search_requests")) {
        try r.number("web_search_requests", agents.loadTotal(&agent.total_web_search_requests));
    }
    try writeAuthState(r, app);
    try writeProcess(r, crash_report);
    if (comptime agents.hasAgentField(App, "worker")) try writeWorkerState(r, &agent.worker, crash_report);
    if (comptime agents.hasAgentField(App, "pending_images")) {
        const images = agent.pending_images.items;
        if (images.len > 0) {
            try r.beginObject("pending_images");
            try r.number("count", images.len);
            try r.beginArray("images");
            for (images[0..@min(images.len, pending_items_shown)]) |image| {
                try r.writeItem(.{
                    .media_type = image.media_type,
                    .path = maskedVal(image.path),
                });
            }
            try r.endArray();
            try r.endObject();
        }
    }
    if (comptime @hasField(App, "context_enabled") and agents.hasAgentField(App, "context_snapshot")) {
        const context_bytes = agent.context_snapshot.modelVisibleBytes();
        try r.writeObject("project_context", .{
            .enabled = app.context_enabled,
            .loaded = context_bytes.len > 0,
            .bytes = context_bytes.len,
        });
    }
    try r.boolean("fx_trace", envTruthy("FX_TRACE"));
    if (traceLogPath()) |path| try r.masked("trace_log", path);
    if (comptime agents.hasAgentField(App, "stream")) {
        const stream = &agent.stream;
        try r.writeObject("stream", .{
            .active = stream.active,
            .chunks = stream.chunks,
            .reads = stream.read_count,
            .lists = stream.list_count,
            .writes = stream.write_count,
            .edits = stream.edit_count,
            .commands = stream.command_count,
            .subagents = stream.subagent_count,
            .last_activity = maybeText(if (stream.last_activity_kind) |kind| @tagName(kind) else null),
        });
    }
    try r.writeObject("terminal", .{
        .cols = app.shell.layout.cols,
        .rows = app.shell.layout.rows,
    });
    try r.writeObject("metrics", .{
        .ansi_bytes = app.metrics.ansi_bytes,
        .full_redraws = app.metrics.full_redraws,
        .debounced_resizes = app.metrics.debounced_resizes,
        .footer_updates = app.metrics.footer_line_updates,
        .stream_chunks = app.metrics.stream_chunks,
    });
    try r.end();
}

fn envTruthy(name: []const u8) bool {
    const raw = io_mod.getenv(name) orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn writeAuthState(r: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    if (comptime !@hasField(App, "auth")) return;
    const auth_view = app.auth.view();
    try r.writeObject("auth", .{
        .source = auth_view.activeSourceLabel(),
        .refreshable = auth_view.refreshable,
        .gateway_team = auth_view.gatewayTeamStatus().label(),
    });
}

fn writeProcess(r: *Records, crash_report: bool) !void {
    const pid = std.c.getpid();
    try r.beginObject("process");
    try r.number("pid", pid);
    if (countOpenFileDescriptors()) |fd_count| try r.number("open_fds", fd_count);
    if (crash_report) {
        try r.writeObject("memory", .{ .status = textVal("unavailable") });
    } else if (processMemorySnapshot(r.arena, pid) catch null) |ps_output| {
        try writeProcessMemory(r, ps_output);
    }
    try r.endObject();
}

fn writeProcessMemory(r: *Records, ps_output: []const u8) !void {
    const trimmed = std.mem.trim(u8, ps_output, " \t\r\n");
    if (trimmed.len == 0) return;
    if (parsePsMemory(trimmed)) |memory| {
        try r.writeObject("memory", memory);
        return;
    }
    try r.beginArray("memory_lines");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    while (lines.next()) |line| try r.itemText(std.mem.trimEnd(u8, line, " \t\r"));
    try r.endArray();
}

const PsMemory = struct {
    pid: i64,
    ppid: i64,
    rss_kib: u64,
    vsz_kib: u64,
    elapsed: []const u8,
    stat: []const u8,
};

fn parsePsMemory(text: []const u8) ?PsMemory {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next() orelse return null;
    const values = lines.next() orelse return null;
    if (lines.next() != null) return null;
    var names = std.mem.tokenizeAny(u8, header, " \t\r");
    for ([_][]const u8{ "PID", "PPID", "RSS", "VSZ", "ELAPSED", "STAT" }) |expected| {
        const name = names.next() orelse return null;
        if (!std.mem.eql(u8, name, expected)) return null;
    }
    if (names.next() != null) return null;
    var fields = std.mem.tokenizeAny(u8, values, " \t\r");
    const memory: PsMemory = .{
        .pid = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null,
        .ppid = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null,
        .rss_kib = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null,
        .vsz_kib = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null,
        .elapsed = fields.next() orelse return null,
        .stat = fields.next() orelse return null,
    };
    if (fields.next() != null) return null;
    return memory;
}

fn countOpenFileDescriptors() ?usize {
    const fd_dir = switch (builtin.target.os.tag) {
        .linux => "/proc/self/fd",
        .macos => "/dev/fd",
        else => return null,
    };
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), fd_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io_mod.getIo());

    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(io_mod.getIo()) catch return null) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        count += 1;
    }
    return count;
}

fn processMemorySnapshot(alloc: std.mem.Allocator, pid: std.c.pid_t) ![]u8 {
    const pid_text = try alloc.print("{d}", .{pid});
    defer alloc.free(pid_text);
    const result = try process_group.runChild(alloc, io_mod.getIo(), .{
        .argv = &.{ "ps", "-o", "pid,ppid,rss,vsz,etime,stat", "-p", pid_text },
    });
    defer alloc.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        alloc.free(result.stdout);
        return error.ProcessSnapshotFailed;
    }
    return result.stdout;
}

noinline fn writeProblems(r: *Records, app: anytype, crash_report: bool) !void {
    const later = try Buffer.create(r.arena);
    const p = &later.records;
    try writeActiveTurnProblem(p, app, crash_report);
    try writeInterruptedTurnProblem(p, agents.screenAgentOf(app).session.agent.history.items);
    try writeSessionTitleProblem(p, app);
    try writeNetworkProblems(p);
    try writeOsErrorProblems(p);
    try writeToolProblems(p);
    try writeCompactionProblems(p);
    try writeMcpHostProblems(p, app, crash_report);
    try writeModelCatalogProblems(p);
    try writeSignInProblems(p);
    try writeOutputLimitProblems(p);

    try r.writeRecord("problems", .{ .count = p.count });
    try r.appendBuffer(later);
}

noinline fn beginProblem(p: *Records, kind: []const u8) !void {
    try p.begin("problem");
    try p.text("kind", kind);
}

fn writeWorkerUnavailableProblem(p: *Records) !void {
    try p.writeProblem("worker_unavailable", .{ .reason = textVal("lock_busy") });
}

fn writeActiveTurnProblem(p: *Records, app: anytype, crash_report: bool) !void {
    const agent = agents.screenAgentOf(app);
    const snapshot = workerStateForReport(&agent.worker, p.arena, crash_report) orelse {
        if (crash_report) try writeWorkerUnavailableProblem(p);
        return;
    };
    defer snapshot.deinit(p.arena);
    if (!snapshot.processing and !agent.stream.active) return;
    try p.writeProblem("active_turn", .{
        .processing = snapshot.processing,
        .stream_active = agent.stream.active,
        .queued = snapshot.queued_count,
    });
}

fn writeInterruptedTurnProblem(p: *Records, history: []const types.HistoryTurn) !void {
    const entry = lastInterruptedTurn(history) orelse return;
    try p.writeProblem("interrupted_turn", .{
        .in_flight_tool = maybeText(if (entry.tool_call) |call| traceToolDisplayName(call.name) else null),
        .completed_tools = entry.completed_tool_names.len,
    });
}

fn writeSessionTitleProblem(p: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    if (comptime !agents.hasAgentField(App, "session_persistence")) return;
    const Persistence = @TypeOf(agents.screenAgentOf(app).session_persistence);
    if (comptime !@hasField(Persistence, "title_generation")) return;
    const TitleGeneration = @TypeOf(agents.screenAgentOf(app).session_persistence.title_generation);
    if (comptime !@hasField(TitleGeneration, "last")) return;
    const last = &agents.screenAgentOf(app).session_persistence.title_generation.last;
    if (last.status != .failed and last.status != .dropped) return;
    try p.writeProblem("session_title", .{
        .status = @tagName(last.status),
        .reason = maybeText(if (last.reason) |reason| @tagName(reason) else null),
        .detail = optText(last.detail),
    });
}

fn writeNetworkProblems(p: *Records) !void {
    const calls = try p.arena.alloc(diagnostics.NetworkCall, diagnostics.failed_network_call_capacity);
    const count = diagnostics.snapshotFailedNetworkCalls(calls);
    var reported: usize = 0;
    var index = count;
    while (index > 0 and reported < network_problems_shown) {
        index -= 1;
        const call = &calls[index];
        reported += 1;
        try beginProblem(p, "network_call");
        try p.beginObject("call");
        try writeNetworkCallFields(p, call);
        try p.endObject();
        try p.end();
    }
}

fn writeOsErrorProblems(p: *Records) !void {
    if (comptime !diagnostics.os_errors_kept) return;
    var notes: [diagnostics.os_error_capacity]diagnostics.OsError = undefined;
    const count = diagnostics.snapshotOsErrors(&notes);
    var index = count;
    while (index > count -| os_error_problems_shown) {
        index -= 1;
        try beginProblem(p, "os_error");
        try writeOsErrorFields(p, notes[index]);
        try p.end();
    }
}

noinline fn writeOsErrorFields(r: *Records, note: diagnostics.OsError) !void {
    try r.writeFields(.{
        .at = timeMs(note.at_ms),
        .call = @tagName(note.call),
        .errno = nzU64(note.errno),
        .errno_name = maybeText(if (note.errnoName()) |name| try r.arena.print("E{s}", .{name}) else null),
    });
}

fn writeToolProblems(p: *Records) !void {
    const calls = try p.arena.alloc(diagnostics.FailedToolCall, diagnostics.failed_tool_call_capacity);
    const count = diagnostics.snapshotFailedToolCalls(calls);
    var index = count;
    while (index > count -| tool_problems_shown) {
        index -= 1;
        try beginProblem(p, "tool_call");
        try p.beginObject("call");
        try writeFailedToolCallFields(p, &calls[index]);
        try p.endObject();
        try p.end();
    }
}

fn writeCompactionProblems(p: *Records) !void {
    const events = try p.arena.alloc(diagnostics.CompactionEvent, diagnostics.failed_compaction_event_capacity);
    const count = diagnostics.snapshotFailedCompactionEvents(events);
    var reported: usize = 0;
    var index = count;
    while (index > 0 and reported < compaction_problems_shown) {
        index -= 1;
        const event = &events[index];
        reported += 1;
        try p.writeProblem("compaction", .{
            .event = event.name(),
            .turn_id = nzU64(event.turn_id),
            .detail = maybeText(if (event.detail_len > 0) try neutralized(p.arena, event.detail()) else null),
        });
    }
}

fn mcpStatusesForReport(app: anytype, alloc: std.mem.Allocator, crash_report: bool) @TypeOf(app.mcpHostStatuses(alloc)) {
    if (!crash_report) return app.mcpHostStatuses(alloc);
    if (comptime !@hasDecl(@TypeOf(app.*), "mcpHostStatusesNow")) return null;
    return app.mcpHostStatusesNow(alloc);
}

fn writeMcpHostProblems(p: *Records, app: anytype, crash_report: bool) !void {
    if (comptime !@hasDecl(@TypeOf(app.*), "mcpHostStatuses")) return;
    const statuses = (try mcpStatusesForReport(app, p.arena, crash_report)) orelse return;
    for (statuses) |s| {
        const issue: McpIssue = switch (s.state) {
            .failed => .failed,
            .retrying => .retrying,
            .missing_env => .missing_env,
            .invalid_env => .invalid_env,
            else => if (s.needs_login) .needs_login else continue,
        };
        try p.writeProblem("mcp_server", .{
            .issue = @tagName(issue),
            .name = s.name,
            .variable = s.missing,
            .@"error" = maybeMasked(s.last_error),
            .reason = if (issue == .needs_login) try signInReason(p.arena, app, s.name) else null,
        });
    }
}

const McpIssue = enum { failed, retrying, missing_env, invalid_env, needs_login };

fn signInReason(arena: std.mem.Allocator, app: anytype, server: []const u8) !?[]const u8 {
    if (comptime !@hasDecl(@TypeOf(app.*), "mcpHostSignInEvents")) return null;
    const snap = try app.mcpHostSignInEvents(arena);
    const event = snap.latestWhy(server) orelse return null;
    return event.reason.name();
}

fn writeModelCatalogProblems(p: *Records) !void {
    var events: [diagnostics.failed_model_catalog_event_capacity]diagnostics.ModelCatalogEvent = undefined;
    const count = diagnostics.snapshotFailedModelCatalogEvents(&events);
    var reported: usize = 0;
    var index = count;
    while (index > 0 and reported < model_catalog_problems_shown) {
        index -= 1;
        const event = &events[index];
        reported += 1;
        try p.writeProblem("model_catalog", .{
            .event = event.name(),
            .detail = optText(event.detail()),
        });
    }
}

fn writeSignInProblems(p: *Records) !void {
    var events: [diagnostics.failed_sign_in_event_capacity]diagnostics.SignInEvent = undefined;
    const count = diagnostics.snapshotFailedSignInEvents(&events);
    var index = count;
    while (index > count -| sign_in_problems_shown) {
        index -= 1;
        const event = &events[index];
        try p.writeProblem("sign_in", .{
            .at = timeMs(event.timestamp_ms),
            .event = event.name(),
            .detail = optText(event.detail()),
        });
    }
}

fn writeOutputLimitProblems(p: *Records) !void {
    var stops: [diagnostics.output_limit_stop_capacity]diagnostics.OutputLimitStop = undefined;
    const count = diagnostics.snapshotOutputLimitStops(&stops);
    var index = count;
    while (index > count -| output_limit_problems_shown) {
        index -= 1;
        const stop = &stops[index];
        try p.writeProblem("output_limit", .{
            .action = @tagName(stop.action),
            .model = stop.model(),
            .subagent_id = nzU64(stop.subagent_id),
            .turn_id = stop.turn_id,
            .step_id = stop.step_id,
            .max_output_tokens = optU64(if (stop.outputLimit()) |v| @as(u64, v) else null),
            .output_tokens = optU64(if (stop.outputTokens()) |v| @as(u64, v) else null),
            .raised_to = optU64(if (stop.raisedTo()) |v| @as(u64, v) else null),
            .complete_tool_calls = stop.complete_calls,
            .cut_tool_calls = stop.cut_calls,
            .cut_tool = maybeText(if (stop.cutTool()) |tool| traceToolDisplayName(tool) else null),
            .in_a_row = stop.in_a_row,
        });
    }
}

fn writeLastShutdownRead(r: *Records, read: io_mod.FileRead) !void {
    switch (read) {
        .bytes => |bytes| try writeLastShutdown(r, bytes),
        .missing, .too_large => try writeLastShutdown(r, null),
        .unreadable => {
            try r.begin("last_shutdown");
            try r.text("status", "unreadable");
            try r.end();
        },
    }
}

fn writeLastShutdown(r: *Records, contents: ?[]const u8) !void {
    try r.begin("last_shutdown");
    const report = contents orelse {
        try r.text("status", "none");
        return r.end();
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, r.arena, report, .{}) catch {
        try r.text("status", "unreadable");
        return r.end();
    };
    if (parsed != .object) {
        try r.text("status", "unreadable");
        return r.end();
    }
    const root = parsed.object;
    try r.text("status", "recorded");
    if (root.get("total_ms")) |value| if (value == .integer) try r.number("total_ms", value.integer);
    if (root.get("recorded_at_ms")) |value| if (value == .integer) try r.time("recorded_at", value.integer);
    if (root.get("stages")) |stages| if (stages == .array) {
        try r.beginArray("stages");
        for (stages.array.items) |stage| {
            if (stage != .object) continue;
            try r.beginItem();
            if (stage.object.get("name")) |name| if (name == .string) try r.text("name", name.string);
            if (stage.object.get("step_ms")) |step| if (step == .integer) try r.number("step_ms", step.integer);
            try r.endItem();
        }
        try r.endArray();
    };
    try r.end();
}

const last_crash_max_bytes = 16 * 1024 * 1024;

fn readLastCrashReport(alloc: std.mem.Allocator) io_mod.FileRead {
    const home = io_mod.homeDir() orelse return .missing;
    const path = profile_paths.lastCrashReportPath(alloc, home) catch return .unreadable;
    defer alloc.free(path);
    return readLastCrashReportAt(alloc, path);
}

fn readLastCrashReportAt(alloc: std.mem.Allocator, path: []const u8) io_mod.FileRead {
    return io_mod.readRegularFile(alloc, path, last_crash_max_bytes);
}

fn writeLastCrashRead(r: *Records, read: io_mod.FileRead, now_ms: i64) !void {
    switch (read) {
        .bytes => |bytes| try writeLastCrash(r, bytes, now_ms),
        .missing => try writeLastCrash(r, null, now_ms),
        .too_large => try writeLastCrashStatus(r, "too_large"),
        .unreadable => try writeLastCrashStatus(r, "unreadable"),
    }
}

fn writeLastCrash(r: *Records, contents: ?[]const u8, now_ms: i64) !void {
    const report = contents orelse return writeLastCrashStatus(r, "none");
    var objects: std.ArrayList(std.json.Value) = .empty;
    var skipped: usize = 0;
    var position: usize = 0;
    var header: ?std.json.Value = null;
    var fatal: ?std.json.Value = null;
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        position += 1;
        const object = try parseObjectLine(r.arena, line);
        if (position == 1) header = object;
        if (position == 2) fatal = object;
        if (object) |value| {
            try objects.append(r.arena, value);
        } else {
            skipped += 1;
        }
    }
    const head = recordOfType(header, "fx_trace") orelse return writeLastCrashStatus(r, "unreadable");
    const crash = recordOfType(fatal, "fatal_error") orelse return writeLastCrashStatus(r, "unreadable");
    const crash_at_ms = crashTimeMs(crash);
    const known_at_ms = knownTime(crash_at_ms);
    const check = checkCrashReport(crash_at_ms, now_ms);
    if (check != .current) {
        try r.begin("last_crash");
        try r.text("status", @tagName(check));
        if (known_at_ms) |ms| try r.time("at", ms);
        return r.end();
    }
    if (known_at_ms) |ms| r.included_crash = .{ .at_ms = ms };
    try r.begin("last_crash");
    try r.text("status", "recorded");
    try textField(r, "error", crash, "error");
    try maskedTextField(r, "message", crash, "message");
    try textField(r, "pc_offset", crash, "pc_offset");
    if (known_at_ms) |ms| try r.time("at", ms);
    try textField(r, "fx_version", head, "fx_version");
    try textField(r, "git_commit", head, "git_commit");
    try r.number("records", objects.items.len);
    try r.number("skipped", skipped);
    try r.end();
    for (objects.items) |object| {
        try r.begin("last_crash_record");
        try r.parsedValue("record", try shownRecord(r.arena, object));
        try r.end();
    }
}

fn writeLastCrashStatus(r: *Records, status: []const u8) !void {
    try r.begin("last_crash");
    try r.text("status", status);
    try r.end();
}

const crash_report_max_age_ms: i64 = 24 * 60 * 60 * 1000;
const crash_report_max_skew_ms: i64 = 5 * 60 * 1000;

const CrashReportCheck = enum {
    current,
    stale,
    future,
    undated,
};

fn checkCrashReport(crash_at_ms: ?i64, now_ms: i64) CrashReportCheck {
    const at_ms = knownTime(crash_at_ms) orelse return .undated;
    if (at_ms > now_ms + crash_report_max_skew_ms) return .future;
    if (at_ms < now_ms - crash_report_max_age_ms) return .stale;
    return .current;
}

fn crashTimeMs(crash: std.json.ObjectMap) ?i64 {
    const value = crash.get("at_ms") orelse return null;
    return if (value == .integer) value.integer else null;
}

fn knownTime(ms: ?i64) ?i64 {
    const value = ms orelse return null;
    if (value <= 0 or value > local_time.max_timestamp_ms) return null;
    return value;
}

fn maskedTextField(r: *Records, name: []const u8, object: std.json.ObjectMap, key: []const u8) !void {
    if (object.get(key)) |value| if (value == .string) try r.masked(name, value.string);
}

fn shownRecord(arena: std.mem.Allocator, object: std.json.Value) !std.json.Value {
    const crash = recordOfType(object, "fatal_error") orelse return object;
    const message = crash.get("message") orelse return object;
    if (message != .string) return object;
    var copy = try crash.clone(arena);
    try copy.put(arena, "message", .{ .string = try text_utils.maskSecretsCutShort(arena, message.string) });
    return .{ .object = copy };
}

fn parseObjectLine(arena: std.mem.Allocator, line: []const u8) !?std.json.Value {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    return if (value == .object) value else null;
}

fn recordOfType(value: ?std.json.Value, record_type: []const u8) ?std.json.ObjectMap {
    const found = value orelse return null;
    if (found != .object) return null;
    const kind = found.object.get("type") orelse return null;
    if (kind != .string or !std.mem.eql(u8, kind.string, record_type)) return null;
    return found.object;
}

fn textField(r: *Records, name: []const u8, object: std.json.ObjectMap, key: []const u8) !void {
    if (object.get(key)) |value| if (value == .string) try r.text(name, value.string);
}

fn writeCompaction(r: *Records) !void {
    const events = try r.arena.alloc(diagnostics.CompactionEvent, diagnostics.compaction_ring_capacity);
    const count = diagnostics.snapshotCompactionEvents(events);
    const kept = try r.arena.alloc(diagnostics.CompactionEvent, diagnostics.failed_compaction_event_capacity);
    const kept_count = diagnostics.snapshotFailedCompactionEvents(kept);
    var failed: usize = 0;
    for (events[0..count]) |*event| {
        if (event.failed) failed += 1;
    }
    try r.writeRecord("compaction", .{
        .retained = count,
        .failed = failed,
        .overwritten_before = if (count > 0) events[0].sequence -| 1 else @as(u64, 0),
        .kept_failures = kept_count,
        .session_failures = diagnostics.compactionFailureCount(),
    });
    for (events[0..count]) |*event| {
        try r.begin("compaction_event");
        try writeCompactionEventFields(r, event);
        try r.end();
    }
    for (kept[0..kept_count]) |*event| {
        try r.begin("failed_compaction_event");
        try writeCompactionEventFields(r, event);
        try r.end();
    }
}

noinline fn writeCompactionEventFields(r: *Records, event: *const diagnostics.CompactionEvent) !void {
    try r.writeFields(.{
        .at = timeMs(event.timestamp_ms),
        .sequence = event.sequence,
        .event = event.name(),
        .turn_id = nzU64(event.turn_id),
        .step_id = nzU64(event.step_id),
        .subagent_id = nzU64(event.subagent_id),
        .failed = event.failed,
        .detail = maybeText(if (event.detail_len > 0) try neutralized(r.arena, event.detail()) else null),
        .truncated = event.truncated,
    });
}

fn lastInterruptedTurn(items: []const types.HistoryTurn) ?types.InterruptedHistoryTurn {
    if (items.len == 0) return null;
    return switch (items[items.len - 1]) {
        .interrupted => |entry| entry,
        else => null,
    };
}

fn writeInterruptedTurn(r: *Records, history: []const types.HistoryTurn) !void {
    const entry = lastInterruptedTurn(history) orelse return;
    try r.begin("interrupted_turn");
    if (entry.tool_call) |call| {
        try r.text("in_flight_tool", traceToolDisplayName(call.name));
        if (call.arguments_json.len > 0) {
            try r.maskedTool("in_flight_args", call.arguments_json[0..text_utils.secretSafePrefixLen(call.arguments_json, tool_args_max_bytes)]);
            try r.number("in_flight_args_bytes", call.arguments_json.len);
        }
    }
    try r.beginArray("completed_tools");
    for (entry.completed_tool_names) |name| try r.itemText(traceToolDisplayName(name));
    try r.endArray();
    try r.end();
}

fn writeSessionTitle(r: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    if (comptime !agents.hasAgentField(App, "session_persistence")) return;
    const agent = agents.screenAgentOf(app);
    const Persistence = @TypeOf(agent.session_persistence);
    if (comptime !@hasField(Persistence, "title_generation")) return;
    const TitleGeneration = @TypeOf(agent.session_persistence.title_generation);
    if (comptime !@hasField(TitleGeneration, "last")) return;

    try r.begin("session_title");
    if (comptime @hasField(App, "session_title_generation")) try r.boolean("setting", app.session_title_generation);
    if (comptime agents.hasAgentField(App, "session_title")) {
        if (agent.session_title.items.len > 0) try r.masked("title", agent.session_title.items);
    }
    const generation = &agent.session_persistence.title_generation;
    if (generation.task) |task| {
        const elapsed: ?i64 = if (task.started_at_ms > 0) blk: {
            const d = io_mod.milliTimestamp() - task.started_at_ms;
            break :blk if (d >= 0) d else null;
        } else null;
        try r.writeObject("generation", .{
            .status = textVal("running"),
            .session = task.session_id,
            .model = task.model,
            .elapsed_ms = optI64(elapsed),
        });
    } else {
        const last = &generation.last;
        try r.writeObject("generation", .{
            .status = @tagName(last.status),
            .session = optText(last.sessionId()),
            .model = optText(last.model()),
            .reason = maybeText(if (last.reason) |reason| @tagName(reason) else null),
            .detail = optText(last.detail),
            .elapsed_ms = optI64(if (last.elapsed_ms >= 0) @as(i64, last.elapsed_ms) else null),
        });
    }
    try r.end();
}

const subagent_turns_shown: usize = 8;
const subagent_text_max_bytes: usize = 400;

const SubagentsInput = struct {
    rows: []const app_agents_runtime.TraceRow = &.{},
    registry: []const subagent_tool_host.Runtime.TraceChild = &.{},
    registry_error: ?anyerror = null,
    registry_skipped: bool = false,
    turns: []const diagnostics.SubagentTurn = &.{},
    turns_total: u64 = 0,
    calls: []const diagnostics.ToolCallMetric = &.{},
};

fn writeSubagents(r: *Records, app: anytype, crash_report: bool) !void {
    const App = @TypeOf(app.*);
    var input: SubagentsInput = .{};
    if (comptime @hasField(App, "child_agents")) {
        var rows: std.ArrayList(app_agents_runtime.TraceRow) = .empty;
        try app_agents_runtime.Runtime(App).traceRows(app, r.arena, &rows, crash_report);
        input.rows = rows.items;
        if (crash_report) {
            input.registry_skipped = true;
        } else {
            var hosts: std.ArrayList(*subagent_tool_host.Runtime) = .empty;
            var registry: std.ArrayList(subagent_tool_host.Runtime.TraceChild) = .empty;
            for (rows.items) |row| {
                const host = row.host orelse continue;
                if (std.mem.findScalar(*subagent_tool_host.Runtime, hosts.items, host) != null) continue;
                try hosts.append(r.arena, host);
                const listing = host.traceChildren(r.arena) catch |err| {
                    input.registry_error = err;
                    continue;
                };
                try registry.appendSlice(r.arena, listing);
            }
            input.registry = registry.items;
        }
    }
    const turns = try r.arena.alloc(diagnostics.SubagentTurn, diagnostics.subagent_turn_capacity);
    input.turns = turns[0..diagnostics.snapshotSubagentTurns(turns)];
    input.turns_total = diagnostics.subagentTurnTotal();
    const calls = try r.arena.alloc(diagnostics.ToolCallMetric, diagnostics.tool_call_ring_capacity);
    input.calls = calls[0..diagnostics.snapshotToolCalls(calls)];
    try writeSubagentRecords(r, input);
}

fn writeSubagentRecords(r: *Records, input: SubagentsInput) !void {
    try r.begin("subagents");
    try r.writeFields(.{
        .open = input.rows.len,
        .turns_retained = input.turns.len,
        .turns_total = input.turns_total,
        .registry_error = maybeText(if (input.registry_error) |err| @errorName(err) else null),
    });
    if (input.registry_skipped) {
        try r.writeObject("registry", .{
            .status = textVal("skipped"),
            .reason = textVal("crash_report"),
        });
    }
    var unmatched = false;
    for (input.calls, 0..) |call, index| {
        if (call.subagent_id == 0 or findSubagentTurn(input.turns, call.subagent_id) != null) continue;
        if (subagentIdSeenBefore(input.calls[0..index], call.subagent_id)) continue;
        if (!unmatched) try r.beginArray("unmatched_subagent_ids");
        unmatched = true;
        try r.json.write(call.subagent_id);
    }
    if (unmatched) try r.endArray();
    try r.end();

    for (input.rows) |row| {
        try r.begin("subagent");
        const child_opt = findTraceChild(input.registry, row.id);
        try r.writeFields(.{
            .open = boolVal(true),
            .name = optText(row.name),
            .session_id = row.id,
            .profile = row.profile,
            .state = row.state,
            .activity = textVal(if (child_opt) |c| (if (c.closing) "closing" else @tagName(c.phase)) else "unknown"),
            .last_outcome = textVal(if (child_opt) |c| (if (c.last_outcome) |o| @tagName(o) else "none") else "unknown"),
        });
        if (child_opt) |child| try writeSubagentText(r, "last_reason", child.last_failure);
        try r.writeFields(.{
            .model = optText(row.model),
            .effort = optText(row.effort),
        });
        try writeSubagentText(r, "title", row.title);
        try writeSubagentText(r, "status", row.status);
        try endSubagentRecord(r, input, row.id);
    }

    var index = input.turns.len;
    while (index > 0) {
        index -= 1;
        const session_id = input.turns[index].sessionId();
        if (findTraceRow(input.rows, session_id)) continue;
        if (sessionListedAfter(input.turns, index, session_id)) continue;
        try r.begin("subagent");
        try r.writeFields(.{
            .open = boolVal(false),
            .session_id = session_id,
        });
        try endSubagentRecord(r, input, session_id);
    }
}

fn endSubagentRecord(r: *Records, input: SubagentsInput, session_id: []const u8) !void {
    var retained: usize = 0;
    var index = input.turns.len;
    while (index > 0) {
        index -= 1;
        const turn = &input.turns[index];
        if (!std.mem.eql(u8, turn.sessionId(), session_id)) continue;
        if (retained == 0 and turn.prompt_total_bytes > 0) {
            try r.optionalText("task", try maskedSubagentText(r, turn.prompt()));
            try r.number("task_bytes", turn.prompt_total_bytes);
        }
        retained += 1;
    }
    try r.number("turns_retained", retained);
    if (retained > subagent_turns_shown) try r.number("turns_omitted", retained - subagent_turns_shown);
    var calls: usize = 0;
    var not_succeeded: usize = 0;
    for (input.calls) |call| {
        if (call.subagent_id == 0) continue;
        const turn = findSubagentTurn(input.turns, call.subagent_id) orelse continue;
        if (!std.mem.eql(u8, turn.sessionId(), session_id)) continue;
        calls += 1;
        if (call.outcome != .succeeded) not_succeeded += 1;
    }
    try r.writeObject("tool_calls", .{
        .retained = calls,
        .not_succeeded = not_succeeded,
    });
    try r.end();

    var shown: usize = 0;
    index = input.turns.len;
    while (index > 0 and shown < subagent_turns_shown) {
        index -= 1;
        const turn = &input.turns[index];
        if (!std.mem.eql(u8, turn.sessionId(), session_id)) continue;
        shown += 1;
        try r.writeRecord("subagent_turn", .{
            .session_id = session_id,
            .source = sourceId(turn.subagent_id),
            .outcome = turn.outcome(),
            .model = optText(turn.model()),
            .effort = optText(turn.effort()),
            .started_at = timeMs(turn.started_at_ms),
            .duration_ms = optI64(if (turn.ended_at_ms != 0) @max(turn.ended_at_ms - turn.started_at_ms, 0) else null),
        });
    }
}

noinline fn writeSubagentText(r: *Records, name: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    const masked = try text_utils.maskSecretsCutShort(r.arena, value);
    const kept = text_utils.utf8PrefixByBytes(masked, subagent_text_max_bytes);
    try r.text(name, kept);
    if (kept.len < masked.len) {
        var key_buf: [64]u8 = undefined;
        try r.uint(joinKey(&key_buf, name, "_bytes"), masked.len);
    }
}

fn maskedSubagentText(r: *Records, value: []const u8) ![]const u8 {
    return text_utils.utf8PrefixByBytes(try text_utils.maskSecretsCutShort(r.arena, value), subagent_text_max_bytes);
}

fn findTraceChild(registry: []const subagent_tool_host.Runtime.TraceChild, id: []const u8) ?*const subagent_tool_host.Runtime.TraceChild {
    for (registry) |*child| if (std.mem.eql(u8, child.id, id)) return child;
    return null;
}

fn findTraceRow(rows: []const app_agents_runtime.TraceRow, id: []const u8) bool {
    for (rows) |row| if (std.mem.eql(u8, row.id, id)) return true;
    return false;
}

fn findSubagentTurn(turns: []const diagnostics.SubagentTurn, subagent_id: u64) ?*const diagnostics.SubagentTurn {
    for (turns) |*turn| if (turn.subagent_id == subagent_id) return turn;
    return null;
}

fn sessionListedAfter(turns: []const diagnostics.SubagentTurn, index: usize, session_id: []const u8) bool {
    for (turns[index + 1 ..]) |*turn| if (std.mem.eql(u8, turn.sessionId(), session_id)) return true;
    return false;
}

fn subagentIdSeenBefore(calls: []const diagnostics.ToolCallMetric, subagent_id: u64) bool {
    for (calls) |call| if (call.subagent_id == subagent_id) return true;
    return false;
}

noinline fn writeNetworkCallFields(r: *Records, call: *const diagnostics.NetworkCall) !void {
    try r.writeFields(.{
        .at = timeMs(call.started_at_ms),
        .model = call.model(),
        .kind = @tagName(call.kind),
        .provider = optText(call.providerName()),
        .source = sourceId(call.subagent_id),
        .@"error" = optText(call.errorName()),
        .status = nzU64(call.status),
        .duration_ms = call.duration_ms,
        .response_bytes = call.response_bytes,
        .input_tokens = call.input_tokens,
        .output_tokens = call.output_tokens,
        .cache_read_tokens = optU64(if (call.cache_read_tokens) |t| @as(u64, t) else null),
        .cache_write_tokens = optU64(if (call.cache_write_tokens) |t| @as(u64, t) else null),
        .first_output_ms = optU64(if (call.first_output_ms) |ms| @as(u64, ms) else null),
        .web_search_requests = optU64(if (call.is_web_search) @as(u64, call.web_search_requests) else null),
        .stop_reason = optText(call.terminalStopReason()),
        .provider_stop_reason = optText(call.providerStopReason()),
        .turn_id = nzU64(call.turn_id),
        .step_id = nzU64(call.step_id),
        .generation_id = optText(call.generationId()),
        .served_by = optText(call.servedBy()),
        .effort = optText(call.effort()),
        .gateway_error = optMasked(call.gatewayErrorMessage()),
        .gateway_schema = optMasked(call.gatewaySchemaDiagnostic()),
        .request_shape = optMasked(call.gatewayRequestShape()),
    });
}

noinline fn writeNetwork(r: *Records) !void {
    const calls = try r.arena.alloc(diagnostics.NetworkCall, diagnostics.network_ring_capacity);
    const count = diagnostics.snapshotNetworkCalls(calls);
    const kept = try r.arena.alloc(diagnostics.NetworkCall, diagnostics.failed_network_call_capacity);
    const kept_count = diagnostics.snapshotFailedNetworkCalls(kept);
    var ok_count: u64 = 0;
    var error_count: u64 = 0;
    var total_ms: u64 = 0;
    var max_ms: u32 = 0;
    var min_ms: u32 = std.math.maxInt(u32);
    for (calls[0..count]) |*call| {
        if (call.isError()) error_count += 1 else ok_count += 1;
        total_ms += call.duration_ms;
        max_ms = @max(max_ms, call.duration_ms);
        min_ms = @min(min_ms, call.duration_ms);
    }
    const lifetime = diagnostics.networkLifetimeStats();
    var rollups: [diagnostics.network_turn_rollup_capacity]diagnostics.NetworkTurnRollup = undefined;
    const rollup_count = diagnostics.snapshotNetworkTurnRollups(&rollups);
    const complete = count == 0 or lifetime.total_calls <= count;

    try r.begin("network");
    try r.writeFields(.{
        .retained = count,
        .ok = ok_count,
        .errors = error_count,
        .avg_ms = optU64(if (count > 0) total_ms / count else null),
        .min_ms = optU64(if (count > 0) @as(u64, min_ms) else null),
        .max_ms = optU64(if (count > 0) @as(u64, max_ms) else null),
    });
    try r.writeObject("session", .{
        .calls = lifetime.total_calls,
        .ok = lifetime.ok_calls,
        .errors = lifetime.error_calls,
        .total_ms = lifetime.total_duration_ms,
    });
    try r.writeFields(.{
        .complete = complete,
        .oldest_retained_at = optTimeMs(if (!complete) calls[0].started_at_ms else null),
        .turns_retained = rollup_count,
        .turns_evicted = lifetime.evicted_turns,
        .kept_failures = kept_count,
        .os_errors = diagnostics.osErrorCount(),
    });
    try r.end();

    for (rollups[0..rollup_count]) |*rollup| {
        try r.writeRecord("network_turn", .{
            .turn_id = rollup.turn_id,
            .calls = rollup.calls,
            .errors = rollup.error_calls,
            .subagent_calls = rollup.subagent_calls,
            .total_ms = rollup.total_duration_ms,
            .first_started_at = timeMs(rollup.first_started_at_ms),
        });
    }
    for (calls[0..count]) |*call| {
        try r.begin("network_call");
        try writeNetworkCallFields(r, call);
        try r.end();
    }
    for (kept[0..kept_count]) |*call| {
        try r.begin("failed_network_call");
        try writeNetworkCallFields(r, call);
        try r.end();
    }
    if (comptime !diagnostics.os_errors_kept) return;
    var notes: [diagnostics.os_error_capacity]diagnostics.OsError = undefined;
    for (notes[0..diagnostics.snapshotOsErrors(&notes)]) |note| {
        try r.begin("os_error");
        try writeOsErrorFields(r, note);
        try r.end();
    }
}

fn writeModelCatalog(r: *Records, app: anytype) !void {
    const App = @TypeOf(app.*);
    var events: [diagnostics.model_catalog_ring_capacity]diagnostics.ModelCatalogEvent = undefined;
    const count = diagnostics.snapshotModelCatalogEvents(&events);
    const kept = try r.arena.alloc(diagnostics.ModelCatalogEvent, diagnostics.failed_model_catalog_event_capacity);
    const kept_count = diagnostics.snapshotFailedModelCatalogEvents(kept);

    try r.begin("model_catalog");
    if (comptime @hasField(App, "model_cache")) {
        const snapshot = app.model_cache.snapshotForTrace();
        try r.beginObject("cache");
        try r.writeFields(.{
            .state = snapshot.state,
            .entries = snapshot.entries,
            .last_attempt_age_ms = optI64(if (snapshot.last_attempt_age_ms) |age_ms| @max(age_ms, 0) else null),
        });
        if (snapshot.failure_category) |category| {
            try r.writeFields(.{
                .failure = category,
                .retryable = snapshot.failure_retryable,
                .http_status = optU64(if (snapshot.failure_http_status) |status| @as(u64, @backingInt(status)) else null),
                .anonymous_fallback = snapshot.anonymous_fallback,
            });
        }
        try r.endObject();
    }
    if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
        const model = provider_runtime.model(app);
        const capabilities = app.resolvedModelCapabilities(model);
        try r.writeObject("selected_model", .{
            .model = model,
            .image_input = @tagName(capabilities.image_input_support),
            .vision = capabilities.supports_vision,
            .file_input = capabilities.supports_file_input,
            .tool_use = capabilities.supports_tool_use,
            .context_window = optU64(if (capabilities.context_window) |w| @as(u64, w) else null),
        });
    }
    try r.writeFields(.{
        .events = count,
        .kept_failures = kept_count,
        .session_failures = diagnostics.modelCatalogFailureCount(),
    });
    try r.end();

    for (events[0..count]) |*event| {
        try r.begin("model_catalog_event");
        try writeModelCatalogEventFields(r, event);
        try r.end();
    }
    for (kept[0..kept_count]) |*event| {
        try r.begin("failed_model_catalog_event");
        try writeModelCatalogEventFields(r, event);
        try r.end();
    }
}

fn writeSignIn(r: *Records) !void {
    var events: [diagnostics.sign_in_ring_capacity]diagnostics.SignInEvent = undefined;
    const count = diagnostics.snapshotSignInEvents(&events);
    const kept = try r.arena.alloc(diagnostics.SignInEvent, diagnostics.failed_sign_in_event_capacity);
    const kept_count = diagnostics.snapshotFailedSignInEvents(kept);

    try r.writeRecord("sign_in", .{
        .events = count,
        .session_events = diagnostics.signInEventCount(),
        .kept_failures = kept_count,
        .session_failures = diagnostics.signInFailureCount(),
    });

    for (events[0..count]) |*event| {
        try r.begin("sign_in_event");
        try writeSignInEventFields(r, event);
        try r.end();
    }
    for (kept[0..kept_count]) |*event| {
        try r.begin("failed_sign_in_event");
        try writeSignInEventFields(r, event);
        try r.end();
    }
}

noinline fn writeTraceEventFields(
    r: *Records,
    timestamp_ms: i64,
    sequence: u64,
    name: []const u8,
    failed: bool,
    detail: []const u8,
    truncated: bool,
) !void {
    try r.writeFields(.{
        .at = timeMs(timestamp_ms),
        .sequence = sequence,
        .event = name,
        .failed = failed,
        .detail = optText(detail),
        .truncated = truncated,
    });
}

fn writeSignInEventFields(r: *Records, event: *const diagnostics.SignInEvent) !void {
    try writeTraceEventFields(r, event.timestamp_ms, event.sequence, event.name(), event.failed, event.detail(), event.truncated);
}

fn writeModelCatalogEventFields(r: *Records, event: *const diagnostics.ModelCatalogEvent) !void {
    try writeTraceEventFields(r, event.timestamp_ms, event.sequence, event.name(), event.failed, event.detail(), event.truncated);
}

fn traceToolDisplayName(tool_name: []const u8) []const u8 {
    return if (tool_presentation.isProviderSearchAlias(tool_name))
        "web_search"
    else
        tool_name;
}

fn isTraceToolTokenByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn providerSearchAliasPrefixLen(token: []const u8) ?usize {
    var end: usize = 1;
    while (end <= token.len) : (end += 1) {
        if (!tool_presentation.isProviderSearchAlias(token[0..end])) continue;
        if (end == token.len or token[end] == '_') return end;
    }
    return null;
}

fn writeTraceTextNeutralized(writer: *std.Io.Writer, text: []const u8) !void {
    var token_start: usize = 0;
    var scan_index: usize = 0;
    var written_through: usize = 0;
    while (scan_index < text.len) {
        if (!isTraceToolTokenByte(text[scan_index])) {
            scan_index += 1;
            continue;
        }
        token_start = scan_index;
        while (scan_index < text.len and isTraceToolTokenByte(text[scan_index])) : (scan_index += 1) {}
        const alias_len = providerSearchAliasPrefixLen(text[token_start..scan_index]) orelse continue;
        try writer.writeAll(text[written_through..token_start]);
        try writer.writeAll("web_search");
        written_through = token_start + alias_len;
    }
    try writer.writeAll(text[written_through..]);
}

fn neutralized(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeTraceTextNeutralized(&out.writer, text);
    return out.written();
}

const CallSummary = struct {
    started_at_ms: i64,
    name: []const u8,
    outcome: diagnostics.ToolCallOutcome,
    duration_ms: u32,
    subagent_id: u64,
    call_id: []const u8,
    result: []const u8,
};

fn writeToolCallFields(r: *Records, call: *const diagnostics.ToolCallMetric) !void {
    try writeCallFields(r, .{
        .started_at_ms = call.started_at_ms,
        .name = call.name(),
        .outcome = call.outcome,
        .duration_ms = call.duration_ms,
        .subagent_id = call.subagent_id,
        .call_id = call.callId(),
        .result = call.result(),
    });
}

fn writeFailedToolCallFields(r: *Records, call: *const diagnostics.FailedToolCall) !void {
    try writeCallFields(r, .{
        .started_at_ms = call.started_at_ms,
        .name = call.name(),
        .outcome = call.outcome,
        .duration_ms = call.duration_ms,
        .subagent_id = call.subagent_id,
        .call_id = call.callId(),
        .result = call.result.head(),
    });
}

noinline fn writeCallFields(r: *Records, call: CallSummary) !void {
    const cause: ?[]const u8 = if (call.outcome != .succeeded)
        try mcp_tool_result.invalidParamsCause(r.arena, call.result)
    else
        null;
    try r.writeFields(.{
        .at = timeMs(call.started_at_ms),
        .name = traceToolDisplayName(call.name),
        .outcome = @tagName(call.outcome),
        .duration_ms = call.duration_ms,
        .source = sourceId(call.subagent_id),
        .cause = cause,
        .call_id = optText(call.call_id),
    });
}

fn writeOutcomeCounts(r: *Records, counts: []const u64) !void {
    try r.beginObject("outcomes");
    for (std.enums.values(diagnostics.ToolCallOutcome)) |outcome| {
        try r.number(@tagName(outcome), counts[@backingInt(outcome)]);
    }
    try r.endObject();
}

const ProviderToolCallSummary = struct {
    call_id: []const u8,
    status: ?types.PersistedToolStatus,
};

fn findPersistedToolResult(
    execution: types.ExecutionMemory,
    call_id: []const u8,
) ?types.PersistedToolResult {
    for (execution.tool_steps) |step| {
        for (step.tool_results) |result| {
            if (std.mem.eql(u8, result.tool_call_id, call_id)) return result;
        }
    }
    return null;
}

fn projectProviderToolCalls(
    history: []const types.HistoryTurn,
    output: []ProviderToolCallSummary,
) usize {
    if (output.len == 0) return 0;

    var count: usize = 0;
    for (history) |turn| {
        const execution: types.ExecutionMemory = switch (turn) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            .compacted_summary => continue,
        };
        for (execution.tool_steps) |step| {
            for (step.tool_calls) |call| {
                if (call.provenance != .provider_executed or
                    !tool_presentation.isProviderSearchAlias(call.name)) continue;
                const summary: ProviderToolCallSummary = .{
                    .call_id = call.id,
                    .status = if (findPersistedToolResult(execution, call.id)) |result|
                        result.status
                    else
                        null,
                };
                if (count < output.len) {
                    output[count] = summary;
                    count += 1;
                } else {
                    @memmove(
                        output[0 .. output.len - 1],
                        output[1..],
                    );
                    output[output.len - 1] = summary;
                }
            }
        }
    }
    return count;
}

fn providerToolStatusLabel(status: ?types.PersistedToolStatus) []const u8 {
    return if (status) |value| switch (value) {
        .success => "ok",
        .failure => "err",
    } else "pending";
}

noinline fn writeToolCalls(
    r: *Records,
    history: []const types.HistoryTurn,
    shell_view: ?*const shell_snapshot.TraceView,
) !void {
    const calls = try r.arena.alloc(diagnostics.ToolCallMetric, diagnostics.tool_call_ring_capacity);
    const count = diagnostics.snapshotToolCalls(calls);
    var provider_calls: [diagnostics.tool_call_ring_capacity]ProviderToolCallSummary = undefined;
    const provider_count = projectProviderToolCalls(history, &provider_calls);
    const failed_buf = try r.arena.alloc(diagnostics.FailedToolCall, diagnostics.failed_tool_call_capacity);
    const failed = failed_buf[0..diagnostics.snapshotFailedToolCalls(failed_buf)];

    var outcome_counts: [std.enums.values(diagnostics.ToolCallOutcome).len]u64 = @splat(0);
    var total_ms: u64 = 0;
    for (calls[0..count]) |*call| {
        outcome_counts[@backingInt(call.outcome)] += 1;
        total_ms += call.duration_ms;
    }
    const lifetime = diagnostics.toolCallLifetimeStats();

    try r.begin("tool_calls");
    try r.number("retained", count);
    try writeOutcomeCounts(r, &outcome_counts);
    try r.number("total_ms", total_ms);
    try r.beginObject("session");
    try r.number("calls", lifetime.total_calls);
    try writeOutcomeCounts(r, &lifetime.outcome_counts);
    try r.number("total_ms", lifetime.total_duration_ms);
    try r.endObject();
    try r.writeFields(.{
        .complete = lifetime.total_calls <= count,
        .web_search_retained = provider_count,
        .failed_retained = failed.len,
        .failed_complete = lifetime.failureCount() <= failed.len,
    });
    try r.end();

    for (calls[0..count]) |*call| {
        try r.begin("tool_call");
        try writeToolCallFields(r, call);
        if (call.outcome != .succeeded and failureIsKept(failed, call)) try r.boolean("failure_kept", true);
        try writeToolPayload(r, "args", call.args(), call.args_len, call.args_total_bytes);
        if (call.outcome == .succeeded) {
            try writeToolResultPreview(r, call.result(), call.result_total_bytes);
        } else {
            try writeToolPayload(r, "result", call.result(), call.result_len, call.result_total_bytes);
        }
        try r.end();
    }
    for (provider_calls[0..provider_count]) |call| {
        try r.begin("web_search_call");
        try r.text("status", providerToolStatusLabel(call.status));
        try r.end();
    }
    for (failed) |*call| try writeFailedToolCall(r, call, shell_view);
}

fn failureIsKept(failed: []const diagnostics.FailedToolCall, call: *const diagnostics.ToolCallMetric) bool {
    if (call.callId().len == 0) return false;
    for (failed) |*kept| {
        if (kept.started_at_ms == call.started_at_ms and std.mem.eql(u8, kept.callId(), call.callId())) return true;
    }
    return false;
}

fn writeFailedToolCall(
    r: *Records,
    call: *const diagnostics.FailedToolCall,
    shell_view: ?*const shell_snapshot.TraceView,
) !void {
    try r.begin("failed_tool_call");
    try writeFailedToolCallFields(r, call);
    try r.optionalText("dir", call.dir());
    if (shell_view) |view| {
        if (call.reads_startup_files) try writeRedefinedWordsInCall(r, view, call);
    }
    try writeKeptText(r, "args", &call.args);
    try writeKeptText(r, "result", &call.result);
    try r.end();
}

fn writeRedefinedWordsInCall(
    r: *Records,
    view: *const shell_snapshot.TraceView,
    call: *const diagnostics.FailedToolCall,
) !void {
    var wrote = false;
    for (view.redefined()) |*entry| {
        if (!traceTextHasWord(call.args.head(), entry.name) and !traceTextHasWord(call.args.tail(), entry.name)) continue;
        if (!wrote) try r.beginArray("redefined");
        wrote = true;
        try writeRedefinedCommand(r, entry);
    }
    if (wrote) try r.endArray();
}

noinline fn writeRedefinedCommand(r: *Records, entry: *const shell_snapshot.RedefinedCommand) !void {
    try r.writeItem(.{
        .name = entry.name,
        .kind = @tagName(entry.kind),
        .alias_of = maybeMasked(entry.aliasTarget()),
    });
}

fn traceTextHasWord(text: []const u8, word: []const u8) bool {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\') {
            index += 2;
            continue;
        }
        if (isTraceWordSeparator(text[index])) {
            index += 1;
            continue;
        }
        const start = index;
        while (index < text.len and text[index] != '\\' and !isTraceWordSeparator(text[index])) index += 1;
        if (std.mem.eql(u8, text[start..index], word)) return true;
    }
    return false;
}

fn isTraceWordSeparator(byte: u8) bool {
    return switch (byte) {
        ' ', '\t', '\r', '\n', ';', '|', '&', '(', ')', '<', '>', '\'', '"', '`', '$', '{', '}', '!', ':', ',', '=', '[', ']' => true,
        else => false,
    };
}

noinline fn writeKeptText(r: *Records, name: []const u8, kept: *const diagnostics.KeptText) !void {
    if (kept.total_bytes == 0) return;
    var key_buf: [64]u8 = undefined;
    try r.maskedTool(name, kept.head());
    try r.uint(joinKey(&key_buf, name, "_bytes"), kept.total_bytes);
    if (kept.omittedBytes() == 0) return;
    try r.uint(joinKey(&key_buf, name, "_omitted_bytes"), kept.omittedBytes());
    try r.optionalMaskedTool(joinKey(&key_buf, name, "_tail"), kept.tail());
}

noinline fn writeToolPayload(r: *Records, name: []const u8, body: []const u8, body_len: u16, total_bytes: u32) !void {
    if (total_bytes == 0) return;
    const kept = if (total_bytes > body_len) withoutCutCharacter(body) else body;
    const masked = try maskToolText(r.arena, std.mem.trim(u8, kept, " \t\r\n"));
    const trimmed = std.mem.trim(u8, masked, " \t\r\n");
    if (trimmed.len == 0) return;
    var key_buf: [64]u8 = undefined;
    try r.text(name, trimmed);
    try r.uint(joinKey(&key_buf, name, "_bytes"), total_bytes);
    if (total_bytes > kept.len) try r.uint(joinKey(&key_buf, name, "_omitted_bytes"), total_bytes - kept.len);
}

fn withoutCutCharacter(text: []const u8) []const u8 {
    var start = text.len;
    var steps: usize = 0;
    while (start > 0 and steps < 4) : (steps += 1) {
        start -= 1;
        const byte = text[start];
        if (byte & 0b1100_0000 == 0b1000_0000) continue;
        const len = std.unicode.utf8ByteSequenceLength(byte) catch return text;
        return if (start + len > text.len) text[0..start] else text;
    }
    return text;
}

fn maskToolText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return text_utils.maskSecretsCutShort(arena, try text_utils.maskSecretTailsAfterBreaks(arena, text));
}

fn writeToolResultPreview(r: *Records, body: []const u8, total_bytes: u32) !void {
    if (total_bytes == 0) return;
    const masked = try maskToolText(r.arena, std.mem.trim(u8, body, " \t\r\n"));
    const trimmed = std.mem.trim(u8, masked, " \t\r\n");
    if (trimmed.len == 0) return;
    try r.text("result_preview", text_utils.utf8PrefixByBytes(firstUsefulPreviewLine(trimmed), result_preview_max_bytes));
    try r.number("result_bytes", total_bytes);
}

fn firstUsefulPreviewLine(text: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (std.mem.eql(u8, trimmed, ":")) continue;
        return trimmed;
    }
    return text;
}

fn grantsForReport(app: anytype, agent: anytype, arena: std.mem.Allocator, crash_report: bool) !?[]types.PermissionGrant {
    const Permission = app_permission_runtime.Runtime(@TypeOf(app.*));
    if (crash_report) return Permission.tryCopyGrants(app, agent, arena);
    return try Permission.copyGrants(app, agent, arena);
}

fn writePermissions(r: *Records, grants: ?[]const types.PermissionGrant) !void {
    const listed = grants orelse {
        return r.writeRecord("permissions", .{
            .status = textVal("unavailable"),
            .reason = textVal("lock_busy"),
        });
    };
    try r.writeRecord("permissions", .{ .grants = listed.len });
    for (listed) |grant| {
        try r.writeRecord("permission_grant", .{
            .tool = traceToolDisplayName(grant.tool_name),
            .target = maskedVal(grant.target_path),
        });
    }
}

fn writeAutoReviews(r: *Records) !void {
    const recent = try r.arena.alloc(diagnostics.AutoReview, diagnostics.auto_review_recent_capacity);
    const held = try r.arena.alloc(diagnostics.AutoReview, diagnostics.auto_review_held_capacity);
    try writeAutoReviewRecords(
        r,
        diagnostics.autoReviewCounts(),
        recent[0..diagnostics.snapshotAutoReviews(recent)],
        held[0..diagnostics.snapshotHeldAutoReviews(held)],
    );
}

fn writeAutoReviewRecords(
    r: *Records,
    counts: diagnostics.AutoReviewCounts,
    recent: []const diagnostics.AutoReview,
    held: []const diagnostics.AutoReview,
) !void {
    const total = counts.reviews + counts.reused;
    try r.begin("auto_reviews");
    try r.writeFields(.{
        .reviews = counts.reviews,
        .reused = counts.reused,
    });
    try r.writeObject("outcomes", .{
        .clear = counts.clear,
        .caution = counts.caution,
        .unavailable = counts.unavailable,
        .held = counts.held,
        .@"error" = counts.@"error",
    });
    try r.writeFields(.{
        .held_retained = held.len,
        .held_complete = total - counts.clear <= held.len,
        .recent_retained = recent.len,
        .recent_complete = total <= recent.len,
    });
    try r.end();
    for (held) |*review| {
        try r.begin("held_auto_review");
        try writeAutoReviewFields(r, review);
        try r.end();
    }
    for (recent) |*review| {
        try r.begin("auto_review");
        try writeAutoReviewFields(r, review);
        try r.end();
    }
}

noinline fn writeAutoReviewFields(r: *Records, review: *const diagnostics.AutoReview) !void {
    try r.writeFields(.{
        .at = timeMs(review.at_ms),
        .outcome = @tagName(review.outcome),
        .risk = maybeText(if (review.risk != .none) @tagName(review.risk) else null),
        .reason = optText(review.reason()),
        .tool = traceToolDisplayName(review.toolName()),
        .origin = @tagName(review.origin),
        .reused = review.reused,
        .elapsed_ms = optU64(if (!review.reused) @as(u64, review.elapsed_ms) else null),
    });
    const attempts = review.attempts();
    if (attempts.len > 0) {
        try r.beginArray("attempts");
        for (attempts) |*attempt| {
            try r.writeItem(.{
                .result = @tagName(attempt.result),
                .elapsed_ms = attempt.elapsed_ms,
                .@"error" = optText(attempt.errorName()),
                .http_status = nzU64(attempt.http_status),
            });
        }
        try r.endArray();
    }
    try r.writeFields(.{
        .attempts_omitted = nzU64(review.attempts_omitted),
        .call_id = review.callId(),
        .action_kind = optText(review.actionKind()),
    });
    try writeToolPayload(r, "action", review.action(), review.action_len, review.action_total_bytes);
    try writeToolPayload(r, "rationale", review.rationale(), review.rationale_len, review.rationale_total_bytes);
}

const setup_line_max_bytes: usize = 400;
const git_status_max_lines: usize = 60;
const git_stat_max_lines: usize = 30;
const git_budget_ms: u32 = 3_000;
const settings_shown_max: usize = 200;
const skills_shown_max: usize = 400;

fn setupLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const masked = try text_utils.maskSecretsCutShort(arena, text);
    const kept = text_utils.utf8PrefixByBytes(masked, setup_line_max_bytes);
    if (kept.len == masked.len) return masked;
    return arena.print("{s} ... ({d} bytes)", .{ kept, masked.len });
}

fn writeGit(r: *Records, workspace_root: []const u8, crash_report: bool) !void {
    if (crash_report) {
        return r.writeRecord("git", .{
            .status = textVal("skipped"),
            .reason = textVal("crash_report"),
        });
    }
    const parts = git_context.queryParts(r.arena, workspace_root, git_budget_ms) catch |err| {
        return r.writeRecord("git", .{ .@"error" = @errorName(err) });
    };
    try writeGitParts(r, parts);
}

fn writeGitParts(r: *Records, parts: git_context.Parts) !void {
    try r.begin("git");
    if (parts.refused) |refusal| {
        try r.text("refused", @tagName(refusal));
        return r.end();
    }
    if (parts.timed_out) {
        try r.text("error", "timeout");
        try r.number("timeout_ms", git_budget_ms);
    } else if (parts.signal != null) {
        try r.text("error", "signal");
    }
    if (parts.signal) |signal| try r.number("signal", signal);
    if (parts.unfinished.count() > 0) {
        try r.beginObject("unfinished");
        for (std.enums.values(git_context.Part)) |part| {
            if (parts.unfinished.get(part)) |reason| try r.text(gitPartField(part), @tagName(reason));
        }
        try r.endObject();
    }
    const inside_known = !parts.unfinished.contains(.inside);
    if (inside_known) try r.boolean("repository", parts.in_git_repo);
    if (parts.in_git_repo or !inside_known) {
        if (parts.branch) |branch| try r.text("branch", try setupLine(r.arena, branch));
        try writeGitLines(r, "status", parts.status, git_status_max_lines);
        try writeGitLines(r, "commits", parts.log, git_status_max_lines);
        try writeGitLines(r, "staged", parts.staged, git_stat_max_lines);
        try writeGitLines(r, "unstaged", parts.unstaged, git_stat_max_lines);
    }
    try r.end();
}

fn gitPartField(part: git_context.Part) []const u8 {
    return switch (part) {
        .inside => "repository",
        .branch => "branch",
        .log => "commits",
        .status => "status",
        .staged => "staged",
        .unstaged => "unstaged",
    };
}

noinline fn writeGitLines(r: *Records, name: []const u8, text: ?[]const u8, max_lines: usize) !void {
    const body = text orelse return;
    try r.beginArray(name);
    var lines = std.mem.splitScalar(u8, body, '\n');
    var shown: usize = 0;
    var omitted: usize = 0;
    while (lines.next()) |line| {
        if (shown == max_lines) {
            omitted += 1;
            continue;
        }
        try r.itemText(try setupLine(r.arena, std.mem.trimEnd(u8, line, "\r")));
        shown += 1;
    }
    try r.endArray();
    if (omitted > 0) {
        var key_buf: [64]u8 = undefined;
        try r.uint(joinKey(&key_buf, name, "_lines_omitted"), omitted);
    }
}

fn writeSettings(r: *Records, workspace_root: []const u8) !void {
    var paths = config_runtime.discoverPaths(r.arena, workspace_root) catch |err| {
        return r.writeRecord("settings", .{ .@"error" = @errorName(err) });
    };
    defer paths.deinit(r.arena);
    try writeSettingsFrom(r, paths, workspace_root);
}

fn writeSettingsFrom(r: *Records, paths: config_runtime.Paths, workspace_root: []const u8) !void {
    var failed_file: ?[]const u8 = null;
    var loaded = cli_config.load(r.arena, paths, workspace_root, .all, &failed_file) catch |err| {
        return r.writeRecord("settings", .{
            .unreadable = failed_file orelse "settings",
            .reason = cli_config.loadFailureReason(err),
        });
    };
    defer loaded.deinit(r.arena);
    try writeSettingRecords(r, loaded.entries.items, loaded.unknown, workspace_root);
}

fn writeSettingRecords(
    r: *Records,
    entries: []const settings_entries.Entry,
    unknown: []const output_contracts.ConfigUnknownSetting,
    workspace_root: []const u8,
) !void {
    const shown = entries[0..@min(entries.len, settings_shown_max)];
    try r.writeRecord("settings", .{
        .set = entries.len,
        .omitted = nzU64(entries.len - shown.len),
        .unknown_keys = unknown.len,
    });
    for (shown) |*entry| {
        const value: output_contracts.ConfigSnapshot = .{
            .entries = entry[0..1],
            .workspace_root = workspace_root,
            .value_only = true,
        };
        try r.writeRecord("setting", .{
            .key = try setupLine(r.arena, entry.key),
            .value = try setupLine(r.arena, std.mem.trimEnd(u8, try value.render(r.arena, .text), "\n")),
            .origin = @tagName(entry.origin),
            .variable = maybeText(if (entry.origin == .env) entry.variable.? else null),
            .file = maybeText(switch (entry.origin) {
                .project => ".fx.json",
                .global, .workspace => profile_paths.displayText("~/.fx/settings.json"),
                .env, .default => null,
            }),
            .workspace = maybeText(if (entry.origin == .workspace) workspace_root else null),
        });
    }
    for (unknown) |entry| {
        const key = if (entry.key.parent) |parent| try r.arena.print("{s}.{s}", .{ parent, entry.key.name }) else entry.key.name;
        try r.writeRecord("unknown_setting", .{
            .key = try setupLine(r.arena, key),
            .file = entry.file,
        });
    }
}

fn writeSkills(r: *Records, app: anytype) !void {
    if (comptime !@hasField(@TypeOf(app.*), "skills")) return;
    try writeSkillRecords(r, app.skills.items, app.skills.diagnostics);
}

fn writeSkillRecords(
    r: *Records,
    skills: []const skill_runtime.Skill,
    problems: []const skill_runtime.SkillDiagnostic,
) !void {
    const shown = skills[0..@min(skills.len, skills_shown_max)];
    try r.writeRecord("skills", .{
        .found = skills.len,
        .omitted = nzU64(skills.len - shown.len),
        .load_problems = problems.len,
    });
    for (shown) |skill| {
        try r.writeRecord("skill", .{
            .name = try setupLine(r.arena, skill.name),
            .source = skill_runtime.skillSourceLabel(skill.source),
        });
    }
    for (problems) |problem| {
        try r.writeRecord("skill_problem", .{
            .scope = @tagName(problem.scope),
            .path = try setupLine(r.arena, problem.path),
            .source = skill_runtime.skillSourceLabel(problem.source),
            .cause = @tagName(std.meta.activeTag(problem.cause)),
            .metadata = maybeText(switch (problem.cause) {
                .invalid_metadata => |cause| @tagName(cause),
                else => null,
            }),
        });
    }
}

fn writeRuntimeContext(r: *Records, app: anytype, crash_report: bool) !void {
    const statuses = if (comptime @hasDecl(@TypeOf(app.*), "mcpHostStatuses"))
        (try mcpStatusesForReport(app, r.arena, crash_report)) orelse &.{}
    else
        &.{};
    try r.writeRecord("runtime_context", .{
        .term = io_mod.getenv("TERM"),
        .term_program = io_mod.getenv("TERM_PROGRAM"),
        .lang = io_mod.getenv("LANG"),
        .tmux = io_mod.getenv("TMUX") != null,
        .cmux = io_mod.getenv("CMUX_WORKSPACE_ID") != null,
        .mcp_servers = u64Val(statuses.len),
    });
    if (comptime !@hasDecl(@TypeOf(app.*), "mcpHostStatuses")) return;
    for (statuses) |s| {
        try r.writeRecord("mcp_server", .{
            .name = s.name,
            .state = @tagName(s.state),
            .transport = @tagName(s.transport),
            .tools = s.tools,
            .signed_in = s.signed_in,
            .needs_login = s.needs_login,
            .@"error" = maybeMasked(s.last_error),
        });
    }
}

fn writeMcpSignIns(r: *Records, app: anytype) !void {
    if (comptime !@hasDecl(@TypeOf(app.*), "mcpHostSignInEvents")) return;
    const snap = try app.mcpHostSignInEvents(r.arena);
    try r.writeRecord("mcp_sign_ins", .{
        .retained = snap.events.len,
        .dropped = snap.dropped,
        .capacity = snap.capacity,
    });
    for (snap.events) |*event| {
        try r.writeRecord("mcp_sign_in_event", .{
            .at = timeMs(event.at_ms),
            .sequence = event.sequence,
            .server = event.server(),
            .kind = @tagName(event.kind),
            .reason = event.reason.name(),
        });
    }
}

const ShellStart = enum { snapshot_replay, recapture, full_startup, capturing, not_started };

fn writeShell(r: *Records, view: *const shell_snapshot.TraceView, configured: ?[]const u8) !void {
    try r.begin("shell");
    if (configured) |path| try r.text("login_shell", path);
    const is_ready = std.mem.eql(u8, view.state, "ready");
    const is_failed = std.mem.eql(u8, view.state, "failed");
    if (shellCommandLines(r.arena, configured)) |commands| {
        try r.text("runs", commands.path);
        const start: ShellStart = if (is_ready and !view.dirty)
            .snapshot_replay
        else if (is_ready)
            .recapture
        else if (is_failed)
            .full_startup
        else if (std.mem.eql(u8, view.state, "capturing"))
            .capturing
        else
            .not_started;
        try r.text("start", @tagName(start));
        try r.text("start_command", if (start == .snapshot_replay) commands.replay else commands.full);
    } else |err| {
        try r.text("start", "unavailable");
        try r.text("start_error", @errorName(err));
    }
    if (is_failed) {
        try r.writeObject("snapshot", .{
            .state = view.state,
            .failure = view.failure,
        });
    } else {
        try r.writeObject("snapshot", .{
            .state = view.state,
            .dirty = view.dirty,
            .names = view.names_total,
        });
    }
    if (is_ready) {
        try r.beginArray("redefined");
        for (view.redefined()) |*entry| try writeRedefinedCommand(r, entry);
        try r.endArray();
    }
    try r.end();
}

const ShellCommandLines = struct {
    path: []const u8,
    full: []const u8,
    replay: []const u8,
};

fn shellCommandLines(arena: std.mem.Allocator, configured: ?[]const u8) !ShellCommandLines {
    const environment = try shell_resolver.environment(arena, configured, null);
    const path = switch (environment) {
        .user => |value| value,
        else => return error.UnsupportedShell,
    };
    return .{
        .path = path,
        .full = try invocationBeforeCommand(arena, try shell_resolver.capturedInvocation(arena, environment, "")),
        .replay = try invocationBeforeCommand(arena, try shell_resolver.snapshotInvocation(arena, path, "")),
    };
}

fn invocationBeforeCommand(arena: std.mem.Allocator, invocation: shell_resolver.Invocation) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (invocation.argv()) |arg| {
        if (std.mem.eql(u8, arg, "-c")) break;
        if (out.written().len > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return out.toOwnedSlice();
}

noinline fn writeRendererState(
    r: *Records,
    app: anytype,
    secrets: *const text_utils.SecretValues,
    masking: *PieceMasking,
) !void {
    const shell = &app.shell;
    const commit = shell.transcriptCommitDiagnostic();
    try r.begin("renderer_state");
    try r.writeObject("layout", .{
        .cols = shell.layout.cols,
        .rows = shell.layout.rows,
        .content_bottom = shell.layout.content_bottom,
        .divider_top = shell.layout.divider_top_row,
        .input_row = shell.layout.input_row,
    });
    try r.writeObject("cursor", .{
        .row = shell.cursor_row,
        .col = shell.cursor_col,
        .viewport_top = shell.viewport_top_row,
        .owned_top = shell.owned_top_row,
        .last_visible_top = shell.last_visible_transcript_top_row,
        .last_start_line = shell.last_visible_transcript_start_line,
        .partial_skip = shell.last_visible_transcript_partial_skip_rows,
    });
    try r.writeObject("transcript", .{
        .bytes = shell.notebook.transcript.items.len,
        .entries = shell.notebook.entries.items.len,
        .last_rendered_cols = shell.notebook.last_rendered_cols,
        .dirty = shell.transcript_band_dirty,
        .has_painted = shell.has_painted_transcript,
        .commit_state = @tagName(commit.state),
        .committed_start_line = optU64(if (commit.stable_start_line) |line| @as(u64, line) else null),
        .pending_compact = shell.pending_scroll_compact,
    });
    try r.writeObject("projection", .{
        .view = commit.visual_offset,
        .history = commit.history_visual_offset,
        .total_rows = commit.total_visual_rows,
        .source_bytes = commit.source_bytes,
        .recovery = shell.normalBufferRecoveryPending(),
        .catchup = shell.historyCatchupPending(),
    });
    try r.writeObject("replaceable", .{
        .active = shell.notebook.replaceable_last_line,
        .row = shell.replaceable_row,
        .start = shell.notebook.replaceable_start,
    });
    if (shell.shadow_vt) |grid| {
        try r.beginObject("shadow_grid");
        try r.writeFields(.{
            .cols = grid.cols,
            .rows = grid.rows,
            .cursor_row = grid.cursor_row,
            .cursor_col = grid.cursor_col,
            .cursor_visible = grid.cursor_visible,
            .sync_active = grid.sync_active,
        });
        if (secrets.overflow) {
            masking.log(.visible_rows_overflow, "visible rows redacted: more than {d} secret values, so every row is [redacted]", .{text_utils.SecretValues.max_values});
        }
        try r.beginArray("visible_rows");
        var row: u16 = 1;
        var budget_spent = false;
        while (row <= grid.rows) : (row += 1) {
            var row_text: std.ArrayList(u8) = .empty;
            defer row_text.deinit(grid.alloc);
            try grid.rowTextTrimmed(row, &row_text);
            const trimmed = std.mem.trimEnd(u8, row_text.items, " \t\r");
            if (trimmed.len == 0) continue;
            try r.beginItem();
            try r.number("row", row);
            if (secrets.overflow or budget_spent) {
                try r.text("text", "[redacted]");
            } else if (try maskVisibleRow(r.arena, trimmed, secrets.values.items, masking, row)) |masked| {
                try r.masked("text", masked);
            } else {
                budget_spent = true;
                try r.text("text", "[redacted]");
            }
            try r.endItem();
        }
        try r.endArray();
        try r.endObject();
    }
    try r.end();
}

fn maskVisibleRow(
    arena: std.mem.Allocator,
    text: []const u8,
    values: []const []const u8,
    masking: *PieceMasking,
    row: u16,
) !?[]const u8 {
    const masked = text_utils.maskSecretPieces(arena, text, values, &masking.budget) catch |err| {
        if (err != error.SecretPieceBudgetSpent) return err;
        masking.log(.budget_spent, "secret piece compare budget spent at visible row {d}: it and the rows after it read [redacted]", .{row});
        return null;
    };
    return masked;
}

noinline fn writeRendererEvents(r: *Records) !void {
    const events = try r.arena.alloc(diagnostics.RenderEvent, diagnostics.render_ring_capacity);
    const count = diagnostics.snapshotRenderEvents(events);
    try r.writeRecord("renderer_events", .{
        .retained = count,
        .capacity = u64Val(diagnostics.render_ring_capacity),
        .overwritten_before = if (count > 0) events[0].sequence -| 1 else @as(u64, 0),
    });
    for (events[0..count]) |*event| {
        try r.writeRecord("renderer_event", .{
            .at = timeMs(event.timestamp_ms),
            .sequence = event.sequence,
            .kind = @tagName(event.kind),
            .detail = maskedVal(event.detail()),
            .truncated = event.truncated,
        });
    }
}

const PreparedTranscript = struct { entries: usize, later: *Buffer };

const PieceMasking = struct {
    budget: usize = text_utils.max_piece_compare_bytes,
    logged: std.EnumSet(Drop) = .empty,

    const Drop = enum { no_line, own_values_overflow, budget_spent, visible_rows_overflow };

    fn log(self: *PieceMasking, reason: Drop, comptime detail: []const u8, args: anytype) void {
        if (self.logged.contains(reason)) return;
        self.logged.insert(reason);
        debug_trace.logf("trace", detail, args);
    }
};

const CommandLines = std.array_hash_map.Auto(u32, std.ArrayList([]const u8));

fn commandLines(arena: std.mem.Allocator, notebook: anytype) !CommandLines {
    var lines: CommandLines = .empty;
    for (notebook.command_output_blocks.items) |block| try addCommandLines(arena, &lines, block.lines.items);
    for (notebook.folded_command_blocks.items) |block| try addCommandLines(arena, &lines, block.lines.items);
    return lines;
}

fn addCommandLines(arena: std.mem.Allocator, lines: *CommandLines, block_lines: anytype) !void {
    for (block_lines) |line| {
        const id = line.entry_id orelse continue;
        try putCommandLine(arena, lines, id, line.text);
    }
}

fn putCommandLine(arena: std.mem.Allocator, lines: *CommandLines, id: u32, text: []const u8) !void {
    const slot = try lines.getOrPut(arena, id);
    if (!slot.found_existing) slot.value_ptr.* = .empty;
    try slot.value_ptr.append(arena, text);
}

noinline fn prepareTranscript(
    r: *Records,
    entries: anytype,
    command_lines: *const CommandLines,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) !PreparedTranscript {
    const later = try Buffer.create(r.arena);
    for (entries) |entry| try writeTranscriptEntry(&later.records, entry, command_lines, secrets, masking);
    return .{ .entries = entries.len, .later = later };
}

noinline fn writeTranscript(r: *Records, transcript: PreparedTranscript) !void {
    try r.writeRecord("transcript", .{
        .entries = transcript.entries,
        .emitted = transcript.later.records.count,
    });
    try r.appendBuffer(transcript.later);
}

fn writeTranscriptEntry(
    r: *Records,
    entry: anytype,
    command_lines: *const CommandLines,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) !void {
    const arena = r.arena;
    const kind: []const u8 = switch (entry) {
        .raw_bytes => "raw",
        .user_turn => "user",
        .assistant_turn => "assistant",
        .assistant_table => "assistant_table",
        .assistant_code_block => "assistant_code_block",
        .assistant_thematic_rule => "assistant_thematic_rule",
        .question_answers => "question_answers",
        .semantic_notice => "semantic_notice",
    };
    const text = try entryText(arena, entry);
    if (text.len == 0) return;

    const body = switch (entry) {
        .assistant_thematic_rule => try thematicRuleText(arena, text),
        .raw_bytes => |e| if (e.class == .command_output)
            try commandOutputBody(arena, e.id, text, command_lines, secrets, masking)
        else
            try entryBody(arena, e.id, text, secrets, masking),
        else => try entryBody(arena, entry.id(), text, secrets, masking),
    };
    if (body.len == 0) return;

    try r.writeRecord("transcript_entry", .{
        .at = timeMs(entry.createdAtMs()),
        .kind = kind,
        .text = body,
    });
}

fn questionAnswersText(arena: std.mem.Allocator, answers: []const types.QuestionAnswer) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (answers, 1..) |answer, number| {
        try out.writer.print("{d}) {s}\n{s}\n", .{ number, answer.question, answer.answer });
    }
    return out.written();
}

fn entryText(arena: std.mem.Allocator, entry: anytype) ![]const u8 {
    return switch (entry) {
        .raw_bytes => |e| e.bytes,
        .user_turn => |e| e.turn.text,
        .assistant_turn => |e| e.segments.text.items,
        .assistant_table => |e| blk: {
            var table_text: std.ArrayList(u8) = .empty;
            try assistant_presentation.renderTablePayload(arena, e.table, &table_text);
            break :blk table_text.items;
        },
        .assistant_code_block => |e| blk: {
            var code_text: std.ArrayList(u8) = .empty;
            try assistant_presentation.renderCodeBlockPayload(arena, e.block, &code_text);
            break :blk code_text.items;
        },
        .assistant_thematic_rule => blk: {
            var rule_text: std.ArrayList(u8) = .empty;
            try assistant_presentation.writeHorizontalRule(arena, &rule_text);
            break :blk rule_text.items;
        },
        .question_answers => |e| try questionAnswersText(arena, e.answers),
        .semantic_notice => |e| try transcript_blocks.renderSemanticNotice(
            arena,
            .{
                .topic = e.topic,
                .tone = e.tone,
                .body = e.body,
                .visibility = e.visibility,
                .detail = e.detail,
                .detail_visibility = e.detail_visibility,
            },
            .{},
            std.math.maxInt(u16),
        ),
    };
}

fn commandOutputBody(
    arena: std.mem.Allocator,
    id: u32,
    rows: []const u8,
    command_lines: *const CommandLines,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) ![]const u8 {
    const lines = command_lines.get(id) orelse {
        masking.log(.no_line, "command output entry {d} written as [redacted]: no shown or folded block keeps its line", .{id});
        return "[redacted]";
    };
    var own: text_utils.SecretValues = .{};
    for (lines.items) |line| {
        const stripped = try stripAnsiEscapes(arena, line);
        try own.collect(arena, stripped);
        try secrets.collect(arena, stripped);
    }
    if (own.overflow) {
        masking.log(.own_values_overflow, "command output entry {d} written as [redacted]: its line holds more than {d} distinct secret values", .{ id, text_utils.SecretValues.max_values });
        return "[redacted]";
    }
    const body = timelineText(arena, rows, secrets, .{ .values = own.values.items, .masking = masking }) catch |err| {
        if (err != error.SecretPieceBudgetSpent) return err;
        masking.log(.budget_spent, "secret piece compare budget spent at command output entry {d}: it and the entries after it read [redacted] where their pieces need comparing", .{id});
        return "[redacted]";
    };
    return body;
}

fn entryBody(
    arena: std.mem.Allocator,
    id: u32,
    text: []const u8,
    secrets: *text_utils.SecretValues,
    masking: *PieceMasking,
) ![]const u8 {
    const stripped = if (std.mem.findScalar(u8, text, 0x1b) == null) text else try stripAnsiEscapes(arena, text);
    const joined = try text_utils.joinLinesInsideSecrets(arena, stripped);
    if (joined.ptr == stripped.ptr) return timelineText(arena, text, secrets, null);
    var own: text_utils.SecretValues = .{};
    try own.collect(arena, joined);
    if (own.values.items.len == 0) return timelineText(arena, text, secrets, null);
    try secrets.collect(arena, joined);
    if (own.overflow) {
        masking.log(.own_values_overflow, "transcript entry {d} written as [redacted]: it holds more than {d} distinct secret values", .{ id, text_utils.SecretValues.max_values });
        return "[redacted]";
    }
    return timelineText(arena, text, secrets, .{ .values = own.values.items, .masking = masking }) catch |err| {
        if (err != error.SecretPieceBudgetSpent) return err;
        masking.log(.budget_spent, "secret piece compare budget spent at transcript entry {d}: it reads [redacted]", .{id});
        return "[redacted]";
    };
}

const RowPieces = struct {
    values: []const []const u8,
    masking: *PieceMasking,
};

fn timelineText(
    arena: std.mem.Allocator,
    text: []const u8,
    secrets: *text_utils.SecretValues,
    pieces: ?RowPieces,
) ![]const u8 {
    const stripped = try stripAnsiEscapes(arena, text);
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, stripped, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (isBannerNoiseLine(trimmed)) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        const piece_masked = if (pieces) |p|
            try text_utils.maskSecretPieces(arena, trimmed, p.values, &p.masking.budget)
        else
            trimmed;
        try out.appendSlice(arena, try text_utils.maskSecretsCutShortCollect(arena, piece_masked, secrets));
    }
    return out.items;
}

fn thematicRuleText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const stripped = try stripAnsiEscapes(arena, text);
    return std.mem.trimEnd(u8, stripped, " \t\r\n");
}

fn isBannerNoiseLine(line: []const u8) bool {
    if (line.len == 0) return true;
    if (std.mem.find(u8, line, "\xe2\x96\x91") != null) return true;
    for (line) |c| {
        if (std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

fn stripAnsiEscapes(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, input.len);

    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == 0x1b and i + 1 < input.len) {
            i = display_width.ansiSequenceEnd(input, i);
            continue;
        }
        if (c == '\r') {
            i += 1;
            continue;
        }
        try out.append(alloc, c);
        i += 1;
    }

    return out.toOwnedSlice(alloc);
}

fn writeTraceLog(r: *Records, path: []const u8) !void {
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch return;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return;
    const total_size: usize = @intCast(stat.size);
    if (total_size == 0) return;

    const read_size = @min(total_size, trace_tail_bytes);
    const offset: u64 = total_size - read_size;
    const buf = try r.arena.alloc(u8, read_size);
    const n = file.readPositionalAll(io_mod.getIo(), buf, offset) catch return;
    if (n == 0) return;

    var body = buf[0..n];
    if (offset > 0) body = if (std.mem.findScalar(u8, body, '\n')) |line_end| body[line_end + 1 ..] else body[0..0];

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        try lines.append(r.arena, trimmed);
    }
    const start = lines.items.len -| trace_max_lines;

    try r.writeRecord("trace_log", .{
        .path = maskedVal(path),
        .bytes = n,
        .older_lines_cut = offset > 0,
        .lines = lines.items.len - start,
    });
    for (lines.items[start..]) |line| {
        try r.writeRecord("trace_log_line", .{
            .text = try neutralized(r.arena, try text_utils.maskSecretsCutShort(r.arena, line)),
        });
    }
}

fn traceFilePermissions() std.Io.File.Permissions {
    return switch (builtin.target.os.tag) {
        .windows => .default_file,
        else => std.Io.File.Permissions.fromMode(0o600),
    };
}

pub fn writeFile(alloc: std.mem.Allocator, contents: []const u8) ![]u8 {
    const tmp_dir = io_mod.getenv("TMPDIR") orelse "/tmp";
    const trimmed = std.mem.trimEnd(u8, tmp_dir, "/");
    const now_ms = io_mod.milliTimestamp();
    const now_secs: i64 = std.math.clamp(@divFloor(now_ms, 1000), 0, @divFloor(local_time.max_timestamp_ms, 1000));
    const epoch_secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(now_secs) };
    const day_seconds = epoch_secs.getDaySeconds();
    const year_day = epoch_secs.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var attempts: u8 = 0;
    while (attempts < 8) : (attempts += 1) {
        var random_bytes: [6]u8 = undefined;
        io_mod.getIo().random(&random_bytes);
        const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
        const path = try alloc.print("{s}/fx-trace-{d}-{d:0>2}-{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{s}.jsonl", .{
            trimmed,
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_seconds.getHoursIntoDay(),
            day_seconds.getMinutesIntoHour(),
            day_seconds.getSecondsIntoMinute(),
            random_hex,
        });
        errdefer alloc.free(path);

        var file = std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
            .truncate = false,
            .exclusive = true,
            .permissions = traceFilePermissions(),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                alloc.free(path);
                continue;
            },
            else => return err,
        };
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), contents);
        try file.sync(io_mod.getIo());

        return path;
    }
    return error.PathAlreadyExists;
}

pub const SavedCrashReport = struct {
    path: []u8,
    synced: bool,
};

pub fn writeCrashReport(app: anytype, err: anyerror) anyerror!SavedCrashReport {
    return writeCrashReportInner(app, err) catch |write_err| {
        debug_trace.logf("core", "crash report write failed err={s}", .{@errorName(write_err)});
        return write_err;
    };
}

fn writeCrashReportInner(app: anytype, err: anyerror) !SavedCrashReport {
    const alloc = app.alloc;
    const home = io_mod.homeDir() orelse return error.NoHomeDir;
    const path = try profile_paths.lastCrashReportPath(alloc, home);
    errdefer alloc.free(path);

    const built = try buildReport(app, err);
    defer alloc.free(built.bytes);
    const report = try capCrashReportBytes(alloc, built.bytes, last_crash_max_bytes);
    defer alloc.free(report);
    if (report.len != built.bytes.len) {
        debug_trace.logf("core", "crash report truncated original_bytes={d} kept_bytes={d} limit_bytes={d}", .{ built.bytes.len, report.len, last_crash_max_bytes });
    }

    var home_dir = io_mod.VerifiedDir{
        .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), profile_paths.rootParent(home), .{ .iterate = true }),
    };
    defer home_dir.close();
    var fx_dir = try openCrashFolder(&home_dir, profile_paths.rootName(), error.CrashRootUnsafe);
    defer fx_dir.close();
    var diagnostics_dir = try openCrashFolder(&fx_dir, profile_paths.diagnostics_dir_name, error.CrashDiagnosticsUnsafe);
    defer diagnostics_dir.close();
    const synced = try replaceCrashReport(alloc, &diagnostics_dir, report, .{});
    return .{ .path = path, .synced = synced };
}

fn openCrashFolder(parent: *io_mod.VerifiedDir, name: []const u8, unsafe: anyerror) !io_mod.VerifiedDir {
    return io_mod.openOrCreateVerifiedPrivateDir(parent, name) catch |err| {
        if (err == error.DurablePathUnsafe) return unsafe;
        return err;
    };
}

fn replaceCrashReport(alloc: std.mem.Allocator, diagnostics_dir: *io_mod.VerifiedDir, report: []const u8, ops: io_mod.DurableOps) !bool {
    var cause: ?anyerror = null;
    var with_cause = ops;
    with_cause.pre_rename_cause = &cause;
    io_mod.durableReplaceVerifiedWithOps(alloc, diagnostics_dir, profile_paths.last_crash_report_file_name, report, with_cause) catch |err| switch (err) {
        error.DurableReplacePostRenameFailed => return false,
        error.DurableReplacePreRenameFailed => return cause orelse err,
        error.DurablePathUnsafe => return error.CrashReportFileUnsafe,
        else => return err,
    };
    return true;
}

const crash_truncated_record_max_bytes: usize = 256;

const CrashRecordKind = enum { head, end, transcript, trace_log, other };

fn crashRecordKind(line: []const u8) CrashRecordKind {
    const record_type = recordTypeOf(line) orelse return .other;
    if (std.mem.eql(u8, record_type, "fx_trace") or std.mem.eql(u8, record_type, "fatal_error")) return .head;
    if (std.mem.eql(u8, record_type, "end")) return .end;
    if (std.mem.eql(u8, record_type, "transcript") or std.mem.eql(u8, record_type, "transcript_entry")) return .transcript;
    if (std.mem.eql(u8, record_type, "trace_log") or std.mem.eql(u8, record_type, "trace_log_line")) return .trace_log;
    return .other;
}

fn recordTypeOf(line: []const u8) ?[]const u8 {
    const prefix = "{\"type\":\"";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    const name_end = std.mem.findScalar(u8, rest, '"') orelse return null;
    return rest[0..name_end];
}

const CrashRecord = struct {
    line: []const u8,
    kind: CrashRecordKind,
    dropped: bool = false,
};

const CrashParts = struct {
    head: std.ArrayList([]const u8) = .empty,
    middle: std.ArrayList(CrashRecord) = .empty,
    end: ?[]const u8 = null,
    head_bytes: usize = 0,
    middle_bytes: usize = 0,
    end_bytes: usize = 0,

    fn deinit(self: *CrashParts, alloc: std.mem.Allocator) void {
        self.head.deinit(alloc);
        self.middle.deinit(alloc);
    }
};

fn splitCrashReport(alloc: std.mem.Allocator, report: []const u8) !CrashParts {
    var parts: CrashParts = .{};
    errdefer parts.deinit(alloc);
    var lines = std.mem.splitScalar(u8, report, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const cost = line.len + 1;
        switch (crashRecordKind(line)) {
            .head => {
                try parts.head.append(alloc, line);
                parts.head_bytes += cost;
            },
            .end => {
                if (parts.end == null) {
                    parts.end = line;
                    parts.end_bytes = cost;
                } else {
                    try parts.middle.append(alloc, .{ .line = line, .kind = .other });
                    parts.middle_bytes += cost;
                }
            },
            else => |kind| {
                try parts.middle.append(alloc, .{ .line = line, .kind = kind });
                parts.middle_bytes += cost;
            },
        }
    }
    return parts;
}

const CrashCut = struct {
    parts: *CrashParts,
    original_bytes: usize,
    max_bytes: usize,
    kept_middle_bytes: usize,
    dropped_transcript: usize = 0,
    dropped_other: usize = 0,

    fn notice(self: *const CrashCut, buf: []u8) []const u8 {
        return crashTruncatedRecord(buf, self.max_bytes, self.original_bytes, self.dropped_transcript, self.dropped_other);
    }

    fn size(self: *const CrashCut) usize {
        var buf: [crash_truncated_record_max_bytes]u8 = undefined;
        return self.parts.head_bytes + self.parts.end_bytes + self.kept_middle_bytes + self.notice(&buf).len;
    }

    fn fits(self: *const CrashCut) bool {
        return self.size() < self.max_bytes;
    }

    fn drop(self: *CrashCut, index: usize) void {
        const record = &self.parts.middle.items[index];
        record.dropped = true;
        self.kept_middle_bytes -= record.line.len + 1;
        switch (record.kind) {
            .transcript => {
                self.dropped_transcript += 1;
            },
            else => {
                self.dropped_other += 1;
            },
        }
    }
};

fn crashTruncatedRecord(buf: []u8, limit_bytes: usize, original_bytes: usize, dropped_transcript: usize, dropped_other: usize) []const u8 {
    return std.mem.print(buf, "{{\"type\":\"crash_report_truncated\",\"limit_bytes\":{d},\"original_bytes\":{d},\"dropped_transcript_records\":{d},\"dropped_other_records\":{d}}}\n", .{ limit_bytes, original_bytes, dropped_transcript, dropped_other }) catch unreachable;
}

fn capCrashReportBytes(alloc: std.mem.Allocator, report: []const u8, max_bytes: usize) ![]u8 {
    if (report.len < max_bytes) return alloc.dupe(u8, report);

    var parts = try splitCrashReport(alloc, report);
    defer parts.deinit(alloc);
    var cut: CrashCut = .{
        .parts = &parts,
        .original_bytes = report.len,
        .max_bytes = max_bytes,
        .kept_middle_bytes = parts.middle_bytes,
    };
    drops: for ([_]CrashRecordKind{ .transcript, .trace_log, .other }) |kind| {
        for (parts.middle.items, 0..) |record, index| {
            if (record.kind != kind) continue;
            if (cut.fits()) break :drops;
            cut.drop(index);
        }
    }
    if (!cut.fits()) return headOnlyCrashReport(alloc, &parts, max_bytes);
    return writeCutCrashReport(alloc, &parts, &cut);
}

fn writeCrashLine(w: *std.Io.Writer, line: []const u8) !void {
    try w.writeAll(line);
    try w.writeByte('\n');
}

fn writeCutCrashReport(alloc: std.mem.Allocator, parts: *const CrashParts, cut: *const CrashCut) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (parts.head.items) |line| try writeCrashLine(&out.writer, line);
    for (parts.middle.items) |record| {
        if (!record.dropped) try writeCrashLine(&out.writer, record.line);
    }
    var buf: [crash_truncated_record_max_bytes]u8 = undefined;
    try out.writer.writeAll(cut.notice(&buf));
    if (parts.end) |line| try writeCrashLine(&out.writer, line);
    std.debug.assert(out.written().len < cut.max_bytes);
    return out.toOwnedSlice();
}

fn headOnlyCrashReport(alloc: std.mem.Allocator, parts: *const CrashParts, max_bytes: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var used: usize = 0;
    for (parts.head.items) |line| {
        if (used + line.len + 1 >= max_bytes) break;
        try writeCrashLine(&out.writer, line);
        used += line.len + 1;
    }
    return out.toOwnedSlice();
}

const TestTrace = struct {
    arena: std.heap.ArenaAllocator,
    records: []const std.json.ObjectMap,

    fn parse(bytes: []const u8) !TestTrace {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(std.json.ObjectMap) = .empty;
        if (bytes.len > 0) {
            try std.testing.expect(bytes[bytes.len - 1] == '\n');
            var lines = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], '\n');
            while (lines.next()) |line| {
                const value = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch |err| {
                    std.debug.print("trace test: {s} in line\n  {s}\n", .{ @errorName(err), line });
                    return err;
                };
                try std.testing.expect(value == .object);
                const keys = value.object.keys();
                try std.testing.expect(keys.len > 0);
                try std.testing.expectEqualStrings("type", keys[0]);
                try std.testing.expect(value.object.get("type").? == .string);
                try list.append(a, value.object);
            }
        }
        return .{ .arena = arena, .records = list.items };
    }

    fn deinit(self: *TestTrace) void {
        self.arena.deinit();
    }

    fn count(self: *const TestTrace, record_type: []const u8) usize {
        var n: usize = 0;
        for (self.records) |record| {
            if (std.mem.eql(u8, record.get("type").?.string, record_type)) n += 1;
        }
        return n;
    }

    fn nth(self: *const TestTrace, record_type: []const u8, index: usize) !std.json.ObjectMap {
        var seen: usize = 0;
        for (self.records) |record| {
            if (!std.mem.eql(u8, record.get("type").?.string, record_type)) continue;
            if (seen == index) return record;
            seen += 1;
        }
        std.debug.print("trace test: no {s} record number {d}\n", .{ record_type, index });
        return error.TestRecordMissing;
    }

    fn one(self: *const TestTrace, record_type: []const u8) !std.json.ObjectMap {
        try std.testing.expectEqual(@as(usize, 1), self.count(record_type));
        return self.nth(record_type, 0);
    }
};

fn expectNotIn(haystack: []const u8, needle: []const u8) !void {
    const at = std.mem.find(u8, haystack, needle) orelse return;
    const from = at -| 160;
    std.debug.print("trace test: found {s} at {d}: {s}\n", .{ needle, at, haystack[from..@min(haystack.len, at + needle.len + 40)] });
    return error.TestUnexpectedResult;
}

const TestWriter = struct {
    arena: std.heap.ArenaAllocator,
    out: std.Io.Writer.Allocating,
    records: Records,

    fn create() !*TestWriter {
        const self = try std.testing.allocator.create(TestWriter);
        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        self.out = .init(self.arena.allocator());
        self.records = .init(&self.out.writer, self.arena.allocator());
        return self;
    }

    fn destroy(self: *TestWriter) void {
        self.arena.deinit();
        std.testing.allocator.destroy(self);
    }

    fn trace(self: *TestWriter) !TestTrace {
        return TestTrace.parse(self.out.written());
    }
};

const worker_runtime = @import("../agent/worker_runtime.zig");

const PlantedSecret = struct { text: []const u8, fixed: usize };

const planted_secrets = [_]PlantedSecret{
    .{ .text = "ghp_" ++ text_utils.repeat("Q7Z3", 9), .fixed = "ghp_".len },
    .{ .text = "sk-" ++ text_utils.repeat("Q7Z3", 4), .fixed = "sk-".len },
    .{ .text = "AKIA" ++ text_utils.repeat("Q7Z3", 4), .fixed = "AKIA".len },
    .{ .text = "https://Q7Z3W9X2:V5T8R1N4Q7Z3@example.com", .fixed = "https://".len },
    .{ .text = "https://ADMIN:P\u{e4}7Z3W9X2Q7Z3@example.com", .fixed = "https://".len },
};

fn expectNoPlantedSecretIn(value: std.json.Value) anyerror!void {
    switch (value) {
        .string => |text| for (planted_secrets) |secret| try expectNotIn(text, secret.text[0 .. secret.fixed + 1]),
        .array => |items| for (items.items) |item| try expectNoPlantedSecretIn(item),
        .object => |fields| {
            var entries = fields.iterator();
            while (entries.next()) |entry| try expectNoPlantedSecretIn(entry.value_ptr.*);
        },
        else => {},
    }
}
