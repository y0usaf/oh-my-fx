const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");

pub const clear_sequence = "\x1b]9;4;0;0\x1b\\";
const working_sequence = "\x1b]9;4;3;0\x1b\\";
const blocked_sequence = "\x1b]9;4;4;100\x1b\\";
const error_sequence = "\x1b]9;4;2;100\x1b\\";

pub const keepalive_interval_ms: i64 = 5_000;

pub const State = enum {
    clear,
    working,
    blocked,
    @"error",
};

pub const Environment = struct {
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    term_program_version: ?[]const u8 = null,
    lc_terminal: ?[]const u8 = null,
    lc_terminal_version: ?[]const u8 = null,
    wt_session: ?[]const u8 = null,
    conemu_ansi: ?[]const u8 = null,
    conemu_pid: ?[]const u8 = null,
    conemu_task: ?[]const u8 = null,
    kitty_window_id: ?[]const u8 = null,
    wezterm_executable: ?[]const u8 = null,
    vte_version: ?[]const u8 = null,
    tmux: ?[]const u8 = null,
    sty: ?[]const u8 = null,
    zellij: ?[]const u8 = null,
};

pub fn supported() bool {
    if (comptime builtin.target.cpu.arch.isWasm()) return false;
    return supportedFor(.{
        .term = io_mod.getenv("TERM"),
        .term_program = io_mod.getenv("TERM_PROGRAM"),
        .term_program_version = io_mod.getenv("TERM_PROGRAM_VERSION"),
        .lc_terminal = io_mod.getenv("LC_TERMINAL"),
        .lc_terminal_version = io_mod.getenv("LC_TERMINAL_VERSION"),
        .wt_session = io_mod.getenv("WT_SESSION"),
        .conemu_ansi = io_mod.getenv("ConEmuANSI"),
        .conemu_pid = io_mod.getenv("ConEmuPID"),
        .conemu_task = io_mod.getenv("ConEmuTask"),
        .kitty_window_id = io_mod.getenv("KITTY_WINDOW_ID"),
        .wezterm_executable = io_mod.getenv("WEZTERM_EXECUTABLE"),
        .vte_version = io_mod.getenv("VTE_VERSION"),
        .tmux = io_mod.getenv("TMUX"),
        .sty = io_mod.getenv("STY"),
        .zellij = io_mod.getenv("ZELLIJ"),
    });
}

pub fn supportedFor(env: Environment) bool {
    if (env.term) |term| {
        if (std.mem.eql(u8, term, "dumb")) return false;
        if (std.mem.startsWith(u8, term, "tmux") or std.mem.startsWith(u8, term, "screen")) return false;
    }
    if (nonEmpty(env.tmux) or nonEmpty(env.sty) or nonEmpty(env.zellij)) return false;

    if (isKitty(env)) return kittyShowsProgress(env);
    if (isWezTerm(env)) return weztermShowsProgress(env);

    if (nonEmptySlice(env.term_program)) |term_program| {
        if (std.ascii.eqlIgnoreCase(term_program, "ghostty")) return ghosttyShowsProgress(env.term_program_version);
        if (std.ascii.eqlIgnoreCase(term_program, "iTerm.app")) {
            const lc_version = if (eqlIgnoreCase(env.lc_terminal, "iTerm2")) env.lc_terminal_version else null;
            return itermShowsProgress(nonEmptySlice(env.term_program_version) orelse lc_version);
        }
        return std.ascii.eqlIgnoreCase(term_program, "vscode");
    }

    if (nonEmpty(env.wt_session)) return true;
    if (eqlIgnoreCase(env.conemu_ansi, "on") or nonEmpty(env.conemu_pid) or nonEmpty(env.conemu_task)) return true;
    if (eqlIgnoreCase(env.term, "xterm-ghostty")) return true;
    if (eqlIgnoreCase(env.lc_terminal, "iTerm2")) return itermShowsProgress(env.lc_terminal_version);

    if (nonEmptySlice(env.vte_version)) |raw_vte| {
        const parsed = std.fmt.parseInt(u32, raw_vte, 10) catch return false;
        return parsed >= 7900;
    }

    return false;
}

fn ghosttyShowsProgress(version: ?[]const u8) bool {
    const raw = nonEmptySlice(version) orelse return true;
    if (!std.ascii.isDigit(raw[0])) return true;
    return versionAtLeast(raw, 1, 2, 0);
}

fn itermShowsProgress(version: ?[]const u8) bool {
    const raw = nonEmptySlice(version) orelse return false;
    return versionAtLeast(raw, 3, 6, 6);
}

