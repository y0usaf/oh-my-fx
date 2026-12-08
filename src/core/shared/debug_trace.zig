const std = @import("std");
const build_options = @import("build_options");
const io_mod = @import("io.zig");
const profile_paths = @import("profile_paths.zig");

const Allocator = std.mem.Allocator;

const trace_compiled_in = build_options.trace_log;

const State = struct {
    configured: bool = false,
    enabled: bool = false,
    stderr_enabled: bool = false,
    scope_filter: ?[]u8 = null,
    file_path: ?[]u8 = null,
};

const default_log_max_bytes: u64 = 2 * 1024 * 1024;
const max_trace_line_bytes: usize = 64 * 1024;

pub const Options = struct {
    file_path: ?[]const u8 = null,
    stderr_enabled: bool = false,
    scope_filter: ?[]const u8 = null,
};

pub const TraceContext = struct {
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
};

var state_mutex: std.Io.Mutex = .init;
var state: State = .{};
var enabled_atomic = std.atomic.Value(bool).init(false);
var next_turn_id = std.atomic.Value(u64).init(1);
var next_step_id = std.atomic.Value(u64).init(1);
var next_subagent_id = std.atomic.Value(u64).init(1);

pub fn configureFromEnv(alloc: Allocator, workspace_root: []const u8) void {
    if (comptime !trace_compiled_in) return;
    const options = loadOptionsFromEnv(alloc, workspace_root) catch return;
    defer if (options.file_path) |path| alloc.free(path);
    if (options.file_path == null and !options.stderr_enabled) return;
    configure(options) catch {};
}

pub fn shutdown() void {
    if (!state.configured) return;

    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (state.scope_filter) |filter| std.heap.c_allocator.free(filter);
    if (state.file_path) |path| std.heap.c_allocator.free(path);
    enabled_atomic.store(false, .release);
    state = .{};
}

pub fn activeLogPath() ?[]const u8 {
    if (comptime !trace_compiled_in) return null;
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);
    return state.file_path;
}

pub fn nextTurnId() u64 {
    if (comptime @import("builtin").target.os.tag == .wasi) return 1;
    return next_turn_id.fetchAdd(1, .seq_cst);
}

pub fn nextStepId() u64 {
    if (comptime @import("builtin").target.os.tag == .wasi) return 1;
    return next_step_id.fetchAdd(1, .seq_cst);
}

pub fn nextSubagentId() u64 {
    if (comptime @import("builtin").target.os.tag == .wasi) return 1;
    return next_subagent_id.fetchAdd(1, .seq_cst);
}

const op_str: u8 = 0x01;
const op_u64: u8 = 0x02;
const op_i64: u8 = 0x03;
const op_hex: u8 = 0x04;
const op_bool: u8 = 0x05;
const op_scope_sep: u8 = 0x06;
const op_event_sep: u8 = 0x07;
const op_err: u8 = 0x7f;
const scope_inline_marker: u8 = 0x7f;

const scope_blob: []const u8 =
    "session\x00auth\x00mcp\x00input\x00core\x00hooks\x00" ++
    "host\x00mailbox\x00agent\x00permission\x00gateway\x00subagent\x00" ++
    "worker\x00acp\x00workspace\x00tool\x00mcp-owner\x00convert\x00" ++
    "clipboard\x00scroll\x00recovery\x00monitor\x00theme\x00full_transcript_cache\x00" ++
    "terminal_host\x00token_pass\x00config\x00ui_activity\x00resize\x00mcp-call\x00" ++
    "upgrade\x00render\x00frame_plan\x00shell\x00images\x00keychain\x00" ++
    "cache_warming\x00catalog\x00remote run\x00pacer\x00doctor\x00context\x00" ++
    "notifications\x00full_transcript\x00profile\x00indexer\x00stream\x00skills\x00" ++
    "terminal\x00terminal_client\x00interrupt\x00toolbox\x00native_clear\x00transcript_window\x00" ++
    "terminal_store\x00mods\x00frame_schedule\x00frame_commit\x00transcript\x00credits\x00" ++
    "provider\x00prompt_history\x00sse\x00gemini_api_key\x00stored_key\x00remote setup\x00" ++
    "rex_rule\x00command_auth\x00ask\x00cli_ask\x00ui_observer\x00history\x00" ++
    "command_output\x00usage\x00herdr\x00context_compaction\x00compaction\x00program_status\x00" ++
    "program_resume\x00shortcuts\x00transcript.replaceable_flip\x00paint\x00host_config\x00app\x00" ++
    "frame_diff\x00shutdown\x00frame_layout\x00managed-execution\x00proxy\x00frozen_prefix\x00" ++
    "transcript_cap\x00replace\x00rex_rename\x00record\x00command_helper\x00sandbox\x00" ++
    "net\x00process_group\x00self_exe\x00web_search\x00reconstructive\x00bootstrap\x00" ++
    "shortcut\x00approval\x00trace\x00cli\x00process_tree\x00review_record\x00" ++
    "wiring\x00process\x00network\x00tools\x00undo\x00prompt\x00" ++
    "event_loop\x00frame_owner_violation\x00question\x00transcript.block_gap\x00transcript.sgr_drop_partial_tail\x00paint.rows\x00" ++
    "transcript_retention\x00transcript.visual_epoch_reset\x00transcript.raw_class\x00transcript.stream_new_turn\x00";

