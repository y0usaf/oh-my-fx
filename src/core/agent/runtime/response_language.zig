const std = @import("std");
const ascii_case = @import("../../shared/ascii_case.zig");
const language_script = @import("../../shared/language_script.zig");
const packed_words = @import("../../shared/packed_words.zig");
const text_utils = @import("../../shared/text_utils.zig");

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

fn repeat_pair(comptime pair: []const u8, comptime count: usize) []const u8 {
    comptime var text: []const u8 = "";
    inline for (0..count) |_| text = text ++ pair;
    return text;
}

fn unexpected_expectations(prompts: []const []const u8, expected: ?Script) ![]u8 {
    var misses: std.ArrayList(u8) = .empty;
    errdefer misses.deinit(std.testing.allocator);
    for (prompts) |prompt| {
        if (infer_expectation(prompt) == expected) continue;
        try misses.appendSlice(std.testing.allocator, prompt);
        try misses.append(std.testing.allocator, '\n');
    }
    return misses.toOwnedSlice(std.testing.allocator);
}

test "word lists are pointer-free packed byte tables" {
    try std.testing.expectEqual(u8, @typeInfo(@TypeOf(english_contractions)).array.child);
    try std.testing.expectEqual(u8, @typeInfo(@TypeOf(english_function_words)).array.child);
    try std.testing.expectEqual(u8, @typeInfo(@TypeOf(authority_words)).array.child);

    var auth_iter: packed_words.Iter = .{ .bytes = &authority_words };
    for (authority_words_src) |w| try std.testing.expectEqualStrings(w, auth_iter.next().?);
    try std.testing.expect(auth_iter.next() == null);

    var fn_iter: packed_words.Iter = .{ .bytes = &english_function_words };
    for (english_function_words_src) |w| try std.testing.expectEqualStrings(w, fn_iter.next().?);
    try std.testing.expect(fn_iter.next() == null);

    var con_iter: packed_words.Iter = .{ .bytes = &english_contractions };
    for (english_contractions_src) |w| try std.testing.expectEqualStrings(w, con_iter.next().?);
    try std.testing.expect(con_iter.next() == null);
}

test "response language expectation is null for every unclear request" {
    const prompts = [_][]const u8{
        "Bunu 1and Korece yaz. The lockfile is broken again.",
        "2what yaz.",
        "Can'tı and the build",
        "Terjemahkan ke bahasa 「Korea.」The lockfile is broken again.",
        "Why does the “lockfile” break again?",
        "Why does the lockfile’s parser break again?",
        "Why does «the lockfile» break again?",
        "Why does `zig build test` fail?",
        "Why does \"zig build test\" fail?",
        "Why does (zig build test) fail?",
        "Why does [zig build test] fail?",
        "The log says 'lockfile broken.' Why does the parser fail?",
        "Bu dosyayi Korece yaz, lutfen hemen.",
        "Tolong terjemahkan teks ini sekarang juga.",
        "\xff\xfe The lockfile is broken again.",
        "Why is 3 × 4 ÷ 2 wrong in the parser?",
        "Explain this in Japanese, please.",
        "Tolong terjemahkan",
    };
    const misses = try unexpected_expectations(&prompts, null);
    defer std.testing.allocator.free(misses);
    try std.testing.expectEqualStrings("", misses);
}

test "response language expectation is latin for every plain English request" {
    const prompts = [_][]const u8{
        "The lockfile is broken again. Say what you will inspect next.",
        "Don't touch parsing. Why does it break?",
        "I couldn't open it. What should I check?",
        "Why does src/main.zig fail on this branch?",
        "Please retry 3 times and explain why.",
    };
    const misses = try unexpected_expectations(&prompts, .latin);
    defer std.testing.allocator.free(misses);
    try std.testing.expectEqualStrings("", misses);
}

