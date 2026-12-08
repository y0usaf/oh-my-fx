const std = @import("std");
const checkpoint = @import("checkpoint.zig");
const ledger = @import("ledger.zig");

const Allocator = std.mem.Allocator;

pub const Record = struct {
    number: usize,
    text: []const u8,
    first_tool: usize = 0,
    last_tool: usize = 0,
    failed: bool = false,
};

pub const Sources = struct {
    turn_count: usize,
    tool_count: usize,
    turns: []const Record,
    tools: []const Record,
    users: []const []const u8,
    kept: []const []const u8 = &.{},
    highest: [checkpoint.entry_kinds.len]usize = @splat(0),
};

pub const Counts = struct {
    marked: usize = 0,
    no_source: usize = 0,
    missing_ids: usize = 0,
    unfound_values: usize = 0,
    bad_replaces: usize = 0,
    unquoted: usize = 0,
    failed_as_success: usize = 0,
};

const max_values = 16;

pub fn check(arena: Allocator, written: ledger.Written, earlier: []const checkpoint.Entry, sources: Sources, counts: *Counts) Allocator.Error!ledger.Written {
    var everything: std.ArrayList([]const u8) = .empty;
    for (sources.turns) |record| try everything.append(arena, record.text);
    for (sources.tools) |record| try everything.append(arena, record.text);
    try everything.appendSlice(arena, sources.users);
    try everything.appendSlice(arena, sources.kept);
    const all = everything.items;
    var result = written;

    const works = try arena.alloc(ledger.Note, written.works.len);
    for (works, written.works) |*slot, note| {
        var problems: Problems = .{};
        try checkCitations(arena, &problems, note.text, sources, counts);
        try checkValues(arena, &problems, note.text, all, counts);
        slot.* = .{ .number = note.number, .text = try problems.mark(arena, note.text, counts) };
    }
    result.works = works;

    const tools = try arena.alloc(ledger.Note, written.tools.len);
    for (tools, written.tools) |*slot, note| {
        var problems: Problems = .{};
        try checkCitations(arena, &problems, note.text, sources, counts);
        try checkValues(arena, &problems, note.text, all, counts);
        const cited = try citations(arena, note.text);
        const shared = cited.len > 0 and cited[0].first == note.number and cited[0].last > note.number;
        if (!shared) try checkFailedCall(arena, &problems, note.text, note.number, sources.tools, counts);
        slot.* = .{ .number = note.number, .text = try problems.mark(arena, note.text, counts) };
    }
    result.tools = tools;

    const entries = try arena.alloc(checkpoint.Entry, written.entries.len);
    for (entries, written.entries, 0..) |*slot, entry, index| {
        var problems: Problems = .{};
        const cited = try citations(arena, entry.text);
        const sourced = cited.len > 0 or std.ascii.findIgnoreCase(entry.text, "turn in progress") != null;
        if (!sourced) {
            counts.no_source += 1;
            try problems.add(arena, "no source", .{});
        }
        try checkCitations(arena, &problems, entry.text, sources, counts);
        if (entry.id[0] != 'R') if (onlyTool(cited)) |number| try checkFailedCall(arena, &problems, entry.text, number, sources.tools, counts);
        if (entry.id[0] == 'R') {
            try checkQuote(arena, &problems, entry.text, sources.users, counts);
        } else if (namesThisCompaction(cited, sources)) {
            try checkValues(arena, &problems, entry.text, all, counts);
        }
        for (try checkpoint.replacedIds(arena, entry.text)) |id| {
            const exists = hasEntry(earlier, id) or hasEntry(written.entries[0..index], id) or checkpoint.wasUsed(id, sources.highest);
            if (!exists) {
                counts.bad_replaces += 1;
                try problems.add(arena, "replaces {s}, which does not exist", .{id});
            }
        }
        slot.* = .{ .id = entry.id, .text = try problems.mark(arena, entry.text, counts) };
    }
    result.entries = entries;
    return result;
}

