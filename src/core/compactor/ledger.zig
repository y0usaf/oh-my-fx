const std = @import("std");
const checkpoint = @import("checkpoint.zig");
const trace = @import("trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const turn_label = "Turn";
pub const in_between_label = "In between:";

pub const Heading = struct {
    number: usize,
    first_tool: usize = 0,
    last_tool: usize = 0,
    begins: []const u8 = "",
    tools: []const []const u8 = &.{},
};

pub const Asked = struct {
    turns: []const Heading = &.{},
    open: ?Heading = null,
    highest: [entry_kinds.len]usize = @splat(0),
    saved: bool,
    after_conversation: bool = false,
    fold: usize = 0,
};

const from_fx = " This request comes from fx, not from the user, so leave it and the writing of these notes out of every note and entry.";

pub fn writeRequest(alloc: Allocator, text: *std.ArrayList(u8), asked: Asked) Allocator.Error!void {
    try text.appendSlice(alloc, if (asked.after_conversation)
        "Write the compaction notes for the turns of the conversation above that are listed below; the turns after them stay in the conversation as they are. Answer with text only and call no tools." ++ from_fx
    else
        "Write the compaction notes for the new turns above.");
    try text.appendSlice(alloc, " The user's messages and the assistant's final replies stay in the conversation word for word, so do not repeat them.");
    try text.appendSlice(alloc, if (asked.saved)
        " Every tool call stays saved whole under its ID; your notes tell the assistant that continues this work which ones are worth opening."
    else
        " The tool calls will not be available later, so keep in your notes the details from them that the work still needs.");
    if (asked.turns.len > 0 or asked.open != null) {
        try text.appendSlice(alloc, "\n\nWrite these headings, in this order and without skipping any, each followed by its notes:\n\n");
        try writeHeadings(alloc, text, asked.turns, asked.open);
        if (asked.after_conversation) try text.appendSlice(alloc, "\nUnder each heading above are the turn's tool calls in order, with their IDs, so you can find them in the conversation; do not copy those lines.\n");
        try text.appendSlice(alloc, "\nUnder each heading:\n" ++ in_between_label ++
            " one to three sentences on what the assistant did before its final reply: what it looked at, what it found, what it changed or decided. Leave out what the final reply already says. Write \"none\" when there was nothing.\n" ++
            "Then one line for every tool call of the turn, starting with its ID like `T<number>:`, at most 15 words: why it was used and what it showed that matters. Calls with one purpose may share a line that starts `T<first>\u{2013}T<last>:`.\n");
        if (asked.open != null) try text.appendSlice(alloc, if (asked.after_conversation)
            "For the turn in progress, give its notes so far, through the last tool call listed under its heading; the calls after it stay in the conversation.\n"
        else
            "For the turn in progress, give its notes so far.\n");
        try text.append(alloc, '\n');
    } else {
        try text.appendSlice(alloc, "\n\n");
    }
    try text.appendSlice(alloc, "Then only the new entries of these sections, each starting with its ID and the turn or tool call it comes from, like `F<number> (T<number>):`:\n\n");
    try text.print(alloc, "Rules:\nR1, R2, ...: each new instruction, rule or preference from the user, quoted word for word in double quotes, with {s}{s}.\n\n", .{
        if (asked.saved) "the ID of its turn, like M<number>" else "its turn, like `(turn <number>)`",
        if (asked.open != null) ", or `(turn in progress)` for the turn still in progress" else "",
    });
    try text.appendSlice(alloc, "Facts:\nF1, F2, ...: facts the work depends on, from these turns: names, paths, values, results, causes.\n\n" ++
        "Decisions:\nD1, D2, ...: each decision and why. When it changes an earlier entry, end with \"replaces\" and that entry's ID.\n\n" ++
        "Status:\nS1, S2, ...: where each part of the work stands now. When it updates an earlier entry, or answers or finishes an earlier open entry, end with \"replaces\" and that entry's ID.\n\n" ++
        "Open:\nO1, O2, ...: questions waiting on the user, and next steps the user asked for.\n\n");
    if (asked.fold > 0) try writeEarlierSection(alloc, text, asked.fold, asked.after_conversation);
    try text.appendSlice(alloc, "Never repeat or rewrite an entry that already exists; add a new one that replaces it. Write \"none\" under a section with nothing new.");
    try writeHighestIds(alloc, text, asked.highest);
    try text.appendSlice(alloc, " Be exact: say what was verified, and mark anything only planned, assumed or not checked. Write only these notes.");
}

fn writeEarlierSection(alloc: Allocator, text: *std.ArrayList(u8), fold: usize, after_conversation: bool) Allocator.Error!void {
    try text.print(alloc, "Earlier:\nthree to five sentences that stand in for the earlier compacted conversation {s}, which is saved whole as L{d} and leaves what the next assistant sees: what the user wanted, what was done and found, the decisions still in force, and where the work stood when it ended. Cover only that conversation; the turns after it and any turn in progress stay in view with the user's messages word for word, so leave them out. Its rules, status and open entries stay as they are, so do not repeat them.\n\n", .{
        if (after_conversation) "at the start of the conversation above" else "shown above",
        fold,
    });
}

const entry_kinds = checkpoint.entry_kinds;

pub fn writeFollowUp(alloc: Allocator, text: *std.ArrayList(u8), missing: []const Heading, highest: [entry_kinds.len]usize, after_conversation: bool, fold: usize) Allocator.Error!void {
    if (missing.len == 0) {
        try text.appendSlice(alloc, "Your notes left out the summary of the earlier compacted conversation. Write only that now, under this heading:\n\n");
        try writeEarlierSection(alloc, text, fold, after_conversation);
        if (after_conversation) try text.appendSlice(alloc, "Answer with text only and call no tools." ++ from_fx);
        return;
    }
    try text.appendSlice(alloc, "Your notes on the turns above left some out. Write the notes for only these turns now, each heading followed by its notes:\n\n");
    try writeHeadings(alloc, text, missing, null);
    if (after_conversation) try text.appendSlice(alloc, "\nUnder each heading above are the turn's tool calls, so you can find them; do not copy those lines. Answer with text only and call no tools." ++ from_fx ++ "\n");
    try text.appendSlice(alloc, "\nUnder each heading, " ++ in_between_label ++ " with what the assistant did before its final reply, then a line for every tool call, starting with its ID, on why it was used and what it showed.\n\n" ++
        "Then any new entries from those turns under the same sections, each starting with its ID and the turn or tool call it comes from.");
    try writeHighestIds(alloc, text, highest);
    if (fold > 0) {
        try text.appendSlice(alloc, " Your notes also left out the summary of the earlier compacted conversation; after the entries, write it under this heading:\n\n");
        try writeEarlierSection(alloc, text, fold, after_conversation);
        try text.appendSlice(alloc, "Write only these notes.");
    } else {
        try text.appendSlice(alloc, " Write only these notes.");
    }
}

fn writeHeadings(alloc: Allocator, text: *std.ArrayList(u8), turns: []const Heading, open: ?Heading) Allocator.Error!void {
    for (turns) |turn| {
        try text.print(alloc, turn_label ++ " {d}", .{turn.number});
        try writeHeadingRest(alloc, text, turn);
    }
    if (open) |turn| {
        try text.appendSlice(alloc, turn_label ++ " in progress");
        try writeHeadingRest(alloc, text, turn);
    }
}

fn writeHeadingRest(alloc: Allocator, text: *std.ArrayList(u8), turn: Heading) Allocator.Error!void {
    if (turn.first_tool == 0) {
        try text.appendSlice(alloc, " (no tool calls)");
    } else if (turn.first_tool == turn.last_tool) {
        try text.print(alloc, " (T{d})", .{turn.first_tool});
    } else {
        try text.print(alloc, " (T{d}\u{2013}T{d})", .{ turn.first_tool, turn.last_tool });
    }
    if (turn.begins.len > 0) try text.print(alloc, ", which begins \u{201c}{s}\u{201d}", .{turn.begins});
    try text.append(alloc, '\n');
    for (turn.tools) |line| try text.print(alloc, "  {s}\n", .{line});
}

fn writeHighestIds(alloc: Allocator, text: *std.ArrayList(u8), highest: [entry_kinds.len]usize) Allocator.Error!void {
    var written: usize = 0;
    for (entry_kinds, highest) |kind, number| {
        if (number == 0) continue;
        try text.print(alloc, "{s}{c}{d}", .{ if (written == 0) " The highest IDs so far: " else ", ", kind, number });
        written += 1;
    }
    try text.appendSlice(alloc, if (written > 0) ". Number new entries after them." else " Number each kind from 1.");
}

pub const Message = struct { turn: usize, text: []const u8, in_progress: bool = false };

pub const Candidate = struct { turn: usize, text: []const u8, in_progress: bool = false };

const max_candidate_bytes = 12 * 1024;
const max_candidate_line_bytes = 400;

pub fn candidates(arena: Allocator, messages: []const Message, filed: []const checkpoint.Entry) Allocator.Error![]const Candidate {
    var out: std.ArrayList(Candidate) = .empty;
    var bytes: usize = 0;
    for (messages) |message| {
        var before: [2][]const u8 = .{ "", "" };
        var fenced = false;
        var lines = std.mem.splitScalar(u8, message.text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (std.mem.startsWith(u8, line, "```")) {
                fenced = !fenced;
                continue;
            }
            if (fenced or line.len == 0 or line.len > max_candidate_line_bytes or !looksWritten(line)) continue;
            var sentences: Sentences = .{ .text = line };
            while (sentences.next()) |sentence| {
                defer {
                    before[0] = before[1];
                    before[1] = sentence;
                }
                if (sentence[sentence.len - 1] == '?') continue;
                const words = try lowerWords(arena, sentence);
                if (!hasRuleWords(words)) continue;
                const text = if (needsContext(words))
                    try joinSentences(arena, &.{ before[0], before[1], sentence })
                else
                    sentence;
                const seen = for (out.items) |item| {
                    if (std.mem.eql(u8, item.text, text)) break true;
                } else false;
                const quoted = for (filed) |entry| {
                    if (std.mem.startsWith(u8, entry.id, "R") and std.mem.find(u8, entry.text, sentence) != null) break true;
                } else false;
                if (seen or quoted) continue;
                if (bytes + text.len > max_candidate_bytes) {
                    trace.log(false, "rule candidates over their room; the newest are left out candidates={d} bytes={d}", .{ out.items.len, bytes });
                    return out.items;
                }
                bytes += text.len;
                try out.append(arena, .{ .turn = message.turn, .text = text, .in_progress = message.in_progress });
            }
        }
    }
    return out.items;
}

pub fn writeCandidates(alloc: Allocator, text: *std.ArrayList(u8), found: []const Candidate, saved: bool) Allocator.Error!void {
    if (found.len == 0) return;
    try text.appendSlice(alloc, "\n\nSentences from the user's messages that may set rules, found by code. File each one that still applies under Rules, quoted exactly with its turn ID; leave out complaints, reports and requests meant only for that moment:\n");
    for (found) |candidate| {
        if (candidate.in_progress) {
            try text.appendSlice(alloc, "- turn in progress: ");
        } else if (candidate.turn == 0) {
            try text.appendSlice(alloc, "- earlier message: ");
        } else if (saved) {
            try text.print(alloc, "- M{d}: ", .{candidate.turn});
        } else {
            try text.print(alloc, "- turn {d}: ", .{candidate.turn});
        }
        try text.print(alloc, "\"{s}\"\n", .{candidate.text});
    }
}

fn looksWritten(line: []const u8) bool {
    for ([_][]const u8{ "\u{2503}", "\u{2502}", "|", ">" }) |quoted| if (std.mem.startsWith(u8, line, quoted)) return false;
    var written: usize = 0;
    for (line) |byte| written += @intFromBool(std.ascii.isAlphabetic(byte) or byte == ' ' or byte == '\'' or byte == ',');
    return written * 10 >= line.len * 7;
}

const Sentences = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Sentences) ?[]const u8 {
        while (self.at < self.text.len) {
            const start = self.at;
            var end = start;
            while (end < self.text.len) : (end += 1) {
                const byte = self.text[end];
                if ((byte == '.' or byte == '!' or byte == '?') and (end + 1 == self.text.len or self.text[end + 1] == ' ')) {
                    end += 1;
                    break;
                }
            }
            self.at = end;
            const sentence = std.mem.trim(u8, self.text[start..end], " ");
            if (sentence.len > 0) return sentence;
        }
        return null;
    }
};