fn isKitty(env: Environment) bool {
    if (eqlIgnoreCase(env.term, "xterm-kitty")) return true;
    if (eqlIgnoreCase(env.term_program, "kitty")) return true;
    return !nonEmpty(env.term_program) and nonEmpty(env.kitty_window_id);
}

fn kittyShowsProgress(env: Environment) bool {
    if (nonEmpty(env.term_program) and !eqlIgnoreCase(env.term_program, "kitty")) return false;
    const version = nonEmptySlice(env.term_program_version) orelse return false;
    return versionAtLeast(version, 0, 38, 0);
}

fn isWezTerm(env: Environment) bool {
    if (eqlIgnoreCase(env.term_program, "WezTerm")) return true;
    return !nonEmpty(env.term_program) and nonEmpty(env.wezterm_executable);
}

fn weztermShowsProgress(env: Environment) bool {
    const version = nonEmptySlice(env.term_program_version) orelse return false;
    return weztermVersionAtLeast(version, 2025_02_10);
}

pub const Reporter = struct {
    enabled: bool = false,
    last_state: State = .clear,
    last_sent_ms: i64 = 0,
    has_sent: bool = false,

    pub fn update(self: *Reporter, next: State, now_ms: i64) ?[]const u8 {
        if (!self.enabled) return null;
        if (next == .clear) {
            if (!self.has_sent or self.last_state == .clear) return null;
            self.last_state = .clear;
            self.last_sent_ms = now_ms;
            return clear_sequence;
        }
        if (!self.has_sent or next != self.last_state) {
            self.has_sent = true;
            self.last_state = next;
            self.last_sent_ms = now_ms;
            return sequenceFor(next);
        }
        if ((next == .working or next == .blocked) and now_ms - self.last_sent_ms >= keepalive_interval_ms) {
            self.last_sent_ms = now_ms;
            return sequenceFor(next);
        }
        return null;
    }

    pub fn invalidate(self: *Reporter) void {
        self.has_sent = false;
        self.last_state = .clear;
        self.last_sent_ms = 0;
    }
};

fn sequenceFor(state: State) []const u8 {
    return switch (state) {
        .clear => clear_sequence,
        .working => working_sequence,
        .blocked => blocked_sequence,
        .@"error" => error_sequence,
    };
}

fn nonEmpty(value: ?[]const u8) bool {
    return nonEmptySlice(value) != null;
}

fn nonEmptySlice(value: ?[]const u8) ?[]const u8 {
    const slice = value orelse return null;
    return if (slice.len > 0) slice else null;
}

fn eqlIgnoreCase(actual: ?[]const u8, expected: []const u8) bool {
    const slice = actual orelse return false;
    return std.ascii.eqlIgnoreCase(slice, expected);
}

fn versionAtLeast(raw: []const u8, min_major: u32, min_minor: u32, min_patch: u32) bool {
    var index: usize = 0;
    const major = parseLeadingUint(raw, &index) orelse return false;
    if (index >= raw.len or raw[index] != '.') return false;
    index += 1;
    const minor = parseLeadingUint(raw, &index) orelse return false;
    var patch: u32 = 0;
    if (index < raw.len and raw[index] == '.') {
        index += 1;
        patch = parseLeadingUint(raw, &index) orelse return false;
    }
    if (major != min_major) return major > min_major;
    if (minor != min_minor) return minor > min_minor;
    return patch >= min_patch;
}

fn parseLeadingUint(raw: []const u8, index: *usize) ?u32 {
    const start = index.*;
    var end = start;
    while (end < raw.len and std.ascii.isDigit(raw[end])) : (end += 1) {}
    if (end == start) return null;
    index.* = end;
    return std.fmt.parseInt(u32, raw[start..end], 10) catch null;
}

fn weztermVersionAtLeast(raw: []const u8, min_yyyymmdd: u32) bool {
    if (raw.len < 8) return false;
    if (raw.len > 8) {
        switch (raw[8]) {
            '-', '.', '_', '+' => {},
            else => return false,
        }
    }
    const year = parseFixedDigits(raw[0..4]) orelse return false;
    const month = parseFixedDigits(raw[4..6]) orelse return false;
    const day = parseFixedDigits(raw[6..8]) orelse return false;
    if (month < 1 or month > 12 or day < 1 or day > 31) return false;
    return year * 10_000 + month * 100 + day >= min_yyyymmdd;
}

fn parseFixedDigits(slice: []const u8) ?u32 {
    for (slice) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseInt(u32, slice, 10) catch null;
}

