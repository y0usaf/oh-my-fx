const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const compaction_activity = @import("../../core/output/compaction_activity.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");

pub const clear_sequence = prefix ++ "state=clear" ++ terminator;

const prefix = "\x1b]7501;";
const terminator = "\x1b\\";
const app_name = "fx";
const protocol_max_message_bytes = 2048;
const protocol_max_encoded_message_bytes = 2732;
const protocol_max_report_bytes = 4096;
const max_message_bytes = protocol_max_message_bytes;
const base64 = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
const max_report_bytes = prefix.len +
    "state=blocked:kind=permission:app=".len + app_name.len + ":msg=".len +
    base64.calcSize(max_message_bytes) + terminator.len;
pub const cut_marker = "...";
const protocol_max_title_bytes = 192;
const protocol_max_id_segment_bytes = 32;
const subagent_id_prefix = "subagent/";
const max_subagent_report_bytes = prefix.len +
    "state=blocked:kind=permission:id=".len + subagent_id_prefix.len + protocol_max_id_segment_bytes +
    ":app=".len + app_name.len + ":title=".len + base64.calcSize(protocol_max_title_bytes) +
    ":msg=".len + base64.calcSize(max_message_bytes) + terminator.len;

comptime {
    std.debug.assert(base64.calcSize(max_message_bytes) <= protocol_max_encoded_message_bytes);
    std.debug.assert(max_report_bytes <= protocol_max_report_bytes);
    std.debug.assert(max_subagent_report_bytes <= protocol_max_report_bytes);
}

const BlockedKind = enum { permission, question };

pub const Activity = union(enum) {
    blocked: struct { kind: BlockedKind, message: []const u8 },
    working,
    settled,
};

const Settled = enum { idle, done, @"error" };

pub const Reporter = struct {
    settled: Settled = .idle,
    settled_reported: bool = false,
    noted_compaction: ?compaction_activity.OperationId = null,
    last: [max_report_bytes]u8 = undefined,
    last_len: usize = 0,

    pub fn noteTurnStarted(self: *Reporter) void {
        self.settle(.idle);
    }

    pub fn noteTurnFinished(self: *Reporter, outcome: types.TurnPresentationOutcome) void {
        self.settle(switch (outcome) {
            .completed => .done,
            .failed => .@"error",
            .interrupted, .paused => .idle,
        });
    }

    pub fn noteFailure(self: *Reporter) void {
        self.settle(.@"error");
    }

    pub fn noteCompaction(self: *Reporter, snapshot: compaction_activity.Snapshot) void {
        const operation = snapshot.operation orelse return;
        if (operation.origin != .manual) return;
        const feedback = switch (operation.phase) {
            .terminal => |value| value,
            .preparing, .running, .stopping => return,
        };
        if (self.noted_compaction == operation.id) return;
        self.noted_compaction = operation.id;
        switch (feedback.outcome) {
            .succeeded => self.settle(.done),
            .failed => self.settle(.@"error"),
            .cancelled => self.settle(.idle),
            .no_op, .busy => {},
        }
    }

    pub fn invalidate(self: *Reporter) void {
        self.last_len = 0;
        if (self.settled_reported) self.settle(.idle);
    }

    pub fn update(self: *Reporter, activity: Activity) ?[]const u8 {
        var new_result = false;
        switch (activity) {
            .settled => {
                new_result = !self.settled_reported and self.settled != .idle;
                self.settled_reported = true;
            },
            .working, .blocked => if (self.settled_reported) self.settle(.idle),
        }
        var buffer: [max_report_bytes]u8 = undefined;
        const report = encode(&buffer, activity, self.settled) orelse {
            debug_trace.logf("program_status", "report dropped activity={s} reason=too_long", .{@tagName(activity)});
            return null;
        };
        if (!new_result and std.mem.eql(u8, self.last[0..self.last_len], report)) return null;
        @memcpy(self.last[0..report.len], report);
        self.last_len = report.len;
        return self.last[0..self.last_len];
    }

    fn settle(self: *Reporter, next: Settled) void {
        self.settled = next;
        self.settled_reported = false;
    }
};

