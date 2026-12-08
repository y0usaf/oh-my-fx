const std = @import("std");

pub const token_env_name = "OSC7577_TOKEN";

pub const max_sequence_bytes: usize = 2048;
const max_argv_elements: usize = 64;
const min_token_bytes = 22;
const max_token_bytes = 64;
const max_session_id_bytes: usize = 128;
const max_program_name_bytes: usize = 255;

const prefix = "\x1b]7577;";
const terminator = "\x1b\\";
const mac_field = ":mac=";
const resume_argument = "--resume";
const max_decimal_bytes: usize = 20;
const last_c0_control: u21 = 0x1f;
const delete_codepoint: u21 = 0x7f;
const first_c1_control: u21 = 0x80;
const last_c1_control: u21 = 0x9f;

const base64 = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
const Sha256 = std.crypto.hash.sha2.Sha256;
const token_entry_prefix = token_env_name ++ "=";

var process_token_buffer: [max_token_bytes]u8 = undefined;
var process_token_len: usize = 0;

var program_name_buffer: [max_program_name_bytes]u8 = undefined;
var program_name_len: usize = 0;

fn isValidToken(token: []const u8) bool {
    if (token.len < min_token_bytes or token.len > max_token_bytes) return false;
    for (token) |byte| {
        if (!isTokenByte(byte)) return false;
    }
    return true;
}

fn isTokenByte(byte: u8) bool {
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => true,
        else => false,
    };
}

pub fn takeToken(envp: [*:null]?[*:0]c_char) void {
    var read: usize = 0;
    var write: usize = 0;
    while (envp[read]) |item| : (read += 1) {
        const text = entryText(item);
        if (std.mem.startsWith(u8, text, token_entry_prefix)) {
            keepFirstValidToken(text[token_entry_prefix.len..]);
            continue;
        }
        envp[write] = item;
        write += 1;
    }
    envp[write] = null;
}

fn entryText(item: [*:0]c_char) []const u8 {
    return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(item)), 0);
}

fn keepFirstValidToken(value: []const u8) void {
    if (process_token_len != 0 or !isValidToken(value)) return;
    @memcpy(process_token_buffer[0..value.len], value);
    process_token_len = value.len;
}

pub fn keptToken() ?[]const u8 {
    if (process_token_len == 0) return null;
    return process_token_buffer[0..process_token_len];
}

pub fn rememberProgramName(argv0: [*:0]const c_char) void {
    const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(argv0)), 0);
    if (!isBareProgramName(name)) return;
    @memcpy(program_name_buffer[0..name.len], name);
    program_name_len = name.len;
}

fn isBareProgramName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_program_name_bytes) return false;
    if (name[0] == '-' or std.mem.findScalar(u8, name, '/') != null) return false;
    return isSafeText(name);
}

pub fn programName() ?[]const u8 {
    if (program_name_len == 0) return null;
    return program_name_buffer[0..program_name_len];
}

pub fn putToken(environ: *std.process.Environ.Map) !bool {
    const value = keptToken() orelse return false;
    try environ.put(token_env_name, value);
    return true;
}

pub const Command = struct {
    pid: u32,
    time_s: i64,
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
};

fn encodeReport(buffer: *[max_sequence_bytes]u8, command: Command, token: []const u8) ?[]const u8 {
    if (!isReportableCommand(command) or !isValidToken(token)) return null;
    var sink = newSequence(buffer);
    const fields_written = appendPidAndTime(&sink, command.pid, command.time_s) and
        appendArgv(&sink, command.argv) and
        appendCwd(&sink, command.cwd);
    if (!fields_written) return null;
    return finishSequence(&sink, token);
}

fn encodeClear(buffer: *[max_sequence_bytes]u8, pid: u32, time_s: i64, token: []const u8) ?[]const u8 {
    if (!isPidAndTimeValid(pid, time_s) or !isValidToken(token)) return null;
    var sink = newSequence(buffer);
    const fields_written = appendPidAndTime(&sink, pid, time_s) and sink.append(":clear=1");
    if (!fields_written) return null;
    return finishSequence(&sink, token);
}

pub const Reporter = struct {
    last_session_id: [max_session_id_bytes]u8 = undefined,
    last_session_len: ?usize = null,
    reported: bool = false,
    sequence: [max_sequence_bytes]u8 = undefined,

    pub const Process = struct {
        pid: u32,
        time_s: i64,
        executable: []const u8,
        cwd: []const u8,
    };

    pub fn update(self: *Reporter, token: []const u8, process: Process, session_id: ?[]const u8, resume_value: []const u8) ?[]const u8 {
        const id = session_id orelse return null;
        if (self.isLastSessionId(id)) return null;
        self.rememberSessionId(id);
        if (id.len <= max_session_id_bytes) {
            if (encodeResume(&self.sequence, process, resume_value, token)) |sequence| {
                self.reported = true;
                return sequence;
            }
        }
        return self.clear(token, process.pid, process.time_s);
    }

    pub fn resumeValueFits(token: []const u8, process: Process, resume_value: []const u8) bool {
        var buffer: [max_sequence_bytes]u8 = undefined;
        return encodeResume(&buffer, process, resume_value, token) != null;
    }

    pub fn clear(self: *Reporter, token: []const u8, pid: u32, time_s: i64) ?[]const u8 {
        if (!self.reported) return null;
        self.reported = false;
        return encodeClear(&self.sequence, pid, time_s, token);
    }

    pub fn changed(self: *const Reporter, session_id: []const u8) bool {
        return !self.isLastSessionId(session_id);
    }

    fn isLastSessionId(self: *const Reporter, id: []const u8) bool {
        const last_len = self.last_session_len orelse return false;
        if (id.len > max_session_id_bytes or id.len != last_len) return false;
        return std.mem.eql(u8, self.last_session_id[0..last_len], id);
    }

    fn rememberSessionId(self: *Reporter, id: []const u8) void {
        self.last_session_len = id.len;
        if (id.len <= max_session_id_bytes) {
            @memcpy(self.last_session_id[0..id.len], id);
        }
    }
};