test "supportedFor enables OSC 9;4 for known terminals and enforces version floors" {
    try std.testing.expect(supportedFor(.{ .term_program = "ghostty", .term_program_version = "1.2.0" }));
    try std.testing.expect(supportedFor(.{ .term_program = "ghostty", .term_program_version = "1.3.1-arch2" }));
    try std.testing.expect(supportedFor(.{ .term_program = "ghostty", .term_program_version = "main+abc123" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-ghostty" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "ghostty", .term_program_version = "1.1.3" }));

    try std.testing.expect(supportedFor(.{ .term_program = "iTerm.app", .term_program_version = "3.6.6" }));
    try std.testing.expect(supportedFor(.{ .term_program = "iTerm.app", .term_program_version = "3.6.9beta1" }));
    try std.testing.expect(supportedFor(.{ .lc_terminal = "iTerm2", .lc_terminal_version = "3.7.0" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "iTerm.app", .term_program_version = "3.6.5" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "iTerm.app" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "iTerm.app", .term_program_version = "nightly" }));

    try std.testing.expect(supportedFor(.{ .term_program = "kitty", .term_program_version = "0.38.0" }));
    try std.testing.expect(supportedFor(.{ .term_program = "kitty", .term_program_version = "0.40.1" }));
    try std.testing.expect(supportedFor(.{ .kitty_window_id = "1", .term_program_version = "0.38.0" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "kitty", .term_program_version = "0.37.0" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "kitty", .term_program_version = "0.37.9" }));
    try std.testing.expect(!supportedFor(.{ .kitty_window_id = "1", .term_program_version = "0.37.0" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "kitty" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "kitty", .term_program_version = "nightly" }));
    try std.testing.expect(!supportedFor(.{ .kitty_window_id = "1" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty" }));

    try std.testing.expect(supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20250210-012623-44866cc1" }));
    try std.testing.expect(supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20260715-162330-31c758f1" }));
    try std.testing.expect(supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20250301.120000.abcdef12" }));
    try std.testing.expect(supportedFor(.{ .wezterm_executable = "/usr/bin/wezterm", .term_program_version = "20250210-012623-44866cc1" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20240203-110809-5046fc22" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20250209-182622-00000000" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "nightly" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "202502100" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20251301-000000-deadbeef" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20250200-000000-deadbeef" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20250210abc" }));
    try std.testing.expect(!supportedFor(.{ .wezterm_executable = "/usr/bin/wezterm" }));

    try std.testing.expect(supportedFor(.{ .wt_session = "guid-123" }));
    try std.testing.expect(supportedFor(.{ .conemu_ansi = "ON" }));
    try std.testing.expect(supportedFor(.{ .conemu_pid = "42" }));
    try std.testing.expect(supportedFor(.{ .term_program = "vscode" }));
    try std.testing.expect(supportedFor(.{ .term_program = "vscode", .kitty_window_id = "1" }));
    try std.testing.expect(supportedFor(.{ .term_program = "vscode", .wezterm_executable = "/usr/bin/wezterm" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "Apple_Terminal", .term_program_version = "453.1", .kitty_window_id = "1" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "Apple_Terminal", .term_program_version = "20260101", .wezterm_executable = "/usr/bin/wezterm" }));
    try std.testing.expect(supportedFor(.{ .vte_version = "7900" }));
    try std.testing.expect(!supportedFor(.{ .vte_version = "7800" }));
}

test "supportedFor ignores variables that kitty and WezTerm inherit from the terminal that started them" {
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .kitty_window_id = "1", .term_program = "ghostty", .term_program_version = "1.2.3" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .kitty_window_id = "1", .term_program = "iTerm.app", .term_program_version = "3.6.6", .lc_terminal = "iTerm2", .lc_terminal_version = "3.6.6" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .kitty_window_id = "1", .term_program = "vscode", .term_program_version = "1.106.0" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .kitty_window_id = "1", .wt_session = "guid-123" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .conemu_ansi = "ON" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-kitty", .term_program = "kitty", .term_program_version = "0.37.0", .wt_session = "guid-123" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-kitty", .term_program = "kitty", .term_program_version = "0.40.1" }));

    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20240203-110809-5046fc22", .wt_session = "guid-123" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20240203-110809-5046fc22", .conemu_pid = "42" }));
    try std.testing.expect(supportedFor(.{ .term_program = "WezTerm", .term_program_version = "20250210-073644-874750e3", .wt_session = "guid-123" }));

    try std.testing.expect(supportedFor(.{ .term = "xterm-ghostty", .term_program = "ghostty", .term_program_version = "1.3.1", .kitty_window_id = "1" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .term_program = "vscode", .kitty_window_id = "1" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .wt_session = "guid-123" }));
}

test "supportedFor decides by an explicit TERM_PROGRAM before variables a parent terminal passed on" {
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .term_program = "vscode", .term_program_version = "1.106.0", .lc_terminal = "iTerm2", .lc_terminal_version = "3.6.6" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .term_program = "vscode", .term_program_version = "1.106.0", .lc_terminal = "iTerm2", .lc_terminal_version = "3.5.0" }));

    try std.testing.expect(!supportedFor(.{ .term_program = "Apple_Terminal", .term_program_version = "453.1", .lc_terminal = "iTerm2", .lc_terminal_version = "3.5.0" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "Apple_Terminal", .term_program_version = "453.1", .lc_terminal = "iTerm2", .lc_terminal_version = "3.6.6" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WarpTerminal", .lc_terminal = "iTerm2", .lc_terminal_version = "3.6.6" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WarpTerminal", .vte_version = "7900" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WarpTerminal", .wt_session = "guid-123" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WarpTerminal", .conemu_ansi = "ON" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "rex", .term_program_version = "0.1.0-preview.25", .wt_session = "guid-123" }));

    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .term_program = "iTerm.app", .term_program_version = "3.5.0" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .term_program = "ghostty", .term_program_version = "1.1.3", .wt_session = "guid-123" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "ghostty", .term_program_version = "1.1.3", .vte_version = "8000" }));

    try std.testing.expect(supportedFor(.{ .term_program = "iTerm.app", .lc_terminal = "iTerm2", .lc_terminal_version = "3.6.6" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "iTerm.app", .lc_terminal_version = "3.6.6" }));

    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .wt_session = "guid-123" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-ghostty" }));
    try std.testing.expect(supportedFor(.{ .lc_terminal = "iTerm2", .lc_terminal_version = "3.6.6" }));
    try std.testing.expect(!supportedFor(.{ .lc_terminal = "iTerm2", .lc_terminal_version = "3.5.0" }));
    try std.testing.expect(supportedFor(.{ .vte_version = "7900" }));
}