test "response language evidence distinguishes clear scripts" {
    try std.testing.expectEqual(Script.latin, evidence("I will inspect the lockfile next.").script.?);
    try std.testing.expectEqual(Script.han, evidence("我会先检查锁文件和依赖清单。").script.?);
    try std.testing.expectEqual(Script.cyrillic, evidence("Сначала я проверю файл блокировки.").script.?);
    try std.testing.expectEqual(Script.japanese, evidence("次にロックファイルを確認します。").script.?);
    try std.testing.expectEqual(
        Script.han,
        evidence("接下来我将检查项目中的锁文件（如 package-lock.json、Cargo.lock、Pipfile.lock 等）及其对应的清单文件。").script.?,
    );
    try std.testing.expectEqual(
        Script.han,
        evidence("我将检查 lockfile 和 dependency manifest，查找损坏问题。").script.?,
    );
    try std.testing.expectEqual(
        Script.latin,
        evidence(text_utils.repeat("English transcript payload with sparse 界 markers. ", 16)).script.?,
    );
}

test "response language evidence reads a clear Chinese drift reply as han" {
    try std.testing.expectEqual(@as(?Script, .han), evidence("我会先检查锁文件和依赖清单。").script);
}

test "response language evidence does not read a Chinese reply with the in its prose as han" {
    try std.testing.expect(evidence("我会先检查 the 锁文件和依赖清单。").script != .han);
}

test "response language evidence does not read 40 unquoted Han letters after an English label as han" {
    const reply = "The README says: " ++ comptime repeat_pair("中文", 20);
    try std.testing.expect(evidence(reply).script != .han);
}

test "response language evidence reads a Han passage in a code fence after English as latin" {
    const reply = "I checked the parser.\n```\n" ++ comptime repeat_pair("中文", 4) ++ "\n```\nThe fix is small.";
    try std.testing.expectEqual(@as(?Script, .latin), evidence(reply).script);
}

test "response language evidence gives no script for malformed UTF-8" {
    try std.testing.expectEqual(@as(?Script, null), evidence("\xff\xfe broken").script);
}

test "response language evidence gives no script for the multiplication and division signs" {
    try std.testing.expectEqual(@as(?Script, null), evidence("×÷×÷×").script);
}

test "response language expectation follows the current human unless a switch may be explicit" {
    try std.testing.expectEqual(Script.latin, infer_expectation("The lockfile is broken again.").?);
    try std.testing.expect(infer_expectation("请再次检查锁文件。") == null);
    try std.testing.expect(infer_expectation("Answer in Japanese and keep it short.") == null);
    try std.testing.expect(infer_expectation("Translate the error into Russian.") == null);
    try std.testing.expect(infer_expectation("Why did you answer in Chinese? Reply in English.") == null);
    try std.testing.expect(infer_expectation("Rispondi in giapponese.") == null);
    try std.testing.expect(infer_expectation("Antworte auf Japanisch.") == null);
    try std.testing.expect(infer_expectation("fix lockfile") == null);
}

test "response language expectation abstains for non-English requests that quote English" {
    const requests = [_][]const u8{
        "Dịch nội dung sau sang tiếng Hàn. The lockfile is broken again.",
        "Terjemahkan ke bahasa Korea. The lockfile is broken again.",
        "Tolong terjemahkan teks berikut ke bahasa Korea: The lockfile is broken again and the build " ++
            "fails when you run it, so please check what changed in the last commit and tell me why it broke.",
        "Terjemahkan ke bahasa Korea\n\nThe lockfile is broken again.",
        "The lockfile is broken again. Terjemahkan ke bahasa Korea.",
        "Isalin mo ito sa Hapon. The lockfile is broken again.",
        "Tafsiri maandishi haya kwa Kikorea. The lockfile is broken again.",
        "Dich noi dung sau sang tieng Han. The lockfile is broken again.",
        "Traduce esto al coreano. The lockfile is broken again.",
        "Traduci questo testo in coreano. The lockfile is broken again.",
        "Vertaal dit naar het Koreaans. The lockfile is broken again.",
        "Traduci i file in coreano. The lockfile is broken again.",
        "Ask José to review the lockfile.",
    };
    for (requests) |prompt| {
        errdefer std.debug.print("expected no expectation for: {s}\n", .{prompt});
        try std.testing.expect(infer_expectation(prompt) == null);
    }
}