pub const SubagentReportBuffer = [max_subagent_report_bytes]u8;

pub const max_subagent_records = 63;

pub const SubagentRecord = struct {
    last_hash: ?u64 = null,

    pub fn update(
        self: *SubagentRecord,
        buffer: *SubagentReportBuffer,
        id: []const u8,
        title: []const u8,
        activity: Activity,
    ) ?[]const u8 {
        if (activity == .settled) return self.clear(buffer, id);
        if (!validIdSegment(id)) return null;
        const working_key: ?u64 = if (activity == .working) std.hash.Wyhash.hash(working_report_seed, title) else null;
        if (working_key != null and self.last_hash == working_key) return null;
        var writer: std.Io.Writer = .fixed(buffer);
        writeRecord(&writer, activity, .idle, .{ .id = id, .title = title }) catch unreachable;
        const report = writer.buffered();
        const hash = working_key orelse std.hash.Wyhash.hash(0, report);
        if (self.last_hash == hash) return null;
        self.last_hash = hash;
        return report;
    }

    pub fn clear(self: *SubagentRecord, buffer: *SubagentReportBuffer, id: []const u8) ?[]const u8 {
        if (self.last_hash == null or !validIdSegment(id)) return null;
        self.last_hash = null;
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print(prefix ++ "state=clear:id=" ++ subagent_id_prefix ++ "{s}" ++ terminator, .{id}) catch unreachable;
        return writer.buffered();
    }

    pub fn invalidate(self: *SubagentRecord) void {
        self.last_hash = null;
    }
};

const working_report_seed = 1;

fn validIdSegment(id: []const u8) bool {
    if (id.len == 0 or id.len > protocol_max_id_segment_bytes) return false;
    for (id) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '+', '-' => {},
        else => return false,
    };
    return true;
}

pub fn questionMessage(projection: question_prompt.Projection, message: *MessageBuilder) []const u8 {
    const entry = projection.current_entry orelse return "";
    for (entry.options) |option| message.addChoice(option.label, option.is_freeform_slot);
    return message.finish(.{ .number = projection.current_index + 1, .count = projection.entry_count }, entry.question);
}

fn encode(buffer: *[max_report_bytes]u8, activity: Activity, settled: Settled) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writeReport(&writer, activity, settled) catch return null;
    return writer.buffered();
}

fn writeReport(w: *std.Io.Writer, activity: Activity, settled: Settled) std.Io.Writer.Error!void {
    return writeRecord(w, activity, settled, null);
}

const SubagentLabel = struct { id: []const u8, title: []const u8 };

fn writeRecord(w: *std.Io.Writer, activity: Activity, settled: Settled, subagent: ?SubagentLabel) std.Io.Writer.Error!void {
    try w.writeAll(prefix ++ "state=");
    switch (activity) {
        .blocked => |blocked| try w.print("blocked:kind={s}", .{@tagName(blocked.kind)}),
        .working => try w.writeAll("working"),
        .settled => try w.writeAll(@tagName(settled)),
    }
    if (subagent) |label| try w.print(":id=" ++ subagent_id_prefix ++ "{s}", .{label.id});
    try w.writeAll(":app=" ++ app_name);
    if (subagent) |label| {
        var title_buffer: [protocol_max_title_bytes]u8 = undefined;
        const title = oneLine(label.title, &title_buffer);
        if (title.len > 0) {
            var encoded: [base64.calcSize(protocol_max_title_bytes)]u8 = undefined;
            try w.writeAll(":title=");
            try w.writeAll(base64.encode(&encoded, title));
        }
    }
    if (activity == .blocked) {
        var message_buffer: [max_message_bytes]u8 = undefined;
        const message = oneLine(activity.blocked.message, &message_buffer);
        if (message.len > 0) {
            var encoded: [base64.calcSize(max_message_bytes)]u8 = undefined;
            try w.writeAll(":msg=");
            try w.writeAll(base64.encode(&encoded, message));
        }
    }
    try w.writeAll(terminator);
}