const Problems = struct {
    text: std.ArrayList(u8) = .empty,

    fn add(self: *Problems, arena: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        if (self.text.items.len > 0) try self.text.appendSlice(arena, "; ");
        try self.text.print(arena, fmt, args);
    }

    fn mark(self: Problems, arena: Allocator, text: []const u8, counts: *Counts) Allocator.Error![]const u8 {
        if (self.text.items.len == 0) return text;
        counts.marked += 1;
        return std.mem.concat(arena, u8, &.{ text, checkpoint.check_mark, self.text.items, "]" });
    }
};

fn hasEntry(entries: []const checkpoint.Entry, id: []const u8) bool {
    for (entries) |entry| if (std.mem.eql(u8, entry.id, id)) return true;
    return false;
}

const Citation = struct { kind: u8, first: usize, last: usize };

fn citations(arena: Allocator, text: []const u8) Allocator.Error![]const Citation {
    var out: std.ArrayList(Citation) = .empty;
    var at: usize = 0;
    while (at < text.len) : (at += 1) {
        const turn_word = "turn ";
        if ((at == 0 or !isWordByte(text[at - 1])) and std.ascii.startsWithIgnoreCase(text[at..], turn_word)) {
            var end = at + turn_word.len;
            if (readNumber(text, &end)) |number| if (end >= text.len or !isWordByte(text[end])) {
                try out.append(arena, .{ .kind = 'M', .first = number, .last = number });
                at = end - 1;
                continue;
            };
        }
        const kind = text[at];
        if ((kind != 'M' and kind != 'T') or (at > 0 and isWordByte(text[at - 1]))) continue;
        var end = at + 1;
        const first = readNumber(text, &end) orelse continue;
        if (end < text.len and isWordByte(text[end])) continue;
        var last = first;
        for ([_][]const u8{ "\u{2013}", "-", " to " }) |dash| {
            if (!std.mem.startsWith(u8, text[end..], dash)) continue;
            var range_end = end + dash.len;
            if (range_end < text.len and text[range_end] == kind) range_end += 1;
            const upper = readNumber(text, &range_end) orelse break;
            if (upper > first and (range_end >= text.len or !isWordByte(text[range_end]))) {
                last = upper;
                end = range_end;
            }
            break;
        }
        try out.append(arena, .{ .kind = kind, .first = first, .last = last });
        at = end - 1;
    }
    return out.items;
}

fn readNumber(text: []const u8, at: *usize) ?usize {
    const start = at.*;
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == start) return null;
    const value = std.fmt.parseUnsigned(usize, text[start..end], 10) catch return null;
    at.* = end;
    return value;
}

fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn checkCitations(arena: Allocator, problems: *Problems, text: []const u8, sources: Sources, counts: *Counts) Allocator.Error!void {
    for (try citations(arena, text)) |citation| {
        const count = if (citation.kind == 'M') sources.turn_count else sources.tool_count;
        if (citation.first == 0 or citation.last > count) {
            counts.missing_ids += 1;
            try problems.add(arena, "{c}{d} does not exist", .{ citation.kind, if (citation.first == 0) 0 else citation.last });
        }
    }
}

fn namesThisCompaction(cited: []const Citation, sources: Sources) bool {
    for (cited) |citation| {
        const records = if (citation.kind == 'M') sources.turns else sources.tools;
        if (findRecord(records, citation.first) != null or findRecord(records, citation.last) != null) return true;
    }
    return false;
}

fn findRecord(records: []const Record, wanted: usize) ?Record {
    var low: usize = 0;
    var high: usize = records.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (records[middle].number == wanted) return records[middle];
        if (records[middle].number < wanted) low = middle + 1 else high = middle;
    }
    return null;
}