fn lowerWords(arena: Allocator, sentence: []const u8) Allocator.Error![]const []const u8 {
    var plain: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < sentence.len) : (index += 1) {
        if (std.mem.startsWith(u8, sentence[index..], "\u{2019}")) {
            try plain.append(arena, '\'');
            index += "\u{2019}".len - 1;
        } else {
            try plain.append(arena, std.ascii.toLower(sentence[index]));
        }
    }
    var words: std.ArrayList([]const u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, plain.items, " \t,;:()\"`*_.!");
    while (tokens.next()) |word| try words.append(arena, word);
    return words.items;
}

fn hasRuleWords(words: []const []const u8) bool {
    const single = [_][]const u8{ "never", "don't", "dont", "avoid", "always", "only", "must", "mustn't", "every", "ignore", "skip", "stop" };
    const pairs = [_][2][]const u8{ .{ "do", "not" }, .{ "instead", "of" }, .{ "rather", "than" }, .{ "at", "most" }, .{ "make", "sure" }, .{ "no", "longer" }, .{ "no", "more" } };
    const after_not = [_][]const u8{ "a", "an", "the", "by", "from", "to", "in" };
    for (words, 0..) |word, index| {
        for (single) |cue| if (std.mem.eql(u8, word, cue)) return true;
        const next = if (index + 1 < words.len) words[index + 1] else "";
        for (pairs) |pair| if (std.mem.eql(u8, word, pair[0]) and std.mem.eql(u8, next, pair[1])) return true;
        if (std.mem.eql(u8, word, "not")) for (after_not) |cue| if (std.mem.eql(u8, next, cue)) return true;
        if (std.mem.eql(u8, word, "under") and next.len > 0 and std.ascii.isDigit(next[0])) return true;
    }
    return false;
}