fn encodeResume(buffer: *[max_sequence_bytes]u8, process: Reporter.Process, resume_value: []const u8, token: []const u8) ?[]const u8 {
    const argv = [_][]const u8{ process.executable, resume_argument, resume_value };
    const command = Command{
        .pid = process.pid,
        .time_s = process.time_s,
        .argv = &argv,
        .cwd = process.cwd,
    };
    return encodeReport(buffer, command, token);
}

fn isReportableCommand(command: Command) bool {
    return isPidAndTimeValid(command.pid, command.time_s) and
        isValidArgv(command.argv) and
        isValidCwd(command.cwd);
}

fn isPidAndTimeValid(pid: u32, time_s: i64) bool {
    return pid != 0 and time_s > 0;
}

fn isValidArgv(argv: []const []const u8) bool {
    if (argv.len == 0 or argv.len > max_argv_elements) return false;
    if (!isValidFirstElement(argv[0])) return false;
    for (argv) |element| {
        if (!isSafeText(element)) return false;
    }
    return true;
}

fn isValidFirstElement(name: []const u8) bool {
    if (isAbsolutePath(name)) return true;
    return name.len > 0 and name[0] != '-' and std.mem.findScalar(u8, name, '/') == null;
}

fn isValidCwd(cwd: ?[]const u8) bool {
    const path = cwd orelse return true;
    return isAbsolutePath(path) and isSafeText(path);
}

fn isAbsolutePath(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
}

fn isSafeText(text: []const u8) bool {
    var view = std.unicode.Utf8View.init(text) catch return false;
    var codepoints = view.iterator();
    while (codepoints.nextCodepoint()) |codepoint| {
        if (isControlCodepoint(codepoint)) return false;
    }
    return true;
}

fn isControlCodepoint(codepoint: u21) bool {
    return codepoint <= last_c0_control or
        codepoint == delete_codepoint or
        (codepoint >= first_c1_control and codepoint <= last_c1_control);
}

const Sink = struct {
    buffer: *[max_sequence_bytes]u8,
    len: usize,

    fn reserve(self: *Sink, count: usize) ?[]u8 {
        if (count > max_sequence_bytes - self.len) return null;
        const start = self.len;
        self.len += count;
        return self.buffer[start..self.len];
    }

    fn append(self: *Sink, bytes: []const u8) bool {
        const dest = self.reserve(bytes.len) orelse return false;
        @memcpy(dest, bytes);
        return true;
    }

    fn appendInt(self: *Sink, value: anytype) bool {
        var digits: [max_decimal_bytes]u8 = undefined;
        const length = std.fmt.printInt(&digits, value, 10, .lower, .{});
        return self.append(digits[0..length]);
    }

    fn appendBase64(self: *Sink, bytes: []const u8) bool {
        const dest = self.reserve(base64.calcSize(bytes.len)) orelse return false;
        _ = base64.encode(dest, bytes);
        return true;
    }
};

fn newSequence(buffer: *[max_sequence_bytes]u8) Sink {
    @memcpy(buffer[0..prefix.len], prefix);
    return .{ .buffer = buffer, .len = prefix.len };
}

fn appendPidAndTime(sink: *Sink, pid: u32, time_s: i64) bool {
    return sink.append("pid=") and
        sink.appendInt(pid) and
        sink.append(":time=") and
        sink.appendInt(time_s);
}

fn appendArgv(sink: *Sink, argv: []const []const u8) bool {
    if (!sink.append(":argv=")) return false;
    for (argv, 0..) |element, index| {
        if (index > 0 and !sink.append(",")) return false;
        if (!sink.appendBase64(element)) return false;
    }
    return true;
}

fn appendCwd(sink: *Sink, cwd: ?[]const u8) bool {
    const path = cwd orelse return true;
    return sink.append(":cwd=") and sink.appendBase64(path);
}

fn finishSequence(sink: *Sink, token: []const u8) ?[]const u8 {
    const digest = tagDigest(sink.buffer[prefix.len..sink.len], token);
    const hex = std.fmt.bytesToHex(digest, .lower);
    const tail_written = sink.append(mac_field) and
        sink.append(&hex) and
        sink.append(terminator);
    if (!tail_written) return null;
    return sink.buffer[0..sink.len];
}

fn tagDigest(body: []const u8, token: []const u8) [Sha256.digest_length]u8 {
    var hasher = Sha256.init(.{});
    hasher.update(body);
    hasher.update(":");
    hasher.update(token);
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    return digest;
}
