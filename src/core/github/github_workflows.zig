const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const git_context = @import("git_context.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const ConversationLanguage = types.ConversationLanguage;

pub const Workflow = enum {
    pull_request,
    issue,
};

const PromptSnapshot = struct {
    in_git_repo: bool,
    text: []const u8,
};

pub fn buildPrompt(alloc: Allocator, workflow: Workflow, language: ConversationLanguage, context: []const u8) ![]u8 {
    const snapshot = try git_context.snapshot(alloc);
    defer snapshot.deinit(alloc);
    return buildPromptFromSnapshot(alloc, workflow, language, context, .{
        .in_git_repo = snapshot.in_git_repo,
        .text = snapshot.text,
    });
}

fn buildPromptFromSnapshot(alloc: Allocator, workflow: Workflow, language: ConversationLanguage, context: []const u8, snapshot: PromptSnapshot) ![]u8 {
    _ = language;
    const trimmed = std.mem.trim(u8, context, " \t\r\n");
    if (workflow == .pull_request and !snapshot.in_git_repo) return error.NotGitRepository;
    return buildDraftPrompt(alloc, workflow, trimmed, snapshot.text);
}

fn buildDraftPrompt(
    alloc: Allocator,
    workflow: Workflow,
    context: []const u8,
    snapshot_text: []const u8,
) ![]u8 {
    const opener: []const u8 = switch (workflow) {
        .pull_request => "pull request for the current branch",
        .issue => "issue from the current context",
    };
    const inspect: []const u8 = switch (workflow) {
        .pull_request => "read relevant files",
        .issue => "inspect relevant files, errors, or logs",
    };
    const sections: []const u8 = switch (workflow) {
        .pull_request => "'## Summary' and '## Testing'",
        .issue => "'## Summary', '## Steps to Reproduce', '## Expected', and '## Actual'",
    };
    const target: []const u8 = switch (workflow) {
        .pull_request => "PR",
        .issue => "issue",
    };
    const ctx_prefix: []const u8 = if (context.len > 0) " Additional context: " else "";
    const ctx_suffix: []const u8 = if (context.len > 0) "." else "";
    return fmt_rt.allocPrint(
        alloc,
        "Draft a GitHub {s}. Reply in the same natural language as the current session.{s}{s}{s} Use this prepared git snapshot first and avoid shell commands unless they are truly necessary:\n\n{s}\n\nIf you need more context, {s}. Return only: a plain-text title line without Markdown, a blank line, then a GitHub-flavored Markdown body with sections {s}. Do not create the {s} with gh or publish anything unless I explicitly ask you to.",
        .{ opener, ctx_prefix, context, ctx_suffix, snapshot_text, inspect, sections, target },
    );
}