fn needsContext(words: []const []const u8) bool {
    if (words.len < 7) return true;
    const skip = [_][]const u8{ "don't", "dont", "do", "not", "never", "only", "always", "please", "just", "so", "and", "but", "then" };
    const pronouns = [_][]const u8{ "it", "that", "this", "them", "those", "these" };
    for (words) |word| {
        const skipped = for (skip) |filler| {
            if (std.mem.eql(u8, word, filler)) break true;
        } else false;
        if (skipped) continue;
        for (pronouns) |pronoun| if (std.mem.eql(u8, word, pronoun)) return true;
        return false;
    }
    return false;
}

fn joinSentences(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        if (part.len == 0) continue;
        if (text.items.len > 0) try text.append(arena, ' ');
        try text.appendSlice(arena, part);
    }
    return text.items;
}

pub const Note = struct { number: usize, text: []const u8 };

pub const Known = struct {
    turns: []const usize,
    tools: []const usize,
    open: bool = false,
};

pub const Written = struct {
    works: []const Note = &.{},
    tools: []const Note = &.{},
    entries: []const checkpoint.Entry = &.{},
    noted: []const usize = &.{},
    earlier: []const u8 = "",
    repeated: usize = 0,
    renumbered: usize = 0,
    unknown: usize = 0,

    pub fn work(self: Written, turn: usize) []const u8 {
        return noteFor(self.works, turn);
    }

    pub fn tool(self: Written, number: usize) []const u8 {
        return noteFor(self.tools, number);
    }
};