pub const Place = struct { number: usize, count: usize };

pub const max_choice_label_bytes = 160;

const free_text_marker = " (free text)";

pub const MessageBuilder = struct {
    choices: [max_message_bytes]u8 = undefined,
    choices_len: usize = 0,
    choice_count: usize = 0,
    choices_cut: bool = false,
    message: [max_message_bytes]u8 = undefined,

    pub fn addChoice(self: *MessageBuilder, label: []const u8, free_text: bool) void {
        if (self.choices_cut) return;
        self.choice_count += 1;
        var number_buffer: [32]u8 = undefined;
        const separator: []const u8 = if (self.choices_len > 0) " " else "";
        const number = std.mem.print(&number_buffer, "{s}[{d}] ", .{ separator, self.choice_count }) catch unreachable;
        var len = self.choices_len;
        if (appendBytes(&self.choices, &len, number)) {
            const label_room = @min(self.choices.len, len + max_choice_label_bytes);
            const cleaned = appendOneLine(self.choices[0..label_room], len, label);
            const label_cut = !cleaned.complete and label_room < self.choices.len;
            if (cleaned.complete or label_cut) {
                len = if (label_cut)
                    endWithMarker(self.choices[0..label_room], cleaned.len)
                else if (cleaned.len == len)
                    len - 1
                else
                    cleaned.len;
                if (!free_text or appendBytes(&self.choices, &len, free_text_marker)) {
                    self.choices_len = len;
                    return;
                }
            } else len = cleaned.len;
        }
        self.choices_cut = true;
        self.choices_len = endWithMarker(&self.choices, len);
    }

    pub fn finish(self: *MessageBuilder, place: ?Place, text: []const u8) []const u8 {
        var len: usize = 0;
        if (place) |at| {
            const head = std.mem.print(&self.message, "Q{d} of {d}: ", .{ at.number, at.count }) catch unreachable;
            len = head.len;
        }
        const choices = self.choices[0..self.choices_len];
        const reserved = if (choices.len > 0) choices.len + 1 else 0;
        const text_end = self.message.len -| reserved;
        if (text_end > len + cut_marker.len) {
            const cleaned = appendOneLine(self.message[0..text_end], len, text);
            len = if (cleaned.complete) cleaned.len else endWithMarker(self.message[0..text_end], cleaned.len);
        }
        if (choices.len == 0) return std.mem.trimEnd(u8, self.message[0..len], " ");
        if (len > 0 and self.message[len - 1] != ' ') _ = appendBytes(&self.message, &len, " ");
        if (!appendBytes(&self.message, &len, choices)) {
            const room = self.message.len - len;
            @memcpy(self.message[len..][0..room], choices[0..room]);
            len = endWithMarker(&self.message, self.message.len);
        }
        return self.message[0..len];
    }
};

fn oneLine(raw: []const u8, buffer: []u8) []const u8 {
    const cleaned = appendOneLine(buffer, 0, raw);
    return buffer[0..if (cleaned.complete) cleaned.len else endWithMarker(buffer, cleaned.len)];
}

const Appended = struct { len: usize, complete: bool };

fn appendOneLine(buffer: []u8, start: usize, raw: []const u8) Appended {
    var written = start;
    var space_pending = false;
    var index: usize = 0;
    while (index < raw.len) {
        const sequence_len: usize = std.unicode.utf8ByteSequenceLength(raw[index]) catch {
            index += 1;
            continue;
        };
        if (raw.len - index < sequence_len) break;
        const sequence = raw[index .. index + sequence_len];
        const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
            index += 1;
            continue;
        };
        index += sequence_len;
        if (codepoint <= ' ' or (codepoint >= 0x7f and codepoint <= 0x9f)) {
            space_pending = written > start;
            continue;
        }
        const separator_len: usize = @intFromBool(space_pending);
        if (written + separator_len + sequence_len > buffer.len) return .{ .len = written, .complete = false };
        if (space_pending) {
            buffer[written] = ' ';
            written += 1;
            space_pending = false;
        }
        @memcpy(buffer[written .. written + sequence_len], sequence);
        written += sequence_len;
    }
    return .{ .len = written, .complete = true };
}