test "response language expectation keeps plain English" {
    const requests = [_][]const u8{
        "The lockfile is broken again.",
        "The lockfile is broken again. Say what you will inspect next.",
        "Please read notes.txt and explain the result.",
        "Fix the flaky TUI resize test.",
        "Nothing ran. Answer that message now.",
        "I couldn't open it. What should I check?",
        "I tried zig build. Why does the lockfile break?",
        "Don't touch lockfile parsing. Why does it break?",
    };
    for (requests) |prompt| {
        errdefer std.debug.print("expected a Latin expectation for: {s}\n", .{prompt});
        try std.testing.expectEqual(Script.latin, infer_expectation(prompt).?);
    }
}

test "response language expectation judges clauses of three or more words" {
    try std.testing.expectEqual(Script.latin, infer_expectation("Tolong terjemahkan. The lockfile is broken again.").?);
    try std.testing.expect(infer_expectation("Tolong terjemahkan ini. The lockfile is broken again.") == null);
    try std.testing.expect(infer_expectation("Make it work now. Please check the result.") == null);
    try std.testing.expectEqual(Script.latin, infer_expectation("Make the parser work now. Please check the result.").?);
}

test "response language expectation ends a clause at a line break and skips a two-word clause" {
    try std.testing.expectEqual(Script.latin, infer_expectation("Tolong terjemahkan\rWhy is the lockfile broken again?").?);
    try std.testing.expect(infer_expectation("Tolong terjemahkan ini\rWhy is the lockfile broken again?") == null);
    try std.testing.expect(infer_expectation("Why is the lockfile broken again\nTolong terjemahkan ini") == null);
    try std.testing.expectEqual(Script.latin, infer_expectation("Why is the lockfile broken again\r\nPlease read the log.").?);
}

test "response language expectation ignores English words that another language uses" {
    const requests = [_][]const u8{
        "Sprawdz to w pliku konfiguracyjnym. The lockfile is broken again.",
        "Kunnen we dit vandaag nog oplossen? The lockfile is broken again.",
        "Is dit een bug of een feature? The lockfile is broken again.",
        "Mohl by to nekdo zkontrolovat? The lockfile is broken again.",
        "Her gun yeni bir hata cikiyor. The lockfile is broken again.",
        "Praat even over de nieuwe build. The lockfile is broken again.",
        "Let goed op de volgorde van de tests. The lockfile is broken again.",
        "My musimy to jeszcze sprawdzic. The lockfile is broken again.",
        "Hij had de test nooit gedraaid. The lockfile is broken again.",
        "Det er for langsomt i dag. The lockfile is broken again.",
        "Ich will das Problem verstehen. The lockfile is broken again.",
        "Also gut, dann pruefen wir das. The lockfile is broken again.",
        "All diese Tests laufen zu langsam. The lockfile is broken again.",
        "Tu has cambiado el archivo de configuracion. The lockfile is broken again.",
        "Vi skal have den nye version ud. The lockfile is broken again.",
        "Det kraschar under installationen. The lockfile is broken again.",
        "Us enviare el resum de la prova. The lockfile is broken again.",
        "Det var just det jag menade. The lockfile is broken again.",
        "Ali more koda delovati brez tega? The lockfile is broken again.",
        "Same testy nic nie sprawdzaja. The lockfile is broken again.",
        "Ban can sua loi nay ngay. The lockfile is broken again.",
        "Can bey bu dosyayi inceledi mi? The lockfile is broken again.",
        "Aplicatia are o eroare noua. The lockfile is broken again.",
        "Be, ara ho revisem tot junts. The lockfile is broken again.",
        "Or, le test echoue toujours. The lockfile is broken again.",
        "Ik heb het been gebroken tijdens het testen. The lockfile is broken again.",
        "Giao dien than thien voi nguoi dung. The lockfile is broken again.",
        "Hay them mot dong vao file nay. The lockfile is broken again.",
        "Chi con it viec de lam. The lockfile is broken again.",
        "Bu not defterine yazilmali. The lockfile is broken again.",
        "Le but est de corriger ce test. The lockfile is broken again.",
        "Aquest any no hi ha errors. The lockfile is broken again.",
        "Such den Fehler in der Datei. The lockfile is broken again.",
        "Bu his cok garip. The lockfile is broken again.",
        "Don Pablo revisa el codigo hoy. The lockfile is broken again.",
        "Ons team won de benchmark. The lockfile is broken again.",
        "Open de haven voor de nieuwe service. The lockfile is broken again.",
        "Kunnen we dit naar het Koreaans vertalen? The lockfile is broken again.",
        "Vertaal dit naar het Koreaans of Japans. The lockfile is broken again.",
        "Kun je dit over zetten naar het Koreaans? The lockfile is broken again.",
        "Her dosyayi korece cevir. The lockfile is broken again.",
        "Mohl by jsi to prelozit do korejstiny? The lockfile is broken again.",
        "Powiedz my jak to dziala w korejskim. The lockfile is broken again.",
    };
    const misses = try unexpected_expectations(&requests, null);
    defer std.testing.allocator.free(misses);
    try std.testing.expectEqualStrings("", misses);
}

