const std = @import("std");
const ascii_case = @import("../../shared/ascii_case.zig");
const language_script = @import("../../shared/language_script.zig");
const packed_words = @import("../../shared/packed_words.zig");

const minimum_letters: usize = 5;
const minimum_unexpected_prose_letters: usize = 8;
const unexpected_share_denominator: usize = 5;
const minimum_clause_words: usize = 3;
pub const probe_limit_bytes: usize = 4096;

pub const Script = language_script.Script;
pub const Evidence = language_script.Profile;

pub const Decision = enum {
    accept,
    accept_without_prose,
    retry_once,
    fail_without_commit,
    undecidable,
};

pub const DecisionInput = struct {
    expected: ?Script,
    candidate: Evidence,
    correction_attempted: bool = false,
    has_tool_calls: bool = false,
    cancelled: bool = false,
};

pub fn evidence(text: []const u8) Evidence {
    if (!std.unicode.utf8ValidateSlice(text)) return .{ .script = null, .letters = 0, .dominant_letters = 0 };
    const profiles = language_script.profile_prose_pair(text);
    const observed = profiles.all;
    const non_latin = profiles.non_latin;
    if (non_latin.script) |script| {
        if (non_latin.dominant_letters >= minimum_unexpected_prose_letters and
            non_latin.dominant_letters >= minimum_unexpected_share(observed.letters) and
            !language_script.prose_word_matches(text, &is_english_word))
        {
            return .{ .script = script, .letters = non_latin.letters, .dominant_letters = non_latin.dominant_letters };
        }
    }
    const observed_script = observed.script orelse return unclear(observed);
    if (observed_script != Script.latin or observed.letters < minimum_letters) return unclear(observed);
    return latin_evidence(observed.letters, observed.dominant_letters);
}

fn minimum_unexpected_share(letters: usize) usize {
    return @divCeil(letters, unexpected_share_denominator);
}

fn unclear(profile: Evidence) Evidence {
    return .{ .script = null, .letters = profile.letters, .dominant_letters = profile.dominant_letters };
}

fn latin_evidence(letters: usize, dominant_letters: usize) Evidence {
    const whole_fifths = letters / 5;
    const remainder = letters % 5;
    const required = whole_fifths * 3 + @divCeil(remainder * 3, 5);
    return .{
        .script = if (dominant_letters >= required) Script.latin else null,
        .letters = letters,
        .dominant_letters = dominant_letters,
    };
}

pub noinline fn infer_expectation(prompt: []const u8) ?Script {
    if (!is_plain_ascii(prompt)) return null;
    if (has_enclosing_mark(prompt) or has_single_quote_edge(prompt)) return null;
    if (may_request_language_switch(prompt)) return null;
    if (count_ascii_letters(prompt) < minimum_letters) return null;
    if (!has_authority_word(prompt)) return null;
    if (!every_long_clause_has_english(prompt)) return null;
    return .latin;
}

pub fn decide(input: DecisionInput) Decision {
    if (input.cancelled) return .undecidable;
    const expected = input.expected orelse return .undecidable;
    const actual = input.candidate.script orelse return .undecidable;
    if (actual == expected) return .accept;
    if (input.has_tool_calls) return .accept_without_prose;
    return if (input.correction_attempted) .fail_without_commit else .retry_once;
}

fn is_plain_ascii(text: []const u8) bool {
    for (text) |byte| {
        const printable = byte >= 0x20 and byte <= 0x7E;
        if (!printable and byte != '\t' and byte != '\n' and byte != '\r') return false;
    }
    return true;
}

fn has_enclosing_mark(text: []const u8) bool {
    for (text) |byte| {
        switch (byte) {
            '"', '`', '(', ')', '[', ']', '{', '}', '<', '>' => return true,
            else => {},
        }
    }
    return false;
}

fn has_single_quote_edge(text: []const u8) bool {
    var tokens: Tokens = .{ .text = text };
    while (tokens.next()) |token| {
        if (token[0] == '\'') return true;
        const word = without_trailing_punctuation(token);
        if (word.len > 0 and word[word.len - 1] == '\'') return true;
    }
    return false;
}

const language_switch_signals = packed_words.pack(.{
    "answer in ",
    "respond in ",
    "reply in ",
    "write in ",
    "speak in ",
    "translate",
    " language",
    "chinese",
    "mandarin",
    "cantonese",
    "japanese",
    "korean",
    "russian",
    "ukrainian",
    "bulgarian",
    "arabic",
    "persian",
    "farsi",
    "urdu",
    "hebrew",
    "greek",
    "hindi",
    "marathi",
    "nepali",
    "thai",
    "cyrillic",
    "kanji",
    "kana",
    "hiragana",
    "katakana",
    "hangul",
    "devanagari",
    "bahasa",
});

fn may_request_language_switch(prompt: []const u8) bool {
    var iter: packed_words.Iter = .{ .bytes = &language_switch_signals };
    while (iter.next()) |signal| {
        if (ascii_case.containsIgnoreCase(prompt, signal)) return true;
    }
    return false;
}