fn checkValues(arena: Allocator, problems: *Problems, text: []const u8, all: []const []const u8, counts: *Counts) Allocator.Error!void {
    var missing: std.ArrayList(u8) = .empty;
    for (try values(arena, text)) |value| {
        if (try foundIn(arena, value, all)) continue;
        const code = std.mem.find(u8, text, try std.mem.concat(arena, u8, &.{ "`", value, "`" })) != null;
        if (code and namesFound(value, all)) continue;
        counts.unfound_values += 1;
        if (missing.items.len > 0) try missing.appendSlice(arena, ", ");
        try missing.appendSlice(arena, value);
    }
    if (missing.items.len > 0) try problems.add(arena, "not in the saved turns or tool calls: {s}", .{missing.items});
}

fn values(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try spans(arena, &out, text, "`", "`", " ");
    try spans(arena, &out, text, "\"", "\"", closing_punctuation);
    try spans(arena, &out, text, "\u{201c}", "\u{201d}", closing_punctuation);
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |raw| {
        if (out.items.len >= max_values) break;
        const word = trimmedWord(raw);
        if (word.len < 3 or !exactLooking(word) or containsValue(out.items, word)) continue;
        try out.append(arena, word);
    }
    return out.items;
}

const closing_punctuation = " ,.;:!?";

fn spans(arena: Allocator, out: *std.ArrayList([]const u8), text: []const u8, open: []const u8, close: []const u8, end_trim: []const u8) Allocator.Error!void {
    var at: usize = 0;
    while (out.items.len < max_values) {
        const start = (std.mem.findPos(u8, text, at, open) orelse return) + open.len;
        const stop = std.mem.findPos(u8, text, start, close) orelse return;
        at = stop + close.len;
        const inner = std.mem.trimEnd(u8, std.mem.trimStart(u8, text[start..stop], " "), end_trim);
        if (inner.len >= 2 and inner.len <= 200 and !containsValue(out.items, inner)) try out.append(arena, inner);
    }
}

fn containsValue(list: []const []const u8, value: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
}

fn trimmedWord(word: []const u8) []const u8 {
    const marks = [_][]const u8{ "\u{201c}", "\u{201d}", "\u{2018}", "\u{2019}", "\u{2026}" };
    var rest = word;
    while (true) {
        const before = rest.len;
        rest = std.mem.trim(u8, rest, ".,;:!?()[]{}<>\"'`*");
        for (marks) |mark| {
            if (std.mem.startsWith(u8, rest, mark)) rest = rest[mark.len..];
            if (std.mem.endsWith(u8, rest, mark)) rest = rest[0 .. rest.len - mark.len];
        }
        if (rest.len == before) return rest;
    }
}

fn exactLooking(word: []const u8) bool {
    if (isIdList(word)) return false;
    var run: usize = 0;
    var longest_run: usize = 0;
    var dotted_digits = false;
    for (word, 0..) |byte, index| {
        if (std.ascii.isDigit(byte)) {
            run += 1;
            longest_run = @max(longest_run, run);
        } else run = 0;
        if (byte == '.' and index > 0 and index + 1 < word.len and std.ascii.isDigit(word[index - 1]) and std.ascii.isDigit(word[index + 1])) dotted_digits = true;
    }
    if (longest_run >= 3 or dotted_digits) return true;
    if (word[0] == '/' or word[0] == '~' or std.mem.startsWith(u8, word, "./") or std.mem.find(u8, word, "://") != null) return true;
    const name = fileName(word);
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
    const extension = name[dot + 1 ..];
    if (dot == 0 or extension.len < 2 or extension.len > 6) return false;
    for (extension) |byte| if (!std.ascii.isAlphanumeric(byte)) return false;
    return std.ascii.isAlphanumeric(name[0]) or name[0] == '_';
}

fn fileName(path: []const u8) []const u8 {
    var name = path[if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0..];
    if (std.mem.findScalar(u8, name, ':')) |colon| name = name[0..colon];
    return name;
}

fn isIdList(word: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, word, ",/");
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (!isId(part)) return false;
    }
    return count > 0;
}