fn appendBytes(buffer: []u8, len: *usize, bytes: []const u8) bool {
    if (buffer.len - len.* < bytes.len) return false;
    @memcpy(buffer[len.*..][0..bytes.len], bytes);
    len.* += bytes.len;
    return true;
}

fn endWithMarker(buffer: []u8, len: usize) usize {
    const end = text_utils.utf8BackwardBoundary(buffer[0..len], buffer.len - cut_marker.len);
    @memcpy(buffer[end..][0..cut_marker.len], cut_marker);
    return end + cut_marker.len;
}

fn expectReport(reporter: *Reporter, activity: Activity, expected: []const u8) !void {
    const report = reporter.update(activity) orelse return error.TestExpectedReport;
    try std.testing.expectEqualStrings(expected, report);
}

fn decodedMessage(report: []const u8, buffer: []u8) ![]const u8 {
    const start = (std.mem.find(u8, report, ":msg=") orelse return error.TestExpectedMessage) + ":msg=".len;
    const encoded = report[start .. report.len - terminator.len];
    const decoder = std.base64.standard.Decoder;
    const len = try decoder.calcSizeForSlice(encoded);
    try decoder.decode(buffer[0..len], encoded);
    return buffer[0..len];
}

test "program status follows a turn from idle to its outcome" {
    var reporter = Reporter{};
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
    reporter.noteTurnStarted();
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    try expectReport(
        &reporter,
        .{ .blocked = .{ .kind = .permission, .message = "shell.run git push" } },
        "\x1b]7501;state=blocked:kind=permission:app=fx:msg=c2hlbGwucnVuIGdpdCBwdXNo\x1b\\",
    );
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");

    reporter.noteTurnStarted();
    try expectReport(&reporter, .{ .blocked = .{ .kind = .question, .message = "" } }, "\x1b]7501;state=blocked:kind=question:app=fx\x1b\\");
    reporter.noteTurnFinished(.interrupted);
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");

    reporter.noteTurnStarted();
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    reporter.noteTurnFinished(.paused);
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    try std.testing.expect(reporter.update(.settled) == null);
    reporter.noteTurnStarted();
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
    reporter.noteFailure();
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
}

test "program status writes only changed reports until invalidated" {
    var reporter = Reporter{};
    try std.testing.expect(reporter.update(.working) != null);
    try std.testing.expect(reporter.update(.working) == null);
    reporter.invalidate();
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");

    const question: Activity = .{ .blocked = .{ .kind = .question, .message = "First?" } };
    try std.testing.expect(reporter.update(question) != null);
    try std.testing.expect(reporter.update(question) == null);
    try std.testing.expect(reporter.update(.{ .blocked = .{ .kind = .question, .message = "Second?" } }) != null);
}

test "program status does not repeat a result the user already saw" {
    const idle = "\x1b]7501;state=idle:app=fx\x1b\\";
    const working = "\x1b]7501;state=working:app=fx\x1b\\";
    const done = "\x1b]7501;state=done:app=fx\x1b\\";
    var reporter = Reporter{};

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    try expectReport(&reporter, .working, working);
    try expectReport(&reporter, .settled, idle);

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, done);
    try expectReport(&reporter, .{ .blocked = .{ .kind = .permission, .message = "" } }, "\x1b]7501;state=blocked:kind=permission:app=fx\x1b\\");
    try expectReport(&reporter, .settled, idle);

    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .settled, done);
    reporter.invalidate();
    try expectReport(&reporter, .settled, idle);
}