fn count_ascii_letters(text: []const u8) usize {
    var count: usize = 0;
    for (text) |byte| {
        if (std.ascii.isAlphabetic(byte)) count += 1;
    }
    return count;
}

fn has_authority_word(text: []const u8) bool {
    var tokens: Tokens = .{ .text = text };
    while (tokens.next()) |token| {
        if (is_authority_word(without_trailing_punctuation(token))) return true;
    }
    return false;
}

fn every_long_clause_has_english(text: []const u8) bool {
    var clause: EnglishClauseCount = .{};
    var tokens: Tokens = .{ .text = text };
    while (tokens.next()) |token| {
        if (tokens.line_break and !clause.close()) return false;
        clause.add(token);
        if (ends_clause(token) and !clause.close()) return false;
    }
    return clause.close();
}

const EnglishClauseCount = struct {
    words: usize = 0,
    has_english: bool = false,

    fn add(self: *EnglishClauseCount, token: []const u8) void {
        if (!has_ascii_letter(token)) return;
        self.words += 1;
        if (is_english_word(without_trailing_punctuation(token))) self.has_english = true;
    }

    fn close(self: *EnglishClauseCount) bool {
        const passes = self.words < minimum_clause_words or self.has_english;
        self.* = .{};
        return passes;
    }
};

const Tokens = struct {
    text: []const u8,
    index: usize = 0,
    line_break: bool = false,

    fn next(self: *Tokens) ?[]const u8 {
        self.line_break = false;
        while (self.index < self.text.len and is_separator(self.text[self.index])) : (self.index += 1) {
            if (self.text[self.index] == '\n' or self.text[self.index] == '\r') self.line_break = true;
        }
        if (self.index == self.text.len) return null;
        const start = self.index;
        while (self.index < self.text.len and !is_separator(self.text[self.index])) : (self.index += 1) {}
        return self.text[start..self.index];
    }
};

fn is_separator(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn ends_clause(token: []const u8) bool {
    return switch (token[token.len - 1]) {
        '.', '!', '?', ';', ':' => true,
        else => false,
    };
}

fn is_trailing_punctuation(byte: u8) bool {
    return switch (byte) {
        '.', ',', '!', '?', ';', ':' => true,
        else => false,
    };
}

fn without_trailing_punctuation(token: []const u8) []const u8 {
    var end = token.len;
    while (end > 0 and is_trailing_punctuation(token[end - 1])) end -= 1;
    return token[0..end];
}

fn has_ascii_letter(token: []const u8) bool {
    for (token) |byte| {
        if (std.ascii.isAlphabetic(byte)) return true;
    }
    return false;
}

const authority_words_src = [_][]const u8{
    "the",    "this", "that", "these", "those",  "you",   "your",
    "please", "what", "why",  "how",   "should", "would", "could",
};
const authority_words = packed_words.pack(authority_words_src);

const english_function_words_src = authority_words_src ++ [_][]const u8{
    "and",   "were",  "being",   "its",     "with",    "from",  "if",
    "then",  "does",  "did",     "they",    "their",   "there", "here",
    "our",   "which", "who",     "whose",   "when",    "where", "about",
    "into",  "after", "before",  "some",    "each",    "every", "only",
    "very",  "other", "without", "through", "because", "while", "until",
    "since", "yes",   "she",     "him",     "out",     "up",
};
const english_function_words = packed_words.pack(english_function_words_src);

const english_contractions_src = [_][]const u8{
    "don't",    "doesn't",  "didn't",   "isn't",     "aren't",    "wasn't",
    "weren't",  "won't",    "wouldn't", "couldn't",  "shouldn't", "haven't",
    "hasn't",   "hadn't",   "can't",    "mustn't",   "needn't",   "shan't",
    "let's",    "it's",     "it'd",     "it'll",     "we're",     "we've",
    "we'll",    "we'd",     "they're",  "they've",   "they'll",   "they'd",
    "that's",   "that'll",  "that'd",   "what's",    "what'll",   "what're",
    "who's",    "who'll",   "who're",   "who've",    "who'd",     "there's",
    "there'll", "there'd",  "here's",   "where's",   "how's",     "you're",
    "you've",   "you'll",   "you'd",    "he's",      "he'll",     "he'd",
    "she's",    "she'll",   "she'd",    "should've", "would've",  "could've",
    "must've",  "might've",
};
const english_contractions = packed_words.pack(english_contractions_src);

const capital_i_words = packed_words.pack(.{ "I", "I'm", "I've", "I'll", "I'd" });

fn is_english_word(word: []const u8) bool {
    if (packed_words.contains(&capital_i_words, word)) return true;
    return packed_words.containsIgnoreCase(&english_function_words, word) or
        packed_words.containsIgnoreCase(&english_contractions, word);
}

fn is_authority_word(word: []const u8) bool {
    if (packed_words.containsIgnoreCase(&authority_words, word)) return true;
    const apostrophe = std.mem.findScalar(u8, word, '\'') orelse return false;
    return packed_words.containsIgnoreCase(&english_contractions, word) and
        packed_words.containsIgnoreCase(&authority_words, word[0..apostrophe]);
}
