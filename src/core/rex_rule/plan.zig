const std = @import("std");

pub const max_init_bytes: usize = 1024 * 1024;
pub const require_line = "require(\"fx\") -- fx resume rule; turn it off with the rex_resume_rule setting";
pub const fx_lua_first_line = "-- Written by fx. fx owns this file and its Rex resume rule.";

pub const InitState = enum { missing, plain, not_plain, read_only, too_big, not_text };
pub const FxLuaState = enum { missing, ours, foreign, not_plain };
pub const RecordState = enum { none, trusted, no_rule, other };
pub const LineState = enum { absent, ours, foreign };

pub const Observation = struct {
    setting_on: bool,
    added_before: bool,
    record: RecordState,
    init: InitState,
    line: LineState,
    mentions_fx_rule: bool,
    fx_lua: FxLuaState,
    check_ok: bool,
};

pub const Skip = enum {
    setting_off,
    trusted,
    record_not_no_rule,
    init_not_plain,
    init_read_only,
    init_too_big,
    init_not_text,
    config_broken,
    user_rule,
    foreign_line,
    foreign_fx_lua,
    user_removed,
};

pub const Step = union(enum) { skip: Skip, add, remove };

const fx_rule_key = "resume.trust.fx";
const fx_path_rule_key = "resume.trust.fx_path";
const fx_program = "fx";
const fx_lua_second_line = "-- Turn it off with the rex_resume_rule setting in fx's settings.json.\n";
const newline_lf = "\n";
const newline_crlf = "\r\n";

const foreign_prefixes = [_][]const u8{
    "require(\"fx\")",
    "require('fx')",
    "require \"fx\"",
    "require 'fx'",
    "require\"fx\"",
    "require'fx'",
};

pub fn decide(obs: Observation) Step {
    if (!obs.setting_on) {
        if (obs.line == .ours and obs.init == .plain) return .remove;
        return .{ .skip = .setting_off };
    }
    if (obs.record == .trusted) return .{ .skip = .trusted };
    if (obs.record != .no_rule) return .{ .skip = .record_not_no_rule };
    if (initSkip(obs.init)) |skip| return .{ .skip = skip };
    if (!obs.check_ok) return .{ .skip = .config_broken };
    if (obs.mentions_fx_rule) return .{ .skip = .user_rule };
    if (obs.line == .foreign) return .{ .skip = .foreign_line };
    if (obs.fx_lua == .foreign or obs.fx_lua == .not_plain) return .{ .skip = .foreign_fx_lua };
    if (obs.added_before and obs.line == .absent) return .{ .skip = .user_removed };
    return .add;
}

fn initSkip(init: InitState) ?Skip {
    return switch (init) {
        .missing, .plain => null,
        .not_plain => .init_not_plain,
        .read_only => .init_read_only,
        .too_big => .init_too_big,
        .not_text => .init_not_text,
    };
}

pub fn scanLine(text: []const u8) LineState {
    var foreign = false;
    var start: usize = 0;
    while (true) {
        const end = lineEnd(text, start);
        const line = text[start..end];
        if (isOurLine(line)) return .ours;
        if (isForeignLine(line)) foreign = true;
        if (end == text.len) break;
        start = end + 1;
    }
    return if (foreign) .foreign else .absent;
}

pub fn mentionsFxRule(text: []const u8) bool {
    return std.mem.find(u8, text, fx_rule_key) != null;
}

pub fn isText(text: []const u8) bool {
    return std.unicode.utf8ValidateSlice(text) and std.mem.findScalar(u8, text, 0) == null;
}

pub fn addedLen(text: []const u8) usize {
    if (scanLine(text) == .ours) return text.len;
    return text.len + require_line.len + newlineFor(text).len;
}

pub fn addLine(text: []const u8, out: []u8) []const u8 {
    std.debug.assert(out.len >= addedLen(text));
    var at: usize = 0;
    put(out, &at, text);
    if (scanLine(text) == .ours) return out[0..at];
    if (endsWithNewline(text)) {
        put(out, &at, require_line);
        put(out, &at, newlineFor(text));
    } else {
        put(out, &at, newlineFor(text));
        put(out, &at, require_line);
    }
    return out[0..at];
}