fn noteFor(notes: []const Note, number: usize) []const u8 {
    for (notes) |note| if (note.number == number) return note.text;
    return "";
}

const max_work_bytes = 1200;
const max_tool_note_bytes = 300;
const max_earlier_bytes = 2400;
const max_id_gap = 1000;
const max_unread_bytes = 8 * 1024;

pub fn read(arena: Allocator, reply: []const u8, known: Known, earlier: []const checkpoint.Entry, highest: [entry_kinds.len]usize) Allocator.Error!Written {
    const Building = struct { number: usize, text: std.ArrayList(u8) = .empty, limit: usize };
    var works: std.ArrayList(Building) = .empty;
    var tool_notes: std.ArrayList(Building) = .empty;
    var sections: std.ArrayList(u8) = .empty;
    var earlier_summary: std.ArrayList(u8) = .empty;
    var current: ?*Building = null;
    var turn: ?usize = null;
    var in_sections = false;
    var in_earlier = false;
    var unknown: usize = 0;
    var noted: std.ArrayList(usize) = .empty;

    var lines = std.mem.splitScalar(u8, reply, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const plain = try undecorated(arena, line);
        if (turnNumber(plain)) |number| {
            turn = number;
            in_sections = false;
            in_earlier = false;
            current = null;
            continue;
        }
        if (earlierRest(plain)) |rest| {
            in_earlier = true;
            in_sections = false;
            turn = null;
            current = null;
            if (rest.len > 0) try earlier_summary.print(arena, "{s}\n", .{rest});
            continue;
        }
        if (sectionHeading(plain)) |heading| {
            in_sections = true;
            in_earlier = false;
            turn = null;
            current = null;
            try sections.print(arena, "{s}\n", .{heading.rest});
            continue;
        }
        if (in_earlier) {
            try earlier_summary.print(arena, "{s}\n", .{line});
            continue;
        }
        if (in_sections) {
            try sections.print(arena, "{s}\n", .{raw});
            continue;
        }
        const number = turn orelse continue;
        if (inBetweenRest(plain)) |work_text| {
            current = null;
            const allowed = if (number == 0) known.open else contains(known.turns, number);
            if (!allowed) {
                unknown += 1;
                continue;
            }
            if (number > 0 and !contains(noted.items, number)) try noted.append(arena, number);
            try works.append(arena, .{ .number = number, .limit = max_work_bytes });
            current = &works.items[works.items.len - 1];
            try current.?.text.appendSlice(arena, work_text);
        } else if (toolNote(plain)) |found| {
            current = null;
            if (!contains(known.tools, found.number) or (found.last > 0 and !contains(known.tools, found.last))) {
                unknown += 1;
                continue;
            }
            if (isNone(found.text)) continue;
            try tool_notes.append(arena, .{ .number = found.number, .limit = max_tool_note_bytes });
            current = &tool_notes.items[tool_notes.items.len - 1];
            if (found.last > 0) try current.?.text.print(arena, "T{d}\u{2013}T{d}: ", .{ found.number, found.last });
            try current.?.text.appendSlice(arena, found.text);
        } else if (isToolsLabel(plain)) {
            current = null;
        } else if (line.len == 0) {
            current = null;
        } else if (current) |note| {
            try note.text.print(arena, " {s}", .{line});
        }
    }

    if (works.items.len == 0 and tool_notes.items.len == 0 and sections.items.len == 0 and earlier_summary.items.len == 0 and unknown == 0) {
        const newest: ?usize = if (known.open) 0 else if (known.turns.len > 0) known.turns[known.turns.len - 1] else null;
        if (newest) |number| {
            const text = std.mem.trim(u8, reply, " \t\r\n");
            try works.append(arena, .{ .number = number, .limit = max_unread_bytes });
            try works.items[0].text.appendSlice(arena, text);
            if (number > 0 and text.len > 0) try noted.append(arena, number);
        } else {
            try earlier_summary.appendSlice(arena, reply);
        }
    }

    var written: Written = .{ .unknown = unknown, .noted = noted.items };
    for ([_]*std.ArrayList(Building){ &works, &tool_notes }, [_]*[]const Note{ &written.works, &written.tools }) |building, out| {
        var notes: std.ArrayList(Note) = .empty;
        for (building.items) |*note| {
            const text = std.mem.trim(u8, note.text.items, " ");
            if (text.len == 0 or isNone(text) or noteFor(notes.items, note.number).len > 0) continue;
            const cut = text_utils.utf8BackwardBoundary(text, @min(text.len, note.limit));
            if (cut < text.len) trace.log(false, "a compaction note was cut to {d} bytes number={d} bytes={d}", .{ cut, note.number, text.len });
            try notes.append(arena, .{ .number = note.number, .text = text[0..cut] });
        }
        out.* = notes.items;
    }

    const summary = std.mem.trim(u8, earlier_summary.items, " \t\r\n");
    if (!isNone(summary)) {
        const cut = text_utils.utf8BackwardBoundary(summary, @min(summary.len, max_earlier_bytes));
        if (cut < summary.len) trace.log(false, "the summary of earlier compactions was cut to {d} bytes bytes={d}", .{ cut, summary.len });
        written.earlier = summary[0..cut];
    }

    const Fate = enum { repeat, keep, renumber };
    const found = try items(arena, sections.items);
    const fates = try arena.alloc(Fate, found.len);
    const before = checkpoint.highestIds(.{ .entries = earlier, .highest = highest });
    var next = before;
    for (found, fates, 0..) |item, *fate, index| {
        const rest = entryRest(item);
        const repeats = for (earlier) |entry| {
            if (std.mem.eql(u8, entry.id, item.id) and std.mem.eql(u8, entry.text[entry.id.len..], rest)) break true;
        } else false;
        if (repeats or copiesReplaced(rest)) {
            fate.* = .repeat;
            written.repeated += 1;
            continue;
        }
        const kind = std.mem.findScalar(u8, entry_kinds, item.id[0]).?;
        const number = std.fmt.parseUnsigned(usize, item.id[1..], 10) catch 0;
        const reused = for (found[0..index], fates[0..index]) |other, other_fate| {
            if (other_fate == .keep and std.mem.eql(u8, other.id, item.id)) break true;
        } else false;
        if (number <= before[kind] or reused or number - before[kind] > max_id_gap) {
            fate.* = .renumber;
            continue;
        }
        fate.* = .keep;
        next[kind] = @max(next[kind], number);
    }
    var entries: std.ArrayList(checkpoint.Entry) = .empty;
    for (found, fates) |item, fate| {
        const id = switch (fate) {
            .repeat => continue,
            .keep => item.id,
            .renumber => renumbered: {
                const kind = std.mem.findScalar(u8, entry_kinds, item.id[0]).?;
                next[kind] +|= 1;
                written.renumbered += 1;
                break :renumbered try arena.print("{c}{d}", .{ entry_kinds[kind], next[kind] });
            },
        };
        try entries.append(arena, .{ .id = id, .text = try std.mem.concat(arena, u8, &.{ id, entryRest(item) }) });
    }
    if (written.renumbered > 0) trace.log(false, "compaction entries renumbered because their IDs were taken or far above the highest count={d}", .{written.renumbered});
    written.entries = entries.items;
    return written;
}