const scope_count: usize = 124;

const scope_offsets: [scope_count + 1]u16 = blk: {
    @setEvalBranchQuota(20_000);
    var offsets: [scope_count + 1]u16 = undefined;
    var count: usize = 0;
    var i: usize = 0;
    while (i < scope_blob.len) {
        offsets[count] = @intCast(i);
        count += 1;
        while (i < scope_blob.len and scope_blob[i] != 0) : (i += 1) {}
        i += 1;
    }
    if (count != scope_count) @compileError("scope_blob entry count mismatch");
    offsets[count] = @intCast(scope_blob.len);
    break :blk offsets;
};

fn findScopeId(comptime scope: []const u8) ?u8 {
    if (scope.len == 0) return null;
    for (0..scope_count) |idx| {
        const start = scope_offsets[idx];
        const end = scope_offsets[idx + 1] - 1;
        if (end - start == scope.len and scope_blob[start] == scope[0]) {
            if (std.mem.eql(u8, scope_blob[start..end], scope)) return @intCast(idx + 1);
        }
    }
    return null;
}

fn lookupScope(id: u8) []const u8 {
    if (id == 0 or id > scope_count) return "";
    const idx: usize = id - 1;
    return scope_blob[scope_offsets[idx] .. scope_offsets[idx + 1] - 1];
}

fn decodeScope(tmpl: [*:0]const u8) struct { scope: []const u8, rest: [*:0]const u8 } {
    if (tmpl[0] == scope_inline_marker) {
        var i: usize = 1;
        while (tmpl[i] != 0 and tmpl[i] != op_scope_sep) : (i += 1) {}
        return .{ .scope = tmpl[1..i], .rest = if (tmpl[i] == op_scope_sep) tmpl + i + 1 else tmpl + i };
    }
    return .{ .scope = lookupScope(tmpl[0]), .rest = tmpl + 1 };
}

const phrase_blob: []const u8 =
    " re s: =\x01 =\x02 =\x01=\x02CP_reable ationablailansabacada" ++
    "galamanaparasatavbytes=\x02 bytes=\x02bytesbobycommcal" ++
    "capcomconchcodropped drod event=err=\x01evente=\x01 ed" ++
    " ed_endenter errerve e=e_ecedelemeneperesetevewe" ++
    "xfailed err=\x01failed failfilhoid=\x01 ing indingioni" ++
    "digilinisitkindk l_lelilomodmonot noourcorkourou" ++
    "tonoroupped proplpppuquestquequreason=reasonreas" ++
    "red redresrowrerosession=\x01 sessionsourcs=\x02 sions" ++
    "tarsesstos s_stted the tionturntertestooturt t_t" ++
    "htitotrtuulunupusvalworkwny y_";

const phrase_offsets: [153]u16 = .{
    0,   3,   5,   7,   10,  13,  15,  17,  19,  22,  27,  32,
    35,  38,  41,  43,  45,  47,  49,  51,  53,  55,  57,  59,
    61,  63,  65,  73,  80,  85,  87,  89,  93,  96,  99,  102,
    105, 107, 109, 117, 120, 122, 128, 133, 138, 142, 145, 148,
    151, 154, 157, 160, 163, 165, 167, 169, 171, 173, 175, 177,
    179, 181, 183, 185, 187, 189, 191, 193, 205, 212, 216, 219,
    221, 226, 230, 233, 236, 239, 241, 243, 245, 247, 249, 251,
    255, 257, 259, 261, 263, 265, 268, 270, 274, 276, 280, 283,
    286, 289, 291, 293, 295, 300, 303, 305, 307, 309, 314, 317,
    319, 326, 332, 336, 340, 343, 346, 349, 351, 353, 363, 370,
    375, 379, 383, 387, 390, 393, 395, 397, 399, 403, 407, 411,
    415, 418, 421, 424, 427, 429, 431, 433, 435, 437, 439, 441,
    443, 445, 447, 449, 452, 456, 458, 460, 462,
};

const phrase_buckets: [128][2]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var buckets: [128][2]u8 = @splat(.{ 0, 0 });
    var idx: usize = 0;
    while (idx < 152) {
        const b = phrase_blob[phrase_offsets[idx]];
        const start: u8 = @intCast(idx);
        while (idx < 152 and phrase_blob[phrase_offsets[idx]] == b) : (idx += 1) {}
        buckets[b] = .{ start, @intCast(idx) };
    }
    break :blk buckets;
};

inline fn phraseCodeForIdx(idx: usize) u8 {
    return if (idx < 24) @intCast(0x08 + idx) else @intCast(0x80 + (idx - 24));
}

inline fn phraseIdxForCode(c: u8) ?u8 {
    if (c >= 0x80) return @intCast((c - 0x80) + 24);
    if (c >= 0x08 and c <= 0x1f) return @intCast(c - 0x08);
    return null;
}

const max_packed_args: usize = 24;

const ArgKind = enum { str, enum_tag, error_name, u64_val, i64_val, bool_val };

const CompiledTemplate = struct {
    tmpl: [*:0]const u8,
    word_count: usize,
    arg_count: usize,
    kinds: [max_packed_args]ArgKind,
};