fn isId(word: []const u8) bool {
    if (word.len < 2 or std.mem.findScalar(u8, "MT" ++ checkpoint.entry_kinds, word[0]) == null or !std.ascii.isDigit(word[1])) return false;
    var at: usize = 1;
    while (at < word.len and std.ascii.isDigit(word[at])) at += 1;
    if (at == word.len) return true;
    const rest = word[at..];
    const dash: usize = if (std.mem.startsWith(u8, rest, "\u{2013}")) 3 else if (rest[0] == '-') 1 else return false;
    var upper = rest[dash..];
    if (upper.len > 0 and upper[0] == word[0]) upper = upper[1..];
    if (upper.len == 0) return false;
    for (upper) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn foundIn(arena: Allocator, value: []const u8, texts: []const []const u8) Allocator.Error!bool {
    if (anyHas(texts, value)) return true;
    const path = std.mem.findScalar(u8, value, ' ') == null and
        (std.mem.findScalar(u8, value, '/') != null or std.mem.findScalar(u8, fileName(value), '.') != null);
    if (path) {
        const tail = pathTail(value);
        if (tail.len >= 4 and tail.len < value.len and anyHas(texts, tail)) return true;
    }
    const numeric = try numericPart(arena, value) orelse return false;
    return numeric.len >= 3 and !std.mem.eql(u8, numeric, value) and anyHas(texts, numeric);
}

fn pathTail(path: []const u8) []const u8 {
    const name_start = if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0;
    const end = std.mem.findScalarPos(u8, path, name_start, ':') orelse path.len;
    const trimmed = path[0..end];
    const last = std.mem.findScalarLast(u8, trimmed, '/') orelse return trimmed;
    const before = std.mem.findScalarLast(u8, trimmed[0..last], '/') orelse return trimmed;
    return trimmed[before + 1 ..];
}

fn namesFound(code: []const u8, texts: []const []const u8) bool {
    var names: usize = 0;
    var start: usize = 0;
    for (code, 0..) |byte, index| {
        if (isWordByte(byte)) {
            if (index + 1 < code.len and isWordByte(code[index + 1])) continue;
            const name = code[start .. index + 1];
            start = index + 1;
            if (name.len < 3) continue;
            if (!anyHas(texts, name)) return false;
            names += 1;
        } else start = index + 1;
    }
    return names > 0;
}

fn anyHas(texts: []const []const u8, value: []const u8) bool {
    for (texts) |text| if (std.ascii.findIgnoreCase(text, value) != null) return true;
    return false;
}

fn numericPart(arena: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    const start = for (value, 0..) |byte, index| {
        if (std.ascii.isDigit(byte)) break index;
    } else return null;
    var out: std.ArrayList(u8) = .empty;
    for (value[start..]) |byte| {
        if (std.ascii.isDigit(byte) or byte == '.') {
            try out.append(arena, byte);
        } else if (byte != ',') break;
    }
    return std.mem.trimEnd(u8, out.items, ".");
}

fn packedWordsLen(comptime words: anytype) usize {
    comptime var total: usize = 0;
    inline for (words) |w| total += 1 + w.len;
    return total;
}

fn packWords(comptime words: anytype) [packedWordsLen(words)]u8 {
    var buf: [packedWordsLen(words)]u8 = undefined;
    comptime var offset: usize = 0;
    inline for (words) |w| {
        buf[offset] = w.len;
        offset += 1;
        @memcpy(buf[offset..][0..w.len], w);
        offset += w.len;
    }
    return buf;
}

fn containsPackedIgnoreCase(packed_bytes: []const u8, target: []const u8) bool {
    var offset: usize = 0;
    while (offset < packed_bytes.len) {
        const len = packed_bytes[offset];
        offset += 1;
        const word = packed_bytes[offset..][0..len];
        offset += len;
        if (std.ascii.eqlIgnoreCase(target, word)) return true;
    }
    return false;
}

const success_words = packWords(.{ "pass", "passed", "passes", "passing", "succeeded", "success", "successful", "successfully", "works", "worked", "green" });
const failure_words = packWords(.{ "fail", "failed", "fails", "failing", "failure", "error", "errors", "broke", "broken", "crash", "crashed", "not", "no", "timeout", "rejected", "denied", "missing", "exit", "nonzero" });

fn checkFailedCall(arena: Allocator, problems: *Problems, text: []const u8, number: usize, tools: []const Record, counts: *Counts) Allocator.Error!void {
    const record = findRecord(tools, number) orelse return;
    if (!record.failed or !callsSuccess(text)) return;
    counts.failed_as_success += 1;
    try problems.add(arena, "T{d} failed", .{number});
}

fn onlyTool(cited: []const Citation) ?usize {
    var found: ?usize = null;
    for (cited) |citation| {
        if (citation.kind != 'T') continue;
        if (found != null or citation.last != citation.first) return null;
        found = citation.first;
    }
    return found;
}

fn callsSuccess(note: []const u8) bool {
    var saw_success = false;
    var words = std.mem.tokenizeAny(u8, note, " \t\r\n.,;:!?()[]\"'`-");
    while (words.next()) |word| {
        if (containsPackedIgnoreCase(&failure_words, word)) return false;
        if (containsPackedIgnoreCase(&success_words, word)) saw_success = true;
    }
    return saw_success;
}

fn checkQuote(arena: Allocator, problems: *Problems, rule: []const u8, users: []const []const u8, counts: *Counts) Allocator.Error!void {
    var at: usize = 0;
    var quotes: usize = 0;
    while (quote(rule, at)) |found| {
        at = found.end;
        const phrase = try normalized(arena, std.mem.trimEnd(u8, found.text, closing_punctuation));
        if (phrase.len == 0) continue;
        quotes += 1;
        const present = for (users) |user| {
            if (hasNormalized(user, phrase)) break true;
        } else false;
        if (!present) {
            counts.unquoted += 1;
            return problems.add(arena, "not the user's exact words", .{});
        }
    }
    if (quotes == 0) {
        counts.unquoted += 1;
        try problems.add(arena, "no quote of the user's words", .{});
    }
}

const Quote = struct { text: []const u8, end: usize };

fn quote(text: []const u8, from: usize) ?Quote {
    const opens = [_][]const u8{ "\"", "\u{201c}" };
    const closes = [_][]const u8{ "\"", "\u{201d}" };
    var best: ?Quote = null;
    var best_start: usize = text.len;
    for (opens, closes) |open, close| {
        const start = std.mem.findPos(u8, text, from, open) orelse continue;
        if (start >= best_start) continue;
        const inner = start + open.len;
        const stop = std.mem.findPos(u8, text, inner, close) orelse continue;
        best_start = start;
        best = .{ .text = text[inner..stop], .end = stop + close.len };
    }
    return best;
}

fn normalized(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, text.len);
    var len: usize = 0;
    for (text) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            if (len > 0 and out[len - 1] != ' ') {
                out[len] = ' ';
                len += 1;
            }
        } else {
            out[len] = std.ascii.toLower(byte);
            len += 1;
        }
    }
    return std.mem.trimEnd(u8, out[0..len], " ");
}

fn hasNormalized(text: []const u8, phrase: []const u8) bool {
    std.debug.assert(phrase.len > 0 and phrase[0] != ' ');
    const first_word = phrase[0 .. std.mem.findScalar(u8, phrase, ' ') orelse phrase.len];
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, first_word)) |start| : (from = start + 1) {
        if (matchesAt(text, start, phrase)) return true;
    }
    return false;
}

fn matchesAt(text: []const u8, start: usize, phrase: []const u8) bool {
    var at = start;
    for (phrase) |want| {
        if (at >= text.len) return false;
        if (want == ' ') {
            if (!std.ascii.isWhitespace(text[at])) return false;
            while (at < text.len and std.ascii.isWhitespace(text[at])) at += 1;
        } else {
            if (std.ascii.toLower(text[at]) != want) return false;
            at += 1;
        }
    }
    return true;
}

const testing = std.testing;