fn contains(numbers: []const usize, number: usize) bool {
    return std.mem.findScalar(usize, numbers, number) != null;
}

fn isNone(text: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, text, "."), "none");
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn undecorated(arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
    const start = std.mem.trimStart(u8, line, "#-*> \t");
    if (std.mem.find(u8, start, "**") == null) return start;
    return std.mem.replaceOwned(u8, arena, start, "**", "");
}

fn turnNumber(plain: []const u8) ?usize {
    var rest = std.mem.trim(u8, plain, "[]: ");
    if (!startsWithIgnoreCase(rest, turn_label ++ " ")) return null;
    rest = std.mem.trimStart(u8, rest[turn_label.len..], "[ ");
    const in_progress = "in progress";
    if (startsWithIgnoreCase(rest, in_progress)) return if (endsHeading(rest[in_progress.len..])) 0 else null;
    const digits = for (rest, 0..) |c, index| {
        if (!std.ascii.isDigit(c)) break index;
    } else rest.len;
    if (digits == 0 or !endsHeading(rest[digits..])) return null;
    const number = std.fmt.parseUnsigned(usize, rest[0..digits], 10) catch return null;
    return if (number > 0) number else null;
}

fn endsHeading(rest: []const u8) bool {
    const after = std.mem.trimStart(u8, rest, " ");
    for ([_][]const u8{ "(", ":", "]", "\u{2013}", "\u{2014}", "-" }) |mark| {
        if (std.mem.startsWith(u8, after, mark)) return true;
    }
    return after.len == 0;
}