fn isSliceOrPtrToByteArray(comptime T: type) bool {
    const ti = @typeInfo(T);
    if (ti != .pointer) return false;
    const ptr = ti.pointer;
    if (ptr.size == .slice and ptr.child == u8) return true;
    if (ptr.size == .one) {
        const ci = @typeInfo(ptr.child);
        if (ci == .array and ci.array.child == u8) return true;
    }
    return false;
}

const PackedSpec = struct {
    op: u8,
    kind: ArgKind,
    words: usize,
};

fn isPrintableAscii(comptime text: []const u8) bool {
    for (text) |c| {
        if (c < 0x20 or c > 0x7e) return false;
    }
    return true;
}

fn classifyIntArg(comptime FT: type) ?PackedSpec {
    const ti = @typeInfo(FT);
    if (ti != .int or ti.int.bits == 0 or ti.int.bits > 64) return null;
    if (ti.int.signedness == .signed) {
        return .{ .op = op_i64, .kind = .i64_val, .words = 1 };
    }
    return .{ .op = op_u64, .kind = .u64_val, .words = 1 };
}

fn classifySpec(comptime spec: []const u8, comptime FT: type) ?PackedSpec {
    if (spec.len == 0) {
        if (FT == bool) return .{ .op = op_bool, .kind = .bool_val, .words = 1 };
        return classifyIntArg(FT);
    }
    if (spec.len != 1) return null;
    return switch (spec[0]) {
        's' => if (isSliceOrPtrToByteArray(FT)) .{ .op = op_str, .kind = .str, .words = 2 } else null,
        't' => switch (@typeInfo(FT)) {
            .@"enum" => .{ .op = op_str, .kind = .enum_tag, .words = 2 },
            .@"union" => |u| if (u.tag_type != null) .{ .op = op_str, .kind = .enum_tag, .words = 2 } else null,
            .error_set => .{ .op = op_err, .kind = .error_name, .words = 1 },
            else => null,
        },
        'd' => classifyIntArg(FT),
        'x' => blk: {
            const ti = @typeInfo(FT);
            if (ti != .int or ti.int.signedness != .unsigned or ti.int.bits == 0 or ti.int.bits > 64) break :blk null;
            break :blk .{ .op = op_hex, .kind = .u64_val, .words = 1 };
        },
        else => null,
    };
}

fn ParsedFormatBody(comptime max_len: usize) type {
    return struct {
        raw: [max_len]u8,
        raw_len: usize,
        kinds: [max_packed_args]ArgKind,
        arg_count: usize,
        word_count: usize,
    };
}

fn parseFormatBody(comptime fmt: []const u8, comptime field_types: []const type) ?ParsedFormatBody(fmt.len) {
    var res: ParsedFormatBody(fmt.len) = .{
        .raw = undefined,
        .raw_len = 0,
        .kinds = undefined,
        .arg_count = 0,
        .word_count = 0,
    };
    var i: usize = 0;
    while (i < fmt.len) {
        const c = fmt[i];
        if (c == '{') {
            if (i + 1 < fmt.len and fmt[i + 1] == '{') {
                res.raw[res.raw_len] = '{';
                res.raw_len += 1;
                i += 2;
                continue;
            }
            const close = std.mem.findScalarPos(u8, fmt, i + 1, '}') orelse return null;
            if (res.arg_count >= field_types.len) return null;
            const packed_spec = classifySpec(fmt[i + 1 .. close], field_types[res.arg_count]) orelse return null;
            res.raw[res.raw_len] = packed_spec.op;
            res.raw_len += 1;
            res.kinds[res.arg_count] = packed_spec.kind;
            res.word_count += packed_spec.words;
            res.arg_count += 1;
            i = close + 1;
            continue;
        }
        if (c == '}') {
            if (i + 1 >= fmt.len or fmt[i + 1] != '}') return null;
            res.raw[res.raw_len] = '}';
            res.raw_len += 1;
            i += 2;
            continue;
        }
        if (c < 0x20 or c > 0x7e) return null;
        res.raw[res.raw_len] = c;
        res.raw_len += 1;
        i += 1;
    }
    if (res.arg_count != field_types.len) return null;
    return res;
}

fn writeScopeHeader(out: []u8, comptime scope: []const u8, comptime scope_id: ?u8) usize {
    if (scope_id) |id| {
        out[0] = id;
        return 1;
    }
    out[0] = scope_inline_marker;
    @memcpy(out[1 .. 1 + scope.len], scope);
    out[1 + scope.len] = op_scope_sep;
    return 1 + scope.len + 1;
}

fn matchPhraseAt(comptime raw: []const u8, pos: usize) ?struct { code: u8, len: usize } {
    if (pos + 1 >= raw.len) return null;
    const second = raw[pos + 1];
    const bucket = phrase_buckets[raw[pos]];
    for (bucket[0]..bucket[1]) |idx| {
        const start = phrase_offsets[idx];
        const plen = phrase_offsets[idx + 1] - start;
        if (pos + plen > raw.len or phrase_blob[start + 1] != second) continue;
        if (std.mem.eql(u8, raw[pos + 2 .. pos + plen], phrase_blob[start + 2 .. start + plen])) {
            return .{ .code = phraseCodeForIdx(idx), .len = plen };
        }
    }
    return null;
}