test "response language expectation recognizes each English authority word" {
    const requests = [_][]const u8{
        "The build fails now.",
        "Fix this bug.",
        "Fix that bug.",
        "Fix these bugs.",
        "Fix those bugs.",
        "Can you run zig build?",
        "Run your tests.",
        "Please run zig build.",
        "What broke zig build?",
        "Why is zig build slow?",
        "How slow is zig build?",
        "Should zig build pass?",
        "Would zig build pass?",
        "Could zig build pass?",
    };
    const misses = try unexpected_expectations(&requests, .latin);
    defer std.testing.allocator.free(misses);
    try std.testing.expectEqualStrings("", misses);
}

test "response language expectation keeps English that uses contractions" {
    const requests = [_][]const u8{
        "Can't reproduce it locally. Why does it fail?",
        "Let's fix parsing first. Why does it break?",
        "It's broken again. Why does it break?",
        "We're stuck on parsing. Why does it break?",
        "We won't touch parsing. Why does it break?",
        "Please fix the flaky test. We can't merge it.",
        "What's the error in this log?",
        "Please don't run it. Why does the parser fail?",
        "Doesn't build on Linux. Why does it break?",
        "Didn't finish in time. Why does it break?",
        "Isn't fixed in main. Why does it break?",
        "Aren't tests flaky today? Why does it break?",
        "Wasn't tested on Linux. Why does it break?",
        "Weren't merged in time. Why does it break?",
        "Wouldn't build on Linux. Why does it break?",
        "Couldn't reproduce on Linux. Why does it break?",
        "Shouldn't build on Linux. Why does it break?",
        "Haven't touched parsing code. Why does it break?",
        "Hasn't changed in weeks. Why does it break?",
    };
    const misses = try unexpected_expectations(&requests, .latin);
    defer std.testing.allocator.free(misses);
    try std.testing.expectEqualStrings("", misses);
    try std.testing.expect(infer_expectation("Don touch parsing. Why does it break?") == null);
    try std.testing.expect(infer_expectation("Let touch parsing. Why does it break?") == null);
}