fn inBetweenRest(plain: []const u8) ?[]const u8 {
    for ([_][]const u8{ in_between_label, "In-between:" }) |label| {
        if (startsWithIgnoreCase(plain, label)) return std.mem.trim(u8, plain[label.len..], " ");
    }
    return null;
}

fn earlierRest(plain: []const u8) ?[]const u8 {
    for ([_][]const u8{ "Earlier summary", "Earlier" }) |heading| {
        if (!startsWithIgnoreCase(plain, heading)) continue;
        const after = plain[heading.len..];
        if (after.len == 0) return after;
        if (after[0] == ':') return std.mem.trim(u8, after[1..], " ");
    }
    return null;
}

pub const Section = enum { rules, facts, decisions, status, open, earlier };

const section_headings = [_]struct { name: []const u8, section: Section }{
    .{ .name = "Rules of the session", .section = .rules },
    .{ .name = "Facts of the session", .section = .facts },
    .{ .name = "Status and open", .section = .status },
    .{ .name = "Rules", .section = .rules },
    .{ .name = "Facts", .section = .facts },
    .{ .name = "Decisions", .section = .decisions },
    .{ .name = "Status", .section = .status },
    .{ .name = "Open", .section = .open },
};

const SectionHeading = struct { section: Section, rest: []const u8 };