fn compilePackedTemplate(comptime scope: []const u8, comptime event: ?[]const u8, comptime fmt: []const u8, comptime Args: type) ?CompiledTemplate {
    @setEvalBranchQuota(500_000);
    const info = @typeInfo(Args).@"struct";
    if (!info.is_tuple or info.field_types.len > max_packed_args) return null;
    if (!isPrintableAscii(scope)) return null;
    if (event) |ev| {
        if (!isPrintableAscii(ev)) return null;
    }

    const parsed = parseFormatBody(fmt, info.field_types) orelse return null;
    const raw_slice = parsed.raw[0..parsed.raw_len];
    const scope_id = findScopeId(scope);
    const scope_hdr_len: usize = if (scope_id != null) 1 else 1 + scope.len + 1;
    const ev_hdr_len: usize = if (event) |ev| ev.len + 1 else 0;

    var out: [scope_hdr_len + ev_hdr_len + parsed.raw_len]u8 = undefined;
    var out_len: usize = writeScopeHeader(&out, scope, scope_id);
    if (event) |ev| {
        @memcpy(out[out_len .. out_len + ev.len], ev);
        out_len += ev.len;
        out[out_len] = op_event_sep;
        out_len += 1;
    }

    var pos: usize = 0;
    while (pos < parsed.raw_len) {
        if (matchPhraseAt(raw_slice, pos)) |m| {
            out[out_len] = m.code;
            out_len += 1;
            pos += m.len;
        } else {
            out[out_len] = raw_slice[pos];
            out_len += 1;
            pos += 1;
        }
    }

    const final_len = out_len;
    const final_const: [final_len:0]u8 = blk: {
        var arr: [final_len:0]u8 = undefined;
        @memcpy(arr[0..final_len], out[0..final_len]);
        arr[final_len] = 0;
        break :blk arr;
    };
    verifyPackedTemplate(final_const[0..final_len], scope, event, raw_slice);
    const static = struct {
        const bytes: [final_len:0]u8 = final_const;
    };
    return .{
        .tmpl = &static.bytes,
        .word_count = parsed.word_count,
        .arg_count = parsed.arg_count,
        .kinds = parsed.kinds,
    };
}

fn verifyPackedTemplate(
    comptime tmpl: []const u8,
    comptime expected_scope: []const u8,
    comptime expected_event: ?[]const u8,
    comptime expected_raw: []const u8,
) void {
    for (tmpl) |b| {
        if (b == 0) @compileError("debug_trace: packed template contains interior NUL byte");
    }

    var offset: usize = 0;
    const got_scope: []const u8 = if (tmpl[0] == scope_inline_marker) blk: {
        var sep: usize = 1;
        while (sep < tmpl.len and tmpl[sep] != op_scope_sep) : (sep += 1) {}
        if (sep >= tmpl.len) @compileError("debug_trace: missing inline scope separator");
        offset = sep + 1;
        break :blk tmpl[1..sep];
    } else blk: {
        offset = 1;
        break :blk lookupScope(tmpl[0]);
    };
    if (!std.mem.eql(u8, got_scope, expected_scope)) {
        @compileError("debug_trace: scope round-trip mismatch");
    }

    if (expected_event) |ev| {
        var sep: usize = offset;
        while (sep < tmpl.len and tmpl[sep] != op_event_sep) : (sep += 1) {}
        if (sep >= tmpl.len) @compileError("debug_trace: missing event separator");
        if (!std.mem.eql(u8, tmpl[offset..sep], ev)) {
            @compileError("debug_trace: event round-trip mismatch");
        }
        offset = sep + 1;
    }

    var raw_pos: usize = 0;
    for (tmpl[offset..]) |c| {
        if (phraseIdxForCode(c)) |idx| {
            const phrase = phrase_blob[phrase_offsets[idx]..phrase_offsets[idx + 1]];
            if (raw_pos + phrase.len > expected_raw.len) {
                @compileError("debug_trace: compressed phrase round-trip mismatch");
            }
            for (phrase, 0..) |pb, k| {
                if (expected_raw[raw_pos + k] != pb) {
                    @compileError("debug_trace: compressed phrase round-trip mismatch");
                }
            }
            raw_pos += phrase.len;
        } else {
            if (raw_pos >= expected_raw.len or expected_raw[raw_pos] != c) {
                @compileError("debug_trace: literal/opcode round-trip mismatch");
            }
            raw_pos += 1;
        }
    }
    if (raw_pos != expected_raw.len) {
        @compileError("debug_trace: decoded template length mismatch");
    }
}

inline fn packWords(comptime t: CompiledTemplate, args: anytype) [t.word_count]u64 {
    var words: [t.word_count]u64 = undefined;
    comptime var wi: usize = 0;
    inline for (0..t.arg_count) |i| {
        const val = args[i];
        switch (t.kinds[i]) {
            .str => {
                const s: []const u8 = val;
                words[wi] = @intFromPtr(s.ptr);
                words[wi + 1] = s.len;
                wi += 2;
            },
            .enum_tag => {
                const s: []const u8 = @tagName(val);
                words[wi] = @intFromPtr(s.ptr);
                words[wi + 1] = s.len;
                wi += 2;
            },
            .error_name => {
                words[wi] = @intFromError(val);
                wi += 1;
            },
            .u64_val => {
                words[wi] = @intCast(val);
                wi += 1;
            },
            .i64_val => {
                words[wi] = @bitCast(@as(i64, @intCast(val)));
                wi += 1;
            },
            .bool_val => {
                words[wi] = @intFromBool(val);
                wi += 1;
            },
        }
    }
    return words;
}