test "supportedFor rejects dumb, unknown, Apple Terminal, Warp, and multiplexed terminals" {
    try std.testing.expect(!supportedFor(.{}));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "Apple_Terminal" }));
    try std.testing.expect(!supportedFor(.{ .term_program = "WarpTerminal" }));
    try std.testing.expect(!supportedFor(.{ .term = "dumb", .term_program = "ghostty" }));
    try std.testing.expect(!supportedFor(.{ .term = "tmux-256color", .term_program = "ghostty" }));
    try std.testing.expect(!supportedFor(.{ .term = "screen-256color", .term_program = "ghostty" }));
    try std.testing.expect(!supportedFor(.{ .tmux = "/tmp/tmux-1000/default,1,0", .term_program = "ghostty" }));
    try std.testing.expect(!supportedFor(.{ .sty = "1234.pts-0", .term_program = "ghostty" }));
    try std.testing.expect(!supportedFor(.{ .zellij = "0", .term_program = "ghostty" }));
}

test "Reporter emits transitions, keep-alives for active states, and clears cleanly" {
    var disabled: Reporter = .{ .enabled = false };
    try std.testing.expect(disabled.update(.working, 0) == null);

    var reporter: Reporter = .{ .enabled = true };
    try std.testing.expect(reporter.update(.clear, 100) == null);

    try std.testing.expectEqualStrings(working_sequence, reporter.update(.working, 100).?);
    try std.testing.expect(reporter.update(.working, 100 + keepalive_interval_ms - 1) == null);
    try std.testing.expectEqualStrings(working_sequence, reporter.update(.working, 100 + keepalive_interval_ms).?);

    try std.testing.expectEqualStrings(blocked_sequence, reporter.update(.blocked, 6_000).?);
    try std.testing.expect(reporter.update(.blocked, 10_999) == null);
    try std.testing.expectEqualStrings(blocked_sequence, reporter.update(.blocked, 11_000).?);

    try std.testing.expectEqualStrings(error_sequence, reporter.update(.@"error", 12_000).?);
    try std.testing.expect(reporter.update(.@"error", 30_000) == null);

    try std.testing.expectEqualStrings(clear_sequence, reporter.update(.clear, 31_000).?);
    try std.testing.expect(reporter.update(.clear, 32_000) == null);

    try std.testing.expectEqualStrings(working_sequence, reporter.update(.working, 33_000).?);
    reporter.invalidate();
    try std.testing.expect(reporter.update(.clear, 34_000) == null);
    try std.testing.expectEqualStrings(working_sequence, reporter.update(.working, 34_000).?);
}