fn sectionHeading(plain: []const u8) ?SectionHeading {
    for (section_headings) |heading| {
        if (!startsWithIgnoreCase(plain, heading.name)) continue;
        const after = plain[heading.name.len..];
        if (after.len == 0) return .{ .section = heading.section, .rest = after };
        if (after[0] == ':') return .{ .section = heading.section, .rest = std.mem.trim(u8, after[1..], " ") };
    }
    return null;
}

pub const LineStart = union(enum) {
    tools: struct { first: usize, last: usize },
    section: Section,
};

pub fn lineStart(arena: Allocator, line: []const u8) Allocator.Error!?LineStart {
    const plain = try undecorated(arena, std.mem.trim(u8, line, " \t\r"));
    if (toolNote(plain)) |note| return .{ .tools = .{ .first = note.number, .last = @max(note.number, note.last) } };
    if (earlierRest(plain) != null) return .{ .section = .earlier };
    if (sectionHeading(plain)) |heading| return .{ .section = heading.section };
    return null;
}

const ToolNote = struct {
    number: usize,
    last: usize = 0,
    text: []const u8,
};

fn toolNote(plain: []const u8) ?ToolNote {
    var rest = plain;
    const number = toolNumber(&rest) orelse return null;
    var last: usize = 0;
    var after = std.mem.trimStart(u8, rest, " ");
    for ([_][]const u8{ "\u{2013}", "\u{2014}", "-", "to " }) |dash| {
        if (!std.mem.startsWith(u8, after, dash)) continue;
        var end = std.mem.trimStart(u8, after[dash.len..], " ");
        if (toolNumber(&end)) |range_end| if (range_end > number) {
            last = range_end;
            after = std.mem.trimStart(u8, end, " ");
        };
        break;
    }
    while (after.len > 0 and (after[0] == '(' or after[0] == '[')) {
        const close = std.mem.findScalar(u8, after, if (after[0] == '(') ')' else ']') orelse return null;
        after = std.mem.trimStart(u8, after[close + 1 ..], " ");
    }
    for ([_][]const u8{ ":", "-", "\u{2014}", "\u{2013}" }) |separator| {
        if (std.mem.startsWith(u8, after, separator)) return .{ .number = number, .last = last, .text = std.mem.trim(u8, after[separator.len..], " ") };
    }
    return null;
}

fn toolNumber(text: *[]const u8) ?usize {
    const start = text.*;
    if (start.len < 2 or start[0] != 'T') return null;
    var digits: usize = 1;
    while (digits < start.len and std.ascii.isDigit(start[digits])) digits += 1;
    if (digits == 1) return null;
    const number = std.fmt.parseUnsigned(usize, start[1..digits], 10) catch return null;
    text.* = start[digits..];
    return number;
}

fn isToolsLabel(plain: []const u8) bool {
    return startsWithIgnoreCase(plain, "T:") or startsWithIgnoreCase(plain, "Tools:");
}

fn copiesReplaced(rest: []const u8) bool {
    const line = std.mem.trimEnd(u8, rest, " .");
    const at = std.mem.findLast(u8, line, checkpoint.replaced_mark) orelse return false;
    const tail = line[at + checkpoint.replaced_mark.len ..];
    return tail.len > 1 and tail[tail.len - 1] == ')' and checkpoint.isEntryId(tail[0 .. tail.len - 1]);
}

fn entryRest(item: Item) []const u8 {
    const at = std.mem.find(u8, item.text, item.id).?;
    const rest = item.text[at + item.id.len ..];
    return if (std.mem.startsWith(u8, rest, "**")) rest[2..] else rest;
}

const Item = struct {
    id: []const u8,
    text: []const u8,
};

fn items(arena: Allocator, text: []const u8) Allocator.Error![]const Item {
    var out: std.ArrayList(Item) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const line_end = std.mem.findScalarPos(u8, text, at, '\n') orelse text.len;
        const id = itemId(text[at..line_end]) orelse {
            at = line_end + 1;
            continue;
        };
        var end = line_end;
        while (end < text.len) {
            const next_end = std.mem.findScalarPos(u8, text, end + 1, '\n') orelse text.len;
            const next = text[end + 1 .. next_end];
            const continues = next.len > 0 and (next[0] == ' ' or next[0] == '\t') and std.mem.trim(u8, next, " \t").len > 0 and itemId(next) == null;
            if (!continues) break;
            end = next_end;
        }
        try out.append(arena, .{ .id = id, .text = text[at..end] });
        at = end + 1;
    }
    return out.items;
}