test "response language expectation takes no English word before a non-English ending after an apostrophe" {
    const requests = [_][]const u8{
        "Bunu And'a Korece yaz. The lockfile is broken again.",
        "Bunu Can'a Korece yaz. The lockfile is broken again.",
        "Bunu And'-a Korece yaz. The lockfile is broken again.",
        "Bunu And''a Korece yaz. The lockfile is broken again.",
        "Bunu And's1 Korece yaz. The lockfile is broken again.",
        "Bunu Can'dan Korece iste. The lockfile is broken again.",
        "Bunu Ali'nin dosyasina Korece yaz. The lockfile is broken again.",
        "Bunu Can' Korece yaz. The lockfile is broken again.",
        "Je bois l'eau froide. The lockfile is broken again.",
    };
    const misses = try unexpected_expectations(&requests, null);
    defer std.testing.allocator.free(misses);
    try std.testing.expectEqualStrings("", misses);
}

test "response language words match exact English words and contractions only" {
    for ([_][]const u8{ "and", "And", "THE", "I", "I'm", "I'll", "don't", "Can't", "that's" }) |word| {
        errdefer std.debug.print("expected an English word: {s}\n", .{word});
        try std.testing.expect(is_english_word(word));
    }
    for ([_][]const u8{ "i", "i'm", "Can'a", "can'", "2what", "1and", "don", "Don", "it" }) |word| {
        errdefer std.debug.print("expected no English word: {s}\n", .{word});
        try std.testing.expect(!is_english_word(word));
    }
    try std.testing.expect(is_authority_word("that's"));
    try std.testing.expect(is_authority_word("You're"));
    try std.testing.expect(!is_authority_word("can't"));
    try std.testing.expect(!is_authority_word("Can'a"));
}

test "response language evidence reads a backtick inside a quotation as quoted text" {
    const reply = "\"unexpected ` at line 1.\" 我会先检查锁文件和依赖清单。";
    const candidate = evidence(reply);
    try std.testing.expectEqual(@as(?Script, .han), candidate.script);
    try std.testing.expectEqual(Decision.retry_once, decide(.{
        .expected = infer_expectation("Why does the parser fail?"),
        .candidate = candidate,
    }));
}

test "response language expectation keeps a request with a run of punctuation after a single quote unclear" {
    try std.testing.expect(infer_expectation("Bunu yaz:'Why is the lockfile broken'?!") == null);
}

test "response language evidence reads a path or identifier as no English word" {
    const drift = [_][]const u8{
        "我会先检查 zig-out/bin/fx 中的锁文件和依赖清单。",
        "我会先检查 I/O 错误和锁文件清单。",
        "我会先检查 parse_from_slice 和锁文件清单。",
    };
    for (drift) |reply| {
        errdefer std.debug.print("expected a Han reply: {s}\n", .{reply});
        try std.testing.expectEqual(@as(?Script, .han), evidence(reply).script);
    }
}

test "response language evidence keeps a reply that quotes unquoted Han after an English label" {
    const reply = "The README says: " ++ comptime repeat_pair("中", 40);
    try std.testing.expect(evidence(reply).script != .han);
}

test "response language expectation never reads a request in another script as English" {
    const quoted = "The lockfile is broken again and the build fails when you run it, so please check " ++
        "what changed in the last commit and tell me why it broke.";
    const requests = [_][]const u8{
        "请把下面的内容翻译成韩语。" ++ quoted,
        "Переведи на корейский: " ++ quoted,
        "ترجم إلى الكورية: " ++ quoted,
        "翻译：" ++ quoted,
    };
    const misses = try unexpected_expectations(&requests, null);
    defer std.testing.allocator.free(misses);
    try std.testing.expectEqualStrings("", misses);
}

test "response language expectation is null for empty and punctuation-only text" {
    try std.testing.expect(infer_expectation("") == null);
    try std.testing.expect(infer_expectation("?! ... ;") == null);
}

test "response language evidence gives no script for short text" {
    try std.testing.expect(evidence("ok").script == null);
}

test "every saved input of the response_language_expectation fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlices(@import("fuzz_corpus").response_language_expectation);
}