pub fn removeLine(text: []const u8, out: []u8) []const u8 {
    std.debug.assert(out.len >= text.len);
    var at: usize = 0;
    if (ourLineCut(text)) |cut| {
        put(out, &at, text[0..cut.start]);
        put(out, &at, text[cut.end..]);
    } else {
        put(out, &at, text);
    }
    return out[0..at];
}

pub fn isOurFxLua(text: []const u8) bool {
    return std.mem.eql(u8, withoutCr(text[0..lineEnd(text, 0)]), fx_lua_first_line);
}

pub fn fxLua(out: []u8, exe_path: ?[]const u8, sessions_dir: []const u8) ?[]const u8 {
    var sink: Sink = .{ .out = out };
    writeFxLua(&sink, exe_path, sessions_dir) catch return null;
    return out[0..sink.len];
}

const SinkError = error{NoSpace};

const Sink = struct {
    out: []u8,
    len: usize = 0,

    fn bytes(self: *Sink, text: []const u8) SinkError!void {
        if (text.len > self.out.len - self.len) return error.NoSpace;
        @memcpy(self.out[self.len..][0..text.len], text);
        self.len += text.len;
    }
};

fn writeFxLua(sink: *Sink, exe_path: ?[]const u8, sessions_dir: []const u8) SinkError!void {
    try sink.bytes(fx_lua_first_line ++ "\n");
    try sink.bytes(fx_lua_second_line);
    try writeResumeRule(sink, fx_rule_key, fx_program, sessions_dir);
    const exe = exe_path orelse return;
    if (std.mem.eql(u8, exe, fx_program)) return;
    try writeResumeRule(sink, fx_path_rule_key, exe, sessions_dir);
}

fn writeResumeRule(sink: *Sink, key: []const u8, program: []const u8, sessions_dir: []const u8) SinkError!void {
    try sink.bytes("rex.set(");
    try writeLuaString(sink, key);
    try sink.bytes(", { command = { ");
    try writeLuaString(sink, program);
    try sink.bytes(", \"--resume\", rex.match.under(");
    try writeLuaString(sink, sessions_dir);
    try sink.bytes(") } })\n");
}

fn writeLuaString(sink: *Sink, text: []const u8) SinkError!void {
    try sink.bytes("\"");
    for (text) |byte| {
        if (isPlainLuaByte(byte)) {
            try sink.bytes(&[_]u8{byte});
        } else {
            try sink.bytes(&[_]u8{ '\\', '0' + byte / 100, '0' + (byte / 10) % 10, '0' + byte % 10 });
        }
    }
    try sink.bytes("\"");
}

fn isPlainLuaByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '.' or byte == '_' or byte == '-';
}

fn isOurLine(line: []const u8) bool {
    return std.mem.eql(u8, withoutCr(line), require_line);
}

fn isForeignLine(line: []const u8) bool {
    if (isOurLine(line)) return false;
    const trimmed = std.mem.trimStart(u8, line, " \t");
    for (foreign_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

fn withoutCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

fn lineEnd(text: []const u8, start: usize) usize {
    return std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
}

fn newlineFor(text: []const u8) []const u8 {
    const first = std.mem.findScalar(u8, text, '\n') orelse return newline_lf;
    if (first >= 1 and text[first - 1] == '\r') return newline_crlf;
    return newline_lf;
}

fn endsWithNewline(text: []const u8) bool {
    return text.len == 0 or text[text.len - 1] == '\n';
}

fn put(out: []u8, at: *usize, bytes: []const u8) void {
    @memcpy(out[at.*..][0..bytes.len], bytes);
    at.* += bytes.len;
}

const Cut = struct {
    start: usize,
    end: usize,
};

fn ourLineCut(text: []const u8) ?Cut {
    var start: usize = 0;
    while (true) {
        const end = lineEnd(text, start);
        if (isOurLine(text[start..end])) return cutOf(text, start, end);
        if (end == text.len) return null;
        start = end + 1;
    }
}

fn cutOf(text: []const u8, start: usize, end: usize) Cut {
    if (end < text.len) return .{ .start = start, .end = end + 1 };
    if (start == 0) return .{ .start = 0, .end = end };
    return .{ .start = separatorStart(text, start - 1), .end = end };
}

fn separatorStart(text: []const u8, newline_at: usize) usize {
    if (newline_at >= 1 and text[newline_at - 1] == '\r' and
        std.mem.eql(u8, newlineFor(text[0 .. newline_at - 1]), newline_crlf))
    {
        return newline_at - 1;
    }
    return newline_at;
}