pub fn logf(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    if (comptime compilePackedTemplate(scope, null, fmt, @TypeOf(args))) |t| {
        const words = packWords(t, args);
        switch (t.word_count) {
            0 => emitPackedLog0(t.tmpl),
            1 => emitPackedLog1(t.tmpl, words[0]),
            2 => emitPackedLog2(t.tmpl, words[0], words[1]),
            3 => emitPackedLog3(t.tmpl, words[0], words[1], words[2]),
            4 => emitPackedLog4(t.tmpl, words[0], words[1], words[2], words[3]),
            5 => emitPackedLog5(t.tmpl, words[0], words[1], words[2], words[3], words[4]),
            6 => emitPackedLog6(t.tmpl, words[0], words[1], words[2], words[3], words[4], words[5]),
            7 => emitPackedLog7(t.tmpl, words[0], words[1], words[2], words[3], words[4], words[5], words[6]),
            else => emitPackedLogN(t.tmpl, &words),
        }
        return;
    }
    logfDynamic(scope, fmt, args);
}

pub fn logfDynamic(scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    var line: TraceLine = undefined;
    if (!line.begin(scope)) return;
    line.print(fmt, args);
    line.end();
}

pub fn eventf(comptime scope: []const u8, comptime event: []const u8, ctx: TraceContext, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    if (comptime compilePackedTemplate(scope, event, fmt, @TypeOf(args))) |t| {
        const words = packWords(t, args);
        switch (t.word_count) {
            0 => emitPackedEvent0(&ctx, t.tmpl),
            1 => emitPackedEvent1(&ctx, t.tmpl, words[0]),
            2 => emitPackedEvent2(&ctx, t.tmpl, words[0], words[1]),
            3 => emitPackedEvent3(&ctx, t.tmpl, words[0], words[1], words[2]),
            4 => emitPackedEvent4(&ctx, t.tmpl, words[0], words[1], words[2], words[3]),
            5 => emitPackedEvent5(&ctx, t.tmpl, words[0], words[1], words[2], words[3], words[4]),
            6 => emitPackedEvent6(&ctx, t.tmpl, words[0], words[1], words[2], words[3], words[4], words[5]),
            else => emitPackedEventN(&ctx, t.tmpl, &words),
        }
        return;
    }
    eventfDynamic(scope, event, ctx, fmt, args);
}

pub fn eventfDynamic(scope: []const u8, event: []const u8, ctx: TraceContext, comptime fmt: []const u8, args: anytype) void {
    if (comptime !trace_compiled_in) return;
    var line: TraceLine = undefined;
    if (!line.beginEvent(scope, event, ctx, fmt.len != 0)) return;
    if (fmt.len != 0) line.print(fmt, args);
    line.end();
}

noinline fn emitPackedLog0(tmpl: [*:0]const u8) void {
    if (!enabled_atomic.load(.acquire)) return;
    const empty: [0]u64 = .{};
    emitPackedLogWords(tmpl, &empty);
}