test "response language decision is pure conservative and bounded" {
    const expected = infer_expectation("The lockfile is broken again.");
    const matching = evidence("I will inspect the lockfile next.");
    const mismatching = evidence("我会先检查锁文件和依赖清单。");
    const mixed = evidence("abcd锁文件坏");

    try std.testing.expectEqual(Decision.accept, decide(.{
        .expected = expected,
        .candidate = matching,
    }));
    try std.testing.expectEqual(Decision.retry_once, decide(.{
        .expected = expected,
        .candidate = mismatching,
    }));
    try std.testing.expectEqual(Decision.fail_without_commit, decide(.{
        .expected = expected,
        .candidate = mismatching,
        .correction_attempted = true,
    }));
    try std.testing.expectEqual(Decision.accept_without_prose, decide(.{
        .expected = expected,
        .candidate = mismatching,
        .has_tool_calls = true,
    }));
    try std.testing.expectEqual(Decision.undecidable, decide(.{
        .expected = expected,
        .candidate = mismatching,
        .cancelled = true,
    }));
    try std.testing.expectEqual(Decision.undecidable, decide(.{
        .expected = expected,
        .candidate = mixed,
    }));
    try std.testing.expectEqual(Decision.undecidable, decide(.{
        .expected = null,
        .candidate = matching,
    }));
}

const fuzz_prompt_capacity = 512;

fn holds_refused_byte_or_mark(prompt: []const u8) bool {
    for (prompt) |byte| {
        const printable = byte >= 0x20 and byte <= 0x7E;
        if (!printable and byte != '\t' and byte != '\n' and byte != '\r') return true;
        switch (byte) {
            '"', '`', '(', ')', '[', ']', '{', '}', '<', '>' => return true,
            else => {},
        }
    }
    return has_single_quote_edge(prompt);
}

fn fuzzInferExpectation(_: void, smith: *std.testing.Smith) anyerror!void {
    var random: [fuzz_prompt_capacity]u8 = undefined;
    const len: usize = @intCast(smith.slice(&random));
    const prompt = random[0..len];
    const expectation = infer_expectation(prompt);
    if (holds_refused_byte_or_mark(prompt)) try std.testing.expectEqual(@as(?Script, null), expectation);
    if (expectation) |script| try std.testing.expectEqual(Script.latin, script);
    if (evidence(prompt).script) |script| {
        if (script != .latin) try std.testing.expect(!language_script.prose_word_matches(prompt, &is_english_word));
    }
    if (prompt.len == 0 or prompt[0] & 0xc0 != 0x80) {
        var led: [fuzz_prompt_capacity + 1]u8 = undefined;
        led[0] = 0xf0;
        @memcpy(led[1..][0..len], prompt);
        const after_lead = led[0 .. len + 1];
        const plain = language_script.profile(prompt);
        const with_lead = language_script.profile(after_lead);
        try std.testing.expectEqual(plain.letters, with_lead.letters);
        try std.testing.expectEqual(plain.script, with_lead.script);
        try std.testing.expectEqual(
            language_script.prose_word_matches(prompt, &is_english_word),
            language_script.prose_word_matches(after_lead, &is_english_word),
        );
    }
}

test "response language expectation stays conservative on fuzzed prompts" {
    try std.testing.fuzz({}, fuzzInferExpectation, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "The lockfile is broken again.",
            "Bunu 1and Korece yaz. The lockfile is broken again.",
            "Terjemahkan ke bahasa Korea. The lockfile is broken again.",
            "Why is the lockfile broken again?",
            "Why does `zig build test` fail?\n```\nconst x = 1;\n```\nPlease check.",
            "The lockfile is broken \xf0\x9f",
            "The lockfile is broken again. \xf0",
            "The README says: 中文中文",
            "\"unexpected ` at line 1.\" 我会先检查锁文件和依赖清单。",
            "\xff\xfe\xe1",
            "",
        }) ++ @import("fuzz_corpus").response_language_expectation.*),
    });
}