test "program status keeps an outcome noted before the turn was seen running" {
    var reporter = Reporter{};
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");
    reporter.noteTurnStarted();
    reporter.noteTurnFinished(.failed);
    try expectReport(&reporter, .working, "\x1b]7501;state=working:app=fx\x1b\\");
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
}

test "program status reports each manual compaction result once" {
    const working = "\x1b]7501;state=working:app=fx\x1b\\";
    var state = compaction_activity.State{};
    var reporter = Reporter{};

    const failed = state.begin(.manual, null, 0);
    try expectReport(&reporter, .working, working);
    state.settle(failed, compaction_activity.failure(error.ConnectionRefused, .summary, false), 1);
    reporter.noteCompaction(state.snapshot);
    try expectReport(&reporter, .settled, "\x1b]7501;state=error:app=fx\x1b\\");
    try expectReport(&reporter, .working, working);
    reporter.noteCompaction(state.snapshot);
    try expectReport(&reporter, .settled, "\x1b]7501;state=idle:app=fx\x1b\\");

    const succeeded = state.begin(.manual, null, 2);
    try expectReport(&reporter, .working, working);
    state.settle(succeeded, .{ .outcome = .succeeded }, 3);
    reporter.noteCompaction(state.snapshot);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");

    reporter.noteTurnStarted();
    const automatic = state.begin(.automatic, 7, 4);
    state.settle(automatic, compaction_activity.failure(error.ConnectionRefused, .summary, false), 5);
    reporter.noteCompaction(state.snapshot);
    reporter.noteTurnFinished(.completed);
    try expectReport(&reporter, .working, working);
    try expectReport(&reporter, .settled, "\x1b]7501;state=done:app=fx\x1b\\");
}

test "program status messages are one bounded line without control characters" {
    var reporter = Reporter{};
    var decoded: [max_message_bytes]u8 = undefined;

    const hostile = "  Run\n\ttests?\x1b]2;owned\x07 \xc2\x9b now\xff\xe2 ok  ";
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = hostile } }).?;
    try std.testing.expectEqualStrings("Run tests? ]2;owned now ok", try decodedMessage(report, &decoded));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report, "\x1b"));
    try std.testing.expect(std.mem.endsWith(u8, report, terminator));

    const long = text_utils.repeat("é", 1500);
    const long_report = reporter.update(.{ .blocked = .{ .kind = .permission, .message = long } }).?;
    const message = try decodedMessage(long_report, &decoded);
    try std.testing.expect(message.len <= max_message_bytes);
    try std.testing.expect(std.mem.endsWith(u8, message, "..."));
    try std.testing.expect(std.unicode.utf8ValidateSlice(message));
    try std.testing.expect(long_report.len <= max_report_bytes);
}

test "program status reports a long question whole up to the protocol limit" {
    var reporter = Reporter{};
    var decoded: [max_message_bytes]u8 = undefined;

    const long = text_utils.repeat("Which branch should fx push? ", 50);
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = long } }).?;
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, long, " "), try decodedMessage(report, &decoded));

    const too_long = text_utils.repeat("é", 1500);
    const cut_report = reporter.update(.{ .blocked = .{ .kind = .permission, .message = too_long } }).?;
    const cut = try decodedMessage(cut_report, &decoded);
    try std.testing.expect(cut.len > 2000);
    try std.testing.expect(cut.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.endsWith(u8, cut, "..."));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    const encoded_start = std.mem.find(u8, cut_report, ":msg=").? + ":msg=".len;
    try std.testing.expect(cut_report.len - terminator.len - encoded_start <= protocol_max_encoded_message_bytes);
    try std.testing.expect(cut_report.len <= protocol_max_report_bytes);
}