noinline fn emitPackedLog1(tmpl: [*:0]const u8, w0: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [1]u64{w0};
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog2(tmpl: [*:0]const u8, w0: u64, w1: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [2]u64{ w0, w1 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog3(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [3]u64{ w0, w1, w2 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog4(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [4]u64{ w0, w1, w2, w3 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog5(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [5]u64{ w0, w1, w2, w3, w4 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog6(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64, w5: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [6]u64{ w0, w1, w2, w3, w4, w5 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLog7(tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64, w5: u64, w6: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [7]u64{ w0, w1, w2, w3, w4, w5, w6 };
    emitPackedLogWords(tmpl, &w);
}

noinline fn emitPackedLogN(tmpl: [*:0]const u8, words: [*]const u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    emitPackedLogWords(tmpl, words);
}

noinline fn emitPackedLogWords(tmpl: [*:0]const u8, words: [*]const u64) void {
    const decoded = decodeScope(tmpl);
    var line: TraceLine = undefined;
    if (!line.begin(decoded.scope)) return;
    if (!line.failed) {
        writePackedTemplate(&line.out.writer, decoded.rest, words) catch {
            line.failed = true;
        };
    }
    line.end();
}

noinline fn emitPackedEvent0(ctx: *const TraceContext, tmpl: [*:0]const u8) void {
    if (!enabled_atomic.load(.acquire)) return;
    const empty: [0]u64 = .{};
    emitPackedEventWords(ctx.*, tmpl, &empty);
}

noinline fn emitPackedEvent1(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [1]u64{w0};
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent2(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [2]u64{ w0, w1 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent3(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [3]u64{ w0, w1, w2 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent4(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [4]u64{ w0, w1, w2, w3 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent5(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [5]u64{ w0, w1, w2, w3, w4 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEvent6(ctx: *const TraceContext, tmpl: [*:0]const u8, w0: u64, w1: u64, w2: u64, w3: u64, w4: u64, w5: u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    const w = [6]u64{ w0, w1, w2, w3, w4, w5 };
    emitPackedEventWords(ctx.*, tmpl, &w);
}

noinline fn emitPackedEventN(ctx: *const TraceContext, tmpl: [*:0]const u8, words: [*]const u64) void {
    if (!enabled_atomic.load(.acquire)) return;
    emitPackedEventWords(ctx.*, tmpl, words);
}

noinline fn emitPackedEventWords(ctx: TraceContext, tmpl: [*:0]const u8, words: [*]const u64) void {
    const decoded = decodeScope(tmpl);
    var sep: usize = 0;
    while (decoded.rest[sep] != 0 and decoded.rest[sep] != op_event_sep) : (sep += 1) {}
    const event = decoded.rest[0..sep];
    const fmt_tmpl = if (decoded.rest[sep] == op_event_sep) decoded.rest + sep + 1 else decoded.rest + sep;
    const has_message = fmt_tmpl[0] != 0;
    var line: TraceLine = undefined;
    if (!line.beginEvent(decoded.scope, event, ctx, has_message)) return;
    if (has_message and !line.failed) {
        writePackedTemplate(&line.out.writer, fmt_tmpl, words) catch {
            line.failed = true;
        };
    }
    line.end();
}

var test_deferred_error_name_calls = std.atomic.Value(usize).init(0);

fn errorNameFromWord(word: u64) []const u8 {
    if (comptime @import("builtin").is_test) {
        _ = test_deferred_error_name_calls.fetchAdd(1, .monotonic);
    }
    const ErrorInt = @TypeOf(@intFromError(error.OutOfMemory));
    return @errorName(@errorFromInt(@as(ErrorInt, @intCast(word))));
}

fn writeTemplateAtom(writer: *std.Io.Writer, c: u8, words: [*]const u64, wi: *usize) !void {
    switch (c) {
        op_str => {
            const raw_ptr: usize = @intCast(words[wi.*]);
            const len: usize = @intCast(words[wi.* + 1]);
            wi.* += 2;
            if (len != 0) {
                const ptr: [*]const u8 = @ptrFromInt(raw_ptr);
                try writer.writeAll(ptr[0..len]);
            }
        },
        op_err => {
            try writer.writeAll(errorNameFromWord(words[wi.*]));
            wi.* += 1;
        },
        op_u64 => {
            try writer.print("{d}", .{words[wi.*]});
            wi.* += 1;
        },
        op_i64 => {
            const v: i64 = @bitCast(words[wi.*]);
            try writer.print("{d}", .{v});
            wi.* += 1;
        },
        op_hex => {
            try writer.print("{x}", .{words[wi.*]});
            wi.* += 1;
        },
        op_bool => {
            try writer.writeAll(if (words[wi.*] != 0) "true" else "false");
            wi.* += 1;
        },
        else => try writer.writeByte(c),
    }
}

fn writePackedTemplate(writer: *std.Io.Writer, tmpl: [*:0]const u8, words: [*]const u64) !void {
    var wi: usize = 0;
    var i: usize = 0;
    while (tmpl[i] != 0) : (i += 1) {
        const c = tmpl[i];
        if (phraseIdxForCode(c)) |idx| {
            const phrase = phrase_blob[phrase_offsets[idx]..phrase_offsets[idx + 1]];
            for (phrase) |p| try writeTemplateAtom(writer, p, words, &wi);
        } else {
            try writeTemplateAtom(writer, c, words, &wi);
        }
    }
}

const TraceLine = struct {
    out: std.Io.Writer.Allocating,
    failed: bool,

    noinline fn begin(line: *TraceLine, scope: []const u8) bool {
        if (!isScopeEnabled(scope)) return false;
        line.* = .{ .out = .init(std.heap.c_allocator), .failed = false };
        line.out.writer.print("{d} [{s}] ", .{ io_mod.milliTimestamp(), scope }) catch {
            line.failed = true;
        };
        return true;
    }

    noinline fn beginEvent(line: *TraceLine, scope: []const u8, event: []const u8, ctx: TraceContext, has_message: bool) bool {
        if (!line.begin(scope)) return false;
        if (line.failed) return true;
        line.appendEventHead(event, ctx, has_message) catch {
            line.failed = true;
        };
        return true;
    }

    fn appendEventHead(line: *TraceLine, event: []const u8, ctx: TraceContext, has_message: bool) !void {
        try line.out.writer.print("event={s}", .{event});
        if (ctx.turn_id != 0) try line.out.writer.print(" turn_id={d}", .{ctx.turn_id});
        if (ctx.step_id != 0) try line.out.writer.print(" step_id={d}", .{ctx.step_id});
        if (ctx.subagent_id != 0) try line.out.writer.print(" subagent_id={d}", .{ctx.subagent_id});
        if (has_message) try line.out.writer.writeByte(' ');
    }

    fn print(line: *TraceLine, comptime fmt: []const u8, args: anytype) void {
        if (line.failed) return;
        line.out.writer.print(fmt, args) catch {
            line.failed = true;
        };
    }

    noinline fn end(line: *TraceLine) void {
        defer line.out.deinit();
        if (line.failed) return;
        var safe: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        defer safe.deinit();
        writeTerminalSafeTraceLine(&safe.writer, line.out.written()) catch return;
        safe.writer.writeByte('\n') catch return;
        writeLine(safe.written());
    }
};

fn writeTerminalSafeTraceLine(writer: *std.Io.Writer, raw: []const u8) !void {
    const marker = "...";
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        const byte = raw[index];
        const encoded_len: usize = if (byte >= 0x20 and byte <= 0x7e) 1 else 4;
        if (writer.buffered().len + encoded_len + marker.len > max_trace_line_bytes) {
            try writer.writeAll(marker);
            return;
        }
        if (encoded_len == 1) {
            try writer.writeByte(byte);
        } else {
            try writer.print("\\x{x:0>2}", .{byte});
        }
    }
}

pub fn preview(text: []const u8, max_len: usize) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line_end = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
    const first_line = std.mem.trimEnd(u8, trimmed[0..line_end], "\r");
    if (first_line.len <= max_len) return first_line;
    return first_line[0..max_len];
}

pub fn terminalPreview(buf: []u8, text: []const u8) []const u8 {
    if (buf.len == 0) return buf[0..0];

    const first_line = preview(text, 512);
    var in_idx: usize = 0;
    var out_idx: usize = 0;
    while (in_idx < first_line.len and out_idx < buf.len) {
        const byte = first_line[in_idx];
        if (byte == 0x1b) {
            in_idx = skipTerminalEscape(first_line, in_idx);
            continue;
        }

        buf[out_idx] = if (byte == '\r' or byte == '\n' or byte == '\t')
            ' '
        else if (byte < 0x20 or byte == 0x7f)
            '?'
        else
            byte;
        out_idx += 1;
        in_idx += 1;
    }
    return buf[0..out_idx];
}

fn skipTerminalEscape(text: []const u8, start: usize) usize {
    if (start + 1 >= text.len) return start + 1;

    const introducer = text[start + 1];
    if (introducer == '[') {
        var i = start + 2;
        while (i < text.len) : (i += 1) {
            const byte = text[i];
            if (byte >= 0x40 and byte <= 0x7e) return i + 1;
        }
        return text.len;
    }

    if (introducer == ']') {
        var i = start + 2;
        while (i < text.len) : (i += 1) {
            if (text[i] == 0x07) return i + 1;
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
        }
        return text.len;
    }

    return if (introducer < 0x80) start + 2 else start + 1;
}

pub fn keylessJsonPreview(alloc: Allocator, text: []const u8) ![]u8 {
    if (text.len == 0) return alloc.dupe(u8, "<empty>");

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        return alloc.print("<invalid-json bytes={d}>", .{text.len});
    };
    defer parsed.deinit();

    return keylessJsonValuePreview(alloc, parsed.value);
}

pub fn keylessJsonValuePreview(alloc: Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writeRedactedJsonValuePreview(&out.writer, value, 0);
    return out.toOwnedSlice();
}

fn writeRedactedJsonValuePreview(
    writer: anytype,
    value: std.json.Value,
    depth: usize,
) !void {
    switch (value) {
        .object => |object| {
            if (depth >= 2) {
                try writer.print("<object_fields={d}>", .{object.count()});
                return;
            }

            try writer.print("<object_fields={d}", .{object.count()});
            if (object.count() > 0) {
                try writer.writeAll(" values=[");
                var it = object.iterator();
                var written: usize = 0;
                while (it.next()) |entry| {
                    if (written > 0) try writer.writeByte(',');
                    if (written >= 6) {
                        try writer.writeAll("...");
                        break;
                    }
                    try writeRedactedJsonValuePreview(writer, entry.value_ptr.*, depth + 1);
                    written += 1;
                }
                try writer.writeByte(']');
            }
            try writer.writeByte('>');
        },
        .array => |array| try writer.print("<array_len={d}>", .{array.items.len}),
        .string => |string| try writer.print("<string_bytes={d}>", .{string.len}),
        .integer, .float, .number_string => try writer.writeAll("<number>"),
        .bool => try writer.writeAll("<bool>"),
        .null => try writer.writeAll("<null>"),
    }
}

pub fn resetForTest() void {
    shutdown();
    next_turn_id.store(1, .seq_cst);
    next_step_id.store(1, .seq_cst);
    next_subagent_id.store(1, .seq_cst);
}

pub fn configureForTest(alloc: Allocator, path: []const u8) !void {
    const owned = try alloc.dupe(u8, path);
    defer alloc.free(owned);
    try configure(.{ .file_path = owned });
}

pub fn configureForTestWithScopes(alloc: Allocator, path: []const u8, scope_filter: []const u8) !void {
    const owned = try alloc.dupe(u8, path);
    defer alloc.free(owned);
    try configure(.{ .file_path = owned, .scope_filter = scope_filter });
}

pub fn configure(options: Options) !void {
    if (comptime !trace_compiled_in) return;
    const zio = io_mod.getIo();
    var refused: ?anyerror = null;
    {
        state_mutex.lockUncancelable(zio);
        defer state_mutex.unlock(zio);

        if (state.configured) return;
        state.configured = true;
        state.stderr_enabled = options.stderr_enabled;

        if (options.file_path) |path| {
            if (prepareTraceFile(zio, path)) |_| {
                state.file_path = std.heap.c_allocator.dupe(u8, path) catch null;
            } else |err| {
                refused = err;
            }
        }
        if (options.scope_filter) |filter| {
            const trimmed = std.mem.trim(u8, filter, " \t\r\n");
            if (trimmed.len > 0) state.scope_filter = try std.heap.c_allocator.dupe(u8, trimmed);
        }

        state.enabled = state.stderr_enabled or state.file_path != null;
        enabled_atomic.store(state.enabled, .release);
    }
    if (refused) |err| logf("core", "trace log file refused err={s}", .{@errorName(err)});
}

fn prepareTraceFile(zio: std.Io, path: []const u8) !void {
    try ensureParentDir(path);
    var file = try io_mod.openRegularFileForAppendAbsolute(path, .follow);
    defer file.close(zio);
    rotateIfTooLargeFile(zio, file, default_log_max_bytes);
}

fn rotateIfTooLargeFile(zio: std.Io, file: std.Io.File, max_bytes: u64) void {
    const stat = file.stat(zio) catch return;
    if (stat.size <= max_bytes) return;
    file.setLength(zio, 0) catch {};
}

pub fn isScopeEnabled(scope: []const u8) bool {
    if (comptime !trace_compiled_in) return false;
    if (!enabled_atomic.load(.acquire)) return false;
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);
    if (!state.enabled) return false;
    const filter = state.scope_filter orelse return true;
    return scopeFilterAllows(filter, scope);
}

fn writeLine(line: []const u8) void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (!state.enabled) return;

    if (state.stderr_enabled) {
        std.debug.print("{s}", .{line});
    }
    if (state.file_path) |path| {
        appendLineToFile(zio, path, line);
    }
}

fn appendLineToFile(zio: std.Io, path: []const u8, line: []const u8) void {
    const before = zio.swapCancelProtection(.blocked);
    defer _ = zio.swapCancelProtection(before);
    var file = io_mod.openRegularFileForAppendAbsolute(path, .follow) catch return;
    defer file.close(zio);
    file.lock(zio, .exclusive) catch return;
    defer file.unlock(zio);
    _ = std.c.lseek(file.handle, 0, std.posix.SEEK.END);
    file.writeStreamingAll(zio, line) catch {};
}

fn loadOptionsFromEnv(alloc: Allocator, workspace_root: []const u8) !Options {
    const trace_log = loadOptionalEnv("FX_TRACE_LOG");
    const trace_flag = loadOptionalEnv("FX_TRACE");
    const trace_stderr = loadOptionalEnv("FX_TRACE_STDERR");
    const trace_scopes = loadOptionalEnv("FX_TRACE_SCOPES");
    const stderr_enabled = isTruthy(trace_stderr);

    if (trace_log) |raw_path| {
        const resolved = try resolveLogPath(alloc, workspace_root, raw_path);
        return .{ .file_path = resolved, .stderr_enabled = stderr_enabled, .scope_filter = trace_scopes };
    }

    if (isTruthy(trace_flag)) {
        return .{
            .file_path = try defaultLogPath(alloc),
            .stderr_enabled = stderr_enabled,
            .scope_filter = trace_scopes,
        };
    }

    return .{ .stderr_enabled = stderr_enabled, .scope_filter = trace_scopes };
}

fn loadOptionalEnv(name: []const u8) ?[]const u8 {
    return io_mod.getenv(name);
}

fn isTruthy(value: ?[]const u8) bool {
    const raw = value orelse return false;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn scopeFilterAllows(filter: []const u8, scope: []const u8) bool {
    var rest = filter;
    while (true) {
        const next_comma = std.mem.findScalar(u8, rest, ',');
        const raw_part = if (next_comma) |idx| rest[0..idx] else rest;
        const part = std.mem.trim(u8, raw_part, " \t\r\n");
        if (part.len > 0 and std.mem.eql(u8, part, scope)) return true;
        if (next_comma) |idx| {
            rest = rest[idx + 1 ..];
        } else {
            return false;
        }
    }
}

fn resolveLogPath(alloc: Allocator, workspace_root: []const u8, raw_path: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidTracePath;
    if (std.Io.Dir.path.isAbsolute(trimmed)) return alloc.dupe(u8, trimmed);
    return std.Io.Dir.path.join(alloc, &.{ workspace_root, trimmed });
}

fn defaultLogPath(alloc: Allocator) ![]u8 {
    if (io_mod.homeDir()) |home| {
        return defaultLogPathForHome(alloc, home);
    }
    return fallbackLogPathForMillis(alloc, io_mod.milliTimestamp());
}

fn defaultLogPathForHome(alloc: Allocator, home: []const u8) ![]u8 {
    return profile_paths.traceLogPath(alloc, home);
}

fn fallbackLogPathForMillis(alloc: Allocator, millis: i64) ![]u8 {
    return alloc.print("/tmp/fx-trace-{d}.log", .{millis});
}

fn ensureParentDir(path: []const u8) !void {
    const parent = std.Io.Dir.path.dirname(path) orelse return;
    try io_mod.makeDirRecursive(parent);
}

const ParentDirRacer = struct {
    path: []const u8,
    go: *const std.atomic.Value(bool),
    err: ?anyerror = null,

    fn run(self: *ParentDirRacer) void {
        while (!self.go.load(.acquire)) std.atomic.spinLoopHint();
        ensureParentDir(self.path) catch |err| {
            self.err = err;
        };
    }
};