fn itemId(line: []const u8) ?[]const u8 {
    var rest = std.mem.trimStart(u8, line, " \t");
    while (true) {
        if (std.mem.startsWith(u8, rest, "- ") or std.mem.startsWith(u8, rest, "* ")) {
            rest = rest[2..];
        } else if (rest.len >= 3 and rest[0] == '[' and rest[2] == ']') {
            rest = std.mem.trimStart(u8, rest[3..], " ");
        } else if (std.mem.startsWith(u8, rest, "**")) {
            rest = rest[2..];
        } else break;
    }
    if (rest.len < 3 or std.mem.findScalar(u8, entry_kinds, rest[0]) == null) return null;
    var digits: usize = 1;
    while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
    if (digits == 1) return null;
    var after = rest[digits..];
    if (std.mem.startsWith(u8, after, "**")) after = after[2..];
    after = std.mem.trimStart(u8, after, " ");
    while (after.len > 0 and (after[0] == '(' or after[0] == '[')) {
        const close = std.mem.findScalar(u8, after, if (after[0] == '(') ')' else ']') orelse return null;
        after = std.mem.trimStart(u8, after[close + 1 ..], " ");
    }
    if (after.len == 0 or std.mem.findScalar(u8, ":.)", after[0]) == null) return null;
    return rest[0..digits];
}

pub const Call = struct {
    number: usize,
    name: []const u8,
    arguments: []const u8,
};

pub fn addUsed(arena: Allocator, earlier: []const checkpoint.Used, calls: []const Call, toolbox_name: ?[]const u8) Allocator.Error![]const checkpoint.Used {
    var list: std.ArrayList(checkpoint.Used) = .empty;
    for (earlier) |entry| {
        var copy = entry;
        copy.name = try arena.dupe(u8, entry.name);
        try list.append(arena, copy);
    }
    for (calls) |call| {
        const found = try usedBy(arena, call, toolbox_name) orelse continue;
        const entry = for (list.items) |*existing| {
            if (existing.kind == found.kind and std.mem.eql(u8, existing.name, found.name)) break existing;
        } else {
            try list.append(arena, .{ .kind = found.kind, .name = found.name, .first_tool = call.number, .last_tool = call.number });
            continue;
        };
        entry.calls += 1;
        entry.last_tool = call.number;
    }
    return list.items;
}

const Found = struct { kind: checkpoint.Used.Kind, name: []const u8 };

fn usedBy(arena: Allocator, call: Call, toolbox_name: ?[]const u8) Allocator.Error!?Found {
    if (toolbox_name != null and std.mem.eql(u8, call.name, toolbox_name.?)) {
        if (try stringArgument(arena, call.arguments, "run")) |tool| {
            return if (types.isMcpToolName(tool)) .{ .kind = .mcp, .name = tool } else null;
        }
        const opened = try stringArgument(arena, call.arguments, "open") orelse return null;
        if (types.isMcpToolName(opened)) return null;
        const resource = try stringArgument(arena, call.arguments, "resource") orelse "";
        const name = if (resource.len == 0) opened else try arena.print("{s} {s}", .{ opened, resource });
        return .{ .kind = .skill, .name = name };
    }
    if (std.mem.eql(u8, call.name, "skill")) {
        const location = try stringArgument(arena, call.arguments, "location") orelse return null;
        const resource = try stringArgument(arena, call.arguments, "resource") orelse "";
        const name = if (resource.len == 0) location else try arena.print("{s} {s}", .{ location, resource });
        return .{ .kind = .skill, .name = name };
    }
    if (std.mem.eql(u8, call.name, "mcp_features")) {
        const server = try stringArgument(arena, call.arguments, "server") orelse "";
        const action = try stringArgument(arena, call.arguments, "action") orelse "";
        return .{ .kind = .mcp, .name = try arena.print("mcp_features {s} {s}", .{ server, action }) };
    }
    if (types.isMcpToolName(call.name) and !std.mem.eql(u8, call.name, "mcp_select_tool")) {
        return .{ .kind = .mcp, .name = try arena.dupe(u8, call.name) };
    }
    return null;
}

fn stringArgument(arena: Allocator, arguments: []const u8, field: []const u8) Allocator.Error!?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .object) return null;
    const found = value.object.get(field) orelse return null;
    return if (found == .string) found.string else null;
}

const testing = std.testing;