test "program status question message lists its place and its choices" {
    var builder: MessageBuilder = .{};
    builder.addChoice("main", false);
    builder.addChoice("dev", false);
    builder.addChoice("Other", true);
    try std.testing.expectEqualStrings(
        "Q1 of 3: Which branch? [1] main [2] dev [3] Other (free text)",
        builder.finish(.{ .number = 1, .count = 3 }, "Which branch?"),
    );

    var closed: MessageBuilder = .{};
    closed.addChoice("Yes", false);
    closed.addChoice("No", false);
    try std.testing.expectEqualStrings("Q2 of 2: Ship it? [1] Yes [2] No", closed.finish(.{ .number = 2, .count = 2 }, "Ship it?"));

    var permission: MessageBuilder = .{};
    permission.addChoice("Yes", false);
    permission.addChoice("No", false);
    try std.testing.expectEqualStrings("shell.run git push [1] Yes [2] No", permission.finish(null, "shell.run git push"));

    var no_choices: MessageBuilder = .{};
    try std.testing.expectEqualStrings("Q1 of 1: Name?", no_choices.finish(.{ .number = 1, .count = 1 }, "Name?"));

    var no_text: MessageBuilder = .{};
    no_text.addChoice("a", false);
    try std.testing.expectEqualStrings("Q1 of 1: [1] a", no_text.finish(.{ .number = 1, .count = 1 }, " \n "));
}

test "program status choice labels are one line without control characters" {
    var builder: MessageBuilder = .{};
    builder.addChoice("  a\n[x]\x1b]2;t\x07 ", false);
    builder.addChoice("\t", false);
    builder.addChoice("b\xff", true);
    const message = builder.finish(.{ .number = 1, .count = 1 }, "Pick\r\none");
    try std.testing.expectEqualStrings("Q1 of 1: Pick one [1] a [x] ]2;t [2] [3] b (free text)", message);

    var reporter = Reporter{};
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = message } }).?;
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report, "\x1b"));
}

test "program status shortens a long question first so its choices stay whole" {
    var builder: MessageBuilder = .{};
    builder.addChoice("main", false);
    builder.addChoice("Other", true);
    const message = builder.finish(.{ .number = 2, .count = 3 }, text_utils.repeat("é", 1500));
    try std.testing.expect(message.len <= protocol_max_message_bytes);
    try std.testing.expect(message.len > protocol_max_message_bytes - 8);
    try std.testing.expect(std.mem.startsWith(u8, message, "Q2 of 3: é"));
    try std.testing.expect(std.mem.endsWith(u8, message, "é... [1] main [2] Other (free text)"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(message));

    var long_labels: MessageBuilder = .{};
    for (0..6) |_| long_labels.addChoice(text_utils.repeat("w", 350), false);
    long_labels.addChoice("Other", true);
    const shortened = long_labels.finish(.{ .number = 1, .count = 1 }, "Which choice?");
    try std.testing.expect(shortened.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.startsWith(u8, shortened, "Q1 of 1: Which choice? [1] www"));
    try std.testing.expect(std.mem.find(u8, shortened, "w... [6] www") != null);
    try std.testing.expect(std.mem.endsWith(u8, shortened, "w... [7] Other (free text)"));

    var crowded: MessageBuilder = .{};
    for (0..64) |_| crowded.addChoice(text_utils.repeat("é", 50), false);
    const cut = crowded.finish(.{ .number = 1, .count = 1 }, "Which one?");
    try std.testing.expect(cut.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.startsWith(u8, cut, "Q1 of 1: "));
    try std.testing.expect(std.mem.endsWith(u8, cut, "..."));
    try std.testing.expect(std.mem.find(u8, cut, "[1] é") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));

    var reporter = Reporter{};
    var decoded: [max_message_bytes]u8 = undefined;
    const report = reporter.update(.{ .blocked = .{ .kind = .question, .message = cut } }).?;
    try std.testing.expectEqualStrings(cut, try decodedMessage(report, &decoded));
    try std.testing.expect(report.len <= protocol_max_report_bytes);
}

fn expectSubagentReport(record: *SubagentRecord, id: []const u8, title: []const u8, activity: Activity, expected: []const u8) !void {
    var buffer: SubagentReportBuffer = undefined;
    const report = record.update(&buffer, id, title, activity) orelse return error.TestExpectedReport;
    try std.testing.expectEqualStrings(expected, report);
}

test "program status reports a subagent in its own record until its work ends" {
    var record = SubagentRecord{};
    var buffer: SubagentReportBuffer = undefined;
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .settled) == null);

    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=\x1b\\");
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working) == null);
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "lead", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=bGVhZA==\x1b\\");
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=\x1b\\");
    try expectSubagentReport(
        &record,
        "Ab3_x-9.zQ+w",
        "reviewer",
        .{ .blocked = .{ .kind = .question, .message = "Q1 of 1: Ship? [1] Yes" } },
        "\x1b]7501;state=blocked:kind=question:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=:msg=UTEgb2YgMTogU2hpcD8gWzFdIFllcw==\x1b\\",
    );
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .working, "\x1b]7501;state=working:id=subagent/Ab3_x-9.zQ+w:app=fx:title=cmV2aWV3ZXI=\x1b\\");
    try expectSubagentReport(&record, "Ab3_x-9.zQ+w", "reviewer", .settled, "\x1b]7501;state=clear:id=subagent/Ab3_x-9.zQ+w\x1b\\");
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .settled) == null);

    try std.testing.expect(record.clear(&buffer, "Ab3_x-9.zQ+w") == null);
    _ = record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working).?;
    try std.testing.expectEqualStrings("\x1b]7501;state=clear:id=subagent/Ab3_x-9.zQ+w\x1b\\", record.clear(&buffer, "Ab3_x-9.zQ+w").?);
    try std.testing.expect(record.clear(&buffer, "Ab3_x-9.zQ+w") == null);

    _ = record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working).?;
    record.invalidate();
    try std.testing.expect(record.update(&buffer, "Ab3_x-9.zQ+w", "reviewer", .working) != null);
}

test "program status gives no record to an id the protocol does not allow" {
    var buffer: SubagentReportBuffer = undefined;
    for ([_][]const u8{ "", "a/b", "has space", "x:y", "é", text_utils.repeat("a", 33) }) |id| {
        var record = SubagentRecord{};
        try std.testing.expect(record.update(&buffer, id, "reviewer", .working) == null);
        try std.testing.expect(record.clear(&buffer, id) == null);
    }
    var record = SubagentRecord{};
    try std.testing.expect(record.update(&buffer, text_utils.repeat("a", 32), "reviewer", .working) != null);
}

test "program status subagent titles and messages stay within the protocol's limits" {
    var record = SubagentRecord{};
    var buffer: SubagentReportBuffer = undefined;
    var decoded: [max_message_bytes]u8 = undefined;
    const id = text_utils.repeat("z", 32);
    const report = record.update(&buffer, id, "a\nb\x1b]2;t\x07" ++ text_utils.repeat("é", 200), .{ .blocked = .{
        .kind = .permission,
        .message = text_utils.repeat("ü", 2000),
    } }).?;
    try std.testing.expect(report.len <= protocol_max_report_bytes);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, report, "\x1b"));

    const title_start = std.mem.find(u8, report, ":title=").? + ":title=".len;
    const title_end = std.mem.find(u8, report, ":msg=").?;
    const decoder = std.base64.standard.Decoder;
    const title_len = try decoder.calcSizeForSlice(report[title_start..title_end]);
    try decoder.decode(decoded[0..title_len], report[title_start..title_end]);
    const title = decoded[0..title_len];
    try std.testing.expect(title.len <= protocol_max_title_bytes);
    try std.testing.expect(std.mem.startsWith(u8, title, "a b ]2;t é"));
    try std.testing.expect(std.mem.endsWith(u8, title, "..."));
    try std.testing.expect(std.unicode.utf8ValidateSlice(title));

    const message = try decodedMessage(report, &decoded);
    try std.testing.expect(message.len <= protocol_max_message_bytes);
    try std.testing.expect(std.mem.endsWith(u8, message, "..."));
}

test "program status clear removes every record" {
    try std.testing.expectEqualStrings("\x1b]7501;state=clear\x1b\\", clear_sequence);
}
